// KikoFlu 中文配音 · TTS 协议/数据层模型定义（方案 §2.1 冻结接口）
// 本文件只包含纯数据模型与序列化，不依赖网络、UI 或 Flutter 插件。
import 'dart:convert';

/// TTS 协议类型。新增协议时需同步在适配器注册表（tts_protocol_registry.dart）登记。
enum TtsProtocolType {
  fishAudio,
  openAiCompatible,
  elevenLabs,
  miniMax,
  customHttp;

  /// 持久化/展示用的稳定字符串值。
  String get preferenceValue => switch (this) {
        TtsProtocolType.fishAudio => 'fish_audio',
        TtsProtocolType.openAiCompatible => 'openai_compatible',
        TtsProtocolType.elevenLabs => 'eleven_labs',
        TtsProtocolType.miniMax => 'minimax',
        TtsProtocolType.customHttp => 'custom_http',
      };

  static TtsProtocolType? fromPreference(String? value) {
    if (value == null) return null;
    for (final protocol in TtsProtocolType.values) {
      if (protocol.preferenceValue == value) return protocol;
    }
    return null;
  }
}

/// 厂商能力声明。能力由协议默认值 + 配置扩展推导，UI 不得直接手写 true 误标。
class TtsProviderCapabilities {
  /// 能否上传参考音克隆音色。
  final bool supportsVoiceClone;

  /// 是否有预设音色可直接填 voiceId。
  final bool supportsPresetVoices;

  /// 是否支持流式首字播放（MVP 暂不使用，仅声明）。
  final bool supportsStreaming;

  /// 是否支持语速调节。
  final bool supportsSpeed;

  /// 支持的输出格式，如 ['mp3', 'wav']。
  final List<String> supportedFormats;

  /// 单次请求文本字符上限；0 表示未限制。
  final int maxCharsPerRequest;

  /// 克隆是否为异步训练（ElevenLabs / Fish 即时模式为 false）。
  final bool requiresAsyncCloneTraining;

  const TtsProviderCapabilities({
    this.supportsVoiceClone = false,
    this.supportsPresetVoices = false,
    this.supportsStreaming = false,
    this.supportsSpeed = true,
    this.supportedFormats = const ['mp3'],
    this.maxCharsPerRequest = 0,
    this.requiresAsyncCloneTraining = false,
  });

  TtsProviderCapabilities copyWith({
    bool? supportsVoiceClone,
    bool? supportsPresetVoices,
    bool? supportsStreaming,
    bool? supportsSpeed,
    List<String>? supportedFormats,
    int? maxCharsPerRequest,
    bool? requiresAsyncCloneTraining,
  }) {
    return TtsProviderCapabilities(
      supportsVoiceClone: supportsVoiceClone ?? this.supportsVoiceClone,
      supportsPresetVoices: supportsPresetVoices ?? this.supportsPresetVoices,
      supportsStreaming: supportsStreaming ?? this.supportsStreaming,
      supportsSpeed: supportsSpeed ?? this.supportsSpeed,
      supportedFormats: supportedFormats ?? this.supportedFormats,
      maxCharsPerRequest: maxCharsPerRequest ?? this.maxCharsPerRequest,
      requiresAsyncCloneTraining:
          requiresAsyncCloneTraining ?? this.requiresAsyncCloneTraining,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'supportsVoiceClone': supportsVoiceClone,
      'supportsPresetVoices': supportsPresetVoices,
      'supportsStreaming': supportsStreaming,
      'supportsSpeed': supportsSpeed,
      'supportedFormats': supportedFormats,
      'maxCharsPerRequest': maxCharsPerRequest,
      'requiresAsyncCloneTraining': requiresAsyncCloneTraining,
    };
  }

  factory TtsProviderCapabilities.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const TtsProviderCapabilities();
    List<String> formats = const ['mp3'];
    final rawFormats = json['supportedFormats'];
    if (rawFormats is List) {
      formats = rawFormats
          .map((e) => e?.toString() ?? '')
          .where((e) => e.isNotEmpty)
          .toList();
      if (formats.isEmpty) formats = const ['mp3'];
    }
    return TtsProviderCapabilities(
      supportsVoiceClone: json['supportsVoiceClone'] == true,
      supportsPresetVoices: json['supportsPresetVoices'] == true,
      supportsStreaming: json['supportsStreaming'] == true,
      supportsSpeed: json['supportsSpeed'] != false,
      supportedFormats: formats,
      maxCharsPerRequest: (json['maxCharsPerRequest'] as num?)?.toInt() ?? 0,
      requiresAsyncCloneTraining: json['requiresAsyncCloneTraining'] == true,
    );
  }
}

