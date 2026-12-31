import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'subtitle_library_rules.dart';
import 'subtitle_storage_path_policy.dart';

class SubtitleFileRecord {
  const SubtitleFileRecord({
    this.id,
    required this.fileName,
    required this.relativePath,
    required this.category,
    this.workId,
    this.fileSize = 0,
    this.modifiedAt,
    this.normalizedName,
    this.updateExisting = false,
    this.content,
    this.archiveKey,
    this.archiveEntry,
    this.archiveEntryIndex,
    this.archiveOffset,
    this.archiveCompressedSize,
    this.archiveUncompressedSize,
    this.archiveCrc32,
    this.archiveMethod,
    this.hasLazy = false,
  });
  final int? id;
  final String fileName;
  final String relativePath;
  final String category;
  final int? workId;
  final int fileSize;
  final String? modifiedAt;
  final String? normalizedName;

  /// 导入覆盖同名旧文件时，保留旧行的 id、显示名、匹配名和创建时间，
  /// 只更新内容来源与大小/时间。
  final bool updateExisting;
  final Uint8List? content;
  final String? archiveKey;
  final String? archiveEntry;
  final int? archiveEntryIndex;
  final int? archiveOffset;
  final int? archiveCompressedSize;
  final int? archiveUncompressedSize;
  final int? archiveCrc32;
  final int? archiveMethod;
  final bool hasLazy;

  Map<String, Object?> toMap() => {
    'file_name': fileName,
    'relative_path': relativePath,
    'category': category,
    'work_id': workId,
    'file_size': fileSize,
    'modified_at': modifiedAt,
    'normalized_name': normalizedName,
    'content': content,
    'archive_key': archiveKey,
    'archive_entry': archiveEntry,
    'archive_entry_index': archiveEntryIndex,
    'archive_offset': archiveOffset,
    'archive_compressed_size': archiveCompressedSize,
    'archive_uncompressed_size': archiveUncompressedSize,
    'archive_crc32': archiveCrc32,
    'archive_method': archiveMethod,
  };

  factory SubtitleFileRecord.fromMap(Map<String, Object?> map) =>
      SubtitleFileRecord(
        id: map['id'] as int?,
        fileName: map['file_name'] as String,
        relativePath: map['relative_path'] as String,
        category: map['category'] as String,
        workId: map['work_id'] as int?,
        fileSize: (map['file_size'] as int?) ?? 0,
        modifiedAt: map['modified_at'] as String?,
        normalizedName: map['normalized_name'] as String?,
        hasLazy:
            map['has_lazy'] == 1 ||
            map['content'] != null ||
            map['archive_key'] != null,
      );
}

/// 字幕内容来源；读取时才加载 BLOB 或按 ZIP 条目解压。
class SubtitleLazySource {
  const SubtitleLazySource({
    required this.content,
    required this.archiveKey,
    required this.archiveEntry,
    required this.archiveEntryIndex,
    required this.archiveOffset,
    required this.archiveCompressedSize,
    required this.archiveUncompressedSize,
    required this.archiveCrc32,
    required this.archiveMethod,
  });
  final Uint8List? content;
  final String? archiveKey;
  final String? archiveEntry;
  final int? archiveEntryIndex;
  final int? archiveOffset;
  final int? archiveCompressedSize;
  final int? archiveUncompressedSize;
  final int? archiveCrc32;
  final int? archiveMethod;
  bool get hasContent => content != null;
  bool get hasArchive {
    final key = archiveKey;
    if (key == null) return false;
    if (key.startsWith('saf:')) {
      return archiveEntry != null && archiveEntry!.isNotEmpty;
    }
    return archiveOffset != null &&
        archiveCompressedSize != null &&
        archiveUncompressedSize != null &&
        archiveCrc32 != null &&
        archiveMethod != null;
  }
}

