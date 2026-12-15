import 'dart:collection';
import 'dart:developer' as developer;

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';

import '../data/detail_edit_models.dart';
import '../data/detail_work_actions.dart';
import 'detail_supplementary_view_data.dart';

/// 作品详情页聚合数据包与扩展贡献点动态解析加载器（零 Riverpod）。
abstract final class DetailBundleLoader {
  /// 加载并构建指定作品的完整 [WorkDetailBundle]。
  static Future<WorkDetailBundle?> loadBundle({
    required WorkId workId,
    required LibraryRepository repository,
    required KonataPlatform platform,
    required List<DetailTabContribution> detailTabs,
    required List<DetailActionContribution> detailActions,
    required bool Function() isCancelled,
    WorkDetailBundle? unchangedCatalog,
  }) async {
    final work = await repository.findWorkById(workId.value);
    if (isCancelled() || work == null) return null;

    final previous = unchangedCatalog?.work.id == work.id
        ? unchangedCatalog
        : null;
    final hasSeries = work.seriesId != null && work.seriesId!.isNotEmpty;
    // 作品及系列成员还包含独立缓存库的图片状态，不能随分集和媒体源一同复用。
    final coreResults = await Future.wait<Object?>([
      repository.getPlaybacksByWork(work.id),
      repository.getScrapeCandidates(work.id),
      if (hasSeries) repository.findSeriesGroupById(work.seriesId!),
      if (hasSeries) repository.getWorksBySeries(work.seriesId!),
      if (previous == null) ...[
        repository.getEpisodesByWork(work.id),
        repository.getVariantsByWork(work.id),
        repository.getMediaSources(),
      ],
    ]);
    if (isCancelled()) return null;

    final allPlaybacks = coreResults[0]! as List<PlaybackRecord>;
    final cached = coreResults[1]! as List<ScrapeCandidateSummary>;
    // 进程中断可能留下另一条目的推荐，已绑定作品仅保留相同类型与编号的候选。
    final candidates =
        work.scrapeStatus == ScrapeStatus.matched && (work.tmdbId ?? 0) > 0
        ? cached
              .where(
                (c) =>
                    c.tmdbId == work.tmdbId &&
                    c.mediaType == work.tmdbMediaType,
              )
              .toList(growable: false)
        : cached;
    final seriesGroup = hasSeries ? coreResults[2] as SeriesGroup? : null;
    final seriesMembers = hasSeries
        ? SeriesSeasonFormatter.sortSeriesMembers(coreResults[3]! as List<Work>)
        : const <Work>[];
    final offset = hasSeries ? 4 : 2;
    final _DetailCatalog? catalog = previous != null
        ? (
            episodes: previous.episodes,
            variants: previous.variants,
            sourcesById: previous.sourcesById,
            cdVariants: previous.cdVariants,
            editableItems: previous.editableSupplementaryItems,
            variantsByEpisodeId: previous.variantsByEpisodeId,
            folderPath: previous.folderPath,
          )
        : await _buildCatalog(
            repository: repository,
            work: work,
            seriesGroup: seriesGroup,
            seriesMembers: seriesMembers,
            episodes: coreResults[offset]! as List<Episode>,
            variants: coreResults[offset + 1]! as List<MediaVariant>,
            sources: coreResults[offset + 2]! as List<MediaSource>,
            isCancelled: isCancelled,
          );
    if (catalog == null || isCancelled()) return null;

    PlaybackRecord? latestPlayback;
    final playbackByEpisodeId = <String, PlaybackRecord>{};
    for (final record in allPlaybacks) {
      if (latestPlayback == null && !record.episodeId.startsWith('cd::')) {
        latestPlayback = record;
      }
      playbackByEpisodeId.putIfAbsent(record.episodeId, () => record);
    }

    // 共享卡片按逻辑分集归属读取历史；其他季度的正片、独享资源与 CD 不参与当前续播。
    final sharedEpisodeOwners = <String, String>{
      for (final ep in catalog.episodes)
        if (ep.workId != work.id && ep.category == EpisodeCategory.extra)
          ep.id: ep.workId,
    };
    if (sharedEpisodeOwners.isNotEmpty) {
      final histories = await repository.getSharedVideoPlaybacks(
        sharedEpisodeOwners,
      );
      if (isCancelled()) return null;
      // 旧错误归属记录不能遮蔽资源所属作品的实际进度。
      for (final id in sharedEpisodeOwners.keys) {
        playbackByEpisodeId.remove(id);
      }
      playbackByEpisodeId.addAll(histories);
    }

    final resolvedTabs = await resolveVisibleTabs(
      workId: workId,
      platform: platform,
      detailTabs: detailTabs,
    );
    if (isCancelled()) return null;
    final resolvedActions = await resolveAvailableActions(
      workId: workId,
      platform: platform,
      detailActions: detailActions,
    );
    if (isCancelled()) return null;

    final resumePlan = PlaybackResumeResolver.resolve(
      episodes: [
        for (final ep in catalog.episodes)
          DetailSupplementaryHelper.toEpisodeSummaryView(ep),
      ],
      latestPlayback: latestPlayback == null
          ? null
          : DetailSupplementaryHelper.toPlaybackResumeView(latestPlayback),
      playbackByEpisodeId: <EpisodeId, PlaybackResumeView>{
        for (final entry in playbackByEpisodeId.entries)
          EpisodeId.trusted(entry.key):
              DetailSupplementaryHelper.toPlaybackResumeView(entry.value),
      },
      workTitle: work.title,
      workMediaType: work.tmdbMediaType,
    );

    return WorkDetailBundle(
      work: work,
      episodes: catalog.episodes,
      variants: catalog.variants,
      sourcesById: catalog.sourcesById,
      latestPlayback: latestPlayback,
      playbackByEpisodeId: playbackByEpisodeId,
      seriesGroup: seriesGroup,
      seriesMembers: seriesMembers,
      cdVariants: catalog.cdVariants,
      editableSupplementaryItems: catalog.editableItems,
      variantsByEpisodeId: catalog.variantsByEpisodeId,
      scrapeCandidates: candidates,
      folderPath: catalog.folderPath,
      visibleTabs: resolvedTabs,
      primaryBarActions: resolvedActions.primaryBar,
      gearMenuActions: resolvedActions.gearMenu,
      resumePlan: resumePlan,
    );
  }

