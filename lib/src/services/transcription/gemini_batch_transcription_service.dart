import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/audio_track.dart';
import '../../models/lyric/lyric_line.dart';
import '../../providers/transcription_subtitle_settings_provider.dart';
import '../log_service.dart';
import 'index_translate_service.dart';
import '../translation_subtitle/translation_subtitle_service.dart';

class _WordInfo {
  _WordInfo({
    required this.text,
    required this.startMs,
    required this.endMs,
    this.prefix = '',
  });

  final String text;
  final int startMs;
  final int endMs;
  final String prefix;
}

class _BatchLine {
  _BatchLine({required this.startMs, required this.endMs, required this.text});

  final int startMs;
  final int endMs;
  final String text;
}

class _PreparedAudio {
  _PreparedAudio({
    required this.file,
    required this.mimeType,
    required this.length,
    required this.isRemote,
    this.cleanupDirectory,
  });

  final File file;
  final String mimeType;
  final int length;
  final bool isRemote;
  final Directory? cleanupDirectory;
}

class _RemoteFile {
  _RemoteFile({required this.name, required this.uri, required this.state});

  final String name;
  final String uri;
  final String state;
}

/// Gemini 整批转录服务：整首音频上传 Files API，再调用 Interactions API
/// （models/gemini-transcribe-1）获取带 word_info 时间戳的逐词结果，
/// 断句后交给 App 内 IndexTranslateService 翻译为纯中文 LRC。
/// 不再使用实时 WebSocket，1 倍速播放与暂停/切后台都不会中断转录。
class GeminiBatchTranscriptionService implements TranslationSubtitleServiceBase {
  GeminiBatchTranscriptionService({
    SubtitleTextTranslator? translator,
    HttpClient Function()? httpClientFactory,
    Uri? googleBaseUri,
    Uri? uploadUri,
    Uri? interactionsUri,
    this.requestTimeout = const Duration(minutes: 5),
    this.fileActiveTimeout = const Duration(minutes: 2),
    this.filePollInterval = const Duration(seconds: 1),
    this.maxAudioDuration = const Duration(minutes: 25),
    this.sentenceGap = const Duration(milliseconds: 800),
    this.tempDirectory,
  })  : translator = translator ?? IndexTranslateService(),
        _clientFactory = httpClientFactory ?? (() => HttpClient()),
        googleBaseUri = _withTrailingSlash(
          googleBaseUri ?? Uri.parse('https://generativelanguage.googleapis.com/'),
        ),
        uploadUri = uploadUri,
        interactionsUri = interactionsUri;

  final SubtitleTextTranslator translator;
  final HttpClient Function() _clientFactory;
  final Uri googleBaseUri;
  final Uri? uploadUri;
  final Uri? interactionsUri;
  final Duration requestTimeout;
  final Duration fileActiveTimeout;
  final Duration filePollInterval;
  final Duration maxAudioDuration;
  final Duration sentenceGap;
  final Directory? tempDirectory;

  static const String _model = 'gemini-transcribe-1';

  final LogService _log = LogService.instance;

  Uri get _uploadEndpoint =>
      uploadUri ?? googleBaseUri.resolve('upload/v1beta/files');

  Uri get _interactionsEndpoint =>
      interactionsUri ?? googleBaseUri.resolve('v1beta/interactions');

  Uri _fileEndpoint(String name) => googleBaseUri.resolve(
        name.startsWith('v1beta/') ? name : 'v1beta/$name',
      );

  static Uri _withTrailingSlash(Uri uri) {
    final text = uri.toString();
    return text.endsWith('/') ? uri : Uri.parse('$text/');
  }

