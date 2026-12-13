part of 'audio_playback_capsule.dart';

/// 跟随逻辑播放位置重绘的音频进度条，定位时改用手势预览。
class AudioLeafDurationScrubber extends StatefulWidget {
  /// 构造带有当前时间和总时长的进度条。
  const AudioLeafDurationScrubber({
    super.key,
    required this.positionListenable,
    required this.durationListenable,
    required this.onSeekTo,
    this.compact = false,
  }) : _edge = false;

  const AudioLeafDurationScrubber._topEdge({
    required super.key,
    required this.positionListenable,
    required this.durationListenable,
    required this.onSeekTo,
  }) : compact = false,
       _edge = true;

  /// 当前曲目逻辑播放位置。
  final ValueListenable<Duration> positionListenable;

  /// 当前曲目总时长。
  final ValueListenable<Duration> durationListenable;

  /// 点击或拖动结束时定位至对应毫秒。
  final Future<void> Function(Duration position) onSeekTo;

  /// 是否采用紧凑字号与轨道高度。
  final bool compact;
  final bool _edge;

  @override
  State<AudioLeafDurationScrubber> createState() =>
      _AudioLeafDurationScrubberState();
}

class _AudioLeafDurationScrubberState extends State<AudioLeafDurationScrubber> {
  final _preview = ValueNotifier<double?>(null);
  bool _hovering = false;
  int? _pointer;