/// TTS provider 配置。走代理时 [apiKey] 留空，由代理注入 Authorization。
class TtsProviderConfig {
  /// 唯一 id，如 'fish-default'。
  final String id;

  /// 展示名。
  final String name;

  final TtsProtocolType protocol;

  /// Fish 代理: http://host:8787/fish；Fish 直连: https://api.fish.audio；
  /// OpenAI: https://api.openai.com/v1。
  final String baseUrl;

  /// 's3-pro-free' | 's3-pro' | 'gpt-4o-mini-tts' ...
  final String model;

  /// 走代理时留空；直连才填（prefs 明文，沿用现有 LLM 模式）。
  final String apiKey;

  /// 可选；作为 X-Kikoflu-Token 发送（代理由此鉴权）。
  final String proxyToken;

  /// 预设音色 ID 或克隆得到的 remoteVoiceId。
  final String defaultVoiceId;

  /// 能力声明覆盖；为空时由协议默认能力 + 扩展配置推导。
  final TtsProviderCapabilities? capabilitiesOverride;

  /// 仅 openAiCompatible / customHttp 扩展用，如 '{baseUrl}/voices/clone'。
  final String cloneEndpointTemplate;

  /// multipart 字段名，默认 'voices'。
  final String cloneAudioField;

  /// 克隆响应里音色 ID 的 JSON 路径，默认 '_id'。
  final String cloneVoiceIdJsonPath;

  final Map<String, String> extraHeaders;
  final Map<String, Object?> extraBody;

  final bool enabled;

  const TtsProviderConfig({
    required this.id,
    required this.name,
    required this.protocol,
    this.baseUrl = '',
    this.model = '',
    this.apiKey = '',
    this.proxyToken = '',
    this.defaultVoiceId = '',
    this.capabilitiesOverride,
    this.cloneEndpointTemplate = '',
    this.cloneAudioField = 'voices',
    this.cloneVoiceIdJsonPath = '_id',
    this.extraHeaders = const <String, String>{},
    this.extraBody = const <String, Object?>{},
    this.enabled = true,
  });

  /// 克隆扩展三项是否都已配置齐全（OpenAI 兼容协议据此判定是否支持克隆）。
  bool get hasCloneExtension =>
      cloneEndpointTemplate.trim().isNotEmpty &&
      cloneAudioField.trim().isNotEmpty &&
      cloneVoiceIdJsonPath.trim().isNotEmpty;

  /// 由协议默认能力 + 扩展配置推导最终能力；[capabilitiesOverride] 优先。
  TtsProviderCapabilities get capabilities {
    if (capabilitiesOverride != null) return capabilitiesOverride!;
    return _defaultCapabilities();
  }

  TtsProviderCapabilities _defaultCapabilities() {
    switch (protocol) {
      case TtsProtocolType.fishAudio:
        return const TtsProviderCapabilities(
          supportsVoiceClone: true,
          supportsPresetVoices: true,
          supportsStreaming: false,
          supportsSpeed: true,
          supportedFormats: ['mp3', 'wav', 'pcm', 'opus'],
        );
      case TtsProtocolType.openAiCompatible:
        return TtsProviderCapabilities(
          supportsVoiceClone: hasCloneExtension,
          supportsPresetVoices: true,
          supportsStreaming: false,
          supportsSpeed: true,
          supportedFormats: const ['mp3', 'wav'],
        );
      case TtsProtocolType.elevenLabs:
        return const TtsProviderCapabilities(
          supportsVoiceClone: true,
          supportsPresetVoices: true,
          supportsStreaming: false,
          supportsSpeed: true,
          supportedFormats: ['mp3', 'wav', 'opus'],
          requiresAsyncCloneTraining: false,
        );
      case TtsProtocolType.miniMax:
        return const TtsProviderCapabilities(
          supportsVoiceClone: true,
          supportsPresetVoices: true,
          supportsStreaming: false,
          supportsSpeed: true,
          supportedFormats: ['mp3', 'wav'],
        );
      case TtsProtocolType.customHttp:
        return const TtsProviderCapabilities(
          supportsVoiceClone: false,
          supportsPresetVoices: false,
          supportsStreaming: false,
          supportsSpeed: true,
          supportedFormats: ['mp3'],
        );
    }
  }

