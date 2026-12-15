import '../models/episode.dart';
import '../models/media_variant.dart';
import '../models/work.dart';
import '../parsing/bdrip_parser.dart';
import '../parsing/cloud_media_classifier.dart';
import 'library_repository.dart';
import 'scrape_work_persister.dart';

/// 详情和媒体库共用的手动归属规划，只读取本次资料库事务内的快照。
abstract final class ManualWorkTransfer {
  /// 在关系事务的一致快照内验证完整选择，拒绝过期或重复标识。
  static List<MediaVariant> selectVariants(
    List<MediaVariant> current,
    List<String>? requestedIds,
  ) {
    if (requestedIds == null) {
      if (current.isEmpty) throw StateError('未选中任何可迁移的文件');
      return current;
    }
    final ids = requestedIds.toSet();
    if (ids.isEmpty) throw StateError('请先选择至少一个文件');
    if (ids.length != requestedIds.length) {
      throw StateError('所选文件存在重复，请重新选择');
    }
    final selected = current
        .where((v) => ids.contains(v.id))
        .toList(growable: false);
    if (selected.length != ids.length) {
      throw StateError('所选文件归属已经变化，请重新选择');
    }
    return selected;
  }

  /// 按选中的文件迁入已有作品。同个来源分集的多个版本只分配一次目标分集。
  static WorkRelationMergePlan planMerge({
    required WorkMergeSnapshot snapshot,
    List<String>? selectedIds,
    EpisodeCategory? forceCategory,
    Work? updatedTarget,
  }) {
    final sourceEpisodes = snapshot.sourceEpisodes;
    final selected = selectVariants(snapshot.sourceVariants, selectedIds);
    final target = updatedTarget ?? snapshot.target;
    final sourceById = {
      for (final episode in sourceEpisodes) episode.id: episode,
    };
    final ordered = selected.toList()
      ..sort((a, b) {
        final order = a.relativePath.toLowerCase().compareTo(
          b.relativePath.toLowerCase(),
        );
        return order != 0 ? order : a.id.compareTo(b.id);
      });
    final seasons = <int>{
      for (final v in ordered)
        if (v.assetKind == AssetKind.video)
          if (sourceById[v.episodeId] case Episode(
            isSpecial: false,
            :final seasonNumber,
          ))
            seasonNumber,
    };
    final slots = _DestinationEpisodes(
      snapshot,
      forceCategory,
      keepSeasons: seasons.length > 1,
    );
    // 已知分集先预留到区间末尾，避免路径靠前的无编号文件抢占后续已有集号。
    for (final variant in ordered) {
      if (variant.assetKind != AssetKind.video) continue;
      final source = sourceById[variant.episodeId];
      if (source != null) slots.reserve(source);
    }
    final plannedVariants = <MediaVariant>[];
    final mapped = <String, Episode>{};
    for (final variant in ordered) {
      final source = sourceById[variant.episodeId];
      Episode? episode;
      if (variant.assetKind == AssetKind.video) {
        episode = source == null
            ? slots.assign(variant, null)
            : mapped.putIfAbsent(
                source.id,
                () => slots.assign(variant, source),
              );
      }
      plannedVariants.add(
        variant.copyWith(
          workId: target.id,
          episodeId: episode?.id,
          clearEpisodeId: episode == null,
          workLocked: true,
          mappingLocked: episode != null,
        ),
      );
    }
    return _plan(
      target: target,
      sourceEpisodes: sourceEpisodes,
      sourceVariants: snapshot.sourceVariants,
      movedEpisodes: slots.planned,
      movedVariants: plannedVariants,
    );
  }

  /// 在一致快照内规划独立作品的初始分集及物理文件归属。
  static WorkRelationMergePlan planIndependentSplit({
    required Work target,
    required List<Episode> sourceEpisodes,
    required List<MediaVariant> sourceVariants,
    required List<MediaVariant> selected,
  }) {
    final sourceEpisodeById = {for (final e in sourceEpisodes) e.id: e};
    final movedEpisodes = <String, Episode>{};
    final movedVariants = <MediaVariant>[];
    for (final variant in selected) {
      final original = variant.assetKind == AssetKind.video
          ? sourceEpisodeById[variant.episodeId]
          : null;
      final episode = original == null
          ? null
          : movedEpisodes.putIfAbsent(
              original.id,
              () => Episode(
                id: ScrapeWorkPersister.deterministicId(
                  '${target.id}::split::${original.id}',
                ),
                workId: target.id,
                seasonNumber: original.seasonNumber,
                episodeNumber: original.episodeNumber,
                episodeNumberEnd: original.episodeNumberEnd,
                category: original.category,
                extraType: original.extraType,
                title: original.title,
                overview: original.overview,
              ),
            );
      movedVariants.add(
        variant.copyWith(
          workId: target.id,
          episodeId: episode?.id,
          clearEpisodeId: episode == null,
          // 新目标的分集是临时映射，精确绑定仍按原有规则重新映射。
          mappingLocked: false,
          workLocked: true,
        ),
      );
    }
    return _plan(
      target: target,
      sourceEpisodes: sourceEpisodes,
      sourceVariants: sourceVariants,
      movedEpisodes: movedEpisodes.values.toList(),
      movedVariants: movedVariants,
    );
  }

