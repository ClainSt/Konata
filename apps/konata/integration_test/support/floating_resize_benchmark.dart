import 'dart:developer' as developer;
import 'dart:math' as math;
import 'dart:ui' show FramePhase, FrameTiming, PointerDeviceKind;

import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// 通过桌面鼠标或移动端双指手势采样，保留原生解码会话。
Future<List<Map<String, Object>>> sampleFloatingResize({
  required WidgetTester tester,
  required IntegrationTestWidgetsFlutterBinding binding,
  required VideoPlaybackController controller,
  required Object? Function() nativeClient,
  required double? Function() nativePosition,
  required bool touch,
  int rounds = 5,
}) async {
  final mini = find.byKey(const ValueKey('video_floating_mini_player'));
  expect(mini, findsOneWidget);
  final originalClient = nativeClient();
  expect(originalClient, isNotNull);
  final originalPosition = nativePosition();
  expect(originalPosition, isNotNull);
  final viewport = MediaQuery.sizeOf(tester.element(mini));
  final baseWidth = touch ? math.min(200.0, viewport.width * .54) : 320.0;
  final output = <Map<String, Object>>[];
  for (var round = 0; round < rounds; round++) {
    controller.miniPlayerOffsetNotifier.value = const Offset(80, 80);
    controller.miniPlayerWidthNotifier.value = baseWidth;
    await tester.pump();
    final before = tester.getRect(mini);
    final frames = <FrameTiming>[];
    void observe(List<FrameTiming> batch) => frames.addAll(batch);
    binding.addTimingsCallback(observe);
    final widths = <double>[];
    final updates = <int>[];
    final start = developer.Timeline.now;
    final watch = Stopwatch()..start();
    final pointer = 20000 + round * 2;
    final gesture = await tester.startGesture(
      touch
          ? before.centerLeft + Offset(before.width * .25, 0)
          : before.bottomRight - const Offset(8, 8),
      pointer: pointer,
      kind: touch ? PointerDeviceKind.touch : PointerDeviceKind.mouse,
    );
    TestGesture? second;
    var released = false;
    try {
      if (touch) {
        second = await tester.startGesture(
          before.centerRight - Offset(before.width * .25, 0),
          pointer: pointer + 1,
        );
      }
      // 每轮扩大再缩小，按固定逻辑像素与真实时间间隔连续输入。
      for (final direction in [1, -1]) {
        for (var i = 0; i < 30; i++) {
          final tick = Stopwatch()..start();
          if (second != null) {
            final delta = Offset(baseWidth * .005 * direction, 0);
            await gesture.moveBy(-delta);
            await second.moveBy(delta);
          } else {
            await gesture.moveBy(
              Offset(5.0 * direction, 5.0 * direction * 9 / 16),
            );
          }
          await tester.pump();
          final size = tester.getSize(mini);
          expect(size.width / size.height, closeTo(16 / 9, .002));
          widths.add(size.width);
          updates.add(tick.elapsedMicroseconds);
          await Future<void>.delayed(const Duration(milliseconds: 16));
        }
      }
      await second?.up();
      await gesture.up();
      released = true;
      await tester.pump();
      final end = developer.Timeline.now;
      watch.stop();
      // Flutter 的帧时间戳与 Timeline 同用单调时钟；等待批量回调后只选手势窗口。
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      final selected = frames.where((f) {
        final vsync = f.timestampInMicroseconds(FramePhase.vsyncStart);
        return vsync >= start && vsync <= end;
      }).toList();
      expect(selected, isNotEmpty, reason: '手势窗口未捕获 Flutter 帧');
      expect(
        widths.reduce((a, b) => a > b ? a : b),
        greaterThan(before.width + (touch ? baseWidth * .22 : 90)),
      );
      expect(widths.last, closeTo(before.width, touch ? baseWidth * .25 : 35));
      expect(nativeClient(), same(originalClient));
      expect(tester.takeException(), isNull);
      final pos = nativePosition();
      expect(pos, isNotNull);
      output.add({
        'round': round,
        'source': 'local',
        'media': 'mini_resize',
        'gesture': touch ? 'pinch' : 'mouse',
        'elapsed_us': watch.elapsedMicroseconds,
        'width_start': before.width,
        'width_max': widths.reduce((a, b) => a > b ? a : b),
        'width_end': widths.last,
        'widths': widths,
        'updates_us': updates,
        'build_us': [for (final f in selected) f.buildDuration.inMicroseconds],
        'raster_us': [
          for (final f in selected) f.rasterDuration.inMicroseconds,
        ],
        'total_span_us': [for (final f in selected) f.totalSpan.inMicroseconds],
        'vsync_us': [
          for (final f in selected)
            f.timestampInMicroseconds(FramePhase.vsyncStart),
        ],
        'native_position_s': pos!,
      });
      debugPrint(
        'MINI_RESIZE: round=$round frames=${selected.length} width=${widths.first}..${widths.last} pos=$pos',
      );
    } finally {
      if (!released) {
        await second?.up();
        await gesture.up();
      }
      binding.removeTimingsCallback(observe);
    }
  }
  expect(nativePosition(), greaterThan(originalPosition! + 1));
  return output;
}
