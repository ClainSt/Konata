import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  for (final dark in [false, true]) {
    testWidgets('已柔化光场与实时采样共享透明玻璃材质：$dark', (tester) async {
      const liveKey = ValueKey('live_glass');
      const softKey = ValueKey('soft_glass');
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
          home: const Scaffold(
            body: Center(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  KonataGlassCapsule(
                    key: liveKey,
                    showShadow: true,
                    child: SizedBox(width: 50, height: 50),
                  ),
                  KonataGlassCapsule(
                    key: softKey,
                    alreadySoftBackdrop: true,
                    showShadow: true,
                    child: SizedBox(width: 50, height: 50),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      List<BoxDecoration> decorations(Key key) => tester
          .widgetList<DecoratedBox>(
            find.descendant(
              of: find.byKey(key),
              matching: find.byType(DecoratedBox),
            ),
          )
          .map((widget) => widget.decoration as BoxDecoration)
          .toList();
      final live = decorations(liveKey);
      final soft = decorations(softKey);
      expect(soft, live);
      final gradient =
          soft.singleWhere((d) => d.gradient != null).gradient!
              as LinearGradient;
      expect(gradient.colors.every((c) => c.a < 1), isTrue);
      expect(
        find.descendant(
          of: find.byKey(liveKey),
          matching: find.byType(KonataAdaptiveBackdropBlur),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(softKey),
          matching: find.byType(KonataAdaptiveBackdropBlur),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    });
  }
  testWidgets('胶囊保持已有滤镜强度并支持浮层独立采样', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: Scaffold(
          body: Center(
            child: KonataGlassCapsule(
              backdropFilter: KonataTheme.blurFilterOverlay,
              groupBackdrop: false,
              child: const SizedBox(width: 100, height: 40),
            ),
          ),
        ),
      ),
    );
    final filter = tester.widget<KonataAdaptiveBackdropBlur>(
      find.byType(KonataAdaptiveBackdropBlur),
    );
    expect(filter.filter, KonataTheme.blurFilterOverlay);
    expect(filter.grouped, isFalse);
    expect(find.byType(BackdropFilter), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  for (final platform in [TargetPlatform.windows, TargetPlatform.android]) {
    for (final dark in [false, true]) {
      testWidgets('菜单和导航玻璃统一响应缩放且保留独立采样 ${platform.name} $dark', (
        tester,
      ) async {
        final resizing = ValueNotifier(false);
        addTearDown(resizing.dispose);
        int? selected;
        await tester.pumpWidget(
          KonataWindowResizeScope(
            resizingListenable: resizing,
            child: MaterialApp(
              theme: (dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme())
                  .copyWith(platform: platform),
              home: Scaffold(
                body: BackdropGroup(
                  child: Center(
                    child: KonataGlassCapsule(
                      child: Builder(
                        builder: (context) => KonataPillButton.primary(
                          label: '打开',
                          onPressed: () async {
                            selected = await showKonataGlassMenu<int>(
                              anchorContext: context,
                              items: const [
                                KonataGlassMenuItem(value: 1, label: '选择'),
                              ],
                            );
                          },
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('打开'));
        await tester.pumpAndSettle();
        final menuFilter = find.ancestor(
          of: find.text('选择'),
          matching: find.byType(KonataAdaptiveBackdropBlur),
        );
        expect(menuFilter, findsOneWidget);
        expect(
          tester.widget<KonataAdaptiveBackdropBlur>(menuFilter).grouped,
          isFalse,
        );
        final filters = find.byType(BackdropFilter);
        expect(filters, findsNWidgets(2));
        expect(
          tester.widgetList<BackdropFilter>(filters).every((f) => f.enabled),
          isTrue,
        );
        resizing.value = true;
        await tester.pump();
        expect(
          tester.widgetList<BackdropFilter>(filters).every((f) => !f.enabled),
          isTrue,
        );
        resizing.value = false;
        await tester.pump();
        expect(
          tester.widgetList<BackdropFilter>(filters).every((f) => f.enabled),
          isTrue,
        );
        await tester.tap(find.text('选择'));
        await tester.pumpAndSettle();
        expect(selected, 1);
        expect(tester.takeException(), isNull);
      });
    }
  }
}
