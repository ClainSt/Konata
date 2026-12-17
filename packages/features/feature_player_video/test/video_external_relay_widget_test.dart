import 'dart:async';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/video_test_harness.dart';

Finder _key(String name) => find.byKey(ValueKey(name));

Future<({VideoTestHarness harness, VideoPlaybackController controller, SampleAnime seeded})> _openVideo(
  WidgetTester tester, {
  VoidCallback? onClose,
  bool multiVersion = false,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 720);
  addTearDown(tester.view.reset);
  final (:harness, :seeded) = await seedVideoTest();
  if (multiVersion) {
    harness.databases.library.mediaVariants.upsert(
      MediaVariantRecord(
        id: const VariantId.trusted('extra'),
        workId: seeded.work.id,
        episodeId: seeded.ep1.id,
        sourceId: seeded.v1.sourceId,
        relativePath: 'extra.mkv',
        fileName: 'extra.mkv',
        fileSize: 1024,
      ),
    );
  }
  final controller = harness.createController(enablePeriodicTimers: false);
  final request = VideoLaunchRequest(workId: seeded.work.id, episodeId: seeded.ep1.id, variantId: seeded.v1.id);
  await awaitPlaybackIo(tester, controller.initialize(request));
  controller.handleDurationUpdate(1200);
  await tester.pumpWidget(
    wrapVideoTestApp(
      child: EmbeddedVideoPage(request: request, controller: controller, onClose: onClose),
    ),
  );
  await tester.pump();
  expect(_key('video_capsule_progress_rail'), findsOneWidget);
  return (harness: harness, controller: controller, seeded: seeded);
}

Future<void> _launchRelay(WidgetTester tester) async {
  await tester.tap(_key('video_external_relay_button'));
  await tester.pump();
  expect(find.text('外部播放器接力中'), findsOneWidget);
}

