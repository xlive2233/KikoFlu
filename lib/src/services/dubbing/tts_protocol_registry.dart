// 协议适配器注册表（方案 §2.2）：protocol → 适配器实例；附带中文标识与说明文案。
import '../../models/tts_provider.dart';
import 'custom_http_template_adapter.dart';
import 'elevenlabs_adapter.dart';
import 'fish_audio_adapter.dart';
import 'minimax_adapter.dart';
import 'openai_speech_adapter.dart';
import 'tts_protocol_adapter.dart';

class TtsProtocolRegistry {
  TtsProtocolRegistry({List<TtsProtocolAdapter>? adapters}) {
    if (adapters != null && adapters.isNotEmpty) {
      for (final adapter in adapters) {
        _adapters[adapter.protocol] = adapter;
      }
    } else {
      _adapters.addAll(<TtsProtocolType, TtsProtocolAdapter>{
        TtsProtocolType.fishAudio: const FishAudioAdapter(),
        TtsProtocolType.openAiCompatible: const OpenAiCompatSpeechAdapter(),
        TtsProtocolType.elevenLabs: const ElevenLabsAdapter(),
        TtsProtocolType.miniMax: const MiniMaxAdapter(),
        TtsProtocolType.customHttp: const CustomHttpTemplateAdapter(),
      });
    }
  }

  final Map<TtsProtocolType, TtsProtocolAdapter> _adapters = {};

  TtsProtocolAdapter adapterFor(TtsProtocolType protocol) {
    final adapter = _adapters[protocol];
    if (adapter == null) {
      throw TtsException(message: '未注册的 TTS 协议: ${protocol.preferenceValue}');
    }
    return adapter;
  }

  /// 协议中文展示名。
  static String labelOf(TtsProtocolType protocol) => switch (protocol) {
        TtsProtocolType.fishAudio => 'Fish Audio',
        TtsProtocolType.openAiCompatible => 'OpenAI 兼容语音',
        TtsProtocolType.elevenLabs => 'ElevenLabs（待实现）',
        TtsProtocolType.miniMax => 'MiniMax（待实现）',
        TtsProtocolType.customHttp => '自定义 HTTP 模板',
      };

  /// 协议中文说明（设置页副标题用）。
  static String descriptionOf(TtsProtocolType protocol) => switch (protocol) {
        TtsProtocolType.fishAudio => 'Fish Audio 原生协议，支持即时音色克隆与参考音色合成',
        TtsProtocolType.openAiCompatible =>
          '标准 /audio/speech 接口；默认仅预设音色，配置扩展字段后可克隆',
        TtsProtocolType.elevenLabs => 'ElevenLabs 协议，适配器尚未实现，仅可保存配置',
        TtsProtocolType.miniMax => 'MiniMax 协议，适配器尚未实现，仅可保存配置',
        TtsProtocolType.customHttp => '通过 URL/请求体模板对接任意 HTTP TTS 接口',
      };
}