  @override
  Future<GeneratedSubtitle?> generate({
    required AudioTrack track,
    required TranscriptionSubtitleSettings settings,
    required Map<String, String> sourceHeaders,
    bool Function()? isAlive,
    void Function(SubtitleGenerationStage)? onStage,
  }) async {
    bool alive() => isAlive == null || isAlive();

    final apiKey = settings.googleApiKey.trim();
    if (apiKey.isEmpty) {
      throw const TranslationSubtitleException('认证失败', message: '未填写 Google API Key');
    }
    if (settings.googleModel != _model) {
      throw const TranslationSubtitleException('配置不完整', message: '未选择有效的转录模型');
    }
    if (!alive()) return null;

    final duration = track.duration;
    if (duration != null && duration > maxAudioDuration) {
      throw TranslationSubtitleException(
        '音频过长',
        message: '音频超过 ${maxAudioDuration.inMinutes} 分钟，'
            '无法进行带时间戳整批转录，请拆分音频后再试',
      );
    }

    onStage?.call(SubtitleGenerationStage.preparingAudio);

    HttpClient? client;
    _PreparedAudio? audio;
    String? remoteName;
    try {
      client = _clientFactory();
      audio = await _prepareAudio(
        track: track,
        headers: sourceHeaders,
        client: client,
        alive: alive,
      );
      if (!alive()) return null;

      final wavMs = audio.mimeType == 'audio/wav'
          ? await _wavDurationMs(audio.file)
          : null;
      if (wavMs != null && wavMs > maxAudioDuration.inMilliseconds) {
        throw TranslationSubtitleException(
          '音频过长',
          message: '音频超过 ${maxAudioDuration.inMinutes} 分钟，'
              '无法进行带时间戳整批转录，请拆分音频后再试',
        );
      }
      _log.captureOutput(
        '[GeminiBatch] 拉取音频: input=${audio.isRemote ? 'url' : 'file'}, '
        'bytes=${audio.length}, mime=${audio.mimeType}',
      );

      if (!alive()) return null;
      onStage?.call(SubtitleGenerationStage.uploadingAudio);
      final remote = await _uploadAudio(
        client: client,
        audio: audio,
        apiKey: apiKey,
      );
      remoteName = remote.name;
      _log.captureOutput('[GeminiBatch] Files ACTIVE: name=${remote.name}');

      final languageCode = _languageCode(settings.sourceLang);
      if (!alive()) return null;
      onStage?.call(SubtitleGenerationStage.transcribing);
      _log.captureOutput(
        '[GeminiBatch] 请求 Interactions: model=models/$_model, '
        'mime=${audio.mimeType}, language=$languageCode',
      );
      final response = await _createInteraction(
        client: client,
        apiKey: apiKey,
        fileUri: remote.uri,
        mimeType: audio.mimeType,
        languageCode: languageCode,
      );
      if (!alive()) return null;

      final words = _extractWords(response);
      _log.captureOutput('[GeminiBatch] 词数=${words.length}');
      if (words.isEmpty) {
        throw const TranslationSubtitleException(
          '解析失败',
          message: '未识别到有效语音内容',
        );
      }
      final lines = _buildLines(words);
      _log.captureOutput('[GeminiBatch] 行数=${lines.length}');
      if (lines.isEmpty) {
        throw const TranslationSubtitleException(
          '解析失败',
          message: '未识别到有效语音内容',
        );
      }

      if (!alive()) return null;
      onStage?.call(SubtitleGenerationStage.translating);
      final translated = await _translateLines(
        lines.map((line) => line.text).toList(growable: false),
        alive,
      );
      if (translated == null) return null;

      final zhLines = <LyricLine>[];
      for (var i = 0; i < lines.length; i++) {
        final text = _cleanText(translated[i]);
        if (!_isValidText(text)) {
          throw const TranslationSubtitleException('翻译失败', message: '翻译服务返回空译文');
        }
        zhLines.add(LyricLine(
          startTime: Duration(milliseconds: lines[i].startMs),
          endTime: Duration(milliseconds: lines[i].endMs),
          text: text,
        ));
      }
      _log.captureOutput('[GeminiBatch] Index 翻译完成: 行数=${zhLines.length}');

      return GeneratedSubtitle(
        content: _buildLrc(zhLines),
        fileName: _buildFileName(track),
        lines: zhLines,
        transcriptionOnly: true,
      );
    } on TranslationSubtitleException {
      if (!alive()) return null;
      rethrow;
    } on TimeoutException {
      throw const TranslationSubtitleException('超时', message: 'Google 转录请求超时');
    } on HandshakeException catch (error) {
      throw TranslationSubtitleException('连接失败', message: _clean(error));
    } on SocketException catch (error) {
      throw TranslationSubtitleException('连接失败', message: _clean(error));
    } on HttpException catch (error) {
      throw TranslationSubtitleException('连接失败', message: _clean(error));
    } catch (error) {
      throw TranslationSubtitleException('服务端错误', message: _clean(error));
    } finally {
      if (client != null && remoteName != null) {
        try {
          await _deleteRemoteFile(client, apiKey, remoteName);
        } catch (_) {
          // 文件清理失败不影响字幕结果。
        }
      }
      if (audio != null && audio.isRemote) {
        try {
          if (await audio.file.exists()) await audio.file.delete();
          if (audio.cleanupDirectory != null &&
              await audio.cleanupDirectory!.exists()) {
            await audio.cleanupDirectory!.delete(recursive: true);
          }
        } catch (_) {
          // 临时文件清理失败不影响字幕结果。
        }
      }
      client?.close(force: true);
    }
  }

