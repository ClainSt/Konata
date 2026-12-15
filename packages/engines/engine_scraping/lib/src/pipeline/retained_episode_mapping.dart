import 'package:konata_contracts/konata_contracts.dart';

import '../matching/directory_grouper.dart';
import '../matching/episode_remapper.dart';
import '../models/episode.dart';
import '../models/media_variant.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';
import '../scraping/cloud_media_file_classifier.dart';

/// 将同一文件已经核实的季内集号关联回绝对集号，只复用实际见过的槽位，不推断新集。
({EpisodeRemapPlan plan, Set<int> titled})? retainedEpisodeMapping({
  required Work work,
  required GroupedWorkFolder folder,
  required List<Episode> episodes,
  required List<MediaVariant> variants,
}) {
  final season = work.matchedSeason;
  if (season == null ||
      season < 1 ||
      work.tmdbId == null ||
      work.tmdbMediaType != TmdbMediaType.tv ||
      folder.slotAssignmentsByPath.isEmpty ||
      episodes.isEmpty ||
      variants.isEmpty ||
      (season == 1 && !episodes.any((ep) => ep.seasonNumber > 1))) {
    return null;
  }
  final previous = {for (final ep in episodes) ep.id: ep};
  final byPath = {
    for (final file in variants) (file.sourceId, file.relativePath): file,
  };
  final slots = <String, ({int seasonNumber, int episodeNumber})>{};
  final titled = <int>{};
  final offsets = <int, int>{};
  for (final file in folder.variants) {
    if (file.assetKind != AssetKind.video) continue;
    final slot = folder.slotAssignmentsByPath[file.relativePath];
    final raw = slot?.episodeNumber;
    if (slot == null ||
        raw == null ||
        raw <= 1 ||
        slot.category != EpisodeCategory.main ||
        slot.fractionalLabel != null) {
      continue;
    }
    final known = byPath[(file.sourceId, file.relativePath)];
    if (known == null ||
        known.mappingLocked ||
        !known.hasSamePhysicalFile(file)) {
      continue;
    }
    final ep = previous[known.episodeId];
    final number = ep?.episodeNumber;
    if (ep == null ||
        number == null ||
        number < 1 ||
        raw <= number ||
        ep.seasonNumber <= 1 ||
        (season != 1 && ep.seasonNumber != season) ||
        ep.category != EpisodeCategory.main ||
        ep.extraType != null) {
      continue;
    }
    final width = (slot.episodeEnd ?? raw) - raw;
    if (width < 0 ||
        width >= CloudMediaFileClassifier.maxEpisodeRangeSpan ||
        width != ep.lastEpisodeNumber! - number) {
      continue;
    }
    // 编号偏移不一致时重新读取季表，防止将手动选择或穿插的特别篇扩展到整季。
    final offset = offsets.putIfAbsent(ep.seasonNumber, () => raw - number);
    if (offset != raw - number) return null;
    final complete =
        (ep.title?.trim().isNotEmpty ?? false) &&
        !EpisodeTitleFormatter.isGenericEpisodePlaceholder(ep.title!);
    for (var delta = 0; delta <= width; delta++) {
      final key = '$season:${raw + delta}';
      final expected = (
        seasonNumber: ep.seasonNumber,
        episodeNumber: number + delta,
      );
      if (slots.putIfAbsent(key, () => expected) != expected) return null;
      if (complete) titled.add(raw + delta);
    }
  }
  if (slots.isEmpty) return null;
  return (
    plan: EpisodeRemapPlan(
      remappedSlots: slots,
      referencedSeasons: {season, ...offsets.keys},
    ),
    titled: titled,
  );
}

/// 只有从第一季到目标季都能确认集数时，才以新算出的累计偏移量覆盖已经对齐的文件。
EpisodeRemapPlan? reconcileSeasonMapping(
  EpisodeRemapPlan? fresh,
  EpisodeRemapPlan? retained,
  List<TmdbSeasonSummary> seasons,
) {
  if (retained == null) return fresh;
  if (fresh == null) return retained;
  final known = {
    for (final item in seasons)
      if (item.episodeCount > 0) item.seasonNumber,
  };
  var through = 0;
  while (known.contains(through + 1)) {
    through++;
  }
  final keep = {
    for (final entry in retained.remappedSlots.entries)
      if (entry.value.seasonNumber > through) entry.key: entry.value,
  };
  if (keep.isEmpty) return fresh;
  return EpisodeRemapPlan(
    remappedSlots: {...fresh.remappedSlots, ...keep},
    referencedSeasons: {
      ...fresh.referencedSeasons,
      ...retained.referencedSeasons,
    },
    specialSlots: {...fresh.specialSlots}
      ..removeWhere((key, _) => keep.containsKey(key)),
    metadataOverrides: {...fresh.metadataOverrides}
      ..removeWhere((key, _) => keep.containsKey(key)),
    hasInterspersedSpecialCandidate: fresh.hasInterspersedSpecialCandidate,
  );
}
