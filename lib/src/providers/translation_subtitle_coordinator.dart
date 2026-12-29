import "dart:async";

import "package:flutter_riverpod/flutter_riverpod.dart";

import "../models/audio_track.dart";
import "../services/log_service.dart";
import "../services/storage_service.dart";
import "../services/transcription/gemini_live_transcription_service.dart";
import "../services/translation_subtitle/translation_subtitle_service.dart";
import "audio_provider.dart";
import "auth_provider.dart";
import "lyric_provider.dart";
import "transcription_subtitle_settings_provider.dart";

class TranslationSubtitleState {
  const TranslationSubtitleState({
    required this.busy,
    this.message,
    this.trackId,
    this.errorMessage,
  });

  const TranslationSubtitleState.idle()
      : busy = false,
        message = null,
        trackId = null,
        errorMessage = null;

  final bool busy;
  final String? message;
  final String? trackId;
  final String? errorMessage;
}

class TranslationSubtitleCoordinator extends StateNotifier<TranslationSubtitleState> {
  TranslationSubtitleCoordinator(this._ref) : super(const TranslationSubtitleState.idle()) {
    _ref.listen(
      currentTrackProvider,
      (previous, next) => cancelForTrack(next.value),
    );
  }

  final Ref _ref;
  final LogService _log = LogService.instance;
  String? _activeTrackKey;
  int _serial = 0;
  Timer? _errorTimer;

  @override
  void dispose() {
    _errorTimer?.cancel();
    super.dispose();
  }

  Future<void> startFor(AudioTrack track) async {
    final settings = _ref.read(transcriptionSubtitleSettingsProvider);
    if (!settings.canSubmit) {
      final missing = _missingSettingReason(settings);
      _log.captureOutput(
        '[TranslationSubtitle] 自动字幕未启动: title="${_safeTitle(track)}", '
        'workId=${track.workId ?? '-'}, source=${settings.source.name}, reason=$missing',
      );
      state = TranslationSubtitleState(
        busy: false,
        message: null,
        trackId: track.id,
        errorMessage: "自动字幕未启动：$missing",
      );
      _scheduleErrorClear();
      return;
    }

    final trackKey = _trackKey(track);
    if (_activeTrackKey == trackKey && state.busy) return;

    _errorTimer?.cancel();
    final serial = ++_serial;
    _activeTrackKey = trackKey;
    _log.captureOutput(
      '[TranslationSubtitle] 开始生成字幕: title="${_safeTitle(track)}", '
      'workId=${track.workId ?? '-'}, source=${settings.source.name}, '
      'input=${track.url.startsWith("http") ? "url" : "file"}',
    );
    state = TranslationSubtitleState(
      busy: true,
      message: "正在生成字幕：听写/翻译中…",
      trackId: track.id,
    );

    unawaited(_generate(track, settings, serial, trackKey));
  }

  Future<void> _generate(
    AudioTrack track,
    TranscriptionSubtitleSettings settings,
    int serial,
    String trackKey,
  ) async {
    bool alive() => mounted && _serial == serial && _activeTrackKey == trackKey;

    try {
      final auth = _ref.read(authProvider);
      final sourceHeaders = _sourceHeaders(auth);
      final service = settings.isGoogleLive
          ? _ref.read(geminiLiveTranscriptionServiceProvider)
          : _ref.read(translationSubtitleServiceProvider);
      final subtitle = await service.generate(
        track: track,
        settings: settings,
        sourceHeaders: sourceHeaders,
        isAlive: alive,
      );
      if (!alive() || subtitle == null) {
        _errorTimer?.cancel();
        state = const TranslationSubtitleState.idle();
        return;
      }
      await _ref.read(lyricControllerProvider.notifier).applyGeneratedLyrics(
        track: track,
        subtitle: subtitle,
      );
      _errorTimer?.cancel();
      state = const TranslationSubtitleState.idle();
    } catch (error) {
      final exception = error is TranslationSubtitleException ? error : null;
      final reason = exception?.reason ?? "字幕生成失败";
      final statusCode = exception?.statusCode;
      final detail = _safeDetail(error);
      _log.captureOutput(
        '[TranslationSubtitle] 生成失败: title="${_safeTitle(track)}", '
        'workId=${track.workId ?? '-'}, reason=$reason, status=${statusCode ?? '-'}, '
        'detail=$detail',
      );
      state = TranslationSubtitleState(
        busy: false,
        message: null,
        trackId: track.id,
        errorMessage: _displayReason(reason, statusCode, exception?.message),
      );
      _scheduleErrorClear();
    }
  }

  void cancelForTrack(AudioTrack? track) {
    _errorTimer?.cancel();
    if (track == null) {
      _serial++;
      _activeTrackKey = null;
      state = const TranslationSubtitleState.idle();
      return;
    }
    if (_trackKey(track) != _activeTrackKey) {
      _serial++;
      _activeTrackKey = null;
      state = const TranslationSubtitleState.idle();
    }
  }

  void _scheduleErrorClear() {
    _errorTimer?.cancel();
    _errorTimer = Timer(const Duration(seconds: 5), () {
      if (!mounted) return;
      state = TranslationSubtitleState(
        busy: false,
        message: null,
        trackId: state.trackId,
        errorMessage: null,
      );
    });
  }

  String _missingSettingReason(TranscriptionSubtitleSettings settings) {
    if (!settings.enabled) return "开关未开启";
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
    switch (reason) {
      case "认证失败":
        return "认证失败，请检查用户名或密码";
      case "服务端错误":
        return statusCode == null ? "字幕服务错误" : "字幕服务错误（HTTP $statusCode）";
      case "任务失败":
        return "字幕任务失败";
      case "超时":
        return "字幕生成超时";
      case "解析失败":
        return "未生成可用字幕";
      case "翻译失败":
        final text = (detail ?? "").trim();
        return text.isEmpty ? "字幕翻译失败" : "字幕翻译失败：$text";
      case "网络连接失败":
        return "网络连接失败，请检查服务地址";
      case "音频不可用":
        return "本地音频文件不可用";
      case "文件过大":
        return "音频文件过大，无法自动提交";
      default:
        return "字幕生成失败";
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

  String _trackKey(AudioTrack track) => [
    track.id,
    track.hash ?? "",
    track.workId ?? "",
    track.title,
    track.sourcePath ?? "",
  ].join("|");
}

final translationSubtitleCoordinatorProvider =
    StateNotifierProvider<TranslationSubtitleCoordinator, TranslationSubtitleState>(
  (ref) => TranslationSubtitleCoordinator(ref),
);
