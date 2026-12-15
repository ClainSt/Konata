import 'dart:io';

import 'package:feature_tracker_sync/feature_tracker_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

const _work = WorkRecord(id: WorkId.trusted('work'), title: '长篇剧集');

EpisodeRecord _local(int number) => EpisodeRecord(
  id: EpisodeId('local-$number'),
  workId: _work.id,
  seasonNumber: 1,
  episodeNumber: number,
);

BangumiRemoteEpisodeProgress _remote(
  int id,
  double ep,
  double sort, {
  int type = 0,
  bool watched = false,
}) => BangumiRemoteEpisodeProgress(
  episodeId: id,
  type: type,
  sort: sort,
  ep: ep,
  status: watched
      ? BangumiEpisodeWatchStatus.watched
      : BangumiEpisodeWatchStatus.unwatched,
);

void main() {
  const merged = EpisodeRecord(
    id: EpisodeId.trusted('merged'),
    workId: WorkId.trusted('work'),
    seasonNumber: 1,
    episodeNumber: 1,
    episodeNumberEnd: 2,
  );
  BangumiAlignedEpisodePlan planForRange(
    List<BangumiRemoteEpisodeProgress> remote, {
    bool complete = false,
    bool collection = false,
    List<EpisodeRecord> local = const [merged],
  }) => BangumiEpisodeAligner.buildPlan(
    work: _work,
    localEpisodes: local,
    completedLocalEpisodeIds: {
      if (complete)
        for (final ep in local) ep.id,
    },
    remoteEpisodes: remote,
    collectionWatched: collection,
    syncMode: BangumiSyncMode.autoCompleteAndPush,
  );
  test('合并集仅看第一话不能把整个本地文件标成已看', () {
    final plan = planForRange([
      _remote(101, 1, 1, watched: true),
      _remote(102, 2, 2),
    ]);
    expect(plan.localEpisodeIdsToPullWatched, isEmpty);
    expect(plan.allLocalCompletedAfterPull, isFalse);
  });
  test('合并集逐集看过后本地只记一次，若靠整部看过补齐仍保护断点', () {
    final direct = planForRange([
      _remote(101, 1, 1, watched: true),
      _remote(102, 2, 2, watched: true),
    ]);
    expect(direct.localEpisodeIdsToPullWatched, [merged.id]);
    expect(direct.inferredEpisodeIds, isEmpty);
    final inferred = planForRange([
      _remote(101, 1, 1, watched: true),
      _remote(102, 2, 2),
    ], collection: true);
    expect(inferred.localEpisodeIdsToPullWatched, [merged.id]);
    expect(inferred.inferredEpisodeIds, {merged.id});
    expect(inferred.episodeIdsToPushWatched, isEmpty);
  });
  test('合并集完播只推未看部分，多个版本和单集交叠不重复提交', () {
    final plan = planForRange([
      _remote(101, 1, 1, watched: true),
      _remote(102, 2, 2),
    ], complete: true);
    expect(plan.episodeIdsToPushWatched, [102]);
    expect(plan.allRemoteCompletedAfterPush, isTrue);
    final overlap = planForRange(
      [_remote(101, 1, 1), _remote(102, 2, 2)],
      complete: true,
      local: [merged, _local(1), _local(2)],
    );
    expect(overlap.episodeIdsToPushWatched, [101, 102]);
  });
  test('合并集远端缺号不做部分推送，不将一个远端编号同时算作范围两端', () {
    for (final remote in [
      [_remote(101, 1, 1), _remote(103, 3, 3)],
      [_remote(101, 1, 2)],
    ]) {
      final plan = planForRange(remote, complete: true);
      expect(plan.episodeIdsToPushWatched, isEmpty);
      expect(plan.matchedLocalEpisodes, isEmpty);
      expect(plan.allRemoteCompletedAfterPush, isFalse);
    }
  });
  test('本地同时有季内与总集号时，远端同一集不能回写或推送两次', () {
    final local = [_local(1), _local(13)];
    final pull = planForRange([
      _remote(101, 1, 13, watched: true),
    ], local: local);
    expect(pull.localEpisodeIdsToPullWatched, [local.first.id]);
    expect(pull.matchedLocalEpisodes, [local.first]);
    final push = BangumiEpisodeAligner.buildPlan(
      work: _work,
      localEpisodes: local,
      completedLocalEpisodeIds: {local.last.id},
      remoteEpisodes: [_remote(101, 1, 13)],
      syncMode: BangumiSyncMode.pushOnly,
    );
    expect(push.episodeIdsToPushWatched, isEmpty);
    expect(
      planForRange(
        [_remote(101, 1, 13)],
        local: [local.last],
        complete: true,
      ).episodeIdsToPushWatched,
      [101],
    );
  });
  test('跨季连续总号在本地完整覆盖时不能把本季首集错认成末集', () {
    final local = [for (var i = 13; i <= 25; i++) _local(i)];
    final remote = [
      for (var i = 1; i <= 13; i++)
        _remote(100 + i, i.toDouble(), i + 12.0, watched: i == 1),
    ];
    final plan = planForRange(remote, local: local);
    expect(plan.localEpisodeIdsToPullWatched, [local.first.id]);
    expect(plan.matchedLocalEpisodes, local);
  });
  test('半集两种编号都是小数时不按下标覆盖第二话', () {
    final local = [_local(1), _local(2)];
    final remote = [_remote(101, 1, 1), _remote(102, 1.5, 1.5, watched: true)];
    expect(
      planForRange(remote, local: local).localEpisodeIdsToPullWatched,
      isEmpty,
    );
    expect(BangumiEpisodeAligner.matchRemoteMainEpisode(remote, 2), isNull);
  });
  test('未编号剧集不按位置猜测，单部电影仍可使用第一集', () {
    const unnamed = EpisodeRecord(
      id: EpisodeId.trusted('no-number'),
      workId: WorkId.trusted('work'),
      seasonNumber: 1,
    );
    final remote = [_remote(101, 1, 1, watched: true)];
    expect(
      planForRange(remote, local: [unnamed]).localEpisodeIdsToPullWatched,
      isEmpty,
    );
    expect(
      BangumiEpisodeAligner.buildPlan(
        work: const WorkRecord(
          id: WorkId.trusted('work'),
          title: '电影',
          tmdbMediaType: TmdbMediaType.movie,
        ),
        localEpisodes: [unnamed],
        completedLocalEpisodeIds: {},
        remoteEpisodes: remote,
        syncMode: BangumiSyncMode.autoCompleteAndPush,
      ).localEpisodeIdsToPullWatched,
      [unnamed.id],
    );
  });
  test('同作品不同季都有第一话时按已绑定季对齐，未定季不跨季写入', () {
    final local = [
      _local(1),
      const EpisodeRecord(
        id: EpisodeId.trusted('s2'),
        workId: WorkId.trusted('work'),
        seasonNumber: 2,
        episodeNumber: 1,
      ),
    ];
    final remote = [_remote(101, 1, 1, watched: true)];
    expect(
      planForRange(remote, local: local).localEpisodeIdsToPullWatched,
      isEmpty,
    );
    final plan = BangumiEpisodeAligner.buildPlan(
      work: const WorkRecord(
        id: WorkId.trusted('work'),
        title: '第二季',
        matchedSeason: 2,
      ),
      localEpisodes: local,
      completedLocalEpisodeIds: {},
      remoteEpisodes: remote,
      syncMode: BangumiSyncMode.autoCompleteAndPush,
    );
    expect(plan.localEpisodeIdsToPullWatched, [local.last.id]);
  });
  test('远端正片缺第二集，不把第三集的看过状态同时写进两集，也不把第二集推给第三集', () {
    final remote = [_remote(101, 1, 1), _remote(103, 3, 3, watched: true)];
    final local = [_local(1), _local(2), _local(3)];
    final down = BangumiEpisodeAligner.buildPlan(
      work: _work,
      localEpisodes: local,
      completedLocalEpisodeIds: {},
      remoteEpisodes: remote,
      syncMode: BangumiSyncMode.autoCompleteAndPush,
    );
    expect(down.localEpisodeIdsToPullWatched, [local.last.id]);
    final up = BangumiEpisodeAligner.buildPlan(
      work: _work,
      localEpisodes: local,
      completedLocalEpisodeIds: {local[1].id},
      remoteEpisodes: [_remote(101, 1, 1), _remote(103, 3, 3)],
      syncMode: BangumiSyncMode.pushOnly,
    );
    expect(up.episodeIdsToPushWatched, isEmpty);
    expect(BangumiEpisodeAligner.matchRemoteMainEpisode(remote, 2), isNull);
  });

  test('缺少首集或中段集号时保留实际编号，不把后续正片前移', () {
    final remote = [_remote(102, 2, 2), _remote(103, 3, 3), _remote(105, 5, 5)];
    expect(BangumiEpisodeAligner.matchRemoteMainEpisode(remote, 1), isNull);
    expect(
      BangumiEpisodeAligner.matchRemoteMainEpisode(remote, 2)?.episodeId,
      102,
    );
    expect(BangumiEpisodeAligner.matchRemoteMainEpisode(remote, 4), isNull);
  });

  test('季度与总编号均无从判断时仍按原顺序对齐无编号的历史分集', () {
    final remote = [_remote(101, 0, 0), _remote(102, 0, 0)];
    expect(
      BangumiEpisodeAligner.matchRemoteMainEpisode(remote, 2)?.episodeId,
      102,
    );
  });

  test('整季从后续总集号起算且没有相对集号，仍能按分段顺序对齐', () {
    final remote = [_remote(114, 14, 14), _remote(113, 13, 13)];
    expect(
      BangumiEpisodeAligner.matchRemoteMainEpisode(remote, 1)?.episodeId,
      113,
    );
    expect(
      BangumiEpisodeAligner.matchRemoteMainEpisode(remote, 2)?.episodeId,
      114,
    );
    expect(
      BangumiEpisodeAligner.matchRemoteMainEpisode(remote, 13)?.episodeId,
      113,
    );
  });

  test('正片优先匹配季度编号，再看总序号，缺号按排序位置回退', () {
    final remote = [
      _remote(100, 1, 0, type: 1),
      _remote(101, 3, 1),
      _remote(102, 2.1, 2),
      _remote(103, 1.005, 3),
      _remote(104, 1, 8),
      _remote(105, 5.02, 9),
      for (var i = 6; i <= 60; i++) _remote(100 + i, i + 100.0, 10),
    ];
    final sorted = remote.where((r) => r.type == 0).toList()
      ..sort((a, b) => a.sort.compareTo(b.sort));
    final local = [for (var i = 1; i <= 61; i++) _local(i)];
    final expected = <int>[
      for (var i = 1; i <= local.length; i++)
        ?BangumiEpisodeAligner.matchRemoteMainEpisode(sorted, i)?.episodeId,
    ];
    expect(expected.take(5), [103, 102, 101, 104, 105]);
    final plan = BangumiEpisodeAligner.buildPlan(
      work: _work,
      localEpisodes: local,
      completedLocalEpisodeIds: local.map((e) => e.id).toSet(),
      remoteEpisodes: remote,
      syncMode: BangumiSyncMode.pushOnly,
    );
    // 多个本地编号可能指向同一远端剧集，实际写入必须去重且匹配数不能包含缺集。
    expect(plan.episodeIdsToPushWatched, [103, 102, 101, 104, 105, 106]);
    expect(plan.localEpisodeIdsToPullWatched, isEmpty);
    expect(plan.matchedLocalEpisodes.map((e) => e.episodeNumber), [
      1,
      2,
      3,
      8,
      9,
      10,
    ]);
  });

  for (final size in [12, 1000]) {
    test('双向对齐 $size 集时保持乱序输入、完播推送和回写顺序', () {
      final local = [for (var i = 1; i <= size; i++) _local(i)];
      final remote = [
        for (var i = size; i >= 1; i--)
          _remote(i + 1000, i.toDouble(), i + 10.0, watched: i.isEven),
      ];
      final done = {for (var i = 0; i < size; i += 2) local[i].id};
      final samples = <int>[];
      for (var i = 0; i <= 5; i++) {
        final timer = Stopwatch()..start();
        final plan = BangumiEpisodeAligner.buildPlan(
          work: _work,
          localEpisodes: local,
          completedLocalEpisodeIds: done,
          remoteEpisodes: remote,
          syncMode: BangumiSyncMode.autoCompleteAndPush,
        );
        if (i > 0) samples.add(timer.elapsedMicroseconds);
        expect(plan.episodeIdsToPushWatched, [
          for (var j = 1; j <= size; j += 2) j + 1000,
        ]);
        expect(plan.localEpisodeIdsToPullWatched, [
          for (var j = 1; j < size; j += 2) local[j].id,
        ]);
        expect(plan.allRemoteCompletedAfterPush, isTrue);
        expect(plan.allLocalCompletedAfterPull, isTrue);
        expect(remote.first.episodeId, size + 1000);
      }
      stdout.writeln('追番对齐 $size 集耗时（微秒）$samples');
    });
  }
}
