# KikoFlu Fish Audio 服务端代理

> 可选：自建代理仅作中转备份，App 默认直连 `api.fish.audio`，不需要部署本代理。

为 KikoFlu Android（及其他平台）客户端提供 Fish Audio TTS / 音色克隆转发。
**Fish API key 只保存在服务端配置目录，客户端不持有 key**；代理在收到合法请求后
注入 `Authorization: Bearer <key>` 再转发到上游 `https://api.fish.audio`。

- 实现语言：Python 3，**仅使用标准库**（`http.server` + `urllib`），无第三方依赖。
- 路径白名单：只允许 `/fish/model`（GET/POST）与 `/fish/v1/tts`（POST），不做任意 URL 转发。
- 鉴权：除 `/health` 外，请求必须携带 `X-Kikoflu-Token`，与本地 `proxy_token` 常量时间比对。
- 日志只记录时间、方法、路径、状态码、耗时；**不打印请求头、请求体、key、token**。

## 文件清单

| 文件 | 说明 |
|---|---|
| `fish_proxy.py` | 代理服务主程序（标准库单文件） |
| `test_fish_proxy.py` | `unittest` 单元测试（本地 mock 上游） |
| `kikoflu-tts-proxy.service` | systemd 示例 unit 模板（仅参考，默认不安装、不启用） |
| `README.md` | 本说明 |

## 目录与配置文件

默认配置目录：`~/.config/kikoflu/`（可用 `--config-dir` 覆盖）。

| 文件 | 权限 | 说明 |
|---|---|---|
| `fish_api_key` | `600` | Fish Audio API key，**由用户预先放置**；代理进程只读，绝不回显、不入日志、不写入代码或文档 |
| `proxy_token` | `600` | 代理访问令牌；首次启动若不存在，自动生成 `secrets.token_urlsafe(32)` 并以 `600` 权限写入 |

### 如何获取代理令牌（proxy_token）

1. 首次启动代理后，令牌文件自动生成在：

   ```
   ~/.config/kikoflu/proxy_token
   ```

2. 在服务端本机读取文件内容（**仅在受控终端查看，不要复制到聊天、截图或日志**）：

   ```bash
   cat ~/.config/kikoflu/proxy_token
   ```

3. 将该值填入 Android App 的代理令牌配置项。令牌丢失时，删除 `proxy_token` 文件后
   重启代理即可重新生成；已下发到手机的旧令牌需在 App 侧同步更新。

## 启动方式

### 直接运行（调试 / 临时冒烟）

```bash
python3 tools/tts_proxy/fish_proxy.py --host 127.0.0.1 --port 8787
```

参数：

| 参数 | 默认值 | 说明 |
|---|---|---|
| `--host` | `127.0.0.1` | 监听地址；仅本机访问用 `127.0.0.1`，局域网访问可改 `0.0.0.0`（需配合防火墙） |
| `--port` | `8787` | 监听端口 |
| `--config-dir` | `~/.config/kikoflu` | 配置目录（存放 `fish_api_key` 与 `proxy_token`） |

> 上游地址固定为 `https://api.fish.audio`；代码内部保留测试注入入口，普通使用无需关心。

### 作为 systemd 服务（可选）

`kikoflu-tts-proxy.service` 仅为模板。确认内容后再复制到
`/etc/systemd/system/kikoflu-tts-proxy.service`，并按需执行：

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now kikoflu-tts-proxy.service
```

本仓库默认**不安装、不启用**该常驻服务。

## 路由表

| 客户端路径 | 上游路径 | 方法 | 鉴权 | 说明 |
|---|---|---|---|---|
| `/health` | — | GET | 否 | 返回 `{ok, upstream, key_configured}`；不回显 key / token |
| `/fish/model` | `/model` | GET | 是 | 透传模型列表，注入 `Authorization` |
| `/fish/model` | `/model` | POST | 是 | 原样转发 `multipart/form-data`（保留 boundary），用于音色克隆 |
| `/fish/v1/tts` | `/v1/tts` | POST | 是 | 转发 JSON body 与 `model` 请求头，用于文本合成 |
| 其他任意路径 | — | 任意 | — | 返回 `404` |

### 请求头处理

- 代理注入：`Authorization: Bearer <fish_api_key>`。
- TTS 转发头白名单：`Content-Type`、`model`（模型名必须放在请求头，不要放进 JSON body）。
- 克隆转发头白名单：`Content-Type`（含 multipart boundary）。
- 客户端的 `X-Kikoflu-Token` 不会转发给上游。

### 超时与体积限制

- GET `/model`：读超时 15 秒。
- POST `/model`（克隆上传）：读超时 30 秒。
- POST `/v1/tts`（合成）：读超时 60 秒。
- 请求体上限：20 MB；超出返回 `413`。

### 错误处理

- 上游返回 4xx / 5xx：状态码与响应体原样透传；响应头仅回传白名单字段，不带任何鉴权信息。
- 网络错误（连接失败、超时、DNS 等）：返回 `502` JSON `{ok:false, error:"bad_gateway"}`；
  内部异常细节不回传给客户端。
- 未携带或令牌不符：`401` JSON `{ok:false, error:"unauthorized"}`。

## Android App 侧配置

在配音 / TTS provider 设置中填写：

- **Base URL**：`http://<主机地址>:8787/fish`
  - 本机调试：`http://127.0.0.1:8787/fish`
  - 局域网：`http://<局域网 IP>:8787/fish`
- **代理令牌（Proxy Token）**：`~/.config/kikoflu/proxy_token` 文件中的值。
- **API Key**：走代理时**留空**（key 由代理服务端注入）。
- **模型**：`s3-pro-free`（测试）或 `s3-pro`（生产）；模型名通过请求头 `model` 发送。

## 公网暴露与安全提示

1. **不要直接把 `8787` 暴露到公网**。默认只监听 `127.0.0.1`；如需外部访问，优先：
   - SSH 隧道；或
   - 通过已有反向代理（如 Caddy / Nginx）挂载到 HTTPS 域名，由反代提供 TLS。
2. 反代只应转发上述白名单路径；建议在反代层再限制来源 IP 或加一层 Basic Auth。
3. `proxy_token` 等同于访问口令：避免截图、聊天记录、代码提交、浏览器历史泄露；
   文件权限保持 `600`，属主为运行代理的用户。
4. `fish_api_key` 文件权限保持 `600`；不要把它放进版本库、环境变量导出脚本的回显输出或日志。
5. 免费模型 `s3-pro-free` 可能将输入用于模型改进；测试音色请使用非私密素材。
6. 代理不校验客户端内容合规性，也不持久化请求体；上游计费、限流与额度以 Fish Audio 官方为准。

## 运行测试

在仓库根目录执行：

```bash
python3 -m unittest discover -s tools/tts_proxy -p 'test_*.py' -v
```

测试使用本地临时目录与 mock 上游，不会访问真实 Fish Audio，也不会产生费用。
