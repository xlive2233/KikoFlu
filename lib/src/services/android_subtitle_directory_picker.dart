import 'package:flutter/services.dart';

class AndroidSubtitleDirectorySelection {
  const AndroidSubtitleDirectorySelection({
    required this.path,
    required this.token,
    required this.skippedCount,
    required this.errorCount,
    this.isArchive = false,
    this.isManifest = false,
    this.archiveName,
  });

  final String path;
  final String token;
  final int skippedCount;
  final int errorCount;

  /// Android 目录选择器把整目录打包成单个 ZIP 返回时为 true（旧路径兼容）。
  final bool isArchive;

  /// Android 目录选择器返回 SAF 元数据索引（不复制、不重打包内容）时为 true。
  final bool isManifest;
  final String? archiveName;
}

class AndroidSubtitleDirectoryPicker {
  const AndroidSubtitleDirectoryPicker([
    this._channel = const MethodChannel(channelName),
  ]);

  static const channelName =
      'com.meteor.kikoeruflutter/subtitle_directory_picker';

  final MethodChannel _channel;

  Future<AndroidSubtitleDirectorySelection?> pick({
    required List<String> allowedExtensions,
  }) async {
    final response = await _channel.invokeMapMethod<String, Object?>(
      'pickDirectory',
      {'allowedExtensions': allowedExtensions},
    );
    if (response == null) return null;

    final path = response['path'];
    final token = response['token'];
    if (path is! String || path.isEmpty || token is! String || token.isEmpty) {
      throw PlatformException(
        code: 'invalid_response',
        message: 'Android subtitle directory picker returned invalid data.',
      );
    }

    return AndroidSubtitleDirectorySelection(
      path: path,
      token: token,
      skippedCount: response['skippedCount'] as int? ?? 0,
      errorCount: response['errorCount'] as int? ?? 0,
      isArchive: response['archive'] == true,
      isManifest: response['manifest'] == true,
      archiveName: response['archiveName'] as String?,
    );
  }

  Future<void> release(String token) async {
    if (token.isEmpty) return;
    await _channel.invokeMethod<void>('releaseDirectory', {'token': token});
  }

  Future<Uint8List> readSafEntry({
    required String manifestPath,
    required String entry,
  }) async {
    final response = await _channel.invokeMethod<Object?>('readSafEntry', {
      'manifestPath': manifestPath,
      'entry': entry,
    });
    if (response is Uint8List) return response;
    if (response is List<int>) return Uint8List.fromList(response);
    throw PlatformException(
      code: 'invalid_response',
      message: 'Android SAF subtitle reader returned invalid data.',
    );
  }

  Future<int> copySafEntry({
    required String manifestPath,
    required String entry,
    required String destinationPath,
  }) async {
    final copied = await _channel.invokeMethod<int>('copySafEntry', {
      'manifestPath': manifestPath,
      'entry': entry,
      'destinationPath': destinationPath,
    });
    return copied ?? 0;
  }
}
