import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../state/work_rescrape_state.dart';
import 'detail_bottom_drawer.dart';
import 'detail_gear_menu.dart';
import 'detail_hero_info.dart';
import 'detail_media_list_content.dart';
import 'inline_expandable_synopsis.dart';
import 'work_detail_sub_views.dart';

part 'work_detail_stage_layouts_portrait.dart';

/// 同一构建交给宽版前景的原画代次，不持有或借出像素资源。
typedef DetailWideArtworkSceneEpoch = ({Object generation, int frameIndex, double scale});

/// 横竖屏共用同一份作品数据和交互入口，布局只负责决定各区块的位置与外观。
@immutable
final class DetailStageContent extends DetailMediaListContent {
  const DetailStageContent({
    required super.bundle,
    required super.displayPreferences,
    required this.rescrapeState,
    required super.imageLoader,
    super.cdCoverLoader,
    required this.drawerExpanded,
    required this.mergedExternalActions,
    required this.onBack,
    required this.onDrawerExpandedChanged,
    required this.onPlayPrimary,
    required this.onSelectSeriesWork,
    required this.onDismissRescrape,
    required this.onBuiltInAction,
    required this.onInvokeExternalAction,
    required super.onTapEpisode,
    required super.onTapCdVariant,
    required super.onInspectEpisodeInfo,
    super.onMarkEpisodeWatched,
    super.onAdjustEpisodeMapping,
    super.onPickStill,
    super.onPlayExternalEpisode,
    required this.onOpenFullList,
    required this.reviewBanner,
    this.initialTabId,
    this.drawerKey,
  });

  /// 重刮状态机快照。
  final WorkRescrapeState rescrapeState;

  /// 底部抽屉当前是否展开。
  final bool drawerExpanded;

  /// 统一收口后的全部外部扩展动作列表。
  final List<DetailActionContribution> mergedExternalActions;

  /// 可选初始激活抽屉分类标识。
  final String? initialTabId;

  /// 跨舞台迁移时保留抽屉内的分类、筛选与滚动状态。
  final Key? drawerKey;

  /// 待复核横幅组件（无须显示时传 `null`）。
  final Widget? reviewBanner;

  /// 返回上一页回调。
  final VoidCallback onBack;

  /// 抽屉展开状态变化回调。
  final ValueChanged<bool> onDrawerExpandedChanged;

  /// 主播放按钮点击回调。
  final VoidCallback onPlayPrimary;

  /// 切换同系列成员回调。
  final ValueChanged<String> onSelectSeriesWork;

  /// 关闭重刮状态胶囊回调。
  final VoidCallback onDismissRescrape;

  /// 内置齿轮动作回调。
  final ValueChanged<DetailBuiltInGearAction> onBuiltInAction;

  /// 外部齿轮动作回调。
  final ValueChanged<DetailActionContribution> onInvokeExternalAction;

  /// 打开完整列表弹窗回调。
  final ValueChanged<String> onOpenFullList;

  DetailGearMenu _gear({required bool compact}) => DetailGearMenu(
    externalActions: mergedExternalActions,
    onBuiltInAction: onBuiltInAction,
    onInvokeExternalAction: onInvokeExternalAction,
    compact: compact,
  );

  DetailBottomDrawer _drawer({required bool inline, required bool compact, required bool onDarkBackdrop}) =>
      DetailBottomDrawer(
        key: drawerKey,
        content: this,
        initialTabId: initialTabId,
        expanded: drawerExpanded,
        onExpandedChanged: onDrawerExpandedChanged,
        showGearButton: !inline,
        gearButton: inline ? null : _gear(compact: compact),
        onDarkBackdrop: onDarkBackdrop,
        compact: compact,
        inlineMode: inline,
        onOpenFullList: onOpenFullList,
      );
}

/// 桌面与平板横屏全幅 16:9 原画沉浸舞台布局。
class DetailWideOverlayStageLayout extends StatelessWidget {
  /// 创建宽屏沉浸详情舞台。
  const DetailWideOverlayStageLayout({
    super.key,
    required this.content,
    required this.heroScrollController,
    required this.safePad,
    required this.bottomClearance,
    this.wideHeroPaintWitness,
    this.wideSceneWitness,
    this.wideInnerSurfaceWitness,
    this.wideOwnedMaterialEnabled = false,
    this.wideOwnedMaterialProgram,
  });

  /// 当前作品与各交互入口。
  final DetailStageContent content;

  /// 主舞台信息区滚动控制器。
  final ScrollController heroScrollController;

  /// 系统安全区边距。
  final EdgeInsets safePad;

  /// 底部避让高度。
  final double bottomClearance;

