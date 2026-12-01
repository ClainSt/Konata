import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  test('父约束优先，安全区与已知保留空间只扣一次', () {
    final space = KonataLayoutSpace.fromConstraints(
      const BoxConstraints(maxWidth: 810, maxHeight: 620),
      fallback: const Size(1600, 1200),
      reserved: const EdgeInsets.fromLTRB(20, 24, 20, 36),
    );
    expect(space.size, const Size(770, 560));
    expect(
      space.fits(minWidth: 760, minHeight: 540, minAspectRatio: 1),
      isTrue,
    );
    expect(space.fits(minWidth: 800), isFalse);
    expect(
      KonataLayoutSpace.fromConstraints(
        const BoxConstraints(maxHeight: 500),
        fallback: const Size(390, 780),
      ).size,
      const Size(390, 500),
    );
  });

  test('网格从实际净宽计算最少一列且无虚增卡宽', () {
    for (final width in [0.0, 100.0, 180.0, 350.0, 600.0, 900.0]) {
      final result = AdaptiveCardGrid.computeMetrics(
        usableWidth: width,
        textScaleFactor: 1,
      );
      expect(result.columns, greaterThanOrEqualTo(1));
      expect(
        result.cardWidth * result.columns +
            result.crossAxisSpacing * (result.columns - 1),
        closeTo(width, .001),
      );
    }
    expect(
      AdaptiveCardGrid.computeMetrics(
        usableWidth: 100,
        textScaleFactor: 1,
      ).columns,
      1,
    );
  });

  testWidgets('预览网格以父约束自适应而不跟随宿主设备名称', (tester) async {
    const grid = KonataMinTileWidthGridDelegate(
      minTileWidth: 240,
      childAspectRatio: 16 / 9,
      crossAxisSpacing: 12,
      mainAxisSpacing: 12,
    );
    for (final (width, count) in [(350.0, 1), (492.0, 2), (744.0, 3)]) {
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              height: 400,
              child: GridView.builder(
                gridDelegate: grid,
                itemCount: 6,
                itemBuilder: (_, index) =>
                    SizedBox(key: ValueKey(index), child: Text('$index')),
              ),
            ),
          ),
        ),
      );
      final first = tester.getRect(find.byKey(const ValueKey(0)));
      final last = tester.getRect(find.byKey(ValueKey(count - 1)));
      expect(first.top, last.top);
      expect(first.width / first.height, closeTo(16 / 9, .001));
      if (count < 6) {
        expect(
          tester.getRect(find.byKey(ValueKey(count))).top,
          greaterThan(first.top),
        );
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('键盘压缩设置视口时保持输入焦点与分栏', (tester) async {
    tester.view.physicalSize = const Size(900, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    final controller = TextEditingController();
    final focus = FocusNode();
    addTearDown(controller.dispose);
    addTearDown(focus.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: Scaffold(
          body: AdaptiveSettingsContainer<String>(
            categories: [
              AdaptiveSettingsCategory(
                value: 'network',
                icon: Icons.settings,
                title: '网络',
                summary: '',
                panel: (_) => KonataSoftTextField(
                  controller: controller,
                  focusNode: focus,
                ),
              ),
            ],
            selected: 'network',
            onSelected: (_) {},
            onDetailVisibilityChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.tap(find.byType(KonataSoftTextField));
    await tester.pumpAndSettle();
    expect(focus.hasFocus, isTrue);
    final editor = find.byType(EditableText);
    final originalState = tester.state(editor);
    tester.view.viewInsets = const FakeViewPadding(bottom: 350);
    await tester.pumpAndSettle();
    expect(editor, findsOneWidget);
    expect(tester.state(editor), same(originalState));
    expect(focus.hasFocus, isTrue);
    await tester.enterText(editor, 'example');
    expect(controller.text, 'example');
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(tester.state(editor), same(originalState));
    expect(focus.hasFocus, isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('设置分栏跟随父级净宽，窄窗口仍可进入详情', (tester) async {
    final widths = ValueNotifier<double>(700);
    addTearDown(widths.dispose);
    var selected = 'a';
    final visibility = <bool>[];
    final categories = [
      AdaptiveSettingsCategory(
        value: 'a',
        icon: Icons.info_outline,
        title: '外观',
        summary: '当前外观',
        panel: (_) => const Text('外观面板'),
      ),
      AdaptiveSettingsCategory(
        value: 'b',
        icon: Icons.settings,
        title: '其他',
        summary: '',
        panel: (_) => const Text('其他面板'),
      ),
    ];
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: Align(
          alignment: Alignment.topLeft,
          child: ValueListenableBuilder<double>(
            valueListenable: widths,
            builder: (context, width, _) => SizedBox(
              width: width,
              child: AdaptiveSettingsContainer<String>(
                categories: categories,
                selected: selected,
                onSelected: (value) => selected = value,
                onDetailVisibilityChanged: visibility.add,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('外观面板'), findsOneWidget);
    widths.value = 390;
    await tester.pumpAndSettle();
    expect(find.text('外观面板'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('settings_category_a')));
    await tester.pumpAndSettle();
    expect(visibility, [true]);
    expect(find.text('外观面板'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('settings_detail_back')));
    await tester.pumpAndSettle();
    expect(visibility, [true, false]);
    widths.value = 700;
    await tester.pumpAndSettle();
    expect(find.text('外观面板'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
