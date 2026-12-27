// TTS 网络传输抽象层（方案 §2.2）。
// 把请求/响应模型与具体 Dio 解耦，便于在测试中注入 mock 客户端，不发真实网络请求。
import 'dart:typed_data';

import 'package:dio/dio.dart';

/// 一个待发送的 TTS 请求。
class TtsHttpRequest {
  final String method;
  final String url;
  final Map<String, String> headers;

  /// JSON 请求体（与 [formFields]/[files] 二选一：JSON 走 jsonBody，multipart 走表单）。
  final Map<String, Object?>? jsonBody;

  /// multipart 普通字段。
  final Map<String, String>? formFields;

  /// multipart 文件字段。
  final Map<String, TtsMultipartFile>? files;

  final Duration timeout;

  const TtsHttpRequest({
    required this.method,
    required this.url,
    this.headers = const <String, String>{},
    this.jsonBody,
    this.formFields,
    this.files,
    this.timeout = const Duration(seconds: 60),
  });

  bool get isMultipart => files != null && files!.isNotEmpty;
}

/// multipart 上传的文件片段。
class TtsMultipartFile {
  final String field;
  final String filename;
  final List<int> bytes;
  final String? contentType;

  const TtsMultipartFile({
    required this.field,
    required this.filename,
    required this.bytes,
    this.contentType,
  });
}

/// TTS 响应：二进制音频或 JSON 错误体。
class TtsHttpResponse {
  final int statusCode;
  final Map<String, String> headers;
  final Uint8List bodyBytes;

  const TtsHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.bodyBytes,
  });

  /// 把 body 按 UTF-8 解码为字符串（错误体/JSON 解析用）。
  String get bodyText => String.fromCharCodes(bodyBytes);
}

/// 客户端抽象。测试可实现假实现绕过网络。
abstract class TtsHttpClient {
  Future<TtsHttpResponse> send(TtsHttpRequest request);
}

/// 基于 Dio 的默认实现；Dio 可注入以便替换 mock。
class DioTtsHttpClient implements TtsHttpClient {
  DioTtsHttpClient({Dio? dio}) : _dio = dio ?? Dio();

  final Dio _dio;

  @override
  Future<TtsHttpResponse> send(TtsHttpRequest request) async {
    final options = Options(
      method: request.method,
      headers: request.headers,
      responseType: ResponseType.bytes,
      sendTimeout: request.timeout,
      receiveTimeout: request.timeout,
    );

    Object? data;
    if (request.isMultipart) {
      final form = FormData()
        ..fields.addAll((request.formFields ?? const {}).entries);
      request.files!.forEach((field, file) {
        form.files.add(
          MapEntry(
            field,
            MultipartFile.fromBytes(
              file.bytes,
              filename: file.filename,
            ),
          ),
        );
      });
      data = form;
    } else if (request.jsonBody != null) {
      data = request.jsonBody;
    }

    final Response<List<int>> response = await _dio.request<List<int>>(
      request.url,
      data: data,
      options: options,
    );

    final headers = <String, String>{};
    response.headers.forEach((name, values) {
      if (values.isNotEmpty) headers[name] = values.first;
    });

    return TtsHttpResponse(
      statusCode: response.statusCode ?? 0,
      headers: headers,
      bodyBytes: Uint8List.fromList(response.data ?? const <int>[]),
    );
  }
}
