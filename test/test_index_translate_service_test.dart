import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/transcription/index_translate_service.dart';
import 'package:kikoeru_flutter/src/services/translation_subtitle/translation_subtitle_service.dart';

class _TestServer {
  _TestServer._(this._server);

  final HttpServer _server;
  final List<Map<String, dynamic>> captured = <Map<String, dynamic>>[];

  String get endpoint => 'http://127.0.0.1:${_server.port}/v1/chat/completions';

  static Future<_TestServer> start(
    Future<void> Function(HttpRequest request, Map<String, dynamic> body)
        responder,
  ) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final harness = _TestServer._(server);
    server.listen((request) async {
      final raw = await utf8.decoder.bind(request).join();
      Map<String, dynamic> body = <String, dynamic>{};
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) body = decoded;
      } catch (_) {}
      harness.captured.add(<String, dynamic>{
        'contentType': request.headers.value(HttpHeaders.contentTypeHeader),
        'userAgent': request.headers.value(HttpHeaders.userAgentHeader),
        'authorization': request.headers.value(HttpHeaders.authorizationHeader),
        'body': body,
      });
      await responder(request, body);
    });
    return harness;
  }

  Future<void> close() => _server.close(force: true);
}

Future<void> _json(HttpRequest request, int status, Object data) async {
  request.response.statusCode = status;
  request.response.headers.contentType = ContentType.json;
  request.response.write(jsonEncode(data));
  await request.response.close();
}

void main() {
  test('批量翻译发送正确请求并逐行返回中文', () async {
    final server = await _TestServer.start((request, body) => _json(
          request,
          200,
          <String, dynamic>{
            'choices': <Map<String, dynamic>>[
              <String, dynamic>{
                'message': <String, dynamic>{'content': '你好\n再见'},
              },
            ],
          },
        ));
    addTearDown(server.close);

    final service = IndexTranslateService(endpoint: Uri.parse(server.endpoint));
    final result = await service.translateLines(<String>['こんにちは', 'さようなら']);
    expect(result, <String>['你好', '再见']);

    final captured = server.captured.single;
    expect(captured['userAgent'], 'Index-Translate-Client/1.0');
    expect(
      (captured['contentType'] as String).toLowerCase().startsWith('application/json'),
      isTrue,
    );
    expect(captured['authorization'], isNull);

    final body = captured['body'] as Map<String, dynamic>;
    expect(body['model'], 'Index-Translate-35B-A3B');
    expect(body['chat_template_kwargs'], <String, dynamic>{'enable_thinking': false});
    expect((body['temperature'] as num) < 0.5, isTrue);
    final messages = body['messages'] as List<dynamic>;
    expect(messages.map((m) => (m as Map<String, dynamic>)['role']), <String>['system', 'user']);
    expect(
      (messages.last as Map<String, dynamic>)['content'],
      'こんにちは\nさようなら',
    );
  });

  test('译文行数不一致时逐行重试保证对齐', () async {
    var count = 0;
    final server = await _TestServer.start((request, body) async {
      count++;
      final messages = body['messages'] as List<dynamic>;
      final user = (messages.last as Map<String, dynamic>)['content'] as String;
      if (count == 1) {
        await _json(request, 200, <String, dynamic>{
          'choices': <Map<String, dynamic>>[
            <String, dynamic>{
              'message': <String, dynamic>{'content': '只有一行'},
            },
          ],
        });
        return;
      }
      final translated = user == 'こんにちは' ? '你好' : '再见';
      await _json(request, 200, <String, dynamic>{
        'choices': <Map<String, dynamic>>[
          <String, dynamic>{
            'message': <String, dynamic>{'content': translated},
          },
        ],
      });
    });
    addTearDown(server.close);

    final service = IndexTranslateService(endpoint: Uri.parse(server.endpoint));
    final result = await service.translateLines(<String>['こんにちは', 'さようなら']);
    expect(server.captured.length, 3);
    expect(result, <String>['你好', '再见']);
  });

  test('HTTP 错误翻译失败并保留状态码与原因', () async {
    final server = await _TestServer.start((request, body) => _json(
          request,
          500,
          <String, dynamic>{
            'error': <String, dynamic>{'message': 'rate limited'},
          },
        ));
    addTearDown(server.close);

    final service = IndexTranslateService(endpoint: Uri.parse(server.endpoint));
    await expectLater(
      service.translateLines(<String>['こんにちは']),
      throwsA(isA<TranslationSubtitleException>()
          .having((e) => e.reason, 'reason', '翻译失败')
          .having((e) => e.statusCode, 'statusCode', 500)
          .having((e) => e.message, 'message', contains('HTTP 500：rate limited'))),
    );
  });

  test('空译文明确报翻译失败，不返回原文', () async {
    final server = await _TestServer.start((request, body) => _json(
          request,
          200,
          <String, dynamic>{
            'choices': <Map<String, dynamic>>[
              <String, dynamic>{
                'message': <String, dynamic>{'content': ''},
              },
            ],
          },
        ));
    addTearDown(server.close);

    final service = IndexTranslateService(endpoint: Uri.parse(server.endpoint));
    await expectLater(
      service.translateLines(<String>['こんにちは']),
      throwsA(isA<TranslationSubtitleException>()
          .having((e) => e.reason, 'reason', '翻译失败')
          .having((e) => e.message, 'message', contains('空结果'))),
    );
  });

  test('取消后抛出翻译失败且不发请求', () async {
    final server = await _TestServer.start((request, body) => _json(request, 200, <String, dynamic>{}));
    addTearDown(server.close);

    final service = IndexTranslateService(endpoint: Uri.parse(server.endpoint));
    await expectLater(
      service.translateLines(<String>['こんにちは'], isAlive: () => false),
      throwsA(isA<TranslationSubtitleException>()
          .having((e) => e.reason, 'reason', '翻译失败')
          .having((e) => e.message, 'message', '已取消')),
    );
    expect(server.captured, isEmpty);
  });
}
