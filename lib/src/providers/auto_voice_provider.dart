// 自动音色供给 Provider 接线：组装 store / gateway / extractor / 本地音频获取回调。
// 仅暴露 [autoVoiceProvisionerProvider]；不改动 dubbing_controller、现有 Provider 状态或 UI。
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/audio_track.dart';
import '../services/cache_service.dart';
import '../services/dubbing/auto_voice_provisioner.dart';
import '../services/dubbing/reference_voice_extractor.dart';
import '../services/storage_service.dart';
import '../utils/local_file_url.dart';
import 'tts_settings_provider.dart';

/// 快速定位已存在的本地音频（不触发网络下载，不等待整首音频）：
/// - track.url 为本地文件 URL / 本地路径（或 track.sourcePath）且文件非空 → 返回；
/// - 否则仅查 [CacheService] 已完成缓存；未命中立即返回 null。
///
/// 本地配音首用参考音切片专用：未命中时由原生 MediaExtractor 直接对远程 URL
/// 按 HTTP Range 读取当前参考音附近数秒，绝不在准备阶段等待整首下载。
Future<String?> defaultLocateLocalAudio(AudioTrack track) async {
  final localFromUrl = LocalFileUrl.pathFromUrlOrPath(track.url);
  final candidates = <String?>[
    localFromUrl,
    track.sourcePath,
  ];
  for (final candidate in candidates) {
    final path = candidate?.trim();
    if (path == null || path.isEmpty) continue;
    final file = File(path);
    if (await file.exists()) {
      final length = await file.length();
      if (length > 0) return path;
    }
  }
  final cacheKey = track.hash?.trim().isNotEmpty == true
      ? track.hash!.trim()
      : 'trackid-${track.id}';
  final cached = await CacheService.getCachedAudioFile(cacheKey);
  if (cached != null && cached.trim().isNotEmpty) return cached;
  return null;
}

/// 默认本地音频获取实现（旧 Fish 自动音色路径兼容保留）：
/// - track.url 为本地文件 URL 或本地路径（track.sourcePath 存在亦可）且文件存在非空 → 返回该路径；
/// - 否则先查 [CacheService] 缓存；命中返回；
/// - 未命中：新建 Dio（携带服务器 Cookie 与合理超时），调用 CacheService.cacheAudioFile
///   等待整首落盘后返回路径；下载在途请求由 CacheService 复用已有 Future；失败返回 null。
Future<String?> defaultEnsureLocalAudio(AudioTrack track) async {
  // 1. 本地路径 / file:// URL 直接判定。
  final localFromUrl = LocalFileUrl.pathFromUrlOrPath(track.url);
  final candidates = <String?>[
    localFromUrl,
    track.sourcePath,
  ];
  for (final candidate in candidates) {
    final path = candidate?.trim();
    if (path == null || path.isEmpty) continue;
    final file = File(path);
    if (await file.exists()) {
      final length = await file.length();
      if (length > 0) return path;
    }
  }

  // 2. 先查已完成缓存（含用户主动下载文件）。
  final cacheKey = track.hash?.trim().isNotEmpty == true
      ? track.hash!.trim()
      : 'trackid-${track.id}';
  final cached = await CacheService.getCachedAudioFile(cacheKey);
  if (cached != null && cached.trim().isNotEmpty) return cached;

  // 3. 未命中：下载整首落盘；在途请求由 CacheService 去重复用。
  final dio = Dio();
  dio.options.headers.addAll(StorageService.serverCookieHeaders);
  dio.options.connectTimeout = const Duration(seconds: 15);
  dio.options.receiveTimeout = const Duration(seconds: 60);

  try {
    final downloaded = await CacheService.cacheAudioFile(
      hash: cacheKey,
      url: track.url,
      dio: dio,
    );
    return downloaded;
  } catch (_) {
    return null;
  }
}

final autoVoiceProvisionerProvider = Provider<AutoVoiceProvisioner>((ref) {
  final store = ref.watch(voiceProfileStoreProvider);
  final gateway = ref.watch(ttsGatewayProvider);
  final extractor = ReferenceVoiceExtractor();
  return AutoVoiceProvisioner(
    store: store,
    gateway: gateway,
    extractor: extractor,
    ensureLocalAudio: defaultEnsureLocalAudio,
  );
});
