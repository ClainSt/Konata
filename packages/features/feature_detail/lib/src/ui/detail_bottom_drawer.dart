import 'dart:math' as math;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import '../data/detail_cd_artwork.dart';
import '../data/detail_display_preferences.dart';
import '../state/detail_supplementary_view_data.dart';
import 'detail_motion_size.dart';
import 'detail_secondary_filter_bar.dart';
import 'episode_drawer_card.dart';
import 'supplementary_asset_cards.dart';

/// 详情页底部内容抽屉：聚合正片（支持分季）、特典（支持按类型细分）、CD 专辑与动态扩展标签页视图。
///
/// 三端统一保留单条毛玻璃分类胶囊（右端展开时自然弹性伸出 `⊞`）、彻底移除 `⌄`，并在展开态统一呈现横向大剧照选集卡轨道。
class DetailBottomDrawer extends StatefulWidget {
  /// 创建详情页底部内容抽屉。
  const DetailBottomDrawer({
    super.key,
    required this.bundle,
    required this.imageLoader,
    this.cdCoverLoader,
    required this.displayPreferences,
    required this.onTapEpisode,
    required this.onTapCdVariant,
    required this.onInspectEpisodeInfo,
    this.onMarkEpisodeWatched,
    this.onAdjustEpisodeMapping,
    this.onPlayExternalEpisode,
    required this.onOpenFullList,
    this.initialTabId,
    this.expanded,
    this.onExpandedChanged,
    this.showGearButton = false,
    this.gearButton,
    this.onDarkBackdrop = true,
    this.compact = false,
    this.inlineMode = false,
  });

  /// 作品详情聚合包。
  final WorkDetailBundle bundle;

  /// 受管图片加载器。
  final ManagedImageLoader imageLoader;
  final DetailCdCoverLoader? cdCoverLoader;

  /// 展示偏好快照。
  final DetailDisplayPreferences displayPreferences;

  /// 初始高亮标签页标识（外部深链跳转时使用）。
  final String? initialTabId;

  /// 受控展开状态（为空时由抽屉内部托管展开/收起切换）。
  final bool? expanded;

  /// 展开状态变更回调（点击当前激活分类标签时触发收起）。
  final ValueChanged<bool>? onExpandedChanged;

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

  /// 桌面外部视频播放入口。
  final ValueChanged<Episode>? onPlayExternalEpisode;

  /// 点击胶囊右端弹性 `⊞` 打开完整列表回调（传入当前内置标签页标识）。
  final ValueChanged<String> onOpenFullList;

  /// 是否在底栏最右侧展示唯一独立 `⚙` 按钮（桌面端 / 平板横屏传 `true`）。
  final bool showGearButton;

  /// 底栏右侧挂载的 `DetailGearMenu` 实例。
  final Widget? gearButton;

  /// 当前轨道是否处于深色背景或深色遮罩之上。
  final bool onDarkBackdrop;

  /// 是否紧凑视觉尺寸。
  final bool compact;

  /// 预留字段（三端统一保留横向选集卡轨道）。
  final bool inlineMode;

  @override
  State<DetailBottomDrawer> createState() => _DetailBottomDrawerState();
}

class _DetailBottomDrawerState extends State<DetailBottomDrawer> {
  final ScrollController _trackScrollCtrl = ScrollController();
  late String _activeTabId;
  late bool _localExpanded;
  String? _activeSeasonFilterId;
  String? _activeExtraKindFilterId;
  String _activeCdGroup = 'all';

  bool get _isExpanded => widget.expanded ?? _localExpanded;

  static const double _filteredGap = 6;
  static const double _plainGap = 8;
  static const double _emptyRailHeight = 112;
  double get _episodeCardWidth => widget.compact
      ? EpisodeDrawerCard.compactWidth
      : EpisodeDrawerCard.standardWidth;
  double get _episodeRailHeight =>
      _episodeCardWidth / EpisodeDrawerCard.thumbnailAspectRatio +
      (widget.displayPreferences.showRawVideoFilename
          ? (widget.compact ? 68.0 : 82.0)
          : 46.0);
  double get _cdCardWidth => widget.compact ? 132.0 : 148.0;
  double get _cdRailHeight => _cdCardWidth + 62;

  double _externalRailHeight(DetailTabContribution tab) {
    final size = tab.inlineRailHeight ?? (compact: 230.0, standard: 242.0);
    return widget.compact ? size.compact : size.standard;
  }

