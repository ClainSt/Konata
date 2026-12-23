import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/artwork_dominant_color.dart';
import '../data/detail_edit_models.dart';
import '../data/media_display_formatter.dart';
import '../providers.dart';
import '../state/detail_supplementary_view_data.dart';
import '../state/work_detail_controller.dart';
import '../state/work_rescrape_state.dart';
import 'detail_action_dialogs.dart';
import 'detail_media_list_content.dart';
import 'wide_detail_material_provider.dart';
import 'wide_hero_scroll_controller.dart';
import 'work_detail_stage_layouts.dart';
import 'work_detail_sub_views.dart';
import 'work_review_banner.dart';

part 'work_detail_page_actions.dart';

/// 作品详情页主舞台（三端自适应全屏沉浸详情页、选集与附属资源抽屉、动态扩展点宿主）。
class WorkDetailPage extends StatefulWidget {
  /// 创建番剧详情页组件。
  const WorkDetailPage({
    super.key,
    required this.workId,
    this.initialTabId,
    this.controllerOverride,
    this.imageLoaderOverride,
  });

  /// 目标作品唯一标识。
  final WorkId workId;

  /// 可选初始高亮分页（如深链直达 `cd` 或外部扩展标签 ID）。
  final String? initialTabId;

  /// 可选外部注入的详情状态控制器（主要用于无全量组装根下的组件测试）。
  final WorkDetailController? controllerOverride;

  /// 可选外部注入的受管图片加载器（主要用于组件测试离线桩图）。
  final ManagedImageLoader? imageLoaderOverride;

  @override
  State<WorkDetailPage> createState() => _WorkDetailPageState();
}

class _WorkDetailPageState extends State<WorkDetailPage> {
  WorkId? _replacement;

  @override
  void didUpdateWidget(WorkDetailPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.workId != widget.workId) _replacement = null;
  }

  @override
  Widget build(BuildContext context) {
    final current = _replacement ?? widget.workId;
    // 切换系列成员或原作品被合并时只重建详情内容，保留进入详情前的返回路径。
    return _WorkDetailContent(
      key: ValueKey(current),
      workId: current,
      initialTabId: _replacement == null ? widget.initialTabId : null,
      controllerOverride: current == widget.workId ? widget.controllerOverride : null,
      imageLoaderOverride: widget.imageLoaderOverride,
      onReplaceWork: (target) {
        if (!mounted || current != (_replacement ?? widget.workId) || current == target) {
          return;
        }
        setState(() => _replacement = target);
      },
    );
  }
}

enum _ReviewAction { rematch, keep, select, manual, files }

class _WorkDetailContent extends ConsumerStatefulWidget {
  const _WorkDetailContent({
    required super.key,
    required this.workId,
    required this.initialTabId,
    required this.controllerOverride,
    required this.imageLoaderOverride,
    required this.onReplaceWork,
  });
  final WorkId workId;
  final String? initialTabId;
  final WorkDetailController? controllerOverride;
  final ManagedImageLoader? imageLoaderOverride;
  final ValueChanged<WorkId> onReplaceWork;

  @override
  ConsumerState<_WorkDetailContent> createState() => _WorkDetailContentState();
}

class _WorkDetailContentState extends ConsumerState<_WorkDetailContent> {
  final GlobalKey _drawerKey = GlobalKey();
  final ScrollController _portraitScrollCtrl = ScrollController();
  late final bool _wideMaterialStructure;
  late final ScrollController _wideHeroScrollCtrl;
  _ReviewAction? _reviewAction;
  late bool _drawerExpanded;
  String? _sampledDissolveKey;
  Color? _sampledDissolveColor;

  @override
  void initState() {
    super.initState();
    _drawerExpanded = widget.initialTabId?.trim().isNotEmpty ?? false;
    // 页面只选择一次结构和滚动控制器；材质就绪或撤回不重装抽屉。
    _wideMaterialStructure =
        KonataAdaptiveTokens.isWindows &&
        ref.read(wideDetailMaterialOptInProvider) &&
        (widget.controllerOverride?.platform ?? ref.read(featureDetailDependenciesProvider).platform) ==
            KonataPlatform.windows;
    _wideHeroScrollCtrl = _wideMaterialStructure ? WideHeroScrollController() : ScrollController();
  }

