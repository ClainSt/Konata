import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../state/video_playback_controller.dart';
import '../state/video_playback_state.dart';
import 'video_hardware_surface.dart';

/// 16:9 比例可拖拽悬浮视频小窗（拖拽偏移坐标直连叶子 `ValueNotifier`，杜绝拖帧重建全树）。
class VideoFloatingMiniPlayer extends StatefulWidget {
  /// 创建可拖拽悬浮视频小窗。
  const VideoFloatingMiniPlayer({
    super.key,
    required this.controller,
    this.offsetNotifier,
    this.videoSurfaceBuilder,
    this.onExpand,
    this.onClose,
    this.viewportSize,
    this.width = KonataPlaybackTokens.floatingMiniVideoWidth,
    this.edgeMargin = KonataPlaybackTokens.floatingMiniEdgeMargin,
    this.initialOffset,
    this.desktopWindow = false,
  });

  /// 视频播放核心状态控制器。
  final VideoPlaybackController controller;

  /// 可选外部注入的拖拽坐标叶子监听器；未传入时自动复用控制器内坐标监听器。
  final ValueNotifier<Offset>? offsetNotifier;

  /// 可选宿主平台视频画面构建回调；未传入时展示暗色视频舞台占位。
  final Widget Function(BuildContext context, int? textureId)?
  videoSurfaceBuilder;

  /// 点击回弹恢复至全屏或主舞台回调。
  final VoidCallback? onExpand;

  /// 点击关闭小窗回调。
  final VoidCallback? onClose;

  /// 可选外层可见区域边界尺寸（用于限制拖拽不出界）。
  final Size? viewportSize;

  /// 悬浮小窗基准逻辑宽度（高度按 16:9 自动推导）。
  final double width;

  /// 距容器边缘的安全保留边距。
  final double edgeMargin;

  /// 若当前坐标尚未初始化，使用的初始左上角偏移坐标。
  final Offset? initialOffset;

  /// 桌面置顶窗口以整个视口承载小窗，不再使用应用内拖拽坐标。
  final bool desktopWindow;

  @override
  State<VideoFloatingMiniPlayer> createState() =>
      _VideoFloatingMiniPlayerState();
}

class _VideoFloatingMiniPlayerState extends State<VideoFloatingMiniPlayer> {
  bool _controlsVisible = true;
  Timer? _hideTimer;
  ValueNotifier<double?> get _requestedWidth =>
      widget.controller.miniPlayerWidthNotifier;
  Offset _gestureAnchor = Offset.zero;
  Offset? _gestureOrigin;
  Offset? _gestureOffset;
  double _gestureWidth = 0;
  double _gestureScale = 1;
  int _pointerCount = 0;
  final _pressedPointers = <int>{};
  Offset? _singlePointerDown;

  ValueNotifier<Offset> get _offsetNotifier =>
      widget.offsetNotifier ?? widget.controller.miniPlayerOffsetNotifier;

  static const _ratio = 16.0 / 9.0;
  static const _minWidth = 160.0;

  double _widthFor(Size bounds, {double? requested}) {
    final maxWidth = math.max(
      1.0,
      math.min(
        bounds.width - 2 * widget.edgeMargin,
        (bounds.height - 2 * widget.edgeMargin) * _ratio,
      ),
    );
    return (requested ?? _requestedWidth.value ?? widget.width)
        .clamp(math.min(_minWidth, maxWidth), maxWidth)
        .toDouble();
  }

