import 'package:engine_playback/engine_playback.dart';

import '../data/audio_playback_models.dart';

/// 播放器和设置页依据同一会话快照展示输出方案，避免将偏好或加载中的旧状态当作硬件核验结果。
extension AudioOutputStatus on AudioPlaybackSnapshot {
  bool get outputReady => isActive && (status == AudioPlaybackStatus.playing || status == AudioPlaybackStatus.paused);

  bool get limiterConfigured => outputReady && audiophilePlan.safetyLimiterEngaged;

  bool get directOutputRequested =>
      audiophilePlan.routeMode == AudioOutputRouteMode.exclusiveAudioOutput ||
      audiophilePlan.routeMode == AudioOutputRouteMode.androidBitPerfectUsb;

  String get outputRouteLabel => switch (audiophilePlan.routeMode) {
    AudioOutputRouteMode.sharedResampled => '系统共享重采样',
    AudioOutputRouteMode.exclusiveAudioOutput => '桌面独占直通',
    AudioOutputRouteMode.bitstreamPassthrough => 'HDMI / S/PDIF 透传',
    AudioOutputRouteMode.androidBitPerfectUsb => 'USB DAC 逐位直通',
  };

  ({String badge, String detail}) get safetyStatus {
    if (!isActive || status == AudioPlaybackStatus.idle) {
      return (badge: '未播放', detail: '内置播放器开始播放后显示限幅状态。外部播放器自行管理输出。');
    }
    if (!outputReady) {
      return (badge: '暂不可用', detail: '等待内置播放器建立音频输出。');
    }
    final plan = audiophilePlan;
    if (plan.routeMode == AudioOutputRouteMode.bitstreamPassthrough) {
      return (badge: '源码透传', detail: '源码透传模式不使用软件限幅。');
    }
    if (plan.routeMode == AudioOutputRouteMode.sharedResampled) {
      return plan.safetyLimiterEngaged
          ? (badge: '已配置限幅', detail: '共享输出已配置 -12 dBFS 末级限幅。')
          : (badge: '共享输出', detail: '当前未使用末级限幅。启用正向增益时会自动配置。');
    }
    final safety = audiophileSafetyState;
    if (safety.allowFullScaleBypass && !plan.safetyLimiterEngaged) {
      return (badge: '已解锁', detail: '本次会话已解除限幅，可随时重新锁定。');
    }
    final limiter = plan.safetyLimiterEngaged ? '已配置 -12 dBFS 限幅。' : '未配置末级限幅。';
    return safety.isBackendMeterVerified
        ? (badge: '待确认', detail: '$limiter当前设备已通过物理电平核验，可确认本次会话解锁。')
        : (badge: '满幅锁定', detail: '$limiter当前设备尚未通过物理电平核验。');
  }
}
