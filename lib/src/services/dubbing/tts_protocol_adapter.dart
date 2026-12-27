// TTS 协议适配器抽象（方案 §2.2）。
// 每个协议负责：默认能力、克隆配置判定、克隆请求构建、合成请求构建、响应解析。
import '../../models/tts_provider.dart';
import 'tts_http_client.dart';

abstract class TtsProtocolAdapter {
  /// 协议标识。
  TtsProtocolType get protocol;

  /// 协议默认能力（不含配置覆盖）。
  TtsProviderCapabilities defaultCapabilities();

  /// 该配置是否已具备克隆所需扩展字段。默认 false；OpenAI / custom 覆写。
  bool isCloneConfigured(TtsProviderConfig config) => false;

  /// 构建克隆请求。
  TtsHttpRequest buildCloneRequest({
    required TtsProviderConfig config,
    required String samplePath,
    required String title,
    String? description,
  });

  /// 构建合成请求。
  TtsHttpRequest buildSynthesizeRequest({
    required TtsProviderConfig config,
    required TtsSynthesisRequest request,
  });

  /// 从克隆响应解析远端音色 ID。
  String parseCloneVoiceId(TtsProviderConfig config, TtsHttpResponse response);

  /// 按 Content-Type / magic bytes 推断音频扩展名（mp3/wav/opus/pcm）。
  String detectAudioExtension(TtsHttpResponse response);
}

/// URL 拼接工具：去掉 baseUrl 末尾斜杠，补 endpoint 前导斜杠。
String joinBaseUrl(String baseUrl, String endpoint) {
  final base = baseUrl.replaceAll(RegExp(r'/+$'), '');
  final path = endpoint.startsWith('/') ? endpoint : '/$endpoint';
  return '$base$path';
}

/// 把模板里的 `{baseUrl}` 占位替换为真实 baseUrl。
String expandBaseUrlTemplate(String template, String baseUrl) {
  if (template.isEmpty) return '';
  return template.replaceAll('{baseUrl}', baseUrl.trim());
}
