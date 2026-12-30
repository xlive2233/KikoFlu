import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:path/path.dart' as p;

import 'subtitle_library_import_batch.dart';
import 'subtitle_library_lazy_store.dart';
import 'subtitle_library_rules.dart';
import 'subtitle_library_storage.dart';
import 'subtitle_storage_path_policy.dart';
import 'subtitle_zip_names.dart';

/// 导入过程中的轻量进度快照。作品数来自去重集合，文件/字节数来自已入队
/// 或已提交的导入记录，不依赖最终文件树重建。
class SubtitleImportProgress {
  const SubtitleImportProgress({
    this.works = 0,
    this.files = 0,
    this.persistedFiles = 0,
    this.bytes = 0,
    this.persistedBytes = 0,
    this.errors = 0,
  });

  final int works;
  final int files;
  final int persistedFiles;
  final int bytes;
  final int persistedBytes;
  final int errors;
}

/// 协作式取消令牌。文件读取、SAF 复制和 ZIP 解析本身不可强杀，只在条目
/// 边界与异步等待后检查；已提交批次保留，未提交批次丢弃。
class SubtitleImportCancellationToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
  }

  void throwIfCancelled() {
    if (_cancelled) throw const SubtitleImportCancelledException();
  }
}

class SubtitleImportCancelledException implements Exception {
  const SubtitleImportCancelledException();

  @override
  String toString() => '字幕导入已取消';
}

/// Scoped to one import. A second raw spelling in the same input gets a
/// distinct directory even if the platform normally folds the two names.
class SubtitleLibraryImport {
  SubtitleLibraryImport(
    this.storage, {
    this.onProgress,
    this.onProgressDetails,
    this.cancellationToken,
    this.flushInterval = const Duration(milliseconds: 500),
  });
  final SubtitleLibraryStorage storage;
  final void Function(int)? onProgress;
  final void Function(SubtitleImportProgress)? onProgressDetails;
  final SubtitleImportCancellationToken? cancellationToken;
  final Duration flushInterval;
  int imported = 0;
  int importedBytes = 0;
  int persistedFiles = 0;
  int persistedBytes = 0;
  int errors = 0;
  final Set<String> _importedWorks = <String>{};
  int get importedWorks => _importedWorks.length;
  int _nestedExpanded = 0;
  int _displayedWorks = 0;
  int _lastProgressReported = 0;
  Timer? _progressTimer;

  static const Duration _progressInterval = Duration(milliseconds: 120);
  static const int _progressStep = 1;

  final _directories = <String, String>{};
  final _used = <String>{};

  Future<String> _directory(
    List<String> components,
    SubtitleLibraryImportBatch batch,
  ) async {
    var start = components.indexWhere(
      SubtitleLibraryRules.matchesWorkFolderName,
    );
    var parent = start >= 0
        ? SubtitleLibraryRules.parsedFolderName
        : SubtitleLibraryRules.unknownFolderName;
    if (start < 0) start = 0;
    // 缓存键仍包含作品根之前的来源目录；增量拼前缀，避免每个文件都对
    // 全部层级执行 take().join()。
    var identity = components.sublist(0, start).join('/');
    for (var i = start; i < components.length; i++) {
      identity = identity.isEmpty
          ? components[i]
          : '$identity/${components[i]}';
      final found = _directories[identity];
      if (found != null) {
        parent = found;
        continue;
      }
      final name = i == start && parent == SubtitleLibraryRules.parsedFolderName
          ? SubtitleLibraryRules.normalizeWorkFolderName(components[i])
          : components[i];
      final existing = await batch.existingDirectory(parent, name);
      if (existing != null && !_used.contains(existing)) {
        parent = existing;
      } else {
        parent = await batch.createDirectory(parent, name, identity: identity);
      }
      _directories[identity] = parent;
      _used.add(parent);
    }
    return parent;
  }

  /// Imports all supported subtitles under [source], including loose files,
  /// nested folders, ZIP archives and nested ZIP archives inside the folder.
  Future<void> folder(
    Directory source, {
    SubtitleZipLegacyEncoding legacy = SubtitleZipLegacyEncoding.cp437,
  }) async {
    final batch = await storage.beginImportBatch(flushInterval: flushInterval);
    _startProgressTimer();
    try {
      await _folder(source, batch, legacy);
      await batch.finish();
      _finishProgress(batch);
    } catch (_) {
      _stopProgressTimer();
      _alignProgress();
      await batch.abort();
      rethrow;
    }
  }

