import "dart:async";

import "package:file/file.dart";
import "package:path/path.dart" as p;

/// 列表中单个字幕条目的按需来源状态。状态只来自当前行元数据和当前文件
/// 路径，不读取字幕正文，也不批量查询数据库。
enum SubtitleSourceAvailability {
  inlineContent,
  physicalFile,
  lazyArchive,
  safManifest,
  missing,
  unavailable,
  unknown,
  checking,
}

class SubtitleSourceStatus {
  const SubtitleSourceStatus({
    required this.availability,
    this.code = "",
    this.detail = "",
  });

  const SubtitleSourceStatus.checking()
      : availability = SubtitleSourceAvailability.checking,
        code = "checking",
        detail = "";

  final SubtitleSourceAvailability availability;
  final String code;
  final String detail;

  bool get isMissing =>
      availability == SubtitleSourceAvailability.missing ||
      availability == SubtitleSourceAvailability.unavailable;

  String get userLabel {
    switch (availability) {
      case SubtitleSourceAvailability.inlineContent:
        return "字幕内容已内置";
      case SubtitleSourceAvailability.physicalFile:
        return "原文件可用";
      case SubtitleSourceAvailability.lazyArchive:
        return "归档可用";
      case SubtitleSourceAvailability.safManifest:
        return "来源索引可用";
      case SubtitleSourceAvailability.missing:
        return "原文件已缺失";
      case SubtitleSourceAvailability.unavailable:
        return "来源文件夹已不可用";
      case SubtitleSourceAvailability.checking:
        return "状态检测中";
      case SubtitleSourceAvailability.unknown:
        return "";
    }
  }
}

class SubtitleSourceStatusService {
  const SubtitleSourceStatusService();

  Future<SubtitleSourceStatus> checkRow({
    required String relativePath,
    required String rootPath,
    required FileSystem fs,
    bool hasContent = false,
    String? archiveKey,
  }) async {
    if (hasContent) {
      return const SubtitleSourceStatus(
        availability: SubtitleSourceAvailability.inlineContent,
        code: "inline_content",
      );
    }

    try {
      final physical = fs.file(p.join(rootPath, relativePath));
      if (await physical.exists()) {
        return const SubtitleSourceStatus(
          availability: SubtitleSourceAvailability.physicalFile,
          code: "physical_file",
        );
      }
    } catch (_) {
      // 路径策略或文件系统异常时继续检查惰性来源，不能让单行检测崩溃。
    }

    final key = archiveKey?.trim() ?? "";
    if (key.isEmpty) {
      return const SubtitleSourceStatus(
        availability: SubtitleSourceAvailability.missing,
        code: "source_not_found",
      );
    }

    if (key.startsWith("saf:")) {
      final token = key.substring(4);
      if (!_isSafeToken(token)) {
        return const SubtitleSourceStatus(
          availability: SubtitleSourceAvailability.unavailable,
          code: "saf_index_invalid",
        );
      }
      final manifest = fs.file(
        p.join(
          rootPath,
          ".kikoflu-lazy",
          "saf",
          "$token.json",
        ),
      );
      if (await manifest.exists()) {
        return const SubtitleSourceStatus(
          availability: SubtitleSourceAvailability.safManifest,
          code: "saf_manifest_ready",
        );
      }
      return const SubtitleSourceStatus(
        availability: SubtitleSourceAvailability.missing,
        code: "saf_manifest_missing",
      );
    }

    if (!_isSafeArchiveKey(key)) {
      return const SubtitleSourceStatus(
        availability: SubtitleSourceAvailability.unavailable,
        code: "archive_key_invalid",
      );
    }

    final archive = fs.file(
      p.join(rootPath, ".kikoflu-lazy", "archives", key),
    );
    if (await archive.exists()) {
      return const SubtitleSourceStatus(
        availability: SubtitleSourceAvailability.lazyArchive,
        code: "archive_ready",
      );
    }
    return const SubtitleSourceStatus(
      availability: SubtitleSourceAvailability.missing,
      code: "archive_missing",
    );
  }

  bool _isSafeToken(String token) =>
      token.isNotEmpty &&
      !token.contains("/") &&
      !token.contains(r"\") &&
      token != ".." &&
      token != ".";

  bool _isSafeArchiveKey(String key) =>
      key.isNotEmpty &&
      !key.contains("/") &&
      !key.contains(r"\") &&
      key != ".." &&
      key != ".";
}
