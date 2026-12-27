// OpenAI 兼容 /audio/speech 适配器（方案 §2.2 OpenAI 兼容要点）。
// 合成：POST {baseUrl}/audio/speech；克隆默认不支持，配置扩展三项后才支持。
import 'dart:convert';
import 'dart:io';

import '../../models/tts_provider.dart';
import 'tts_http_client.dart';
import 'tts_protocol_adapter.dart';

class OpenAiCompatSpeechAdapter implements TtsProtocolAdapter {
  const OpenAiCompatSpeechAdapter();

  @override
  TtsProtocolType get protocol => TtsProtocolType.openAiCompatible;

  @override
  TtsProviderCapabilities defaultCapabilities() => const TtsProviderCapabilities(
        supportsVoiceClone: false,
        supportsPresetVoices: true,
        supportsStreaming: false,
        supportsSpeed: true,
        supportedFormats: ['mp3', 'wav'],
      );

  @override
  bool isCloneConfigured(TtsProviderConfig config) => config.hasCloneExtension;

  static Map<String, String> buildHeaders(TtsProviderConfig config) {
    final headers = <String, String>{...config.extraHeaders};
    if (config.apiKey.isNotEmpty) {
      headers['Authorization'] = 'Bearer ${config.apiKey}';
    }
    if (config.proxyToken.isNotEmpty) {
      headers['X-Kikoflu-Token'] = config.proxyToken;
    }
    headers['Content-Type'] = 'application/json';
    return headers;
  }

  /// 合成 JSON body（纯静态，便于单测断言）。
  static Map<String, Object?> buildSpeechBody(TtsSynthesisRequest request) {
    final body = <String, Object?>{
      'model': request.modelOverride ?? '',
      'input': request.text,
      'voice': request.remoteVoiceId,
      'response_format': request.format.isEmpty ? 'mp3' : request.format,
    };
    if (request.speed != 1.0) {
      body['speed'] = request.speed;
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
    if (!isCloneConfigured(config)) {
      throw const TtsException(
        message: 'OpenAI 兼容协议默认不支持音色克隆；请先配置克隆扩展端点/字段/响应路径',
        providerMessage: '未配置 cloneEndpointTemplate、cloneAudioField、cloneVoiceIdJsonPath',
      );
    }
    final sampleFile = File(samplePath);
    final bytes = sampleFile.existsSync()
        ? sampleFile.readAsBytesSync()
        : const <int>[];
    final filename = sampleFile.uri.pathSegments.isEmpty
        ? 'sample.wav'
        : sampleFile.uri.pathSegments.last;

    final endpoint = expandBaseUrlTemplate(config.cloneEndpointTemplate, config.baseUrl);
    final fields = <String, String>{'title': title};
    if (description != null && description.isNotEmpty) {
      fields['description'] = description;
    }
    final files = <String, TtsMultipartFile>{
      config.cloneAudioField: TtsMultipartFile(
        field: config.cloneAudioField,
        filename: filename,
        bytes: bytes,
        contentType: 'audio/wav',
      ),
    };

    return TtsHttpRequest(
      method: 'POST',
      url: endpoint,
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
    final body = buildSpeechBody(request);
    body['model'] = request.modelOverride ?? config.model;
    return TtsHttpRequest(
      method: 'POST',
      url: joinBaseUrl(config.baseUrl, '/audio/speech'),
      headers: buildHeaders(config),
      jsonBody: body,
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
    final segments = config.cloneVoiceIdJsonPath.split('.');
    Object? current = data;
    for (final segment in segments) {
      if (current is Map<String, Object?>) {
        current = current[segment];
      } else {
        current = null;
        break;
      }
    }
    final voiceId = current?.toString();
    if (voiceId == null || voiceId.isEmpty) {
      throw TtsException(
        message: '克隆响应中未找到音色 ID',
        statusCode: response.statusCode,
        providerMessage: response.bodyText,
      );
    }
    return voiceId;
  }

  @override
  String detectAudioExtension(TtsHttpResponse response) {
    final contentType =
        response.headers['content-type']?.toLowerCase() ?? '';
    if (contentType.contains('mpeg') || contentType.contains('mp3')) return 'mp3';
    if (contentType.contains('wav')) return 'wav';
    if (contentType.contains('opus') || contentType.contains('ogg')) return 'opus';
    return 'mp3';
  }
}
