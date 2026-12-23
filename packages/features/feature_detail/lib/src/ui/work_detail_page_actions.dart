part of 'work_detail_page.dart';

extension _WorkDetailContentStateActions on _WorkDetailContentState {
  Future<void> _handlePlayPrimary(WorkDetailController controller, WorkDetailBundle bundle) async {
    final plan = bundle.resumePlan;
    if (plan != null) {
      final epId = plan.targetEpisode.id;
      final epVariants = bundle.variantsForEpisode(epId.value);
      if (epVariants.length > 1) {
        final targetEp = bundle.episodes.where((e) => e.id == epId.value).firstOrNull;
        if (targetEp != null) {
          await _handleTapEpisode(controller, bundle, targetEp);
          return;
        }
      }
      await controller.playEpisode(
        episodeId: epId,
        variantId: epVariants.isNotEmpty ? VariantId.trusted(epVariants.first.id) : null,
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
      await controller.playCdAlbum(variantId: VariantId.trusted(bundle.cdVariants.first.id));
    }
  }

  Future<void> _handleTapEpisode(WorkDetailController controller, WorkDetailBundle bundle, Episode ep) async {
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
              controller.playEpisode(episodeId: EpisodeId.trusted(ep.id), variantId: VariantId.trusted(variant.id)),
            );
          },
        ),
      );
      return;
    }
    await controller.playEpisode(
      episodeId: EpisodeId.trusted(ep.id),
      variantId: variants.isNotEmpty ? VariantId.trusted(variants.first.id) : null,
    );
  }

  Future<void> _handlePlayExternalEpisode(WorkDetailBundle bundle, Episode ep) async {
    final service = ref.read(detailExternalVideoProvider);
    if (service == null) return;
    final variants = bundle.variantsForEpisode(ep.id).where((v) => v.assetKind == AssetKind.video).toList();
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

  Future<void> _handleTapCdVariant(WorkDetailController controller, MediaVariant variant) async {
    await controller.playCdAlbum(variantId: VariantId.trusted(variant.id));
  }

  Future<void> _handleInspectEpisodeInfo(WorkDetailBundle bundle, Episode ep) async {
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
      final record = await controller.markEpisodeWatched(episode, displayed: bundle);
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
        onRetired: widget.onReplaceWork,
        controller: controller,
        bundle: bundle,
        imageLoader: imageLoader,
        initialSection: WorkManualEditSection.mappings,
        initialMappingEpisodeId: episode.id,
      ),
    );
  }

  Future<void> _pickStill(WorkDetailController controller, Episode ep) async {
    try {
      await controller.pickEpisodeStill(ep, (item) async {
        await showKonataGlassDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => EpisodeStillPicker(controller: controller, item: item),
        );
      });
    } catch (_) {
      if (mounted) showKonataToast(context, '视频不可用或已变更，请刷新后重试。', isError: true);
    }
  }

  Future<void> _handleOpenFullList(
    WorkDetailController controller,
    WorkDetailBundle initialBundle,
    ManagedImageLoader imageLoader,
    String tabId,
  ) async {
    await showKonataGlassDialog<void>(
      context: context,
      builder: (dialogCtx) => ListenableBuilder(
        listenable: controller,
        builder: (_, _) {
          final bundle = controller.bundle ?? initialBundle;
          final prefs = controller.displayPreferences;
          return DetailFullListDialog(
            stillController: prefs.showEpisodeStillThumbnails ? controller : null,
            initialTabId: tabId,
            content: DetailMediaListContent(
              bundle: bundle,
              cdCoverLoader: widget.controllerOverride == null ? ref.read(detailCdCoverLoaderProvider) : null,
              imageLoader: imageLoader,
              displayPreferences: prefs,
              onPickStill: prefs.showEpisodeStillThumbnails ? (ep) => unawaited(_pickStill(controller, ep)) : null,
              onTapEpisode: (ep) {
                if (!dismissCurrentKonataPopup(dialogCtx)) return;
                unawaited(_handleTapEpisode(controller, bundle, ep));
              },
              onTapCdVariant: (variant) {
                if (!dismissCurrentKonataPopup(dialogCtx)) return;
                unawaited(_handleTapCdVariant(controller, variant));
              },
              onInspectEpisodeInfo: (ep) => _handleInspectEpisodeInfo(bundle, ep),
              onPlayExternalEpisode: ref.read(detailExternalVideoProvider) == null
                  ? null
                  : (ep) {
                      if (!dismissCurrentKonataPopup(dialogCtx)) return;
                      unawaited(_handlePlayExternalEpisode(bundle, ep));
                    },
              onAdjustEpisodeMapping: (ep) {
                if (!dismissCurrentKonataPopup(dialogCtx)) return;
                unawaited(_handleAdjustEpisodeMapping(controller, bundle, imageLoader, ep));
              },
              onMarkEpisodeWatched: (ep) => _handleMarkEpisodeWatched(controller, bundle, ep),
            ),
          );
        },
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
        if (mounted && result is WorkRescrapeSucceeded && result.redirectedWorkId != null) {
          if (ModalRoute.of(context)?.isCurrent ?? true) {
            showKonataToast(context, result.message, isError: result.hasWarning);
          }
          widget.onReplaceWork(result.redirectedWorkId!);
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
            onRetired: widget.onReplaceWork,
            controller: controller,
            bundle: bundle,
            imageLoader: imageLoader,
          ),
        );
      case DetailBuiltInGearAction.manualMatch:
        await showKonataGlassDialog<bool>(
          context: context,
          barrierDismissible: false,
          builder: (_) => ManualMatchDialog(controller: controller, bundle: bundle, imageLoader: imageLoader),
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
          widget.onReplaceWork(WorkId.trusted(outcome.targetWork.id));
        }
      case DetailBuiltInGearAction.deleteFromLibrary:
        await _confirmAndDeleteWork(controller, bundle);
    }
  }

  Future<void> _confirmAndDeleteWork(WorkDetailController controller, WorkDetailBundle displayed) async {
    final work = displayed.work;
    final result = await showConfirmDeleteWorkDialog(context, workTitle: work.title);
    if (result != null && result.confirmed && mounted) {
      final WorkRemovalResult outcome;
      try {
        outcome = await controller.deleteWorkFromLibrary(displayed: displayed, addToIgnoreList: result.addToIgnore);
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
            actions: [KonataPillButton.primary(label: '完成', onPressed: () => Navigator.of(dialogContext).pop())],
            child: Text('原始媒体文件未受影响。部分本地缓存清理未完成，请勿重复移除。', style: KonataTheme.bodyLabelStyle(dialogContext.palette)),
          ),
        );
      }
      if (mounted) await _handleBack(controller);
    }
  }

  Future<void> _handleInvokeExternalAction(WorkDetailBundle bundle, DetailActionContribution action) async {
    await action.onInvoke(
      ViewSlotContext(
        platformContext: context,
        workId: WorkId.trusted(bundle.work.id),
        arguments: <String, Object?>{'workTitle': bundle.work.title, 'seriesId': bundle.work.seriesId},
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
    _updateIfMounted(() => _reviewAction = action);
    try {
      switch (action) {
        case _ReviewAction.manual:
          await _handleBuiltInAction(controller, bundle, imageLoader, DetailBuiltInGearAction.manualMatch);
        case _ReviewAction.files:
          await showSourceFilesReviewDialog(
            onRetired: widget.onReplaceWork,
            context: context,
            controller: controller,
            bundle: bundle,
            imageLoader: imageLoader,
          );
        case _ReviewAction.rematch:
          final result = await controller.rematchReviewWork(expectedWork: displayed);
          if (!mounted) return;
          if (result.outcome == RematchWorkOutcome.autoMerged && result.work != null) {
            widget.onReplaceWork(WorkId.trusted(result.work!.id));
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
      if (mounted) _updateIfMounted(() => _reviewAction = null);
    }
  }
}
