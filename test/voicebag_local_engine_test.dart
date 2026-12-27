import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_player.dart';
import 'package:kikoeru_flutter/src/services/dubbing/local_pokka_engine.dart';
import 'package:kikoeru_flutter/src/services/dubbing/local_tts_engine.dart';
import 'package:kikoeru_flutter/src/services/dubbing/tts_http_client.dart';
import 'package:kikoeru_flutter/src/services/dubbing/voicebag_config.dart';
import 'package:kikoeru_flutter/src/services/dubbing/voicebag_local_engine.dart';

class _FakeHttpClient implements TtsHttpClient {
  _FakeHttpClient(this.responder);

  final TtsHttpResponse Function(TtsHttpRequest request) responder;
  final List<TtsHttpRequest> requests = <TtsHttpRequest>[];

  @override
  Future<TtsHttpResponse> send(TtsHttpRequest request) async {
    requests.add(request);
    return responder(request);
  }
}

class _FakePlayer implements DubbingAudioPort {
  final List<File> playedFiles = <File>[];
  int stopCalls = 0;

  @override
  Future<void> playFile(File file, {double volume = 1.0}) async {
    playedFiles.add(file);
  }

  @override
  Future<void> stop() async {
    stopCalls++;
  }

  @override
  Future<void> pause() async {}
}

