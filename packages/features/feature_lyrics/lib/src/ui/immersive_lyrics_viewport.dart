import 'dart:async';
import 'dart:math' as math;

import 'package:engine_playback/engine_playback.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../state/lyric_display_controller.dart';
import 'immersive_lyric_line_leaf.dart';

part 'immersive_lyrics_rows.dart';

/// 独立自托管滚动歌词视口组件（桌面与移动端共享，零外部状态框架依赖）。
///
/// 每次挂载独立持有滚动控制器与已挂载行的位置索引，在首次挂载、切歌、
/// 歌词晚到与长距离跳转时自动执行多轮收敛精确居中至当前播放句；
/// 逐字扫白渲染直连外部或控制器暴露的播放进度与状态监听句柄。
class ImmersiveLyricsViewport extends StatefulWidget {
  /// 创建独立自托管歌词视口。
  const ImmersiveLyricsViewport({
    super.key,
    required this.itemId,
    required this.controller,
    this.positionListenable,
    this.isPlayingListenable,
    this.compact = false,
    this.centerAligned = false,
    this.onTapEmptyArea,
  });

  /// 当前曲目唯一标识（切歌时重置拖拽态并重新对齐当前句）。
  final String itemId;

  /// 歌词展示状态控制器。
  final LyricDisplayController controller;

  /// 可选外部直连播放位置监听句柄（缺省使用控制器内置句柄）。
  final ValueListenable<Duration>? positionListenable;

  /// 可选外部直连播放状态监听句柄（缺省使用控制器内置句柄）。
  final ValueListenable<bool>? isPlayingListenable;

  /// 是否启用紧凑字号与锚点比例（手机横屏等矮视口）。
  final bool compact;

  /// 是否居中排版（手机竖屏居中排版布局）。
  final bool centerAligned;

  /// 点击歌词区空白回调（手机竖屏用于切回封面）。
  final VoidCallback? onTapEmptyArea;

  @override
  State<ImmersiveLyricsViewport> createState() =>
      _ImmersiveLyricsViewportState();
}

class _ImmersiveLyricsViewportState extends State<ImmersiveLyricsViewport> {
  final ScrollController _scrollCtrl = ScrollController(
    keepScrollOffset: false,
  );
  final GlobalKey _viewportKey = GlobalKey();
  final _mountedLines = <int, BuildContext>{};
  _LineContent? _lineContent;
  Widget? _lineList;
  int _origin = 0;
  int _listGeneration = 0;

  bool _isUserScrolling = false;
  bool _activelyDragging = false;
  bool _programmaticScroll = false;
  int? _scrubTargetIndex;
  int _lastActiveLyricIndex = -1;
  LrcDocument? _lastLrc;
  int _centerGeneration = 0;

  Timer? _scrollResetTimer;
  Timer? _scrollIdleTimer;
  Timer? _programmaticScrollTimer;

  ValueListenable<Duration> get _effectivePositionListenable =>
      widget.positionListenable ?? widget.controller.positionListenable;

