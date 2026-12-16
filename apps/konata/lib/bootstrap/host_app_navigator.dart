import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'host_playback_routes.dart';

/// 宿主原生路由导航适配器（实现 [AppNavigator]，跨业务包仅传递强类型标识）。
final class HostAppNavigator implements AppNavigator {
  /// 创建宿主导航适配器。
  HostAppNavigator({
    required this.navigatorKey,
    required this.onSwitchNavSection,
    this.onOpenSettingsSection,
    this.onVideoStageVisibilityChanged,
    this.onAudioStageVisibilityChanged,
    this.onShowMessage,
    this.hasVideoFeature = true,
    this.hasAudioFeature = true,
    this.hasDetailFeature = true,
  });

  /// 顶层原生路由导航键。
  final GlobalKey<NavigatorState> navigatorKey;

  /// 切换顶层主导航分区回调。
  final void Function(String sectionId) onSwitchNavSection;

  /// 透传目标设置子面板定位回调（供 `openSettings(sectionId: ...)` 精确定位）。
  final void Function(String? sectionId)? onOpenSettingsSection;

  /// 全屏视频舞台显隐变化回调（用于全屏覆盖时隐藏悬浮小窗并接管返回键）。
  final ValueChanged<bool>? onVideoStageVisibilityChanged;

  /// 全屏音频舞台显隐变化回调（用于全屏展示时隐藏悬浮迷你唱片并接管返回键）。
  final ValueChanged<bool>? onAudioStageVisibilityChanged;

  /// 宿主轻提示回调。
  final void Function(String message)? onShowMessage;

  /// 宿主是否已注册视频播放模块。
  final bool hasVideoFeature;

  /// 宿主是否已注册音频播放模块。
  final bool hasAudioFeature;

  /// 宿主是否已注册作品详情模块。
  final bool hasDetailFeature;

  final _detailRoutes = <({WorkId workId, String? tab}), Route<void>>{};

  @override
  Future<void> switchNavSection(String sectionId) async {
    final nav = navigatorKey.currentState;
    if (nav != null && nav.canPop()) {
      nav.popUntil((route) => route.isFirst);
    }
    onSwitchNavSection(sectionId);
  }

  @override
  Future<void> openWorkDetail(WorkId workId, {String? initialTabId}) async {
    if (!hasDetailFeature) {
      onShowMessage?.call('作品详情功能未启用');
      return;
    }
    final nav = navigatorKey.currentState;
    if (nav == null) return;
    // 同一入口的重复请求共用退出结果，拆分后打开新作品仍有独立返回路径。
    final key = (workId: workId, tab: initialTabId);
    final active = _detailRoutes[key];
    if (active != null && active.navigator == nav && active.isCurrent) {
      await active.popped;
      return;
    }
    final route = CupertinoPageRoute<void>(
      settings: RouteSettings(name: 'work_detail/${workId.value}'),
      builder: (_) => Material(
        type: MaterialType.transparency,
        child: buildWorkDetailRoutePage(workId: workId, initialTabId: initialTabId),
      ),
    );
    _detailRoutes[key] = route;
    try {
      await nav.push<void>(route);
    } finally {
      if (identical(_detailRoutes[key], route)) _detailRoutes.remove(key);
    }
  }

  @override
  Future<void> openVideoPlayer({
    required WorkId workId,
    EpisodeId? episodeId,
    VariantId? variantId,
    int? initialPositionSeconds,
    bool initialPlaying = true,
  }) async {
    if (!hasVideoFeature) {
      onShowMessage?.call('视频播放功能未启用');
      return;
    }
    await _pushPlayer(
      name: 'video_player/${workId.value}',
      onVisibilityChanged: onVideoStageVisibilityChanged,
      build: (close) => buildVideoPlayerRoutePage(
        workId: workId,
        episodeId: episodeId,
        variantId: variantId,
        initialPositionSeconds: initialPositionSeconds,
        initialPlaying: initialPlaying,
        hasAudioFeature: hasAudioFeature,
        onClosePage: close,
      ),
    );
  }

  @override
  Future<void> openAudioPlayer({
    required WorkId workId,
    VariantId? variantId,
    int? initialCueTrackIndex,
    int? initialPositionSeconds,
  }) async {
    await _pushAudioStage(
      workId: workId,
      variantId: variantId,
      initialCueTrackIndex: initialCueTrackIndex,
      initialPositionSeconds: initialPositionSeconds,
    );
  }

  /// 从悬浮迷你唱片回弹展开当前已激活的音频全屏舞台（不重建既有解码会话）。
  Future<void> expandActiveAudioStage() async {
    await _pushAudioStage();
  }

  Future<void> _pushAudioStage({
    WorkId? workId,
    VariantId? variantId,
    int? initialCueTrackIndex,
    int? initialPositionSeconds,
  }) async {
    if (!hasAudioFeature) {
      onShowMessage?.call('音频播放功能未启用');
      return;
    }
    await _pushPlayer(
      name: workId == null ? 'audio_player/active' : 'audio_player/${workId.value}',
      onVisibilityChanged: onAudioStageVisibilityChanged,
      build: (close) => buildAudioPlayerRoutePage(
        workId: workId,
        variantId: variantId,
        initialCueTrackIndex: initialCueTrackIndex,
        initialPositionSeconds: initialPositionSeconds,
        hasVideoFeature: hasVideoFeature,
        onClosePage: close,
      ),
    );
  }

  CupertinoPageRoute<void>? _playerRoute;

  /// 弹窗和内嵌侧栏先处理返回；异步关闭会话后仍只退出原播放器。
  VoidCallback? get playerBackAction {
    final route = _playerRoute;
    if (route == null || !route.isCurrent || route.popDisposition != RoutePopDisposition.pop) return null;
    return () => _closePlayer(route);
  }

  void _closePlayer(CupertinoPageRoute<void> route) {
    final nav = route.navigator;
    if (nav == null || !route.isActive || !identical(_playerRoute, route)) return;
    if (route.isCurrent) {
      nav.pop();
    } else {
      nav.removeRoute(route);
    }
  }

  Future<void> _pushPlayer({
    required String name,
    required ValueChanged<bool>? onVisibilityChanged,
    required Widget Function(VoidCallback close) build,
  }) async {
    final nav = navigatorKey.currentState;
    if (nav == null) return;
    // 同一事件中先关闭再播放时，等旧舞台清理显隐标记后再接收请求。
    final exiting = _playerRoute;
    if (exiting != null && !exiting.isActive) {
      await exiting.popped;
      if (!nav.mounted) return;
    }
    // 连点和小窗回弹共享同一次退场，避免多个舞台争用同一播放会话。
    final active = _playerRoute;
    if (active != null) {
      await active.popped;
      return;
    }
    late final CupertinoPageRoute<void> route;
    route = CupertinoPageRoute<void>(
      settings: RouteSettings(name: name),
      builder: (_) => Material(type: MaterialType.transparency, child: build(() => _closePlayer(route))),
    );
    _playerRoute = route;
    try {
      final popped = nav.push<void>(route);
      onVisibilityChanged?.call(true);
      await popped;
    } finally {
      _playerRoute = null;
      onVisibilityChanged?.call(false);
    }
  }

  @override
  Future<void> openSettings({String? sectionId}) async {
    onOpenSettingsSection?.call(sectionId);
    await switchNavSection('settings');
  }

  @override
  Future<bool> pop() async {
    final nav = navigatorKey.currentState;
    if (nav == null || !nav.canPop()) return false;
    nav.pop();
    return true;
  }
}