  static WorkRelationMergePlan _plan({
    required Work target,
    required List<Episode> sourceEpisodes,
    required List<MediaVariant> sourceVariants,
    required List<Episode> movedEpisodes,
    required List<MediaVariant> movedVariants,
  }) {
    final selectedIds = movedVariants.map((v) => v.id).toSet();
    final keptEpisodeIds = {
      for (final v in sourceVariants)
        if (!selectedIds.contains(v.id)) v.episodeId,
    };
    return (
      target: target,
      episodes: movedEpisodes,
      variants: movedVariants,
      retiredEpisodeIds: [
        for (final e in sourceEpisodes)
          if (!keptEpisodeIds.contains(e.id)) e.id,
      ],
      retireSource: selectedIds.length == sourceVariants.length,
    );
  }
}

typedef _Slot = ({int season, int? number, int? end, ExtraKind? kind});

/// 正片以季、起始集和结束集共同定位，特典以类型和序号定位。
final class _DestinationEpisodes {
  _DestinationEpisodes(
    WorkMergeSnapshot snapshot,
    this.forceCategory, {
    required this.keepSeasons,
  }) : target = snapshot.target,
       occupied = {
         for (final v in snapshot.targetVariants)
           if (v.episodeId != null) v.episodeId!,
       } {
    for (final episode in snapshot.targetEpisodes) {
      ids.add(episode.id);
      final kind = episode.isSpecial ? episode.extraType ?? ExtraKind.sp : null;
      final slot = (
        season: episode.isSpecial ? 0 : episode.seasonNumber,
        number: episode.episodeNumber,
        end: episode.isEpisodeRange ? episode.episodeNumberEnd : null,
        kind: kind,
      );
      // 有重复编号时优先沿用已有实际文件的分集。
      if (!bySlot.containsKey(slot) || occupied.contains(episode.id)) {
        bySlot[slot] = episode;
      }
      _reserve(slot.season, kind, slot.end ?? slot.number);
    }
  }

  final Work target;
  final bool keepSeasons;
  final EpisodeCategory? forceCategory;
  final Set<String> occupied;
  final ids = <String>{};
  final bySlot = <_Slot, Episode>{};
  final planned = <Episode>[];
  final lastNumber = <(int, ExtraKind?), int>{};

  int _season(Episode? source) {
    // 多季一起迁入时，不能把不同季的同号集折叠到同一目标季。
    if (keepSeasons && source != null && !source.isSpecial) {
      return source.seasonNumber;
    }
    final matched = target.matchedSeason;
    if (matched != null && matched >= 0) return matched;
    return source != null && !source.isSpecial && source.seasonNumber >= 0
        ? source.seasonNumber
        : 1;
  }

  void _reserve(int season, ExtraKind? kind, int? last) {
    if (last != null && last > (lastNumber[(season, kind)] ?? 0)) {
      lastNumber[(season, kind)] = last;
    }
  }

  void reserve(Episode source) {
    if (forceCategory != null && forceCategory != source.category) return;
    if (source.isSpecial) {
      _reserve(0, source.extraType ?? ExtraKind.sp, source.episodeNumber);
    } else {
      _reserve(
        _season(source),
        null,
        source.isEpisodeRange ? source.episodeNumberEnd : source.episodeNumber,
      );
    }
  }

  Episode assign(MediaVariant variant, Episode? source) {
    final category = forceCategory ?? source?.category ?? EpisodeCategory.main;
    final sameCategory = category == source?.category;
    final kind = category == EpisodeCategory.extra
        ? _resolveExtraKindForVariant(variant, source)
        : null;
    final season = kind == null ? _season(source) : 0;
    final number = sameCategory ? source?.episodeNumber : null;
    final known = number != null && number > 0;
    final end = sameCategory && (source?.isEpisodeRange ?? false)
        ? source?.episodeNumberEnd
        : null;
    _Slot slot = (season: season, number: number, end: end, kind: kind);
    final existing = bySlot[slot];
    final unnumberedFeature =
        kind == null &&
        sameCategory &&
        number == null &&
        (target.tmdbMediaType == TmdbMediaType.movie ||
            (existing != null && lastNumber[(season, null)] == null));
    if ((!known && !unnumberedFeature) ||
        (kind != null && existing != null && occupied.contains(existing.id))) {
      final next = (lastNumber[(season, kind)] ?? 0) + 1;
      _reserve(season, kind, next);
      slot = (season: season, number: next, end: null, kind: kind);
    }
    final result = bySlot.putIfAbsent(slot, () {
      final label = source?.title?.trim();
      final title = sameCategory && label != null && label.isNotEmpty
          ? label
          : kind != null
          ? '${kind.name.toUpperCase()} ${slot.number.toString().padLeft(2, '0')}'
          : slot.number == null
          ? '正片'
          : slot.end == null
          ? '第 ${slot.number} 话'
          : '第 ${slot.number}-${slot.end} 话';
      final range = slot.end == null ? '' : '-${slot.end}';
      final seed =
          '${target.id}::${category.name}:$season:${slot.number ?? 'none'}$range:${kind?.name ?? ''}';
      final id = ScrapeWorkPersister.reserveEpisodeId(ids, seed);
      final created = Episode(
        id: id,
        workId: target.id,
        seasonNumber: season,
        episodeNumber: slot.number,
        episodeNumberEnd: slot.end,
        category: category,
        extraType: kind,
        title: title,
        overview: sameCategory ? source?.overview : null,
        stillPath: sameCategory ? source?.stillPath : null,
      );
      planned.add(created);
      return created;
    });
    occupied.add(result.id);
    return result;
  }

  static ExtraKind _resolveExtraKindForVariant(
    MediaVariant variant,
    Episode? sourceEp,
  ) {
    return sourceEp?.extraType ??
        CloudMediaClassifier.detectExtraKind(
          fileName: variant.fileName,
          relativePath: variant.relativePath,
        ) ??
        BdripParser.parseFileName(variant.fileName).extraType ??
        ExtraKind.sp;
  }
}
