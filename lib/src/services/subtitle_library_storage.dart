import 'dart:async';
import 'dart:io' as io;
import 'dart:isolate';

import 'package:file/file.dart';
import 'package:file/local.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqflite/sqflite.dart' show ConflictAlgorithm;

import 'subtitle_database.dart';
import 'subtitle_legacy_cache.dart';
import 'subtitle_library_access.dart';
import 'subtitle_library_import_batch.dart';
import 'subtitle_library_lazy_store.dart';
import 'subtitle_library_migrator.dart';
import 'subtitle_library_rules.dart';
import 'android_subtitle_directory_picker.dart';
import 'subtitle_storage_path_policy.dart';

/// All physical subtitle writes and reads pass this boundary. External picker
/// and network waits happen before acquiring it. Tests use the same production
/// implementation with a memory filesystem and real SQLite.
class SubtitleLibraryStorage {
  SubtitleLibraryStorage({
    required this.rootPath,
    required this.database,
    FileSystem? fileSystem,
    this.log,
  }) : fs = fileSystem ?? const LocalFileSystem();
  final String rootPath;
  final SubtitleDatabase database;
  final FileSystem fs;
  final void Function(String)? log;
  static final _accessZone = Object();
  SubtitleStoragePathPolicy get policy => database.policy;
  late final SubtitleLibraryLazyStore lazyStore = SubtitleLibraryLazyStore(
    rootPath: rootPath,
    fs: fs,
  );
  SubtitleLibraryMigrator get migrator => SubtitleLibraryMigrator(
    database: database,
    rootPath: rootPath,
    fileSystem: fs,
    log: log,
  );

