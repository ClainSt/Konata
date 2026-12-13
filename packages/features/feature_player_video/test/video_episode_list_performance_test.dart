import 'dart:io';

import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/video_test_harness.dart';

void main() {
  testWidgets('多版本表头消失后完播按钮仍指向正确分集且不切换播放', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final harness = await VideoTestHarness.create();
    addTearDown(harness.dispose);
    final seeded = await harness.seedSampleAnime();
    harness.databases.library.mediaVariants.upsert(
      _file(seeded.ep1, seeded.v1.sourceId, 'extra'),
    );
    final controller = harness.createController(enablePeriodicTimers: false);
    addTearDown(controller.dispose);
    await controller.initialize(
      VideoLaunchRequest(workId: seeded.work.id, episodeId: seeded.ep1.id),
    );
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: VideoSideSheet(
          controller: controller,
          initialTab: VideoSideSheetTab.episodes,
          onClose: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('当前分集版本切换'), findsOneWidget);
    await tester.tap(find.textContaining('邂逅'));
    await tester.pumpAndSettle();
    expect(controller.state.currentEpisode.id, seeded.ep2.id);
    expect(find.text('当前分集版本切换'), findsNothing);
    final actions = find.byWidgetPredicate(
      (w) => w is KonataCapsuleIconButton && w.tooltip == '标记完播',
    );
    for (final completed in [true, false]) {
      expect(actions, findsNWidgets(2));
      await tester.tap(actions.first);
      await tester.pumpAndSettle();
      expect(controller.state.currentEpisode.id, seeded.ep2.id);
      expect(controller.state.isCompletedCurrentEpisode, isFalse);
      expect(
        harness.databases.userState.playbackRecords
            .findLatestByEpisode(seeded.ep1.id)
            ?.isCompleted,
        completed,
      );
      expect(find.text('已看完'), completed ? findsOneWidget : findsNothing);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await tester.pump(const Duration(seconds: 4));
  });

  for (final total in [12, 1000]) {
    test('$total 集刷新断点保持剧集顺序、迁移前历史和独立的作品最近记录', () {
      final db = UserStateDatabase.openInMemory();
      addTearDown(db.close);
      const work = WorkRecord(id: WorkId.trusted('current'), title: '当前作品');
      final episodes = List.generate(
        total,
        (i) => _episode(work.id, total - i),
      );
      final records = db.playbackRecords;
      db.engine.runTransaction((tx) {
        for (var i = 0; i < total; i += 2) {
          records.upsertInTx(
            tx,
            PlaybackRecordEntity(
              id: 'r-$i',
              workId: const WorkId.trusted('previous'),
              episodeId: episodes[i].id,
              variantId: VariantId('v-$i'),
              playedAtMs: i,
              positionSeconds: i + 1,
            ),
          );
        }
        records.upsertInTx(
          tx,
          const PlaybackRecordEntity(
            id: 'single',
            workId: WorkId.trusted('current'),
            episodeId: EpisodeId.trusted('synthetic'),
            variantId: VariantId.trusted('fallback'),
            playedAtMs: 1,
          ),
        );
      });
      final bundle = VideoWorkBundle(
        work: work,
        episodes: episodes,
        variants: const [],
        sourcesById: const {},
        playbackByEpisodeId: const {},
      );
      final samples = <int>[];
      for (var i = 0; i <= 5; i++) {
        final timer = Stopwatch()..start();
        final updated = VideoBundleLoader.refreshHistory(bundle, records);
        if (i > 0) samples.add(timer.elapsedMicroseconds);
        expect(updated.latestPlayback?.id, 'single');
        expect(updated.playbackByEpisodeId.keys, [
          for (var j = 0; j < total; j += 2) episodes[j].id.value,
        ]);
        expect(
          updated.playbackByEpisodeId.values.last.positionSeconds,
          total - 1,
        );
        expect(updated.playbackByEpisodeId.clear, throwsUnsupportedError);
      }
      stdout.writeln('播放器刷新 $total 集断点耗时（微秒）$samples');
      records.softDelete('r-0', deletedAtMs: total + 1);
      final updated = VideoBundleLoader.refreshHistory(bundle, records);
      expect(
        updated.playbackByEpisodeId.containsKey(episodes.first.id.value),
        isFalse,
      );
      expect(updated.playbackByEpisodeId.length, total ~/ 2 - 1);
    });

    testWidgets('$total 集的选集侧栏更新后仍能滚动和选集', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final db = harness.databases.library;
      db.engine.runTransaction((tx) {
        for (var n = 3; n <= total; n++) {
          final episode = _episode(seeded.work.id, n);
          db.episodes.upsertInTx(tx, episode);
          db.mediaVariants.upsertInTx(
            tx,
            _file(episode, seeded.v1.sourceId, 'a'),
          );
        }
      });
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      await tester.pumpWidget(
        wrapVideoTestApp(
          child: VideoSideSheet(
            controller: controller,
            initialTab: VideoSideSheetTab.episodes,
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(controller.state.currentBundle!.episodes, hasLength(total));
      final last = find.textContaining('章节-$total-终');
      if (total == 1000) expect(last, findsNothing);
      final times = <int>[];
      for (var round = 0; round <= 5; round++) {
        final watch = Stopwatch()..start();
        controller.showTransientNotice('更新 $round');
        await tester.pump();
        watch.stop();
        if (round > 0) times.add(watch.elapsedMicroseconds);
      }
      stdout.writeln('$total 集选集侧栏重建（微秒）$times');
      final list = find.descendant(
        of: find.byType(VideoSideSheet),
        matching: find.byType(ListView),
      );
      final scroll = tester.widget<ListView>(list).controller!;
      for (var i = 0; i < 5; i++) {
        scroll.jumpTo(scroll.position.maxScrollExtent);
        await tester.pumpAndSettle();
        if (last.hitTestable().evaluate().isNotEmpty) break;
      }
      expect(last, findsOneWidget);
      await tester.tap(last);
      await tester.pumpAndSettle();
      expect(controller.state.currentEpisode.episodeNumber, total);
      await tester.pumpWidget(const SizedBox.shrink());
      controller.dispose();
      await tester.pump(const Duration(seconds: 4));
    });
  }

  test('首批缺失文件时优先按剧集顺序，再按物理版本顺序起播', () {
    const work = WorkRecord(id: WorkId.trusted('series'), title: '长篇动画');
    const source = SourceId.trusted('local');
    final episodes = [for (var n = 1; n <= 1000; n++) _episode(work.id, n)];
    final variants = [
      _file(episodes.first, source, 'cd', kind: AssetKind.cdAlbum),
      for (final ep in episodes.skip(500).toList().reversed) ...[
        _file(ep, source, 'b'),
        _file(ep, source, 'a'),
      ],
    ];
    final bundle = VideoWorkBundle(
      work: work,
      episodes: episodes,
      variants: variants,
      sourcesById: const {},
      playbackByEpisodeId: const {},
    );
    final request = VideoLaunchRequest(workId: work.id);
    final times = <int>[];
    for (var round = 0; round <= 5; round++) {
      final watch = Stopwatch()..start();
      final target = VideoSeriesHelper.resolveInitialTarget(bundle, request);
      watch.stop();
      if (round > 0) times.add(watch.elapsedMicroseconds);
      expect(target.episode.id, episodes[500].id);
      expect(target.variant, same(variants[variants.length - 2]));
    }
    stdout.writeln('千集缺档选片（微秒）$times');
    expect(
      VideoSeriesHelper.resolveInitialTarget(
        bundle,
        VideoLaunchRequest(workId: work.id, variantId: variants.last.id),
      ).variant,
      same(variants.last),
    );
  });
}

EpisodeRecord _episode(WorkId work, int n) => EpisodeRecord(
  id: EpisodeId.trusted('episode-$n'),
  workId: work,
  seasonNumber: 1,
  episodeNumber: n,
  title: '章节-$n-终',
);

MediaVariantRecord _file(
  EpisodeRecord episode,
  SourceId source,
  String version, {
  AssetKind kind = AssetKind.video,
}) => MediaVariantRecord(
  id: VariantId.trusted('${episode.id.value}-$version'),
  workId: episode.workId,
  episodeId: episode.id,
  sourceId: source,
  relativePath: '${episode.id.value}-$version.mkv',
  fileName: '${episode.id.value}-$version.mkv',
  assetKind: kind,
  fileSize: 1024,
);
