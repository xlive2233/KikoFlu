import 'package:flutter_test/flutter_test.dart';
import 'package:kikoeru_flutter/src/services/update_service.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    PackageInfo.setMockInitialValues(
      appName: 'KikoFlu',
      packageName: 'com.kikoeru.flutter',
      version: '3.8.2-Gemini',
      buildNumber: '6',
      buildSignature: '',
    );
  });

  group('UpdateService version comparison', () {
    test('同核心自定义风味与正式版不提示更新', () {
      expect(
        UpdateService.isNewVersionAvailable(
          currentVersion: '3.8.2-Gemini',
          latestVersion: '3.8.2',
        ),
        isFalse,
      );
    });

    test('当前构建号不高于远端缺失构建号时不提示更新', () {
      expect(
        UpdateService.isNewVersionAvailable(
          currentVersion: '3.8.2-Gemini+6',
          latestVersion: '3.8.2-Gemini',
        ),
        isFalse,
      );
    });

    test('核心版本更高时提示更新', () {
      expect(
        UpdateService.isNewVersionAvailable(
          currentVersion: '3.8.2-Gemini',
          latestVersion: '3.8.3',
        ),
        isTrue,
      );
    });

    test('同一风味和发布线的构建号更高时提示更新', () {
      expect(
        UpdateService.isNewVersionAvailable(
          currentVersion: '3.8.2-Gemini+6',
          latestVersion: '3.8.2-Gemini+7',
        ),
        isTrue,
      );
    });

    test('不同风味即使核心版本相同也不跨发布线提示', () {
      expect(
        UpdateService.isNewVersionAvailable(
          currentVersion: '3.8.2',
          latestVersion: '3.8.2-Gemini',
        ),
        isFalse,
      );
    });
  });

  group('UpdateService cached update check', () {
    test('缓存版本从 hotfix2 变为当前 Gemini 风味时不弹更新', () async {
      SharedPreferences.setMockInitialValues({
        'last_checked_version': '3.8.2-hotfix2',
        'last_check_time': DateTime.now().millisecondsSinceEpoch,
      });

      final result = await UpdateService().checkForUpdates();

      expect(result, isNull);
    });

    test('缓存的同核心正式版不高于 Gemini 时返回空结果', () async {
      SharedPreferences.setMockInitialValues({
        'last_checked_version': '3.8.2',
        'last_check_time': DateTime.now().millisecondsSinceEpoch,
      });

      final result = await UpdateService().checkForUpdates();

      expect(result, isNull);
    });

    test('缓存的同风味更高构建号仍返回更新信息', () async {
      SharedPreferences.setMockInitialValues({
        'last_checked_version': '3.8.2-Gemini+7',
        'last_check_time': DateTime.now().millisecondsSinceEpoch,
      });

      final result = await UpdateService().checkForUpdates();

      expect(result, isNotNull);
      expect(result!.hasNewVersion, isTrue);
      expect(result.latestVersion, '3.8.2-Gemini+7');
    });
  });
}
