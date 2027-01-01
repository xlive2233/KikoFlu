import 'package:dio/dio.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Service to check for app updates from GitHub releases
class UpdateService {
  static const String _githubApiUrl =
      'https://api.github.com/repos/Meteor-Sage/KikoFlu/releases/latest';
  static const String _releasePageUrl =
      'https://github.com/Meteor-Sage/KikoFlu/releases/latest';

  static const String _keyLastCheckedVersion = 'last_checked_version';
  static const String _keyLastNotifiedVersion = 'last_notified_version';
  static const String _keyLastCheckTime = 'last_check_time';

  final Dio _dio;

  UpdateService({Dio? dio}) : _dio = dio ?? Dio();

  /// Check for updates silently (no user feedback on failure)
  /// Returns update info if a new version is available, null otherwise
  Future<UpdateInfo?> checkForUpdates({bool force = false}) async {
    try {
      // Get current version
      final packageInfo = await PackageInfo.fromPlatform();
      final currentVersion = packageInfo.version;
      final currentComparisonVersion =
          comparisonVersionForPackageInfo(packageInfo);

      // Check if we should skip the check (recently checked)
      if (!force) {
        final prefs = await SharedPreferences.getInstance();
        final lastCheckTime = prefs.getInt(_keyLastCheckTime) ?? 0;
        final now = DateTime.now().millisecondsSinceEpoch;
        // Skip if checked within last hour
        if (now - lastCheckTime < 3600000) {
          final lastCheckedVersion = prefs.getString(_keyLastCheckedVersion);
          if (lastCheckedVersion != null &&
              lastCheckedVersion.isNotEmpty &&
              isNewVersionAvailable(
                currentVersion: currentComparisonVersion,
                latestVersion: lastCheckedVersion,
              )) {
            return UpdateInfo(
              latestVersion: lastCheckedVersion,
              currentVersion: currentVersion,
              releaseUrl: _releasePageUrl,
              hasNewVersion: true,
            );
          }
          return null;
        }
      }

      // Make API request with timeout
      final response = await _dio.get(
        _githubApiUrl,
        options: Options(
          headers: {
            'Accept': 'application/vnd.github.v3+json',
          },
          receiveTimeout: const Duration(seconds: 10),
          sendTimeout: const Duration(seconds: 10),
        ),
      );

      if (response.statusCode == 200) {
        final data = response.data;
        final tagName = data['tag_name'] as String? ?? '';

        // Extract version from tag_name (remove 'v' prefix and anything after '(')
        // Examples: 'v1.0.6' -> '1.0.6', 'v1.0.6(1024)' -> '1.0.6', '1.0.6' -> '1.0.6'
        String latestVersion = tagName
            .replaceFirst('v', '')
            .replaceFirst(RegExp(r'\(.*\)'), '')
            .trim();

        if (latestVersion.isEmpty) {
          return null;
        }

        // Save check time and version
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(_keyLastCheckedVersion, latestVersion);
        await prefs.setInt(
            _keyLastCheckTime, DateTime.now().millisecondsSinceEpoch);

        // 网络结果也使用与缓存分支相同的风味/构建号判定规则。
        final hasNewVersion = isNewVersionAvailable(
          currentVersion: currentComparisonVersion,
          latestVersion: latestVersion,
        );

        return UpdateInfo(
          latestVersion: latestVersion,
          currentVersion: currentVersion,
          releaseUrl: _releasePageUrl,
          hasNewVersion: hasNewVersion,
        );
      }
    } catch (e) {
      // Silent failure - no user notification
      // Could log for debugging purposes if needed
    }
    return null;
  }

  /// Check if the red dot should be shown for the current latest version
  /// Returns true if a new version exists and hasn't been notified yet
  Future<bool> shouldShowRedDot() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastCheckedVersion = prefs.getString(_keyLastCheckedVersion);
      final lastNotifiedVersion = prefs.getString(_keyLastNotifiedVersion);

      if (lastCheckedVersion == null || lastCheckedVersion.isEmpty) {
        return false;
      }

      // Get current version
      final packageInfo = await PackageInfo.fromPlatform();
      final currentComparisonVersion =
          comparisonVersionForPackageInfo(packageInfo);

