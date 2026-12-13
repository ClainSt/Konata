import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  final now = DateTime(2026, 12, 13);
  const source = SourceId.trusted('sample');

  test('候选按近期、年份、去重视频集数和主键排序，保留原始资源归属规则', () async {
    final (:bundle, :repository) = openTestScrapeDatabase();
    final library = bundle.library;
    library.mediaSources.upsert(
      const MediaSourceRecord(
        id: source,
        label: '测试',
        kind: MediaSourceKind.local,
        location: 'D:/测试',
      ),
    );
    void seed(
      String id,
      int episodes, {
      int year = 2000,
      bool movie = false,
      bool deleted = false,
      AssetKind kind = AssetKind.video,
    }) {
      final work = WorkId(id);
      library.works.upsert(
        WorkRecord(
          id: work,
          title: id,
          year: year,
          tmdbMediaType: movie ? TmdbMediaType.movie : null,
          deletedAtMs: deleted ? 2 : null,
        ),
      );
      for (var i = 0; i < episodes; i++) {
        final episode = EpisodeId('$id-$i');
        library.episodes.upsert(
          EpisodeRecord(
            id: episode,
            workId: work,
            seasonNumber: i,
            episodeNumber: i,
            category: i == 0 ? EpisodeCategory.extra : EpisodeCategory.main,
          ),
        );
        for (var j = 0; j < 2; j++) {
          final path = '$id-$i-$j';
          library.mediaVariants.upsert(
            MediaVariantRecord(
              id: VariantId(path),
              sourceId: source,
              workId: work,
              episodeId: episode,
              relativePath: path,
              fileName: path,
              fileSize: 4,
              assetKind: kind,
              deletedAtMs: id == 'eleven' && i == 11 ? 1 : null,
            ),
          );
        }
      }
    }

    seed('played-movie', 0, movie: true);
    seed('expired-movie', 0, year: 2026, movie: true);
    seed('deleted', 0, year: 2026, deleted: true);
    seed('edge', 0);
    seed('no-video', 0, year: 2026);
    seed('recent', 12, year: 2026);
    seed('one-b', 1, year: 2025);
    seed('one-a', 1, year: 2025);
    seed('full', 12);
    seed('eleven', 12);
    seed('legacy', 1);
    seed('cd', 1, kind: AssetKind.cdAlbum);
    seed('scan', 1, kind: AssetKind.scanGallery);
    seed('unbound', 0);
    library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('unbound'),
        workId: WorkId.trusted('unbound'),
        sourceId: source,
        relativePath: 'unbound',
        fileName: 'unbound',
        fileSize: 1,
        assetKind: AssetKind.video,
      ),
    );
    library.engine.execute(
      'UPDATE ${MediaVariantsSchema.table} SET ${MediaVariantsSchema.colAssetKind} = ? '
      'WHERE ${MediaVariantsSchema.colWorkId} = ?;',
      ['unknown', 'legacy'],
    );
    for (final (id, age) in [
      ('expired-movie', 31),
      ('edge', 30),
      ('played-movie', 2),
      ('played-movie', 1),
      ('deleted', 0),
      ('absent', 0),
    ]) {
      bundle.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: '$id-$age',
          workId: WorkId(id),
          episodeId: EpisodeId('ep-$id'),
          variantId: VariantId('v-$id'),
          playedAtMs: now.subtract(Duration(days: age)).millisecondsSinceEpoch,
        ),
      );
    }
    expect(bundle.isCacheOpen, isFalse);
    expect(await repository.selectOngoingWorkIds(now: now), [
      'played-movie',
      'edge',
      'recent',
      'no-video',
      'one-a',
      'one-b',
      'legacy',
      'eleven',
    ]);
    expect(bundle.isCacheOpen, isFalse);
  });

  test('近期作品满额时不读取备用候选，重复记录不能占用名额', () {
    Iterable<OngoingSeriesCandidate> unexpected() sync* {
      throw StateError('满额时不应读取备用候选');
    }

    final ids = [for (var i = 0; i < 15; i++) 'work-$i'];
    final recent = [
      for (var i = 0; i < 30; i++)
        PlaybackRecord(
          id: 'r$i',
          workId: ids[i ~/ 2],
          episodeId: 'ep$i',
          variantId: 'v$i',
          seasonNumber: 1,
          episodeTitle: '正片',
          sourceType: MediaSourceKind.local,
          playedAt: now.subtract(Duration(minutes: i)),
        ),
    ];
    expect(
      OngoingWorkAutoSyncPlanner.selectCandidateWorkIds(
        recentPlaybacks: recent.reversed.toList(),
        activeRecentWorkIds: ids.skip(1).toSet(),
        series: unexpected(),
        now: now,
      ),
      ids.skip(1).take(12),
    );
  });

  test('只在最近四十条有效播放记录内去重，超过窗口的旧电影不参与补位', () async {
    final (:bundle, :repository) = openTestScrapeDatabase();
    for (var i = 0; i < 14; i++) {
      final work = WorkId('movie-$i');
      bundle.library.works.upsert(
        WorkRecord(
          id: work,
          title: work.value,
          tmdbMediaType: TmdbMediaType.movie,
          year: now.year,
        ),
      );
    }
    void play(int index, int owner, {bool deleted = false}) {
      bundle.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: 'r$index',
          workId: WorkId('movie-$owner'),
          episodeId: EpisodeId('ep$index'),
          variantId: VariantId('v$index'),
          playedAtMs: now.millisecondsSinceEpoch - index,
          deletedAtMs: deleted ? 1 : null,
        ),
      );
    }

    for (var i = 0; i < 40; i++) {
      play(i, i == 39 ? 1 : 0);
    }
    play(40, 2);
    play(-1, 3, deleted: true);
    expect(await repository.selectOngoingWorkIds(now: now), [
      'movie-0',
      'movie-1',
    ]);
    for (var i = 0; i < 14; i++) {
      play(i, i);
    }
    final samples = <int>[];
    for (var i = 0; i <= 5; i++) {
      final timer = Stopwatch()..start();
      final result = await repository.selectOngoingWorkIds(now: now);
      if (i > 0) samples.add(timer.elapsedMicroseconds);
      expect(result, List.generate(12, (i) => 'movie-$i'));
    }
    stdout.writeln('巡检近期满额候选耗时（微秒）$samples');
  });
}
