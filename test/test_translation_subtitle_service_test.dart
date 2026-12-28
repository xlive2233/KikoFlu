import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/models/audio_track.dart';
import 'package:kikoeru_flutter/src/providers/transcription_subtitle_settings_provider.dart';
import 'package:kikoeru_flutter/src/services/translation_subtitle/translation_subtitle_http.dart';
import 'package:kikoeru_flutter/src/services/translation_subtitle/translation_subtitle_service.dart';

class FakeHttpClient implements TranscriptionHttpClient {
  FakeHttpClient(this.responses);

  final List<TranscriptionHttpResponse> responses;
  final List<TranscriptionHttpRequest> requests = <TranscriptionHttpRequest>[];

  @override
  Future<TranscriptionHttpResponse> send(TranscriptionHttpRequest request) async {
    requests.add(request);
    return responses.removeAt(0);
  }
}

TranscriptionHttpResponse _jsonResponse(int status, Map<String, dynamic> body) {
  return TranscriptionHttpResponse(
    statusCode: status,
    bodyBytes: Uint8List.fromList(utf8.encode(jsonEncode(body))),
  );
}

AudioTrack _track() => const AudioTrack(
      id: 'track-1',
      title: 'song.mp3',
      url: 'https://media.example.com/song.mp3',
      workId: 42,
      hash: 'hash-1',
      sourcePath: 'Disc/song.mp3',
    );

TranscriptionSubtitleSettings _settings() => const TranscriptionSubtitleSettings(
      enabled: true,
      baseUrl: 'http://transl.example:2370',
      username: 'demo-user',
      password: 'demo-password',
      sourceLang: 'ja',
      targetLang: 'zh-cn',
    );

TranscriptionSubtitleSettings _prefixSettings() => TranscriptionSubtitleSettings(
      enabled: true,
      baseUrl: 'https://example.test/kikoeta/',
      username: 'demo-user',
      password: 'demo-password',
      sourceLang: 'ja',
      targetLang: 'zh-cn',
    );

Map<String, String> _sourceHeaders() => const <String, String>{
      'Authorization': 'Bearer demo-token',
      'Cookie': 'demo-cookie=1',
    };

const String _srt = '''
1
00:00:01,000 --> 00:00:04,000
第一句

2
00:00:05,000 --> 00:00:08,000
第二句
''';

