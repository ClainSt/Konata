import 'dart:io';

import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/video_test_harness.dart';

void main() {
  test('选集侧栏纠正旧的自动季号，保留手工标签和实际绑定季', () {
    const first = WorkRecord(id: WorkId.trusted('first'), title: '葬送的芙莉莲', matchedSeason: 1);
    String label({
      String title = '葬送的芙莉莲 第二季',
      String? original,
      String? preset,
      bool locked = false,
      int season = 1,
      TmdbMediaType type = TmdbMediaType.tv,
    }) {
      final work = WorkRecord(
        id: const WorkId.trusted('second'),
        title: title,
        originalTitle: original,
        tmdbMediaType: type,
        matchedSeason: season,
        seriesLabel: preset,
        seriesLocked: locked,
      );
      return VideoSeriesHelper.formatMemberLabel(work, [first, work]);
    }

    expect(label(preset: '第 1 季'), '第 2 季');
    expect(label(), '第 2 季');
    expect(label(title: '葬送的芙莉莲', original: '葬送のフリーレン 第2期'), '第 2 季');
    expect(label(preset: '第 1 季', locked: true), '第 1 季');
    expect(label(preset: '黄金乡篇'), '黄金乡篇');
    expect(label(title: '无明确季号', season: 3), '第 3 季');
    expect(label(title: '附录', season: 0, preset: '第 1 季'), '附录');
    expect(label(title: '本篇 第二季 OVA', preset: '第 1 季'), '本篇 第二季 OVA');
    expect(label(title: '动画 第二季', type: TmdbMediaType.movie), '动画 第二季');
  });

  testWidgets('旧库的复制文件不显示为另一版本，从副本续播也保留原目标', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:harness, :seeded) = await seedVideoTest();
    final original = seeded.v1;
    final copy = MediaVariantRecord(
      id: const VariantId.trusted('copy'),
      sourceId: original.sourceId,
      workId: original.workId,
      episodeId: original.episodeId,
      relativePath: '01 (1).mkv',
      fileName: '01 (1).mkv',
      fileSize: original.fileSize,
    );
    harness.databases.library.mediaVariants.upsert(copy);
    final controller = harness.createController(enablePeriodicTimers: false);
    await awaitPlaybackIo(
      tester,
      controller.initialize(VideoLaunchRequest(workId: seeded.work.id, episodeId: seeded.ep1.id, variantId: copy.id)),
    );
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: VideoSideSheet(controller: controller, initialTab: VideoSideSheetTab.episodes, onClose: () {}),
      ),
    );
    await tester.pumpAndSettle();
    final bundle = controller.state.currentBundle!;
    expect(controller.state.currentVariant.id, copy.id);
    expect(bundle.variantsForEpisode(seeded.ep1.id), hasLength(2));
    expect(bundle.selectableVersions(seeded.ep1.id, original.id).single.id, original.id);
    expect(bundle.selectableVersions(seeded.ep1.id, copy.id).single.id, copy.id);
    expect(find.text('当前分集版本切换'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    controller.dispose();
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('多层复制只展示正在续播的那份，人工锁定的文件独立保留', (tester) async {
    final (:harness, :seeded) = await seedVideoTest();
    final video = seeded.v1;
    MediaVariantRecord duplicate(String suffix, {bool locked = false}) => MediaVariantRecord(
      id: VariantId.trusted('copy$suffix'),
      sourceId: video.sourceId,
      workId: video.workId,
      episodeId: video.episodeId,
      relativePath: '01$suffix.mkv',
      fileName: '01$suffix.mkv',
      fileSize: video.fileSize,
      mappingLocked: locked,
    );
    final nested = duplicate(' (1) (2)');
    final locked = duplicate(' (3)', locked: true);
    final bundle = VideoWorkBundle(
      work: seeded.work,
      episodes: [seeded.ep1],
      variants: [nested, duplicate(' (1)'), video, locked],
      sourcesById: {for (final src in harness.databases.library.mediaSources.listAll()) src.id: src},
      playbackByEpisodeId: const {},
    );
    expect(bundle.selectableVersions(seeded.ep1.id, nested.id), [nested, locked]);
    expect(bundle.selectableVersions(seeded.ep1.id, video.id), [video, locked]);
    expect(bundle.preferredVersion(bundle.variants, null)?.id, video.id);
  });

  testWidgets('旧库把第二集副本排在第一集前时，默认起播和自动切集均选择真正的第一集', (tester) async {
    final (:harness, :seeded) = await seedVideoTest();
    final copy = MediaVariantRecord(
      id: const VariantId.trusted('old-copy'),
      sourceId: seeded.v2.sourceId,
      workId: seeded.work.id,
      episodeId: seeded.ep1.id,
      relativePath: '02 (1).mkv',
      fileName: '02 (1).mkv',
      fileSize: seeded.v2.fileSize,
    );
    harness.databases.library.mediaVariants.upsert(copy);
    final bundle = VideoWorkBundle(
      work: seeded.work,
      episodes: [seeded.ep1, seeded.ep2],
      variants: [copy, seeded.v1, seeded.v2],
      sourcesById: {for (final src in harness.databases.library.mediaSources.listAll()) src.id: src},
      playbackByEpisodeId: const {},
    );
    for (final request in [
      VideoLaunchRequest(workId: seeded.work.id),
      VideoLaunchRequest(workId: seeded.work.id, episodeId: seeded.ep1.id),
    ]) {
      expect(VideoSeriesHelper.resolveInitialTarget(bundle, request).variant.id, seeded.v1.id);
    }
    expect(bundle.selectableVersions(seeded.ep1.id, copy.id).single.id, seeded.v1.id);
    final explicit = VideoLaunchRequest(workId: seeded.work.id, variantId: copy.id);
    expect(VideoSeriesHelper.resolveInitialTarget(bundle, explicit).variant.id, copy.id);
    final controller = harness.createController(enablePeriodicTimers: false);
    await awaitPlaybackIo(
      tester,
      controller.initialize(
        VideoLaunchRequest(workId: seeded.work.id, episodeId: seeded.ep2.id, initialBundle: bundle),
      ),
    );
    expect(controller.state.currentVariant.id, seeded.v2.id);
    await awaitPlaybackIo(tester, controller.playPreviousEpisode());
    expect(controller.state.currentVariant.id, seeded.v1.id);
    controller.dispose();
    await tester.pump(const Duration(seconds: 4));
  });

  testWidgets('多版本表头消失后完播按钮仍指向正确分集且不切换播放', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final (:harness, :seeded) = await seedVideoTest();
    harness.databases.library.mediaVariants.upsert(_file(seeded.ep1, seeded.v1.sourceId, 'extra'));
    final controller = harness.createController(enablePeriodicTimers: false);
    await awaitPlaybackIo(
      tester,
      controller.initialize(VideoLaunchRequest(workId: seeded.work.id, episodeId: seeded.ep1.id)),
    );
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: VideoSideSheet(controller: controller, initialTab: VideoSideSheetTab.episodes, onClose: () {}),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('当前分集版本切换'), findsOneWidget);
    await tester.tap(find.textContaining('邂逅'));
    await tester.pumpAndSettle();
    expect(controller.state.currentEpisode.id, seeded.ep2.id);
    expect(find.text('当前分集版本切换'), findsNothing);
    final actions = find.byWidgetPredicate((w) => w is KonataCapsuleIconButton && w.tooltip == '标记完播');
    for (final completed in [true, false]) {
      expect(actions, findsNWidgets(2));
      await tester.tap(actions.first);
      await tester.pumpAndSettle();
      expect(controller.state.currentEpisode.id, seeded.ep2.id);
      expect(controller.state.isCompletedCurrentEpisode, isFalse);
      expect(harness.databases.userState.playbackRecords.findLatestByEpisode(seeded.ep1.id)?.isCompleted, completed);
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
      final episodes = List.generate(total, (i) => _episode(work.id, total - i));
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
        expect(updated.playbackByEpisodeId.keys, [for (var j = 0; j < total; j += 2) episodes[j].id.value]);
        expect(updated.playbackByEpisodeId.values.last.positionSeconds, total - 1);
        expect(updated.playbackByEpisodeId.clear, throwsUnsupportedError);
      }
      stdout.writeln('播放器刷新 $total 集断点耗时（微秒）$samples');
      records.softDelete('r-0', deletedAtMs: total + 1);
      final updated = VideoBundleLoader.refreshHistory(bundle, records);
      expect(updated.playbackByEpisodeId.containsKey(episodes.first.id.value), isFalse);
      expect(updated.playbackByEpisodeId.length, total ~/ 2 - 1);
    });

    testWidgets('$total 集的选集侧栏更新后仍能滚动和选集', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final (:harness, :seeded) = await seedVideoTest();
      final db = harness.databases.library;
      db.engine.runTransaction((tx) {
        for (var n = 3; n <= total; n++) {
          final episode = _episode(seeded.work.id, n);
          db.episodes.upsertInTx(tx, episode);
          db.mediaVariants.upsertInTx(tx, _file(episode, seeded.v1.sourceId, 'a'));
        }
      });
      final controller = harness.createController(enablePeriodicTimers: false);
      await awaitPlaybackIo(tester, controller.initialize(VideoLaunchRequest(workId: seeded.work.id)));
      await tester.pumpWidget(
        wrapVideoTestApp(
          child: VideoSideSheet(controller: controller, initialTab: VideoSideSheetTab.episodes, onClose: () {}),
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
      final list = find.descendant(of: find.byType(VideoSideSheet), matching: find.byType(ListView));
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
      for (final ep in episodes.skip(500).toList().reversed) ...[_file(ep, source, 'b'), _file(ep, source, 'a')],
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

MediaVariantRecord _file(EpisodeRecord episode, SourceId source, String version, {AssetKind kind = AssetKind.video}) =>
    MediaVariantRecord(
      id: VariantId.trusted('${episode.id.value}-$version'),
      workId: episode.workId,
      episodeId: episode.id,
      sourceId: source,
      relativePath: '${episode.id.value}-$version.mkv',
      fileName: '${episode.id.value}-$version.mkv',
      assetKind: kind,
      fileSize: 1024,
    );