  ValueListenable<bool> get _effectiveIsPlayingListenable =>
      widget.isPlayingListenable ?? widget.controller.isPlayingListenable;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    final st = widget.controller.state;
    _lastLrc = st.lrcDocument;
    _lastActiveLyricIndex = st.activeLyricIndex;
    _scheduleCenterActiveLyric(animated: false, refineAttemptsLeft: 3);
  }

  @override
  void didUpdateWidget(covariant ImmersiveLyricsViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      widget.controller.addListener(_onControllerChanged);
    }
    final st = widget.controller.state;
    final itemChanged = oldWidget.itemId != widget.itemId;
    final lrcChanged = !identical(_lastLrc, st.lrcDocument);
    if (itemChanged || (lrcChanged && _lastLrc == null)) {
      _lastLrc = st.lrcDocument;
      _scrollResetTimer?.cancel();
      _scrollIdleTimer?.cancel();
      _isUserScrolling = false;
      _activelyDragging = false;
      _scrubTargetIndex = null;
      _lastActiveLyricIndex = st.activeLyricIndex;
      _scheduleCenterActiveLyric(animated: false, refineAttemptsLeft: 3);
    } else if (lrcChanged) {
      _refreshScrubDocument(st.lrcDocument);
      _lastLrc = st.lrcDocument;
      _lastActiveLyricIndex = st.activeLyricIndex;
      if (!_isUserScrolling) {
        _scheduleCenterActiveLyric(animated: true, refineAttemptsLeft: 2);
      }
    }
  }

  @override
  void dispose() {
    _centerGeneration++;
    widget.controller.removeListener(_onControllerChanged);
    _scrollResetTimer?.cancel();
    _scrollIdleTimer?.cancel();
    _programmaticScrollTimer?.cancel();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _onControllerChanged() {
    if (!mounted) return;
    final st = widget.controller.state;
    final lrcChanged = !identical(_lastLrc, st.lrcDocument);
    final prevHadLrc = _lastLrc != null;
    if (lrcChanged) {
      _refreshScrubDocument(st.lrcDocument);
      _lastLrc = st.lrcDocument;
    }
    final activeChanged = st.activeLyricIndex != _lastActiveLyricIndex;
    _lastActiveLyricIndex = st.activeLyricIndex;

    if (lrcChanged && !prevHadLrc && st.lrcDocument != null) {
      _scrollResetTimer?.cancel();
      _scrollIdleTimer?.cancel();
      _isUserScrolling = false;
      _activelyDragging = false;
      _scrubTargetIndex = null;
      _scheduleCenterActiveLyric(animated: false, refineAttemptsLeft: 3);
    } else if ((lrcChanged || activeChanged) && !_isUserScrolling) {
      _scheduleCenterActiveLyric(animated: true, refineAttemptsLeft: 2);
    }
  }

  bool get _hasScrollActivity =>
      _scrollCtrl.positions.length == 1 &&
      _scrollCtrl.position.isScrollingNotifier.value;

  // 手动定位期间歌词可能升级或替换，旧文档的拖拽计时器不能覆盖新焦点。
  void _refreshScrubDocument(LrcDocument? doc) {
    if (!_isUserScrolling) return;
    _scrollIdleTimer?.cancel();
    _scrollResetTimer?.cancel();
    if (doc == null || doc.lines.isEmpty) {
      _isUserScrolling = false;
      _activelyDragging = false;
      _scrubTargetIndex = null;
      return;
    }
    _scrubTargetIndex = _scrubTargetIndex?.clamp(0, doc.lines.length - 1);
    _activelyDragging = _hasScrollActivity;
    if (!_activelyDragging) _scheduleLyricScrollResetTimer();
  }

  double _resolveAnchorY(double viewportH) {
    final anchorRatio = widget.compact
        ? KonataPlaybackTokens.lyricCompactViewportAnchorRatio
        : KonataPlaybackTokens.lyricViewportAnchorRatio;
    final minAnchor = math.min(viewportH * 0.5, widget.compact ? 44.0 : 84.0);
    final maxAnchor = math.max(
      minAnchor,
      viewportH - (widget.compact ? 48.0 : 88.0),
    );
    return (viewportH * anchorRatio).clamp(minAnchor, maxAnchor);
  }

  /// 计算当前最接近中央时间轴基准线 [anchorY] 的歌词行索引。
  int _resolveCenterLyricIndex(LrcDocument lrc, double anchorY) {
    final total = lrc.lines.length;
    if (total == 0) return 0;
    final vpObj = _viewportKey.currentContext?.findRenderObject();
    if (vpObj is RenderBox && vpObj.hasSize && vpObj.size.height > 1.0) {
      var bestIdx = -1;
      var bestDist = double.infinity;
      for (final entry in _mountedLines.entries) {
        final i = entry.key;
        if (i >= total) continue;
        final box = entry.value.findRenderObject();
        if (box is! RenderBox || !box.attached || !box.hasSize) continue;
        final centerY = box
            .localToGlobal(Offset(0, box.size.height * 0.5), ancestor: vpObj)
            .dy;
        final dist = (centerY - anchorY).abs();
        if (dist < bestDist || (dist == bestDist && i < bestIdx)) {
          bestDist = dist;
          bestIdx = i;
        }
      }
      if (bestIdx >= 0) return bestIdx;
    }
    if (_scrollCtrl.positions.length == 1) {
      final pos = _scrollCtrl.position;
      final extent = pos.maxScrollExtent - pos.minScrollExtent;
      if (extent > 1.0) {
        final ratio = ((_scrollCtrl.offset - pos.minScrollExtent) / extent)
            .clamp(0.0, 1.0);
        return (ratio * (total - 1)).round().clamp(0, total - 1);
      }
    }
    return (_lastActiveLyricIndex >= 0 ? _lastActiveLyricIndex : 0).clamp(
      0,
      total - 1,
    );
  }

  void _scheduleLyricScrollResetTimer() {
    _scrollResetTimer?.cancel();
    _scrollResetTimer = Timer(
      KonataPlaybackTokens.lyricUserScrollResetDelay,
      () {
        if (!mounted) return;
        setState(() {
          _isUserScrolling = false;
          _activelyDragging = false;
          _scrubTargetIndex = null;
        });
        _scheduleCenterActiveLyric(animated: true, refineAttemptsLeft: 2);
      },
    );
  }

  void _onUserLyricScrollActivity(
    LrcDocument lrc,
    double anchorY, {
    required bool activeDrag,
  }) {
    final targetIdx = _resolveCenterLyricIndex(lrc, anchorY);
    if (!_isUserScrolling ||
        _activelyDragging != activeDrag ||
        _scrubTargetIndex != targetIdx) {
      setState(() {
        _isUserScrolling = true;
        _activelyDragging = activeDrag;
        _scrubTargetIndex = targetIdx;
      });
    }
    _scrollIdleTimer?.cancel();
    _scrollResetTimer?.cancel();
    if (activeDrag) {
      _scrollIdleTimer = Timer(
        KonataPlaybackTokens.lyricScrollIdleSettleDelay,
        () {
          if (!mounted || !_isUserScrolling || !identical(_lastLrc, lrc)) {
            return;
          }
          final settledIdx = _resolveCenterLyricIndex(lrc, anchorY);
          if (_activelyDragging || _scrubTargetIndex != settledIdx) {
            setState(() {
              _activelyDragging = false;
              _scrubTargetIndex = settledIdx;
            });
          }
          _scheduleLyricScrollResetTimer();
        },
      );
    } else {
      _scheduleLyricScrollResetTimer();
    }
  }

  void _onUserLyricScrollEnded(LrcDocument lrc, double anchorY) {
    if (!_isUserScrolling) return;
    _scrollIdleTimer?.cancel();
    final targetIdx = _resolveCenterLyricIndex(lrc, anchorY);
    if (_activelyDragging || _scrubTargetIndex != targetIdx) {
      setState(() {
        _activelyDragging = false;
        _scrubTargetIndex = targetIdx;
      });
    }
    _scheduleLyricScrollResetTimer();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_isUserScrolling || !identical(_lastLrc, lrc)) return;
      final refined = _resolveCenterLyricIndex(lrc, anchorY);
      if (_scrubTargetIndex != refined) {
        setState(() => _scrubTargetIndex = refined);
      }
    });
  }

  void _cancelUserLyricScrub() {
    _scrollResetTimer?.cancel();
    _scrollIdleTimer?.cancel();
    if (_isUserScrolling || _activelyDragging || _scrubTargetIndex != null) {
      setState(() {
        _isUserScrolling = false;
        _activelyDragging = false;
        _scrubTargetIndex = null;
      });
    }
  }

  void _commitScrubSeek(LrcDocument lrc, LrcCueLine line) {
    if (!_isUserScrolling ||
        !identical(lrc, widget.controller.state.lrcDocument)) {
      return;
    }
    final offsetSec = widget.controller.state.offsetSnapshot.totalOffsetSeconds;
    final targetSec = math.max(0.0, line.startSeconds - offsetSec);
    _scrollResetTimer?.cancel();
    _scrollIdleTimer?.cancel();
    setState(() {
      _isUserScrolling = false;
      _activelyDragging = false;
      _scrubTargetIndex = null;
    });
    widget.controller.requestSeekToLyricLine(targetSec, resumeIfPaused: true);
  }

  void _beginProgrammaticScroll({required bool animated}) {
    _programmaticScroll = true;
    _programmaticScrollTimer?.cancel();
    if (animated) {
      _programmaticScrollTimer = Timer(
        KonataPlaybackTokens.lyricProgrammaticScrollSettleDelay,
        () {
          _programmaticScroll = false;
        },
      );
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _programmaticScroll = false;
      });
    }
  }

  void _scheduleCenterActiveLyric({
    required bool animated,
    int refineAttemptsLeft = 2,
  }) {
    final gen = ++_centerGeneration;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || gen != _centerGeneration || _isUserScrolling) return;
      _centerActiveLyric(
        animated: animated,
        refineAttemptsLeft: refineAttemptsLeft,
      );
    });
  }

  // 直接测量换行、译文和字号变化后的实际高度，播放与手动定位使用同一基准线。
  bool _alignMountedLine(int index, {required bool animated}) {
    if (_scrollCtrl.positions.length != 1) return false;
    final box = _mountedLines[index]?.findRenderObject();
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (box is! RenderBox ||
        !box.attached ||
        !box.hasSize ||
        viewport is! RenderBox ||
        !viewport.hasSize ||
        viewport.size.height <= 1) {
      return false;
    }
    final centerY = box
        .localToGlobal(Offset(0, box.size.height * 0.5), ancestor: viewport)
        .dy;
    final delta = centerY - _resolveAnchorY(viewport.size.height);
    if (delta.abs() <= 1.5) return true;
    final pos = _scrollCtrl.position;
    final target = (pos.pixels + delta).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if (target == pos.pixels) return true;
    _beginProgrammaticScroll(animated: animated);
    if (animated) {
      unawaited(
        _scrollCtrl.animateTo(
          target,
          duration: KonataTheme.motionEmphasis,
          curve: Curves.easeOutCubic,
        ),
      );
    } else {
      _scrollCtrl.jumpTo(target);
    }
    return true;
  }

  void _centerActiveLyric({
    required bool animated,
    required int refineAttemptsLeft,
  }) {
    final total = _lastLrc?.lines.length ?? 0;
    if (total == 0 || _scrollCtrl.positions.length != 1) return;
    // 前奏期先对齐第一句，开唱切换时不产生垂直跳动。
    final index = _lastActiveLyricIndex.clamp(0, total - 1);
    if (_alignMountedLine(index, animated: animated) ||
        refineAttemptsLeft <= 0) {
      return;
    }
    // 远跳或手动拖离播放句后，从目标句向两侧铺排，避免估算行高并沿途逐行构建。
    setState(() => _resetOrigin(index));
    _scheduleCenterActiveLyric(
      animated: false,
      refineAttemptsLeft: refineAttemptsLeft - 1,
    );
  }

  void _resetOrigin(int index) {
    _origin = index;
    _listGeneration++;
    _lineList = null;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (context, _) {
        final st = widget.controller.state;
        final showRomaji = widget.controller.preferences.showRomaji;
        final showTranslation = widget.controller.preferences.showTranslation;
        final lrc = st.lrcDocument;
        final spanLines = st.activeSpanLines;

        if (lrc == null || lrc.lines.isEmpty) {
          _lineContent = null;
          _lineList = null;
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: widget.onTapEmptyArea,
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.lyrics_outlined,
                    size: 40,
                    color: KonataTheme.pureWhite.withValues(alpha: 0.42),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    st.isLookupInFlight ? '正在查找歌词…' : '当前曲目暂无同步歌词',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: KonataTheme.pureWhite.withValues(alpha: 0.72),
                      fontSize: KonataTheme.fontSizeBodyMd,
                    ),
                  ),
                ],
              ),
            ),
          );
        }

        return LayoutBuilder(
          builder: (context, constraints) {
            final viewportH = constraints.maxHeight.isFinite
                ? constraints.maxHeight
                : 480.0;
            final guideH = widget.compact
                ? KonataPlaybackTokens.lyricScrubCompactGuideHeight
                : KonataPlaybackTokens.lyricScrubGuideHeight;
            final anchorY = _resolveAnchorY(viewportH);
            // 非激活单行的半高更小，预留定位空间，手势开始时保持顶部间距不变。
            final edgeInset = widget.compact ? 16.0 : 22.0;
            final topSpacer = math.max(12.0, anchorY - edgeInset);
            final lastActive = st.activeLyricIndex == lrc.lines.length - 1;
            final bottomSpacer = math.max(
              24.0,
              viewportH - anchorY - (lastActive ? guideH * 0.5 : edgeInset),
            );
            final scrubIdx = _isUserScrolling
                ? (_scrubTargetIndex ??
                          (st.activeLyricIndex >= 0 ? st.activeLyricIndex : 0))
                      .clamp(0, lrc.lines.length - 1)
                : null;
            final scrubLine = scrubIdx != null ? lrc.lines[scrubIdx] : null;
            final scrubSettled = scrubLine != null && !_activelyDragging;
            final isAndroid = KonataAdaptiveTokens.isAndroid;
            final playButtonSize = isAndroid
                ? KonataAdaptiveTokens.touchTarget
                : 36.0;
            final listPadLeft = widget.compact ? 48.0 : 54.0;
            final listPadRight = isAndroid ? 50.0 : 42.0;
            final viewportW = constraints.maxWidth.isFinite
                ? constraints.maxWidth
                : 480.0;
            final middleTrackWidth = math.max(
              0.0,
              viewportW -
                  KonataPlaybackTokens.lyricScrubTimeWidth -
                  playButtonSize,
            );

            var textExcludeLeft = 0.0;
            var textExcludeRight = 0.0;
            if (scrubLine != null && middleTrackWidth > 16.0) {
              final isFocusActive = scrubIdx == st.activeLyricIndex;
              final fontSize = isFocusActive
                  ? (widget.compact
                        ? KonataPlaybackTokens.lyricCompactActiveFontSize
                        : KonataPlaybackTokens.lyricActiveFontSize)
                  : (widget.compact
                        ? KonataPlaybackTokens.lyricCompactInactiveFontSize
                        : KonataPlaybackTokens.lyricInactiveFontSize);
              final textMaxW = math.max(
                0.0,
                viewportW - listPadLeft - listPadRight - 16.0,
              );
              final painter = TextPainter(
                text: TextSpan(
                  text: scrubLine.primaryText,
                  style: TextStyle(
                    fontSize: fontSize,
                    fontWeight: isFocusActive
                        ? FontWeight.w700
                        : FontWeight.w600,
                  ),
                ),
                textDirection: Directionality.of(context),
                textScaler: MediaQuery.textScalerOf(context),
              )..layout(maxWidth: textMaxW);
              final measuredW = math.min(painter.width, textMaxW);
              painter.dispose();
              final textRegionStart =
                  (listPadLeft + 8.0) -
                  KonataPlaybackTokens.lyricScrubTimeWidth;
              final textRegionWidth = textMaxW;
              if (widget.centerAligned) {
                final centerX = textRegionStart + textRegionWidth * 0.5;
                textExcludeLeft = (centerX - measuredW * 0.5 - 10.0).clamp(
                  0.0,
                  middleTrackWidth,
                );
                textExcludeRight = (centerX + measuredW * 0.5 + 10.0).clamp(
                  0.0,
                  middleTrackWidth,
                );
              } else {
                textExcludeLeft = math.max(0.0, textRegionStart - 8.0);
                textExcludeRight = (textRegionStart + measuredW + 12.0).clamp(
                  0.0,
                  middleTrackWidth,
                );
              }
            }

            final content = (
              itemId: widget.itemId,
              document: lrc,
              spans: spanLines,
              showRomaji: showRomaji,
              showTranslation: showTranslation,
              offset: st.offsetSnapshot.totalOffsetSeconds,
              compact: widget.compact,
              centerAligned: widget.centerAligned,
              position: _effectivePositionListenable,
              playing: _effectiveIsPlayingListenable,
              viewportSize: Size(viewportW, viewportH),
              textScaler: MediaQuery.textScalerOf(context),
              padding: EdgeInsets.fromLTRB(
                listPadLeft,
                topSpacer,
                listPadRight,
                bottomSpacer,
              ),
            );
            final previous = _lineContent;
            final changed =
                previous?.itemId != content.itemId ||
                !identical(previous?.document, lrc);
            if (changed && scrubIdx != null && _hasScrollActivity) {
              // 同曲歌词更新时保留正在接收手势的滚动组件，由松手事件校准焦点。
              _origin = math.min(_origin, lrc.lines.length - 1);
            } else if (changed) {
              _resetOrigin(
                scrubIdx ?? st.activeLyricIndex.clamp(0, lrc.lines.length - 1),
              );
              if (scrubIdx != null) {
                final generation = _listGeneration;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (!mounted ||
                      generation != _listGeneration ||
                      !_isUserScrolling ||
                      _activelyDragging ||
                      _scrubTargetIndex != scrubIdx) {
                    return;
                  }
                  _alignMountedLine(scrubIdx, animated: false);
                });
              }
            } else if (!_isUserScrolling &&
                previous != null &&
                (previous.viewportSize != content.viewportSize ||
                    previous.textScaler != content.textScaler ||
                    previous.compact != content.compact ||
                    previous.centerAligned != content.centerAligned ||
                    previous.showRomaji != showRomaji ||
                    previous.showTranslation != showTranslation)) {
              _scheduleCenterActiveLyric(animated: false);
            }
            if (content != _lineContent || _lineList == null) {
              _lineContent = content;
              _lineList = KeyedSubtree(
                key: ValueKey(_listGeneration),
                child: _buildLyricsList(
                  content: content,
                  controller: _scrollCtrl,
                  mountedLines: _mountedLines,
                  origin: _origin,
                ),
              );
            }

            return SizedBox(
              key: _viewportKey,
              width: viewportW,
              height: viewportH,
              child: Stack(
                fit: StackFit.expand,
                clipBehavior: Clip.none,
                children: [
                  Positioned.fill(
                    child: Listener(
                      onPointerSignal: (event) {
                        if (event.runtimeType.toString().contains('Scroll')) {
                          _onUserLyricScrollActivity(
                            lrc,
                            anchorY,
                            activeDrag: true,
                          );
                        }
                      },
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onTap: widget.onTapEmptyArea == null
                            ? null
                            : () {
                                if (_isUserScrolling) {
                                  _cancelUserLyricScrub();
                                }
                                widget.onTapEmptyArea!();
                              },
                        child: NotificationListener<ScrollNotification>(
                          onNotification: (notification) {
                            if (notification is ScrollStartNotification) {
                              if (notification.dragDetails != null ||
                                  !_programmaticScroll) {
                                _onUserLyricScrollActivity(
                                  lrc,
                                  anchorY,
                                  activeDrag: true,
                                );
                              }
                            } else if (notification is UserScrollNotification) {
                              if (notification.direction.name != 'idle') {
                                _onUserLyricScrollActivity(
                                  lrc,
                                  anchorY,
                                  activeDrag: true,
                                );
                              }
                            } else if (notification
                                is ScrollUpdateNotification) {
                              if (!_programmaticScroll &&
                                  (notification.dragDetails != null ||
                                      _isUserScrolling)) {
                                _onUserLyricScrollActivity(
                                  lrc,
                                  anchorY,
                                  activeDrag: true,
                                );
                              }
                            } else if (notification is ScrollEndNotification) {
                              if (_isUserScrolling) {
                                _onUserLyricScrollEnded(lrc, anchorY);
                              }
                            }
                            return false;
                          },
                          child: ScrollConfiguration(
                            behavior: ScrollConfiguration.of(
                              context,
                            ).copyWith(scrollbars: false),
                            child: ShaderMask(
                              shaderCallback: (bounds) => const LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Colors.transparent,
                                  KonataTheme.pureWhite,
                                  KonataTheme.pureWhite,
                                  Colors.transparent,
                                ],
                                stops: [0.0, 0.10, 0.88, 1.0],
                              ).createShader(bounds),
                              blendMode: BlendMode.dstIn,
                              child: _LyricFocus(
                                active: st.activeLyricIndex,
                                scrub: scrubIdx,
                                child: _lineList!,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (scrubLine != null)
                    Positioned(
                      key: const ValueKey('lyric_timeline_scrub_guide'),
                      left: 0,
                      right: 0,
                      top: (anchorY - guideH * 0.5).clamp(
                        0.0,
                        math.max(0.0, viewportH - guideH),
                      ),
                      height: guideH,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          IgnorePointer(
                            child: SizedBox(
                              width: KonataPlaybackTokens.lyricScrubTimeWidth,
                              child: Text(
                                PlaybackFormatters.formatMediaDuration(
                                  scrubLine.startSeconds,
                                ),
                                key: const ValueKey(
                                  'lyric_timeline_scrub_timestamp',
                                ),
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  color: KonataTheme.pureWhite.withValues(
                                    alpha: 0.88,
                                  ),
                                  fontSize: KonataTheme.fontSizeCaption,
                                  fontWeight: FontWeight.w500,
                                  fontFeatures:
                                      KonataPlaybackTokens.tabularNumbers,
                                ),
                              ),
                            ),
                          ),
                          Expanded(
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                IgnorePointer(
                                  child: CustomPaint(
                                    key: const ValueKey(
                                      'lyric_timeline_dashed_line',
                                    ),
                                    painter: _LyricScrubDashedLinePainter(
                                      color: KonataTheme.pureWhite.withValues(
                                        alpha: 0.28,
                                      ),
                                      excludeLeft: textExcludeLeft,
                                      excludeRight: textExcludeRight,
                                    ),
                                  ),
                                ),
                                if (scrubSettled)
                                  GestureDetector(
                                    key: const ValueKey(
                                      'lyric_timeline_seek_band',
                                    ),
                                    behavior: HitTestBehavior.translucent,
                                    onTap: () =>
                                        _commitScrubSeek(lrc, scrubLine),
                                    child: const SizedBox.expand(),
                                  ),
                              ],
                            ),
                          ),
                          MouseRegion(
                            cursor: SystemMouseCursors.click,
                            child: GestureDetector(
                              key: const ValueKey(
                                'lyric_timeline_seek_play_button',
                              ),
                              behavior: HitTestBehavior.opaque,
                              onTap: () => _commitScrubSeek(lrc, scrubLine),
                              child: SizedBox.square(
                                dimension: playButtonSize,
                                child: Center(
                                  child: Icon(
                                    Icons.play_arrow_rounded,
                                    size: 20,
                                    color: KonataTheme.pureWhite.withValues(
                                      alpha: 0.92,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            );
          },
        );
      },
    );
  }
}

/// 歌词拖拽定位中央虚线绘制器：自动跳过当前焦点句文本占用区间，仅在两侧空白处绘出轻盈虚线。
class _LyricScrubDashedLinePainter extends CustomPainter {
  const _LyricScrubDashedLinePainter({
    required this.color,
    required this.excludeLeft,
    required this.excludeRight,
  });

  final Color color;
  final double excludeLeft;
  final double excludeRight;

  static const double _dashWidth = 4.5;
  static const double _dashGap = 4.0;

  void _drawDashedSpan(
    Canvas canvas,
    Paint paint,
    double y,
    double startX,
    double endX,
  ) {
    if (endX - startX < _dashWidth) return;
    var x = startX;
    while (x < endX) {
      final segEnd = math.min(x + _dashWidth, endX);
      canvas.drawLine(Offset(x, y), Offset(segEnd, y), paint);
      x += _dashWidth + _dashGap;
    }
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0) return;
    final y = size.height * 0.5;
    final paint = Paint()
      ..color = color
      ..strokeWidth = 1.0
      ..strokeCap = StrokeCap.round;

    const edgeInset = 4.0;
    final maxX = size.width - edgeInset;
    final exLeft = excludeLeft.clamp(edgeInset, maxX);
    final exRight = excludeRight.clamp(exLeft, maxX);

    _drawDashedSpan(canvas, paint, y, edgeInset, exLeft);
    _drawDashedSpan(canvas, paint, y, exRight, maxX);
  }

  @override
  bool shouldRepaint(covariant _LyricScrubDashedLinePainter oldDelegate) {
    return oldDelegate.color != color ||
        (oldDelegate.excludeLeft - excludeLeft).abs() > 0.5 ||
        (oldDelegate.excludeRight - excludeRight).abs() > 0.5;
  }
}
