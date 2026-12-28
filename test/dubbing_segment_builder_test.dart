import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/lyric/lyric_line.dart';
import 'package:kikoeru_flutter/src/services/dubbing/dubbing_segment_builder.dart';

LyricLine _line(String text, int startMs, int endMs) => LyricLine(
      text: text,
      startTime: Duration(milliseconds: startMs),
      endTime: Duration(milliseconds: endMs),
    );

String? _passthrough(int index, List<LyricLine> lines) {
  final text = lines[index].text.trim();
  return text.isEmpty ? null : text;
}

void main() {
  const builder = DubbingSegmentBuilder();

  test('相邻短句、小间隙合并为同一段，合并文本按顿号停顿连接', () {
    final lines = [
      _line('你好', 0, 500),
      _line('世界', 500, 1000),
      _line('再见', 1000, 1500),
    ];
    final segments = builder.build(lines, (i) => _passthrough(i, lines));

    expect(segments.length, 1);
    final segment = segments.single;
    expect(segment.startIndex, 0);
    expect(segment.endIndex, 2);
    expect(segment.isSingle, isFalse);
    expect(segment.mergedText, '你好，世界，再见');
    expect(segment.start, Duration.zero);
    expect(segment.end, const Duration(milliseconds: 1500));
  });

  test('间隙超过阈值时断开为独立段', () {
    final lines = [
      _line('短句甲', 0, 500),
      _line('短句乙', 1000, 1500), // 间隙 500ms > 默认 300ms
    ];
    final segments = builder.build(lines, (i) => _passthrough(i, lines));

    expect(segments.length, 2);
    expect(segments[0].isSingle, isTrue);
    expect(segments[1].isSingle, isTrue);
  });

  test('长句不参与合并，保持独立段', () {
    final lines = [
      _line('短句', 0, 500),
      _line('这是一句比较长的台词内容需要独立合成', 500, 2500),
    ];
    final segments = builder.build(lines, (i) => _passthrough(i, lines));

    expect(segments.length, 2);
    expect(segments[1].startIndex, 1);
  });

  test('时间重叠（负间隙）不合并', () {
    final lines = [
      _line('上行', 0, 1000),
      _line('下行', 500, 1500),
    ];
    final segments = builder.build(lines, (i) => _passthrough(i, lines));

    expect(segments.length, 2);
  });

  test('字数上限超出时断开', () {
    const params = DubbingSegmentParams(
      maxGap: Duration(milliseconds: 300),
      maxDuration: Duration(seconds: 12),
      maxChars: 4,
      maxMergeLineDuration: Duration(milliseconds: 1500),
    );
    final lines = [
      _line('一二', 0, 500),
      _line('三四', 500, 1000),
      _line('五六', 1000, 1500),
    ];
    final segments = builder.build(
      lines,
      (i) => _passthrough(i, lines),
      params: params,
    );

    // 前两行合计 4 字可合并；第三行超出字数上限，单独成段。
    expect(segments.length, 2);
    expect(segments[0].endIndex, 1);
    expect(segments[1].startIndex, 2);
  });

  test('不可解析的占位行断开，不并入相邻段', () {
    final lines = [
      _line('有效甲', 0, 500),
      _line('♪ - ♪', 500, 1000),
      _line('有效乙', 1000, 1500),
    ];
    String? resolve(int i) {
      final text = lines[i].text.trim();
      if (text == '♪ - ♪') return null;
      return text;
    }

    final segments = builder.build(lines, resolve);
    expect(segments.length, 2);
    expect(segments[0].startIndex, 0);
    expect(segments[1].startIndex, 2);
  });

  test('单行字幕原样透传为独立段', () {
    final lines = [_line('单独一句', 0, 3000)];
    final segments = builder.build(lines, (i) => _passthrough(i, lines));

    expect(segments.length, 1);
    expect(segments.single.isSingle, isTrue);
    expect(segments.single.mergedText, '单独一句');
  });

  test('空字幕列表返回空段集合', () {
    final segments = builder.build(const [], (i) => null);
    expect(segments, isEmpty);
  });

  test("默认合并阈值收紧：总时长 5 秒、字数 40，间隙保持 300ms", () {
    const params = DubbingSegmentParams.defaults;
    expect(params.maxDuration, const Duration(seconds: 5));
    expect(params.maxChars, 40);
    expect(params.maxGap, const Duration(milliseconds: 300));
  });
}
