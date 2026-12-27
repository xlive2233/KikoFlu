import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/local_tts_backend.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/providers/dubbing_provider.dart';
import 'package:kikoeru_flutter/src/providers/lyric_provider.dart';
import 'package:kikoeru_flutter/src/providers/tts_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_controller.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_player.dart';
import 'package:kikoeru_flutter/src/services/dubbing/local_tts_engine.dart';

class _FakePlayer implements DubbingAudioPort {
  int stopCalls = 0;
  int playCalls = 0;

  @override
  Future<void> playFile(File file, {double volume = 1.0}) async {
    playCalls++;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> pause() async {}
}

class _FakeLocalEngine implements LocalTtsEngine {
  final StreamController<LocalUtteranceEvent> _events =
      StreamController<LocalUtteranceEvent>.broadcast();

  int ensureCalls = 0;
  int provisionCalls = 0;
  int speakCalls = 0;
  int stopCalls = 0;
  int disposeCalls = 0;
  Completer<void>? ensureGate;
  Completer<void>? provisionGate;
  bool failEnsure = false;
  bool failProvision = false;
  bool failProduce = false;
  bool reused = false;
  final List<String> spokenTexts = [];
  final List<String> prefetchCalls = [];
  final List<String> utteranceIds = [];
  final List<AudioTrack> provisionedTracks = [];
  final List<List<LyricLine>> provisionedLyrics = [];

  @override
  Stream<LocalUtteranceEvent> get events => _events.stream;

  @override
  Future<void> ensureReady({LocalProgressCallback? onProgress}) async {
    ensureCalls++;
    onProgress?.call(0.5, '正在下载语音模型 50%');
    if (failEnsure) throw Exception('model failed');
    if (ensureGate != null) await ensureGate!.future;
    onProgress?.call(1.0, '本地语音模型已就绪');
  }

  @override
  Future<LocalVoiceHandle> provisionVoice({
    required AudioTrack track,
    required List<LyricLine> lyrics,
    LocalProgressCallback? onProgress,
  }) async {
    provisionCalls++;
    provisionedTracks.add(track);
    provisionedLyrics.add(lyrics);
    if (failProvision) throw Exception('voice failed');
    onProgress?.call(0.65, '正在本地克隆音色（首次约 1–3 秒）…');
    if (provisionGate != null) await provisionGate!.future;
    final sourceKey = (track.hash?.trim().isNotEmpty ?? false)
        ? 'hash:${track.hash!.trim().toLowerCase()}'
        : 'work:${track.workId ?? ''}:track:${track.id}';
    final bytes = Uint8List.fromList(<int>[0x50, 0x4B, 0x56, 0x31, 1, 2, 3, 4]);
    return LocalVoiceHandle(
      sourceKey: sourceKey,
      voiceKey: 'pokka_${sourceKey.replaceAll(RegExp(r'[^a-zA-Z0-9]'), '_')}',
      voicePath: '/tmp/fake-voice.pkvoice',
      voiceBytes: bytes,
      reused: reused,
    );
  }

  @override
  Future<void> speak({
    required String text,
    required LocalVoiceHandle voice,
    required String utteranceId,
    String language = 'zh',
    List<String> prefetchTexts = const [],
  }) async {
    speakCalls++;
    spokenTexts.add(text);
    utteranceIds.add(utteranceId);
    prefetchCalls.add(prefetchTexts.join('|'));
    if (failProduce) throw Exception('speak failed');
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
    await _events.close();
  }

