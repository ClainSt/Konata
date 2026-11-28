import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  for (final split in [false, true]) {
    for (final invalid in [
      '跨作品引用',
      '占用第三方分集主键',
      '占用第三方墓碑主键',
      '重复计划分集',
      '改写物理路径',
    ]) {
      test('关系事务拒绝$invalid（拆包：$split）并完整回滚', () async {
        final db = openTestScrapeDatabase();
        final repo = db.repository;
        await repo.upsertMediaSource(
          const MediaSource(
            id: 'source',
            kind: MediaSourceKind.local,
            label: '隔离源',
            location: 'D:/readonly',
          ),
        );
        const source = Work(id: 'source-work', title: '源作品');
        const target = Work(id: 'target-work', title: '目标作品');
        const other = Work(id: 'other-work', title: '第三方作品');
        await repo.upsertWork(source);
        if (!split) await repo.upsertWork(target);
        await repo.upsertWork(other);
        const sourceEpisode = Episode(
          id: 'source-episode',
          workId: 'source-work',
          seasonNumber: 1,
          episodeNumber: 1,
        );
        const otherEpisode = Episode(
          id: 'other-episode',
          workId: 'other-work',
          seasonNumber: 1,
          episodeNumber: 1,
        );
        await repo.upsertEpisode(sourceEpisode);
        await repo.upsertEpisode(otherEpisode);
        if (invalid == '占用第三方墓碑主键') {
          db.bundle.library.episodes.softDelete(
            EpisodeId.trusted(otherEpisode.id),
            deletedAtMs: 1000,
          );
        }
        const variant = MediaVariant(
          id: 'variant',
          workId: 'source-work',
          episodeId: 'source-episode',
          sourceId: 'source',
          relativePath: 'A/01.mkv',
          fileName: '01.mkv',
          fileSize: 100,
        );
        await repo.upsertMediaVariant(variant);
        const targetEpisode = Episode(
          id: 'target-episode',
          workId: 'target-work',
          seasonNumber: 1,
          episodeNumber: 1,
        );
        final episodes = switch (invalid) {
          '跨作品引用' => <Episode>[],
          '占用第三方分集主键' || '占用第三方墓碑主键' => [
            const Episode(
              id: 'other-episode',
              workId: 'target-work',
              seasonNumber: 1,
              episodeNumber: 1,
            ),
          ],
          '重复计划分集' => [targetEpisode, targetEpisode],
          _ => [targetEpisode],
        };
        final plan = (
          target: target,
          episodes: episodes,
          variants: [
            variant.copyWith(
              workId: target.id,
              episodeId:
                  invalid == '跨作品引用' ||
                      invalid == '占用第三方分集主键' ||
                      invalid == '占用第三方墓碑主键'
                  ? otherEpisode.id
                  : targetEpisode.id,
              relativePath: invalid == '改写物理路径' ? 'B/02.mkv' : null,
              workLocked: true,
            ),
          ],
          retiredEpisodeIds: [sourceEpisode.id],
          retireSource: true,
        );
        final library = db.bundle.library;
        List<List<Map<String, Object?>>> snapshot() => [
          for (final table in ['works', 'episodes', 'media_variants'])
            library.engine
                .select('SELECT * FROM $table ORDER BY id')
                .map((row) => Map<String, Object?>.from(row))
                .toList(),
        ];
        final before = snapshot();
        expect(
          () => split
              ? repo.applyWorkSplit(
                  sourceWorkId: source.id,
                  plan: (_, _, _) => plan,
                )
              : repo.applyWorkMerge(
                  sourceWorkId: source.id,
                  targetWorkId: target.id,
                  plan: (_) => plan,
                ),
          throwsStateError,
        );
        expect(snapshot(), before);
      });
    }
  }
}
