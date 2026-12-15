import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/detail_cd_artwork.dart';
import '../data/detail_display_preferences.dart';
import '../state/detail_supplementary_view_data.dart';
import '../state/work_rescrape_state.dart';
import 'detail_bottom_drawer.dart';
import 'detail_gear_menu.dart';
import 'detail_hero_info.dart';
import 'inline_expandable_synopsis.dart';
import 'work_detail_sub_views.dart';

/// 同一构建交给宽版前景的原画代次，不持有或借出像素资源。
typedef DetailWideArtworkSceneEpoch = ({
  Object generation,
  int frameIndex,
  double scale,
});

/// 桌面与平板横屏全幅 16:9 原画沉浸舞台布局。
class DetailWideOverlayStageLayout extends StatelessWidget {
  /// 创建宽屏沉浸详情舞台。
  const DetailWideOverlayStageLayout({
    super.key,
    required this.bundle,
    required this.displayPreferences,
    required this.rescrapeState,
    required this.imageLoader,
    this.cdCoverLoader,
    required this.heroScrollController,
    required this.safePad,
    required this.bottomClearance,
    required this.drawerExpanded,
    required this.mergedExternalActions,
    required this.onBack,
    required this.onCollapseDrawer,
    required this.onDrawerExpandedChanged,
    required this.onPlayPrimary,
    required this.onSelectSeriesWork,
    required this.onDismissRescrape,
    required this.onBuiltInAction,
    required this.onInvokeExternalAction,
    required this.onTapEpisode,
    required this.onTapCdVariant,
    required this.onInspectEpisodeInfo,
    this.onMarkEpisodeWatched,
    this.onAdjustEpisodeMapping,
    this.onPlayExternalEpisode,
    required this.onOpenFullList,
    required this.reviewBanner,
    this.initialTabId,
    this.drawerKey,
    this.wideHeroPaintWitness,
    this.wideSceneWitness,
    this.wideInnerSurfaceWitness,
    this.wideOwnedMaterialEnabled = false,
    this.wideOwnedMaterialProgram,
  });

  /// 作品详情聚合包。
  final WorkDetailBundle bundle;

  /// 展示偏好快照。
  final DetailDisplayPreferences displayPreferences;

  /// 重刮状态机快照。
  final WorkRescrapeState rescrapeState;

  /// 受管图片加载器。
  final ManagedImageLoader imageLoader;
  final DetailCdCoverLoader? cdCoverLoader;

  /// 主舞台信息区滚动控制器。
  final ScrollController heroScrollController;

  /// 系统安全区边距。
  final EdgeInsets safePad;

  /// 底部避让高度。
  final double bottomClearance;

  /// 底部抽屉当前是否展开。
  final bool drawerExpanded;

  /// 统一收口后的全部外部扩展动作列表。
  final List<DetailActionContribution> mergedExternalActions;

  /// 可选初始激活抽屉分类标识。
  final String? initialTabId;

  /// 跨舞台迁移时保留抽屉内的分类、筛选与滚动状态。
  final Key? drawerKey;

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

  /// 待复核横幅组件（无须显示时传 `null`）。
  final Widget? reviewBanner;

  /// 返回上一页回调。
  final VoidCallback onBack;

  /// 点击背景原画收起选集抽屉回调。
  final VoidCallback onCollapseDrawer;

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

  /// 点击单集卡片回调。
  final ValueChanged<Episode> onTapEpisode;

  /// 点击 CD 专辑卡片回调。
  final ValueChanged<MediaVariant> onTapCdVariant;

  /// 查看单集媒体详情回调。
  final ValueChanged<Episode> onInspectEpisodeInfo;

  /// 单集观看状态写入回调。
  final Future<PlaybackRecord?> Function(Episode)? onMarkEpisodeWatched;

  /// 编辑当前分集的文件映射。
  final ValueChanged<Episode>? onAdjustEpisodeMapping;

  /// 桌面外部视频播放入口。
  final ValueChanged<Episode>? onPlayExternalEpisode;

  /// 打开完整列表弹窗回调。
  final ValueChanged<String> onOpenFullList;

