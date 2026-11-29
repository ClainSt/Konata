import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:material_ui/material_ui.dart';

void main() {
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
