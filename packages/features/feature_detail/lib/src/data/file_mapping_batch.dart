import 'package:engine_scraping/engine_scraping.dart';

import 'detail_edit_models.dart';

/// 先为所有可见选中行计算目标，整批校验通过后再修改草稿。
abstract final class FileMappingBatch {
  static void offset(List<EditableFileMappingRow> rows, int delta) {
    for (final row in rows) {
      final number = row.episodeNumber + delta;
      final end = row.episodeNumberEnd;
      if (number <= 0 || (end != null && end + delta <= number)) {
        throw const FormatException('调整后有集号超出范围，未更改所选文件');
      }
    }
    for (final row in rows) {
      row.episodeNumber += delta;
      if (row.episodeNumberEnd case final end?) {
        row.episodeNumberEnd = end + delta;
      }
      row.targetEpisodeId = null;
    }
  }

  /// 分类变化时从未占用的编号开始，切回原分类则还原原始分集。
  static void categorize(
    List<EditableFileMappingRow> selected,
    EpisodeCategory category, {
    required List<Episode> episodes,
    required List<EditableFileMappingRow> rows,
    required int mainSeason,
  }) {
    final change = selected.where((row) => row.category != category);
    final restore = change
        .where((row) => row.initialCategory == category)
        .toList();
    final extra = category == EpisodeCategory.extra;
    var next = 1;
    if (extra) {
      next = EditableFileMappingRow.nextSpecialNumber(episodes, rows);
    } else {
      for (final number in [
        for (final ep in episodes)
          if (ep.category == category && ep.seasonNumber == mainSeason)
            ep.lastEpisodeNumber ?? 0,
        for (final row in rows)
          if (row.category == category && row.seasonNumber == mainSeason)
            row.episodeNumberEnd ?? row.episodeNumber,
      ]) {
        if (number >= next) {
          next = number + 1;
          if (next < 1) throw const FormatException('正片集号已超出范围，请手动指定分集');
        }
      }
    }
    renumber(
      change.where((row) => row.initialCategory != category),
      season: extra ? 0 : mainSeason,
      start: next,
      category: category,
    );
    for (final row in restore) {
      row
        ..category = row.initialCategory
        ..seasonNumber = row.initialSeasonNumber
        ..episodeNumber = row.initialEpisodeNumber
        ..episodeNumberEnd = row.initialEpisodeNumberEnd
        ..extraType = row.initialExtraType
        ..isTmdbSpecial = row.initialIsTmdbSpecial
        ..targetEpisodeId = null;
    }
  }

  /// 顺延按逻辑分集占位，保留同一分集的多版本和区间跨度。
  static void renumber(
    Iterable<EditableFileMappingRow> selected, {
    required int season,
    required int start,
    EpisodeCategory category = EpisodeCategory.main,
  }) {
    if (season < 0 || start < 1) throw const FormatException('请输入有效的季号和正整数起始集');
    var next = start;
    final groups =
        <
          (String?, String?, EpisodeCategory, int, int, int?, ExtraKind),
          ({int first, int? end})
        >{};
    final planned = <EditableFileMappingRow, ({int first, int? end})>{};
    for (final row in selected) {
      final id = row.targetEpisodeId ?? row.variant.episodeId;
      final key = (
        id,
        id == null ? row.variant.id : null,
        row.category,
        row.seasonNumber,
        row.episodeNumber,
        row.episodeNumberEnd,
        row.extraType,
      );
      planned[row] = groups.putIfAbsent(key, () {
        final first = next;
        final oldEnd = row.episodeNumberEnd;
        final end = category == EpisodeCategory.main && oldEnd != null
            ? first + (oldEnd - row.episodeNumber)
            : null;
        if (first <= 0 || (end != null && end <= first)) {
          throw const FormatException('顺延后的集号超出范围，未更改所选文件');
        }
        next = (end ?? first) + 1;
        return (first: first, end: end);
      });
    }
    for (final entry in planned.entries) {
      final row = entry.key;
      row
        ..category = category
        ..seasonNumber = season
        ..episodeNumber = entry.value.first
        ..episodeNumberEnd = entry.value.end
        ..extraType = category == EpisodeCategory.extra
            ? ExtraKind.sp
            : row.initialExtraType
        ..isTmdbSpecial = false
        ..targetEpisodeId = null;
    }
  }
}
