import "dart:convert";
import "dart:io";
import "dart:typed_data";

import "package:flutter_test/flutter_test.dart";
import "package:hive_flutter/hive_flutter.dart";
import "package:path/path.dart" as p;
// ignore: depend_on_referenced_packages
import "package:path_provider_platform_interface/path_provider_platform_interface.dart";
import "package:shared_preferences/shared_preferences.dart";
import "package:sqflite_common_ffi/sqflite_ffi.dart";

import "package:kikoeru_flutter/src/services/storage_service.dart";
import "package:kikoeru_flutter/src/services/subtitle_database.dart";
import "package:kikoeru_flutter/src/services/subtitle_library_service.dart";

class _Documents extends PathProviderPlatform {
  _Documents(this.directory);

  final String directory;

  @override
  Future<String?> getApplicationDocumentsPath() async => directory;

  @override
  Future<String?> getTemporaryPath() async => directory;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  group("字幕库根目录递归统计", () {
    late Directory temp;
    late PathProviderPlatform originalPathProvider;

    setUp(() async {
      temp = await Directory.systemTemp.createTemp(
        "subtitle-root-statistics-",
      );
      originalPathProvider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Documents(temp.path);
      databaseFactory = databaseFactoryFfi;
      Hive.init(p.join(temp.path, "hive"));

      final downloads = await Directory(
        p.join(temp.path, "downloads"),
      ).create();
      SharedPreferences.setMockInitialValues({
        "custom_download_path": downloads.path,
      });
      await StorageService.init();
    });

    tearDown(() async {
      await SubtitleDatabase.instance.database.then((db) => db.close());
      await Hive.close();
      PathProviderPlatform.instance = originalPathProvider;
      await temp.delete(recursive: true);
    });

    test("根目录直接子项是文件夹时，全局 SQL 统计仍递归包含字幕和内容体积",
        () async {
      final db = await SubtitleDatabase.instance.database;
      await db.insert("subtitle_files", {
        "file_name": "blob.lrc",
        "relative_path": "已解析/RJ1/blob.lrc",
        "category": "已解析",
        "work_id": 1,
        "file_size": 0,
        "content": Uint8List.fromList(utf8.encode("abcde")),
      });
      await db.insert("subtitle_files", {
        "file_name": "ordinary.srt",
        "relative_path": "已解析/RJ1/ordinary.srt",
        "category": "已解析",
        "work_id": 1,
        "file_size": 10,
      });
      await db.insert("subtitle_files", {
        "file_name": "archive-entry.lrc",
        "relative_path": "已解析/RJ2/archive-entry.lrc",
        "category": "已解析",
        "work_id": 2,
        "file_size": 0,
        "archive_uncompressed_size": 7,
      });

      final statistics =
          await SubtitleDatabase.instance.getLibraryStatistics();
      expect(statistics.totalFiles, 3);
      expect(statistics.totalWorks, 2);
      // 普通 file_size 优先；file_size 缺失时分别回退到 BLOB 长度和
      // ZIP 中央目录记录的解压后大小。
      expect(statistics.totalSize, 22);

      final diagnostics =
          await SubtitleLibraryService.getLibraryDiagnostics();
      expect(diagnostics.fileCount, 3);
      expect(diagnostics.workCount, 2);
      expect(diagnostics.totalSize, 22);

      final rootPage = await SubtitleLibraryService.getDirectoryPage(
        relativeDir: "",
        limit: 10,
      );
      expect(rootPage.items, hasLength(1));
      expect(rootPage.items.single["title"], "已解析");
      expect(rootPage.items.single["type"], "folder");
      expect(rootPage.items.single["isLazyDirectory"], isTrue);
    });

    test("诊断数据可映射为底部全局统计；数据库计数失败时不伪造为 0", () {
      final stats = LibraryStats.fromDiagnostics(
        const SubtitleLibraryDiagnostics(
          fileCount: 63808,
          workCount: 7801,
          totalSize: 123456789,
        ),
      );

      expect(stats, isNotNull);
      expect(stats!.totalFiles, 63808);
      expect(stats.totalWorks, 7801);
      expect(stats.totalSize, 123456789);

      expect(
        LibraryStats.fromDiagnostics(
          const SubtitleLibraryDiagnostics(fileCount: 63808),
        ),
        isNull,
      );
      expect(
        LibraryStats.fromDiagnostics(
          const SubtitleLibraryDiagnostics(totalSize: 123),
        ),
        isNull,
      );
    });
  });
}
