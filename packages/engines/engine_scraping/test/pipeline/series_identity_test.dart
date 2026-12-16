import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

const _a = Work(id: 'a', title: '原作', bangumiId: 13, scrapeStatus: ScrapeStatus.matched);
const _b = Work(id: 'b', title: '另一部', bangumiId: 14, scrapeStatus: ScrapeStatus.matched);

final class _EmptyRelations implements BangumiService {
  _EmptyRelations(this.change);
  final Future<void> Function() change;

  @override
  Future<List<BangumiRelatedSubject>> getRelatedSubjects(
    int subjectId, {
    RequestPriority priority = RequestPriority.background,
  }) async {
    if (subjectId == 13) await change();
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

MediaVariant _file(String id, String owner, String path, {String sourceId = 'one', AssetKind kind = AssetKind.video}) =>
    MediaVariant(
      id: id,
      workId: owner,
      sourceId: sourceId,
      relativePath: path,
      fileName: path.split('/').last,
      fileSize: 10,
      assetKind: kind,
    );

void main() {
  test('合并季绑定下续季使用标题季号，重整系列不改分集绑定', () async {
    final repo = openTestScrapeDatabase().repository;
    final first = _a.copyWith(title: '葬送的芙莉莲', tmdbId: 42, tmdbMediaType: TmdbMediaType.tv, matchedSeason: 1);
    final second = _b.copyWith(
      title: '葬送的芙莉莲 第二季',
      tmdbId: 42,
      tmdbMediaType: TmdbMediaType.tv,
      matchedSeason: 1,
      seriesLabel: '第 1 季',
    );
    await repo.upsertWork(first);
    await repo.upsertWork(second);
    for (var pass = 0; pass < 2; pass++) {
      await SeriesAutoLinker.reconcileAll(repository: repo);
      final updated = (await repo.findWorkById('b'))!;
      expect(updated.seriesId, isNotNull);
      expect(updated.matchedSeason, 1);
      expect(updated.seriesLabel, '第 2 季');
      expect((await repo.findWorkById('a'))!.seriesLabel, '第 1 季');
    }
  });

  test('电影合集编号不应将同数值标识的电视剧纳入', () async {
    final repo = openTestScrapeDatabase().repository;
    await repo.upsertWork(_a.copyWith(tmdbId: 42, tmdbMediaType: TmdbMediaType.movie));
    await repo.upsertWork(_b.copyWith(tmdbId: 42, tmdbMediaType: TmdbMediaType.tv));
    await repo.upsertWork(
      const Work(
        id: 'c',
        title: '其他电影',
        tmdbId: 99,
        tmdbMediaType: TmdbMediaType.movie,
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await SeriesAutoLinker.reconcileAll(repository: repo, tmdbCollectionIdByTmdbId: const {42: 10, 99: 10});
    final group = (await repo.getAllSeriesGroups()).single;
    expect(group.tmdbCollectionId, 10);
    expect((await repo.findWorkById('a'))?.seriesId, group.id);
    expect((await repo.findWorkById('c'))?.seriesId, group.id);
    expect((await repo.findWorkById('b'))?.seriesId, isNull);
  });

  for (final removeBoth in [false, true]) {
    test('人工移出系列的作品不应触发空组或单成员组，全部移出 $removeBoth', () async {
      final repo = openTestScrapeDatabase().repository;
      await repo.upsertWork(
        _a.copyWith(tmdbId: 42, tmdbMediaType: TmdbMediaType.tv, matchedSeason: 1, seriesLocked: true),
      );
      await repo.upsertWork(
        _b.copyWith(tmdbId: 42, tmdbMediaType: TmdbMediaType.tv, matchedSeason: 2, seriesLocked: removeBoth),
      );
      await SeriesAutoLinker.reconcileAll(repository: repo);
      expect(await repo.getAllSeriesGroups(), isEmpty);
      expect((await repo.findWorkById('a'))?.seriesLocked, isTrue);
      expect((await repo.findWorkById('b'))?.seriesId, isNull);
    });
  }

  for (final scenario in ['同一目录', '区分大小写', '共享画册目录', '不同媒体源', '跨源多数路径', '查询期间移动', '在另一来源同目录']) {
    test('根据正片的真实来源和目录归组 · $scenario', () async {
      final repo = openTestScrapeDatabase().repository;
      for (final src in ['one', 'two']) {
        await repo.upsertMediaSource(
          MediaSource(id: src, kind: MediaSourceKind.webdav, label: src, location: 'https://fixture.invalid/$src'),
        );
      }
      await repo.upsertWork(_a);
      await repo.upsertWork(_b);
      final first = _file(
        'a1',
        'a',
        scenario == '共享画册目录' || scenario == '跨源多数路径' || scenario == '在另一来源同目录' ? 'a/first.mkv' : 'Foo/first.mkv',
      );
      await repo.upsertMediaVariant(first);
      await repo.upsertMediaVariant(
        _file(
          'b1',
          'b',
          scenario == '区分大小写'
              ? 'foo/b.mkv'
              : scenario == '共享画册目录'
              ? 'b/b.mkv'
              : 'Foo/b.mkv',
          sourceId: scenario == '不同媒体源' || scenario == '在另一来源同目录' ? 'two' : 'one',
        ),
      );
      if (scenario == '共享画册目录') {
        for (final work in ['a', 'b']) {
          for (var i = 0; i < 2; i++) {
            await repo.upsertMediaVariant(_file('$work-g$i', work, '画册/$work-$i.jpg', kind: AssetKind.scanGallery));
          }
        }
      }
      if (scenario == '跨源多数路径' || scenario == '在另一来源同目录') {
        for (var i = 0; i < 2; i++) {
          await repo.upsertMediaVariant(_file('a-other$i', 'a', 'Foo/a$i.mkv', sourceId: 'two'));
        }
      }
      var moved = false;
      await SeriesAutoLinker.reconcileAll(
        repository: repo,
        bangumiService: scenario == '查询期间移动'
            ? _EmptyRelations(() async {
                await repo.upsertMediaVariant(_file('a1', 'a', '移出/first.mkv'));
                moved = true;
              })
            : null,
      );
      final groups = await repo.getAllSeriesGroups();
      if (scenario == '同一目录' || scenario == '在另一来源同目录') {
        expect(groups, hasLength(1));
        expect((await repo.findWorkById('a'))?.seriesId, groups.single.id);
        expect((await repo.findWorkById('b'))?.seriesId, groups.single.id);
      } else {
        if (scenario == '查询期间移动') expect(moved, isTrue);
        expect(groups, isEmpty);
      }
    });
  }
}
