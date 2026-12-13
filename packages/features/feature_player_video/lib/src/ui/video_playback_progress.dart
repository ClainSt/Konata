part of 'video_playback_capsule.dart';

class _VideoTopProgressRail extends StatefulWidget {
  const _VideoTopProgressRail({
    required this.totalSeconds,
    required this.activeDuration,
    required this.positionListenable,
    required this.bufferedListenable,
    required this.dragSecondsNotifier,
    required this.previewNotifier,
    required this.chapters,
    required this.thumbnailService,
    required this.isDark,
    required this.trackColor,
    required this.fillColor,
    required this.bufferedColor,
    required this.onUserInteraction,
    required this.onSeek,
  });

  final double totalSeconds;
  final double Function() activeDuration;
  final ValueListenable<Duration> positionListenable;
  final ValueListenable<Duration> bufferedListenable;
  final ValueNotifier<double?> dragSecondsNotifier;
  final ValueNotifier<_ScrubPreviewSnapshot?> previewNotifier;
  final List<PlaybackChapter> chapters;
  final MpvThumbnailService? thumbnailService;
  final bool isDark;
  final Color trackColor;
  final Color fillColor;
  final Color bufferedColor;
  final VoidCallback? onUserInteraction;
  final ValueChanged<double> onSeek;

  double get currentSeconds =>
      dragSecondsNotifier.value ??
      positionListenable.value.inMilliseconds / 1000.0;
  double get currentRatio => (currentSeconds / totalSeconds).clamp(0.0, 1.0);

  @override
  State<_VideoTopProgressRail> createState() => _VideoTopProgressRailState();
}

class _VideoTopProgressRailState extends State<_VideoTopProgressRail> {
  bool _hovered = false;
  bool _dragging = false;
  int? _pointer;
  int? _snappedChapterIndex;

  Listenable get _progress =>
      _dragging ? widget.dragSecondsNotifier : widget.positionListenable;

  void _finishDrag({required bool commit}) {
    if (!mounted || !_dragging) return;
    final target = widget.dragSecondsNotifier.value;
    final clearPreview = !_hovered || !commit;
    setState(() {
      _dragging = false;
      if (clearPreview) _snappedChapterIndex = null;
    });
    widget.dragSecondsNotifier.value = null;
    if (clearPreview) {
      widget.previewNotifier.value = null;
      widget.thumbnailService?.requestPreview(null);
    }
    if (commit && target != null) {
      final total = widget.activeDuration();
      if (total > 0) widget.onSeek(target.clamp(0.0, total));
    }
  }

  List<int> _resolveVisibleChapterIndices(double railWidth) {
    if (widget.chapters.isEmpty || widget.totalSeconds <= 0 || railWidth <= 0) {
      return const <int>[];
    }
    const halfTri = VideoPlaybackCapsule.chapterTriangleWidth * 0.5;
    final minX = math.min(halfTri, railWidth * 0.5);
    final maxX = math.max(minX, railWidth - halfTri);

    double centerXFor(int index) {
      final ratio = (widget.chapters[index].startSeconds / widget.totalSeconds)
          .clamp(0.0, 1.0);
      return (ratio * railWidth).clamp(minX, maxX);
    }

    final candidates = <int>[];
    for (var i = 0; i < widget.chapters.length; i++) {
      final start = widget.chapters[i].startSeconds;
      if (start > 0 && start < widget.totalSeconds) {
        candidates.add(i);
      }
    }

    final acceptedCenters = <double>[];
    final visible = <int>[];
    final activeSnap = _snappedChapterIndex;
    if (activeSnap != null && candidates.contains(activeSnap)) {
      visible.add(activeSnap);
      acceptedCenters.add(centerXFor(activeSnap));
    }

    for (final idx in candidates) {
      if (visible.contains(idx)) continue;
      final cx = centerXFor(idx);
      var overlaps = false;
      for (final existing in acceptedCenters) {
        if ((cx - existing).abs() < VideoPlaybackCapsule.chapterMinSpacingPx) {
          overlaps = true;
          break;
        }
      }
      if (!overlaps) {
        visible.add(idx);
        acceptedCenters.add(cx);
      }
    }

    visible.sort((a, b) {
      if (a == activeSnap) return 1;
      if (b == activeSnap) return -1;
      return a.compareTo(b);
    });
    return visible;
  }

