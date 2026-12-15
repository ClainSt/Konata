import 'dart:convert';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'bangumi_sync_models.dart';
import 'bangumi_tracker_provider.dart';

/// 收到完播事件时的作品和分集。等待其他网络任务不能改变本次操作的目标。
final class TrackerCompletion {
  const TrackerCompletion._(this.event, this.work, this.episode);

  final EpisodeCompletionChangedEvent event;
  final WorkRecord work;
  final EpisodeRecord episode;

  static TrackerCompletion? capture(
    KonataDatabaseBundle db,
    EpisodeCompletionChangedEvent event,
  ) {
    final work = db.library.works.findById(event.workId);
    final ep = db.library.episodes.findById(event.episodeId);
    if (work == null ||
        work.isDeleted ||
        ep == null ||
        ep.isDeleted ||
        ep.workId != work.id ||
        BangumiEpisodeAligner.resolveMainEpisodeNumberForPush(
              work: work,
              episode: ep,
            ) ==
            null) {
      return null;
    }
    return TrackerCompletion._(event, work, ep);
  }

  bool matches(WorkRecord current, EpisodeRecord? ep) =>
      current.matchedSeason == work.matchedSeason &&
      current.tmdbMediaType == work.tmdbMediaType &&
      ep != null &&
      ep.seasonNumber == episode.seasonNumber &&
      ep.episodeNumber == episode.episodeNumber &&
      ep.episodeNumberEnd == episode.episodeNumberEnd;
}

final class _WorkProgress {
  _WorkProgress(this.main, this.completed);
  final Map<EpisodeId, EpisodeRecord> main;
  final Set<EpisodeId> completed;
}

/// 连续标记整部作品时每部只查询一次正片与完播记录，按事件顺序处理重叠集号。
List<(TrackerSyncQueueItem, int?)> prepareTrackerCompletions({
  required KonataDatabaseBundle databases,
  required List<TrackerCompletion> events,
  required List<ProgressTrackerProvider> providers,
  required String? Function(String, WorkRecord) resolveSubject,
  required int nowMs,
  required int pausedAtMs,
  required bool Function(String) isPaused,
  required String? Function(String) authError,
}) {
  final works = databases.library.works.findByIds(
    events.map((c) => c.work.id).toSet(),
  );
  final progress = <WorkId, _WorkProgress>{};
  final items = <(TrackerSyncQueueItem, int?)>[];
  for (final entry in events) {
    final work = works[entry.work.id];
    if (work == null || work.isDeleted) continue;
    final state = progress.putIfAbsent(work.id, () {
      final main = {
        for (final ep in databases.library.episodes.listByWork(work.id))
          if (!ep.isDeleted &&
              ep.category == EpisodeCategory.main &&
              ep.seasonNumber > 0)
            ep.id: ep,
      };
      final done = databases.userState.playbackRecords.completedEpisodeIds(
        main.keys,
        workId: work.id,
      );
      return _WorkProgress(main, done);
    });
    final event = entry.event;
    if (!entry.matches(work, state.main[event.episodeId])) continue;
    // 当前事件可能早于落盘，其他集只依据持久化结果，避免重试旧事件时误升整部收藏状态。
    final completedCount =
        state.completed.length -
        (state.completed.contains(event.episodeId) ? 1 : 0) +
        (event.completed ? 1 : 0);
    final episode = entry.episode;
    final number = BangumiEpisodeAligner.resolveMainEpisodeNumberForPush(
      work: work,
      episode: episode,
    )!;
    final end = episode.episodeNumberEnd;
    final done = entry.event.completed;
    for (final provider in providers) {
      final id = provider.trackerId;
      final subject = resolveSubject(id, work);
      if (subject == null ||
          subject.isEmpty ||
          resolveSubject(id, entry.work) != subject) {
        continue;
      }
      final paused = isPaused(id);
      final bangumi = provider is BangumiTrackerProvider;
      final range = bangumi && end != null && end != number ? '-$end' : '';
      final item = TrackerSyncQueueItem(
        queueKey: '$id:$subject:s${episode.seasonNumber}:e$number$range',
        trackerId: id,
        externalSubjectId: subject,
        seasonNumber: episode.seasonNumber,
        episodeNumber: number,
        targetStatus: done
            ? BangumiEpisodeWatchStatus.watched.apiValue
            : BangumiEpisodeWatchStatus.unwatched.apiValue,
        payloadJson: jsonEncode({
          'workId': work.id.value,
          'workTitle': work.title,
          'episodeId': episode.id.value,
          'episodeNumberEnd': ?end,
          'completed': done,
          'localMainEpisodeCount': state.main.length,
          'localCompletedCount': completedCount,
        }),
        enqueuedAtMs: nowMs,
        nextRetryAtMs: paused ? pausedAtMs : 0,
        lastError: paused ? authError(id) : null,
      );
      items.add((
        item,
        bangumi && (end == null || end >= number) ? end ?? number : null,
      ));
    }
  }
  return items;
}
