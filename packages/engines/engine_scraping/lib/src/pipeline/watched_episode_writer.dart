import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import '../models/episode.dart';
import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/playback_record.dart';
import 'library_repository.dart';

/// 根据写入时的有效分集和文件选择实际版本，单集与整部标记共享相同的断点保护规则。
List<EpisodeWatchResult> prepareWatchedEpisodes({
  required WorkRecord work,
  required List<Episode> episodes,
  required List<MediaVariant> variants,
  required Map<String, MediaSource> sources,
  required List<PlaybackRecord> history,
  required PlaybackRecordDao records,
  required int nowMs,
  String? episodeId,
  EpisodeWatchTarget? expected,
}) {
  final targets = {
    for (final ep in episodes)
      if (episodeId == null
          ? ep.category == EpisodeCategory.main
          : ep.id == episodeId)
        ep.id: ep,
  };
  if (episodeId != null && targets.isEmpty) throw StateError('分集已不存在');
  final videos = <String, Map<String, MediaVariant>>{};
  for (final v in variants) {
    final key = v.episodeId;
    if (v.assetKind == AssetKind.video &&
        key != null &&
        targets.containsKey(key) &&
        sources.containsKey(v.sourceId)) {
      (videos[key] ??= {})[v.id] = v;
    }
  }
  if (expected != null) {
    final current = targets[episodeId];
    if (current == null ||
        !_matches(
          expected,
          work,
          current,
          videos[episodeId] ?? const {},
          sources,
        )) {
      throw StateError('分集或文件已变更，请刷新后重试');
    }
  }
  if (episodeId != null && videos.isEmpty) throw StateError('分集没有可用视频文件');
  final latest = <String, PlaybackRecord>{};
  final playable = <String, PlaybackRecord>{};
  for (final row in history) {
    if (!row.isAudioRecord && videos.containsKey(row.episodeId)) {
      latest.putIfAbsent(row.episodeId, () => row);
      if (videos[row.episodeId]!.containsKey(row.variantId)) {
        playable.putIfAbsent(row.episodeId, () => row);
      }
    }
  }
  // 批量预分配时同一事务中的新主键尚未入表，也必须参与冲突判断。
  final reserved = <String>{};
  String freshId(String ep) {
    final base = '${work.id.value}::$ep';
    for (var n = 0; ; n++) {
      final candidate = records.availableRecordId(
        n == 0 ? base : '$base~$n',
        workId: work.id,
        episodeId: EpisodeId.trusted(ep),
      );
      if (reserved.add(candidate)) return candidate;
    }
  }

  final result = <EpisodeWatchResult>[];
  for (final entry in videos.entries) {
    final ep = targets[entry.key]!;
    final prior = latest[ep.id];
    if (prior != null && prior.isCompleted) {
      result.add((record: prior, changed: false));
      continue;
    }
    final files = entry.value;
    final matching = playable[ep.id];
    final variant = files[matching?.variantId] ?? files.values.first;
    final id = matching?.id ?? freshId(ep.id);
    final row = PlaybackRecord(
      id: id,
      workId: work.id.value,
      episodeId: ep.id,
      variantId: variant.id,
      seasonNumber: ep.seasonNumber,
      episodeNumber: ep.episodeNumber,
      episodeTitle: ep.title ?? '第 ${ep.episodeNumber ?? 1} 话',
      sourceType: sources[variant.sourceId]!.kind,
      playedAt: DateTime.fromMillisecondsSinceEpoch(nowMs),
      positionSeconds: matching?.positionSeconds ?? 0,
      durationSeconds: matching?.durationSeconds ?? 0,
      isCompleted: true,
    );
    result.add((record: row, changed: true));
  }
  return result;
}

bool _matches(
  EpisodeWatchTarget expected,
  WorkRecord work,
  Episode ep,
  Map<String, MediaVariant> videos,
  Map<String, MediaSource> sources,
) {
  final owner = expected.work;
  if (owner != null &&
      (owner.id != work.id.value ||
          owner.bangumiId != work.bangumiId ||
          owner.tmdbId != work.tmdbId ||
          owner.tmdbMediaType != work.tmdbMediaType ||
          owner.matchedSeason != work.matchedSeason)) {
    return false;
  }
  final seen = expected.episode;
  if (seen.workId != ep.workId ||
      seen.id != ep.id ||
      seen.seasonNumber != ep.seasonNumber ||
      seen.episodeNumber != ep.episodeNumber ||
      seen.episodeNumberEnd != ep.episodeNumberEnd ||
      seen.category != ep.category ||
      seen.extraType != ep.extraType) {
    return false;
  }
  final prior = expected.variants;
  if (prior == null) return true;
  final files = prior.where((v) => v.assetKind == AssetKind.video);
  if (files.length != videos.length) return false;
  for (final old in files) {
    final current = videos[old.id];
    if (current == null || !current.hasSamePhysicalFile(old)) return false;
    if (expected.sources != null &&
        !sources[current.sourceId]!.hasSameConnection(
          expected.sources![old.sourceId],
        )) {
      return false;
    }
  }
  return true;
}
