import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  for (final reduced in [false, true]) {
    testWidgets('公共弹窗实际进退时长与遮罩行为：$reduced', (tester) async {
      final results = <bool?>[];
      var dismissible = false;
      final rootKey = GlobalKey<NavigatorState>();
      final nestedKey = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: rootKey,
          theme: KonataTheme.lightTheme(),
          home: Navigator(
            key: nestedKey,
            onGenerateRoute: (_) => PageRouteBuilder<void>(
              pageBuilder: (_, _, _) => Theme(
                data: KonataTheme.darkTheme(),
                child: Builder(
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(
                      context,
                    ).copyWith(disableAnimations: reduced),
                    child: Builder(
                      builder: (context) => Center(
                        child: GestureDetector(
                          onTap: () async {
                            results.add(
                              await showKonataGlassDialog<bool>(
                                context: context,
                                barrierDismissible: dismissible,
                                builder: (dialogContext) => KonataGlassDialog(
                                  title: '契约测试',
                                  child: GestureDetector(
                                    onTap: () =>
                                        Navigator.of(dialogContext).pop(true),
                                    child: const Text('确认'),
                                  ),
                                ),
                              ),
                            );
                          },
                          child: const Text('开启'),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      Future<ModalRoute<dynamic>> open() async {
        await tester.tap(find.text('开启'));
        await tester.pumpAndSettle();
        final context = tester.element(find.byType(KonataGlassDialog));
        expect(Theme.of(context).brightness, Brightness.dark);
        expect(rootKey.currentState!.canPop(), isTrue);
        expect(nestedKey.currentState!.canPop(), isFalse);
        final route = ModalRoute.of(context)!;
        expect(route.opaque, isFalse);
        expect(
          route.transitionDuration,
          reduced ? Duration.zero : KonataOverlayStyle.enterDuration,
        );
        expect(
          route.reverseTransitionDuration,
          reduced ? Duration.zero : KonataOverlayStyle.exitDuration,
        );
        expect(route.barrierColor, KonataTheme.glassDialogBarrier(true));
        expect(route.traversalEdgeBehavior, TraversalEdgeBehavior.closedLoop);
        return route;
      }

      await open();
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(results, isEmpty);
      await tester.tap(find.text('确认'));
      await tester.pump();
      if (!reduced) {
        await tester.pump(const Duration(milliseconds: 100));
        expect(find.byType(KonataGlassDialog), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 61));
      }
      await tester.pumpAndSettle();
      expect(results, [true]);
      expect(find.byType(KonataGlassDialog), findsNothing);
      dismissible = true;
      await open();
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect(results, [true, null]);
      expect(rootKey.currentState!.canPop(), isFalse);
      expect(tester.binding.transientCallbackCount, 0);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('减少动态效果时侧栏立即定位且关闭仅回调一次', (tester) async {
    var closed = 0;
    Future<void> show(bool reduced) => tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
            child: KonataGlassSideSheet(
              title: '侧栏测试',
              onClose: () => closed++,
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ),
    );
    await show(false);
    await tester.pumpAndSettle();
    final close = find.byType(KonataGlassCloseButton);
    expect(close, findsOneWidget);
    await tester.tap(close);
    await tester.pump(const Duration(milliseconds: 30));
    expect(closed, 0);
    await show(true);
    await tester.pumpAndSettle();
    expect(closed, 1);
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.takeException(), isNull);
  });

  for (final dark in [false, true]) {
    testWidgets('弹窗公共材质及无动画模式保留结果：$dark', (tester) async {
      var result = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: Builder(
                builder: (context) => Center(
                  child: GestureDetector(
                    onTap: () async {
                      result =
                          await showKonataGlassDialog<bool>(
                            context: context,
                            barrierDismissible: false,
                            builder: (dialogContext) => KonataGlassDialog(
                              title: '材质测试',
                              child: GestureDetector(
                                onTap: () =>
                                    Navigator.of(dialogContext).pop(true),
                                child: const Text('确认结果'),
                              ),
                            ),
                          ) ??
                          false;
                    },
                    child: const Text('开启弹窗'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('开启弹窗'));
      await tester.pumpAndSettle();
      final dialog = find.byType(KonataGlassDialog);
      expect(dialog, findsOneWidget);
      final clips = tester.widgetList<ClipRRect>(
        find.descendant(of: dialog, matching: find.byType(ClipRRect)),
      );
      expect(
        clips.any(
          (clip) => clip.borderRadius == KonataOverlayStyle.dialogCorners,
        ),
        isTrue,
      );
      await tester.tap(find.text('确认结果'));
      await tester.pumpAndSettle();
      expect(result, isTrue);
      expect(dialog, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('侧栏跟随父约束并仅扣除未消费的键盘占高', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(844, 390);
    addTearDown(tester.view.reset);
    final height = ValueNotifier<double>(390);
    addTearDown(height.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: Builder(
          builder: (context) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              viewInsets: const EdgeInsets.only(bottom: 170),
              padding: const EdgeInsets.only(top: 10, left: 22),
            ),
            child: Align(
              alignment: Alignment.topRight,
              child: ValueListenableBuilder<double>(
                valueListenable: height,
                builder: (_, h, _) => SizedBox(
                  width: 320,
                  height: h,
                  child: KonataGlassSideSheet(
                    title: '轨道选择',
                    width: 420,
                    bottomInset: 100,
                    onClose: () {},
                    child: const SizedBox.expand(),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final panel = find.byType(KonataGlassPanel);
    final initial = tester.getRect(panel);
    expect(initial.width, lessThanOrEqualTo(320));
    expect(initial.bottom, lessThanOrEqualTo(220));
    expect(initial.height, greaterThan(120));
    height.value = 220;
    await tester.pumpAndSettle();
    expect(tester.getRect(panel), initial);
    expect(tester.takeException(), isNull);
  });
}
