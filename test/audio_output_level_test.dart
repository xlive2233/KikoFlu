import 'package:flutter_test/flutter_test.dart';
import 'package:just_audio/just_audio.dart';
import 'package:kikoeru_flutter/src/models/audio_gain_settings.dart';
import 'package:kikoeru_flutter/src/services/audio_player_service.dart';
import 'package:kikoeru_flutter/src/services/output_level.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('computeEffectiveOutputVolume 纯计算', () {
    test('duck 0.0 在所有平台 / 增益 / 用户音量下恒为精确 0.0', () {
      for (final platform in OutputPlatform.values) {
        expect(
          computeEffectiveOutputVolume(
            userVolume: 1.0,
            duckFactor: 0.0,
            gainDecibels: 12,
            platform: platform,
          ),
          0.0,
          reason: 'platform=$platform 正向增益下 duck 0 必须静音',
        );
        expect(
          computeEffectiveOutputVolume(
            userVolume: 0.8,
            duckFactor: 0.0,
            gainDecibels: -12,
            platform: platform,
          ),
          0.0,
          reason: 'platform=$platform 负向增益下 duck 0 必须静音',
        );
        expect(
          computeEffectiveOutputVolume(
            userVolume: 1.0,
            duckFactor: 0.0,
            gainDecibels: 0,
            passthrough: true,
            platform: platform,
          ),
          0.0,
          reason: 'platform=$platform 直通模式下 duck 0 必须静音',
        );
      }
    });

    test('duck 1.0 不改变用户音量与增益链（桌面平台）', () {
      expect(
        computeEffectiveOutputVolume(
          userVolume: 1.0,
          duckFactor: 1.0,
          gainDecibels: 0,
          platform: OutputPlatform.desktop,
        ),
        1.0,
      );
      expect(
        computeEffectiveOutputVolume(
          userVolume: 0.5,
          duckFactor: 1.0,
          gainDecibels: 0,
          platform: OutputPlatform.desktop,
        ),
        closeTo(0.5, 1e-9),
      );
      // -6 dB ≈ 0.5012 倍
      expect(
        computeEffectiveOutputVolume(
          userVolume: 1.0,
          duckFactor: 1.0,
          gainDecibels: -6,
          platform: OutputPlatform.desktop,
        ),
        closeTo(AudioGainSettings.linearMultiplier(-6), 1e-9),
      );
    });

    test('Android 正向增益不进入音量乘法链，负增益才衰减', () {
      final boost = computeEffectiveOutputVolume(
        userVolume: 1.0,
        duckFactor: 1.0,
        gainDecibels: 12,
        platform: OutputPlatform.android,
      );
      expect(boost, 1.0, reason: '正向放大交给 LoudnessEnhancer，setVolume 保持 1.0');

      final cut = computeEffectiveOutputVolume(
        userVolume: 1.0,
        duckFactor: 1.0,
        gainDecibels: -6,
        platform: OutputPlatform.android,
      );
      expect(cut, closeTo(AudioGainSettings.linearMultiplier(-6), 1e-9));
    });

    test('Apple 平台忽略正向增益，只取衰减部分', () {
      final boost = computeEffectiveOutputVolume(
        userVolume: 1.0,
        duckFactor: 1.0,
        gainDecibels: 12,
        platform: OutputPlatform.apple,
      );
      expect(boost, 1.0);

      final cut = computeEffectiveOutputVolume(
        userVolume: 1.0,
        duckFactor: 1.0,
        gainDecibels: -6,
        platform: OutputPlatform.apple,
      );
      expect(cut, closeTo(AudioGainSettings.linearMultiplier(-6), 1e-9));
    });

    test('duck 系数按乘法叠加在用户音量与增益之后', () {
      final v = computeEffectiveOutputVolume(
        userVolume: 0.8,
        duckFactor: 0.5,
        gainDecibels: -6,
        platform: OutputPlatform.desktop,
      );
      final expected =
          0.8 * AudioGainSettings.linearMultiplier(-6) * 0.5;
      expect(v, closeTo(expected, 1e-9));
    });

    test('restore（duck 回 1.0）后恢复为当前 userVolume/gain 计算值', () {
      final before = computeEffectiveOutputVolume(
        userVolume: 0.7,
        duckFactor: 0.0,
        gainDecibels: -3,
        platform: OutputPlatform.desktop,
      );
      expect(before, 0.0);
      final after = computeEffectiveOutputVolume(
        userVolume: 0.7,
        duckFactor: 1.0,
        gainDecibels: -3,
        platform: OutputPlatform.desktop,
      );
      expect(
        after,
        closeTo(0.7 * AudioGainSettings.linearMultiplier(-3), 1e-9),
      );
    });

    test('输入越界被夹取：负 duck 按 0.0 处理（静音），用户音量夹到 1.0', () {
      expect(
        computeEffectiveOutputVolume(
          userVolume: 2.0,
          duckFactor: -0.5,
          gainDecibels: double.nan,
          platform: OutputPlatform.desktop,
        ),
        0.0,
      );
      expect(
        computeEffectiveOutputVolume(
          userVolume: 2.0,
          duckFactor: 1.0,
          gainDecibels: double.nan,
          platform: OutputPlatform.desktop,
        ),
        1.0,
      );
    });

    test('Android 辅助函数：增强器目标增益与启用状态', () {
      expect(androidEnhancerTargetGain(6), 6);
      expect(androidEnhancerTargetGain(-6), 0);
      expect(androidEnhancerEnabled(6), isTrue);
      expect(androidEnhancerEnabled(-6), isFalse);
      expect(androidEnhancerEnabled(0), isFalse);
    });
  });

  // 服务层集成：验证 _applyOutputLevel 经串行队列 + 代际号，
  // 最后一次调用设定的音量一定生效（含未 await 的交叉调用）。
  group('AudioPlayerService 音量应用竞态', () {
    late _FakePlayer player;
    late _TestService service;

    setUp(() {
      player = _FakePlayer();
      service = _TestService(player);
    });

    test('setVolume 最终写入有效音量', () async {
      await service.setVolume(0.4);
      expect(player.lastVolume, closeTo(0.4, 1e-9));
    });

    test('duck 0.0 写入精确 0.0，restore 后恢复', () async {
      await service.setVolume(0.8);
      service.setDuckVolume(0.0);
      await service.flushOutputQueue();
      expect(player.lastVolume, 0.0);

      service.restoreDuckVolume();
      await service.flushOutputQueue();
      expect(player.lastVolume, closeTo(0.8, 1e-9));
    });

    test('交叉未 await 调用：最后一次 duck 状态胜出', () async {
      await service.setVolume(1.0);
      // 连续排队：先压到 0，再恢复；队列尾部必须落在恢复值。
      service.setDuckVolume(0.0);
      service.restoreDuckVolume();
      await service.flushOutputQueue();
      expect(player.lastVolume, closeTo(1.0, 1e-9));
    });

    test('增益更新后音量按增益链重算', () async {
      await service.setVolume(1.0);
      await service.updateAudioGain(-6);
      expect(
        player.lastVolume,
        closeTo(AudioGainSettings.linearMultiplier(-6), 1e-9),
      );
    });
  });
}

class _FakePlayer extends Fake implements AudioPlayer {
  final volumes = <double>[];
  double? lastVolume;

  @override
  Future<void> setVolume(double volume) async {
    lastVolume = volume;
    volumes.add(volume);
  }

  @override
  bool playing = false;
  @override
  ProcessingState processingState = ProcessingState.ready;
  @override
  PlayerState get playerState => PlayerState(playing, processingState);
  @override
  Stream<PlayerState> get playerStateStream => const Stream.empty();
  @override
  Stream<Duration> get positionStream => const Stream.empty();
  @override
  Stream<Duration?> get durationStream => const Stream.empty();
  @override
  Duration get position => Duration.zero;
  @override
  Duration? get duration => const Duration(minutes: 1);
}

class _TestService extends AudioPlayerService {
  _TestService(super.player) : super.forTesting();

  @override
  Future<void> persistPlaybackPosition() async {}

  /// 暴露私有队列尾部：等待上一次排队的音量应用完成。
  Future<void> flushOutputQueue() => flushOutputLevel();
}
