import 'dart:async';
import 'dart:math' as math;

import 'package:engine_playback/engine_playback.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../state/video_playback_controller.dart';
import '../state/video_playback_state.dart';
import 'video_playback_capsule.dart';
import 'video_probe_overlay.dart';
import 'video_side_sheet.dart';

part 'embedded_video_overlays_hud.dart';

/// 内置全屏视频播放舞台的顶底单层毛玻璃浮层、字幕底栏避让与快捷键、滚轮调音协调组件。
///
/// 暂停时唤醒控制栏，播放与暂停共用空闲倒计时，收起时卸除底部高频进度监听组件树，
/// 同时同步恢复 `libmpv` 字幕原始定位，确保全屏稳态观看期间零后台定时器与零进度重绘开销。
class EmbeddedVideoOverlays extends StatefulWidget {
  /// 创建视频舞台交互浮层。
  const EmbeddedVideoOverlays({
    super.key,
    required this.controller,
    required this.onExitRequested,
    this.playerSidePanels = const <PlayerSidePanelContribution>[],
    this.onEnterMiniRequested,
    this.autoHideDelay = KonataPlaybackTokens.cursorIdleFadeDelay,
    this.isTouchPlatform = false,
    this.screenLocked = false,
    this.probeCutoutPadding = EdgeInsets.zero,
    this.onHudVisibilityChanged,
  });

  /// 视频播放核心状态控制器。
  final VideoPlaybackController controller;

  /// 用户点击返回按钮或按下退出快捷键时的回调。
  final VoidCallback onExitRequested;

  /// 用户点击切换至迷你小窗模式时的回调。
  final VoidCallback? onEnterMiniRequested;

  /// 外部业务包声明并待挂载的视频扩展侧栏贡献列表。
  final List<PlayerSidePanelContribution> playerSidePanels;

  /// 控制条无操作自动隐藏倒计时。
  final Duration autoHideDelay;

  /// 当前是否按触屏密度与交互习惯渲染控件。
  final bool isTouchPlatform;

  /// 当前是否处于触屏防误触锁定态（锁定时隐藏顶底胶囊并立即复原字幕位置）。
  final bool screenLocked;

  /// 视频根视口按开孔计算的对称安全边距。
  final EdgeInsets probeCutoutPadding;

  /// 当控制层真实显隐状态变更时通知外层（用于同步左侧防误触锁钮可见性）。
  final ValueChanged<bool>? onHudVisibilityChanged;

  @override
  State<EmbeddedVideoOverlays> createState() => _EmbeddedVideoOverlaysState();
}

class _EmbeddedVideoOverlaysState extends State<EmbeddedVideoOverlays> {
  static const double _kSubtitleBreathingGapDp = 16.0;

  final FocusNode _focusNode = FocusNode(debugLabel: 'embedded_video_hud');
  final FocusNode _probeDetailsFocus = FocusNode(debugLabel: 'video_probe_all');
  final FocusNode _probeTopDetailsFocus = FocusNode(debugLabel: 'video_probe_all_top');
  Object? _probeTopOwner;
  Future<void> Function(FocusNode)? _openProbeFromTop;
  final GlobalKey _bottomCapsuleKey = GlobalKey();

  Timer? _autoHideTimer;
  Timer? _wheelOsdTimer;
  bool _hudVisible = true;
  final _pressedPointers = <int>{};
  Offset? _lastHoverPosition;
  bool _screenshotMenuOpen = false;
  bool _routeCovered = false;
  bool _wheelOsdVisible = false;
  int _volumeRevealPulse = 0;
  VideoSideSheetTab? _activeSheetTab;
  bool? _lastIsPlaying;
  double _lastViewportHeight = 0.0;
  double _lastBottomOffset = 0.0;
  bool? _lastReportedHudVisible;
  bool _hudVisibilitySyncQueued = false;

  bool get _effectiveHudVisible => _hudVisible && !widget.screenLocked;

