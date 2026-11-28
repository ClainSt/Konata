import 'dart:async';
import 'dart:io';

import 'package:engine_playback/engine_playback.dart';

import 'pcm_fidelity_audit.dart';

/// 在应用会话全部关闭后逐一探测真实 Android 音频后端，保持静音和安全链。
/// 这只验证原生库和设备可用性，不替代应用默认回退路径或物理音频测量。
Future<Map<String, Object?>> auditAndroidAudioBackends({
  required Directory configDir,
  required File fixture,
}) async {
  final results = <String, Object?>{};
  for (final backend in ['aaudio', 'audiotrack', 'opensles']) {
    final client = FfiLibMpvClient.create();
    StreamSubscription<MpvClientEvent>? subscription;
    var errors = 0;
    var audioReconfigs = 0;
    int? endError;
    var step = 'preinit';
    final result = <String, Object?>{};
    try {
      MpvQualityProfile.applyPreInitAudioOptions(
        client,
        config: const PlaybackQualityConfig(),
        mpvConfigDir: configDir,
      );
      void check(int rc, String action) {
        if (rc < 0) throw StateError('$action：${client.errorString(rc)}');
      }

      check(client.setOptionString('ao', backend), '指定后端');
      check(client.setOptionString('config', 'no'), '隔离配置');
      check(client.setOptionString('mute', 'yes'), '启播静音');
      check(client.setOptionString('volume', '10'), '安全音量');
      check(client.setOptionString('pause', 'yes'), '启播暂停');
      step = 'initialize';
      check(client.initialize(), '初始化');
      final plan = AudiophileSafetyPolicy.buildPlan(
        requestedMode: AudioOutputRouteMode.sharedResampled,
        safetyState: const AudioDeviceSafetyState(),
        upstreamDspFilters: const ['lavfi=[volume=0dB]'],
      );
      MpvQualityProfile.applyAudiophileSafetyChain(client, plan: plan);
      final af = client.getPropertyString('af') ?? '';
      if (!plan.safetyLimiterEngaged || !af.contains('alimiter')) {
        throw StateError('末级安全链未确认');
      }
      subscription = client.events.listen((event) {
        if (event is MpvAudioReconfigEvent) audioReconfigs++;
        if (event is MpvEndFileEvent &&
            event.reason == MpvEndFileReason.error) {
          endError = event.errorCode;
        }
        if (event is MpvLogMessageEvent &&
            event.prefix.startsWith('ao') &&
            ['error', 'fatal'].contains(event.level)) {
          errors++;
        }
      });
      client.requestLogMessages('warn');
      step = 'load';
      check(client.command(['loadfile', fixture.path, 'replace']), '装载测试源');
      check(client.setPropertyFlag('pause', false), '恢复时钟');
      step = 'negotiate';
      final watch = Stopwatch()..start();
      double? firstPosition;
      double? lastPosition;
      while (watch.elapsed < const Duration(seconds: 8) && endError == null) {
        final position = client.getPropertyDouble('time-pos');
        final actual = client.getPropertyString('current-ao');
        if (actual == backend &&
            client.getPropertyInt64('audio-out-params/samplerate') != null &&
            position != null) {
          firstPosition ??= position;
          lastPosition = position;
          if (position - firstPosition > 0.5) break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      result.addAll(captureAudioRouteEvidence(client));
      result['clockDelta'] = firstPosition == null || lastPosition == null
          ? null
          : lastPosition - firstPosition;
      result['safetyLimiterEngaged'] = plan.safetyLimiterEngaged;
      result['muted'] = client.getPropertyFlag('mute');
      final ok =
          result['backend'] == backend &&
          (result['clockDelta'] as double? ?? 0) > 0.5 &&
          result['outputRate'] != null &&
          result['outputChannels'] != null &&
          result['muted'] == true;
      result['status'] = ok ? 'confirmed' : 'not_confirmed';
      if (!ok) result['detail'] = '指定后端未在时限内确认真实输出及推进';
    } catch (error) {
      // 不将初始化错误或超时一概解释为设备不支持。
      result['status'] = 'not_confirmed';
      result['detail'] = '$step：$error';
    } finally {
      result['audioReconfigEvents'] = audioReconfigs;
      result['nativeAudioErrorCount'] = errors;
      if (endError != null) result['endErrorCode'] = endError;
      if (client.isInitialized && !client.isDisposed) {
        client.setPropertyFlag('mute', true);
        client.setPropertyFlag('pause', true);
      }
      await subscription?.cancel();
      await client.dispose();
      result['disposed'] = client.isDisposed;
    }
    results[backend] = result;
  }
  return results;
}
