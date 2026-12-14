import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

const folder = GroupedWorkFolder(
  folderRelativePath: 'Clannad',
  folderName: 'Clannad',
  cleanTitle: 'Clannad',
  mainEpisodeNumbers: [1, 2],
  variants: [],
);

class _Tmdb implements TmdbService {
  final events = <String>[];
  bool fail = false;
  @override
  Future<TmdbWorkDetail?> getWorkDetail(
    int tmdbId,
    TmdbMediaType mediaType, {
    RequestPriority priority = RequestPriority.background,
    bool includeImages = true,
    bool includeEnglishImages = false,
  }) async {
    events.add('images');
    await Future<void>.value();
    events.add('hydrated');
    if (fail) throw StateError('图片不可用');
    return TmdbWorkDetail(
      tmdbId: tmdbId,
      mediaType: mediaType,
      title: 'Clannad',
    );
  }

  @override
  Future<TmdbSeasonDetail?> getSeasonDetail(
    int tmdbId,
    int seasonNumber, {
    RequestPriority priority = RequestPriority.background,
  }) async {
    events.add('season$seasonNumber');
    await Future<void>.value();
    return TmdbSeasonDetail(seasonNumber: seasonNumber, name: 'S$seasonNumber');
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Bgm implements BangumiService {
  final events = <String>[];
  @override
  Future<List<BangumiSubjectCandidate>> searchSubjects(
    String keyword, {
    RequestPriority priority = RequestPriority.background,
  }) async {
    await Future<void>.value();
    return const [
      BangumiSubjectCandidate(id: 1, name: 'Clannad', platform: 'TV'),
      BangumiSubjectCandidate(id: 2, name: 'Clannad', platform: 'TV'),
    ];
  }

  @override
  Future<BangumiSubjectCandidate?> getSubjectDetail(
    int subjectId, {
    RequestPriority priority = RequestPriority.background,
  }) async {
    events.add('detail$subjectId');
    await Future<void>.value();
    events.add('done$subjectId');
    return BangumiSubjectCandidate(
      id: subjectId,
      name: 'Clannad',
      summary: 'full',
    );
  }

  @override
  Future<List<BangumiEpisodeEntry>> getSubjectEpisodes(
    int subjectId, {
    int? type = 0,
    int limit = 100,
    RequestPriority priority = RequestPriority.background,
  }) async {
    events.add('episodes$subjectId');

    return [
      BangumiEpisodeEntry(
        id: subjectId,
        name: 'episode',
        sort: subjectId.toDouble(),
      ),
    ];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('绑定时并行读取已知季与图集，图集失败保留轻量详情', () async {
    for (final fail in [false, true]) {
      final tmdb = _Tmdb()..fail = fail;
      final result = await ScrapeCandidateFetcher(tmdb).fetchBindingMetadata(
        folder: folder,
        detail: const TmdbWorkDetail(
          tmdbId: 1,
          mediaType: TmdbMediaType.tv,
          title: 'Clannad',
          imagesLoaded: false,
        ),
        seasons: {0, 1},
        matchedSeason: 1,
      );
      expect(result.detail.imagesLoaded, !tmdb.fail);
      expect(result.seasonDetails.keys, [1, 0]);

      expect(tmdb.events, ['images', 'season1', 'season0', 'hydrated']);
    }
  });
  test('补拉图集解析后引用的季，主季优先且不重复', () async {
    final tmdb = _Tmdb();
    final result = await ScrapeCandidateFetcher(tmdb).fetchBindingMetadata(
      folder: folder,
      detail: const TmdbWorkDetail(
        tmdbId: 1,
        mediaType: TmdbMediaType.tv,
        title: 'Clannad',
        imagesLoaded: false,
      ),
      seasons: {0, 2},
    );
    expect(result.seasonDetails.keys, [1, 2, 0]);
    expect(tmdb.events, [
      'images',
      'season2',
      'season0',
      'hydrated',
      'season1',
    ]);
  });
  test('竞争候选详情与分集并行，先到的集号在补全详情后保留', () async {
    final bgm = _Bgm();
    final results = await ScrapeCandidateFetcher(
      _Tmdb(),
      bangumiService: bgm,
    ).fetchBangumiCandidates(folder);
    expect(results.map((e) => e.summary), ['full', 'full']);
    expect(results.map((e) => e.firstEpisodeSort), [1, 2]);

    expect(
      bgm.events.indexOf('episodes2'),
      lessThan(bgm.events.indexOf('done1')),
    );
  });
}
