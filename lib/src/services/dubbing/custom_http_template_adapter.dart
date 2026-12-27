// 自定义 HTTP 模板适配器（方案 §2.2 自定义 HTTP 模板）。
// 由配置 extraBody 中的模板驱动合成请求；支持 {{text}} {{voice}} {{model}} {{format}} {{speed}} {{baseUrl}} 占位。
// 默认不支持克隆；克隆模板可选配置。
import 'dart:convert';
import 'dart:io';

import '../../models/tts_provider.dart';
import 'tts_http_client.dart';
import 'tts_protocol_adapter.dart';

class CustomHttpTemplateAdapter implements TtsProtocolAdapter {
  const CustomHttpTemplateAdapter();

  @override
  TtsProtocolType get protocol => TtsProtocolType.customHttp;

  @override
  TtsProviderCapabilities defaultCapabilities() => const TtsProviderCapabilities(
        supportsVoiceClone: false,
        supportsPresetVoices: false,
        supportsStreaming: false,
        supportsSpeed: true,
        supportedFormats: ['mp3'],
      );

  @override
  bool isCloneConfigured(TtsProviderConfig config) =>
      config.extraBody['cloneUrlTemplate']?.toString().trim().isNotEmpty ?? false;

  /// 占位替换纯函数：把 [template] 中的 `{{key}}` 替换为 [vars] 对应值。
  static String substitute(String template, Map<String, String> vars) {
    var result = template;
    vars.forEach((key, value) {
      result = result.replaceAll('{{$key}}', value);
    });
    return result;
  }

  static Map<String, String> _variables(
    TtsProviderConfig config,
    TtsSynthesisRequest request,
  ) {
    return <String, String>{
      'text': request.text,
      'voice': request.remoteVoiceId,
      'model': request.modelOverride ?? config.model,
      'format': request.format.isEmpty ? 'mp3' : request.format,
      'speed': request.speed.toString(),
      'baseUrl': config.baseUrl,
    };
  }

  Map<String, Object?> _buildBody(
    TtsProviderConfig config,
    TtsSynthesisRequest request,
  ) {
    final vars = _variables(config, request);
    final template = config.extraBody['bodyTemplate'];
    if (template is Map) {
      return template.map((key, value) {
        if (value is String) {
          return MapEntry(key.toString(), substitute(value, vars));
        }
        return MapEntry(key.toString(), value);
      });
    }
    if (template is String && template.trim().isNotEmpty) {
      final expanded = substitute(template, vars);
      final decoded = jsonDecode(expanded);
      if (decoded is Map<String, Object?>) return decoded;
    }
    return <String, Object?>{'text': request.text, 'voice': request.remoteVoiceId};
  }

  String _resolveUrl(TtsProviderConfig config, String? template, String fallback) {
    final raw = (template ?? fallback).toString();
    final vars = <String, String>{'baseUrl': config.baseUrl};
    return substitute(raw, vars);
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
        message: '自定义 HTTP 模板默认不支持音色克隆；如需克隆请配置 cloneUrlTemplate',
      );
    }
    final sampleFile = File(samplePath);
    final bytes = sampleFile.existsSync()
        ? sampleFile.readAsBytesSync()
        : const <int>[];
    final filename = sampleFile.uri.pathSegments.isEmpty
        ? 'sample.wav'
        : sampleFile.uri.pathSegments.last;
    final method =
        config.extraBody['cloneMethod']?.toString() ?? 'POST';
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
      method: method,
      url: _resolveUrl(config, config.extraBody['cloneUrlTemplate']?.toString(), ''),
      headers: {...config.extraHeaders},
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
    final method = config.extraBody['method']?.toString() ?? 'POST';
    final url = _resolveUrl(
      config,
      config.extraBody['synthesizeUrlTemplate']?.toString(),
      config.baseUrl,
    );
    return TtsHttpRequest(
      method: method,
      url: url,
      headers: {...config.extraHeaders},
      jsonBody: _buildBody(config, request),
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
    if (contentType.contains('mp3') || contentType.contains('mpeg')) return 'mp3';
    if (contentType.contains('wav')) return 'wav';
    if (contentType.contains('opus') || contentType.contains('ogg')) return 'opus';
    return 'mp3';
  }
}
