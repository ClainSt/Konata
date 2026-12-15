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
import '../data/detail_display_preferences.dart';
import '../data/detail_edit_models.dart';
import '../data/media_display_formatter.dart';
import '../providers.dart';
import '../state/detail_supplementary_view_data.dart';
import '../state/work_detail_controller.dart';
import '../state/work_rescrape_state.dart';
import 'detail_full_list_dialog.dart';
import 'detail_gear_menu.dart';
import 'episode_media_info_dialog.dart';
import 'manual_match_dialog.dart';
import 'series_manage_dialog.dart';
import 'source_files_review_dialog.dart';
import 'variant_picker_dialog.dart';
import 'wide_detail_material_provider.dart';
import 'wide_hero_scroll_controller.dart';
import 'work_artwork_picker_dialog.dart';
import 'work_detail_stage_layouts.dart';
import 'work_detail_sub_views.dart';
import 'work_manual_edit_dialog.dart';
import 'work_merge_target_dialog.dart';
import 'work_review_banner.dart';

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
    // 原作已移出时在当前路由重建详情，返回键无需再次经过失效作品。
    return _WorkDetailContent(
      key: ValueKey(current),
      workId: current,
      initialTabId: _replacement == null ? widget.initialTabId : null,
      controllerOverride: _replacement == null
          ? widget.controllerOverride
          : null,
      imageLoaderOverride: widget.imageLoaderOverride,
      onRetired: (target) {
        if (!mounted ||
            current != (_replacement ?? widget.workId) ||
            current == target) {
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
    required this.onRetired,
  });
  final WorkId workId;
  final String? initialTabId;
  final WorkDetailController? controllerOverride;
  final ManagedImageLoader? imageLoaderOverride;
  final ValueChanged<WorkId> onRetired;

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
        (widget.controllerOverride?.platform ??
                ref.read(featureDetailDependenciesProvider).platform) ==
            KonataPlatform.windows;
    _wideHeroScrollCtrl = _wideMaterialStructure
        ? WideHeroScrollController()
        : ScrollController();
  }

  @override
  void didUpdateWidget(_WorkDetailContent oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.workId != widget.workId ||
        oldWidget.initialTabId != widget.initialTabId) {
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
    return widget.controllerOverride ??
        ref.watch(workDetailControllerProvider(widget.workId));
  }

  ManagedImageLoader _resolveImageLoader() {
    return widget.imageLoaderOverride ??
        ref.watch(detailManagedImageLoaderProvider);
  }

  Future<void> _handleBack(WorkDetailController controller) async {
    final popped = await controller.navigateBack();
    if (!popped && mounted) {
      Navigator.of(context).maybePop();
    }
  }

  Future<void> _handlePlayPrimary(
    WorkDetailController controller,
    WorkDetailBundle bundle,
  ) async {
    final plan = bundle.resumePlan;
    if (plan != null) {
      final epId = plan.targetEpisode.id;
      final epVariants = bundle.variantsForEpisode(epId.value);
      if (epVariants.length > 1) {
        final targetEp = bundle.episodes
            .where((e) => e.id == epId.value)
            .firstOrNull;
        if (targetEp != null) {
          await _handleTapEpisode(controller, bundle, targetEp);
          return;
        }
      }
      await controller.playEpisode(
        episodeId: epId,
        variantId: epVariants.isNotEmpty
            ? VariantId.trusted(epVariants.first.id)
            : null,
      );
      return;
    }
    if (bundle.mainEpisodes.isNotEmpty) {
      await _handleTapEpisode(controller, bundle, bundle.mainEpisodes.first);
      return;
    }
    if (bundle.episodes.isNotEmpty) {
      await _handleTapEpisode(controller, bundle, bundle.episodes.first);
      return;
    }
    if (bundle.cdVariants.isNotEmpty) {
      await controller.playCdAlbum(
        variantId: VariantId.trusted(bundle.cdVariants.first.id),
      );
    }
  }

  Future<void> _handleTapEpisode(
    WorkDetailController controller,
    WorkDetailBundle bundle,
    Episode ep,
  ) async {
    final variants = bundle.variantsForEpisode(ep.id);
    if (variants.length > 1) {
      final episodeTitle = EpisodeTitleFormatter.formatCardTitle(
        episode: DetailSupplementaryHelper.toEpisodeSummaryView(ep),
        workTitle: bundle.work.title,
        workMediaType: bundle.work.tmdbMediaType,
        mainEpisodeCount: bundle.mainEpisodes.length,
      );
      await showKonataGlassDialog<void>(
        context: context,
        builder: (_) => VariantPickerDialog(
          episodeTitle: episodeTitle,
          variants: variants,
          sourcesById: bundle.sourcesById,
          isDiscMenu: MediaDisplayFormatter.isDiscMenu(ep, variants),
          onSelectVariant: (variant) {
            unawaited(
              controller.playEpisode(
                episodeId: EpisodeId.trusted(ep.id),
                variantId: VariantId.trusted(variant.id),
              ),
            );
          },
        ),
      );
      return;
    }
    await controller.playEpisode(
      episodeId: EpisodeId.trusted(ep.id),
      variantId: variants.isNotEmpty
          ? VariantId.trusted(variants.first.id)
          : null,
    );
  }

  Future<void> _handlePlayExternalEpisode(
    WorkDetailBundle bundle,
    Episode ep,
  ) async {
    final service = ref.read(detailExternalVideoProvider);
    if (service == null) return;
    final variants = bundle
        .variantsForEpisode(ep.id)
        .where((v) => v.assetKind == AssetKind.video)
        .toList();
    if (variants.isEmpty) return;
    Future<void> launch(MediaVariant variant) async {
      try {
        final result = await service.launch(
          workId: WorkId.trusted(ep.workId),
          episodeId: EpisodeId.trusted(ep.id),
          variantId: VariantId.trusted(variant.id),
        );
        if (mounted) {
          showKonataToast(context, result.message, isError: !result.launched);
        }
      } catch (_) {
        if (mounted) {
          showKonataToast(context, '外部播放启动失败，请检查播放器配置', isError: true);
        }
      }
    }

    if (variants.length == 1) {
      await launch(variants.single);
      return;
    }
    await showKonataGlassDialog<void>(
      context: context,
      builder: (_) => VariantPickerDialog(
        episodeTitle: ep.title ?? '选择分集',
        variants: variants,
        sourcesById: bundle.sourcesById,
        isDiscMenu: MediaDisplayFormatter.isDiscMenu(ep, variants),
        onSelectVariant: (variant) => unawaited(launch(variant)),
      ),
    );
  }

  Future<void> _handleTapCdVariant(
    WorkDetailController controller,
    MediaVariant variant,
  ) async {
    await controller.playCdAlbum(variantId: VariantId.trusted(variant.id));
  }

  Future<void> _handleInspectEpisodeInfo(
    WorkDetailBundle bundle,
    Episode ep,
  ) async {
    final heading = EpisodeTitleFormatter.formatCardTitle(
      episode: DetailSupplementaryHelper.toEpisodeSummaryView(ep),
      workTitle: bundle.work.title,
      workMediaType: bundle.work.tmdbMediaType,
      mainEpisodeCount: bundle.mainEpisodes.length,
    );
    await showKonataGlassDialog<void>(
      context: context,
      builder: (_) => EpisodeMediaInfoDialog(
        episodeTitle: heading,
        variants: bundle.variantsForEpisode(ep.id),
        sourcesById: bundle.sourcesById,
      ),
    );
  }

  Future<PlaybackRecord?> _handleMarkEpisodeWatched(
    WorkDetailController controller,
    WorkDetailBundle bundle,
    Episode episode,
  ) async {
    try {
      final record = await controller.markEpisodeWatched(
        episode,
        displayed: bundle,
      );
      if (mounted) showKonataToast(context, '已标为已看');
      return record;
    } catch (error) {
      if (mounted) showKonataToast(context, '标记失败：$error', isError: true);
      return null;
    }
  }

  Future<void> _handleAdjustEpisodeMapping(
    WorkDetailController controller,
    WorkDetailBundle bundle,
    ManagedImageLoader imageLoader,
    Episode episode,
  ) async {
    await showKonataGlassDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => WorkManualEditDialog(
        onRetired: widget.onRetired,
        controller: controller,
        bundle: bundle,
        imageLoader: imageLoader,
        initialSection: WorkManualEditSection.mappings,
        initialMappingEpisodeId: episode.id,
      ),
    );
  }

  Future<void> _handleOpenFullList(
    WorkDetailController controller,
    WorkDetailBundle bundle,
    ManagedImageLoader imageLoader,
    DetailDisplayPreferences prefs,
    String tabId,
  ) async {
    await showKonataGlassDialog<void>(
      context: context,
      builder: (dialogCtx) => DetailFullListDialog(
        bundle: bundle,
        initialTabId: tabId,
        cdCoverLoader: widget.controllerOverride == null
            ? ref.read(detailCdCoverLoaderProvider)
            : null,
        imageLoader: imageLoader,
        displayPreferences: prefs,
        onTapEpisode: (ep) {
          Navigator.of(dialogCtx).pop();
          unawaited(_handleTapEpisode(controller, bundle, ep));
        },
        onTapCdVariant: (variant) {
          Navigator.of(dialogCtx).pop();
          unawaited(_handleTapCdVariant(controller, variant));
        },
        onInspectEpisodeInfo: (ep) => _handleInspectEpisodeInfo(bundle, ep),
        onPlayExternalEpisode: ref.read(detailExternalVideoProvider) == null
            ? null
            : (ep) {
                Navigator.of(dialogCtx).pop();
                unawaited(_handlePlayExternalEpisode(bundle, ep));
              },
        onAdjustEpisodeMapping: (ep) {
          Navigator.of(dialogCtx).pop();
          unawaited(
            _handleAdjustEpisodeMapping(controller, bundle, imageLoader, ep),
          );
        },
        onMarkEpisodeWatched: (ep) =>
            _handleMarkEpisodeWatched(controller, bundle, ep),
      ),
    );
  }

  Future<void> _handleBuiltInAction(
    WorkDetailController controller,
    WorkDetailBundle bundle,
    ManagedImageLoader imageLoader,
    DetailBuiltInGearAction action,
  ) async {
    switch (action) {
      case DetailBuiltInGearAction.rescrape:
        final result = await controller.rescrapeMetadata();
        if (mounted &&
            result is WorkRescrapeSucceeded &&
            result.redirectedWorkId != null) {
          if (ModalRoute.of(context)?.isCurrent ?? true) {
            showKonataToast(
              context,
              result.message,
              isError: result.hasWarning,
            );
          }
          widget.onRetired(result.redirectedWorkId!);
        }
      case DetailBuiltInGearAction.editPoster:
        await showKonataGlassDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => WorkArtworkPickerDialog(
            controller: controller,
            work: bundle.work,
            imageLoader: imageLoader,
            kind: WorkArtworkKind.poster,
          ),
        );
      case DetailBuiltInGearAction.editBackdrop:
        await showKonataGlassDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => WorkArtworkPickerDialog(
            controller: controller,
            work: bundle.work,
            imageLoader: imageLoader,
            kind: WorkArtworkKind.backdrop,
          ),
        );
      case DetailBuiltInGearAction.editLogo:
        await showKonataGlassDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => WorkArtworkPickerDialog(
            controller: controller,
            work: bundle.work,
            imageLoader: imageLoader,
            kind: WorkArtworkKind.logo,
          ),
        );
      case DetailBuiltInGearAction.manualEdit:
        await showKonataGlassDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => WorkManualEditDialog(
            onRetired: widget.onRetired,
            controller: controller,
            bundle: bundle,
            imageLoader: imageLoader,
          ),
        );
      case DetailBuiltInGearAction.manualMatch:
        await showKonataGlassDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => ManualMatchDialog(
            controller: controller,
            bundle: bundle,
            imageLoader: imageLoader,
          ),
        );
      case DetailBuiltInGearAction.manageSeries:
        await showKonataGlassDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => SeriesManageDialog(
            controller: controller,
            anchorWork: bundle.work,
            initialSeries: bundle.seriesGroup,
            initialMembers: bundle.seriesMembers,
            imageLoader: imageLoader,
          ),
        );
      case DetailBuiltInGearAction.mergeIntoWork:
        final outcome = await showKonataGlassDialog<WorkMergeOutcome>(
          context: context,
          barrierDismissible: false,
          builder: (_) => WorkMergeTargetDialog(
            controller: controller,
            sourceWorkId: bundle.work.id,
            sourceWorkTitle: bundle.work.title,
            imageLoader: imageLoader,
          ),
        );
        if (outcome != null && outcome.sourceWorkDeleted && mounted) {
          widget.onRetired(WorkId.trusted(outcome.targetWork.id));
        }
      case DetailBuiltInGearAction.deleteFromLibrary:
        await _confirmAndDeleteWork(controller, bundle);
    }
  }

  Future<void> _confirmAndDeleteWork(
    WorkDetailController controller,
    WorkDetailBundle displayed,
  ) async {
    final work = displayed.work;
    final result = await showConfirmDeleteWorkDialog(
      context,
      workTitle: work.title,
    );
    if (result != null && result.confirmed && mounted) {
      final WorkRemovalResult outcome;
      try {
        outcome = await controller.deleteWorkFromLibrary(
          displayed: displayed,
          addToIgnoreList: result.addToIgnore,
        );
      } on ScrapeWorkConflict {
        if (mounted) {
          showKonataToast(context, '作品或文件已变化，请重新核对后再移除', isError: true);
        }
        return;
      } catch (_) {
        if (mounted) {
          showKonataToast(context, '移除失败，作品索引未变更。', isError: true);
        }
        return;
      }
      if (!mounted) return;
      if (!outcome.followUpComplete) {
        await showKonataGlassDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (dialogContext) => KonataGlassDialog(
            title: '作品索引已移除',
            actions: [
              KonataPillButton.primary(
                label: '完成',
                onPressed: () => Navigator.of(dialogContext).pop(),
              ),
            ],
            child: Text(
              '原始媒体文件未受影响。部分本地缓存清理未完成，请勿重复移除。',
              style: KonataTheme.bodyLabelStyle(dialogContext.palette),
            ),
          ),
        );
      }
      if (mounted) await _handleBack(controller);
    }
  }

  Future<void> _handleInvokeExternalAction(
    WorkDetailBundle bundle,
    DetailActionContribution action,
  ) async {
    await action.onInvoke(
      ViewSlotContext(
        platformContext: context,
        workId: WorkId.trusted(bundle.work.id),
        arguments: <String, Object?>{
          'workTitle': bundle.work.title,
          'seriesId': bundle.work.seriesId,
        },
      ),
    );
  }

  Future<void> _handleReview(
    WorkDetailController controller,
    WorkDetailBundle bundle,
    ManagedImageLoader imageLoader,
    _ReviewAction action, {
    ScrapeCandidateSummary? candidate,
  }) async {
    if (!mounted || _reviewAction != null) return;
    final displayed = bundle.work;
    setState(() => _reviewAction = action);
    try {
      switch (action) {
        case _ReviewAction.manual:
          await _handleBuiltInAction(
            controller,
            bundle,
            imageLoader,
            DetailBuiltInGearAction.manualMatch,
          );
        case _ReviewAction.files:
          await showSourceFilesReviewDialog(
            onRetired: widget.onRetired,
            context: context,
            controller: controller,
            bundle: bundle,
            imageLoader: imageLoader,
          );
        case _ReviewAction.rematch:
          final result = await controller.rematchReviewWork(
            expectedWork: displayed,
          );
          if (!mounted) return;
          if (result.outcome == RematchWorkOutcome.autoMerged &&
              result.work != null) {
            widget.onRetired(WorkId.trusted(result.work!.id));
          } else if (result.outcome == RematchWorkOutcome.networkError) {
            showKonataToast(context, '重新匹配失败，请检查网络后重试', isError: true);
          } else if (result.outcome == RematchWorkOutcome.unmatched) {
            showKonataToast(context, '未找到匹配的作品，可尝试手动精确匹配');
          } else if (result.outcome == RematchWorkOutcome.needsReview) {
            showKonataToast(context, '已更新候选，请核对作品');
          }
        case _ReviewAction.keep:
          await controller.dismissWorkReview(expectedWork: displayed);
          if (mounted) showKonataToast(context, '已保留原名并移出待复核');
        case _ReviewAction.select:
          if (candidate == null || candidate.workId != displayed.id) {
            throw ScrapeWorkConflict(displayed.id);
          }
          await controller.rebindWorkToTmdb(
            tmdbId: candidate.tmdbId,
            requireReviewCandidate: true,
            mediaType: candidate.mediaType,
            expectedWork: displayed,
          );
          if (mounted) showKonataToast(context, '已应用匹配结果');
      }
    } on ScrapeWorkConflict {
      if (!mounted) return;
      await controller.load();
      if (mounted) {
        showKonataToast(context, '作品或候选已变化，请重新核对', isError: true);
      }
    } catch (_) {
      if (mounted) {
        final label = switch (action) {
          _ReviewAction.files => '核对文件',
          _ReviewAction.manual => '手动匹配',
          _ReviewAction.keep => '保留原名',
          _ReviewAction.select => '应用候选',
          _ReviewAction.rematch => '重新匹配',
        };
        showKonataToast(context, '$label失败，请刷新后重试', isError: true);
      }
    } finally {
      if (mounted) setState(() => _reviewAction = null);
    }
  }

  List<DetailActionContribution> _mergedExternalActions(
    WorkDetailBundle bundle,
  ) {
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
    required Work work,
    required ManagedImageLoader imageLoader,
    required bool isDark,
    required Color themeBg,
  }) {
    final portraitPath = (work.portraitBackdropPath ?? '').trim();
    final posterPath = (work.posterPath?.trim().isNotEmpty ?? false)
        ? work.posterPath!.trim()
        : (work.bangumiPosterPath?.trim() ?? '');
    final sourcePath = portraitPath.isNotEmpty ? portraitPath : posterPath;
    if (sourcePath.isEmpty) {
      return null;
    }

    final cacheKey = '${work.id}|$sourcePath';
    final cached = ArtworkDominantColor.getCached(
      cacheKey: cacheKey,
      isDark: isDark,
    );
    if (cached != null) {
      return cached;
    }

    final requestKey = '$cacheKey|${isDark ? 'd' : 'l'}';
    if (_sampledDissolveKey != requestKey) {
      _sampledDissolveKey = requestKey;
      _sampledDissolveColor = null;
      final Future<Uint8List> fetchFuture = imageLoader is ManagedArtworkLoader
          ? imageLoader(
              sourcePath,
              targetWidth: 300,
              ownerWorkId: work.id,
              artwork: ManagedArtwork.poster,
            )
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
              if (!mounted ||
                  _sampledDissolveKey != requestKey ||
                  color == null) {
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
      unawaited(
        _handleReview(
          controller,
          bundle,
          imageLoader,
          action,
          candidate: candidate,
        ),
      );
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
    final externalVideoAvailable =
        ref.watch(detailExternalVideoProvider) != null;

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
                  color: platform == KonataPlatform.androidPhone
                      ? p.canvas
                      : KonataTheme.cinemaObsidian,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      const Center(child: CircularProgressIndicator()),
                      Positioned(
                        top: safePad.top + 12,
                        left: 16,
                        right: 16,
                        child: WorkDetailTopBar(
                          showDesktopChrome:
                              platform != KonataPlatform.androidPhone,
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
                  child: MissingWorkFallbackView(
                    onReturnToLibrary: () => unawaited(_handleBack(controller)),
                  ),
                );
              }

              final mergedExternal = _mergedExternalActions(bundle);
              final reviewBanner = _maybeBuildReviewBanner(
                controller,
                bundle,
                imageLoader,
              );
              final prefs = controller.displayPreferences;

              return KonataNavigationRefractionScope(
                enabled: KonataNavigationRefractionScope.prototypeEnabled,
                child: LayoutBuilder(
                  builder: (_, constraints) {
                    final size = Size(
                      constraints.maxWidth.isFinite
                          ? constraints.maxWidth
                          : MediaQuery.sizeOf(ctx).width,
                      constraints.maxHeight.isFinite
                          ? constraints.maxHeight
                          : MediaQuery.sizeOf(ctx).height,
                    );
                    final isPhone = platform == KonataPlatform.androidPhone;
                    final space = KonataLayoutSpace.fromConstraints(
                      constraints,
                      fallback: MediaQuery.sizeOf(ctx),
                      reserved: EdgeInsets.fromLTRB(
                        safePad.left,
                        safePad.top,
                        safePad.right,
                        bottomClearance > safePad.bottom
                            ? bottomClearance
                            : safePad.bottom,
                      ),
                    );
                    final textScale =
                        MediaQuery.textScalerOf(ctx).scale(16) / 16;
                    final double minWideWidth =
                        760 + 120 * (textScale - 1).clamp(0, 1);
                    final double minWideHeight =
                        524 + 80 * (textScale - 1).clamp(0, 1);
                    final wide = space.fits(
                      minWidth: minWideWidth,
                      minHeight: minWideHeight,
                      minAspectRatio: 1,
                    );

                    if (!wide) {
                      final flowPadding = EdgeInsets.only(
                        left: math.max(16.0, safePad.left + 12),
                        right: math.max(16.0, safePad.right + 12),
                      );
                      // 先扣除流式内容实际使用的完整留白，不再重复扣系统安全区。
                      final landscapeHeaderFits =
                          size.width - flowPadding.horizontal >= minWideWidth &&
                          space.size.height >= minWideHeight;
                      final portraitCanvas = p.elevatedSurface.withValues(
                        alpha: 1,
                      );
                      final dissolveColor =
                          _resolvePortraitDissolveColor(
                            work: bundle.work,
                            imageLoader: imageLoader,
                            isDark: p.isDark,
                            themeBg: portraitCanvas,
                          ) ??
                          portraitCanvas;
                      return ColoredBox(
                        color: dissolveColor,
                        child: DetailPortraitStageLayout(
                          drawerKey: _drawerKey,
                          cdCoverLoader: widget.controllerOverride == null
                              ? ref.watch(detailCdCoverLoaderProvider)
                              : null,
                          bundle: bundle,
                          displayPreferences: prefs,
                          rescrapeState: controller.rescrapeState,
                          imageLoader: imageLoader,
                          scrollController: _portraitScrollCtrl,
                          viewport: size,
                          safePad: safePad,
                          horizontalPadding: flowPadding,
                          bottomClearance: bottomClearance,
                          dissolveColor: dissolveColor,
                          landscapeBackdrop: landscapeHeaderFits
                              ? bundle.effectiveHeroBackdrop
                              : null,
                          isPhone: isPhone,
                          showDesktopChrome: platform == KonataPlatform.windows,
                          drawerExpanded: _drawerExpanded,
                          mergedExternalActions: mergedExternal,
                          initialTabId: widget.initialTabId,
                          reviewBanner: reviewBanner,
                          onBack: () => unawaited(_handleBack(controller)),
                          onDrawerExpandedChanged: (next) =>
                              setState(() => _drawerExpanded = next),
                          onPlayPrimary: () =>
                              unawaited(_handlePlayPrimary(controller, bundle)),
                          onSelectSeriesWork: (targetId) => unawaited(
                            controller.switchSeriesMember(
                              WorkId.trusted(targetId),
                            ),
                          ),
                          onDismissRescrape: controller.dismissRescrapeStatus,
                          onBuiltInAction: (action) => unawaited(
                            _handleBuiltInAction(
                              controller,
                              bundle,
                              imageLoader,
                              action,
                            ),
                          ),
                          onInvokeExternalAction: (action) => unawaited(
                            _handleInvokeExternalAction(bundle, action),
                          ),
                          onTapEpisode: (ep) => unawaited(
                            _handleTapEpisode(controller, bundle, ep),
                          ),
                          onTapCdVariant: (variant) => unawaited(
                            _handleTapCdVariant(controller, variant),
                          ),
                          onInspectEpisodeInfo: (ep) =>
                              unawaited(_handleInspectEpisodeInfo(bundle, ep)),
                          onPlayExternalEpisode: !externalVideoAvailable
                              ? null
                              : (ep) => unawaited(
                                  _handlePlayExternalEpisode(bundle, ep),
                                ),
                          onAdjustEpisodeMapping: (ep) => unawaited(
                            _handleAdjustEpisodeMapping(
                              controller,
                              bundle,
                              imageLoader,
                              ep,
                            ),
                          ),
                          onMarkEpisodeWatched: (ep) =>
                              _handleMarkEpisodeWatched(controller, bundle, ep),
                          onOpenFullList: (tabId) => unawaited(
                            _handleOpenFullList(
                              controller,
                              bundle,
                              imageLoader,
                              prefs,
                              tabId,
                            ),
                          ),
                        ),
                      );
                    }

                    final cdCoverLoader = widget.controllerOverride == null
                        ? ref.watch(detailCdCoverLoaderProvider)
                        : null;
                    Widget buildWideStage(
                      ui.FragmentProgram? program,
                    ) => ColoredBox(
                      color: KonataTheme.cinemaObsidian,
                      child: DetailWideOverlayStageLayout(
                        drawerKey: _drawerKey,
                        cdCoverLoader: cdCoverLoader,
                        wideOwnedMaterialEnabled: _wideMaterialStructure,
                        wideOwnedMaterialProgram: program,
                        bundle: bundle,
                        displayPreferences: prefs,
                        rescrapeState: controller.rescrapeState,
                        imageLoader: imageLoader,
                        heroScrollController: _wideHeroScrollCtrl,
                        safePad: safePad,
                        bottomClearance: bottomClearance,
                        drawerExpanded: _drawerExpanded,
                        mergedExternalActions: mergedExternal,
                        initialTabId: widget.initialTabId,
                        reviewBanner: reviewBanner,
                        onBack: () => unawaited(_handleBack(controller)),
                        onCollapseDrawer: () =>
                            setState(() => _drawerExpanded = false),
                        onDrawerExpandedChanged: (next) =>
                            setState(() => _drawerExpanded = next),
                        onPlayPrimary: () =>
                            unawaited(_handlePlayPrimary(controller, bundle)),
                        onSelectSeriesWork: (targetId) => unawaited(
                          controller.switchSeriesMember(
                            WorkId.trusted(targetId),
                          ),
                        ),
                        onDismissRescrape: controller.dismissRescrapeStatus,
                        onBuiltInAction: (action) => unawaited(
                          _handleBuiltInAction(
                            controller,
                            bundle,
                            imageLoader,
                            action,
                          ),
                        ),
                        onInvokeExternalAction: (action) => unawaited(
                          _handleInvokeExternalAction(bundle, action),
                        ),
                        onTapEpisode: (ep) => unawaited(
                          _handleTapEpisode(controller, bundle, ep),
                        ),
                        onTapCdVariant: (variant) =>
                            unawaited(_handleTapCdVariant(controller, variant)),
                        onInspectEpisodeInfo: (ep) =>
                            unawaited(_handleInspectEpisodeInfo(bundle, ep)),
                        onPlayExternalEpisode: !externalVideoAvailable
                            ? null
                            : (ep) => unawaited(
                                _handlePlayExternalEpisode(bundle, ep),
                              ),
                        onAdjustEpisodeMapping: (ep) => unawaited(
                          _handleAdjustEpisodeMapping(
                            controller,
                            bundle,
                            imageLoader,
                            ep,
                          ),
                        ),
                        onMarkEpisodeWatched: (ep) =>
                            _handleMarkEpisodeWatched(controller, bundle, ep),
                        onOpenFullList: (tabId) => unawaited(
                          _handleOpenFullList(
                            controller,
                            bundle,
                            imageLoader,
                            prefs,
                            tabId,
                          ),
                        ),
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
                            MediaQuery.maybeDisableAnimationsOf(context) ==
                                false &&
                            materialRef.watch(wideDetailMaterialOptInProvider);
                        final program = mayLoad
                            ? materialRef
                                  .watch(wideDetailMaterialProgramProvider)
                                  .asData
                                  ?.value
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
}
