import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:file_picker/file_picker.dart';
import 'package:file/local.dart';
import 'package:path/path.dart' as p;

import 'package:path_provider/path_provider.dart';
import 'android_subtitle_directory_picker.dart';
import 'download_path_service.dart';
import 'log_service.dart';
import 'subtitle_database.dart';
import 'subtitle_library_access.dart';
import 'subtitle_library_export.dart';
import 'subtitle_library_tree_builder.dart';
import 'subtitle_library_directory_page.dart';
import 'subtitle_source_status.dart';
import 'subtitle_library_import.dart';
export 'subtitle_library_import.dart'
    show
        SubtitleImportCancellationToken,
        SubtitleImportCancelledException,
        SubtitleImportProgress;
import 'subtitle_library_rules.dart';
import 'subtitle_library_storage.dart';
import 'subtitle_matching.dart';
import 'subtitle_zip_names.dart';
import 'subtitle_storage_path_policy.dart';

export 'subtitle_library_export.dart' show SubtitleLibraryExportArchive;
export 'subtitle_library_storage.dart' show SubtitleWriteCancelled;
export 'subtitle_zip_names.dart' show SubtitleZipLegacyEncoding;

/// Serialize library access with path repairs and root selection.
/// 字幕库分页索引网关。新分页路径只允许访问分页/搜索方法；
/// 测试可注入 fake，确认大库浏览不会回退到 [getAllFiles]。
abstract class SubtitleLibraryIndex {
  Future<List<Map<String, dynamic>>> getAllFiles();
  Future<SubtitleLibraryDirectoryQueryResult> getDirectoryChildren({
    required String relativeDir,
    int limit,
    int offset,
  });
  Future<List<Map<String, dynamic>>> searchFilesPage({
    required String query,
    int limit,
    int offset,
  });
}

class _DatabaseSubtitleLibraryIndex implements SubtitleLibraryIndex {
  const _DatabaseSubtitleLibraryIndex();

  @override
  Future<List<Map<String, dynamic>>> getAllFiles() =>
      SubtitleDatabase.instance.getAllFiles();

  @override
  Future<SubtitleLibraryDirectoryQueryResult> getDirectoryChildren({
    required String relativeDir,
    int limit = 100,
    int offset = 0,
  }) =>
      SubtitleDatabase.instance.getDirectoryChildren(
        relativeDir: relativeDir,
        limit: limit,
        offset: offset,
      );

  @override
  Future<List<Map<String, dynamic>>> searchFilesPage({
    required String query,
    int limit = 100,
    int offset = 0,
  }) =>
      SubtitleDatabase.instance.searchFilesPage(
        query: query,
        limit: limit,
        offset: offset,
      );
}

class SubtitleLibraryService {
  static final _log = LogService.instance;

  @visibleForTesting
  static SubtitleLibraryIndex? debugLibraryIndex;

  static SubtitleLibraryIndex get _libraryIndex =>
      debugLibraryIndex ?? const _DatabaseSubtitleLibraryIndex();
  static const parsedFolderName = SubtitleLibraryRules.parsedFolderName;
  static const unknownFolderName = SubtitleLibraryRules.unknownFolderName;
  static const savedFolderName = SubtitleLibraryRules.savedFolderName;
  static final _extensions = SubtitleLibraryRules.extensions
      .map((ext) => ext.substring(1))
      .toList();
  static const _androidPicker = AndroidSubtitleDirectoryPicker();
  static final _cacheUpdateController = StreamController<void>.broadcast();
  static Stream<void> get onCacheUpdated => _cacheUpdateController.stream;

  static Future<T> withStorage<T>(
    Future<T> Function(SubtitleLibraryStorage storage) action, {
    bool maintain = false,
  }) => SubtitleLibraryAccess.run(() async {
    final root = await getSubtitleLibraryDirectory();
    final storage = SubtitleLibraryStorage(
      rootPath: root.path,
      database: SubtitleDatabase.instance,
      log: _log.captureOutput,
    );
    return storage.access(() => action(storage), maintain: maintain);
  });

  static SubtitleLibraryStorage _storageFor(String rootPath) =>
      SubtitleLibraryStorage(
        rootPath: rootPath,
        database: SubtitleDatabase.instance,
        log: _log.captureOutput,
      );

  static Future<Directory> getSubtitleLibraryDirectory() async {
    final download = await DownloadPathService.getDownloadDirectory();
    if (!await download.exists()) {
      throw const SubtitleStoragePathException('原下载目录不可用');
    }
    return Directory(p.join(download.path, 'subtitle_library')).create();
  }

  static Future<void> ensureInitialized() =>
      withStorage((_) async {}, maintain: true);
  static Future<bool> exists() async =>
      (await getSubtitleLibraryDirectory()).exists();

  static Future<void>? _backgroundInit;

