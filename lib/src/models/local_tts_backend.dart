/// 端内本地配音后端。
///
/// - [pokkaMini]：默认主线，基于 bgub/pokka 的 Pokka Mini Q8，无需参考文本，
///   支持低延迟流式合成，适合自动切取日语参考音后直接读中文；
/// - [voicebag]：调用同机 VoiceBag App 暴露的本机 loopback HTTP 接口（Qwen3-TTS），
///   模型与音色由 VoiceBag App 自行管理，本应用不下载、不打包模型；
/// - [zipVoice]：标准 ZipVoice 兜底预案（需要与参考音频一致的文本），
///   当前安装包保留同接口切换位，待真机验证 Pokka Mini 不满足时再启用。
enum LocalTtsBackend {
  pokkaMini,
  voicebag,
  zipVoice,
}

extension LocalTtsBackendInfo on LocalTtsBackend {
  /// 持久化到设置 JSON 的稳定键名。
  String get storageKey => name;

  String get displayName {
    switch (this) {
      case LocalTtsBackend.pokkaMini:
        return 'Pokka Mini（端内本地，推荐）';
      case LocalTtsBackend.voicebag:
        return 'VoiceBag（本机 HTTP，Qwen3-TTS）';
      case LocalTtsBackend.zipVoice:
        return '标准 ZipVoice（兜底预案，暂未启用）';
    }
  }

  String get shortName {
    switch (this) {
      case LocalTtsBackend.pokkaMini:
        return 'Pokka Mini';
      case LocalTtsBackend.voicebag:
        return 'VoiceBag';
      case LocalTtsBackend.zipVoice:
        return '标准 ZipVoice';
    }
  }

  String get description {
    switch (this) {
      case LocalTtsBackend.pokkaMini:
        return '无需参考文本，本地自动切片克隆并流式合成中文，模型约 145MB，首次使用自动下载。';
      case LocalTtsBackend.voicebag:
        return '调用同机 VoiceBag App 的本机 HTTP 接口；模型与音色由 VoiceBag 管理，本应用不打包模型，需 VoiceBag 正在运行并开启本地 API。';
      case LocalTtsBackend.zipVoice:
        return '需要与参考音匹配的文本，当前版本暂未随包提供；仅保留后端切换位供后续兜底。';
    }
  }

  static LocalTtsBackend fromStorage(String? raw) {
    if (raw == null) return LocalTtsBackend.pokkaMini;
    for (final backend in LocalTtsBackend.values) {
      if (backend.storageKey == raw) return backend;
    }
    return LocalTtsBackend.pokkaMini;
  }
}
