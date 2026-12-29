import 'dart:io';

import 'subtitle_availability_scanner.dart';
import 'subtitle_library_service.dart';

typedef SubtitleLibraryDirectoryProvider = Future<Directory> Function();

typedef SubtitleMatchFinder =
    Future<Set<String>> Function({
      required Directory libraryDir,
      required int workId,
      required List<dynamic> fileTree,
    });

class SubtitleMatchLoader {
  const SubtitleMatchLoader({
    this.libraryDirectoryProvider =
        SubtitleLibraryService.getSubtitleLibraryDirectory,
    this.findMatches = _defaultFindMatches,
  });

  final SubtitleLibraryDirectoryProvider libraryDirectoryProvider;
  final SubtitleMatchFinder findMatches;

  Future<Set<String>> loadMatches({
    required int workId,
    required List<dynamic> fileTree,
  }) async {
    final libraryDir = await libraryDirectoryProvider();
    return findMatches(
      libraryDir: libraryDir,
      workId: workId,
      fileTree: fileTree,
    );
  }

  static Future<Set<String>> _defaultFindMatches({
    required Directory libraryDir,
    required int workId,
    required List<dynamic> fileTree,
  }) => SubtitleLibraryService.withStorage((storage) async {
    final matched = await const SubtitleAvailabilityScanner()
        .findAudioTitlesWithSubtitles(
          libraryDir: Directory(storage.rootPath),
          workId: workId,
          fileTree: fileTree,
        );
    final audioTitles = SubtitleAvailabilityScanner.collectAudioTitles(
      fileTree,
    );
    if (audioTitles.isEmpty) return matched;
    // 快速导入后字幕内容保存在 SQLite BLOB 或应用内惰性 ZIP 中，
    // 物理目录里可能没有对应文件；这里补充数据库索引匹配。
    for (final record in await storage.database.getFilesByWorkId(workId)) {
      for (final audioTitle in audioTitles) {
        if (SubtitleLibraryService.isSubtitleForAudio(
          record.fileName,
          audioTitle,
        )) {
          matched.add(audioTitle);
        }
      }
    }
    return matched;
  });
}
