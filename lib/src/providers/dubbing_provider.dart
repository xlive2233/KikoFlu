import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/audio_track.dart';
import '../models/tts_provider.dart';
import '../services/dubbing/dubbing_controller.dart';
import '../services/dubbing/dubbing_player.dart';
import '../services/dubbing/dubbing_synthesizer.dart';
import 'audio_provider.dart';
import 'lyric_provider.dart';
import 'tts_settings_provider.dart';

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

/// 配音专用播放器（第二路 just_audio 实例）。
final dubbingPlayerProvider = Provider<DubbingPlayer>((ref) {
  return DubbingPlayer();
});

/// 配音调度控制器。订阅主播放器进度 / 状态 / 切曲 / 字幕流后驱动逐句配音。
final dubbingControllerProvider =
    StateNotifierProvider<DubbingController, DubbingState>((ref) {
  final service = ref.watch(audioPlayerServiceProvider);
  final settings = ref.watch(ttsSettingsProvider);
  final synthesizer = ref.watch(dubbingSynthesizerProvider);
  final store = ref.watch(voiceProfileStoreProvider);

  final controller = DubbingController(
    player: ref.watch(dubbingPlayerProvider),
    synthesizer: _SynthesizerAdapter(synthesizer),
    duckOriginalVolume: service.setDuckVolume,
    restoreOriginalVolume: service.restoreDuckVolume,
    initialSettings: settings,
  );

  // 异步解析默认音色对应的远端 voiceId；加载完成后回写控制器快照。
  store.loadAll().then((profiles) {
    TtsVoiceProfile? profile;
    for (final p in profiles) {
      if (p.isDefault) {
        profile = p;
        break;
      }
    }
    if (profile == null && settings.defaultVoiceProfileId != null) {
      for (final p in profiles) {
        if (p.id == settings.defaultVoiceProfileId) {
          profile = p;
          break;
        }
      }
    }
    controller.updateSettings(settings, remoteVoiceId: profile?.remoteVoiceId);
  }).catchError((_) {
    // 音色列表读取失败不阻塞配音调度；控制器保持无音色状态，等待后续刷新。
  });

  ref.listen<AsyncValue<Duration>>(positionProvider, (_, next) {
    next.whenData(controller.onPosition);
  });

  ref.listen<bool>(isPlayingProvider, (_, next) {
    controller.onPlaying(next);
  });

  ref.listen<AsyncValue<AudioTrack?>>(currentTrackProvider, (_, next) {
    next.whenData((track) {
      controller.onTrackChanged(track?.hash ?? track?.id);
    });
  });

  ref.listen<LyricState>(lyricControllerProvider, (_, next) {
    controller.onLyricsChanged(
      next.displayLyrics,
      next.translatedLyrics,
      settings.preferTranslatedText,
    );
  });

  ref.onDispose(controller.dispose);
  return controller;
});

/// 对外暴露的配音状态（供 UI watch）。
final dubbingStateProvider = Provider<DubbingState>((ref) {
  return ref.watch(dubbingControllerProvider);
});
