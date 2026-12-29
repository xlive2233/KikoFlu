import "dart:async";
import "dart:convert";
import "dart:io";

import "package:flutter_riverpod/flutter_riverpod.dart";

import "../../models/audio_track.dart";
import "../../models/lyric/lyric_line.dart";
import "../../models/lyric/lyric_parser.dart";
import "../../providers/transcription_subtitle_settings_provider.dart";
import "translation_subtitle_http.dart";

class GeneratedSubtitle {
  const GeneratedSubtitle({
    required this.content,
    required this.fileName,
    required this.lines,
    this.transcriptionOnly = false,
  });

  final String content;
  final String fileName;
  final List<LyricLine> lines;

  /// Gemini 整批听写并在 App 内翻译：跳过自动翻译，中文结果仍参与本地 TTS 配音。
  final bool transcriptionOnly;
}

class TranslationSubtitleException implements Exception {
  const TranslationSubtitleException(
    this.reason, {
    this.statusCode,
    this.message,
  });

  final String reason;
  final int? statusCode;
  final String? message;

  @override
  String toString() =>
      'TranslationSubtitleException(reason: $reason, statusCode: $statusCode, message: $message)';
}

enum SubtitleGenerationStage {
  preparingAudio,
  uploadingAudio,
  transcribing,
  translating,
}

abstract class TranslationSubtitleServiceBase {
  Future<GeneratedSubtitle?> generate({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
    bool Function()? isAlive,
    void Function(SubtitleGenerationStage)? onStage,
  });
}

class TranslationSubtitleService implements TranslationSubtitleServiceBase {
  TranslationSubtitleService({
    required TranscriptionHttpClient client,
    this.pollInterval = const Duration(seconds: 1),
    // 无 GPU 的 CPU 机器首次听写可能超过 5 分钟，给足等待时间；
    // 已完成的任务由服务端缓存直接命中，不再重复等待。
    this.timeout = const Duration(minutes: 20),
    this.maxBase64Bytes = 58 * 1024 * 1024,
  }) : _client = client;

  final TranscriptionHttpClient _client;
  final Duration pollInterval;
  final Duration timeout;
  final int maxBase64Bytes;

  static const Set<String> _activeStatuses = {
    "queued",
    "running",
    "pausing",
    "cancelling",
  };
  static const Set<String> _failedStatuses = {"failed", "cancelled"};

  @override
  Future<GeneratedSubtitle?> generate({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
    bool Function()? isAlive,
    void Function(SubtitleGenerationStage)? onStage,
  }) async {
    bool stillAlive() => isAlive == null || isAlive();
    try {
      if (!stillAlive()) return null;
      final jobBody = _buildJobBody(
        track: track,
        settings: settings,
        sourceHeaders: sourceHeaders,
      );
      final submitResponse = await _client.send(TranscriptionHttpRequest(
        method: "POST",
        uri: _resolve(settings.normalizedBaseUrl, "/api/v1/jobs"),
        headers: _authHeaders(settings),
        body: jobBody,
      ));
      if (submitResponse.statusCode < 200 || submitResponse.statusCode >= 300) {
        throw _httpException(submitResponse.statusCode, "提交字幕任务失败");
      }
      if (!stillAlive()) return null;

      final submitBody = submitResponse.jsonBody;
      final jobId = submitBody["job_id"]?.toString();
      if (jobId == null || jobId.isEmpty) return null;

      final deadline = DateTime.now().add(timeout);
      Map<String, dynamic>? completedBody;
      while (DateTime.now().isBefore(deadline)) {
        if (!stillAlive()) return null;
        final statusResponse = await _client.send(TranscriptionHttpRequest(
          method: "GET",
          uri: _resolve(settings.normalizedBaseUrl, "/api/v1/jobs/$jobId"),
          headers: _authHeaders(settings),
        ));
        if (statusResponse.statusCode < 200 || statusResponse.statusCode >= 300) {
          throw _httpException(statusResponse.statusCode, "查询字幕任务状态失败");
        }
        final statusBody = statusResponse.jsonBody;
        final status = statusBody["status"]?.toString() ?? "";
        if (status == "completed") {
          completedBody = statusBody;
          break;
        }
        if (_failedStatuses.contains(status) || status == "paused") {
          throw const TranslationSubtitleException("任务失败", message: "字幕任务未成功完成");
        }
        if (!_activeStatuses.contains(status)) {
          throw TranslationSubtitleException("任务失败", message: "未知字幕任务状态: $status");
        }
        await Future<void>.delayed(pollInterval);
      }
      if (completedBody == null) {
        throw const TranslationSubtitleException("超时", message: "字幕任务等待超时");
      }
      if (!stillAlive()) return null;

      final subtitle = await _downloadFirstLyric(
        baseUrl: settings.normalizedBaseUrl,
        settings: settings,
        body: completedBody,
      );
      if (!stillAlive()) return null;
      return subtitle;
    } catch (error) {
      if (error is TranslationSubtitleException) rethrow;
      if (error is FormatException) {
        throw const TranslationSubtitleException("解析失败", message: "字幕内容格式无法解析");
      }
      final isTimeout = error is TimeoutException ||
          error.toString().contains("TimeoutException");
      throw TranslationSubtitleException(
        isTimeout ? "超时" : "网络连接失败",
        message: _cleanError(error),
      );
    }
  }