  Future<List<String>?> _translateLines(
    List<String> lines,
    bool Function() alive,
  ) async {
    try {
      final translated = await translator.translateLines(lines, isAlive: alive);
      if (!alive()) return null;
      if (translated.length != lines.length) {
        throw const TranslationSubtitleException('翻译失败', message: '译文行数与听写话轮不一致');
      }
      return translated;
    } on TranslationSubtitleException {
      if (!alive()) return null;
      rethrow;
    } catch (error) {
      if (!alive()) return null;
      throw TranslationSubtitleException('翻译失败', message: _clean(error));
    }
  }

  Future<_PreparedAudio> _prepareAudio({
    required AudioTrack track,
    required Map<String, String> headers,
    required HttpClient client,
    required bool Function() alive,
  }) async {
    final source = track.sourcePath?.trim() ?? '';
    if (source.isNotEmpty) {
      final file = File(source);
      if (await file.exists()) {
        final length = await file.length();
        if (length <= 0) {
          throw const TranslationSubtitleException('音频不可用', message: '本地音频文件为空');
        }
        final mime = _mimeFromPath(source) ?? _mimeFromPath(track.title);
        if (mime == null) {
          throw const TranslationSubtitleException(
            '音频不可用',
            message: '不支持的音频格式，仅支持 mp3/flac/m4a/wav/ogg/aac',
          );
        }
        return _PreparedAudio(
          file: file,
          mimeType: mime,
          length: length,
          isRemote: false,
        );
      }
    }

    final urlText = track.url.trim();
    final parsed = Uri.tryParse(urlText);
    if (parsed != null && parsed.isScheme('file')) {
      final path = parsed.toFilePath();
      final file = File(path);
      if (!await file.exists()) {
        throw const TranslationSubtitleException('音频不可用', message: '本地音频文件不存在');
      }
      final length = await file.length();
      if (length <= 0) {
        throw const TranslationSubtitleException('音频不可用', message: '本地音频文件为空');
      }
      final mime = _mimeFromPath(path) ?? _mimeFromPath(track.title);
      if (mime == null) {
        throw const TranslationSubtitleException(
          '音频不可用',
          message: '不支持的音频格式，仅支持 mp3/flac/m4a/wav/ogg/aac',
        );
      }
      return _PreparedAudio(
        file: file,
        mimeType: mime,
        length: length,
        isRemote: false,
      );
    }

    if (urlText.startsWith('http://') || urlText.startsWith('https://')) {
      return _downloadRemoteAudio(
        url: parsed!,
        headers: headers,
        client: client,
        alive: alive,
      );
    }

    throw const TranslationSubtitleException('音频不可用', message: '缺少可读取的音频地址');
  }

  Future<_PreparedAudio> _downloadRemoteAudio({
    required Uri url,
    required Map<String, String> headers,
    required HttpClient client,
    required bool Function() alive,
  }) async {
    if (!alive()) {
      throw const TranslationSubtitleException('音频不可用', message: '已取消');
    }
    final request = await client.getUrl(url).timeout(requestTimeout);
    headers.forEach((key, value) {
      request.headers.set(key, value);
    });
    final response = await request.close().timeout(requestTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      await response.drain<void>();
      throw TranslationSubtitleException(
        '音频不可用',
        statusCode: response.statusCode,
        message: '远程音频下载失败：HTTP ${response.statusCode}',
      );
    }
    final baseDir = tempDirectory ??
        await Directory.systemTemp.createTemp('kikoflu-gemini-batch-');
    if (!await baseDir.exists()) await baseDir.create(recursive: true);
    final ext = _extensionFromPath(url.path) ?? 'bin';
    final file = File('${baseDir.path}/audio_${DateTime.now().microsecondsSinceEpoch}.$ext');
    try {
      final sink = file.openWrite();
      await response.pipe(sink).timeout(requestTimeout);
      final length = await file.length();
      if (length <= 0) {
        throw const TranslationSubtitleException('音频不可用', message: '远程音频下载为空');
      }
      final contentType = response.headers.value(HttpHeaders.contentTypeHeader);
      final mime = _mimeFromContentType(contentType) ??
          _mimeFromPath(url.path) ??
          _mimeFromPath(file.path);
      if (mime == null) {
        throw const TranslationSubtitleException(
          '音频不可用',
          message: '不支持的音频格式，仅支持 mp3/flac/m4a/wav/ogg/aac',
        );
      }
      return _PreparedAudio(
        file: file,
        mimeType: mime,
        length: length,
        isRemote: true,
        cleanupDirectory: tempDirectory == null ? baseDir : null,
      );
    } catch (error) {
      if (await file.exists()) await file.delete();
      if (tempDirectory == null && await baseDir.exists()) {
        await baseDir.delete(recursive: true);
      }
      if (error is TranslationSubtitleException) rethrow;
      throw TranslationSubtitleException('音频不可用', message: _clean(error));
    }
  }

