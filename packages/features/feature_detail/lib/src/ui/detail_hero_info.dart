import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/rendering.dart'
    show
        PaintingContext,
        RenderAbstractViewport,
        RenderAnimatedOpacity,
        RenderConstrainedBox,
        RenderFlex,
        RenderIgnorePointer,
        RenderMouseRegion,
        RenderPadding,
        RenderPointerListener,
        RenderPositionedBox,
        RenderProxyBox,
        RenderSemanticsAnnotations,
        RenderSemanticsGestureHandler,
        RenderStack,
        RenderWrap;
import 'package:flutter/widgets.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/detail_display_preferences.dart';
import '../state/detail_supplementary_view_data.dart';
import '../state/work_rescrape_state.dart';
import 'detail_gear_menu.dart';
import 'detail_owned_composed_material.dart';
import 'detail_rescrape_progress_pill.dart';
import 'detail_stylized_title_block.dart';
import 'inline_expandable_synopsis.dart';
import 'series_switcher_dropdown.dart';
import 'wide_hero_scroll_controller.dart';

/// 宽版主播放按钮在同场绘制中读到的原画元数据，不持有图片句柄。
typedef DetailWideHeroPaintObservation = ({int frameIndex, Size sourcePixels});

/// 默认关闭的被动绘制见证；回调只记录，不发起界面变更。
typedef DetailWideHeroPaintWitness = ({
  KonataManagedImageFrameFeed feed,
  ValueChanged<DetailWideHeroPaintObservation?> observe,
});

/// 宽舞台内层见证的同步输入；只保存代次与尺寸，不保留图片或渲染对象。
typedef DetailWideInnerScene = ({
  GlobalKey shell,
  GlobalKey scrollHost,
  Object view,
  double dpr,
  ScrollController scroll,
  DetailWideSurfaceSignal signal,
  ({Object generation, double scale, Size pixels})? source,
  ValueChanged<DetailWideInnerPaintObservation>? observe,
  DetailWideOwnedSurface? material,
  bool allowSyntheticFill,
});

/// 一次内层绘制允许同步借用场景自有帧和当前已落稳的两层暗幕。
typedef DetailWideOwnedSurface = ({
  ui.FragmentProgram program,
  GlobalKey artwork,
  ui.Image? Function() borrowImage,
  bool Function() isCurrentScrim,
  FilterQuality filterQuality,
  LinearGradient corner,
  LinearGradient drawer,
});

/// 真正装饰画笔的决策；只有已消费的合成色才算正见证。
typedef DetailWideInnerPaintObservation = ({
  Object? generation,
  Rect? rect,
  bool opacityBoundary,
  bool viewportBoundary,
  bool usedSyntheticFill,
});

/// 由宽版舞台拥有；仅同步失效订阅它的实际内层画笔。
final class DetailWideSurfaceSignal extends ChangeNotifier {
  /// 标记本按钮内层绘制，不改变布局、偏好或组件状态。
  void invalidate() => notifyListeners();
}

/// 详情页主舞台信息区：承载标题/透明徽标、评分、剧情简介与统一双胶囊主操作行（开始/继续播放 + 系列胶囊）。
class DetailHeroInfo extends StatelessWidget {
  /// 创建详情主舞台信息区。
  const DetailHeroInfo({
    super.key,
    required this.bundle,
    required this.imageLoader,
    required this.rescrapeState,
    required this.displayPreferences,
    required this.onPlayPrimary,
    required this.onSelectSeriesWork,
    required this.onBuiltInAction,
    this.onDismissRescrape,
    this.compact = false,
    this.showOverview = true,
    this.onDarkBackdrop = true,
    this.useSeriesBottomSheet = false,
    this.wideHeroPaintWitness,
    this.wideInnerScene,
  });

  /// 当前作品详情聚合包。
  final WorkDetailBundle bundle;

  /// 受管图片加载器。
  final ManagedImageLoader imageLoader;

