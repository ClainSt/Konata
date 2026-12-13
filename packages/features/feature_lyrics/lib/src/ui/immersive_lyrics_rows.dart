part of 'immersive_lyrics_viewport.dart';

// 句子位置和拖拽焦点不影响歌词内容，只有正文、时钟来源或显示配置变化才重建列表。
typedef _LineContent = ({
  String itemId,
  LrcDocument document,
  List<ActiveSpanLyricLine> spans,
  bool showRomaji,
  bool showTranslation,
  double offset,
  bool compact,
  bool centerAligned,
  ValueListenable<Duration> position,
  ValueListenable<bool> playing,
  EdgeInsets padding,
  Size viewportSize,
  TextScaler textScaler,
});

// 当前句作为前后两段的分界，之前的行向上生成，语义序号仍按歌词时间顺序递增。
Widget _buildLyricsList({
  required _LineContent content,
  required ScrollController controller,
  required Map<int, BuildContext> mountedLines,
  required int origin,
}) {
  const pivotKey = ValueKey('lyric_scroll_origin');
  final count = content.document.lines.length;
  final padding = content.padding;
  Widget row(int index) => _ViewportLine(
    key: ValueKey(index),
    index: index,
    content: content,
    mountedLines: mountedLines,
  );
  return CustomScrollView(
    key: const ValueKey('immersive_lyrics_list'),
    controller: controller,
    center: pivotKey,
    // 分界句从定位带上沿开始，末句作为分界时也不会被滚到视口顶端。
    anchor: origin > 0 && content.viewportSize.height > 0
        ? (padding.top / content.viewportSize.height).clamp(0.0, 1.0)
        : 0.0,
    semanticChildCount: count,
    slivers: [
      if (origin > 0)
        SliverPadding(
          padding: padding.copyWith(bottom: 0),
          sliver: SliverList(
            delegate: SliverChildBuilderDelegate(
              (_, i) => row(origin - i - 1),
              childCount: origin,
              semanticIndexCallback: (_, i) => origin - i - 1,
            ),
          ),
        ),
      SliverPadding(
        key: pivotKey,
        padding: origin == 0 ? padding : padding.copyWith(top: 0),
        sliver: SliverList(
          delegate: SliverChildBuilderDelegate(
            (_, i) => row(origin + i),
            childCount: count - origin,
            semanticIndexOffset: origin,
          ),
        ),
      ),
    ],
  );
}

class _LyricFocus extends InheritedModel<int> {
  const _LyricFocus({
    required this.active,
    required this.scrub,
    required super.child,
  });

  final int active;
  final int? scrub;

  @override
  bool updateShouldNotify(_LyricFocus oldWidget) =>
      active != oldWidget.active || scrub != oldWidget.scrub;

  @override
  bool updateShouldNotifyDependent(
    _LyricFocus oldWidget,
    Set<int> dependencies,
  ) {
    if ((scrub == null) != (oldWidget.scrub == null)) return true;
    for (final index in dependencies) {
      if (scrub != oldWidget.scrub &&
          (index == scrub || index == oldWidget.scrub)) {
        return true;
      }
      if (active == oldWidget.active) continue;
      if (index == active ||
          index == oldWidget.active ||
          (index == 0 && (active < 0) != (oldWidget.active < 0))) {
        return true;
      }
      if (scrub == null &&
          ImmersiveLyricLineLeaf.distanceBucket(index, active) !=
              ImmersiveLyricLineLeaf.distanceBucket(index, oldWidget.active)) {
        return true;
      }
    }
    return false;
  }
}

// 只登记当前列表实际挂载的行。列表回收或移出树时立即撤销，避免持有失效上下文。
class _ViewportLine extends StatefulWidget {
  const _ViewportLine({
    required super.key,
    required this.index,
    required this.content,
    required this.mountedLines,
  });

  final int index;
  final _LineContent content;
  final Map<int, BuildContext> mountedLines;

  @override
  State<_ViewportLine> createState() => _ViewportLineState();
}

class _ViewportLineState extends State<_ViewportLine> {
  @override
  void initState() {
    super.initState();
    widget.mountedLines[widget.index] = context;
  }

  @override
  void activate() {
    super.activate();
    widget.mountedLines[widget.index] = context;
  }

  @override
  void deactivate() {
    if (identical(widget.mountedLines[widget.index], context)) {
      widget.mountedLines.remove(widget.index);
    }
    super.deactivate();
  }

  @override
  Widget build(BuildContext context) {
    final content = widget.content;
    final index = widget.index;
    final focus = InheritedModel.inheritFrom<_LyricFocus>(
      context,
      aspect: index,
    )!;
    final doc = content.document;
    return ImmersiveLyricLineLeaf(
      index: index,
      line: doc.lines[index],
      activeLyricIndex: focus.active,
      positionListenable: content.position,
      isPlayingListenable: content.playing,
      showRomaji: content.showRomaji,
      showTranslation: content.showTranslation,
      lyricOffsetSeconds: content.offset,
      nextLineStartSeconds: index + 1 < doc.lines.length
          ? doc.lines[index + 1].startSeconds
          : null,
      activeSpanLine: index < content.spans.length
          ? content.spans[index]
          : null,
      estimatedSecondsPerChar: doc.estimatedSecondsPerChar,
      secondsPerMora: doc.secondsPerMora,
      isJapaneseSong: doc.isJapaneseSong,
      compact: content.compact,
      centerAligned: content.centerAligned,
      userScrolling: focus.scrub != null,
      isScrubFocused: focus.scrub == index,
    );
  }
}
