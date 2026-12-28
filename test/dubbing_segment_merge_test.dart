import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/providers/tts_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_controller.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_player.dart';
import 'package:kikoeru_flutter/src/services/dubbing/local_tts_engine.dart';

class _FakePlayer implements DubbingAudioPort {
  @override
  Future<void> playFile(File file, {double volume = 1.0, double speed = 1.0}) async {}
  @override
  Future<void> stop() async {}
  @override
  Future<void> pause() async {}

  @override
  Future<void> setSpeed(double speed) async {}
}

class _FakeEngine implements LocalTtsEngine {
  final StreamController<LocalUtteranceEvent> eventController =
      StreamController<LocalUtteranceEvent>.broadcast();
  final List<String> spokenTexts = [];
  final List<List<String>> prefetchCalls = [];
  int speakCalls = 0;
  int stopCalls = 0;

  /// 置为 true 时每次 speak 都抛异常，用于失败回退测试。
  bool throwOnSpeak = false;

  @override
  Future<void> setVolume(double volume) async {}

  @override
  Future<void> setPlaybackSpeed(double speed) async {}

  @override
  Stream<LocalUtteranceEvent> get events => eventController.stream;

  @override
  Future<void> ensureReady({LocalProgressCallback? onProgress}) async {
    onProgress?.call(1.0, '本地语音模型已就绪');
  }

  @override
  Future<LocalVoiceHandle> provisionVoice({
    required AudioTrack track,
    required List<LyricLine> lyrics,
    LocalProgressCallback? onProgress,
  }) async {
    final bytes = Uint8List.fromList(<int>[0x50, 0x4B, 0x56, 0x31, 1, 2, 3, 4]);
    return LocalVoiceHandle(
      sourceKey: 'hash:h1',
      voiceKey: 'pokka_hash_h1',
      voicePath: '/tmp/fake-voice.pkvoice',
      voiceBytes: bytes,
      reused: false,
    );
  }

  @override
  Future<void> speak({
    required String text,
    required LocalVoiceHandle voice,
    required String utteranceId,
    String language = 'zh',
    List<String> prefetchTexts = const [],
    double volume = 1.0,
    double speed = 1.0,
  }) async {
    speakCalls++;
    spokenTexts.add(text);
    prefetchCalls.add(prefetchTexts);
    if (throwOnSpeak) throw Exception('本地合成失败');
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> dispose() async {
    await eventController.close();
  }
}

LyricLine _line(String text, int startMs, int endMs) => LyricLine(
      text: text,
      startTime: Duration(milliseconds: startMs),
      endTime: Duration(milliseconds: endMs),
    );

const _track = AudioTrack(
  id: 't1',
  title: '测试音频',
  url: 'https://example.com/t1.mp3',
  hash: 'h1',
  workId: 42,
);

TtsSettings _settings() => const TtsSettings(
      dubbingEnabled: true,
      useLocalEngine: true,
    );

DubbingController _controller(_FakeEngine engine) => DubbingController(
      player: _FakePlayer(),
      localEngine: engine,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () {},
    );

void main() {
  testWidgets('段内逐行推进：同一段只合成一次合并文本，字幕高亮随行更新',
      (tester) async {
    final engine = _FakeEngine();
    final controller = _controller(engine);

    controller.onTrackChanged('h1', _track);
    controller.onLyricsChanged(
      [
        _line('甲', 0, 500),
        _line('乙', 500, 1000),
        _line('丙', 1000, 1500),
      ],
      null,
      true,
    );
    controller.updateSettings(_settings());
    controller.onPosition(const Duration(milliseconds: 200));
    await tester.pump();

    expect(engine.speakCalls, 1);
    expect(engine.spokenTexts.single, '甲，乙，丙');
    expect(controller.state.activeLineIndex, 0);

    // 自然推进到段内第二行：不重启合成，只更新高亮。
    controller.onPosition(const Duration(milliseconds: 600));
    await tester.pump();
    expect(engine.speakCalls, 1);
    expect(controller.state.activeLineIndex, 1);

    // 自然推进到段内第三行：依旧不重启合成。
    controller.onPosition(const Duration(milliseconds: 1100));
    await tester.pump();
    expect(engine.speakCalls, 1);
    expect(controller.state.activeLineIndex, 2);
  });

  testWidgets('seek 进入段中：回退只合成当前单行，不重播整段合并文本',
      (tester) async {
    final engine = _FakeEngine();
    final controller = _controller(engine);

    controller.onTrackChanged('h1', _track);
    controller.onLyricsChanged(
      [
        _line('甲', 0, 600),
        _line('乙', 600, 1200),
        _line('丙', 1200, 1800),
      ],
      null,
      true,
    );
    controller.updateSettings(_settings());
    controller.onPosition(const Duration(milliseconds: 100));
    await tester.pump();
    expect(engine.speakCalls, 1);
    expect(engine.spokenTexts.single, '甲，乙，丙');

    // 大幅跳转触发 seek 路径，落到段内第三行（段中）。
    controller.onPosition(const Duration(milliseconds: 1700));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    expect(engine.speakCalls, 2);
    expect(engine.spokenTexts.last, '丙');
  });

  testWidgets('合并段失败回退单句；单句再失败才关闭整首配音', (tester) async {
    final engine = _FakeEngine()..throwOnSpeak = true;
    final controller = _controller(engine);

    controller.onTrackChanged('h1', _track);
    controller.onLyricsChanged(
      [
        _line('甲', 0, 500),
        _line('乙', 500, 1000),
        _line('丙', 1000, 1500),
      ],
      null,
      true,
    );
    controller.updateSettings(_settings());
    controller.onPosition(const Duration(milliseconds: 200));
    await tester.pump();

    // 第一次：合并段失败 → 回退当前行单句；第二次：单句失败 → 报错关闭。
    expect(engine.speakCalls, 2);
    expect(engine.spokenTexts.first, '甲，乙，丙');
    expect(engine.spokenTexts.last, '甲');
    expect(controller.state.status, DubbingStatus.error);
    expect(controller.state.reason, DubbingBlockReason.synthesisFailed);
  });
}
