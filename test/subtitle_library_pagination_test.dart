import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:kikoeru_flutter/src/services/subtitle_database.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_directory_page.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_error_logger.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_service.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_tree_builder.dart';

class _Documents extends PathProviderPlatform {
  _Documents(this.directory);
  final String directory;

  @override
  Future<String?> getApplicationDocumentsPath() async => directory;

  @override
  Future<String?> getTemporaryPath() async => directory;
}

class _FakeLibraryIndex implements SubtitleLibraryIndex {
  final List<String> calls = <String>[];
  int getAllFilesCalls = 0;

  static const Map<String, List<Map<String, dynamic>>> directories = {
    '': [
      {'child_name': 'f0.lrc', 'is_folder': 0, 'file_name': 'f0.lrc', 'relative_path': 'f0.lrc'},
      {'child_name': 'f1.lrc', 'is_folder': 0, 'file_name': 'f1.lrc', 'relative_path': 'f1.lrc'},
      {'child_name': 'f2.lrc', 'is_folder': 0, 'file_name': 'f2.lrc', 'relative_path': 'f2.lrc'},
      {'child_name': 'f3.lrc', 'is_folder': 0, 'file_name': 'f3.lrc', 'relative_path': 'f3.lrc'},
      {'child_name': 'f4.lrc', 'is_folder': 0, 'file_name': 'f4.lrc', 'relative_path': 'f4.lrc'},
    ],
    'a': [
      {'child_name': 'sub', 'is_folder': 1},
      {'child_name': 'a1.lrc', 'is_folder': 0, 'file_name': 'a1.lrc', 'relative_path': 'a/a1.lrc'},
    ],
  };

  @override
  Future<List<Map<String, dynamic>>> getAllFiles() async {
    getAllFilesCalls++;
    return const [];
  }

  @override
  Future<SubtitleLibraryDirectoryQueryResult> getDirectoryChildren({
    required String relativeDir,
    int limit = 100,
    int offset = 0,
  }) async {
    calls.add('dir:$relativeDir:$offset:$limit');
    final all = directories[relativeDir] ?? const [];
    final end = (offset + limit).clamp(0, all.length);
    return SubtitleLibraryDirectoryQueryResult(
      rows: all.sublist(offset, end),
    );
  }

