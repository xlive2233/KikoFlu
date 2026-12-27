// Fish Audio 原生协议适配器（方案 §2.2 Fish Audio 要点）。
// 克隆：POST {base}/model（multipart）；合成：POST {base}/v1/tts（JSON，模型走请求头）。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../models/tts_provider.dart';
import 'tts_http_client.dart';
import 'tts_protocol_adapter.dart';

class FishAudioAdapter implements TtsProtocolAdapter {
  const FishAudioAdapter();

  @override
  TtsProtocolType get protocol => TtsProtocolType.fishAudio;

  @override
  TtsProviderCapabilities defaultCapabilities() => const TtsProviderCapabilities(
        supportsVoiceClone: true,
        supportsPresetVoices: true,
        supportsStreaming: false,
        supportsSpeed: true,
        supportedFormats: ['mp3', 'wav', 'pcm', 'opus'],
      );

  @override
  bool isCloneConfigured(TtsProviderConfig config) => true;

  /// 组装鉴权与自定义请求头。
  /// apiKey 非空 → `Authorization: Bearer <apiKey>`；apiKey 为空且 proxyToken 非空 →
  /// `X-Kikoflu-Token: <proxyToken>`；两者都空则不发鉴权头（上游 401 由 UI 提示填 key）。
  static Map<String, String> buildHeaders(
    TtsProviderConfig config, {
    String? model,
  }) {
    final headers = <String, String>{...config.extraHeaders};
    if (config.apiKey.isNotEmpty) {
      headers['Authorization'] = 'Bearer ${config.apiKey}';
    } else if (config.proxyToken.isNotEmpty) {
      headers['X-Kikoflu-Token'] = config.proxyToken;
    }
    if (model != null && model.isNotEmpty) {
      headers['model'] = model;
    }
    return headers;
  }

  /// 组装合成 JSON body（纯静态，便于单测断言）。
  static Map<String, Object?> buildSynthesizeBody(TtsSynthesisRequest request) {
    final body = <String, Object?>{
      'text': request.text,
      'reference_id': request.remoteVoiceId,
      'format': request.format.isEmpty ? 'mp3' : request.format,
      'mp3_bitrate': 128,
      'latency': 'normal',
    };
    if (request.speed != 1.0) {
      body['prosody'] = <String, Object?>{'speed': request.speed};
    }
    return body;
  }

  @override
  TtsHttpRequest buildCloneRequest({
    required TtsProviderConfig config,
    required String samplePath,
    required String title,
    String? description,
  }) {
    final sampleFile = File(samplePath);
    final bytes = sampleFile.existsSync()
        ? sampleFile.readAsBytesSync()
        : const <int>[];
    final filename = sampleFile.uri.pathSegments.isEmpty
        ? 'sample.wav'
        : sampleFile.uri.pathSegments.last;

    final fields = <String, String>{
      'type': 'tts',
      'title': title,
      'visibility': 'private',
      'train_mode': 'fast',
      'enhance_audio_quality': 'true',
    };
    if (description != null && description.isNotEmpty) {
      fields['description'] = description;
    }

    final files = <String, TtsMultipartFile>{
      config.cloneAudioField.isEmpty ? 'voices' : config.cloneAudioField:
          TtsMultipartFile(
        field: config.cloneAudioField.isEmpty ? 'voices' : config.cloneAudioField,
        filename: filename,
        bytes: bytes,
        contentType: 'audio/wav',
      ),
    };

    return TtsHttpRequest(
      method: 'POST',
      url: joinBaseUrl(config.baseUrl, '/model'),
      headers: buildHeaders(config),
      formFields: fields,
      files: files,
      timeout: const Duration(seconds: 30),
    );
  }

  @override
  TtsHttpRequest buildSynthesizeRequest({
    required TtsProviderConfig config,
    required TtsSynthesisRequest request,
  }) {
    final model = request.modelOverride ?? config.model;
    return TtsHttpRequest(
      method: 'POST',
      url: joinBaseUrl(config.baseUrl, '/v1/tts'),
      headers: buildHeaders(config, model: model),
      jsonBody: buildSynthesizeBody(request),
      timeout: const Duration(seconds: 60),
    );
  }

  @override
  String parseCloneVoiceId(TtsProviderConfig config, TtsHttpResponse response) {
    Map<String, Object?>? data;
    try {
      final decoded = jsonDecode(response.bodyText);
      if (decoded is Map<String, Object?>) data = decoded;
    } catch (_) {
      data = null;
    }
    if (data == null) {
      throw TtsException(
        message: '克隆响应不是有效 JSON',
        statusCode: response.statusCode,
        providerMessage: response.bodyText,
      );
    }
    String? voiceId;
    final customPath = config.cloneVoiceIdJsonPath.trim();
    if (customPath.isNotEmpty && customPath != '_id') {
      voiceId = _readPath(data, customPath);
    }
    voiceId ??= data['_id']?.toString();
    voiceId ??= data['id']?.toString();
    final voice = data['voice'];
    if (voice is Map<String, Object?>) {
      voiceId ??= voice['_id']?.toString();
      voiceId ??= voice['id']?.toString();
    }
    if (voiceId == null || voiceId.isEmpty) {
      throw TtsException(
        message: '克隆响应中未找到音色 ID',
        statusCode: response.statusCode,
        providerMessage: response.bodyText,
      );
    }
    return voiceId;
  }

  static String? _readPath(Map<String, Object?> data, String path) {
    final segments = path.split('.');
    Object? current = data;
    for (final segment in segments) {
      if (current is Map<String, Object?>) {
        current = current[segment];
      } else {
        return null;
      }
    }
    return current?.toString();
  }

  @override
  String detectAudioExtension(TtsHttpResponse response) {
    final contentType =
        response.headers['content-type']?.toLowerCase() ?? '';
    if (contentType.contains('mpeg') || contentType.contains('mp3')) {
      return 'mp3';
    }
    if (contentType.contains('wav')) return 'wav';
    if (contentType.contains('opus') || contentType.contains('ogg')) {
      return 'opus';
    }
    if (contentType.contains('pcm') || contentType.contains('l16')) {
      return 'pcm';
    }
    return _magicExtension(response.bodyBytes) ?? 'mp3';
  }

  static String? _magicExtension(Uint8List bytes) {
    if (bytes.length < 4) return null;
    // MP3: ID3 标签或 MPEG 帧头 0xFF 0xFx
    if (bytes[0] == 0x49 && bytes[1] == 0x44 && bytes[2] == 0x33) return 'mp3';
    if (bytes[0] == 0xFF && (bytes[1] & 0xE0) == 0xE0) return 'mp3';
    // WAV: RIFF....WAVE
    if (bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46) {
      return 'wav';
    }
    // Ogg（Opus/Vorbis）
    if (bytes[0] == 0x4F && bytes[1] == 0x67 && bytes[2] == 0x67 && bytes[3] == 0x53) {
      return 'opus';
    }
    return null;
  }
}
