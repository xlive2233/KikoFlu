import "dart:io";

import "package:flutter/services.dart";
import "package:permission_handler/permission_handler.dart";

import "../log_service.dart";

/// Android 前台保活桥：只负责后台任务通知与进程保活，不改变转录/翻译工作流。
/// 非 Android 平台（含桌面与测试环境）直接 no-op。
class AiSubtitleBackgroundService {
  static const MethodChannel _channel = MethodChannel(
    "com.meteor.kikoeruflutter/ai_subtitle_foreground",
  );

  factory AiSubtitleBackgroundService() => _instance;
  AiSubtitleBackgroundService._();
  static final AiSubtitleBackgroundService _instance =
      AiSubtitleBackgroundService._();

  final LogService _log = LogService.instance;

  Future<void> start({required String trackTitle, required String step}) async {
    if (!Platform.isAndroid) return;
    try {
      if (!await Permission.notification.isGranted) {
        final status = await Permission.notification.request();
        if (!status.isGranted) {
          _log.captureOutput("[AiSubtitleBg] 通知权限未授予：后台任务仍继续，系统通知可能不显示");
        }
      }
    } catch (_) {
      // 权限插件不可用时仍继续启动任务，不阻断转录。
    }
    try {
      await _channel.invokeMethod<void>("start", <String, Object>{
        "trackTitle": trackTitle,
        "step": step,
      });
    } catch (error) {
      _log.captureOutput("[AiSubtitleBg] 启动前台服务失败: $error");
    }
  }

  Future<void> update({
    required String trackTitle,
    required String step,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>("update", <String, Object>{
        "trackTitle": trackTitle,
        "step": step,
      });
    } catch (_) {
      // 通知更新失败不影响任务本身。
    }
  }

  Future<void> stop() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>("stop");
    } catch (_) {
      // 忽略停止异常，避免影响任务收尾状态。
    }
  }
}