      // Show red dot if there's a new version and it hasn't been notified
      return isNewVersionAvailable(
            currentVersion: currentComparisonVersion,
            latestVersion: lastCheckedVersion,
          ) &&
          lastCheckedVersion != lastNotifiedVersion;
    } catch (e) {
      return false;
    }
  }

  /// Mark the current new version as notified (hide red dot)
  Future<void> markAsNotified() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastCheckedVersion = prefs.getString(_keyLastCheckedVersion);
      if (lastCheckedVersion != null) {
        await prefs.setString(_keyLastNotifiedVersion, lastCheckedVersion);
      }
    } catch (e) {
      // Silent failure
    }
  }

  /// 将平台版本名和 versionCode 组装成可比较的完整版本。
  /// PackageInfo.version 通常只包含版本名（例如 3.8.2-Gemini），
  /// 构建号需要单独追加，避免同一风味的不同构建号被当成相同版本。
  static String comparisonVersionForPackageInfo(PackageInfo packageInfo) {
    final version = packageInfo.version.trim();
    final buildNumber = packageInfo.buildNumber.trim();
    if (buildNumber.isEmpty || version.contains('+')) {
      return version;
    }
    return '$version+$buildNumber';
  }

  /// 判断远端版本是否应提示为更新。
  ///
  /// 核心版本更高时一定提示；核心版本相同时，只有同一风味/发布线且
  /// 远端构建号确实更高才提示。不同风味（例如自定义 Gemini 包与正式版）
  /// 即使核心版本相同，也不跨发布线提示。
  static bool isNewVersionAvailable({
    required String currentVersion,
    required String latestVersion,
  }) {
    final current = _parseVersion(currentVersion);
    final latest = _parseVersion(latestVersion);

    final coreComparison =
        _compareCoreVersions(current.coreParts, latest.coreParts);
    if (coreComparison != 0) {
      return coreComparison < 0;
    }

    if (current.flavor != latest.flavor) {
      return false;
    }

    return latest.buildNumber > current.buildNumber;
  }

  static _ParsedVersion _parseVersion(String value) {
    var normalized = value.trim();
    if (normalized.startsWith('v') || normalized.startsWith('V')) {
      normalized = normalized.substring(1);
    }

    var buildNumber = 0;
    final plusIndex = normalized.indexOf('+');
    if (plusIndex >= 0) {
      final buildText = normalized.substring(plusIndex + 1).trim();
      buildNumber = int.tryParse(buildText) ?? 0;
      normalized = normalized.substring(0, plusIndex).trim();
    }

    var flavor = '';
    final dashIndex = normalized.indexOf('-');
    if (dashIndex >= 0) {
      flavor = normalized.substring(dashIndex + 1).trim();
      normalized = normalized.substring(0, dashIndex).trim();
    }

    final coreParts = normalized
        .split('.')
        .map((part) => int.tryParse(part.trim()) ?? 0)
        .toList();

    return _ParsedVersion(
      coreParts: coreParts,
      flavor: flavor,
      buildNumber: buildNumber,
    );
  }

  static int _compareCoreVersions(List<int> current, List<int> latest) {
    final maxLength =
        current.length > latest.length ? current.length : latest.length;

    for (var i = 0; i < maxLength; i++) {
      final currentPart = i < current.length ? current[i] : 0;
      final latestPart = i < latest.length ? latest[i] : 0;

      if (currentPart < latestPart) return -1;
      if (currentPart > latestPart) return 1;
    }

    return 0;
  }

  /// Clear all update check data
  Future<void> clearUpdateData() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_keyLastCheckedVersion);
      await prefs.remove(_keyLastNotifiedVersion);
      await prefs.remove(_keyLastCheckTime);
    } catch (e) {
      // Silent failure
    }
  }
}

class _ParsedVersion {
  final List<int> coreParts;
  final String flavor;
  final int buildNumber;

  const _ParsedVersion({
    required this.coreParts,
    required this.flavor,
    required this.buildNumber,
  });
}

/// Information about available updates
class UpdateInfo {
  final String latestVersion;
  final String currentVersion;
  final String releaseUrl;
  final bool hasNewVersion;

  const UpdateInfo({
    required this.latestVersion,
    required this.currentVersion,
    required this.releaseUrl,
    required this.hasNewVersion,
  });

  @override
  String toString() {
    return 'UpdateInfo(latest: $latestVersion, current: $currentVersion, hasNew: $hasNewVersion)';
  }
}
