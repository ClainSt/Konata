import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/video_test_harness.dart';

const _ordinary = [
  PlaybackChapter(index: 0, title: '正片一', startSeconds: 0, endSeconds: 700),
  PlaybackChapter(index: 1, title: '正片二', startSeconds: 700, endSeconds: 1400),
];

const _withOpening = [
  PlaybackChapter(index: 0, title: 'OP', startSeconds: 0, endSeconds: 90),
  PlaybackChapter(index: 1, title: '正片', startSeconds: 90, endSeconds: 1400),
];

void main() {
  late VideoPlaybackController controller;
  late FakeLibMpvClient client;
  late MediaVariantRecord alternate;
  late MediaVariantRecord original;
  late EpisodeRecord nextEpisode;
  bool observing() => client.observedProperties.contains(201);

  Future<void> start(List<PlaybackChapter> chapters) async {
    final (:harness, :seeded) = await seedVideoTest();
    original = seeded.v1;
    nextEpisode = seeded.ep2;
    alternate = MediaVariantRecord(
      id: const VariantId.trusted('second_encoding'),
      workId: seeded.work.id,
      episodeId: seeded.ep1.id,
      sourceId: original.sourceId,
      relativePath: '01-alt.mkv',
      fileName: '01-alt.mkv',
      fileSize: original.fileSize,
    );
    harness.databases.library.mediaVariants.upsert(alternate);
    final clients = <FakeLibMpvClient>[];
    controller = harness.createController(
      libMpvClientFactory: () {
        final native = FakeLibMpvClient()..chapterList = chapters;
        clients.add(native);
        return native;
      },
    );
    await controller.initialize(VideoLaunchRequest(workId: seeded.work.id));
    client = clients.first;
    client.properties['duration'] = 1400.0;
    client.properties['time-pos'] = 123.0;
    client.properties['seeking'] = false;
    client.properties['core-idle'] = false;
    client.emitEvent(const MpvStartFileEvent(1));
    client.emitEvent(const MpvFileLoadedEvent());
    client.emitEvent(const MpvPlaybackRestartEvent());
    await Future<void>.delayed(Duration.zero);
    expect(controller.state.hasFirstFrame, isTrue);
    controller.handleDurationUpdate(1400);
    await controller.setPlaying(true);
    await Future<void>.delayed(Duration.zero);
    expect(controller.state.chapters, hasLength(chapters.length));
    controller.handlePositionUpdate(123);
    expect(observing(), isTrue);
    controller.setHudVisible(false);
  }

  Future<void> updateChapters(List<PlaybackChapter> chapters) async {
    client.chapterList = chapters;
    client.emitEvent(const MpvVideoReconfigEvent());
    // 原生广播先入微任务，再由同轮合并的元数据快照派发。
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);
    expect(controller.state.chapters.first.title, chapters.first.title);
  }

  test('仅有普通章节时隐藏退订，唤醒即对齐原生位置', () async {
    await start(_ordinary);
    expect(observing(), isFalse);
    client.properties['time-pos'] = 345.75;
    expect(controller.readSeekOriginSeconds(), 345.75);
    expect(controller.positionNotifier.value, const Duration(seconds: 123));
    expect(observing(), isFalse);
    controller.setHudVisible(true);
    expect(observing(), isTrue);
    expect(controller.positionNotifier.value, const Duration(milliseconds: 345750));
    controller.setHudVisible(false);
    expect(observing(), isFalse);
  });

  test('隐藏期间出现真实片头时恢复订阅，移除后清除窗口并退订', () async {
    await start(const []);
    expect(observing(), isFalse);
    client.properties['time-pos'] = 26.5;
    await updateChapters(_withOpening);
    expect(observing(), isTrue);
    expect(controller.state.activeSkipWindow?.kind, SkipActionKind.skipOp);
    expect(controller.positionNotifier.value, const Duration(milliseconds: 26500));
    await updateChapters(_ordinary);
    expect(controller.state.activeSkipWindow, isNull);
    expect(observing(), isFalse);
  });

  test('关闭唯一适用的片头提示后隐藏退订，开启自动跳过则恢复', () async {
    await start(_withOpening);
    final store = controller.env.preferencesStore;
    store.update((prefs) => prefs.copyWith(showOpeningSkip: false));
    await Future<void>.delayed(Duration.zero);
    expect(observing(), isFalse);
    store.setAutoSkipChapters(true);
    await Future<void>.delayed(Duration.zero);
    expect(observing(), isTrue);
  });

  test('片头已过仍需接收回退事件，暂停退订并在继续播放时恢复', () async {
    await start(_withOpening);
    expect(observing(), isTrue);
    expect(controller.state.activeSkipWindow, isNull);
    await controller.setPlaying(false);
    expect(observing(), isFalse);
    client.properties['time-pos'] = 30.0;
    await controller.setPlaying(true);
    expect(observing(), isTrue);
    expect(controller.state.activeSkipWindow?.kind, SkipActionKind.skipOp);
  });

  test('隐藏控件后统计面板随探针同步真实位置与缓冲，不重启高频订阅', () async {
    await start(const []);
    expect(observing(), isFalse);
    client.properties['time-pos'] = 248.0;
    client.properties['demuxer-cache-duration'] = 17.0;
    controller.setProbeOverlayVisible(true);
    expect(observing(), isFalse);
    expect(controller.positionNotifier.value.inSeconds, 248);
    expect(controller.bufferedNotifier.value.inSeconds, 265);
    client.properties['time-pos'] = 250.5;
    controller.refreshProbeOnce();
    expect(controller.positionNotifier.value.inMilliseconds, 250500);
    expect(controller.bufferedNotifier.value.inMilliseconds, 267500);
    controller.setProbeOverlayVisible(false);
    expect(observing(), isFalse);
  });

  test('隐藏时横滑读取实时时钟，跳转尚未完成时沿用已提交的位置', () async {
    await start(_ordinary);
    client.properties['time-pos'] = 303.875;
    expect(controller.readSeekOriginSeconds(), 303.875);
    expect(observing(), isFalse);
    client.properties['seeking'] = true;
    controller.handlePositionUpdate(420);
    expect(controller.readSeekOriginSeconds(), 420);
    expect(observing(), isFalse);
  });

  test('隐藏时收到迟到片头不能拿旧时钟触发已错过的跳转', () async {
    await start(_ordinary);
    controller.handlePositionUpdate(16);
    client.properties['time-pos'] = 320.0;
    await updateChapters(_withOpening);
    expect(controller.positionNotifier.value.inSeconds, 320);
    expect(controller.state.activeSkipWindow, isNull);
    expect(client.commands.where((command) => command.first == 'seek'), isEmpty);
    expect(observing(), isTrue);
  });

  for (final variant in [true, false]) {
    test('隐藏时切换${variant ? "版本" : "集数"}撤销旧片头窗口及其订阅', () async {
      await start(_withOpening);
      controller.handlePositionUpdate(22);
      expect(controller.state.activeSkipWindow, isNotNull);
      if (variant) {
        await controller.switchVariant(controller.state.currentVariant.id == original.id ? alternate : original);
      } else {
        await controller.switchEpisode(nextEpisode);
      }
      expect(controller.state.activeSkipWindow, isNull);
      expect(controller.state.chapters, isEmpty);
      expect(observing(), isFalse);
    });
  }

  testWidgets('实际横滑只在开始时读取一次位置，移动按原起点计算', (tester) async {
    var seconds = 310.0;
    var reads = 0;
    final seeks = <double>[];
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: VideoTouchGestureLayer(
          isPlaying: true,
          durationSeconds: 1400,
          readPositionSeconds: () {
            reads++;
            return seconds;
          },
          currentVolume: 65,
          currentBrightness: 0.6,
          onSingleTap: () {},
          onDoubleTapCenter: () {},
          onDoubleTapLeftSeek: () {},
          onDoubleTapRightSeek: () {},
          onLongPressBoostStart: () {},
          onLongPressBoostEnd: () {},
          onSeekCommitted: seeks.add,
          onVolumeChanged: (_) {},
          onBrightnessChanged: (_) {},
        ),
      ),
    );
    final rect = tester.getRect(find.byKey(const ValueKey('video_touch_gesture_surface')));
    expect(reads, 0);
    final gesture = await tester.startGesture(rect.center);
    await gesture.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(reads, 1);
    seconds = 490;
    await gesture.moveBy(Offset(rect.width / 4, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(seeks, [370.0]);
    expect(reads, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('隐藏时进入悬浮小窗立即对齐进度，离开后回到隐藏状态', () async {
    await start(const []);
    client.properties['time-pos'] = 304.0;
    await controller.enterMiniPlayer(desktopAlwaysOnTop: false);
    expect(controller.state.isMiniPlayer, isTrue);
    expect(observing(), isTrue);
    expect(controller.positionNotifier.value.inSeconds, 304);
    await controller.exitMiniPlayerToStage();
    expect(observing(), isFalse);
  });

  test('关闭控制层后暂停显示与保存位置相符，仍处于跳转时保留界面位置', () async {
    await start(const []);
    client.properties['time-pos'] = 287.125;
    await controller.setPlaying(false);
    expect(observing(), isFalse);
    expect(controller.positionNotifier.value, const Duration(milliseconds: 287125));
    await controller.setPlaying(true);
    client.properties['time-pos'] = 29.0;
    client.properties['seeking'] = true;
    controller.handlePositionUpdate(452);
    await controller.setPlaying(false);
    expect(controller.positionNotifier.value.inSeconds, 452);
  });
}
