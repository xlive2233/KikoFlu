import "dart:async";

import "package:flutter_riverpod/flutter_riverpod.dart";

import "../models/audio_track.dart";
import "../services/log_service.dart";
import "../services/storage_service.dart";
import "../services/transcription/ai_subtitle_background_service.dart";
import "../services/transcription/gemini_batch_transcription_service.dart";
import "../services/translation_subtitle/translation_subtitle_service.dart";
import "auth_provider.dart";
import "lyric_provider.dart";
import "transcription_subtitle_settings_provider.dart";

/// 字幕生成流水线阶段：播放页状态卡片按此顺序展示。
enum TranslationSubtitleStage {
  idle,
  preparingAudio,
  uploadingAudio,
  transcribing,
  translating,
  saving,
  completed,
  failed,
  cancelled,
}

String translationTrackKey(AudioTrack track) => [
  track.id,
  track.hash ?? "",
  track.workId ?? "",
  track.title,
  track.sourcePath ?? "",
].join("|");

class TranslationSubtitleState {
  const TranslationSubtitleState({
    required this.busy,
    this.trackKey,
    this.trackTitle,
    this.stage = TranslationSubtitleStage.idle,
    this.message,
    this.errorMessage,
    this.cancelling = false,
    this.stepIndex = 0,
    this.cardHidden = false,
  });

  const TranslationSubtitleState.idle()
    : busy = false,
      trackKey = null,
      trackTitle = null,
      stage = TranslationSubtitleStage.idle,
      message = null,
      errorMessage = null,
      cancelling = false,
      stepIndex = 0,
      cardHidden = false;

  final bool busy;
  final String? trackKey;
  final String? trackTitle;
  final TranslationSubtitleStage stage;
  final String? message;
  final String? errorMessage;
  final bool cancelling;

  /// 当前流水线步骤索引：0 准备 1 上传 2 Gemini 3 Index 4 保存 5 完成。
  final int stepIndex;

  /// 仅控制播放页状态卡片是否收起；不影响后台任务、步骤和全局单任务锁。
  final bool cardHidden;

  bool matchesTrack(AudioTrack track) =>
      trackKey != null && trackKey == translationTrackKey(track);

  TranslationSubtitleState copyWith({
    bool? busy,
    String? trackKey,
    String? trackTitle,
    TranslationSubtitleStage? stage,
    String? message,
    String? errorMessage,
    bool? cancelling,
    int? stepIndex,
    bool? cardHidden,
  }) {
    return TranslationSubtitleState(
      busy: busy ?? this.busy,
      trackKey: trackKey ?? this.trackKey,
      trackTitle: trackTitle ?? this.trackTitle,
      stage: stage ?? this.stage,
      message: message ?? this.message,
      errorMessage: errorMessage ?? this.errorMessage,
      cancelling: cancelling ?? this.cancelling,
      stepIndex: stepIndex ?? this.stepIndex,
      cardHidden: cardHidden ?? this.cardHidden,
    );
  }
}

