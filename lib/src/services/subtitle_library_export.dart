import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

class SubtitleLibraryExportArchive {
  const SubtitleLibraryExportArchive({
    required this.file,
    required this.fileName,
    required this.exportedCount,
    required this.skippedCount,
  });

  final File file;
  final String fileName;
  final int exportedCount;
  final int skippedCount;

  Future<void> dispose() async {
    try {
      await file.parent.delete(recursive: true);
    } catch (_) {
      // 临时导出文件清理失败不影响已完成的分享/保存结果。
    }
  }
}

/// 把字幕库中的全部字幕按原相对目录结构打成 ZIP。
/// 使用 STORE 流式写入并放在独立 isolate，避免大库导出卡住界面或占用内存。
Future<SubtitleLibraryExportArchive> buildSubtitleLibraryZip({
  required String rootPath,
  required List<String> relativePaths,
  required Directory temporaryRoot,
  required String fileName,
}) async {
  final folder = await temporaryRoot.createTemp('kikoflu-subtitle-export-');
  final output = File(p.join(folder.path, fileName));
  try {
    final counts = await Isolate.run(() async {
      final sorted = [...relativePaths]..sort();
      var exported = 0;
      var skipped = 0;
      final encoder = ZipFileEncoder()..create(output.path);
      try {
        for (final relative in sorted) {
          final parts = relative.split('/');
          if (relative.isEmpty ||
              p.isAbsolute(relative) ||
              parts.any(
                (part) => part.isEmpty || part == '.' || part == '..',
              )) {
            skipped++;
            continue;
          }
          final full = p.joinAll([rootPath, ...parts]);
          if (!p.isWithin(rootPath, full)) {
            skipped++;
            continue;
          }
          final type = await FileSystemEntity.type(full, followLinks: false);
          if (type != FileSystemEntityType.file) {
            skipped++;
            continue;
          }
          final input = InputFileStream(full);
          try {
            final archiveFile = ArchiveFile.stream(
              parts.join('/'),
              input.length,
              input,
            )..compress = false;
            encoder.addArchiveFile(archiveFile);
            exported++;
          } catch (_) {
            skipped++;
          } finally {
            await input.close();
          }
        }
      } finally {
        await encoder.close();
      }
      return (exported, skipped);
    });
    if (counts.$1 == 0) {
      throw StateError('没有可导出的字幕');
    }
    return SubtitleLibraryExportArchive(
      file: output,
      fileName: fileName,
      exportedCount: counts.$1,
      skippedCount: counts.$2,
    );
  } catch (_) {
    try {
      await folder.delete(recursive: true);
    } catch (_) {}
    rethrow;
  }
}