  String _cleanError(Object error) {
    final text = error.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    return text.length > 300 ? '${text.substring(0, 300)}…' : text;
  }

  TranslationSubtitleException _httpException(int statusCode, String fallback) {
    final reason = statusCode == 401 ? "认证失败" : "服务端错误";
    return TranslationSubtitleException(
      reason,
      statusCode: statusCode,
      message: fallback,
    );
  }

  Map<String, String> _authHeaders(TranscriptionSubtitleSettings settings) {
    final credentials = base64Encode(utf8.encode(
      "${settings.username.trim()}:${settings.password}",
    ));
    return <String, String>{
      "Authorization": "Basic $credentials",
      "Content-Type": "application/json",
    };
  }

  Map<String, dynamic> _buildJobBody({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
  }) {
    final file = _buildInputFile(track: track, sourceHeaders: sourceHeaders);
    final body = <String, dynamic>{
      "files": <Map<String, dynamic>>[file],
      "flags": <String, dynamic>{
        "enable_correct": false,
        "enable_translate": true,
      },
      "settings": <String, dynamic>{
        "source_lang": settings.sourceLang,
        "target_lang": settings.targetLang,
        // 只取翻译后的目标语言，避免双语字幕把日语也交给 TTS 念出来。
        "output": <String, dynamic>{"preset": "target_lrc"},
      },
    };

    final cache = <String, dynamic>{};
    if (track.workId != null) cache["work_id"] = "${track.workId}";
    final trackPath = track.sourcePath?.trim() ?? track.title.trim();
    if (trackPath.isNotEmpty) cache["track_paths"] = <String>[trackPath];
    if (cache.isNotEmpty) body["cache"] = cache;
    return body;
  }

  Map<String, dynamic> _buildInputFile({
    required AudioTrack track,
    required Map<String, String> sourceHeaders,
  }) {
    final name = _fileName(track);
    final url = track.url.trim();
    if (url.startsWith("http://") || url.startsWith("https://")) {
      return <String, dynamic>{
        "url": url,
        "name": name,
        "headers": sourceHeaders,
      };
    }

    final localPath = _localPath(track);
    if (localPath == null) {
      throw const TranslationSubtitleException("音频不可用", message: "缺少可提交的音频地址");
    }
    final file = File(localPath);
    if (!file.existsSync()) {
      throw const TranslationSubtitleException("音频不可用", message: "本地音频文件不存在");
    }
    if (file.lengthSync() > maxBase64Bytes) {
      throw const TranslationSubtitleException("文件过大", message: "音频文件超过上传大小限制");
    }
    final bytes = file.readAsBytesSync();
    return <String, dynamic>{
      "name": name,
      "content_base64": base64Encode(bytes),
    };
  }

