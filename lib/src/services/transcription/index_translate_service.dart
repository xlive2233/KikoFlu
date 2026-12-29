import "dart:async";
import "dart:convert";
import "dart:io";

import "../translation_subtitle/translation_subtitle_service.dart";

/// B 站 Index-Translate 公开文本接口（无需 Authorization）。
const String kIndexTranslateEndpoint =
    "https://index-translate.bilibili.com/v1/chat/completions";
const String kIndexTranslateModel = "Index-Translate-35B-A3B";
const String kIndexTranslateUserAgent = "Index-Translate-Client/1.0";

/// 听写文本翻译抽象：便于单元测试注入假实现，也可替换翻译后端。
abstract class SubtitleTextTranslator {
  Future<List<String>> translateLines(
    List<String> lines, {
    bool Function()? isAlive,
  });
}

/// 直接在 App 内调用 B 站 Index-Translate：翻译听写文本为简体中文。
/// 不需要任何自建服务；只发送待翻译文本，不会携带 Google API Key。
class IndexTranslateService implements SubtitleTextTranslator {
  IndexTranslateService({
    Uri? endpoint,
    HttpClient Function()? httpClientFactory,
    this.timeout = const Duration(seconds: 45),
    this.batchSize = 20,
  })  : endpoint = endpoint ?? Uri.parse(kIndexTranslateEndpoint),
        _clientFactory = httpClientFactory ?? (() => HttpClient());

  final Uri endpoint;
  final HttpClient Function() _clientFactory;
  final Duration timeout;
  final int batchSize;

  static const String _batchSystemPrompt =
      "你是一个字幕翻译器。把用户提供的每一行文本逐行翻译成简体中文。"
      "严格保持行数一致，每行只输出对应译文，不要编号、不要解释、不要合并或拆分句子。";
  static const String _singleSystemPrompt =
      "你是字幕翻译器。把用户给出的一句文本翻译成简体中文，只输出译文，"
      "不要解释、不要引号、不要编号。";

  @override
  Future<List<String>> translateLines(
    List<String> lines, {
    bool Function()? isAlive,
  }) async {
    if (lines.isEmpty) return <String>[];
    final result = <String>[];
    for (var start = 0; start < lines.length; start += batchSize) {
      if (isAlive != null && !isAlive()) {
        throw const TranslationSubtitleException("翻译失败", message: "已取消");
      }
      final end = start + batchSize < lines.length
          ? start + batchSize
          : lines.length;
      result.addAll(await _translateChunk(lines.sublist(start, end), isAlive));
    }
    return result;
  }

  Future<List<String>> _translateChunk(
    List<String> lines,
    bool Function()? isAlive,
  ) async {
    if (lines.length == 1) {
      return <String>[await _translateSingle(lines.single, isAlive)];
    }
    final raw = await _request(
      systemPrompt: _batchSystemPrompt,
      userContent: lines.join("\n"),
      isAlive: isAlive,
    );
    final parsed = _parseLines(raw);
    if (parsed.length == lines.length) return parsed;

    // 模型偶发漏行/多行时逐行重试，保证译文与话轮时间轴一一对应。
    final fallback = <String>[];
    for (final line in lines) {
      if (isAlive != null && !isAlive()) {
        throw const TranslationSubtitleException("翻译失败", message: "已取消");
      }
      fallback.add(await _translateSingle(line, isAlive));
    }
    return fallback;
  }

  Future<String> _translateSingle(
    String line,
    bool Function()? isAlive,
  ) async {
    final raw = await _request(
      systemPrompt: _singleSystemPrompt,
      userContent: line,
      isAlive: isAlive,
    );
    final text = _cleanLine(raw);
    if (text.isEmpty) {
      throw const TranslationSubtitleException("翻译失败", message: "翻译服务返回空结果");
    }
    return text;
  }

