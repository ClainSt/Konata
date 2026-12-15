import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  for (final rollback in [true, false]) {
    for (final action in [
      '改来源',
      '删来源',
      '改作品',
      '删作品',
      '改分集',
      '清孤集',
      '改文件',
      '删文件',
      '忽略目录',
      '恢复目录',
      '改系列',
      '删系列',
      '改候选',
      '清候选',
    ]) {
      test('扫描事务${rollback ? '撤销' : '提交'}时另一页面$action的单独写入独立生效', () async {
        final db = openTestScrapeDatabase();
        final scanner = db.repository;
        final user = StorageScrapeRepository(db.bundle);
        final lib = db.bundle.library;
        const src = MediaSource(
          id: 's',
          kind: MediaSourceKind.local,
          label: '原来源',
          location: 'D:/模拟',
        );
        const work = Work(id: 'a', title: '原作品');
        const ep = Episode(
          id: 'e',
          workId: 'a',
          seasonNumber: 1,
          episodeNumber: 1,
          title: '原集名',
        );
        const file = MediaVariant(
          id: 'v',
          workId: 'a',
          episodeId: 'e',
          sourceId: 's',
          relativePath: '剧/01.mkv',
          fileName: '01.mkv',
          fileSize: 100,
        );
        final now = DateTime.utc(2026, 1, 1);
        SeriesGroup series(String title) =>
            SeriesGroup(id: 'g', title: title, createdAt: now, updatedAt: now);
        List<ScrapeCandidateSummary> choices(String title) => [
          ScrapeCandidateSummary(
            workId: 'a',
            tmdbId: 23,
            mediaType: TmdbMediaType.tv,
            title: title,
            score: 75,
            rank: 1,
          ),
        ];
        await user.upsertMediaSource(src);
        await user.upsertWork(work);
        await user.upsertEpisode(ep);
        await user.upsertEpisode(
          const Episode(
            id: 'empty',
            workId: 'a',
            seasonNumber: 1,
            episodeNumber: 2,
          ),
        );
        await user.upsertMediaVariant(file);
        await user.addIgnoredFolder('s', 'old');
        await user.upsertSeriesGroup(series('原系列'));
        await user.saveScrapeCandidates('a', choices('原候选'));
        final entered = Completer<void>();
        final release = Completer<void>();
        final revision = lib.engine.changeBus.revision;
        final first = scanner.runInTransaction(() async {
          await scanner.upsertWork(const Work(id: 'new', title: '扫描新增'));
          if (action.endsWith('候选')) {
            await scanner.saveScrapeCandidates('a', choices('扫描候选'));
          }
          entered.complete();
          await release.future;
          if (rollback) throw StateError('撤销扫描');
        });
        await entered.future;
        final update = switch (action) {
          '改来源' => user.upsertMediaSource(src.copyWith(label: '新来源')),
          '删来源' => user.deleteMediaSource('s'),
          '改作品' => user.upsertWork(work.copyWith(title: '新作品'), expected: work),
          '删作品' => user.deleteWork('a'),
          '改分集' => user.upsertEpisode(ep.copyWith(title: '新集名')),
          '清孤集' => user.deleteOrphanEpisodes('a'),
          '改文件' => user.upsertMediaVariant(file.copyWith(fileSize: 200)),
          '删文件' => user.deleteMediaVariantsBatch(['v']),
          '忽略目录' => user.addIgnoredFolder('s', 'new'),
          '恢复目录' => user.removeIgnoredFolder('s', 'old'),
          '改系列' => user.upsertSeriesGroup(series('新系列')),
          '删系列' => user.deleteSeriesGroup('g'),
          '改候选' => user.saveScrapeCandidates('a', choices('新候选')),
          _ => user.clearScrapeCandidates('a'),
        };
        Object? failure;
        var done = false;
        final second = update.then<void>(
          (_) => done = true,
          onError: (Object error) {
            failure = error;
            done = true;
          },
        );
        await Future<void>.delayed(Duration.zero);
        final early = done;
        final earlyRevision = lib.engine.changeBus.revision;
        release.complete();
        if (rollback) {
          await expectLater(first, throwsStateError);
        } else {
          await first;
        }
        await second;
        expect(failure, isNull);

        expect(
          await scanner.findWorkById('new'),
          rollback ? isNull : isNotNull,
        );
        switch (action) {
          case '改来源':
            expect((await user.findSourceById('s'))?.label, '新来源');
          case '删来源':
            expect(await user.findSourceById('s'), isNull);
          case '改作品':
            expect((await user.findWorkById('a'))?.title, '新作品');
          case '删作品':
            expect(await user.findWorkById('a'), isNull);
          case '改分集':
            expect(
              (await user.getEpisodesByWork(
                'a',
              )).singleWhere((v) => v.id == 'e').title,
              '新集名',
            );
          case '清孤集':
            expect((await user.getEpisodesByWork('a')).single.id, 'e');
          case '改文件':
            expect((await user.findVariantById('v'))?.fileSize, 200);
          case '删文件':
            expect(await user.findVariantById('v'), isNull);
          case '忽略目录':
            expect(
              await user.getIgnoredFolders('s'),
              unorderedEquals(['old', 'new']),
            );
          case '恢复目录':
            expect(await user.getIgnoredFolders('s'), isEmpty);
          case '改系列':
            expect((await user.findSeriesGroupById('g'))?.title, '新系列');
          case '删系列':
            expect(await user.findSeriesGroupById('g'), isNull);
          case '改候选':
            expect((await user.getScrapeCandidates('a')).single.title, '新候选');
          default:
            expect(await user.getScrapeCandidates('a'), isEmpty);
        }
        expect(early, isFalse);
        expect(earlyRevision, revision);
      });
    }
  }

  for (final rollback in [true, false]) {
    test('连续编辑按顺序核对刚结束的扫描并在冲突后继续，回滚=$rollback', () async {
      final db = openTestScrapeDatabase();
      final first = db.repository;
      final other = StorageScrapeRepository(db.bundle);
      const work = Work(id: 'w', title: '原作');
      await first.upsertWork(work);
      final entered = Completer<void>();
      final release = Completer<void>();
      final scan = first.runInTransaction(() async {
        await first.upsertWork(work.copyWith(title: '扫描中'));
        entered.complete();
        await release.future;
        if (rollback) throw StateError('撤销');
        await first.upsertWork(work.copyWith(title: '扫描值'));
      });
      await entered.future;
      final events = <String>[];
      final save = other
          .upsertWork(work.copyWith(title: '用户输入'), expected: work)
          .then<void>(
            (_) => events.add('保存成功'),
            onError: (Object e) {
              events.add(e is ScrapeWorkConflict ? '版本冲突' : '异常 $e');
            },
          );
      final check = other.runInTransaction(() async {
        events.add((await first.findWorkById('w'))!.title);
        await other.upsertWork(work.copyWith(title: '等待中的事务'));
      });
      final list = <Future<void>>[];
      for (var i = 0; i < 50; i++) {
        final before = work.copyWith(title: i == 0 ? '等待中的事务' : '连续编辑${i - 1}');
        list.add(
          (i.isEven ? first : other).upsertWork(
            work.copyWith(title: '连续编辑$i'),
            expected: before,
          ),
        );
      }
      release.complete();
      if (rollback) {
        await expectLater(scan, throwsStateError);
      } else {
        await scan;
      }
      await Future.wait([save, check, ...list]);
      expect(events, rollback ? ['保存成功', '用户输入'] : ['版本冲突', '扫描值']);
      expect((await first.findWorkById('w'))?.title, '连续编辑49');
    });
  }
  test('等待队列中的写入失败后仍可执行后续保存和回滚', () async {
    final db = openTestScrapeDatabase();
    final a = db.repository;
    final b = StorageScrapeRepository(db.bundle);
    db.bundle.library.engine.execute(
      "CREATE TEMP TRIGGER reject_bad BEFORE INSERT ON works WHEN NEW.id='bad' BEGIN SELECT RAISE(ABORT,'记录写入失败'); END;",
    );
    final release = Completer<void>();
    final tx = a.runInTransaction(() async {
      await release.future;
    });
    final bad = expectLater(
      b.upsertWork(const Work(id: 'bad', title: '失败')),
      throwsA(predicate<Object>((e) => e.toString().contains('记录写入失败'))),
    );
    final good = a.upsertWork(const Work(id: 'good', title: '成功'));
    final again = expectLater(
      b.runInTransaction(() async {
        await b.deleteWork('good');
        throw StateError('这次回滚');
      }),
      throwsStateError,
    );
    release.complete();
    await Future.wait([tx, bad, good, again]);
    expect((await b.getAllWorks()).single.title, '成功');
  });
}
