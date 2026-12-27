// 逐句配音合成器（方案 §2.3 DubbingSynthesizer）。
// 缓存命中直接返回文件；同一缓存键并发请求共用 Future 去重；未命中调网关合成后写缓存。
import 'dart:async';
import 'dart:io';

import '../../models/tts_provider.dart';
import '../tts_cache_service.dart';
import 'tts_gateway.dart';

class DubbingSynthesizer {
  DubbingSynthesizer({
    required TtsGateway gateway,
    required TtsCacheService cache,
  })  : _gateway = gateway,
        _cache = cache;

  final TtsGateway _gateway;
  final TtsCacheService _cache;

  /// 进行中的合成请求去重表：缓存键 → Future<File>。
  final Map<String, Future<File>> _pending = {};

  String _keyOf(
    TtsProviderConfig config,
    String remoteVoiceId,
    String text,
    String format,
    double speed,
  ) =>
      _cache.computeKey(
        config: config,
        remoteVoiceId: remoteVoiceId,
        text: text,
        format: format,
        speed: speed,
      );

  /// 仅查询缓存，不触发合成。
  Future<File?> cachedFile({
    required TtsProviderConfig config,
    required String remoteVoiceId,
    required String text,
    String format = 'mp3',
    double speed = 1.0,
  }) {
    return _cache.get(_keyOf(config, remoteVoiceId, text, format, speed));
  }

  /// 合成到文件：命中缓存直接返回；并发同 key 共用 Future；未命中调网关后写缓存。
  Future<File> synthesizeToFile({
    required TtsProviderConfig config,
    required String remoteVoiceId,
    required String text,
    String format = 'mp3',
    double speed = 1.0,
    String? modelOverride,
  }) async {
    final key = _keyOf(config, remoteVoiceId, text, format, speed);
    final existing = _pending[key];
    if (existing != null) return existing;

    final completer = Completer<File>();
    _pending[key] = completer.future;

    final cached = await _cache.get(key);
    if (cached != null) {
      completer.complete(cached);
      return cached;
    }

    try {
      final request = TtsSynthesisRequest(
        text: text,
        remoteVoiceId: remoteVoiceId,
        format: format,
        speed: speed,
        modelOverride: modelOverride,
      );
      final bytes = await _gateway.synthesize(config: config, request: request);
      // 网关返回裸字节；扩展名按请求格式落盘（pcm/opus 等保持请求格式）。
      final file = await _cache.putBytes(key, bytes, ext: format);
      completer.complete(file);
      return file;
    } catch (error, stackTrace) {
      completer.completeError(error, stackTrace);
      rethrow;
    } finally {
      _pending.remove(key);
    }
  }

  /// 设置身份指纹：controller 据此判断 provider/音色/语速变化后丢弃过期缓存批次。
  String settingsIdentity(TtsProviderConfig config, String remoteVoiceId) {
    return [
      config.protocol.preferenceValue,
      config.baseUrl,
      config.model,
      remoteVoiceId,
    ].join('|');
  }
}
