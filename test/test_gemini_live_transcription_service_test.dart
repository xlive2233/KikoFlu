import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/models/lyric/parsers/lrc_lyric_parser.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/transcription/gemini_live_socket.dart';
import 'package:kikoeru_flutter/src/services/transcription/index_translate_service.dart';
import 'package:kikoeru_flutter/src/services/transcription/gemini_live_transcription_service.dart';
import 'package:kikoeru_flutter/src/services/transcription/track_audio_decoder.dart';
import 'package:kikoeru_flutter/src/services/translation_subtitle/translation_subtitle_service.dart';

class FakeSocket implements GeminiLiveSocket {
  FakeSocket();

  final StreamController<dynamic> _messages = StreamController<dynamic>.broadcast();
  final List<String> sent = <String>[];
  Uri? connectedUri;

  @override
  Stream<dynamic> get messages => _messages.stream;

  @override
  void sendText(String json) => sent.add(json);

  void emit(Object message) => _messages.add(
        message is String ? message : jsonEncode(message),
      );

  @override
  Future<void> close() => _messages.close();
}

class FakeDecoder implements TrackAudioDecoder {
  FakeDecoder(this.bytes, {this.emptyAfterFirst = false});

  final Uint8List bytes;
  final bool emptyAfterFirst;
  int calls = 0;

  @override
  Future<Uint8List> decodePcm16k({
    required AudioTrack track,
    required Map<String, String> headers,
    required int startMs,
    required int endMs,
  }) async {
    calls++;
    if (emptyAfterFirst && calls > 1) return Uint8List(0);
    return Uint8List.fromList(bytes);
  }
}

class FakeTranslator implements SubtitleTextTranslator {
  FakeTranslator({this.error, Map<String, String>? mapping})
      : _mapping = mapping ?? const <String, String>{};

  final Object? error;
  final Map<String, String> _mapping;
  final List<List<String>> calls = <List<String>>[];

  @override
  Future<List<String>> translateLines(
    List<String> lines, {
    bool Function()? isAlive,
  }) async {
    calls.add(List<String>.from(lines));
    if (error != null) throw error!;
    return lines
        .map((line) => _mapping[line] ?? '中文：$line')
        .toList(growable: false);
  }
}

AudioTrack _track() => AudioTrack(
      id: 't1',
      title: 'song.mp3',
      url: 'file:///tmp/sample.wav',
      hash: 'h1',
      workId: 1,
      sourcePath: '/tmp/sample.wav',
    );

TranscriptionSubtitleSettings _settings({
  String apiKey = 'test-key-123',
  String model = 'gemini-transcribe-live-1',
}) =>
    TranscriptionSubtitleSettings(
      enabled: true,
      source: TranscriptionSubtitleSource.googleLive,
      googleApiKey: apiKey,
      googleModel: model,
      sourceLang: 'en',
    );

/// 200ms 的 16k mono s16 PCM：16000 * 0.2 * 2 = 6400 字节。
final Uint8List _pcm = Uint8List(16000 ~/ 5 * 2);

