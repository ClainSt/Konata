import 'dart:async';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/video_test_harness.dart';

void main() {
  late VideoTestHarness h;
  late VideoPlaybackController controller;
  late LibraryDatabase library;
  late PlaybackRecordDao records;
  late WorkRecord work;
  late EpisodeRecord ep;
  late MediaVariantRecord variant;
  late VideoLaunchRequest request;

  setUp(() async {
    h = await VideoTestHarness.create();
    addTearDown(h.dispose);
    final seeded = await h.seedSampleAnime();
    library = h.databases.library;
    records = h.databases.userState.playbackRecords;
    work = seeded.work;
    ep = seeded.ep1;
    variant = seeded.v1;
    request = VideoLaunchRequest(workId: work.id, episodeId: ep.id, variantId: variant.id);
    controller = h.createController(enablePeriodicTimers: false);
  });

  void change(String name) {
    switch (name) {
      case '删除作品':
        library.works.softDelete(work.id, deletedAtMs: 10);
      case '删除文件':
        library.mediaVariants.softDelete(variant.id, deletedAtMs: 10);
      case '更换目录':
        library.mediaSources.upsert(
          MediaSourceRecord(id: variant.sourceId, kind: MediaSourceKind.local, label: '更换目录', location: 'D:/other'),
        );
      case '更换映射':
        library.episodes.upsert(EpisodeRecord(id: ep.id, workId: work.id, seasonNumber: 2, episodeNumber: 3));
      case '更改名称':
        library.works.upsert(WorkRecord(id: work.id, title: '作品改名'));
    }
  }

  for (final mode in ['删除作品', '删除文件', '更换目录', '更换映射', '更改名称']) {
    final ok = mode == '更改名称';
    test('已缓存的播放目标发生$mode后不能从旧页面错误起播', () async {
      final bundle = await VideoBundleLoader.load(databases: h.databases, workId: work.id);
      change(mode);
      await controller.initialize(
        VideoLaunchRequest(workId: work.id, episodeId: ep.id, variantId: variant.id, initialBundle: bundle),
      );
      expect(controller.state.hasPlayableMedia, ok);
      expect(controller.state.errorMessage, ok ? isNull : isNotNull);
    });
    test('内置播放器$mode后停止对旧目标保存和标记看过', () async {
      await controller.initialize(request);
      await controller.persistProgressNow(positionSeconds: 51);
      expect(records.findLatestByEpisode(ep.id)?.positionSeconds, 51);
      change(mode);
      await controller.persistProgressNow(positionSeconds: 102);
      expect(records.findLatestByEpisode(ep.id)?.positionSeconds, ok ? 102 : 51);
      await controller.markEpisodeCompleted(ep.id);
      expect(records.findLatestByEpisode(ep.id)?.isCompleted, ok);
    });
    test('内置接力$mode后的迟到进度不能污染续播点', () async {
      await controller.initialize(request);
      await controller.launchExternalVideoPlayer();
      final update = h.desktopRelay.lastProgressCallback!;
      change(mode);
      await update(151, 500, isFinal: true);
      expect(records.findLatestByEpisode(ep.id)?.positionSeconds, ok ? 151 : null);
    });
  }
  test('切集前目标被删，留在当前集', () async {
    await controller.initialize(request);
    final second = controller.orderedEpisodes.last;
    library.episodes.softDelete(second.id, deletedAtMs: 5);
    await controller.switchEpisode(second);
    expect(controller.state.currentEpisode.id, ep.id);
    await controller.markEpisodeCompleted(second.id);
    expect(records.findLatestByEpisode(second.id), isNull);
  });
  test('内置接力的最终进度不能被后续迟到的旧值覆盖', () async {
    await controller.initialize(request);
    await controller.launchExternalVideoPlayer();
    final update = h.desktopRelay.lastProgressCallback!;
    await update(321, 500, isFinal: true);
    await update(31, 500, isFinal: false);
    await controller.persistProgressNow();
    expect(records.findLatestByEpisode(ep.id)?.positionSeconds, 321);
  });
  for (final playing in [true, false]) {
    test('接力启动失败时忽略预报并恢复原播放状态 · 播放中=$playing', () async {
      await controller.initialize(request);
      await controller.seekToSeconds(26);
      await controller.setPlaying(playing);
      h.desktopRelay.launchHandler = () async {
        await h.desktopRelay.lastProgressCallback!(126, 500, isFinal: true);
        if (playing) throw StateError('进程拒绝启动');
        return const LaunchPlaybackResult(launched: false, message: '没有配置播放器');
      };
      expect((await controller.launchExternalVideoPlayer()).launched, isFalse);
      expect(controller.state.isExternalRelayActive, isFalse);
      expect(controller.state.isPlaying, playing);
      expect(controller.positionNotifier.value.inSeconds, 26);
      await h.desktopRelay.lastProgressCallback!(234, 500, isFinal: true);
      expect(records.findLatestByEpisode(ep.id)?.positionSeconds, 26);
      expect(await controller.seekToSeconds(72), isTrue);
    });
  }
  for (final sample in [null, 88]) {
    test('外部进程退出未发送最终进度也解除接力 · 最后采样=$sample', () async {
      await controller.initialize(request);
      await controller.seekToSeconds(42);
      final exit = Completer<void>();
      h.desktopRelay.launchHandler = () async =>
          LaunchPlaybackResult(launched: true, message: '成功', videoTrackingDone: exit.future);
      await controller.launchExternalVideoPlayer();
      final update = h.desktopRelay.lastProgressCallback!;
      if (sample != null) await update(sample, 500, isFinal: false);
      expect(controller.state.isExternalRelayActive, isTrue);
      exit.complete();
      await Future<void>.delayed(Duration.zero);
      expect(controller.state.isExternalRelayActive, isFalse);
      expect(controller.state.isPlaying, isFalse);
      expect(controller.positionNotifier.value.inSeconds, sample ?? 42);
      expect(await controller.seekToSeconds(132), isTrue);
      await update(81, 500, isFinal: true);
      expect(records.findLatestByEpisode(ep.id)?.positionSeconds, 132);
    });
  }
  test('关闭内置页面后接力仍只写原分集，未结束前不能另开同集', () async {
    await controller.initialize(request);
    await controller.launchExternalVideoPlayer();
    final progress = h.desktopRelay.lastProgressCallback!;
    await progress(113, 500, isFinal: false);
    await controller.closeSession();
    controller.dispose();
    final other = h.createController(enablePeriodicTimers: false);
    await other.initialize(request);
    expect(other.state.errorMessage, contains('接力'));
    expect(other.state.hasPlayableMedia, isFalse);
    await progress(244, 500, isFinal: true);
    expect(records.findLatestByEpisode(ep.id)?.positionSeconds, 244);
    await other.retryPlayback();
    expect(other.state.errorMessage, isNull);
    expect(other.positionNotifier.value.inSeconds, 244);
    await other.seekToSeconds(99);
    await progress(300, 500, isFinal: true);
    expect(records.findLatestByEpisode(ep.id)?.positionSeconds, 99);
  });
  test('跟踪器异常结束释放接力，迟到的最终回报不能覆盖手动续看', () async {
    await controller.initialize(request);
    final exit = Completer<void>();
    h.desktopRelay.launchHandler = () async =>
        LaunchPlaybackResult(launched: true, message: '成功', videoTrackingDone: exit.future);
    await controller.launchExternalVideoPlayer();
    final update = h.desktopRelay.lastProgressCallback!;
    await update(120, 500, isFinal: false);
    exit.completeError(StateError('外部跟踪器已退出'));
    await Future<void>.delayed(Duration.zero);
    expect(controller.state.isExternalRelayActive, isFalse);
    await controller.seekRelativeSeconds(-5);
    await update(300, 500, isFinal: true);
    expect(records.findLatestByEpisode(ep.id)?.positionSeconds, 115);
  });
  test('接力启动中切集，迟到的成功与回报不能暂停或覆盖新集', () async {
    await controller.initialize(request);
    final launch = Completer<LaunchPlaybackResult>();
    h.desktopRelay.launchHandler = () => launch.future;
    final pending = controller.launchExternalVideoPlayer();
    final update = h.desktopRelay.lastProgressCallback!;
    final second = controller.orderedEpisodes.last;
    await controller.switchEpisode(second);
    await controller.seekToSeconds(50);
    await controller.setPlaying(true);
    launch.complete(const LaunchPlaybackResult(launched: true, message: '外部接力成功'));
    await pending;
    await update(209, 500, isFinal: true);
    expect(controller.state.isExternalRelayActive, isFalse);
    expect(controller.state.isPlaying, isTrue);
    expect(controller.state.currentEpisode.id, second.id);
    expect(controller.positionNotifier.value.inSeconds, 50);
    expect(records.findLatestByEpisode(second.id)?.positionSeconds, 50);
    expect(records.findLatestByEpisode(ep.id)?.positionSeconds, 209);
  });
  for (final mode in ['重号', '主键碰撞', '记录更晚', '同一文件迁移']) {
    test('播放器隔离另一作品历史，保留可确认的迁移前断点 · $mode', () async {
      const other = WorkId.trusted('foreign');
      const oldId = EpisodeId.trusted('other-episode');
      final previous = mode == '主键碰撞' ? oldId : ep.id;
      final linked = mode == '同一文件迁移';
      records.upsert(
        PlaybackRecordEntity(
          id: '${work.id.value}::${ep.id.value}',
          workId: other,
          episodeId: previous,
          variantId: linked ? variant.id : const VariantId.trusted('unrelated'),
          positionSeconds: 111,
          durationSeconds: 600,
          playedAtMs: 11,
        ),
      );
      if (mode == '记录更晚') {
        records.upsert(
          PlaybackRecordEntity(
            id: 'existing',
            workId: work.id,
            episodeId: ep.id,
            variantId: variant.id,
            positionSeconds: 77,
            durationSeconds: 600,
            playedAtMs: 4,
          ),
        );
      }
      await controller.initialize(request);
      expect(
        controller.positionNotifier.value.inSeconds,
        linked
            ? 111
            : mode == '记录更晚'
            ? 77
            : 0,
      );
      await controller.persistProgressNow(positionSeconds: 123);
      expect(records.findLatestByEpisode(ep.id, workId: work.id)?.positionSeconds, 123);
      expect(records.findLatestByEpisode(previous, workId: other)?.positionSeconds, 111);
      await controller.markEpisodeCompleted(ep.id);
      expect(records.findLatestByEpisode(previous, workId: other)?.isCompleted, isFalse);
    });
  }
}
