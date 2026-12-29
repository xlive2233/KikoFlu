// AI 整批翻译字幕的本地配置（仅播放页手动触发，不自动运行）。所有敏感地址与凭据只保存在本机，
// 不写入日志、文档或 Release 说明；测试仅使用假地址与 mock。
import "dart:convert";

import "package:flutter_riverpod/flutter_riverpod.dart";
import "package:shared_preferences/shared_preferences.dart";

/// 字幕来源：自建听写服务（听写 + 翻译）或 Google AI Studio 整批转录（Gemini 整批听写 + App 内 Index 翻译）。
enum TranscriptionSubtitleSource { selfHosted, googleLive }

/// 允许选择的 Google 整批转录模型：仅保留官方推荐且免费层额度更高的
/// gemini-transcribe-1（Interactions API + Files API，带 word_info 时间戳）。
const List<String> kGoogleTranscriptionModels = <String>["gemini-transcribe-1"];

const String _defaultGoogleModel = "gemini-transcribe-1";

/// 当前可用的 AI 字幕翻译工作流。工作流列表做成注册表，后续新增工作流只需追加条目。
class SubtitleTranslationWorkflow {
  const SubtitleTranslationWorkflow({
    required this.id,
    required this.name,
    required this.description,
    required this.source,
  });

  final String id;
  final String name;
  final String description;
  final TranscriptionSubtitleSource source;
}

const String kDefaultSubtitleWorkflowId = "gemini_batch_index_zh";

const List<SubtitleTranslationWorkflow> kSubtitleTranslationWorkflows =
    <SubtitleTranslationWorkflow>[
      SubtitleTranslationWorkflow(
        id: kDefaultSubtitleWorkflowId,
        name: "Gemini 整批转录 + Index 中文翻译",
        description: "整首音频上传 Gemini 整批转录，按词级时间轴断句，再在 App 内用 Index 翻译为纯中文 LRC",
        source: TranscriptionSubtitleSource.googleLive,
      ),
    ];

SubtitleTranslationWorkflow _resolveWorkflow(String? id) {
  for (final workflow in kSubtitleTranslationWorkflows) {
    if (workflow.id == id) return workflow;
  }
  return kSubtitleTranslationWorkflows.first;
}

TranscriptionSubtitleSource _sourceFromJson(Object? raw) {
  return raw?.toString() == "googleLive"
      ? TranscriptionSubtitleSource.googleLive
      : TranscriptionSubtitleSource.selfHosted;
}

class TranscriptionSubtitleSettings {
  final TranscriptionSubtitleSource source;
  final String baseUrl;
  final String username;
  final String password;
  final String sourceLang;
  final String targetLang;
  final String googleApiKey;
  final String googleModel;

  /// AI 翻译总开关：默认关闭；关闭时播放页不显示入口，也不能发起任何 AI 翻译请求。
  final bool aiTranslationEnabled;

  /// 当前工作流 ID；从注册表选择，默认 Gemini 整批转录 + Index 中文翻译。
  final String workflowId;

  const TranscriptionSubtitleSettings({
    this.source = TranscriptionSubtitleSource.selfHosted,
    this.baseUrl = "",
    this.username = "",
    this.password = "",
    this.sourceLang = "ja",
    this.targetLang = "zh-cn",
    this.googleApiKey = "",
    this.googleModel = _defaultGoogleModel,
    this.aiTranslationEnabled = false,
    this.workflowId = kDefaultSubtitleWorkflowId,
  });

  SubtitleTranslationWorkflow get workflow => _resolveWorkflow(workflowId);

  String get normalizedBaseUrl => baseUrl.trim().replaceAll(RegExp(r"/+$"), "");

  bool get hasValidEndpoint =>
      normalizedBaseUrl.startsWith("http://") ||
      normalizedBaseUrl.startsWith("https://");

  bool get isGoogleLive =>
      workflow.source == TranscriptionSubtitleSource.googleLive;

