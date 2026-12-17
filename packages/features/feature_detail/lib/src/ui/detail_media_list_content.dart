import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/widgets.dart';

import '../data/detail_cd_artwork.dart';
import '../data/detail_display_preferences.dart';
import '../state/detail_supplementary_view_data.dart';
import 'detail_secondary_filter_bar.dart';
import 'episode_drawer_card.dart';
import 'supplementary_asset_cards.dart';

/// 横向抽屉与完整网格共享同一份作品快照和操作入口，筛选与滚动位置由各自页面维护。
@immutable
base class DetailMediaListContent {
  const DetailMediaListContent({
    required this.bundle,
    required this.imageLoader,
    this.cdCoverLoader,
    required this.displayPreferences,
    required this.onTapEpisode,
    required this.onTapCdVariant,
    required this.onInspectEpisodeInfo,
    this.onMarkEpisodeWatched,
    this.onAdjustEpisodeMapping,
    this.onPickStill,
    this.onPlayExternalEpisode,
  });

  /// 作品详情聚合包。
  final WorkDetailBundle bundle;

  /// 受管图片加载器。
  final ManagedImageLoader imageLoader;
  final DetailCdCoverLoader? cdCoverLoader;

  /// 展示偏好快照。
  final DetailDisplayPreferences displayPreferences;

  /// 点击正片或特典卡片回调。
  final ValueChanged<Episode> onTapEpisode;

  /// 点击音乐 CD 专辑卡片回调。
  final ValueChanged<MediaVariant> onTapCdVariant;

  /// 右键/更多查看单集物理变体技术信息回调。
  final ValueChanged<Episode> onInspectEpisodeInfo;

  /// 标记单集观看状态的实际业务回调。
  final Future<PlaybackRecord?> Function(Episode)? onMarkEpisodeWatched;

  /// 编辑当前作品的单集文件映射。
  final ValueChanged<Episode>? onAdjustEpisodeMapping;

  /// 为当前分集手动选择视频画面。
  final ValueChanged<Episode>? onPickStill;

  /// 桌面外部视频播放入口。
  final ValueChanged<Episode>? onPlayExternalEpisode;
}

/// 两种布局使用同一组卡片操作和分集权限判断。
extension DetailMediaCards on DetailMediaListContent {
  EpisodeDrawerCard episodeCard(
    Episode ep, {
    required DetailListIndex index,
    required bool onDarkBackdrop,
    double cardWidth = double.infinity,
    bool compact = false,
    double? columnWidth,
    TextScaler? textScaler,
    bool? stillSelected,
    VoidCallback? onSelectStill,
    PlaybackRecord? updatedPlayback,
    ValueChanged<PlaybackRecord>? onSaved,
  }) {
    final variants = bundle.variantsForEpisode(ep.id);
    final hasVideo = variants.any((v) => v.assetKind == AssetKind.video);
    final inGrid = columnWidth != null;
    final markWatched = onMarkEpisodeWatched;
    return EpisodeDrawerCard(
      key: ValueKey(inGrid ? 'full_list_episode_${ep.id}' : 'episode_card_${ep.id}'),
      episode: ep,
      stillSelected: stillSelected,
      onSelectStill: onSelectStill,
      variants: variants,
      playback: updatedPlayback ?? bundle.playbackByEpisodeId[ep.id],
      imageLoader: imageLoader,
      workTitle: bundle.work.title,
      workMediaType: bundle.work.tmdbMediaType,
      mainEpisodeCount: index.mains.length,
      showSeasonPrefix: index.seasonGroups.length > 1 && ep.category == EpisodeCategory.main,
      showStillThumbnail: displayPreferences.showEpisodeStillThumbnails,
      showOriginalFileName: displayPreferences.showRawVideoFilename,
      workBackdropFallbackPath: bundle.effectiveHeroBackdropPath,
      workPosterFallbackPath: bundle.portraitArtwork.$2,
      workPosterOwnerId: bundle.effectiveHeroBackdropOwnerId,
      onDarkBackdrop: onDarkBackdrop,
      cardWidth: cardWidth,
      compactMeta: compact,
      resolvedMaxTextWidth: columnWidth,
      textScaler: textScaler,
      deferTooltipToHover: inGrid,
      onTap: () => onTapEpisode(ep),
      onPickStill:
          onPickStill != null &&
              hasVideo &&
              ((ep.stillPath?.trim().isEmpty ?? true) || VideoFrameSamplePlan.isAutoExtractedStillPath(ep.stillPath))
          ? () => onPickStill!(ep)
          : null,
      onShowMediaInfo: () => onInspectEpisodeInfo(ep),
      onPlayExternal: onPlayExternalEpisode != null && hasVideo ? () => onPlayExternalEpisode!(ep) : null,
      onAdjustEpisodeMapping: onAdjustEpisodeMapping != null && ep.workId == bundle.work.id && hasVideo
          ? () => onAdjustEpisodeMapping!(ep)
          : null,
      onMarkWatched: markWatched != null && hasVideo
          ? () async {
              final record = await markWatched(ep);
              if (record != null) onSaved?.call(record);
            }
          : null,
    );
  }

  CdDrawerCard cdCard(
    MediaVariant variant, {
    required bool onDarkBackdrop,
    double cardWidth = double.infinity,
    double? columnWidth,
    TextScaler? textScaler,
  }) => CdDrawerCard(
    key: ValueKey(columnWidth == null ? 'cd_card_${variant.id}' : 'full_list_cd_${variant.id}'),
    variant: variant,
    coverLoader: cdCoverLoader,
    source: bundle.sourcesById[variant.sourceId],
    workId: bundle.work.id,
    workPosterPath: bundle.work.posterPath ?? bundle.work.bangumiPosterPath,
    imageLoader: imageLoader,
    showSeriesSharedBadge: bundle.seriesMembers.length >= 2,
    onDarkBackdrop: onDarkBackdrop,
    cardWidth: cardWidth,
    resolvedMaxTextWidth: columnWidth,
    textScaler: textScaler,
    deferTooltipToHover: columnWidth != null,
    onTap: () => onTapCdVariant(variant),
  );
}

/// 只在所选标签需要时查分组，抽屉和完整列表保留各自的分季标识与全部选项。
extension DetailListFilters on DetailListIndex {
  List<({String id, String label, int count})> filtersFor(String tab, {required bool fullList, required int cdCount}) {
    if (tab == DetailDrawerTabIds.episodes && seasonGroups.length > 1) {
      return [
        (id: 'all', label: fullList ? '全部' : '全部分季', count: mains.length),
        for (final group in seasonGroups)
          (
            id: fullList ? '${group.seasonNumber}' : 's_${group.seasonNumber}',
            label: group.label,
            count: group.episodes.length,
          ),
      ];
    }
    if (tab == DetailDrawerTabIds.extras && (fullList || extrasByKind.length > 1)) {
      return [
        (id: 'all', label: fullList ? '全部' : '全部特典', count: extras.length),
        for (final kind in SupplementarySubclassifier.extraKindDisplayOrder)
          if (extrasByKind[kind.name] case final items?)
            (id: kind.name, label: DetailSupplementaryHelper.extraKindLabel(kind), count: items.length),
      ];
    }
    if (tab == DetailDrawerTabIds.cd && (fullList || cdGroups.chips.isNotEmpty)) {
      return [
        (id: 'all', label: '全部', count: cdCount),
        for (final chip in cdGroups.chips) (id: chip.key, label: chip.label, count: chip.count),
      ];
    }
    return const [];
  }
}
