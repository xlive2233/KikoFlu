// VoiceBag 本机 HTTP 配音引擎配置。
//
// 设计边界：本应用只作为 HTTP 客户端调用同机 VoiceBag App 暴露的 loopback 接口，
// 不下载、不解压、不打包 TTS 模型；模型文件、音色目录与推理运行时都由 VoiceBag
// App 自行管理。配置项对应 VoiceBag `/infer` 请求中的可选字段，留空时由服务端
// 采用其默认值。
class VoiceBagConfig {
  const VoiceBagConfig({
    this.host = '127.0.0.1',
    this.port = 16580,
    this.modelId = '',
    this.backendId = 'qwen3',
    this.variant = 'Q4_K_M',
    this.backend = 'CPU',
    this.language = 'zh',
  });

  /// 监听地址：VoiceBag 仅绑定 loopback，正常情况下保持 `127.0.0.1`。
  final String host;

  /// HTTP 端口（VoiceBag 默认 16580，合法区间 1024–65535）。
  final int port;

  /// 模型标识；留空时由 VoiceBag 选择当前默认模型。
  final String modelId;

  /// 模型后端标识（Qwen3 包为 `qwen3`）。
  final String backendId;

  /// 量化变体（Qwen3 包为 `Q4_K_M`）。
  final String variant;

  /// 推理后端：`CPU` 或 `WEBGPU`，大小写不敏感。
  final String backend;

  /// 合成文本语言（如 `zh` / `en` / `ja`）。
  final String language;

  /// 规范化后的主机名（空值回退 loopback）。
  String get normalizedHost => host.trim().isEmpty ? '127.0.0.1' : host.trim();

  /// 规范化后的端口（越界回退默认 16580）。
  int get normalizedPort =>
      (port >= 1024 && port <= 65535) ? port : 16580;

  /// 拼出基础地址 `http://host:port`。
  String get baseUrl => 'http://$normalizedHost:$normalizedPort';

  VoiceBagConfig copyWith({
    String? host,
    int? port,
    String? modelId,
    String? backendId,
    String? variant,
    String? backend,
    String? language,
  }) {
    return VoiceBagConfig(
      host: host ?? this.host,
      port: port ?? this.port,
      modelId: modelId ?? this.modelId,
      backendId: backendId ?? this.backendId,
      variant: variant ?? this.variant,
      backend: backend ?? this.backend,
      language: language ?? this.language,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'host': normalizedHost,
        'port': normalizedPort,
        'modelId': modelId,
        'backendId': backendId,
        'variant': variant,
        'backend': backend,
        'language': language,
      };

  factory VoiceBagConfig.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const VoiceBagConfig();
    final rawPort = json['port'];
    final port = rawPort is num ? rawPort.toInt() : null;
    return VoiceBagConfig(
      host: json['host']?.toString() ?? '127.0.0.1',
      port: port ?? 16580,
      modelId: json['modelId']?.toString() ?? '',
      backendId: json['backendId']?.toString() ?? 'qwen3',
      variant: json['variant']?.toString() ?? 'Q4_K_M',
      backend: json['backend']?.toString() ?? 'CPU',
      language: json['language']?.toString() ?? 'zh',
    );
  }
}
