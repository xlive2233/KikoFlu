import 'dart:io' as io;
import 'package:archive/archive_io.dart';
import 'package:file/file.dart';
import 'package:path/path.dart' as p;
import 'subtitle_library_rules.dart';
import 'subtitle_library_storage.dart';
import 'subtitle_storage_path_policy.dart';
import 'subtitle_zip_names.dart';

/// Scoped to one import. A second raw spelling in the same input gets a
/// distinct directory even if the platform normally folds the two names.
///
/// 性能说明（文件夹导入）：
/// - 目录层级在一次遍历中逐级解析并缓存，避免每个文件都重新列举父目录；
/// - 同名冲突目录只在首次出现时探测一次磁盘；
/// - 文件直接由来源复制（或字节写入）到最终目标目录，不再先 staging 到缓存
///   再二次复制；索引写入按批次提交数据库，而不是逐条插入。
class SubtitleLibraryImport {
  SubtitleLibraryImport(this.storage, {this.onProgress});
  final SubtitleLibraryStorage storage;
  final void Function(int)? onProgress;
  int imported = 0;
  int errors = 0;
  int _expanded = 0;

  /// 已解析的“来源相对路径 -> 库内相对目录”映射。
  final _directories = <String, String>{};
  final _used = <String>{};

  /// 解析组件列表对应的库内目录。组件列表即来源目录内的相对层级。
  Future<String> directory(List<String> components) async {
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
      final existing = await storage.existingDirectory(parent, name);
      if (existing != null && !_used.contains(existing)) {
        parent = existing;
      } else {
        parent = await storage.availableName(parent, name, identity: identity);
        await storage.validateAncestors(parent);
        await storage.fs.directory(storage.absolute(parent)).create();
      }
      _directories[identity] = parent;
      _used.add(parent);
    }
    return parent;
  }

  /// 递归扫描 [source] 目录并把字幕文件导入字幕库。
  ///
  /// [relativePrefix] 是在来源根目录之上额外保留的相对层级（例如用户只选择了
  /// 多层子目录中的某一级时，上层路径仍需体现在库内目录结构里）。为空表示扫描
  /// 整棵 [source] 子树并保留其下原有相对结构。
  Future<void> folder(
    io.Directory source, {
    List<String> relativePrefix = const [],
  }) async {
    // 先一次性收集所有字幕文件，目录归属在解析阶段统一缓存；避免逐文件重复
    // 列举父目录、逐文件 staging 目录与逐条数据库索引提交。
    final files = <File>[];
    await for (final entry in source.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entry is! File || !_isSubtitle(entry.path)) continue;
      files.add(entry);
    }

    final stagedRecords = <StagedImportFile>[];
    // 来源目录的父级基准路径：传入的是真实 io.Directory（本地或测试注入目录），
    // 以其父目录作为相对路径基准，保留所选子目录本身的层级名称。
    final sourceParentPath = io.Directory(source.parent.path).path;
    for (final entry in files) {
      try {
        final relative = storage.fs.path.relative(
          entry.path,
          from: sourceParentPath,
        );
        final parts = storage.fs.path.split(relative);
        final parentParts = [
          ...relativePrefix,
          ...parts.sublist(0, parts.length - 1),
        ];
        final parent = await directory(parentParts);
        stagedRecords.add(await storage.stageCopy(
          entry,
          parent,
          identity: entry.path,
        ));
        _progress();
      } catch (e) {
        _error(e);
      }
    }
    await storage.commitStagedFiles(stagedRecords);
  }

  Future<void> zip(
    InputStreamBase input,
    String archiveName, {
    SubtitleZipLegacyEncoding legacy = SubtitleZipLegacyEncoding.cp437,
    int depth = 0,
    List<String> prefix = const [],
  }) async {
    if (depth > 6) throw const FormatException('嵌套 ZIP 超过 6 层，原压缩包已保留');
    final archive = ZipDirectory.read(input);
    final stagedRecords = <StagedImportFile>[];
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
        // Second validation happens per component in directory()/writeBytes().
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
          await zip(
            InputStream(bytes),
            p.posix.basenameWithoutExtension(name),
            legacy: legacy,
            depth: depth + 1,
            prefix: parents,
          );
        } else {
          final parent = await directory(parents);
          stagedRecords.add(
            await storage.stageWriteBytes(parent, parts.last, bytes),
          );
          _progress();
        }
      } catch (e) {
        _error(e);
      } finally {
        // archive caches decompressed bytes on each header; release per entry.
        header.file = null;
      }
    }
    await storage.commitStagedFiles(stagedRecords);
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

/// 一条已经解析好目标路径、但尚未写入索引的待提交文件。
///
/// 物理复制/写入在 [SubtitleLibraryStorage.stageCopy]/[stageWriteBytes] 内完成，
/// 数据库索引由 [SubtitleLibraryStorage.commitStagedFiles] 批量提交。
class StagedImportFile {
  const StagedImportFile({
    required this.relativePath,
    required this.displayName,
    required this.fileSize,
    required this.modifiedAt,
  });

  final String relativePath;
  final String displayName;
  final int fileSize;
  final String modifiedAt;
}
