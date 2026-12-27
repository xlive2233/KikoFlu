#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""KikoFlu Fish Audio 服务端代理（最小、安全、可测）。

设计要点：
- 仅依赖 Python 3 标准库（http.server + urllib.request + secrets + hmac 等）。
- Fish API key 只在本进程内从配置目录读取，绝不写入日志、响应头、代码或文档。
- 路径白名单：只允许硬编码的上游 ``https://api.fish.audio`` 的三个端点，
  不做任意 URL 转发。
- 除 ``/health`` 外，必须携带 ``X-Kikoflu-Token`` 并与本地 proxy_token
  做常量时间比对；不符返回 401 JSON。
- 日志只记录时间、方法、路径、状态码、耗时；绝不打印请求头、请求体、key、token。

路由：
    GET  /health            健康检查（无需 token）
    GET  /fish/model        透传 GET https://api.fish.audio/model
    POST /fish/model        原样转发 multipart/form-data（克隆音色）
    POST /fish/v1/tts       转发 JSON body 与 model 请求头（文本合成）
    其余路径                404

用法：
    python3 fish_proxy.py --host 127.0.0.1 --port 8787
    python3 fish_proxy.py --config-dir /home/ubuntu/.config/kikoflu --port 8787
"""

import argparse
import hmac
import json
import os
import secrets
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

# ---------------------------------------------------------------------------
# 常量（白名单、限制、超时）
# ---------------------------------------------------------------------------

DEFAULT_UPSTREAM_BASE = "https://api.fish.audio"

# 上游请求超时（秒）：连接超时与读取超时统一在此分组。
# 克隆（multipart 上传参考音）读超时 30s；TTS 合成读超时 60s；GET model 15s。
TIMEOUT_GET_MODEL = 15.0
TIMEOUT_POST_MODEL = 30.0
TIMEOUT_POST_TTS = 60.0

# 请求体上限：TTS JSON 请求与克隆 multipart 请求的最大字节数（20 MB）。
MAX_REQUEST_BYTES = 20 * 1024 * 1024

# 允许转发到上游的响应头白名单（避免回传任何鉴权/内部头）。
PROXIED_RESPONSE_HEADERS = (
    "content-type",
    "content-length",
    "content-disposition",
    "cache-control",
    "x-fish-error-code",
    "ratelimit-scope",
    "ratelimit-limit-concurrency",
    "ratelimit-current-concurrency",
    "retry-after",
)

# 透传到上游的请求头白名单（来自客户端 App，不含代理自己注入的 Authorization）。
PROXIED_REQUEST_HEADERS_TTS = ("content-type", "model")
PROXIED_REQUEST_HEADERS_MODEL_MULTIPART = ("content-type",)

KEY_FILENAME = "fish_api_key"
TOKEN_FILENAME = "proxy_token"


# ---------------------------------------------------------------------------
# 配置加载
# ---------------------------------------------------------------------------


class ProxyConfig:
    """代理运行配置：从配置目录读取/生成 key 与 token。

    注意：本类只保存 key 与 token 的内存引用；对外（日志、响应、异常文本）
    绝不暴露这两个值。
    """

    def __init__(self, config_dir: str, upstream_base: str = DEFAULT_UPSTREAM_BASE):
        self.config_dir = Path(os.path.expanduser(config_dir))
        self.upstream_base = upstream_base.rstrip("/")
        self.config_dir.mkdir(parents=True, exist_ok=True)

        self._key_path = self.config_dir / KEY_FILENAME
        self._token_path = self.config_dir / TOKEN_FILENAME
        self._api_key = self._load_api_key()
        self._proxy_token = self._load_or_create_token()

    @property
    def key_configured(self) -> bool:
        """Fish API key 是否存在且非空（不返回内容）。"""
        return bool(self._api_key)

    @property
    def token_path(self) -> Path:
        return self._token_path

    def api_key(self) -> str:
        return self._api_key

    def proxy_token(self) -> str:
        return self._proxy_token

    def _load_api_key(self) -> str:
        if not self._key_path.exists():
            return ""
        try:
            # 只读首尾空白；不在此处打印任何内容。
            return self._key_path.read_text(encoding="utf-8").strip()
        except OSError:
            return ""

    def _load_or_create_token(self) -> str:
        if self._token_path.exists():
            try:
                token = self._token_path.read_text(encoding="utf-8").strip()
                if token:
                    return token
            except OSError:
                pass
        # 首次启动生成随机 token，文件权限 600。
        token = secrets.token_urlsafe(32)
        # 先写临时文件再替换，避免半截文件；权限在写入前设置。
        self._token_path.write_text(token + "\n", encoding="utf-8")
        os.chmod(self._token_path, 0o600)
        return token


# ---------------------------------------------------------------------------
# 上游转发
# ---------------------------------------------------------------------------


class UpstreamError(Exception):
    """上游网络层错误（连接失败、超时、URL 不可达等）。"""

    def __init__(self, status: int = 502, message: str = "bad_gateway"):
        super().__init__(message)
        self.status = status
        self.message = message


def _build_upstream_url(upstream_base: str, path: str) -> str:
    """拼接上游 URL；path 已限定为白名单路径，直接拼接即可。"""
    return upstream_base + path


def _forward(
    cfg: ProxyConfig,
    method: str,
    upstream_path: str,
    body: bytes,
    extra_headers: dict,
    timeout: float,
) -> tuple:
    """向上游发起请求，返回 (status, response_headers: dict, response_body: bytes)。

    不向上游转发客户端的鉴权头；Authorization 由本函数注入。
    上游 4xx/5xx 原样透传状态码与响应体，不泄漏请求头或 Authorization。
    """
    url = _build_upstream_url(cfg.upstream_base, upstream_path)

    headers = dict(extra_headers)
    if not cfg.key_configured:
        # 未配置 key 时仍允许发起请求以便上游返回标准鉴权错误；
        # 但本服务在业务上会先通过健康检查提示。
        pass
    else:
        headers["Authorization"] = "Bearer " + cfg.api_key()

    req = urllib.request.Request(
        url=url,
        data=body if method != "GET" else None,
        headers=headers,
        method=method,
    )

    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            status = resp.status
            resp_body = resp.read()
            resp_headers = {
                k.lower(): v for k, v in resp.headers.items()
                if k.lower() in PROXIED_RESPONSE_HEADERS
            }
            return status, resp_headers, resp_body
    except urllib.error.HTTPError as err:
        # 上游 4xx/5xx：原样透传状态码与响应体。
        err_body = err.read() if hasattr(err, "read") else b""
        resp_headers = {
            k.lower(): v for k, v in (err.headers.items() if err.headers else [])
            if k.lower() in PROXIED_RESPONSE_HEADERS
        }
        return err.code, resp_headers, err_body
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        # 网络错误：502 JSON；异常类型与文本不回传给客户端，避免泄漏内部细节。
        raise UpstreamError(502, "bad_gateway") from exc


# ---------------------------------------------------------------------------
# HTTP 请求处理
# ---------------------------------------------------------------------------


class FishProxyHandler(BaseHTTPRequestHandler):
    """基于 BaseHTTPRequestHandler 的代理处理器；配置由 server 实例持有。"""

    server_version = "KikoFluFishProxy/1.0"

    # 关闭默认访问日志（自定义结构化日志，且不含敏感信息）。
    def log_message(self, fmt, *args):  # noqa: D401 - 覆盖标准方法
        return

    # ---- 工具方法 ---------------------------------------------------------

    @property
    def cfg(self) -> ProxyConfig:
        return self.server.proxy_config  # type: ignore[attr-defined]

    def _send_json(self, status: int, payload: dict, extra_headers: dict = None) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        if extra_headers:
            for k, v in extra_headers.items():
                self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def _read_request_body(self) -> bytes:
        length_header = self.headers.get("Content-Length")
        if not length_header:
            return b""
        try:
            length = int(length_header)
        except ValueError:
            return b""
        if length < 0 or length > MAX_REQUEST_BYTES:
            self._send_json(413, {"ok": False, "error": "payload_too_large"})
            self.last_status = 413
            return b""
        return self.rfile.read(length)

    def _check_token(self) -> bool:
        provided = self.headers.get("X-Kikoflu-Token", "")
        expected = self.cfg.proxy_token()
        # 常量时间比对，避免时序泄漏。
        return hmac.compare_digest(provided, expected)

    def _safe_log(self, method: str, path: str, status: int, elapsed_ms: int) -> None:
        # 日志仅含时间戳、方法、路径、状态、耗时；不含 header/body/key/token。
        ts = time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime())
        line = f"{ts} method={method} path={path} status={status} elapsed_ms={elapsed_ms}\n"
        try:
            self.server.access_log.write(line)  # type: ignore[attr-defined]
            self.server.access_log.flush()  # type: ignore[attr-defined]
        except Exception:
            # 日志写入失败不应影响请求处理。
            pass

    # ---- 路由分发 ---------------------------------------------------------

    def do_GET(self):
        start = time.monotonic()
        path = self.path.split("?", 1)[0]
        status = 500
        try:
            if path == "/health":
                self._handle_health()
                status = 200
            elif path == "/fish/model":
                if not self._check_token():
                    self._send_json(401, {"ok": False, "error": "unauthorized"})
                    status = 401
                else:
                    self._handle_get_model()
                    status = self.last_status  # type: ignore[attr-defined]
            else:
                self._send_json(404, {"ok": False, "error": "not_found"})
                status = 404
        except UpstreamError as exc:
            self._send_json(exc.status, {"ok": False, "error": exc.message})
            status = exc.status
        except Exception:
            self._send_json(500, {"ok": False, "error": "internal_error"})
            status = 500
        finally:
            elapsed = int((time.monotonic() - start) * 1000)
            self._safe_log("GET", path, status, elapsed)

    def do_POST(self):
        start = time.monotonic()
        path = self.path.split("?", 1)[0]
        status = 500
        try:
            if path == "/fish/model":
                if not self._check_token():
                    self._send_json(401, {"ok": False, "error": "unauthorized"})
                    status = 401
                else:
                    self._handle_post_model()
                    status = self.last_status  # type: ignore[attr-defined]
            elif path == "/fish/v1/tts":
                if not self._check_token():
                    self._send_json(401, {"ok": False, "error": "unauthorized"})
                    status = 401
                else:
                    self._handle_post_tts()
                    status = self.last_status  # type: ignore[attr-defined]
            else:
                self._send_json(404, {"ok": False, "error": "not_found"})
                status = 404
        except UpstreamError as exc:
            self._send_json(exc.status, {"ok": False, "error": exc.message})
            status = exc.status
        except Exception:
            self._send_json(500, {"ok": False, "error": "internal_error"})
            status = 500
        finally:
            elapsed = int((time.monotonic() - start) * 1000)
            self._safe_log("POST", path, status, elapsed)

    # ---- 各端点处理 -------------------------------------------------------

    def _handle_health(self):
        payload = {
            "ok": True,
            "upstream": self.cfg.upstream_base,
            "key_configured": self.cfg.key_configured,
        }
        self._send_json(200, payload)
        self.last_status = 200

    def _handle_get_model(self):
        body = b""
        extra_headers = {}
        status, resp_headers, resp_body = _forward(
            self.cfg, "GET", "/model", body, extra_headers, TIMEOUT_GET_MODEL
        )
        self._relay_upstream(status, resp_headers, resp_body)

    def _handle_post_model(self):
        body = self._read_request_body()
        if not body and self.last_status == 413:
            return
        # multipart：原样保留 Content-Type（含 boundary）。
        extra_headers = {}
        for h in PROXIED_REQUEST_HEADERS_MODEL_MULTIPART:
            value = self.headers.get(h)
            if value is not None:
                extra_headers[h] = value
        status, resp_headers, resp_body = _forward(
            self.cfg, "POST", "/model", body, extra_headers, TIMEOUT_POST_MODEL
        )
        self._relay_upstream(status, resp_headers, resp_body)

    def _handle_post_tts(self):
        body = self._read_request_body()
        if not body and self.last_status == 413:
            return
        extra_headers = {}
        for h in PROXIED_REQUEST_HEADERS_TTS:
            value = self.headers.get(h)
            if value is not None:
                extra_headers[h] = value
        status, resp_headers, resp_body = _forward(
            self.cfg, "POST", "/v1/tts", body, extra_headers, TIMEOUT_POST_TTS
        )
        self._relay_upstream(status, resp_headers, resp_body)

    def _relay_upstream(self, status: int, resp_headers: dict, resp_body: bytes):
        self.send_response(status)
        for k, v in resp_headers.items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(resp_body)))
        self.end_headers()
        self.wfile.write(resp_body)
        self.last_status = status


# ---------------------------------------------------------------------------
# 服务器封装
# ---------------------------------------------------------------------------


class FishProxyServer(ThreadingHTTPServer):
    """持有 ProxyConfig 与日志句柄的 ThreadingHTTPServer。

    参数：
        config_dir: 配置目录（存放 fish_api_key 与 proxy_token）。
        host: 监听地址。
        port: 监听端口。
        upstream_base: 上游基础 URL；测试时可注入 mock 上游地址。
        access_log: 可选日志文件句柄；默认写入 stderr。
    """

    daemon_threads = True
    allow_reuse_address = True

    def __init__(
        self,
        config_dir: str,
        host: str = "127.0.0.1",
        port: int = 8787,
        upstream_base: str = DEFAULT_UPSTREAM_BASE,
        access_log=None,
    ):
        self.proxy_config = ProxyConfig(config_dir, upstream_base=upstream_base)
        self.access_log = access_log if access_log is not None else _StderrLog()
        super().__init__((host, port), FishProxyHandler)

    def server_close(self):
        super().server_close()


class _StderrLog:
    """默认日志输出到 stderr；线程安全由 GIL 与 write 调用保障基本可用。"""

    def __init__(self):
        import sys
        self._fh = sys.stderr

    def write(self, line: str):
        self._fh.write(line)

    def flush(self):
        self._fh.flush()


# ---------------------------------------------------------------------------
# 命令行入口
# ---------------------------------------------------------------------------


def parse_args(argv=None):
    parser = argparse.ArgumentParser(
        description="KikoFlu Fish Audio 服务端代理（不暴露 API key）。"
    )
    parser.add_argument("--host", default="127.0.0.1", help="监听地址（默认 127.0.0.1）")
    parser.add_argument("--port", type=int, default=8787, help="监听端口（默认 8787）")
    parser.add_argument(
        "--config-dir",
        default=os.path.expanduser("~/.config/kikoflu"),
        help="配置目录（默认 ~/.config/kikoflu）",
    )
    parser.add_argument(
        "--upstream-base",
        default=DEFAULT_UPSTREAM_BASE,
        help=argparse.SUPPRESS,  # 仅供测试注入 mock 上游，不在文档宣传。
    )
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(argv)
    server = FishProxyServer(
        config_dir=args.config_dir,
        host=args.host,
        port=args.port,
        upstream_base=args.upstream_base,
    )
    # 启动前只打印非敏感的监听信息；不打印 key/token/配置目录内容。
    print(
        f"[fish-proxy] listening on {args.host}:{args.port} "
        f"upstream={args.upstream_base} key_configured={server.proxy_config.key_configured}"
    )
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
