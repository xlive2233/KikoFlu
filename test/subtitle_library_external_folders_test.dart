import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:kikoeru_flutter/src/services/subtitle_library_service.dart';
import 'package:kikoeru_flutter/src/services/subtitle_storage_path_policy.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'lists external subfolders, hides reserved prefix and keeps relative parts',
    () async {
      final temp = await Directory.systemTemp.createTemp('subtitle-external-');
      addTearDown(() => temp.delete(recursive: true));

      final root = await Directory(
        p.join(temp.path, 'root'),
      ).create(recursive: true);
      final alpha = await Directory(
        p.join(root.path, 'Alpha'),
      ).create(recursive: true);
      await Directory(p.join(alpha.path, 'Beta')).create(recursive: true);
      await Directory(
        p.join(root.path, '.kikoflu-hidden'),
      ).create(recursive: true);
      await File(p.join(root.path, 'notes.txt')).create();

      final folders = await SubtitleLibraryService.getExternalSubFolders(
        root.path,
        root.path,
      );
      expect(folders.map((folder) => folder['name']), ['Alpha']);

      final alphaEntry = folders.single;
      expect(alphaEntry['path'], alpha.path);
      expect(alphaEntry['relative'], ['Alpha']);

      final nested = await SubtitleLibraryService.getExternalSubFolders(
        root.path,
        alpha.path,
      );
      expect(nested.single['name'], 'Beta');
      expect(nested.single['relative'], ['Alpha', 'Beta']);

      final missing = await SubtitleLibraryService.getExternalSubFolders(
        root.path,
        p.join(root.path, 'missing'),
      );
      expect(missing, isEmpty);
    },
  );

  test('externalRelativePrefix computes components and rejects escape', () {
    expect(
      SubtitleLibraryService.externalRelativePrefix('/root', '/root'),
      isEmpty,
    );
    expect(
      SubtitleLibraryService.externalRelativePrefix(
        '/root',
        '/root/Alpha/Beta',
      ),
      ['Alpha', 'Beta'],
    );
    expect(
      () => SubtitleLibraryService.externalRelativePrefix(
        '/root',
        '/other/outside',
      ),
      throwsA(isA<SubtitleStoragePathException>()),
    );
  });
}