  static void _scheduleBackgroundInitialization() {
    if (_backgroundInit != null) return;
    _backgroundInit = Future<void>(() async {
      try {
        await ensureInitialized();
        _cacheUpdateController.add(null);
      } catch (e) {
        _log.captureOutput('[SubtitleLibrary] 后台初始化未完成: $e');
      } finally {
        _backgroundInit = null;
      }
    });
  }

  static (bool, double) checkMatch(String subtitle, String audio) =>
      SubtitleMatcher.check(subtitle, audio).toRecord();
  static bool isSubtitleForAudio(String subtitle, String audio) =>
      SubtitleMatcher.isSubtitleForAudio(subtitle, audio);
  static String removeAudioExtension(String name) =>
      SubtitleMatcher.removeAudioExtension(name);

  static Future<List<String>> getParsedSubtitleFolders() =>
      withStorage((s) => s.database.getParsedFolderNames(parsedFolderName));
  static Future<void> clearCache() => withStorage((s) async {
    await s.rescan();
    _cacheUpdateController.add(null);
  });
  static Future<void> refreshDirectoryCache(String _) => clearCache();

  /// 快速读取字幕库索引，不等待迁移、全量扫描或逐条查盘，也不占用导入写锁。
  static Future<Set<int>> getSubtitleWorkIds() async {
    final root = await getSubtitleLibraryDirectory();
    return _storageFor(root.path).database.getDistinctWorkIds();
  }

  /// 大库分页：只读取指定目录的直接子项，不递归整棵树，也不扫描归档内容。
  static Future<SubtitleLibraryDirectoryPage> getDirectoryPage({
    required String relativeDir,
    int limit = 100,
    int offset = 0,
  }) async {
    final root = await getSubtitleLibraryDirectory();
    final normalizedDir = _normalizeLibraryRelativeDir(relativeDir);
    final pageSize = limit.clamp(1, 500);
    final start = offset < 0 ? 0 : offset;
    final rows = await _libraryIndex.getDirectoryChildren(
      relativeDir: normalizedDir,
      limit: pageSize + 1,
      offset: start,
    );
    final hasMore = rows.rows.length > pageSize;
    final pageRows = hasMore ? rows.rows.sublist(0, pageSize) : rows.rows;
    final items = pageRows
        .map((row) => _directoryNodeFromRow(row, root.path, normalizedDir))
        .toList();
    return SubtitleLibraryDirectoryPage(
      rootPath: root.path,
      relativeDir: normalizedDir,
      items: items,
      offset: start,
      limit: pageSize,
      hasMore: hasMore,
    );
  }

  /// 大库搜索分页：只查询匹配的当前页，不在内存中过滤 20 万行。
  static Future<List<Map<String, dynamic>>> searchLibraryFilesPage({
    required String query,
    int limit = 100,
    int offset = 0,
  }) async {
    final root = await getSubtitleLibraryDirectory();
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    final pageSize = limit.clamp(1, 500);
    final start = offset < 0 ? 0 : offset;
    final rows = await _libraryIndex.searchFilesPage(
      query: trimmed,
      limit: pageSize,
      offset: start,
    );
    return rows.map((row) => _fileNodeFromRow(row, root.path)).toList();
  }

  static String _normalizeLibraryRelativeDir(String value) {
    var relative = value.replaceAll('\\', '/').trim();
    if (relative.isEmpty || relative == '.') return '';
    final parts = relative
        .split('/')
        .where((part) => part.isNotEmpty && part != '.')
        .toList();
    if (parts.any((part) => part == '..')) {
      throw ArgumentError('非法字幕库目录路径');
    }
    return parts.join('/');
  }

  static Map<String, dynamic> _directoryNodeFromRow(
    Map<String, dynamic> row,
    String rootPath,
    String parentRelativeDir,
  ) {
    final name = row['child_name'] as String? ?? '';
    final isFolder = row['is_folder'] == 1;
    final relativePath = parentRelativeDir.isEmpty
        ? name
        : '$parentRelativeDir/$name';
    final fullPath = p.join(rootPath, relativePath);
    if (isFolder) {
      return <String, dynamic>{
        'type': 'folder',
        'title': name,
        'path': fullPath,
        'relativePath': relativePath,
        'children': <Map<String, dynamic>>[],
        'isLazyDirectory': true,
        // 未做深层 count 时为 null；UI 不应把“未计数”显示成 0。
        'directCount': null,
      };
    }
    return _fileNodeFromRow(row, rootPath, fallbackName: name);
  }

