// VoiceBag 本机 HTTP 配音引擎：实现与 Pokka 引擎同一套 [LocalTtsEngine] 接口，
// 通过注入的 [TtsHttpClient] 调用同机 VoiceBag App 暴露的 loopback HTTP 接口。
//
// 边界：
// - 不下载、不打包模型；模型与音色由 VoiceBag App 管理；
// - 不复制 VoiceBag（AGPL-3.0）源码，仅按其公开 HTTP 协议通信；
// - 走 GET /infer，使用 VoiceBag 当前激活音色（服务端补齐参考音与参考文本），
//   不传 KikoFlu 私有目录下的参考音路径，避免跨应用沙箱读取问题；
// - HTTP 客户端与播放器均可注入，单元测试用 mock 替代，不发真实网络、不依赖原生插件。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../models/audio_track.dart';
import '../../models/lyric/lyric_line.dart';
import 'dubbing_player.dart';
import 'local_pokka_engine.dart' show LocalTtsException;
import 'local_tts_engine.dart';
import 'tts_http_client.dart';
import 'voicebag_config.dart';

/// VoiceBag 引擎实现。
class VoiceBagLocalEngine implements LocalTtsEngine {
  VoiceBagLocalEngine({
    required VoiceBagConfig config,
    required TtsHttpClient httpClient,
    required DubbingAudioPort player,
    Future<Directory> Function()? tempDirProvider,
  })  : _config = config,
        _httpClient = httpClient,
        _player = player,
        _tempDirProvider = tempDirProvider ?? getTemporaryDirectory;

  final VoiceBagConfig _config;
  final TtsHttpClient _httpClient;
  final DubbingAudioPort _player;
  final Future<Directory> Function() _tempDirProvider;

  final StreamController<LocalUtteranceEvent> _events =
      StreamController<LocalUtteranceEvent>.broadcast();

  static const Duration _healthTimeout = Duration(seconds: 5);
  static const Duration _inferTimeout = Duration(seconds: 60);

  /// 激活音色句柄的稳定标识：不绑定任何本机参考音文件。
  static const String activeVoiceKey = 'voicebag-active';
  static const String activeSourceKey = 'voicebag:active';

  @override
  Stream<LocalUtteranceEvent> get events => _events.stream;

  String get _serviceLabel => '${_config.normalizedHost}:${_config.normalizedPort}';

  String _connectionMessage() =>
      '无法连接本机 VoiceBag 服务（$_serviceLabel）。请确认 VoiceBag App 正在运行，并在其设置中开启本地 HTTP API。';

  LocalTtsException _mapNetworkError(Object error) {
    if (error is DioException) {
      switch (error.type) {
        case DioExceptionType.connectionTimeout:
        case DioExceptionType.sendTimeout:
        case DioExceptionType.receiveTimeout:
          return LocalTtsException('连接 VoiceBag 服务超时（$_serviceLabel），请稍后重试。', cause: error);
        default:
          return LocalTtsException(_connectionMessage(), cause: error);
      }
    }
    return LocalTtsException('VoiceBag 服务调用失败：$error', cause: error);
  }

  String _serverErrorMessage(TtsHttpResponse response, String fallback) {
    try {
      final decoded = jsonDecode(response.bodyText);
      if (decoded is Map) {
        final message = decoded['error']?.toString().trim() ?? '';
        if (message.isNotEmpty) return message;
      }
    } catch (_) {
      // 非 JSON 错误体，回退状态码说明。
    }
    final truncated = response.bodyText.trim();
    if (truncated.isNotEmpty) {
      return truncated.length > 200 ? '${truncated.substring(0, 200)}…' : truncated;
    }
    return '$fallback（HTTP ${response.statusCode}）';
  }

  @override
  Future<void> ensureReady({LocalProgressCallback? onProgress}) async {
    onProgress?.call(0.2, '正在连接本机 VoiceBag 服务…');
    final TtsHttpResponse response;
    try {
      response = await _httpClient.send(
        TtsHttpRequest(
          method: 'GET',
          url: '${_config.baseUrl}/health',
          timeout: _healthTimeout,
        ),
      );
    } catch (error) {
      throw _mapNetworkError(error);
    }
    if (response.statusCode != 200) {
      throw LocalTtsException(
        'VoiceBag 服务健康检查未通过：${_serverErrorMessage(response, '健康检查失败')}',
      );
    }
    try {
      final decoded = jsonDecode(response.bodyText);
      if (decoded is Map && decoded['ok'] == true) {
        onProgress?.call(1.0, 'VoiceBag 服务已就绪');
        return;
      }
    } catch (_) {
      // 响应体非 JSON 时按服务未就绪处理。
    }
    throw LocalTtsException('VoiceBag 服务未就绪，请检查 App 内本地 API 开关。');
  }

  @override
  Future<LocalVoiceHandle> provisionVoice({
    required AudioTrack track,
    required List<LyricLine> lyrics,
    LocalProgressCallback? onProgress,
  }) async {
    // VoiceBag 使用 App 内当前激活音色，不需要本机切片参考音；
    // 句柄仅承载稳定标识，voicePath 留空表示无本机参考文件。
    onProgress?.call(1.0, '使用 VoiceBag 当前激活音色');
    return LocalVoiceHandle(
      sourceKey: activeSourceKey,
      voiceKey: activeVoiceKey,
      voicePath: '',
      voiceBytes: Uint8List.fromList(const <int>[]),
      reused: false,
      referenceText: null,
    );
  }

  @override
  Future<void> speak({
    required String text,
    required LocalVoiceHandle voice,
    required String utteranceId,
    String language = 'zh',
    List<String> prefetchTexts = const [],
  }) async {
    final params = <String, String>{};
    void putIfNonblank(String key, String value) {
      final normalized = value.trim();
      if (normalized.isNotEmpty) params[key] = normalized;
    }

    putIfNonblank('backendId', _config.backendId);
    putIfNonblank('variant', _config.variant);
    putIfNonblank('backend', _config.backend);
    putIfNonblank('modelId', _config.modelId);
    putIfNonblank('language', language);
    params['text'] = text.trim();

    final host = _config.normalizedHost;
    final authority = host.contains(':') ? host : '$host:${_config.normalizedPort}';
    final uri = Uri.http(authority, '/infer', params);

    final TtsHttpResponse response;
    try {
      response = await _httpClient.send(
        TtsHttpRequest(
          method: 'GET',
          url: uri.toString(),
          timeout: _inferTimeout,
        ),
      );
    } catch (error) {
      throw _mapNetworkError(error);
    }

    if (response.statusCode != 200) {
      throw LocalTtsException(
        'VoiceBag 合成失败：${_serverErrorMessage(response, '合成请求被拒绝')}',
      );
    }

    final tempDir = await _tempDirProvider();
    final outputFile = File(
      p.join(
        tempDir.path,
        'voicebag_${utteranceId}_${DateTime.now().millisecondsSinceEpoch}.wav',
      ),
    );
    await outputFile.writeAsBytes(response.bodyBytes, flush: true);

    _events.add(LocalUtteranceStarted(utteranceId));
    await _player.playFile(outputFile);
    _events.add(LocalUtteranceDone(utteranceId));
  }

  @override
  Future<void> stop() async {
    try {
      await _player.stop();
    } catch (_) {
      // 播放器停止失败不阻断后续合成。
    }
    // best-effort 取消服务端正在进行的推理；失败忽略，不抛出。
    try {
      await _httpClient.send(
        TtsHttpRequest(
          method: 'POST',
          url: '${_config.baseUrl}/cancel',
          timeout: const Duration(seconds: 3),
        ),
      );
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    await _events.close();
  }
}