  @override
  void didUpdateWidget(AudioLeafDurationScrubber oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.positionListenable != widget.positionListenable ||
        oldWidget.durationListenable != widget.durationListenable) {
      _pointer = null;
      _preview.value = null;
    }
  }

  @override
  void dispose() {
    _preview.dispose();
    super.dispose();
  }

  void _setPreview(double? seconds) {
    final wasDragging = _preview.value != null;
    if (wasDragging != (seconds != null)) {
      setState(() => _preview.value = seconds);
    } else {
      _preview.value = seconds;
    }
  }

  void _seek(double? seconds) {
    _setPreview(null);
    final total = widget.durationListenable.value.inMilliseconds;
    if (seconds == null || total <= 100) return;
    final millis = (seconds * 1000).round().clamp(0, total);
    unawaited(widget.onSeekTo(Duration(milliseconds: millis)));
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.palette;
    final fill = KonataPlaybackTokens.capsuleProgressFillFor(palette);
    final track = KonataPlaybackTokens.capsuleProgressTrackFor(palette);
    final edge = widget._edge;
    return ValueListenableBuilder<Duration>(
      // 同一视口更换时钟时也要回收旧的手势识别器，避免松手定位到新曲目。
      key: ValueKey((widget.positionListenable, widget.durationListenable)),
      valueListenable: widget.durationListenable,
      builder: (context, duration, _) {
        final totalMs = math.max(0, duration.inMilliseconds);
        final total = totalMs / 1000.0;
        final enabled = totalMs > 100;
        final dragging = _preview.value != null;
        final active = _hovering || dragging;
        final strip = MouseRegion(
          cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
          onEnter: (_) => setState(() => _hovering = true),
          onExit: (_) => setState(() => _hovering = false),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final width = math.max(1.0, constraints.maxWidth);
              double at(double dx) => (dx / width).clamp(0.0, 1.0) * total;
              Widget paint(double expansion) => CustomPaint(
                size: Size(width, edge ? 12 : 24),
                painter: _ProgressPainter(
                  position: widget.positionListenable,
                  preview: dragging ? _preview : null,
                  total: total,
                  fill: fill,
                  track: track,
                  compact: widget.compact,
                  edge: edge,
                  active: active,
                  expansion: expansion,
                ),
              );
              return GestureDetector(
                key: ValueKey(
                  edge
                      ? 'salt_smoke_top_progress_line'
                      : 'audio_leaf_scrubber_track',
                ),
                behavior: HitTestBehavior.opaque,
                onTapDown: enabled
                    ? (d) => _seek(at(d.localPosition.dx))
                    : null,
                onHorizontalDragStart: enabled
                    ? (d) => _setPreview(at(d.localPosition.dx))
                    : null,
                onHorizontalDragUpdate: enabled
                    ? (d) => _setPreview(at(d.localPosition.dx))
                    : null,
                onHorizontalDragEnd: (_) => _seek(_preview.value),
                onHorizontalDragCancel: () => _setPreview(null),
                child: Listener(
                  // 手势已被识别后，系统取消也会触发拖动结束，必须先清除预览。
                  onPointerDown: (event) => _pointer ??= event.pointer,
                  onPointerUp: (event) {
                    if (event.pointer == _pointer) _pointer = null;
                  },
                  onPointerCancel: (event) {
                    if (!mounted || event.pointer != _pointer) return;
                    _pointer = null;
                    _setPreview(null);
                  },
                  child: RepaintBoundary(
                    child: edge
                        ? paint(0)
                        : TweenAnimationBuilder<double>(
                            tween: Tween(end: active ? 1.0 : 0.0),
                            duration: const Duration(milliseconds: 120),
                            builder: (_, expansion, _) => paint(expansion),
                          ),
                  ),
                ),
              );
            },
          ),
        );
        if (edge) return strip;
        final timeStyle = TextStyle(
          color: palette.textSecondary,
          fontSize: widget.compact ? 11.0 : 11.5,
          fontFeatures: const [FontFeature.tabularFigures()],
          fontWeight: FontWeight.w500,
        );
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            strip,
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  _ElapsedClock(
                    position: widget.positionListenable,
                    preview: _preview,
                    maxMillis: totalMs,
                    style: timeStyle,
                  ),
                  Text(
                    totalMs > 0
                        ? PlaybackRecordHelper.formatClock(total.round())
                        : '--:--',
                    style: timeStyle,
                  ),
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

// 进度直接驱动绘制，轨道、填充和发光圆点沿用原有尺寸与阴影。
class _ProgressPainter extends CustomPainter {
  _ProgressPainter({
    required this.position,
    required this.preview,
    required this.total,
    required this.track,
    required this.fill,
    required this.compact,
    required this.edge,
    required this.active,
    required this.expansion,
  }) : super(repaint: total > 0.1 ? preview ?? position : null);

  final ValueListenable<Duration> position;
  final ValueListenable<double?>? preview;
  final double total;
  final Color track;
  final Color fill;
  final bool compact;
  final bool edge;
  final bool active;
  final double expansion;

  @override
  void paint(Canvas canvas, Size size) {
    final seconds = preview?.value ?? position.value.inMilliseconds / 1000.0;
    final fraction = total > 0.1 ? (seconds / total).clamp(0.0, 1.0) : 0.0;
    final height = edge
        ? (active ? 3.5 : 2.2)
        : (active
              ? 4.0
              : compact
              ? 3.0
              : 3.5);
    final y = edge ? 0.0 : (size.height - height) * 0.5;
    RRect bar(double width) => RRect.fromRectAndRadius(
      Rect.fromLTWH(0, y, width, height),
      const Radius.circular(999),
    );
    final end = size.width * fraction;
    final filledBar = bar(end);
    canvas.drawRRect(bar(size.width), Paint()..color = track);
    canvas.drawRRect(
      filledBar,
      BoxShadow(
        color: fill.withValues(alpha: edge ? 0.55 : 0.42),
        blurRadius: 8,
      ).toPaint(),
    );
    canvas.drawRRect(filledBar, Paint()..color = fill.withValues(alpha: 0.94));

    if (edge && !active) return;
    final diameter = edge ? 8.0 : (active ? 12.0 : 9.0);
    final radius = edge ? 4.0 : (9.0 + 3.0 * expansion) * 0.5;
    final left = (end - diameter * 0.5).clamp(
      0.0,
      math.max(0.0, size.width - diameter),
    );
    final center = Offset(left + radius, y + height * 0.5);
    canvas.drawCircle(
      center,
      radius,
      BoxShadow(
        color: fill.withValues(alpha: edge ? 0.65 : 0.55),
        blurRadius: edge ? 10.0 : 6.0 + expansion * 4.0,
      ).toPaint(),
    );
    canvas.drawCircle(center, radius, Paint()..color = fill);
  }

  @override
  bool shouldRepaint(_ProgressPainter old) =>
      old.position != position ||
      old.preview != preview ||
      old.total != total ||
      old.track != track ||
      old.fill != fill ||
      old.compact != compact ||
      old.edge != edge ||
      old.active != active ||
      old.expansion != expansion;
}

// 仅在四舍五入后的可见秒数变化时更新文字。横屏时钟独立显示实际播放位置。
class _ElapsedClock extends StatefulWidget {
  const _ElapsedClock({
    required this.position,
    required this.style,
    this.preview,
    this.maxMillis,
  });

  final ValueListenable<Duration> position;
  final TextStyle style;
  final ValueListenable<double?>? preview;
  final int? maxMillis;

  @override
  State<_ElapsedClock> createState() => _ElapsedClockState();
}

class _ElapsedClockState extends State<_ElapsedClock> {
  late int _seconds;

  int _read() {
    final preview = widget.preview?.value;
    final max = widget.maxMillis;
    if (preview != null && max != null && max > 100) {
      return math.min(preview, max / 1000.0).round();
    }
    final millis = widget.position.value.inMilliseconds;
    return ((max == null ? math.max(0, millis) : millis.clamp(0, max)) / 1000)
        .round();
  }

  void _update() {
    final next = _read();
    if (next != _seconds) setState(() => _seconds = next);
  }

  @override
  void initState() {
    super.initState();
    widget.position.addListener(_update);
    widget.preview?.addListener(_update);
    _seconds = _read();
  }

  @override
  void didUpdateWidget(_ElapsedClock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.position != oldWidget.position) {
      oldWidget.position.removeListener(_update);
      widget.position.addListener(_update);
    }
    if (widget.preview != oldWidget.preview) {
      oldWidget.preview?.removeListener(_update);
      widget.preview?.addListener(_update);
    }
    _seconds = _read();
  }

  @override
  void dispose() {
    widget.position.removeListener(_update);
    widget.preview?.removeListener(_update);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Text(PlaybackRecordHelper.formatClock(_seconds), style: widget.style);
}

// 时长可能晚于首帧到达，用实际显示的时间格式测量两段时钟所需宽度。
class _LeafCapsuleClock extends StatelessWidget {
  const _LeafCapsuleClock({
    super.key,
    required this.positionListenable,
    required this.durationListenable,
    required this.metadataWidth,
  });

  final ValueListenable<Duration> positionListenable;
  final ValueListenable<Duration> durationListenable;
  final double metadataWidth;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final style = TextStyle(
      color: p.textSecondary,
      fontSize: 11.5,
      fontWeight: FontWeight.w500,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return RepaintBoundary(
      child: ValueListenableBuilder<Duration>(
        valueListenable: durationListenable,
        builder: (context, duration, _) {
          final totalSec = (duration.inMilliseconds / 1000.0).round();
          final totalLabel = totalSec > 0
              ? PlaybackRecordHelper.formatClock(totalSec)
              : '--:--';
          final sample = PlaybackRecordHelper.formatClock(
            math.max(60, totalSec),
          );
          final painter = TextPainter(
            text: TextSpan(text: '$sample / $sample', style: style),
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
          )..layout();
          final stacked = metadataWidth - painter.width < 220;
          painter.dispose();
          final current = _ElapsedClock(
            position: positionListenable,
            style: style,
          );
          if (stacked) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                current,
                Text('/ $totalLabel', style: style),
              ],
            );
          }
          return Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              current,
              Text(' / ', style: style.copyWith(color: p.textMuted)),
              Text(totalLabel, style: style),
            ],
          );
        },
      ),
    );
  }
}