  static Map<String, dynamic> _fileNodeFromRow(
    Map<String, dynamic> row,
    String rootPath, {
    String? fallbackName,
  }) {
    final relativePath = row['relative_path'] as String? ?? '';
    final fileName = row['file_name'] as String? ??
        fallbackName ??
        (relativePath.isEmpty ? '' : p.basename(relativePath));
    final hasLazy = row['has_lazy'] == 1;
    final hasContent = row['has_content'] == 1 || hasLazy;
    return <String, dynamic>{
      'type': 'text',
      'title': fileName,
      'path': p.join(rootPath, relativePath),
      'relativePath': relativePath,
      'size': row['file_size'] as int?,
      'modified': row['modified_at'] as String?,
      'archiveKey': row['archive_key'],
      'hasContent': hasContent,
      'hasLazy': hasLazy,
    };
  }

  /// 快速读取字幕库索引。普通打开不扫描磁盘、不解析 ZIP；建树分块让出事件
  /// 循环，统计使用 SQL 聚合，避免在大库上额外维护完整递归 Set。
  static Future<
    ({
      String root,
      List<Map<String, dynamic>> files,
      bool conflicts,
      SubtitleLibraryStatistics stats,
    })
  >
  getSubtitleFiles({
    bool forceRefresh = false,
    void Function(int processed, int total)? onTreeProgress,
    bool Function()? isCancelled,
    int treeChunkSize = 500,
  }) async {
    if (forceRefresh) {
      return withStorage((storage) async {
        await storage.rescan();
        final rows = await storage.database.getAllFiles();
        final visible = <Map<String, dynamic>>[];
        for (final row in rows) {
          final raw = row['relative_path'] as String;
          final path = await storage.existingFile(raw);
          final lazy = row['has_lazy'] == 1;
          if (path == null && !lazy) continue;
          if (path != null && path != storage.absolute(raw)) {
            final actual = p
                .split(p.relative(path, from: storage.rootPath))
                .join('/');
            if (await storage.database.containsPath(actual)) continue;
          }
          visible.add(row);
        }
        final stats = await storage.database.getLibraryStatistics();
        final files = await _buildTree(
          visible,
          storage.rootPath,
          onProgress: onTreeProgress,
          isCancelled: isCancelled,
          chunkSize: treeChunkSize,
        );
        return (
          root: storage.rootPath,
          files: files,
          conflicts: storage.database.deferredRepairRoot != null,
          stats: stats,
        );
      }, maintain: false);
    }

    final root = await getSubtitleLibraryDirectory();
    final storage = _storageFor(root.path);
    final rows = await storage.database.getAllFiles();
    final version = await storage.database.getMeta('migration_version');
    if (version == null) _scheduleBackgroundInitialization();
    final stats = await storage.database.getLibraryStatistics();
    final files = await _buildTree(
      rows,
      root.path,
      onProgress: onTreeProgress,
      isCancelled: isCancelled,
      chunkSize: treeChunkSize,
    );
    return (
      root: root.path,
      files: files,
      conflicts: storage.database.deferredRepairRoot != null,
      stats: stats,
    );
  }

  static Future<List<Map<String, dynamic>>> _buildTree(
    List<Map<String, dynamic>> records,
    String rootPath, {
    void Function(int processed, int total)? onProgress,
    bool Function()? isCancelled,
    int chunkSize = 500,
  }) {
    return SubtitleLibraryTreeBuilder(chunkSize: chunkSize).build(
      records,
      rootPath,
      onProgress: onProgress,
      isCancelled: isCancelled,
    );
  }

  /// 错误页和诊断刷新使用：只做低成本 COUNT/stat/目录存在检查。归档文件
  /// 数默认不枚举 2 万+ 目录，只有用户点击刷新时才计数并支持取消。
  static Future<SubtitleLibraryDiagnostics> getLibraryDiagnostics({
    bool countArchiveFiles = false,
    bool Function()? isCancelled,
  }) async {
    final root = await getSubtitleLibraryDirectory();
    final database = SubtitleDatabase.instance;
    int? fileCount;
    int? workCount;
    int? totalSize;
    int? dbBytes;
    String? databaseError;

    try {
      final stats = await database.getLibraryStatistics();
      fileCount = stats.totalFiles;
      workCount = stats.totalWorks;
      totalSize = stats.totalSize;
    } catch (error) {
      databaseError = error.runtimeType.toString();
    }

    try {
      final dbFile = await database.databaseFile;
      dbBytes = await dbFile?.length();
    } catch (_) {
      dbBytes = null;
    }

    final archiveDirectory = Directory(
      p.join(root.path, '.kikoflu-lazy', 'archives'),
    );
    bool? archiveDirectoryExists;
    int? archiveFileCount;
    String? archiveCountError;

    try {
      archiveDirectoryExists = await archiveDirectory.exists();
      if (archiveDirectoryExists && countArchiveFiles) {
        var count = 0;
        await for (final entity in archiveDirectory.list(followLinks: false)) {
          if (entity is File) count++;
          if (isCancelled?.call() ?? false) {
            throw const SubtitleLibraryLoadCancelledException();
          }
        }
        archiveFileCount = count;
      }
    } on SubtitleLibraryLoadCancelledException {
      rethrow;
    } catch (error) {
      archiveCountError = error.runtimeType.toString();
    }

    return SubtitleLibraryDiagnostics(
      fileCount: fileCount,
      workCount: workCount,
      totalSize: totalSize,
      databaseBytes: dbBytes,
      databaseError: databaseError,
      archiveDirectoryExists: archiveDirectoryExists,
      archiveFileCount: archiveFileCount,
      archiveCountError: archiveCountError,
    );
  }

