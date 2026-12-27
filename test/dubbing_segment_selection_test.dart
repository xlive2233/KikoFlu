import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/services/dubbing/reference_voice_extractor.dart';

void main() {
  group('isValidLyricText', () {
    test('空行、占位行、纯标点行被过滤', () {
      expect(isValidLyricText(''), isFalse);
      expect(isValidLyricText('   '), isFalse);
      expect(isValidLyricText('♪ - ♪'), isFalse);
      expect(isValidLyricText('，。！？…'), isFalse);
      expect(isValidLyricText('Hello'), isTrue);
      expect(isValidLyricText('你好世界'), isTrue);
    });
  });

  group('findReferenceSegments', () {
    LyricLine line(String text, int startMs, int endMs) => LyricLine(
          text: text,
          startTime: Duration(milliseconds: startMs),
          endTime: Duration(milliseconds: endMs),
        );

    test('过滤空行与占位行，只保留有效文本', () {
      final lines = [
        line('♪ - ♪', 0, 2000),
        line('第一句人声', 2000, 6000),
        line('', 6000, 8000),
        line('第二句人声', 8000, 12000),
      ];
      final segments = findReferenceSegments(lines, minMs: 0, maxMs: 15000);
      expect(segments, isNotEmpty);
      final allTexts = segments.expand((s) => s.texts).toList();
      expect(allTexts, contains('第一句人声'));
      expect(allTexts, contains('第二句人声'));
      expect(allTexts, isNot(contains('♪ - ♪')));
    });

    test('间隙大于 1 秒不跨段合并', () {
      final lines = [
        line('短句甲', 0, 4000),
        line('短句乙', 6000, 10000), // 与上一行间隙 2 秒
        line('短句丙', 10500, 14000), // 与乙间隙 0.5 秒
      ];
      final segments = findReferenceSegments(lines);
      // 乙、丙可成段；甲单独成段，二者不应出现在同一 segment。
      for (final segment in segments) {
        expect(segment.texts, isNot(containsAll(['短句甲', '短句乙'])));
      }
    });

    test('候选时长落在 minMs–maxMs 区间，最优候选最接近目标时长', () {
      final lines = [
        line('一句', 0, 3000),
        line('二句', 3000, 6000),
        line('三句', 6000, 9000),
        line('四句', 9000, 12000),
        line('五句', 12000, 15000),
      ];
      final segments = findReferenceSegments(
        lines,
        targetMs: 10000,
        minMs: 8000,
        maxMs: 15000,
      );
      expect(segments, isNotEmpty);
      final best = segments.first;
      expect(best.durationMs, greaterThanOrEqualTo(8000));
      expect(best.durationMs, lessThanOrEqualTo(15000));
      final bestDiff = (best.durationMs - 10000).abs();
      for (final segment in segments.skip(1)) {
        final diff = (segment.durationMs - 10000).abs();
        expect(bestDiff, lessThanOrEqualTo(diff));
      }
    });

    test('无有效文本时返回空列表', () {
      final lines = [
        line('♪ - ♪', 0, 2000),
        line('，。', 2000, 4000),
      ];
      expect(findReferenceSegments(lines), isEmpty);
    });
  });

  group('Linux ffmpeg 切片回退（注入假执行器）', () {
    // 最小占位 WAV 字节：Dart 层只做字节回读与体积校验，不解析音频头。
    final sampleWav = Uint8List.fromList(List<int>.filled(44 + 2048, 0x55));

    test('成功时按 -ss/-to/pcm_s16le 切片并回读样本', () async {
      final tempDir = Directory.systemTemp.createTempSync('kiko-extract-test');
      final source = File('${tempDir.path}/source.m4a')..writeAsBytesSync(const [1, 2, 3]);

      String? capturedExecutable;
      List<String> capturedArgs = const [];
      Future<ProcessResult> runner(
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        Encoding? stdoutEncoding,
      }) async {
        capturedExecutable = executable;
        capturedArgs = List<String>.from(arguments);
        return ProcessResult(0, 0, sampleWav, '');
      }

      final extractor = ReferenceVoiceExtractor(
        documentsDirProvider: () async => tempDir,
        processRunner: runner,
      );

      final result = await extractor.extract(
        trackHash: 'hash-1',
        lines: const [],
        localAudioPath: source.path,
        startMs: 1000,
        endMs: 3000,
      );

      expect(capturedExecutable, 'ffmpeg');
      expect(capturedArgs, contains('-y'));
      expect(capturedArgs, contains('-ss'));
      expect(capturedArgs, contains('1.000'));
      expect(capturedArgs, contains('-to'));
      expect(capturedArgs, contains('3.000'));
      expect(capturedArgs, contains('-c:a'));
      expect(capturedArgs, contains('pcm_s16le'));
      expect(capturedArgs, contains('-f'));
      expect(capturedArgs, contains('wav'));
      expect(result.file.existsSync(), isTrue);
      expect(result.sizeBytes, sampleWav.length);
      expect(result.durationMs, 2000);

      await tempDir.delete(recursive: true);
    });

    test('ffmpeg 退出码非 0 时抛出中文提示', () async {
      final tempDir = Directory.systemTemp.createTempSync('kiko-extract-fail');
      final source = File('${tempDir.path}/source.m4a')..writeAsBytesSync(const [1, 2, 3]);

      Future<ProcessResult> runner(
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        Encoding? stdoutEncoding,
      }) async =>
          ProcessResult(0, 1, '', 'boom');

      final extractor = ReferenceVoiceExtractor(
        documentsDirProvider: () async => tempDir,
        processRunner: runner,
      );

      expect(
        () => extractor.extract(
          trackHash: 'hash-2',
          lines: const [],
          localAudioPath: source.path,
          startMs: 1000,
          endMs: 3000,
        ),
        throwsA(isA<ReferenceExtractionUnsupportedException>().having(
          (e) => e.message,
          'message',
          contains('ffmpeg 切片失败'),
        )),
      );

      await tempDir.delete(recursive: true);
    });

    test('找不到 ffmpeg（ProcessException）时抛出中文提示', () async {
      final tempDir = Directory.systemTemp.createTempSync('kiko-extract-missing');
      final source = File('${tempDir.path}/source.m4a')..writeAsBytesSync(const [1, 2, 3]);

      Future<ProcessResult> runner(
        String executable,
        List<String> arguments, {
        String? workingDirectory,
        Encoding? stdoutEncoding,
      }) async =>
          throw ProcessException('ffmpeg', arguments, 'No such file or directory');

      final extractor = ReferenceVoiceExtractor(
        documentsDirProvider: () async => tempDir,
        processRunner: runner,
      );

      expect(
        () => extractor.extract(
          trackHash: 'hash-3',
          lines: const [],
          localAudioPath: source.path,
          startMs: 1000,
          endMs: 3000,
        ),
        throwsA(isA<ReferenceExtractionUnsupportedException>().having(
          (e) => e.message,
          'message',
          contains('未找到 ffmpeg'),
        )),
      );

      await tempDir.delete(recursive: true);
    });
  });
}