  Future<_RemoteFile> _uploadAudio({
    required HttpClient client,
    required _PreparedAudio audio,
    required String apiKey,
  }) async {
    _log.captureOutput(
      '[GeminiBatch] 上传音频: bytes=${audio.length}, mime=${audio.mimeType}',
    );
    final startRequest =
        await client.postUrl(_uploadEndpoint).timeout(requestTimeout);
    startRequest.headers.set('X-Goog-Upload-Protocol', 'resumable');
    startRequest.headers.set('X-Goog-Upload-Command', 'start');
    startRequest.headers.set(
      'X-Goog-Upload-Header-Content-Length',
      '${audio.length}',
    );
    startRequest.headers.set(
      'X-Goog-Upload-Header-Content-Type',
      audio.mimeType,
    );
    startRequest.headers.set('x-goog-api-key', apiKey);
    startRequest.contentLength = 0;
    final startResponse = await startRequest.close().timeout(requestTimeout);
    final startBody = await _readBody(startResponse, requestTimeout);
    if (startResponse.statusCode < 200 || startResponse.statusCode >= 300) {
      throw _httpError(startResponse.statusCode, startBody);
    }
    final uploadUrl = startResponse.headers.value('x-goog-upload-url');
    if (uploadUrl == null || uploadUrl.isEmpty) {
      throw const TranslationSubtitleException('服务端错误', message: '上传初始化未返回上传地址');
    }

    final uploadRequest = await client
        .postUrl(Uri.parse(uploadUrl))
        .timeout(requestTimeout);
    uploadRequest.headers.set('X-Goog-Upload-Offset', '0');
    uploadRequest.headers.set('X-Goog-Upload-Command', 'upload, finalize');
    uploadRequest.headers.set('x-goog-api-key', apiKey);
    uploadRequest.headers.set(HttpHeaders.contentTypeHeader, audio.mimeType);
    uploadRequest.contentLength = audio.length;
    await uploadRequest.addStream(audio.file.openRead());
    final uploadResponse = await uploadRequest.close().timeout(requestTimeout);
    final uploadBody = await _readBody(uploadResponse, requestTimeout);
    if (uploadResponse.statusCode < 200 || uploadResponse.statusCode >= 300) {
      throw _httpError(uploadResponse.statusCode, uploadBody);
    }
    Map<String, dynamic> decoded;
    try {
      final raw = jsonDecode(uploadBody);
      if (raw is! Map<String, dynamic>) {
        throw const FormatException('not map');
      }
      decoded = raw;
    } catch (_) {
      throw const TranslationSubtitleException('解析失败', message: '上传响应不是有效 JSON');
    }
    final fileMap = decoded['file'] is Map<String, dynamic>
        ? decoded['file'] as Map<String, dynamic>
        : decoded;
    final name = fileMap['name']?.toString() ?? '';
    if (name.isEmpty || name == 'null') {
      throw const TranslationSubtitleException('服务端错误', message: '上传响应缺少文件名称');
    }
    var uri = fileMap['uri']?.toString() ?? '';
    var state = fileMap['state']?.toString() ?? '';
    if (state != 'ACTIVE') {
      try {
        final active = await _waitFileActive(client, apiKey, name);
        state = active.state;
        if (active.uri.isNotEmpty) uri = active.uri;
      } catch (_) {
        try {
          await _deleteRemoteFile(client, apiKey, name);
        } catch (_) {
          // 清理失败不覆盖原始错误。
        }
        rethrow;
      }
    }
    if (uri.isEmpty) uri = _fileEndpoint(name).toString();
    return _RemoteFile(name: name, uri: uri, state: state);
  }

