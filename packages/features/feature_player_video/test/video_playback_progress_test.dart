import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/video_test_harness.dart';

void main() {
  final rail = find.byKey(const ValueKey('video_capsule_progress_rail'));
  final bubble = find.byKey(const ValueKey('video_thumbnail_preview_bubble'));
  final clock = find.byKey(const ValueKey('video_capsule_time_text'));
  final marker = find.byKey(const ValueKey('video_chapter_marker_8'));
  late ValueNotifier<Duration> position;
  late ValueNotifier<Duration> duration;
  late ValueNotifier<Duration> buffer;
  late List<double> seeks;

  setUp(() {
    position = ValueNotifier(const Duration(seconds: 240));
    duration = ValueNotifier(const Duration(seconds: 1200));
    buffer = ValueNotifier(Duration.zero);
    seeks = [];
  });

  tearDown(() {
    position.dispose();
    duration.dispose();
    buffer.dispose();
  });

  Future<void> mount(
    WidgetTester tester, {
    ValueNotifier<Duration>? source,
    int variant = 1,
  }) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: Center(
          child: VideoPlaybackCapsule(
            isPlaying: true,
            hasPreviousEpisode: true,
            hasNextEpisode: true,
            speed: 1,
            volume: 80,
            isMuted: false,
            isFullscreen: false,
            positionListenable: source ?? position,
            progressSource: (1, variant),
            durationListenable: duration,
            bufferedListenable: buffer,
            chapters: const [
              PlaybackChapter(
                index: 8,
                title: '正片',
                startSeconds: 600,
                endSeconds: 1200,
              ),
              PlaybackChapter(
                index: 3,
                title: '序幕',
                startSeconds: 120,
                endSeconds: 600,
              ),
            ],
            onTogglePlayPause: () {},
            onSeek: seeks.add,
            onPreviousEpisode: () {},
            onNextEpisode: () {},
            onVolumeChanged: (_) {},
            onToggleMute: () {},
            onOpenEpisodesSheet: () {},
            onOpenSubtitlesSheet: () {},
            onOpenAudioSheet: () {},
            onOpenVideoSheet: () {},
            onToggleFullscreen: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<TestGesture> dragToChapter(WidgetTester tester) async {
    final rect = tester.getRect(rail);
    final drag = await tester.startGesture(
      rect.centerLeft + const Offset(45, 0),
    );
    await drag.moveBy(const Offset(50, 0));
    await tester.pump();
    await drag.moveTo(rect.center + const Offset(2, 0));
    await tester.pumpAndSettle();
    expect(bubble, findsOneWidget);
    expect(tester.widget<Text>(clock).data, '10:00 / 20:00');
    return drag;
  }

  testWidgets('同一区间复用标记，正反跨过乱序章节起点时即时变色', (tester) async {
    await mount(tester);
    CustomPainter painter() => tester
        .widget<CustomPaint>(
          find.descendant(of: marker, matching: find.byType(CustomPaint)),
        )
        .painter!;
    final before = painter();
    position.value = const Duration(milliseconds: 599999);
    await tester.pump();
    expect(painter(), same(before));
    position.value = const Duration(seconds: 600);
    await tester.pump();
    final after = painter();
    expect(after.shouldRepaint(before), isTrue);
    position.value = const Duration(seconds: 700);
    await tester.pump();
    expect(painter(), same(after));
    position.value = const Duration(milliseconds: 599999);
    await tester.pump();
    expect(painter().shouldRepaint(after), isTrue);
    expect(painter().shouldRepaint(before), isFalse);
    duration.value = const Duration(seconds: 500);
    await tester.pump();
    expect(marker, findsNothing);
  });

  testWidgets('取消已识别的拖动后不跳转，时间显示恢复实时进度并可回退', (tester) async {
    await mount(tester);
    final drag = await dragToChapter(tester);
    position.value = const Duration(seconds: 241);
    await tester.pump();
    expect(tester.widget<Text>(clock).data, '10:00 / 20:00');
    await drag.cancel();
    await tester.pumpAndSettle();
    expect(seeks, isEmpty);
    expect(bubble, findsNothing);
    expect(tester.widget<Text>(clock).data, '04:01 / 20:00');
    position.value = const Duration(seconds: 240);
    await tester.pump();
    expect(tester.widget<Text>(clock).data, '04:00 / 20:00');
    final next = await dragToChapter(tester);
    await next.up();
    await tester.pumpAndSettle();
    expect(seeks, [600.0]);
  });

  testWidgets('时长归零撤销旧手势，恢复时不残留预览或拖动时间', (tester) async {
    await mount(tester);
    final drag = await dragToChapter(tester);
    duration.value = Duration.zero;
    await tester.pump();
    expect(rail, findsNothing);
    expect(bubble, findsNothing);
    duration.value = const Duration(seconds: 1200);
    await tester.pumpAndSettle();
    await drag.up();
    await tester.pump();
    expect(tester.widget<Text>(clock).data, '04:00 / 20:00');
    expect(seeks, isEmpty);
  });

  testWidgets('同帧时长清零后收到的移动和松手不能恢复旧目标', (tester) async {
    await mount(tester);
    final drag = await dragToChapter(tester);
    duration.value = Duration.zero;
    await drag.moveBy(const Offset(30, 0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(seeks, isEmpty);
    expect(bubble, findsNothing);
  });

  testWidgets('时长回报与移动同帧到达时，按新时长定位并排除失效章节', (tester) async {
    await mount(tester);
    final drag = await dragToChapter(tester);
    final rect = tester.getRect(rail);
    duration.value = const Duration(seconds: 500);
    await drag.moveTo(rect.center + Offset(rect.width * 0.25, 0));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(clock).data, '06:15 / 08:20');
    await drag.up();
    await tester.pumpAndSettle();
    expect(seeks.single, closeTo(375, 0.01));
  });

  testWidgets('拖动期间缩短时长，预览和最终跳转都以新片尾为限', (tester) async {
    await mount(tester);
    final drag = await dragToChapter(tester);
    duration.value = const Duration(seconds: 500);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(clock).data, '08:20 / 08:20');
    expect(find.text('正片'), findsNothing);
    await drag.up();
    await tester.pumpAndSettle();
    expect(seeks, [500.0]);
  });

  testWidgets('替换同长片源的进度通知器后旧手势不能提交', (tester) async {
    await mount(tester);
    final drag = await dragToChapter(tester);
    final next = ValueNotifier(const Duration(seconds: 40));
    addTearDown(next.dispose);
    await mount(tester, source: next);
    await drag.up();
    await tester.pumpAndSettle();
    expect(seeks, isEmpty);
    expect(bubble, findsNothing);
    expect(tester.widget<Text>(clock).data, '00:40 / 20:00');
  });

  testWidgets('旧进度条卸载后收到取消事件，不打断新片源正在拖动的进度', (tester) async {
    await mount(tester);
    final previous = await dragToChapter(tester);
    await mount(tester, variant: 2);
    final current = await dragToChapter(tester);
    await previous.cancel();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(bubble, findsOneWidget);
    expect(seeks, isEmpty);
    await current.up();
    await tester.pumpAndSettle();
    expect(seeks, [600.0]);
  });

  testWidgets('控制器已切换版本且界面尚未重建时，松手不能覆盖新进度', (tester) async {
    tester.view.physicalSize = const Size(1280, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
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
    final controller = harness.createController(enablePeriodicTimers: false);
    addTearDown(controller.dispose);
    final request = VideoLaunchRequest(workId: seeded.work.id);
    await controller.initialize(request);
    controller.handleDurationUpdate(1200);
    controller.handlePositionUpdate(240);
    await tester.pumpWidget(
      wrapVideoTestApp(
        child: EmbeddedVideoPage(request: request, controller: controller),
      ),
    );
    await tester.pump();
    final rect = tester.getRect(rail);
    final drag = await tester.startGesture(
      rect.centerLeft + const Offset(42, 0),
    );
    await drag.moveBy(const Offset(55, 0));
    await drag.moveTo(rect.center);
    await tester.pump();
    expect(bubble, findsOneWidget);
    final next = controller.state.currentVariant.id == seeded.v1.id
        ? alternate
        : seeded.v1;
    await controller.switchVariant(next);
    expect(controller.state.currentVariant.id, next.id);
    final preserved = controller.positionNotifier.value;
    expect(preserved.inSeconds, 240);
    await drag.up();
    await tester.pump();
    expect(controller.positionNotifier.value, preserved);
    expect(bubble, findsNothing);
    await tester.tapAt(rect.center);
    await tester.pump();
    expect(controller.positionNotifier.value.inSeconds, 600);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('同一控制器切换等长版本后丢弃旧手势，新手势仍可提交', (tester) async {
    await mount(tester);
    final drag = await dragToChapter(tester);
    await mount(tester, variant: 2);
    await drag.up();
    await tester.pumpAndSettle();
    expect(seeks, isEmpty);
    expect(bubble, findsNothing);
    expect(tester.widget<Text>(clock).data, '04:00 / 20:00');
    final next = await dragToChapter(tester);
    await next.up();
    await tester.pumpAndSettle();
    expect(seeks, [600.0]);
  });
}
