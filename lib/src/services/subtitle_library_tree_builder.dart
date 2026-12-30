import "dart:async";

import "package:path/path.dart" as p;

/// 分块构建字幕库 UI 树。构建期间周期性让出事件循环，避免 10 万行
/// 元数据一次性同步递归；取消后不会继续更新调用方页面。
class SubtitleLibraryLoadCancelledException implements Exception {
  const SubtitleLibraryLoadCancelledException();
  @override
  String toString() => "字幕库加载已取消";
}

class SubtitleLibraryTreeBuilder {
  const SubtitleLibraryTreeBuilder({this.chunkSize = 500});

  final int chunkSize;

  Future<List<Map<String, dynamic>>> build(
    List<Map<String, dynamic>> records,
    String libraryRootPath, {
    void Function(int processed, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final rootChildren = <Map<String, dynamic>>[];
    final foldersByPath = <String, Map<String, dynamic>>{};
    final total = records.length;

    for (var index = 0; index < total; index++) {
      if (isCancelled?.call() ?? false) {
        throw const SubtitleLibraryLoadCancelledException();
      }

      final record = records[index];
      final relativePath = record["relative_path"] as String;
      final parts = relativePath.split("/");
      var currentChildren = rootChildren;
      var currentFullPath = libraryRootPath;

      for (var i = 0; i < parts.length - 1; i++) {
        currentFullPath = p.join(currentFullPath, parts[i]);
        var folder = foldersByPath[currentFullPath];
        if (folder == null) {
          folder = <String, dynamic>{
            "type": "folder",
            "title": parts[i],
            "path": currentFullPath,
            "children": <Map<String, dynamic>>[],
          };
          foldersByPath[currentFullPath] = folder;
          currentChildren.add(folder);
        }
        currentChildren =
            (folder["children"] as List).cast<Map<String, dynamic>>();
      }

      final fileName = parts.last;
      currentChildren.add(<String, dynamic>{
        "type": "text",
        "title": fileName,
        "path": p.join(currentFullPath, fileName),
        "relativePath": relativePath,
        "size": record["file_size"] as int?,
        "modified": record["modified_at"] as String?,
        "archiveKey": record["archive_key"],
        "hasContent": record["content"] != null ||
            record["has_content"] == 1 ||
            record["has_lazy"] == 1,
        "hasLazy": record["has_lazy"] == 1,
      });

      if ((index + 1) % chunkSize == 0 || index + 1 == total) {
        onProgress?.call(index + 1, total);
        await Future<void>.delayed(Duration.zero);
        if (isCancelled?.call() ?? false) {
          throw const SubtitleLibraryLoadCancelledException();
        }
      }
    }

    _sortRecursively(rootChildren);
    return rootChildren;
  }

  void _sortRecursively(List<Map<String, dynamic>> items) {
    items.sort((a, b) {
      final aFolder = a["type"] == "folder";
      final bFolder = b["type"] == "folder";
      if (aFolder && !bFolder) return -1;
      if (!aFolder && bFolder) return 1;
      return (a["title"] as String? ?? "")
          .compareTo(b["title"] as String? ?? "");
    });
    for (final item in items) {
      if (item["type"] == "folder") {
        final children = item["children"] as List<dynamic>?;
        if (children != null) {
          _sortRecursively(children.cast<Map<String, dynamic>>());
        }
      }
    }
  }
}
