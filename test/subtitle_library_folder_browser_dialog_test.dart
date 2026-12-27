import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/l10n/app_localizations.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_service.dart';
import 'package:kikoeru_flutter/src/widgets/subtitle_library_folder_browser_dialog.dart';

Map<String, dynamic> _folder(String name, String path) {
  return {'name': name, 'path': path};
}

Widget _testApp({
  required SubtitleLibraryFolderLoader folderLoader,
  String? excludePath,
  ValueChanged<SubtitleFolderBrowserSelection?>? onSelected,
}) {
  return MaterialApp(
    locale: const Locale('en'),
    localizationsDelegates: S.localizationsDelegates,
    supportedLocales: S.supportedLocales,
    home: Scaffold(
      body: Builder(
        builder: (context) {
          return Center(
            child: ElevatedButton(
              onPressed: () async {
                final selected = await showDialog<SubtitleFolderBrowserSelection>(
                  context: context,
                  builder: (context) => SubtitleLibraryFolderBrowserDialog(
                    rootPath: '/root',
                    excludePath: excludePath,
                    folderLoader: folderLoader,
                    pathSeparator: '/',
                  ),
                );
                onSelected?.call(selected);
              },
              child: const Text('Open'),
            ),
          );
        },
      ),
    ),
  );
}

void main() {
  testWidgets('loads folders, filters excluded paths, and selects current path',
      (tester) async {
    const parsedPath = '/root/${SubtitleLibraryService.parsedFolderName}';
    final calls = <String>[];
    SubtitleFolderBrowserSelection? selected;

    await tester.pumpWidget(
      _testApp(
        excludePath: '/root/excluded',
        onSelected: (result) => selected = result,
        folderLoader: (path) async {
          calls.add(path);
          if (path == '/root') {
            return [
              _folder(SubtitleLibraryService.parsedFolderName, parsedPath),
              _folder('excluded', '/root/excluded'),
              _folder('nested', '/root/excluded/nested'),
            ];
          }
          if (path == parsedPath) {
            return [_folder('Deep', '$parsedPath/Deep')];
          }
          return [];
        },
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(calls, ['/root']);
    expect(find.text('Parsed'), findsOneWidget);
    expect(find.text('excluded'), findsNothing);
    expect(find.text('nested'), findsNothing);

    await tester.tap(find.text('Parsed'));
    await tester.pumpAndSettle();

    expect(calls, ['/root', parsedPath]);
    expect(find.text('Deep'), findsOneWidget);

    await tester.tap(find.byType(ElevatedButton).last);
    await tester.pumpAndSettle();

    expect(selected?.path, parsedPath);
    expect(selected?.relative, _deriveExpectedRelative(parsedPath));
  });

  testWidgets('carries the external relative prefix through folder navigation',
      (tester) async {
    final calls = <String>[];
    SubtitleFolderBrowserSelection? selected;

    await tester.pumpWidget(
      _testApp(
        onSelected: (result) => selected = result,
        folderLoader: (path) async {
          calls.add(path);
          if (path == '/root') {
            return [
              {
                'name': 'Alpha',
                'path': '/root/Alpha',
                'relative': ['Alpha'],
              },
            ];
          }
          return [
            {
              'name': 'Beta',
              'path': '/root/Alpha/Beta',
              'relative': ['Alpha', 'Beta'],
            },
          ];
        },
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Alpha'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Beta'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(ElevatedButton).last);
    await tester.pumpAndSettle();

    expect(calls, ['/root', '/root/Alpha', '/root/Alpha/Beta']);
    expect(selected?.path, '/root/Alpha/Beta');
    expect(selected?.relative, ['Alpha', 'Beta']);
  });

  testWidgets('shows an empty state when loader returns no folders',
      (tester) async {
    await tester.pumpWidget(
      _testApp(
        folderLoader: (_) async => [],
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    expect(find.text('No subfolders in this directory'), findsOneWidget);
  });

  test('parseExternalRelativePath accepts relative segments and rejects escape',
      () {
    expect(
      parseExternalRelativePath('Work/CD1'),
      ['Work', 'CD1'],
    );
    expect(
      parseExternalRelativePath(r'Work\CD1'),
      ['Work', 'CD1'],
    );
    expect(parseExternalRelativePath(''), isEmpty);
    expect(parseExternalRelativePath('..'), isNull);
    expect(parseExternalRelativePath('Work/../CD1'), isNull);
    expect(parseExternalRelativePath('/absolute/path'), isNull);
    expect(parseExternalRelativePath(r'C:\absolute'), isNull);
  });
}

List<String> _deriveExpectedRelative(String path) =>
    path.split('/').where((part) => part.isNotEmpty).skip(1).toList();