  static Future<SubtitleSourceStatus> checkSourceStatus({
    required String relativePath,
    required String rootPath,
    required bool hasContent,
    String? archiveKey,
  }) {
    return const SubtitleSourceStatusService().checkRow(
      relativePath: relativePath,
      rootPath: rootPath,
      fs: const LocalFileSystem(),
      hasContent: hasContent,
      archiveKey: archiveKey,
    );
  }

  static Future<int?> deleteAllSubtitles() async {
    try {
      final count = await withStorage((s) => s.deleteAll());
      _cacheUpdateController.add(null);
      return count;
    } catch (e) {
      _log.captureOutput('[SubtitleLibrary] 删除全部字幕失败: $e');
      return null;
    }
  }

  static Future<SubtitleLibraryExportArchive> exportAllSubtitles({
    void Function(int completed, int total)? onProgress,
  }) async {
    final root = await getSubtitleLibraryDirectory();
    final storage = _storageFor(root.path);
    final rows = await storage.database.getAllFiles();
    final records = <Map<String, Object?>>[];
    for (final row in rows) {
      final relative = row['relative_path'] as String;
      if (!SubtitleLibraryRules.extensions.contains(
        p.posix.extension(relative).toLowerCase(),
      )) {
        continue;
      }
      records.add(<String, Object?>{
        'relative_path': relative,
        'archive_key': row['archive_key'],
        'archive_entry': row['archive_entry'],
        'archive_entry_index': row['archive_entry_index'],
        'archive_offset': row['archive_offset'],
        'archive_compressed_size': row['archive_compressed_size'],
        'archive_uncompressed_size': row['archive_uncompressed_size'],
        'archive_crc32': row['archive_crc32'],
        'archive_method': row['archive_method'],
        'has_lazy': row['has_lazy'],
      });
    }
    if (records.isEmpty) throw StateError('没有可导出的字幕');
    final temporary = await getTemporaryDirectory();
    final stamp = DateTime.now()
        .toIso8601String()
        .replaceAll(RegExp(r'[^0-9]'), '')
        .substring(0, 14);
    return buildSubtitleLibraryZip(
      rootPath: root.path,
      records: records,
      temporaryRoot: temporary,
      fileName: 'KikoFlu_subtitles_$stamp.zip',
      loadBlob: (relative) async {
        final source = await storage.database.getLazySource(relative);
        if (source?.content != null) return source!.content;
        return Uint8List.fromList(
          await storage.readBytes(storage.absolute(relative)),
        );
      },
      onProgress: onProgress,
    );
  }

  static Future<String> saveSubtitleBytes(
    String name,
    List<int> bytes, {
    bool Function()? stillCurrent,
  }) => withStorage((s) async {
    final path = await s.saveBytes(name, bytes, stillCurrent: stillCurrent);
    _cacheUpdateController.add(null);
    return path;
  });

  /// 生成字幕写入字幕库：有 RJ/workId 时固定落在 已解析/RJ<workId> 下，
  /// 并尽量保留音频在原作品目录中的相对目录结构，便于按 workId 直接复用。
  static Future<String> saveGeneratedSubtitle({
    required int workId,
    required String name,
    required List<int> bytes,
    String? sourcePath,
    String? workDirPath,
    bool Function()? stillCurrent,
  }) => withStorage((s) async {
    final parent = generatedSubtitleParent(
      workId: workId,
      sourcePath: sourcePath,
      workDirPath: workDirPath,
    );
    final path = await s.writeBytes(
      parent,
      name,
      bytes,
      stillCurrent: stillCurrent,
    );
    _cacheUpdateController.add(null);
    return path;
  });

  static String generatedSubtitleParent({
    required int workId,
    String? sourcePath,
    String? workDirPath,
  }) {
    if (workId <= 0) return savedFolderName;
    final workFolder = 'RJ$workId';
    final relativeDir = _relativeSourceDirectory(
      sourcePath: sourcePath,
      workDirPath: workDirPath,
    );
    return relativeDir.isEmpty
        ? '$parsedFolderName/$workFolder'
        : '$parsedFolderName/$workFolder/$relativeDir';
  }