  @override
  Widget build(BuildContext context) {
    final work = bundle.work;
    final witness = wideHeroPaintWitness;
    final sceneWitness = witness == null ? wideSceneWitness : null;
    final innerWitness = witness == null ? wideInnerSurfaceWitness : null;
    final materialEnabled =
        witness == null &&
        wideOwnedMaterialEnabled &&
        KonataAdaptiveTokens.isWindows;
    final effectiveBackdrop = bundle.effectiveHeroBackdrop;
    final hasBackdrop = effectiveBackdrop != null;
    final fallbackPoster = (work.posterPath?.trim().isNotEmpty ?? false)
        ? work.posterPath!.trim()
        : (work.bangumiPosterPath?.trim() ?? '');
    final bgPath = hasBackdrop ? effectiveBackdrop.path : fallbackPoster;
    final padLeft = math.max(36.0, safePad.left + 12);
    final padRight = math.max(36.0, safePad.right + 12);
    final padBottom = math.max(12.0, math.max(bottomClearance, safePad.bottom));

    Widget observeHero(Widget hero, DetailWideArtworkSceneEpoch? epoch) =>
        sceneWitness == null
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
              onTap: drawerExpanded ? onCollapseDrawer : null,
              child: DetailWideBackdropStage(
                workId: work.id,
                backdropOwnerWorkId: hasBackdrop
                    ? effectiveBackdrop.ownerWorkId
                    : work.id,
                bgPath: bgPath,
                hasBackdrop: hasBackdrop,
                fallbackPosterPath: fallbackPoster,
                showHeroBackdrop: displayPreferences.showMainHeroBackdrop,
                isDrawerExpanded: drawerExpanded,
                imageLoader: imageLoader,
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
                              bundle: bundle,
                              imageLoader: imageLoader,
                              rescrapeState: rescrapeState,
                              displayPreferences: displayPreferences,
                              compact: false,
                              showOverview: true,
                              onDarkBackdrop: true,
                              useSeriesBottomSheet: false,
                              wideHeroPaintWitness: witness,
                              wideInnerScene: innerScene,
                              onPlayPrimary: onPlayPrimary,
                              onSelectSeriesWork: onSelectSeriesWork,
                              onDismissRescrape: onDismissRescrape,
                              onBuiltInAction: onBuiltInAction,
                            ),
                            epoch,
                          ),
                          if (reviewBanner != null) ...[
                            const SizedBox(height: 12),
                            reviewBanner!,
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(padLeft, 0, padRight, padBottom),
                  child: DetailBottomDrawer(
                    key: drawerKey,
                    bundle: bundle,
                    imageLoader: imageLoader,
                    cdCoverLoader: cdCoverLoader,
                    displayPreferences: displayPreferences,
                    initialTabId: initialTabId,
                    expanded: drawerExpanded,
                    onExpandedChanged: onDrawerExpandedChanged,
                    showGearButton: true,
                    gearButton: DetailGearMenu(
                      externalActions: mergedExternalActions,
                      onBuiltInAction: onBuiltInAction,
                      onInvokeExternalAction: onInvokeExternalAction,
                      compact: false,
                    ),
                    onDarkBackdrop: true,
                    compact: false,
                    inlineMode: false,
                    onTapEpisode: onTapEpisode,
                    onTapCdVariant: onTapCdVariant,
                    onInspectEpisodeInfo: onInspectEpisodeInfo,
                    onMarkEpisodeWatched: onMarkEpisodeWatched,
                    onAdjustEpisodeMapping: onAdjustEpisodeMapping,
                    onPlayExternalEpisode: onPlayExternalEpisode,
                    onOpenFullList: onOpenFullList,
                  ),
                ),
              ],
            ),
          ),
          Positioned(
            top: safePad.top + 12,
            left: math.max(16.0, safePad.left + 12),
            right: math.max(16.0, safePad.right + 12),
            child: WorkDetailTopBar(onBack: onBack),
          ),
        ],
      ),
    );
    Widget buildScene(DetailWideScrimPlan? scrimPlan) =>
        sceneWitness == null && innerWitness == null && !materialEnabled
        ? buildStage(null, null, null, null, null)
        : _WideBuiltScene(
            buildStage: (key, artwork, epoch, inner) =>
                buildStage(key, artwork, epoch, inner, scrimPlan),
            scroll: heroScrollController,
            observeInner: innerWitness,
            materialEnabled: materialEnabled,
            program: materialEnabled ? wideOwnedMaterialProgram : null,
            scrimPlan: scrimPlan,
            buildArtwork:
                effectiveBackdrop != null &&
                    displayPreferences.showMainHeroBackdrop &&
                    bgPath.trim().isNotEmpty
                ? (sceneFrameBuilder) =>
                      DetailWideBackdropStage.originalArtwork(
                        workId: work.id,
                        backdropOwnerWorkId: effectiveBackdrop.ownerWorkId,
                        bgPath: bgPath,
                        fallbackPosterPath: fallbackPoster,
                        imageLoader: imageLoader,
                        sceneFrameBuilder: sceneFrameBuilder,
                      )
                : null,
          );
    final stage = materialEnabled
        ? _WideOwnedDrawerPlan(
            target: detailWideDrawerScrim(drawerExpanded),
            duration: KonataTheme.motionDuration(
              context,
              KonataTheme.motionNormal,
            ),
            builder: buildScene,
          )
        : buildScene(null);
    return KonataSystemBars(
      statusSurface: KonataTheme.cinemaObsidian,
      statusTreatment: KonataStatusBarTreatment.artworkScrim,
      navigationSurface: KonataTheme.cinemaObsidian,
      child: witness == null
          ? stage
          : KonataManagedImagePaintPass(feed: witness.feed, child: stage),
    );
  }
}