  _ScrubPreviewSnapshot? _resolvePointerTarget(
    double localDx,
    double railWidth,
    List<int> visibleChapters,
  ) {
    final total = widget.activeDuration();
    if (railWidth <= 0 || total <= 0) return null;
    final rawRatio = (localDx / railWidth).clamp(0.0, 1.0);
    final hoverX = rawRatio * railWidth;

    if (visibleChapters.isNotEmpty) {
      var bestIdx = -1;
      var bestX = 0.0;
      var bestDist = double.infinity;
      final positions = <(int index, double x)>[];
      for (final idx in visibleChapters) {
        final start = widget.chapters[idx].startSeconds;
        if (start >= total) continue;
        final cx = (start / total) * railWidth;
        positions.add((idx, cx));
        final dist = (hoverX - cx).abs();
        if (dist < bestDist) {
          bestDist = dist;
          bestIdx = idx;
          bestX = cx;
        }
      }
      if (bestIdx >= 0) {
        var nearestNeighbor = double.infinity;
        for (final entry in positions) {
          if (entry.$1 == bestIdx) continue;
          final d = (entry.$2 - bestX).abs();
          if (d < nearestNeighbor) nearestNeighbor = d;
        }
        final snapRadius = math.min(
          VideoPlaybackCapsule.chapterSnapRadiusPx,
          nearestNeighbor * 0.45,
        );
        if (bestDist <= snapRadius) {
          final startSec = widget.chapters[bestIdx].startSeconds;
          return (
            targetSeconds: startSec,
            anchorRatio: startSec / total,
            snappedChapterIndex: bestIdx,
          );
        }
      }
    }

    return (
      targetSeconds: rawRatio * total,
      anchorRatio: rawRatio,
      snappedChapterIndex: null,
    );
  }

  void _updateHoverOrScrub(
    double localDx,
    double railWidth,
    List<int> visibleChapters, {
    required bool isDrag,
  }) {
    final resolved = _resolvePointerTarget(localDx, railWidth, visibleChapters);
    if (resolved == null) return;
    if (_snappedChapterIndex != resolved.snappedChapterIndex) {
      setState(() => _snappedChapterIndex = resolved.snappedChapterIndex);
    }
    if (isDrag) {
      widget.dragSecondsNotifier.value = resolved.targetSeconds;
    }
    widget.previewNotifier.value = resolved;
    widget.thumbnailService?.requestPreview(resolved.targetSeconds);
  }

