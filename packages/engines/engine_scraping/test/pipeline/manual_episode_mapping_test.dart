import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

const _items = [
  BangumiEpisodeEntry(id: 7, ep: 1, sort: 13, name: '本季第一话'),
  BangumiEpisodeEntry(id: 8, ep: 1.5, sort: 1.5, name: '特别篇'),
  BangumiEpisodeEntry(id: 9, ep: 13, sort: 25, name: '本季第十三话'),
];
Future<LibraryRepository> _seed(
  Map<String, String> files, {
  bool existing = false,
  LibraryRepository? storage,
}) async {
  final repo = storage ?? openTestScrapeDatabase().repository;
  await repo.upsertMediaSource(
    const MediaSource(
      id: 's',
      label: '测试',
      kind: MediaSourceKind.local,
      location: 'D:/fixture',
    ),
  );
  await repo.upsertWork(const Work(id: 'w', title: '作品', bangumiId: 73));
  if (existing) {
    await repo.upsertEpisode(
      const Episode(
        id: 'original',
        workId: 'w',
        seasonNumber: 1,
        episodeNumber: 1,
        title: '旧集名',
        stillPath: '/old.jpg',
      ),
    );
  }
  for (final file in files.entries) {
    await repo.upsertMediaVariant(
      MediaVariant(
        id: file.key,
        sourceId: 's',
        workId: 'w',
        fileSize: 100,
        episodeId: existing && file.key == 'a' ? 'original' : null,
        relativePath: '作品/${file.value}',
        fileName: file.value,
      ),
    );
  }
  return repo;
}

Future<Map<String, Episode>> _bind(
  LibraryRepository repo, {
  int start = 1,
  Map<String, ({int season, int episode})>? overrides,
  int subject = 73,
  bool hybrid = false,
  List<BangumiEpisodeEntry> episodes = _items,
}) async {
  final binding = await ManualWorkBinding.begin(repo, 'w');
  final updated = binding.build(
    subject: BangumiSubjectCandidate(id: subject, name: '作品'),
    tmdb: hybrid
        ? const TmdbWorkDetail(
            tmdbId: 91,
            mediaType: TmdbMediaType.tv,
            title: '作品',
          )
        : null,
    seasonNumber: 1,
  );
  await binding.commitWithEpisodes(
    updated,
    bangumiEpisodes: episodes,
    startEpisodeNumber: start,
    customSlots: overrides,
  );
  final byId = {for (final ep in await repo.getEpisodesByWork('w')) ep.id: ep};
  return {
    for (final v in await repo.getVariantsByWork('w')) v.id: byId[v.episodeId]!,
  };
}

Future<void> _watch(
  LibraryRepository repo, {
  String episode = 'original',
  String id = 'a',
  int seconds = 243,
}) async {
  await repo.recordPlayback(
    PlaybackRecord(
      id: 'w::$episode',
      workId: 'w',
      episodeId: episode,
      variantId: id,
      seasonNumber: 1,
      episodeNumber: 1,
      episodeTitle: '原始标题',
      sourceType: MediaSourceKind.local,
      playedAt: DateTime.utc(2026, 1, 1, 0, 0, seconds),
      positionSeconds: seconds,
      durationSeconds: 1200,
      isCompleted: false,
    ),
  );
}