  /// 仅显式注入的主按钮同场绘制见证，不改变按钮外观。
  final DetailWideHeroPaintWitness? wideHeroPaintWitness;

  /// 显式启用原画与前景同构建的试验；只观察代次，不在构建中修改状态。
  final ValueChanged<DetailWideArtworkSceneEpoch?>? wideSceneWitness;

  /// 默认关闭；仅见证主播放按钮的真实内层合成色和失败回退。
  final ValueChanged<DetailWideInnerPaintObservation>? wideInnerSurfaceWitness;

  /// 仅请求 Windows 宽舞台的一枚主视频按钮使用自有局部材质，默认关闭。
  final bool wideOwnedMaterialEnabled;

  /// 由宿主预载；未就绪时以原按钮材料绘制，不在绘制中触发加载。
  final ui.FragmentProgram? wideOwnedMaterialProgram;

  @override
  Widget build(BuildContext context) {
    final work = content.bundle.work;
    final witness = wideHeroPaintWitness;
    final sceneWitness = witness == null ? wideSceneWitness : null;
    final innerWitness = witness == null ? wideInnerSurfaceWitness : null;
    final materialEnabled = witness == null && wideOwnedMaterialEnabled && KonataAdaptiveTokens.isWindows;
    final effectiveBackdrop = content.bundle.effectiveHeroBackdrop;
    final hasBackdrop = effectiveBackdrop != null;
    final fallbackPoster = content.bundle.portraitArtwork.$2;
    final fallbackBackdrop = SeriesSeasonFormatter.savedSpecialBackdrop(work) ?? '';
    final bgPath = hasBackdrop ? effectiveBackdrop.path : fallbackPoster;
    final padLeft = math.max(36.0, safePad.left + 12);
    final padRight = math.max(36.0, safePad.right + 12);
    final padBottom = math.max(12.0, math.max(bottomClearance, safePad.bottom));

    Widget observeHero(Widget hero, DetailWideArtworkSceneEpoch? epoch) => sceneWitness == null
        ? hero
        : Builder(
            builder: (_) {
              sceneWitness(epoch);
              return hero;
            },
          );

    Widget buildStage(
      Key? shellKey,
      Widget? sceneArtwork,
      DetailWideArtworkSceneEpoch? epoch,
      DetailWideInnerScene? innerScene,
      DetailWideScrimPlan? scrimPlan,
    ) => KonataTheme.artworkOverlayScope(
      child: Stack(
        key: shellKey,
        fit: StackFit.expand,
        children: [
          Positioned.fill(
            key: const ValueKey<String>('detail_wide_backdrop_stage'),
            child: GestureDetector(
              key: const Key('detail_wide_backdrop_dismiss_area'),
              behavior: HitTestBehavior.translucent,
              onTap: content.drawerExpanded ? () => content.onDrawerExpandedChanged(false) : null,
              child: DetailWideBackdropStage(
                workId: work.id,
                backdropOwnerWorkId: hasBackdrop ? effectiveBackdrop.ownerWorkId : work.id,
                bgPath: bgPath,
                hasBackdrop: hasBackdrop,
                fallbackBackdropPath: fallbackBackdrop,
                fallbackPosterPath: fallbackPoster,
                showHeroBackdrop: content.displayPreferences.showMainHeroBackdrop,
                isDrawerExpanded: content.drawerExpanded,
                imageLoader: content.imageLoader,
                paintedFrameFeed: witness?.feed,
                sceneArtwork: sceneArtwork,
                scrimPlan: scrimPlan,
              ),
            ),
          ),
          Positioned.fill(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(height: safePad.top + 58),
                Expanded(
                  child: Align(
                    alignment: Alignment.bottomLeft,
                    child: SingleChildScrollView(
                      key: innerScene?.scrollHost,
                      controller: heroScrollController,
                      hitTestBehavior: HitTestBehavior.deferToChild,
                      padding: EdgeInsets.fromLTRB(padLeft, 8, padRight, 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          observeHero(
                            DetailHeroInfo(
                              bundle: content.bundle,
                              imageLoader: content.imageLoader,
                              rescrapeState: content.rescrapeState,
                              displayPreferences: content.displayPreferences,
                              compact: false,
                              showOverview: true,
                              onDarkBackdrop: true,
                              useSeriesBottomSheet: false,
                              wideHeroPaintWitness: witness,
                              wideInnerScene: innerScene,
                              onPlayPrimary: content.onPlayPrimary,
                              onSelectSeriesWork: content.onSelectSeriesWork,
                              onDismissRescrape: content.onDismissRescrape,
                              onBuiltInAction: content.onBuiltInAction,
                            ),
                            epoch,
                          ),
                          if (content.reviewBanner != null) ...[const SizedBox(height: 12), content.reviewBanner!],
                        ],
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(padLeft, 0, padRight, padBottom),
                  child: content._drawer(inline: false, compact: false, onDarkBackdrop: true),
                ),
              ],
            ),
          ),
          Positioned(
            top: safePad.top + 12,
            left: math.max(16.0, safePad.left + 12),
            right: math.max(16.0, safePad.right + 12),
            child: WorkDetailTopBar(onBack: content.onBack),
          ),
        ],
      ),
    );
    Widget buildScene(DetailWideScrimPlan? scrimPlan) =>
        sceneWitness == null && innerWitness == null && !materialEnabled
        ? buildStage(null, null, null, null, null)
        : _WideBuiltScene(
            buildStage: (key, artwork, epoch, inner) => buildStage(key, artwork, epoch, inner, scrimPlan),
            scroll: heroScrollController,
            observeInner: innerWitness,
            materialEnabled: materialEnabled,
            program: materialEnabled ? wideOwnedMaterialProgram : null,
            scrimPlan: scrimPlan,
            buildArtwork:
                effectiveBackdrop != null && content.displayPreferences.showMainHeroBackdrop && bgPath.trim().isNotEmpty
                ? (sceneFrameBuilder) => DetailWideBackdropStage.originalArtwork(
                    workId: work.id,
                    backdropOwnerWorkId: effectiveBackdrop.ownerWorkId,
                    bgPath: bgPath,
                    fallbackBackdropPath: fallbackBackdrop,
                    fallbackPosterPath: fallbackPoster,
                    imageLoader: content.imageLoader,
                    sceneFrameBuilder: sceneFrameBuilder,
                  )
                : null,
          );
    final stage = materialEnabled
        ? _WideOwnedDrawerPlan(
            target: detailWideDrawerScrim(content.drawerExpanded),
            duration: KonataTheme.motionDuration(context, KonataTheme.motionNormal),
            builder: buildScene,
          )
        : buildScene(null);
    return KonataSystemBars(
      statusSurface: KonataTheme.cinemaObsidian,
      statusTreatment: KonataStatusBarTreatment.artworkScrim,
      navigationSurface: KonataTheme.cinemaObsidian,
      child: witness == null ? stage : KonataManagedImagePaintPass(feed: witness.feed, child: stage),
    );
  }
}

