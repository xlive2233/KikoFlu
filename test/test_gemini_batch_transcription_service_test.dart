import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/log_service.dart';
import 'package:kikoeru_flutter/src/services/transcription/gemini_batch_transcription_service.dart';
import 'package:kikoeru_flutter/src/services/transcription/index_translate_service.dart';
import 'package:kikoeru_flutter/src/services/translation_subtitle/translation_subtitle_service.dart';

class FakeTranslator implements SubtitleTextTranslator {
  FakeTranslator({Map<String, String>? mapping, this.error})
    : mapping = mapping ?? const <String, String>{};

  final Map<String, String> mapping;
  final Object? error;
  final List<List<String>> calls = <List<String>>[];

  @override
  Future<List<String>> translateLines(
    List<String> lines, {
    bool Function()? isAlive,
  }) async {
    calls.add(List<String>.from(lines));
    if (error != null) throw error!;
    return lines.map((line) => mapping[line] ?? '中文：$line').toList();
  }
}

class FakeGeminiServer {
  HttpServer? _server;
  String base = '';

  int startCount = 0;
  int uploadCount = 0;
  int fileGetCount = 0;
  int deleteCount = 0;
  int interactionCount = 0;
  int sourceCount = 0;

  int startStatus = 200;
  int interactionStatus = 200;
  Map<String, dynamic>? interactionError;
  int sourceStatus = 200;
  int activeAfterPolls = 2;
  Duration interactionDelay = Duration.zero;
  Map<String, dynamic> interactionResponse = _wordResponse();
  List<int> sourceBytes = List<int>.generate(32, (i) => i);

  Map<String, String> startHeaders = {};
  Map<String, String> uploadHeaders = {};
  List<int> uploadBody = [];
  Map<String, String> interactionHeaders = {};
  Map<String, dynamic> interactionBody = {};
  Map<String, String> sourceRequestHeaders = {};

  Future<void> start() async {
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${_server!.port}';
    _server!.listen(_handle);
  }

  Future<void> close() async => _server?.close(force: true);

  Future<void> _handle(HttpRequest req) async {
    final path = req.uri.path;
    try {
      if (path == '/upload/v1beta/files' && req.method == 'POST') {
        startCount++;
        startHeaders = _headers(req);
        final body = await _readBytes(req);
        expect(body, isEmpty);
        if (startStatus != 200) {
          req.response.statusCode = startStatus;
          req.response.write(
            jsonEncode({
              'error': {'status': 'UNAUTHENTICATED', 'message': 'bad key'},
            }),
          );
          await req.response.close();
          return;
        }
        req.response.statusCode = 200;
        req.response.headers.set('x-goog-upload-url', '$base/upload-session/1');
        await req.response.close();
        return;
      }
      if (path == '/upload-session/1' && req.method == 'POST') {
        uploadCount++;
        uploadHeaders = _headers(req);
        uploadBody = await _readBytes(req);
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'file': {'name': 'files/testfile', 'state': 'PROCESSING'},
          }),
        );
        await req.response.close();
        return;
      }
      if (path == '/v1beta/files/testfile' && req.method == 'GET') {
        fileGetCount++;
        final active = fileGetCount >= activeAfterPolls;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'name': 'files/testfile',
            'state': active ? 'ACTIVE' : 'PROCESSING',
            if (active)
              'uri':
                  'https://generativelanguage.googleapis.com/v1beta/files/testfile',
          }),
        );
        await req.response.close();
        return;
      }
      if (path == '/v1beta/files/testfile' && req.method == 'DELETE') {
        deleteCount++;
        req.response.statusCode = 204;
        await req.response.close();
        return;
      }
      if (path == '/v1beta/interactions' && req.method == 'POST') {
        interactionCount++;
        interactionHeaders = _headers(req);
        final raw = await utf8.decoder.bind(req).join();
        interactionBody = jsonDecode(raw) as Map<String, dynamic>;
        if (interactionDelay > Duration.zero) {
          await Future<void>.delayed(interactionDelay);
        }
        req.response.statusCode = interactionStatus;
        req.response.headers.contentType = ContentType.json;
        if (interactionStatus != 200) {
          req.response.write(
            jsonEncode(
              interactionError ??
                  {
                    'error': {
                      'status': 'RESOURCE_EXHAUSTED',
                      'message': 'quota exceeded',
                    },
                  },
            ),
          );
        } else {
          req.response.write(jsonEncode(interactionResponse));
        }
        await req.response.close();
        return;
      }
      if (path == '/source/sample.mp3' && req.method == 'GET') {
        sourceCount++;
        sourceRequestHeaders = _headers(req);
        req.response.statusCode = sourceStatus;
        if (sourceStatus == 200) {
          req.response.headers.contentType = ContentType('audio', 'mpeg');
          req.response.add(sourceBytes);
        }
        await req.response.close();
        return;
      }
      req.response.statusCode = 404;
      req.response.write('not found: $path');
      await req.response.close();
    } catch (error, stack) {
      req.response.statusCode = 500;
      req.response.write('$error $stack');
      await req.response.close();
    }
  }

  static Map<String, String> _headers(HttpRequest req) {
    final result = <String, String>{};
    req.headers.forEach((name, values) {
      result[name.toLowerCase()] = values.join(',');
    });
    return result;
  }

  static Future<List<int>> _readBytes(HttpRequest req) async {
    final chunks = <int>[];
    await for (final chunk in req) {
      chunks.addAll(chunk);
    }
    return chunks;
  }
}