  static String _relativeSourceDirectory({
    String? sourcePath,
    String? workDirPath,
  }) {
    final source = sourcePath?.trim();
    if (source == null || source.isEmpty) return '';
    String rel;
    final workDir = workDirPath?.trim();
    if (workDir != null && workDir.isNotEmpty && p.isAbsolute(source)) {
      final normalizedWorkDir = p.normalize(workDir);
      final normalizedSource = p.normalize(source);
      if (!p.isWithin(normalizedWorkDir, normalizedSource)) return '';
      rel = p.relative(p.dirname(normalizedSource), from: normalizedWorkDir);
    } else if (!p.isAbsolute(source)) {
      rel = p.dirname(source);
    } else {
      return '';
    }
    if (rel == '.' || rel.isEmpty) return '';
    final parts = rel
        .split(RegExp(r'[\\/]+'))
        .where((part) => part.isNotEmpty && part != '.' && part != '..')
        .toList();
    return parts.join('/');
  }

  /// A picker can point back into the library (including a symlink alias).
  /// Route that export through the same migration/write boundary.
  static Future<String> exportSubtitleBytes(
    String directory,
    String name,
    List<int> bytes,
  ) => SubtitleLibraryAccess.run(() async {
    final realDirectory = await Directory(directory).resolveSymbolicLinks();
    final download = await DownloadPathService.getDownloadDirectory();
    final root = Directory(p.join(download.path, 'subtitle_library'));
    final realRoot = await root.exists()
        ? await root.resolveSymbolicLinks()
        : null;
    if (realRoot != null &&
        (p.equals(realRoot, realDirectory) ||
            p.isWithin(realRoot, realDirectory))) {
      return withStorage((storage) async {
        final raw = p.relative(realDirectory, from: realRoot);
        final parent = raw == '.'
            ? ''
            : await storage.resolve(p.join(storage.rootPath, raw));
        final path = await storage.writeBytes(parent, name, bytes);
        _cacheUpdateController.add(null);
        return path;
      });
    }
    final safe = SubtitleStoragePathPolicy.currentPlatform().normalizeComponent(
      name,
      sanitize: true,
    );
    var output = p.join(realDirectory, safe);
    var counter = 0;
    while (await FileSystemEntity.type(output, followLinks: false) !=
        FileSystemEntityType.notFound) {
      counter++;
      output = p.join(
        realDirectory,
        '${p.basenameWithoutExtension(safe)}_$counter${p.extension(safe)}',
      );
    }
    await File(output).writeAsBytes(bytes, flush: true);
    return output;
  });

  /// Downloaded/local subtitles outside the library retain their existing
  /// audio-download path contract. Only library paths enter this migration.
  static Future<List<int>> readSubtitleBytes(String path) {
    if (!p.split(path).contains('subtitle_library')) {
      return File(path).readAsBytes();
    }
    return SubtitleLibraryAccess.run(() async {
      final root = await getSubtitleLibraryDirectory();
      if (!p.isWithin(root.path, path)) return File(path).readAsBytes();
      return withStorage((s) => s.readBytes(path));
    });
  }

  static Future<bool> _change(
    Future<void> Function(SubtitleLibraryStorage) action,
  ) async {
    try {
      await withStorage(action);
      _cacheUpdateController.add(null);
      return true;
    } catch (e) {
      _log.captureOutput('[SubtitleLibrary] 操作未完成，文件和迁移日志保留: $e');
      return false;
    }
  }

  static Future<bool> delete(String path, {required bool directory}) =>
      _change((s) => s.delete(path, directory: directory));
  static Future<bool> rename(String path, String name) =>
      _change((s) => s.rename(path, name));
  static Future<bool> move(String path, String directory) =>
      _change((s) => s.move(path, directory));

  static Future<List<Map<String, dynamic>>> getSubFolders(String parentPath) =>
      withStorage((s) async {
        final parent = parentPath == s.rootPath
            ? s.rootPath
            : s.absolute(await s.resolve(parentPath));
        final folders = <Map<String, dynamic>>[];
        await for (final entity
            in s.fs.directory(parent).list(followLinks: false)) {
          if (await s.fs.directory(entity.path).exists() &&
              !p.basename(entity.path).startsWith('.kikoflu-') &&
              await s.fs.type(entity.path, followLinks: false) ==
                  FileSystemEntityType.directory) {
            folders.add({'name': p.basename(entity.path), 'path': entity.path});
          }
        }
        folders.sort(
          (a, b) => (a['name'] as String).compareTo(b['name'] as String),
        );
        return folders;
      });
  @Deprecated('Use getSubFolders for lazy loading instead')
  static Future<List<Map<String, dynamic>>> getAvailableFolders() async {
    final root = await getSubtitleLibraryDirectory();
    final folders = <Map<String, dynamic>>[
      {'name': '根目录', 'path': root.path},
    ];
    for (var i = 0; i < folders.length; i++) {
      folders.addAll(await getSubFolders(folders[i]['path'] as String));
    }
    return folders;
  }

