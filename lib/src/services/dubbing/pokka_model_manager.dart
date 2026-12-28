// Pokka Mini 模型管理：首次使用自动下载 zip、解压、校验并落盘，
// 后续直接复用已校验模型目录；支持多下载源，照顾国内网络可用性。
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'local_tts_engine.dart';

/// 模型准备异常（中文可读消息）。
class PokkaModelException implements Exception {
  PokkaModelException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

/// 模型包常量与下载地址。
class PokkaModelConfig {
  /// 目录名保留旧 v1 安装路径，便于同目录原子升级；包名与校验值已是 v2。
  static const String modelDirName = 'pokka-mini-q8';
  static const String zipFileName = 'pokka_mini_v2.zip';
  static const int expectedModelSize = 151480484;
  static const String expectedModelSha256 =
      'a3f068aac433298ef35342c3772db2a533eccaa56708a12475f5cb92eabb4b38';
  static const int expectedArchiveSize = 170538463;
  static const String expectedArchiveSha256 =
      'df6a9706c4777258cd5bd8a106fec9f5b730c2d69a373d7093cb3150eaaa1385';

  /// 下载源顺序：ModelScope 主源，其次公开镜像；旧 Release 的 v1 zip 资产保留不参与下载。
  static const List<String> defaultUrls = <String>[
    'https://modelscope.cn/models/ziansoft/clonetts-pokka/resolve/ad50aa6305d43b98729422e5ebaaf837ed60739e/pokka_mini_v2.zip',
    'https://dl.ziansoft.com/models/clonetts/pokka/v2/pokka_mini_v2.zip',
  ];
}

/// 模型管理类；同一进程内 single-flight，避免重复下载/解压。
class PokkaModelManager {
  PokkaModelManager({
    Future<Directory> Function()? documentsDirProvider,
    Dio? dio,
    List<String>? urls,
    Future<void> Function(String zipPath, String outputDir)? zipExtractor,
  })  : _documentsDirProvider =
            documentsDirProvider ?? getApplicationDocumentsDirectory,
        _dio = dio,
        _urls = urls ?? PokkaModelConfig.defaultUrls,
        _zipExtractor = zipExtractor ?? _defaultExtract;

  final Future<Directory> Function() _documentsDirProvider;
  final Dio? _dio;
  final List<String> _urls;
  final Future<void> Function(String zipPath, String outputDir) _zipExtractor;
  Future<Directory>? _inFlight;

  static Future<void> _defaultExtract(String zipPath, String outputDir) async {
    await Directory(outputDir).create(recursive: true);
    await extractFileToDisk(
      zipPath,
      outputDir,
      asyncWrite: true,
      bufferSize: 1024 * 1024,
    );
  }

  Future<Directory> _rootDir() async {
    final docs = await _documentsDirProvider();
    return Directory(p.join(docs.path, 'pokka_models'));
  }

  Future<Directory> modelDirectory() async {
    final root = await _rootDir();
    return Directory(p.join(root.path, PokkaModelConfig.modelDirName));
  }

  /// 仅检查本地模型是否已就绪，不触发下载。
  Future<bool> isInstalled() async {
    final bundle = await modelDirectory();
    return _isBundleReady(bundle);
  }

  Future<bool> _bundleFilesPresent(Directory bundle) async {
    if (!await bundle.exists()) return false;
    final config = File(p.join(bundle.path, 'config.json'));
    final model = File(p.join(bundle.path, 'model.safetensors'));
    final tokenizer = File(p.join(bundle.path, 'tokenizer-v5.json'));
    final manifest = File(p.join(bundle.path, 'manifest.json'));
    final jaDict = Directory(p.join(bundle.path, 'ja_dict'));
    if (!await config.exists() ||
        !await model.exists() ||
        !await tokenizer.exists() ||
        !await manifest.exists() ||
        !await jaDict.exists()) {
      return false;
    }
    if (await _manifestVersion(bundle) != 'v2') return false;
    return await model.length() == PokkaModelConfig.expectedModelSize;
  }

  Future<String?> _manifestVersion(Directory bundle) async {
    try {
      final file = File(p.join(bundle.path, 'manifest.json'));
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      return decoded['version']?.toString();
    } catch (_) {
      return null;
    }
  }

  Future<bool> _isBundleReady(Directory bundle) async {
    if (!await _bundleFilesPresent(bundle)) return false;
    return File(p.join(bundle.path, '.verified')).existsSync();
  }

  Future<String> _sha256File(File file) async {
    final completer = Completer<Digest>();
    final sink = sha256.startChunkedConversion(_DigestSink(completer));
    await for (final chunk in file.openRead()) {
      sink.add(chunk);
    }
    sink.close();
    return (await completer.future).toString();
  }

