import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/tts_provider.dart';
import 'package:kikoeru_flutter/src/services/dubbing/custom_http_template_adapter.dart';
import 'package:kikoeru_flutter/src/services/dubbing/elevenlabs_adapter.dart';
import 'package:kikoeru_flutter/src/services/dubbing/fish_audio_adapter.dart';
import 'package:kikoeru_flutter/src/services/dubbing/minimax_adapter.dart';
import 'package:kikoeru_flutter/src/services/dubbing/openai_speech_adapter.dart';
import 'package:kikoeru_flutter/src/services/dubbing/tts_http_client.dart';

/// 记录请求的 mock 客户端；响应由 [responder] 注入。
class MockTtsHttpClient implements TtsHttpClient {
  MockTtsHttpClient({this.responder});

  final TtsHttpResponse Function(TtsHttpRequest request)? responder;
  final List<TtsHttpRequest> requests = <TtsHttpRequest>[];

  @override
  Future<TtsHttpResponse> send(TtsHttpRequest request) async {
    requests.add(request);
    return responder?.call(request) ??
        TtsHttpResponse(
          statusCode: 200,
          headers: const <String, String>{},
          bodyBytes: Uint8List(0),
        );
  }
}

TtsProviderConfig _fishConfig({
  String apiKey = '',
  String proxyToken = '',
  String baseUrl = 'https://api.fish.audio',
}) =>
    TtsProviderConfig(
      id: 'fish-default',
      name: 'Fish Audio',
      protocol: TtsProtocolType.fishAudio,
      baseUrl: baseUrl,
      model: 's3-pro-free',
      apiKey: apiKey,
      proxyToken: proxyToken,
    );