  String _fileName(AudioTrack track) {
    final source = track.sourcePath?.trim();
    if (source != null && source.isNotEmpty) {
      return source.split("/").last;
    }
    final title = track.title.trim();
    return title.isEmpty ? "audio" : title;
  }

  String? _localPath(AudioTrack track) {
    final url = track.url.trim();
    if (url.startsWith("file://")) {
      final uri = Uri.tryParse(url);
      if (uri != null && uri.isScheme("file")) return uri.toFilePath();
    }
    final source = track.sourcePath?.trim();
    if (source != null && source.isNotEmpty && File(source).existsSync()) {
      return source;
    }
    return null;
  }

  Future<GeneratedSubtitle?> _downloadFirstLyric({
    required String baseUrl,
    required TranscriptionSubtitleSettings settings,
    required Map<String, dynamic> body,
  }) async {
    final results = body["results"];
    if (results is! List) {
      throw const TranslationSubtitleException("解析失败", message: "响应中没有字幕结果");
    }
    for (final raw in results) {
      if (raw is! Map<String, dynamic>) continue;
      if (raw["status"] != "done") continue;
      final urls = raw["download_urls"];
      if (urls is! List) continue;
      final lyricUrl = urls.whereType<String>().firstWhere(
        (url) => _isLyricUrl(url),
        orElse: () => urls.isNotEmpty ? urls.first as String : "",
      );
      if (lyricUrl.isEmpty) continue;

      final response = await _client.send(TranscriptionHttpRequest(
        method: "GET",
        uri: _resolve(baseUrl, lyricUrl),
        headers: _authHeaders(settings),
      ));
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw _httpException(response.statusCode, "下载字幕文件失败");
      }
      final content = utf8.decode(response.bodyBytes, allowMalformed: true);
      final lines = LyricParser.parse(content);
      if (lines.isEmpty) {
        throw const TranslationSubtitleException("解析失败", message: "字幕内容解析后为空");
      }
      return GeneratedSubtitle(
        content: content,
        fileName: Uri.parse(lyricUrl).pathSegments.last,
        lines: lines,
      );
    }
    throw const TranslationSubtitleException("解析失败", message: "未找到可下载的字幕结果");
  }

  bool _isLyricUrl(String url) {
    final lower = url.toLowerCase();
    return lower.endsWith(".lrc") ||
        lower.endsWith(".srt") ||
        lower.contains("/files/");
  }

  Uri _resolve(String baseUrl, String path) {
    final pathUri = Uri.parse(path);
    if (pathUri.isScheme("http") || pathUri.isScheme("https")) {
      return pathUri;
    }

    final base = Uri.parse(baseUrl);
    if (!path.startsWith("/")) {
      return base.resolve(path);
    }

    final basePath = base.path.endsWith("/")
        ? base.path.substring(0, base.path.length - 1)
        : base.path;
    final joinedPath = basePath.isEmpty || basePath == "/"
        ? pathUri.path
        : pathUri.path == basePath || pathUri.path.startsWith("$basePath/")
            ? pathUri.path
            : "$basePath${pathUri.path}";
    final query = pathUri.query.isEmpty ? base.query : pathUri.query;
    final fragment = pathUri.fragment.isEmpty ? base.fragment : pathUri.fragment;
    return base.replace(
      path: joinedPath,
      query: query.isEmpty ? null : query,
      fragment: fragment.isEmpty ? null : fragment,
    );
  }
}

final translationSubtitleServiceProvider =
    Provider<TranslationSubtitleServiceBase>((ref) {
  return TranslationSubtitleService(
    client: DioTranscriptionHttpClient(),
  );
});
