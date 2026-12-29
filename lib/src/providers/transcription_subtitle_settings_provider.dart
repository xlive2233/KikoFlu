// 无字幕自动听写/翻译字幕的本地配置。所有敏感地址与凭据只保存在本机，
// 不写入日志、文档或 Release 说明；测试仅使用假地址与 mock。
import "dart:convert";

import "package:flutter_riverpod/flutter_riverpod.dart";
import "package:shared_preferences/shared_preferences.dart";

/// 字幕来源：自建听写服务（听写 + 翻译）或 Google AI Studio Live（Gemini 听写 + App 内 Index 翻译）。
enum TranscriptionSubtitleSource {
  selfHosted,
  googleLive,
}

/// 允许选择的 Google Live 转录模型。
/// 官方当前推荐且免费层可用的模型为 gemini-transcribe-live-1；
/// 上一代 gemini-3.5-transcribe-live 已按官方 pricing 建议不再提供，避免误选。
const List<String> kGoogleTranscriptionModels = <String>[
  "gemini-transcribe-live-1",
];

const String _defaultGoogleModel = "gemini-transcribe-live-1";

TranscriptionSubtitleSource _sourceFromJson(Object? raw) {
  return raw?.toString() == "googleLive"
      ? TranscriptionSubtitleSource.googleLive
      : TranscriptionSubtitleSource.selfHosted;
}

class TranscriptionSubtitleSettings {
  final bool enabled;
  final TranscriptionSubtitleSource source;
  final String baseUrl;
  final String username;
  final String password;
  final String sourceLang;
  final String targetLang;
  final String googleApiKey;
  final String googleModel;

  const TranscriptionSubtitleSettings({
    this.enabled = false,
    this.source = TranscriptionSubtitleSource.selfHosted,
    this.baseUrl = "",
    this.username = "",
    this.password = "",
    this.sourceLang = "ja",
    this.targetLang = "zh-cn",
    this.googleApiKey = "",
    this.googleModel = _defaultGoogleModel,
  });

  String get normalizedBaseUrl => baseUrl.trim().replaceAll(RegExp(r"/+$"), "");

  bool get hasValidEndpoint =>
      normalizedBaseUrl.startsWith("http://") ||
      normalizedBaseUrl.startsWith("https://");

  bool get isGoogleLive => source == TranscriptionSubtitleSource.googleLive;

  /// 开关开启后按来源分支校验：
  /// - 自建：地址、用户名、密码均需填写；
  /// - Google：API Key 非空且模型在允许列表内。
  bool get canSubmit {
    if (!enabled) return false;
    switch (source) {
      case TranscriptionSubtitleSource.selfHosted:
        return hasValidEndpoint &&
            username.trim().isNotEmpty &&
            password.isNotEmpty;
      case TranscriptionSubtitleSource.googleLive:
        return googleApiKey.trim().isNotEmpty &&
            kGoogleTranscriptionModels.contains(googleModel);
    }
  }

  TranscriptionSubtitleSettings copyWith({
    bool? enabled,
    TranscriptionSubtitleSource? source,
    String? baseUrl,
    String? username,
    String? password,
    String? sourceLang,
    String? targetLang,
    String? googleApiKey,
    String? googleModel,
  }) {
    return TranscriptionSubtitleSettings(
      enabled: enabled ?? this.enabled,
      source: source ?? this.source,
      baseUrl: baseUrl ?? this.baseUrl,
      username: username ?? this.username,
      password: password ?? this.password,
      sourceLang: sourceLang ?? this.sourceLang,
      targetLang: targetLang ?? this.targetLang,
      googleApiKey: googleApiKey ?? this.googleApiKey,
      googleModel: googleModel ?? this.googleModel,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      "enabled": enabled,
      "source": source.name,
      "baseUrl": baseUrl.trim(),
      "username": username.trim(),
      "password": password,
      "sourceLang": sourceLang,
      "targetLang": targetLang,
      "googleApiKey": googleApiKey,
      "googleModel": googleModel,
    };
  }

  factory TranscriptionSubtitleSettings.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const TranscriptionSubtitleSettings();
    final model = json["googleModel"]?.toString() ?? _defaultGoogleModel;
    return TranscriptionSubtitleSettings(
      enabled: json["enabled"] == true,
      source: _sourceFromJson(json["source"]),
      baseUrl: json["baseUrl"]?.toString() ?? "",
      username: json["username"]?.toString() ?? "",
      password: json["password"]?.toString() ?? "",
      sourceLang: json["sourceLang"]?.toString() ?? "ja",
      targetLang: json["targetLang"]?.toString() ?? "zh-cn",
      googleApiKey: json["googleApiKey"]?.toString() ?? "",
      googleModel: kGoogleTranscriptionModels.contains(model)
          ? model
          : _defaultGoogleModel,
    );
  }
}

class TranscriptionSubtitleSettingsNotifier
    extends StateNotifier<TranscriptionSubtitleSettings> {
  static const String preferenceKey = "transcription_subtitle_settings_v1";

  TranscriptionSubtitleSettingsNotifier({SharedPreferences? prefs})
      : _prefs = prefs,
        super(const TranscriptionSubtitleSettings()) {
    _load();
  }

  final SharedPreferences? _prefs;

  Future<SharedPreferences> _getPrefs() async =>
      _prefs ?? await SharedPreferences.getInstance();

  Future<void> _load() async {
    try {
      final prefs = await _getPrefs();
      final raw = prefs.getString(preferenceKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, Object?>) {
        state = TranscriptionSubtitleSettings.fromJson(decoded);
      }
    } catch (_) {
      // 损坏配置回退默认，不抛出到设置页。
    }
  }

  Future<void> _persist(TranscriptionSubtitleSettings settings) async {
    state = settings;
    try {
      final prefs = await _getPrefs();
      await prefs.setString(preferenceKey, jsonEncode(settings.toJson()));
    } catch (_) {
      // 本机写入失败时保留内存状态，沿用现有设置容错风格。
    }
  }

  Future<void> setEnabled(bool enabled) =>
      _persist(state.copyWith(enabled: enabled));

  Future<void> setSource(TranscriptionSubtitleSource source) =>
      _persist(state.copyWith(source: source));

  Future<void> updateConnection({
    String? baseUrl,
    String? username,
    String? password,
  }) {
    return _persist(state.copyWith(
      baseUrl: baseUrl,
      username: username,
      password: password,
    ));
  }

  Future<void> updateGoogle({String? apiKey, String? googleModel}) {
    return _persist(state.copyWith(
      googleApiKey: apiKey,
      googleModel: googleModel,
    ));
  }

  Future<void> setLanguages({String? sourceLang, String? targetLang}) {
    return _persist(state.copyWith(
      sourceLang: sourceLang,
      targetLang: targetLang,
    ));
  }

  Future<void> resetDefaults() =>
      _persist(const TranscriptionSubtitleSettings());
}

final transcriptionSubtitleSettingsProvider = StateNotifierProvider<
    TranscriptionSubtitleSettingsNotifier,
    TranscriptionSubtitleSettings>((ref) {
  return TranscriptionSubtitleSettingsNotifier();
});
