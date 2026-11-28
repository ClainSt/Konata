import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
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
}
