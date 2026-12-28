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
  });

  final String content;
  final String fileName;
  final List<LyricLine> lines;
}

abstract class TranslationSubtitleServiceBase {
  Future<GeneratedSubtitle?> generate({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
    bool Function()? isAlive,
  });
}

class TranslationSubtitleService implements TranslationSubtitleServiceBase {
  TranslationSubtitleService({
    required TranscriptionHttpClient client,
    this.pollInterval = const Duration(seconds: 1),
    this.timeout = const Duration(minutes: 5),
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
        return null;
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
          return null;
        }
        final statusBody = statusResponse.jsonBody;
        final status = statusBody["status"]?.toString() ?? "";
        if (status == "completed") {
          completedBody = statusBody;
          break;
        }
        if (_failedStatuses.contains(status) || status == "paused") return null;
        if (!_activeStatuses.contains(status)) return null;
        await Future<void>.delayed(pollInterval);
      }
      if (completedBody == null || !stillAlive()) return null;

      final subtitle = await _downloadFirstLyric(
        baseUrl: settings.normalizedBaseUrl,
        settings: settings,
        body: completedBody,
      );
      if (!stillAlive()) return null;
      return subtitle;
    } catch (_) {
      // 服务不可用、认证失败、超时或解析失败均静默降级回原无字幕流程。
      return null;
    }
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
        "output": <String, dynamic>{"preset": "bilingual_lrc"},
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
    if (localPath == null) throw const FileSystemException("缺少可提交的音频地址");
    final bytes = File(localPath).readAsBytesSync();
    if (bytes.length > maxBase64Bytes) {
      throw const FileSystemException("音频文件超过 Base64 上传大小限制");
    }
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
    if (results is! List) return null;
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
      if (response.statusCode < 200 || response.statusCode >= 300) return null;
      final content = utf8.decode(response.bodyBytes, allowMalformed: true);
      final lines = LyricParser.parse(content);
      if (lines.isEmpty) return null;
      return GeneratedSubtitle(
        content: content,
        fileName: Uri.parse(lyricUrl).pathSegments.last,
        lines: lines,
      );
    }
    return null;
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
