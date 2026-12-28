// 字幕分段合并器：把相邻且都很短的字幕行并入同一个配音段，
// 段内只触发一次本地流式合成（减少逐句重复 prefill / 清 KV 带来的割裂感，
// 统一语气风格）；播放仍按原有字幕时间轴由配音控制器逐段驱动。
//
// 说明：
// - 本类是纯 Dart 逻辑，不接触原生引擎；远端 Fish 等旧协议路径仍保持逐句播放；
// - 合并只看时间相邻性、单行时长、段总时长与字数；字幕模型当前没有说话人 / 语言
//   字段，因此跨说话人或跨语言的切分只能依赖“文本不可解析”这一保守条件兜底；
// - 合并段的合成文本与单行文本不同，缓存键（本地原生预取缓存 / 远端 TTS 文件缓存）
//   天然按文本区分，不会与旧单行缓存互相污染。
import '../../models/lyric/lyric_line.dart';

/// 一个合并后的配音段。
class DubbingSegment {
  const DubbingSegment({
    required this.startIndex,
    required this.endIndex,
    required this.lines,
    required this.mergedText,
    required this.start,
    required this.end,
  });

  /// 段内首行在字幕列表中的下标（含）。
  final int startIndex;

  /// 段内末行在字幕列表中的下标（含）。
  final int endIndex;

  /// 段内原始字幕行，保持时间轴顺序。
  final List<LyricLine> lines;

  /// 传给 TTS 的合并文本（段内各行译文 / 原文按解析结果用顿号式停顿连接）。
  final String mergedText;

  /// 段起始时间（首行开始时间）。
  final Duration start;

  /// 段结束时间（末行结束时间）。
  final Duration end;

  /// 是否只包含单行（未发生合并）。
  bool get isSingle => startIndex == endIndex;

  /// 该行下标是否落在本段内。
  bool contains(int index) => index >= startIndex && index <= endIndex;
}

/// 合并阈值参数；默认值面向常见中文短字幕（短句、小间隙），长句始终保持独立。
class DubbingSegmentParams {
  const DubbingSegmentParams({
    // 相邻两行允许的间隙上限保持 300ms；情绪/停顿明显（间隙更大）处宁可拆开。
    this.maxGap = const Duration(milliseconds: 300),
    // 合并段总时长上限收紧到 5 秒：单次合成异常只影响约 2~3 秒画面，
    // 避免旧的 12 秒阈值让一句合成错误拖垮整段十几秒配音。
    this.maxDuration = const Duration(seconds: 5),
    // 合并段字符数上限收紧到 40 字，配合时长上限限制前端切段与单次文本长度。
    this.maxChars = 40,
    this.maxMergeLineDuration = const Duration(milliseconds: 1500),
  });

  /// 相邻两行允许的最大间隙：上一行结束 → 下一行开始。
  final Duration maxGap;

  /// 合并段总时长上限（含行间隙），超出则断开。
  final Duration maxDuration;

  /// 合并段字符数上限，避免单次合成文本过长触发前端切段或超时。
  final int maxChars;

  /// 单行时长上限：超过该时长的句子不参与合并（长句独立合成）。
  final Duration maxMergeLineDuration;

  /// 默认参数（未在设置页暴露前使用这套保守阈值）。
  static const DubbingSegmentParams defaults = DubbingSegmentParams();
}

/// 字幕分段合并器。
class DubbingSegmentBuilder {
  const DubbingSegmentBuilder();

  /// 把 [lyrics] 按合并规则切成若干 [DubbingSegment]。
  ///
  /// [resolveText] 返回指定下标字幕行应朗读的文本（原文或译文）；返回 null 表示
  /// 该行没有可用文本（占位行 / 纯标点），该行单独断开、不并入相邻段。
  List<DubbingSegment> build(
    List<LyricLine> lyrics,
    String? Function(int index) resolveText, {
    DubbingSegmentParams params = DubbingSegmentParams.defaults,
  }) {
    final segments = <DubbingSegment>[];
    final n = lyrics.length;
    var i = 0;
    while (i < n) {
      final firstText = resolveText(i);
      if (firstText == null) {
        i++;
        continue;
      }

      var j = i;
      final groupLines = <LyricLine>[lyrics[i]];
      final groupTexts = <String>[firstText];
      var groupDuration = lyrics[i].endTime - lyrics[i].startTime;
      var groupChars = firstText.length;

      while (j + 1 < n) {
        final next = lyrics[j + 1];
        final nextText = resolveText(j + 1);
        if (nextText == null) break;

        final prev = lyrics[j];
        final gap = next.startTime - prev.endTime;
        // 时间重叠（负间隙）不合并，避免段内时间轴交叉。
        if (gap < Duration.zero) break;
        if (gap > params.maxGap) break;

        final nextDuration = next.endTime - next.startTime;
        if (nextDuration > params.maxMergeLineDuration) break;

        final mergedDuration = groupDuration + gap + nextDuration;
        if (mergedDuration > params.maxDuration) break;

        final mergedChars = groupChars + nextText.length;
        if (mergedChars > params.maxChars) break;

        groupLines.add(next);
        groupTexts.add(nextText);
        groupDuration = mergedDuration;
        groupChars = mergedChars;
        j++;
      }

      segments.add(
        DubbingSegment(
          startIndex: i,
          endIndex: j,
          lines: groupLines,
          mergedText: groupTexts.join('，'),
          start: groupLines.first.startTime,
          end: groupLines.last.endTime,
        ),
      );
      i = j + 1;
    }
    return segments;
  }
}
