import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';
import '../support/test_helpers.dart';

void main() {
  for (final clear in [true, false]) {
    for (final nested in [false, true]) {
      test('复核候选在写入失败后保留，清空 $clear，嵌套 $nested', () async {
        final repo = openTestScrapeDatabase().repository;
        const original = Work(id: 'work', title: '旧条目');
        await repo.upsertWork(original);
        List<ScrapeCandidateSummary> candidates(int id) => [
          ScrapeCandidateSummary(
            workId: 'work',
            tmdbId: id,
            mediaType: TmdbMediaType.tv,
            title: '候选$id',
            score: 80,
            rank: 1,
          ),
        ];
        await repo.saveScrapeCandidates(original.id, candidates(12));
        Future<void> write() async {
          if (clear) {
            await repo.clearScrapeCandidates(original.id);
          } else {
            await repo.saveScrapeCandidates(original.id, candidates(22));
          }
        }

        Future<void> rollback() async {
          await expectLater(
            repo.runInTransaction(() async {
              await write();
              throw StateError('模拟入库失败');
            }),
            throwsStateError,
          );
        }

        if (nested) {
          await repo.runInTransaction(() async {
            await repo.saveScrapeCandidates(original.id, candidates(16));
            await rollback();
          });
        } else {
          await rollback();
        }
        expect(
          (await repo.getScrapeCandidates(original.id)).single.tmdbId,
          nested ? 16 : 12,
        );
        await repo.runInTransaction(write);
        final rows = await repo.getScrapeCandidates(original.id);
        expect(rows.map((r) => r.tmdbId), clear ? <int>[] : [22]);
      });
    }
  }
}
