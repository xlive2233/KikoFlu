import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:path/path.dart' as p;
// ignore: depend_on_referenced_packages
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:kikoeru_flutter/src/services/storage_service.dart';
import 'package:kikoeru_flutter/src/services/subtitle_database.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_import.dart';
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
    'folder import uses SAF metadata manifest and reads entries lazily',
    () async {
      const channel = MethodChannel(
        'com.meteor.kikoeruflutter/subtitle_directory_picker',
      );
      final temp = await Directory.systemTemp.createTemp('subtitle-saf-');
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

      final zipBytes = Uint8List.fromList(
        ZipEncoder().encode(
          Archive()
            ..addFile(ArchiveFile('bundle.srt', 6, utf8.encode('zipsub'))),
        )!,
      );
      final manifestFile = File(p.join(temp.path, 'manifest.json'));
      await manifestFile.writeAsString(
        jsonEncode({
          'version': 1,
          'rootName': 'Root',
          'entries': [
            {
              'path': 'Root/RJ123456/a.lrc',
              'size': 3,
              'modified': 1000,
              'uri': 'content://test/a',
            },
            {
              'path': 'Root/RJ999999/bundle.zip',
              'size': zipBytes.length,
              'modified': 1000,
              'uri': 'content://test/bundle',
            },
          ],
        }),
      );
      const safContent = {
        'Root/RJ123456/a.lrc': [1, 2, 3],
      };

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            switch (call.method) {
              case 'pickDirectory':
                return {
                  'path': manifestFile.path,
                  'token': 'pick-token',
                  'manifest': true,
                  'archiveName': 'Root',
                  'skippedCount': 0,
                  'errorCount': 0,
                };
              case 'releaseDirectory':
                return null;
              case 'readSafEntry':
                final args = Map<String, Object?>.from(call.arguments as Map);
                final entry = args['entry'] as String;
                final bytes = safContent[entry];
                if (bytes == null) throw PlatformException(code: 'missing');
                return Uint8List.fromList(bytes);
              case 'copySafEntry':
                final args = Map<String, Object?>.from(call.arguments as Map);
                final destination = args['destinationPath'] as String;
                await File(destination).parent.create(recursive: true);
                await File(destination).writeAsBytes(zipBytes);
                return zipBytes.length;
            }
            return null;
          });

      addTearDown(() async {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        await (await database.database).close();
        await Hive.close();
        PathProviderPlatform.instance = provider;
        await temp.delete(recursive: true);
      });

      await SubtitleLibraryService.ensureInitialized();
      final progress = <int>[];
      late int imported;
      late int importedWorks;
      late int errors;
      await SubtitleLibraryService.withStorage((storage) async {
        final importer = SubtitleLibraryImport(
          storage,
          onProgress: progress.add,
        );
        await importer.safManifest(manifestFile.path, 'Root');
        imported = importer.imported;
        importedWorks = importer.importedWorks;
        errors = importer.errors;
      });
      expect(imported, 2);
      expect(importedWorks, 2);
      expect(errors, 0);
      expect(progress.last, 2);
      expect(
        await SubtitleLibraryService.readSubtitleBytes(
          p.join(
            downloads.path,
            'subtitle_library',
            '已解析',
            'RJ123456',
            'a.lrc',
          ),
        ),
        [1, 2, 3],
      );
      expect(
        utf8.decode(
          await SubtitleLibraryService.readSubtitleBytes(
            p.join(
              downloads.path,
              'subtitle_library',
              '已解析',
              'RJ999999',
              'bundle',
              'bundle.srt',
            ),
          ),
        ),
        'zipsub',
      );
      final exported = await SubtitleLibraryService.exportAllSubtitles();
      final zip = ZipDecoder().decodeBytes(await exported.file.readAsBytes());
      expect(zip.files.map((f) => f.name).toSet(), {
        '已解析/RJ123456/a.lrc',
        '已解析/RJ999999/bundle/bundle.srt',
      });
      final exportDir = exported.file.parent.path;
      await exported.dispose();
      expect(await Directory(exportDir).exists(), isFalse);
    },
  );
}
