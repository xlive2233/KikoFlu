# Pokka Mini 端内本地配音（第三方源码说明）

KikoFlu 的端内本地零样本配音使用 [bgub/pokka](https://github.com/bgub/pokka) 的纯 CPU Rust 运行时
（`pokka-core` / `pokka-text`，Apache-2.0）与官方 HuggingFace 模型包 `bgub/pokka/pokka-mini-q8`
（模型卡许可 Apache-2.0，包内保留其 `assets/LICENSES.md` 与音色归属文件）。

- 本目录仅包含上游 `rust/pokka-core`、`rust/pokka-text`、许可证与必要配置；
- `rust/pokka-jni` 是 KikoFlu 新增的 JNI 薄封装，负责加载模型、把 24kHz 参考人声编码为音色潜变量、
  并把中文文本流式合成为 24kHz PCM 分块回调给 Android 播放层；
- 模型不随 APK 打包，首次开启本地配音时自动下载解压到应用私有目录；
- 不包含 CloneTTS 的任何源码或二进制库。

重新构建 Android 原生库：

```bash
source /home/ubuntu/kikoflu-build-env.sh
rustup target add aarch64-linux-android
./third_party/pokka/build-android.sh
```
