import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/video_test_harness.dart';

Future<VideoPlaybackController> _playVideo(
  WidgetTester tester, {
  FakeLibMpvClient? client,
  KonataPlatform platform = KonataPlatform.windows,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 720);
  addTearDown(tester.view.reset);
  final (:harness, :seeded) = await seedVideoTest(platform: platform);
  final controller = harness.createController(
    enablePeriodicTimers: false,
    libMpvClientFactory: client == null ? null : () => client,
  );
  final request = VideoLaunchRequest(workId: seeded.work.id);
  await awaitPlaybackIo(tester, controller.initialize(request));
  client?.emitEvent(const MpvStartFileEvent(1));
  client?.emitEvent(const MpvFileLoadedEvent());
  controller.handleDurationUpdate(1200);
  client?.emitEvent(const MpvVideoReconfigEvent());
  if (client != null) await tester.pump(const Duration(milliseconds: 50));
  await tester.pumpWidget(
    wrapVideoTestApp(
      child: EmbeddedVideoPage(request: request, controller: controller),
    ),
  );
  await tester.pump();
  await controller.setPlaying(true);
  await tester.pump();
  return controller;
}

void _expectHud(bool visible) {
  final matcher = visible ? findsOneWidget : findsNothing;
  expect(find.byKey(const ValueKey('embedded_video_top_bar')), matcher);
  expect(find.byKey(const ValueKey('embedded_video_bottom_capsule')), matcher);
}

Future<void> _expectIdleHide(WidgetTester tester) async {
  await tester.pump(const Duration(milliseconds: 1499));
  _expectHud(true);
  await tester.pump(const Duration(milliseconds: 1));
  _expectHud(false);
}

Future<TestGesture> _mouseAt(WidgetTester tester, Offset point) async {
  final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
  addTearDown(mouse.removePointer);
  await mouse.addPointer();
  await mouse.moveTo(point);
  await tester.pump();
  return mouse;
}