final class _WideOwnedDrawerPlan extends ImplicitlyAnimatedWidget {
  const _WideOwnedDrawerPlan({
    required this.target,
    required this.builder,
    required super.duration,
  }) : super(curve: KonataTheme.interactionCurve);

  final BoxDecoration target;
  final Widget Function(DetailWideScrimPlan) builder;

  @override
  _WideOwnedDrawerPlanState createState() => _WideOwnedDrawerPlanState();
}

final class _WideOwnedDrawerPlanState
    extends AnimatedWidgetBaseState<_WideOwnedDrawerPlan> {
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
        visitor(
              _drawer,
              widget.target,
              (value) => DecorationTween(begin: value as Decoration),
            )
            as DecorationTween?;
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

  final Widget Function(
    Key?,
    Widget?,
    DetailWideArtworkSceneEpoch?,
    DetailWideInnerScene?,
  )
  buildStage;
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
    if (held != null &&
        identical(held.generation, frame.sourceGeneration) &&
        held.frameIndex == frame.frameIndex) {
      return;
    }
    _revokeArtwork();
    try {
      final clone = frame.cloneImage();
      if (clone != null) {
        _owned = (
          ticket: Object(),
          generation: frame.sourceGeneration,
          frameIndex: frame.frameIndex,
          image: clone,
        );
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

    DetailWideInnerScene? inner(
      RawImage? raw,
      DetailWideArtworkSceneEpoch? epoch,
    ) {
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
            return current != null && identical(current.ticket, ticket)
                ? current.image
                : null;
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
          : (
              generation: frame.sourceGeneration,
              frameIndex: frame.frameIndex,
              scale: frame.scale,
            );
      final visibleArtwork = raw != null && widget.materialEnabled
          ? KeyedSubtree(key: _artworkSlot, child: artwork)
          : artwork;
      return widget.buildStage(
        _shell,
        visibleArtwork,
        epoch,
        inner(raw, epoch),
      );
    });
  }
}

/// 手机纯竖屏与平板竖屏沉浸流式舞台布局（竖版无字原画吸色溶底 + 横向选集卡轨道 + 下置作品简介）。
class DetailPortraitStageLayout extends StatelessWidget {
  /// 创建竖屏流式详情舞台。
  const DetailPortraitStageLayout({
    super.key,
    required this.bundle,
    required this.displayPreferences,
    required this.rescrapeState,
    required this.imageLoader,
    this.cdCoverLoader,
    required this.scrollController,
    required this.viewport,
    required this.safePad,
    required this.horizontalPadding,
    required this.bottomClearance,
    required this.dissolveColor,
    required this.landscapeBackdrop,
    required this.isPhone,
    required this.showDesktopChrome,
    required this.drawerExpanded,
    required this.mergedExternalActions,
    required this.onBack,
    required this.onDrawerExpandedChanged,
    required this.onPlayPrimary,
    required this.onSelectSeriesWork,
    required this.onDismissRescrape,
    required this.onBuiltInAction,
    required this.onInvokeExternalAction,
    required this.onTapEpisode,
    required this.onTapCdVariant,
    required this.onInspectEpisodeInfo,
    this.onMarkEpisodeWatched,
    this.onAdjustEpisodeMapping,
    this.onPlayExternalEpisode,
    required this.onOpenFullList,
    required this.reviewBanner,
    this.initialTabId,
    this.drawerKey,
  });