TtsHttpResponse _jsonResponse(int statusCode, String body) {
  return TtsHttpResponse(
    statusCode: statusCode,
    headers: const <String, String>{},
    bodyBytes: Uint8List.fromList(body.codeUnits),
  );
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

VoiceBagLocalEngine _buildEngine({
  required TtsHttpClient httpClient,
}) {
  final player = _FakePlayer();
  return VoiceBagLocalEngine(
    config: const VoiceBagConfig(),
    httpClient: httpClient,
    player: player,
    tempDirProvider: () async => Directory.systemTemp,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('健康检查成功：/health 返回 ok 即就绪', () async {
    final http = _FakeHttpClient((_) => _jsonResponse(200, '''
      {"ok":true,"address":"127.0.0.1","port":16580}
    '''));
    final engine = _buildEngine(httpClient: http);

    await expectLater(engine.ensureReady(), completes);
    expect(http.requests.single.method, 'GET');
    expect(http.requests.single.url, endsWith('/health'));
    await engine.dispose();
  });

  test('健康检查连接失败：抛出中文提示，不崩溃', () async {
    final http = _FakeHttpClient((_) => throw DioException(
          requestOptions: RequestOptions(),
          type: DioExceptionType.connectionError,
        ));
    final engine = _buildEngine(httpClient: http);

    await expectLater(
      engine.ensureReady(),
      throwsA(isA<LocalTtsException>().having(
        (e) => e.message,
        'message',
        allOf(contains('VoiceBag'), contains('127.0.0.1:16580')),
      )),
    );
    await engine.dispose();
  });

  test('音色句柄：返回 VoiceBag 激活音色，不绑定本机参考文件', () async {
    final http = _FakeHttpClient((_) => _jsonResponse(200, '{"ok":true}'));
    final engine = _buildEngine(httpClient: http);

    final handle = await engine.provisionVoice(
      track: _track(),
      lyrics: [_line('第一句', 0, 4000)],
    );

    expect(handle.sourceKey, VoiceBagLocalEngine.activeSourceKey);
    expect(handle.voiceKey, VoiceBagLocalEngine.activeVoiceKey);
    expect(handle.voicePath, isEmpty);
    expect(handle.referenceText, isNull);
    expect(handle.voiceBytes, isEmpty);
    await engine.dispose();
  });

  test('合成成功：GET /infer 带 query 参数，不含参考音路径与参考文本', () async {
    final wavHeader = Uint8List.fromList(<int>[
      0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x41, 0x56, 0x45,
    ]);
    final http = _FakeHttpClient((request) => TtsHttpResponse(
          statusCode: 200,
          headers: const <String, String>{'content-type': 'audio/wav'},
          bodyBytes: wavHeader,
        ));
    final engine = _buildEngine(httpClient: http);

    final handle = LocalVoiceHandle(
      sourceKey: VoiceBagLocalEngine.activeSourceKey,
      voiceKey: VoiceBagLocalEngine.activeVoiceKey,
      voicePath: '',
      voiceBytes: Uint8List.fromList(const <int>[]),
      reused: false,
    );

    final events = <LocalUtteranceEvent>[];
    final sub = engine.events.listen(events.add);

    await engine.speak(
      text: '今天天气不错',
      voice: handle,
      utteranceId: 'u1',
      language: 'zh',
    );
    // 广播事件经微任务派发，等待 Done 事件落库后再断言顺序。
    await Future<void>.delayed(const Duration(milliseconds: 30));

    final request = http.requests.single;
    expect(request.method, 'GET');
    final uri = Uri.parse(request.url);
    expect(uri.path, '/infer');
    final params = uri.queryParameters;
    expect(params['text'], '今天天气不错');
    expect(params['language'], 'zh');
    expect(params['backendId'], 'qwen3');
    expect(params['variant'], 'Q4_K_M');
    expect(params['backend'], 'CPU');
    // 走激活音色：绝不传跨应用私有参考音路径或参考文本。
    expect(params.containsKey('referenceAudioPath'), isFalse);
    expect(params.containsKey('referenceText'), isFalse);
    expect(request.jsonBody, isNull);

    expect(events, hasLength(2));
    expect(events.first, isA<LocalUtteranceStarted>());
    expect(events.last, isA<LocalUtteranceDone>());
    await sub.cancel();
    await engine.dispose();
  });

  test('合成非 2xx：服务端错误信息透传到中文异常', () async {
    final http = _FakeHttpClient((_) => _jsonResponse(400, '''
      {"ok":false,"error":"Unknown modelId.","errorCode":"BAD_REQUEST"}
    '''));
    final engine = _buildEngine(httpClient: http);

    final handle = LocalVoiceHandle(
      sourceKey: VoiceBagLocalEngine.activeSourceKey,
      voiceKey: VoiceBagLocalEngine.activeVoiceKey,
      voicePath: '',
      voiceBytes: Uint8List.fromList(const <int>[]),
      reused: false,
    );

    await expectLater(
      engine.speak(text: '测试', voice: handle, utteranceId: 'u2'),
      throwsA(isA<LocalTtsException>().having(
        (e) => e.message,
        'message',
        contains('Unknown modelId.'),
      )),
    );
    await engine.dispose();
  });

  test('合成超时：连接超时映射为中文超时提示', () async {
    final http = _FakeHttpClient((_) => throw DioException(
          requestOptions: RequestOptions(),
          type: DioExceptionType.receiveTimeout,
        ));
    final engine = _buildEngine(httpClient: http);

    final handle = LocalVoiceHandle(
      sourceKey: VoiceBagLocalEngine.activeSourceKey,
      voiceKey: VoiceBagLocalEngine.activeVoiceKey,
      voicePath: '',
      voiceBytes: Uint8List.fromList(const <int>[]),
      reused: false,
    );

    await expectLater(
      engine.speak(text: '测试', voice: handle, utteranceId: 'u3'),
      throwsA(isA<LocalTtsException>().having(
        (e) => e.message,
        'message',
        contains('超时'),
      )),
    );
    await engine.dispose();
  });

  test('合成连接失败：映射为中文连接提示', () async {
    final http = _FakeHttpClient((_) => throw DioException(
          requestOptions: RequestOptions(),
          type: DioExceptionType.connectionError,
        ));
    final engine = _buildEngine(httpClient: http);

    final handle = LocalVoiceHandle(
      sourceKey: VoiceBagLocalEngine.activeSourceKey,
      voiceKey: VoiceBagLocalEngine.activeVoiceKey,
      voicePath: '',
      voiceBytes: Uint8List.fromList(const <int>[]),
      reused: false,
    );

    await expectLater(
      engine.speak(text: '测试', voice: handle, utteranceId: 'u4'),
      throwsA(isA<LocalTtsException>().having(
        (e) => e.message,
        'message',
        contains('无法连接本机 VoiceBag'),
      )),
    );
    await engine.dispose();
  });
}
