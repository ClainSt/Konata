import 'dart:async';
import 'dart:io';

import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/detail_test_fixtures.dart';

const _work = WorkId.trusted('w1');
const _source = SourceId.trusted('local');
const _series = SeriesGroupId.trusted('family');

void _seed(KonataDatabaseBundle db, {int count = 2, int seasons = 2}) {
  final lib = db.library;
  lib.mediaSources.upsert(
    const MediaSourceRecord(
      id: _source,
      kind: MediaSourceKind.local,
      label: '本地',
      location: 'D:/fixture',
    ),
  );
  lib.seriesGroups.upsert(const SeriesGroupRecord(id: _series, title: '系列'));
  lib.engine.runTransaction((tx) {
    for (var i = 1; i <= seasons; i++) {
      final work = WorkId('w$i');
      lib.works.upsertInTx(
        tx,
        WorkRecord(
          id: work,
          title: '作品$i',
          seriesId: _series,
          seriesOrder: i,
          matchedSeason: i,
          tmdbMediaType: TmdbMediaType.tv,
          tmdbId: 123,
        ),
      );
      for (var j = 0; j <= count; j++) {
        final name = 'w$i-e$j';
        final ep = EpisodeId(name);
        lib.episodes.upsertInTx(
          tx,
          EpisodeRecord(
            id: ep,
            workId: work,
            seasonNumber: i,
            episodeNumber: j,
            title: '分集$j',
            category: j == 0 ? EpisodeCategory.extra : EpisodeCategory.main,
          ),
        );
        for (final suffix in ['a', 'b']) {
          final id = '$name-$suffix';
          lib.mediaVariants.upsertInTx(
            tx,
            MediaVariantRecord(
              id: VariantId(id),
              workId: work,
              sourceId: _source,
              episodeId: ep,
              fileName: '$id.mkv',
              relativePath: '目录$i/$id.mkv',
              fileSize: 500,
              assetScope: j == 0
                  ? SupplementaryAssetScope.seriesShared
                  : SupplementaryAssetScope.workExclusive,
              externalSubtitles: ['$id.srt', '$id.ass'],
            ),
          );
        }
      }
      for (final kind in [AssetKind.cdAlbum, AssetKind.scanGallery]) {
        final id = 'w$i-${kind.name}';
        lib.mediaVariants.upsertInTx(
          tx,
          MediaVariantRecord(
            id: VariantId(id),
            workId: work,
            sourceId: _source,
            fileName: id,
            relativePath: '目录$i/$id',
            fileSize: 90,
            assetKind: kind,
            assetScope: SupplementaryAssetScope.seriesShared,
          ),
        );
      }
    }
  });
  _save(db, 12, work: 'w2', episode: 'w2-e0');
}

void _save(
  KonataDatabaseBundle db,
  int progress, {
  String work = 'w1',
  String episode = 'w1-e1',
}) {
  db.userState.playbackRecords.upsert(
    PlaybackRecordEntity(
      id: '$work::$episode',
      workId: WorkId(work),
      episodeId: EpisodeId(episode),
      variantId: VariantId('$episode-a'),
      playedAtMs: 1000 + progress,
      positionSeconds: progress,
      durationSeconds: 1500,
    ),
  );
}

Future<WorkDetailBundle> _next(
  WorkDetailController controller,
  void Function() change,
) async {
  final done = Completer<WorkDetailBundle>();
  void listen() {
    if (done.isCompleted) return;
    if (controller.loadError case final Object error) {
      done.completeError(error);
    } else if (controller.bundle case final WorkDetailBundle bundle) {
      done.complete(bundle);
    }
  }

  controller.addListener(listen);
  try {
    change();
    return await done.future.timeout(const Duration(seconds: 4));
  } finally {
    controller.removeListener(listen);
  }
}