  void emitStarted(String id) => _events.add(LocalUtteranceStarted(id));
  void emitDone(String id) => _events.add(LocalUtteranceDone(id));
  void emitError(String id, String message) =>
      _events.add(LocalUtteranceError(id, message));
}

LyricLine _line(String text, int startMs, int endMs) => LyricLine(
  text: text,
  startTime: Duration(milliseconds: startMs),
  endTime: Duration(milliseconds: endMs),
);

AudioTrack _track({String id = 't1', String? hash = 'h1'}) => AudioTrack(
  id: id,
  title: '测试音频 $id',
  url: 'https://example.com/$id.mp3',
  hash: hash,
  workId: 42,
);

TtsSettings _localSettings({
  bool enabled = true,
  double duckVolume = 0.25,
  int prefetchAhead = 1,
}) => TtsSettings(
  dubbingEnabled: enabled,
  duckVolume: duckVolume,
  prefetchAhead: prefetchAhead,
  useLocalEngine: true,
);

void main() {
  testWidgets('本地自动流程：准备→克隆→流式合成→播放→缓存复用，句间保持压低', (tester) async {
    final player = _FakePlayer();
    final engine = _FakeLocalEngine();
    final engineEnsureGate = Completer<void>();
    engine.ensureGate = engineEnsureGate;
    final provisionGate = Completer<void>();
    engine.provisionGate = provisionGate;
    final duckValues = <double>[];
    var restoreCalls = 0;

    final controller = DubbingController(
      player: player,
      localEngine: engine,
      duckOriginalVolume: duckValues.add,
      restoreOriginalVolume: () => restoreCalls++,
    );

    controller.onTrackChanged('h1', _track());
    controller.onLyricsChanged(
      [
        _line('第一句', 0, 4000),
        _line('第二句', 4000, 8000),
        _line('第三句', 8000, 12000),
      ],
      null,
      true,
    );
    controller.onPosition(const Duration(milliseconds: 1000));
    controller.updateSettings(_localSettings());
    await tester.pump();

    expect(controller.state.status, DubbingStatus.preparing);
    expect(engine.ensureCalls, 1);
    expect(duckValues, contains(0.25));
    expect(restoreCalls, 0);

    engineEnsureGate.complete();
    await tester.pump();
    expect(controller.state.status, DubbingStatus.cloning);
    expect(engine.provisionCalls, 1);
    expect(engine.provisionedTracks.single.hash, 'h1');

    provisionGate.complete();
    await tester.pump();
    expect(controller.state.status, DubbingStatus.synthesizing);
    expect(engine.speakCalls, 1);
    expect(engine.spokenTexts.single, '第一句');
    expect(engine.prefetchCalls.single, '第二句|第三句');
    expect(controller.state.activeLineIndex, 0);

    engine.emitStarted(engine.utteranceIds.last);
    await tester.pump();
    expect(controller.state.status, DubbingStatus.playing);

    engine.emitDone(engine.utteranceIds.last);
    await tester.pump();
    expect(controller.state.status, DubbingStatus.idle);
    expect(controller.state.activeLineIndex, 0);
    expect(restoreCalls, 0);
    expect(duckValues.last, 0.25);

    // 进入下一句：不重新克隆，直接复用本地音色。
    controller.onPosition(const Duration(milliseconds: 4500));
    await tester.pump();
    expect(controller.state.status, DubbingStatus.synthesizing);
    expect(engine.provisionCalls, 1);
    expect(engine.spokenTexts, ['第一句', '第二句']);
    expect(restoreCalls, 0);

    // 关闭配音才恢复原声。
    controller.updateSettings(_localSettings(enabled: false));
    await tester.pump();
    expect(controller.state.status, DubbingStatus.disabled);
    expect(restoreCalls, 1);
  });

  testWidgets('切歌继续配音：停止旧 TTS、保持压低、重新克隆新音频并继续', (tester) async {
    final player = _FakePlayer();
    final engine = _FakeLocalEngine();
    final duckValues = <double>[];
    var restoreCalls = 0;

    final controller = DubbingController(
      player: player,
      localEngine: engine,
      duckOriginalVolume: duckValues.add,
      restoreOriginalVolume: () => restoreCalls++,
    );
    controller.onTrackChanged('h1', _track(id: 't1', hash: 'h1'));
    controller.onLyricsChanged([_line('旧曲第一句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    controller.updateSettings(_localSettings());
    await tester.pump();
    expect(engine.provisionCalls, 1);
    expect(engine.spokenTexts, ['旧曲第一句']);

    final stopBefore = engine.stopCalls;
    final restoreBefore = restoreCalls;
    controller.onTrackChanged('h2', _track(id: 't2', hash: 'h2'));
    controller.onLyricsChanged([_line('新曲第一句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 500));
    await tester.pump();

    expect(engine.stopCalls, greaterThan(stopBefore));
    expect(restoreCalls, restoreBefore);
    expect(controller.state.status, DubbingStatus.synthesizing);
    expect(engine.provisionCalls, 2);
    expect(engine.provisionedTracks.last.hash, 'h2');
    expect(engine.spokenTexts.last, '新曲第一句');
    expect(restoreCalls, 0);
  });

  testWidgets('暂停立即停 TTS 并取消合成；恢复从当前字幕句完整重读', (tester) async {
    final player = _FakePlayer();
    final engine = _FakeLocalEngine();
    var restoreCalls = 0;

    final controller = DubbingController(
      player: player,
      localEngine: engine,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () => restoreCalls++,
    );
    controller.onTrackChanged('h1', _track());
    controller.onLyricsChanged([_line('暂停句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    controller.updateSettings(_localSettings());
    await tester.pump();
    engine.emitStarted(engine.utteranceIds.last);
    await tester.pump();
    expect(controller.state.status, DubbingStatus.playing);
    final stopBefore = engine.stopCalls;

    controller.onPlaying(false);
    await tester.pump();
    expect(engine.stopCalls, greaterThan(stopBefore));
    expect(controller.state.status, DubbingStatus.paused);
    expect(restoreCalls, 0);

    controller.onPlaying(true);
    await tester.pump();
    expect(engine.spokenTexts, ['暂停句', '暂停句']);
    expect(controller.state.status, DubbingStatus.synthesizing);
    expect(controller.state.activeLineIndex, 0);
  });

  testWidgets('拖动：立即停旧 TTS，松手后按新位置所在字幕句重读，空白间隙等待下一句', (tester) async {
    final player = _FakePlayer();
    final engine = _FakeLocalEngine();
    var restoreCalls = 0;

    final controller = DubbingController(
      player: player,
      localEngine: engine,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () => restoreCalls++,
    );
    controller.onTrackChanged('h1', _track());
    controller.onLyricsChanged(
      [_line('第一句', 0, 4000), _line('第二句', 8000, 12000)],
      null,
      true,
    );
    controller.onPosition(const Duration(milliseconds: 1000));
    controller.updateSettings(_localSettings());
    await tester.pump();
    expect(engine.spokenTexts, ['第一句']);

    final stopBefore = engine.stopCalls;
    // 拖到字幕间隙 6000ms（跳变 >1.5s）。
    controller.onPosition(const Duration(milliseconds: 6000));
    await tester.pump();
    expect(engine.stopCalls, greaterThan(stopBefore));
    expect(controller.state.status, DubbingStatus.idle);
    expect(controller.state.activeLineIndex, isNull);

    await tester.pump(const Duration(milliseconds: 300));
    expect(controller.state.status, DubbingStatus.idle);
    expect(controller.state.activeLineIndex, isNull);
    expect(restoreCalls, 0);

    // 继续播放小步进入第二句，正常重读。
    controller.onPosition(const Duration(milliseconds: 7000));
    await tester.pump();
    expect(controller.state.activeLineIndex, isNull);
    controller.onPosition(const Duration(milliseconds: 8500));
    await tester.pump();
    expect(engine.spokenTexts, ['第一句', '第二句']);
    expect(controller.state.activeLineIndex, 1);

    // 同一句内拖动超过 1.5 秒：立即停旧 TTS，防抖结束后从该句开头完整重读。
    final stopBeforeDrag = engine.stopCalls;
    controller.onPosition(const Duration(milliseconds: 11000));
    await tester.pump();
    expect(engine.stopCalls, greaterThan(stopBeforeDrag));
    expect(controller.state.status, DubbingStatus.idle);
    await tester.pump(const Duration(milliseconds: 300));
    expect(engine.spokenTexts, ['第一句', '第二句', '第二句']);
    expect(controller.state.status, DubbingStatus.synthesizing);
    expect(controller.state.activeLineIndex, 1);
    expect(restoreCalls, 0);
  });

  testWidgets('克隆失败：明确提示并自动关闭会话、恢复原声', (tester) async {
    final player = _FakePlayer();
    final engine = _FakeLocalEngine();
    final errors = <String>[];
    var restoreCalls = 0;

    final controller = DubbingController(
      player: player,
      localEngine: engine,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () => restoreCalls++,
      onFatalError: errors.add,
    );
    controller.onTrackChanged('h1', _track());
    controller.onLyricsChanged([_line('失败句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    controller.updateSettings(_localSettings());

    // 等 ensureReady 后把 provision 失败注入。
    engine.failProvision = true;
    await tester.pump();

    expect(errors, isNotEmpty);
    expect(controller.state.status, DubbingStatus.error);
    expect(controller.state.errorMessage, contains('自动克隆本地音色失败'));
    expect(restoreCalls, 1);
    expect(engine.spokenTexts, isEmpty);

    // 模拟 provider 自动关闭开关。
    controller.updateSettings(_localSettings(enabled: false));
    await tester.pump();
    expect(controller.state.status, DubbingStatus.disabled);
  });

  testWidgets('标准 ZipVoice 兜底未启用时明确报错并自动关闭', (tester) async {
    final player = _FakePlayer();
    final engine = _FakeLocalEngine();
    final errors = <String>[];
    var restoreCalls = 0;

    final controller = DubbingController(
      player: player,
      localEngine: engine,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () => restoreCalls++,
      onFatalError: errors.add,
    );
    controller.onTrackChanged('h1', _track());
    controller.onLyricsChanged([_line('兜底句', 0, 4000)], null, true);
    controller.updateSettings(
      _localSettings().copyWith(localBackend: LocalTtsBackend.zipVoice),
    );
    await tester.pump();

    expect(errors.single, contains('ZipVoice'));
    expect(controller.state.status, DubbingStatus.error);
    expect(restoreCalls, 1);
    expect(engine.ensureCalls, 0);
  });

  testWidgets('已有歌词后创建控制器并开启配音（暂停状态）：不卡等待字幕，克隆完成后保持暂停', (tester) async {
    final engine = _FakeLocalEngine();
    final controller = DubbingController(
      player: _FakePlayer(),
      localEngine: engine,
    );
    final lyricState = LyricState(
      lyrics: [_line('原文第一句', 0, 4000)],
      translatedLyrics: [_line('中文第一句', 0, 4000)],
      showTranslated: true,
    );

    initializeDubbingController(
      controller: controller,
      track: _track(id: 't1', hash: 'h1'),
      lyricState: lyricState,
      position: const Duration(milliseconds: 105000),
      isPlaying: false,
      settings: _localSettings(enabled: true),
    );
    await tester.pump();
    await tester.pump();

    expect(engine.ensureCalls, 1);
    expect(engine.provisionCalls, 1);
    expect(engine.provisionedLyrics.single.single.text, '中文第一句');
    expect(engine.speakCalls, 0);
    expect(controller.state.status, DubbingStatus.paused);
    expect(controller.state.progressMessage, contains('本地音色已就绪'));
  });

  testWidgets('同一曲目重复发射不清空字幕、不打断就绪的本地配音', (tester) async {
    final engine = _FakeLocalEngine();
    final controller = DubbingController(
      player: _FakePlayer(),
      localEngine: engine,
    );

    controller.onTrackChanged('h1', _track(id: 't1', hash: 'h1'));
    controller.onLyricsChanged([_line('保留字幕', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 1000));
    controller.updateSettings(_localSettings(enabled: true));
    await tester.pump();
    expect(engine.provisionCalls, 1);
    expect(engine.speakCalls, 1);

    // 模拟 currentTrackProvider 刷新详情重复发射同一曲目。
    controller.onTrackChanged('h1', _track(id: 't1', hash: 'h1'));
    await tester.pump();

    expect(engine.provisionCalls, 1);
    expect(engine.speakCalls, 1);
    expect(controller.state.progressMessage, isNot(contains('等待字幕')));
    expect(controller.state.status, DubbingStatus.synthesizing);
  });

  testWidgets('等待字幕超时：15 秒后明确报错并自动终止，不无限挂起', (tester) async {
    final engine = _FakeLocalEngine();
    final errors = <String>[];
    var restoreCalls = 0;
    final controller = DubbingController(
      player: _FakePlayer(),
      localEngine: engine,
      duckOriginalVolume: (_) {},
      restoreOriginalVolume: () => restoreCalls++,
      onFatalError: errors.add,
    );

    controller.onTrackChanged('h1', _track(id: 't1', hash: 'h1'));
    controller.updateSettings(_localSettings(enabled: true));
    await tester.pump();
    expect(controller.state.status, DubbingStatus.preparing);
    expect(controller.state.progressMessage, contains('等待字幕'));
    expect(controller.state.progressMessage, contains('最多等待 15 秒'));
    expect(engine.provisionCalls, 0);

    await tester.pump(const Duration(milliseconds: 15000));
    await tester.pump();

    expect(controller.state.status, DubbingStatus.error);
    expect(controller.state.errorMessage, contains('等待字幕超时（15 秒）'));
    expect(errors.single, contains('等待字幕超时'));
    expect(restoreCalls, 1);
    expect(engine.provisionCalls, 0);
  });

  testWidgets('切歌后立即开启配音：等新曲字幕落地再克隆，不用旧曲字幕卡住', (tester) async {
    final engine = _FakeLocalEngine();
    final controller = DubbingController(
      player: _FakePlayer(),
      localEngine: engine,
    );

    controller.onTrackChanged('h1', _track(id: 't1', hash: 'h1'));
    controller.updateSettings(_localSettings(enabled: false));
    controller.onLyricsChanged([_line('旧曲第一句', 0, 4000)], null, true);
    await tester.pump();

    // 切到新曲：旧字幕应被清空；此时立刻打开配音，新字幕尚未落地。
    controller.onTrackChanged('h2', _track(id: 't2', hash: 'h2'));
    await tester.pump();
    controller.updateSettings(_localSettings(enabled: true));
    await tester.pump();
    expect(controller.state.status, DubbingStatus.preparing);
    expect(controller.state.progressMessage, contains('等待字幕'));
    expect(engine.provisionCalls, 0);

    controller.onLyricsChanged([_line('新曲第一句', 0, 4000)], null, true);
    controller.onPosition(const Duration(milliseconds: 500));
    await tester.pump();

    expect(engine.provisionCalls, 1);
    expect(engine.provisionedTracks.last.hash, 'h2');
    expect(engine.provisionedLyrics.last.single.text, '新曲第一句');
    expect(controller.state.status, DubbingStatus.synthesizing);
    expect(engine.spokenTexts.single, '新曲第一句');
  });
}