  Future<String?> _modelSha256(Directory bundle) async {
    try {
      final file = File(p.join(bundle.path, 'model.safetensors'));
      if (!await file.exists()) return null;
      return (await _sha256File(file));
    } catch (_) {
      return null;
    }
  }

  /// 确保模型已安装并校验通过；首次会按顺序尝试各下载源并汇报进度。
  Future<Directory> ensureInstalled({LocalProgressCallback? onProgress}) {
    final existing = _inFlight;
    if (existing != null) return existing;
    final future = _ensureInner(onProgress: onProgress);
    _inFlight = future;
    future.whenComplete(() {
      if (identical(_inFlight, future)) _inFlight = null;
    });
    return future;
  }

  Future<Directory> _ensureInner({LocalProgressCallback? onProgress}) async {
    final bundle = await modelDirectory();
    if (await _isBundleReady(bundle)) {
      onProgress?.call(1.0, '本地语音模型已就绪');
      return bundle;
    }
    // 目录文件齐全但缺校验标记（例如升级/手工放置）：补做哈希校验。
    if (await _bundleFilesPresent(bundle)) {
      onProgress?.call(0.05, '正在校验本地语音模型…');
      final sha = await _modelSha256(bundle);
      if (sha == PokkaModelConfig.expectedModelSha256) {
        await File(p.join(bundle.path, '.verified')).writeAsString(
          PokkaModelConfig.expectedModelSha256,
          flush: true,
        );
        onProgress?.call(1.0, '本地语音模型已就绪');
        return bundle;
      }
      try {
        await bundle.delete(recursive: true);
      } catch (_) {
        return bundle;
      }
    }

    final root = await _rootDir();
    await root.create(recursive: true);
    final zipPath = p.join(root.path, PokkaModelConfig.zipFileName);
    final partPath = '$zipPath.part';
    final extractDir = Directory(p.join(root.path, 'extract_tmp'));
    Object? lastError;

    for (var i = 0; i < _urls.length; i++) {
      final url = _urls[i];
      try {
        await _cleanupPath(partPath);
        await _cleanupPath(zipPath);
        onProgress?.call(
          0.02,
          '正在下载本地语音模型（约 145MB，源 ${i + 1}/${_urls.length}）…',
        );
        await _download(url, partPath, onProgress);
        await File(partPath).rename(zipPath);
        final archiveFile = File(zipPath);
        final archiveLength = await archiveFile.length();
        final archiveSha = await _sha256File(archiveFile);
        if (archiveLength != PokkaModelConfig.expectedArchiveSize ||
            archiveSha != PokkaModelConfig.expectedArchiveSha256) {
          throw PokkaModelException('v2 模型压缩包大小或哈希校验失败，已丢弃异常文件');
        }
        onProgress?.call(0.86, '正在解压语音模型…');
        if (await extractDir.exists()) {
          await extractDir.delete(recursive: true);
        }
        await extractDir.create(recursive: true);
        await _zipExtractor(zipPath, extractDir.path);
        final candidate = await _findBundleRoot(extractDir);
        if (candidate == null) {
          throw PokkaModelException('模型包内容不完整（缺少模型文件）');
        }
        onProgress?.call(0.95, '正在校验语音模型…');
        if (!await _bundleFilesPresent(candidate)) {
          throw PokkaModelException('模型文件大小校验失败');
        }
        final sha = await _modelSha256(candidate);
        if (sha != PokkaModelConfig.expectedModelSha256) {
          throw PokkaModelException('模型文件校验失败，已丢弃异常文件');
        }
        if (await bundle.exists()) {
          await bundle.delete(recursive: true);
        }
        await root.create(recursive: true);
        final target = await candidate.rename(bundle.path);
        await File(p.join(target.path, '.verified')).writeAsString(
          PokkaModelConfig.expectedModelSha256,
          flush: true,
        );
        await _cleanupPath(zipPath);
        if (await extractDir.exists()) {
          await extractDir.delete(recursive: true);
        }
        onProgress?.call(1.0, '本地语音模型已就绪');
        return target;
      } catch (error) {
        lastError = error;
        try {
          await _cleanupPath(partPath);
          await _cleanupPath(zipPath);
          if (await extractDir.exists()) {
            await extractDir.delete(recursive: true);
          }
        } catch (_) {}
      }
    }

    throw PokkaModelException(
      '本地语音模型下载/解压失败：${_shortError(lastError)}；请检查网络或存储空间后重试',
      cause: lastError,
    );
  }