  TtsProviderConfig copyWith({
    String? id,
    String? name,
    TtsProtocolType? protocol,
    String? baseUrl,
    String? model,
    String? apiKey,
    String? proxyToken,
    String? defaultVoiceId,
    TtsProviderCapabilities? capabilitiesOverride,
    String? cloneEndpointTemplate,
    String? cloneAudioField,
    String? cloneVoiceIdJsonPath,
    Map<String, String>? extraHeaders,
    Map<String, Object?>? extraBody,
    bool? enabled,
    bool clearCapabilitiesOverride = false,
  }) {
    return TtsProviderConfig(
      id: id ?? this.id,
      name: name ?? this.name,
      protocol: protocol ?? this.protocol,
      baseUrl: baseUrl ?? this.baseUrl,
      model: model ?? this.model,
      apiKey: apiKey ?? this.apiKey,
      proxyToken: proxyToken ?? this.proxyToken,
      defaultVoiceId: defaultVoiceId ?? this.defaultVoiceId,
      capabilitiesOverride: clearCapabilitiesOverride
          ? null
          : (capabilitiesOverride ?? this.capabilitiesOverride),
      cloneEndpointTemplate: cloneEndpointTemplate ?? this.cloneEndpointTemplate,
      cloneAudioField: cloneAudioField ?? this.cloneAudioField,
      cloneVoiceIdJsonPath: cloneVoiceIdJsonPath ?? this.cloneVoiceIdJsonPath,
      extraHeaders: extraHeaders ?? this.extraHeaders,
      extraBody: extraBody ?? this.extraBody,
      enabled: enabled ?? this.enabled,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'name': name,
      'protocol': protocol.preferenceValue,
      'baseUrl': baseUrl,
      'model': model,
      'apiKey': apiKey,
      'proxyToken': proxyToken,
      'defaultVoiceId': defaultVoiceId,
      'capabilitiesOverride': capabilitiesOverride?.toJson(),
      'cloneEndpointTemplate': cloneEndpointTemplate,
      'cloneAudioField': cloneAudioField,
      'cloneVoiceIdJsonPath': cloneVoiceIdJsonPath,
      'extraHeaders': extraHeaders,
      'extraBody': extraBody,
      'enabled': enabled,
    };
  }

  factory TtsProviderConfig.fromJson(Map<String, dynamic>? json) {
    if (json == null) {
      return const TtsProviderConfig(
        id: '',
        name: '',
        protocol: TtsProtocolType.customHttp,
      );
    }
    final protocol = TtsProtocolType.fromPreference(json['protocol']?.toString()) ??
        TtsProtocolType.customHttp;
    final overrideRaw = json['capabilitiesOverride'];
    TtsProviderCapabilities? override;
    if (overrideRaw is Map<String, dynamic>) {
      override = TtsProviderCapabilities.fromJson(overrideRaw);
    }
    Map<String, String> headers = const <String, String>{};
    final rawHeaders = json['extraHeaders'];
    if (rawHeaders is Map) {
      headers = rawHeaders.map(
        (k, v) => MapEntry(k.toString(), v?.toString() ?? ''),
      );
    }
    Map<String, Object?> body = const <String, Object?>{};
    final rawBody = json['extraBody'];
    if (rawBody is Map) {
      body = rawBody.map((k, v) => MapEntry(k.toString(), v));
    }
    return TtsProviderConfig(
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? '',
      protocol: protocol,
      baseUrl: json['baseUrl']?.toString() ?? '',
      model: json['model']?.toString() ?? '',
      apiKey: json['apiKey']?.toString() ?? '',
      proxyToken: json['proxyToken']?.toString() ?? '',
      defaultVoiceId: json['defaultVoiceId']?.toString() ?? '',
      capabilitiesOverride: override,
      cloneEndpointTemplate: json['cloneEndpointTemplate']?.toString() ?? '',
      cloneAudioField: json['cloneAudioField']?.toString() ?? 'voices',
      cloneVoiceIdJsonPath: json['cloneVoiceIdJsonPath']?.toString() ?? '_id',
      extraHeaders: headers,
      extraBody: body,
      enabled: json['enabled'] != false,
    );
  }
}

/// 本地音色 profile：记录克隆得到的 remoteVoiceId 与参考样本文件。
class TtsVoiceProfile {
  /// 本地 profile id。
  final String id;
  final String providerId;

  /// 远端返回的音色 ID（合成时作 reference_id / voice）。
  final String remoteVoiceId;
  final String name;

  /// 本地参考音路径（documents/voice_samples/<id>.<ext>）。
  final String samplePath;
  final String sampleHash;
  final int durationMs;
  final DateTime createdAt;
  final bool isDefault;

  /// 音色来源键：`hash:<hash>` / `fp:<指纹>` / `work:<workId>:track:<trackId>`，
  /// 用于按音频唯一标识复用已克隆音色；旧数据为空串。
  final String sourceKey;

  /// 本地音频文件内容 sha256 hex；旧数据为空串。
  final String audioFingerprint;

