// TTS 网关（方案 §2.2 TtsGateway）。
// 负责：按协议选适配器、能力校验、克隆/合成调度、HTTP 错误码到 TtsException 的映射。
// 不在此处打印任何密钥；对外暴露的日志辅助方法会剥离敏感请求头。
import 'dart:typed_data';

import '../../models/tts_provider.dart';
import 'tts_http_client.dart';
import 'tts_protocol_adapter.dart';
import 'tts_protocol_registry.dart';

class TtsGateway {
  TtsGateway({
    TtsHttpClient? httpClient,
    List<TtsProtocolAdapter>? adapters,
  })  : _httpClient = httpClient ?? DioTtsHttpClient(),
        _registry = TtsProtocolRegistry(adapters: adapters);

  final TtsHttpClient _httpClient;
  final TtsProtocolRegistry _registry;

  TtsProtocolAdapter adapterFor(TtsProtocolType protocol) =>
      _registry.adapterFor(protocol);

  /// 最终能力：配置覆盖优先，否则按协议默认能力推导。
  TtsProviderCapabilities capabilitiesFor(TtsProviderConfig config) =>
      config.capabilities;

  /// 克隆音色。先校验能力；不支持克隆直接抛 [TtsException]。
  Future<TtsCloneResult> cloneVoice({
    required TtsProviderConfig config,
    required String samplePath,
    required String title,
    String? description,
  }) async {
    final capabilities = capabilitiesFor(config);
    if (!capabilities.supportsVoiceClone) {
      throw TtsException(
        message: '当前 TTS 协议不支持音色克隆',
        providerMessage: 'protocol=${config.protocol.preferenceValue}',
      );
    }
    final adapter = adapterFor(config.protocol);
    final request = adapter.buildCloneRequest(
      config: config,
      samplePath: samplePath,
      title: title,
      description: description,
    );
    final response = await _httpClient.send(request);
    _ensureSuccess(response);
    final remoteVoiceId = adapter.parseCloneVoiceId(config, response);
    return TtsCloneResult(remoteVoiceId: remoteVoiceId, raw: null);
  }

  /// 合成音频，返回二进制字节。
  Future<Uint8List> synthesize({
    required TtsProviderConfig config,
    required TtsSynthesisRequest request,
  }) async {
    final adapter = adapterFor(config.protocol);
    final httpRequest = adapter.buildSynthesizeRequest(
      config: config,
      request: request,
    );
    final response = await _httpClient.send(httpRequest);
    _ensureSuccess(response);
    return response.bodyBytes;
  }

  /// 非 2xx 错误映射：429/5xx retryable=true；402 给出额度上限提示；
  /// `x-fish-error-code` 响应头写入 providerMessage。
  void _ensureSuccess(TtsHttpResponse response) {
    final status = response.statusCode;
    if (status >= 200 && status < 300) return;

    final providerErrorCode = response.headers['x-fish-error-code'];
    String message;
    bool retryable;
    switch (status) {
      case 402:
        message = 'TTS 额度/费用上限已触发（402），请检查套餐额度或更换模型';
        retryable = false;
        break;
      case 429:
        message = 'TTS 请求过于频繁（429），请稍后重试';
        retryable = true;
        break;
      default:
        if (status >= 500) {
          message = 'TTS 服务端错误（$status），可重试';
          retryable = true;
        } else {
          message = 'TTS 请求失败（$status）';
          retryable = false;
        }
    }

    throw TtsException(
      message: message,
      statusCode: status,
      providerMessage: providerErrorCode ?? response.bodyText,
      retryable: retryable,
    );
  }

  /// 日志辅助：剥离 Authorization / 代理令牌等敏感头，避免进日志。
  static Map<String, String> redactHeaders(Map<String, String> headers) {
    final redacted = <String, String>{};
    headers.forEach((name, value) {
      final lower = name.toLowerCase();
      if (lower == 'authorization' ||
          lower == 'proxy-authorization' ||
          lower == 'x-kikoflu-token' ||
          lower == 'cookie') {
        redacted[name] = '<redacted>';
      } else {
        redacted[name] = value;
      }
    });
    return redacted;
  }
}