void main() {
  test('提交任务→轮询完成→下载 SRT→解析字幕，并构造 Basic Auth 与请求体', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[
      _jsonResponse(201, const <String, dynamic>{'job_id': 'job-1'}),
      _jsonResponse(200, const <String, dynamic>{'status': 'running'}),
      _jsonResponse(200, const <String, dynamic>{
        'status': 'completed',
        'results': [
          <String, dynamic>{
            'status': 'done',
            'download_urls': ['/api/v1/jobs/job-1/files/0'],
          },
        ],
      }),
      TranscriptionHttpResponse(
        statusCode: 200,
        bodyBytes: Uint8List.fromList(utf8.encode(_srt)),
      ),
    ]);
    final service = TranslationSubtitleService(client: client);

    final subtitle = await service.generate(
      track: _track(),
      settings: _settings(),
      sourceHeaders: _sourceHeaders(),
    );

    expect(subtitle, isNotNull);
    expect(subtitle!.lines.length, 2);
    expect(subtitle.lines.first.text, '第一句');
    expect(subtitle.lines.last.text, '第二句');
    expect(subtitle.lines.first.startTime, const Duration(seconds: 1));
    expect(subtitle.lines.last.endTime, const Duration(seconds: 8));

    expect(client.requests.first.method, 'POST');
    expect(client.requests.first.uri.toString(), 'http://transl.example:2370/api/v1/jobs');
    expect(client.requests.first.uri.path, '/api/v1/jobs');
    final authHeader = client.requests.first.headers['Authorization']!;
    final decoded = utf8.decode(base64Decode(authHeader.split(' ').last));
    expect(decoded, 'demo-user:demo-password');

    final body = client.requests.first.body as Map<String, dynamic>;
    final file = (body['files'] as List<dynamic>).first as Map<String, dynamic>;
    expect(file['url'], _track().url);
    expect(file['headers'], _sourceHeaders());
    expect(body['settings']['source_lang'], 'ja');
    expect(body['settings']['target_lang'], 'zh-cn');
    expect(body['settings']['output']['preset'], 'bilingual_lrc');
    expect(body['flags']['enable_correct'], false);
    expect(body['flags']['enable_translate'], true);
    expect(body['cache']['work_id'], '42');
    expect(body['cache']['track_paths'], ['Disc/song.mp3']);
  });

  test('带路径前缀的服务地址保留前缀，提交、轮询与下载 URL 正确', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[
      _jsonResponse(201, const <String, dynamic>{'job_id': 'job-1'}),
      _jsonResponse(200, const <String, dynamic>{'status': 'running'}),
      _jsonResponse(200, const <String, dynamic>{
        'status': 'completed',
        'results': [
          <String, dynamic>{
            'status': 'done',
            'download_urls': ['/kikoeta/api/v1/jobs/job-1/files/0'],
          },
        ],
      }),
      TranscriptionHttpResponse(
        statusCode: 200,
        bodyBytes: Uint8List.fromList(utf8.encode(_srt)),
      ),
    ]);
    final service = TranslationSubtitleService(client: client);

    final subtitle = await service.generate(
      track: _track(),
      settings: _prefixSettings(),
      sourceHeaders: _sourceHeaders(),
    );

    expect(subtitle, isNotNull);
    expect(client.requests[0].uri.toString(), 'https://example.test/kikoeta/api/v1/jobs');
    expect(client.requests[1].uri.toString(), 'https://example.test/kikoeta/api/v1/jobs/job-1');
    expect(client.requests[2].uri.toString(), 'https://example.test/kikoeta/api/v1/jobs/job-1');
    expect(client.requests[3].uri.toString(), 'https://example.test/kikoeta/api/v1/jobs/job-1/files/0');
  });

  test('绝对下载地址原样使用，不拼接服务前缀', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[
      _jsonResponse(201, const <String, dynamic>{'job_id': 'job-1'}),
      _jsonResponse(200, const <String, dynamic>{
        'status': 'completed',
        'results': [
          <String, dynamic>{
            'status': 'done',
            'download_urls': ['https://media.example.test/sub.srt'],
          },
        ],
      }),
      TranscriptionHttpResponse(
        statusCode: 200,
        bodyBytes: Uint8List.fromList(utf8.encode(_srt)),
      ),
    ]);
    final service = TranslationSubtitleService(client: client);

    final subtitle = await service.generate(
      track: _track(),
      settings: _prefixSettings(),
      sourceHeaders: _sourceHeaders(),
    );

    expect(subtitle, isNotNull);
    expect(client.requests.last.uri.toString(), 'https://media.example.test/sub.srt');
  });

  test('HTTP 500 归类为服务端错误并抛出', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[
      _jsonResponse(500, const <String, dynamic>{'error': 'failed'}),
    ]);
    final service = TranslationSubtitleService(client: client);

    await expectLater(
      service.generate(
        track: _track(),
        settings: _settings(),
        sourceHeaders: _sourceHeaders(),
      ),
      throwsA(
        isA<TranslationSubtitleException>()
            .having((e) => e.reason, 'reason', '服务端错误')
            .having((e) => e.statusCode, 'statusCode', 500),
      ),
    );
  });

  test('401 归类为认证失败', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[
      _jsonResponse(401, const <String, dynamic>{'error': 'unauthorized'}),
    ]);
    final service = TranslationSubtitleService(client: client);

    await expectLater(
      service.generate(
        track: _track(),
        settings: _settings(),
        sourceHeaders: _sourceHeaders(),
      ),
      throwsA(
        isA<TranslationSubtitleException>()
            .having((e) => e.reason, 'reason', '认证失败')
            .having((e) => e.statusCode, 'statusCode', 401),
      ),
    );
  });

  test('网络异常归类为连接失败', () async {
    final service = TranslationSubtitleService(client: ThrowingHttpClient());

    await expectLater(
      service.generate(
        track: _track(),
        settings: _settings(),
        sourceHeaders: _sourceHeaders(),
        isAlive: () => true,
      ),
      throwsA(
        isA<TranslationSubtitleException>()
            .having((e) => e.reason, 'reason', '网络连接失败'),
      ),
    );
  });

  test('完成结果为空时归类为解析失败', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[
      _jsonResponse(201, const <String, dynamic>{'job_id': 'job-1'}),
      _jsonResponse(200, const <String, dynamic>{
        'status': 'completed',
        'results': <dynamic>[],
      }),
    ]);
    final service = TranslationSubtitleService(client: client);

    await expectLater(
      service.generate(
        track: _track(),
        settings: _settings(),
        sourceHeaders: _sourceHeaders(),
      ),
      throwsA(
        isA<TranslationSubtitleException>()
            .having((e) => e.reason, 'reason', '解析失败'),
      ),
    );
  });

  test('失败任务归类为任务失败', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[
      _jsonResponse(201, const <String, dynamic>{'job_id': 'job-1'}),
      _jsonResponse(200, const <String, dynamic>{'status': 'failed'}),
    ]);
    final service = TranslationSubtitleService(client: client);

    await expectLater(
      service.generate(
        track: _track(),
        settings: _settings(),
        sourceHeaders: _sourceHeaders(),
      ),
      throwsA(
        isA<TranslationSubtitleException>().having((e) => e.reason, 'reason', '任务失败'),
      ),
    );
  });

  test('未知任务状态归类为任务失败', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[
      _jsonResponse(201, const <String, dynamic>{'job_id': 'job-1'}),
      _jsonResponse(200, const <String, dynamic>{'status': 'mystery'}),
    ]);
    final service = TranslationSubtitleService(client: client);

    await expectLater(
      service.generate(
        track: _track(),
        settings: _settings(),
        sourceHeaders: _sourceHeaders(),
      ),
      throwsA(
        isA<TranslationSubtitleException>().having((e) => e.reason, 'reason', '任务失败'),
      ),
    );
  });

  test('等待超时归类为超时', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[
      _jsonResponse(201, const <String, dynamic>{'job_id': 'job-1'}),
      _jsonResponse(200, const <String, dynamic>{'status': 'running'}),
    ]);
    final service = TranslationSubtitleService(
      client: client,
      pollInterval: Duration.zero,
      timeout: Duration.zero,
    );

    await expectLater(
      service.generate(
        track: _track(),
        settings: _settings(),
        sourceHeaders: _sourceHeaders(),
      ),
      throwsA(
        isA<TranslationSubtitleException>().having((e) => e.reason, 'reason', '超时'),
      ),
    );
  });

  test('空字幕内容归类为解析失败', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[
      _jsonResponse(201, const <String, dynamic>{'job_id': 'job-1'}),
      _jsonResponse(200, const <String, dynamic>{
        'status': 'completed',
        'results': <dynamic>[
          <String, dynamic>{
            'status': 'done',
            'download_urls': ['/api/v1/jobs/job-1/files/0'],
          },
        ],
      }),
      TranscriptionHttpResponse(
        statusCode: 200,
        bodyBytes: Uint8List.fromList(utf8.encode('')),
      ),
    ]);
    final service = TranslationSubtitleService(client: client);

    await expectLater(
      service.generate(
        track: _track(),
        settings: _settings(),
        sourceHeaders: _sourceHeaders(),
      ),
      throwsA(
        isA<TranslationSubtitleException>().having((e) => e.reason, 'reason', '解析失败'),
      ),
    );
  });

  test('代际已失效时不继续请求并返回空', () async {
    final client = FakeHttpClient(<TranscriptionHttpResponse>[]);
    final service = TranslationSubtitleService(client: client);

    final subtitle = await service.generate(
      track: _track(),
      settings: _settings(),
      sourceHeaders: _sourceHeaders(),
      isAlive: () => false,
    );
    expect(subtitle, isNull);
    expect(client.requests, isEmpty);
  });
}

class ThrowingHttpClient implements TranscriptionHttpClient {
  @override
  Future<TranscriptionHttpResponse> send(TranscriptionHttpRequest request) {
    throw Exception('network unavailable');
  }
}
