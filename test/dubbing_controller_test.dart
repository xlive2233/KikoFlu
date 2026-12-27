import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/models/tts_provider.dart';
import 'package:kikoeru_flutter/src/providers/tts_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_controller.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_player.dart';

class _FakePlayer implements DubbingAudioPort {
  File? playedFile;
  int stopCalls = 0;
  int pauseCalls = 0;

  @override
  Future<void> playFile(File file, {double volume = 1.0}) async {
    playedFile = file;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> pause() async {
    pauseCalls++;
  }
}

class _FakeSynthesizer implements DubbingSynthesizerPort {
  File? cached;
  File? synthesized;
  int cachedCalls = 0;
  int synthCalls = 0;
  final List<String> requestedTexts = [];

  @override
  Future<File?> cachedFile({
    required TtsProviderConfig config,
    required String remoteVoiceId,
    required String text,
    String format = 'mp3',
    double speed = 1.0,
  }) async {
    cachedCalls++;
    return cached;
  }

  @override
  Future<File> synthesizeToFile({
    required TtsProviderConfig config,
    required String remoteVoiceId,
    required String text,
    String format = 'mp3',
    double speed = 1.0,
  }) async {
    synthCalls++;
    requestedTexts.add(text);
    return synthesized!;
  }
}

LyricLine _line(String text, int startMs, int endMs) => LyricLine(
      text: text,
      startTime: Duration(milliseconds: startMs),
      endTime: Duration(milliseconds: endMs),
    );

TtsSettings _settings({bool enabled = true}) => TtsSettings(
      dubbingEnabled: enabled,
      activeProviderId: 'p1',
      providers: const [
        TtsProviderConfig(
          id: 'p1',
          name: 'Fish Audio',
          protocol: TtsProtocolType.fishAudio,
        ),
      ],
      duckVolume: 0.25,
      preferTranslatedText: true,
    );

void main() {
  testWidgets('缓存命中：进入句播放片段并压低原声，句尾停止并恢复', (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();
    synthesizer.cached = File('/tmp/cached.mp3');
    final duckValues = <double>[];
    var restoreCalls = 0;

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: duckValues.add,
      restoreOriginalVolume: () => restoreCalls++,
    );
    controller.updateSettings(_settings(), remoteVoiceId: 'voice-1');
    controller.onLyricsChanged(
      [_line('第一句', 0, 4000), _line('第二句', 4000, 8000)],
      null,
      true,
    );

    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    expect(player.playedFile, isNotNull);
    expect(duckValues, contains(0.25));
    expect(controller.state.status, DubbingStatus.playing);

    // 句尾：离开第一句，停止片段并恢复原声。
    controller.onPosition(const Duration(milliseconds: 5000));
    await tester.pump();
    expect(player.stopCalls, greaterThan(0));
    expect(restoreCalls, greaterThan(0));
  });

  testWidgets('未命中缓存：异步合成完成后播放合成文件', (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();
    synthesizer.cached = null;
    synthesizer.synthesized = File('/tmp/synth.mp3');

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () {},
    );
    controller.updateSettings(_settings(), remoteVoiceId: 'voice-1');
    controller.onLyricsChanged([_line('合成句', 0, 4000)], null, true);

    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    expect(synthesizer.synthCalls, 1);
    expect(player.playedFile?.path, '/tmp/synth.mp3');
    expect(controller.state.status, DubbingStatus.playing);
  });

  testWidgets('暂停：停止片段并恢复原声', (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();
    synthesizer.cached = File('/tmp/cached.mp3');
    var restoreCalls = 0;

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () => restoreCalls++,
    );
    controller.updateSettings(_settings(), remoteVoiceId: 'voice-1');
    controller.onLyricsChanged([_line('暂停句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    controller.onPlaying(false);
    await tester.pump();
    expect(player.stopCalls, greaterThan(0));
    expect(restoreCalls, greaterThan(0));
  });

  testWidgets('切曲：停止片段、恢复原声并清空字幕状态', (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();
    synthesizer.cached = File('/tmp/cached.mp3');
    var restoreCalls = 0;

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () => restoreCalls++,
    );
    controller.updateSettings(_settings(), remoteVoiceId: 'voice-1');
    controller.onLyricsChanged([_line('旧曲句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    controller.onTrackChanged('track-2');
    await tester.pump();
    expect(controller.state.status, DubbingStatus.idle);
    expect(controller.state.activeLineIndex, isNull);
    expect(player.stopCalls, greaterThan(0));
    expect(restoreCalls, greaterThan(0));
  });

  testWidgets('seek 大幅跳变：重置激活行，旧句状态不残留', (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();
    synthesizer.cached = File('/tmp/cached.mp3');

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () {},
    );
    controller.updateSettings(_settings(), remoteVoiceId: 'voice-1');
    controller.onLyricsChanged([_line('跳转句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    // 直接跳到字幕区间之外，触发 seek 重置。
    controller.onPosition(const Duration(milliseconds: 20000));
    await tester.pump();
    expect(controller.state.activeLineIndex, isNull);
    expect(controller.state.status, DubbingStatus.idle);
  });
}
