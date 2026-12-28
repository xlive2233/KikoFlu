// 字幕读取链路超时取消定向校验：
// - 字幕相关 Dio 不再设置接收超时（receiveTimeout），慢速网络保持加载态继续等待；
// - 连接超时（connectTimeout）保留，用于主机不可达时及时放弃；
// - 本地文件扫描/解压链路不依赖网络超时，保持现有后台结构。
import "dart:io";

import "package:flutter_test/flutter_test.dart";

void main() {
  final root = Directory.current;
  String source(String rel) =>
      File("${root.path}/lib/src/$rel").readAsStringSync();

  test("API 拦截器取消接收超时但保留连接超时", () {
    final api = source("services/kikoeru_api_service.dart");
    expect(api, contains("options.receiveTimeout = null;"));
    expect(api, contains("options.connectTimeout = const Duration(seconds: 15);"));
    // 拦截器层不应再出现固定的 15 秒接收超时。
    expect(api, isNot(contains("options.receiveTimeout = const Duration(seconds: 15);")));
  });

  test("字幕 provider 两处独立 Dio 均未设置接收超时", () {
    final lyric = source("providers/lyric_provider.dart");
    expect(lyric, isNot(contains("receiveTimeout")));
  });

  test("字幕预览独立 Dio 未设置接收超时", () {
    final preview = source("widgets/text_preview_screen.dart");
    expect(preview, isNot(contains("receiveTimeout")));
  });

  test("本地字幕扫描/存储与解压链路无显式网络超时", () {
    final storage = source("services/subtitle_library_storage.dart");
    final service = source("services/subtitle_library_service.dart");
    final import = source("services/subtitle_library_import.dart");
    for (final code in [storage, service, import]) {
      expect(code, isNot(contains("receiveTimeout")));
      expect(code, isNot(contains("connectionTimeout")));
    }
  });
}