  @override
  void initState() {
    super.initState();
    final initOff = widget.initialOffset;
    if (initOff != null && _offsetNotifier.value == Offset.zero) {
      _offsetNotifier.value = initOff;
    }
    _scheduleHide();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted) setState(() => _controlsVisible = false);
    });
  }

  void _toggleControls() {
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) {
      _scheduleHide();
    } else {
      _hideTimer?.cancel();
    }
  }

  Offset _clampOffset(Offset candidate, Size bounds, double width) {
    final margin = widget.edgeMargin;
    final maxX = math.max(margin, bounds.width - width - margin);
    final maxY = math.max(margin, bounds.height - width / _ratio - margin);
    return Offset(
      candidate.dx.clamp(margin, maxX).toDouble(),
      candidate.dy.clamp(margin, maxY).toDouble(),
    );
  }

  void _beginGesture(
    Offset focal,
    Size bounds,
    int count,
    double scale, {
    Offset localFocal = Offset.zero,
  }) {
    _gestureOrigin = focal;
    _gestureWidth = _widthFor(bounds);
    _gestureAnchor = localFocal / _gestureWidth;
    _gestureOffset = _clampOffset(_offsetNotifier.value, bounds, _gestureWidth);
    _gestureScale = scale;
    _pointerCount = count;
    _hideTimer?.cancel();
  }

  void _updateGesture(ScaleUpdateDetails details, Size bounds) {
    if (_gestureOrigin == null) return;
    if (_pointerCount != details.pointerCount) {
      _beginGesture(
        details.focalPoint,
        bounds,
        details.pointerCount,
        details.scale,
        localFocal: details.localFocalPoint,
      );
      return;
    }
    final origin = _gestureOrigin!;
    final start = _gestureOffset!;
    var width = _gestureWidth;
    if (details.pointerCount >= 2 && _gestureScale > 0) {
      width = _widthFor(
        bounds,
        requested: _gestureWidth * details.scale / _gestureScale,
      );
      // 全局位移与窗内相对锚点分离，容器不在屏幕原点时仍能精准缩放。
      _offsetNotifier.value = _clampOffset(
        start +
            details.focalPoint -
            origin +
            _gestureAnchor * (_gestureWidth - width),
        bounds,
        width,
      );
      _requestedWidth.value = width;
    } else {
      _offsetNotifier.value = _clampOffset(
        start + details.focalPoint - origin,
        bounds,
        width,
      );
    }
  }

  void _endGesture() {
    _gestureOrigin = null;
    _gestureOffset = null;
    _scheduleHide();
  }

  @override
  Widget build(BuildContext context) {
    final frame = ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) => _MiniPlayerFrame(
        state: widget.controller.state,
        controller: widget.controller,
        controlsVisible: _controlsVisible,
        onToggleControls: _toggleControls,
        onControlInteraction: _scheduleHide,
        videoSurfaceBuilder: widget.videoSurfaceBuilder,
        onExpand: widget.onExpand,
        onClose: widget.onClose,
        desktopWindow: widget.desktopWindow,
      ),
    );
    if (widget.desktopWindow) {
      return SizedBox.expand(child: frame);
    }

    final bounds = widget.viewportSize ?? MediaQuery.sizeOf(context);
    // 几何高频更新仅改变 Positioned；手势识别器、原生画面与操作控件复用同一子树。
    return ListenableBuilder(
      listenable: Listenable.merge([_offsetNotifier, _requestedWidth]),
      child: Listener(
        onPointerDown: (event) {
          _singlePointerDown = _pressedPointers.isEmpty ? event.position : null;
          _pressedPointers.add(event.pointer);
        },
        onPointerUp: (event) {
          _pressedPointers.remove(event.pointer);
          _singlePointerDown = null;
        },
        onPointerCancel: (event) {
          _pressedPointers.remove(event.pointer);
          _singlePointerDown = null;
        },
        child: GestureDetector(
          key: const ValueKey('video_floating_mini_player'),
          behavior: HitTestBehavior.opaque,
          dragStartBehavior: DragStartBehavior.down,
          onScaleStart: (details) => _beginGesture(
            details.pointerCount == 1
                ? _singlePointerDown ?? details.focalPoint
                : details.focalPoint,
            bounds,
            details.pointerCount,
            1,
            localFocal: details.localFocalPoint,
          ),
          onScaleUpdate: (details) => _updateGesture(details, bounds),
          onScaleEnd: (_) => _endGesture(),
          child: Stack(
            fit: StackFit.expand,
            children: [
              frame,
              // 鼠标也可从右下角连续等比调整窗口，触屏则直接双指缩放。
              if (widget.controller.env.platform == KonataPlatform.windows &&
                  _controlsVisible)
                Positioned(
                  right: 0,
                  bottom: 0,
                  width: 24,
                  height: 24,
                  child: MouseRegion(
                    cursor: SystemMouseCursors.resizeDownRight,
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (details) =>
                          _beginGesture(details.globalPosition, bounds, 1, 1),
                      onPanUpdate: (details) {
                        final origin = _gestureOrigin;
                        final start = _gestureOffset;
                        if (origin == null || start == null) return;
                        final delta = details.globalPosition - origin;
                        final maxWidth = math.max(
                          1.0,
                          math.min(
                            bounds.width - start.dx - widget.edgeMargin,
                            (bounds.height - start.dy - widget.edgeMargin) *
                                _ratio,
                          ),
                        );
                        final projected =
                            (delta.dx + delta.dy / _ratio) /
                            (1 + 1 / (_ratio * _ratio));
                        _requestedWidth.value = (_gestureWidth + projected)
                            .clamp(math.min(_minWidth, maxWidth), maxWidth)
                            .toDouble();
                      },
                      onPanEnd: (_) => _endGesture(),
                      onPanCancel: _endGesture,
                      child: const Align(
                        alignment: Alignment.bottomRight,
                        child: Icon(
                          Icons.drag_handle_rounded,
                          size: 16,
                          color: Color(0xCCFFFFFF),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
      builder: (context, child) {
        final width = _widthFor(bounds);
        final offset = _clampOffset(_offsetNotifier.value, bounds, width);
        return Positioned(
          left: offset.dx,
          top: offset.dy,
          width: width,
          height: width / _ratio,
          child: child!,
        );
      },
    );
  }
}

class _MiniPlayerFrame extends StatelessWidget {
  const _MiniPlayerFrame({
    required this.state,
    required this.controller,
    required this.controlsVisible,
    required this.onToggleControls,
    required this.onControlInteraction,
    required this.videoSurfaceBuilder,
    required this.onExpand,
    required this.onClose,
    required this.desktopWindow,
  });

  final VideoPlaybackState state;
  final VideoPlaybackController controller;
  final bool controlsVisible;
  final VoidCallback onToggleControls;
  final VoidCallback onControlInteraction;
  final bool desktopWindow;
  final Widget Function(BuildContext context, int? textureId)?
  videoSurfaceBuilder;
  final VoidCallback? onExpand;
  final VoidCallback? onClose;

  Widget _control(
    String key,
    IconData icon,
    String label,
    VoidCallback? action,
    double extent,
  ) => KonataCapsuleIconButton(
    key: ValueKey(key),
    icon: icon,
    tooltip: label,
    size: extent * 0.55,
    fixedSize: extent,
    padding: const EdgeInsets.all(4),
    color: KonataPlaybackTokens.osdTextPrimary,
    showHoverBackground: false,
    onTap: action == null
        ? null
        : () {
            onControlInteraction();
            action();
          },
  );

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(
      desktopWindow ? 0 : KonataPlaybackTokens.floatingMiniRadius,
    );
    final surface = VideoHardwareSurface(
      controller: controller,
      state: state,
      textureBuilder: videoSurfaceBuilder,
      cornerRadius: desktopWindow ? 0 : KonataPlaybackTokens.floatingMiniRadius,
      fallback: Container(
        key: const ValueKey('video_mini_placeholder_surface'),
        color: KonataPlaybackTokens.cinemaPureBlack,
        alignment: Alignment.center,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(
              Icons.smart_display_outlined,
              size: KonataPlaybackTokens.floatingMiniFallbackIconSize,
              color: KonataPlaybackTokens.osdTextSecondary,
            ),
            const SizedBox(height: 4),
            Text(
              state.currentWork?.title.isNotEmpty == true
                  ? state.currentWork!.title
                  : '视频小窗播放中',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: KonataPlaybackTokens.osdTextSecondary,
                fontSize: 11,
              ),
            ),
          ],
        ),
      ),
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: const <BoxShadow>[
          BoxShadow(
            color: Color(0x55000000),
            blurRadius: KonataPlaybackTokens.floatingMiniShadowBlur,
            offset: KonataPlaybackTokens.floatingMiniShadowOffset,
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: Container(
          decoration: BoxDecoration(
            color: KonataPlaybackTokens.cinemaPureBlack,
            borderRadius: radius,
            border: Border.all(
              color: KonataPlaybackTokens.osdBorderLight,
              width: KonataPlaybackTokens.floatingMiniBorderWidth,
            ),
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onToggleControls,
                child: desktopWindow
                    ? KonataDesktopWindowChromeScope.wrapDragToMove(
                        context,
                        child: surface,
                      )
                    : surface,
              ),
              // 系统画中画式控件：静默时只展示视频，点击后显示同一操作布局。
              if (controlsVisible)
                Positioned.fill(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final extent = math.max(
                        1.0,
                        math.min(40.0, constraints.maxHeight / 3.2),
                      );
                      Widget control(
                        String key,
                        IconData icon,
                        String label,
                        VoidCallback? action,
                      ) => _control(key, icon, label, action, extent);
                      return Stack(
                        children: [
                          const Positioned.fill(
                            child: IgnorePointer(
                              child: ColoredBox(color: Color(0x66000000)),
                            ),
                          ),
                          Positioned(
                            top: 2,
                            right: 2,
                            child: control(
                              'mini_player_close_button',
                              Icons.close_rounded,
                              '关闭小窗',
                              () {
                                if (onClose != null) {
                                  onClose!();
                                } else {
                                  unawaited(controller.closeSession());
                                }
                              },
                            ),
                          ),
                          Center(
                            child: control(
                              'mini_player_expand_button',
                              Icons.open_in_full_rounded,
                              '恢复播放器',
                              () {
                                if (onExpand != null) {
                                  onExpand!();
                                } else {
                                  unawaited(controller.exitMiniPlayerToStage());
                                }
                              },
                            ),
                          ),
                          Positioned(
                            bottom: 2,
                            left: 0,
                            right: 0,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                control(
                                  'mini_player_previous_button',
                                  Icons.skip_previous_rounded,
                                  '上一话',
                                  controller.hasPreviousEpisode
                                      ? () => unawaited(
                                          controller.playPreviousEpisode(),
                                        )
                                      : null,
                                ),
                                control(
                                  'mini_player_play_pause_button',
                                  state.isPlaying
                                      ? Icons.pause_rounded
                                      : Icons.play_arrow_rounded,
                                  state.isPlaying ? '暂停' : '播放',
                                  () => unawaited(controller.togglePlayPause()),
                                ),
                                control(
                                  'mini_player_next_button',
                                  Icons.skip_next_rounded,
                                  '下一话',
                                  controller.hasNextEpisode
                                      ? () => unawaited(
                                          controller.playNextEpisode(),
                                        )
                                      : null,
                                ),
                              ],
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              if (state.transientNotice case final notice?)
                Center(
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: const BoxDecoration(
                        color: KonataPlaybackTokens.osdSurfaceDark,
                        borderRadius: KonataTheme.borderRadiusPill,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        child: Text(
                          notice.message,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          textAlign: TextAlign.center,
                          style: const TextStyle(
                            color: KonataPlaybackTokens.osdTextPrimary,
                            fontSize: 12,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: KonataAdaptiveTokens.progressHeight,
                child: ValueListenableBuilder<Duration>(
                  valueListenable: controller.durationNotifier,
                  builder: (context, dur, _) {
                    final total = dur.inMilliseconds;
                    return ValueListenableBuilder<Duration>(
                      valueListenable: controller.positionNotifier,
                      builder: (context, pos, _) {
                        final ratio = total > 0
                            ? (pos.inMilliseconds / total).clamp(0.0, 1.0)
                            : 0.0;
                        return Align(
                          alignment: Alignment.centerLeft,
                          child: FractionallySizedBox(
                            widthFactor: ratio,
                            heightFactor: 1.0,
                            child: const ColoredBox(
                              color: KonataPlaybackTokens.capsuleProgressFill,
                            ),
                          ),
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