  @override
  void didUpdateWidget(_WorkDetailContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.workId != widget.workId || oldWidget.initialTabId != widget.initialTabId) {
      _drawerExpanded = widget.initialTabId?.trim().isNotEmpty ?? false;
      _sampledDissolveKey = null;
      _sampledDissolveColor = null;
    }
  }

  @override
  void dispose() {
    _portraitScrollCtrl.dispose();
    _wideHeroScrollCtrl.dispose();
    super.dispose();
  }

  WorkDetailController _resolveController() {
    return widget.controllerOverride ?? ref.watch(workDetailControllerProvider(widget.workId));
  }

  ManagedImageLoader _resolveImageLoader() {
    return widget.imageLoaderOverride ?? ref.watch(detailManagedImageLoaderProvider);
  }

  Future<void> _handleBack(WorkDetailController controller) async {
    if (ModalRoute.isCurrentOf(context) == false) return;
    final popped = await controller.navigateBack();
    if (!popped && mounted && ModalRoute.isCurrentOf(context) != false) {
      Navigator.of(context).maybePop();
    }
  }

  List<DetailActionContribution> _mergedExternalActions(WorkDetailBundle bundle) {
    final merged = <DetailActionContribution>[];
    final seenIds = <String>{};
    for (final action in bundle.primaryBarActions) {
      if (seenIds.add(action.id)) {
        merged.add(action);
      }
    }
    for (final action in bundle.gearMenuActions) {
      if (seenIds.add(action.id)) {
        merged.add(action);
      }
    }
    return merged;
  }

  Color? _resolvePortraitDissolveColor({
    required WorkDetailBundle bundle,
    required ManagedImageLoader imageLoader,
    required bool isDark,
    required Color themeBg,
  }) {
    final work = bundle.work;
    final (portraitPath, posterPath) = bundle.portraitArtwork;
    final sourcePath = portraitPath.isNotEmpty ? portraitPath : posterPath;
    if (sourcePath.isEmpty) {
      return null;
    }

    final cacheKey = '${work.id}|$sourcePath';
    final cached = ArtworkDominantColor.getCached(cacheKey: cacheKey, isDark: isDark);
    if (cached != null) {
      return cached;
    }

    final requestKey = '$cacheKey|${isDark ? 'd' : 'l'}';
    if (_sampledDissolveKey != requestKey) {
      _sampledDissolveKey = requestKey;
      _sampledDissolveColor = null;
      final Future<Uint8List> fetchFuture = imageLoader is ManagedArtworkLoader
          ? imageLoader(sourcePath, targetWidth: 300, ownerWorkId: work.id, artwork: ManagedArtwork.poster)
          : imageLoader(sourcePath, targetWidth: 300);
      unawaited(
        fetchFuture
            .then(
              (bytes) => ArtworkDominantColor.sampleBottomDissolveColor(
                bytes: bytes,
                cacheKey: cacheKey,
                isDark: isDark,
                themeBackground: themeBg,
              ),
            )
            .then((color) {
              if (!mounted || _sampledDissolveKey != requestKey || color == null) {
                return;
              }
              setState(() => _sampledDissolveColor = color);
            })
            .catchError((Object _) {}),
      );
    }
    return _sampledDissolveColor;
  }

  Widget? _maybeBuildReviewBanner(
    WorkDetailController controller,
    WorkDetailBundle bundle,
    ManagedImageLoader imageLoader,
  ) {
    if (bundle.work.scrapeStatus == ScrapeStatus.matched) return null;
    void run(_ReviewAction action, {ScrapeCandidateSummary? candidate}) {
      unawaited(_handleReview(controller, bundle, imageLoader, action, candidate: candidate));
    }

    return WorkReviewBanner(
      work: bundle.work,
      candidates: bundle.scrapeCandidates,
      folderPath: bundle.folderPath,
      rematching: _reviewAction == _ReviewAction.rematch,
      busy: _reviewAction != null,
      onRematch: () => run(_ReviewAction.rematch),
      onOpenManualMatch: () => run(_ReviewAction.manual),
      onOpenSourceFiles: () => run(_ReviewAction.files),
      onDismissReview: () => run(_ReviewAction.keep),
      onSelectCandidate: (item) => run(_ReviewAction.select, candidate: item),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = _resolveController();
    final imageLoader = _resolveImageLoader();
    final p = context.palette;
    final bottomClearance = KonataBottomClearanceScope.of(context);
    final safePad = MediaQuery.paddingOf(context);
    final platform = controller.platform;
    final externalVideoAvailable = ref.watch(detailExternalVideoProvider) != null;

    return Listener(
      onPointerDown: (event) {
        if ((event.buttons & kBackMouseButton) != 0) {
          unawaited(_handleBack(controller));
        }
      },
      child: CallbackShortcuts(
        bindings: <ShortcutActivator, VoidCallback>{
          const SingleActivator(LogicalKeyboardKey.escape): () {
            if (platform != KonataPlatform.androidPhone && _drawerExpanded) {
              setState(() => _drawerExpanded = false);
              return;
            }
            unawaited(_handleBack(controller));
          },
        },
        child: Focus(
          autofocus: true,
          child: ListenableBuilder(
            listenable: controller,
            builder: (ctx, _) {
              final bundle = controller.bundle;
              if (controller.isLoading && bundle == null) {
                return ColoredBox(
                  color: platform == KonataPlatform.androidPhone ? p.canvas : KonataTheme.cinemaObsidian,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      const Center(child: CircularProgressIndicator()),
                      Positioned(
                        top: safePad.top + 12,
                        left: 16,
                        right: 16,
                        child: WorkDetailTopBar(
                          showDesktopChrome: platform != KonataPlatform.androidPhone,
                          onBack: () => unawaited(_handleBack(controller)),
                        ),
                      ),
                    ],
                  ),
                );
              }
              if (controller.loadError != null && bundle == null) {
                return ColoredBox(
                  color: p.canvas,
                  child: MissingWorkFallbackView(
                    title: '加载作品详情失败',
                    subtitle: '${controller.loadError}',
                    isError: true,
                    onReturnToLibrary: () => unawaited(_handleBack(controller)),
                  ),
                );
              }
              if (bundle == null) {
                return ColoredBox(
                  color: p.canvas,
                  child: MissingWorkFallbackView(onReturnToLibrary: () => unawaited(_handleBack(controller))),
                );
              }

              final mergedExternal = _mergedExternalActions(bundle);
              final reviewBanner = _maybeBuildReviewBanner(controller, bundle, imageLoader);
              final prefs = controller.displayPreferences;

              return KonataNavigationRefractionScope(
                enabled: KonataNavigationRefractionScope.prototypeEnabled,
                child: LayoutBuilder(
                  builder: (_, constraints) {
                    final size = Size(
                      constraints.maxWidth.isFinite ? constraints.maxWidth : MediaQuery.sizeOf(ctx).width,
                      constraints.maxHeight.isFinite ? constraints.maxHeight : MediaQuery.sizeOf(ctx).height,
                    );
                    final isPhone = platform == KonataPlatform.androidPhone;
                    final space = KonataLayoutSpace.fromConstraints(
                      constraints,
                      fallback: MediaQuery.sizeOf(ctx),
                      reserved: EdgeInsets.fromLTRB(
                        safePad.left,
                        safePad.top,
                        safePad.right,
                        bottomClearance > safePad.bottom ? bottomClearance : safePad.bottom,
                      ),
                    );
                    final textScale = MediaQuery.textScalerOf(ctx).scale(16) / 16;
                    final double minWideWidth = 760 + 120 * (textScale - 1).clamp(0, 1);
                    final double minWideHeight = 524 + 80 * (textScale - 1).clamp(0, 1);
                    final wide = space.fits(minWidth: minWideWidth, minHeight: minWideHeight, minAspectRatio: 1);

                    final cdCoverLoader = widget.controllerOverride == null
                        ? ref.watch(detailCdCoverLoaderProvider)
                        : null;
                    DetailStageContent buildContent() => DetailStageContent(
                      drawerKey: _drawerKey,
                      cdCoverLoader: cdCoverLoader,
                      bundle: bundle,
                      displayPreferences: prefs,
                      rescrapeState: controller.rescrapeState,
                      imageLoader: imageLoader,
                      drawerExpanded: _drawerExpanded,
                      mergedExternalActions: mergedExternal,
                      initialTabId: widget.initialTabId,
                      reviewBanner: reviewBanner,
                      onBack: () => unawaited(_handleBack(controller)),
                      onDrawerExpandedChanged: (next) => setState(() => _drawerExpanded = next),
                      onPlayPrimary: () => unawaited(_handlePlayPrimary(controller, bundle)),
                      onSelectSeriesWork: (targetId) => widget.onReplaceWork(WorkId.trusted(targetId)),
                      onDismissRescrape: controller.dismissRescrapeStatus,
                      onBuiltInAction: (action) =>
                          unawaited(_handleBuiltInAction(controller, bundle, imageLoader, action)),
                      onInvokeExternalAction: (action) => unawaited(_handleInvokeExternalAction(bundle, action)),
                      onTapEpisode: (ep) => unawaited(_handleTapEpisode(controller, bundle, ep)),
                      onTapCdVariant: (variant) => unawaited(_handleTapCdVariant(controller, variant)),
                      onInspectEpisodeInfo: (ep) => unawaited(_handleInspectEpisodeInfo(bundle, ep)),
                      onPlayExternalEpisode: !externalVideoAvailable
                          ? null
                          : (ep) => unawaited(_handlePlayExternalEpisode(bundle, ep)),
                      onAdjustEpisodeMapping: (ep) =>
                          unawaited(_handleAdjustEpisodeMapping(controller, bundle, imageLoader, ep)),
                      onMarkEpisodeWatched: (ep) => _handleMarkEpisodeWatched(controller, bundle, ep),
                      onPickStill: prefs.showEpisodeStillThumbnails
                          ? (ep) => unawaited(_pickStill(controller, ep))
                          : null,
                      onOpenFullList: (tabId) => unawaited(_handleOpenFullList(controller, bundle, imageLoader, tabId)),
                    );

                    if (!wide) {
                      final flowPadding = EdgeInsets.only(
                        left: math.max(16.0, safePad.left + 12),
                        right: math.max(16.0, safePad.right + 12),
                      );
                      // 先扣除流式内容实际使用的完整留白，不再重复扣系统安全区。
                      final landscapeHeaderFits =
                          size.width - flowPadding.horizontal >= minWideWidth && space.size.height >= minWideHeight;
                      final portraitCanvas = p.elevatedSurface.withValues(alpha: 1);
                      final dissolveColor =
                          _resolvePortraitDissolveColor(
                            bundle: bundle,
                            imageLoader: imageLoader,
                            isDark: p.isDark,
                            themeBg: portraitCanvas,
                          ) ??
                          portraitCanvas;
                      return ColoredBox(
                        color: dissolveColor,
                        child: DetailPortraitStageLayout(
                          content: buildContent(),
                          scrollController: _portraitScrollCtrl,
                          viewport: size,
                          safePad: safePad,
                          horizontalPadding: flowPadding,
                          bottomClearance: bottomClearance,
                          dissolveColor: dissolveColor,
                          landscapeBackdrop: landscapeHeaderFits ? bundle.effectiveHeroBackdrop : null,
                          isPhone: isPhone,
                          showDesktopChrome: platform == KonataPlatform.windows,
                        ),
                      );
                    }

                    Widget buildWideStage(ui.FragmentProgram? program) => ColoredBox(
                      color: KonataTheme.cinemaObsidian,
                      child: DetailWideOverlayStageLayout(
                        content: buildContent(),
                        wideOwnedMaterialEnabled: _wideMaterialStructure,
                        wideOwnedMaterialProgram: program,
                        heroScrollController: _wideHeroScrollCtrl,
                        safePad: safePad,
                        bottomClearance: bottomClearance,
                      ),
                    );

                    if (!_wideMaterialStructure) return buildWideStage(null);
                    return Consumer(
                      builder: (context, materialRef, _) {
                        final backdrop = bundle.effectiveHeroBackdrop;
                        final mayLoad =
                            platform == KonataPlatform.windows &&
                            prefs.showMainHeroBackdrop &&
                            backdrop?.path.trim().isNotEmpty == true &&
                            ModalRoute.isCurrentOf(context) == true &&
                            TickerMode.valuesOf(context).enabled &&
                            MediaQuery.maybeHighContrastOf(context) == false &&
                            MediaQuery.maybeDisableAnimationsOf(context) == false &&
                            materialRef.watch(wideDetailMaterialOptInProvider);
                        final program = mayLoad
                            ? materialRef.watch(wideDetailMaterialProgramProvider).asData?.value
                            : null;
                        return buildWideStage(program);
                      },
                    );
                  },
                ),
              );
            },
          ),
        ),
      ),
    );
  }

  void _updateIfMounted(VoidCallback update) {
    if (mounted) setState(update);
  }
}
