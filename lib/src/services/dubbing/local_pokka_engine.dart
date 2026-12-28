// 端内 Pokka Mini 引擎实现：通过 MethodChannel 对接 Android 原生 Rust 运行时，
// 负责模型准备、自动切片克隆、流式合成播放与事件回传。
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../models/audio_track.dart';
import '../../models/lyric/lyric_line.dart';
import '../storage_service.dart';
import 'local_tts_engine.dart';
import 'local_voice_cache.dart';
import 'local_voice_provisioner.dart';
import 'pokka_model_manager.dart';
import 'reference_voice_extractor.dart';

/// 本地引擎调用异常（中文可读消息）。
class LocalTtsException implements Exception {
  LocalTtsException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

/// Android 端内 Pokka Mini 引擎。
class PokkaMiniEngine implements LocalTtsEngine {
  PokkaMiniEngine({
    required LocalAudioEnsurer ensureLocalAudio,
    PokkaModelManager? modelManager,
    LocalVoiceCache? voiceCache,
    ReferenceVoiceExtractor? extractor,
    MethodChannel? channel,
    Future<Directory> Function()? documentsDirProvider,
    int referenceDenoiseLevel = 0,
    bool referenceTrimSilence = false,
    String referenceProcessingOrder = 'denoise_first',
  })  : _documentsDirProvider =
            documentsDirProvider ?? getApplicationDocumentsDirectory,
        _referenceDenoiseLevel = referenceDenoiseLevel,
        _referenceTrimSilence = referenceTrimSilence,
        _referenceProcessingOrder = referenceProcessingOrder,
        _channel = channel ??
            const MethodChannel('com.meteor.kikoeruflutter/pokka_tts') {
    final dirProvider = _documentsDirProvider;
    _modelManager = modelManager ??
        PokkaModelManager(documentsDirProvider: dirProvider);
    _voiceCache = voiceCache ?? LocalVoiceCache(documentsDirProvider: dirProvider);
    _extractor = extractor ?? ReferenceVoiceExtractor(documentsDirProvider: dirProvider);
    _channel.setMethodCallHandler(_handleNativeCall);
    _provisioner = LocalVoiceProvisioner(
      cache: _voiceCache,
      extractor: _extractor,
      ensureLocalAudio: ensureLocalAudio,
      encodeVoice: encodeVoice,
      sliceRemoteAudio: _sliceRemoteReference,
    );
  }

  Future<Float32List> _sliceRemoteReference({
    required AudioTrack track,
    required int startMs,
    required int endMs,
  }) {
    return _extractor.extractPcm24kRemote(
      url: track.url,
      headers: StorageService.serverCookieHeaders,
      startMs: startMs,
      endMs: endMs,
    );
  }

  final Future<Directory> Function() _documentsDirProvider;
  final MethodChannel _channel;
  late final PokkaModelManager _modelManager;
  late final LocalVoiceCache _voiceCache;
  late final ReferenceVoiceExtractor _extractor;
  late final LocalVoiceProvisioner _provisioner;
  final int _referenceDenoiseLevel;
  final bool _referenceTrimSilence;
  final String _referenceProcessingOrder;
  final StreamController<LocalUtteranceEvent> _events =
      StreamController<LocalUtteranceEvent>.broadcast();
  bool _engineReady = false;
  String? _bundlePath;
  Future<void>? _readyFuture;
  bool _disposed = false;

  @override
  Stream<LocalUtteranceEvent> get events => _events.stream;

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    final args = call.arguments is Map
        ? Map<String, dynamic>.from(call.arguments as Map)
        : <String, dynamic>{};
    final id = args['utteranceId']?.toString() ?? '';
    if (id.isEmpty) return null;
    switch (call.method) {
      case 'onUtteranceStarted':
        if (!_events.isClosed) _events.add(LocalUtteranceStarted(id));
        break;
      case 'onUtteranceDone':
        if (!_events.isClosed) _events.add(LocalUtteranceDone(id));
        break;
      case 'onUtteranceError':
        final message = args['message']?.toString() ?? '本地合成播放失败';
        if (!_events.isClosed) {
          _events.add(LocalUtteranceError(id, message));
        }
        break;
    }
    return null;
  }

