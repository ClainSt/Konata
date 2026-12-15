import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

final class _DelayedRelations implements BangumiService {
  _DelayedRelations(this.beforeReturn);
  final Future<void> Function() beforeReturn;

  @override
  Future<List<BangumiRelatedSubject>> getRelatedSubjects(
    int subjectId, {
    RequestPriority priority = RequestPriority.background,
  }) async {
    if (subjectId != 13) return [];
    await beforeReturn();
    return const [
      BangumiRelatedSubject(id: 14, relation: '续集', name: '另一部', nameCn: '另一部'),
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  for (final action in [
    '正常',
    '取消',
    '写入中取消',
    '手动修改',
    '移除',
    '重命名系列',
    '新成员加入',
    '第二个成员写失败',
  ]) {
    test('系列归组获取远端关联期间$action，不能留下部分修改', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      const first = Work(
        id: 'a',
        title: '原作',
        bangumiId: 13,
        year: 2018,
        scrapeStatus: ScrapeStatus.matched,
      );
      const second = Work(
        id: 'b',
        title: '另一部',
        bangumiId: 14,
        year: 2021,
        scrapeStatus: ScrapeStatus.matched,
      );
      await repo.upsertWork(first);
      await repo.upsertWork(second);
      final existing = SeriesGroup(
        id: 'old',
        title: '手动系列',
        rootFolderHint: '系列目录',
        createdAt: DateTime.utc(2020),
        updatedAt: DateTime.utc(2020),
      );
      final hasExisting = action == '重命名系列' || action == '新成员加入';
      if (hasExisting) await repo.upsertSeriesGroup(existing);
      var cancelled = false;
      var fetched = false;
      final service = _DelayedRelations(() async {
        fetched = true;
        switch (action) {
          case '取消':
            cancelled = true;
          case '移除':
            await repo.deleteWork('b');
          case '手动修改':
            await repo.upsertWork(
              second.copyWith(
                title: '已手动修改',
                seriesLocked: true,
                metadataLocked: true,
              ),
            );
          case '重命名系列':
            await repo.upsertSeriesGroup(existing.copyWith(title: '手动更新'));
          case '新成员加入':
            await repo.upsertWork(
              const Work(
                id: 'c',
                title: '新增',
                seriesId: 'old',
                seriesLocked: true,
              ),
            );
          case '第二个成员写失败':
            db.bundle.library.engine.execute(
              "CREATE TEMP TRIGGER fail_second BEFORE UPDATE OF series_id ON works "
              "WHEN NEW.id = 'b' BEGIN SELECT RAISE(ABORT,'第二个成员写失败'); END;",
            );
        }
      });
      final running = SeriesAutoLinker.reconcileAll(
        repository: repo,
        bangumiService: service,
        isCancelled: () =>
            cancelled ||
            (action == '写入中取消' &&
                db.bundle.library.engine
                    .select(
                      'SELECT id FROM works WHERE series_id IS NOT NULL LIMIT 1',
                    )
                    .isNotEmpty),
      );
      if (action == '第二个成员写失败') {
        await expectLater(
          running,
          throwsA(predicate<Object>((e) => e.toString().contains('第二个成员写失败'))),
        );
      } else {
        expect(await running, action == '正常');
      }
      expect(fetched, isTrue);
      final a = await repo.findWorkById('a');
      final b = await repo.findWorkById('b');
      final groups = await repo.getAllSeriesGroups();
      if (action == '正常') {
        expect(groups, hasLength(1));
        expect(a?.seriesId, groups.single.id);
        expect(b?.seriesId, groups.single.id);
      } else {
        if (hasExisting) {
          expect(groups.single.id, existing.id);
          expect(
            groups.single.title,
            action == '重命名系列' ? '手动更新' : existing.title,
          );
          expect(groups.single.rootFolderHint, existing.rootFolderHint);
          if (action == '新成员加入') {
            expect((await repo.findWorkById('c'))?.seriesId, 'old');
            expect((await repo.findWorkById('c'))?.seriesLocked, isTrue);
          }
        } else {
          expect(groups, isEmpty);
        }
        expect(a?.seriesId, isNull);
        expect(b?.seriesId, isNull);
        if (action == '移除') expect(b, isNull);
        if (action == '手动修改') {
          expect(b?.seriesLocked, isTrue);
          expect(b?.title, '已手动修改');
        }
      }
    });
  }
}
