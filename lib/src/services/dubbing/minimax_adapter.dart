// MiniMax 占位适配器（方案 §2.2 占位适配器）。
// 仅实现协议标识、默认能力与克隆配置判定；请求构建抛 UnimplementedError。
// 注意：MiniMax 克隆音色 7 天未用会被回收（调研备注）。
import '../../models/tts_provider.dart';
import 'tts_http_client.dart';
import 'tts_protocol_adapter.dart';

class MiniMaxAdapter implements TtsProtocolAdapter {
  const MiniMaxAdapter();

  /// 默认 baseUrl，供设置页占位提示；实际值以配置 baseUrl 为准。
  static const String defaultBaseUrl = 'https://api.minimax.chat/v1';

  @override
  TtsProtocolType get protocol => TtsProtocolType.miniMax;

  @override
  TtsProviderCapabilities defaultCapabilities() => const TtsProviderCapabilities(
        supportsVoiceClone: true,
        supportsPresetVoices: true,
        supportsStreaming: false,
        supportsSpeed: true,
        supportedFormats: ['mp3', 'wav'],
      );

  @override
  bool isCloneConfigured(TtsProviderConfig config) => true;

  @override
  TtsHttpRequest buildCloneRequest({
    required TtsProviderConfig config,
    required String samplePath,
    required String title,
    String? description,
  }) {
    throw UnimplementedError('MiniMax 克隆适配器待实现');
  }

  @override
  TtsHttpRequest buildSynthesizeRequest({
    required TtsProviderConfig config,
    required TtsSynthesisRequest request,
  }) {
    throw UnimplementedError('MiniMax 合成适配器待实现');
  }

  @override
  String parseCloneVoiceId(TtsProviderConfig config, TtsHttpResponse response) {
    throw UnimplementedError('MiniMax 克隆响应解析待实现');
  }

  @override
  String detectAudioExtension(TtsHttpResponse response) {
    final contentType =
        response.headers['content-type']?.toLowerCase() ?? '';
    if (contentType.contains('mp3') || contentType.contains('mpeg')) return 'mp3';
    if (contentType.contains('wav')) return 'wav';
    return 'mp3';
  }
}
