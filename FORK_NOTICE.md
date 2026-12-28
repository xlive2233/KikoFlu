# Fork 说明

本仓库是 KikoFlu 的非官方个人 Fork，基于上游 [pa-jesusf/KikoFlu](https://github.com/pa-jesusf/KikoFlu)，按 GPLv3 保留原许可。

## 主要改动
- 接入本地离线 Pokka Mini v2 克隆配音（中文 / 离线日语）
- 按字幕自动切片参考音并逐句配音
- 参考音 RNNoise 降噪、VAD 首尾静音裁剪
- 保留官方字幕导入，取消读取字幕超时
- 移除 Fish Audio / VoiceBag 等未使用配音接口

## 免责声明
- 非官方 Fork，与上游无关，按“现状”提供，不提供任何担保。
- 音频、字幕、模型及生成内容的使用合规与版权责任由使用者自行承担。

## 感谢
- KikoFlu 上游作者与贡献者
- Pokka / Pokka Mini 作者与维护者
- CloneTTS（参考）及 Flutter 等开源依赖