void main() {
  test('事务内手动读取可预览修改，页面和监听者不能收到随后回滚的目录', () async {
    final h = await DetailTestHarness.create();
    final db = h.databases;
    _seed(db);
    final ctrl = h.createController(_work);
    final original = (await ctrl.load())!;
    final published = <String?>[];
    ctrl.addListener(() => published.add(ctrl.bundle?.work.title));
    final failure = StateError('放弃编辑');
    await expectLater(
      h.repository.runInTransaction<void>(() async {
        db.library.engine.execute(
          "UPDATE works SET title='不应发布' WHERE id='w1'",
        );
        final preview = await ctrl.load();
        expect(preview?.work.title, '不应发布');
        throw failure;
      }),
      throwsA(same(failure)),
    );
    expect(ctrl.bundle, same(original));
    expect(published, isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 140));
    expect(ctrl.bundle?.work.title, '作品1');
    expect(published, isNot(contains('不应发布')));
  });

  for (final delete in [false, true]) {
    test('手动读取等待扩展期间作品被${delete ? '删除' : '改名'}，返回和发布都不能是旧结果', () async {
      final h = await DetailTestHarness.create();
      final db = h.databases;
      _seed(db);
      final entered = Completer<void>();
      final release = Completer<void>();
      var calls = 0;
      final ctrl = h.createController(
        _work,
        detailTabs: [
          DetailTabContribution(
            id: 'slow',
            label: '慢回调',
            iconKey: 'tab',
            order: 1,
            viewBuilder: (_) => throw StateError('无需绘制'),
            isVisibleForWork: (_) async {
              if (++calls == 1) {
                entered.complete();
                await release.future;
              }
              return true;
            },
          ),
        ],
      );
      final published = <String?>[];
      ctrl.addListener(() => published.add(ctrl.bundle?.work.title));
      final load = ctrl.load();
      await entered.future.timeout(const Duration(seconds: 2));
      db.library.engine.execute(
        delete
            ? "UPDATE works SET deleted_at_ms=2100 WHERE id='w1'"
            : "UPDATE works SET title='新标题' WHERE id='w1'",
      );
      release.complete();
      final result = await load.timeout(const Duration(seconds: 2));
      final title = delete ? null : '新标题';
      expect(result?.work.title, title);
      expect(ctrl.bundle?.work.title, title);
      expect(published, [title]);
      expect(ctrl.isLoading, isFalse);
      expect(ctrl.loadError, isNull);
    });
  }

  test('其他任务的事务回滚后手动载入不提前返回，也不重复发布', () async {
    final h = await DetailTestHarness.create();
    final db = h.databases;
    _seed(db);
    final ctrl = h.createController(_work);
    final gate = Completer<void>();
    final entered = Completer<void>();
    final failure = StateError('取消');
    final write = expectLater(
      h.repository.runInTransaction<void>(() async {
        db.library.engine.execute("UPDATE works SET title='临时' WHERE id='w1'");
        entered.complete();
        await gate.future;
        throw failure;
      }),
      throwsA(same(failure)),
    );
    await entered.future.timeout(const Duration(seconds: 2));
    final published = <String?>[];
    ctrl.addListener(() => published.add(ctrl.bundle?.work.title));
    var returned = false;
    final load = ctrl.load().whenComplete(() => returned = true);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final early = returned;
    gate.complete();
    await write;
    expect(early, isFalse);
    expect((await load)?.work.title, '作品1');
    await Future<void>.delayed(const Duration(milliseconds: 140));
    expect(published, ['作品1']);
    expect(ctrl.loadError, isNull);
  });

  test('仅进度刷新复用只读目录，重算扩展、共享特典历史与两个季度的独立缓存', () async {
    final h = await DetailTestHarness.create();
    final db = h.databases;
    _seed(db);
    bool show = false;
    int tabs = 0, actions = 0;
    final ctrl = h.createController(
      _work,
      detailTabs: [
        DetailTabContribution(
          id: 'tab',
          label: '标签',
          iconKey: 'tab',
          order: 1,
          viewBuilder: (_) => throw StateError('无需构建控件'),
          isVisibleForWork: (work) {
            tabs++;
            return show;
          },
        ),
      ],
      detailActions: [
        DetailActionContribution(
          id: 'action',
          label: '操作',
          iconKey: 'action',
          order: 1,
          onInvoke: (_) {},
          isEnabledForWork: (work) {
            actions++;
            return show;
          },
        ),
      ],
    );
    final first = (await ctrl.load())!;
    expect(first.visibleTabs, isEmpty);
    expect(first.gearMenuActions, isEmpty);
    expect(() => first.variants.clear(), throwsUnsupportedError);
    expect(() => first.episodes.clear(), throwsUnsupportedError);
    expect(() => first.sourcesById.clear(), throwsUnsupportedError);
    expect(() => first.cdVariants.clear(), throwsUnsupportedError);
    expect(
      () => first.editableSupplementaryItems.clear(),
      throwsUnsupportedError,
    );
    expect(() => first.variantsByEpisodeId.clear(), throwsUnsupportedError);
    expect(
      () => first.variantsForEpisode('w1-e1').clear(),
      throwsUnsupportedError,
    );
    expect(
      () => first.variantsForEpisode('w2-e0').first.externalSubtitles.clear(),
      throwsUnsupportedError,
    );

    for (final i in [1, 2]) {
      db.cache.artworkNegativeCache.upsert(
        ArtworkNegativeCacheRecord(
          workId: WorkId('w$i'),
          slot: ArtworkSlot.logo,
          probedSourceMask: i,
          negativeUntilMs: 11000 + i,
          updatedAtMs: 1000,
        ),
      );
    }
    db.cache.scrapeCandidates.replaceForWork(_work, const [
      ScrapeCandidateRecord(
        workId: _work,
        rank: 1,
        tmdbId: 901,
        mediaType: TmdbMediaType.tv,
        title: '新候选',
        score: 98.5,
      ),
    ]);
    show = true;
    final latest = await _next(ctrl, () {
      _save(db, 35);
      _save(db, 51, work: 'w2', episode: 'w2-e0');
    });
    expect(latest.episodes, same(first.episodes));
    expect(latest.variantsByEpisodeId, same(first.variantsByEpisodeId));
    expect(latest.sourcesById, same(first.sourcesById));
    expect(
      latest.editableSupplementaryItems,
      same(first.editableSupplementaryItems),
    );
    expect(latest.playbackByEpisodeId['w2-e0']!.positionSeconds, 51);
    expect(first.playbackByEpisodeId['w2-e0']!.positionSeconds, 12);
    expect(latest.resumePlan?.startSeconds, 35);
    expect(latest.visibleTabs.single.id, 'tab');
    expect(latest.gearMenuActions.single.id, 'action');
    expect(latest.work.logoNegativeMask, 1);
    expect(latest.seriesMembers.map((w) => w.logoNegativeMask), [1, 2]);
    expect(latest.scrapeCandidates.single.title, '新候选');
    await db.resetCacheDatabase();
    show = false;
    final cleared = await _next(ctrl, () => _save(db, 75));
    expect(cleared.variants, same(first.variants));
    expect(cleared.scrapeCandidates, isEmpty);
    expect(cleared.seriesMembers.map((w) => w.logoNegativeMask), [0, 0]);
    expect(cleared.visibleTabs, isEmpty);
    expect(cleared.gearMenuActions, isEmpty);
    expect([tabs, actions], [3, 3]);
    final manual = (await ctrl.load())!;
    expect(manual.episodes, isNot(same(cleared.episodes)));
    expect(manual.resumePlan?.startSeconds, 75);
  });

  test('手动、媒体库和领域事件优先于进度防抖，未发通知的写入也不能复用上次数据', () async {
    final h = await DetailTestHarness.create();
    final db = h.databases;
    _seed(db);
    final ctrl = h.createController(_work);
    final initial = (await ctrl.load())!;
    final changed = await _next(ctrl, () {
      db.library.engine.changeBus.notifyTables({'episodes'});
      _save(db, 34);
    });
    expect(changed.episodes, isNot(same(initial.episodes)));
    final merged = await _next(ctrl, () {
      _save(db, 35);
      h.domainEventBus.publish(
        const LibraryWorkChangedEvent(
          workId: WorkId.trusted('w2'),
          reason: 'merged',
          occurredAtMs: 1234,
        ),
      );
      _save(db, 36);
    });
    expect(merged.episodes, isNot(same(changed.episodes)));
    expect(merged.latestPlayback?.positionSeconds, 36);
    db.library.engine.execute(
      "UPDATE episodes SET title='外部修订' WHERE id='w1-e1'",
    );
    final silent = await _next(ctrl, () => _save(db, 42));
    expect(silent.episodes.first.title, '外部修订');
    expect(silent.variants, isNot(same(merged.variants)));
    db.library.engine.execute(
      "UPDATE media_variants SET asset_scope='workExclusive' WHERE work_id='w2'",
    );
    final exclusive = await _next(ctrl, () => _save(db, 55));
    expect(exclusive.playbackByEpisodeId.containsKey('w2-e0'), isFalse);
    expect(exclusive.variantsForEpisode('w2-e0'), isEmpty);
    expect(
      exclusive.editableSupplementaryItems.where((e) => e.ownerWorkId == 'w2'),
      hasLength(4),
    );
    expect(exclusive.visibleScanCount, 1);
    expect(exclusive.cdVariants, hasLength(1));
  });

  test('事务中加载的临时目录在回滚后不会成为进度刷新的依据', () async {
    final h = await DetailTestHarness.create();
    final db = h.databases;
    _seed(db);
    final ctrl = h.createController(_work);
    await ctrl.load();
    final rollback = StateError('回滚当前测试事务');
    await expectLater(
      h.repository.runInTransaction<void>(() async {
        db.library.engine.execute(
          "UPDATE episodes SET title='临时分集' WHERE id='w1-e1'",
        );
        final inside = await ctrl.load();
        expect(inside!.episodes.first.title, '临时分集');
        throw rollback;
      }),
      throwsA(same(rollback)),
    );
    final restored = await _next(ctrl, () => _save(db, 42));
    expect(restored.episodes.first.title, '分集1');
    expect(restored.resumePlan?.startSeconds, 42);
  });

  test('等待扩展回调时作品被删除，不发布复用中的旧目录', () async {
    final h = await DetailTestHarness.create();
    final db = h.databases;
    _seed(db);
    final entered = Completer<void>(), release = Completer<void>();
    var calls = 0;
    final ctrl = h.createController(
      _work,
      detailTabs: [
        DetailTabContribution(
          id: 'wait',
          label: '等待',
          iconKey: 'tab',
          order: 1,
          viewBuilder: (_) => throw StateError('无需构建控件'),
          isVisibleForWork: (_) async {
            if (++calls == 2) {
              entered.complete();
              await release.future;
            }
            return true;
          },
        ),
      ],
    );
    await ctrl.load();
    final published = <WorkDetailBundle?>[];
    final removed = Completer<void>();
    ctrl.addListener(() {
      published.add(ctrl.bundle);
      if (ctrl.bundle == null && !removed.isCompleted) removed.complete();
    });
    _save(db, 90);
    await entered.future.timeout(const Duration(seconds: 3));
    db.library.engine.execute(
      "UPDATE works SET deleted_at_ms=12345 WHERE id='w1'",
    );
    release.complete();
    await removed.future.timeout(const Duration(seconds: 3));
    expect(ctrl.loadError, isNull);
    expect(published, [null]);
  });

  test('正在刷新时手动重载和后续断点合并为一次完整读取，已释放页面不再发布', () async {
    final h = await DetailTestHarness.create();
    final db = h.databases;
    _seed(db);
    final entered = [Completer<void>(), Completer<void>()];
    final release = [Completer<void>(), Completer<void>()];
    var calls = 0;
    var actionChecks = 0;
    final ctrl = h.createController(
      _work,
      detailActions: [
        DetailActionContribution(
          id: 'action',
          label: '操作',
          iconKey: 'action',
          order: 1,
          onInvoke: (_) {},
          isEnabledForWork: (_) {
            actionChecks++;
            return true;
          },
        ),
      ],
      detailTabs: [
        DetailTabContribution(
          id: 'gate',
          label: '标签',
          iconKey: 'tab',
          order: 1,
          viewBuilder: (_) => throw StateError('无需构建控件'),
          isVisibleForWork: (_) async {
            final n = ++calls;
            if (n == 2 || n == 4) {
              final gate = n == 2 ? 0 : 1;
              entered[gate].complete();
              await release[gate].future;
            }
            return true;
          },
        ),
      ],
    );
    final original = (await ctrl.load())!;
    final published = <WorkDetailBundle?>[];
    ctrl.addListener(() => published.add(ctrl.bundle));
    _save(db, 28);
    await entered[0].future.timeout(const Duration(seconds: 3));
    await ctrl.load();
    _save(db, 47);
    final next = await _next(ctrl, () => release[0].complete());
    expect(next.episodes, isNot(same(original.episodes)));
    expect(next.resumePlan?.startSeconds, 47);
    expect(published, [next]);
    _save(db, 63);
    await entered[1].future.timeout(const Duration(seconds: 3));
    final beforeDispose = actionChecks;
    expect(beforeDispose, greaterThan(0));
    ctrl.dispose();
    release[1].complete();
    await Future<void>.delayed(Duration.zero);
    expect(published, [next]);
    expect(ctrl.bundle, same(next));
    expect(actionChecks, beforeDispose);
    expect(await ctrl.load(), isNull);
  });

  test('完整读取失败后清除复用资格，修复后重新识别当前版本和字幕', () async {
    final h = await DetailTestHarness.create();
    final db = h.databases;
    _seed(db);
    final ctrl = h.createController(_work);
    final before = (await ctrl.load())!;
    void replace(String json) => db.library.engine.execute(
      "UPDATE media_variants SET external_subtitles_json=? WHERE id='w1-e1-a'",
      [json],
    );
    replace('[');
    await expectLater(_next(ctrl, () => _save(db, 60)), throwsFormatException);
    expect(ctrl.bundle, same(before));
    expect(ctrl.loadError, isA<FormatException>());
    replace('["替换.ass"]');
    final next = await _next(ctrl, () => _save(db, 82));
    expect(ctrl.loadError, isNull);
    expect(next.variantsForEpisode('w1-e1').first.externalSubtitles, [
      '替换.ass',
    ]);
    expect(next.resumePlan?.startSeconds, 82);
    expect(next.episodes, isNot(same(before.episodes)));
    final again = await _next(ctrl, () => _save(db, 85));
    expect(again.episodes, same(next.episodes));
  });

  test('自动刷新在等待期间遇到临时删除，回滚后无第二次通知也只发布已提交的作品', () async {
    final h = await DetailTestHarness.create();
    final db = h.databases;
    _seed(db);
    final entered = Completer<void>(), release = Completer<void>();
    var checks = 0;
    final ctrl = h.createController(
      _work,
      detailTabs: [
        DetailTabContribution(
          id: 'pause',
          label: '等待',
          iconKey: 'tab',
          order: 1,
          viewBuilder: (_) => throw StateError('无需构建控件'),
          isVisibleForWork: (_) async {
            if (++checks == 2) {
              entered.complete();
              await release.future;
            }
            return true;
          },
        ),
      ],
    );
    final initial = (await ctrl.load())!;
    final notifications = <WorkDetailBundle?>[];
    final completed = Completer<void>();
    ctrl.addListener(() {
      notifications.add(ctrl.bundle);
      if (!completed.isCompleted) completed.complete();
    });
    _save(db, 78);
    await entered.future.timeout(const Duration(seconds: 3));
    final rollback = StateError('测试取消删除');
    await expectLater(
      h.repository.runInTransaction<void>(() async {
        db.library.engine.execute(
          "UPDATE works SET deleted_at_ms=2000 WHERE id='w1'",
        );
        release.complete();
        await Future<void>.delayed(const Duration(milliseconds: 130));
        expect(ctrl.bundle, same(initial));
        expect(notifications, isEmpty);
        throw rollback;
      }),
      throwsA(same(rollback)),
    );
    await completed.future.timeout(const Duration(seconds: 3));
    expect(ctrl.loadError, isNull);
    expect(notifications, hasLength(1));
    expect(notifications.single?.work.id, 'w1');
    expect(notifications.single?.resumePlan?.startSeconds, 78);
  });

  for (final (count, seasons) in [(12, 2), (240, 10)]) {
    test('详情页保存断点，$seasons 季每季 $count 集，更新续播并保留共享特典和版本', () async {
      final h = await DetailTestHarness.create();
      _seed(h.databases, count: count, seasons: seasons);
      final elapsed = <int>[], total = <int>[], manual = <int>[];
      final watch = Stopwatch();
      // 从实际防抖回调开始计时，保留真实通知调度，同时单列包含等待的耗时。
      final ctrl = runZoned(
        () => h.createController(_work),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            if (duration != const Duration(milliseconds: 80)) {
              return parent.createTimer(zone, duration, callback);
            }
            return parent.createTimer(zone, duration, () {
              watch
                ..reset()
                ..start();
              callback();
            });
          },
        ),
      );
      await ctrl.load();
      for (int i = 0; i <= 5; i++) {
        final manualTimer = Stopwatch()..start();
        final before = (await ctrl.load())!;
        manualTimer.stop();
        if (i > 0) manual.add(manualTimer.elapsedMicroseconds);
        final prior = before.latestPlayback?.positionSeconds;
        final endToEnd = Stopwatch()..start();
        final next = await _next(ctrl, () => _save(h.databases, 30 + i));
        endToEnd.stop();
        expect(watch.isRunning, isTrue);
        watch.stop();
        if (i > 0) {
          elapsed.add(watch.elapsedMicroseconds);
          total.add(endToEnd.elapsedMicroseconds);
        }
        expect(before.latestPlayback?.positionSeconds, prior);
        expect(next.episodes, same(before.episodes));
        expect(next.variants, same(before.variants));
        expect(next.variantsByEpisodeId, same(before.variantsByEpisodeId));
        expect(next.latestPlayback?.positionSeconds, 30 + i);
        expect(next.resumePlan?.startSeconds, 30 + i);
        expect(next.playbackByEpisodeId['w2-e0']?.positionSeconds, 12);
        expect(next.episodes, hasLength(count + seasons));
        expect(next.variantsForEpisode('w2-e0').map((v) => v.id), [
          'w2-e0-a',
          'w2-e0-b',
        ]);
        expect(next.variantsForEpisode('w1-e1').first.externalSubtitles, [
          'w1-e1-a.srt',
          'w1-e1-a.ass',
        ]);
        expect(next.cdVariants, hasLength(seasons));
        expect(next.visibleScanCount, seasons);
        expect(next.editableSupplementaryItems, hasLength(4 * seasons));
      }
      stdout.writeln('每季 $count 集详情手动刷新耗时（微秒）$manual');
      stdout.writeln('每季 $count 集详情断点刷新耗时（微秒）$elapsed');
      stdout.writeln('每季 $count 集详情断点刷新含防抖耗时（微秒）$total');
    });
  }
}
