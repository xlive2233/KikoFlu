import 'package:archive/archive_io.dart';
import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:path/path.dart' as p;
import 'subtitle_library_import_batch.dart';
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
  int _expanded = 0;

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
    try {
      await _folder(source, batch, legacy);
      await batch.finish();
    } catch (_) {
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
        InputStreamBase? input;
        try {
          final parts = storage.fs.path.split(
            storage.fs.path.relative(entry.path, from: source.parent.path),
          );
          final prefix = parts.sublist(0, parts.length - 1);
          input = storage.fs is LocalFileSystem
              ? SubtitleZipInput(entry.path)
              : InputStream(await entry.readAsBytes());
          await _zip(
            input,
            p.basenameWithoutExtension(entry.path),
            batch,
            legacy: legacy,
            depth: 0,
            prefix: prefix,
          );
        } catch (e) {
          _error(e);
        } finally {
          if (input is SubtitleZipInput) {
            await input.close();
          }
        }
        continue;
      }
      if (!_isSubtitle(entry.path)) continue;
      try {
        final parts = storage.fs.path.split(
          storage.fs.path.relative(entry.path, from: source.parent.path),
        );
        final parent = await _directory(
          parts.sublist(0, parts.length - 1),
          batch,
        );
        await batch.copySubtitle(entry, parent);
        _progress();
      } catch (e) {
        _error(e);
      }
    }
  }

  Future<void> zip(
    InputStreamBase input,
    String archiveName, {
    SubtitleZipLegacyEncoding legacy = SubtitleZipLegacyEncoding.cp437,
    int depth = 0,
    List<String> prefix = const [],
  }) async {
    final batch = await storage.beginImportBatch();
    try {
      await _zip(
        input,
        archiveName,
        batch,
        legacy: legacy,
        depth: depth,
        prefix: prefix,
      );
      await batch.finish();
    } catch (_) {
      await batch.abort();
      rethrow;
    }
  }

  Future<void> _zip(
    InputStreamBase input,
    String archiveName,
    SubtitleLibraryImportBatch batch, {
    SubtitleZipLegacyEncoding legacy = SubtitleZipLegacyEncoding.cp437,
    int depth = 0,
    List<String> prefix = const [],
  }) async {
    if (depth > 6) throw const FormatException('嵌套 ZIP 超过 6 层，原压缩包已保留');
    final archive = ZipDirectory.read(input);
    for (final (header, raw) in SubtitleZipNames.entries(input, archive)) {
      try {
        final name = SubtitleZipNames.decode(
          raw,
          header.generalPurposeBitFlag,
          header.extraField,
          legacy: legacy,
        );
        if (((header.externalFileAttributes ?? 0) >> 16) & 0xf000 == 0xa000) {
          throw const FormatException('不导入 ZIP 符号链接');
        }
        if (name.endsWith('/')) continue;
        if (!_isSubtitle(name) && !name.toLowerCase().endsWith('.zip')) {
          continue;
        }
        final parts = SubtitleStoragePathPolicy.splitRelative(name);
        // Second validation happens per component in directory()/batch write.
        if ((header.uncompressedSize ?? 0) > 64 * 1024 * 1024) {
          throw const FormatException('单个字幕/嵌套 ZIP 超过 64 MiB');
        }
        final bytes = header.file!.content;
        _expanded += bytes.length;
        if (_expanded > 1024 * 1024 * 1024 ||
            bytes.length != header.uncompressedSize ||
            getCrc32(bytes) != header.crc32) {
          throw const FormatException('ZIP 大小或 CRC 校验失败');
        }
        final parents = [
          ...prefix,
          if (parts.length == 1 ||
              (SubtitleLibraryRules.matchesWorkFolderName(archiveName) &&
                  !parts.any(SubtitleLibraryRules.matchesWorkFolderName)))
            archiveName,
          ...parts.take(parts.length - 1),
        ];
        if (name.toLowerCase().endsWith('.zip')) {
          await _zip(
            InputStream(bytes),
            p.posix.basenameWithoutExtension(name),
            batch,
            legacy: legacy,
            depth: depth + 1,
            prefix: parents,
          );
        } else {
          final parent = await _directory(parents, batch);
          await batch.writeSubtitle(parent, parts.last, bytes);
          _progress();
        }
      } catch (e) {
        _error(e);
      } finally {
        // archive caches decompressed bytes on each header; release per entry.
        header.file = null;
      }
    }
  }

  bool _isSubtitle(String path) =>
      SubtitleLibraryRules.extensions.contains(p.extension(path).toLowerCase());
  void _progress() {
    imported++;
    if (imported % 25 == 0) onProgress?.call(imported);
  }

  void _error(Object error) {
    errors++;
    if (errors <= 10) storage.log?.call('[SubtitleLibrary] 导入条目保留在原来源: $error');
  }
}