TtsProviderConfig _openAiConfig({
  String cloneEndpoint = '',
  String cloneAudioField = 'voices',
  String cloneVoiceIdPath = '_id',
}) =>
    TtsProviderConfig(
      id: 'openai-1',
      name: 'OpenAI 兼容',
      protocol: TtsProtocolType.openAiCompatible,
      baseUrl: 'https://api.openai.com/v1',
      model: 'gpt-4o-mini-tts',
      apiKey: 'test-key',
      cloneEndpointTemplate: cloneEndpoint,
      cloneAudioField: cloneAudioField,
      cloneVoiceIdJsonPath: cloneVoiceIdPath,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Fish Audio 适配器', () {
    test('克隆 multipart 字段齐全，voices 文件已挂载', () async {
      final tempDir = await Directory.systemTemp.createTemp('tts-fish-clone');
      final sample = File('${tempDir.path}/sample.wav');
      await sample.writeAsBytes(Uint8List.fromList([1, 2, 3, 4]));

      const adapter = FishAudioAdapter();
      final config = _fishConfig();
      final request = adapter.buildCloneRequest(
        config: config,
        samplePath: sample.path,
        title: '测试音色',
        description: '描述',
      );

      expect(request.method, 'POST');
      expect(request.url, 'https://api.fish.audio/model');
      expect(request.formFields!['type'], 'tts');
      expect(request.formFields!['title'], '测试音色');
      expect(request.formFields!['visibility'], 'private');
      expect(request.formFields!['train_mode'], 'fast');
      expect(request.formFields!['enhance_audio_quality'], 'true');
      expect(request.formFields!['description'], '描述');
      expect(request.files!['voices']!.bytes, [1, 2, 3, 4]);

      await tempDir.delete(recursive: true);
    });

    test('合成模型走请求头，body 含 reference_id/format/bitrate/latency，语速非 1 时带 prosody',
        () {
      const adapter = FishAudioAdapter();
      final config = _fishConfig();
      const request = TtsSynthesisRequest(
        text: '你好世界',
        remoteVoiceId: 'voice-123',
        format: 'mp3',
        speed: 1.2,
      );

      final httpRequest = adapter.buildSynthesizeRequest(
        config: config,
        request: request,
      );

      expect(httpRequest.url, 'https://api.fish.audio/v1/tts');
      expect(httpRequest.headers['model'], 's3-pro-free');
      // apiKey 为空且 proxyToken 为空，不发送鉴权头。
      expect(httpRequest.headers.containsKey('Authorization'), isFalse);
      expect(httpRequest.headers.containsKey('X-Kikoflu-Token'), isFalse);
      final body = httpRequest.jsonBody!;
      expect(body['text'], '你好世界');
      expect(body['reference_id'], 'voice-123');
      expect(body['format'], 'mp3');
      expect(body['mp3_bitrate'], 128);
      expect(body['latency'], 'normal');
      expect(body['prosody'], {'speed': 1.2});
    });

    test('apiKey 非空时合成与克隆请求都携带 Bearer 鉴权头', () async {
      const adapter = FishAudioAdapter();
      final config = _fishConfig(apiKey: 'test-key');
      const request = TtsSynthesisRequest(
        text: 'x',
        remoteVoiceId: 'v',
      );
      final synth = adapter.buildSynthesizeRequest(config: config, request: request);
      expect(synth.headers['Authorization'], 'Bearer test-key');

      final tempDir = await Directory.systemTemp.createTemp('tts-fish-auth');
      final sample = File('${tempDir.path}/sample.wav');
      await sample.writeAsBytes(Uint8List.fromList([1, 2]));
      final clone = adapter.buildCloneRequest(
        config: config,
        samplePath: sample.path,
        title: 't',
      );
      expect(clone.headers['Authorization'], 'Bearer test-key');
      await tempDir.delete(recursive: true);
    });

    test('apiKey 为空、proxyToken 非空时携带代理令牌头，否则不发鉴权头', () {
      const adapter = FishAudioAdapter();
      final tokenConfig = _fishConfig(proxyToken: 'proxy-token');
      const request = TtsSynthesisRequest(text: 'x', remoteVoiceId: 'v');
      final tokenReq = adapter.buildSynthesizeRequest(config: tokenConfig, request: request);
      expect(tokenReq.headers['X-Kikoflu-Token'], 'proxy-token');
      expect(tokenReq.headers.containsKey('Authorization'), isFalse);

      final emptyConfig = _fishConfig();
      final emptyReq = adapter.buildSynthesizeRequest(config: emptyConfig, request: request);
      expect(emptyReq.headers.containsKey('Authorization'), isFalse);
      expect(emptyReq.headers.containsKey('X-Kikoflu-Token'), isFalse);
    });

    test('baseUrl 带 /fish 路径前缀时，端点正确拼接到前缀之后', () async {
      const adapter = FishAudioAdapter();
      final config = _fishConfig(baseUrl: 'https://example.com/fish/');
      const request = TtsSynthesisRequest(text: 'x', remoteVoiceId: 'v');
      final synth = adapter.buildSynthesizeRequest(config: config, request: request);
      expect(synth.url, 'https://example.com/fish/v1/tts');

      final tempDir = await Directory.systemTemp.createTemp('tts-fish-prefix');
      final sample = File('${tempDir.path}/sample.wav');
      await sample.writeAsBytes(Uint8List.fromList([1, 2]));
      final clone = adapter.buildCloneRequest(
        config: config,
        samplePath: sample.path,
        title: 't',
      );
      expect(clone.url, 'https://example.com/fish/model');
      await tempDir.delete(recursive: true);
    });

    test('克隆响应解析 _id / id / voice.id', () {
      const adapter = FishAudioAdapter();
      final config = _fishConfig();

      TtsHttpResponse responseOf(String json) => TtsHttpResponse(
            statusCode: 200,
            headers: const <String, String>{},
            bodyBytes: Uint8List.fromList(json.codeUnits),
          );

      expect(
        adapter.parseCloneVoiceId(config, responseOf('{"_id":"a1"}')),
        'a1',
      );
      expect(
        adapter.parseCloneVoiceId(config, responseOf('{"id":"b2"}')),
        'b2',
      );
      expect(
        adapter.parseCloneVoiceId(
            config, responseOf('{"voice":{"id":"c3"}}')),
        'c3',
      );
    });
  });

  group('OpenAI 兼容适配器', () {
    test('合成 payload 含 model/input/voice/response_format/speed', () {
      const adapter = OpenAiCompatSpeechAdapter();
      final config = _openAiConfig();
      const request = TtsSynthesisRequest(
        text: '你好',
        remoteVoiceId: 'alloy',
        format: 'wav',
        speed: 0.9,
      );
      final httpRequest = adapter.buildSynthesizeRequest(
        config: config,
        request: request,
      );
      expect(httpRequest.url, 'https://api.openai.com/v1/audio/speech');
      final body = httpRequest.jsonBody!;
      expect(body['model'], 'gpt-4o-mini-tts');
      expect(body['input'], '你好');
      expect(body['voice'], 'alloy');
      expect(body['response_format'], 'wav');
      expect(body['speed'], 0.9);
    });

    test('默认不支持克隆；配置扩展三项后才标记支持', () {
      final plain = _openAiConfig();
      expect(plain.capabilities.supportsVoiceClone, isFalse);
      expect(plain.capabilities.supportsPresetVoices, isTrue);

      final extended = _openAiConfig(
        cloneEndpoint: '{baseUrl}/voices/clone',
        cloneAudioField: 'file',
        cloneVoiceIdPath: 'voice.id',
      );
      expect(extended.capabilities.supportsVoiceClone, isTrue);
    });

    test('未配置克隆扩展时构建克隆请求抛 TtsException', () async {
      const adapter = OpenAiCompatSpeechAdapter();
      final config = _openAiConfig();
      final tempDir = await Directory.systemTemp.createTemp('tts-oai-clone');
      final sample = File('${tempDir.path}/sample.wav');
      await sample.writeAsBytes(Uint8List(0));

      expect(
        () => adapter.buildCloneRequest(
          config: config,
          samplePath: sample.path,
          title: 't',
        ),
        throwsA(isA<TtsException>()),
      );
      await tempDir.delete(recursive: true);
    });

    test('配置扩展后克隆请求指向模板端点并挂载文件', () async {
      const adapter = OpenAiCompatSpeechAdapter();
      final config = _openAiConfig(
        cloneEndpoint: '{baseUrl}/voices/clone',
        cloneAudioField: 'file',
      );
      final tempDir = await Directory.systemTemp.createTemp('tts-oai-clone2');
      final sample = File('${tempDir.path}/sample.wav');
      await sample.writeAsBytes(Uint8List.fromList([9, 9]));

      final request = adapter.buildCloneRequest(
        config: config,
        samplePath: sample.path,
        title: 't',
      );
      expect(request.url, 'https://api.openai.com/v1/voices/clone');
      expect(request.files!['file']!.bytes, [9, 9]);
      await tempDir.delete(recursive: true);
    });
  });

  group('占位适配器 ElevenLabs / MiniMax', () {
    test('调用合成/克隆构建抛 UnimplementedError', () {
      const eleven = ElevenLabsAdapter();
      const mini = MiniMaxAdapter();
      const config = TtsProviderConfig(
        id: 'x',
        name: 'x',
        protocol: TtsProtocolType.elevenLabs,
      );
      const request = TtsSynthesisRequest(text: 'a', remoteVoiceId: 'v');

      expect(
        () => eleven.buildSynthesizeRequest(config: config, request: request),
        throwsA(isA<UnimplementedError>()),
      );
      expect(
        () => mini.buildSynthesizeRequest(config: config, request: request),
        throwsA(isA<UnimplementedError>()),
      );
    });

    test('声明克隆能力但执行未实现', () {
      expect(const ElevenLabsAdapter().defaultCapabilities().supportsVoiceClone,
          isTrue);
      expect(const MiniMaxAdapter().defaultCapabilities().supportsVoiceClone,
          isTrue);
    });
  });

  group('自定义 HTTP 模板适配器', () {
    test('占位符 {{text}} {{voice}} {{model}} {{format}} {{speed}} 被替换', () {
      final substituted = CustomHttpTemplateAdapter.substitute(
        'model={{model}} voice={{voice}} text={{text}} format={{format}} speed={{speed}}',
        const {
          'text': '你好',
          'voice': 'v1',
          'model': 'm1',
          'format': 'mp3',
          'speed': '1.1',
        },
      );
      expect(substituted, 'model=m1 voice=v1 text=你好 format=mp3 speed=1.1');
    });

    test('合成请求 URL 与 body 按模板填充', () {
      const config = TtsProviderConfig(
        id: 'custom-1',
        name: '自定义',
        protocol: TtsProtocolType.customHttp,
        baseUrl: 'https://example.com/tts',
        model: 'm1',
        extraBody: <String, Object?>{
          'method': 'POST',
          'synthesizeUrlTemplate': '{{baseUrl}}/speak',
          'bodyTemplate': {
            'input': '{{text}}',
            'speaker': '{{voice}}',
            'model': '{{model}}',
          },
        },
      );
      const adapter = CustomHttpTemplateAdapter();
      const request = TtsSynthesisRequest(
        text: '台词',
        remoteVoiceId: 'spk-2',
        format: 'mp3',
        speed: 1.0,
      );
      final httpRequest = adapter.buildSynthesizeRequest(
        config: config,
        request: request,
      );
      expect(httpRequest.url, 'https://example.com/tts/speak');
      expect(httpRequest.jsonBody!['input'], '台词');
      expect(httpRequest.jsonBody!['speaker'], 'spk-2');
      expect(httpRequest.jsonBody!['model'], 'm1');
    });
  });
}