/// 全局单任务字幕协调器：同一时间只允许一个整批转录任务，不排队、不并发。
/// 切歌不会取消任务，状态只绑定任务发起时的曲目；完成后字幕保存到对应曲目。
class TranslationSubtitleCoordinator
    extends StateNotifier<TranslationSubtitleState> {
  TranslationSubtitleCoordinator(
    this._ref, {
    Duration successAutoHideDuration = const Duration(milliseconds: 1800),
  }) : _successAutoHideDuration = successAutoHideDuration,
       super(const TranslationSubtitleState.idle());

  final Ref _ref;
  final Duration _successAutoHideDuration;
  final AiSubtitleBackgroundService _background = AiSubtitleBackgroundService();
  final LogService _log = LogService.instance;
  int _serial = 0;
  bool _cancelRequested = false;
  Timer? _autoHideTimer;

  @override
  void dispose() {
    _autoHideTimer?.cancel();
    _cancelRequested = true;
    _serial++;
    unawaited(_background.stop());
    super.dispose();
  }

  /// 仅由播放页手动点击触发；任务进行中自动触发与手动点击都直接忽略。
  Future<void> startFor(AudioTrack track) async {
    if (state.busy) {
      _log.captureOutput(
        '[TranslationSubtitle] 任务进行中，忽略触发: title="${_safeTitle(track)}"',
      );
      return;
    }

    final settings = _ref.read(transcriptionSubtitleSettingsProvider);
    if (!settings.aiTranslationEnabled) {
      _log.captureOutput(
        '[TranslationSubtitle] AI 翻译总开关未开启，忽略触发: title="${_safeTitle(track)}"',
      );
      return;
    }
    final trackKey = translationTrackKey(track);
    if (!settings.canStartAiTranslation) {
      final missing = _missingSettingReason(settings);
      _log.captureOutput(
        '[TranslationSubtitle] 无法开始字幕: title="${_safeTitle(track)}", '
        'workId=${track.workId ?? '-'}, source=${settings.source.name}, reason=$missing',
      );
      state = TranslationSubtitleState(
        busy: false,
        trackKey: trackKey,
        trackTitle: _safeTitle(track),
        stage: TranslationSubtitleStage.failed,
        errorMessage: "无法生成字幕：$missing",
        cardHidden: false,
      );
      return;
    }

    final serial = ++_serial;
    _cancelRequested = false;
    _autoHideTimer?.cancel();
    _log.captureOutput(
      '[TranslationSubtitle] 手动开始生成字幕: title="${_safeTitle(track)}", '
      'workId=${track.workId ?? '-'}, source=${settings.source.name}, '
      'input=${track.url.startsWith("http") ? "url" : "file"}',
    );
    state = TranslationSubtitleState(
      busy: true,
      trackKey: trackKey,
      trackTitle: _safeTitle(track),
      stage: TranslationSubtitleStage.preparingAudio,
      message: "正在准备音频…",
    );

    unawaited(
      _background.start(trackTitle: _safeTitle(track), step: "正在准备音频…"),
    );
    unawaited(_generate(track, settings, serial, trackKey));
  }

  Future<void> _generate(
    AudioTrack track,
    TranscriptionSubtitleSettings settings,
    int serial,
    String trackKey,
  ) async {
    bool alive() => mounted && _serial == serial && !_cancelRequested;
    final title = _safeTitle(track);

    void applyStage(TranslationSubtitleStage stage, String message) {
      if (!alive()) return;
      state = state.copyWith(
        busy: true,
        trackKey: trackKey,
        trackTitle: title,
        stage: stage,
        message: message,
        errorMessage: null,
        stepIndex: switch (stage) {
          TranslationSubtitleStage.preparingAudio => 0,
          TranslationSubtitleStage.uploadingAudio => 1,
          TranslationSubtitleStage.transcribing => 2,
          TranslationSubtitleStage.translating => 3,
          TranslationSubtitleStage.saving => 4,
          TranslationSubtitleStage.completed => 5,
          _ => state.stepIndex,
        },
      );
      unawaited(_background.update(trackTitle: title, step: message));
    }

    TranslationSubtitleState cancelledState() => TranslationSubtitleState(
      busy: false,
      trackKey: trackKey,
      trackTitle: title,
      stage: TranslationSubtitleStage.cancelled,
      message: "已取消字幕生成",
      stepIndex: state.stepIndex,
      cardHidden: false,
    );

    try {
      final auth = _ref.read(authProvider);
      final sourceHeaders = _sourceHeaders(auth);
      final service = settings.isGoogleLive
          ? _ref.read(geminiTranscriptionServiceProvider)
          : _ref.read(translationSubtitleServiceProvider);
      final subtitle = await service.generate(
        track: track,
        settings: settings,
        sourceHeaders: sourceHeaders,
        isAlive: alive,
        onStage: (stage) {
          switch (stage) {
            case SubtitleGenerationStage.preparingAudio:
              applyStage(TranslationSubtitleStage.preparingAudio, "正在准备音频…");
              break;
            case SubtitleGenerationStage.uploadingAudio:
              applyStage(TranslationSubtitleStage.uploadingAudio, "正在上传整首音频…");
              break;
            case SubtitleGenerationStage.transcribing:
              applyStage(TranslationSubtitleStage.transcribing, "Gemini 正在听写…");
              break;
            case SubtitleGenerationStage.translating:
              applyStage(TranslationSubtitleStage.translating, "Index 正在翻译中文…");
              break;
          }
        },
      );
      if (!mounted || _serial != serial) return;
      if (subtitle == null || _cancelRequested) {
        unawaited(_background.stop());
        state = cancelledState();
        return;
      }

      applyStage(TranslationSubtitleStage.saving, "正在保存中文字幕 LRC…");
      await _ref
          .read(lyricControllerProvider.notifier)
          .applyGeneratedLyrics(track: track, subtitle: subtitle);
      if (!mounted || _serial != serial) return;
      if (_cancelRequested) {
        unawaited(_background.stop());
        state = cancelledState();
        return;
      }
      _autoHideTimer?.cancel();
      state = TranslationSubtitleState(
        busy: false,
        trackKey: trackKey,
        trackTitle: title,
        stage: TranslationSubtitleStage.completed,
        message: "中文字幕已生成并载入",
        stepIndex: 5,
        cardHidden: false,
      );
      // 成功提示短暂展示后自动收起；字幕已在上方写入歌词状态。
      _autoHideTimer = Timer(_successAutoHideDuration, () {
        if (!mounted || _serial != serial) return;
        if (state.stage != TranslationSubtitleStage.completed ||
            state.trackKey != trackKey) {
          return;
        }
        state = state.copyWith(cardHidden: true);
      });
      unawaited(_background.stop());
    } catch (error) {
      if (!mounted || _serial != serial) return;
      if (_cancelRequested) {
        unawaited(_background.stop());
        state = cancelledState();
        return;
      }
      final exception = error is TranslationSubtitleException ? error : null;
      final reason = exception?.reason ?? "字幕生成失败";
      final statusCode = exception?.statusCode;
      final detail = _safeDetail(error);
      final failedStepIndex = state.stepIndex;
      _log.captureOutput(
        '[TranslationSubtitle] 生成失败: title=$title, '
        'workId=${track.workId ?? '-'}, reason=$reason, status=${statusCode ?? '-'}, '
        'detail=$detail',
      );
      _autoHideTimer?.cancel();
      unawaited(_background.stop());
      state = TranslationSubtitleState(
        busy: false,
        trackKey: trackKey,
        trackTitle: title,
        stage: TranslationSubtitleStage.failed,
        errorMessage: _displayReason(reason, statusCode, exception?.message),
        stepIndex: failedStepIndex,
        cardHidden: false,
      );
    }
  }

  /// 仅收起播放页状态卡片；后台任务、阶段与全局单任务锁保持不变。
  void hideCard() {
    if (!mounted || state.stage == TranslationSubtitleStage.idle) return;
    if (state.cardHidden) return;
    state = state.copyWith(cardHidden: true);
  }

  /// 重新打开当前任务（或最近一次失败/取消）的播放页状态卡片，不发起新任务。
  void showCard() {
    if (!mounted || state.stage == TranslationSubtitleStage.idle) return;
    if (!state.cardHidden) return;
    state = state.copyWith(cardHidden: false);
  }

  /// 请求取消当前任务；锁在底层请求返回后才释放，避免取消后立刻并发。
  void cancelCurrent() {
    if (!state.busy || _cancelRequested) return;
    _cancelRequested = true;
    state = state.copyWith(cancelling: true, message: "正在取消…");
  }

  String _missingSettingReason(TranscriptionSubtitleSettings settings) {
    if (settings.isGoogleLive) {
      if (settings.googleApiKey.trim().isEmpty) return "Google API Key 未填写";
      if (!kGoogleTranscriptionModels.contains(settings.googleModel)) {
        return "转录模型未选择";
      }
      return "Google 连接信息不完整";
    }
    if (!settings.hasValidEndpoint) return "服务地址不完整";
    if (settings.username.trim().isEmpty) return "用户名不完整";
    if (settings.password.isEmpty) return "密码不完整";
    return "连接信息不完整";
  }

  String _displayReason(String reason, int? statusCode, [String? detail]) {
    final text = (detail ?? "").trim();
    switch (reason) {
      case "认证失败":
        return text.isEmpty ? "认证失败，请检查凭据" : "认证失败：$text";
      case "额度不足":
        return text.isEmpty ? "调用额度不足，请稍后再试" : "调用额度不足：$text";
      case "服务端错误":
        return statusCode == null ? "字幕服务错误" : "字幕服务错误（HTTP $statusCode）";
      case "任务失败":
        return "字幕任务失败";
      case "超时":
        return "字幕生成超时";
      case "解析失败":
        return text.isEmpty ? "未生成可用字幕" : "解析失败：$text";
      case "翻译失败":
        return text.isEmpty ? "字幕翻译失败" : "字幕翻译失败：$text";
      case "网络连接失败":
      case "连接失败":
        return "网络连接失败，请检查服务地址";
      case "音频不可用":
        return text.isEmpty ? "音频不可用" : "音频不可用：$text";
      case "音频过长":
        return text.isEmpty ? "音频过长，请拆分后再试" : text;
      case "文件过大":
        return "音频文件过大，无法提交";
      case "配置不完整":
        return text.isEmpty ? "配置不完整" : "配置不完整：$text";
      default:
        return text.isEmpty ? "字幕生成失败" : "字幕生成失败：$text";
    }
  }

  String _safeTitle(AudioTrack track) =>
      track.title.trim().replaceAll(RegExp(r'[\r\n"]'), ' ');

  String _safeDetail(Object error) {
    final detail = error is TranslationSubtitleException
        ? (error.message ?? error.reason)
        : error.toString();
    final text = detail.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return "-";
    return text.length > 300 ? "${text.substring(0, 300)}…" : text;
  }

  Map<String, String> _sourceHeaders(AuthState auth) {
    final headers = <String, String>{};
    final token = auth.token?.trim() ?? "";
    if (token.isNotEmpty) headers["Authorization"] = "Bearer $token";
    try {
      headers.addAll(StorageService.serverCookieHeaders);
    } catch (_) {
      // 测试或未完成本地存储初始化时，缺少 Cookie 不阻断字幕生成。
    }
    return headers;
  }
}

final translationSubtitleCoordinatorProvider =
    StateNotifierProvider<
      TranslationSubtitleCoordinator,
      TranslationSubtitleState
    >((ref) => TranslationSubtitleCoordinator(ref));