  /// 作品详情聚合包。
  final WorkDetailBundle bundle;

  /// 展示偏好快照。
  final DetailDisplayPreferences displayPreferences;

  /// 重刮状态机快照。
  final WorkRescrapeState rescrapeState;

  /// 受管图片加载器。
  final ManagedImageLoader imageLoader;
  final DetailCdCoverLoader? cdCoverLoader;

  /// 竖屏主滚动控制器。
  final ScrollController scrollController;

  /// 当前视口尺寸。
  final Size viewport;

  /// 系统安全区边距。
  final EdgeInsets safePad;

  /// 与横图门槛共用的流式页面左右内容留白。
  final EdgeInsets horizontalPadding;

  /// 底部避让高度。
  final double bottomClearance;

  /// 竖版原画底部吸色合成的主题溶底背景色。
  final Color dissolveColor;

  /// 实际净空间足够时可使用的横版头图。
  final ({String path, String ownerWorkId, bool isShared})? landscapeBackdrop;

  /// 紧凑手机仅有海报时保留完整幅面。

  /// 是否处于手机形态（开启紧凑胶囊与底部系列抽屉）。
  final bool isPhone;

  /// 是否挂载桌面端窗口控制组件。
  final bool showDesktopChrome;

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

  /// 点击单集卡片回调。
  final ValueChanged<Episode> onTapEpisode;

  /// 点击 CD 专辑卡片回调。
  final ValueChanged<MediaVariant> onTapCdVariant;

  /// 查看单集媒体详情回调。
  final ValueChanged<Episode> onInspectEpisodeInfo;

  /// 单集观看状态写入回调。
  final Future<PlaybackRecord?> Function(Episode)? onMarkEpisodeWatched;

  /// 编辑当前分集的文件映射。
  final ValueChanged<Episode>? onAdjustEpisodeMapping;

  /// 桌面外部视频播放入口。
  final ValueChanged<Episode>? onPlayExternalEpisode;

  /// 打开完整列表弹窗回调。
  final ValueChanged<String> onOpenFullList;

