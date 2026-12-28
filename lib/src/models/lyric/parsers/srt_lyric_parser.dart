import "../lyric_line.dart";
import "../lyric_parser_support.dart";

class SrtLyricParser {
  const SrtLyricParser._();

  static final RegExp timePattern = RegExp(
    r"(\d{2}):(\d{2}):(\d{2})[,.](\d{3})\s*-->\s*(\d{2}):(\d{2}):(\d{2})[,.](\d{3})",
  );

  static bool matches(String content) {
    return timePattern.hasMatch(content);
  }

  static List<LyricLine> parse(String content) {
    final blocks = content.split(RegExp("\r\n\r\n|\n\n"));
    final lyrics = <LyricLine>[];
    for (final rawBlock in blocks) {
      final block = rawBlock.trim();
      if (block.isEmpty) continue;
      final lines = block.split(RegExp("\r\n|\n")).map((e) => e.trim()).toList();
      var timingIndex = 0;
      if (lines.isNotEmpty && RegExp(r"^\d+$").hasMatch(lines.first)) {
        timingIndex = 1;
      }
      if (timingIndex >= lines.length) continue;
      final match = timePattern.firstMatch(lines[timingIndex]);
      if (match == null) continue;
      final start = _duration(match, 1);
      final end = _duration(match, 5);
      final text = lines.sublist(timingIndex + 1).join("\n");
      if (text.trim().isNotEmpty) {
        lyrics.add(LyricLine(startTime: start, endTime: end, text: text));
      }
    }
    return LyricParserSupport.finalizeLyrics(lyrics);
  }

  static Duration _duration(Match match, int startGroup) {
    return Duration(
      hours: int.parse(match.group(startGroup)!),
      minutes: int.parse(match.group(startGroup + 1)!),
      seconds: int.parse(match.group(startGroup + 2)!),
      milliseconds: int.parse(match.group(startGroup + 3)!),
    );
  }
}
