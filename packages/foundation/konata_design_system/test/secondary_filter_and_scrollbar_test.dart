import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  testWidgets('横向内容无需滚动时滚轮交给外页，内层控件优先处理', (tester) async {
    final outer = ScrollController();
    final inner = ScrollController();
    addTearDown(outer.dispose);
    addTearDown(inner.dispose);
    var clicks = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            controller: outer,
            children: [
              Listener(
                onPointerSignal: (event) =>
                    KonataWheel.horizontalList(event, inner),
                child: SizedBox(
                  height: 160,
                  child: SingleChildScrollView(
                    controller: inner,
                    scrollDirection: Axis.horizontal,
                    child: Listener(
                      behavior: HitTestBehavior.opaque,
                      onPointerSignal: (event) =>
                          KonataWheel.vertical(event, (_) => clicks++),
                      child: const SizedBox(width: 100, height: 160),
                    ),
                  ),
                ),
              ),
              const SizedBox(height: 1800),
            ],
          ),
        ),
      ),
    );
    Future<void> wheel(double x) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(
          position: Offset(x, 60),
          scrollDelta: const Offset(0, 80),
        ),
      );
      await tester.pumpAndSettle();
    }

    expect(inner.position.maxScrollExtent, 0);
    await wheel(50);
    expect(clicks, 1);
    expect(outer.offset, 0);
    await wheel(250);
    expect(outer.offset, 80);
  });

  testWidgets('页面筛选与原画筛选共享光学材质且仅按需采样', (tester) async {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
      debugDefaultTargetPlatformOverride = platform;
      for (final dark in [true, false]) {
        for (final selected in [true, false]) {
          var taps = 0;
          const directKey = ValueKey('direct');
          const sampledKey = ValueKey('sampled');
          await tester.pumpWidget(
            MaterialApp(
              theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
              home: Scaffold(
                body: Center(
                  child: Column(
                    children: [
                      KonataFilterPill(
                        key: directKey,
                        label: '筛选',
                        selected: selected,
                        icon: Icons.tune_rounded,
                        onTap: () => taps++,
                      ),
                      KonataFilterPill(
                        key: sampledKey,
                        label: '筛选',
                        selected: selected,
                        icon: Icons.tune_rounded,
                        sampleBackdrop: true,
                        onTap: () => taps++,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          BoxDecoration material(Key key) =>
              tester
                      .widget<AnimatedContainer>(
                        find.descendant(
                          of: find.byKey(key),
                          matching: find.byType(AnimatedContainer),
                        ),
                      )
                      .decoration!
                  as BoxDecoration;
          expect(material(directKey), material(sampledKey));
          expect(material(directKey).gradient, isNotNull);
          expect(
            find.descendant(
              of: find.byKey(directKey),
              matching: find.byType(KonataAdaptiveBackdropBlur),
            ),
            findsNothing,
          );
          expect(
            find.descendant(
              of: find.byKey(sampledKey),
              matching: find.byType(KonataAdaptiveBackdropBlur),
            ),
            findsOneWidget,
          );
          if (platform == TargetPlatform.android) {
            expect(
              tester.getSize(find.byKey(directKey)).height,
              greaterThanOrEqualTo(48),
            );
          }
          await tester.tap(find.byKey(directKey));
          expect(taps, 1);
          expect(tester.takeException(), isNull);
        }
      }
    }
  });

  testWidgets('二级筛选跨端可读且支持选中、长名称和滚轮', (tester) async {
    final previous = debugDefaultTargetPlatformOverride;
    addTearDown(() => debugDefaultTargetPlatformOverride = previous);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.view.devicePixelRatio = 1;
    for (final size in const [
      Size(1440, 900),
      Size(1024, 700),
      Size(700, 1024),
      Size(390, 780),
      Size(780, 390),
    ]) {
      final touch = size.width != 1440;
      debugDefaultTargetPlatformOverride = touch
          ? TargetPlatform.android
          : TargetPlatform.windows;
      tester.view.physicalSize = size;
      for (final dark in [true, false]) {
        var selection = 0;
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(
          MaterialApp(
            theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 320,
                  child: StatefulBuilder(
                    builder: (_, update) => KonataSecondaryFilterBar<int>(
                      items: [
                        (value: 0, label: '全部 (30)'),
                        (value: 1, label: '特典 (10)'),
                        (value: 2, label: '长名称' * 40),
                        (value: 3, label: '目录四'),
                      ],
                      selected: selection,
                      onSelected: (value) => update(() => selection = value),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final bar = find.byType(KonataSecondaryFilterBar<int>);
        expect(tester.getSize(bar).height, touch ? 48 : 32);
        await tester.tap(find.text('特典 (10)'));
        await tester.pumpAndSettle();
        expect(selection, 1);
        final scroll = tester.state<ScrollableState>(
          find.descendant(of: bar, matching: find.byType(Scrollable)),
        );
        await tester.sendEventToBinding(
          PointerScrollEvent(
            position: tester.getCenter(bar),
            scrollDelta: const Offset(0, 120),
          ),
        );
        await tester.pumpAndSettle();
        expect(scroll.position.pixels, greaterThan(0));
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('滚动条在滚动范围变化时保持独立轨道宽度', (tester) async {
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    for (final dpr in [1.0, 1.5, 2.0]) {
      tester.view.devicePixelRatio = dpr;
      tester.view.physicalSize = Size(390 * dpr, 780 * dpr);
      for (final dark in [true, false]) {
        final controller = ScrollController();
        var count = 1;
        late StateSetter setCount;
        await tester.pumpWidget(
          MaterialApp(
            theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: 280,
                  height: 180,
                  child: StatefulBuilder(
                    builder: (_, update) {
                      setCount = update;
                      return KonataDraggableScrollbar(
                        controller: controller,
                        trackInsets: const EdgeInsets.only(right: 4),
                        builder: (_, ctrl) => ListView.builder(
                          controller: ctrl,
                          padding: EdgeInsets.zero,
                          itemExtent: 40,
                          itemCount: count,
                          itemBuilder: (_, index) => SizedBox(
                            key: ValueKey('card-$index'),
                            child: Text('条目 $index'),
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final bar = tester.getRect(find.byType(KonataDraggableScrollbar));
        final shortRect = tester.getRect(find.byKey(const ValueKey('card-0')));
        expect(bar.right - shortRect.right, greaterThanOrEqualTo(18));
        setCount(() => count = 40);
        await tester.pumpAndSettle();
        expect(tester.getRect(find.byKey(const ValueKey('card-0'))), shortRect);
        expect(controller.position.maxScrollExtent, greaterThan(0));
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      }
    }
  });
}