  static Future<_DetailCatalog?> _buildCatalog({
    required LibraryRepository repository,
    required Work work,
    required SeriesGroup? seriesGroup,
    required List<Work> seriesMembers,
    required List<Episode> episodes,
    required List<MediaVariant> variants,
    required List<MediaSource> sources,
    required bool Function() isCancelled,
  }) async {
    final mergedEpisodes = List<Episode>.of(episodes);
    late final mergedEpisodeIds = mergedEpisodes.map((e) => e.id).toSet();
    final mergedVariants = List<MediaVariant>.of(variants);
    late final keys = MediaSourcePathKeys(
      sources.map((s) => (s.id, s.kind, s.location)),
    );
    late final seenVariantPaths = {
      for (final v in variants) keys.key(v.sourceId, v.relativePath),
    };
    final cdList = <MediaVariant>[
      for (final v in variants)
        if (v.assetKind == AssetKind.cdAlbum) v,
    ];

    final disambiguationMembers = seriesMembers.isNotEmpty
        ? seriesMembers
        : <Work>[work];
    final selfIdx = disambiguationMembers.indexWhere((m) => m.id == work.id);
    final selfLabel = SeriesSeasonFormatter.formatMemberLabel(
      work,
      disambiguationMembers,
      seriesGroup: seriesGroup,
      fallbackOrder: selfIdx >= 0 ? selfIdx + 1 : 1,
    );
    final workEpById = <String, Episode>{for (final e in episodes) e.id: e};
    final editableItems = <SupplementaryEditableItem>[
      for (final v in variants)
        if (v.assetKind == AssetKind.cdAlbum ||
            v.assetKind == AssetKind.scanGallery ||
            (v.assetKind == AssetKind.video &&
                v.episodeId != null &&
                workEpById[v.episodeId]?.category == EpisodeCategory.extra))
          SupplementaryEditableItem(
            variant: v,
            episode: v.episodeId != null ? workEpById[v.episodeId] : null,
            ownerWorkId: work.id,
            ownerWorkTitle: selfLabel,
          ),
    ];

    final otherMembers = <({int index, Work work})>[];
    for (var i = 0; i < seriesMembers.length; i++) {
      final member = seriesMembers[i];
      if (member.id == work.id) continue;
      final isDuplicateSameInstallment =
          work.tmdbId != null &&
          member.tmdbId == work.tmdbId &&
          member.tmdbMediaType == work.tmdbMediaType &&
          member.matchedSeason == work.matchedSeason;
      if (isDuplicateSameInstallment) continue;
      otherMembers.add((index: i, work: member));
    }

    if (otherMembers.isNotEmpty) {
      final otherIds = [for (final item in otherMembers) item.work.id];
      final byMember = await repository.getSupplementaryByWorkIds(otherIds);
      if (isCancelled()) return null;

      for (final entry in otherMembers) {
        final member = entry.work;
        final items = byMember[member.id];
        if (items == null || items.isEmpty) continue;
        final mLabel = SeriesSeasonFormatter.formatMemberLabel(
          member,
          seriesMembers,
          seriesGroup: seriesGroup,
          fallbackOrder: entry.index + 1,
        );
        for (final item in items) {
          final mv = item.variant;
          final ep = item.episode;
          editableItems.add(
            SupplementaryEditableItem(
              variant: mv,
              episode: ep,
              ownerWorkId: member.id,
              ownerWorkTitle: mLabel,
            ),
          );
          if (mv.assetScope != SupplementaryAssetScope.seriesShared) {
            continue;
          }
          final pathKey = keys.key(mv.sourceId, mv.relativePath);
          if (!seenVariantPaths.add(pathKey)) continue;
          if (mv.assetKind == AssetKind.cdAlbum) {
            cdList.add(mv);
          } else if (mv.assetKind == AssetKind.video && ep != null) {
            mergedVariants.add(mv);
            if (mergedEpisodeIds.add(ep.id)) {
              mergedEpisodes.add(ep);
            }
          }
        }
      }
    }

    // CUE 清单仅用于文件管理与分轨解析，不作为可见 CD 音轨。
    // 统一过滤自身及系列共享资源，分类计数、抽屉和完整列表共用该投影。
    cdList.removeWhere((v) => KonataMediaExtensions.isCueSheetFile(v.fileName));
    cdList.sort((a, b) {
      final aOwn = a.workId == work.id;
      final bOwn = b.workId == work.id;
      if (aOwn != bOwn) return aOwn ? -1 : 1;
      return a.relativePath.toLowerCase().compareTo(
        b.relativePath.toLowerCase(),
      );
    });

    mergedEpisodes.sort(Episode.compareMainFirst);
    final variantsByEpisodeId = <String, List<MediaVariant>>{};
    for (final v in mergedVariants) {
      final epId = v.episodeId;
      if (epId != null) {
        variantsByEpisodeId.putIfAbsent(epId, () => <MediaVariant>[]).add(v);
      }
    }

    final folderPath = variants.isEmpty
        ? null
        : DetailWorkActionsService.deriveFolderPath(
            variants.first.relativePath,
          );

    // 发布后可能被后续断点刷新复用，内层的分集版本列表同样禁止原地修改。
    variantsByEpisodeId.updateAll((_, items) => UnmodifiableListView(items));
    return (
      episodes: UnmodifiableListView(mergedEpisodes),
      variants: UnmodifiableListView(mergedVariants),
      sourcesById: Map<String, MediaSource>.unmodifiable({
        for (final s in sources) s.id: s,
      }),
      cdVariants: UnmodifiableListView(cdList),
      editableItems: UnmodifiableListView(editableItems),
      variantsByEpisodeId: UnmodifiableMapView(variantsByEpisodeId),
      folderPath: folderPath != null && folderPath.isNotEmpty
          ? folderPath
          : null,
    );
  }