  /// 宽屏按所有可用分类的最大实际轨道高度预留，切换标签时主胶囊不移动。
  double _wideRailHeight(
    BuildContext context, {
    required bool hasMain,
    required bool hasExtras,
    required bool hasCds,
    required bool hasSeasonFilter,
    required bool hasExtraFilter,
    required bool hasCdFilter,
    required List<DetailTabContribution> externalTabs,
  }) {
    double total(double content, bool filtered) =>
        content +
        (filtered
            ? DetailSubFilterBar.heightFor(context) + _filteredGap
            : _plainGap);
    return <double>[
      total(_emptyRailHeight, false),
      if (hasMain) total(_episodeRailHeight, hasSeasonFilter),
      if (hasExtras) total(_episodeRailHeight, hasExtraFilter),
      if (hasCds) total(_cdRailHeight, hasCdFilter),
      for (final tab in externalTabs) total(_externalRailHeight(tab), false),
    ].reduce(math.max);
  }

  @override
  void initState() {
    super.initState();
    _localExpanded = widget.initialTabId?.trim().isNotEmpty ?? false;
    _activeTabId = _resolveInitialTabId(widget.initialTabId);
    _syncDefaultSubFilters();
  }

  @override
  void didUpdateWidget(covariant DetailBottomDrawer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bundle.work.id != widget.bundle.work.id ||
        oldWidget.initialTabId != widget.initialTabId) {
      _localExpanded = widget.initialTabId?.trim().isNotEmpty ?? false;
      _activeTabId = _resolveInitialTabId(widget.initialTabId);
      _syncDefaultSubFilters();
    } else if (!_isTabCurrentlyAvailable(_activeTabId)) {
      _activeTabId = _resolveInitialTabId(null);
      _syncDefaultSubFilters();
    }
  }

  @override
  void dispose() {
    _trackScrollCtrl.dispose();
    super.dispose();
  }

  List<DetailTabContribution> _visibleExternalTabs() =>
      widget.displayPreferences.filterTabs(widget.bundle.visibleTabs);

  List<MediaVariant> _visibleCdVariants() {
    if (!widget.displayPreferences.showCdTab) return const <MediaVariant>[];
    return widget.bundle.cdVariants;
  }

  bool _isTabCurrentlyAvailable(String tabId) {
    final b = widget.bundle;
    final visibleCds = _visibleCdVariants();
    final visibleTabs = _visibleExternalTabs();
    if (tabId == DetailDrawerTabIds.episodes) {
      return b.mainEpisodes.isNotEmpty ||
          (b.extraEpisodes.isEmpty &&
              visibleCds.isEmpty &&
              visibleTabs.isEmpty);
    }
    if (tabId == DetailDrawerTabIds.extras) {
      return b.extraEpisodes.isNotEmpty;
    }
    if (tabId == DetailDrawerTabIds.cd) {
      return visibleCds.isNotEmpty;
    }
    return visibleTabs.any((t) => t.id == tabId);
  }

  String _resolveInitialTabId(String? requested) {
    final visibleCds = _visibleCdVariants();
    final visibleTabs = _visibleExternalTabs();
    if (requested != null &&
        requested.isNotEmpty &&
        _isTabCurrentlyAvailable(requested)) {
      return requested;
    }
    if (widget.bundle.mainEpisodes.isNotEmpty) {
      return DetailDrawerTabIds.episodes;
    }
    if (widget.bundle.extraEpisodes.isNotEmpty) {
      return DetailDrawerTabIds.extras;
    }
    if (visibleCds.isNotEmpty) {
      return DetailDrawerTabIds.cd;
    }
    if (visibleTabs.isNotEmpty) {
      return visibleTabs.first.id;
    }
    return DetailDrawerTabIds.episodes;
  }

  void _syncDefaultSubFilters() {
    final seasons = DetailSupplementaryHelper.groupMainBySeason(
      widget.bundle.mainEpisodes,
    );
    _activeSeasonFilterId = seasons.isNotEmpty
        ? 's_${seasons.first.seasonNumber}'
        : null;
    _activeExtraKindFilterId = 'all';
    _activeCdGroup = 'all';
  }

  DetailTabContribution? _findExternalTab(String id) {
    for (final tab in _visibleExternalTabs()) {
      if (tab.id == id) return tab;
    }
    return null;
  }

  void _handleSelectTab(String tabId) {
    if (_isExpanded && _activeTabId == tabId) {
      if (widget.onExpandedChanged != null) {
        widget.onExpandedChanged!(false);
      } else {
        setState(() => _localExpanded = false);
      }
      return;
    }
    setState(() {
      _activeTabId = tabId;
      _localExpanded = true;
    });
    widget.onExpandedChanged?.call(true);
  }

  void _handleTrackPointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_trackScrollCtrl.hasClients) return;
    final pos = _trackScrollCtrl.position;
    final delta = event.scrollDelta.dy.abs() >= event.scrollDelta.dx.abs()
        ? event.scrollDelta.dy
        : event.scrollDelta.dx;
    if (delta == 0) return;
    final nextOffset = (pos.pixels + delta).clamp(
      pos.minScrollExtent,
      pos.maxScrollExtent,
    );
    if (nextOffset != pos.pixels) {
      _trackScrollCtrl.jumpTo(nextOffset);
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = widget.bundle;
    final mains = b.mainEpisodes;
    final extras = b.extraEpisodes;
    final cds = _visibleCdVariants();
    final externalTabs = _visibleExternalTabs();
    final seasonGroups = DetailSupplementaryHelper.groupMainBySeason(mains);
    final multiSeason = seasonGroups.length > 1;
    final extrasByKind = <ExtraKind, List<Episode>>{};
    for (final episode in extras) {
      final kind = DetailSupplementaryHelper.resolvedExtraKind(b, episode);
      extrasByKind.putIfAbsent(kind, () => <Episode>[]).add(episode);
    }

    final subFilters = <({String id, String label, int count})>[];
    String? activeSubId;
    if (_activeTabId == DetailDrawerTabIds.episodes && multiSeason) {
      subFilters.add((id: 'all', label: '全部分季', count: mains.length));
      for (final g in seasonGroups) {
        subFilters.add((
          id: 's_${g.seasonNumber}',
          label: g.label,
          count: g.episodes.length,
        ));
      }
      activeSubId = _activeSeasonFilterId ?? 'all';
    } else if (_activeTabId == DetailDrawerTabIds.extras && extras.isNotEmpty) {
      if (extrasByKind.length > 1) {
        subFilters.add((id: 'all', label: '全部特典', count: extras.length));
        for (final kind in SupplementarySubclassifier.extraKindDisplayOrder) {
          final items = extrasByKind[kind];
          if (items == null) continue;
          subFilters.add((
            id: kind.name,
            label: DetailSupplementaryHelper.extraKindLabel(kind),
            count: items.length,
          ));
        }
        activeSubId = _activeExtraKindFilterId ?? 'all';
      }
    }

    final cdGroups = SupplementarySubclassifier.groupCdVariants(cds);
    if (_activeTabId == DetailDrawerTabIds.cd && cdGroups.chips.isNotEmpty) {
      subFilters.add((id: 'all', label: '全部', count: cds.length));
      for (final chip in cdGroups.chips) {
        subFilters.add((id: chip.key, label: chip.label, count: chip.count));
      }
      activeSubId = cdGroups.chips.any((c) => c.key == _activeCdGroup)
          ? _activeCdGroup
          : 'all';
    }
    final visibleCds =
        _activeCdGroup == 'all' ||
            !cdGroups.chips.any((c) => c.key == _activeCdGroup)
        ? cds
        : cds
              .where(
                (v) => cdGroups.byVariantId[v.id]?.albumKey == _activeCdGroup,
              )
              .toList();

    final canOpenFullList =
        _findExternalTab(_activeTabId) != null ||
        (_activeTabId == DetailDrawerTabIds.episodes && mains.isNotEmpty) ||
        (_activeTabId == DetailDrawerTabIds.extras && extras.isNotEmpty) ||
        (_activeTabId == DetailDrawerTabIds.cd && cds.isNotEmpty);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DetailSecondaryFilterBar(
          activeTabId: _activeTabId,
          mainEpisodeCount: mains.length,
          extraEpisodeCount: extras.length,
          cdCount: cds.length,
          externalTabs: externalTabs,
          scanCount: b.visibleScanCount,
          expanded: _isExpanded,
          canOpenFullList: canOpenFullList,
          onOpenFullList: canOpenFullList
              ? () => widget.onOpenFullList(_activeTabId)
              : null,
          trailingGear: widget.showGearButton ? widget.gearButton : null,
          onDarkBackdrop: widget.onDarkBackdrop,
          compact: widget.compact,
          onSelectTab: _handleSelectTab,
        ),
        DetailMotionSize(
          alignment: Alignment.topCenter,
          child: _isExpanded
              ? SizedBox(
                  key: const Key('detail_drawer_expanded_body'),
                  height: widget.inlineMode
                      ? null
                      : _wideRailHeight(
                          context,
                          hasMain: mains.isNotEmpty,
                          hasExtras: extras.isNotEmpty,
                          hasCds: cds.isNotEmpty,
                          hasSeasonFilter: multiSeason,
                          hasExtraFilter: extrasByKind.length > 1,
                          hasCdFilter: cdGroups.chips.isNotEmpty,
                          externalTabs: externalTabs,
                        ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (subFilters.length > 1)
                        DetailSubFilterBar(
                          chips: subFilters,
                          activeId: activeSubId,
                          onDarkBackdrop: widget.onDarkBackdrop,
                          onSelected: (subId) {
                            if (_trackScrollCtrl.hasClients) {
                              _trackScrollCtrl.jumpTo(0);
                            }
                            setState(() {
                              if (_activeTabId == DetailDrawerTabIds.episodes) {
                                _activeSeasonFilterId = subId;
                              } else if (_activeTabId ==
                                  DetailDrawerTabIds.extras) {
                                _activeExtraKindFilterId = subId;
                              } else if (_activeTabId ==
                                  DetailDrawerTabIds.cd) {
                                _activeCdGroup = subId;
                              }
                            });
                          },
                        ),
                      SizedBox(
                        height: subFilters.length > 1
                            ? _filteredGap
                            : _plainGap,
                      ),
                      _buildActiveContent(
                        context,
                        mains: mains,
                        extras: extras,
                        cds: visibleCds,
                        multiSeason: multiSeason,
                      ),
                    ],
                  ),
                )
              : const SizedBox.shrink(key: Key('detail_drawer_collapsed_body')),
        ),
      ],
    );
  }

  Widget _buildActiveContent(
    BuildContext context, {
    required List<Episode> mains,
    required List<Episode> extras,
    required List<MediaVariant> cds,
    required bool multiSeason,
  }) {
    final extTab = _findExternalTab(_activeTabId);
    if (extTab != null) {
      final slotResult = extTab.viewBuilder(
        ViewSlotContext(
          platformContext: context,
          workId: WorkId.trusted(widget.bundle.work.id),
          arguments: <String, Object?>{
            'workTitle': widget.bundle.work.title,
            'seriesId': widget.bundle.work.seriesId,
            'inlineRail': true,
            'onDarkBackdrop': widget.onDarkBackdrop,
          },
        ),
      );
      if (slotResult is Widget) {
        return SizedBox(
          key: ValueKey<String>('detail_external_tab_slot_${extTab.id}'),
          height: _externalRailHeight(extTab),
          child: slotResult,
        );
      }
      return const SizedBox.shrink();
    }

    if (_activeTabId == DetailDrawerTabIds.cd) {
      return _buildCdTrack(context, cds);
    }

    final List<Episode> displayed;
    if (_activeTabId == DetailDrawerTabIds.extras) {
      final filter = _activeExtraKindFilterId;
      displayed = (filter == null || filter == 'all')
          ? extras
          : extras
                .where(
                  (e) =>
                      DetailSupplementaryHelper.resolvedExtraKind(
                        widget.bundle,
                        e,
                      ).name ==
                      filter,
                )
                .toList(growable: false);
    } else {
      final filter = _activeSeasonFilterId;
      if (filter == null || filter == 'all' || !multiSeason) {
        displayed = mains;
      } else {
        final seasonNum = int.tryParse(filter.replaceFirst('s_', ''));
        displayed = seasonNum == null
            ? mains
            : mains
                  .where((e) => e.seasonNumber == seasonNum)
                  .toList(growable: false);
      }
    }

    if (displayed.isEmpty) {
      return _buildEmptyPlaceholder(
        context,
        _activeTabId == DetailDrawerTabIds.extras ? '暂无特典视频' : '暂无可播放正片剧集',
      );
    }

    return _buildEpisodeTrack(
      context,
      displayed,
      multiSeason: multiSeason,
      mainCount: mains.length,
    );
  }

  Widget _buildEpisodeTrack(
    BuildContext context,
    List<Episode> episodes, {
    required bool multiSeason,
    required int mainCount,
  }) {
    final b = widget.bundle;
    final showRawFileName = widget.displayPreferences.showRawVideoFilename;
    final cardWidth = _episodeCardWidth;
    final cardHeight = _episodeRailHeight;

    return Listener(
      onPointerSignal: _handleTrackPointerSignal,
      child: SizedBox(
        height: cardHeight,
        child: ListView.separated(
          controller: _trackScrollCtrl,
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(),
          itemCount: episodes.length,
          separatorBuilder: (_, _) => const SizedBox(width: 14),
          itemBuilder: (_, index) {
            final ep = episodes[index];
            return EpisodeDrawerCard(
              key: ValueKey<String>('episode_card_${ep.id}'),
              episode: ep,
              variants: b.variantsForEpisode(ep.id),
              playback: b.playbackByEpisodeId[ep.id],
              imageLoader: widget.imageLoader,
              workTitle: b.work.title,
              workMediaType: b.work.tmdbMediaType,
              mainEpisodeCount: mainCount,
              showSeasonPrefix:
                  multiSeason && ep.category == EpisodeCategory.main,
              showStillThumbnail:
                  widget.displayPreferences.showEpisodeStillThumbnails,
              showOriginalFileName: showRawFileName,
              workBackdropFallbackPath: b.effectiveHeroBackdropPath,
              workPosterFallbackPath:
                  b.work.posterPath ?? b.work.bangumiPosterPath,
              workPosterOwnerId: b.effectiveHeroBackdropOwnerId,
              onDarkBackdrop: widget.onDarkBackdrop,
              cardWidth: cardWidth,
              compactMeta: widget.compact,
              onTap: () => widget.onTapEpisode(ep),
              onShowMediaInfo: () => widget.onInspectEpisodeInfo(ep),
              onPlayExternal:
                  widget.onPlayExternalEpisode != null &&
                      b
                          .variantsForEpisode(ep.id)
                          .any((v) => v.assetKind == AssetKind.video)
                  ? () => widget.onPlayExternalEpisode!(ep)
                  : null,
              onAdjustEpisodeMapping:
                  widget.onAdjustEpisodeMapping != null &&
                      ep.workId == b.work.id &&
                      b
                          .variantsForEpisode(ep.id)
                          .any((v) => v.assetKind == AssetKind.video)
                  ? () => widget.onAdjustEpisodeMapping!(ep)
                  : null,
              onMarkWatched:
                  widget.onMarkEpisodeWatched != null &&
                      b
                          .variantsForEpisode(ep.id)
                          .any((v) => v.assetKind == AssetKind.video)
                  ? () async {
                      await widget.onMarkEpisodeWatched!(ep);
                    }
                  : null,
            );
          },
        ),
      ),
    );
  }

  Widget _buildCdTrack(BuildContext context, List<MediaVariant> cds) {
    if (cds.isEmpty) {
      return _buildEmptyPlaceholder(context, '暂无音乐 CD 专辑');
    }
    final b = widget.bundle;
    final cardWidth = _cdCardWidth;
    final cardHeight = _cdRailHeight;

    return Listener(
      onPointerSignal: _handleTrackPointerSignal,
      child: SizedBox(
        height: cardHeight,
        child: ListView.separated(
          controller: _trackScrollCtrl,
          scrollDirection: Axis.horizontal,
          physics: const BouncingScrollPhysics(),
          itemCount: cds.length,
          separatorBuilder: (_, _) => const SizedBox(width: 14),
          itemBuilder: (_, index) {
            final v = cds[index];
            return CdDrawerCard(
              key: ValueKey<String>('cd_card_${v.id}'),
              variant: v,
              coverLoader: widget.cdCoverLoader,
              source: b.sourcesById[v.sourceId],
              workId: b.work.id,
              workPosterPath: b.work.posterPath ?? b.work.bangumiPosterPath,
              imageLoader: widget.imageLoader,
              showSeriesSharedBadge: b.seriesMembers.length >= 2,
              onDarkBackdrop: widget.onDarkBackdrop,
              cardWidth: cardWidth,
              onTap: () => widget.onTapCdVariant(v),
            );
          },
        ),
      ),
    );
  }

  Widget _buildEmptyPlaceholder(BuildContext context, String message) {
    final p = context.palette;
    return SizedBox(
      height: _emptyRailHeight,
      child: Center(
        child: Text(
          message,
          style: TextStyle(
            color: widget.onDarkBackdrop
                ? KonataTheme.overlayWhiteTextDim
                : p.textMuted,
            fontSize: KonataTheme.fontSizeBodySm,
          ),
        ),
      ),
    );
  }
}
