import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Gemini Live BidiGenerateContent WebSocket 传输抽象。
///
/// 仅封装连接、文本帧发送与关闭；事件 JSON 的解析在转录服务内完成。
/// 测试可注入 FakeSocket 驱动全部协议分支，不依赖真实网络。
abstract class GeminiLiveSocket {
  /// 服务端原始消息流（JSON 文本帧解码后的字符串；二进制帧按 UTF-8 解码）。
  Stream<dynamic> get messages;

  /// 发送一帧 JSON 文本。
  void sendText(String json);

  /// 关闭连接（幂等）。
  Future<void> close();

  /// 连接关闭码（如 1007 表示协议帧无效），未知时为 null。
  int? get closeCode => null;

  /// 连接关闭原因。
  String? get closeReason => null;
}

/// 连接工厂：测试可替换为 FakeSocket 工厂。
typedef GeminiLiveSocketFactory = Future<GeminiLiveSocket> Function(Uri uri);

class _IoGeminiLiveSocket implements GeminiLiveSocket {
  _IoGeminiLiveSocket(this._webSocket);

  final WebSocket _webSocket;

  @override
  Stream<dynamic> get messages => _webSocket.map<dynamic>((raw) {
        if (raw is String) return raw;
        if (raw is List<int>) return utf8.decode(raw, allowMalformed: true);
        return raw;
      });

  @override
  void sendText(String json) => _webSocket.add(json);

  @override
  Future<void> close() => _webSocket.close();

  @override
  int? get closeCode => _webSocket.closeCode;

  @override
  String? get closeReason => _webSocket.closeReason;
}

/// 生产实现：`dart:io` WebSocket，ping 间隔 15 秒；不新增 pubspec 依赖。
Future<GeminiLiveSocket> ioGeminiLiveSocketFactory(Uri uri) async {
  final webSocket = await WebSocket.connect(uri.toString());
  webSocket.pingInterval = const Duration(seconds: 15);
  return _IoGeminiLiveSocket(webSocket);
}
