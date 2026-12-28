import "dart:async";

import "package:flutter_riverpod/flutter_riverpod.dart";

import "../models/audio_track.dart";
import "../services/storage_service.dart";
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
  });

  const TranslationSubtitleState.idle()
      : busy = false,
        message = null,
        trackId = null;

  final bool busy;
  final String? message;
  final String? trackId;
}

class TranslationSubtitleCoordinator extends StateNotifier<TranslationSubtitleState> {
  TranslationSubtitleCoordinator(this._ref) : super(const TranslationSubtitleState.idle()) {
    _ref.listen(
      currentTrackProvider,
      (previous, next) => cancelForTrack(next.value),
    );
  }

  final Ref _ref;
  String? _activeTrackKey;
  int _serial = 0;

  Future<void> startFor(AudioTrack track) async {
    final settings = _ref.read(transcriptionSubtitleSettingsProvider);
    if (!settings.canSubmit) {
      state = const TranslationSubtitleState.idle();
      return;
    }

    final trackKey = _trackKey(track);
    if (_activeTrackKey == trackKey && state.busy) return;

    final serial = ++_serial;
    _activeTrackKey = trackKey;
    state = TranslationSubtitleState(
      busy: true,
      message: "正在生成字幕：听写/翻译中",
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
      final service = _ref.read(translationSubtitleServiceProvider);
      final subtitle = await service.generate(
        track: track,
        settings: settings,
        sourceHeaders: sourceHeaders,
        isAlive: alive,
      );
      if (!alive() || subtitle == null) {
        state = const TranslationSubtitleState.idle();
        return;
      }
      await _ref.read(lyricControllerProvider.notifier).applyGeneratedLyrics(
        track: track,
        subtitle: subtitle,
      );
      state = const TranslationSubtitleState.idle();
    } catch (_) {
      state = const TranslationSubtitleState.idle();
    }
  }

  void cancelForTrack(AudioTrack? track) {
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