class SubtitleDatabase {
  SubtitleDatabase._() : policy = SubtitleStoragePathPolicy.currentPlatform();
  SubtitleDatabase.fromDatabase(Database db, {required this.policy})
    : _database = db;
  static final instance = SubtitleDatabase._();
  static const schemaVersion = 3;
  final SubtitleStoragePathPolicy policy;
  // Retry ambiguous names on explicit refresh or the next launch.
  String? deferredRepairRoot;
  Database? _database;
  Future<Database>? _opening;

  Future<Database> get database async {
    if (_database != null) return _database!;
    try {
      return _database = await (_opening ??= _open());
    } catch (_) {
      _opening = null;
      rethrow;
    }
  }

  @visibleForTesting
  Future<void> resetForTesting() async {
    final db = _database;
    if (db != null) {
      await db.close();
    }
    _database = null;
    _opening = null;
  }

  Future<Database> _open() async {
    final String directory;
    if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
      directory = p.join(
        (await getApplicationDocumentsDirectory()).path,
        'KikoFlu',
      );
      await Directory(directory).create(recursive: true);
    } else {
      directory = await getDatabasesPath();
    }
    return openDatabase(
      p.join(directory, 'subtitle_library.db'),
      version: schemaVersion,
      onCreate: createSchema,
      onUpgrade: upgradeSchema,
    );
  }

  static Future<void> createSchema(Database db, int version) async {
    await db.execute('''
      CREATE TABLE subtitle_files (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        file_name TEXT NOT NULL,
        relative_path TEXT NOT NULL UNIQUE,
        category TEXT NOT NULL,
        work_id INTEGER,
        file_size INTEGER DEFAULT 0,
        modified_at TEXT,
        normalized_name TEXT,
        created_at TEXT DEFAULT (datetime('now')),
        content BLOB,
        archive_key TEXT,
        archive_entry TEXT,
        archive_entry_index INTEGER,
        archive_offset INTEGER,
        archive_compressed_size INTEGER,
        archive_uncompressed_size INTEGER,
        archive_crc32 INTEGER,
        archive_method INTEGER
      )
    ''');

    await db.execute(
      'CREATE INDEX idx_files_work_id ON subtitle_files(work_id)',
    );
    await db.execute(
      'CREATE INDEX idx_files_category ON subtitle_files(category)',
    );

    await db.execute('''
      CREATE TABLE library_meta (
        key TEXT PRIMARY KEY,
        value TEXT
      )
    ''');
  }

  static Future<void> upgradeSchema(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    if (oldVersion < 2) {
      // v2: 移除 file_path 列，改用 relative_path 作为唯一键
      // SQLite 不支持直接 DROP COLUMN，需要重建表
      // v1 用绝对路径做唯一键。如果不同旧行共用相对路径，不能用
      // REPLACE 丢掉其中一行。让升级事务回滚，保留原库供排查。
      await db.execute(
        'ALTER TABLE subtitle_files RENAME TO subtitle_files_old',
      );
      await db.execute('''
        CREATE TABLE subtitle_files (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          file_name TEXT NOT NULL,
          relative_path TEXT NOT NULL UNIQUE,
          category TEXT NOT NULL,
          work_id INTEGER,
          file_size INTEGER DEFAULT 0,
          modified_at TEXT,
          normalized_name TEXT,
          created_at TEXT DEFAULT (datetime('now'))
        )
      ''');
      await db.execute('''
        INSERT INTO subtitle_files
          (id, file_name, relative_path, category, work_id, file_size,
           modified_at, normalized_name, created_at)
        SELECT id, file_name, relative_path, category, work_id, file_size,
               modified_at, normalized_name, created_at
        FROM subtitle_files_old
      ''');
      await db.execute('DROP TABLE subtitle_files_old');
      await db.execute(
        'CREATE INDEX idx_files_work_id ON subtitle_files(work_id)',
      );
      await db.execute(
        'CREATE INDEX idx_files_category ON subtitle_files(category)',
      );
    }
    if (oldVersion < 3) {
      // v3: 惰性字幕来源（SQLite BLOB 或应用内 ZIP + 条目偏移），
      // 不迁移旧物理字幕；旧行保持 content/archive 全空并继续走物理文件通道。
      await db.execute('ALTER TABLE subtitle_files ADD COLUMN content BLOB');
      await db.execute(
        'ALTER TABLE subtitle_files ADD COLUMN archive_key TEXT',
      );
      await db.execute(
        'ALTER TABLE subtitle_files ADD COLUMN archive_entry TEXT',
      );
      await db.execute(
        'ALTER TABLE subtitle_files ADD COLUMN archive_entry_index INTEGER',
      );
      await db.execute(
        'ALTER TABLE subtitle_files ADD COLUMN archive_offset INTEGER',
      );
      await db.execute(
        'ALTER TABLE subtitle_files ADD COLUMN archive_compressed_size INTEGER',
      );
      await db.execute(
        'ALTER TABLE subtitle_files ADD COLUMN archive_uncompressed_size INTEGER',
      );
      await db.execute(
        'ALTER TABLE subtitle_files ADD COLUMN archive_crc32 INTEGER',
      );
      await db.execute(
        'ALTER TABLE subtitle_files ADD COLUMN archive_method INTEGER',
      );
    }
  }

  // A scan may discover a file already indexed by an older version. Preserve
  // the existing row verbatim, including its id, display name and timestamps.
  Future<void> insertFile(SubtitleFileRecord record) async {
    final db = await database;
    await db.insert(
      'subtitle_files',
      record.toMap(),
      conflictAlgorithm: ConflictAlgorithm.ignore,
    );
  }

  // 列顺序与 [SubtitleFileRecord.toMap] 保持一致，供批量 rawInsert 复用。
  static const _insertColumns = [
    'file_name',
    'relative_path',
    'category',
    'work_id',
    'file_size',
    'modified_at',
    'normalized_name',
    'content',
    'archive_key',
    'archive_entry',
    'archive_entry_index',
    'archive_offset',
    'archive_compressed_size',
    'archive_uncompressed_size',
    'archive_crc32',
    'archive_method',
  ];

  static final String _insertPlaceholders = List<String>.filled(
    _insertColumns.length,
    '?',
  ).join(', ');

  static final String _insertIgnoreSql =
      'INSERT OR IGNORE INTO subtitle_files '
      '(${_insertColumns.join(', ')}) VALUES ($_insertPlaceholders)';

  // 同名覆盖只更新导入内容相关列；id、显示名、分类、匹配名和创建时间保留。
  static final String _upsertSql =
      '''
    INSERT INTO subtitle_files (${_insertColumns.join(', ')})
    VALUES ($_insertPlaceholders)
    ON CONFLICT(relative_path) DO UPDATE SET
      file_size = excluded.file_size,
      modified_at = excluded.modified_at,
      content = excluded.content,
      archive_key = excluded.archive_key,
      archive_entry = excluded.archive_entry,
      archive_entry_index = excluded.archive_entry_index,
      archive_offset = excluded.archive_offset,
      archive_compressed_size = excluded.archive_compressed_size,
      archive_uncompressed_size = excluded.archive_uncompressed_size,
      archive_crc32 = excluded.archive_crc32,
      archive_method = excluded.archive_method
  ''';

  /// 批量写入字幕索引：整批一次事务提交。覆盖导入用单条 UPSERT，
  /// 避免旧行每条先 UPDATE 再 INSERT IGNORE 的额外语句绑定。
  Future<void> insertFiles(List<SubtitleFileRecord> records) async {
    if (records.isEmpty) return;
    final db = await database;
    final batch = db.batch();
    for (final record in records) {
      batch.rawInsert(
        record.updateExisting ? _upsertSql : _insertIgnoreSql,
        record.toMap().values.toList(growable: false),
      );
    }
    await batch.commit(noResult: true);
  }

  Future<Set<String>> getAllRelativePaths() async {
    final db = await database;
    final rows = await db.query('subtitle_files', columns: ['relative_path']);
    return rows.map((row) => row['relative_path'] as String).toSet();
  }

  // The BINARY range covers precisely "directory/" and its descendants.
  // '/' is immediately followed by '0' in UTF-8. LIKE would interpret % and _.
  static const descendants = 'relative_path >= ? AND relative_path < ?';
  static List<String> bounds(String path) => ['$path/', '${path}0'];

  Future<bool> containsPath(String path, {bool directory = false}) async {
    final db = await database;
    final rows = await db.query(
      'subtitle_files',
      columns: ['id'],
      where: directory
          ? 'relative_path = ? OR ($descendants)'
          : 'relative_path = ?',
      whereArgs: [path, if (directory) ...bounds(path)],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<int> deleteByRelativePath(String relative) async {
    final db = await database;
    return db.delete(
      'subtitle_files',
      where: 'relative_path = ?',
      whereArgs: [relative],
    );
  }

  Future<int> deleteAllFiles() async {
    final db = await database;
    return db.delete('subtitle_files');
  }

  Future<int> deleteByRelativePathPrefix(String relative) async {
    final db = await database;
    return db.transaction(
      (txn) => txn.delete(
        'subtitle_files',
        where: 'relative_path = ? OR ($descendants)',
        whereArgs: [relative, ...bounds(relative)],
      ),
    );
  }

  /// Only a deliberate user move/rename changes classification or titles.
  static Future<void> moveReferences(
    Transaction txn,
    String source,
    String target, {
    required bool directory,
    required bool repair,
  }) async {
    if (repair) {
      if (directory) {
        await txn.rawUpdate(
          'UPDATE subtitle_files SET relative_path = ? || substr(relative_path, length(?) + 1) '
          'WHERE $descendants',
          [target, source, ...bounds(source)],
        );
      } else {
        await txn.update(
          'subtitle_files',
          {'relative_path': target},
          where: 'relative_path = ?',
          whereArgs: [source],
        );
      }
      return;
    }
    var after = 0;
    while (true) {
      final rows = await txn.query(
        'subtitle_files',
        columns: ['id', 'relative_path'],
        where: directory
            ? 'id > ? AND $descendants'
            : 'id > ? AND relative_path = ?',
        whereArgs: [after, if (directory) ...bounds(source) else source],
        limit: 128,
        orderBy: 'id',
      );
      if (rows.isEmpty) return;
      for (final row in rows) {
        final old = row['relative_path'] as String;
        final path = target + old.substring(source.length);
        final parts = path.split('/');
        await txn.update(
          'subtitle_files',
          {
            'relative_path': path,
            if (!directory && parts.last != old.split('/').last)
              'file_name': parts.last,
            'category': parts.length > 1 ? parts.first : '',
            'work_id': workId(path),
          },
          where: 'id = ? AND relative_path = ?',
          whereArgs: [row['id'], old],
        );
      }
      after = rows.last['id'] as int;
    }
  }

  // 作品号正则复用静态实例，避免每条导入记录重复编译 RegExp。
  static final RegExp _workIdPattern = RegExp(r'[RrBbVv][Jj]0*(\d+)');

  static int? workId(String relative) {
    final parts = relative.split('/');
    if (parts.length < 2) return null;
    final legacy = SubtitleLibraryRules.legacyWorkId(parts.first);
    if (legacy != null) return legacy;
    final match = _workIdPattern.firstMatch(parts[1]);
    return match == null ? null : int.tryParse(match.group(1)!);
  }

  // ==================== 查询 ====================

  static const _metadataColumns =
      'id, file_name, relative_path, category, work_id, file_size, '
      'modified_at, normalized_name, created_at, archive_key, archive_entry, '
      'archive_entry_index, archive_offset, archive_compressed_size, '
      'archive_uncompressed_size, archive_crc32, archive_method, '
      'CASE WHEN content IS NOT NULL OR archive_key IS NOT NULL '
      'THEN 1 ELSE 0 END AS has_lazy, '
      'CASE WHEN content IS NOT NULL THEN 1 ELSE 0 END AS has_content';

  /// 分页读取某个目录的直接子项（文件夹/文件）。
  ///
  /// 目录前缀命中 relative_path 的 UNIQUE 索引；SQL 内只做当前层级的
  /// 名称聚合，不读取 content BLOB，也不把整个字幕库载入内存。
  Future<SubtitleLibraryDirectoryQueryResult> getDirectoryChildren({
    required String relativeDir,
    int limit = 100,
    int offset = 0,
  }) async {
    final db = await database;
    final dir = relativeDir.replaceAll('\\', '/').trim();
    final prefix = dir.isEmpty ? '' : '$dir/';
    final lowerBound = prefix;
    final upperBound = dir.isEmpty ? null : '${dir}0';
    final suffixLengthExpr = dir.isEmpty
        ? 'relative_path'
        : 'substr(relative_path, length(?) + 2)';

    final rows = await db.rawQuery(
      '''
      WITH matched AS (
        SELECT *,
          $suffixLengthExpr AS suffix
        FROM subtitle_files
        WHERE (? = '' OR relative_path >= ?)
          AND (? = '' OR relative_path < ?)
      ),
      grouped AS (
        SELECT
          CASE
            WHEN instr(suffix, '/') > 0
              THEN substr(suffix, 1, instr(suffix, '/') - 1)
            ELSE suffix
          END AS child_name,
          CASE WHEN instr(suffix, '/') > 0 THEN 1 ELSE 0 END AS is_folder,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN id END) AS id,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN file_name END) AS file_name,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN relative_path END)
              AS relative_path,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN category END) AS category,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN work_id END) AS work_id,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN file_size END) AS file_size,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN modified_at END)
              AS modified_at,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN normalized_name END)
              AS normalized_name,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN created_at END)
              AS created_at,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN archive_key END)
              AS archive_key,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN archive_entry END)
              AS archive_entry,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN archive_entry_index END)
              AS archive_entry_index,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN archive_offset END)
              AS archive_offset,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN archive_compressed_size END)
              AS archive_compressed_size,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN archive_uncompressed_size END)
              AS archive_uncompressed_size,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN archive_crc32 END)
              AS archive_crc32,
          MAX(CASE WHEN instr(suffix, '/') = 0 THEN archive_method END)
              AS archive_method,
          MAX(
            CASE WHEN instr(suffix, '/') = 0 AND
              (content IS NOT NULL OR archive_key IS NOT NULL)
              THEN 1 ELSE 0 END
          ) AS has_lazy,
          MAX(
            CASE WHEN instr(suffix, '/') = 0 AND content IS NOT NULL
              THEN 1 ELSE 0 END
          ) AS has_content
        FROM matched
        WHERE suffix <> ''
        GROUP BY child_name
      )
      SELECT *
      FROM grouped
      ORDER BY is_folder DESC, child_name ASC
      LIMIT ? OFFSET ?
      ''',
      [
        // 注意：SQL 文本中 length(?) 位于 WHERE 占位符之前，参数顺序必须一致。
        if (dir.isNotEmpty) dir,
        dir,
        lowerBound,
        dir,
        upperBound,
        limit,
        offset,
      ],
    );
    return SubtitleLibraryDirectoryQueryResult(rows: rows);
  }

  /// 搜索分页：只查询匹配文件名/相对路径的当前页，不先加载全量元数据。
  Future<List<Map<String, dynamic>>> searchFilesPage({
    required String query,
    int limit = 100,
    int offset = 0,
  }) async {
    final db = await database;
    final escaped = query
        .replaceAll('\\', '\\\\')
        .replaceAll('%', '\\%')
        .replaceAll('_', '\\_');
    final like = '%$escaped%';
    return db.rawQuery(
      '''
      SELECT $_metadataColumns
      FROM subtitle_files
      WHERE file_name LIKE ? ESCAPE '\\'
         OR relative_path LIKE ? ESCAPE '\\'
      ORDER BY relative_path
      LIMIT ? OFFSET ?
      ''',
      [like, like, limit, offset],
    );
  }

  /// 获取所有文件记录（不加载 BLOB 内容，列表/树/导出只读元数据）。
  Future<List<Map<String, dynamic>>> getAllFiles() async {
    final db = await database;
    return await db.rawQuery(
      'SELECT $_metadataColumns FROM subtitle_files ORDER BY relative_path',
    );
  }

  /// 按 workId 查询
  Future<List<SubtitleFileRecord>> getFilesByWorkId(int workId) async {
    final db = await database;
    final results = await db.rawQuery(
      'SELECT $_metadataColumns FROM subtitle_files '
      'WHERE work_id = ? ORDER BY id DESC',
      [workId],
    );
    return results.map((m) => SubtitleFileRecord.fromMap(m)).toList();
  }

  /// 按分类查询
  Future<List<SubtitleFileRecord>> getFilesByCategory(String category) async {
    final db = await database;
    final results = await db.rawQuery(
      'SELECT $_metadataColumns FROM subtitle_files '
      'WHERE category = ? ORDER BY id DESC',
      [category],
    );
    return results.map((m) => SubtitleFileRecord.fromMap(m)).toList();
  }

  /// 获取所有不重复的 workId
  Future<Set<int>> getDistinctWorkIds() async {
    final db = await database;
    final results = await db.rawQuery(
      'SELECT DISTINCT work_id FROM subtitle_files WHERE work_id IS NOT NULL',
    );
    return results.map((r) => r['work_id'] as int).toSet();
  }

  /// 获取已解析目录下的文件夹名列表
  Future<List<String>> getParsedFolderNames(String parsedCategory) async {
    final db = await database;
    final results = await db.rawQuery(
      '''
      SELECT DISTINCT
        CASE
          WHEN INSTR(SUBSTR(relative_path, LENGTH(?) + 2), '/') > 0
          THEN SUBSTR(SUBSTR(relative_path, LENGTH(?) + 2), 1,
               INSTR(SUBSTR(relative_path, LENGTH(?) + 2), '/') - 1)
          ELSE SUBSTR(relative_path, LENGTH(?) + 2)
        END as folder_name
      FROM subtitle_files
      WHERE category = ?
    ''',
      [
        parsedCategory,
        parsedCategory,
        parsedCategory,
        parsedCategory,
        parsedCategory,
      ],
    );
    return results
        .map((r) => r['folder_name'] as String)
        .where((name) => name.isNotEmpty && name.contains('.') == false)
        .toList();
  }

  /// 获取文件记录数量
  Future<int> getFileCount() async {
    final db = await database;
    return Sqflite.firstIntValue(
          await db.rawQuery('SELECT COUNT(*) FROM subtitle_files'),
        ) ??
        0;
  }


  Future<SubtitleLibraryStatistics> getLibraryStatistics() async {
    final db = await database;
    final rows = await db.rawQuery(
      r'''
      WITH normalized_files AS (
        SELECT *, REPLACE(relative_path, CHAR(92), CHAR(47)) AS normalized_path
        FROM subtitle_files
      ), work_keys AS (
        SELECT *,
          CASE
            WHEN work_id IS NOT NULL THEN CAST(work_id AS TEXT)
            WHEN instr(normalized_path, CHAR(47)) = 0 THEN normalized_path
            WHEN instr(
              substr(
                normalized_path,
                instr(normalized_path, CHAR(47)) + 1
              ),
              CHAR(47)
            ) = 0 THEN normalized_path
            ELSE substr(
              normalized_path,
              1,
              instr(normalized_path, CHAR(47)) +
                instr(
                  substr(
                    normalized_path,
                    instr(normalized_path, CHAR(47)) + 1
                  ),
                  CHAR(47)
                ) - 1
            )
          END AS work_key
        FROM normalized_files
      )
      SELECT COUNT(*) AS total_files,
      COALESCE(SUM(CASE
        WHEN file_size > 0 THEN file_size
        WHEN content IS NOT NULL THEN LENGTH(content)
        WHEN archive_uncompressed_size IS NOT NULL
        THEN archive_uncompressed_size
        ELSE 0 END), 0) AS total_size,
      COUNT(DISTINCT work_key) AS total_works
      FROM work_keys
      ''',
    );
    final row = rows.isNotEmpty ? rows.first : <String, Object?>{};
    return SubtitleLibraryStatistics(
      totalFiles: (row['total_files'] as int?) ?? 0,
      totalSize: (row['total_size'] as int?) ?? 0,
      totalWorks: (row['total_works'] as int?) ?? 0,
    );
  }

  Future<File?> get databaseFile async {
    try {
      final db = await database;
      final file = File(db.path);
      return await file.exists() ? file : null;
    } catch (_) {
      return null;
    }
  }

  Future<SubtitleLazySource?> getLazySource(String relative) async {
    final db = await database;
    final rows = await db.query(
      'subtitle_files',
      columns: [
        'content',
        'archive_key',
        'archive_entry',
        'archive_entry_index',
        'archive_offset',
        'archive_compressed_size',
        'archive_uncompressed_size',
        'archive_crc32',
        'archive_method',
      ],
      where: 'relative_path = ?',
      whereArgs: [relative],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final rawContent = row['content'];
    Uint8List? content;
    if (rawContent is Uint8List) {
      content = rawContent;
    } else if (rawContent is List<int>) {
      content = Uint8List.fromList(rawContent);
    }
    return SubtitleLazySource(
      content: content,
      archiveKey: row['archive_key'] as String?,
      archiveEntry: row['archive_entry'] as String?,
      archiveEntryIndex: row['archive_entry_index'] as int?,
      archiveOffset: row['archive_offset'] as int?,
      archiveCompressedSize: row['archive_compressed_size'] as int?,
      archiveUncompressedSize: row['archive_uncompressed_size'] as int?,
      archiveCrc32: row['archive_crc32'] as int?,
      archiveMethod: row['archive_method'] as int?,
    );
  }

  Future<bool> hasLazySource(String relative) async {
    final db = await database;
    final rows = await db.query(
      'subtitle_files',
      columns: ['id'],
      where:
          'relative_path = ? AND (content IS NOT NULL OR archive_key IS NOT NULL)',
      whereArgs: [relative],
      limit: 1,
    );
    return rows.isNotEmpty;
  }

  Future<Set<String>> getReferencedArchiveKeys() async {
    final db = await database;
    final rows = await db.rawQuery(
      'SELECT DISTINCT archive_key FROM subtitle_files '
      'WHERE archive_key IS NOT NULL',
    );
    return rows.map((row) => row['archive_key'] as String).toSet();
  }

  // ==================== 元数据 ====================

  Future<String?> getMeta(String key) async {
    final db = await database;
    final results = await db.query(
      'library_meta',
      where: 'key = ?',
      whereArgs: [key],
      limit: 1,
    );
    if (results.isEmpty) return null;
    return results.first['value'] as String?;
  }

  Future<void> setMeta(String key, String value) async {
    final db = await database;
    await db.insert('library_meta', {
      'key': key,
      'value': value,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }
}


/// 字幕库首页统计的 SQL 聚合结果。文件夹数不做全量递归，旧树统计仍保留
/// 给既有测试和小样本一致性校验。
class SubtitleLibraryStatistics {
  const SubtitleLibraryStatistics({
    required this.totalFiles,
    required this.totalWorks,
    required this.totalSize,
  });

  final int totalFiles;
  final int totalWorks;
  final int totalSize;
}


/// SQL 直接子项查询的原始结果；转换为 UI 节点由服务层完成。
class SubtitleLibraryDirectoryQueryResult {
  const SubtitleLibraryDirectoryQueryResult({required this.rows});

  final List<Map<String, dynamic>> rows;
}