final class _WideOwnedDrawerPlan extends ImplicitlyAnimatedWidget {
  const _WideOwnedDrawerPlan({required this.target, required this.builder, required super.duration})
    : super(curve: KonataTheme.interactionCurve);

  final BoxDecoration target;
  final Widget Function(DetailWideScrimPlan) builder;

  @override
  _WideOwnedDrawerPlanState createState() => _WideOwnedDrawerPlanState();
}

final class _WideOwnedDrawerPlanState extends AnimatedWidgetBaseState<_WideOwnedDrawerPlan> {
  DecorationTween? _drawer;
  Object _targetEpoch = Object();

  @override
  void didUpdateWidget(covariant _WideOwnedDrawerPlan oldWidget) {
    if (oldWidget.target != widget.target) _targetEpoch = Object();
    super.didUpdateWidget(oldWidget);
  }

  @override
  void forEachTween(TweenVisitor<dynamic> visitor) {
    _drawer =
        visitor(_drawer, widget.target, (value) => DecorationTween(begin: value as Decoration)) as DecorationTween?;
  }

  @override
  Widget build(BuildContext context) {
    final value = _drawer?.evaluate(animation);
    final drawer = value is BoxDecoration ? value : widget.target;
    final epoch = _targetEpoch;
    bool isCurrent() =>
        mounted &&
        identical(epoch, _targetEpoch) &&
        value is BoxDecoration &&
        !controller.isAnimating &&
        drawer == widget.target;
    return widget.builder((
      corner: detailWideCornerScrim(),
      drawer: drawer,
      settled: isCurrent(),
      isCurrent: isCurrent,
    ));
  }
}

final class _WideBuiltScene extends StatefulWidget {
  const _WideBuiltScene({
    required this.buildStage,
    required this.buildArtwork,
    required this.scroll,
    required this.observeInner,
    required this.materialEnabled,
    required this.program,
    required this.scrimPlan,
  });

  final Widget Function(Key?, Widget?, DetailWideArtworkSceneEpoch?, DetailWideInnerScene?) buildStage;
  final Widget Function(KonataManagedImageSceneFrameBuilder)? buildArtwork;
  final ScrollController scroll;
  final ValueChanged<DetailWideInnerPaintObservation>? observeInner;
  final bool materialEnabled;
  final ui.FragmentProgram? program;
  final DetailWideScrimPlan? scrimPlan;