  Future<void> _folder(
    Directory source,
    SubtitleLibraryImportBatch batch,
    SubtitleZipLegacyEncoding legacy,
  ) async {
    await for (final entry in source.list(
      recursive: true,
      followLinks: false,
    )) {
      cancellationToken?.throwIfCancelled();
      if (entry is! File) continue;
      final lower = entry.path.toLowerCase();
      if (lower.endsWith('.zip')) {
        try {
          final parts = storage.fs.path.split(
            storage.fs.path.relative(entry.path, from: source.parent.path),
          );
          final prefix = parts.sublist(0, parts.length - 1);
          final archiveKey = await batch.storeArchiveFile(entry);
          cancellationToken?.throwIfCancelled();
          await _importArchiveKey(
            archiveKey,
            p.basenameWithoutExtension(entry.path),
            batch,
            legacy: legacy,
            depth: 0,
            prefix: prefix,
          );
        } catch (e) {
          _error(e);
        }
        continue;
      }
      if (!_isSubtitle(entry.path)) continue;
      try {
        final stat = await entry.stat();
        if (stat.size > lazyMaxEntryBytes) {
          throw const FormatException('单个字幕超过 64 MiB');
        }
        final bytes = await entry.readAsBytes();
        cancellationToken?.throwIfCancelled();
        final parts = storage.fs.path.split(
          storage.fs.path.relative(entry.path, from: source.parent.path),
        );
        final parent = await _directory(
          parts.sublist(0, parts.length - 1),
          batch,
        );
        await batch.addBytes(
          parent,
          storage.fs.path.basename(entry.path),
          bytes,
        );
        await _noteImported(parent, batch, bytes.length);
      } catch (e) {
        _error(e);
      }
    }
  }

  /// Compatibility entry for callers holding an archive InputStream.
  Future<void> zip(
    InputStreamBase input,
    String archiveName, {
    SubtitleZipLegacyEncoding legacy = SubtitleZipLegacyEncoding.cp437,
    int depth = 0,
    List<String> prefix = const [],
  }) async {
    final batch = await storage.beginImportBatch(flushInterval: flushInterval);
    _startProgressTimer();
    try {
      final bytes = input.toUint8List();
      final archiveKey = await batch.storeArchiveBytes(bytes);
      await _importArchiveKey(
        archiveKey,
        archiveName,
        batch,
        legacy: legacy,
        depth: depth,
        prefix: prefix,
      );
      await batch.finish();
      _finishProgress(batch);
    } catch (_) {
      _stopProgressTimer();
      _alignProgress();
      await batch.abort();
      rethrow;
    }
  }

  /// Imports a picked ZIP file without loading or extracting its entries:
  /// copies the archive once into app-owned lazy storage, then indexes the
  /// central directory entries.
  Future<void> zipFile(
    String path,
    String archiveName, {
    SubtitleZipLegacyEncoding legacy = SubtitleZipLegacyEncoding.cp437,
    bool adoptSource = false,
  }) async {
    final batch = await storage.beginImportBatch(flushInterval: flushInterval);
    _startProgressTimer();
    try {
      cancellationToken?.throwIfCancelled();
      final archiveKey = adoptSource
          ? await batch.adoptArchiveFile(storage.fs.file(path))
          : await batch.storeArchiveFile(storage.fs.file(path));
      cancellationToken?.throwIfCancelled();
      await _importArchiveKey(
        archiveKey,
        archiveName,
        batch,
        legacy: legacy,
        depth: 0,
        prefix: const [],
      );
      await batch.finish();
      _finishProgress(batch);
    } catch (_) {
      _stopProgressTimer();
      _alignProgress();
      await batch.abort();
      rethrow;
    }
  }