  @override
  Widget build(BuildContext context) {
    final p = context.palette;
    final work = bundle.work;
    final isCompactLayout =
        isPhone ||
        viewport.width < DetailPortraitHeroGeometry.widePortraitWidth;
    final useBottomSheetSeries =
        isPhone || viewport.width < KonataAdaptiveTokens.compactContentWidth;
    final hasOverview =
        displayPreferences.showOverview &&
        work.overview != null &&
        work.overview!.trim().isNotEmpty;

    final stage = Stack(
      fit: StackFit.expand,
      children: [
        SingleChildScrollView(
          key: const ValueKey<String>('detail_scrollable_stage'),
          controller: scrollController,
          padding: EdgeInsets.only(
            bottom: 24 + math.max(bottomClearance, safePad.bottom),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _PortraitHeroSection(
                work: work,
                imageLoader: imageLoader,
                viewport: viewport,
                safeTop: safePad.top,
                dissolveColor: dissolveColor,
                showArtwork: displayPreferences.showMainHeroBackdrop,
                edgeToEdgePortrait: isPhone && viewport.height > viewport.width,
                landscapeBackdrop: landscapeBackdrop,
                info: Padding(
                  padding: horizontalPadding,
                  child: DetailHeroInfo(
                    bundle: bundle,
                    imageLoader: imageLoader,
                    rescrapeState: rescrapeState,
                    displayPreferences: displayPreferences,
                    compact: isCompactLayout,
                    showOverview: false,
                    onDarkBackdrop: p.isDark,
                    useSeriesBottomSheet: useBottomSheetSeries,
                    onPlayPrimary: onPlayPrimary,
                    onSelectSeriesWork: onSelectSeriesWork,
                    onDismissRescrape: onDismissRescrape,
                    onBuiltInAction: onBuiltInAction,
                  ),
                ),
              ),
              if (reviewBanner != null) ...[
                const SizedBox(height: 12),
                Padding(padding: horizontalPadding, child: reviewBanner!),
              ],
              const SizedBox(height: 14),
              Padding(
                padding: horizontalPadding,
                child: DetailBottomDrawer(
                  key: drawerKey,
                  bundle: bundle,
                  imageLoader: imageLoader,
                  cdCoverLoader: cdCoverLoader,
                  displayPreferences: displayPreferences,
                  initialTabId: initialTabId,
                  expanded: drawerExpanded,
                  onExpandedChanged: onDrawerExpandedChanged,
                  showGearButton: false,
                  onDarkBackdrop: p.isDark,
                  compact: isCompactLayout,
                  inlineMode: true,
                  onTapEpisode: onTapEpisode,
                  onTapCdVariant: onTapCdVariant,
                  onInspectEpisodeInfo: onInspectEpisodeInfo,
                  onMarkEpisodeWatched: onMarkEpisodeWatched,
                  onAdjustEpisodeMapping: onAdjustEpisodeMapping,
                  onPlayExternalEpisode: onPlayExternalEpisode,
                  onOpenFullList: onOpenFullList,
                ),
              ),
              if (hasOverview) ...[
                const SizedBox(height: 12),
                Padding(
                  key: const Key('detail_portrait_synopsis_section'),
                  padding: horizontalPadding,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '作品简介',
                        style: TextStyle(
                          color: p.textSecondary,
                          fontSize: KonataTheme.fontSizeCaption,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 6),
                      InlineExpandableSynopsis(
                        text: work.overview!,
                        collapsedMaxLines: 4,
                        maxExpandedHeight: 220,
                      ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
        Positioned(
          top: safePad.top + 10,
          left: horizontalPadding.left,
          right: horizontalPadding.right,
          child: WorkDetailTopBar(
            showDesktopChrome: showDesktopChrome,
            onBack: onBack,
            trailing: DetailGearMenu(
              externalActions: mergedExternalActions,
              onBuiltInAction: onBuiltInAction,
              onInvokeExternalAction: onInvokeExternalAction,
              compact: isCompactLayout,
            ),
          ),
        ),
      ],
    );
    return KonataSystemBars(
      statusSurface: displayPreferences.showMainHeroBackdrop
          ? KonataTheme.cinemaObsidian
          : dissolveColor,
      statusTreatment: KonataStatusBarTreatment.artworkScrim,
      navigationSurface: dissolveColor,
      child: stage,
    );
  }
}

/// 头图与信息区共享同一条候选链，失败后由实际显示的图决定构图。
class _PortraitHeroSection extends StatefulWidget {
  const _PortraitHeroSection({
    required this.work,
    required this.imageLoader,
    required this.viewport,
    required this.safeTop,
    required this.dissolveColor,
    required this.showArtwork,
    required this.edgeToEdgePortrait,
    required this.landscapeBackdrop,
    required this.info,
  });

  final Work work;
  final ManagedImageLoader imageLoader;
  final Size viewport;
  final double safeTop;
  final Color dissolveColor;
  final bool showArtwork;
  final bool edgeToEdgePortrait;
  final ({String path, String ownerWorkId, bool isShared})? landscapeBackdrop;
  final Widget info;

  @override
  State<_PortraitHeroSection> createState() => _PortraitHeroSectionState();
}

class _PortraitHeroSectionState extends State<_PortraitHeroSection> {
  final _failed = <DetailPortraitHeroArtwork>{};
  int _generation = 0;

  @override
  void didUpdateWidget(covariant _PortraitHeroSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.work.id != widget.work.id ||
        DetailPortraitHeroGeometry.artworkPaths(oldWidget.work) !=
            DetailPortraitHeroGeometry.artworkPaths(widget.work) ||
        oldWidget.landscapeBackdrop != widget.landscapeBackdrop ||
        oldWidget.showArtwork != widget.showArtwork ||
        oldWidget.imageLoader != widget.imageLoader) {
      _generation++;
      _failed.clear();
    }
  }

  DetailPortraitHeroArtwork? _preferredArtwork() {
    if (!widget.showArtwork) return null;
    final (portrait, poster) = DetailPortraitHeroGeometry.artworkPaths(
      widget.work,
    );
    final landscape = widget.landscapeBackdrop;
    final candidates = <DetailPortraitHeroArtwork>[
      if (landscape != null)
        (
          kind: DetailPortraitHeroKind.landscape,
          path: landscape.path,
          ownerWorkId: landscape.ownerWorkId,
        ),
      if (portrait.isNotEmpty)
        (
          kind: DetailPortraitHeroKind.portrait,
          path: portrait,
          ownerWorkId: widget.work.id,
        ),
      if (poster.isNotEmpty)
        (
          kind: DetailPortraitHeroKind.poster,
          path: poster,
          ownerWorkId: widget.work.id,
        ),
    ];
    return candidates.where((item) => !_failed.contains(item)).firstOrNull;
  }

  void _onFailure(DetailPortraitHeroArtwork artwork, int generation) {
    // 受管图片可能同步回报错误；帧末切换候选，不接受上一作品或上一视口的回调。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _generation || _failed.contains(artwork)) {
        return;
      }
      setState(() => _failed.add(artwork));
    });
  }

  @override
  Widget build(BuildContext context) {
    final artwork = _preferredArtwork();
    final edgeToEdge =
        widget.edgeToEdgePortrait &&
        (artwork?.kind == DetailPortraitHeroKind.poster ||
            artwork?.kind == DetailPortraitHeroKind.portrait);
    final minimumClearance = widget.safeTop + 88.0;
    final heroHeight = switch (artwork?.kind) {
      DetailPortraitHeroKind.landscape => math.max(
        minimumClearance,
        math.min(widget.viewport.width * 9 / 16, widget.viewport.height * 0.58),
      ),
      DetailPortraitHeroKind.portrait || DetailPortraitHeroKind.poster =>
        edgeToEdge
            ? math.max(
                minimumClearance,
                math.min(
                  widget.viewport.width * 1.35,
                  widget.viewport.height * 0.66,
                ),
              )
            : DetailPortraitHeroGeometry.heightFor(
                widget.viewport.width,
                widget.viewport.height,
              ),
      null => minimumClearance,
    };
    final clearance = math.max(
      minimumClearance,
      heroHeight * (edgeToEdge ? 0.88 : 0.62),
    );
    final generation = _generation;
    return Stack(
      children: [
        DetailPortraitHeroHeader(
          artwork: artwork,
          imageLoader: widget.imageLoader,
          dissolveColor: widget.dissolveColor,
          height: heroHeight,
          edgeToEdgePortrait: edgeToEdge,
          onArtworkFailed: artwork == null
              ? null
              : () => _onFailure(artwork, generation),
        ),
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(height: clearance),
            widget.info,
          ],
        ),
      ],
    );
  }
}

