// 端内本地配音后端。当前版本只保留 Pokka Mini 主线；旧其他后端持久化值
// 读取时统一归一为 Pokka Mini，不再展示或构造其他后端。
enum LocalTtsBackend {
  pokkaMini,
}

extension LocalTtsBackendInfo on LocalTtsBackend {
  String get storageKey => name;

  String get displayName => 'Pokka Mini（端内本地，推荐）';

  String get shortName => 'Pokka Mini';

  String get description =>
      '无需参考文本，本地自动切片克隆并流式合成中文，模型约 145MB，首次使用自动下载。';

  static LocalTtsBackend fromStorage(String? raw) => LocalTtsBackend.pokkaMini;
}