void main() {
  test('单个最大合法集号无需展开区间即可绑定', () async {
    final repo = await _seed({'a': '作品 - 01.mkv'}, existing: true);
    const last = 0x7fffffffffffffff;
    final result = await _bind(repo, start: last);
    expect(result['a']?.episodeNumber, last);
  });
  test('无法分配自动补号时不会回绕成负数', () async {
    final repo = await _seed({
      'a': '作品 - 01.mkv',
      'b': '作品.mkv',
    }, existing: true);
    await expectLater(_bind(repo, start: 0x7fffffffffffffff), throwsStateError);
    expect((await repo.findVariantById('a'))!.episodeId, 'original');
  });
  test('自动补号跳过已显式按区间占用的集数', () async {
    final repo = await _seed({
      'a': '作品 - 01-03.mkv',
      'b': '作品.mkv',
      'c': '作品 - 04.mkv',
    }, existing: true);
    final rows = await _bind(repo, start: 6);
    expect(rows['a']?.episodeNumberEnd, 8);
    expect(rows['b']?.episodeNumber, 10);
    expect(rows['c']?.episodeNumber, 9);
  });
  for (final hybrid in [false, true]) {
    test('手动绑定改号后原文件的断点应指向新的分集 $hybrid', () async {
      final repo = await _seed({'a': '作品 - 01.mkv'}, existing: true);
      await _watch(repo);
      final mapped = await _bind(repo, hybrid: hybrid, start: 13);
      expect(mapped['a']?.episodeNumber, 13);
      expect(await repo.getEpisodesByWork('w'), hasLength(1));
      final record = (await repo.getPlaybacksByWork('w')).single;
      expect(record.episodeId, mapped['a']!.id);
      expect(record.episodeNumber, 13);
      expect(record.episodeTitle, '本季第十三话');
      expect(record.positionSeconds, 243);
      expect(record.variantId, 'a');
    });
  }
  test('绑定时互换两个分集会同步交换各自进度', () async {
    final repo = await _seed({
      'a': '作品 - 01.mkv',
      'b': '作品 - 02.mkv',
    }, existing: true);
    final byFile = await _bind(repo);
    await _watch(repo);
    await _watch(repo, episode: byFile['b']!.id, id: 'b', seconds: 512);
    final moved = await _bind(
      repo,
      overrides: {'a': (season: 1, episode: 2), 'b': (season: 1, episode: 1)},
    );
    final history = await repo.getPlaybacksByWork('w');
    expect(history, hasLength(2));
    for (final rec in history) {
      expect(rec.episodeId, moved[rec.variantId]!.id);
      expect(rec.positionSeconds, rec.variantId == 'a' ? 243 : 512);
    }
  });
  test('保存断点失败时手动绑定与分集整体撤回', () async {
    final db = openTestScrapeDatabase();
    final repo = await _seed(
      {'a': '作品 - 01.mkv'},
      existing: true,
      storage: db.repository,
    );
    await _watch(repo);
    db.bundle.userState.engine.execute("""
      CREATE TRIGGER fail_bind_record BEFORE INSERT ON playback_records
      BEGIN SELECT RAISE(ABORT, 'bind record failed'); END;
    """);
    await expectLater(
      _bind(repo, subject: 91, start: 13),
      throwsA(
        predicate<Object>(
          (err) => err.toString().contains('bind record failed'),
        ),
      ),
    );
    expect((await repo.findWorkById('w'))!.bangumiId, 73);
    expect((await repo.findVariantById('a'))!.episodeId, 'original');
    expect((await repo.getEpisodesByWork('w')).single.id, 'original');
    expect((await repo.getPlaybacksByWork('w')).single.episodeId, 'original');
  });
  test('其他作品占用目标分集主键时不得抢走它', () async {
    final repo = await _seed({'a': '作品 - 01.mkv'}, existing: true);
    await repo.upsertWork(const Work(id: 'other', title: '另一部作品'));
    final occupied = ScrapeWorkPersister.deterministicId('w::main:1:8::');
    await repo.upsertEpisode(
      Episode(
        id: occupied,
        workId: 'other',
        seasonNumber: 1,
        episodeNumber: 22,
        title: '独立分集',
      ),
    );
    await expectLater(_bind(repo, start: 8), throwsStateError);
    expect((await repo.getEpisodesByWork('other')).single.title, '独立分集');
    expect((await repo.findVariantById('a'))!.episodeId, 'original');
  });
  test('同作品旧分集占用派生标识时仍能区分两个集号', () async {
    final repo = await _seed({
      'a': '作品 - 01.mkv',
      'b': '作品 - 02.mkv',
      'c': '作品 - 01.mp4',
    });
    final occupied = ScrapeWorkPersister.deterministicId('w::main:1:8::');
    await repo.upsertEpisode(
      Episode(id: occupied, workId: 'w', seasonNumber: 1, episodeNumber: 9),
    );
    final rows = await _bind(repo, start: 8);
    expect(rows['a']!.episodeNumber, 8);
    expect(rows['c']!.id, rows['a']!.id);
    expect(rows['b']!.episodeNumber, 9);
    expect(rows['b']!.id, occupied);
    expect(rows['a']!.id, isNot(occupied));
  });
  test('手动指定不存在的文件不会悄悄忽略并重新编号', () async {
    final repo = await _seed({'a': '作品 - 02.mkv'}, existing: true);
    await expectLater(
      _bind(repo, overrides: {'deleted': (season: 1, episode: 7)}),
      throwsStateError,
    );
    expect((await repo.findVariantById('a'))!.episodeId, 'original');
  });
  for (final start in [0, -1, 0x7ffffffffffffffe]) {
    test('手动绑定拒绝无效起点和溢出的区间 $start', () async {
      final repo = await _seed({'a': '作品 - 01-03.mkv'}, existing: true);
      await expectLater(_bind(repo, start: start), throwsStateError);
      expect((await repo.findVariantById('a'))!.episodeId, 'original');
    });
  }
  for (final hybrid in [false, true]) {
    test('绑定时季内编号优先，半集不挤占正片，缺集不按列表位置错配 · $hybrid', () async {
      final repo = await _seed({
        'a': '作品 - 01.mkv',
        'b': '作品 - 02.mkv',
        'c': '作品 - 13.mkv',
        'd': '作品 - 01.mp4',
      }, existing: true);
      final byFile = await _bind(repo, hybrid: hybrid);
      expect(byFile['a']?.title, '本季第一话');
      expect(byFile['b']?.title, '第 2 话');
      expect(byFile['c']?.title, '本季第十三话');
      expect(byFile['d']?.id, 'original');
      expect(byFile['d']?.stillPath, '/old.jpg');
      expect(await repo.getEpisodesByWork('w'), hasLength(3));
    });
    test('合并文件和同起始集的单文件不能共用一个集号范围 · $hybrid', () async {
      final repo = await _seed({
        'a': '作品 - 01.mkv',
        'b': '作品 - 01-02.mkv',
        'c': '作品 - 03.mkv',
      }, existing: true);
      final byFile = await _bind(repo, hybrid: hybrid);
      expect(byFile['a']?.id, 'original');
      expect(byFile['b']?.episodeNumber, 1);
      expect(byFile['b']?.episodeNumberEnd, 2);
      expect(byFile['b']?.id, isNot('original'));
      expect(byFile['c']?.episodeNumber, 3);
    });
    test('更换为其他作品不沿用旧剧照和集名 · $hybrid', () async {
      final repo = await _seed({'a': '作品 - 01.mkv'}, existing: true);
      final byFile = await _bind(
        repo,
        hybrid: hybrid,
        subject: 79,
        episodes: const [],
      );
      expect(byFile['a']?.title, isNot('旧集名'));
      expect(byFile['a']?.stillPath, isNull);
    });
    test('只有片头片尾时不能作为正片推送进度 · $hybrid', () async {
      final repo = await _seed({'op': 'NCOP 01.mkv', 'ed': 'NCED 01.mkv'});
      final byFile = await _bind(repo, hybrid: hybrid);
      expect(
        byFile.values.map((v) => v.category),
        everyElement(EpisodeCategory.extra),
      );
      expect(byFile['op']?.id, isNot(byFile['ed']?.id));
    });
  }
  test('指定偏移保留缺集且不按文件名把第十集排在第二集之前', () async {
    final repo = await _seed({
      'one': '作品 - 01.mkv',
      'two': '作品 - 02.mkv',
      'ten': '作品 - 10.mkv',
    });
    final byFile = await _bind(repo, hybrid: true, start: 13);
    expect(byFile['one']?.episodeNumber, 13);
    expect(byFile['two']?.episodeNumber, 14);
    expect(byFile['ten']?.episodeNumber, 22);
  });
  test('指定另一集后不沿用原集主键，不影响其余文件自动识别', () async {
    final repo = await _seed({
      'a': '作品 - 01.mkv',
      'b': '作品 - 03.mkv',
    }, existing: true);
    final byFile = await _bind(
      repo,
      hybrid: true,
      overrides: {'a': (season: 1, episode: 8)},
    );
    expect(byFile['a']?.episodeNumber, 8);
    expect(byFile['a']?.id, isNot('original'));
    expect(byFile['a']?.stillPath, isNull);
    expect(byFile['b']?.episodeNumber, 3);
  });

  for (final number in [2, 13]) {
    test('自动刮削本季第$number集不会把小数集号或其他集的总序号当成本季编号', () async {
      final repo = openTestScrapeDatabase().repository;
      await repo.upsertMediaSource(
        const MediaSource(
          id: 's',
          label: '测试',
          kind: MediaSourceKind.local,
          location: 'D:/fixture',
        ),
      );
      const work = Work(id: 'w', title: '作品', bangumiId: 73);
      await repo.upsertWork(work);
      final name = '作品 - ${number.toString().padLeft(2, '0')}.mkv';
      final folder = DirectoryGrouper.groupFiles(
        sourceId: 's',
        files: [
          ScannedFileInput(
            relativePath: '作品/$name',
            fileName: name,
            fileSize: 1,
            assetKind: AssetKind.video,
          ),
        ],
      ).single;
      await ScrapeWorkPersister(repo).syncEpisodesAndVariants(
        work: work,
        folder: folder,
        tmdbEpisodes: const [],
        bangumiEpisodes: _items,
      );
      final episode = (await repo.getEpisodesByWork('w')).single;
      expect(episode.episodeNumber, number);
      if (number == 13) {
        expect(episode.title, '本季第十三话');
      } else {
        expect(episode.title, isNot('特别篇'));
      }
    });
  }
}
