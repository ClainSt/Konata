import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

Finder _tab(String id) => find.byKey(ValueKey('desktop_nav_$id'));
final _indicator = find.byKey(const ValueKey('top_nav_fluid_indicator'));

void main() {
  testWidgets('桌面与触屏共享选中胶囊和图标，快速反向不跳位', (tester) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    var selected = 0;
    Future<void> show(
      int index, {
      bool reduce = false,
      bool light = false,
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: light ? KonataTheme.lightTheme() : KonataTheme.darkTheme(),
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: reduce),
              child: Align(
                alignment: Alignment.topCenter,
                child: KonataTopNavBar(
                  selectedIndex: index,
                  onSelectedIndexChanged: (value) => selected = value,
                  searchQuery: '',
                  onSearchChanged: (_) {},
                  searchFocusNode: focus,
                  searchExpanded: false,
                  onSearchExpandedChanged: (_) {},
                  onToggleTheme: () {},
                ),
              ),
            ),
          ),
        ),
      );
    }

    await show(0);
    await tester.pumpAndSettle();
    final initial = tester.getRect(_indicator);
    final target = tester.getRect(_tab('settings'));
    final libraryBounds = tester.getRect(_tab('library'));
    expect(initial, libraryBounds);
    final markImages = find.descendant(
      of: _tab('settings'),
      matching: find.byType(Image),
    );
    expect(markImages, findsNWidgets(2));
    for (final image in tester.widgetList<Image>(markImages)) {
      expect(
        image.image,
        const AssetImage(
          'assets/konata_navigation_mark.png',
          package: 'konata_design_system',
        ),
      );
    }
    await tester.tap(_tab('settings'));
    expect(selected, 3);
    await show(selected);
    expect(tester.getRect(_indicator), initial);
    await tester.pump(const Duration(milliseconds: 60));
    final moving = tester.getRect(_indicator);
    expect(moving, isNot(initial));
    expect(moving, isNot(target));
    await show(0);
    expect(tester.getRect(_indicator), moving);
    await tester.pumpAndSettle();
    expect(tester.getRect(_indicator), initial);
    expect(tester.getRect(_tab('library')), libraryBounds);
    await show(3);
    await tester.pump(const Duration(milliseconds: 60));
    await show(3, reduce: true);
    expect(tester.getRect(_indicator), target);
    await show(1, reduce: true, light: true);
    expect(tester.getRect(_indicator), tester.getRect(_tab('sources')));
    await tester.pumpAndSettle();
    expect(markImages, findsOneWidget);
    double progress(String id) {
      final art = find.byKey(ValueKey('nav_glyph_art_$id'));
      final builder = find
          .ancestor(of: art, matching: find.byType(AnimatedBuilder))
          .first;
      return (tester.widget<AnimatedBuilder>(builder).animation
              as Animation<double>)
          .value;
    }

    expect(progress('sources'), 1);
    expect(progress('settings'), 0);
    await show(1, light: true);
    await tester.pumpAndSettle();
    expect(progress('sources'), 1);
    expect(tester.binding.transientCallbackCount, 0);
    await show(3, light: true);
    await tester.pump(const Duration(milliseconds: 400));
    expect(progress('settings'), closeTo(.5, .02));
    await tester.pumpAndSettle();
    expect(progress('settings'), 1);
    expect(progress('sources'), 0);
    await tester.pump(const Duration(seconds: 2));
    expect(progress('settings'), 1);
    await show(2, light: true);
    expect(progress('settings'), 0);
    await tester.pumpAndSettle();
    expect(progress('history'), 1);
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('导航可经键盘激活且语义保留，未知扩展项仍可访问', (tester) async {
    var selected = -1;
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: Center(
          child: CapsuleNavigation(
            vertical: false,
            items: const [
              KonataNavItem(
                id: 'extension-test',
                label: '扩展入口',
                icon: Icons.info_outline,
              ),
            ],
            selectedIndex: 0,
            onSelected: (value) => selected = value,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(selected, 0);
    expect(find.byIcon(Icons.info_outline), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