GeminiLiveTranscriptionService _service(
  FakeSocket socket,
  TrackAudioDecoder decoder, {
  SubtitleTextTranslator? translator,
}) {
  return GeminiLiveTranscriptionService(
    socketFactory: (uri) async {
      socket.connectedUri = uri;
      return socket;
    },
    decoder: decoder,
    translator: translator ?? FakeTranslator(),
    segmentDuration: const Duration(milliseconds: 100),
    chunkInterval: Duration.zero,
    tailWait: const Duration(milliseconds: 50),
    setupTimeout: const Duration(seconds: 2),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('setup 后发送音频分片与收尾帧，听写后翻译为中文 LRC', () async {
    final socket = FakeSocket();
    final decoder = FakeDecoder(_pcm, emptyAfterFirst: true);
    final translator = FakeTranslator(mapping: {'Hello world': '你好世界'});
    final service = _service(socket, decoder, translator: translator);

    final resultFuture = service.generate(
      track: _track(),
      settings: _settings(),
      sourceHeaders: const {},
    );

    await Future<void>.delayed(const Duration(milliseconds: 20));
    socket.emit(<String, dynamic>{'setupComplete': <String, dynamic>{}});
    socket.emit(<String, dynamic>{
      'voiceActivity': <String, dynamic>{
        'type': 'ACTIVITY_START',
        'audioOffset': '0.000s',
      },
    });
    socket.emit(<String, dynamic>{
      'serverContent': <String, dynamic>{
        'interimInputTranscription': <String, dynamic>{'text': 'Hello'},
      },
    });
    socket.emit(<String, dynamic>{
      'serverContent': <String, dynamic>{
        'inputTranscription': <String, dynamic>{'text': 'Hello world'},
      },
    });
    socket.emit(<String, dynamic>{
      'voiceActivity': <String, dynamic>{
        'type': 'ACTIVITY_END',
        'audioOffset': '1.200s',
      },
    });
    socket.emit(<String, dynamic>{
      'serverContent': <String, dynamic>{'turnComplete': true},
    });

    final subtitle = await resultFuture;
    expect(subtitle, isNotNull);
    expect(subtitle!.transcriptionOnly, isTrue);
    expect(subtitle.lines.length, 1);
    expect(subtitle.lines.single.text, '你好世界');
    expect(subtitle.lines.single.startTime.inMilliseconds, 0);
    expect(subtitle.lines.single.endTime.inMilliseconds, 1200);
    expect(translator.calls.single, ['Hello world']);
    expect(subtitle.fileName, endsWith('.lrc'));

    final parsed = LrcLyricParser.parse(subtitle.content);
    expect(parsed.length, 1);
    expect(parsed.single.text, '你好世界');

    expect(socket.sent.first, contains('models/gemini-transcribe-live-1'));
    final audioFrames = socket.sent
        .skip(1)
        .where((frame) => frame.contains('realtimeInput') && !frame.contains('audioStreamEnd'))
        .toList();
    expect(audioFrames, isNotEmpty);
    expect(
      audioFrames.every((f) => f.contains('audio/pcm;rate=16000')),
      isTrue,
    );
    expect(socket.sent.last, contains('audioStreamEnd'));
    // Key 只能出现在连接 URI，不能进入任何发送帧。
    expect(
      socket.sent.every((f) => !f.contains('test-key-123')),
      isTrue,
    );
    expect(socket.connectedUri!.queryParameters['key'], 'test-key-123');
  });

  test('中途取消（isAlive=false）直接返回 null，不抛错', () async {
    final socket = FakeSocket();
    final decoder = FakeDecoder(_pcm, emptyAfterFirst: true);
    final service = _service(socket, decoder);

    final result = await service.generate(
      track: _track(),
      settings: _settings(),
      sourceHeaders: const {},
      isAlive: () => false,
    );
    expect(result, isNull);
  });

  test('服务端错误 API_KEY_INVALID 映射为认证失败', () async {
    final socket = FakeSocket();
    final decoder = FakeDecoder(_pcm, emptyAfterFirst: true);
    final service = _service(socket, decoder);

    final future = service.generate(
      track: _track(),
      settings: _settings(),
      sourceHeaders: const {},
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    socket.emit(<String, dynamic>{
      'error': <String, dynamic>{
        'status': 'API_KEY_INVALID',
        'message': 'invalid key',
      },
    });

    expect(
      () => future,
      throwsA(isA<TranslationSubtitleException>().having(
        (e) => e.reason,
        'reason',
        '认证失败',
      )),
    );
  });

  test('setup 未在超时内完成，映射为超时', () async {
    final socket = FakeSocket();
    final decoder = FakeDecoder(_pcm, emptyAfterFirst: true);
    final service = _service(socket, decoder);

    final future = service.generate(
      track: _track(),
      settings: _settings(),
      sourceHeaders: const {},
    );
    expect(
      () => future,
      throwsA(isA<TranslationSubtitleException>().having(
        (e) => e.reason,
        'reason',
        '超时',
      )),
    );
  });

  test('连接建立失败映射为连接失败', () async {
    final decoder = FakeDecoder(_pcm, emptyAfterFirst: true);
    final service = GeminiLiveTranscriptionService(
      socketFactory: (uri) => throw Exception('network down'),
      decoder: decoder,
      setupTimeout: const Duration(milliseconds: 300),
    );

    final future = service.generate(
      track: _track(),
      settings: _settings(),
      sourceHeaders: const {},
    );
    expect(
      () => future,
      throwsA(isA<TranslationSubtitleException>().having(
        (e) => e.reason,
        'reason',
        '连接失败',
      )),
    );
  });

  test('缺少 API Key 直接抛认证失败；非法模型拒绝提交', () async {
    final socket = FakeSocket();
    final decoder = FakeDecoder(_pcm, emptyAfterFirst: true);
    final service = _service(socket, decoder);

    await expectLater(
      () => service.generate(
        track: _track(),
        settings: _settings(apiKey: ''),
        sourceHeaders: const {},
      ),
      throwsA(isA<TranslationSubtitleException>()),
    );

    await expectLater(
      () => service.generate(
        track: _track(),
        settings: _settings(model: 'not-a-model'),
        sourceHeaders: const {},
      ),
      throwsA(isA<TranslationSubtitleException>()),
    );
  });

  test('多段串行解码：第二段空音频结束，结果保持有效字幕', () async {
    final socket = FakeSocket();
    final decoder = FakeDecoder(_pcm, emptyAfterFirst: true);
    final service = _service(socket, decoder);

    final future = service.generate(
      track: _track(),
      settings: _settings(),
      sourceHeaders: const {},
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    socket.emit(<String, dynamic>{'setupComplete': <String, dynamic>{}});
    socket.emit(<String, dynamic>{
      'serverContent': <String, dynamic>{
        'inputTranscription': <String, dynamic>{'text': 'Segment one'},
      },
      'turnComplete': true,
    });

    final subtitle = await future;
    expect(subtitle, isNotNull);
    expect(subtitle!.transcriptionOnly, isTrue);
    expect(decoder.calls, greaterThanOrEqualTo(1));
  });

  test('翻译失败明确抛出翻译失败原因，不产出原文-only字幕', () async {
    final socket = FakeSocket();
    final decoder = FakeDecoder(_pcm, emptyAfterFirst: true);
    final translator = FakeTranslator(
      error: const TranslationSubtitleException('翻译失败', message: 'HTTP 500：rate limited'),
    );
    final service = _service(socket, decoder, translator: translator);

    final future = service.generate(
      track: _track(),
      settings: _settings(),
      sourceHeaders: const {},
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    socket.emit(<String, dynamic>{'setupComplete': <String, dynamic>{}});
    socket.emit(<String, dynamic>{
      'serverContent': <String, dynamic>{
        'inputTranscription': <String, dynamic>{'text': 'こんにちは'},
        'turnComplete': true,
      },
    });

    await expectLater(
      future,
      throwsA(isA<TranslationSubtitleException>()
          .having((e) => e.reason, 'reason', '翻译失败')
          .having((e) => e.message, 'message', contains('HTTP 500'))),
    );
    expect(translator.calls.single, ['こんにちは']);
  });

  test('发送帧不包含翻译或 TTS 字段（仅纯音频转录）', () async {
    final socket = FakeSocket();
    final decoder = FakeDecoder(_pcm, emptyAfterFirst: true);
    final service = _service(socket, decoder);

    final future = service.generate(
      track: _track(),
      settings: _settings(),
      sourceHeaders: const {},
    );
    await Future<void>.delayed(const Duration(milliseconds: 20));
    socket.emit(<String, dynamic>{'setupComplete': <String, dynamic>{}});
    socket.emit(<String, dynamic>{
      'serverContent': <String, dynamic>{
        'inputTranscription': <String, dynamic>{'text': 'Done'},
        'turnComplete': true,
      },
    });
    await future;

    for (final frame in socket.sent) {
      final decoded = jsonDecode(frame) as Map<String, dynamic>;
      expect(decoded['textGenerationConfig'], isNull);
      expect(decoded['outputAudioTranscription'], isNull);
    }
  });
}
