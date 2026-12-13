import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

class _Clock extends ValueNotifier<Duration> {
  _Clock(super.value);

  bool get subscribed => hasListeners;
}

void main() {
  final track = find.byKey(const ValueKey('audio_leaf_scrubber_track'));

  Widget bar(
    ValueNotifier<Duration> position,
    ValueNotifier<Duration> total,
    List<Duration> seeks,
  ) => MaterialApp(
    theme: KonataTheme.darkTheme(),
    home: Scaffold(
      body: Center(
        child: SizedBox(
          width: 400,
          child: AudioLeafDurationScrubber(
            positionListenable: position,
            durationListenable: total,
            onSeekTo: (target) async => seeks.add(target),
          ),
        ),
      ),
    ),
  );

  testWidgets('同秒播放只重绘轨道，跨秒、回退、切换时钟与时长更新不遗漏', (tester) async {
    final position = _Clock(const Duration(milliseconds: 59001));
    final total = _Clock(const Duration(seconds: 180));
    final replacement = _Clock(const Duration(seconds: 13));
    addTearDown(position.dispose);
    addTearDown(total.dispose);
    addTearDown(replacement.dispose);
    await tester.pumpWidget(bar(position, total, []));
    final gesture = tester.widget<GestureDetector>(track);
    final label = tester.widget<Text>(find.text('00:59'));
    final barPaint = tester.renderObject(
      find.descendant(of: track, matching: find.byType(CustomPaint)),
    );
    expect(barPaint.debugNeedsPaint, isFalse);
    position.value = const Duration(milliseconds: 59499);
    expect(barPaint.debugNeedsPaint, isTrue);
    await tester.pump();
    expect(barPaint.debugNeedsPaint, isFalse);
    expect(tester.widget<GestureDetector>(track), same(gesture));
    expect(tester.widget<Text>(find.text('00:59')), same(label));
    position.value = const Duration(milliseconds: 59500);
    await tester.pump();
    expect(find.text('01:00'), findsOneWidget);
    expect(tester.widget<GestureDetector>(track), same(gesture));
    position.value = const Duration(seconds: -1);
    await tester.pump();
    expect(find.text('00:00'), findsOneWidget);
    position.value = const Duration(seconds: 95);
    total.value = const Duration(seconds: 62);
    await tester.pump();
    expect(find.text('01:02'), findsNWidgets(2));
    await tester.pumpWidget(bar(replacement, total, []));
    expect(position.subscribed, isFalse);
    expect(find.text('00:13'), findsOneWidget);
    total.value = Duration.zero;
    await tester.pump();
    expect(find.text('00:00'), findsOneWidget);
    expect(find.text('--:--'), findsOneWidget);
    expect(tester.widget<GestureDetector>(track).onTapDown, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(replacement.subscribed, isFalse);
    expect(total.subscribed, isFalse);
  });

  testWidgets('进度条卸载后收到系统取消不再更新预览', (tester) async {
    final position = _Clock(const Duration(seconds: 10));
    final total = _Clock(const Duration(seconds: 180));
    addTearDown(position.dispose);
    addTearDown(total.dispose);
    final seeks = <Duration>[];
    await tester.pumpWidget(bar(position, total, seeks));
    final gesture = await tester.startGesture(tester.getCenter(track));
    await gesture.moveBy(const Offset(40, 0));
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await gesture.cancel();
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(position.subscribed, isFalse);
    expect(total.subscribed, isFalse);
    expect(seeks, isEmpty);
  });

  testWidgets('拖动中更换进度来源后原手势不能定位新曲目', (tester) async {
    final first = _Clock(const Duration(seconds: 10));
    final next = _Clock(const Duration(seconds: 15));
    final total = _Clock(const Duration(seconds: 180));
    addTearDown(first.dispose);
    addTearDown(next.dispose);
    addTearDown(total.dispose);
    final seeks = <Duration>[];
    await tester.pumpWidget(bar(first, total, []));
    final gesture = await tester.startGesture(tester.getCenter(track));
    await gesture.moveBy(const Offset(40, 0));
    await tester.pump();
    await tester.pumpWidget(bar(next, total, seeks));
    await gesture.moveBy(const Offset(60, 0));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(first.subscribed, isFalse);
    expect(seeks, isEmpty);
    expect(find.text('00:15'), findsOneWidget);
    await tester.tap(track);
    expect(seeks.single, const Duration(seconds: 90));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('拖动中修正总时长，预览和实际跳转同时限制到末尾', (tester) async {
    final position = _Clock(const Duration(seconds: 10));
    final total = _Clock(const Duration(seconds: 180));
    addTearDown(position.dispose);
    addTearDown(total.dispose);
    final seeks = <Duration>[];
    await tester.pumpWidget(bar(position, total, seeks));
    final gesture = await tester.startGesture(tester.getCenter(track));
    await gesture.moveBy(const Offset(40, 0));
    await gesture.moveBy(const Offset(60, 0));
    await tester.pump();
    expect(find.text('02:15'), findsOneWidget);
    total.value = const Duration(seconds: 60);
    await tester.pump();
    expect(find.text('01:00'), findsNWidgets(2));
    await gesture.up();
    await tester.pumpAndSettle();
    expect(seeks.last, const Duration(seconds: 60));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('拖动预览优先于内核回报，取消后立即恢复，松手定位到毫秒', (tester) async {
    final position = ValueNotifier(const Duration(seconds: 10));
    final total = ValueNotifier(const Duration(milliseconds: 180001));
    final seeks = <Duration>[];
    addTearDown(position.dispose);
    addTearDown(total.dispose);
    await tester.pumpWidget(bar(position, total, seeks));
    final rect = tester.getRect(track);
    Offset at(double ratio) =>
        Offset(rect.left + rect.width * ratio, rect.center.dy);
    final first = await tester.startGesture(at(0.2));
    await first.moveTo(at(0.4));
    await first.moveTo(at(0.75));
    await tester.pumpAndSettle();
    position.value = const Duration(seconds: 22);
    await tester.pump();
    expect(find.text('02:15'), findsOneWidget);
    final prior = seeks.length;
    await first.cancel();
    await tester.pumpAndSettle();
    expect(seeks, hasLength(prior));
    expect(find.text('00:22'), findsOneWidget);
    final second = await tester.startGesture(at(0.2));
    await second.moveTo(at(0.45));
    await second.moveTo(at(0.75));
    await tester.pump();
    await second.up();
    await tester.pumpAndSettle();
    expect(seeks.last, const Duration(milliseconds: 135001));
    await tester.tapAt(at(0.25));
    expect(seeks.last, const Duration(milliseconds: 45000));
    total.value = const Duration(milliseconds: 100);
    await tester.pump();
    expect(tester.widget<GestureDetector>(track).onTapDown, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
