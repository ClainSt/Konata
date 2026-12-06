import 'dart:async';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:feature_player_video/src/state/video_watch_clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/video_test_harness.dart';

void main() {
  for (final close in [false, true]) {
    test('界面时间未刷新时使用原生断点（关闭：$close）', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final client = FakeLibMpvClient();
      final controller = harness.createController(
        libMpvClientFactory: () => client,
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      client.emitEvent(const MpvStartFileEvent(1));
      client.emitEvent(const MpvFileLoadedEvent());
      client.emitEvent(const MpvPlaybackRestartEvent());
      await Future<void>.delayed(Duration.zero);
      expect(controller.state.hasFirstFrame, isTrue);
      controller.handlePositionUpdate(28);
      client.properties['time-pos'] = 30.1;
      if (close) {
        await controller.closeSession();
      } else {
        await controller.setPlaying(false);
      }
      final record = harness.databases.userState.playbackRecords
          .findLatestByEpisode(seeded.ep1.id);
      expect(record?.positionSeconds, 30);
    });
  }

  test('尚未完成的异步跳转不被旧原生时间覆盖', () async {
    final harness = await VideoTestHarness.create();
    addTearDown(harness.dispose);
    final seeded = await harness.seedSampleAnime();
    final client = FakeLibMpvClient();
    final controller = harness.createController(
      libMpvClientFactory: () => client,
      enablePeriodicTimers: false,
    );
    addTearDown(controller.dispose);
    await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
    client.emitEvent(const MpvStartFileEvent(1));
    client.emitEvent(const MpvFileLoadedEvent());
    client.emitEvent(const MpvPlaybackRestartEvent());
    await Future<void>.delayed(Duration.zero);
    expect(controller.state.hasFirstFrame, isTrue);
    controller.handleDurationUpdate(1440);
    controller.handlePositionUpdate(28);
    client.properties['time-pos'] = 28.0;
    await controller.seekToSeconds(90);
    await controller.setPlaying(false);
    expect(
      harness.databases.userState.playbackRecords
          .findLatestByEpisode(seeded.ep1.id)
          ?.positionSeconds,
      90,
    );
    client.emitEvent(const MpvSeekEvent());
    client.properties['time-pos'] = 90.1;
    client.emitEvent(const MpvPlaybackRestartEvent());
    await Future<void>.delayed(Duration.zero);
    client.properties['time-pos'] = 96.1;
    await controller.closeSession();
    expect(
      harness.databases.userState.playbackRecords
          .findLatestByEpisode(seeded.ep1.id)
          ?.positionSeconds,
      96,
    );
  });

  group('VideoPlaybackController 播放状态、持久化与领域事件发布', () {
    test('视频系统闪避仅改变原生增益，保留音量与静音偏好', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final client = FakeLibMpvClient();
      final controller = harness.createController(
        libMpvClientFactory: () => client,
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      controller.setVolume(40);
      controller.setAudioFocusDucked(true);
      expect(client.getPropertyDouble('volume'), 12);
      expect(controller.state.volume, 40);
      controller.setVolume(20);
      expect(client.getPropertyDouble('volume'), 6);
      controller.toggleMute();
      controller.setAudioFocusDucked(false);
      expect(client.getPropertyFlag('mute'), isTrue);
      expect(client.getPropertyDouble('volume'), 20);
      expect(controller.state.isMuted, isTrue);
    });

    test('系统画中画进入保存断点、暂停刷新、关闭保留会话并清除快照', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final client = FakeLibMpvClient();
      final controller = harness.createController(
        libMpvClientFactory: () => client,
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);
      await controller.initialize(
        VideoLaunchRequest(
          workId: seeded.work.id,
          episodeId: seeded.ep1.id,
          variantId: seeded.v1.id,
          initialPositionSeconds: 18,
          initialPlaying: false,
        ),
      );
      expect(client.properties['pause'], isTrue);
      expect(controller.positionNotifier.value.inSeconds, 18);
      await controller.setPlaying(true);
      client.properties['time-pos'] = 23.0;
      controller.setSystemPipActive(true);
      final snapshot = await controller.checkRecoverablePipSnapshot();
      expect(snapshot?.positionSeconds, 23);
      expect(snapshot?.isPlaying, isTrue);
      client.properties['time-pos'] = 27.0;
      await controller.setPlaying(false);
      final paused = await controller.checkRecoverablePipSnapshot();
      expect(paused?.positionSeconds, 27);
      expect(paused?.isPlaying, isFalse);
      await controller.dismissSystemPip();
      expect(controller.systemPipActive, isFalse);
      expect(controller.state.isClosing, isFalse);
      expect(client.isDisposed, isFalse);
      expect(client.properties['pause'], isTrue);
      expect(await controller.checkRecoverablePipSnapshot(), isNull);
      await controller.setPlaying(true);
      controller.setSystemPipActive(true);
      await controller.closeSession();
      expect(await controller.checkRecoverablePipSnapshot(), isNull);
    });

    test('初始化系统栏切换在途时退出，不再被迟到的初始化覆盖', () async {
      final harness = await VideoTestHarness.create(
        platform: KonataPlatform.androidPhone,
      );
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);
      final gate = Completer<void>();
      final entered = Completer<void>();
      harness.hostWindow.fullscreenGate = gate;
      harness.hostWindow.fullscreenEntered = entered;
      final initializing = controller.initialize(
        VideoLaunchRequest(workId: seeded.work.id),
      );
      await entered.future;
      final closing = controller.closeSession();
      gate.complete();
      await Future.wait([initializing, closing]);
      expect(harness.hostWindow.fullScreen, isFalse);
      expect(harness.hostWindow.preferredLandscape, isFalse);
      expect(harness.hostWindow.keepScreenOn, isFalse);
      expect(controller.state.isClosing, isTrue);
    });

    test('无头初始化自动载入作品剧集并从既有未完播记录续播', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();

      harness.databases.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: '${seeded.work.id.value}::${seeded.ep1.id.value}',
          workId: seeded.work.id,
          episodeId: seeded.ep1.id,
          variantId: seeded.v1.id,
          seasonNumber: 1,
          episodeNumber: 1,
          episodeTitle: '01 · 第一话 启程',
          playedAtMs: 1000,
          positionSeconds: 185,
          durationSeconds: 1440,
          isCompleted: false,
          updatedAtMs: 1000,
        ),
      );

      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);

      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));

      expect(controller.state.currentWork?.id, seeded.work.id);
      expect(controller.state.currentEpisode.id, seeded.ep1.id);
      expect(controller.state.currentVariant.id, seeded.v1.id);
      expect(controller.positionNotifier.value.inSeconds, 185);
      expect(controller.durationNotifier.value.inSeconds, 1440);
      expect(controller.state.isCompletedCurrentEpisode, isFalse);
      expect(harness.hostWindow.preferredLandscape, isTrue);
      expect(harness.hostWindow.keepScreenOn, isTrue);
    });

    group('ORD-WATCH-TRUTH 自动完播与断点分别落盘', () {
      for (final (label, lengthSeconds, initial, seekTarget) in [
        ('长片仅到二十秒再拖到片尾', 1440, 20, 1350),
        ('九十二秒短片仅到两秒', 92, 2, null),
      ]) {
        test(label, () async {
          final harness = await VideoTestHarness.create();
          addTearDown(harness.dispose);
          final seeded = await harness.seedSampleAnime();
          final controller = harness.createController(
            enablePeriodicTimers: false,
          );
          addTearDown(controller.dispose);
          final completionWrites = <EpisodeCompletionChangedEvent>[];
          final subscription = harness.domainEventBus
              .on<EpisodeCompletionChangedEvent>()
              .listen(completionWrites.add);
          addTearDown(subscription.cancel);

          await controller.initialize(
            VideoLaunchRequest(workId: seeded.work.id),
          );
          expect(controller.state.currentEpisode.id, seeded.ep1.id);
          expect(controller.state.currentVariant.id, seeded.v1.id);
          controller.handleDurationUpdate(lengthSeconds.toDouble());
          harness.currentClockMs += initial * 1000;
          controller.handlePositionUpdate(initial.toDouble());
          if (seekTarget != null) {
            await controller.seekToSeconds(seekTarget.toDouble());
          }
          await controller.closeSession();
          await Future<void>.delayed(Duration.zero);

          final stored = harness.databases.userState.playbackRecords
              .findLatestByEpisode(seeded.ep1.id);
          expect(stored, isNotNull);
          expect(stored!.variantId, seeded.v1.id);
          expect(stored.positionSeconds, seekTarget ?? initial);
          expect(stored.durationSeconds, lengthSeconds);
          expect(stored.playedAtMs, harness.currentClockMs);
          expect(
            (stored.isCompleted, completionWrites.length),
            (false, 0),
            reason: '断点已落盘，但位置不能代替本集观看证据及出站完播事件',
          );
        });
      }

      test('仅恢复片尾旧断点后立即退出', () async {
        final harness = await VideoTestHarness.create();
        addTearDown(harness.dispose);
        final seeded = await harness.seedSampleAnime();
        final dao = harness.databases.userState.playbackRecords;
        dao.upsert(
          PlaybackRecordEntity(
            id: '${seeded.work.id.value}::${seeded.ep1.id.value}',
            workId: seeded.work.id,
            episodeId: seeded.ep1.id,
            variantId: seeded.v1.id,
            seasonNumber: 1,
            episodeNumber: 1,
            episodeTitle: '第一话',
            playedAtMs: harness.currentClockMs,
            positionSeconds: 1340,
            durationSeconds: 1440,
            isCompleted: false,
            updatedAtMs: harness.currentClockMs,
          ),
        );
        final controller = harness.createController(enablePeriodicTimers: false);
        addTearDown(controller.dispose);
        final completionWrites = <EpisodeCompletionChangedEvent>[];
        final subscription = harness.domainEventBus
            .on<EpisodeCompletionChangedEvent>()
            .listen(completionWrites.add);
        addTearDown(subscription.cancel);

        await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
        expect(controller.positionNotifier.value.inSeconds, 1340);
        expect(controller.state.isCompletedCurrentEpisode, isFalse);
        await controller.closeSession();
        await Future<void>.delayed(Duration.zero);

        final stored = dao.findLatestByEpisode(seeded.ep1.id);
        expect(stored, isNotNull);
        expect(stored!.variantId, seeded.v1.id);
        expect(stored.positionSeconds, 1340);
        expect(stored.durationSeconds, 1440);
        expect(
          (stored.isCompleted, completionWrites.length),
          (false, 0),
          reason: '未进入播放的新会话不能因历史末段断点创建完播或同步',
        );
      });
    });

    test('ORD-WATCH-TRUTH 高频叶子与隐藏 HUD 的真实连续完播只记一次', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final clock = _WatchTestClock();
      final client = FakeLibMpvClient();

      await clock.run(() async {
        final controller = harness.createController(
          libMpvClientFactory: () => client,
        );
        addTearDown(controller.dispose);
        await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
        await _readyWatchFixture(controller, client, 100);
        expect(client.observedProperties.contains(201), isTrue);
        expect(clock.active(const Duration(seconds: 1)), hasLength(1));
        expect(clock.active(const Duration(seconds: 10)), hasLength(1));

        final completionEvents = <EpisodeCompletionChangedEvent>[];
        final sub = harness.domainEventBus
            .on<EpisodeCompletionChangedEvent>()
            .listen(completionEvents.add);
        addTearDown(sub.cancel);

        var controllerNotifyCount = 0;
        controller.addListener(() => controllerNotifyCount++);
        controller.handlePositionUpdate(95);
        expect(controller.positionNotifier.value.inSeconds, 95);
        expect(controllerNotifyCount, 0);
        expect(completionEvents, isEmpty);

        final watchTimer = clock.active(const Duration(seconds: 1)).single;
        controller.setHudVisible(false);
        expect(client.observedProperties.contains(201), isFalse);
        expect(clock.active(const Duration(seconds: 1)).single, same(watchTimer));

        for (var position = 0; position < 85; position++) {
          client.properties['time-pos'] = position.toDouble();
          clock.second();
          if (position == 9) {
            final saved = harness.databases.userState.playbackRecords
                .findLatestByEpisode(seeded.ep1.id);
            expect(saved?.positionSeconds, 9);
            expect(saved?.isCompleted, isFalse);
          }
        }
        expect(controller.positionNotifier.value.inSeconds, 95);
        expect(controller.state.isCompletedCurrentEpisode, isFalse);
        expect(completionEvents, isEmpty);

        client.properties['time-pos'] = 85.0;
        clock.second();
        await Future<void>.delayed(Duration.zero);

        expect(controller.state.isCompletedCurrentEpisode, isTrue);
        expect(completionEvents, hasLength(1));
        expect(completionEvents.single.workId, seeded.work.id);
        expect(completionEvents.single.episodeId, seeded.ep1.id);
        expect(completionEvents.single.completed, isTrue);
        final stored = harness.databases.userState.playbackRecords
            .findLatestByEpisode(seeded.ep1.id)!;
        expect(stored.isCompleted, isTrue);
        expect(stored.positionSeconds, 85);
        expect(clock.active(const Duration(seconds: 1)), isEmpty);

        await controller.markEpisodeCompleted(seeded.ep1.id, completed: false);
        client.properties['time-pos'] = 86.0;
        clock.second();
        client.properties['time-pos'] = 87.0;
        clock.second();
        await Future<void>.delayed(Duration.zero);
        expect(controller.state.isCompletedCurrentEpisode, isFalse);
        expect(completionEvents.map((e) => e.completed), [true, false]);
        expect(
          harness.databases.userState.playbackRecords
              .findLatestByEpisode(seeded.ep1.id)!
              .isCompleted,
          isFalse,
        );
      });
    });

    test('ORD-WATCH-TRUTH 暂停与时长迟到或收缩、换集旧事件及跳尾 EOF 均不创建完播', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final clock = _WatchTestClock();
      final client = FakeLibMpvClient();

      await clock.run(() async {
        final controller = harness.createController(
          libMpvClientFactory: () => client,
        );
        addTearDown(controller.dispose);
        final completionEvents = <EpisodeCompletionChangedEvent>[];
        final sub = harness.domainEventBus
            .on<EpisodeCompletionChangedEvent>()
            .listen(completionEvents.add);
        addTearDown(sub.cancel);

        await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
        await _readyWatchFixture(controller, client, 0);
        void playSecond(double position) {
          client.properties['time-pos'] = position;
          clock.second();
        }

        for (var position = 0; position <= 88; position++) {
          playSecond(position.toDouble());
        }
        client.properties['duration'] = 100.0;
        controller.handleDurationUpdate(100);
        playSecond(89);
        expect(controller.state.isCompletedCurrentEpisode, isFalse);

        await controller.setPlaying(false);
        expect(clock.active(const Duration(seconds: 1)), isEmpty);
        playSecond(0);
        await controller.setPlaying(true);
        for (var position = 0; position <= 82; position++) {
          playSecond(position.toDouble());
        }
        expect(controller.state.isCompletedCurrentEpisode, isFalse);
        client.properties['duration'] = 92.0;
        controller.handleDurationUpdate(92);
        playSecond(83);
        expect(controller.state.isCompletedCurrentEpisode, isFalse);

        client.properties['core-idle'] = true;
        client.emitEvent(
          const MpvPropertyChangeEvent(
            name: 'core-idle',
            replyUserdata: 204,
            format: MpvFormat.flag,
            boolValue: true,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(controller.state.isBuffering, isTrue);
        expect(clock.active(const Duration(seconds: 1)), isEmpty);
        playSecond(84);
        client.properties['core-idle'] = false;
        client.emitEvent(
          const MpvPropertyChangeEvent(
            name: 'core-idle',
            replyUserdata: 204,
            format: MpvFormat.flag,
            boolValue: false,
          ),
        );
        await Future<void>.delayed(Duration.zero);
        expect(clock.active(const Duration(seconds: 1)), hasLength(1));

        await controller.switchEpisode(seeded.ep2);
        expect(clock.active(const Duration(seconds: 1)), isEmpty);
        client.emitEvent(
          const MpvEndFileEvent(reason: 0, errorCode: 0, playlistEntryId: 1),
        );
        await Future<void>.delayed(Duration.zero);
        playSecond(92);
        expect(controller.state.currentEpisode.id, seeded.ep2.id);
        expect(controller.state.isCompletedCurrentEpisode, isFalse);

        await _readyWatchFixture(controller, client, 100, entryId: 2);
        playSecond(0);
        await controller.seekToSeconds(98);
        client.properties['seeking'] = true;
        playSecond(98);
        client.emitEvent(
          const MpvEndFileEvent(reason: 0, errorCode: 0, playlistEntryId: 2),
        );
        await Future<void>.delayed(Duration.zero);
        expect(clock.active(const Duration(seconds: 1)), isEmpty);
        expect(completionEvents, isEmpty);
        final stored = harness.databases.userState.playbackRecords
            .findLatestByEpisode(seeded.ep2.id)!;
        expect(stored.variantId, seeded.v2.id);
        expect(stored.isCompleted, isFalse);
        expect(stored.positionSeconds, 100);
      });
    });

    test('ORD-WATCH-TRUTH 打开前已导入的完播由普通断点保存保留且不重复上报', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final dao = harness.databases.userState.playbackRecords;
      dao.upsert(
        PlaybackRecordEntity(
          id: '${seeded.work.id.value}::${seeded.ep1.id.value}',
          workId: seeded.work.id,
          episodeId: seeded.ep1.id,
          variantId: seeded.v1.id,
          seasonNumber: 1,
          episodeNumber: 1,
          episodeTitle: '第一话',
          playedAtMs: harness.currentClockMs,
          positionSeconds: 0,
          durationSeconds: 0,
          isCompleted: true,
          updatedAtMs: harness.currentClockMs,
          sourceDeviceId: 'bangumi_tracker',
        ),
      );
      final completionEvents = <EpisodeCompletionChangedEvent>[];
      final sub = harness.domainEventBus
          .on<EpisodeCompletionChangedEvent>()
          .listen(completionEvents.add);
      addTearDown(sub.cancel);

      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      expect(controller.state.isCompletedCurrentEpisode, isTrue);
      controller.handleDurationUpdate(1440);
      controller.handlePositionUpdate(20);
      await controller.closeSession();
      await Future<void>.delayed(Duration.zero);

      final stored = dao.findLatestByEpisode(seeded.ep1.id)!;
      expect((stored.isCompleted, stored.positionSeconds), (true, 20));
      expect(completionEvents, isEmpty);
    });

    test('ORD-WATCH-EDGE 热换版本时新 START 前的旧就绪不得取观看样本', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final alternate = MediaVariantRecord(
        id: const VariantId.trusted('same_episode_alternate'),
        workId: seeded.work.id,
        episodeId: seeded.ep1.id,
        sourceId: seeded.v1.sourceId,
        relativePath: '01-alternate.mkv',
        fileName: '01-alternate.mkv',
        fileSize: seeded.v1.fileSize,
      );
      harness.databases.library.mediaVariants.upsert(alternate);
      final clock = _WatchTestClock();
      final client = FakeLibMpvClient();

      await clock.run(() async {
        final controller = harness.createController(
          libMpvClientFactory: () => client,
        );
        addTearDown(controller.dispose);
        final events = <EpisodeCompletionChangedEvent>[];
        final sub = harness.domainEventBus
            .on<EpisodeCompletionChangedEvent>()
            .listen(events.add);
        addTearDown(sub.cancel);

        await controller.initialize(
          VideoLaunchRequest(workId: seeded.work.id, variantId: seeded.v1.id),
        );
        await _readyWatchFixture(controller, client, 100, entryId: 41);
        controller.setHudVisible(false);
        client.properties['time-pos'] = 19.0;
        clock.second();

        await controller.switchVariant(alternate);
        expect(controller.state.currentEpisode.id, seeded.ep1.id);
        expect(controller.state.currentVariant.id, alternate.id);
        expect(client.commands.where((args) => args.first == 'loadfile'), hasLength(2));
        expect(clock.active(const Duration(seconds: 1)), isEmpty);

        // 事件在旧文件产生、在 replace 后才送达，两个事件的原生数据都没有条目 ID。
        final readsBeforeOldEvents = clock.watchSamples;
        client.emitEvent(const MpvFileLoadedEvent());
        client.emitEvent(const MpvPlaybackRestartEvent());
        await Future<void>.delayed(Duration.zero);
        final prematureTimers = clock.active(const Duration(seconds: 1)).length;
        for (var second = 20; second < 23; second++) {
          client.properties['time-pos'] = second.toDouble();
          clock.second();
        }
        expect(
          (prematureTimers, clock.watchSamples - readsBeforeOldEvents),
          (0, 0),
          reason: '无当前正向 START 的就绪信号不能启钟或消费旧文件的原生位置',
        );
        expect(controller.state.isCompletedCurrentEpisode, isFalse);
        expect(events, isEmpty);

        await _readyWatchFixture(controller, client, 100, entryId: 42);
        expect(client.observedProperties.contains(201), isFalse);
        expect(clock.active(const Duration(seconds: 1)), hasLength(1));
        for (var second = 0; second <= 85; second++) {
          client.properties['time-pos'] = second.toDouble();
          clock.second();
        }
        await Future<void>.delayed(Duration.zero);

        expect(events, hasLength(1));
        expect(events.single.episodeId, seeded.ep1.id);
        final stored = harness.databases.userState.playbackRecords
            .findLatestByEpisode(seeded.ep1.id)!;
        expect(stored.variantId, alternate.id);
        expect((stored.isCompleted, stored.positionSeconds), (true, 85));
      });
    });

    test('ORD-WATCH-EDGE 时长通知尚未刷新时只用当前原生样本写完播', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final clock = _WatchTestClock();
      final client = FakeLibMpvClient();

      await clock.run(() async {
        final controller = harness.createController(
          libMpvClientFactory: () => client,
        );
        addTearDown(controller.dispose);
        await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
        client.properties['duration'] = 100.0;
        client.properties['seeking'] = false;
        client.properties['core-idle'] = false;
        client.emitEvent(const MpvStartFileEvent(1));
        client.emitEvent(const MpvFileLoadedEvent());
        client.emitEvent(const MpvPlaybackRestartEvent());
        await Future<void>.delayed(Duration.zero);
        expect(controller.state.hasFirstFrame, isTrue);
        expect(controller.state.durationSeconds, 0);
        await controller.setPlaying(true);
        controller.setHudVisible(false);

        for (var second = 0; second <= 85; second++) {
          client.properties['time-pos'] = second.toDouble();
          clock.second();
        }
        final stored = harness.databases.userState.playbackRecords
            .findLatestByEpisode(seeded.ep1.id)!;
        expect(controller.state.durationSeconds, 0, reason: '采样不能反向刷新 HUD');
        expect(
          (stored.isCompleted, stored.positionSeconds, stored.durationSeconds),
          (true, 85, 100),
          reason: '完播判断与入库必须使用同一个可信原生位置和时长快照',
        );
      });
    });

    test('ORD-WATCH-SAVE 可信已完播时长不被随后普通存档覆盖', () async {
      final saved = <String, (bool, int, int)>{};
      for (final close in [false, true]) {
        final harness = await VideoTestHarness.create();
        addTearDown(harness.dispose);
        final seeded = await harness.seedSampleAnime();
        final native = FakeLibMpvClient();
        final clock = _WatchTestClock();

        await clock.run(() async {
          final controller = harness.createController(
            libMpvClientFactory: () => native,
          );
          addTearDown(controller.dispose);
          final events = <EpisodeCompletionChangedEvent>[];
          final sub = harness.domainEventBus
              .on<EpisodeCompletionChangedEvent>()
              .listen(events.add);
          addTearDown(sub.cancel);
          await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));

          native.properties['duration'] = 100.0;
          native.properties['seeking'] = false;
          native.properties['core-idle'] = false;
          native.emitEvent(const MpvStartFileEvent(1));
          native.emitEvent(const MpvFileLoadedEvent());
          native.emitEvent(const MpvPlaybackRestartEvent());
          await Future<void>.delayed(Duration.zero);
          expect(controller.state.hasFirstFrame, isTrue);

          await controller.setPlaying(true);
          controller.setHudVisible(false);
          for (var position = 0; position <= 85; position++) {
            native.properties['time-pos'] = position.toDouble();
            clock.second();
          }
          final dao = harness.databases.userState.playbackRecords;
          final complete = dao.findLatestByEpisode(seeded.ep1.id)!;
          expect(
            (complete.isCompleted, complete.positionSeconds, complete.durationSeconds),
            (true, 85, 100),
          );
          expect(controller.state.durationSeconds, 0);
          expect(clock.active(const Duration(seconds: 1)), isEmpty);

          if (close) {
            native.properties['time-pos'] = 86.0;
            await controller.closeSession();
          } else {
            // 完播在第86秒，下一次原10秒周期应在第90秒到达。
            for (var position = 86; position <= 89; position++) {
              native.properties['time-pos'] = position.toDouble();
              clock.second();
            }
            expect(controller.state.durationSeconds, 0);
          }
          await Future<void>.delayed(Duration.zero);
          expect(events, hasLength(1));
          final recent = dao.findLatestByEpisode(seeded.ep1.id)!;
          saved[close ? '关闭保存' : '十秒周期'] = (
            recent.isCompleted,
            recent.positionSeconds,
            recent.durationSeconds,
          );
        });
      }

      expect(saved, {
        '十秒周期': (true, 89, 100),
        '关闭保存': (true, 86, 100),
      }, reason: '后续允许推进断点，但同代核实的有效时长不能被界面旧值覆盖');
    });

    test('ORD-WATCH-SAVE 实测时长只属于同物理版且撤销已看不保留', () async {
      for (final unmark in [false, true]) {
        final harness = await VideoTestHarness.create();
        addTearDown(harness.dispose);
        final seeded = await harness.seedSampleAnime();
        final alternate = MediaVariantRecord(
          id: const VariantId.trusted('save_isolation_alternate'),
          workId: seeded.work.id,
          episodeId: seeded.ep1.id,
          sourceId: seeded.v1.sourceId,
          relativePath: '01-save-alternate.mkv',
          fileName: '01-save-alternate.mkv',
          fileSize: seeded.v1.fileSize,
        );
        harness.databases.library.mediaVariants.upsert(alternate);
        final clock = _WatchTestClock();
        final native = FakeLibMpvClient();

        await clock.run(() async {
          final controller = harness.createController(
            libMpvClientFactory: () => native,
          );
          addTearDown(controller.dispose);
          final events = <EpisodeCompletionChangedEvent>[];
          final sub = harness.domainEventBus
              .on<EpisodeCompletionChangedEvent>()
              .listen(events.add);
          addTearDown(sub.cancel);
          await controller.initialize(
            VideoLaunchRequest(workId: seeded.work.id, variantId: seeded.v1.id),
          );
          await _readyWatchFixture(controller, native, 100, entryId: 51);
          controller.setHudVisible(false);
          for (var position = 0; position <= 85; position++) {
            native.properties['time-pos'] = position.toDouble();
            clock.second();
          }
          final dao = harness.databases.userState.playbackRecords;
          final completed = dao.findLatestByEpisode(seeded.ep1.id)!;
          expect((completed.isCompleted, completed.durationSeconds), (true, 100));

          // 界面也可能滞后为非零值；同代普通写仍须保留实际时长。
          controller.handleDurationUpdate(48);
          await controller.persistProgressNow(positionSeconds: 86);
          expect(controller.state.durationSeconds, 48);
          expect(dao.findLatestByEpisode(seeded.ep1.id)!.durationSeconds, 100);

          if (unmark) {
            await controller.markEpisodeCompleted(seeded.ep1.id, completed: false);
            controller.handleDurationUpdate(0);
            await controller.persistProgressNow(positionSeconds: 87);
            final stored = dao.findLatestByEpisode(seeded.ep1.id)!;
            expect((stored.isCompleted, stored.positionSeconds, stored.durationSeconds), (false, 87, 0));
            await Future<void>.delayed(Duration.zero);
            expect(events.map((e) => e.completed), [true, false]);
          } else {
            await controller.switchVariant(alternate);
            await _readyWatchFixture(controller, native, 120, entryId: 52);
            await controller.persistProgressNow(positionSeconds: 14);
            final stored = dao.findLatestByEpisode(seeded.ep1.id)!;
            expect(stored.variantId, alternate.id);
            expect((stored.isCompleted, stored.positionSeconds, stored.durationSeconds), (true, 14, 120));
            await Future<void>.delayed(Duration.zero);
            expect(events.map((e) => e.completed), [true]);
          }
        });
      }
    });

    test('识别 Hi10P 高风险流并强制回落软解、支持暂停停表及切换下一集', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime(
        videoCodec: 'h264',
        bitDepth: '10bit',
      );

      final fakeClient = FakeLibMpvClient();
      final controller = harness.createController(
        libMpvClientFactory: () => fakeClient,
        enablePeriodicTimers: true,
      );
      addTearDown(controller.dispose);

      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      expect(fakeClient.options['hwdec'], 'no');
      expect(controller.state.hwdecForcedSoftwareReason, isNotNull);

      await controller.setPlaying(true);
      expect(fakeClient.properties['pause'], isFalse);
      expect(controller.state.isPlaying, isTrue);

      await controller.setPlaying(false);
      expect(fakeClient.properties['pause'], isTrue);
      expect(controller.state.isPlaying, isFalse);

      expect(controller.hasNextEpisode, isTrue);
      await controller.playNextEpisode();
      expect(controller.state.currentEpisode.id, seeded.ep2.id);
      expect(controller.hasPreviousEpisode, isTrue);
    });

    test('关闭详细信息时仍以事件驱动真实解码规格，未知不误报软解', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final clients = <FakeLibMpvClient>[];
      final controller = harness.createController(
        libMpvClientFactory: () {
          final client = FakeLibMpvClient();
          clients.add(client);
          return client;
        },
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      final client = clients.first;
      controller.refreshProbeOnce();
      expect(controller.state.probeOverlayVisible, isFalse);
      expect(controller.state.probeStats.hwdecCurrent, isEmpty);
      client.setPropertyInt64('video-params/w', 1920);
      client.setPropertyInt64('video-params/h', 1080);
      client.setPropertyString('video-codec', 'hevc');
      client.setPropertyString('video-params/pixelformat', 'd3d11');
      client.setPropertyString('video-params/hw-pixelformat', 'p010');
      client.setPropertyString('hwdec-current', 'd3d11va');
      client.emitEvent(const MpvVideoReconfigEvent());
      await Future<void>.delayed(Duration.zero);
      expect(controller.state.probeOverlayVisible, isFalse);
      expect(controller.state.probeStats.videoWidth, 1920);
      expect(controller.state.probeStats.videoCodec, 'hevc');
      expect(controller.state.probeStats.videoHwPixelFormat, 'p010');
      expect(controller.state.probeStats.hwdecCurrent, 'd3d11va');
      client.setPropertyString('hwdec-current', 'no');
      client.emitEvent(const MpvVideoReconfigEvent());
      await Future<void>.delayed(Duration.zero);
      expect(controller.state.probeStats.hwdecCurrent, 'no');
    });
    test('关闭播放会话时取消缩略图预热并等待两个播放器客户端释放', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final clients = <FakeLibMpvClient>[];
      final controller = harness.createController(
        libMpvClientFactory: () {
          final client = FakeLibMpvClient();
          clients.add(client);
          return client;
        },
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));

      final thumbnails = controller.thumbnailService;
      await Future<void>.delayed(Duration.zero);
      expect(thumbnails.hasActiveNativeClient, isTrue);
      final mediaClients = clients
          .where(
            (client) =>
                client.commands.any((command) => command.first == 'loadfile'),
          )
          .toList();
      expect(mediaClients, hasLength(2));

      await controller.closeSession().timeout(const Duration(seconds: 6));
      expect(thumbnails.hasActiveNativeClient, isFalse);
      expect(thumbnails.isWarmingUp, isFalse);
      expect(mediaClients.every((client) => client.isDisposed), isTrue);
      expect(harness.hostWindow.keepScreenOn, isFalse);
    });

    for (final platform in [
      KonataPlatform.androidPhone,
      KonataPlatform.androidTablet,
    ]) {
      test('$platform 播放舞台隐藏系统栏，小窗及退出恢复系统栏', () async {
        final harness = await VideoTestHarness.create(platform: platform);
        addTearDown(harness.dispose);
        final seeded = await harness.seedSampleAnime();
        final controller = harness.createController(
          enablePeriodicTimers: false,
        );
        addTearDown(controller.dispose);

        await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
        expect(controller.state.isFullscreen, isTrue);
        expect(harness.hostWindow.fullScreen, isTrue);
        expect(harness.hostWindow.preferredLandscape, isTrue);

        harness.hostWindow.failNextFullscreen = true;
        await controller.enterMiniPlayer(desktopAlwaysOnTop: false);
        expect(controller.state.isMiniPlayer, isFalse);
        expect(controller.state.isFullscreen, isTrue);
        expect(harness.hostWindow.fullScreen, isTrue);
        expect(harness.hostWindow.preferredLandscape, isTrue);

        harness.hostWindow.rejectNextFullscreen = true;
        await controller.enterMiniPlayer(desktopAlwaysOnTop: false);
        expect(controller.state.isMiniPlayer, isFalse);
        expect(controller.state.isFullscreen, isTrue);
        expect(harness.hostWindow.fullScreen, isTrue);
        expect(harness.hostWindow.preferredLandscape, isTrue);

        await controller.enterMiniPlayer(desktopAlwaysOnTop: false);
        expect(controller.state.isMiniPlayer, isTrue);
        expect(controller.state.isFullscreen, isFalse);
        expect(harness.hostWindow.fullScreen, isFalse);

        harness.hostWindow.failNextFullscreen = true;
        await controller.exitMiniPlayerToStage();
        expect(controller.state.isMiniPlayer, isTrue);
        expect(harness.hostWindow.fullScreen, isFalse);
        expect(harness.hostWindow.preferredLandscape, isFalse);

        await controller.exitMiniPlayerToStage();
        expect(controller.state.isMiniPlayer, isFalse);
        expect(controller.state.isFullscreen, isTrue);
        expect(harness.hostWindow.fullScreen, isTrue);

        await controller.closeSession();
        expect(harness.hostWindow.fullScreen, isFalse);
        expect(harness.hostWindow.preferredLandscape, isFalse);
      });
    }

    test('ORD-WATCH-TRUTH 全屏悬浮及外部接力裸位置只更新断点', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();

      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);

      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      controller.handleDurationUpdate(1200.0);
      controller.handlePositionUpdate(320.0);

      await controller.toggleFullscreen();
      expect(controller.state.isFullscreen, isTrue);
      expect(harness.hostWindow.fullScreen, isTrue);

      await controller.enterMiniPlayer(width: 400, height: 225);
      expect(controller.state.isMiniPlayer, isTrue);
      expect(controller.state.miniMode, VideoMiniMode.desktop);
      expect(harness.hostWindow.desktopMiniMode, isTrue);
      expect(controller.state.isFullscreen, isFalse);
      expect(harness.hostWindow.fullScreen, isFalse);
      expect(harness.hostWindow.alwaysOnTop, isTrue);

      final pipSnap = await controller.checkRecoverablePipSnapshot();
      expect(pipSnap, isNotNull);
      expect(pipSnap!.positionSeconds, 320);

      await controller.exitMiniPlayerToStage();
      expect(controller.state.isMiniPlayer, isFalse);
      expect(harness.hostWindow.desktopMiniMode, isFalse);
      expect(controller.state.isFullscreen, isTrue);
      expect(harness.hostWindow.fullScreen, isTrue);
      expect(harness.hostWindow.alwaysOnTop, isFalse);
      expect(await controller.checkRecoverablePipSnapshot(), isNull);

      // 应用内小窗不触碰宿主置顶属性。
      await harness.hostWindow.setAlwaysOnTop(true);
      await controller.enterMiniPlayer(desktopAlwaysOnTop: false);
      expect(controller.state.miniMode, VideoMiniMode.floating);
      expect(harness.hostWindow.desktopMiniMode, isFalse);
      await controller.exitMiniPlayerToStage();
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(harness.hostWindow.alwaysOnTop, isTrue);
      expect(controller.positionNotifier.value.inSeconds, 320);
      await harness.hostWindow.setAlwaysOnTop(false);

      final launchResult = await controller.launchExternalVideoPlayer();
      expect(launchResult.launched, isTrue);
      expect(harness.desktopRelay.launchCount, 1);
      expect(harness.desktopRelay.lastStartSeconds, 320);

      await harness.desktopRelay.lastProgressCallback!(
        1180,
        1200,
        isFinal: true,
      );
      final recordAfterRelay = harness.databases.userState.playbackRecords
          .findLatestByEpisode(seeded.ep1.id);
      expect(recordAfterRelay, isNotNull);
      expect(recordAfterRelay!.positionSeconds, 1180);
      expect(recordAfterRelay.isCompleted, isFalse);
    });

    test('系统画中画滑走只暂停已确认进入的会话，旧事件不作用于新会话', () async {
      final harness = await VideoTestHarness.create(
        platform: KonataPlatform.androidPhone,
      );
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final manager = ActiveVideoSessionManager(
        controllerFactory: () =>
            harness.createController(enablePeriodicTimers: false),
      );
      addTearDown(manager.dispose);

      Future<VideoPlaybackController> open(Object route) async {
        final ctrl = await manager.openOrReuseSession(
          VideoLaunchRequest(workId: seeded.work.id),
          routeOwner: route,
        );
        final ready = Completer<void>();
        void onReady() {
          if ((ctrl.state.hasFirstFrame || ctrl.state.errorMessage != null) &&
              !ready.isCompleted) {
            ready.complete();
          }
        }

        ctrl.addListener(onReady);
        onReady();
        await ready.future.timeout(const Duration(seconds: 5));
        ctrl.removeListener(onReady);
        expect(ctrl.state.hasFirstFrame, isTrue);
        await ctrl.setPlaying(true);
        return ctrl;
      }

      final oldRoute = Object();
      final old = await open(oldRoute);
      expect(manager.systemPipController, isNull);
      await manager.handleSystemPipDismissed();
      expect(old.state.isPlaying, isTrue);
      manager.handleSystemPipModeChanged(true);
      expect(manager.systemPipController, same(old));
      expect(old.systemPipActive, isTrue);
      manager.handleSystemPipModeChanged(false);
      expect(manager.systemPipController, isNull);
      expect(old.state.isPlaying, isTrue);
      await manager.handleSystemPipDismissed();
      expect(old.state.isPlaying, isFalse);
      await old.setPlaying(true);
      await manager.handleSystemPipDismissed();
      expect(old.state.isPlaying, isTrue);

      manager.handleSystemPipModeChanged(true);
      manager.handleSystemPipModeChanged(false);
      expect(await manager.closeActiveSession(), isTrue);
      manager.handleStageRoutePopped(oldRoute);
      final newRoute = Object();
      final current = await open(newRoute);
      manager.handleSystemPipModeChanged(false);
      await manager.handleSystemPipDismissed();
      expect(manager.systemPipController, isNull);
      expect(current.state.isPlaying, isTrue);

      await manager.collapseToFloatingMini();
      manager.handleSystemPipModeChanged(true);
      expect(current.systemPipActive, isFalse);
      expect(manager.systemPipController, isNull);
      expect(await manager.closeActiveSession(), isTrue);
      manager.handleStageRoutePopped(newRoute);
    });

    test('旧路由销毁不关闭已回弹的同一个播放会话', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      var created = 0;
      final manager = ActiveVideoSessionManager(
        controllerFactory: () {
          created++;
          return harness.createController(enablePeriodicTimers: false);
        },
      );
      addTearDown(manager.dispose);
      final request = VideoLaunchRequest(workId: seeded.work.id);
      final oldRoute = Object();
      final newRoute = Object();
      final controller = await manager.openOrReuseSession(
        request,
        routeOwner: oldRoute,
      );
      for (var i = 0; i < 100 && controller.state.isInitializing; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(controller.state.isInitializing, isFalse);
      expect(controller.state.errorMessage, isNull);
      await manager.collapseToFloatingMini();
      expect(manager.shouldShowFloatingMiniPlayer, isTrue);
      final restored = await manager.openOrReuseSession(
        request,
        routeOwner: newRoute,
      );
      manager.handleStageRoutePopped(oldRoute);
      expect(manager.controller, same(controller));
      expect(restored, same(controller));
      expect(manager.isStageExpanded, isTrue);
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(created, 1);
      expect(await manager.closeActiveSession(), isTrue);
      manager.handleStageRoutePopped(newRoute);
      expect(manager.hasActiveSession, isFalse);
    });
    test('窗口关闭请求在途时不得把旧会话重新绑定给新路由', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final manager = ActiveVideoSessionManager(
        controllerFactory: () =>
            harness.createController(enablePeriodicTimers: false),
      );
      addTearDown(manager.dispose);
      final request = VideoLaunchRequest(workId: seeded.work.id);
      final oldRoute = Object();
      final controller = await manager.openOrReuseSession(
        request,
        routeOwner: oldRoute,
      );
      final ready = Completer<void>();
      void onReady() {
        if (controller.state.hasFirstFrame && !ready.isCompleted) {
          ready.complete();
        }
      }

      controller.addListener(onReady);
      onReady();
      await ready.future;
      controller.removeListener(onReady);
      final gate = Completer<void>();
      final entered = Completer<void>();
      harness.hostWindow.fullscreenGate = gate;
      harness.hostWindow.fullscreenEntered = entered;
      final toggling = controller.toggleFullscreen();
      await entered.future;
      final closing = manager.closeActiveSession();
      final newRoute = Object();
      final rejected = expectLater(
        manager.openOrReuseSession(request, routeOwner: newRoute),
        throwsStateError,
      );
      gate.complete();
      await toggling;
      expect(await closing, isTrue);
      await rejected;
      expect(manager.hasActiveSession, isFalse);
      expect(manager.isStageExpanded, isFalse);
      manager.handleStageRoutePopped(oldRoute);
    });
    test('关闭原生会话后保留仍挂载路由的通知器直到最后退场', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final manager = ActiveVideoSessionManager(
        controllerFactory: () =>
            harness.createController(enablePeriodicTimers: false),
      );
      addTearDown(manager.dispose);
      final request = VideoLaunchRequest(workId: seeded.work.id);
      final oldRoute = Object();
      final newRoute = Object();
      final controller = await manager.openOrReuseSession(
        request,
        routeOwner: oldRoute,
      );
      for (var i = 0; i < 100 && controller.state.isInitializing; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(controller.state.isInitializing, isFalse);
      expect(controller.state.errorMessage, isNull);
      await manager.collapseToFloatingMini();
      expect(
        await manager.openOrReuseSession(request, routeOwner: newRoute),
        same(controller),
      );
      expect(await manager.closeActiveSession(), isTrue);
      expect(manager.hasActiveSession, isFalse);
      expect(controller.state.isClosing, isTrue);
      void listener() {}
      // 退出动画中旧路由及回弹路由仍可能重新订阅进度。
      expect(
        () => controller.positionNotifier.addListener(listener),
        returnsNormally,
        reason: '关闭后仍挂载路由的通知器必须存活',
      );
      controller.positionNotifier.removeListener(listener);
      manager.handleStageRoutePopped(newRoute);
      expect(
        () => controller.durationNotifier.addListener(listener),
        returnsNormally,
      );
      controller.durationNotifier.removeListener(listener);
      manager.handleStageRoutePopped(oldRoute);
      expect(
        () => controller.positionNotifier.addListener(listener),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            "错误信息",
            contains("used after being disposed"),
          ),
        ),
      );
      // 重复退场通知不得影响后续会话。
      manager.handleStageRoutePopped(oldRoute);
      final nextRoute = Object();
      final next = await manager.openOrReuseSession(
        request,
        routeOwner: nextRoute,
      );
      expect(next, isNot(same(controller)));
      for (var i = 0; i < 100 && next.state.isInitializing; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(next.state.isInitializing, isFalse);
      manager.handleStageRoutePopped(oldRoute);
      expect(manager.controller, same(next));
      expect(await manager.closeActiveSession(), isTrue);
      manager.handleStageRoutePopped(nextRoute);
      expect(
        () => next.durationNotifier.addListener(listener),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            "错误信息",
            contains("used after being disposed"),
          ),
        ),
      );
    });
    test('全屏宿主拒绝切换时保留真实状态并允许重试', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      final host = harness.hostWindow;
      host.failNextFullscreen = true;
      await controller.toggleFullscreen();
      expect(controller.state.isFullscreen, isFalse);
      expect(host.fullScreen, isFalse);
      expect(controller.state.transientNotice?.isError, isTrue);
      host.rejectNextFullscreen = true;
      await controller.toggleFullscreen();
      expect(controller.state.isFullscreen, isFalse);
      expect(host.fullScreen, isFalse);
      host.failAfterFullscreenApplied = true;
      await controller.toggleFullscreen();
      expect(controller.state.isFullscreen, isTrue);
      expect(host.fullScreen, isTrue);
      await controller.toggleFullscreen();
      expect(controller.state.isFullscreen, isFalse);
      expect(host.fullScreen, isFalse);
      await controller.closeSession();
    });
    test('桌面缩窗确认在途时关闭优先且只释放一次会话', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final client = FakeLibMpvClient();
      final controller = harness.createController(
        libMpvClientFactory: () => client,
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      final host = harness.hostWindow;
      final gate = Completer<void>();
      final entered = Completer<void>();
      host.enterMiniGate = gate;
      host.enterMiniEntered = entered;
      final entering = controller.enterMiniPlayer();
      await entered.future;
      expect(host.desktopMiniMode, isTrue);
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(controller.state.layoutMiniMode, VideoMiniMode.desktop);
      final closing = controller.closeSession();
      final closingAgain = controller.closeSession();
      expect(closingAgain, same(closing));
      final attemptedExpand = controller.exitMiniPlayerToStage();
      final result = Future.wait([
        entering,
        closing,
        closingAgain,
        attemptedExpand,
      ]);
      gate.complete();
      await result;
      expect(controller.state.isClosing, isTrue);
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(host.desktopMiniMode, isFalse);
      expect(host.alwaysOnTop, isFalse);
      expect(host.keepScreenOn, isFalse);
      expect(client.isDisposed, isTrue);
      expect(await controller.checkRecoverablePipSnapshot(), isNull);
    });

    test('移动端回弹确认在途时关闭恢复方向与系统栏', () async {
      final harness = await VideoTestHarness.create(
        platform: KonataPlatform.androidPhone,
      );
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      await controller.enterMiniPlayer(desktopAlwaysOnTop: false);
      final host = harness.hostWindow;
      final gate = Completer<void>();
      final entered = Completer<void>();
      host.fullscreenGate = gate;
      host.fullscreenEntered = entered;
      final expanding = controller.exitMiniPlayerToStage();
      await entered.future;
      final closing = controller.closeSession();
      final result = Future.wait([expanding, closing]);
      gate.complete();
      await result;
      expect(controller.state.isClosing, isTrue);
      expect(host.fullScreen, isFalse);
      expect(host.preferredLandscape, isFalse);
      expect(host.keepScreenOn, isFalse);
      expect(await controller.checkRecoverablePipSnapshot(), isNull);
    });

    test('桌面小窗已恢复但全屏请求被拒绝时不得保留小窗状态', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      await controller.enterMiniPlayer();
      final host = harness.hostWindow;
      host.failNextFullscreen = true;
      await controller.exitMiniPlayerToStage(enterFullscreen: true);
      expect(host.desktopMiniMode, isFalse);
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(controller.state.isFullscreen, isFalse);
      expect(controller.state.transientNotice?.isError, isTrue);
      expect(await controller.checkRecoverablePipSnapshot(), isNull);
      await controller.toggleFullscreen();
      expect(controller.state.isFullscreen, isTrue);
      await controller.closeSession();
    });

    test('小窗已缩小后进入失败，恢复成功才提交正常舞台布局', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      final host = harness.hostWindow;
      await controller.toggleFullscreen();
      host.failEnterMiniAfterApplied = true;
      await controller.enterMiniPlayer();
      expect(host.desktopMiniMode, isFalse);
      expect(controller.state.layoutMiniMode, VideoMiniMode.stage);
      expect(controller.state.isFullscreen, isTrue);
      expect(controller.state.transientNotice?.isError, isTrue);
      await controller.closeSession();
    });

    test('小窗双重失败保留恢复布局，回弹或关闭可重试且不释放原会话', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      final host = harness.hostWindow;
      host
        ..failEnterMiniAfterApplied = true
        ..failExitMini = true;
      await controller.enterMiniPlayer();
      expect(host.desktopMiniMode, isTrue);
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(controller.state.desktopMiniLayoutPending, isTrue);
      expect(controller.state.layoutMiniMode, VideoMiniMode.desktop);
      expect(await controller.checkRecoverablePipSnapshot(), isNotNull);
      await expectLater(controller.closeSession(), throwsStateError);
      expect(controller.state.isClosing, isFalse);
      expect(controller.state.layoutMiniMode, VideoMiniMode.desktop);
      host.failExitMini = false;
      await controller.exitMiniPlayerToStage();
      expect(host.desktopMiniMode, isFalse);
      expect(controller.state.desktopMiniLayoutPending, isFalse);
      expect(controller.state.layoutMiniMode, VideoMiniMode.stage);
      expect(await controller.checkRecoverablePipSnapshot(), isNull);
      await controller.closeSession();
    });

    test('小窗宿主切换失败保留播放会话并允许重试', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final controller = harness.createController(enablePeriodicTimers: false);
      addTearDown(controller.dispose);
      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      controller.handleDurationUpdate(1200);
      controller.handlePositionUpdate(320);
      final host = harness.hostWindow;
      host.failEnterMini = true;
      await controller.enterMiniPlayer();
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(host.desktopMiniMode, isFalse);
      expect(controller.state.transientNotice?.isError, isTrue);
      expect(await controller.checkRecoverablePipSnapshot(), isNull);
      host.failEnterMini = false;
      await host.setAlwaysOnTop(true);
      await controller.enterMiniPlayer();
      expect(controller.state.miniMode, VideoMiniMode.desktop);
      host.failExitMini = true;
      await controller.exitMiniPlayerToStage();
      expect(controller.state.miniMode, VideoMiniMode.desktop);
      expect(host.desktopMiniMode, isTrue);
      expect(controller.state.transientNotice?.isError, isTrue);
      expect(await controller.checkRecoverablePipSnapshot(), isNotNull);
      await expectLater(controller.closeSession(), throwsStateError);
      expect(controller.state.isClosing, isFalse);
      expect(controller.state.miniMode, VideoMiniMode.desktop);
      expect(controller.positionNotifier.value.inSeconds, 320);
      host.failExitMini = false;
      await controller.exitMiniPlayerToStage();
      expect(controller.state.miniMode, VideoMiniMode.stage);
      expect(host.alwaysOnTop, isTrue);
      expect(controller.positionNotifier.value.inSeconds, 320);
    });
    test('支持显式章节片头跳过窗口触发与手动跳转定位', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();

      final fakeClient = FakeLibMpvClient()
        ..chapterList = const <PlaybackChapter>[
          PlaybackChapter(
            index: 0,
            title: 'OP',
            startSeconds: 0.0,
            endSeconds: 90.0,
          ),
          PlaybackChapter(
            index: 1,
            title: 'Part A',
            startSeconds: 90.0,
            endSeconds: 1300.0,
          ),
        ];
      final controller = harness.createController(
        libMpvClientFactory: () => fakeClient,
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);

      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      controller.handleDurationUpdate(1400.0);
      fakeClient.emitEvent(const MpvVideoReconfigEvent());
      await Future<void>.delayed(const Duration(milliseconds: 50));

      controller.handlePositionUpdate(15.0);
      expect(controller.state.activeSkipWindow, isNotNull);
      expect(controller.state.activeSkipWindow!.kind, SkipActionKind.skipOp);

      await controller.triggerActiveSkipWindow();
      expect(controller.positionNotifier.value.inSeconds, 90);
      expect(controller.state.activeSkipWindow, isNull);
    });

    test('底栏呼出临时启用等倍率 scale 抬升字幕且隐藏后恢复保真模式', () async {
      final harness = await VideoTestHarness.create();
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();

      final fakeClient = FakeLibMpvClient();
      final controller = harness.createController(
        libMpvClientFactory: () => fakeClient,
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);

      await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
      expect(controller.currentSubtitleHudLiftPercent, 0.0);
      expect(fakeClient.options['sub-ass-override'], 'no');
      expect(fakeClient.options['secondary-sid'], 'no');
      final baselineSubPos = fakeClient.properties['sub-pos'] as double?;
      expect(baselineSubPos, 100.0);
      fakeClient.trackList = const [
        MpvTrackInfo(
          id: 7,
          type: MpvTrackType.subtitle,
          codec: 'ass',
          selected: true,
        ),
        MpvTrackInfo(id: 8, type: MpvTrackType.subtitle, codec: 'subrip'),
      ];
      fakeClient.properties['sid'] = '7';
      fakeClient.stringWrites.clear();
      final commandsBefore = fakeClient.commands.length;
      List<String> sidWrites() => fakeClient.stringWrites
          .where((entry) => entry.$1 == 'sid')
          .map((entry) => entry.$2)
          .toList();

      // 模拟 720p 视口下 20dp 底边距 + 52dp 胶囊 + 16dp 留白 = 88dp 占高。
      final lifted = controller.updateHudSubtitleLift(
        hudVisible: true,
        bottomCapsuleOccupiedHeight: 88.0,
        viewportHeight: 720.0,
      );
      const expectedPercent = 88.0 / 720.0 * 100.0;
      expect(lifted, closeTo(expectedPercent, 0.05));
      expect(
        controller.currentSubtitleHudLiftPercent,
        closeTo(expectedPercent, 0.05),
      );
      expect(
        fakeClient.properties['sub-pos'] as double,
        closeTo(100.0 - expectedPercent, 0.1),
      );
      // 原始启动偏好保持 no；运行时临时 scale，倍率保持 1.0。
      expect(fakeClient.options['sub-ass-override'], 'no');
      expect(fakeClient.options['secondary-sid'], 'no');
      expect(fakeClient.properties['sub-ass-override'], 'scale');
      expect(fakeClient.properties['sub-scale'], 1.0);
      expect(sidWrites(), ['no', '7']);
      controller.updateHudSubtitleLift(
        hudVisible: true,
        bottomCapsuleOccupiedHeight: 96,
        viewportHeight: 720,
      );
      expect(sidWrites(), ['no', '7']);

      // OSD 隐藏瞬间抬升量归零，字幕复原到 100.0。
      final restored = controller.updateHudSubtitleLift(
        hudVisible: false,
        bottomCapsuleOccupiedHeight: 88.0,
        viewportHeight: 720.0,
      );
      expect(restored, 0.0);
      expect(controller.currentSubtitleHudLiftPercent, 0.0);
      expect(fakeClient.properties['sub-ass-override'], 'no');
      expect(fakeClient.properties['sub-pos'] as double, closeTo(100.0, 0.01));
      expect(sidWrites(), ['no', '7', 'no', '7']);
      expect(fakeClient.properties['sid'], '7');
      expect(fakeClient.commands.length, commandsBefore);
      // 图形、普通文本和关闭字幕均不能被 HUD 强制切轨。
      for (final sid in ['8', 'no']) {
        fakeClient.properties['sid'] = sid;
        fakeClient.stringWrites.clear();
        controller.updateHudSubtitleLift(
          hudVisible: true,
          bottomCapsuleOccupiedHeight: 88,
          viewportHeight: 720,
        );
        controller.updateHudSubtitleLift(
          hudVisible: false,
          bottomCapsuleOccupiedHeight: 88,
          viewportHeight: 720,
        );
        expect(sidWrites(), isEmpty);
        expect(fakeClient.properties['sid'], sid);
      }
    });
  });
}