  Future<void> _cleanupPath(String path) async {
    try {
      final type = await FileSystemEntity.type(path, followLinks: false);
      if (type == FileSystemEntityType.notFound) return;
      if (type == FileSystemEntityType.directory) {
        await Directory(path).delete(recursive: true);
      } else {
        await File(path).delete();
      }
    } catch (_) {}
  }

  Future<void> _download(
    String url,
    String partPath,
    LocalProgressCallback? onProgress,
  ) async {
    final dio = _dio ??
        Dio(
          BaseOptions(
            connectTimeout: const Duration(seconds: 20),
            receiveTimeout: const Duration(minutes: 10),
            followRedirects: true,
            maxRedirects: 8,
            validateStatus: (status) => status != null && status >= 200 && status < 300,
            headers: <String, dynamic>{'User-Agent': 'KikoFlu/3.8.2'},
          ),
        );
    final response = await dio.get<ResponseBody>(
      url,
      options: Options(responseType: ResponseType.stream),
    );
    final body = response.data;
    if (body == null) throw PokkaModelException('下载源未返回数据');
    final total = int.tryParse(
          response.headers.value(Headers.contentLengthHeader) ?? '',
        ) ??
        0;
    final sink = File(partPath).openWrite();
    var received = 0;
    var lastPercent = -1;
    try {
      await for (final Uint8List chunk in body.stream) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) {
          final percent = (received * 100) ~/ total;
          if (percent != lastPercent && percent % 2 == 0) {
            lastPercent = percent;
            final progress = 0.02 + (received / total) * 0.8;
            onProgress?.call(
              progress.clamp(0.02, 0.85),
              '正在下载语音模型 $percent%（${(received / 1048576).toStringAsFixed(0)}/${(total / 1048576).toStringAsFixed(0)} MB）',
            );
          }
        } else {
          if (received ~/ (2 * 1048576) != lastPercent) {
            lastPercent = received ~/ (2 * 1048576);
            onProgress?.call(
              null,
              '正在下载语音模型（${(received / 1048576).toStringAsFixed(0)} MB）',
            );
          }
        }
      }
      await sink.flush();
      await sink.close();
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      await _cleanupPath(partPath);
      rethrow;
    }
    if (received < 1024 * 1024) {
      await _cleanupPath(partPath);
      throw PokkaModelException('下载文件过小，可能被网络中断');
    }
  }

  Future<Directory?> _findBundleRoot(Directory root) async {
    final found = <Directory>[];
    Future<void> scan(Directory dir, int depth) async {
      if (depth > 4) return;
      List<FileSystemEntity> entries;
      try {
        entries = await dir.list(followLinks: false).toList();
      } catch (_) {
        return;
      }
      var hasConfig = false;
      var hasModel = false;
      for (final entity in entries) {
        if (entity is File) {
          final name = p.basename(entity.path).toLowerCase();
          if (name == 'config.json') hasConfig = true;
          if (name == 'model.safetensors') hasModel = true;
        }
      }
      if (hasConfig && hasModel) found.add(dir);
      for (final entity in entries) {
        if (entity is Directory) {
          await scan(entity, depth + 1);
        }
      }
    }

    await scan(root, 0);
    if (found.isEmpty) return null;
    found.sort((a, b) => a.path.length.compareTo(b.path.length));
    return found.first;
  }

  /// 删除已安装模型（设置页可手动清理，下次使用会重新下载）。
  Future<void> deleteInstalled() async {
    final root = await _rootDir();
    final bundle = await modelDirectory();
    if (await bundle.exists()) {
      await bundle.delete(recursive: true);
    }
    await _cleanupPath(p.join(root.path, PokkaModelConfig.zipFileName));
    await _cleanupPath(p.join(root.path, '${PokkaModelConfig.zipFileName}.part'));
    await _cleanupPath(p.join(root.path, 'extract_tmp'));
  }

  String _shortError(Object? error) {
    if (error == null) return '未知错误';
    if (error is PokkaModelException) return error.message;
    if (error is DioException) {
      final code = error.response?.statusCode;
      if (code != null) return 'HTTP $code';
      return error.message ?? error.type.name;
    }
    if (error is FileSystemException) {
      return '存储空间不足或无写入权限';
    }
    final text = error.toString();
    final clean = text.startsWith('Exception: ') ? text.substring(11) : text;
    return clean.length > 160 ? '${clean.substring(0, 160)}…' : clean;
  }
}


class _DigestSink implements Sink<Digest> {
  _DigestSink(this._completer);

  final Completer<Digest> _completer;

  @override
  void add(Digest data) {
    if (!_completer.isCompleted) _completer.complete(data);
  }

  @override
  void close() {}
}