  /// 单作重刮进度状态机快照。
  final WorkRescrapeState rescrapeState;

  /// 展示偏好快照。
  final DetailDisplayPreferences displayPreferences;

  /// 点击主播放/继续播放按钮回调。
  final VoidCallback? onPlayPrimary;

  /// 切换同系列成员作品回调。
  final ValueChanged<String> onSelectSeriesWork;

  /// 触发内置编辑动作回调（如点击徽标直达换徽标）。
  final ValueChanged<DetailBuiltInGearAction> onBuiltInAction;

  /// 点击关闭完成/失败重刮胶囊回调。
  final VoidCallback? onDismissRescrape;

  /// 是否处于手机/窄屏紧凑模式。
  final bool compact;

  /// 是否在信息区内部渲染剧情简介（竖屏布局改为置于底部选集轨道下方时传 `false`）。
  final bool showOverview;

  /// 是否处于深色原画护字暗晕之上（影响浅色模式下主标题与元信息胶囊配色）。
  final bool onDarkBackdrop;

  /// 点击系列胶囊时是否优先使用底部全宽毛玻璃抽屉。
  final bool useSeriesBottomSheet;

  /// 仅宽版主播放按钮可显式参与同场绘制见证。
  final DetailWideHeroPaintWitness? wideHeroPaintWitness;

  /// 仅宽版真正的主视频播放按钮可以参与内层合成色见证。
  final DetailWideInnerScene? wideInnerScene;

  Widget _observeWidePrimaryPaint(Widget child) {
    final witness = wideHeroPaintWitness;
    return witness == null
        ? child
        : _WidePrimaryPaintWitness(witness: witness, child: child);
  }

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final work = bundle.work;
    final resumePlan = bundle.resumePlan;
    final metaParts = <String>[
      if (work.year != null && work.year! > 0) '${work.year}',
      if (bundle.mainEpisodes.isNotEmpty) '${bundle.mainEpisodes.length} 话',
      if (work.bangumiScore != null && work.bangumiScore! > 0)
        'Bangumi ${work.bangumiScore!.toStringAsFixed(1)}',
    ];

