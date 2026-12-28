import "dart:convert";
import "dart:typed_data";

import "package:dio/dio.dart";

/// 可在测试中替换的 HTTP 请求抽象；生产实现走 Dio。
class TranscriptionHttpRequest {
  const TranscriptionHttpRequest({
    required this.method,
    required this.uri,
    this.headers = const <String, String>{},
    this.body,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final Object? body;
}

class TranscriptionHttpResponse {
  const TranscriptionHttpResponse({
    required this.statusCode,
    required this.bodyBytes,
    this.headers = const <String, String>{},
  });

  final int statusCode;
  final Uint8List bodyBytes;
  final Map<String, String> headers;

  Map<String, dynamic> get jsonBody {
    final decoded = jsonDecode(utf8.decode(bodyBytes, allowMalformed: true));
    if (decoded is Map<String, dynamic>) return decoded;
    throw const FormatException("任务接口返回不是 JSON 对象");
  }
}

abstract class TranscriptionHttpClient {
  Future<TranscriptionHttpResponse> send(TranscriptionHttpRequest request);
}

class DioTranscriptionHttpClient implements TranscriptionHttpClient {
  DioTranscriptionHttpClient([Dio? dio]) : _dio = dio ?? Dio();

  final Dio _dio;

  @override
  Future<TranscriptionHttpResponse> send(TranscriptionHttpRequest request) async {
    final response = await _dio.request<List<int>>(
      request.uri.toString(),
      data: request.body,
      queryParameters: null,
      options: Options(
        method: request.method,
        headers: request.headers,
        responseType: ResponseType.bytes,
        followRedirects: true,
        validateStatus: (_) => true,
      ),
    );
    return TranscriptionHttpResponse(
      statusCode: response.statusCode ?? 0,
      bodyBytes: Uint8List.fromList(response.data ?? <int>[]),
      headers: response.headers.map.map(
        (key, value) => MapEntry(key.toLowerCase(), value.join(",")),
      ),
    );
  }
}
