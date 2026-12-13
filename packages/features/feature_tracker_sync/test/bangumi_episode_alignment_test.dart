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
    expect(plan.episodeIdsToPushWatched, expected);
    expect(plan.localEpisodeIdsToPullWatched, isEmpty);
    expect(plan.matchedLocalEpisodes, local);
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