  /// 过滤并返回当前作品及运行平台支持展示的外部扩展标签页贡献列表。
  static Future<List<DetailTabContribution>> resolveVisibleTabs({
    required WorkId workId,
    required KonataPlatform platform,
    required List<DetailTabContribution> detailTabs,
  }) async {
    final visible = <DetailTabContribution>[];
    for (final tab in detailTabs) {
      if (!tab.isSupportedOn(platform)) continue;
      var show = true;
      final checker = tab.isVisibleForWork;
      if (checker != null) {
        try {
          show = await checker(workId);
        } catch (error) {
          developer.log(
            '评估详情页扩展标签可见性失败: ${tab.id}',
            name: 'konata.detail_bundle_loader',
            error: error,
          );
          show = false;
        }
      }
      if (show) visible.add(tab);
    }
    visible.sort((a, b) => a.order.compareTo(b.order));
    return List<DetailTabContribution>.unmodifiable(visible);
  }

  /// 过滤并返回当前作品及运行平台可用的外部扩展动作列表。
  static Future<
    ({
      List<DetailActionContribution> primaryBar,
      List<DetailActionContribution> gearMenu,
    })
  >
  resolveAvailableActions({
    required WorkId workId,
    required KonataPlatform platform,
    required List<DetailActionContribution> detailActions,
  }) async {
    final primaryBar = <DetailActionContribution>[];
    final gearMenu = <DetailActionContribution>[];
    for (final action in detailActions) {
      if (!action.isSupportedOn(platform)) continue;
      var enabled = true;
      final checker = action.isEnabledForWork;
      if (checker != null) {
        try {
          enabled = await checker(workId);
        } catch (error) {
          developer.log(
            '评估详情页扩展动作可用性失败: ${action.id}',
            name: 'konata.detail_bundle_loader',
            error: error,
          );
          enabled = false;
        }
      }
      if (!enabled) continue;
      switch (action.placement) {
        case DetailActionPlacement.primaryBar:
          primaryBar.add(action);
        case DetailActionPlacement.gearMenu:
          gearMenu.add(action);
      }
    }
    primaryBar.sort((a, b) => a.order.compareTo(b.order));
    gearMenu.sort((a, b) => a.order.compareTo(b.order));
    return (
      primaryBar: List<DetailActionContribution>.unmodifiable(primaryBar),
      gearMenu: List<DetailActionContribution>.unmodifiable(gearMenu),
    );
  }
}

typedef _DetailCatalog = ({
  List<Episode> episodes,
  List<MediaVariant> variants,
  Map<String, MediaSource> sourcesById,
  List<MediaVariant> cdVariants,
  List<SupplementaryEditableItem> editableItems,
  Map<String, List<MediaVariant>> variantsByEpisodeId,
  String? folderPath,
});
