part of 'video_playback_capsule.dart';

class _CapsuleTimeTextLeaf extends StatefulWidget {
  const _CapsuleTimeTextLeaf({
    required this.positionListenable,
    required this.durationListenable,
    required this.dragSecondsNotifier,
    required this.style,
  });

  final ValueListenable<Duration> positionListenable;
  final ValueListenable<Duration> durationListenable;
  final ValueListenable<double?> dragSecondsNotifier;
  final TextStyle style;

  @override
  State<_CapsuleTimeTextLeaf> createState() => _CapsuleTimeTextLeafState();
}

class _CapsuleTimeTextLeafState extends State<_CapsuleTimeTextLeaf> {
  late int _lastWholeSeconds;

  @override
  void initState() {
    super.initState();
    _lastWholeSeconds = widget.positionListenable.value.inSeconds;
    widget.positionListenable.addListener(_onPositionTick);
    widget.dragSecondsNotifier.addListener(_onDragTick);
  }

  @override
  void didUpdateWidget(covariant _CapsuleTimeTextLeaf oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.positionListenable, widget.positionListenable)) {
      oldWidget.positionListenable.removeListener(_onPositionTick);
      widget.positionListenable.addListener(_onPositionTick);
      _lastWholeSeconds = widget.positionListenable.value.inSeconds;
    }
    if (!identical(oldWidget.dragSecondsNotifier, widget.dragSecondsNotifier)) {
      oldWidget.dragSecondsNotifier.removeListener(_onDragTick);
      widget.dragSecondsNotifier.addListener(_onDragTick);
    }
  }

  @override
  void dispose() {
    widget.positionListenable.removeListener(_onPositionTick);
    widget.dragSecondsNotifier.removeListener(_onDragTick);
    super.dispose();
  }

  void _onPositionTick() {
    if (!mounted || widget.dragSecondsNotifier.value != null) return;
    final nextSec = widget.positionListenable.value.inSeconds;
    if (nextSec == _lastWholeSeconds) return;
    setState(() => _lastWholeSeconds = nextSec);
  }

  void _onDragTick() {
    if (mounted) {
      setState(() {
        if (widget.dragSecondsNotifier.value == null) {
          _lastWholeSeconds = widget.positionListenable.value.inSeconds;
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<Duration>(
      valueListenable: widget.durationListenable,
      builder: (context, dur, _) {
        final dragSec = widget.dragSecondsNotifier.value;
        final cur = dragSec != null ? dragSec.round() : widget.positionListenable.value.inSeconds;
        final tot = dur.inSeconds;
        return Text(
          '${PlaybackRecordHelper.formatClock(cur)} / '
          '${PlaybackRecordHelper.formatClock(tot)}',
          key: const ValueKey('video_capsule_time_text'),
          maxLines: 1,
          softWrap: false,
          overflow: TextOverflow.ellipsis,
          style: widget.style,
        );
      },
    );
  }
}

/// 胶囊外轮廓描边画笔：有活跃顶沿进度条时让出平直顶段，避免双层白线夹缝。
class _VideoCapsuleBorderPainter extends CustomPainter {
  const _VideoCapsuleBorderPainter({
    required this.borderColor,
    required this.omitTopRailSpan,
    required this.railHorizontalInset,
  });

  final Color borderColor;
  final bool omitTopRailSpan;
  final double railHorizontalInset;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    const strokeWidth = 1.0;
    const half = strokeWidth * 0.5;
    final r = (size.height - strokeWidth) * 0.5;
    if (r <= 0) return;

    final paint = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..isAntiAlias = true;

    if (!omitTopRailSpan || size.width <= railHorizontalInset * 2 + 2) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(half, half, size.width - strokeWidth, size.height - strokeWidth),
          Radius.circular(r),
        ),
        paint,
      );
      return;
    }

    final rightArcRect = Rect.fromLTWH(size.width - half - r * 2, half, r * 2, r * 2);
    final leftArcRect = Rect.fromLTWH(half, half, r * 2, r * 2);

    final path = Path()
      ..moveTo(size.width - half - r, half)
      ..arcTo(rightArcRect, -math.pi / 2, math.pi, false)
      ..lineTo(half + r, size.height - half)
      ..arcTo(leftArcRect, math.pi / 2, math.pi, false);
    canvas.drawPath(path, paint);
  }

  @override
  bool shouldRepaint(covariant _VideoCapsuleBorderPainter oldDelegate) {
    return oldDelegate.borderColor != borderColor ||
        oldDelegate.omitTopRailSpan != omitTopRailSpan ||
        oldDelegate.railHorizontalInset != railHorizontalInset;
  }
}