void main() {
  const canvas = Offset(640, 360);
  final volume = find.byType(KonataVolumeControl);
  final volumeTrack = find.descendant(
    of: find.byType(CompositedTransformFollower),
    matching: find.byWidgetPredicate(
      (w) => w is RawGestureDetector && w.gestures.containsKey(VerticalDragGestureRecognizer),
    ),
  );

  testWidgets('桌面暂停唤醒上下胶囊，静止 1500 毫秒后收起，移动鼠标可再次唤醒', (tester) async {
    final controller = await _playVideo(tester);
    await _expectIdleHide(tester);
    await controller.setPlaying(false);
    await tester.pump();
    _expectHud(true);
    await _expectIdleHide(tester);
    expect(controller.state.isPlaying, isFalse);
    final mouse = await _mouseAt(tester, canvas);
    _expectHud(true);
    await tester.pump(const Duration(seconds: 1));
    await mouse.moveBy(const Offset(8, 0));
    await _expectIdleHide(tester);
  });

  testWidgets('播放和暂停切换时只要胶囊可见就重新计时', (tester) async {
    final controller = await _playVideo(tester);
    await tester.pump(const Duration(seconds: 1));
    await controller.setPlaying(false);
    await tester.pump(const Duration(seconds: 1));
    _expectHud(true);
    await controller.setPlaying(true);
    await tester.pump();
    await _expectIdleHide(tester);
  });

  testWidgets('会话就绪前保留操作入口，就绪后即使没有开始播放也会自动收起', (tester) async {
    final (:harness, :seeded) = await seedVideoTest();
    final controller = harness.createController(enablePeriodicTimers: false);
    final request = VideoLaunchRequest(workId: seeded.work.id, initialPlaying: false);
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: EmbeddedVideoPage(request: request, controller: controller),
      ),
    );
    await tester.pump(const Duration(seconds: 2));
    _expectHud(true);
    await awaitPlaybackIo(tester, controller.initialize(request));
    await tester.pump();
    expect(controller.state.isPlaying, isFalse);
    await _expectIdleHide(tester);
  });

  testWidgets('触屏暂停后胶囊和锁钮同步收起，单击可唤醒，锁屏保留独立的解锁倒计时', (tester) async {
    final controller = await _playVideo(tester, platform: KonataPlatform.androidPhone);
    final lock = find.byKey(const ValueKey('video_screen_lock_button'));
    await controller.setPlaying(false);
    await _expectIdleHide(tester);
    expect(lock, findsNothing);
    await tester.tapAt(canvas);
    await tester.pump(const Duration(milliseconds: 350));
    _expectHud(true);
    expect(lock, findsOneWidget);
    await tester.tap(lock);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    _expectHud(false);
    expect(lock, findsOneWidget);
    await tester.tap(lock);
    await tester.pump();
    _expectHud(true);
    await _expectIdleHide(tester);
    expect(controller.state.isPlaying, isFalse);
  });

  testWidgets('片头和片尾提示可在播放期间独立隐藏', (tester) async {
    final client = FakeLibMpvClient()
      ..chapterList = const [
        PlaybackChapter(index: 0, title: 'OP', startSeconds: 0, endSeconds: 90),
        PlaybackChapter(index: 1, title: 'Part A', startSeconds: 90, endSeconds: 1110),
        PlaybackChapter(index: 2, title: 'ED', startSeconds: 1110, endSeconds: 1200),
      ];
    final controller = await _playVideo(tester, client: client);
    final store = controller.env.preferencesStore;
    final skip = find.byKey(const ValueKey('video_skip_chapter_pill'));
    controller.handlePositionUpdate(46);
    await tester.pump();
    expect(skip, findsOneWidget);
    store.update((p) => p.copyWith(showOpeningSkip: false));
    await tester.pumpAndSettle();
    expect(skip, findsNothing);
    controller.handlePositionUpdate(1140);
    await tester.pump();
    expect(skip, findsOneWidget);
    store.update((p) => p.copyWith(showEndingSkip: false));
    await tester.pumpAndSettle();
    expect(skip, findsNothing);
  });

  testWidgets('片头第 46 秒显示跳过按钮，播放进度持续更新时上下胶囊仍按时隐藏', (tester) async {
    final client = FakeLibMpvClient()
      ..chapterList = const [
        PlaybackChapter(index: 0, title: 'OP', startSeconds: 0, endSeconds: 90),
        PlaybackChapter(index: 1, title: 'Part A', startSeconds: 90, endSeconds: 1200),
      ];
    final controller = await _playVideo(tester, client: client);
    final skip = find.byKey(const ValueKey('video_skip_chapter_pill'));
    controller.handlePositionUpdate(46);
    await tester.pump();
    expect(controller.state.activeSkipWindow?.kind, SkipActionKind.skipOp);
    expect(skip, findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
    controller.handlePositionUpdate(47);
    await tester.pump(const Duration(milliseconds: 499));
    _expectHud(true);
    await tester.pump(const Duration(milliseconds: 1));
    _expectHud(false);
    expect(skip, findsOneWidget);
  });

  testWidgets('鼠标抖动 1 像素不延迟隐藏也不唤醒，累计移动 2 像素才生效', (tester) async {
    await _playVideo(tester);
    final mouse = await _mouseAt(tester, canvas);
    await tester.pump(const Duration(milliseconds: 1000));
    await mouse.moveBy(const Offset(1, 0));
    await tester.pump(const Duration(milliseconds: 500));
    _expectHud(false);
    await mouse.moveTo(canvas);
    await mouse.moveBy(const Offset(1, 0));
    await tester.pump();
    _expectHud(false);
    await mouse.moveBy(const Offset(1, 0));
    await tester.pump();
    _expectHud(true);
    await _expectIdleHide(tester);
  });

  testWidgets('桌面播放时鼠标静止在音量按钮上，1500 毫秒后同时收起上下胶囊', (tester) async {
    await _playVideo(tester);
    await _mouseAt(tester, tester.getCenter(volume));
    expect(volumeTrack, findsOneWidget);
    await _expectIdleHide(tester);
    expect(volumeTrack, findsNothing);
  });

  testWidgets('在音量浮窗上移动鼠标会续时，停住后浮窗与上下胶囊一起隐藏', (tester) async {
    await _playVideo(tester);
    final mouse = await _mouseAt(tester, tester.getCenter(volume));
    await mouse.moveTo(tester.getCenter(volumeTrack));
    await tester.pump(const Duration(seconds: 1));
    await mouse.moveBy(const Offset(0, -5));
    await tester.pump();
    await _expectIdleHide(tester);
    expect(volumeTrack, findsNothing);
  });

  testWidgets('滚轮调音后单击隐藏，移动鼠标重新显示，旧音量浮窗不会阻止再次隐藏', (tester) async {
    await _playVideo(tester);
    final mouse = await _mouseAt(tester, canvas);
    await tester.sendEventToBinding(const PointerScrollEvent(position: canvas, scrollDelta: Offset(0, 120)));
    await tester.pump();
    await tester.pump();
    expect(volumeTrack, findsOneWidget);
    await mouse.down(canvas);
    await mouse.up();
    await tester.pump();
    _expectHud(false);
    await mouse.moveBy(const Offset(20, 0));
    await tester.pump();
    _expectHud(true);
    await _expectIdleHide(tester);
  });

  for (final cancel in [false, true]) {
    final action = cancel ? '取消' : '松开';
    testWidgets('进度条拖动期间静止仍显示，$action后重新计时', (tester) async {
      await _playVideo(tester);
      final point = tester.getCenter(find.byKey(const ValueKey('video_capsule_progress_rail')));
      final mouse = await _mouseAt(tester, point);
      await mouse.down(point);
      await mouse.moveBy(const Offset(30, 0));
      await tester.pump();
      expect(find.byKey(const ValueKey('video_thumbnail_preview_bubble')), findsOneWidget);
      await tester.pump(const Duration(seconds: 4));
      _expectHud(true);
      await (cancel ? mouse.cancel() : mouse.up());
      await tester.pump();
      await _expectIdleHide(tester);
    });

    testWidgets('音量浮窗拖动期间静止仍显示，$action后重新计时', (tester) async {
      final controller = await _playVideo(tester);
      final mouse = await _mouseAt(tester, tester.getCenter(volume));
      final point = tester.getCenter(volumeTrack);
      await mouse.moveTo(point);
      await mouse.down(point);
      final before = controller.state.volume;
      await mouse.moveBy(const Offset(0, 24));
      await tester.pump();
      expect(controller.state.volume, lessThan(before));
      await tester.pump(const Duration(seconds: 4));
      _expectHud(true);
      expect(volumeTrack, findsOneWidget);
      await (cancel ? mouse.cancel() : mouse.up());
      await tester.pump();
      await _expectIdleHide(tester);
    });
  }

  testWidgets('截图菜单打开时保持上下胶囊，关闭菜单后可再次自动隐藏', (tester) async {
    await _playVideo(tester);
    await tester.tap(find.byKey(const ValueKey('video_capsule_screenshot_button')));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('纯净原画'), findsOneWidget);
    _expectHud(true);
    await tester.tapAt(canvas);
    await tester.pumpAndSettle();
    expect(find.text('纯净原画'), findsNothing);
    _expectHud(true);
    await tester.pump(const Duration(milliseconds: 1500));
    _expectHud(false);
  });
}