  Future<T> access<T>(Future<T> Function() action, {bool maintain = true}) {
    if (Zone.current[_accessZone] == rootPath) return action();
    return SubtitleLibraryAccess.run(() async {
      if (await fs.type(rootPath, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const SubtitleStoragePathException('字幕库根目录不能是符号链接');
      }
      await fs.directory(rootPath).create(recursive: true);
      // OS lock protects another app process. The queue also protects
      // operations in this isolate, which an advisory file lock cannot do.
      io.RandomAccessFile? lock;
      try {
        if (fs is LocalFileSystem) {
          if (await fs.type(
                fs.path.join(rootPath, '.kikoflu-lock'),
                followLinks: false,
              ) ==
              FileSystemEntityType.link) {
            throw const SubtitleStoragePathException('字幕库锁文件不能是符号链接');
          }
          lock = await io.File(
            fs.path.join(rootPath, '.kikoflu-lock'),
          ).open(mode: io.FileMode.append);
          await lock.lock(io.FileLock.blockingExclusive);
        }
        if (fs is LocalFileSystem) {
          _scheduleTrashCleanupOnFirstAccess(rootPath);
        }
        final first = await database.getMeta('migration_version') == null;
        if (first) await _importLegacyCache();
        final dirty = await database.getMeta('path_dirty') == '1';
        // 只有显式初始化/刷新才做全量路径修复与补索引。普通打开、导入、
        // 删除和保存沿用已有索引，避免异常中断后的脏标记卡住整个字幕库。
        final repair = first || (maintain && dirty);
        await migrator.migrate(
          force: repair,
          reconcile: () => _reconcile(indexNew: repair),
        );
        if (first) await database.setMeta('migration_version', '1');
        if (dirty && repair) await database.setMeta('path_dirty', '0');
        return await runZoned(action, zoneValues: {_accessZone: rootPath});
      } finally {
        if (lock != null) {
          try {
            await lock.unlock();
          } finally {
            await lock.close();
          }
        }
      }
    });
  }

  Future<SubtitleLibraryImportBatch> beginImportBatch({
    Duration flushInterval = const Duration(milliseconds: 500),
  }) async {
    final batch = SubtitleLibraryImportBatch(
      rootPath: rootPath,
      database: database,
      fs: fs,
      lazyStore: lazyStore,
      log: log,
      flushInterval: flushInterval,
    );
    await batch.begin();
    return batch;
  }

  Future<void> initialize() => access(() async {});
  Future<void> rescan() => access(() async {
    await migrator.migrate(
      force: true,
      reconcile: () => _reconcile(indexNew: true),
    );
    await database.setMeta('path_dirty', '0');
  }, maintain: false);

  // Never clear a v2 index on refresh. Missing files may be temporarily
  // unavailable. Keep their rows and all metadata until an explicit delete.
  Future<int> _reconcile({required bool indexNew}) async {
    final db = await database.database;
    // Only inspect noncanonical rows. A previous OS may already have
    // normalized the disk name while leaving the v2 reference unchanged.
    final aliases = <String, int?>{};
    var after = 0;
    while (true) {
      final rows = await db.query(
        'subtitle_files',
        columns: ['id', 'relative_path'],
        where: 'id > ?',
        whereArgs: [after],
        limit: 128,
        orderBy: 'id',
      );
      if (rows.isEmpty) break;
      for (final row in rows) {
        final path = row['relative_path'] as String;
        final normalized = policy.normalizeUnicode(path);
        if (path == normalized) continue;
        final actual = await existingFile(path);
        if (actual == null || actual != absolute(normalized)) continue;
        // Leave multiple references intact rather than choosing a winner.
        aliases[normalized] = aliases.containsKey(normalized)
            ? null
            : row['id'] as int;
      }
      after = rows.last['id'] as int;
    }
    var conflicts = 0;
    for (final entry in aliases.entries) {
      if (entry.value == null) {
        conflicts++;
        continue;
      }
      final updated = await db.update(
        'subtitle_files',
        {'relative_path': entry.key},
        where: 'id = ?',
        whereArgs: [entry.value],
        conflictAlgorithm: ConflictAlgorithm.ignore,
      );
      if (updated == 0) conflicts++;
    }
    if (!indexNew) return conflicts;
    // 预加载全部已索引路径，扫描时不再为每个文件单独查询数据库。
    final indexed = await database.getAllRelativePaths();
    final newPaths = <String>[];
    Future<void> visit(Directory dir, String prefix) async {
      await for (final entry in dir.list(followLinks: false)) {
        final name = fs.path.basename(entry.path);
        if (name.startsWith('.kikoflu-')) continue;
        final path = '$prefix$name';
        if (entry is Directory) {
          await visit(entry, '$path/');
        } else if (entry is File &&
            SubtitleLibraryRules.extensions.contains(
              fs.path.extension(name).toLowerCase(),
            ) &&
            !aliases.containsKey(path) &&
            !indexed.contains(path)) {
          indexed.add(path);
          newPaths.add(path);
        }
      }
    }

    await visit(fs.directory(rootPath), '');
    for (var offset = 0; offset < newPaths.length; offset += 256) {
      final end = offset + 256 < newPaths.length
          ? offset + 256
          : newPaths.length;
      final records = <SubtitleFileRecord>[];
      for (final relative in newPaths.sublist(offset, end)) {
        final stat = await fs.file(absolute(relative)).stat();
        final parts = relative.split('/');
        records.add(
          SubtitleFileRecord(
            fileName: parts.last,
            relativePath: relative,
            category: parts.length > 1 ? parts.first : '',
            workId: SubtitleDatabase.workId(relative),
            fileSize: stat.size,
            modifiedAt: stat.modified.toIso8601String(),
          ),
        );
      }
      await database.insertFiles(records);
    }
    return conflicts;
  }

  /// Download-root relocation publishes a fully verified copy. The old
  /// library is retained for recovery until the user chooses to remove it.
  /// A failed/partial copy never becomes the selected root or overwrites one.
  Future<void> copyTo(String destination) => access(() async {
    if (fs.path.equals(rootPath, destination) ||
        fs.path.isWithin(rootPath, destination)) {
      throw const SubtitleStoragePathException('目标目录不能位于原字幕库内部');
    }
    final id = await migrator.libraryId();
    Future<bool> sameLibrary() async {
      if (await fs.type(destination, followLinks: false) !=
          FileSystemEntityType.directory) {
        return false;
      }
      final previous = fs.file(
        fs.path.join(destination, SubtitleLibraryMigrator.markerName),
      );
      return await fs.type(previous.path, followLinks: false) ==
              FileSystemEntityType.file &&
          await previous.readAsString() == id;
    }

    if (await fs.type(destination, followLinks: false) !=
            FileSystemEntityType.notFound &&
        !await sameLibrary()) {
      throw const SubtitleStoragePathException('目标已有其他字幕库，请选择空目录；原库已保留');
    }
    final parent = fs.directory(fs.path.dirname(destination));
    await parent.create(recursive: true);
    final realParent = await parent.resolveSymbolicLinks();
    final realRoot = await fs.directory(rootPath).resolveSymbolicLinks();
    if (fs.path.equals(realParent, realRoot) ||
        fs.path.isWithin(realRoot, realParent) ||
        fs.path.equals(
          fs.path.join(realParent, fs.path.basename(destination)),
          realRoot,
        )) {
      throw const SubtitleStoragePathException('目标目录与原字幕库重叠');
    }
    final stage = await parent.createTemp('.kikoflu-transfer-');
    // Keep an incomplete copy if interrupted. Source is never deleted.
    await for (final entry
        in fs.directory(rootPath).list(recursive: true, followLinks: false)) {
      final relative = fs.path.relative(entry.path, from: rootPath);
      if (relative == '.kikoflu-lock' ||
          relative == SubtitleLibraryMigrator.copyMarker) {
        continue;
      }
      final output = fs.path.join(stage.path, relative);
      // Different volumes can equate more Unicode spellings than Dart's
      // lowercase key (e.g. ss/ß). Probe the destination filesystem itself;
      // per-file hashes alone cannot detect a later copy overwriting it.
      if (await fs.type(output, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw SubtitleStoragePathException('目标卷名称冲突，原库及副本已保留: $relative');
      }
      if (entry is Directory) {
        await fs.directory(output).create(recursive: true);
      } else if (entry is File) {
        await fs.file(output).parent.create(recursive: true);
        await entry.copy(output);
        final before = await sha256.bind(entry.openRead()).first;
        final after = await sha256.bind(fs.file(output).openRead()).first;
        if (before != after) {
          throw const SubtitleStoragePathException('字幕库副本校验失败');
        }
      } else if (entry is Link) {
        await fs.link(output).parent.create(recursive: true);
        await fs.link(output).create(await entry.target());
      }
    }
    await SubtitleLibraryMigrator(
      database: database,
      rootPath: stage.path,
      fileSystem: fs,
    ).markCopy();
    if (await fs.type(destination, followLinks: false) !=
        FileSystemEntityType.notFound) {
      if (!await sameLibrary()) {
        throw const SubtitleStoragePathException('目标已被占用，保留源库和副本');
      }
      // Returning to a prior root (or retrying after publication) preserves
      // that entire older copy, including files added outside the app.
      final previous = await parent.createTemp('.kikoflu-previous-library-');
      await fs
          .directory(destination)
          .rename(fs.path.join(previous.path, 'library'));
      log?.call('[SubtitleLibrary] 原目标字幕库保留于 ${previous.path}');
    }
    await stage.rename(destination);
  });

  /// A v1 JSON cache contains only an index, but import its raw references
  /// before migration so missing entries are preserved. Keep the original
  /// cache on disk for recovery; never delete it to hide an import error.
  Future<void> _importLegacyCache() async {
    if (await database.getMeta('legacy_json_imported') != null) return;
    final file = fs.file(fs.path.join(rootPath, 'library_cache.json'));
    if (await fs.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      await database.setMeta('legacy_json_imported', 'absent');
      return;
    }
    final db = await database.database;
    try {
      await db.transaction((txn) async {
        await for (final map in subtitleLegacyLeaves(file.openRead())) {
          final path = (map['path'] as String).replaceAll('\\', '/');
          const boundary = '/subtitle_library/';
          final at = path.lastIndexOf(boundary);
          final relative = at < 0 ? path : path.substring(at + boundary.length);
          final found = await txn.query(
            'subtitle_files',
            columns: ['id'],
            where: 'relative_path = ?',
            whereArgs: [relative],
            limit: 1,
          );
          if (found.isNotEmpty) continue;
          await txn.insert('subtitle_files', {
            'file_name': map['title'] ?? relative.split('/').last,
            'relative_path': relative,
            'work_id': SubtitleDatabase.workId(relative),
            'category': relative.split('/').first,
            'file_size': map['size'] ?? 0,
            'modified_at': map['modified'],
          });
        }
        await txn.insert('library_meta', {
          'key': 'legacy_json_imported',
          'value': 'complete',
        });
      });
    } on FormatException catch (error) {
      log?.call('[SubtitleLibrary] 旧 JSON 缓存不可读，保留原文件: $error');
      await database.setMeta('legacy_json_imported', 'unreadable-preserved');
    }
  }

  String absolute(String relative) =>
      SubtitleStoragePathPolicy.existingPath(rootPath, relative, fs.path);

  Future<void> validateAncestors(
    String relative, {
    bool includeLeaf = false,
  }) async {
    absolute(relative);
    final parts = relative.split('/');
    var current = rootPath;
    for (var i = 0; i < parts.length - (includeLeaf ? 0 : 1); i++) {
      current = fs.path.join(current, parts[i]);
      if (await fs.type(current, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const SubtitleStoragePathException('不跟随字幕库中的符号链接');
      }
    }
  }

  Future<String?> existingDirectory(String parent, String name) async {
    // An external component containing a separator must be escaped on write.
    if (name.contains('/') ||
        name.contains('\\') ||
        name == '.' ||
        name == '..') {
      return null;
    }
    if (await fs.type(absolute(parent), followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
    await validateAncestors(parent, includeLeaf: true);
    final key = policy.normalizeUnicode(name);
    String? found;
    await for (final entry
        in fs.directory(absolute(parent)).list(followLinks: false)) {
      if (entry is! Directory) continue;
      final candidate = fs.path.basename(entry.path);
      if (candidate.startsWith('.kikoflu-')) continue;
      if (candidate == name) return '$parent/$name';
      if (policy.normalizeUnicode(candidate) == key) {
        if (found != null) return null;
        found = '$parent/$candidate';
      }
    }
    return found;
  }

  Future<String> availableName(
    String parent,
    String raw, {
    String? identity,
  }) async {
    final name = policy.normalizeComponent(raw, sanitize: true);
    if (parent.isNotEmpty) {
      await validateAncestors(parent, includeLeaf: true);
      parent = await _resolveRelative(parent, createParents: true);
    }
    final dir = fs.directory(parent.isEmpty ? rootPath : absolute(parent));
    await dir.create(recursive: true);
    var candidate = name;
    var counter = 0;
    while (true) {
      var occupied = false;
      final key = policy.canonicalKey(candidate);
      await for (final entity in dir.list(followLinks: false)) {
        try {
          if (policy.canonicalKey(fs.path.basename(entity.path)) == key) {
            occupied = true;
            break;
          }
        } on SubtitleStoragePathException {
          // Legacy invalid names are still physical occupants.
        }
      }
      final relative = parent.isEmpty ? candidate : '$parent/$candidate';
      if (!occupied &&
          !await database.containsPath(relative) &&
          await fs.type(absolute(relative), followLinks: false) ==
              FileSystemEntityType.notFound) {
        return relative;
      }
      counter++;
      final suffix = SubtitleStoragePathPolicy.stableSuffix(identity ?? raw);
      candidate = policy.withSuffix(
        name,
        counter == 1 ? suffix : '$suffix-$counter',
      );
    }
  }

  Future<String> saveBytes(
    String fileName,
    List<int> bytes, {
    bool Function()? stillCurrent,
  }) => writeBytes('已保存', fileName, bytes, stillCurrent: stillCurrent);

  Future<String> writeBytes(
    String parent,
    String fileName,
    List<int> bytes, {
    bool Function()? stillCurrent,
  }) => access(() async {
    if (stillCurrent != null && !stillCurrent()) {
      throw const SubtitleWriteCancelled();
    }
    final relative = await availableName(parent, fileName);
    await validateAncestors(relative);
    final wasDirty = await database.getMeta('path_dirty') == '1';
    await database.setMeta('path_dirty', '1');
    final staging = await fs.directory(rootPath).createTemp('.kikoflu-write-');
    final temp = fs.file(fs.path.join(staging.path, 'content'));
    try {
      await temp.writeAsBytes(bytes, flush: true);
      if (stillCurrent != null && !stillCurrent()) {
        if (!wasDirty) await database.setMeta('path_dirty', '0');
        throw const SubtitleWriteCancelled();
      }
      // No await between final ownership/existence checks and publication.
      final destination = absolute(relative);
      if (fs.typeSync(destination, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const SubtitleStoragePathException('目标已被占用');
      }
      temp.renameSync(destination);
      await indexFile(relative, displayName: fileName);
      if (!wasDirty) await database.setMeta('path_dirty', '0');
      return destination;
    } finally {
      if (await temp.exists()) await temp.delete();
      await staging.delete();
    }
  });

  Future<void> indexFile(String relative, {String? displayName}) async {
    final stat = await fs.file(absolute(relative)).stat();
    final parts = relative.split('/');
    await database.insertFile(
      SubtitleFileRecord(
        fileName: displayName ?? parts.last,
        relativePath: relative,
        category: parts.length > 1 ? parts.first : '',
        workId: SubtitleDatabase.workId(relative),
        fileSize: stat.size,
        modifiedAt: stat.modified.toIso8601String(),
      ),
    );
  }

  Future<String> copyFile(File source, String parent, {String? name}) async {
    final relative = await availableName(
      parent,
      name ?? fs.path.basename(source.path),
      identity: source.path,
    );
    await validateAncestors(relative);
    final staging = await fs.directory(rootPath).createTemp('.kikoflu-copy-');
    final wasDirty = await database.getMeta('path_dirty') == '1';
    await database.setMeta('path_dirty', '1');
    final temp = fs.file(fs.path.join(staging.path, 'content'));
    try {
      await source.copy(temp.path);
      if (await fs.type(absolute(relative), followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const SubtitleStoragePathException('目标已被占用');
      }
      await temp.rename(absolute(relative));
      await indexFile(
        relative,
        displayName: name ?? fs.path.basename(source.path),
      );
      if (!wasDirty) await database.setMeta('path_dirty', '0');
      return relative;
    } finally {
      if (await temp.exists()) await temp.delete();
      await staging.delete();
    }
  }

  /// Keep existing names literal. An old database or picker may use a
  /// different canonical spelling. Only a unique equivalent is usable.
  Future<String> _resolveRelative(
    String raw, {
    bool createParents = false,
  }) async {
    absolute(raw);
    final result = <String>[];
    var parent = rootPath;
    final parts = raw.split('/');
    for (final name in parts) {
      var path = fs.path.join(parent, name);
      var type = await fs.type(path, followLinks: false);
      var actual = name;
      if (type == FileSystemEntityType.notFound ||
          policy.normalizeUnicode(name) != name) {
        String? match;
        final key = policy.normalizeUnicode(name);
        await for (final entry
            in fs.directory(parent).list(followLinks: false)) {
          final candidate = fs.path.basename(entry.path);
          if (candidate == name) {
            match = name;
            break;
          }
          if (policy.normalizeUnicode(candidate) != key) continue;
          if (match != null) {
            throw const SubtitleStoragePathException('存在多个等价名称');
          }
          match = candidate;
        }
        if (match == null && !createParents) {
          throw const SubtitleSourceMissingException('字幕索引仍在，但原字幕文件已缺失', code: 'source_not_found');
        }
        actual = match ?? policy.normalizeComponent(name, sanitize: true);
        path = fs.path.join(parent, actual);
        type = await fs.type(path, followLinks: false);
        if (type == FileSystemEntityType.notFound && createParents) {
          await fs.directory(path).create();
          type = FileSystemEntityType.directory;
        }
      }
      if (type == FileSystemEntityType.link ||
          ((createParents || result.length < parts.length - 1) &&
              type != FileSystemEntityType.directory)) {
        throw const SubtitleStoragePathException('字幕库中存在链接或同名文件');
      }
      result.add(actual);
      parent = path;
    }
    return result.join('/');
  }

  String _relative(String path) {
    if (!fs.path.isWithin(rootPath, path)) {
      throw const SubtitleStoragePathException('路径不在字幕库内');
    }
    return fs.path.split(fs.path.relative(path, from: rootPath)).join('/');
  }

  Future<String> resolve(String path) => _resolveRelative(_relative(path));

  // Never substitute a different equivalent name for an obsolete selection.
  // Even an APFS exists() lookup can succeed for a different spelling.
  Future<String> _exact(String path) async {
    final relative = _relative(path);
    absolute(relative);
    var parent = rootPath;
    for (final name in relative.split('/')) {
      final found = await fs
          .directory(parent)
          .list(followLinks: false)
          .any(
            (entry) => entry is! Link && fs.path.basename(entry.path) == name,
          );
      if (!found) throw const SubtitleStoragePathException('选中的路径已变化');
      parent = fs.path.join(parent, name);
    }
    return relative;
  }

  Future<String?> existingFile(String relative) async {
    try {
      final path = absolute(await _resolveRelative(relative));
      return await fs.type(path, followLinks: false) ==
              FileSystemEntityType.file
          ? path
          : null;
    } on SubtitleStoragePathException {
      return null;
    }
  }

  /// 统一读取层：已有物理字幕优先读取物理文件；惰性记录按需从 SQLite
  /// BLOB 或应用内 ZIP 条目读取，不要求预先物化字幕文件。
  Future<List<int>> readBytes(String path) => access(() async {
    final relative = _relative(path);
    absolute(relative);
    final physical = await existingFile(relative);
    if (physical != null) return fs.file(physical).readAsBytes();
    final source = await database.getLazySource(relative);
    if (source == null) {
      throw const SubtitleSourceMissingException('字幕索引仍在，但原字幕文件已缺失', code: 'source_not_found');
    }
    if (source.content != null) return source.content!;
    if (!source.hasArchive) {
      throw const SubtitleSourceMissingException('字幕索引仍在，但内置字幕内容不可用', code: 'content_unavailable');
    }
    final key = source.archiveKey!;
    if (key.isEmpty ||
        key.contains('/') ||
        key.contains('\\') ||
        key == '.' ||
        key == '..') {
      throw const SubtitleStoragePathException('字幕归档引用无效');
    }
    if (key.startsWith('saf:')) {
      final token = key.substring(4);
      if (token.isEmpty ||
          token.contains('/') ||
          token.contains('\\') ||
          token.contains('..')) {
        throw const SubtitleSourceMissingException('字幕来源索引无效', code: 'saf_index_invalid');
      }
      final manifestPath = lazyStore.safManifestPath(token);
      if (await fs.type(manifestPath, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const SubtitleSourceMissingException('字幕来源索引缺失', code: 'saf_manifest_missing');
      }
      try {
        return await const AndroidSubtitleDirectoryPicker().readSafEntry(
          manifestPath: manifestPath,
          entry: source.archiveEntry ?? relative,
        );
      } catch (_) {
        throw const SubtitleSourceMissingException('字幕来源文件夹已不可用', code: 'saf_folder_unavailable');
      }
    }
    final archivePath = lazyStore.archivePath(key);
    final ref = LazyArchiveRef(
      archiveKey: key,
      archiveEntry: source.archiveEntry ?? relative,
      entryIndex: source.archiveEntryIndex ?? 0,
      localOffset: source.archiveOffset!,
      compressedSize: source.archiveCompressedSize!,
      uncompressedSize: source.archiveUncompressedSize!,
      crc32: source.archiveCrc32!,
      method: source.archiveMethod!,
    );
    if (fs is LocalFileSystem) {
      if (await fs.type(archivePath, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const SubtitleSourceMissingException('字幕归档文件已缺失', code: 'archive_missing');
      }
      return readLazyZipEntryBytesLocal(archivePath, ref);
    }
    if (await fs.type(archivePath, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const SubtitleSourceMissingException('字幕归档文件已缺失', code: 'archive_missing');
    }
    return readLazyZipEntryBytesFromArchive(
      await fs.file(archivePath).readAsBytes(),
      ref,
    );
  });

  /// 返回逻辑字幕路径：物理文件存在时返回物理路径，惰性索引存在时也返回
  /// 字幕库内逻辑路径，供播放匹配和按需加载使用。
  Future<String?> existingSubtitle(String relative) async {
    final physical = await existingFile(relative);
    if (physical != null) return physical;
    try {
      absolute(relative);
      if (await database.hasLazySource(relative)) {
        return absolute(relative);
      }
    } on SubtitleStoragePathException {
      return null;
    }
    return null;
  }

  Future<void> delete(String path, {bool directory = false}) =>
      access(() async {
        String relative;
        FileSystemEntityType type;
        try {
          relative = await _exact(path);
          type = await fs.type(absolute(relative), followLinks: false);
        } on SubtitleStoragePathException {
          relative = _relative(path);
          absolute(relative);
          type = await fs.type(absolute(relative), followLinks: false);
          final hasDb = directory
              ? await database.containsPath(relative, directory: true)
              : await database.hasLazySource(relative);
          if (!hasDb) rethrow;
        }
        if (!directory && type == FileSystemEntityType.file) {
          await fs.file(absolute(relative)).delete();
          await database.deleteByRelativePath(relative);
        } else if (!directory &&
            type != FileSystemEntityType.directory &&
            type != FileSystemEntityType.link) {
          final deleted = await database.deleteByRelativePath(relative);
          if (deleted == 0) {
            throw const SubtitleStoragePathException('文件不存在');
          }
        } else if (!directory) {
          throw const SubtitleStoragePathException('不是字幕文件');
        } else if (type == FileSystemEntityType.directory) {
          if (relative == '.' || relative.isEmpty) {
            throw const SubtitleStoragePathException('不能删除字幕库根目录');
          }
          final first = relative.split('/').first;
          if (first == lazyDirectoryName || first.startsWith('.kikoflu-')) {
            throw const SubtitleStoragePathException('不能删除字幕库内部目录');
          }
          if (await fs.type(absolute(relative), followLinks: false) ==
              FileSystemEntityType.link) {
            throw const SubtitleStoragePathException('不跟随符号链接');
          }
          // 单事务清掉该目录的索引，再把整棵目录一次 rename 进同卷回收站，
          // 立即释放 UI；后台 isolate 只清字幕文件并还原非字幕文件。
          await database.deleteByRelativePathPrefix(relative);
          if (fs is LocalFileSystem) {
            _moveDirectoryToTrashSync(rootPath, relative);
            _enqueueTrashCleanup(rootPath);
          } else {
            await _moveDirectoryToTrashWithFs(relative);
            await _cleanupTrashWithFs();
          }
        } else if (type != FileSystemEntityType.link &&
            await database.containsPath(relative, directory: true)) {
          await database.deleteByRelativePathPrefix(relative);
        } else {
          throw const SubtitleStoragePathException('目录不存在');
        }
      });

  /// 全部删除：单事务清空索引后将字幕顶层目录一次 rename 到同卷回收站，
  /// 立即返回 UI；回收站由后台 isolate 清理，非字幕文件/音频/锁/标记保留。
  Future<int> deleteAll() => access(() async {
    final dbDeleted = await database.deleteAllFiles();
    await database.setMeta('path_dirty', '0');
    if (fs is LocalFileSystem) {
      _moveSubtitleDirectoriesToTrashSync(rootPath);
      _enqueueTrashCleanup(rootPath);
    } else {
      await _moveSubtitleDirectoriesToTrashWithFs();
      await _cleanupTrashWithFs();
    }
    return dbDeleted;
  }, maintain: false);

  Future<void> _moveDirectoryToTrashWithFs(String relative) async {
    final source = fs.directory(
      SubtitleStoragePathPolicy.existingPath(rootPath, relative, fs.path),
    );
    if (await fs.type(source.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const SubtitleStoragePathException('目录不存在');
    }
    var trashPath = fs.path.join(
      rootPath,
      '.kikoflu-trash-${DateTime.now().microsecondsSinceEpoch}',
    );
    var suffix = 1;
    while (await fs.type(trashPath, followLinks: false) !=
        FileSystemEntityType.notFound) {
      trashPath = fs.path.join(
        rootPath,
        '.kikoflu-trash-${DateTime.now().microsecondsSinceEpoch}-${suffix++}',
      );
    }
    final destination = fs.path.joinAll([trashPath, ...relative.split('/')]);
    await fs.directory(fs.path.dirname(destination)).create(recursive: true);
    await source.rename(destination);
  }

  Future<void> _moveSubtitleDirectoriesToTrashWithFs() async {
    if (await fs.type(rootPath, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    Directory? trash;
    for (final name in _subtitleTopLevelDirectoryNames) {
      final source = fs.directory(fs.path.join(rootPath, name));
      if (await fs.type(source.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        continue;
      }
      trash ??= fs.directory(
        fs.path.join(
          rootPath,
          '.kikoflu-trash-${DateTime.now().microsecondsSinceEpoch}',
        ),
      );
      if (await fs.type(trash.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        await trash.create(recursive: true);
      }
      try {
        await source.rename(fs.path.join(trash.path, name));
      } catch (_) {
        // 单个顶层目录 rename 失败不阻塞索引清空，保留给后续清理。
      }
    }
  }

  Future<void> _cleanupTrashWithFs() async {
    if (await fs.type(rootPath, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    await for (final entity
        in fs.directory(rootPath).list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = fs.path.basename(entity.path);
      if (!name.startsWith('.kikoflu-trash-')) continue;
      try {
        await entity.delete(recursive: true);
      } catch (_) {
        // 清理失败下次启动/删除继续兜底。
      }
    }
  }

  Future<void> rename(String path, String name) => access(() async {
    final source = await _exact(path);
    // A new name is one component, never an injected path.
    if (name.contains('/') || name.contains('\\')) {
      throw const SubtitleStoragePathException('名称不能包含路径分隔符');
    }
    final normalized = policy.normalizeComponent(name, sanitize: true);
    final slash = source.lastIndexOf('/');
    final target = slash < 0
        ? normalized
        : '${source.substring(0, slash)}/$normalized';
    await migrator.relocate(source, target);
  });

  Future<void> move(String path, String directory) => access(() async {
    final source = await _exact(path);
    final parent = directory == rootPath ? '' : await _exact(directory);
    if (parent == source || parent.startsWith('$source/')) {
      throw const SubtitleStoragePathException('不能移动到自身子目录');
    }
    final oldParent = source.contains('/')
        ? source.substring(0, source.lastIndexOf('/'))
        : '';
    if (oldParent == parent) return;
    final target = await availableName(
      parent,
      source.split('/').last,
      identity: source,
    );
    await migrator.relocate(source, target);
  });
}

class SubtitleWriteCancelled implements Exception {
  const SubtitleWriteCancelled();
}

const Set<String> _subtitleTopLevelDirectoryNames = {
  SubtitleLibraryRules.parsedFolderName,
  SubtitleLibraryRules.savedFolderName,
  SubtitleLibraryRules.unknownFolderName,
  lazyDirectoryName,
};

final Set<String> _trashCleanupChecked = <String>{};
final Map<String, Future<void>> _trashCleanupQueues = <String, Future<void>>{};

void _scheduleTrashCleanupOnFirstAccess(String rootPath) {
  if (_trashCleanupChecked.add(rootPath)) {
    _enqueueTrashCleanup(rootPath);
  }
}

void _enqueueTrashCleanup(String rootPath) {
  final previous = _trashCleanupQueues[rootPath] ?? Future<void>.value();
  final next = previous.catchError((_) {}).then((_) async {
    try {
      await _cleanupTrashInBackground(rootPath);
    } catch (_) {
      // 后台清理失败不影响当前索引与界面，下次启动继续兜底。
    }
  });
  _trashCleanupQueues[rootPath] = next;
  unawaited(
    next.whenComplete(() {
      if (identical(_trashCleanupQueues[rootPath], next)) {
        _trashCleanupQueues.remove(rootPath);
      }
    }),
  );
}

Future<int> _cleanupTrashInBackground(String rootPath) =>
    Isolate.run(() => _cleanupTrashDirsSync(rootPath));

void _moveDirectoryToTrashSync(String rootPath, String relative) {
  final sourceParts = relative.split('/');
  final source = io.Directory(p.joinAll([rootPath, ...sourceParts]));
  if (io.FileSystemEntity.typeSync(source.path, followLinks: false) !=
      io.FileSystemEntityType.directory) {
    throw const SubtitleStoragePathException('目录不存在');
  }
  final stamp = DateTime.now().microsecondsSinceEpoch;
  var trashPath = p.join(rootPath, '.kikoflu-trash-$stamp');
  var suffix = 1;
  while (io.FileSystemEntity.typeSync(trashPath, followLinks: false) !=
      io.FileSystemEntityType.notFound) {
    trashPath = p.join(rootPath, '.kikoflu-trash-$stamp-${suffix++}');
  }
  // 在回收站内保留原相对路径，后台清理才能把非字幕文件放回原位置。
  final destination = p.joinAll([trashPath, ...sourceParts]);
  io.Directory(p.dirname(destination)).createSync(recursive: true);
  source.renameSync(destination);
}

bool _moveSubtitleDirectoriesToTrashSync(String rootPath) {
  final root = io.Directory(rootPath);
  if (!root.existsSync()) return false;
  io.Directory? trash;
  var moved = false;
  for (final name in _subtitleTopLevelDirectoryNames) {
    final sourcePath = p.join(rootPath, name);
    if (io.FileSystemEntity.typeSync(sourcePath, followLinks: false) !=
        io.FileSystemEntityType.directory) {
      continue;
    }
    try {
      trash ??= io.Directory(
        p.join(
          rootPath,
          '.kikoflu-trash-${DateTime.now().microsecondsSinceEpoch}',
        ),
      );
      if (!trash.existsSync()) trash.createSync(recursive: true);
      io.Directory(sourcePath).renameSync(p.join(trash.path, name));
      moved = true;
    } catch (_) {
      // 单个目录 rename 失败不阻塞索引清空，后续启动会再清理。
    }
  }
  return moved;
}

int _cleanupTrashDirsSync(String rootPath) {
  final root = io.Directory(rootPath);
  if (!root.existsSync()) return 0;
  List<io.FileSystemEntity> entries;
  try {
    entries = root.listSync(followLinks: false);
  } catch (_) {
    return 0;
  }
  var deleted = 0;
  for (final entity in entries) {
    if (entity is! io.Directory) continue;
    if (!p.basename(entity.path).startsWith('.kikoflu-trash-')) continue;
    if (io.FileSystemEntity.typeSync(entity.path, followLinks: false) !=
        io.FileSystemEntityType.directory) {
      continue;
    }
    deleted += _cleanupTrashDirectorySync(entity, rootPath);
  }
  return deleted;
}

int _cleanupTrashDirectorySync(io.Directory trash, String rootPath) {
  var deleted = 0;
  final directories = <io.Directory>[];
  void visit(io.Directory directory, String prefix) {
    List<io.FileSystemEntity> entries;
    try {
      entries = directory.listSync(followLinks: false);
    } catch (_) {
      return;
    }
    for (final entity in entries) {
      final name = p.basename(entity.path);
      final relative = prefix.isEmpty ? name : '$prefix/$name';
      if (entity is io.Link) {
        _restoreTrashFileSync(entity.path, p.join(rootPath, relative));
      } else if (entity is io.Directory) {
        directories.add(entity);
        visit(entity, relative);
      } else if (entity is io.File) {
        final inLazy =
            relative == lazyDirectoryName ||
            relative.startsWith('$lazyDirectoryName/');
        if (inLazy ||
            SubtitleLibraryRules.extensions.contains(
              p.extension(name).toLowerCase(),
            )) {
          try {
            entity.deleteSync();
            deleted++;
          } catch (_) {
            // 清理失败保留到下次兜底。
          }
        } else {
          _restoreTrashFileSync(entity.path, p.join(rootPath, relative));
        }
      }
    }
  }

  visit(trash, '');
  directories.sort((a, b) => b.path.length.compareTo(a.path.length));
  for (final directory in directories) {
    try {
      if (directory.existsSync() &&
          directory.listSync(followLinks: false).isEmpty) {
        directory.deleteSync();
      }
    } catch (_) {
      // 非空或正在使用则保留。
    }
  }
  try {
    if (trash.existsSync() && trash.listSync(followLinks: false).isEmpty) {
      trash.deleteSync();
    }
  } catch (_) {}
  return deleted;
}

void _restoreTrashFileSync(String sourcePath, String destinationPath) {
  try {
    var target = destinationPath;
    if (io.FileSystemEntity.typeSync(target, followLinks: false) !=
        io.FileSystemEntityType.notFound) {
      final dir = p.dirname(destinationPath);
      final base = p.basenameWithoutExtension(destinationPath);
      final ext = p.extension(destinationPath);
      var index = 1;
      while (io.FileSystemEntity.typeSync(target, followLinks: false) !=
          io.FileSystemEntityType.notFound) {
        target = p.join(dir, '${base}_$index$ext');
        index++;
      }
    }
    io.File(target).parent.createSync(recursive: true);
    io.File(sourcePath).renameSync(target);
  } catch (_) {
    // 恢复非字幕文件失败时暂留回收站，不删除用户数据。
  }
}
