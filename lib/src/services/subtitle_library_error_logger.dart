import "dart:async";
import "dart:convert";
import "dart:io";

import "package:path_provider/path_provider.dart";

/// 字幕库热修诊断日志。只保存脱敏后的异常摘要、应用内堆栈顶部帧和
/// 少量计数，不保存字幕正文、ZIP 内容、Token、Cookie 或完整敏感路径。
/// 允许异常向诊断日志提供与 Dart 类名解耦的稳定错误类型。
abstract class StableSubtitleErrorType {
  String get errorType;
}

class SubtitleLibraryErrorLogger {
  SubtitleLibraryErrorLogger._();
  static final SubtitleLibraryErrorLogger instance =
      SubtitleLibraryErrorLogger._();

  Future<Directory?> Function()? directoryProvider;
  File? _logFile;
  String? lastReport;
  final Map<String, DateTime> _recentFingerprints = <String, DateTime>{};

  void resetForTesting({Future<Directory?> Function()? directoryProvider}) {
    _logFile = null;
    lastReport = null;
    _recentFingerprints.clear();
    if (directoryProvider != null) this.directoryProvider = directoryProvider;
  }

  Future<void> initialize() async {
    try {
      final file = await _resolveFile();
      _logFile = file;
    } catch (_) {
      _logFile = null;
    }
  }

  Future<File?> _resolveFile() async {
    if (_logFile != null) return _logFile;
    final dir = directoryProvider != null
        ? await directoryProvider!()
        : await getApplicationDocumentsDirectory();
    if (dir == null) return null;
    final libraryDir = Directory("${dir.path}/subtitle_library");
    await libraryDir.create(recursive: true);
    _logFile = File("${libraryDir.path}/subtitle_library_error.log");
    return _logFile;
  }

  Future<String> log(
    Object? error,
    StackTrace? stack, {
    String context = "subtitle_library",
    Map<String, dynamic>? diagnostics,
    bool dedupe = true,
  }) async {
    final report = buildReport(
      error,
      stack,
      context: context,
      diagnostics: diagnostics,
    );
    lastReport = report;

    if (dedupe) {
      final fingerprint = _fingerprint(error, context);
      final now = DateTime.now();
      _recentFingerprints.removeWhere(
        (_, time) => now.difference(time) > const Duration(minutes: 2),
      );
      final previous = _recentFingerprints[fingerprint];
      if (previous != null &&
          now.difference(previous) < const Duration(minutes: 1)) {
        return report;
      }
      _recentFingerprints[fingerprint] = now;
    }

    try {
      final file = await _resolveFile();
      if (file != null) {
        await file.writeAsString(
          "$report\n\n",
          mode: FileMode.append,
          flush: true,
        );
        await _rotateIfNeeded(file);
      }
    } catch (_) {
      // 日志写入失败不能覆盖原始异常或影响页面错误态。
    }
    return report;
  }

  Future<void> _rotateIfNeeded(File file) async {
    try {
      final size = await file.length();
      if (size <= 512 * 1024) return;
      final backup = File("${file.path}.1");
      if (await backup.exists()) await backup.delete();
      await file.rename(backup.path);
    } catch (_) {}
  }

  Future<String?> readLog() async {
    try {
      final file = await _resolveFile();
      if (file == null || !await file.exists()) return null;
      return await file.readAsString();
    } catch (_) {
      return null;
    }
  }

  String buildReport(
    Object? error,
    StackTrace? stack, {
    String context = "subtitle_library",
    Map<String, dynamic>? diagnostics,
  }) {
    final now = DateTime.now().toUtc().toIso8601String();
    final String type;
    if (error == null) {
      type = 'UnknownError';
    } else if (error is StableSubtitleErrorType) {
      type = error.errorType;
    } else {
      type = error.runtimeType.toString();
    }
    final message = sanitize(error?.toString() ?? "未知错误");
    final frames = topFrames(stack);
    final safeDiagnostics = sanitizeMap(diagnostics);
    final buffer = StringBuffer()
      ..write("time=$now\n")
      ..write("context=${sanitize(context)}\n")
      ..write("error_type=${sanitize(type)}\n")
      ..write("message=$message\n");
    if (frames.isNotEmpty) {
      buffer.write("top_frames:\n");
      for (final frame in frames) {
        buffer.write("  - $frame\n");
      }
    }
    if (safeDiagnostics.isNotEmpty) {
      buffer.write("diagnostics=${jsonEncode(safeDiagnostics)}\n");
    }
    return buffer.toString().trim();
  }

  String _fingerprint(Object? error, String context) {
    final message = sanitize(error?.toString() ?? "");
    final frame = topFrames(StackTrace.current).isNotEmpty
        ? topFrames(StackTrace.current).first
        : "";
    return "$context|${error.runtimeType}|$message|$frame";
  }

  static List<String> topFrames(StackTrace? stack) {
    if (stack == null) return const [];
    final lines = stack.toString().split("\n");
    final result = <String>[];
    for (final raw in lines) {
      final line = raw.trim();
      if (line.isEmpty || !line.contains("package:kikoeru_flutter")) continue;
      result.add(sanitize(line));
      if (result.length >= 5) break;
    }
    return result;
  }

  static Map<String, dynamic> sanitizeMap(Map<String, dynamic>? input) {
    if (input == null) return const {};
    final result = <String, dynamic>{};
    input.forEach((key, value) {
      if (value is Map<String, dynamic>) {
        result[key] = sanitizeMap(value);
      } else if (value is List) {
        result[key] = value.map(sanitize).toList();
      } else if (value is num || value is bool || value == null) {
        result[key] = value;
      } else {
        result[key] = sanitize(value);
      }
    });
    return result;
  }

  /// 脱敏查询参数、令牌、Cookie、Bearer 和绝对路径。字幕内容不会进入本函数。
  static String sanitize(Object? value) {
    if (value == null) return "null";
    var text = value.toString();

    text = text.replaceAllMapped(
      RegExp(
        r"([?&](?:token|access_token|api_key|secret|password|"
        r"authorization|cookie|auth)=)[^&\s]+",
        caseSensitive: false,
      ),
      (match) => "${match.group(1)}[REDACTED]",
    );
    text = text.replaceAllMapped(
      RegExp(r"Bearer\s+[A-Za-z0-9._~+/=-]+", caseSensitive: false),
      (_) => "Bearer [REDACTED]",
    );
    text = text.replaceAllMapped(
      RegExp(r"/[A-Za-z0-9._-]+(?:/[^\s<>:|?*]+)+"),
      (match) {
        final path = match.group(0) ?? "";
        final parts = path.split("/").where((part) => part.isNotEmpty);
        final name = parts.isNotEmpty ? parts.last : "file";
        return "~/<path>/$name";
      },
    );
    return text;
  }
}