  @override
  Widget build(BuildContext context) {
    final isActive = _hovered || _dragging;

    return LayoutBuilder(
      builder: (context, constraints) {
        final railWidth = constraints.maxWidth > 0 ? constraints.maxWidth : 1.0;
        final visibleChapters = _resolveVisibleChapterIndices(railWidth);
        final markers = visibleChapters.isEmpty
            ? null
            : _VideoChapterMarkers(
                rail: widget,
                progress: _progress,
                visible: visibleChapters,
                width: railWidth,
                snappedIndex: _snappedChapterIndex,
              );

        return MouseRegion(
          cursor: widget.totalSeconds > 0
              ? SystemMouseCursors.click
              : SystemMouseCursors.basic,
          onEnter: (e) {
            if (!_hovered) {
              setState(() => _hovered = true);
            }
            _updateHoverOrScrub(
              e.localPosition.dx,
              railWidth,
              visibleChapters,
              isDrag: false,
            );
          },
          onHover: (e) {
            _updateHoverOrScrub(
              e.localPosition.dx,
              railWidth,
              visibleChapters,
              isDrag: false,
            );
          },
          onExit: (_) {
            setState(() {
              _hovered = false;
              if (!_dragging) {
                _snappedChapterIndex = null;
              }
            });
            if (!_dragging) {
              widget.previewNotifier.value = null;
              widget.thumbnailService?.requestPreview(null);
            }
          },
          child: GestureDetector(
            key: const ValueKey('video_capsule_progress_rail'),
            behavior: HitTestBehavior.opaque,
            onTapUp: (d) {
              widget.onUserInteraction?.call();
              final resolved = _resolvePointerTarget(
                d.localPosition.dx,
                railWidth,
                visibleChapters,
              );
              if (resolved != null) widget.onSeek(resolved.targetSeconds);
            },
            onHorizontalDragStart: (d) {
              widget.onUserInteraction?.call();
              setState(() => _dragging = true);
              _updateHoverOrScrub(
                d.localPosition.dx,
                railWidth,
                visibleChapters,
                isDrag: true,
              );
            },
            onHorizontalDragUpdate: (d) {
              if (!_dragging || widget.dragSecondsNotifier.value == null) {
                return;
              }
              widget.onUserInteraction?.call();
              _updateHoverOrScrub(
                d.localPosition.dx,
                railWidth,
                visibleChapters,
                isDrag: true,
              );
            },
            onHorizontalDragEnd: (_) => _finishDrag(commit: true),
            onHorizontalDragCancel: () => _finishDrag(commit: false),
            // 手势已被识别后，系统取消也可能走拖动结束回调，先撤销本次操作。
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (event) => _pointer ??= event.pointer,
              onPointerUp: (event) {
                if (event.pointer == _pointer) _pointer = null;
              },
              onPointerCancel: (event) {
                if (event.pointer != _pointer) return;
                _pointer = null;
                _finishDrag(commit: false);
              },
              child: TweenAnimationBuilder<double>(
                tween: Tween<double>(
                  end: isActive
                      ? VideoPlaybackCapsule.railHoverHeight
                      : VideoPlaybackCapsule.railRestHeight,
                ),
                duration: KonataTheme.motionFast,
                curve: Curves.easeOutCubic,
                builder: (context, animatedRailHeight, _) {
                  return Stack(
                    clipBehavior: Clip.none,
                    children: [
                      // 1. 紧贴胶囊平直顶边（y = 0）的连续完整底轨、缓冲条与已播填充条。
                      Positioned(
                        left: 0,
                        right: 0,
                        top: 0,
                        height: animatedRailHeight,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: widget.trackColor,
                            borderRadius: BorderRadius.vertical(
                              bottom: Radius.circular(animatedRailHeight),
                            ),
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.vertical(
                              bottom: Radius.circular(animatedRailHeight),
                            ),
                            child: CustomPaint(
                              painter: _VideoRailFillPainter(
                                rail: widget,
                                active: isActive,
                                progress: _progress,
                              ),
                            ),
                          ),
                        ),
                      ),
                      // 2. 顶边 100% 平齐（y = 0）内指圆角倒三角章节点：已播实心融合，未播柔和弱化，磁吸放大 1.28x。
                      ?markers,
                      // 3. 悬停/拖拽显示的圆形播放头：圆心严格垂直居中对齐轨道中心线（dy = railHeight / 2）。
                      if (isActive)
                        ListenableBuilder(
                          listenable: _progress,
                          builder: (context, _) {
                            final ratio = widget.currentRatio;
                            const thumbSize =
                                VideoPlaybackCapsule.playheadThumbSize;
                            final thumbLeft =
                                (ratio * railWidth - thumbSize / 2).clamp(
                                  -thumbSize * 0.5,
                                  railWidth - thumbSize * 0.5,
                                );
                            final thumbTop =
                                animatedRailHeight * 0.5 - thumbSize * 0.5;
                            return Positioned(
                              left: thumbLeft,
                              top: thumbTop,
                              child: IgnorePointer(
                                child: Container(
                                  key: const ValueKey(
                                    'video_capsule_playhead_thumb',
                                  ),
                                  width: thumbSize,
                                  height: thumbSize,
                                  decoration: BoxDecoration(
                                    color: widget.fillColor,
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                      color: widget.isDark
                                          ? const Color(0xFF141822)
                                          : KonataTheme.pureWhite,
                                      width: 1.5,
                                    ),
                                    boxShadow: const <BoxShadow>[
                                      BoxShadow(
                                        color: Color(0x59000000),
                                        blurRadius: 6,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            );
                          },
                        ),
                    ],
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}

/// 标记层只在可见章节起点被跨过时更新，拖动时改听预览进度。
class _VideoChapterMarkers extends StatefulWidget {
  const _VideoChapterMarkers({
    required this.rail,
    required this.progress,
    required this.visible,
    required this.width,
    required this.snappedIndex,
  });

  final _VideoTopProgressRail rail;
  final Listenable progress;
  final List<int> visible;
  final double width;
  final int? snappedIndex;

  @override
  State<_VideoChapterMarkers> createState() => _VideoChapterMarkersState();
}

class _VideoChapterMarkersState extends State<_VideoChapterMarkers> {
  double _lower = double.negativeInfinity;
  double _upper = double.infinity;

  @override
  void initState() {
    super.initState();
    widget.progress.addListener(_onProgress);
  }

  @override
  void didUpdateWidget(_VideoChapterMarkers oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.progress != widget.progress) {
      oldWidget.progress.removeListener(_onProgress);
      widget.progress.addListener(_onProgress);
    }
  }

  @override
  void dispose() {
    widget.progress.removeListener(_onProgress);
    super.dispose();
  }

  void _onProgress() {
    final seconds = widget.rail.currentSeconds;
    if (seconds < _lower || seconds >= _upper) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    // 磁吸标记可能排在最后，按起点求出本次样式有效的左闭右开区间。
    final seconds = widget.rail.currentSeconds;
    _lower = double.negativeInfinity;
    _upper = double.infinity;
    final children = <Widget>[];
    for (final index in widget.visible) {
      final chapter = widget.rail.chapters[index];
      final passed = seconds >= chapter.startSeconds;
      if (passed) {
        _lower = math.max(_lower, chapter.startSeconds);
      } else {
        _upper = math.min(_upper, chapter.startSeconds);
      }
      children.add(
        _buildChapterTriangleMarker(
          chapter: chapter,
          railWidth: widget.width,
          passed: passed,
          snapped: index == widget.snappedIndex,
        ),
      );
    }
    return RepaintBoundary(
      child: Stack(clipBehavior: Clip.none, children: children),
    );
  }

  Widget _buildChapterTriangleMarker({
    required PlaybackChapter chapter,
    required double railWidth,
    required bool passed,
    required bool snapped,
  }) {
    const triW = VideoPlaybackCapsule.chapterTriangleWidth;
    const triH = VideoPlaybackCapsule.chapterTriangleHeight;
    final ratio = (chapter.startSeconds / widget.rail.totalSeconds).clamp(
      0.0,
      1.0,
    );
    final maxCenter = math.max(triW * 0.5, railWidth - triW * 0.5);
    final centerX = (ratio * railWidth).clamp(triW * 0.5, maxCenter);
    final color = passed
        ? widget.rail.fillColor
        : widget.rail.fillColor.withValues(
            alpha: widget.rail.isDark ? 0.42 : 0.40,
          );

    return Positioned(
      left: centerX - triW * 0.5,
      top: 0.0,
      child: IgnorePointer(
        child: AnimatedScale(
          scale: snapped ? VideoPlaybackCapsule.chapterTriangleHoverScale : 1.0,
          alignment: Alignment.topCenter,
          duration: KonataTheme.motionFast,
          curve: Curves.easeOutCubic,
          child: SizedBox(
            key: ValueKey('video_chapter_marker_${chapter.index}'),
            width: triW,
            height: triH,
            child: CustomPaint(
              painter: _ChapterInvertedTrianglePainter(color: color),
            ),
          ),
        ),
      ),
    );
  }
}

/// 缓冲与已播轨道直接响应进度通知，沿用外层裁剪和深色投影。
class _VideoRailFillPainter extends CustomPainter {
  _VideoRailFillPainter({
    required this.rail,
    required this.active,
    required this.progress,
  }) : super(repaint: Listenable.merge([rail.bufferedListenable, progress]));

  final _VideoTopProgressRail rail;
  final bool active;
  final Listenable progress;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final buffered = rail.bufferedListenable.value.inMilliseconds / 1000.0;
    final bufferedWidth =
        (buffered / rail.totalSeconds).clamp(0.0, 1.0) * size.width;
    if (bufferedWidth > 0) {
      canvas.drawRect(
        Rect.fromLTWH(0, 0, bufferedWidth, size.height),
        Paint()..color = rail.bufferedColor,
      );
    }
    final width = rail.currentRatio * size.width;
    final shape = BorderRadius.horizontal(
      right: Radius.circular(size.height),
    ).toRRect(Rect.fromLTWH(0, 0, width, size.height));
    if (rail.isDark) {
      final shadow = BoxShadow(
        color: rail.fillColor.withValues(alpha: active ? 0.56 : 0.36),
        blurRadius: active ? 8 : 4,
      );
      canvas.drawRRect(shape, shadow.toPaint());
    }
    canvas.drawRRect(shape, Paint()..color = rail.fillColor);
  }

  @override
  bool shouldRepaint(_VideoRailFillPainter oldDelegate) =>
      progress != oldDelegate.progress ||
      active != oldDelegate.active ||
      rail.bufferedListenable != oldDelegate.rail.bufferedListenable ||
      rail.totalSeconds != oldDelegate.rail.totalSeconds ||
      rail.fillColor != oldDelegate.rail.fillColor ||
      rail.bufferedColor != oldDelegate.rail.bufferedColor ||
      rail.isDark != oldDelegate.rail.isDark;
}

/// 顶边平齐（`y = 0`）、向胶囊内部微指的圆角倒三角章节点画笔（`10×7.5px` 比例）。
class _ChapterInvertedTrianglePainter extends CustomPainter {
  const _ChapterInvertedTrianglePainter({required this.color});

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    if (w <= 0 || h <= 0) return;
    final path = Path()
      ..moveTo(w * 0.03, 0.0)
      ..lineTo(w * 0.97, 0.0)
      ..lineTo(w * 0.585, h * 0.84)
      ..quadraticBezierTo(w * 0.5, h * 0.987, w * 0.415, h * 0.84)
      ..close();
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _ChapterInvertedTrianglePainter oldDelegate) {
    return oldDelegate.color != color;
  }
}
