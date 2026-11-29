import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('面板描边只按显式契约参与内容布局', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: const Scaffold(
          body: Row(
            children: [
              KonataGlassPanel(
                width: 100,
                height: 80,
                padding: EdgeInsets.all(6),
                child: SizedBox.expand(key: ValueKey('inset')),
              ),
              KonataGlassPanel(
                width: 100,
                height: 80,
                padding: EdgeInsets.all(6),
                insetContentForBorder: false,
                child: SizedBox.expand(key: ValueKey('flush')),
              ),
            ],
          ),
        ),
      ),
    );
    expect(
      tester.getSize(find.byKey(const ValueKey('inset'))),
      const Size(86, 66),
    );
    expect(
      tester.getSize(find.byKey(const ValueKey('flush'))),
      const Size(88, 68),
    );
  });

  for (final dark in [false, true]) {
    testWidgets('公共光学面板统一材质且保留圆角与独立采样：$dark', (tester) async {
      const key = ValueKey('panel');
      const corners = BorderRadius.vertical(top: Radius.circular(24));
      const tint = Color(0xCC242733);
      const edge = Color(0x66778899);
      final resizing = ValueNotifier(false);
      addTearDown(resizing.dispose);
      await tester.pumpWidget(
        KonataWindowResizeScope(
          resizingListenable: resizing,
          child: MaterialApp(
            theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
            home: Scaffold(
              body: Center(
                child: KonataGlassPanel(
                  key: key,
                  width: 180,
                  height: 120,
                  corners: corners,
                  surfaceColor: tint,
                  borderColor: edge,
                  bottomSheet: true,
                  backdropFilter: KonataTheme.blurFilterControl,
                  child: const Text('公共面板'),
                ),
              ),
            ),
          ),
        ),
      );
      final panel = find.byKey(key);
      expect(tester.getSize(panel), const Size(180, 120));
      final blur = tester.widget<KonataAdaptiveBackdropBlur>(
        find.descendant(
          of: panel,
          matching: find.byType(KonataAdaptiveBackdropBlur),
        ),
      );
      expect(blur.grouped, isFalse);
      expect(blur.filter, KonataTheme.blurFilterControl);
      final decoration = tester
          .widget<DecoratedBox>(
            find.descendant(of: panel, matching: find.byType(DecoratedBox)),
          )
          .decoration;
      final palette = tester.element(panel).palette;
      expect(
        decoration,
        KonataOverlayStyle.panel(
          palette,
          corners: corners,
          surfaceColor: tint,
          borderColor: edge,
          bottomSheet: true,
        ),
      );
      expect(
        tester
            .widget<ClipRRect>(
              find.descendant(of: panel, matching: find.byType(ClipRRect)),
            )
            .borderRadius,
        corners,
      );
      resizing.value = true;
      await tester.pump();
      expect(
        tester.widget<BackdropFilter>(find.byType(BackdropFilter)).enabled,
        isFalse,
      );
      resizing.value = false;
      await tester.pump();
      expect(
        tester.widget<BackdropFilter>(find.byType(BackdropFilter)).enabled,
        isTrue,
      );
      expect(find.text('公共面板'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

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
