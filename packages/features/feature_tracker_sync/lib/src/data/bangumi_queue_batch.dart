import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'bangumi_sync_models.dart';
import 'bangumi_tracker_provider.dart';

/// 发送离线追番进度。未发送或已被新操作替换的项不应被旧请求移除或消耗重试次数。
Future<List<TrackerSyncResult?>> pushBangumiQueueBatch({
  required KonataDatabaseBundle databases,
  required BangumiTrackerProvider provider,
  required List<TrackerSyncQueueItem> items,
  required Map<String, TrackerProgressPayload> payloads,
  required int snapshotRevision,
  required bool Function() canContinue,
  required String? Function(String trackerId, WorkRecord work) resolveSubject,
}) async {
  final results = List<TrackerSyncResult?>.filled(items.length, null);
  final pending = List<int>.generate(items.length, (i) => i);
  final library = databases.library;
  final user = databases.userState;
  final bindings = <int, (WorkId, EpisodeId)>{};
  const changed = TrackerSyncResult.failed(
    errorMessage: '作品绑定或分集信息已变更，已暂停旧进度推送',
    retryable: false,
  );
  for (final i in pending) {
    final payload = payloads[items[i].queueKey];
    if (payload == null) {
      results[i] = const TrackerSyncResult.failed(
        errorMessage: '补推记录不完整或状态冲突，已暂停推送',
        retryable: false,
      );
      continue;
    }
    final meta = payload.extraMetadata;
    final work = meta['workId'];
    final episode = meta['episodeId'];
    // 旧版仅存平台条目和集号，继续使用原有账号隔离规则。
    if (work == null && episode == null) continue;
    if (work is! String ||
        work.trim().isEmpty ||
        episode is! String ||
        episode.trim().isEmpty) {
      results[i] = changed;
      continue;
    }
    bindings[i] = (WorkId.trusted(work), EpisodeId.trusted(episode));
  }

  pending.removeWhere((i) => results[i] != null);
  var userRevision = snapshotRevision;
  var libraryRevision = -1;
  final localByWork = <String, BangumiLocalEpisodes>{};
  bool stillCurrent() {
    if (!canContinue()) return false;
    final priorCount = pending.length;
    if (userRevision != user.engine.changeBus.revision) {
      userRevision = user.engine.changeBus.revision;
      pending.removeWhere((i) => !user.trackerSyncQueue.isCurrent(items[i]));
    }
    if (bindings.isNotEmpty &&
        libraryRevision != library.engine.changeBus.revision) {
      libraryRevision = library.engine.changeBus.revision;
      final works = library.works.findByIds(
        bindings.values.map((b) => b.$1).toSet(),
      );
      // 必须结合整部作品的编号判定分季与总号，不能只看本次离线队列中的单集。
      localByWork.clear();
      for (final work in works.values) {
        if (!work.isDeleted) {
          localByWork[work.id.value] = BangumiLocalEpisodes(
            work,
            library.episodes.listByWork(work.id),
          );
        }
      }
      final episodes = {
        for (final local in localByWork.values)
          for (final episode in local.main) episode.id: episode,
      };
      pending.removeWhere((i) {
        final binding = bindings[i];
        if (binding == null) return false;
        final work = works[binding.$1];
        final episode = episodes[binding.$2];
        final item = items[i];
        if (work != null &&
            !work.isDeleted &&
            episode != null &&
            !episode.isDeleted &&
            episode.workId == work.id &&
            episode.seasonNumber == item.seasonNumber &&
            episode.episodeNumberEnd ==
                payloads[item.queueKey]!.extraMetadata['episodeNumberEnd'] &&
            resolveSubject(item.trackerId, work) == item.externalSubjectId &&
            BangumiEpisodeAligner.resolveMainEpisodeNumberForPush(
                  work: work,
                  episode: episode,
                ) ==
                item.episodeNumber) {
          return false;
        }
        results[i] = changed;
        return true;
      });
    }
    return pending.length == priorCount;
  }

  stillCurrent();
  while (pending.isNotEmpty) {
    if (!canContinue()) throw const BangumiPushInterrupted();
    final selected = List.of(pending);
    try {
      final response = await provider.pushBatch(
        [for (final i in selected) payloads[items[i].queueKey]!],
        canContinue: stillCurrent,
        isStillComplete: (local) =>
            user.playbackRecords
                .completedEpisodeIds(
                  local.main.map((e) => e.id),
                  workId: local.work.id,
                )
                .length ==
            local.main.length,
        localByWork: localByWork,
      );
      for (var i = 0; i < selected.length; i++) {
        results[selected[i]] = response[i];
      }
      break;
    } on BangumiPushInterrupted {
      // 仅当剔除了旧任务才重试余下条目，开关关闭或会话结束时保留队列。
      if (pending.length >= selected.length || !canContinue()) rethrow;
    }
  }
  return results;
}
