import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/l10n/app_localizations.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_service.dart';
import 'package:kikoeru_flutter/src/widgets/subtitle_library_root_summary.dart';

Widget _testApp(Widget child) {
  return MaterialApp(
    locale: const Locale('zh'),
    localizationsDelegates: S.localizationsDelegates,
    supportedLocales: S.supportedLocales,
    home: Scaffold(
      floatingActionButton: FloatingActionButton(
        onPressed: () {},
        child: const Icon(Icons.add),
      ),
      body: Builder(
        builder: (context) => Stack(
          children: [
            Positioned(
              left: 16,
              right: SubtitleLibraryRootSummary.fabHorizontalReserve,
              bottom: SubtitleLibraryRootSummary.bottomOffset(context),
              child: child,
            ),
          ],
        ),
      ),
    ),
  );
}

void main() {
  testWidgets('长数字在小屏可换行，且统计区域不与 FAB 重叠', (tester) async {
    tester.view.physicalSize = const Size(240, 568);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final stats = LibraryStats(
      totalFiles: 201017,
      totalWorks: 24599,
      totalSize: 1024 * 1024 * 1024,
      folderCount: 0,
    );

    await tester.pumpWidget(
      _testApp(SubtitleLibraryRootSummary(stats: stats)),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('24599 部作品'), findsOneWidget);
    expect(find.textContaining('201017 个字幕文件'), findsOneWidget);
    expect(find.textContaining('1.0 GB（含子目录）'), findsOneWidget);

    final primaryText = tester.getSize(
      find.textContaining('24599 部作品'),
    );
    expect(primaryText.width, lessThanOrEqualTo(136));
    expect(primaryText.height, greaterThan(20));

    final summaryRect = tester.getRect(
      find.byType(SubtitleLibraryRootSummary),
    );
    final fabRect = tester.getRect(find.byType(FloatingActionButton));
    expect(summaryRect.right, lessThanOrEqualTo(fabRect.left));
    expect(summaryRect.overlaps(fabRect), isFalse);
  });

  testWidgets('零计数显示作品和字幕为 0，体积为 0 时不显示体积段', (
    tester,
  ) async {
    final stats = LibraryStats(
      totalFiles: 0,
      totalWorks: 0,
      totalSize: 0,
      folderCount: 0,
    );

    await tester.pumpWidget(
      _testApp(SubtitleLibraryRootSummary(stats: stats)),
    );
    await tester.pumpAndSettle();

    expect(find.text('0 部作品 · 0 个字幕文件'), findsOneWidget);
    expect(find.textContaining('含子目录'), findsNothing);
  });
}