    final playButtonText = resumePlan?.buttonLabel ?? '开始播放';
    final useLightInk = !onDarkBackdrop && !p.isDark;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (rescrapeState is! WorkRescrapeIdle) ...[
          DetailRescrapeProgressPill(
            state: rescrapeState,
            onDismiss: onDismissRescrape,
          ),
          const SizedBox(height: 10),
        ],
        DetailStylizedTitleBlock(
          work: work,
          imageLoader: imageLoader,
          isCompactViewport: compact,
          showTitleLogo: displayPreferences.showTitleLogo,
          onDarkBackdrop: onDarkBackdrop,
          onTapEditLogo: () =>
              onBuiltInAction(DetailBuiltInGearAction.editLogo),
        ),
        if (metaParts.isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(
            metaParts.join(' · '),
            key: const ValueKey('detail_hero_metadata'),
            style: KonataTheme.detailHeroTitleStyle(
              fontSize: KonataTheme.fontSizeBody,
              weight: KonataTheme.weightH1,
              letterSpacing: 0.4,
              color: useLightInk
                  ? p.textPrimary
                  : KonataTheme.overlayWhiteTextHigh,
              shadows: useLightInk
                  ? KonataTheme.lightDetailTextShadows
                  : KonataTheme.detailTextShadows,
            ),
          ),
        ],
        if (showOverview &&
            displayPreferences.showOverview &&
            work.overview != null &&
            work.overview!.trim().isNotEmpty) ...[
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: compact ? double.infinity : 496,
            ),
            child: InlineExpandableSynopsis(
              text: work.overview!,
              collapsedMaxLines: 3,
              maxExpandedHeight: compact ? 156 : 196,
              style: useLightInk
                  ? null
                  : KonataTheme.detailTextStyle(
                      fontSize: KonataTheme.fontSizeSubtitle,
                      fontWeight: FontWeight.w500,
                      height: 1.65,
                      letterSpacing: 0.35,
                      palette: p,
                      color: KonataTheme.overlayWhiteTextHigh,
                    ),
            ),
          ),
        ],
        const SizedBox(height: 16),
        LayoutBuilder(
          builder: (context, constraints) {
            const actionHeight = 44.0;
            Widget playButton([
              KonataPillSurfaceResolver? resolve,
              Listenable? repaint,
            ]) => KonataPillButton.primary(
              key: const Key('detail_primary_play_button'),
              borderColor: onDarkBackdrop
                  ? KonataTheme.overlayWhiteBorderStrong
                  : null,
              label: playButtonText,
              icon: Icons.play_arrow_rounded,
              compact: compact,
              height: actionHeight,
              onPressed: onPlayPrimary,
              activeSurfaceResolver: resolve,
              activeSurfaceRepaint: repaint,
            );
            final innerScene = wideInnerScene;
            final actions = <Widget>[
              if (bundle.episodes.isNotEmpty)
                _observeWidePrimaryPaint(
                  innerScene == null || onPlayPrimary == null
                      ? playButton()
                      : _WidePrimarySurfaceHost(
                          scene: innerScene,
                          buildButton: playButton,
                        ),
                )
              else if (bundle.cdVariants.isNotEmpty)
                KonataPillButton.primary(
                  key: const Key('detail_primary_audio_button'),
                  borderColor: onDarkBackdrop
                      ? KonataTheme.overlayWhiteBorderStrong
                      : null,
                  label: '播放音乐专辑',
                  icon: Icons.album_rounded,
                  compact: compact,
                  height: actionHeight,
                  onPressed: onPlayPrimary,
                ),
              if (bundle.seriesMembers.length >= 2)
                SeriesSwitcherDropdown(
                  activeWork: work,
                  members: bundle.seriesMembers,
                  seriesGroup: bundle.seriesGroup,
                  imageLoader: imageLoader,
                  onSelectWork: onSelectSeriesWork,
                  onDarkBackdrop: onDarkBackdrop,
                  compact: compact,
                  height: actionHeight,
                  useBottomSheet: useSeriesBottomSheet,
                ),
            ];
            if (actions.length < 2 || constraints.maxWidth < 260) {
              return Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: actions,
              );
            }
            return Row(
              mainAxisSize: compact ? MainAxisSize.max : MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Flexible(child: actions.first),
                const SizedBox(width: 10),
                Flexible(child: actions.last),
              ],
            );
          },
        ),
      ],
    );
  }
}

final class _WidePrimarySurfaceHost extends StatefulWidget {
  const _WidePrimarySurfaceHost({
    required this.scene,
    required this.buildButton,
  });

  final DetailWideInnerScene scene;
  final Widget Function(KonataPillSurfaceResolver, Listenable) buildButton;

  @override
  State<_WidePrimarySurfaceHost> createState() =>
      _WidePrimarySurfaceHostState();
}

final class _WidePrimarySurfaceHostState extends State<_WidePrimarySurfaceHost> {
  VoidCallback? _unbind;

  void _bind() {
    final scene = widget.scene;
    final scroll = scene.scroll;
    if (_unbind != null || scroll is! WideHeroScrollController) return;

    // 普通像素变化和无通知的布局校正共用同一个同步信号。
    // 唯一订阅实际 RenderBox 的是设计系统，不从这里存取其引用。
    final invalidate = scene.signal.invalidate;
    final removeSilent = scroll.bindSilentGeometryPaint(invalidate);
    scroll.addListener(invalidate);
    _unbind = () {
      scroll.removeListener(invalidate);
      removeSilent();
    };
  }

  void _release() {
    _unbind?.call();
    _unbind = null;
  }