  const TtsVoiceProfile({
    required this.id,
    required this.providerId,
    required this.remoteVoiceId,
    required this.name,
    this.samplePath = '',
    this.sampleHash = '',
    this.durationMs = 0,
    required this.createdAt,
    this.isDefault = false,
    this.sourceKey = '',
    this.audioFingerprint = '',
  });

  TtsVoiceProfile copyWith({
    String? id,
    String? providerId,
    String? remoteVoiceId,
    String? name,
    String? samplePath,
    String? sampleHash,
    int? durationMs,
    DateTime? createdAt,
    bool? isDefault,
    String? sourceKey,
    String? audioFingerprint,
  }) {
    return TtsVoiceProfile(
      id: id ?? this.id,
      providerId: providerId ?? this.providerId,
      remoteVoiceId: remoteVoiceId ?? this.remoteVoiceId,
      name: name ?? this.name,
      samplePath: samplePath ?? this.samplePath,
      sampleHash: sampleHash ?? this.sampleHash,
      durationMs: durationMs ?? this.durationMs,
      createdAt: createdAt ?? this.createdAt,
      isDefault: isDefault ?? this.isDefault,
      sourceKey: sourceKey ?? this.sourceKey,
      audioFingerprint: audioFingerprint ?? this.audioFingerprint,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'providerId': providerId,
      'remoteVoiceId': remoteVoiceId,
      'name': name,
      'samplePath': samplePath,
      'sampleHash': sampleHash,
      'durationMs': durationMs,
      'createdAt': createdAt.millisecondsSinceEpoch,
      'isDefault': isDefault,
      'sourceKey': sourceKey,
      'audioFingerprint': audioFingerprint,
    };
  }

  factory TtsVoiceProfile.fromJson(Map<String, dynamic>? json) {
    if (json == null) {
      return TtsVoiceProfile(
        id: '',
        providerId: '',
        remoteVoiceId: '',
        name: '',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      );
    }
    final createdAtMs = (json['createdAt'] as num?)?.toInt() ?? 0;
    return TtsVoiceProfile(
      id: json['id']?.toString() ?? '',
      providerId: json['providerId']?.toString() ?? '',
      remoteVoiceId: json['remoteVoiceId']?.toString() ?? '',
      name: json['name']?.toString() ?? '',
      samplePath: json['samplePath']?.toString() ?? '',
      sampleHash: json['sampleHash']?.toString() ?? '',
      durationMs: (json['durationMs'] as num?)?.toInt() ?? 0,
      createdAt: DateTime.fromMillisecondsSinceEpoch(createdAtMs),
      isDefault: json['isDefault'] == true,
      sourceKey: json['sourceKey']?.toString() ?? '',
      audioFingerprint: json['audioFingerprint']?.toString() ?? '',
    );
  }
}

/// 一次合成请求。
class TtsSynthesisRequest {
  final String text;
  final String remoteVoiceId;
  final String format;
  final double speed;
  final String? modelOverride;

  const TtsSynthesisRequest({
    required this.text,
    required this.remoteVoiceId,
    this.format = 'mp3',
    this.speed = 1.0,
    this.modelOverride,
  });

  TtsSynthesisRequest copyWith({
    String? text,
    String? remoteVoiceId,
    String? format,
    double? speed,
    String? modelOverride,
  }) {
    return TtsSynthesisRequest(
      text: text ?? this.text,
      remoteVoiceId: remoteVoiceId ?? this.remoteVoiceId,
      format: format ?? this.format,
      speed: speed ?? this.speed,
      modelOverride: modelOverride ?? this.modelOverride,
    );
  }
}

/// 克隆成功结果。
class TtsCloneResult {
  final String remoteVoiceId;
  final Map<String, dynamic>? raw;

  const TtsCloneResult({required this.remoteVoiceId, this.raw});
}

/// TTS 业务异常。[retryable] 标记是否可重试（429 / 5xx 为 true）。
class TtsException implements Exception {
  final String message;
  final int? statusCode;
  final String? providerMessage;
  final bool retryable;

  const TtsException({
    required this.message,
    this.statusCode,
    this.providerMessage,
    this.retryable = false,
  });

  bool get isRateLimited => statusCode == 429;

  @override
  String toString() {
    final parts = <String>[
      'TtsException: $message',
      if (statusCode != null) 'statusCode=$statusCode',
      if (providerMessage != null && providerMessage!.isNotEmpty)
        'providerMessage=$providerMessage',
      'retryable=$retryable',
    ];
    return parts.join(' | ');
  }
}

/// JSON 辅助：把任意动态值安全编码为字符串（供缓存键等场景使用）。
String encodeJsonSafe(Object? value) {
  try {
    return jsonEncode(value);
  } catch (_) {
    return value?.toString() ?? '';
  }
}
