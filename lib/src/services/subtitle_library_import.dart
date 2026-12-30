import 'dart:async';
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

/// Scoped to one import. A second raw spelling in the same input gets a
/// distinct directory even if the platform normally folds the two names.
class SubtitleLibraryImport {
  SubtitleLibraryImport(this.storage, {this.onProgress});
  final SubtitleLibraryStorage storage;
  final void Function(int)? onProgress;
  int imported = 0;
  int errors = 0;
  int _nestedExpanded = 0;
  int _lastProgressReported = 0;
  Timer? _progressTimer;

  static const Duration _progressInterval = Duration(milliseconds: 120);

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
    for (var i = start; i < components.length; i++) {
      final identity = components.take(i + 1).join('/');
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
    final batch = await storage.beginImportBatch();
    _startProgressTimer();
    try {
      await _folder(source, batch, legacy);
      await batch.finish();
      _finishProgress();
    } catch (_) {
      _stopProgressTimer();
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
      if (entry is! File) continue;
      final lower = entry.path.toLowerCase();
      if (lower.endsWith('.zip')) {
        try {
          final parts = storage.fs.path.split(
            storage.fs.path.relative(entry.path, from: source.parent.path),
          );
          final prefix = parts.sublist(0, parts.length - 1);
          final archiveKey = await batch.storeArchiveFile(entry);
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
        _progress();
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
    final batch = await storage.beginImportBatch();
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
      _finishProgress();
    } catch (_) {
      _stopProgressTimer();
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
  }) async {
    final batch = await storage.beginImportBatch();
    _startProgressTimer();
    try {
      final archiveKey = await batch.storeArchiveFile(storage.fs.file(path));
      await _importArchiveKey(
        archiveKey,
        archiveName,
        batch,
        legacy: legacy,
        depth: 0,
        prefix: const [],
      );
      await batch.finish();
      _finishProgress();
    } catch (_) {
      _stopProgressTimer();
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
      directory = readLazyZipDirectoryLocal(archivePath, legacy: legacy);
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
          _progress();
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

  void _progress() {
    imported++;
  }

  void _startProgressTimer() {
    _stopProgressTimer();
    if (onProgress == null) return;
    _progressTimer = Timer.periodic(_progressInterval, (_) => _reportProgress());
  }

  void _stopProgressTimer() {
    _progressTimer?.cancel();
    _progressTimer = null;
  }

  void _finishProgress() {
    _stopProgressTimer();
    _reportProgress();
  }

  void _reportProgress() {
    if (onProgress == null || imported == _lastProgressReported) return;
    _lastProgressReported = imported;
    onProgress!(imported);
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
