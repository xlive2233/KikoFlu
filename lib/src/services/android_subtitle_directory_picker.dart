import "package:flutter/services.dart";

/// Android SAF 目录选择结果。
///
/// [path] 是原生缓存目录中所选目录的本地路径；[relativePrefix] 保留所选子目录
/// 相对 SAF 根目录的层级组件，供导入器在库内目录结构中还原上层路径。
class AndroidSubtitleDirectorySelection {
  const AndroidSubtitleDirectorySelection({
    required this.path,
    required this.token,
    required this.skippedCount,
    required this.errorCount,
    this.relativePrefix = const [],
  });

  final String path;
  final String token;
  final int skippedCount;
  final int errorCount;
  final List<String> relativePrefix;
}

class AndroidSubtitleDirectoryPicker {
  const AndroidSubtitleDirectoryPicker([
    this._channel = const MethodChannel(channelName),
  ]);

  static const channelName =
      "com.meteor.kikoeruflutter/subtitle_directory_picker";

  final MethodChannel _channel;

  Future<AndroidSubtitleDirectorySelection?> pick({
    required List<String> allowedExtensions,
  }) async {
    final response = await _channel.invokeMapMethod<String, Object?>(
      "pickDirectory",
      {"allowedExtensions": allowedExtensions},
    );
    if (response == null) return null;

    final path = response["path"];
    final token = response["token"];
    if (path is! String || path.isEmpty || token is! String || token.isEmpty) {
      throw PlatformException(
        code: "invalid_response",
        message: "Android subtitle directory picker returned invalid data.",
      );
    }

    final rawPrefix = response["relativePrefix"];
    final relativePrefix = rawPrefix is List
        ? rawPrefix.whereType<String>().toList()
        : const <String>[];

    return AndroidSubtitleDirectorySelection(
      path: path,
      token: token,
      skippedCount: response["skippedCount"] as int? ?? 0,
      errorCount: response["errorCount"] as int? ?? 0,
      relativePrefix: relativePrefix,
    );
  }

  Future<void> release(String token) async {
    await _channel.invokeMethod<void>("releaseDirectory", {"token": token});
  }
}