/// 弹出「移出媒体库」二次确认毛玻璃弹窗，返回是否确认删除与是否加入忽略扫描名单。
Future<({bool confirmed, bool addToIgnore})?> showConfirmDeleteWorkDialog(
  BuildContext context, {
  required String workTitle,
}) async {
  var addToIgnore = false;
  final confirmed = await showKonataGlassDialog<bool>(
    context: context,
    builder: (dialogCtx) => StatefulBuilder(
      builder: (ctx, setDialogState) {
        final p = ctx.palette;
        return KonataGlassDialog(
          width: 440,
          title: '移出媒体库 · $workTitle',
          onClose: () => Navigator.of(ctx).pop(false),
          actions: [
            KonataPillButton.ghost(
              label: '取消',
              compact: true,
              onPressed: () => Navigator.of(ctx).pop(false),
            ),
            KonataPillButton.danger(
              label: '确认移出',
              compact: true,
              onPressed: () => Navigator.of(ctx).pop(true),
            ),
          ],
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '将移除作品索引并清理图片缓存。媒体源文件、播放记录和本机手选图片都会保留。',
                style: KonataTheme.bodyLabelStyle(
                  p,
                  color: p.textSecondary,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  KonataSwitch(
                    value: addToIgnore,
                    onChanged: (v) => setDialogState(() => addToIgnore = v),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '后续扫描时忽略所在目录。共享目录或源根目录只忽略本作品的文件。',
                      style: KonataTheme.captionStyle(
                        p,
                      ).copyWith(color: p.textPrimary),
                    ),
                  ),
                ],
              ),
            ],
          ),
        );
      },
    ),
  );
  if (confirmed != true) return null;
  return (confirmed: true, addToIgnore: addToIgnore);
}
