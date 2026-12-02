import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  test('字号随窗口最短净边平滑变化，保留语义比例', () {
    final phone = KonataTypography.forSpace(const Size(375.4, 834.5));
    final phoneLandscape = KonataTypography.forSpace(const Size(834.5, 375.4));
    final split = KonataTypography.forSpace(const Size(604.8, 812.8));
    final tablet = KonataTypography.forSpace(const Size(812.8, 1219.2));
    final wide = KonataTypography.forSpace(const Size(1800, 1200));
    expect(phone.pageTitle, phoneLandscape.pageTitle);
    expect(phone.body, phoneLandscape.body);
    expect(phone.pageTitle, lessThan(split.pageTitle));
    expect(split.pageTitle, lessThan(tablet.pageTitle));
    expect(phone.body, lessThan(split.body));
    expect(split.body, lessThan(tablet.body));
    expect(tablet.pageTitle, 28);
    expect(tablet.body, 15);
    expect(tablet.control(compact: false), 14.5);
    expect(wide.pageTitle, tablet.pageTitle);
    expect(wide.body, tablet.body);
    for (final type in [phone, split, tablet, wide]) {
      expect(type.pageTitle, greaterThan(type.categoryTitle));
      expect(type.categoryTitle, greaterThan(type.body));
      expect(type.body, greaterThan(type.caption));
      expect(
        type.control(compact: true),
        lessThan(type.control(compact: false)),
      );
    }
  });

  testWidgets('真实尺寸样本的页头、按钮及输入字体随视口变化，不改系统缩放', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetViewInsets);
    final input = TextEditingController();
    final focus = FocusNode();
    addTearDown(input.dispose);
    addTearDown(focus.dispose);
    tester.view.physicalSize = const Size(375.4, 834.5);
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.lightTheme(),
        home: Scaffold(
          body: Column(
            children: [
              KonataPageHeader(
                title: '媒体源管理',
                actions: [
                  KonataPillButton.primary(
                    label: '添加媒体源',
                    icon: Icons.add,
                    onPressed: () {},
                  ),
                ],
              ),
              KonataSoftTextField(
                label: '网络接口地址',
                controller: input,
                focusNode: focus,
              ),
            ],
          ),
        ),
      ),
    );
    final title = find.text('媒体源管理');
    final action = find.text('添加媒体源');
    final field = find.byType(EditableText);
    for (final size in [
      const Size(375.4, 834.5),
      const Size(834.5, 375.4),
      const Size(604.8, 812.8),
      const Size(812.8, 1219.2),
      const Size(1219.2, 812.8),
      const Size(947, 613.5),
      const Size(320, 640),
    ]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      final type = KonataTypography.forSpace(size);
      expect(tester.widget<Text>(title).style?.fontSize, type.pageTitle);
      expect(
        tester.widget<Text>(action).style?.fontSize,
        type.control(compact: false),
      );
      expect(tester.widget<EditableText>(field).style.fontSize, type.body);
      expect(tester.getRect(title).overlaps(tester.getRect(action)), isFalse);
      expect(tester.getRect(title).right, lessThanOrEqualTo(size.width));
      expect(action.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      expect(MediaQuery.textScalerOf(tester.element(title)).scale(14), 14);
    }
    tester.view.physicalSize = const Size(812.8, 1219.2);
    await tester.pumpAndSettle();
    await tester.tap(field);
    await tester.pumpAndSettle();
    final state = tester.state(field);
    final before = tester.widget<EditableText>(field).style.fontSize;
    tester.view.viewInsets = const FakeViewPadding(bottom: 430);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(field).style.fontSize, before);
    expect(tester.state(field), same(state));
    expect(focus.hasFocus, isTrue);
    expect(tester.takeException(), isNull);
  });
}