  /// 手动点击时按来源分支校验：
  /// - 自建：地址、用户名、密码均需填写；
  /// - Google：API Key 非空且模型在允许列表内。
  bool get canSubmit {
    switch (_resolveWorkflow(workflowId).source) {
      case TranscriptionSubtitleSource.selfHosted:
        return hasValidEndpoint &&
            username.trim().isNotEmpty &&
            password.isNotEmpty;
      case TranscriptionSubtitleSource.googleLive:
        return googleApiKey.trim().isNotEmpty &&
            kGoogleTranscriptionModels.contains(googleModel);
    }
  }

  /// 只有总开关开启、已选择可用工作流且连接配置完整时，才允许手动发起 AI 翻译。
  bool get canStartAiTranslation =>
      aiTranslationEnabled &&
      kSubtitleTranslationWorkflows.any((item) => item.id == workflowId) &&
      canSubmit;

  TranscriptionSubtitleSettings copyWith({
    TranscriptionSubtitleSource? source,
    String? baseUrl,
    String? username,
    String? password,
    String? sourceLang,
    String? targetLang,
    String? googleApiKey,
    String? googleModel,
    bool? aiTranslationEnabled,
    String? workflowId,
  }) {
    return TranscriptionSubtitleSettings(
      source: source ?? this.source,
      baseUrl: baseUrl ?? this.baseUrl,
      username: username ?? this.username,
      password: password ?? this.password,
      sourceLang: sourceLang ?? this.sourceLang,
      targetLang: targetLang ?? this.targetLang,
      googleApiKey: googleApiKey ?? this.googleApiKey,
      googleModel: googleModel ?? this.googleModel,
      aiTranslationEnabled: aiTranslationEnabled ?? this.aiTranslationEnabled,
      workflowId: workflowId ?? this.workflowId,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      "source": source.name,
      "baseUrl": baseUrl.trim(),
      "username": username.trim(),
      "password": password,
      "sourceLang": sourceLang,
      "targetLang": targetLang,
      "googleApiKey": googleApiKey,
      "googleModel": googleModel,
      "aiTranslationEnabled": aiTranslationEnabled,
      "workflowId": workflowId,
    };
  }

  factory TranscriptionSubtitleSettings.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const TranscriptionSubtitleSettings();
    final model = json["googleModel"]?.toString() ?? _defaultGoogleModel;
    return TranscriptionSubtitleSettings(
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
      aiTranslationEnabled: json["aiTranslationEnabled"] == true,
      workflowId: _resolveWorkflow(json["workflowId"]?.toString()).id,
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

  Future<void> setSource(TranscriptionSubtitleSource source) =>
      _persist(state.copyWith(source: source));

  Future<void> updateConnection({
    String? baseUrl,
    String? username,
    String? password,
  }) {
    return _persist(
      state.copyWith(baseUrl: baseUrl, username: username, password: password),
    );
  }

  Future<void> updateGoogle({String? apiKey, String? googleModel}) {
    return _persist(
      state.copyWith(googleApiKey: apiKey, googleModel: googleModel),
    );
  }

  Future<void> setLanguages({String? sourceLang, String? targetLang}) {
    return _persist(
      state.copyWith(sourceLang: sourceLang, targetLang: targetLang),
    );
  }

  /// 开启/关闭 AI 翻译总开关；开启时同步当前工作流对应的来源，默认关闭。
  Future<void> setAiTranslationEnabled(bool enabled) {
    final workflow = state.workflow;
    return _persist(
      state.copyWith(
        aiTranslationEnabled: enabled,
        workflowId: workflow.id,
        source: enabled ? workflow.source : state.source,
      ),
    );
  }

  /// 选择工作流；只接受注册表中存在的 ID，并同步该工作流对应的来源。
  Future<void> setWorkflow(String id) {
    final workflow = _resolveWorkflow(id);
    if (!kSubtitleTranslationWorkflows.any((item) => item.id == id)) {
      return Future<void>.value();
    }
    return _persist(
      state.copyWith(workflowId: workflow.id, source: workflow.source),
    );
  }

  Future<void> resetDefaults() =>
      _persist(const TranscriptionSubtitleSettings());
}

final transcriptionSubtitleSettingsProvider =
    StateNotifierProvider<
      TranscriptionSubtitleSettingsNotifier,
      TranscriptionSubtitleSettings
    >((ref) {
      return TranscriptionSubtitleSettingsNotifier();
    });