Map<String, dynamic> _wordResponse() {
  Map<String, dynamic> word(String text, double start, double end) => {
    'type': 'word_info',
    'text': text,
    'start_offset': '${start.toStringAsFixed(3)}s',
    'end_offset': '${end.toStringAsFixed(3)}s',
  };
  return {
    'steps': [
      {
        'type': 'model_output',
        'content': [
          {
            'type': 'text',
            'text': '木村さんは私に写真を見せてくれました。今日はいい天気です！明日も？',
            'annotations': [
              word('木村', 0.0, 0.3),
              word('さん', 0.3, 0.6),
              word('は', 0.6, 0.7),
              word('私', 0.7, 0.9),
              word('に', 0.9, 1.0),
              word('写真', 1.0, 1.3),
              word('を', 1.3, 1.4),
              word('見せて', 1.4, 1.8),
              word('くれました', 1.8, 2.4),
              word('。', 2.4, 2.5),
              word('今日', 3.7, 4.0),
              word('は', 4.0, 4.1),
              word('いい', 4.1, 4.4),
              word('天気', 4.4, 4.7),
              word('です', 4.7, 5.0),
              word('！', 5.0, 5.1),
              word('明日', 5.1, 5.4),
              word('も', 5.4, 5.5),
              word('？', 5.5, 5.6),
            ],
          },
        ],
      },
    ],
    'usage': {'total_tokens': 153},
  };
}

TranscriptionSubtitleSettings _settings({
  String model = 'gemini-transcribe-1',
  String sourceLang = 'ja',
}) => TranscriptionSubtitleSettings(
  source: TranscriptionSubtitleSource.googleLive,
  googleApiKey: 'secret-key',
  googleModel: model,
  sourceLang: sourceLang,
);

AudioTrack _localTrack(Directory dir, {Duration? duration}) {
  final file = File('${dir.path}/sample.wav');
  file.writeAsBytesSync(List<int>.generate(64, (i) => i));
  return AudioTrack(
    id: 'local',
    title: 'sample.wav',
    url: 'file://${file.path}',
    hash: 'h1',
    workId: 1,
    sourcePath: file.path,
    duration: duration ?? const Duration(seconds: 6),
  );
}

AudioTrack _remoteTrack(String base) => AudioTrack(
  id: 'remote',
  title: 'sample.mp3',
  url: '$base/source/sample.mp3',
  hash: 'h2',
  workId: 2,
  sourcePath: '/path/does/not/exist/sample.mp3',
  duration: const Duration(seconds: 6),
);

GeminiBatchTranscriptionService _service(
  FakeGeminiServer server, {
  FakeTranslator? translator,
  Duration? fileActiveTimeout,
  Duration pollInterval = const Duration(milliseconds: 5),
  Duration requestTimeout = const Duration(seconds: 3),
  Directory? tempDirectory,
}) {
  return GeminiBatchTranscriptionService(
    translator: translator ?? FakeTranslator(),
    googleBaseUri: Uri.parse('${server.base}/'),
    uploadUri: Uri.parse('${server.base}/upload/v1beta/files'),
    interactionsUri: Uri.parse('${server.base}/v1beta/interactions'),
    fileActiveTimeout: fileActiveTimeout ?? const Duration(seconds: 2),
    filePollInterval: pollInterval,
    requestTimeout: requestTimeout,
    tempDirectory: tempDirectory,
  );
}

