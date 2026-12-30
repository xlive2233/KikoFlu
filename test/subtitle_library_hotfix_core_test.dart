import 'dart:io';

import 'package:file/local.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_error_logger.dart';
import 'package:kikoeru_flutter/src/services/subtitle_library_tree_builder.dart';
import 'package:kikoeru_flutter/src/services/subtitle_source_status.dart';
import 'package:kikoeru_flutter/src/services/subtitle_storage_path_policy.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('字幕库热修诊断日志', () {
    test('脱敏 token、密钥和绝对路径后仍可生成报告', () async {
      final temp = await Directory.systemTemp.createTemp('subtitle-log-');
      final logger = SubtitleLibraryErrorLogger.instance;
      logger.resetForTesting(directoryProvider: () async => temp);
      await logger.initialize();

      final report = await logger.log(
        Exception('Authorization=Bearer abc123token and path /home/user/secret'),
        StackTrace.current,
        context: 'unit_test',
      );

      expect(report, contains('unit_test'));
      expect(report, isNot(contains('abc123token')));
      expect(report, isNot(contains('/home/user')));
      expect(await File('${temp.path}/subtitle_library/subtitle_library_error.log').exists(),
          isTrue);
      await temp.delete(recursive: true);
    });
  });

  group('字幕来源状态', () {
    test('内置内容优先，不检查磁盘', () async {
      final status = await const SubtitleSourceStatusService().checkRow(
        relativePath: 'a.lrc',
        rootPath: '/not/used',
        fs: const LocalFileSystem(),
        hasContent: true,
      );
      expect(status.availability, SubtitleSourceAvailability.inlineContent);
    });

    test('普通归档缺失只标记 missing，不抛异常', () async {
      final temp = await Directory.systemTemp.createTemp('subtitle-source-');
      addTearDown(() => temp.delete(recursive: true));
      final status = await const SubtitleSourceStatusService().checkRow(
        relativePath: 'work/a.lrc',
        rootPath: temp.path,
        fs: const LocalFileSystem(),
        archiveKey: 'hpkg0001.zip',
      );
      expect(status.availability, SubtitleSourceAvailability.missing);
      expect(status.isMissing, isTrue);
      expect(status.code, 'archive_missing');
    });

    test('SAF 清单缺失标记为 missing', () async {
      final temp = await Directory.systemTemp.createTemp('subtitle-saf-');
      addTearDown(() => temp.delete(recursive: true));
      final status = await const SubtitleSourceStatusService().checkRow(
        relativePath: 'work/a.lrc',
        rootPath: temp.path,
        fs: const LocalFileSystem(),
        archiveKey: 'saf:abc123',
      );
      expect(status.availability, SubtitleSourceAvailability.missing);
      expect(status.code, 'saf_manifest_missing');
    });

    test('物理文件存在时标记为可用', () async {
      final temp = await Directory.systemTemp.createTemp('subtitle-physical-');
      addTearDown(() => temp.delete(recursive: true));
      final file = File('${temp.path}/work/a.lrc')
        ..createSync(recursive: true);
      file.writeAsBytesSync([1]);
      final status = await const SubtitleSourceStatusService().checkRow(
        relativePath: 'work/a.lrc',
        rootPath: temp.path,
        fs: const LocalFileSystem(),
      );
      expect(status.availability, SubtitleSourceAvailability.physicalFile);
    });
  });

  group('字幕库分块树', () {
    test('保留目录层级、文件路径和惰性来源字段', () async {
      final records = <Map<String, dynamic>>[
        {
          'relative_path': 'b/b.lrc',
          'file_size': 2,
          'has_lazy': 0,
        },
        {
          'relative_path': 'a/a.lrc',
          'file_size': 1,
          'has_lazy': 1,
          'archive_key': 'hpkg.zip',
        },
      ];
      final tree = await const SubtitleLibraryTreeBuilder(chunkSize: 1)
          .build(records, '/root');

      expect(tree, hasLength(2));
      final folder = tree.first as Map<String, dynamic>;
      expect(folder['type'], 'folder');
      expect(folder['title'], 'a');
      final children = folder['children'] as List;
      expect(children.single['title'], 'a.lrc');
      expect(children.single['relativePath'], 'a/a.lrc');
      expect(children.single['archiveKey'], 'hpkg.zip');
      expect(children.single['hasLazy'], isTrue);
    });

    test('取消后抛出可识别异常且不返回树', () async {
      final records = List<Map<String, dynamic>>.generate(
        20,
        (i) => {'relative_path': 'a$i.lrc', 'file_size': i},
      );
      expectLater(
        const SubtitleLibraryTreeBuilder(chunkSize: 2).build(
          records,
          '/root',
          isCancelled: () => true,
        ),
        throwsA(isA<SubtitleLibraryLoadCancelledException>()),
      );
    });
  });

  test('缺失来源异常携带稳定 code，可被存储异常分支识别', () {
    const error = SubtitleSourceMissingException(
      '归档文件缺失',
      code: 'archive_missing',
    );
    expect(error, isA<SubtitleStoragePathException>());
    expect(error.code, 'archive_missing');
  });
}
