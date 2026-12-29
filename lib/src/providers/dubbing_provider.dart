import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/audio_track.dart';
import '../models/local_tts_backend.dart';
import '../models/tts_provider.dart';
import '../services/dubbing/dubbing_controller.dart';
import '../services/dubbing/dubbing_player.dart';
import '../services/dubbing/dubbing_synthesizer.dart';
import '../services/dubbing/local_pokka_engine.dart';
import '../services/dubbing/local_tts_engine.dart';
import '../services/dubbing/pokka_model_manager.dart';
import '../utils/global_keys.dart';
import 'audio_provider.dart';
import 'auto_voice_provider.dart';
import 'lyric_provider.dart';
import 'transcription_subtitle_settings_provider.dart';
import 'tts_settings_provider.dart';

/// Google Live 听写来源开启时，配音链路按「无字幕」处理，保持原声。
bool _googleLiveEnabled(Ref ref) {
  final settings = ref.read(transcriptionSubtitleSettingsProvider);
  return settings.enabled && settings.isGoogleLive;
}

/// 把真实 [DubbingSynthesizer] 适配为控制器使用的端口，便于测试替换。
class _SynthesizerAdapter implements DubbingSynthesizerPort {
  _SynthesizerAdapter(this._delegate);

  final DubbingSynthesizer _delegate;

  @override
  Future<File?> cachedFile({
    required TtsProviderConfig config,
    required String remoteVoiceId,
    required String text,
    String format = 'mp3',
    double speed = 1.0,
  }) {
    return _delegate.cachedFile(
      config: config,
      remoteVoiceId: remoteVoiceId,
      text: text,
      format: format,
      speed: speed,
    );
  }

  @override
  Future<File> synthesizeToFile({
    required TtsProviderConfig config,
    required String remoteVoiceId,
    required String text,
    String format = 'mp3',
    double speed = 1.0,
  }) {
    return _delegate.synthesizeToFile(
      config: config,
      remoteVoiceId: remoteVoiceId,
      text: text,
      format: format,
      speed: speed,
    );
  }
}

/// 配音专用播放器（第二路 just_audio 实例，旧 Fish 兼容路径使用）。
final dubbingPlayerProvider = Provider<DubbingPlayer>((ref) {
  return DubbingPlayer();
});

/// Pokka Mini 模型管理器（设置页与本地引擎共用）。
final pokkaModelManagerProvider = Provider<PokkaModelManager>((ref) {
  return PokkaModelManager();
});

/// 端内本地配音引擎（仅 Android 提供；其他平台自动回退旧路径）。
///
/// 当前版本只构造 Pokka Mini 本地引擎。
/// 引擎随设置变化重建，旧实例在 [ref.onDispose] 中释放。
final localTtsEngineProvider = Provider<LocalTtsEngine?>((ref) {
  if (!Platform.isAndroid) return null;
  final settings = ref.watch(ttsSettingsProvider);
  LocalTtsEngine? engine;
  switch (settings.localBackend) {
    case LocalTtsBackend.pokkaMini:
      engine = PokkaMiniEngine(
        modelManager: ref.watch(pokkaModelManagerProvider),
        ensureLocalAudio: defaultLocateLocalAudio,
        referenceDenoiseLevel: settings.referenceDenoiseLevel,
        referenceTrimSilence: settings.referenceTrimSilence,
        referenceProcessingOrder: settings.referenceProcessingOrder,
      );
  }
  ref.onDispose(() {
    engine?.dispose();
  });
  return engine;
});

/// 用当前曲目、字幕、进度、播放状态和设置初始化配音控制器。
///
/// 关键顺序：必须先建曲目上下文，再灌入字幕；反过来会让 `onTrackChanged`
/// 把刚灌入的字幕清空，线程重建后永远不会再收到歌词流，从而卡在
/// 「正在等待字幕加载后自动克隆音色…」。
void initializeDubbingController({
  required DubbingController controller,
  required AudioTrack? track,
  required LyricState lyricState,
  required Duration? position,
  required bool isPlaying,
  required TtsSettings settings,
  bool transcriptionOnly = false,
}) {
  controller.onTrackChanged(track?.hash ?? track?.id, track);
  if (lyricState.isLoading) {
    controller.onLyricsLoading();
  } else {
    // 此时是最终字幕状态（可能为空）：明确告知已加载完成，空字幕立即静默跳过。
    controller.onLyricsChanged(
      lyricState.displayLyrics,
      lyricState.translatedLyrics,
      settings.preferTranslatedText,
      loadCompleted: true,
      transcriptionOnly: transcriptionOnly,
    );
  }
  if (position != null) controller.onPosition(position);
  controller.onPlaying(isPlaying);
  controller.updateSettings(settings);
}

