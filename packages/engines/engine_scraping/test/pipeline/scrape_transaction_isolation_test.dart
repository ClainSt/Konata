import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

const _first = Work(id: 'a', title: '作品甲', logoNegativeMask: 1);
const _second = Work(id: 'b', title: '作品乙');

void main() {
  const candidate = ScrapeCandidateSummary(
    workId: 'a',
    rank: 1,
    title: '候选',
    tmdbId: 70,
    mediaType: TmdbMediaType.tv,
    score: 0.89,
  );
  for (final clear in [false, true]) {
    test('主库提交后候选${clear ? "清理" : "写入"}失败不打断发布，各仓储都不会读到旧候选', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      final reader = StorageScrapeRepository(db.bundle);
      await repo.upsertWork(_first);
      await repo.saveScrapeCandidates('a', [candidate]);
      final cache = db.bundle.cache.engine;
      cache.execute(
        "CREATE TRIGGER fail_cache BEFORE ${clear ? 'DELETE' : 'INSERT'} ON scrape_candidates BEGIN SELECT RAISE(ABORT, '缓存失败'); END;",
      );
      Future<void> update() => clear
          ? repo.clearScrapeCandidates('a')
          : repo.saveScrapeCandidates('a', [candidate]);
      await expectLater(update(), throwsA(anything));
      expect(await reader.getScrapeCandidates('a'), hasLength(1));
      var published = 0;
      await repo.runInTransaction(() async {
        await repo.upsertWork(_first.copyWith(title: '新作品'));
        await update();
        repo.afterCommit(() => published++);
      });
      expect((await reader.findWorkById('a'))?.title, '新作品');
      expect(published, 1);
      expect(await reader.getScrapeCandidates('a'), isEmpty);
      expect(await reader.getReviewCandidateCounts(['a']), isEmpty);
      cache.execute('DROP TRIGGER fail_cache;');
      await reader.saveScrapeCandidates('a', [candidate]);
      expect(await repo.getScrapeCandidates('a'), hasLength(1));
      expect(await repo.getReviewCandidateCounts(['a']), {'a': 1});
    });
  }

  for (final atomic in [false, true]) {
    test('徽标缓存写入受阻不掩盖作品提交结果，恢复后仍可更新 · $atomic', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      await repo.upsertWork(_first);
      final cache = db.bundle.cache.engine;
      cache.execute(
        "CREATE TRIGGER fail_logo BEFORE INSERT ON artwork_negative_cache BEGIN SELECT RAISE(ABORT, '缓存失败'); END;",
      );
      var published = 0;
      Future<void> action() async {
        await repo.upsertWork(
          _first.copyWith(title: '新标题', logoNegativeMask: 3),
        );
        repo.afterCommit(() => published++);
      }

      if (atomic) {
        await repo.runInTransaction(action);
      } else {
        await action();
      }
      expect(published, 1);
      final reader = StorageScrapeRepository(db.bundle);
      expect((await reader.findWorkById('a'))?.title, '新标题');
      expect((await reader.findWorkById('a'))?.logoNegativeMask, 0);
      expect((await reader.getAllWorks()).single.logoNegativeMask, 0);
      cache.execute('DROP TRIGGER fail_logo;');
      await reader.upsertWork(_first);
      expect((await repo.findWorkById('a'))?.logoNegativeMask, 1);
    });
  }

  test('非缓存的提交回调错误仍正常抛出', () async {
    final db = openTestScrapeDatabase();
    final repo = db.repository;
    await expectLater(
      repo.runInTransaction(() async {
        await repo.upsertWork(_first);
        repo.afterCommit(() => throw StateError('发布失败'));
      }),
      throwsStateError,
    );
    expect((await repo.findWorkById('a'))?.title, _first.title);
    expect(db.bundle.library.engine.changeBus.revision, 1);
  });

  test('主库删除回滚后仍能读取原播放记录和徽标探测结果', () async {
    final db = openTestScrapeDatabase();
    final repo = db.repository;
    await repo.upsertWork(_first);
    await repo.recordPlayback(
      PlaybackRecord(
        id: 'p',
        workId: 'a',
        episodeId: 'ep',
        variantId: 'v',
        seasonNumber: 1,
        episodeTitle: '第1集',
        sourceType: MediaSourceKind.local,
        playedAt: DateTime(2026),
        positionSeconds: 123,
      ),
    );
    await expectLater(
      repo.runInTransaction(() async {
        await repo.deleteWork('a');
        throw StateError('撤销');
      }),
      throwsStateError,
    );
    expect((await repo.findWorkById('a'))?.title, _first.title);
    expect((await repo.getLatestPlaybackForWork('a'))?.positionSeconds, 123);
    expect((await repo.findWorkById('a'))?.logoNegativeMask, 1);
    await repo.runInTransaction(() => repo.deleteWork('a'));
    expect(await repo.getLatestPlaybackForWork('a'), isNull);
    expect(await repo.findWorkById('a'), isNull);
  });

  test('保存点回滚不覆盖外层探测结果，读取时可见事务内最新探测结果', () async {
    final db = openTestScrapeDatabase();
    final repo = db.repository;
    await repo.runInTransaction(() async {
      await repo.upsertWork(_first);
      expect((await repo.findWorkById('a'))?.logoNegativeMask, 1);
      await expectLater(
        repo.runInTransaction(() async {
          await repo.upsertWork(_first.copyWith(logoNegativeMask: 3));
          expect((await repo.getAllWorks()).single.logoNegativeMask, 3);
          throw StateError('撤销内层');
        }),
        throwsStateError,
      );
      expect((await repo.findWorkById('a'))?.logoNegativeMask, 1);
    });
    expect((await repo.findWorkById('a'))?.logoNegativeMask, 1);
  });

  test('保存点全部撤销后空提交不发送作品变更通知', () async {
    final db = openTestScrapeDatabase();
    final repo = db.repository;
    final bus = db.bundle.library.engine.changeBus;
    final revision = bus.revision;
    await repo.runInTransaction(() async {
      await expectLater(
        repo.runInTransaction(() async {
          await repo.upsertWork(_first);
          throw StateError('撤销');
        }),
        throwsStateError,
      );
    });
    expect(await repo.getAllWorks(), isEmpty);
    expect(bus.revision, revision);
    expect(db.bundle.cache.engine.changeBus.revision, 0);
  });

  test('独立主库各自提交，外层撤销不吞掉另一连接的通知', () async {
    final db = openTestScrapeDatabase();
    final other = openTestScrapeDatabase();
    var published = 0;
    await expectLater(
      db.repository.runInTransaction(() async {
        await db.repository.upsertWork(_first);
        await other.repository.runInTransaction(() async {
          await other.repository.upsertWork(_second);
          other.repository.afterCommit(() => published++);
        });
        throw StateError('撤销');
      }),
      throwsStateError,
    );
    expect(await db.repository.findWorkById('a'), isNull);
    expect(await other.repository.findWorkById('b'), isNotNull);
    expect(other.bundle.library.engine.changeBus.revision, 1);
    expect(db.bundle.library.engine.changeBus.revision, 0);
    expect(published, 1);
  });

  test('同一连接的两个仓储在不同异步调用中按顺序提交', () async {
    final db = openTestScrapeDatabase();
    final repo = db.repository;
    final other = StorageScrapeRepository(db.bundle);
    final entered = Completer<void>();
    final release = Completer<void>();
    final first = repo.runInTransaction(() async {
      await repo.upsertWork(_first);
      entered.complete();
      await release.future;
    });
    await entered.future;
    final second = other.runInTransaction(() => other.upsertWork(_second));
    final both = Future.wait([first, second]);
    scheduleMicrotask(release.complete);
    await both;
    expect(
      (await repo.getAllWorks()).map((w) => w.id),
      unorderedEquals(['a', 'b']),
    );
    expect(db.bundle.library.engine.changeBus.revision, 2);
  });

  test('事务结束后才到达的异步更新独立发布', () async {
    final db = openTestScrapeDatabase();
    final repo = db.repository;
    final release = Completer<void>();
    late Future<void> lateWrite;
    var published = 0;
    await repo.runInTransaction(() async {
      lateWrite = release.future.then((_) async {
        await repo.upsertWork(_first);
        repo.afterCommit(() => published++);
      });
    });
    release.complete();
    await lateWrite;
    expect(await repo.findWorkById('a'), isNotNull);
    expect(db.bundle.library.engine.changeBus.revision, 1);
    expect(published, 1);
  });
}
