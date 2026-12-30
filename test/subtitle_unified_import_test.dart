import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:archive/archive_io.dart';
import 'package:file/memory.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gbk_codec/gbk_codec.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:kikoeru_flutter/src/services/subtitle_database.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_import.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_storage.dart';
import 'package:kikoeru_flutter/src/services/subtitle_storage_path_policy.dart';
import 'package:kikoeru_flutter/src/services/subtitle_zip_names.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  late MemoryFileSystem fs;
  late Database db;
  late io.Directory databaseDir;
  late SubtitleDatabase library;
  late SubtitleStoragePathPolicy policy;
  late SubtitleLibraryStorage storage;
  const root = '/library';

  setUp(() async {
    fs = MemoryFileSystem.test();
    policy = SubtitleStoragePathPolicy.forPlatform('android');
    databaseDir = await io.Directory.systemTemp.createTemp(
      'subtitle-unified-import-test-',
    );
    db = await databaseFactoryFfi.openDatabase(
      '${databaseDir.path}/index.db',
      options: OpenDatabaseOptions(
        version: SubtitleDatabase.schemaVersion,
        onCreate: SubtitleDatabase.createSchema,
        onUpgrade: SubtitleDatabase.upgradeSchema,
      ),
    );
    library = SubtitleDatabase.fromDatabase(db, policy: policy);
    storage = SubtitleLibraryStorage(
      rootPath: root,
      database: library,
      fileSystem: fs,
    );
  });

  tearDown(() async {
    await db.close();
    await databaseDir.delete(recursive: true);
  });

  List<int> zipBytes(Map<String, List<int>> files) {
    final archive = Archive();
    for (final entry in files.entries) {
      archive.addFile(ArchiveFile(entry.key, entry.value.length, entry.value));
    }
    return ZipEncoder().encode(archive)!;
  }

  Future<void> writeSource(String path, List<int> bytes) async {
    final file = fs.file(path);
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
  }

  test(
    'unified folder recursively imports loose files, folders, ZIP and nested ZIP',
    () async {
      final source = fs.directory('/external/Collection');
      final innerZip = zipBytes({'inner.lrc': utf8.encode('[00:01]inner')});
      final outerZip = zipBytes({
        'root.srt': utf8.encode('root subtitles'),
        'nested/inner.zip': innerZip,
      });
      await writeSource('${source.path}/note.srt', utf8.encode('loose'));
      await writeSource('${source.path}/RJ123456/a.lrc', utf8.encode('work-a'));
      await writeSource(
        '${source.path}/RJ123457/Sub/b.lrc',
        utf8.encode('work-b'),
      );
      await writeSource('${source.path}/RJ123458/pack.zip', outerZip);
      await writeSource(
        '${source.path}/pack2.zip',
        zipBytes({'RJ123459/c.lrc': utf8.encode('work-c')}),
      );
      // Unsupported files stay out of the library.
      await writeSource('${source.path}/cover.jpg', [1, 2, 3]);

      final progress = <int>[];
      final importer = SubtitleLibraryImport(storage, onProgress: progress.add);
      await storage.access(() => importer.folder(source));

      expect(importer.errors, 0);
      expect(importer.imported, 6);
      expect(importer.importedWorks, 5);
      expect(progress.last, 5);
      expect(await library.getMeta('path_dirty'), '0');
      final rows = await library.getAllFiles();
      final paths = rows.map((r) => r['relative_path'] as String).toSet();
      expect(paths, {
        '未知作品/Collection/note.srt',
        '已解析/RJ123456/a.lrc',
        '已解析/RJ123457/Sub/b.lrc',
        '已解析/RJ123458/pack/root.srt',
        '已解析/RJ123458/nested/inner/inner.lrc',
        '已解析/RJ123459/c.lrc',
      });
      expect(
        utf8.decode(
          await storage.readBytes('$root/已解析/RJ123458/nested/inner/inner.lrc'),
        ),
        '[00:01]inner',
      );
      expect(
        utf8.decode(await storage.readBytes('$root/未知作品/Collection/note.srt')),
        'loose',
      );
      expect(await fs.file('$root/已解析/RJ123456/a.lrc').exists(), isFalse);
      expect(rows.every((r) => r['has_lazy'] == 1), isTrue);
      expect(
        rows.any((r) => (r['relative_path'] as String).endsWith('.zip')),
        isFalse,
      );
      final leftovers = await fs
          .directory(root)
          .list(followLinks: false)
          .where((e) => fs.path.basename(e.path).startsWith('.kikoflu-write-'))
          .toList();
      expect(leftovers, isEmpty);
    },
  );

  test(
    'standalone picked ZIP indexes entries with archive-derived work folder',
    () async {
      const sourcePath = '/external/RJ123460-pack.zip';
      await writeSource(
        sourcePath,
        zipBytes({'a.lrc': utf8.encode('[00:01]standalone zip')}),
      );

      final progress = <int>[];
      final importer = SubtitleLibraryImport(storage, onProgress: progress.add);
      await storage.access(() => importer.zipFile(sourcePath, 'RJ123460'));

      expect(importer.errors, 0);
      expect(importer.imported, 1);
      expect(importer.importedWorks, 1);
      expect(progress.last, 1);
      final rows = await library.getAllFiles();
      expect(rows.single['relative_path'], '已解析/RJ123460/a.lrc');
      expect(rows.single['has_lazy'], 1);
      expect(
        utf8.decode(await storage.readBytes('$root/已解析/RJ123460/a.lrc')),
        '[00:01]standalone zip',
      );
      expect(await fs.file(sourcePath).exists(), isTrue);
      expect(await fs.file('$root/已解析/RJ123460/a.lrc').exists(), isFalse);
    },
  );

  test(
    'cancelled import stops before reading entries and keeps prior batch state',
    () async {
      final source = fs.directory('/external/RJ123461');
      await writeSource('${source.path}/a.lrc', utf8.encode('cancelled'));
      final token = SubtitleImportCancellationToken()..cancel();
      final importer = SubtitleLibraryImport(storage, cancellationToken: token);

      await expectLater(
        storage.access(() => importer.folder(source)),
        throwsA(isA<SubtitleImportCancelledException>()),
      );
      expect(importer.imported, 0);
      expect(await library.getAllFiles(), isEmpty);
    },
  );

  test('import reports flushed file count before final batch finish', () async {
    final source = fs.directory('/external/RJ123462');
    await writeSource('${source.path}/a.lrc', utf8.encode('persisted'));
    final details = <SubtitleImportProgress>[];
    final importer = SubtitleLibraryImport(
      storage,
      onProgressDetails: details.add,
      flushInterval: Duration.zero,
    );

    await storage.access(() => importer.folder(source));

    expect(details, isNotEmpty);
    expect(details.first.files, 1);
    expect(details.first.bytes, utf8.encode('persisted').length);
    expect(details.first.persistedFiles, 1);
    expect(details.first.persistedBytes, utf8.encode('persisted').length);
    expect(details.last.persistedFiles, 1);
  });

  test(
    'import overwrites same work/name file while preserving index and AI playback',
    () async {
      await writeSource(
        '$root/已解析/RJ123456/Disc/song.lrc',
        utf8.encode('old lyric'),
      );
      await db.insert('subtitle_files', {
        'id': 77,
        'file_name': '原始显示名',
        'relative_path': '已解析/RJ123456/Disc/song.lrc',
        'category': '已解析',
        'work_id': 123456,
        'file_size': 9,
        'created_at': '2020-01-01',
        'modified_at': '2020-01-02',
        'normalized_name': 'match-77',
      });
      await storage.initialize();

      final source = fs.directory('/external/RJ123456');
      await writeSource(
        '${source.path}/Disc/song.lrc',
        utf8.encode('incoming'),
      );
      await writeSource('${source.path}/Disc/extra.lrc', utf8.encode('extra'));
      final importer = SubtitleLibraryImport(storage);
      await storage.access(() => importer.folder(source));
      expect(importer.errors, 0);
      expect(importer.imported, 2);

      final oldRow = (await db.query(
        'subtitle_files',
        where: 'id = ?',
        whereArgs: [77],
      )).single;
      expect(oldRow['relative_path'], '已解析/RJ123456/Disc/song.lrc');
      expect(oldRow['file_name'], '原始显示名');
      expect(oldRow['normalized_name'], 'match-77');
      expect(oldRow['created_at'], '2020-01-01');
      expect(oldRow['file_size'], 8);
      expect(oldRow['modified_at'], isNot('2020-01-02'));
      expect(
        utf8.decode(
          await storage.readBytes('$root/已解析/RJ123456/Disc/song.lrc'),
        ),
        'incoming',
      );
      expect(
        await fs.file('$root/已解析/RJ123456/Disc/song.lrc').exists(),
        isFalse,
      );
      expect(oldRow['content'], isNotNull);
      expect(await library.getFilesByWorkId(123456), hasLength(2));

      // AI 生成字幕保存走原有单文件写入接口，仍能在已有库路径中找到并读取。
      final generated = await storage.access(
        () => storage.writeBytes(
          '已解析/RJ123456/Disc',
          'generated.lrc',
          utf8.encode('[00:02]AI 生成字幕'),
        ),
      );
      final generatedRelative = fs.path
          .relative(generated, from: root)
          .replaceAll(fs.path.separator, '/');
      final generatedRow = await db.query(
        'subtitle_files',
        where: 'relative_path = ?',
        whereArgs: [generatedRelative],
      );
      expect(generatedRow, hasLength(1));
      final generatedId = generatedRow.single['id'];
      final generatedByName = await db.query(
        'subtitle_files',
        where: 'file_name = ?',
        whereArgs: ['generated.lrc'],
      );
      expect(generatedByName, hasLength(1));
      expect(generatedByName.single['id'], generatedId);
      expect(await storage.existingFile(generatedRelative), generated);
      expect(await fs.file(generated).readAsString(), '[00:02]AI 生成字幕');

      // 同名导入覆盖 AI 生成字幕：ID / 匹配名保留，内容按后导入覆盖。
      await db.update(
        'subtitle_files',
        {'normalized_name': 'ai-match'},
        where: 'id = ?',
        whereArgs: [generatedId],
      );
      final overwriteSource = fs.directory('/external2/RJ123456');
      await writeSource(
        '${overwriteSource.path}/Disc/generated.lrc',
        utf8.encode('imported replaces AI lyric'),
      );
      final overwriteImporter = SubtitleLibraryImport(storage);
      await storage.access(() => overwriteImporter.folder(overwriteSource));
      expect(overwriteImporter.errors, 0);
      expect(overwriteImporter.imported, 1);
      final overwritten = (await db.query(
        'subtitle_files',
        where: 'id = ?',
        whereArgs: [generatedId],
      )).single;
      expect(overwritten['relative_path'], generatedRelative);
      expect(overwritten['normalized_name'], 'ai-match');
      expect(
        utf8.decode(await storage.readBytes(generated)),
        'imported replaces AI lyric',
      );
      expect(await fs.file(generated).exists(), isFalse);
      expect(
        (await db.query(
          'subtitle_files',
          where: 'id = ?',
          whereArgs: [generatedId],
        )).single['content'],
        isNotNull,
      );

      // AI 再次保存同名不会悄悄覆盖导入文件，而是沿用原安全后缀策略。
      final reSaved = await storage.access(
        () => storage.writeBytes(
          '已解析/RJ123456/Disc',
          'generated.lrc',
          utf8.encode('[00:03]AI saved again'),
        ),
      );
      expect(reSaved, isNot(generated));
      expect(
        utf8.decode(await storage.readBytes(generated)),
        'imported replaces AI lyric',
      );
      expect(await fs.file(generated).exists(), isFalse);
      expect(
        (await db.query(
          'subtitle_files',
          where: 'id = ?',
          whereArgs: [generatedId],
        )).single['content'],
        isNotNull,
      );
      expect(await library.getFilesByWorkId(123456), hasLength(4));
      expect(await library.getMeta('path_dirty'), '0');
    },
  );

  test('folder ZIP honours explicit legacy encoding choice', () async {
    final gbkName = gbk_bytes.encode('字幕');
    final placeholder = 'a' * gbkName.length;
    final raw = Uint8List.fromList(
      zipBytes({'RJ123456/$placeholder.lrc': utf8.encode('legacy')}),
    );
    final central = ZipDirectory.read(InputStream(raw)).centralDirectoryOffset;
    final view = ByteData.sublistView(raw);
    for (final start in [6, central + 8]) {
      view.setUint16(
        start,
        view.getUint16(start, Endian.little) & ~0x800,
        Endian.little,
      );
    }
    for (final start in [30, central + 46]) {
      final nameStart = start + 'RJ123456/'.length;
      raw.setRange(nameStart, nameStart + gbkName.length, gbkName);
    }
    await writeSource('/external/Pack/legacy.zip', raw);
    final importer = SubtitleLibraryImport(storage);
    await storage.access(
      () => importer.folder(
        fs.directory('/external/Pack'),
        legacy: SubtitleZipLegacyEncoding.gbk,
      ),
    );
    expect(importer.errors, 0);
    expect(importer.imported, 1);
    expect(
      (await library.getAllFiles()).single['relative_path'],
      '已解析/RJ123456/字幕.lrc',
    );
    expect(
      utf8.decode(await storage.readBytes('$root/已解析/RJ123456/字幕.lrc')),
      'legacy',
    );
  });
}