  Future<String> _request({
    required String systemPrompt,
    required String userContent,
    bool Function()? isAlive,
  }) async {
    if (isAlive != null && !isAlive()) {
      throw const TranslationSubtitleException("翻译失败", message: "已取消");
    }
    final client = _clientFactory();
    try {
      final request = await client.postUrl(endpoint).timeout(timeout);
      request.headers.set(HttpHeaders.contentTypeHeader, "application/json");
      request.headers.set(HttpHeaders.userAgentHeader, kIndexTranslateUserAgent);
      request.add(utf8.encode(jsonEncode(<String, dynamic>{
        "model": kIndexTranslateModel,
        "messages": <Map<String, String>>[
          <String, String>{"role": "system", "content": systemPrompt},
          <String, String>{"role": "user", "content": userContent},
        ],
        "chat_template_kwargs": <String, dynamic>{"enable_thinking": false},
        "temperature": 0.2,
        "stream": false,
      })));

      final response = await request.close().timeout(timeout);
      final body = await utf8.decoder.bind(response).join().timeout(timeout);
      if (response.statusCode != HttpStatus.ok) {
        final detail = _extractErrorDetail(body);
        throw TranslationSubtitleException(
          "翻译失败",
          statusCode: response.statusCode,
          message: detail.isEmpty
              ? "HTTP ${response.statusCode}"
              : "HTTP ${response.statusCode}：$detail",
        );
      }

      Object? decoded;
      try {
        decoded = jsonDecode(body);
      } catch (_) {
        throw const TranslationSubtitleException("翻译失败", message: "翻译服务返回非 JSON 响应");
      }
      final content = _extractContent(decoded);
      if (content == null || content.trim().isEmpty) {
        throw const TranslationSubtitleException("翻译失败", message: "翻译服务返回空结果");
      }
      if (isAlive != null && !isAlive()) {
        throw const TranslationSubtitleException("翻译失败", message: "已取消");
      }
      return content;
    } on TranslationSubtitleException {
      rethrow;
    } on TimeoutException {
      throw const TranslationSubtitleException("翻译失败", message: "翻译请求超时");
    } on HandshakeException catch (error) {
      throw TranslationSubtitleException("翻译失败", message: "HTTPS 连接失败：${error.message}");
    } on SocketException catch (error) {
      throw TranslationSubtitleException("翻译失败", message: "网络连接失败：${error.message}");
    } on HttpException catch (error) {
      throw TranslationSubtitleException("翻译失败", message: _clean(error));
    } catch (error) {
      throw TranslationSubtitleException("翻译失败", message: _clean(error));
    } finally {
      client.close(force: true);
    }
  }

  static List<String> _parseLines(String raw) {
    final rows = raw
        .split(RegExp(r"\r?\n"))
        .map(_cleanLine)
        .where((line) => line.isNotEmpty)
        .toList();
    return rows;
  }

  static String _cleanLine(String raw) {
    var text = raw.replaceAll(RegExp(r"\s+"), " ").trim();
    text = text.replaceAll(RegExp(r"^(?:\d+[.、)]|[-*•])\s+"), "").trim();
    return text;
  }

  static String? _extractContent(Object? decoded) {
    if (decoded is! Map) return null;
    final choices = decoded["choices"];
    if (choices is! List || choices.isEmpty) return null;
    final first = choices.first;
    if (first is! Map) return null;
    final message = first["message"];
    if (message is Map && message["content"] is String) {
      return message["content"] as String;
    }
    final text = first["text"];
    if (text is String) return text;
    return null;
  }

  static String _extractErrorDetail(String body) {
    final trimmed = body.trim();
    if (trimmed.isEmpty) return "";
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final error = decoded["error"];
        if (error is Map && error["message"] != null) {
          return _truncate(_cleanLine(error["message"].toString()));
        }
        if (decoded["message"] != null) {
          return _truncate(_cleanLine(decoded["message"].toString()));
        }
      }
    } catch (_) {
      // 非 JSON 错误响应直接截取原文。
    }
    return _truncate(_cleanLine(trimmed));
  }

  static String _truncate(String text) =>
      text.length > 120 ? "${text.substring(0, 120)}…" : text;

  static String _clean(Object error) {
    final text = error.toString().replaceAll(RegExp(r"\s+"), " ").trim();
    return _truncate(text);
  }
}
