import 'package:engine_scraping/engine_scraping.dart';

import 'detail_edit_models.dart';

/// 在同一份快照上准备分集归属，和其他编辑一起提交。
abstract final class DetailManualEdits {
  /// 允许后台补评分、剧照或简介。文件身份、季号及区间变化时不能继续套用旧映射。
  static bool sameMapping(Episode? before, Episode? now) =>
      before != null &&
      now != null &&
      before.id == now.id &&
      before.workId == now.workId &&
      before.category == now.category &&
      before.extraType == now.extraType &&
      before.seasonNumber == now.seasonNumber &&
      before.episodeNumber == now.episodeNumber &&
      before.episodeNumberEnd == now.episodeNumberEnd;

  /// 只核对用户依赖的身份和字段，未编辑的图片与评分从最新作品保留。
  static void checkWork(
    Work? before,
    Work now, {
    bool metadata = false,
    bool series = false,
  }) {
    if (before == null ||
        before.id != now.id ||
        before.tmdbId != now.tmdbId ||
        before.tmdbMediaType != now.tmdbMediaType ||
        before.bangumiId != now.bangumiId ||
        before.matchedSeason != now.matchedSeason ||
        (series && before.seriesId != now.seriesId) ||
        (metadata &&
            (before.title != now.title ||
                before.originalTitle != now.originalTitle ||
                before.year != now.year ||
                before.overview != now.overview ||
                before.metadataLocked != now.metadataLocked))) {
      throw StateError('作品信息或绑定已更改，请重新打开编辑窗口');
    }
  }

  /// 优先核对用户点选的目标身份，按编号修改时只复用完整区间一致的唯一分集。
  static Future<bool> planMappings({
    required ManualLibraryEdit plan,
    required LibraryRepository repository,
    required String workId,
    required List<EpisodeFileMappingEdit> mappings,
    required WorkEditSnapshot? expected,
  }) async {
    if (mappings.isEmpty) return false;
    final episodes = await repository.getEpisodesByWork(workId);
    final byId = {for (final ep in episodes) ep.id: ep};
    final variants = {
      for (final v in await repository.getVariantsByIds([
        for (final edit in mappings) edit.variantId,
      ]))
        v.id: v,
    };
    final reserved = byId.keys.toSet();
    final byNumber = <String, List<Episode>>{};
    String keyOf(
      EpisodeCategory category,
      int season,
      int? number,
      int? end,
      ExtraKind? kind,
    ) {
      final suffix = end == null ? '' : '-$end';
      final extra = category == EpisodeCategory.extra
          ? (kind ?? ExtraKind.sp).name
          : '';
      return '${category.name}:$season:$number$suffix:$extra';
    }

    String identity(Episode ep) => keyOf(
      ep.category,
      ep.seasonNumber,
      ep.episodeNumber,
      ep.episodeNumberEnd,
      ep.extraType,
    );
    for (final ep in episodes) {
      (byNumber[identity(ep)] ??= []).add(ep);
    }
    final hasSeasonZero = episodes.any(
      (ep) => ep.category == EpisodeCategory.main && ep.seasonNumber == 0,
    );
    final seen = <String>{};
    final newEpisodes = <String, Episode>{};
    var anyLocked = false;
    for (final edit in mappings) {
      if (!seen.add(edit.variantId)) throw StateError('同一文件不能同时设置多个分集映射');
      final variant = variants[edit.variantId];
      if (variant == null ||
          variant.assetKind != AssetKind.video ||
          variant.workId != workId) {
        throw StateError('视频文件已删除或移至其他作品，请重新打开编辑窗口');
      }
      final previous = byId[variant.episodeId];
      if (expected != null &&
          (!variant.hasSameScanIdentity(expected.variants[variant.id]) ||
              (variant.episodeId != null &&
                  !sameMapping(
                    expected.episodes[variant.episodeId],
                    previous,
                  )))) {
        throw StateError('原视频文件或对应分集已更改，请重新打开编辑窗口');
      }
      final extra = edit.category == EpisodeCategory.extra;
      final season = extra ? 0 : edit.seasonNumber;
      final number = edit.episodeNumber;
      final kind = extra ? (edit.extraType ?? ExtraKind.sp) : null;
      final end =
          edit.target == null &&
              previous?.isEpisodeRange == true &&
              previous!.category == edit.category &&
              previous.seasonNumber == season &&
              previous.episodeNumber == number
          ? previous.episodeNumberEnd
          : edit.target?.end;
      if (number < 1 ||
          (!extra && (season < 0 || (season == 0 && !hasSeasonZero))) ||
          (end != null && (extra || end <= number))) {
        throw StateError('请填写有效的季号和集号区间');
      }
      final key = keyOf(edit.category, season, number, end, kind);
      final matches = byNumber[key] ??= [];
      final id = edit.target?.id;
      Episode target;
      if (id != null) {
        final chosen = byId[id];
        if (chosen == null || identity(chosen) != key) {
          throw StateError('选中的目标分集已更改，请重新打开编辑窗口');
        }
        target = chosen;
      } else if (previous != null && identity(previous) == key) {
        target = previous;
      } else if (matches.length > 1) {
        throw StateError('目标分集存在多条同号记录，请先核对集号或特典分类');
      } else if (matches.isNotEmpty) {
        target = matches.single;
      } else {
        target = Episode(
          id: ScrapeWorkPersister.reserveEpisodeId(reserved, '$workId::$key'),
          workId: workId,
          seasonNumber: season,
          episodeNumber: number,
          episodeNumberEnd: end,
          category: edit.category,
          extraType: kind,
          title: extra
              ? '${kind!.name.toUpperCase()} ${number.toString().padLeft(2, '0')}'
              : end == null
              ? '第 $number 话'
              : '第 $number–$end 话',
        );
        newEpisodes[target.id] = target;
        matches.add(target);
      }
      if (expected != null &&
          !newEpisodes.containsKey(target.id) &&
          !sameMapping(expected.episodes[target.id], target)) {
        throw StateError('目标分集已更改，请重新打开编辑窗口');
      }
      final changed = target.id != variant.episodeId;
      final locked = edit.lockMapping || changed || variant.mappingLocked;
      anyLocked |= locked;
      if (changed || locked != variant.mappingLocked) {
        plan.assign(
          variant,
          variant.copyWith(episodeId: target.id, mappingLocked: locked),
        );
      }
    }
    if (newEpisodes.isNotEmpty) {
      if ((await repository.getEpisodesByIds(
        newEpisodes.keys.toList(),
      )).isNotEmpty) {
        throw StateError('目标分集编号已被占用，请重新核对映射');
      }
      plan.episodes.addAll(newEpisodes);
    }
    return anyLocked;
  }
}