  Future<_RemoteFile> _waitFileActive(
    HttpClient client,
    String apiKey,
    String name,
  ) async {
    final deadline = DateTime.now().add(fileActiveTimeout);
    var lastState = '';
    while (true) {
      final request = await client
          .getUrl(_fileEndpoint(name))
          .timeout(requestTimeout);
      request.headers.set('x-goog-api-key', apiKey);
      final response = await request.close().timeout(requestTimeout);
      final body = await _readBody(response, requestTimeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw _httpError(response.statusCode, body);
      }
      Map<String, dynamic>? decoded;
      try {
        final raw = jsonDecode(body);
        if (raw is Map<String, dynamic>) {
          decoded = raw['file'] is Map<String, dynamic>
              ? raw['file'] as Map<String, dynamic>
              : raw;
        }
      } catch (_) {
        decoded = null;
      }
      if (decoded == null) {
        throw const TranslationSubtitleException('解析失败', message: '文件状态响应不是有效 JSON');
      }
      lastState = decoded['state']?.toString() ?? '';
      if (lastState == 'ACTIVE') {
        return _RemoteFile(
          name: name,
          uri: decoded['uri']?.toString() ?? '',
          state: lastState,
        );
      }
      if (lastState == 'FAILED') {
        throw const TranslationSubtitleException('服务端错误', message: '音频文件处理失败');
      }
      if (DateTime.now().isAfter(deadline)) {
        throw const TranslationSubtitleException('超时', message: '等待音频文件处理超时');
      }
      await Future<void>.delayed(filePollInterval);
    }
  }

