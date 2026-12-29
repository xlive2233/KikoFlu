import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;
// Platform substitute for path_provider; never access real application data.
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:kikoeru_flutter/src/services/download_path_service.dart';
import 'package:kikoeru_flutter/src/services/download_service.dart';
import 'package:kikoeru_flutter/src/models/download_task.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:kikoeru_flutter/src/utils/local_file_url.dart';
import 'package:kikoeru_flutter/src/services/subtitle_database.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_export.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_lazy_store.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_service.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_tree.dart';
import 'package:kikoeru_flutter/src/services/subtitle_storage_path_policy.dart';

class _Documents extends PathProviderPlatform {
  _Documents(this.directory);
  final String directory;
  @override
  Future<String?> getApplicationDocumentsPath() async => directory;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'local export reuses legacy parents, indexes and preserves conflicts',
    () async {
      final temp = await Directory.systemTemp.createTemp('subtitle-export-');
      final provider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Documents(temp.path);
      databaseFactory = databaseFactoryFfi;
      Hive.init(p.join(temp.path, 'hive'));
      final downloads = await Directory(p.join(temp.path, 'external')).create();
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
      final rawDirectory = await Directory(
        p.join(root, 'é が'),
      ).create(recursive: true);
      await File(p.join(rawDirectory.path, 'é.lrc')).writeAsBytes([1, 2]);
      final saved = await SubtitleLibraryService.exportSubtitleBytes(
        rawDirectory.path,
        'é.lrc',
        [3, 4],
      );
      final actualDirectory = database.policy.normalizeUnicode('é が');
      expect(p.dirname(saved), p.join(root, actualDirectory));
      expect(await File(saved).readAsBytes(), [3, 4]);
      expect(
        await File(
          p.join(
            root,
            actualDirectory,
            database.policy.normalizeUnicode('é.lrc'),
          ),
        ).readAsBytes(),
        [1, 2],
      );
      expect((await database.getAllFiles()), hasLength(2));

      // A symlink selected by the system picker cannot bypass indexing.
      if (!Platform.isWindows) {
        final alias = await Link(
          p.join(temp.path, 'alias'),
        ).create(p.join(root, actualDirectory));
        final throughAlias = await SubtitleLibraryService.exportSubtitleBytes(
          alias.path,
          'が.lrc',
          [5],
        );
        expect(p.dirname(throughAlias), p.join(root, actualDirectory));
        expect((await database.getAllFiles()), hasLength(3));
      }
      final reserved = await SubtitleLibraryService.saveSubtitleBytes(
        '.kikoflu-user.lrc',
        [6],
      );
      await SubtitleLibraryService.clearCache();
      expect(
        (await database.getAllFiles()).any(
          (row) =>
              p.joinAll([
                root,
                ...(row['relative_path'] as String).split('/'),
              ]) ==
              reserved,
        ),
        isTrue,
      );
      expect(await File(reserved).readAsBytes(), [6]);
      final preview = LocalFileUrl.pathFromUrl(Uri.file(reserved).toString())!;
      expect(await SubtitleLibraryService.readSubtitleBytes(preview), [6]);

      final count = await database.getFileCount();
      await File(reserved).delete();
      await Directory(reserved).create();
      await File(p.join(reserved, 'keep.lrc')).writeAsBytes([7]);
      final tree = await SubtitleLibraryService.getSubtitleFiles(
        forceRefresh: true,
      );
      expect(tree.root, root);
      expect(LibraryStats.fromTree(tree.files).totalFiles, count);
      expect(
        SubtitleLibraryTree.findChildren(tree.files, reserved)!.single['title'],
        'keep.lrc',
      );
      expect(
        await SubtitleLibraryService.delete(reserved, directory: false),
        isFalse,
      );
      expect(await File(p.join(reserved, 'keep.lrc')).readAsBytes(), [7]);

      final nested = await Directory(p.join(downloads.path, '123456')).create();
      expect(
        (await DownloadPathService.setCustomPath(nested.path)).error,
        DownloadFolderError.overlap,
      );
      expect(
        (await DownloadPathService.setCustomPath(temp.path)).error,
        DownloadFolderError.overlap,
      );
      expect(await File(saved).readAsBytes(), [3, 4]);

      final offline = await downloads.rename(p.join(temp.path, 'offline'));
      final task = DownloadTask(
        id: '123456:hash:one',
        workId: 123456,
        workTitle: 'work',
        fileName: 'track.mp3',
        hash: 'one',
        downloadUrl: '',
        status: DownloadStatus.completed,
        createdAt: DateTime(2024),
      );
      await StorageService.setString(
        'download_tasks',
        jsonEncode([task.toJson()]),
      );
      final service = DownloadService.instance;
      await service.initialize();
      expect(service.tasks.single.id, task.id);
      expect(await service.getDownloadedFilePath(123456, 'one'), isNull);
      expect(await downloads.exists(), isFalse);
      final outside = await SubtitleLibraryService.exportSubtitleBytes(
        temp.path,
        'external.lrc',
        [9],
      );
      expect(await File(outside).readAsBytes(), [9]);
      await expectLater(
        SubtitleLibraryService.ensureInitialized(),
        throwsA(isA<SubtitleStoragePathException>()),
      );
      expect(
        (await DownloadPathService.migrateToDefaultPath()).success,
        isFalse,
      );
      expect(
        (await DownloadPathService.setCustomPath(
          p.join(temp.path, 'other'),
        )).success,
        isFalse,
      );
      expect(DownloadPathService.getCustomPath(), downloads.path);
      expect(
        await Directory(
          p.join(temp.path, 'downloads', 'subtitle_library'),
        ).exists(),
        isFalse,
      );
      await File(p.join(offline.path, '123456', 'track.mp3')).writeAsBytes([1]);
      await File(
        p.join(offline.path, '123456', 'work_metadata.json'),
      ).writeAsString('{"id":123456,"title":"work","children":[]}');
      await offline.rename(downloads.path);
      await service.reloadMetadataFromDisk();
      expect(service.tasks.single.id, task.id);
      expect(DownloadPathService.getCustomPath(), downloads.path);
      expect(await SubtitleLibraryService.readSubtitleBytes(saved), [3, 4]);
    },
  );

  test(
    'export reads physical, SQLite BLOB and lazy ZIP entries with progress',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'subtitle-export-lazy-',
      );
      addTearDown(() async => temp.delete(recursive: true));
      final root = p.join(temp.path, 'library');
      final physical = File(p.join(root, 'phys', 'a.lrc'));
      await physical.parent.create(recursive: true);
      await physical.writeAsBytes(utf8.encode('physical'));

      final archive = Archive()
        ..addFile(ArchiveFile('Sub/c.lrc', 4, utf8.encode('zip!')));
      final zipBytes = ZipEncoder().encode(archive)!;
      final entry = readLazyZipDirectoryBytes(zipBytes).entries.single;
      final archiveKey = 'key.zip';
      final lazyArchive = File(
        p.join(root, lazyDirectoryName, lazyArchiveDirectoryName, archiveKey),
      );
      await lazyArchive.parent.create(recursive: true);
      await lazyArchive.writeAsBytes(zipBytes);

      final progress = <(int, int)>[];
      final result = await buildSubtitleLibraryZip(
        rootPath: root,
        temporaryRoot: temp,
        fileName: 'all.zip',
        records: [
          {'relative_path': 'phys/a.lrc', 'has_lazy': 0},
          {'relative_path': 'blob/b.lrc', 'has_lazy': 1},
          {
            'relative_path': 'pack/c.lrc',
            'has_lazy': 1,
            'archive_key': archiveKey,
            'archive_entry': entry.name,
            'archive_entry_index': entry.index,
            'archive_offset': entry.localOffset,
            'archive_compressed_size': entry.compressedSize,
            'archive_uncompressed_size': entry.uncompressedSize,
            'archive_crc32': entry.crc32,
            'archive_method': entry.method,
          },
        ],
        loadBlob: (relative) async =>
            relative == 'blob/b.lrc' ? utf8.encode('blob') : null,
        onProgress: (done, total) => progress.add((done, total)),
      );
      addTearDown(result.dispose);
      expect(result.exportedCount, 3);
      expect(result.skippedCount, 0);
      expect(progress.last, (3, 3));
      final exported = ZipDecoder().decodeBytes(
        await result.file.readAsBytes(),
      );
      final byName = {
        for (final file in exported.files) file.name: file.content,
      };
      expect(utf8.decode(byName['phys/a.lrc']!), 'physical');
      expect(utf8.decode(byName['blob/b.lrc']!), 'blob');
      expect(utf8.decode(byName['pack/c.lrc']!), 'zip!');
    },
  );
}
