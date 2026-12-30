import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;
// Platform substitute for path_provider; never access real application data.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:kikoeru_flutter/src/services/subtitle_database.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_service.dart';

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

  test(
    'fast open ignores dirty scan; export keeps tree; delete all clears files and index',
    () async {
      final temp = await Directory.systemTemp.createTemp('subtitle-actions-');
      final provider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Documents(temp.path);
      databaseFactory = databaseFactoryFfi;
      Hive.init(p.join(temp.path, 'hive'));
      final downloads = await Directory(
        p.join(temp.path, 'downloads'),
      ).create();
      SharedPreferences.setMockInitialValues({
        'custom_download_path': downloads.path,
      });
      await StorageService.init();
      final database = SubtitleDatabase.instance;
      addTearDown(() async {
        await (await database.database).close();
        await Hive.close();
        PathProviderPlatform.instance = provider;
        await temp.delete(recursive: true);
      });

      final root = p.join(downloads.path, 'subtitle_library');
      Future<void> write(String relative, List<int> bytes) async {
        final file = File(p.joinAll([root, ...relative.split('/')]));
        await file.parent.create(recursive: true);
        await file.writeAsBytes(bytes);
      }

      await write('已解析/RJ123456/a.lrc', [1, 0, 0]);
      await write('已解析/RJ123457/Disc/b.srt', [2, 0, 0]);
      await write('已解析/RJ123457/Disc/keep.bin', [11]);
      await write('未知作品/loose.vtt', [3, 0, 0]);
      await (await database.database).insert('subtitle_files', {
        'file_name': 'lazy.lrc',
        'relative_path': '已解析/RJ123456/lazy.lrc',
        'category': '已解析',
        'work_id': 123456,
        'file_size': 5,
        'content': Uint8List.fromList(utf8.encode('lazy!')),
      });
      await SubtitleLibraryService.ensureInitialized();
      expect((await database.getAllFiles()), hasLength(4));

      // Simulate an interrupted import: dirty flag + an unindexed file.
      await write('已解析/RJ123456/extra.lrc', [4, 0, 0]);
      await database.setMeta('path_dirty', '1');

      // Opening the library reads the index only and must not scan/rebuild.
      final tree = await SubtitleLibraryService.getSubtitleFiles();
      expect(LibraryStats.fromTree(tree.files).totalFiles, 4);
      expect(await database.getMeta('path_dirty'), '1');

      // Export keeps the exact relative work directories.
      final archive = await SubtitleLibraryService.exportAllSubtitles();
      final zipFile = archive.file;
      final decoded = ZipDecoder().decodeBytes(await zipFile.readAsBytes());
      final names = decoded.files.map((f) => f.name).toSet();
      expect(names, {
        '已解析/RJ123456/a.lrc',
        '已解析/RJ123457/Disc/b.srt',
        '未知作品/loose.vtt',
        '已解析/RJ123456/lazy.lrc',
      });
      expect(
        decoded.files.firstWhere((f) => f.name.endsWith('a.lrc')).content,
        [1, 0, 0],
      );
      expect(
        utf8.decode(
          decoded.files.firstWhere((f) => f.name.endsWith('lazy.lrc')).content,
        ),
        'lazy!',
      );
      final exportDir = archive.file.parent.path;
      await archive.dispose();
      expect(await Directory(exportDir).exists(), isFalse);

      // 单目录删除：清索引后整目录一次 rename 进回收站，立即返回；后台只清
      // 字幕文件并还原非字幕文件，共享 .kikoflu-lazy 和其他作品不受影响。
      await write('.kikoflu-lazy/archives/shared.zip', [6]);
      final workKeep = File(
        p.join(root, '已解析', 'RJ123457', 'Disc', 'keep.bin'),
      );
      final folderStopwatch = Stopwatch()..start();
      final folderDeleted = await SubtitleLibraryService.delete(
        p.join(root, '已解析', 'RJ123457'),
        directory: true,
      );
      folderStopwatch.stop();
      expect(folderDeleted, isTrue);
      expect(folderStopwatch.elapsedMilliseconds, lessThan(2000));
      expect(
        (await database.getAllFiles())
            .map((row) => row['relative_path'] as String)
            .toSet(),
        {'已解析/RJ123456/a.lrc', '已解析/RJ123456/lazy.lrc', '未知作品/loose.vtt'},
      );
      expect(
        await File(p.join(root, '已解析', 'RJ123457', 'Disc', 'b.srt')).exists(),
        isFalse,
      );
      expect(
        await File(
          p.join(root, '.kikoflu-lazy', 'archives', 'shared.zip'),
        ).exists(),
        isTrue,
      );
      for (var i = 0; i < 50 && !await workKeep.exists(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(await workKeep.readAsBytes(), [11]);
      await workKeep.delete();

      await write('keep.bin', [7]);
      await write('.kikoflu-lazy/archives/lazy.zip', [6]);
      await write('.kikoflu-test-marker', [5]);
      final audio = File(p.join(downloads.path, '123456', 'track.mp3'));
      await audio.parent.create(recursive: true);
      await audio.writeAsBytes([8, 8]);

      final deleted = await SubtitleLibraryService.deleteAllSubtitles();
      expect(deleted, 3);
      expect(await database.getAllFiles(), isEmpty);
      expect(await database.getMeta('path_dirty'), '0');
      expect(
        await File(p.join(root, '已解析', 'RJ123456', 'a.lrc')).exists(),
        isFalse,
      );
      expect(
        await File(p.join(root, '已解析', 'RJ123456', 'extra.lrc')).exists(),
        isFalse,
      );
      expect(await Directory(p.join(root, '已解析')).exists(), isFalse);
      expect(await File(p.join(root, 'keep.bin')).exists(), isTrue);
      expect(await Directory(p.join(root, '.kikoflu-lazy')).exists(), isFalse);
      expect(await File(p.join(root, '.kikoflu-test-marker')).exists(), isTrue);
      expect(await audio.exists(), isTrue);

      // An AI-generated subtitle can still be saved into the library afterwards.
      final saved = await SubtitleLibraryService.saveSubtitleBytes(
        'ai-generated.lrc',
        [9, 9],
      );
      expect(await File(saved).readAsBytes(), [9, 9]);
      expect(await database.getAllFiles(), hasLength(1));
      final after = await SubtitleLibraryService.getSubtitleFiles();
      expect(LibraryStats.fromTree(after.files).totalFiles, 1);

      // Second delete: returns after the instant directory rename, then the
      // background isolate removes subtitle files and restores other files.
      await write('已保存/keep.bin', [7, 7]);
      await write('已保存/extra.lrc', [4, 4]);
      final stopwatch = Stopwatch()..start();
      await SubtitleLibraryService.deleteAllSubtitles();
      stopwatch.stop();
      expect(stopwatch.elapsedMilliseconds, lessThan(2000));
      expect(await database.getAllFiles(), isEmpty);
      final kept = File(p.join(root, '已保存', 'keep.bin'));
      final removed = File(p.join(root, '已保存', 'extra.lrc'));
      for (var i = 0; i < 50 && !await kept.exists(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(await kept.readAsBytes(), [7, 7]);
      expect(await removed.exists(), isFalse);
      for (
        var i = 0;
        i < 50 &&
            await Directory(root)
                .list(followLinks: false)
                .any((e) => p.basename(e.path).startsWith('.kikoflu-trash-'));
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(
        await Directory(root)
            .list(followLinks: false)
            .any((e) => p.basename(e.path).startsWith('.kikoflu-trash-')),
        isFalse,
      );
    },
  );
}
