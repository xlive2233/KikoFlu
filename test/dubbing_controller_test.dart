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
  final List<String> requestedVoiceIds = [];

  @override
  Future<File?> cachedFile({
    required TtsProviderConfig config,
    required String remoteVoiceId,
    required String text,
    String format = 'mp3',
    double speed = 1.0,
  }) async {
    cachedCalls++;
    requestedVoiceIds.add(remoteVoiceId);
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
    requestedVoiceIds.add(remoteVoiceId);
    return synthesized!;
  }
}

LyricLine _line(String text, int startMs, int endMs) => LyricLine(
      text: text,
      startTime: Duration(milliseconds: startMs),
      endTime: Duration(milliseconds: endMs),
    );

TtsSettings _settings({
  bool enabled = true,
  String? apiKey = 'test-key',
  String? defaultVoiceProfileId,
}) =>
    TtsSettings(
      dubbingEnabled: enabled,
      activeProviderId: 'p1',
      providers: [
        TtsProviderConfig(
          id: 'p1',
          name: 'Fish Audio',
          protocol: TtsProtocolType.fishAudio,
          apiKey: apiKey ?? '',
        ),
      ],
      defaultVoiceProfileId: defaultVoiceProfileId,
      duckVolume: 0.25,
      preferTranslatedText: true,
    );

