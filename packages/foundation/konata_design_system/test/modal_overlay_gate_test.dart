import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  testWidgets('根模态遮罩期间浮层不可点击，嵌套及退场后恢复同一组件', (tester) async {
    final registry = KonataModalLayerRegistry();
    final nav = GlobalKey<NavigatorState>();
    final mini = GlobalKey();
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        navigatorKey: nav,
        navigatorObservers: [registry.observer],
        builder: (_, child) => Stack(
          fit: StackFit.expand,
          children: [
            child!,
            KonataModalOverlayGate(
              registry: registry,
              child: Center(
                child: GestureDetector(
                  key: mini,
                  behavior: HitTestBehavior.opaque,
                  onTap: () => taps++,
                  child: const SizedBox(width: 120, height: 80),
                ),
              ),
            ),
          ],
        ),
        home: const Scaffold(body: SizedBox.expand()),
      ),
    );
    await tester.pumpAndSettle();
    final originalElement = mini.currentContext;
    await tester.tap(find.byKey(mini));
    expect(taps, 1);
    expect(registry.hasActiveModal, isFalse);

    void push(String title) {
      nav.currentState!.push(
        RawDialogRoute<void>(
          pageBuilder: (_, _, _) => Center(
            child: GestureDetector(
              onTap: () => nav.currentState!.pop(),
              child: Text(title),
            ),
          ),
        ),
      );
    }

    push('第一层弹窗');
    await tester.pumpAndSettle();
    expect(registry.hasActiveModal, isTrue);
    expect(find.byKey(mini), findsNothing);
    expect(mini.currentContext, same(originalElement));
    expect(TickerMode.valuesOf(mini.currentContext!).enabled, isFalse);

    push('第二层弹窗');
    await tester.pumpAndSettle();
    await tester.tap(find.text('第二层弹窗'));
    await tester.pump(const Duration(milliseconds: 30));
    expect(registry.hasActiveModal, isTrue);
    expect(find.byKey(mini), findsNothing);
    await tester.pumpAndSettle();
    expect(find.text('第一层弹窗'), findsOneWidget);
    expect(find.byKey(mini), findsNothing);
    await tester.tap(find.text('第一层弹窗'));
    await tester.pump(const Duration(milliseconds: 30));
    expect(find.byKey(mini), findsNothing);
    await tester.pumpAndSettle();
    expect(registry.hasActiveModal, isFalse);
    expect(mini.currentContext, same(originalElement));
    expect(TickerMode.valuesOf(mini.currentContext!).enabled, isTrue);
    await tester.tap(find.byKey(mini));
    expect(taps, 2);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
    registry.dispose();
  });
}