class _ThumbnailHoverBubble extends StatelessWidget {
  const _ThumbnailHoverBubble({
    super.key,
    required this.targetSeconds,
    required this.snappedChapterIndex,
    required this.thumbnailService,
    required this.chapters,
  });

  final double targetSeconds;
  final int? snappedChapterIndex;
  final MpvThumbnailService? thumbnailService;
  final List<PlaybackChapter> chapters;

  PlaybackChapter? _resolveChapter() {
    final snapIdx = snappedChapterIndex;
    if (snapIdx != null && snapIdx >= 0 && snapIdx < chapters.length) {
      return chapters[snapIdx];
    }
    PlaybackChapter? matched;
    for (final ch in chapters) {
      if (ch.startSeconds <= targetSeconds + 0.25) {
        matched = ch;
      } else {
        break;
      }
    }
    return matched;
  }

  Widget _buildFrameSlot(Uint8List? frameBytes, Color secondaryFg) {
    return ClipRRect(
      borderRadius: BorderRadius.circular(KonataPlaybackTokens.thumbnailPreviewRadius),
      child: Container(
        width: KonataPlaybackTokens.thumbnailPreviewDisplayWidth,
        height: KonataPlaybackTokens.thumbnailPreviewDisplayHeight,
        color: KonataTheme.scrimBlackStrong,
        child: frameBytes != null && frameBytes.isNotEmpty
            ? Image.memory(
                frameBytes,
                width: KonataPlaybackTokens.thumbnailPreviewDisplayWidth,
                height: KonataPlaybackTokens.thumbnailPreviewDisplayHeight,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                filterQuality: FilterQuality.medium,
                errorBuilder: (_, _, _) => Center(child: Icon(Icons.movie_outlined, size: 22, color: secondaryFg)),
              )
            : Center(child: Icon(Icons.movie_outlined, size: 22, color: secondaryFg)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final chapter = _resolveChapter();
    final timeLabel = PlaybackRecordHelper.formatClock(math.max(0, targetSeconds.round()));
    final chapterTitle = chapter?.title.trim();

    return Container(
      padding: const EdgeInsets.all(6),
      decoration: BoxDecoration(
        color: KonataPlaybackTokens.popoverSurface(p),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: KonataPlaybackTokens.glassBorder(p), width: 1),
        boxShadow: [BoxShadow(color: KonataPlaybackTokens.shadowColor(p), blurRadius: 18, offset: const Offset(0, 6))],
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (thumbnailService != null)
            ListenableBuilder(
              listenable: thumbnailService!,
              builder: (context, _) {
                final bytes = thumbnailService!.resolvePreviewFrame(targetSeconds);
                return _buildFrameSlot(bytes, p.textSecondary);
              },
            )
          else
            _buildFrameSlot(null, p.textSecondary),
          const SizedBox(height: 5),
          SizedBox(
            width: KonataPlaybackTokens.thumbnailPreviewDisplayWidth,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (chapterTitle != null && chapterTitle.isNotEmpty) ...[
                  Flexible(
                    child: Text(
                      chapterTitle,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: p.textSecondary, fontSize: 11.0, fontWeight: FontWeight.w500),
                    ),
                  ),
                  const SizedBox(width: 6),
                ],
                Text(
                  timeLabel,
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    color: p.textPrimary,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    fontFeatures: KonataPlaybackTokens.tabularNumbers,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