  static ImportResult _result(int imported, int errors, {int works = 0}) =>
      ImportResult(
        importedCount: imported,
        importedWorks: works,
        errorCount: errors,
      );
  static ImportResult _failure(Object error) {
    _log.captureOutput('[SubtitleLibrary] 导入未完成: $error');
    return const ImportResult(status: SubtitleImportStatus.failed);
  }

  static Future<ImportResult> importSubtitleFile() async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: _extensions,
        allowMultiple: true,
      );
      if (picked == null) {
        return const ImportResult(status: SubtitleImportStatus.cancelled);
      }
      return await withStorage((s) async {
        var imported = 0;
        var errors = 0;
        for (final file in picked.files) {
          try {
            if (file.path == null ||
                !_extensions.contains(
                  p.extension(file.name).substring(1).toLowerCase(),
                )) {
              throw const FormatException('不是支持的字幕文件');
            }
            await s.copyFile(
              s.fs.file(file.path!),
              savedFolderName,
              name: file.name,
            );
            imported++;
          } catch (e) {
            errors++;
            if (errors <= 10) _log.captureOutput('[SubtitleLibrary] $e');
          }
        }
        _cacheUpdateController.add(null);
        return _result(imported, errors, works: imported);
      });
    } catch (e) {
      return _failure(e);
    }
  }

  static Future<bool> _archiveNeedsLegacyChoice(String path) async {
    SubtitleZipInput? probe;
    try {
      probe = SubtitleZipInput(path);
      return SubtitleZipNames.needsLegacyChoice(probe, inspectNested: false);
    } catch (_) {
      return false;
    } finally {
      await probe?.close();
    }
  }

  static Future<ImportResult> importFolder({
    void Function(int)? onProgress,
    void Function(SubtitleImportProgress)? onProgressDetails,
    SubtitleImportCancellationToken? cancellationToken,
    Future<SubtitleZipLegacyEncoding?> Function()? selectLegacyEncoding,
  }) async {
    AndroidSubtitleDirectorySelection? android;
    try {
      final String? path;
      if (Platform.isAndroid) {
        android = await _androidPicker.pick(
          allowedExtensions: [..._extensions, 'zip'],
        );
        path = android?.path;
      } else {
        path = await FilePicker.platform.getDirectoryPath();
      }
      if (path == null) {
        return const ImportResult(status: SubtitleImportStatus.cancelled);
      }
      final sourcePath = path;
      final isArchive = android?.isArchive == true;
      final isManifest = android?.isManifest == true;
      var legacy = SubtitleZipLegacyEncoding.cp437;
      if (isArchive) {
        final needsChoice = await _archiveNeedsLegacyChoice(sourcePath);
        if (needsChoice) {
          if (selectLegacyEncoding != null) {
            final chosen = await selectLegacyEncoding();
            if (chosen == null) {
              return const ImportResult(status: SubtitleImportStatus.cancelled);
            }
            legacy = chosen;
          }
        }
      }
      onProgress?.call(0);
      return await withStorage((s) async {
        final root = await Directory(s.rootPath).resolveSymbolicLinks();
        if (isManifest) {
          final source = await File(sourcePath).resolveSymbolicLinks();
          if (p.equals(source, root) || p.isWithin(root, source)) {
            return const ImportResult(
              status: SubtitleImportStatus.invalidSource,
            );
          }
          final importer = SubtitleLibraryImport(
            s,
            onProgress: onProgress,
            onProgressDetails: onProgressDetails,
            cancellationToken: cancellationToken,
          );
          await importer.safManifest(
            sourcePath,
            android?.archiveName ?? '',
            errorCount: android?.errorCount ?? 0,
          );
          _cacheUpdateController.add(null);
          return _result(
            importer.imported,
            importer.errors,
            works: importer.importedWorks,
          );
        }
        if (isArchive) {
          final source = await File(sourcePath).resolveSymbolicLinks();
          if (p.equals(source, root) || p.isWithin(root, source)) {
            return const ImportResult(
              status: SubtitleImportStatus.invalidSource,
            );
          }
          final importer = SubtitleLibraryImport(
            s,
            onProgress: onProgress,
            onProgressDetails: onProgressDetails,
            cancellationToken: cancellationToken,
          );
          await importer.zipFile(
            sourcePath,
            android?.archiveName ?? p.basenameWithoutExtension(sourcePath),
            legacy: legacy,
          );
          _cacheUpdateController.add(null);
          return _result(
            importer.imported,
            importer.errors + (android?.errorCount ?? 0),
            works: importer.importedWorks,
          );
        }
        final source = await Directory(sourcePath).resolveSymbolicLinks();
        if (p.equals(source, root) ||
            p.isWithin(source, root) ||
            p.isWithin(root, source)) {
          return const ImportResult(status: SubtitleImportStatus.invalidSource);
        }
        final importer = SubtitleLibraryImport(
          s,
          onProgress: onProgress,
          onProgressDetails: onProgressDetails,
          cancellationToken: cancellationToken,
        );
        await importer.folder(s.fs.directory(sourcePath), legacy: legacy);
        _cacheUpdateController.add(null);
        return _result(
          importer.imported,
          importer.errors + (android?.errorCount ?? 0),
          works: importer.importedWorks,
        );
      });
    } on SubtitleImportCancelledException {
      return const ImportResult(status: SubtitleImportStatus.cancelled);
    } catch (e) {
      return _failure(e);
    } finally {
      if (android != null) await _androidPicker.release(android.token);
    }
  }

  static Future<ImportResult> importArchive({
    void Function(int)? onProgress,
    void Function(SubtitleImportProgress)? onProgressDetails,
    SubtitleImportCancellationToken? cancellationToken,
    Future<SubtitleZipLegacyEncoding?> Function()? selectLegacyEncoding,
  }) async {
    try {
      final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['zip'],
      );
      final path = picked?.files.single.path;
      if (path == null) {
        return const ImportResult(status: SubtitleImportStatus.cancelled);
      }
      var legacy = SubtitleZipLegacyEncoding.cp437;
      // Inspect root/nested ZIP names outside the library lock.
      final needsChoice = await _archiveNeedsLegacyChoice(path);
      if (needsChoice && selectLegacyEncoding != null) {
        final chosen = await selectLegacyEncoding();
        if (chosen == null) {
          return const ImportResult(status: SubtitleImportStatus.cancelled);
        }
        legacy = chosen;
      }
      return await withStorage((s) async {
        final root = await Directory(s.rootPath).resolveSymbolicLinks();
        final source = await File(path).resolveSymbolicLinks();
        if (p.equals(source, root) || p.isWithin(root, source)) {
          return const ImportResult(status: SubtitleImportStatus.invalidSource);
        }
        var adoptSource = false;
        if (Platform.isAndroid) {
          try {
            final temp = await getTemporaryDirectory();
            adoptSource = p.isWithin(temp.path, path);
          } catch (_) {
            adoptSource = false;
          }
        }
        final importer = SubtitleLibraryImport(
          s,
          onProgress: onProgress,
          onProgressDetails: onProgressDetails,
          cancellationToken: cancellationToken,
        );
        await importer.zipFile(
          path,
          p.basenameWithoutExtension(path),
          legacy: legacy,
          adoptSource: adoptSource,
        );
        _cacheUpdateController.add(null);
        return _result(
          importer.imported,
          importer.errors,
          works: importer.importedWorks,
        );
      });
    } on SubtitleImportCancelledException {
      return const ImportResult(status: SubtitleImportStatus.cancelled);
    } catch (e) {
      return _failure(e);
    }
  }
}

