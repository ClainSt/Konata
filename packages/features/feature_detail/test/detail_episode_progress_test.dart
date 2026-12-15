import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/detail_test_fixtures.dart';

void main() {
  late DetailTestHarness harness;
  late WorkDetailController controller;
  late KonataDatabaseBundle db;
  late Episode original;
  const work = WorkId.trusted('w');
  const src = SourceId.trusted('source');
  const ep = EpisodeId.trusted('e1');
  final events = <EpisodeCompletionChangedEvent>[];

  void putWork({int subject = 101, String title = '第一部'}) {
    db.library.works.upsert(
      WorkRecord(
        id: work,
        title: title,
        bangumiId: subject,
        tmdbMediaType: TmdbMediaType.tv,
      ),
    );
  }

  void putSource([String path = 'D:/测试一']) {
    db.library.mediaSources.upsert(
      MediaSourceRecord(
        id: src,
        kind: MediaSourceKind.local,
        label: '本地',
        location: path,
      ),
    );
  }

  void putEp(int i, {int? number, int? end, String? title}) {
    db.library.episodes.upsert(
      EpisodeRecord(
        id: EpisodeId('e$i'),
        workId: work,
        seasonNumber: 1,
        episodeNumber: number ?? i,
        episodeNumberEnd: end,
        title: title ?? '第 $i 集',
      ),
    );
  }

  void putVideo(int i, {String? name, int size = 100}) {
    final filename = name ?? 'episode-$i.mkv';
    db.library.mediaVariants.upsert(
      MediaVariantRecord(
        id: VariantId('v$i'),
        workId: work,
        episodeId: EpisodeId('e$i'),
        sourceId: src,
        relativePath: filename,
        fileName: filename,
        fileSize: size,
        assetKind: AssetKind.video,
      ),
    );
  }

  void insert(
    String id,
    int i, {
    bool foreign = false,
    bool deleted = false,
    bool audio = false,
    int time = 10,
    bool done = false,
    String? variant,
  }) {
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: id,
        workId: foreign ? const WorkId.trusted('other') : work,
        episodeId: EpisodeId(audio ? 'cd::track' : 'e$i'),
        variantId: VariantId(variant ?? 'v$i'),
        playedAtMs: time,
        updatedAtMs: time,
        deletedAtMs: deleted ? time : null,
        positionSeconds: 73,
        durationSeconds: 1370,
        isCompleted: done,
      ),
    );
  }

  setUp(() async {
    events.clear();
    harness = await DetailTestHarness.create();
    db = harness.databases;
    putSource();
    putWork();
    for (var i = 1; i <= 3; i++) {
      putEp(i);
      putVideo(i);
    }
    controller = harness.createController(work);
    final bundle = await controller.load();
    original = bundle!.episodes.firstWhere((e) => e.id == 'e1');
    final subscription = harness.domainEventBus
        .on<EpisodeCompletionChangedEvent>()
        .listen(events.add);
    addTearDown(subscription.cancel);
  });

  for (final mode in ['改集号', '合并集', '更换文件', '替换内容', '改源', '改绑', '改标题']) {
    test('详情页旧分集操作需要核对编号和文件 · $mode', () async {
      switch (mode) {
        case '改集号':
          putEp(1, number: 4);
        case '合并集':
          putEp(1, end: 3);
        case '更换文件':
          putVideo(1, name: 'new.mkv');
        case '替换内容':
          putVideo(1, size: 200);
        case '改源':
          putSource('D:/测试二');
        case '改绑':
          putWork(subject: 102);
        case '改标题':
          putEp(1, title: '新标题');
          putWork(title: '新作品名');
      }
      if (mode == '改标题') {
        final row = await controller.markEpisodeWatched(original);
        expect(row.episodeTitle, '新标题');
        expect(row.isCompleted, isTrue);
      } else {
        await expectLater(
          controller.markEpisodeWatched(original),
          throwsStateError,
        );
        await Future<void>.delayed(Duration.zero);
        expect(events, isEmpty);
        expect(db.userState.playbackRecords.listRecent(), isEmpty);
      }
    });
  }

  for (final all in [false, true]) {
    test('标记已看时已有同名主键属于别作或保留删除标记 · 整部 $all', () async {
      insert('w::e1', 1, foreign: true);
      insert('w::e1~1', 1, foreign: true, deleted: true);
      if (all) {
        await controller.markAllMainEpisodesWatched();
      } else {
        final marked = await controller.markEpisodeWatched(original);
        expect(marked.id, 'w::e1~2');
      }
      final records = db.userState.playbackRecords;
      expect(records.findLatestByEpisode(ep, workId: work)?.id, 'w::e1~2');
      final unrelated = records.listAllWithTombstones().where(
        (r) => r.workId.value == 'other',
      );
      expect(unrelated, hasLength(2));
      expect(unrelated.where((r) => r.isDeleted), hasLength(1));
      expect(
        unrelated.every((r) => !r.isCompleted && r.positionSeconds == 73),
        isTrue,
      );
    });
  }

  test('同一批待写记录的后备主键不得与下一集主键相撞', () async {
    insert('w::e1', 1, foreign: true);
    const near = EpisodeId.trusted('e1~1');
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: near,
        workId: work,
        seasonNumber: 1,
        episodeNumber: 4,
      ),
    );
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('v4'),
        workId: work,
        episodeId: near,
        sourceId: src,
        relativePath: '04.mkv',
        fileName: '04.mkv',
        fileSize: 99,
        assetKind: AssetKind.video,
      ),
    );
    await controller.markAllMainEpisodesWatched();
    final active = db.userState.playbackRecords.listRecent().where(
      (r) => r.workId == work,
    );
    expect(
      active.map((r) => r.episodeId.value),
      unorderedEquals(['e1', 'e2', 'e3', 'e1~1']),
    );
    expect(active.map((r) => r.id).toSet(), hasLength(4));
    expect(
      db.userState.playbackRecords
          .findLatestByEpisode(ep, workId: const WorkId.trusted('other'))
          ?.id,
      'w::e1',
    );
  });

  for (final all in [false, true]) {
    test('最新记录的版本已移走，不丢失仍可播放版本的断点 · 整部 $all', () async {
      insert('valid', 1, time: 10);
      insert('obsolete', 1, variant: 'not-here', time: 20);
      if (all) {
        await controller.markAllMainEpisodesWatched();
      } else {
        await controller.markEpisodeWatched(original);
      }
      final current = db.userState.playbackRecords.findLatestByEpisode(
        ep,
        workId: work,
      )!;
      expect(current.id, 'valid');
      expect(current.positionSeconds, 73);
      expect(current.durationSeconds, 1370);
      expect(current.variantId.value, 'v1');
      expect(current.isCompleted, isTrue);
    });
  }

  test('菜单打开后页面自动刷新，仍须使用点击时看到的版本信息', () async {
    final seen = controller.bundle!;
    putVideo(1, name: 'elsewhere.mkv');
    await controller.load();
    await expectLater(
      controller.markEpisodeWatched(original, displayed: seen),
      throwsStateError,
    );
    expect(db.userState.playbackRecords.listRecent(), isEmpty);
    final updated = await controller.markEpisodeWatched(
      controller.bundle!.episodes.firstWhere((e) => e.id == 'e1'),
    );
    expect(updated.isCompleted, isTrue);
  });

  test('批量标记写入中断时全部回滚，不派发未提交事件', () async {
    db.userState.engine.execute(
      "CREATE TRIGGER fail_second BEFORE INSERT ON playback_records WHEN (SELECT count(*) FROM playback_records)>0 BEGIN SELECT RAISE(ABORT,'写入中断'); END;",
    );
    await expectLater(
      controller.markAllMainEpisodesWatched(),
      throwsA(anything),
    );
    await Future<void>.delayed(Duration.zero);
    expect(events, isEmpty);
    expect(db.userState.playbackRecords.listRecent(), isEmpty);
  });

  test('批量操作每批只发布一次历史变更，重试已完成集不再通知追番', () async {
    insert('old', 1, done: true);
    var notices = 0;
    final sub = db.userState.playbackRecords.watchChanges().skip(1).listen((_) {
      notices++;
    });
    addTearDown(sub.cancel);
    await controller.markAllMainEpisodesWatched();
    await controller.markAllMainEpisodesWatched();
    await Future<void>.delayed(Duration.zero);
    expect(events.map((e) => e.episodeId.value), unorderedEquals(['e2', 'e3']));
    expect(notices, 1);
    expect(db.userState.playbackRecords.findLatestByEpisode(ep)?.id, 'old');
  });

  test('单部清空保留同步删除标记，不清除其他作品历史', () async {
    insert('one', 1);
    insert('two', 2);
    insert('already', 3, deleted: true);
    insert('other', 1, foreign: true);
    await controller.clearWorkPlaybackHistory();
    final rows = db.userState.playbackRecords.listAllWithTombstones();
    expect(rows, hasLength(4));
    expect(
      rows.where((r) => r.isDeleted).map((r) => r.id),
      unorderedEquals(['one', 'two', 'already']),
    );
    expect(rows.firstWhere((r) => r.id == 'already').deletedAtMs, 10);
    expect(rows.firstWhere((r) => r.id == 'other').isDeleted, isFalse);
  });
}