  /// 导入 Android SAF 元数据索引：只索引条目并按需通过原生流读取内容，
  /// 不复制、不重新打包整个文件夹。
  Future<void> safManifest(
    String manifestPath,
    String archiveName, {
    int errorCount = 0,
  }) async {
    final batch = await storage.beginImportBatch(flushInterval: flushInterval);
    _startProgressTimer();
    try {
      final manifestBytes = await storage.fs.file(manifestPath).readAsBytes();
      final manifest = await Isolate.run(
        () => _decodeSafManifest(manifestBytes),
      );
      cancellationToken?.throwIfCancelled();
      if (manifest['version'] != 1) {
        throw const FormatException('SAF 字幕索引版本不支持');
      }
      final entries = manifest['entries'];
      if (entries is! List) {
        throw const FormatException('SAF 字幕索引缺少条目');
      }
      final token = await batch.storeSafManifest(manifestBytes);
      final archiveKey = 'saf:$token';
      if (errorCount > 0) {
        _addErrors(errorCount, 'SAF 目录扫描有部分条目不可读，已跳过');
      }
      var ordinal = 0;
      for (final rawEntry in entries) {
        ordinal++;
        cancellationToken?.throwIfCancelled();
        try {
          if (rawEntry is! Map) throw const FormatException('条目不完整');
          final rawPath = rawEntry['path'];
          if (rawPath is! String || rawPath.isEmpty) {
            throw const FormatException('条目路径缺失');
          }
          final sizeValue = rawEntry['size'];
          final size = sizeValue is int ? sizeValue : 0;
          final parts = SubtitleStoragePathPolicy.splitRelative(rawPath);
          final parents = parts.take(parts.length - 1).toList();
          if (parents.isEmpty && archiveName.isNotEmpty) {
            parents.add(archiveName);
          }
          final lowerName = parts.last.toLowerCase();
          if (lowerName.endsWith('.zip')) {
            final zipKey = await batch.storeSafZipEntry(
              manifestPath: manifestPath,
              entryPath: rawPath,
            );
            cancellationToken?.throwIfCancelled();
            await _importArchiveKey(
              zipKey,
              parts.last.substring(0, parts.last.length - 4),
              batch,
              legacy: SubtitleZipLegacyEncoding.cp437,
              depth: 0,
              prefix: parents,
            );
            continue;
          }
          if (size > lazyMaxEntryBytes) {
            throw const FormatException('单个字幕超过 64 MiB');
          }
          final parent = await _directory(parents, batch);
          final modifiedValue = rawEntry['modified'];
          final modifiedAt = modifiedValue is int && modifiedValue > 0
              ? DateTime.fromMillisecondsSinceEpoch(modifiedValue)
              : null;
          await batch.addSafEntry(
            parent,
            parts.last,
            archiveKey: archiveKey,
            entryPath: rawPath,
            size: size,
            entryIndex: ordinal,
            modifiedAt: modifiedAt,
          );
          await _noteImported(parent, batch, size);
        } catch (e) {
          _error(e);
        }
      }
      await batch.finish();
      _finishProgress(batch);
    } catch (_) {
      _stopProgressTimer();
      _alignProgress();
      await batch.abort();
      rethrow;
    }
  }

  Future<void> _importArchiveKey(
    String archiveKey,
    String archiveName,
    SubtitleLibraryImportBatch batch, {
    required SubtitleZipLegacyEncoding legacy,
    required int depth,
    required List<String> prefix,
  }) async {
    if (depth > 6) throw const FormatException('嵌套 ZIP 超过 6 层，原压缩包已保留');
    final archivePath = batch.lazyStore.archivePath(archiveKey);
    final LazyZipDirectory directory;
    if (storage.fs is LocalFileSystem) {
      directory = await Isolate.run(
        () => readLazyZipDirectoryLocal(archivePath, legacy: legacy),
      );
    } else {
      directory = readLazyZipDirectoryBytes(
        await storage.fs.file(archivePath).readAsBytes(),
        legacy: legacy,
      );
    }
    if (directory.errors > 0) {
      _addErrors(directory.errors, 'ZIP 包含无效或超限条目，已跳过');
    }
    for (final entry in directory.entries) {
      cancellationToken?.throwIfCancelled();
      try {
        final name = entry.name;
        final parts = SubtitleStoragePathPolicy.splitRelative(name);
        // Second validation happens per component in directory()/batch write.
        final parents = [
          ...prefix,
          if (parts.length == 1 ||
              (SubtitleLibraryRules.matchesWorkFolderName(archiveName) &&
                  !parts.any(SubtitleLibraryRules.matchesWorkFolderName)))
            archiveName,
          ...parts.take(parts.length - 1),
        ];
        if (name.toLowerCase().endsWith('.zip')) {
          if (depth + 1 > 6) {
            throw const FormatException('嵌套 ZIP 超过 6 层，原压缩包已保留');
          }
          final bytes = await _readEntryBytes(archiveKey, archivePath, entry);
          cancellationToken?.throwIfCancelled();
          _nestedExpanded += bytes.length;
          if (_nestedExpanded > 1024 * 1024 * 1024) {
            throw const FormatException('嵌套 ZIP 展开超过 1 GiB');
          }
          final nestedKey = await batch.storeArchiveBytes(bytes);
          await _importArchiveKey(
            nestedKey,
            p.posix.basenameWithoutExtension(name),
            batch,
            legacy: legacy,
            depth: depth + 1,
            prefix: parents,
          );
        } else {
          final parent = await _directory(parents, batch);
          await batch.addArchiveEntry(
            parent,
            parts.last,
            archiveKey: archiveKey,
            zipEntry: entry,
          );
          await _noteImported(parent, batch, entry.uncompressedSize);
        }
      } catch (e) {
        _error(e);
      }
    }
  }