enum SubtitleImportStatus { completed, cancelled, invalidSource, failed }

/// Data only: UI localizes status/counts at display time; logs retain details.
class ImportResult {
  final SubtitleImportStatus status;
  final int importedCount;
  final int importedWorks;
  final int errorCount;
  bool get success =>
      status == SubtitleImportStatus.completed && importedCount > 0;

  const ImportResult({
    this.status = SubtitleImportStatus.completed,
    this.importedCount = 0,
    this.importedWorks = 0,
    this.errorCount = 0,
  });
}

/// 字幕库统计信息
class LibraryStats {
  final int totalFiles;
  final int totalWorks;
  final int totalSize;
  final int folderCount;
  final bool sizeAvailable;

  LibraryStats({
    required this.totalFiles,
    this.totalWorks = 0,
    required this.totalSize,
    required this.folderCount,
    this.sizeAvailable = true,
  });

  factory LibraryStats.fromDatabase(
    SubtitleLibraryStatistics statistics,
  ) {
    return LibraryStats(
      totalFiles: statistics.totalFiles,
      totalWorks: statistics.totalWorks,
      totalSize: statistics.totalSize,
      folderCount: 0,
    );
  }

  /// 大库分页和诊断刷新只拿到低成本聚合结果；文件数或作品数未知时
  /// 返回 null，由页面保留上一次成功统计，避免把“未知”显示成 0。
  /// 体积可能因 SAF 元数据缺失而为 null，此时只隐藏体积次级信息。
  static LibraryStats? fromDiagnostics(
    SubtitleLibraryDiagnostics diagnostics,
  ) {
    final fileCount = diagnostics.fileCount;
    final workCount = diagnostics.workCount;
    if (fileCount == null || workCount == null) return null;
    return LibraryStats(
      totalFiles: fileCount,
      totalWorks: workCount,
      totalSize: diagnostics.totalSize ?? 0,
      folderCount: 0,
      sizeAvailable: diagnostics.totalSize != null,
    );
  }

