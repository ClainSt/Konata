import 'dart:convert';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'bangumi_sync_models.dart';

/// 只有旧版空对象可以回退到单集字段，损坏或互相矛盾的追番记录不得拼凑后发出。
Map<String, Object?>? decodeQueueMetadata(String payload) {
  try {
    final data = jsonDecode(payload);
    return data is Map<String, Object?> ? data : null;
  } on FormatException {
    return null;
  }
}

bool validBangumiProgress(TrackerSyncQueueItem item, Map<String, Object?> meta) {
  final n = item.episodeNumber;
  if (item.seasonNumber <= 0 || n == null || pendingBangumiRange(n, meta) == null) {
    return false;
  }
  final watched = item.targetStatus == BangumiEpisodeWatchStatus.watched.apiValue;
  if (!watched && item.targetStatus != BangumiEpisodeWatchStatus.unwatched.apiValue) {
    return false;
  }
  if (meta.containsKey('completed') && meta['completed'] != watched) {
    return false;
  }
  if (meta.containsKey('episodeNumberEnd') && (meta['workId'] == null || meta['episodeId'] == null)) {
    return false;
  }
  return true;
}

/// 原集号用于复核本地绑定，发送区间只包含尚未被后续操作替换的正片。
(int, int)? pendingBangumiRange(int first, Map<String, Object?> meta) {
  if (meta.containsKey('episodeNumberEnd') && meta['episodeNumberEnd'] is! int) {
    return null;
  }
  if (meta.containsKey('pendingFirst') || meta.containsKey('pendingLast')) {
    if (meta['pendingFirst'] is! int || meta['pendingLast'] is! int || meta['episodeNumberEnd'] is! int) {
      return null;
    }
  }
  final end = meta['episodeNumberEnd'] ?? first;
  final start = meta['pendingFirst'] ?? first;
  final last = meta['pendingLast'] ?? end;
  if (first <= 0 || end is! int || start is! int || last is! int || start < first || last < start || last > end) {
    return null;
  }
  return (start, last);
}

/// 批量标记只提交一次。标准单集可直接按唯一键替换，有合并集时逐条保留尚未覆盖的范围。
void enqueueTrackerProgressBatch(
  KonataDatabaseBundle databases,
  List<(TrackerSyncQueueItem, int?)> items, {
  bool discardOppositeOnly = false,
}) {
  final user = databases.userState;
  final queue = user.trackerSyncQueue;
  final groups = <(String, String, int), List<(TrackerSyncQueueItem, int?)>>{};
  for (final pair in items) {
    final item = pair.$1;
    (groups[(item.trackerId, item.externalSubjectId, item.seasonNumber)] ??= []).add(pair);
  }
  user.engine.runTransaction((tx) {
    for (final group in groups.entries) {
      final (tracker, subject, season) = group.key;
      final singles = group.value.every((pair) => pair.$2 != null && pair.$1.episodeNumber == pair.$2);
      final previous = singles ? queue.listForSubject(tracker, subject, season) : const <TrackerSyncQueueItem>[];
      final direct =
          singles &&
          previous.every((old) {
            final meta = decodeQueueMetadata(old.payloadJson);
            return old.queueKey == '$tracker:$subject:s$season:e${old.episodeNumber}' &&
                meta != null &&
                !meta.containsKey('episodeNumberEnd') &&
                !meta.containsKey('pendingFirst') &&
                !meta.containsKey('pendingLast');
          });
      if (discardOppositeOnly && direct) {
        final pending = {for (final old in previous) old.queueKey: old.targetStatus};
        for (final (item, _) in group.value) {
          final status = pending[item.queueKey];
          if (status == null || status == item.targetStatus) continue;
          queue.removeInTx(tx, item.queueKey);
          pending.remove(item.queueKey);
        }
        continue;
      }
      for (final (item, last) in group.value) {
        if (direct || last == null) {
          if (!discardOppositeOnly) queue.enqueueInTx(tx, item);
        } else {
          _replaceOverlappingProgress(queue, tx, item, last, discardOppositeOnly: discardOppositeOnly);
        }
      }
    }
  });
}

/// 同一季内按集覆盖待推状态。旧包可能正在退避，必须在加入新操作的同一事务内保留其余集。
void _replaceOverlappingProgress(
  TrackerSyncQueueDao queue,
  SqliteTransaction tx,
  TrackerSyncQueueItem item,
  int last, {
  required bool discardOppositeOnly,
}) {
  final first = item.episodeNumber!;
  for (final old in queue.listForSubject(item.trackerId, item.externalSubjectId, item.seasonNumber)) {
    if (discardOppositeOnly && old.targetStatus == item.targetStatus) continue;
    final start = old.episodeNumber;
    if (start == null || start > last) continue;
    final meta = decodeQueueMetadata(old.payloadJson);
    if (meta == null) continue;
    final range = pendingBangumiRange(start, meta);
    if (range == null || range.$1 > last || range.$2 < first) continue;
    queue.removeInTx(tx, old.queueKey);
    void retain(int from, int to) {
      final key = '${old.trackerId}:${old.externalSubjectId}:s${old.seasonNumber}:e$start-${meta["episodeNumberEnd"]}';
      queue.enqueueInTx(
        tx,
        TrackerSyncQueueItem(
          queueKey: '$key:r$from-$to',
          trackerId: old.trackerId,
          externalSubjectId: old.externalSubjectId,
          seasonNumber: old.seasonNumber,
          episodeNumber: start,
          targetStatus: old.targetStatus,
          payloadJson: jsonEncode({...meta, 'pendingFirst': from, 'pendingLast': to}),
          enqueuedAtMs: old.enqueuedAtMs,
          retryCount: old.retryCount,
          lastError: old.lastError,
          nextRetryAtMs: old.nextRetryAtMs,
        ),
      );
    }

    if (range.$1 < first) retain(range.$1, first - 1);
    if (range.$2 > last) retain(last + 1, range.$2);
  }
  if (!discardOppositeOnly) queue.enqueueInTx(tx, item);
}

/// 本轮补推可能刚成功，读取到的远端快照仍可能是旧值。只保护同一绑定下尚在本轮的撤销范围。
Set<EpisodeId> pendingBangumiCancellations(
  WorkRecord work,
  List<EpisodeRecord> episodes,
  List<TrackerSyncQueueItem> pending,
) {
  if (pending.isEmpty) return const {};
  final local = BangumiLocalEpisodes(work, episodes).main;
  final byId = {for (final ep in local) ep.id.value: ep};
  final skip = <EpisodeId>{};
  for (final item in pending) {
    final meta = decodeQueueMetadata(item.payloadJson);
    if (meta == null || !validBangumiProgress(item, meta)) continue;
    if (meta['workId'] != null || meta['episodeId'] != null) {
      final source = byId[meta['episodeId']];
      if (meta['workId'] != work.id.value ||
          source == null ||
          source.seasonNumber != item.seasonNumber ||
          source.episodeNumberEnd != meta['episodeNumberEnd'] ||
          BangumiEpisodeAligner.resolveMainEpisodeNumberForPush(work: work, episode: source) != item.episodeNumber) {
        continue;
      }
    }
    final (first, last) = pendingBangumiRange(item.episodeNumber!, meta)!;
    for (final ep in local) {
      if (ep.seasonNumber != item.seasonNumber) continue;
      final start = BangumiEpisodeAligner.resolveMainEpisodeNumberForPush(work: work, episode: ep);
      if (start != null && start <= last && (ep.episodeNumberEnd ?? start) >= first) {
        skip.add(ep.id);
      }
    }
  }
  return skip;
}