  // 未就绪和播放失败时保留操作入口，不把这两种状态当作用户暂停。
  bool? get _playingForAutoHide {
    final state = widget.controller.state;
    // 接力时主画面没有可点按唤回的内置手势层，保留状态、退出和切集入口。
    if (state.isExternalRelayActive) return null;
    if (state.isPlaying) return true;
    if (state.currentBundle == null || state.isInitializing || state.errorMessage != null) return null;
    return false;
  }

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    _lastIsPlaying = _playingForAutoHide;
    _scheduleHudVisibilitySync();
    _syncAutoHideTimer();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 查看完整统计等弹窗时保留原有胶囊布局，返回舞台再重新计时。
    final covered = ModalRoute.isCurrentOf(context) == false;
    if (_routeCovered != covered) {
      _routeCovered = covered;
      _syncAutoHideTimer();
    }
    final mq = MediaQuery.maybeOf(context);
    if (mq != null && mq.size.height > 0) {
      _lastViewportHeight = mq.size.height;
      _lastBottomOffset = _resolveBottomCapsuleMargin(mq.padding.bottom);
      _syncSubtitleHudLift();
    }
  }

  @override
  void didUpdateWidget(covariant EmbeddedVideoOverlays oldWidget) {
    super.didUpdateWidget(oldWidget);
    final changedController = oldWidget.controller != widget.controller;
    final changedLock = oldWidget.screenLocked != widget.screenLocked;
    if (changedController) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
      _lastIsPlaying = _playingForAutoHide;
    }
    if (changedController || changedLock) {
      _pressedPointers.clear();
      _lastHoverPosition = null;
      _lastReportedHudVisible = _effectiveHudVisible;
      _scheduleHudVisibilitySync();
      _syncSubtitleHudLift();
    }
    if (changedController || changedLock || oldWidget.autoHideDelay != widget.autoHideDelay) {
      _syncAutoHideTimer();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onControllerChanged);
    widget.controller.setHudVisible(false);
    widget.controller.updateHudSubtitleLift(
      hudVisible: false,
      bottomCapsuleOccupiedHeight: 0.0,
      viewportHeight: _lastViewportHeight,
    );
    _autoHideTimer?.cancel();
    _autoHideTimer = null;
    _wheelOsdTimer?.cancel();
    _wheelOsdTimer = null;
    _probeTopDetailsFocus.dispose();
    _probeDetailsFocus.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  /// 挂载、重挂载与锁定属性更新发生在构建阶段，探针通知必须在本帧结束后发布。
  /// 合并同帧请求并读取当前控制器与显隐状态，卸载后不再唤醒旧会话。
  void _scheduleHudVisibilitySync() {
    if (_hudVisibilitySyncQueued) return;
    _hudVisibilitySyncQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _hudVisibilitySyncQueued = false;
      if (!mounted) return;
      widget.controller.setHudVisible(_effectiveHudVisible);
    });
  }

  double _resolveBottomCapsuleMargin(double safeBottom) {
    if (widget.isTouchPlatform) {
      return math.max(safeBottom, 14.0);
    }
    return KonataPlaybackTokens.capsuleBottomOffset;
  }

  double _resolveMeasuredBottomCapsuleHeight() {
    final ctx = _bottomCapsuleKey.currentContext;
    if (ctx != null) {
      final box = ctx.findRenderObject();
      if (box is RenderBox && box.hasSize && box.size.height > 0) {
        return box.size.height;
      }
    }
    return VideoPlaybackCapsule.capsuleHeight;
  }

  void _syncSubtitleHudLift({double? viewportHeightOverride, double? bottomOffsetOverride}) {
    final viewportHeight = viewportHeightOverride ?? _lastViewportHeight;
    final bottomOffset = bottomOffsetOverride ?? _lastBottomOffset;
    if (viewportHeightOverride != null) {
      _lastViewportHeight = viewportHeightOverride;
    }
    if (bottomOffsetOverride != null) {
      _lastBottomOffset = bottomOffsetOverride;
    }

    final shouldLift = _effectiveHudVisible && !widget.controller.state.audioOnlyMode;
    final occupiedHeight = shouldLift
        ? (bottomOffset + _resolveMeasuredBottomCapsuleHeight() + _kSubtitleBreathingGapDp)
        : 0.0;
    widget.controller.updateHudSubtitleLift(
      hudVisible: shouldLift,
      bottomCapsuleOccupiedHeight: occupiedHeight,
      viewportHeight: viewportHeight,
    );
  }

  void _notifyHudVisibilityChanged() {
    final effective = _effectiveHudVisible;
    if (_lastReportedHudVisible == effective) return;
    _lastReportedHudVisible = effective;
    widget.onHudVisibilityChanged?.call(effective);
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final nowPlaying = _playingForAutoHide;
    if (nowPlaying != _lastIsPlaying) {
      _lastIsPlaying = nowPlaying;
      if (nowPlaying != true) {
        _revealHud();
      } else {
        _syncAutoHideTimer();
      }
    }
  }

  bool get _canAutoHide =>
      _effectiveHudVisible &&
      _lastIsPlaying != null &&
      !_routeCovered &&
      _activeSheetTab == null &&
      _pressedPointers.isEmpty &&
      !_screenshotMenuOpen;

  void _syncAutoHideTimer() {
    _autoHideTimer?.cancel();
    _autoHideTimer = null;
    if (!_canAutoHide) return;
    _autoHideTimer = Timer(widget.autoHideDelay, () {
      if (mounted && _canAutoHide) _setHudVisible(false);
    });
  }

  void _setHudVisible(bool visible) {
    if (_hudVisible == visible) return;
    setState(() => _hudVisible = visible);
    widget.controller.setHudVisible(_effectiveHudVisible);
    _syncSubtitleHudLift();
    _notifyHudVisibilityChanged();
    if (!_effectiveHudVisible) _pressedPointers.clear();
    _syncAutoHideTimer();
  }

  void _revealHud() {
    if (widget.screenLocked) return;
    if (!_hudVisible) {
      _setHudVisible(true);
    } else {
      _syncAutoHideTimer();
    }
  }

  /// 供外层触控手势层切换控制层显示或隐藏状态。
  void toggleHudVisibility() {
    if (widget.screenLocked) return;
    _setHudVisible(!_hudVisible);
  }

  /// 画布和音量浮窗共用一次倒计时。按住进度条或音量条时暂停，最后一个指针松开后重新计时。
  void _onHudPointer(PointerEvent event) {
    if (widget.screenLocked) return;
    if (event is PointerHoverEvent) {
      if (widget.isTouchPlatform || event.synthesized) return;
      // 相对上次有效移动累计位移，过滤微小抖动的同时保留慢速移动。
      final last = _lastHoverPosition;
      if (last != null && (event.position - last).distanceSquared < 4) return;
      _lastHoverPosition = event.position;
      _revealHud();
    } else if (event is PointerDownEvent) {
      if (_effectiveHudVisible && _pressedPointers.add(event.pointer)) _syncAutoHideTimer();
    } else if (_pressedPointers.remove(event.pointer)) {
      _syncAutoHideTimer();
    }
  }

  void _openSheet(VideoSideSheetTab tab) {
    if (widget.screenLocked) return;
    setState(() {
      _activeSheetTab = tab;
      _hudVisible = true;
    });
    widget.controller.setHudVisible(true);
    widget.controller.setSideSheetOpen(true);
    _syncSubtitleHudLift();
    _notifyHudVisibilityChanged();
    _syncAutoHideTimer();
  }

  void _closeSheet() {
    if (_activeSheetTab == null) return;
    setState(() => _activeSheetTab = null);
    widget.controller.setSideSheetOpen(false);
    _syncAutoHideTimer();
    _focusNode.requestFocus();
  }

  void _handleMouseWheelScroll(double scrollDeltaY) {
    if (scrollDeltaY == 0 ||
        widget.screenLocked ||
        _activeSheetTab != null ||
        widget.controller.state.isExternalRelayActive) {
      return;
    }
    final step = scrollDeltaY < 0 ? KonataPlaybackTokens.wheelVolumeStep : -KonataPlaybackTokens.wheelVolumeStep;
    widget.controller.setVolume(widget.controller.state.volume + step);
    _syncAutoHideTimer();
    _wheelOsdTimer?.cancel();
    setState(() {
      _wheelOsdVisible = true;
      _volumeRevealPulse++;
    });
    _wheelOsdTimer = Timer(KonataPlaybackTokens.wheelVolumeOsdDuration, () {
      if (mounted) {
        setState(() => _wheelOsdVisible = false);
      }
    });
  }

  /// 截图菜单与快捷键共用控制器的双模式原画截图入口。
  Future<void> _showScreenshotMenu(BuildContext anchor) async {
    if (_screenshotMenuOpen) return;
    _screenshotMenuOpen = true;
    _syncAutoHideTimer();
    final controller = widget.controller;
    try {
      final selected = await showKonataGlassMenu<ScreenshotCaptureMode>(
        anchorContext: anchor,
        items: [for (final mode in ScreenshotCaptureMode.values) KonataGlassMenuItem(value: mode, label: mode.label)],
      );
      if (mounted && identical(widget.controller, controller) && !widget.screenLocked && selected != null) {
        await controller.captureScreenshot(mode: selected);
      }
    } finally {
      _screenshotMenuOpen = false;
      if (mounted) _syncAutoHideTimer();
    }
  }

  void _updateProbeTopAction(Object owner, Future<void> Function(FocusNode)? action) {
    if (!mounted || (action == null && !identical(_probeTopOwner, owner))) {
      return;
    }
    setState(() {
      _probeTopOwner = action == null ? null : owner;
      _openProbeFromTop = action;
    });
  }

  KeyEventResult _handleKeyEvent(FocusNode _, KeyEvent event) {
    if (widget.screenLocked) return KeyEventResult.ignored;
    if (event is KeyDownEvent) {
      final key = event.logicalKey;
      if (widget.controller.state.isExternalRelayActive &&
          key != LogicalKeyboardKey.escape &&
          key != LogicalKeyboardKey.keyF) {
        return KeyEventResult.ignored;
      }
      final shift = HardwareKeyboard.instance.isShiftPressed;
      if (key == LogicalKeyboardKey.space) {
        unawaited(widget.controller.togglePlayPause());
        _revealHud();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowLeft) {
        unawaited(widget.controller.seekRelativeSeconds(shift ? -85 : -5));
        _revealHud();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowRight) {
        unawaited(widget.controller.seekRelativeSeconds(shift ? 85 : 5));
        _revealHud();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowUp) {
        widget.controller.setVolume(widget.controller.state.volume + 5);
        _revealHud();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.arrowDown) {
        widget.controller.setVolume(widget.controller.state.volume - 5);
        _revealHud();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyM) {
        widget.controller.toggleMute();
        _revealHud();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyS) {
        unawaited(
          widget.controller.captureScreenshot(
            mode: shift ? ScreenshotCaptureMode.withSubtitles : ScreenshotCaptureMode.pureVideo,
          ),
        );
        _revealHud();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.keyF) {
        unawaited(widget.controller.toggleFullscreen());
        _revealHud();
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.tab) {
        if (shift || !_focusNode.hasPrimaryFocus) return KeyEventResult.ignored;
        final detailEntry = _probeDetailsFocus.context != null
            ? _probeDetailsFocus
            : _probeTopDetailsFocus.context != null
            ? _probeTopDetailsFocus
            : null;
        if (detailEntry != null && detailEntry.canRequestFocus) {
          detailEntry.requestFocus();
          return KeyEventResult.handled;
        }
        widget.controller.setProbeOverlayVisible(!widget.controller.state.probeOverlayVisible);
        return KeyEventResult.handled;
      }
      if (key == LogicalKeyboardKey.escape) {
        if (_activeSheetTab != null) {
          _closeSheet();
        } else if (widget.controller.state.isFullscreen) {
          unawaited(widget.controller.toggleFullscreen());
        } else {
          widget.onExitRequested();
        }
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final showHud = _effectiveHudVisible;
    final showDesktopCursor = widget.isTouchPlatform || showHud || _activeSheetTab != null;

    return Focus(
      focusNode: _focusNode,
      autofocus: true,
      onKeyEvent: _handleKeyEvent,
      child: MouseRegion(
        hitTestBehavior: HitTestBehavior.translucent,
        cursor: showDesktopCursor ? SystemMouseCursors.basic : SystemMouseCursors.none,
        onHover: _onHudPointer,
        child: Listener(
          behavior: HitTestBehavior.translucent,
          onPointerDown: _onHudPointer,
          onPointerUp: _onHudPointer,
          onPointerCancel: _onHudPointer,
          onPointerSignal: (signal) => KonataWheel.vertical(signal, _handleMouseWheelScroll),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final mq = MediaQuery.maybeOf(context);
              final safe = mq?.padding ?? EdgeInsets.zero;
              final stageHeight = constraints.maxHeight.isFinite && constraints.maxHeight > 0
                  ? constraints.maxHeight
                  : (mq?.size.height ?? 0.0);
              final bottomOffset = _resolveBottomCapsuleMargin(safe.bottom);

              if ((stageHeight - _lastViewportHeight).abs() > 0.5 || (bottomOffset - _lastBottomOffset).abs() > 0.5) {
                _lastViewportHeight = stageHeight;
                _lastBottomOffset = bottomOffset;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) {
                    _syncSubtitleHudLift(viewportHeightOverride: stageHeight, bottomOffsetOverride: bottomOffset);
                  }
                });
              }

              return ListenableBuilder(
                listenable: widget.controller,
                builder: (context, _) {
                  final state = widget.controller.state;
                  final showProbe = state.probeOverlayVisible && !widget.screenLocked && !state.isExternalRelayActive;
                  final progressSource = (state.currentEpisode.id, state.currentVariant.id);
                  final workTitle = state.currentWork?.title.trim() ?? '';
                  final epTitle = EpisodeTitleFormatter.formatCardTitle(
                    episode: state.currentEpisode.toSummaryView(),
                    workTitle: workTitle,
                    workMediaType: state.currentWork?.tmdbMediaType,
                    mainEpisodeCount: state.currentBundle?.mainEpisodes.length,
                  );
                  final headerTitle = epTitle;

                  final topInset = math.max(safe.top, 12.0);
                  final horizontalInset = math.max(math.max(safe.left, safe.right), 14.0);
                  final skipBottom = bottomOffset + VideoPlaybackCapsule.capsuleHeight + _kSubtitleBreathingGapDp;

                  return Stack(
                    fit: StackFit.expand,
                    children: [
                      if (showHud || showProbe)
                        CustomMultiChildLayout(
                          delegate: _VideoHudLayout(
                            horizontalInset: horizontalInset,
                            topInset: topInset,
                            bottomInset: bottomOffset,
                            probeInsets: EdgeInsets.fromLTRB(
                              math.max(safe.left, widget.probeCutoutPadding.left),
                              math.max(safe.top, widget.probeCutoutPadding.top),
                              math.max(safe.right, widget.probeCutoutPadding.right),
                              math.max(safe.bottom, widget.probeCutoutPadding.bottom),
                            ),
                          ),
                          children: [
                            if (showHud) ...[
                              LayoutId(
                                id: _VideoHudSlot.top,
                                child: _TopBar(
                                  key: const ValueKey('embedded_video_top_bar'),
                                  title: headerTitle,
                                  state: state,
                                  isTouchPlatform: widget.isTouchPlatform,
                                  onBack: widget.onExitRequested,
                                  onCollapseToMini: widget.onEnterMiniRequested,
                                  onEnterMini: () {
                                    _revealHud();
                                    if (widget.controller.env.platform == KonataPlatform.windows) {
                                      unawaited(widget.controller.enterMiniPlayer(desktopAlwaysOnTop: true));
                                    } else {
                                      widget.onEnterMiniRequested?.call();
                                    }
                                  },
                                  onToggleAudioOnly: () {
                                    _revealHud();
                                    widget.controller.toggleAudioOnlyMode();
                                    _syncSubtitleHudLift();
                                  },
                                  fullProbeFocusNode: showProbe && _openProbeFromTop != null
                                      ? _probeTopDetailsFocus
                                      : null,
                                  onOpenFullProbe: () {
                                    final action = _openProbeFromTop;
                                    if (action != null) {
                                      unawaited(action(_probeTopDetailsFocus));
                                    }
                                  },
                                  onToggleProbe: () {
                                    _revealHud();
                                    widget.controller.setProbeOverlayVisible(!state.probeOverlayVisible);
                                  },
                                  onOpenVideoSettings: () => _openSheet(VideoSideSheetTab.video),
                                  onLaunchExternal: () {
                                    _revealHud();
                                    unawaited(widget.controller.launchExternalVideoPlayer());
                                  },
                                  hasExternalRelay:
                                      widget.controller.env.desktopRelayGateway != null &&
                                      widget.controller.env.platform == KonataPlatform.windows,
                                ),
                              ),
                              LayoutId(
                                id: _VideoHudSlot.bottom,
                                child: KeyedSubtree(
                                  key: _bottomCapsuleKey,
                                  child: VideoPlaybackCapsule(
                                    key: const ValueKey('embedded_video_bottom_capsule'),
                                    progressSource: progressSource,
                                    isPlaying: state.isPlaying,
                                    isExternalRelayActive: state.isExternalRelayActive,
                                    hasPreviousEpisode: widget.controller.hasPreviousEpisode,
                                    hasNextEpisode: widget.controller.hasNextEpisode,
                                    speed: state.speed,
                                    volume: state.volume,
                                    isMuted: state.isMuted,
                                    isFullscreen: state.isFullscreen,
                                    positionListenable: widget.controller.positionNotifier,
                                    durationListenable: widget.controller.durationNotifier,
                                    bufferedListenable: widget.controller.bufferedNotifier,
                                    chapters: state.chapters,
                                    thumbnailService: widget.controller.thumbnailService,
                                    volumeRevealPulse: _volumeRevealPulse,
                                    showDesktopControls:
                                        widget.controller.env.platform == KonataPlatform.windows &&
                                        !widget.isTouchPlatform,
                                    enableBackdropBlur: !widget.isTouchPlatform || state.audioOnlyMode,
                                    isTouchPlatform: widget.isTouchPlatform,
                                    onUserInteraction: _revealHud,
                                    onVolumePopupPointer: _onHudPointer,
                                    onTogglePlayPause: () => unawaited(widget.controller.togglePlayPause()),
                                    onSeek: (sec) {
                                      // 控制器切换后到下一帧之间，旧轨道可能仍收到松手事件。
                                      final current = widget.controller.state;
                                      if (progressSource != (current.currentEpisode.id, current.currentVariant.id)) {
                                        return;
                                      }
                                      unawaited(widget.controller.seekToSeconds(sec));
                                    },
                                    onPreviousEpisode: () => unawaited(widget.controller.playPreviousEpisode()),
                                    onNextEpisode: () => unawaited(widget.controller.playNextEpisode()),
                                    onVolumeChanged: widget.controller.setVolume,
                                    onToggleMute: widget.controller.toggleMute,
                                    onOpenScreenshotMenu: (anchor) => unawaited(_showScreenshotMenu(anchor)),
                                    onOpenEpisodesSheet: () => _openSheet(VideoSideSheetTab.episodes),
                                    onOpenSubtitlesSheet: () => _openSheet(VideoSideSheetTab.subtitles),
                                    onOpenAudioSheet: () => _openSheet(VideoSideSheetTab.audio),
                                    onOpenVideoSheet: () => _openSheet(VideoSideSheetTab.video),
                                    onToggleFullscreen: () => unawaited(widget.controller.toggleFullscreen()),
                                  ),
                                ),
                              ),
                            ],
                            if (showProbe)
                              LayoutId(
                                id: _VideoHudSlot.probe,
                                child: VideoProbeOverlay(
                                  stats: state.probeStats,
                                  detailsFocusNode: _probeDetailsFocus,
                                  onDetailsFocusUnavailable: _focusNode.requestFocus,
                                  onTopActionChanged: _updateProbeTopAction,
                                  renderBackend: state.renderBackend,
                                  adapterName: state.adapterName,
                                  positionSeconds: widget.controller.positionNotifier.value.inMilliseconds / 1000.0,
                                  durationSeconds: state.durationSeconds,
                                  hwdecForcedReason: state.hwdecForcedSoftwareReason,
                                ),
                              ),
                          ],
                        ),
                      if (state.activeSkipWindow != null &&
                          !widget.screenLocked &&
                          !state.isExternalRelayActive &&
                          (state.activeSkipWindow!.kind == SkipActionKind.skipOp
                              ? widget.controller.env.preferencesStore.read().showOpeningSkip
                              : widget.controller.env.preferencesStore.read().showEndingSkip))
                        Positioned(
                          right: math.max(KonataPlaybackTokens.skipPillRightOffset, horizontalInset),
                          bottom: showHud ? skipBottom : math.max(safe.bottom + 18.0, 24.0),
                          child: KonataPillButton.primary(
                            key: const ValueKey('video_skip_chapter_pill'),
                            icon: Icons.fast_forward_rounded,
                            label: state.activeSkipWindow!.label,
                            onPressed: () => unawaited(widget.controller.triggerActiveSkipWindow()),
                          ),
                        ),
                      if (_wheelOsdVisible && !state.isExternalRelayActive)
                        Positioned(
                          top: math.max(KonataPlaybackTokens.wheelVolumeOsdTopOffset, topInset + 56.0),
                          left: 0,
                          right: 0,
                          child: Center(
                            child: KonataOsdStrokedText(
                              state.isMuted ? '静音' : '音量 ${state.volume.round()}%',
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      if (_activeSheetTab != null && !widget.screenLocked)
                        VideoSideSheet(
                          controller: widget.controller,
                          initialTab: _activeSheetTab!,
                          playerSidePanels: widget.playerSidePanels,
                          onClose: _closeSheet,
                        ),
                      if (state.transientNotice != null)
                        Center(child: _TransientNoticePill(notice: state.transientNotice!)),
                    ],
                  );
                },
              );
            },
          ),
        ),
      ),
    );
  }
}