/// 配音调度控制器。订阅主播放器进度 / 状态 / 切曲 / 字幕流后驱动逐句配音。
///
/// 设置变化通过 `ref.listen` 交给控制器 `updateSettings` 刷新，不再 `watch`
/// 整个 settings，避免开关或保存设置时控制器被重建、丢失当前歌词与音色快照。
final dubbingControllerProvider =
    StateNotifierProvider<DubbingController, DubbingState>((ref) {
      final service = ref.watch(audioPlayerServiceProvider);
      final settings = ref.read(ttsSettingsProvider);
      final synthesizer = ref.watch(dubbingSynthesizerProvider);
      final localEngine = ref.watch(localTtsEngineProvider);

      late final DubbingController controller;
      controller = DubbingController(
        player: ref.watch(dubbingPlayerProvider),
        synthesizer: _SynthesizerAdapter(synthesizer),
        localEngine: localEngine,
        onFatalError: (message) {
          // 失败明确提示，并自动关闭配音开关（图标回到关闭，原声恢复）。
          final messenger = rootScaffoldMessengerKey.currentState;
          if (messenger != null) {
            messenger
              ..hideCurrentSnackBar()
              ..showSnackBar(
                SnackBar(
                  content: Text('中文配音已停止：$message'),
                  duration: const Duration(seconds: 5),
                ),
              );
          }
          try {
            ref.read(ttsSettingsProvider.notifier).setDubbingEnabled(false);
          } catch (_) {}
        },
        duckOriginalVolume: service.setDuckVolume,
        restoreOriginalVolume: service.restoreDuckVolume,
        initialSettings: settings,
      );

      // 音色列表异步加载完成后回写默认 voiceId；后续克隆 / 设默认 / 删除都会刷新。
      controller.applyProfiles(ref.read(voiceProfilesProvider));

      // 主动喂一次当前曲目、歌词、进度、播放状态；顺序必须是先曲目后字幕。
      final lyricState = ref.read(lyricControllerProvider);
      final initialTrack = ref.read(currentTrackProvider).asData?.value;
      final initialTranscriptionOnly =
          lyricState.transcriptionOnly ||
          _googleLiveEnabled(ref);
      initializeDubbingController(
        controller: controller,
        track: initialTrack,
        lyricState: lyricState,
        position: ref.read(positionProvider).asData?.value,
        isPlaying: ref.read(isPlayingProvider),
        settings: settings,
        transcriptionOnly: initialTranscriptionOnly,
      );
      var lastTrackKey = initialTrack?.hash ?? initialTrack?.id;

      ref.listen(ttsSettingsProvider, (_, next) {
        controller.updateSettings(next);
      });

      ref.listen(voiceProfilesProvider, (_, next) {
        controller.applyProfiles(next);
      });

      ref.listen<AsyncValue<Duration>>(positionProvider, (_, next) {
        next.whenData((position) {
          controller.onPosition(position);
        });
      });

      ref.listen<bool>(isPlayingProvider, (_, next) {
        controller.onPlaying(next);
      });

      ref.listen<AsyncValue<AudioTrack?>>(currentTrackProvider, (_, next) {
        next.whenData((track) {
          final trackKey = track?.hash ?? track?.id;
          final sameTrack = trackKey != null && trackKey == lastTrackKey;
          lastTrackKey = trackKey;
          controller.onTrackChanged(trackKey, track);
          // 后台未锁屏自动切曲时，配音链路不能只等 UI 上的字幕自动加载器；
          // currentTrack 事件到达后直接复用既有缓存 / 本地文件树 / 在线流程补齐字幕。
          if (!sameTrack && track != null) {
            unawaited(ensureLyricsForTrack(ref.read, track));
          }
          if (sameTrack) {
            // 同一曲目重复发射只刷新曲目对象；把当前已加载字幕再喂一次，防止控制器曾被错误清空。
            final currentLyrics = ref.read(lyricControllerProvider);
            if (!currentLyrics.isLoading) {
              controller.onLyricsChanged(
                currentLyrics.displayLyrics,
                currentLyrics.translatedLyrics,
                ref.read(ttsSettingsProvider).preferTranslatedText,
                loadCompleted: true,
                transcriptionOnly:
                    currentLyrics.transcriptionOnly || _googleLiveEnabled(ref),
              );
            }
          }
        });
      });

      ref.listen<LyricState>(lyricControllerProvider, (_, next) {
        // 切歌加载期间 LyricState.isLoading=true 会保留旧曲字幕；
        // 跳过加载中状态，等新曲字幕真正落地后再灌给配音控制器，避免用旧字幕切新音频。
        if (next.isLoading) {
          controller.onLyricsLoading();
          return;
        }
        controller.onLyricsChanged(
          next.displayLyrics,
          next.translatedLyrics,
          ref.read(ttsSettingsProvider).preferTranslatedText,
          loadCompleted: true,
          transcriptionOnly: next.transcriptionOnly || _googleLiveEnabled(ref),
        );
      });

      ref.onDispose(controller.dispose);
      return controller;
    });

/// 对外暴露的配音状态（供 UI watch）。
final dubbingStateProvider = Provider<DubbingState>((ref) {
  return ref.watch(dubbingControllerProvider);
});