Future<TranslationSubtitleException> _expectError(
  Future<GeneratedSubtitle?> future,
) async {
  try {
    await future;
    fail('expected TranslationSubtitleException');
  } on TranslationSubtitleException catch (error) {
    return error;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late FakeGeminiServer server;
  late Directory tempDir;

  setUp(() async {
    server = FakeGeminiServer();
    await server.start();
    tempDir = await Directory.systemTemp.createTemp('kiko-batch-test-');
  });

  tearDown(() async {
    await server.close();
    if (await tempDir.exists()) await tempDir.delete(recursive: true);
  });

  test('本地音频整批上传、word_info 断句、时间轴与 Index 中文纯字幕', () async {
    final logStart = LogService.instance.logs.length;
    final translator = FakeTranslator(
      mapping: {
        '木村さんは私に写真を見せてくれました。': '木村先生给我看了照片。',
        '今日はいい天気です！': '今天天气真好！',
        '明日も？': '明天也去吗？',
      },
    );
    final service = _service(server, translator: translator);
    final stages = <SubtitleGenerationStage>[];
    final subtitle = await service.generate(
      track: _localTrack(tempDir),
      settings: _settings(),
      sourceHeaders: const {},
      onStage: stages.add,
    );
    expect(stages, <SubtitleGenerationStage>[
      SubtitleGenerationStage.preparingAudio,
      SubtitleGenerationStage.uploadingAudio,
      SubtitleGenerationStage.transcribing,
      SubtitleGenerationStage.translating,
    ]);
    expect(subtitle, isNotNull);
    expect(subtitle!.transcriptionOnly, isTrue);
    expect(subtitle.fileName, 'sample.lrc');
    expect(subtitle.lines.map((l) => l.text).toList(), [
      '木村先生给我看了照片。',
      '今天天气真好！',
      '明天也去吗？',
    ]);
    expect(subtitle.lines[0].startTime.inMilliseconds, 0);
    expect(subtitle.lines[0].endTime.inMilliseconds, 2500);
    expect(subtitle.lines[1].startTime.inMilliseconds, 3700);
    expect(subtitle.lines[1].endTime.inMilliseconds, 5100);
    expect(subtitle.lines[2].startTime.inMilliseconds, 5100);
    expect(subtitle.lines[2].endTime.inMilliseconds, 5600);
    expect(
      subtitle.content,
      '[00:00.00]木村先生给我看了照片。\n[00:03.70]今天天气真好！\n[00:05.10]明天也去吗？',
    );
    expect(translator.calls.single.length, 3);

    expect(server.startCount, 1);
    expect(server.startHeaders['x-goog-upload-protocol'], 'resumable');
    expect(server.startHeaders['x-goog-upload-command'], 'start');
    expect(server.startHeaders['x-goog-upload-header-content-length'], '64');
    expect(
      server.startHeaders['x-goog-upload-header-content-type'],
      'audio/wav',
    );
    expect(server.startHeaders['x-goog-api-key'], 'secret-key');
    expect(server.uploadCount, 1);
    expect(server.uploadHeaders['x-goog-upload-offset'], '0');
    expect(server.uploadHeaders['x-goog-upload-command'], 'upload, finalize');
    expect(server.uploadBody.length, 64);
    expect(server.fileGetCount, greaterThanOrEqualTo(2));
    expect(server.interactionCount, 1);
    expect(server.interactionHeaders['x-goog-api-key'], 'secret-key');
    expect(server.interactionBody['model'], 'models/gemini-transcribe-1');
    final input = (server.interactionBody['input'] as List).single as Map;
    expect(input['type'], 'audio');
    expect(input['mime_type'], 'audio/wav');
    expect(
      input['uri'],
      'https://generativelanguage.googleapis.com/v1beta/files/testfile',
    );
    final config =
        (server.interactionBody['generation_config']
                as Map)['transcription_config']
            as Map;
    expect(config['language_codes'], ['ja-JP']);
    expect((config['mode'] as Map)['type'], 'verbatim');
    expect((config['mode'] as Map)['timestamp_granularities'], ['word']);
    expect(server.deleteCount, 1);

    final logs = LogService.instance.logs
        .skip(logStart)
        .map((e) => e.message)
        .join('\n');
    expect(logs, contains('拉取音频'));
    expect(logs, contains('上传音频'));
    expect(logs, contains('Files ACTIVE'));
    expect(logs, contains('请求 Interactions'));
    expect(logs, contains('词数=19'));
    expect(logs, contains('行数=3'));
    expect(logs, contains('Index 翻译完成'));
    expect(logs, isNot(contains('secret-key')));
    expect(logs, isNot(contains('木村')));
    expect(File('${tempDir.path}/sample.wav').existsSync(), isTrue);
  });

  test('远程音频流式下载到临时文件、按 Content-Type/扩展名上传并清理', () async {
    final translator = FakeTranslator(
      mapping: {
        '木村さんは私に写真を見せてくれました。': '木村先生给我看了照片。',
        '今日はいい天気です！': '今天天气真好！',
        '明日も？': '明天也去吗？',
      },
    );
    final service = _service(
      server,
      translator: translator,
      tempDirectory: tempDir,
    );
    final subtitle = await service.generate(
      track: _remoteTrack(server.base),
      settings: _settings(),
      sourceHeaders: const {'Authorization': 'Bearer source-token'},
    );
    expect(subtitle, isNotNull);
    expect(server.sourceCount, 1);
    expect(server.sourceRequestHeaders['authorization'], 'Bearer source-token');
    expect(
      server.startHeaders['x-goog-upload-header-content-type'],
      'audio/mpeg',
    );
    final input = (server.interactionBody['input'] as List).single as Map;
    expect(input['mime_type'], 'audio/mpeg');
    expect(server.deleteCount, 1);
    expect(tempDir.listSync(), isEmpty);
    final logs = LogService.instance.logs.map((e) => e.message).join('\n');
    expect(logs, isNot(contains('source-token')));
    expect(logs, isNot(contains('secret-key')));
  });

  test('错误映射：认证失败、额度不足、解析失败、超时与翻译失败', () async {
    final local = _localTrack(tempDir);
    // 认证失败
    server.startStatus = 401;
    var error = await _expectError(
      _service(
        server,
      ).generate(track: local, settings: _settings(), sourceHeaders: const {}),
    );
    expect(error.reason, '认证失败');
    server.startStatus = 200;

    // 额度不足（上传成功后交互返回 429）
    server.interactionStatus = 429;
    error = await _expectError(
      _service(
        server,
      ).generate(track: local, settings: _settings(), sourceHeaders: const {}),
    );
    expect(error.reason, '额度不足');
    expect(server.deleteCount, greaterThanOrEqualTo(1));
    server.interactionStatus = 200;

    // 无 word_info -> 解析失败且清理文件
    final original = server.interactionResponse;
    server.interactionResponse = {'steps': <Map<String, dynamic>>[]};
    error = await _expectError(
      _service(
        server,
      ).generate(track: local, settings: _settings(), sourceHeaders: const {}),
    );
    expect(error.reason, '解析失败');
    server.interactionResponse = original;

    // ACTIVE 轮询超时
    server.activeAfterPolls = 9999;
    error = await _expectError(
      _service(
        server,
        fileActiveTimeout: const Duration(milliseconds: 30),
      ).generate(track: local, settings: _settings(), sourceHeaders: const {}),
    );
    expect(error.reason, '超时');
    server.activeAfterPolls = 2;

    // Index 翻译失败，不静默返回日语原文
    error = await _expectError(
      _service(
        server,
        translator: FakeTranslator(
          error: const TranslationSubtitleException(
            '翻译失败',
            message: 'HTTP 500',
          ),
        ),
      ).generate(track: local, settings: _settings(), sourceHeaders: const {}),
    );
    expect(error.reason, '翻译失败');
  });

  test('超过 25 分钟的音频不再前端拦截，正常上传并转录', () async {
    final beforeStart = server.startCount;
    final beforeUpload = server.uploadCount;
    final beforeInteraction = server.interactionCount;
    final subtitle = await _service(server).generate(
      track: _localTrack(tempDir, duration: const Duration(minutes: 26)),
      settings: _settings(),
      sourceHeaders: const {},
    );
    expect(subtitle, isNotNull);
    expect(subtitle!.lines, isNotEmpty);
    expect(server.startCount, beforeStart + 1);
    expect(server.uploadCount, beforeUpload + 1);
    expect(server.interactionCount, beforeInteraction + 1);
  });

  test('超过服务端时长限制时透传服务端错误', () async {
    server.interactionStatus = 400;
    server.interactionError = {
      'error': {
        'status': 'INVALID_ARGUMENT',
        'message': 'Audio exceeds maximum duration of 8 hours.',
      },
    };
    final beforeInteraction = server.interactionCount;
    final error = await _expectError(
      _service(server).generate(
        track: _localTrack(tempDir, duration: const Duration(hours: 9)),
        settings: _settings(),
        sourceHeaders: const {},
      ),
    );
    expect(error.reason, '服务端错误');
    expect(error.message, contains('8 hours'));
    expect(server.interactionCount, beforeInteraction + 1);
    server.interactionStatus = 200;
    server.interactionError = null;
  });

  test('远程音频下载失败映射为音频不可用', () async {
    server.sourceStatus = 404;
    final error = await _expectError(
      _service(server).generate(
        track: _remoteTrack(server.base),
        settings: _settings(),
        sourceHeaders: const {},
      ),
    );
    expect(error.reason, '音频不可用');
    expect(server.uploadCount, 0);
  });
}
