import 'dart:io';
import 'dart:ui' as ui;

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/video_test_harness.dart';

const _speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0];

Future<void> _capture(WidgetTester tester, String name) async {
  final root = Platform.environment['KONATA_VIDEO_CAPTURE'];
  if (root == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('video_picture_capture')),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      Directory(root).createSync(recursive: true);
      File('$root/$name.png').writeAsBytesSync(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
    } finally {
      image.dispose();
    }
  });
}

Future<void> _show(
  WidgetTester tester,
  Finder item,
  Finder scrollable, {
  double delta = 120,
}) async {
  if (item.evaluate().isEmpty) {
    await tester.scrollUntilVisible(item, delta, scrollable: scrollable);
  }
  await tester.ensureVisible(item);
  await tester.pumpAndSettle();
  expect(item.hitTestable(), findsOneWidget);
}

void main() {
  for (final (name, platform, size, scale) in const [
    ('windows-1440-1x', KonataPlatform.windows, Size(1440, 900), 1.0),
    ('phone-810-1x', KonataPlatform.androidPhone, Size(810, 386), 1.0),
    ('phone-667-2x', KonataPlatform.androidPhone, Size(667, 375), 2.0),
    ('tablet-1024-2x', KonataPlatform.androidTablet, Size(1024, 700), 2.0),
  ]) {
    testWidgets('实际画面页比例与倍速下拉完整可选并保留会话 $name', (tester) async {
      final touch = platform != KonataPlatform.windows;
      debugDefaultTargetPlatformOverride = touch
          ? TargetPlatform.android
          : TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.padding = touch
          ? const FakeViewPadding(top: 12, bottom: 18, right: 28)
          : FakeViewPadding.zero;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      if (Platform.environment['KONATA_VIDEO_CAPTURE'] != null) {
        await tester.runAsync(() async {
          final font = FontLoader('KonataNotoCJK')
            ..addFont(
              File(
                '../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf',
              ).readAsBytes().then(ByteData.sublistView),
            );
          await font.load();
          final path = Platform.environment['KONATA_DETAIL_CAPTURE_ICONS'];
          if (path != null) {
            final icons = FontLoader('MaterialIcons')
              ..addFont(File(path).readAsBytes().then(ByteData.sublistView));
            await icons.load();
          }
        });
      }
      final harness = await VideoTestHarness.create(platform: platform);
      addTearDown(harness.dispose);
      final seeded = await harness.seedSampleAnime();
      final client = FakeLibMpvClient();
      var created = 0;
      final controller = harness.createController(
        libMpvClientFactory: touch
            ? null
            : () => created++ == 0 ? client : FakeLibMpvClient(),
        enablePeriodicTimers: false,
      );
      addTearDown(controller.dispose);
      final request = VideoLaunchRequest(workId: seeded.work.id);
      await controller.initialize(request);
      controller.handleDurationUpdate(1200);
      controller.handlePositionUpdate(65);
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('video_picture_capture'),
          child: wrapVideoTestApp(
            child: EmbeddedVideoPage(request: request, controller: controller),
          ),
        ),
      );
      await tester.pumpAndSettle();
      try {
        final open = find.byKey(const ValueKey('video_top_video_sheet_button'));
        await tester.tap(open);
        await tester.pumpAndSettle();
        final sheet = find.byKey(const ValueKey('video_side_sheet'));
        final content = find.byKey(const ValueKey('video_side_sheet_content'));
        expect(sheet, findsOneWidget);
        final scrollable = find
            .descendant(of: content, matching: find.byType(Scrollable))
            .first;
        await _show(tester, find.text('画面比例'), scrollable);
        await _capture(tester, '$name-aspect');
        final aspect = find.byType(KonataDropdown<VideoAspectMode>);
        final speed = find.byType(KonataDropdown<double>);
        expect(aspect, findsOneWidget, reason: '比例须复用公共下拉，不再铺开按钮');
        expect(
          tester
              .widget<KonataDropdown<VideoAspectMode>>(aspect)
              .options
              .map((o) => o.value),
          orderedEquals(VideoAspectMode.values),
        );
        final initialClientCount = created;
        final loads = client.commands
            .where((args) => args.first == 'loadfile')
            .length;
        if (!touch) {
          expect(initialClientCount, greaterThanOrEqualTo(1));
          expect(loads, greaterThan(0));
        }
        final menu = find.descendant(
          of: find.byType(CompositedTransformFollower),
          matching: find.byType(KonataGlassPanel),
        );
        Future<void> choose(
          Finder control,
          String label, {
          String? currentLabel,
          String? captureName,
        }) async {
          await _show(tester, control, scrollable);
          await tester.tap(control);
          await tester.pumpAndSettle();
          expect(menu, findsOneWidget);
          final bounds = tester.getRect(menu);
          expect(bounds.left, greaterThanOrEqualTo(11.9));
          expect(bounds.right, lessThanOrEqualTo(size.width - 11.9));
          expect(bounds.top, greaterThanOrEqualTo(0));
          expect(bounds.bottom, lessThanOrEqualTo(size.height));
          final list = find
              .descendant(of: menu, matching: find.byType(Scrollable))
              .first;
          if (currentLabel != null) {
            final old = find.descendant(
              of: menu,
              matching: find.text(currentLabel),
            );
            await _show(tester, old, list);
            final row = find.ancestor(
              of: old,
              matching: find.byType(KonataPopoverOptionTile),
            );
            expect(
              tester.widget<KonataPopoverOptionTile>(row).selected,
              isTrue,
            );
          }
          final option = find.descendant(of: menu, matching: find.text(label));
          final labels = tester
              .widget<KonataDropdown<dynamic>>(control)
              .options
              .map((o) => o.label)
              .toList();
          final backward =
              currentLabel != null &&
              labels.indexOf(label) < labels.indexOf(currentLabel);
          await _show(tester, option, list, delta: backward ? -120 : 120);
          if (captureName != null) await _capture(tester, captureName);
          await tester.tap(option);
          await tester.pumpAndSettle();
          expect(menu, findsNothing);
          expect(tester.takeException(), isNull);
        }

        for (final mode in VideoAspectMode.values) {
          final prior = controller.state.aspectMode;
          await choose(
            aspect,
            mode.label,
            currentLabel: prior.label,
            captureName: mode == VideoAspectMode.cover
                ? '$name-aspect-menu'
                : null,
          );
          expect(controller.state.aspectMode, mode);
          expect(
            tester.widget<KonataDropdown<VideoAspectMode>>(aspect).value,
            mode,
          );
          if (!touch) {
            expect(
              client.properties['keepaspect'],
              mode != VideoAspectMode.stretch,
            );
            expect(
              client.properties['panscan'],
              mode == VideoAspectMode.cover ? 1.0 : 0.0,
            );
            expect(client.properties['video-aspect-override'], switch (mode) {
              VideoAspectMode.ratio16x9 => '16:9',
              VideoAspectMode.ratio4x3 => '4:3',
              _ => '-1',
            });
          }
        }

        await _show(tester, speed, scrollable);
        expect(
          tester
              .widget<KonataDropdown<double>>(speed)
              .options
              .map((o) => o.value),
          orderedEquals(_speeds),
        );
        for (final rate in _speeds) {
          final prior = controller.state.speed;
          await choose(
            speed,
            '${rate}x',
            currentLabel: '${prior}x',
            captureName: rate == 3.0 ? '$name-speed-menu' : null,
          );
          expect(controller.state.speed, rate);
          if (!touch) expect(client.properties['speed'], rate);
          expect(
            harness.preferencesStore.read().qualityConfig.defaultSpeed,
            rate,
          );
          expect(tester.widget<KonataDropdown<double>>(speed).value, rate);
        }
        // 非菜单预设的现有合法倍速不应被下拉伪装成其他已选值。
        controller.setPlaybackSpeed(1.1);
        await tester.pumpAndSettle();
        await _show(tester, speed, scrollable);
        expect(tester.widget<KonataDropdown<double>>(speed).value, 1.1);
        expect(
          tester
              .widget<KonataDropdown<double>>(speed)
              .options
              .any((o) => o.value == 1.1),
          isTrue,
        );
        await choose(speed, '1.25x', currentLabel: '1.1x');
        final close = find.descendant(
          of: sheet,
          matching: find.byType(KonataGlassCloseButton),
        );
        await tester.tap(close);
        await tester.pumpAndSettle();
        expect(sheet, findsNothing);
        await tester.tap(open);
        await tester.pumpAndSettle();
        await _show(tester, aspect, scrollable);
        expect(
          tester.widget<KonataDropdown<VideoAspectMode>>(aspect).value,
          VideoAspectMode.ratio4x3,
        );
        await _show(tester, speed, scrollable);
        expect(tester.widget<KonataDropdown<double>>(speed).value, 1.25);
        expect(controller.positionNotifier.value.inSeconds, 65);
        if (!touch) {
          // 缩略图预热也可能创建客户端，验证操作前后实例数量及主播放加载次数不变。
          expect(created, initialClientCount);
          expect(
            client.commands.where((args) => args.first == 'loadfile').length,
            loads,
          );
        }
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    });
  }
}