  @override
  State<_WideBuiltScene> createState() => _WideBuiltSceneState();
}

final class _WideBuiltSceneState extends State<_WideBuiltScene> {
  // 保留真实 Stack 下的视口、抽屉和主按钮；没有原画时不挂载 Image。
  final GlobalKey _shell = GlobalKey();
  final GlobalKey _scrollHost = GlobalKey();
  final DetailWideSurfaceSignal _signal = DetailWideSurfaceSignal();
  final GlobalKey _artworkSlot = GlobalKey();
  ({Object ticket, Object generation, int frameIndex, ui.Image image})? _owned;

  void _revokeArtwork() {
    final outgoing = _owned;
    _owned = null;
    outgoing?.image.dispose();
  }

  void _keepArtwork(RawImage? raw, KonataManagedImageSceneFrame? frame) {
    if (widget.program == null ||
        frame == null ||
        raw == null ||
        raw.image == null ||
        raw.fit != BoxFit.cover ||
        raw.alignment != Alignment.center ||
        raw.repeat != ImageRepeat.noRepeat ||
        raw.centerSlice != null ||
        raw.color != null ||
        raw.opacity != null ||
        raw.matchTextDirection ||
        raw.invertColors ||
        raw.blendMode != ui.BlendMode.srcOver ||
        raw.scale != frame.scale) {
      _revokeArtwork();
      return;
    }
    final held = _owned;
    if (held != null && identical(held.generation, frame.sourceGeneration) && held.frameIndex == frame.frameIndex) {
      return;
    }
    _revokeArtwork();
    try {
      final clone = frame.cloneImage();
      if (clone != null) {
        _owned = (ticket: Object(), generation: frame.sourceGeneration, frameIndex: frame.frameIndex, image: clone);
      }
    } on StateError {
      // 不能在当前构建借到已验证帧时，不复用前一个句柄。
    }
  }

  @override
  void deactivate() {
    _revokeArtwork();
    super.deactivate();
  }

  @override
  void dispose() {
    _revokeArtwork();
    _signal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final buildArtwork = widget.buildArtwork;
    final observe = widget.observeInner;
    final view = View.of(context);

    DetailWideInnerScene? inner(RawImage? raw, DetailWideArtworkSceneEpoch? epoch) {
      if (observe == null && !widget.materialEnabled) return null;
      final image = raw?.image;
      final held = _owned;
      final program = widget.program;
      final scrim = widget.scrimPlan;
      final corner = scrim?.corner.gradient;
      final drawer = scrim?.drawer.gradient;
      DetailWideOwnedSurface? material;
      if (program != null &&
          raw != null &&
          held != null &&
          epoch != null &&
          identical(held.generation, epoch.generation) &&
          held.frameIndex == epoch.frameIndex &&
          scrim != null &&
          scrim.settled &&
          corner is LinearGradient &&
          drawer is LinearGradient) {
        final ticket = held.ticket;
        material = (
          program: program,
          artwork: _artworkSlot,
          borrowImage: () {
            final current = _owned;
            return current != null && identical(current.ticket, ticket) ? current.image : null;
          },
          isCurrentScrim: scrim.isCurrent,
          filterQuality: raw.filterQuality,
          corner: corner,
          drawer: drawer,
        );
      }
      return (
        shell: _shell,
        scrollHost: _scrollHost,
        view: view,
        dpr: view.devicePixelRatio,
        scroll: widget.scroll,
        signal: _signal,
        source: epoch != null && image != null
            ? (
                generation: epoch.generation,
                scale: epoch.scale,
                pixels: Size(image.width.toDouble(), image.height.toDouble()),
              )
            : null,
        observe: observe,
        material: material,
        allowSyntheticFill: !widget.materialEnabled,
      );
    }

    if (buildArtwork == null) {
      _revokeArtwork();
      return widget.buildStage(_shell, null, null, inner(null, null));
    }
    return buildArtwork((_, artwork, frame) {
      final child = artwork is Semantics ? artwork.child : artwork;
      final raw = child is RawImage ? child : null;
      _keepArtwork(raw, frame);
      final epoch = frame == null
          ? null
          : (generation: frame.sourceGeneration, frameIndex: frame.frameIndex, scale: frame.scale);
      final visibleArtwork = raw != null && widget.materialEnabled
          ? KeyedSubtree(key: _artworkSlot, child: artwork)
          : artwork;
      return widget.buildStage(_shell, visibleArtwork, epoch, inner(raw, epoch));
    });
  }
}
