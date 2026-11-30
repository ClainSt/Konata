import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  const labels = [
    '重新抓取数据',
    '手动编辑信息',
    '手动精确匹配',
    '管理系列编组',
    '并入其他作品',
    '编辑封面海报',
    '编辑横版背景',
    '编辑标题徽标',
    '移除这部作品',
    '选择其他作品并保留所有已经手动建立的关联信息',
  ];

  testWidgets('键盘覆盖旧锚点及窗口缩小时菜单仍处于可见安全区域', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    int? selected;
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: Align(
          alignment: Alignment.bottomRight,
          child: Builder(
            builder: (context) => GestureDetector(
              onTap: () async {
                selected = await showKonataGlassMenu<int>(
                  anchorContext: context,
                  items: [
                    for (var i = 0; i < labels.length; i++)
                      KonataGlassMenuItem(
                        value: i,
                        label: labels[i],
                        icon: Icons.edit,
                      ),
                  ],
                );
              },
              child: const SizedBox(
                width: 48,
                height: 48,
                child: Icon(Icons.more_horiz),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byIcon(Icons.more_horiz));
    await tester.pumpAndSettle();
    final menu = find.byType(KonataGlassPanel);
    expect(menu, findsOneWidget);
    for (final size in [const Size(390, 844), const Size(360, 480)]) {
      tester.view.physicalSize = size;
      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      await tester.pumpAndSettle();
      final rect = tester.getRect(menu);
      expect(rect.top, greaterThanOrEqualTo(0));
      expect(rect.bottom, lessThanOrEqualTo(size.height - 320));
      expect(rect.height, greaterThan(36));
      expect(rect.left, greaterThanOrEqualTo(0));
      expect(rect.right, lessThanOrEqualTo(size.width));
      expect(tester.takeException(), isNull);
    }
    final item = find.text(labels.last);
    await tester.ensureVisible(item);
    await tester.pumpAndSettle();
    expect(tester.getCenter(item).dy, lessThan(160));
    await tester.tap(item);
    await tester.pumpAndSettle();
    expect(selected, labels.length - 1);
  });

  for (final width in [220.0, 390.0, 800.0]) {
    for (final scale in [1.0, 2.0]) {
      testWidgets('菜单完整文案与滚动选择：$width/$scale', (tester) async {
        tester.view.physicalSize = Size(width, 420);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        int? selected;
        await tester.pumpWidget(
          MaterialApp(
            theme: KonataTheme.darkTheme(),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: TextScaler.linear(scale)),
              child: child!,
            ),
            home: Align(
              alignment: Alignment.topRight,
              child: Builder(
                builder: (context) => GestureDetector(
                  onTap: () async {
                    selected = await showKonataGlassMenu<int>(
                      anchorContext: context,
                      items: [
                        for (var i = 0; i < labels.length; i++)
                          KonataGlassMenuItem(
                            value: i,
                            label: labels[i],
                            icon: Icons.edit,
                          ),
                      ],
                    );
                  },
                  child: const SizedBox(
                    width: 48,
                    height: 48,
                    child: Icon(Icons.more_horiz),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.byIcon(Icons.more_horiz));
        await tester.pumpAndSettle();
        for (final label in labels) {
          final finder = find.text(label);
          await tester.ensureVisible(finder);
          await tester.pumpAndSettle();
          final paragraph = tester.renderObject<RenderParagraph>(finder);
          expect(paragraph.didExceedMaxLines, isFalse, reason: label);
          expect(
            paragraph.getBoxesForSelection(
              TextSelection(
                baseOffset: label.length - 1,
                extentOffset: label.length,
              ),
            ),
            isNotEmpty,
            reason: label,
          );
          expect(tester.takeException(), isNull);
        }
        await tester.tap(find.text(labels.last));
        await tester.pumpAndSettle();
        expect(selected, labels.length - 1);
      });
    }
  }
}
