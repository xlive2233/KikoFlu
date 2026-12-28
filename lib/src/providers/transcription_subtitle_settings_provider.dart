// 无字幕自动听写/翻译字幕的本地配置。所有敏感地址与凭据只保存在本机，
// 不写入日志、文档或 Release 说明；测试仅使用假地址与 mock。
import "dart:convert";

import "package:flutter_riverpod/flutter_riverpod.dart";
import "package:shared_preferences/shared_preferences.dart";

class TranscriptionSubtitleSettings {
  final bool enabled;
  final String baseUrl;
  final String username;
  final String password;
  final String sourceLang;
  final String targetLang;

  const TranscriptionSubtitleSettings({
    this.enabled = false,
    this.baseUrl = "",
    this.username = "",
    this.password = "",
    this.sourceLang = "ja",
    this.targetLang = "zh-cn",
  });

  String get normalizedBaseUrl => baseUrl.trim().replaceAll(RegExp(r"/+$"), "");

  bool get hasValidEndpoint =>
      normalizedBaseUrl.startsWith("http://") ||
      normalizedBaseUrl.startsWith("https://");

  /// 开关开启且地址、用户名、密码均已填写后才允许提交任务。
  bool get canSubmit =>
      enabled && hasValidEndpoint && username.trim().isNotEmpty && password.isNotEmpty;

  TranscriptionSubtitleSettings copyWith({
    bool? enabled,
    String? baseUrl,
    String? username,
    String? password,
    String? sourceLang,
    String? targetLang,
  }) {
    return TranscriptionSubtitleSettings(
      enabled: enabled ?? this.enabled,
      baseUrl: baseUrl ?? this.baseUrl,
      username: username ?? this.username,
      password: password ?? this.password,
      sourceLang: sourceLang ?? this.sourceLang,
      targetLang: targetLang ?? this.targetLang,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      "enabled": enabled,
      "baseUrl": baseUrl.trim(),
      "username": username.trim(),
      "password": password,
      "sourceLang": sourceLang,
      "targetLang": targetLang,
    };
  }

  factory TranscriptionSubtitleSettings.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const TranscriptionSubtitleSettings();
    return TranscriptionSubtitleSettings(
      enabled: json["enabled"] == true,
      baseUrl: json["baseUrl"]?.toString() ?? "",
      username: json["username"]?.toString() ?? "",
      password: json["password"]?.toString() ?? "",
      sourceLang: json["sourceLang"]?.toString() ?? "ja",
      targetLang: json["targetLang"]?.toString() ?? "zh-cn",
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