void main() {
  testWidgets('缓存命中：进入句播放片段并压低原声，句尾停止但保持压低', (tester) async {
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

    // 句尾：离开第一句，停止片段；100% 原声压低会话需保持到关闭配音。
    final restoresBefore = restoreCalls;
    controller.onPosition(const Duration(milliseconds: 5000));
    await tester.pump();
    expect(player.stopCalls, greaterThan(0));
    expect(restoreCalls, restoresBefore);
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

  testWidgets('暂停：停止片段但保持原声压低', (tester) async {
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

    final restoresBefore = restoreCalls;
    controller.onPlaying(false);
    await tester.pump();
    expect(player.stopCalls, greaterThan(0));
    expect(restoreCalls, restoresBefore);
    expect(controller.state.status, DubbingStatus.paused);
  });

  testWidgets('切曲：停止片段、保持压低并清空字幕状态', (tester) async {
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

    final restoresBefore = restoreCalls;
    controller.onTrackChanged('track-2');
    await tester.pump();
    expect(controller.state.status, DubbingStatus.idle);
    expect(controller.state.activeLineIndex, isNull);
    expect(player.stopCalls, greaterThan(0));
    expect(restoreCalls, restoresBefore);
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

  test('压低程度映射：100% 对应因子 0.0，旧因子可回显百分比', () {
    expect(TtsSettings.duckLevelToFactor(0), closeTo(1.0, 1e-9));
    expect(TtsSettings.duckLevelToFactor(75), closeTo(0.25, 1e-9));
    expect(TtsSettings.duckLevelToFactor(100), closeTo(0.0, 1e-9));
    expect(TtsSettings.factorToDuckLevel(0.25), closeTo(75, 1e-9));
    expect(TtsSettings.factorToDuckLevel(0.1), closeTo(90, 1e-9));
  });

  testWidgets('设置刷新不清空音色与当前歌词快照', (tester) async {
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
    controller.onLyricsChanged([_line('保留句', 0, 4000)], null, true);

    // 模拟设置页刷新：不传 remoteVoiceId，控制器必须保留旧音色。
    controller.updateSettings(_settings());
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    expect(controller.state.status, DubbingStatus.playing);
    expect(controller.state.activeText, '保留句');
    expect(player.playedFile?.path, '/tmp/cached.mp3');
  });

  testWidgets('缺少 Fish API Key：标记原因且不进入合成', (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () {},
    );
    controller.updateSettings(_settings(apiKey: ''), remoteVoiceId: 'voice-1');
    controller.onLyricsChanged([_line('缺 Key 句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    expect(controller.state.reason, DubbingBlockReason.missingApiKey);
    expect(controller.state.status, DubbingStatus.idle);
    expect(player.playedFile, isNull);
    expect(synthesizer.synthCalls, 0);
  });

  testWidgets('缺少默认音色：标记原因且不进入合成', (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () {},
    );
    controller.updateSettings(_settings());
    controller.applyProfiles(const <TtsVoiceProfile>[]);
    controller.onLyricsChanged([_line('缺音色句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    expect(controller.state.reason, DubbingBlockReason.missingVoice);
    expect(controller.state.status, DubbingStatus.idle);
    expect(player.playedFile, isNull);
    expect(synthesizer.synthCalls, 0);
  });

  testWidgets('空白音色 ID 视为缺少默认音色，不把空 reference_id 传给合成器',
      (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () {},
    );
    controller.updateSettings(_settings());
    controller.applyProfiles([
      TtsVoiceProfile(
        id: 'profile-empty',
        providerId: 'p1',
        remoteVoiceId: '   ',
        name: '空白音色',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      ),
    ]);
    controller.onLyricsChanged([_line('空音色句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    expect(controller.state.reason, DubbingBlockReason.missingVoice);
    expect(controller.state.status, DubbingStatus.idle);
    expect(player.playedFile, isNull);
    expect(synthesizer.synthCalls, 0);
  });

  testWidgets('无默认音色时回退首个可用音色，并跳过空 remoteVoiceId',
      (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();
    synthesizer.cached = File('/tmp/cached.mp3');

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () {},
    );
    controller.updateSettings(_settings());
    controller.applyProfiles([
      TtsVoiceProfile(
        id: 'p-empty',
        providerId: 'p1',
        remoteVoiceId: '   ',
        name: '空音色',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      ),
      TtsVoiceProfile(
        id: 'p-a',
        providerId: 'p1',
        remoteVoiceId: 'voice-a',
        name: '音色 A',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      ),
      TtsVoiceProfile(
        id: 'p-b',
        providerId: 'p1',
        remoteVoiceId: 'voice-b',
        name: '音色 B',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      ),
    ]);
    controller.onLyricsChanged([_line('回退音色句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    expect(controller.state.status, DubbingStatus.playing);
    expect(synthesizer.requestedVoiceIds.first, 'voice-a');
  });

  testWidgets('已有可用默认音色时保持不变，不回退到列表首个音色', (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();
    synthesizer.cached = File('/tmp/cached.mp3');

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () {},
    );
    controller.updateSettings(_settings());
    controller.applyProfiles([
      TtsVoiceProfile(
        id: 'p-default',
        providerId: 'p1',
        remoteVoiceId: 'voice-default',
        name: '默认音色',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        isDefault: true,
      ),
      TtsVoiceProfile(
        id: 'p-a',
        providerId: 'p1',
        remoteVoiceId: 'voice-a',
        name: '音色 A',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      ),
    ]);
    controller.onLyricsChanged([_line('默认音色句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    expect(controller.state.status, DubbingStatus.playing);
    expect(synthesizer.requestedVoiceIds.first, 'voice-default');
  });

  testWidgets('空 remoteVoiceId 的默认音色被跳过，回退到设置记录的可用音色',
      (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();
    synthesizer.cached = File('/tmp/cached.mp3');

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () {},
    );
    controller.updateSettings(_settings(defaultVoiceProfileId: 'p-b'));
    controller.applyProfiles([
      TtsVoiceProfile(
        id: 'p-empty-default',
        providerId: 'p1',
        remoteVoiceId: '',
        name: '空默认',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
        isDefault: true,
      ),
      TtsVoiceProfile(
        id: 'p-b',
        providerId: 'p1',
        remoteVoiceId: 'voice-b',
        name: '音色 B',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      ),
      TtsVoiceProfile(
        id: 'p-a',
        providerId: 'p1',
        remoteVoiceId: 'voice-a',
        name: '音色 A',
        createdAt: DateTime.fromMillisecondsSinceEpoch(0),
      ),
    ]);
    controller.onLyricsChanged([_line('回退设置音色句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    expect(controller.state.status, DubbingStatus.playing);
    expect(synthesizer.requestedVoiceIds.first, 'voice-b');
  });

  testWidgets('播放中收到无关设置变更，保留当前片段状态不闪回 idle',
      (tester) async {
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
    controller.onLyricsChanged([_line('保留播放句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();
    expect(controller.state.status, DubbingStatus.playing);

    controller.updateSettings(_settings());
    await tester.pump();
    expect(controller.state.status, DubbingStatus.playing);
    expect(controller.state.activeText, '保留播放句');
    expect(player.playedFile?.path, '/tmp/cached.mp3');
  });

  testWidgets('字幕为空：标记缺少可用字幕', (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () {},
    );
    controller.updateSettings(_settings(), remoteVoiceId: 'voice-1');
    controller.onLyricsChanged(const [], null, true);
    await tester.pump();

    expect(controller.state.reason, DubbingBlockReason.missingLyrics);
    expect(controller.state.status, DubbingStatus.idle);
  });

  testWidgets('压低到 100% 时原声因子传入 0.0', (tester) async {
    final player = _FakePlayer();
    final synthesizer = _FakeSynthesizer();
    synthesizer.cached = File('/tmp/cached.mp3');
    final duckValues = <double>[];

    final controller = DubbingController(
      player: player,
      synthesizer: synthesizer,
      duckOriginalVolume: duckValues.add,
      restoreOriginalVolume: () {},
    );
    controller.updateSettings(
      _settings().copyWith(duckVolume: 0.0),
      remoteVoiceId: 'voice-1',
    );
    controller.onLyricsChanged([_line('静音原声句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    await tester.pump();

    expect(duckValues, contains(0.0));
    expect(controller.state.status, DubbingStatus.playing);
  });
}