  /// 通道调用统一封装：MissingPluginException（Activity 刚挂载/重建时间窗或共享通道 handler
  /// 未就绪）短等待后重试最多 3 次；仍失败时给出可操作提示，不再误导为“安装包缺少引擎”，
  /// 也不与模型下载失败混淆。PlatformException（含原生库加载失败 init_failed）照常向上映射。
  Future<T?> _invokePlatform<T>(
    String method, [
    Map<String, Object?>? arguments,
  ]) async {
    Object? lastError;
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        return await _channel.invokeMethod<T>(method, arguments);
      } on MissingPluginException catch (error) {
        lastError = error;
        if (attempt < 2) {
          await Future.delayed(const Duration(milliseconds: 200));
        }
      }
    }
    throw LocalTtsException(
      '本地语音引擎通道未注册，请完全退出并重新打开 App 后重试',
      cause: lastError,
    );
  }

  @override
  Future<void> ensureReady({LocalProgressCallback? onProgress}) {
    if (_engineReady) {
      return Future.value();
    }
    final existing = _readyFuture;
    if (existing != null) return existing;
    final future = _ensureReadyInner(onProgress: onProgress);
    _readyFuture = future;
    future.whenComplete(() {
      if (identical(_readyFuture, future)) _readyFuture = null;
    });
    return future;
  }

  Future<void> _ensureReadyInner({LocalProgressCallback? onProgress}) async {
    if (_engineReady && _bundlePath != null) return;
    onProgress?.call(null, '正在准备本地语音模型…');
    final Directory bundle;
    try {
      bundle = await _modelManager.ensureInstalled(onProgress: onProgress);
    } catch (error) {
      throw LocalTtsException(
        _messageOf(error, '本地语音模型准备失败'),
        cause: error,
      );
    }
    if (_engineReady && _bundlePath == bundle.path) return;
    onProgress?.call(0.97, '正在加载本地语音引擎…');
    try {
      await _invokePlatform<dynamic>('initEngine', <String, Object?>{
        'bundleDir': bundle.path,
      });
    } on PlatformException catch (error) {
      throw LocalTtsException(
        '本地语音引擎初始化失败：${error.message ?? error.code}',
        cause: error,
      );
    }
    _engineReady = true;
    _bundlePath = bundle.path;
    onProgress?.call(1.0, '本地语音引擎已就绪');
  }

  Future<Uint8List> encodeVoice(Float32List samples) async {
    await ensureReady();
    try {
      final raw = await _invokePlatform<dynamic>(
        'encodeVoice',
        <String, Object?>{
          'samples': samples.buffer.asUint8List(
            samples.offsetInBytes,
            samples.lengthInBytes,
          ),
          'denoiseLevel': _referenceDenoiseLevel,
          'trimReferenceSilence': _referenceTrimSilence,
          'referenceProcessingOrder': _referenceProcessingOrder,
        },
      );
      return _toBytes(raw, '本地克隆音色失败：未返回音色数据');
    } on PlatformException catch (error) {
      throw LocalTtsException(
        '本地克隆音色失败：${error.message ?? error.code}',
        cause: error,
      );
    }
  }

  @override
  Future<LocalVoiceHandle> provisionVoice({
    required AudioTrack track,
    required List<LyricLine> lyrics,
    LocalProgressCallback? onProgress,
  }) async {
    await ensureReady(onProgress: onProgress);
    return _provisioner.provision(
      track: track,
      lyrics: lyrics,
      onProgress: onProgress,
    );
  }

  @override
  Future<void> speak({
    required String text,
    required LocalVoiceHandle voice,
    required String utteranceId,
    String language = 'zh',
    List<String> prefetchTexts = const [],
    double volume = 1.0,
    double speed = 1.0,
  }) async {
    if (!_engineReady) {
      throw LocalTtsException('本地语音引擎尚未就绪');
    }
    try {
      await _invokePlatform<dynamic>('speak', <String, Object?>{
        'text': text,
        'language': language,
        'voiceBytes': voice.voiceBytes,
        'voiceKey': voice.voiceKey,
        'utteranceId': utteranceId,
        'prefetchTexts': prefetchTexts,
        'volume': volume.clamp(0.0, 1.0),
        'speed': speed.clamp(0.25, 2.0),
      });
    } on PlatformException catch (error) {
      throw LocalTtsException(
        '本地合成启动失败：${error.message ?? error.code}',
        cause: error,
      );
    }
  }

  @override
  Future<void> setVolume(double volume) async {
    try {
      await _channel.invokeMethod<dynamic>(
        'setVolume',
        <String, Object?>{'volume': volume.clamp(0.0, 1.0)},
      );
    } catch (_) {}
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    try {
      await _channel.invokeMethod<dynamic>(
        'setPlaybackSpeed',
        <String, Object?>{'speed': speed.clamp(0.25, 2.0)},
      );
    } catch (_) {}
  }

  @override
  Future<void> stop() async {
    try {
      await _channel.invokeMethod<dynamic>('stop');
    } catch (_) {
      // 停止路径尽量不抛错，避免影响暂停/拖动/切歌状态机。
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stop();
    _channel.setMethodCallHandler(null);
    await _events.close();
  }

  Uint8List _toBytes(dynamic raw, String errorMessage) {
    if (raw is Uint8List) return raw;
    if (raw is ByteData) {
      return raw.buffer.asUint8List(raw.offsetInBytes, raw.lengthInBytes);
    }
    if (raw is List<int>) return Uint8List.fromList(raw);
    if (raw is List) {
      return Uint8List.fromList(raw.map((e) => (e as num).toInt()).toList());
    }
    throw LocalTtsException(errorMessage);
  }

  String _messageOf(Object? error, String fallback) {
    if (error == null) return fallback;
    if (error is LocalTtsException) return error.message;
    if (error is PokkaModelException) return error.message;
    if (error is PlatformException) return error.message ?? fallback;
    final text = error.toString();
    final clean = text.startsWith('Exception: ') ? text.substring(11) : text;
    return clean.isEmpty ? fallback : '$fallback：$clean';
  }

  // 供测试/诊断读取缓存目录（不触发下载）。
  Future<String> cacheDirectoryPath() async {
    final docs = await _documentsDirProvider();
    return p.join(docs.path, 'pokka_voices');
  }
}