  @override
  Future<List<Map<String, dynamic>>> searchFilesPage({
    required String query,
    int limit = 100,
    int offset = 0,
  }) async {
    calls.add('search:$query:$offset:$limit');
    return [
      {
        'file_name': '$query.lrc',
        'relative_path': 'a/$query.lrc',
        'has_lazy': 1,
      },
    ];
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group('大库分页服务', () {
    late Directory temp;
    late PathProviderPlatform originalPathProvider;
    late _FakeLibraryIndex index;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('subtitle-pagination-');
      originalPathProvider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Documents(temp.path);
      databaseFactory = databaseFactoryFfi;
      Hive.init(p.join(temp.path, 'hive'));
      final downloads = await Directory(p.join(temp.path, 'downloads')).create();
      SharedPreferences.setMockInitialValues({
        'custom_download_path': downloads.path,
      });
      await StorageService.init();
      index = _FakeLibraryIndex();
      SubtitleLibraryService.debugLibraryIndex = index;
    });

    tearDown(() async {
      SubtitleLibraryService.debugLibraryIndex = null;
      await Hive.close();
      PathProviderPlatform.instance = originalPathProvider;
      await temp.delete(recursive: true);
    });

    test('根目录分页、进入子目录、返回和搜索均不调用 getAllFiles', () async {
      final first = await SubtitleLibraryService.getDirectoryPage(
        relativeDir: '',
        limit: 2,
      );
      expect(first.items.map((item) => item['title']), ['f0.lrc', 'f1.lrc']);
      expect(first.hasMore, isTrue);
      expect(first.offset, 0);
      expect(first.limit, 2);

      final second = await SubtitleLibraryService.getDirectoryPage(
        relativeDir: '',
        limit: 2,
        offset: first.items.length,
      );
      expect(second.items.map((item) => item['title']), ['f2.lrc', 'f3.lrc']);
      expect(second.hasMore, isTrue);

      final sub = await SubtitleLibraryService.getDirectoryPage(
        relativeDir: 'a',
        limit: 10,
      );
      expect(sub.items.map((item) => item['title']), ['sub', 'a1.lrc']);
      expect(sub.items.first['type'], 'folder');
      expect(sub.items.first['isLazyDirectory'], isTrue);
      expect(sub.items.last['relativePath'], 'a/a1.lrc');

      await SubtitleLibraryService.getDirectoryPage(relativeDir: '', limit: 2);
      final search = await SubtitleLibraryService.searchLibraryFilesPage(
        query: 'a1',
        limit: 2,
      );
      expect(search.single['relativePath'], 'a/a1.lrc');

      expect(index.getAllFilesCalls, 0);
      expect(index.calls, contains('dir::0:3'));
      expect(index.calls, contains('dir::2:3'));
      expect(index.calls, contains('dir:a:0:11'));
      expect(index.calls, contains('search:a1:0:2'));
    });
  });

  group('SQL 层级查询', () {
    late Directory temp;
    late PathProviderPlatform originalPathProvider;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp('subtitle-sql-page-');
      originalPathProvider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Documents(temp.path);
      databaseFactory = databaseFactoryFfi;
      Hive.init(p.join(temp.path, 'hive'));
      final downloads = await Directory(p.join(temp.path, 'downloads')).create();
      SharedPreferences.setMockInitialValues({
        'custom_download_path': downloads.path,
      });
      await StorageService.init();
      final db = await SubtitleDatabase.instance.database;
      await db.insert('subtitle_files', {
        'file_name': 'a1.lrc',
        'relative_path': 'a/a1.lrc',
        'category': 'a',
        'work_id': 1,
        'file_size': 11,
        'archive_key': 'a.zip',
      });
      await db.insert('subtitle_files', {
        'file_name': 'a2.lrc',
        'relative_path': 'a/sub/a2.lrc',
        'category': 'a',
        'work_id': 1,
        'file_size': 12,
      });
      await db.insert('subtitle_files', {
        'file_name': 'b1.srt',
        'relative_path': 'b/b1.srt',
        'category': 'b',
        'work_id': 2,
        'file_size': 13,
      });
      await db.insert('subtitle_files', {
        'file_name': 'root.lrc',
        'relative_path': 'root.lrc',
        'category': '',
        'file_size': 14,
      });
    });

    tearDown(() async {
      await (await SubtitleDatabase.instance.database).close();
      await Hive.close();
      PathProviderPlatform.instance = originalPathProvider;
      await temp.delete(recursive: true);
    });

    test('目录层级、文件路径和惰性字段与旧树语义一致', () async {
      final root = await SubtitleLibraryService.getDirectoryPage(
        relativeDir: '',
        limit: 2,
      );
      expect(root.items.map((item) => item['title']), ['a', 'b']);
      expect(root.hasMore, isTrue);

      final rootNext = await SubtitleLibraryService.getDirectoryPage(
        relativeDir: '',
        limit: 2,
        offset: 2,
      );
      expect(rootNext.items.single['title'], 'root.lrc');
      expect(rootNext.hasMore, isFalse);

      final a = await SubtitleLibraryService.getDirectoryPage(
        relativeDir: 'a',
        limit: 10,
      );
      expect(a.items.map((item) => item['title']), ['sub', 'a1.lrc']);
      final a1 = a.items.last;
      expect(a1['type'], 'text');
      expect(a1['relativePath'], 'a/a1.lrc');
      expect(a1['hasLazy'], isTrue);
      expect(a1['archiveKey'], 'a.zip');
      expect(a1['size'], 11);

      final sub = await SubtitleLibraryService.getDirectoryPage(
        relativeDir: 'a/sub',
        limit: 10,
      );
      expect(sub.items.single['relativePath'], 'a/sub/a2.lrc');

      final search = await SubtitleLibraryService.searchLibraryFilesPage(
        query: 'a1',
        limit: 10,
      );
      expect(search.single['relativePath'], 'a/a1.lrc');

      final allRows = await SubtitleDatabase.instance.getAllFiles();
      final tree = await const SubtitleLibraryTreeBuilder().build(
        allRows,
        '/library-root',
      );
      final collected = <String>[];
      void collect(List<Map<String, dynamic>> nodes) {
        for (final node in nodes) {
          if (node['type'] == 'text') {
            collected.add(node['relativePath'] as String);
          }
          final children = node['children'] as List<Map<String, dynamic>>?;
          if (children != null) collect(children);
        }
      }

      collect(tree);
      expect(collected.toSet(), {
        'a/a1.lrc',
        'a/sub/a2.lrc',
        'b/b1.srt',
        'root.lrc',
      });
    });
  });

  test('大库保护错误使用稳定 error_type 和明确中文文案', () {
    const error = SubtitleLibraryLargeLibraryProtection(
      rowCount: 207133,
      workCount: 24560,
      databaseBytes: 100335616,
      lazyArchiveDirectoryExists: false,
      lazyArchiveFileCount: 0,
      currentDirectory: '已解析',
      pageOffset: 0,
      pageSize: 100,
    );
    final report = SubtitleLibraryErrorLogger.instance.buildReport(
      error,
      null,
      context: 'subtitle_library_error_page',
      diagnostics: {
        'db_rows': 207133,
        'db_works': 24560,
        'db_bytes': 100335616,
        'lazy_archive_dir_exists': false,
        'lazy_archive_files': 0,
        'current_directory': '已解析',
        'page_offset': 0,
        'page_size': 100,
        'has_more': true,
        'pagination_mode': 'SQL 分页：当前目录直接子项',
      },
    );

    expect(report, contains('error_type=LargeLibraryProtection'));
    expect(report, isNot(contains('error_type=SubtitleLibraryLargeLibraryProtection')));
    expect(report, contains('记录数超过阈值，已停止一次性建树'));
    expect(report, contains('"db_rows":207133'));
    expect(report, contains('"db_works":24560'));
    expect(report, contains('"db_bytes":100335616'));
    expect(report, contains('"lazy_archive_dir_exists":false'));
    expect(report, contains('"current_directory":"已解析"'));
    expect(report, isNot(contains('UnknownError')));
    expect(report, isNot(contains('未知错误')));
  });
}