  @override
  void initState() {
    super.initState();
    _bind();
  }

  @override
  void didUpdateWidget(covariant _WidePrimarySurfaceHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.scene.scroll, widget.scene.scroll) ||
        !identical(oldWidget.scene.signal, widget.scene.signal)) {
      _release();
      _bind();
    }
  }

  @override
  void activate() {
    super.activate();
    _bind();
  }

  @override
  void deactivate() {
    _release();
    super.deactivate();
  }

  @override
  void dispose() {
    _release();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scene = widget.scene;
    final scrollable = Scrollable.maybeOf(context);
    final sameView = identical(View.of(context), scene.view);
    final direction = Directionality.of(context);
    return widget.buildButton(
      (consumer) {
        final parent = consumer.parent;
        final opacity = parent is RenderAnimatedOpacity &&
            parent.isRepaintBoundary;
        final viewportBoundary = switch (
          RenderAbstractViewport.maybeOf(consumer)
        ) {
          final RenderBox box => box.isRepaintBoundary,
          _ => false,
        };
        final geometry = opacity && viewportBoundary && sameView
            ? _currentGeometry(scene, scrollable, consumer)
            : null;
        final rect = geometry?.button;
        final generation = scene.source?.generation;

        void report(bool usedSyntheticFill) {
          scene.observe?.call((
            generation: generation,
            rect: rect,
            opacityBoundary: opacity,
            viewportBoundary: viewportBoundary,
            usedSyntheticFill: usedSyntheticFill,
          ));
        }

        if (rect == null || generation == null) {
          report(false);
          return null;
        }
        if (!scene.allowSyntheticFill) {
          final material = scene.material;
          if (material == null ||
              !material.isCurrentScrim() ||
              geometry == null ||
              rect.height != 44) {
            report(false);
            return null;
          }
          final image = material.borrowImage();
          if (image == null) {
            report(false);
            return null;
          }
          final fill = DetailOwnedComposedMaterial.record((
            program: material.program,
            artwork: image,
            sourceCropPx: geometry.sourceCropPx,
            destinationInStage: geometry.destination,
            buttonInStage: rect,
            visibleInStage: geometry.visible,
            stageSize: geometry.stage,
            dpr: scene.dpr,
            filterQuality: material.filterQuality,
            corner: material.corner,
            drawer: material.drawer,
            direction: direction,
          ));
          report(false);
          return fill;
        }
        // 只有独立的软件见证使用合成色，与实际材质回退无关。
        return KonataPillSurfaceFill(
          paint: Paint()..color = const Color(0xFFF004A7),
          release: () => report(true),
        );
      },
      scene.signal,
    );
  }
}

typedef _WideInnerGeometry = ({
  Rect button,
  Rect destination,
  Rect visible,
  Rect sourceCropPx,
  Size stage,
});

