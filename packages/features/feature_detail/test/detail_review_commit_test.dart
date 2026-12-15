import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  test('详情页采纳复核候选保留手动锁定的海报', () async {
    final h = await DetailTestHarness.create(
      httpHandler: (method, uri) => uri.path.endsWith('/movie/84')
          ? KonataHttpResponse.text(
              '{"id":84,"title":"新作","poster_path":"/remote.jpg","vote_count":85}',
              statusCode: 200,
            )
          : KonataHttpResponse.text('{}', statusCode: 404),
    );
    final repo = h.repository;
    const work = Work(
      id: 'w',
      title: '待复核',
      scrapeStatus: ScrapeStatus.needsReview,
      posterPath: '/selected.jpg',
      posterLocked: true,
    );
    await repo.upsertWork(work);
    final displayed = await repo.findWorkById('w');
    await repo.saveScrapeCandidates('w', const [
      ScrapeCandidateSummary(
        workId: 'w',
        tmdbId: 84,
        mediaType: TmdbMediaType.movie,
        title: '新作',
        score: .91,
        rank: 1,
      ),
    ]);
    final ctrl = h.createController(const WorkId.trusted('w'));
    await ctrl.load();
    await ctrl.rebindWorkToTmdb(
      tmdbId: 84,
      mediaType: TmdbMediaType.movie,
      expectedWork: displayed,
      requireReviewCandidate: true,
    );
    final updated = (await repo.findWorkById('w'))!;
    expect(updated.tmdbId, 84);
    expect(updated.title, '新作');
    expect(updated.posterPath, '/selected.jpg');
    expect(updated.posterLocked, isTrue);
    expect(await repo.getScrapeCandidates('w'), isEmpty);
  });

  for (final tmdb in [true, false]) {
    test('图片写入期间改绑${tmdb ? "电影" : "番组"}，已提交绑定刷新详情且保留暂存文件', () async {
      final h = await DetailTestHarness.create(
        httpHandler: (method, uri) => uri.path.endsWith('/movie/84')
            ? KonataHttpResponse.text(
                '{"id":84,"title":"新作品","vote_count":40}',
                statusCode: 200,
              )
            : KonataHttpResponse.text('{}', statusCode: 404),
      );
      await h.repository.upsertWork(
        const Work(
          id: 'w',
          title: '待复核',
          scrapeStatus: ScrapeStatus.needsReview,
        ),
      );
      final dir = await h.photosStorage.resolveSubfolderDirectory(
        'w',
        PhotoSubfolder.thumbnails,
        title: '待复核',
      );
      await dir.create(recursive: true);
      final writing = File('${dir.path}/a.jpg.part.3');
      await writing.writeAsBytes([1, 2]);
      final ctrl = h.createController(const WorkId.trusted('w'));
      await ctrl.load();
      final events = <LibraryWorkChangedEvent>[];
      final sub = h.domainEventBus.on<LibraryWorkChangedEvent>().listen(
        events.add,
      );
      addTearDown(sub.cancel);
      if (tmdb) {
        await ctrl.rebindWorkToTmdb(tmdbId: 84, mediaType: TmdbMediaType.movie);
      } else {
        await ctrl.bindWorkBangumiOnly(
          const BangumiSubjectCandidate(id: 93, name: '新作品'),
        );
      }
      await Future<void>.delayed(Duration.zero);
      expect((await h.repository.findWorkById('w'))!.title, '新作品');
      expect(ctrl.bundle!.work.title, '新作品');
      expect(events, hasLength(1));
      expect(await writing.readAsBytes(), [1, 2]);
    });
  }

  for (final action in ['候选', '自动匹配']) {
    test('详情展示期间重新绑定后拒绝过期$action且不访问网络', () async {
      var calls = 0;
      final h = await DetailTestHarness.create(
        httpHandler: (method, uri) {
          calls++;
          return KonataHttpResponse.text('{}', statusCode: 404);
        },
      );
      const work = Work(
        id: 'w',
        title: '原名',
        scrapeStatus: ScrapeStatus.needsReview,
      );
      await h.repository.upsertWork(work);
      final ctrl = h.createController(const WorkId.trusted('w'));
      await ctrl.load();
      final displayed = ctrl.bundle!.work;
      await h.repository.upsertWork(
        work.copyWith(tmdbId: 55, scrapeStatus: ScrapeStatus.matched),
      );
      final previous = calls;
      final result = action == '候选'
          ? ctrl.rebindWorkToTmdb(
              expectedWork: displayed,
              tmdbId: 66,
              mediaType: TmdbMediaType.tv,
            )
          : ctrl.rematchReviewWork(expectedWork: displayed);
      await expectLater(result, throwsA(isA<ScrapeWorkConflict>()));
      expect(calls, previous);
      expect((await h.repository.findWorkById('w'))!.tmdbId, 55);
    });
  }

  for (final mode in ['通过', '清理失败', '写入失败', '作品改变', '已完成', '被删除']) {
    test('详情确认保留原名仅作用于用户看到的条目 · $mode', () async {
      final h = await DetailTestHarness.create();
      final repo = h.repository;
      const work = Work(
        id: 'w',
        title: '目录标题',
        scrapeStatus: ScrapeStatus.needsReview,
        reviewReason: '需人工确认',
      );
      await repo.upsertWork(work);
      await repo.saveScrapeCandidates('w', const [
        ScrapeCandidateSummary(
          workId: 'w',
          tmdbId: 71,
          mediaType: TmdbMediaType.tv,
          title: '候选',
          score: .85,
          rank: 1,
        ),
      ]);
      final ctrl = h.createController(const WorkId.trusted('w'));
      await ctrl.load();
      final events = <LibraryWorkChangedEvent>[];
      final sub = h.domainEventBus.on<LibraryWorkChangedEvent>().listen(
        events.add,
      );
      addTearDown(sub.cancel);
      if (mode == '写入失败') {
        h.databases.library.engine.execute(
          "CREATE TRIGGER fail_review BEFORE UPDATE ON works BEGIN SELECT RAISE(ABORT,'保存失败'); END;",
        );
      }
      if (mode == '作品改变') await repo.upsertWork(work.copyWith(title: '新标题'));
      if (mode == '已完成') {
        await repo.upsertWork(
          work.copyWith(scrapeStatus: ScrapeStatus.matched, tmdbId: 92),
        );
      }
      if (mode == '被删除') await repo.deleteWork('w');
      final previous = await repo.findWorkById('w');
      if (mode == '清理失败') {
        h.databases.cache.engine.execute(
          "CREATE TRIGGER fail_clear BEFORE DELETE ON scrape_candidates BEGIN SELECT RAISE(ABORT, '清理失败'); END;",
        );
      }
      if (mode == '通过' || mode == '清理失败') {
        await ctrl.dismissWorkReview();
        await Future<void>.delayed(Duration.zero);
        final current = (await repo.findWorkById('w'))!;
        expect(current.title, work.title);
        expect(current.metadataLocked, isTrue);
        expect(current.isManualLocked, isTrue);
        expect(current.scrapeStatus, ScrapeStatus.matched);
        expect(current.reviewReason, isNull);
        expect(await repo.getScrapeCandidates('w'), isEmpty);
        expect(ctrl.bundle!.work.scrapeStatus, ScrapeStatus.matched);
        expect(ctrl.bundle!.scrapeCandidates, isEmpty);
        expect(events, hasLength(1));
      } else {
        await expectLater(
          ctrl.dismissWorkReview(),
          mode == '写入失败'
              ? throwsA(anything)
              : throwsA(isA<ScrapeWorkConflict>()),
        );
        await Future<void>.delayed(Duration.zero);
        final current = await repo.findWorkById('w');
        if (previous == null) {
          expect(current, isNull);
        } else {
          expect(current!.hasSameScrapeState(previous), isTrue);
          expect((await repo.getScrapeCandidates('w')).single.tmdbId, 71);
        }
        expect(events, isEmpty);
      }
    });
  }
}
