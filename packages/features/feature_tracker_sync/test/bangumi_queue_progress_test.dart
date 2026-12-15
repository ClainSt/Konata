import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:feature_tracker_sync/src/data/bangumi_queue_progress.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_storage/konata_storage.dart';

TrackerSyncQueueItem _item(
  int first,
  int last,
  bool watched, {
  int season = 1,
  String subject = '101',
  int retry = 0,
}) => TrackerSyncQueueItem(
  queueKey: 'bangumi:$subject:s$season:e$first${last == first ? "" : "-$last"}',
  trackerId: 'bangumi',
  externalSubjectId: subject,
  seasonNumber: season,
  episodeNumber: first,
  targetStatus: watched ? 2 : 0,
  enqueuedAtMs: 1,
  retryCount: retry,
  nextRetryAtMs: retry == 0 ? 0 : 12000,
  lastError: retry == 0 ? null : '等待重试',
  payloadJson: jsonEncode({
    'completed': watched,
    'workId': 'w',
    'episodeId': 'e$first-$last',
    if (last != first) 'episodeNumberEnd': last,
  }),
);

Map<int, bool> _pending(KonataDatabaseBundle db) {
  final result = <int, bool>{};
  for (final item in db.userState.trackerSyncQueue.listForSubject(
    'bangumi',
    '101',
    1,
  )) {
    final data = decodeQueueMetadata(item.payloadJson)!;
    expect(validBangumiProgress(item, data), isTrue);
    final (start, last) = pendingBangumiRange(item.episodeNumber!, data)!;
    for (var n = start; n <= last; n++) {
      expect(result.containsKey(n), isFalse, reason: '第 $n 集存在多条待执行操作');
      result[n] = item.targetStatus == 2;
    }
  }
  return result;
}

void enqueueBangumiProgress(
  KonataDatabaseBundle db,
  TrackerSyncQueueItem item,
  int end,
) => enqueueTrackerProgressBatch(db, [(item, end)]);

void main() {
  test('离线交叉标记后重开磁盘库，保留其余集的原始绑定和重试时间，不影响其他条目和季', () async {
    final base = Directory('.dart_tool/tracker_queue_tests').absolute
      ..createSync(recursive: true);
    final root = base.createTempSync('case_');
    final paths = PortableStorageRootService(overrideRootPath: root.path);
    var db = await KonataDatabaseBundle.openFromStorageRoot(paths);
    addTearDown(() async {
      await db.close();
      root.deleteSync(recursive: true);
    });
    enqueueBangumiProgress(db, _item(1, 6, true, retry: 3), 6);
    enqueueBangumiProgress(db, _item(1, 6, false, season: 2), 6);
    enqueueBangumiProgress(db, _item(1, 6, false, subject: '102'), 6);
    enqueueBangumiProgress(db, _item(2, 4, false), 4);
    enqueueBangumiProgress(db, _item(3, 3, true), 3);
    await db.close();
    db = await KonataDatabaseBundle.openFromStorageRoot(paths);
    expect(_pending(db), {
      1: true,
      2: false,
      3: true,
      4: false,
      5: true,
      6: true,
    });
    final queue = db.userState.trackerSyncQueue;
    for (final item
        in queue
            .listForSubject('bangumi', '101', 1)
            .where((it) => it.retryCount > 0)) {
      expect(item.retryCount, 3);
      expect(item.nextRetryAtMs, 12000);
      expect(item.lastError, '等待重试');
      final data = decodeQueueMetadata(item.payloadJson)!;
      expect(data['episodeId'], 'e1-6');
      expect(data['episodeNumberEnd'], 6);
    }
    expect(
      queue
          .listForSubject('bangumi', '101', 1)
          .where((it) => it.retryCount > 0),
      hasLength(2),
    );
    expect(queue.listForSubject('bangumi', '101', 2).single.targetStatus, 0);
    expect(queue.listForSubject('bangumi', '102', 1).single.targetStatus, 0);
  });

  test('同一毫秒 300 次区间覆盖的结果与逐集最后操作相同', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final random = Random(1601);
    final expected = <int, bool>{};
    for (var round = 0; round < 300; round++) {
      final first = 1 + random.nextInt(30);
      final last = first + random.nextInt(9);
      final status = random.nextBool();
      enqueueBangumiProgress(db, _item(first, last, status), last);
      for (var i = first; i <= last; i++) {
        expected[i] = status;
      }
      expect(_pending(db), expected, reason: '第 $round 次操作 $first–$last');
    }
  });

  test('新操作写入失败时，撤销本次对旧包的分割', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    enqueueBangumiProgress(db, _item(1, 3, true), 3);
    db.userState.engine.execute(
      "CREATE TRIGGER abort_new BEFORE INSERT ON tracker_sync_queue WHEN NEW.target_status=0 BEGIN SELECT RAISE(ABORT,'模拟写入失败'); END;",
    );
    expect(
      () => enqueueBangumiProgress(db, _item(2, 2, false), 2),
      throwsA(anything),
    );
    expect(
      db.userState.trackerSyncQueue
          .listForSubject('bangumi', '101', 1)
          .single
          .queueKey,
      'bangumi:101:s1:e1-3',
    );
    expect(_pending(db), {1: true, 2: true, 3: true});
  });
}