/// 使用真实会话事件走过文件加载、首帧和开始播放，时长与时间位置仍来自替身原生属性。
Future<void> _readyWatchFixture(
  VideoPlaybackController controller,
  FakeLibMpvClient client,
  double duration, {
  int entryId = 1,
}) async {
  client.properties['duration'] = duration;
  client.properties['seeking'] = false;
  client.properties['core-idle'] = false;
  client.emitEvent(MpvStartFileEvent(entryId));
  client.emitEvent(const MpvFileLoadedEvent());
  client.emitEvent(const MpvPlaybackRestartEvent());
  await Future<void>.delayed(Duration.zero);
  expect(controller.state.hasFirstFrame, isTrue);
  controller.handleDurationUpdate(duration);
  await controller.setPlaying(true);
}

/// 分别推进真实产品注册的观看和落盘定时器，不以系统墙钟或休眠模拟播放。
final class _WatchTestClock {
  final _timers = <_WatchTestTimer>[];
  int _elapsedSeconds = 0;
  int watchSamples = 0;

  T run<T>(T Function() body) => withVideoWatchClock(
    () {
      watchSamples++;
      return _elapsedSeconds * 1000;
    },
    () => runZoned(
      body,
      zoneSpecification: ZoneSpecification(
        createPeriodicTimer: (self, parent, zone, duration, callback) {
          if (duration.inSeconds != 1 && duration.inSeconds != 10) {
            return parent.createPeriodicTimer(zone, duration, callback);
          }
          final periodSeconds = duration.inSeconds;
          final timer = _WatchTestTimer(
            duration,
            _elapsedSeconds + periodSeconds,
            zone.bindUnaryCallback(callback),
          );
          _timers.add(timer);
          return timer;
        },
      ),
    ),
  );

  Iterable<_WatchTestTimer> active(Duration duration) =>
      _timers.where((timer) => timer.isActive && timer.duration == duration);

  void second() {
    _elapsedSeconds++;
    for (final timer in List.of(_timers)) {
      if (timer.isActive && timer.nextSecond == _elapsedSeconds) {
        timer.fire();
      }
    }
  }
}

/// 定时器替身如实维护单次触发计数和取消，不把被取消的回调重新运行。
final class _WatchTestTimer implements Timer {
  _WatchTestTimer(this.duration, this.nextSecond, this._callback);
  final Duration duration;
  int nextSecond;
  final void Function(Timer) _callback;
  int _tick = 0;
  bool _active = true;

  @override
  bool get isActive => _active;

  @override
  int get tick => _tick;

  @override
  void cancel() {
    _active = false;
  }

  void fire() {
    _tick++;
    nextSecond += duration.inSeconds;
    _callback(this);
  }
}
