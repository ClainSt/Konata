import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/video_playback_preferences.dart';

/// 播放器和设置页共享开关、服务地址提示和授权状态。
class AutoCloudSubsetTile extends StatelessWidget {
  const AutoCloudSubsetTile({super.key, required this.prefs, required this.store});

  final VideoPlaybackPreferences prefs;
  final VideoPlaybackPreferencesStore store;

  @override
  Widget build(BuildContext context) {
    final endpoint = prefs.configuredSubsetEndpoint;
    final enabled = prefs.enableCloudSubset;
    return AdaptiveSettingTile.toggle(
      switchKey: const ValueKey('settings_autoCloudSubset'),
      title: '每集自动子集化',
      subtitle: !enabled
          ? '请先在「播放与解码」中启用云端字体子集化。'
          : endpoint == null
          ? '请先在「播放与解码」中授权子集化服务。'
          : '子集化会将选中的外挂 ASS 字幕正文发送至 ${endpoint.host}。处理期间保留原字幕。',
      value: enabled && prefs.autoCloudSubset,
      onChanged: endpoint != null || prefs.autoCloudSubset
          ? (value) => store.update((current) => current.copyWith(autoCloudSubset: value))
          : null,
    );
  }
}