  Future<Map<String, dynamic>> _createInteraction({
    required HttpClient client,
    required String apiKey,
    required String fileUri,
    required String mimeType,
    required String languageCode,
  }) async {
    final request = await client
        .postUrl(_interactionsEndpoint)
        .timeout(requestTimeout);
    request.headers.set(HttpHeaders.contentTypeHeader, 'application/json');
    request.headers.set('x-goog-api-key', apiKey);
    request.add(utf8.encode(jsonEncode(<String, dynamic>{
      'model': 'models/$_model',
      'input': <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'audio',
          'uri': fileUri,
          'mime_type': mimeType,
        },
      ],
      'generation_config': <String, dynamic>{
        'transcription_config': <String, dynamic>{
          'language_codes': <String>[languageCode],
          'mode': <String, dynamic>{
            'type': 'verbatim',
            'timestamp_granularities': <String>['word'],
          },
        },
      },
    })));
    final response = await request.close().timeout(requestTimeout);
    final body = await _readBody(response, requestTimeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw _httpError(response.statusCode, body);
    }
    try {
      final raw = jsonDecode(body);
      if (raw is Map<String, dynamic>) {
        final error = raw['error'];
        if (error is Map<String, dynamic>) throw _mapError(error);
        return raw;
      }
    } catch (error) {
      if (error is TranslationSubtitleException) rethrow;
      // fallthrough
    }
    throw const TranslationSubtitleException('解析失败', message: '转录服务返回非 JSON 响应');
  }

  Future<void> _deleteRemoteFile(
    HttpClient client,
    String apiKey,
    String name,
  ) async {
    final request =
        await client.deleteUrl(_fileEndpoint(name)).timeout(requestTimeout);
    request.headers.set('x-goog-api-key', apiKey);
    final response = await request.close().timeout(requestTimeout);
    await response.drain<void>();
  }

  static Future<String> _readBody(
    HttpClientResponse response,
    Duration timeout,
  ) {
    return utf8.decoder.bind(response).join().timeout(timeout);
  }

  TranslationSubtitleException _httpError(int status, String body) {
    var detail = body.trim();
    var apiStatus = '';
    try {
      final decoded = jsonDecode(detail);
      if (decoded is Map) {
        final error = decoded['error'];
        if (error is Map) {
          apiStatus = error['status']?.toString() ?? '';
          detail = error['message']?.toString() ?? detail;
        } else if (decoded['message'] != null) {
          detail = decoded['message'].toString();
        }
      }
    } catch (_) {
      // 非 JSON 响应保留原文。
    }
    final blob = '$status $apiStatus $detail';
    if (status == 401 ||
        status == 403 ||
        blob.contains('API_KEY_INVALID') ||
        blob.contains('UNAUTHENTICATED') ||
        blob.contains('PERMISSION_DENIED')) {
      return TranslationSubtitleException(
        '认证失败',
        statusCode: status,
        message: 'API Key 无效或无权限',
      );
    }
    if (status == 429 ||
        blob.contains('RESOURCE_EXHAUSTED') ||
        blob.contains('quota')) {
      return TranslationSubtitleException(
        '额度不足',
        statusCode: status,
        message: '调用额度不足，请稍后再试',
      );
    }
    final clean = _truncate(_cleanText(detail));
    return TranslationSubtitleException(
      '服务端错误',
      statusCode: status,
      message: clean.isEmpty ? 'HTTP $status' : 'HTTP $status：$clean',
    );
  }

  TranslationSubtitleException _mapError(Map<String, dynamic> error) {
    final status = error['status']?.toString() ?? '';
    final message = _cleanText(error['message']?.toString() ?? error.toString());
    final code = error['code']?.toString() ?? '';
    final blob = '$status $code $message';
    if (blob.contains('API_KEY_INVALID') ||
        blob.contains('UNAUTHENTICATED') ||
        blob.contains('PERMISSION_DENIED') ||
        status == '401' ||
        status == '403') {
      return const TranslationSubtitleException('认证失败', message: 'API Key 无效或无权限');
    }
    if (blob.contains('RESOURCE_EXHAUSTED') ||
        blob.contains('429') ||
        blob.contains('quota')) {
      return const TranslationSubtitleException('额度不足', message: '调用额度不足，请稍后再试');
    }
    return TranslationSubtitleException('服务端错误', message: _truncate(message));
  }

  static List<_WordInfo> _extractWords(Map<String, dynamic> response) {
    final steps = response['steps'];
    if (steps is! List) return const <_WordInfo>[];
    final words = <_WordInfo>[];
    for (final step in steps) {
      if (step is! Map) continue;
      final type = step['type']?.toString();
      if (type != null && type != 'model_output') continue;
      final content = step['content'];
      if (content is! List) continue;
      for (final item in content) {
        if (item is! Map) continue;
        if (item['type']?.toString() != 'text') continue;
        final sourceText = item['text']?.toString() ?? '';
        final annotations = item['annotations'];
        if (annotations is! List) continue;
        var previousEndIndex = 0;
        for (final annotation in annotations) {
          if (annotation is! Map) continue;
          if (annotation['type']?.toString() != 'word_info') continue;
          final text = annotation['text']?.toString() ?? '';
          final startMs = _parseTimestampMs(
            annotation['start_offset'] ??
                annotation['startOffset'] ??
                annotation['start'],
          );
          final endMs = _parseTimestampMs(
            annotation['end_offset'] ??
                annotation['endOffset'] ??
                annotation['end'],
          );
          if (text.isEmpty || startMs == null || endMs == null) continue;
          final startIndex = _parseInt(annotation['start_index'] ?? annotation['startIndex']);
          final endIndex = _parseInt(annotation['end_index'] ?? annotation['endIndex']);
          var prefix = '';
          if (startIndex != null &&
              startIndex >= 0 &&
              startIndex <= sourceText.length &&
              startIndex >= previousEndIndex) {
            if (previousEndIndex >= 0 && previousEndIndex <= startIndex) {
              prefix = sourceText.substring(previousEndIndex, startIndex);
            }
          }
          if (endIndex != null && endIndex >= 0 && endIndex <= sourceText.length) {
            previousEndIndex = endIndex;
          } else if (startIndex != null) {
            previousEndIndex = startIndex + text.length;
          }
          words.add(_WordInfo(
            text: text,
            startMs: startMs,
            endMs: endMs < startMs ? startMs : endMs,
            prefix: prefix,
          ));
        }
      }
    }
    return words;
  }

  List<_BatchLine> _buildLines(List<_WordInfo> words) {
    final lines = <_BatchLine>[];
    final buffer = StringBuffer();
    int? lineStart;
    int? lineEnd;
    String lastText = '';
    bool hasWord = false;

    void flush() {
      final text = buffer.toString().trim();
      if (text.isNotEmpty && lineStart != null && lineEnd != null) {
        lines.add(_BatchLine(startMs: lineStart!, endMs: lineEnd!, text: text));
      }
      buffer.clear();
      lineStart = null;
      lineEnd = null;
      lastText = '';
      hasWord = false;
    }

    final sentenceEnd = RegExp(r'[。！？!?][」』"’”)\]]*$');
    for (final word in words) {
      if (hasWord &&
          lineEnd != null &&
          word.startMs - lineEnd! >= sentenceGap.inMilliseconds) {
        flush();
      }
      if (!hasWord) lineStart = word.startMs;
      if (word.prefix.isNotEmpty && hasWord) {
        buffer.write(word.prefix);
      } else if (word.prefix.trim().isNotEmpty) {
        buffer.write(word.prefix.trimLeft());
      } else if (hasWord && _needsJoinSpace(lastText, word.text)) {
        buffer.write(' ');
      }
      buffer.write(word.text);
      lineEnd = word.endMs;
      lastText = word.text;
      hasWord = true;
      if (sentenceEnd.hasMatch(word.text.trim())) flush();
    }
    flush();
    return lines;
  }

  static int? _parseTimestampMs(Object? raw) {
    if (raw == null) return null;
    if (raw is num) return (raw.toDouble() * 1000).round();
    final text = raw.toString().trim();
    if (text.isEmpty) return null;
    final match = RegExp(r'-?[0-9]+(?:\.[0-9]+)?').firstMatch(text);
    if (match == null) return null;
    final seconds = double.tryParse(match.group(0)!) ?? 0;
    if (text.endsWith('ms')) return seconds.round();
    return (seconds * 1000).round();
  }

  static int? _parseInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num) return raw.toInt();
    return int.tryParse(raw?.toString() ?? '');
  }

  static String _languageCode(String sourceLang) {
    final lang = sourceLang.trim().toLowerCase();
    if (lang.contains('-')) {
      final parts = lang.split('-');
      if (parts.length == 2) {
        return '${parts[0]}-${parts[1].toUpperCase()}';
      }
      return lang;
    }
    switch (lang) {
      case 'ja':
        return 'ja-JP';
      case 'en':
        return 'en-US';
      case 'ko':
        return 'ko-KR';
      case 'zh':
      case 'zh-cn':
        return 'zh-CN';
      default:
        return lang.isEmpty ? 'ja-JP' : lang;
    }
  }

  static String? _extensionFromPath(String path) {
    final clean = path.split('?').first.split('#').first;
    final segment = clean.split('/').last;
    final dot = segment.lastIndexOf('.');
    if (dot <= 0 || dot == segment.length - 1) return null;
    return segment.substring(dot + 1).toLowerCase();
  }

  static String? _mimeFromPath(String? path) {
    if (path == null || path.isEmpty) return null;
    final ext = _extensionFromPath(path);
    if (ext == null) return null;
    switch (ext) {
      case 'mp3':
        return 'audio/mpeg';
      case 'flac':
        return 'audio/flac';
      case 'm4a':
        return 'audio/mp4';
      case 'wav':
        return 'audio/wav';
      case 'ogg':
        return 'audio/ogg';
      case 'aac':
        return 'audio/aac';
      default:
        return null;
    }
  }

  static String? _mimeFromContentType(String? contentType) {
    if (contentType == null) return null;
    final base = contentType.split(';').first.trim().toLowerCase();
    switch (base) {
      case 'audio/mpeg':
      case 'audio/mp3':
        return 'audio/mpeg';
      case 'audio/flac':
      case 'audio/x-flac':
        return 'audio/flac';
      case 'audio/mp4':
      case 'audio/x-m4a':
      case 'audio/m4a':
        return 'audio/mp4';
      case 'audio/wav':
      case 'audio/x-wav':
      case 'audio/wave':
        return 'audio/wav';
      case 'audio/ogg':
      case 'application/ogg':
        return 'audio/ogg';
      case 'audio/aac':
      case 'audio/x-aac':
        return 'audio/aac';
      default:
        return base.startsWith('audio/') ? base : null;
    }
  }

  static Future<int?> _wavDurationMs(File file) async {
    try {
      final raf = await file.open();
      try {
        final header = await raf.read(64 * 1024);
        if (header.length < 44) return null;
        if (String.fromCharCodes(header.take(4)) != 'RIFF') return null;
        int? byteRate;
        int? dataSize;
        var offset = 12;
        while (offset + 8 <= header.length) {
          final id = String.fromCharCodes(header.sublist(offset, offset + 4));
          final size = _leUint32(header, offset + 4);
          if (id == 'fmt ' && offset + 8 + 16 <= header.length) {
            byteRate = _leUint32(header, offset + 16);
          } else if (id == 'data') {
            dataSize = size;
            break;
          }
          offset += 8 + size + (size.isOdd ? 1 : 0);
        }
        if (byteRate == null || byteRate <= 0) return null;
        final total = await file.length();
        final bytes = (dataSize == null || dataSize == 0 || dataSize > total)
            ? total
            : dataSize;
        return ((bytes / byteRate) * 1000).round();
      } finally {
        await raf.close();
      }
    } catch (_) {
      return null;
    }
  }

  static int _leUint32(Uint8List bytes, int offset) {
    if (offset + 4 > bytes.length) return 0;
    return bytes[offset] |
        (bytes[offset + 1] << 8) |
        (bytes[offset + 2] << 16) |
        (bytes[offset + 3] << 24);
  }

  static bool _needsJoinSpace(String left, String right) {
    if (left.isEmpty || right.isEmpty) return false;
    final l = left.codeUnitAt(left.length - 1);
    final r = right.codeUnitAt(0);
    if (_isWhitespaceCode(l) || _isWhitespaceCode(r)) return false;
    if (_isCjk(l) || _isCjk(r)) return false;
    return true;
  }

  static bool _isWhitespaceCode(int c) =>
      c == 0x20 || c == 0xA0 || c == 0x3000;

  static bool _isCjk(int code) {
    return (code >= 0x2E80 && code <= 0x9FFF) ||
        (code >= 0xF900 && code <= 0xFAFF) ||
        (code >= 0xFF00 && code <= 0xFFEF) ||
        (code >= 0xAC00 && code <= 0xD7AF);
  }

  static bool _isValidText(String text) {
    final cleaned = text.trim();
    if (cleaned.isEmpty || cleaned == '♪ - ♪') return false;
    final meaningful = cleaned.replaceAll(
      RegExp(r'[\s\p{P}\p{S}]', unicode: true),
      '',
    );
    return meaningful.isNotEmpty;
  }

  static String _cleanText(String text) =>
      text.replaceAll(RegExp(r'\s+'), ' ').trim();

  static String _truncate(String text) =>
      text.length > 300 ? '${text.substring(0, 300)}…' : text;

  static String _buildLrc(List<LyricLine> lines) {
    final buffer = StringBuffer();
    for (final line in lines) {
      buffer.writeln(_formatLrcTime(line.startTime) + _cleanText(line.text));
    }
    return buffer.toString().trim();
  }

  static String _formatLrcTime(Duration d) {
    final minutes = d.inMinutes;
    final seconds = d.inSeconds % 60;
    final centis = (d.inMilliseconds % 1000) ~/ 10;
    final mm = minutes.toString().padLeft(2, '0');
    final ss = seconds.toString().padLeft(2, '0');
    final cc = centis.toString().padLeft(2, '0');
    return '[$mm:$ss.$cc]';
  }

  static String _buildFileName(AudioTrack track) {
    final source = track.sourcePath?.trim();
    String? base;
    if (source != null && source.isNotEmpty) {
      base = source.split('/').last;
    } else {
      base = track.title.trim();
    }
    if (base.isEmpty) base = 'audio';
    final dot = base.lastIndexOf('.');
    if (dot > 0) base = base.substring(0, dot);
    return '$base.lrc';
  }

  String _clean(Object error) {
    final text = error.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    final masked = text.replaceAll(RegExp(r'key=[^\s&]+'), 'key=***');
    final noUrlKey = masked.replaceAll(RegExp(r'([?&]key=)[^&\s]+'), r'$1***');
    return _truncate(noUrlKey);
  }
}

/// 生产 Provider：整批上传转录 + App 内 Index 翻译。
final indexTranslateServiceProvider = Provider<SubtitleTextTranslator>((ref) {
  return IndexTranslateService();
});

final geminiTranscriptionServiceProvider =
    Provider<TranslationSubtitleServiceBase>((ref) {
  return GeminiBatchTranscriptionService(
    translator: ref.watch(indexTranslateServiceProvider),
  );
});
