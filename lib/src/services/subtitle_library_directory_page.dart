import 'subtitle_library_error_logger.dart';
/// 大字幕库的当前目录分页结果。只包含当前页直接子项，不携带整棵树。
class SubtitleLibraryDirectoryPage {
  const SubtitleLibraryDirectoryPage({
    required this.rootPath,
    required this.relativeDir,
    required this.items,
    required this.offset,
    required this.limit,
    required this.hasMore,
  });

  final String rootPath;
  final String relativeDir;
  final List<Map<String, dynamic>> items;
  final int offset;
  final int limit;
  final bool hasMore;
}

/// 大库保护/分页查询不可用时的稳定诊断异常。
/// 日志和错误页必须使用该类型，不能把“用户主动停止整库整理”记录成 UnknownError。
class SubtitleLibraryLargeLibraryProtection implements Exception, StableSubtitleErrorType {
  const SubtitleLibraryLargeLibraryProtection({
    this.rowCount,
    this.workCount,
    this.databaseBytes,
    this.lazyArchiveDirectoryExists,
    this.lazyArchiveFileCount,
    this.currentDirectory,
    this.pageOffset,
    this.pageSize,
    this.cause,
  });

  final int? rowCount;
  final int? workCount;
  final int? databaseBytes;
  final bool? lazyArchiveDirectoryExists;
  final int? lazyArchiveFileCount;
  final String? currentDirectory;
  final int? pageOffset;
  final int? pageSize;
  final Object? cause;

  @override
  String get errorType => 'LargeLibraryProtection';

  @override
  String toString() {
    final buffer = StringBuffer(
      '记录数超过阈值，已停止一次性建树；当前使用 SQL 分页/当前目录加载。',
    );
    if (rowCount != null) buffer.write(' 记录数=$rowCount');
    if (workCount != null) buffer.write(' 作品数=$workCount');
    if (databaseBytes != null) buffer.write(' 数据库字节=$databaseBytes');
    if (currentDirectory != null && currentDirectory!.isNotEmpty) {
      buffer.write(' 当前目录=$currentDirectory');
    }
    if (pageOffset != null) buffer.write(' 偏移=$pageOffset');
    if (pageSize != null) buffer.write(' 页大小=$pageSize');
    if (cause != null) buffer.write(' 原因=${cause.runtimeType}');
    return buffer.toString();
  }
}
