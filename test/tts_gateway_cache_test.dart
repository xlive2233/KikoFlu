import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/tts_provider.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_synthesizer.dart';
import 'package:kikoeru_flutter/src/services/dubbing/tts_gateway.dart';
import 'package:kikoeru_flutter/src/services/dubbing/tts_http_client.dart';
import 'package:kikoeru_flutter/src/services/tts_cache_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class RecordingHttpClient implements TtsHttpClient {
  RecordingHttpClient({required this.responder});

  final TtsHttpResponse Function(TtsHttpRequest request) responder;
  final List<TtsHttpRequest> requests = <TtsHttpRequest>[];
  int get sendCount => requests.length;

  @override
  Future<TtsHttpResponse> send(TtsHttpRequest request) async {
    requests.add(request);
    return responder(request);
  }
}

TtsProviderConfig _fishConfig() => const TtsProviderConfig(
      id: 'fish-default',
      name: 'Fish Audio（代理）',
      protocol: TtsProtocolType.fishAudio,
      baseUrl: 'http://127.0.0.1:8787/fish',
      model: 's3-pro-free',
      apiKey: '',
    );

TtsHttpResponse _response(int status,
        {Map<String, String> headers = const <String, String>{},
        List<int> body = const <int>[]}) =>
    TtsHttpResponse(
      statusCode: status,
      headers: headers,
      bodyBytes: Uint8List.fromList(body),
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('网关错误映射', () {
    test('429 标记可重试并保留 provider 错误码', () async {
      final client = RecordingHttpClient(
        responder: (_) => _response(
          429,
          headers: const {'x-fish-error-code': 'concurrency_exceeded'},
        ),
      );
      final gateway = TtsGateway(httpClient: client);

      expect(
        () => gateway.synthesize(
          config: _fishConfig(),
          request: const TtsSynthesisRequest(text: 'a', remoteVoiceId: 'v'),
        ),
        throwsA(
          isA<TtsException>()
              .having((e) => e.retryable, 'retryable', isTrue)
              .having((e) => e.statusCode, 'statusCode', 429)
              .having((e) => e.providerMessage, 'providerMessage',
                  'concurrency_exceeded'),
        ),
      );
    });

    test('402 给出额度上限提示且不可重试', () async {
      final client = RecordingHttpClient(responder: (_) => _response(402));
      final gateway = TtsGateway(httpClient: client);

      Object? error;
      try {
        await gateway.synthesize(
          config: _fishConfig(),
          request: const TtsSynthesisRequest(text: 'a', remoteVoiceId: 'v'),
        );
      } catch (e) {
        error = e;
      }
      expect(error, isA<TtsException>());
      final ex = error as TtsException;
      expect(ex.retryable, isFalse);
      expect(ex.message, contains('额度'));
    });

    test('5xx 标记可重试', () async {
      final client = RecordingHttpClient(responder: (_) => _response(503));
      final gateway = TtsGateway(httpClient: client);

      expect(
        () => gateway.synthesize(
          config: _fishConfig(),
          request: const TtsSynthesisRequest(text: 'a', remoteVoiceId: 'v'),
        ),
        throwsA(isA<TtsException>().having((e) => e.retryable, 'retryable', isTrue)),
      );
    });
  });

  group('缓存键隔离', () {
    test('模型或音色不同 → 缓存键不同；相同参数 → 键相同', () async {
      final prefs = await SharedPreferences.getInstance();
      final tempDir = await Directory.systemTemp.createTemp('tts-cache-key');
      final cache = TtsCacheService(
        prefs: prefs,
        dirProvider: () async => tempDir,
      );
      final config = _fishConfig();

      final baseKey = cache.computeKey(
        config: config,
        remoteVoiceId: 'voice-a',
        text: '同一句台词',
      );
      final otherModelKey = cache.computeKey(
        config: config.copyWith(model: 's3-pro'),
        remoteVoiceId: 'voice-a',
        text: '同一句台词',
      );
      final otherVoiceKey = cache.computeKey(
        config: config,
        remoteVoiceId: 'voice-b',
        text: '同一句台词',
      );
      final sameKey = cache.computeKey(
        config: config,
        remoteVoiceId: 'voice-a',
        text: '同一句台词',
      );

      expect(baseKey, isNot(equals(otherModelKey)));
      expect(baseKey, isNot(equals(otherVoiceKey)));
      expect(baseKey, sameKey);

      await tempDir.delete(recursive: true);
    });
  });

  group('合成器并发去重与命中缓存', () {
    test('同一缓存键并发请求只触发一次网关调用', () async {
      final prefs = await SharedPreferences.getInstance();
      final tempDir = await Directory.systemTemp.createTemp('tts-synth-dedup');
      final cache = TtsCacheService(
        prefs: prefs,
        dirProvider: () async => tempDir,
      );
      final client = RecordingHttpClient(
        responder: (_) => _response(200, body: [0xFF, 0xFB, 0, 1, 2, 3]),
      );
      final gateway = TtsGateway(httpClient: client);
      final synthesizer = DubbingSynthesizer(gateway: gateway, cache: cache);

      final futures = <Future<File>>[
        synthesizer.synthesizeToFile(
          config: _fishConfig(),
          remoteVoiceId: 'voice-a',
          text: '并发台词',
        ),
        synthesizer.synthesizeToFile(
          config: _fishConfig(),
          remoteVoiceId: 'voice-a',
          text: '并发台词',
        ),
      ];
      await Future.wait(futures);

      expect(client.sendCount, 1);
      await tempDir.delete(recursive: true);
    });

    test('命中缓存时不再调用网关', () async {
      final prefs = await SharedPreferences.getInstance();
      final tempDir = await Directory.systemTemp.createTemp('tts-synth-hit');
      final cache = TtsCacheService(
        prefs: prefs,
        dirProvider: () async => tempDir,
      );
      final key = cache.computeKey(
        config: _fishConfig(),
        remoteVoiceId: 'voice-a',
        text: '缓存台词',
      );
      await cache.putBytes(key, Uint8List.fromList([1, 2, 3]), ext: 'mp3');

      final client = RecordingHttpClient(responder: (_) => _response(200));
      final gateway = TtsGateway(httpClient: client);
      final synthesizer = DubbingSynthesizer(gateway: gateway, cache: cache);

      final file = await synthesizer.synthesizeToFile(
        config: _fishConfig(),
        remoteVoiceId: 'voice-a',
        text: '缓存台词',
      );
      expect(await file.exists(), isTrue);
      expect(client.sendCount, 0);
      await tempDir.delete(recursive: true);
    });
  });

  group('缓存过期清理', () {
    test('pruneExpired 删除超过 30 天的条目', () async {
      final prefs = await SharedPreferences.getInstance();
      final tempDir = await Directory.systemTemp.createTemp('tts-cache-expire');
      final cache = TtsCacheService(
        prefs: prefs,
        dirProvider: () async => tempDir,
      );
      final key = cache.computeKey(
        config: _fishConfig(),
        remoteVoiceId: 'voice-a',
        text: '过期台词',
      );
      final file = await cache.putBytes(key, Uint8List.fromList([7, 7]), ext: 'mp3');

      // 把 meta 时间改到 31 天前。
      final old = DateTime.now()
          .subtract(const Duration(days: 31))
          .millisecondsSinceEpoch;
      await prefs.setInt('tts_audio_cache_meta_$key', old);

      final removed = await cache.pruneExpired();
      expect(removed, 1);
      expect(await file.exists(), isFalse);
      await tempDir.delete(recursive: true);
    });
  });
}