  factory LibraryStats.fromTree(List<Map<String, dynamic>> files) {
    var count = 0;
    var size = 0;
    var folders = 0;
    final works = <String>{};
    void visit(
      List<Map<String, dynamic>> items, {
      String? category,
      String? workKey,
    }) {
      for (final item in items) {
        if (item['type'] == 'folder') {
          folders++;
          final title = item['title'] as String? ?? '';
          visit(
            item['children'] as List<Map<String, dynamic>>,
            category: category ?? title,
            workKey: workKey ?? (category == null ? null : '$category/$title'),
          );
        } else {
          count++;
          size += item['size'] as int? ?? 0;
          final title = item['title'] as String? ?? '';
          works.add(workKey ?? (category == null ? title : '$category/$title'));
        }
      }
    }

    visit(files);
    return LibraryStats(
      totalFiles: count,
      totalWorks: works.length,
      totalSize: size,
      folderCount: folders,
    );
  }

  String get sizeFormatted {
    if (totalSize < 1024) {
      return '$totalSize B';
    } else if (totalSize < 1024 * 1024) {
      return '${(totalSize / 1024).toStringAsFixed(1)} KB';
    } else if (totalSize < 1024 * 1024 * 1024) {
      return '${(totalSize / (1024 * 1024)).toStringAsFixed(1)} MB';
    } else {
      return '${(totalSize / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB';
    }
  }
}


/// 字幕库错误页使用的非敏感诊断计数。所有路径均不保存到该模型。
class SubtitleLibraryDiagnostics {
  const SubtitleLibraryDiagnostics({
    this.fileCount,
    this.workCount,
    this.totalSize,
    this.databaseBytes,
    this.databaseError,
    this.archiveDirectoryExists,
    this.archiveFileCount,
    this.archiveCountError,
    this.currentDirectory,
    this.pageOffset,
    this.pageSize,
    this.hasMore,
    this.paginationMode,
  });

  final int? fileCount;
  final int? workCount;
  final int? totalSize;
  final int? databaseBytes;
  final String? databaseError;
  final bool? archiveDirectoryExists;
  final int? archiveFileCount;
  final String? archiveCountError;
  final String? currentDirectory;
  final int? pageOffset;
  final int? pageSize;
  final bool? hasMore;
  final String? paginationMode;

  SubtitleLibraryDiagnostics copyWith({
    String? currentDirectory,
    int? pageOffset,
    int? pageSize,
    bool? hasMore,
    String? paginationMode,
  }) {
    return SubtitleLibraryDiagnostics(
      fileCount: fileCount,
      workCount: workCount,
      totalSize: totalSize,
      databaseBytes: databaseBytes,
      databaseError: databaseError,
      archiveDirectoryExists: archiveDirectoryExists,
      archiveFileCount: archiveFileCount,
      archiveCountError: archiveCountError,
      currentDirectory: currentDirectory ?? this.currentDirectory,
      pageOffset: pageOffset ?? this.pageOffset,
      pageSize: pageSize ?? this.pageSize,
      hasMore: hasMore ?? this.hasMore,
      paginationMode: paginationMode ?? this.paginationMode,
    );
  }

  Map<String, dynamic> toLogMap() {
    return <String, dynamic>{
      'db_rows': fileCount,
      'db_works': workCount,
      'db_total_size': totalSize,
      'db_bytes': databaseBytes,
      'db_error': databaseError,
      'lazy_archive_dir_exists': archiveDirectoryExists,
      'lazy_archive_files': archiveFileCount,
      'lazy_count_error': archiveCountError,
      'current_directory': currentDirectory,
      'page_offset': pageOffset,
      'page_size': pageSize,
      'has_more': hasMore,
      'pagination_mode': paginationMode,
    };
  }

  String toUserText() {
    String value(int? number) => number == null ? '未知' : number.toString();
    final archiveState = archiveCountError != null
        ? '无法读取'
        : archiveFileCount != null
            ? '$archiveFileCount 个文件'
            : (archiveDirectoryExists == true ? '存在（未计数）' : '不存在或无法读取');
    return [
      '数据库行数：${value(fileCount)}',
      '作品/专辑数（优先 work_id，缺失时按作品目录聚合）：${value(workCount)}',
      '字幕总大小：${totalSize == null ? '未知' : '$totalSize B'}',
      '数据库文件大小：${databaseBytes == null ? '未知' : '$databaseBytes B'}',
      '归档目录：$archiveState',
      if (paginationMode != null) '加载方式：$paginationMode',
      if (currentDirectory != null && currentDirectory!.isNotEmpty)
        '当前目录：$currentDirectory',
      if (pageSize != null)
        '分页：${pageOffset ?? 0}-${(pageOffset ?? 0) + pageSize!}，更多=${hasMore == true ? '是' : '否'}',
    ].join('\n');
  }
}