_WideInnerGeometry? _currentGeometry(
  DetailWideInnerScene scene,
  ScrollableState? scrollable,
  RenderBox consumer,
) {
  final source = scene.source;
  final scroll = scene.scroll;
  if (!KonataAdaptiveTokens.isWindows ||
      source == null ||
      !scene.dpr.isFinite ||
      scene.dpr <= 0 ||
      !source.scale.isFinite ||
      source.scale <= 0 ||
      !source.pixels.isFinite ||
      source.pixels.isEmpty ||
      scroll is! WideHeroScrollController ||
      scroll.positions.length != 1 ||
      scrollable == null ||
      !identical(scroll.position, scrollable.position)) {
    return null;
  }
  final host = scene.scrollHost.currentWidget;
  if (host is! SingleChildScrollView ||
      host.clipBehavior != Clip.hardEdge ||
      !identical(host.controller, scroll)) {
    return null;
  }

  final plane = scene.shell.currentContext?.findRenderObject();
  final viewport = switch (RenderAbstractViewport.maybeOf(consumer)) {
    final RenderBox box => box,
    _ => null,
  };
  if (plane is! RenderStack ||
      viewport == null ||
      !consumer.attached ||
      !viewport.attached ||
      !plane.attached ||
      !consumer.hasSize ||
      !viewport.hasSize ||
      !plane.hasSize) {
    return null;
  }

  // 只校验当前按钮到同一个自有舞台的祖先路径。不查找设计系统子树、
  // 不持有对象，不把未知裁剪的近似矩形当成可采像素。
  final scrollSemantics = _verifiedScrollSemantics(
    scrollable,
    scroll.position,
    consumer,
  );
  if (scrollSemantics == null) return null;
  RenderObject child = consumer;
  var hasViewport = false;
  var hasScrollSemantics = false;
  while (!identical(child, plane)) {
    final parent = child.parent;
    if (parent == null) return null;
    if (identical(parent, viewport)) {
      hasViewport = true;
    } else if (!identical(parent, plane)) {
      if (!_knownStageParent(parent, scrollSemantics) ||
          parent.describeApproximatePaintClip(child) != null) {
        return null;
      }
      if (identical(parent, scrollSemantics)) hasScrollSemantics = true;
    }
    child = parent;
  }
  if (!hasViewport || !hasScrollSemantics) return null;

  final clip = _translatedRect(viewport, plane);
  final pill = _translatedRect(consumer, plane);
  if (clip == null || pill == null) return null;
  final stage = Offset.zero & plane.size;
  final ownedArtwork = scene.material?.artwork.currentContext;
  if (scene.material != null &&
      (ownedArtwork == null ||
          !_occupiesStage(ownedArtwork.findRenderObject(), plane, stage))) {
    return null;
  }

  final natural = source.pixels / source.scale;
  final covered = applyBoxFit(BoxFit.cover, natural, plane.size);
  if (covered.source.isEmpty || covered.destination.isEmpty) return null;
  final artwork = Alignment.center.inscribe(covered.destination, stage);
  if (!_containsRect(clip, pill) || !_containsRect(artwork, pill)) {
    return null;
  }
  final logicalCrop = Alignment.center.inscribe(
    covered.source,
    Offset.zero & natural,
  );
  return (
    button: pill,
    destination: artwork,
    visible: stage.intersect(clip),
    sourceCropPx: Rect.fromLTRB(
      logicalCrop.left * source.scale,
      logicalCrop.top * source.scale,
      logicalCrop.right * source.scale,
      logicalCrop.bottom * source.scale,
    ),
    stage: plane.size,
  );
}

bool _occupiesStage(RenderObject? artwork, RenderBox plane, Rect stage) {
  if (artwork is! RenderBox ||
      !artwork.attached ||
      !artwork.hasSize ||
      !identical(artwork.owner, plane.owner)) {
    return false;
  }
  RenderObject node = artwork;
  while (!identical(node, plane)) {
    final next = node.parent;
    if (next == null || next.describeApproximatePaintClip(node) != null) {
      return false;
    }
    node = next;
  }
  return _translatedRect(artwork, plane) == stage;
}

RenderProxyBox? _verifiedScrollSemantics(
  ScrollableState scrollable,
  ScrollPosition position,
  RenderBox consumer,
) {
  if (!identical(position.context, scrollable) ||
      !identical(position, scrollable.position) ||
      scrollable.widget.excludeFromSemantics) {
    return null;
  }
  final notice = position.context.notificationContext;
  if (notice == null ||
      !notice.mounted ||
      !identical(Scrollable.maybeOf(notice, axis: Axis.vertical), scrollable)) {
    return null;
  }
  final gesture = notice.findRenderObject();
  if (gesture is! RenderSemanticsGestureHandler) return null;
  final pointer = gesture.parent;
  if (pointer is! RenderPointerListener ||
      !identical(pointer.child, gesture)) {
    return null;
  }
  final semantics = pointer.parent;
  if (semantics is! RenderProxyBox ||
      !identical(semantics.child, pointer)) {
    return null;
  }
  final owner = consumer.owner;
  if (!consumer.attached ||
      owner == null ||
      !identical(gesture.owner, owner) ||
      !identical(pointer.owner, owner) ||
      !identical(semantics.owner, owner) ||
      !_identityPaintLink(gesture, pointer) ||
      !_identityPaintLink(pointer, semantics)) {
    return null;
  }

  // 锁版 Scrollable 在添加 overscroll 和 scrollbar 前，只在外层
  // Listener 上方放一个不绘制的滚动语义节点。只允许这一枚实例。
  return semantics;
}