  Future<Uint8List> _readEntryBytes(
    String archiveKey,
    String archivePath,
    LazyZipEntry entry,
  ) async {
    final ref = LazyArchiveRef(
      archiveKey: archiveKey,
      archiveEntry: entry.name,
      entryIndex: entry.index,
      localOffset: entry.localOffset,
      compressedSize: entry.compressedSize,
      uncompressedSize: entry.uncompressedSize,
      crc32: entry.crc32,
      method: entry.method,
    );
    if (storage.fs is LocalFileSystem) {
      return readLazyZipEntryBytesLocal(archivePath, ref);
    }
    return readLazyZipEntryBytesFromArchive(
      await storage.fs.file(archivePath).readAsBytes(),
      ref,
    );
  }

  bool _isSubtitle(String path) =>
      SubtitleLibraryRules.extensions.contains(p.extension(path).toLowerCase());

  Future<void> _noteImported(
    String parent,
    SubtitleLibraryImportBatch batch,
    int bytes,
  ) async {
    _progress(parent, bytes);
    // 作品边界是天然的分段 yield 点；达到时间/体积/条数阈值时提前提交，
    // 让真机上的 SAF 读取、SQLite 写入和 UI 统计都不必等整个导入结束。
    await batch.maybeFlush();
    persistedFiles = batch.flushedFiles;
    persistedBytes = batch.flushedBytes;
    _emitProgress();
  }

  void _progress(String parent, int bytes) {
    imported++;
    importedBytes += bytes;
    // 作品根目录统一由 _directory() 生成（已解析/RJxxxxxx 或顶层作品文件夹）。
    final parts = parent.split('/');
    final workKey = parts.length >= 2 ? '${parts[0]}/${parts[1]}' : parent;
    _importedWorks.add(workKey);
  }

  void _emitProgress() {
    onProgressDetails?.call(
      SubtitleImportProgress(
        works: _importedWorks.length,
        files: imported,
        persistedFiles: persistedFiles,
        bytes: importedBytes,
        persistedBytes: persistedBytes,
        errors: errors,
      ),
    );
  }

  void _startProgressTimer() {
    _stopProgressTimer();
    if (onProgress == null && onProgressDetails == null) return;
    _progressTimer = Timer.periodic(
      _progressInterval,
      (_) => _reportProgress(),
    );
  }

  void _stopProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = null;
  }

  void _finishProgress([SubtitleLibraryImportBatch? batch]) {
    if (batch != null) {
      persistedFiles = batch.flushedFiles;
      persistedBytes = batch.flushedBytes;
    }
    _stopProgressTimer();
    _alignProgress();
  }

  /// 导入线程只更新底层作品集合；展示计数由定时器逐 1 追赶，不在导入循环里
  /// sleep、暂停或限制吞吐。结束、报错或取消时立即对齐最终值，避免 UI 残留。
  void _alignProgress() {
    _displayedWorks = _importedWorks.length;
    if (_displayedWorks != _lastProgressReported) {
      _lastProgressReported = _displayedWorks;
      onProgress?.call(_displayedWorks);
    }
    _emitProgress();
  }

  void _reportProgress() {
    final target = _importedWorks.length;
    final gap = target - _displayedWorks;
    if (gap > 0) {
      _displayedWorks += gap <= _progressStep ? gap : _progressStep;
      if (_displayedWorks != _lastProgressReported) {
        _lastProgressReported = _displayedWorks;
        onProgress?.call(_displayedWorks);
      }
    }
    _emitProgress();
  }

  void _addErrors(int count, String message) {
    errors += count;
    if (errors <= 10) {
      storage.log?.call('[SubtitleLibrary] $message ($count)');
    }
  }

  void _error(Object error) {
    errors++;
    if (errors <= 10) {
      storage.log?.call('[SubtitleLibrary] 导入条目保留在原来源: $error');
    }
  }
}

Map<String, Object?> _decodeSafManifest(Uint8List bytes) {
  final decoded = jsonDecode(utf8.decode(bytes));
  if (decoded is! Map) throw const FormatException('SAF 字幕索引格式错误');
  return Map<String, Object?>.from(decoded);
}