void main() {
  testWidgets('外部启动等待时取消拖动和预览，启动失败恢复原进度与播放入口', (tester) async {
    final (:harness, :controller, seeded: _) = await _openVideo(tester);
    final launch = Completer<LaunchPlaybackResult>();
    harness.desktopRelay.launchHandler = () => launch.future;
    await controller.setPlaying(true);
    controller.handlePositionUpdate(42);
    await tester.pump();
    final rail = _key('video_capsule_progress_rail');
    final drag = await tester.startGesture(tester.getCenter(rail), kind: PointerDeviceKind.mouse);
    await drag.moveBy(const Offset(40, 0));
    await tester.pump();
    expect(_key('video_thumbnail_preview_bubble'), findsOneWidget);
    await _launchRelay(tester);
    await drag.up();
    // 指针离开轨道，恢复内置控件时不会触发新的悬停预览。
    await drag.removePointer();
    await tester.pump(const Duration(seconds: 3));
    expect(rail, findsNothing);
    expect(_key('video_thumbnail_preview_bubble'), findsNothing);
    expect(_key('video_external_relay_button'), findsNothing);
    expect(controller.positionNotifier.value.inSeconds, 42);
    launch.complete(const LaunchPlaybackResult(launched: false, message: '启动失败'));
    await tester.pumpAndSettle();
    expect(find.text('外部播放器接力中'), findsNothing);
    expect(_key('video_external_relay_button'), findsOneWidget);
    expect(rail, findsOneWidget);
    expect(_key('video_thumbnail_preview_bubble'), findsNothing);
    expect(controller.positionNotifier.value.inSeconds, 42);
    expect(controller.state.isPlaying, isTrue);
  });

  testWidgets('接力期间只读显示外部进度，屏蔽内置手势和快捷键，结束后恢复控件', (tester) async {
    final (:harness, :controller, seeded: _) = await _openVideo(tester);
    await _launchRelay(tester);
    final progress = harness.desktopRelay.lastProgressCallback!;
    await progress(145, 1200, isFinal: false);
    await tester.pump(const Duration(seconds: 4));
    expect(find.text('外部播放器接力中'), findsOneWidget);
    expect(find.textContaining('02:25'), findsOneWidget);
    expect(find.byType(VideoTouchGestureLayer), findsNothing);
    expect(find.byType(KonataVolumeControl), findsNothing);
    for (final key in [
      'video_play_pause_button',
      'video_capsule_progress_rail',
      'video_audio_only_button',
      'video_subtitles_sheet_button',
      'video_audio_sheet_button',
      'video_top_video_sheet_button',
      'video_capsule_screenshot_button',
      'video_probe_toggle_button',
      'video_external_relay_button',
    ]) {
      expect(_key(key), findsNothing, reason: key);
    }
    final initial = controller.state;
    for (final key in [
      LogicalKeyboardKey.space,
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.keyM,
    ]) {
      await tester.sendKeyEvent(key);
    }
    const center = Offset(640, 360);
    await tester.tapAt(center);
    await tester.tapAt(center);
    await tester.sendEventToBinding(const PointerScrollEvent(position: center, scrollDelta: Offset(0, 120)));
    await tester.pump();
    expect(controller.state.isPlaying, isFalse);
    expect(controller.state.volume, initial.volume);
    expect(controller.state.isMuted, initial.isMuted);
    expect(controller.positionNotifier.value.inSeconds, 145);
    expect(find.textContaining('音量 '), findsNothing);

    await progress(148, 1200, isFinal: true);
    await tester.pump();
    expect(find.text('外部播放器接力中'), findsNothing);
    expect(_key('video_play_pause_button'), findsOneWidget);
    expect(_key('video_capsule_progress_rail'), findsOneWidget);
    expect(find.byType(VideoTouchGestureLayer), findsOneWidget);
    expect(find.byType(KonataVolumeControl), findsOneWidget);
    expect(controller.state.isPlaying, isFalse);
  });

  testWidgets('接力时选集侧栏不显示同集版本和章节，切到下一集后迟到回调不干扰新画面', (tester) async {
    final (:harness, :controller, :seeded) = await _openVideo(tester, multiVersion: true);
    expect(controller.state.currentBundle!.variantsForEpisode(seeded.ep1.id), hasLength(2));
    await _launchRelay(tester);
    final progress = harness.desktopRelay.lastProgressCallback!;
    await tester.tap(_key('video_episodes_sheet_button'));
    await tester.pumpAndSettle();
    expect(find.text('选集'), findsOneWidget);
    expect(find.text('当前分集版本切换'), findsNothing);
    expect(find.text('章节'), findsNothing);
    expect(find.text('字幕'), findsNothing);
    expect(find.text('音频'), findsNothing);
    expect(find.text('画面'), findsNothing);
    await tester.tap(find.textContaining('邂逅'));
    await tester.pumpAndSettle();
    expect(controller.state.currentEpisode.id, seeded.ep2.id);
    expect(find.text('章节'), findsOneWidget);
    expect(find.text('外部播放器接力中'), findsNothing);
    await progress(559, 1200, isFinal: true);
    await tester.pump();
    expect(controller.positionNotifier.value.inSeconds, 0);
    expect(_key('video_play_pause_button'), findsOneWidget);
  });

  testWidgets('接力期间窄窗和桌面小窗保留状态、切集和退出，展开后可正常返回', (tester) async {
    var closed = false;
    final (:harness, controller: _, seeded: _) = await _openVideo(tester, onClose: () => closed = true);
    await _launchRelay(tester);
    tester.view.physicalSize = const Size(320, 240);
    await tester.pump(const Duration(seconds: 4));
    expect(tester.takeException(), isNull);
    expect(find.text('外部播放器接力中'), findsOneWidget);
    expect(_key('video_next_episode_button'), findsOneWidget);
    expect(_key('video_capsule_time_text'), findsNothing);
    await tester.tap(_key('video_mini_mode_button'));
    await tester.pump();
    expect(find.text('外部播放器接力中'), findsOneWidget);
    expect(_key('mini_player_next_button'), findsOneWidget);
    expect(_key('mini_player_close_button'), findsOneWidget);
    expect(_key('mini_player_play_pause_button'), findsNothing);
    await tester.tap(_key('mini_player_expand_button'));
    await tester.pump();
    await tester.tap(_key('video_back_button'));
    expect(closed, isTrue);
    await harness.desktopRelay.lastProgressCallback!(0, 1200, isFinal: true);
  });
}