bool _identityPaintLink(RenderBox child, RenderBox parent) {
  if (!identical(child.parent, parent) ||
      !child.attached ||
      !parent.attached ||
      !child.hasSize ||
      !parent.hasSize ||
      child.size != parent.size ||
      parent.describeApproximatePaintClip(child) != null) {
    return false;
  }
  final m = child.getTransformTo(parent).storage;
  for (var i = 0; i < m.length; i++) {
    if (m[i] != (i % 5 == 0 ? 1 : 0)) return false;
  }
  return true;
}

bool _knownStageParent(RenderObject node, RenderProxyBox scrollSemantics) {
  if (identical(node, scrollSemantics)) return true;
  return switch (node) {
    RenderAnimatedOpacity() ||
    RenderConstrainedBox() ||
    RenderIgnorePointer() ||
    RenderMouseRegion() ||
    RenderPadding() ||
    RenderPointerListener() ||
    RenderPositionedBox() ||
    RenderSemanticsAnnotations() ||
    RenderSemanticsGestureHandler() ||
    RenderAbstractLayoutBuilderMixin<BoxConstraints, RenderBox>() => true,
    RenderFlex(:final clipBehavior) || RenderWrap(:final clipBehavior) =>
      clipBehavior == Clip.none,
    _ => false,
  };
}

Rect? _translatedRect(RenderBox child, RenderBox plane) {
  if (!child.size.isFinite || child.size.isEmpty) return null;
  final m = child.getTransformTo(plane).storage;
  if (m.any((v) => !v.isFinite)) return null;
  for (var i = 0; i < m.length; i++) {
    if (i == 12 || i == 13) continue;
    if (m[i] != (i % 5 == 0 ? 1 : 0)) return null;
  }
  return Offset(m[12], m[13]) & child.size;
}

bool _containsRect(Rect outer, Rect inner) =>
    !outer.isEmpty &&
    !inner.isEmpty &&
    inner.left >= outer.left &&
    inner.top >= outer.top &&
    inner.right <= outer.right &&
    inner.bottom <= outer.bottom;

final class _WidePrimaryPaintWitness extends SingleChildRenderObjectWidget {
  const _WidePrimaryPaintWitness({required this.witness, required super.child});

  final DetailWideHeroPaintWitness witness;

  @override
  RenderProxyBox createRenderObject(BuildContext context) =>
      _WidePrimaryPaintWitnessBox(witness);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderProxyBox renderObject,
  ) {
    if (renderObject is _WidePrimaryPaintWitnessBox) {
      renderObject.updateWitness(witness);
    }
  }
}

final class _WidePrimaryPaintWitnessBox extends RenderProxyBox {
  _WidePrimaryPaintWitnessBox(this._witness);

  DetailWideHeroPaintWitness _witness;

  void updateWitness(DetailWideHeroPaintWitness witness) {
    if (_witness == witness) return;
    _witness = witness;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    final frame = _witness.feed.frameForActivePaint(this);
    _witness.observe(
      frame == null
          ? null
          : (
              frameIndex: frame.frameIndex,
              sourcePixels: Size(
                frame.image.width.toDouble(),
                frame.image.height.toDouble(),
              ),
            ),
    );
  }
}
