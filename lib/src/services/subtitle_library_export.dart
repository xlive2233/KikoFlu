import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:path/path.dart' as p;

import 'subtitle_library_lazy_store.dart';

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

typedef SubtitleLibraryBlobLoader =
    Future<Uint8List?> Function(String relativePath);

/// 把字幕库中的全部字幕按原相对目录结构打成 ZIP。
/// 独立 isolate 流式 STORE 写入；物理文件、SQLite BLOB 和惰性 ZIP 条目
/// 统一兼容，进度通过 [onProgress] 回传，不占用 UI 阻塞。
Future<SubtitleLibraryExportArchive> buildSubtitleLibraryZip({
  required String rootPath,
  required List<Map<String, Object?>> records,
  required Directory temporaryRoot,
  required String fileName,
  SubtitleLibraryBlobLoader? loadBlob,
  void Function(int completed, int total)? onProgress,
}) async {
  final folder = await temporaryRoot.createTemp('kikoflu-subtitle-export-');
  final output = File(p.join(folder.path, fileName));
  final mainPort = ReceivePort();
  final done = Completer<(int, int)>();
  SendPort? workerPort;
  final sorted = List<Map<String, Object?>>.of(records)
    ..sort(
      (a, b) => (a['relative_path'] as String).compareTo(
        b['relative_path'] as String,
      ),
    );
  var lastDone = -1;
  var lastTotal = -1;
  void report(int completed, int total) {
    if (completed == lastDone && total == lastTotal) return;
    lastDone = completed;
    lastTotal = total;
    onProgress?.call(completed, total);
  }

  mainPort.listen((event) async {
    if (event == null) {
      if (!done.isCompleted) {
        done.completeError(StateError('导出进程异常退出'));
      }
      return;
    }
    if (event is! Map) return;
    final type = event['type'];
    if (type == 'hello') {
      workerPort = event['port'] as SendPort;
      return;
    }
    if (type == 'progress') {
      report(event['done'] as int, event['total'] as int);
      return;
    }
    if (type == 'need') {
      final index = event['index'] as int;
      final relative = sorted[index]['relative_path'] as String;
      try {
        final bytes = loadBlob == null ? null : await loadBlob(relative);
        if (bytes == null) {
          workerPort?.send(<String, Object?>{'ok': false});
        } else {
          workerPort?.send(<String, Object?>{
            'ok': true,
            'bytes': TransferableTypedData.fromList([bytes]),
          });
        }
      } catch (_) {
        workerPort?.send(<String, Object?>{'ok': false});
      }
      return;
    }
    if (type == 'done') {
      if (!done.isCompleted) {
        done.complete((event['exported'] as int, event['skipped'] as int));
      }
      return;
    }
    if (type == 'error') {
      if (!done.isCompleted) {
        done.completeError(StateError((event['message'] ?? '导出失败').toString()));
      }
      return;
    }
  });

  Isolate? isolate;
  try {
    isolate = await Isolate.spawn<Map<String, Object?>>(
      _exportWorker,
      <String, Object?>{
        'sendPort': mainPort.sendPort,
        'rootPath': rootPath,
        'outputPath': output.path,
        'records': sorted,
      },
      onExit: mainPort.sendPort,
    );
    final counts = await done.future;
    if (counts.$1 == 0) {
      throw StateError('没有可导出的字幕');
    }
    report(records.length, records.length);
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
  } finally {
    isolate?.kill(priority: Isolate.immediate);
    mainPort.close();
  }
}

Future<void> _exportWorker(Map<String, Object?> args) async {
  final mainPort = args['sendPort'] as SendPort;
  final rootPath = args['rootPath'] as String;
  final outputPath = args['outputPath'] as String;
  final records = (args['records'] as List).cast<Map>();
  final replyPort = ReceivePort();
  final replies = StreamIterator<dynamic>(replyPort);
  mainPort.send(<String, Object?>{'type': 'hello', 'port': replyPort.sendPort});
  final encoder = ZipFileEncoder();
  var exported = 0;
  var skipped = 0;
  try {
    encoder.create(outputPath);
    final total = records.length;
    for (var i = 0; i < total; i++) {
      final record = records[i];
      final relative = record['relative_path'] as String;
      final parts = relative.split('/');
      if (relative.isEmpty ||
          p.isAbsolute(relative) ||
          parts.any((part) => part.isEmpty || part == '.' || part == '..')) {
        skipped++;
      } else if (record['archive_key'] is String &&
          record['archive_offset'] is int &&
          record['archive_compressed_size'] is int &&
          record['archive_uncompressed_size'] is int &&
          record['archive_crc32'] is int &&
          record['archive_method'] is int) {
        try {
          final ref = LazyArchiveRef(
            archiveKey: record['archive_key'] as String,
            archiveEntry: (record['archive_entry'] ?? relative) as String,
            entryIndex: (record['archive_entry_index'] as int?) ?? 0,
            localOffset: record['archive_offset'] as int,
            compressedSize: record['archive_compressed_size'] as int,
            uncompressedSize: record['archive_uncompressed_size'] as int,
            crc32: record['archive_crc32'] as int,
            method: record['archive_method'] as int,
          );
          final archivePath = p.join(
            rootPath,
            lazyDirectoryName,
            lazyArchiveDirectoryName,
            ref.archiveKey,
          );
          final bytes = readLazyZipEntryBytesLocal(archivePath, ref);
          encoder.addArchiveFile(
            ArchiveFile(relative, bytes.length, bytes)..compress = false,
          );
          exported++;
        } catch (_) {
          skipped++;
        }
      } else if (record['has_lazy'] == 1) {
        try {
          mainPort.send(<String, Object?>{'type': 'need', 'index': i});
          if (!await replies.moveNext()) throw StateError('导出内容通道已关闭');
          final reply = replies.current;
          if (reply is Map && reply['ok'] == true) {
            final raw = reply['bytes'];
            final bytes = raw is TransferableTypedData
                ? raw.materialize().asUint8List()
                : Uint8List.fromList((raw as List).cast<int>());
            encoder.addArchiveFile(
              ArchiveFile(relative, bytes.length, bytes)..compress = false,
            );
            exported++;
          } else {
            skipped++;
          }
        } catch (_) {
          skipped++;
        }
      } else {
        final full = p.joinAll([rootPath, ...parts]);
        if (!p.isWithin(rootPath, full) ||
            FileSystemEntity.typeSync(full, followLinks: false) !=
                FileSystemEntityType.file) {
          skipped++;
        } else {
          InputFileStream? input;
          try {
            input = InputFileStream(full);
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
            await input?.close();
          }
        }
      }
      if (i == 0 || (i + 1) % 32 == 0 || i + 1 == total) {
        mainPort.send(<String, Object?>{
          'type': 'progress',
          'done': i + 1,
          'total': total,
        });
      }
    }
    await encoder.close();
    mainPort.send(<String, Object?>{
      'type': 'done',
      'exported': exported,
      'skipped': skipped,
    });
  } catch (e) {
    try {
      await encoder.close();
    } catch (_) {}
    mainPort.send(<String, Object?>{'type': 'error', 'message': e.toString()});
  } finally {
    await replies.cancel();
    replyPort.close();
  }
}
