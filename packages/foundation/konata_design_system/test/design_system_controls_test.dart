import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart'
    show OffsetLayer, PaintingContext, RenderBox, RenderParagraph;
import 'package:flutter/services.dart'
    show
        ByteData,
        CachingAssetBundle,
        FontLoader,
        LogicalKeyboardKey,
        Uint8List;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

Widget _wrapApp(Widget child, {bool dark = true}) {
  final base = dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme();
  return MaterialApp(
    theme: base.copyWith(platform: TargetPlatform.windows),
    darkTheme: base.copyWith(platform: TargetPlatform.windows),
    home: Scaffold(body: child),
  );
}

void main() {
  _registerCjkPillInkContract();
  _registerDropdownGeometryRegression();

  testWidgets('切页三端逻辑像素一致，快速中断保持最终页面与元素身份', (tester) async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final width in [375.0, 900.0, 1600.0]) {
      for (final scrim in [null, const Color(0xFF101010)]) {
        tester.view.physicalSize = Size(width, 800);
        Widget app(int selected) => _wrapApp(
          KonataKeepAliveTabSwitcher(
            activeIndex: selected,
            scrimFadeColor: scrim,
            children: const [
              SizedBox(key: ValueKey('motion-a')),
              SizedBox(key: ValueKey('motion-b')),
              SizedBox(key: ValueKey('motion-c')),
            ],
          ),
        );
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(app(0));
        final original = tester.element(find.byKey(const ValueKey('motion-a')));
        await tester.pumpWidget(app(1));
        final b = find.byKey(const ValueKey('motion-b'));
        expect(
          tester.getTopLeft(b).dx,
          closeTo(KonataTheme.tabIncomingSlide, 0.1),
        );
        await tester.pump(const Duration(milliseconds: 40));
        final mid = tester.getTopLeft(b).dx;
        expect(
          mid,
          allOf(greaterThan(0), lessThan(KonataTheme.tabIncomingSlide)),
        );
        await tester.pumpWidget(app(2));
        await tester.pump(const Duration(milliseconds: 30));
        await tester.pumpWidget(app(0));
        await tester.pumpAndSettle();
        final a = find.byKey(const ValueKey('motion-a'));
        expect(tester.getTopLeft(a).dx, closeTo(0, 0.1));
        expect(tester.element(a), same(original));
        expect(b, findsNothing);
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('减少动态效果统一覆盖互斥胶囊与设置子面板', (tester) async {
    Widget app(int selected) => _wrapApp(
      MediaQuery(
        data: const MediaQueryData(disableAnimations: true),
        child: Column(
          children: [
            KonataSegmentedCapsule<int>(
              expand: true,
              selected: selected,
              options: const [
                KonataSegmentOption(value: 0, label: '甲'),
                KonataSegmentOption(value: 1, label: '乙'),
              ],
              onChanged: (_) {},
            ),
            KonataSmoothSectionSwitcher(
              switchKey: selected,
              child: SizedBox(
                height: selected == 0 ? 60 : 90,
                child: Text('面板$selected'),
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pumpWidget(app(0));
    await tester.pumpWidget(app(1));
    final thumb = find.descendant(
      of: find.byType(KonataSegmentedCapsule<int>),
      matching: find.byType(AnimatedPositioned),
    );
    expect(tester.widget<AnimatedPositioned>(thumb).duration, Duration.zero);
    final panel = find.descendant(
      of: find.byType(KonataSmoothSectionSwitcher),
      matching: find.byType(FadeTransition),
    );
    expect(tester.widget<FadeTransition>(panel).opacity.value, 1);
    expect(tester.getSize(panel).height, 90);
    expect(
      find.descendant(
        of: find.byType(KonataSmoothSectionSwitcher),
        matching: find.byType(AnimatedSize),
      ),
      findsNothing,
    );
    await tester.pumpAndSettle();
    expect(find.text('面板1'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('减少动态效果时胶囊即时反馈且切页不残留动画', (tester) async {
    Widget app(int index, bool reduce) => _wrapApp(
      MediaQuery(
        data: MediaQueryData(disableAnimations: reduce),
        child: Column(
          children: [
            KonataCapsuleIconButton(
              icon: Icons.play_arrow_rounded,
              tooltip: '播放',
              color: const Color(0xFFFFFFFF),
              onTap: () {},
            ),
            Expanded(
              child: KonataKeepAliveTabSwitcher(
                activeIndex: index,
                children: const [
                  Center(child: Text('一')),
                  Center(child: Text('二')),
                ],
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pumpWidget(app(0, false));
    await tester.pumpWidget(app(1, false));
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pumpWidget(app(1, true));
    expect(find.text('二'), findsOneWidget);
    expect(find.text('一'), findsNothing);
    final scale = tester.widget<AnimatedScale>(
      find.descendant(
        of: find.byType(KonataCapsuleIconButton),
        matching: find.byType(AnimatedScale),
      ),
    );
    expect(scale.duration, Duration.zero);
    expect(scale.scale, 1.0);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('网格重排复用仍可见的卡片元素，筛选仅销毁移除项', (tester) async {
    tester.view.physicalSize = const Size(1000, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    const initial = ['a', 'b', 'c', 'd', 'e', 'f'];
    const reversed = ['f', 'e', 'd', 'c', 'b', 'a'];
    const filtered = ['g', 'e', 'd', 'c', 'b', 'h'];
    Widget grid(List<String> ids, {required bool reuse}) {
      final positions = {for (final (index, id) in ids.indexed) id: index};
      return _wrapApp(
        AdaptiveCardGrid(
          itemCount: ids.length,
          findChildIndexCallback: reuse
              ? (key) => key is ValueKey<String> ? positions[key.value] : null
              : null,
          itemBuilder: (_, index, _) =>
              SizedBox(key: ValueKey(ids[index]), child: Text(ids[index])),
        ),
      );
    }

    Element element(String id) => tester.element(find.byKey(ValueKey(id)));
    await tester.pumpWidget(grid(initial, reuse: false));
    final old = {for (final id in initial) id: element(id)};
    await tester.pumpWidget(grid(reversed, reuse: false));
    final baseline = initial
        .where((id) => identical(old[id], element(id)))
        .length;
    expect(baseline, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(grid(initial, reuse: true));
    final before = {for (final id in initial) id: element(id)};
    await tester.pumpWidget(grid(reversed, reuse: true));
    expect(initial.where((id) => identical(before[id], element(id))).length, 6);
    await tester.pumpWidget(grid(filtered, reuse: true));
    for (final id in ['e', 'd', 'c', 'b']) {
      expect(element(id), same(before[id]));
    }
    expect(find.byKey(const ValueKey('a')), findsNothing);
    expect(find.byKey(const ValueKey('f')), findsNothing);
    expect(find.text('g'), findsOneWidget);
    expect(find.text('h'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('互斥胶囊在各种宽度和主题下保持完整滑块轮廓与上下等距', (tester) async {
    for (final dark in [true, false]) {
      for (final expand in [false, true]) {
        for (final compact in [false, true]) {
          for (final width in [170.0, 320.0, 500.0]) {
            var selected = 0;
            final key = ValueKey('capsule_${dark}_${expand}_${compact}_$width');
            await tester.pumpWidget(
              _wrapApp(
                Center(
                  child: SizedBox(
                    width: width,
                    child: StatefulBuilder(
                      builder: (context, update) => KonataSegmentedCapsule<int>(
                        key: key,
                        expand: expand,
                        compact: compact,
                        selected: selected,
                        options: const [
                          KonataSegmentOption(value: 0, label: '亚克力'),
                          KonataSegmentOption(value: 1, label: '云母'),
                          KonataSegmentOption(value: 2, label: '云母变体'),
                        ],
                        onChanged: (v) => update(() => selected = v),
                      ),
                    ),
                  ),
                ),
                dark: dark,
              ),
            );
            await tester.pumpAndSettle();
            final capsule = find.byKey(key);
            final slide = find.descendant(
              of: capsule,
              matching: find.byType(AnimatedPositioned),
            );
            final track = find.descendant(
              of: capsule,
              matching: find.byWidgetPredicate(
                (w) =>
                    w is Container &&
                    w.decoration is ShapeDecoration &&
                    (w.decoration! as ShapeDecoration).shape is StadiumBorder,
              ),
            );
            expect(track, findsOneWidget);
            final trackRect = tester.getRect(track);
            for (final label in ['亚克力', '云母', '云母变体', '亚克力']) {
              await tester.tap(find.text(label));
              await tester.pumpAndSettle();
              final rect = tester.getRect(slide);
              expect(rect.top - trackRect.top, greaterThan(0));
              expect(
                trackRect.bottom - rect.bottom,
                closeTo(rect.top - trackRect.top, 0.1),
              );
              expect(rect.left, greaterThan(trackRect.left));
              expect(rect.right, lessThan(trackRect.right));
              expect(tester.getRect(track), trackRect);
              final thumb = find.descendant(
                of: slide,
                matching: find.byWidgetPredicate(
                  (w) =>
                      w is DecoratedBox &&
                      w.decoration is ShapeDecoration &&
                      (w.decoration as ShapeDecoration).shape is StadiumBorder,
                ),
              );
              expect(thumb, findsOneWidget);
              expect(
                tester.getCenter(find.text(label)).dx,
                closeTo(rect.center.dx, 0.5),
              );
              expect(tester.takeException(), isNull);
            }
          }
        }
      }
    }
  });

  testWidgets('分段胶囊初始选中与动画滑块尺寸一致，首尾选项无偏移', (tester) async {
    for (final dark in [true, false]) {
      var selected = 0;
      final key = ValueKey('material_capsule_$dark');
      await tester.pumpWidget(
        _wrapApp(
          Center(
            child: StatefulBuilder(
              builder: (context, setState) {
                return KonataSegmentedCapsule<int>(
                  key: key,
                  selected: selected,
                  options: const [
                    KonataSegmentOption(value: 0, label: '亚克力'),
                    KonataSegmentOption(value: 1, label: '云母'),
                    KonataSegmentOption(value: 2, label: '云母变体'),
                  ],
                  onChanged: (v) => setState(() => selected = v),
                );
              },
            ),
          ),
          dark: dark,
        ),
      );
      final capsule = find.byKey(key);
      final initialSize = tester.getSize(capsule);
      final initialCenter = tester.getCenter(find.text('亚克力'));
      await tester.pumpAndSettle();
      expect(tester.getSize(capsule), initialSize);
      expect(tester.getCenter(find.text('亚克力')), initialCenter);
      final thumb = find.descendant(
        of: capsule,
        matching: find.byType(AnimatedPositioned),
      );
      for (final label in ['亚克力', '云母', '云母变体', '亚克力']) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect(tester.getSize(capsule), initialSize);
        final thumbRect = tester.getRect(thumb);
        final textRect = tester.getRect(find.text(label));
        expect(thumbRect.center.dx, closeTo(textRect.center.dx, 0.01));
        expect(thumbRect.center.dy, closeTo(textRect.center.dy, 0.01));
        expect(tester.getRect(capsule).contains(thumbRect.topLeft), isTrue);
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('公共按钮超长动态文本在 Wrap 与固定宽度内不溢出', (tester) async {
    final long = List.filled(30, '中日英混合路径／Avid').join('/');
    for (final width in [180.0, 340.0, 680.0]) {
      await tester.pumpWidget(
        _wrapApp(
          Center(
            child: SizedBox(
              width: width,
              child: Wrap(
                children: [
                  KonataPillButton.ghost(label: long, onPressed: () {}),
                  KonataPillButton.secondary(
                    label: long,
                    icon: Icons.folder_open,
                    onPressed: () {},
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      for (final element in find.byType(KonataPillButton).evaluate()) {
        expect(
          (element.findRenderObject()! as RenderBox).size.width,
          lessThanOrEqualTo(width),
        );
      }
    }
  });
  testWidgets('Navigator 外部的迷你播放器图标、文本和普通提示不触发 Overlay 异常', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        builder: (context, child) => Stack(
          children: [
            child!,
            Positioned(
              left: 8,
              top: 8,
              child: Row(
                children: [
                  KonataCapsuleIconButton(
                    icon: Icons.play_arrow,
                    tooltip: '播放',
                    color: Colors.white,
                    onTap: () => taps++,
                  ),
                  const SizedBox(
                    width: 32,
                    child: EllipsisTextWithTooltip(
                      text: '超长标题用于小窗提示回归',
                      style: TextStyle(fontSize: 14),
                    ),
                  ),
                  KonataTooltip(
                    message: '关闭小窗',
                    child: GestureDetector(
                      onTap: () => taps++,
                      child: const Text('关闭'),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
        home: const Scaffold(body: SizedBox.expand()),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.tap(find.byIcon(Icons.play_arrow));
    await tester.tap(find.text('关闭'));
    expect(taps, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('路由内部仍保留原生 Tooltip', (tester) async {
    await tester.pumpWidget(
      _wrapApp(const KonataTooltip(message: '正常提示', child: Text('按钮'))),
    );
    expect(find.byTooltip('正常提示'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('全局 Toast 位于 Navigator 外部时保存提示和关闭交互正常', (tester) async {
    final toastCtrl = KonataToastController();
    addTearDown(toastCtrl.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        builder: (context, child) => Stack(
          children: [
            child!,
            KonataToastViewport(controller: toastCtrl),
          ],
        ),
        home: const Scaffold(body: SizedBox.expand()),
      ),
    );
    await tester.pumpAndSettle();
    for (final isError in [false, true]) {
      toastCtrl.show(isError ? '保存失败' : '媒体源保存成功', isError: isError);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(tester.takeException(), isNull);
      expect(find.text(isError ? '保存失败' : '媒体源保存成功'), findsOneWidget);
      final close = find.byKey(const ValueKey('konata_toast_close'));
      expect(close, findsOneWidget);
      await tester.tap(close);
      await tester.pumpAndSettle();
      expect(close, findsNothing);
      expect(tester.takeException(), isNull);
    }
  });

  group('KonataTheme 与光学令牌校验', () {
    test('亮/暗双主题 ProgressIndicatorTheme 与调色盘完全对齐', () {
      for (final isDark in const <bool>[false, true]) {
        final expectedPal = isDark ? KonataPalette.dark : KonataPalette.light;
        final theme = isDark
            ? KonataTheme.darkTheme()
            : KonataTheme.lightTheme();
        expect(theme.progressIndicatorTheme.color, expectedPal.progressFill);
        expect(
          theme.progressIndicatorTheme.linearTrackColor,
          expectedPal.progressTrack,
        );
        expect(
          theme.progressIndicatorTheme.stopIndicatorColor,
          Colors.transparent,
        );
        expect(theme.progressIndicatorTheme.stopIndicatorRadius, 0);
      }
    });
  });

  group('设置容器自适应分栏与手机二级推栈', () {
    const titles = {'appearance': '外观', 'network': '刮削与网络'};
    Finder row(String id) => find.byKey(ValueKey('settings_category_$id'));

    Future<void> openCategories(
      WidgetTester tester, {
      required TargetPlatform platform,
      required Size viewport,
      required List<bool> details,
      required List<String> activations,
    }) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = viewport;
      addTearDown(tester.view.reset);
      var selected = 'appearance';
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, update) => AdaptiveSettingsContainer<String>(
                categories: [
                  for (final entry in titles.entries)
                    AdaptiveSettingsCategory(
                      value: entry.key,
                      icon: Icons.settings_outlined,
                      title: entry.value,
                      summary: entry.value,
                      panel: (_) => Text('面板_${entry.value}'),
                    ),
                ],
                selected: selected,
                onSelected: (value) {
                  activations.add(value);
                  update(() => selected = value);
                },
                onDetailVisibilityChanged: details.add,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Semantics categorySemantics(WidgetTester tester, String id) =>
        tester.widget<Semantics>(
          find.byWidgetPredicate(
            (w) => w is Semantics && w.child == tester.widget(row(id)),
          ),
        );

    BoxDecoration selectionShell(WidgetTester tester, String id) {
      final semantics = categorySemantics(tester, id);
      return tester
              .widget<DecoratedBox>(
                find.byWidgetPredicate(
                  (w) => w is DecoratedBox && w.child == semantics,
                ),
              )
              .decoration
          as BoxDecoration;
    }

    BoxDecoration inputShell(WidgetTester tester, String id) =>
        tester
                .widget<DecoratedBox>(
                  find
                      .descendant(
                        of: row(id),
                        matching: find.byType(DecoratedBox),
                      )
                      .first,
                )
                .decoration
            as BoxDecoration;

    testWidgets('手机设置从刮削与网络返回，根列表没有残留选中外壳', (tester) async {
      final details = <bool>[];
      final activations = <String>[];
      await openCategories(
        tester,
        platform: TargetPlatform.android,
        viewport: const Size(390, 780),
        details: details,
        activations: activations,
      );
      expect(find.text('面板_外观'), findsNothing);
      await tester.tap(row('network'));
      await tester.pumpAndSettle();
      expect(find.text('面板_刮削与网络'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('settings_detail_back')));
      await tester.pumpAndSettle();
      expect(activations, ['network']);
      expect(details, [true, false]);
      for (final id in ['network', 'appearance']) {
        expect(selectionShell(tester, id).gradient, isNull);
        expect(selectionShell(tester, id).border, isNull);
        expect(categorySemantics(tester, id).properties.selected, isNull);
      }
    });

    testWidgets('桌面设置鼠标点击无蓝框，键盘焦点和激活仍可用', (tester) async {
      final activations = <String>[];
      await openCategories(
        tester,
        platform: TargetPlatform.windows,
        viewport: const Size(1280, 800),
        details: <bool>[],
        activations: activations,
      );
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      addTearDown(mouse.removePointer);
      Future<void> click(String id) async {
        final point = tester.getCenter(row(id));
        await mouse.down(point);
        await mouse.up();
        await tester.pumpAndSettle();
      }

      await click('network');
      expect(find.text('面板_刮削与网络'), findsOneWidget);
      expect(categorySemantics(tester, 'network').properties.selected, isTrue);
      expect(selectionShell(tester, 'network').gradient, isNotNull);
      expect(inputShell(tester, 'network').border, isNull);
      final categoryFocus = Focus.of(tester.element(find.text('刮削与网络')));
      expect(categoryFocus.hasPrimaryFocus, isFalse);
      for (var i = 0; i < 8 && !categoryFocus.hasPrimaryFocus; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
      }
      expect(categoryFocus.hasPrimaryFocus, isTrue);
      expect(inputShell(tester, 'network').border, isNotNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await click('network');
      expect(inputShell(tester, 'network').border, isNull);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(inputShell(tester, 'network').border, isNotNull);
      expect(activations, List.filled(4, 'network'));
    });

    testWidgets('桌面/平板左右分栏与手机推入二级路由及 desktopOnly 平台过滤', (tester) async {
      final categories = <AdaptiveSettingsCategory<String>>[
        AdaptiveSettingsCategory<String>(
          value: 'appearance',
          icon: Icons.palette_outlined,
          title: '外观',
          summary: '深色模式',
          panel: (_) => const KonataSurfaceCard(
            key: ValueKey('settings_test_card'),
            child: Text('面板_外观'),
          ),
        ),
        AdaptiveSettingsCategory<String>(
          value: 'external',
          icon: Icons.open_in_new_rounded,
          title: '外置播放器',
          summary: '仅桌面',
          desktopOnly: true,
          panel: (_) => const Text('面板_外置'),
        ),
      ];

      // 1. 桌面端显示全部两项并直接呈现右侧面板。
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var selected = 'appearance';
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: AdaptiveSettingsContainer<String>(
              categories: categories,
              selected: selected,
              onSelected: (v) => selected = v,
              onDetailVisibilityChanged: (_) {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('外置播放器'), findsOneWidget);
      expect(find.text('面板_外观'), findsOneWidget);

      // 2. Android 手机过滤 desktopOnly、一级仅见入口名称、点击推入二级并可返回。
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      tester.view.physicalSize = const Size(390, 780);
      var detailVisible = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: AdaptiveSettingsContainer<String>(
              categories: categories,
              selected: selected,
              onSelected: (v) => selected = v,
              onDetailVisibilityChanged: (v) => detailVisible = v,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('外置播放器'), findsNothing);
      expect(find.text('面板_外观'), findsNothing);
      expect(find.text('深色模式'), findsNothing);
      expect(find.text('外观'), findsOneWidget);
      expect(
        tester
            .widgetList<Semantics>(find.byType(Semantics))
            .any((widget) => widget.properties.hint == '深色模式'),
        isTrue,
      );

      await tester.tap(
        find.byKey(const ValueKey('settings_category_appearance')),
      );
      await tester.pumpAndSettle();
      expect(detailVisible, isTrue);
      expect(find.text('面板_外观'), findsOneWidget);
      final card = tester.getRect(
        find.byKey(const ValueKey('settings_test_card')),
      );
      expect(card.left, closeTo(390 - card.right, 0.1));
      expect(
        card.left,
        greaterThanOrEqualTo(KonataAdaptiveTokens.horizontalInset),
      );
      expect(
        find.byKey(const ValueKey('settings_detail_back')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const ValueKey('settings_detail_back')));
      await tester.pumpAndSettle();
      expect(detailVisible, isFalse);
      expect(find.text('面板_外观'), findsNothing);
    });
  });

  group('标准交互控件热区、滚动条、单行悬停高亮与毛玻璃浮层', () {
    testWidgets('触屏共用控件最小 48dp 热区与窄列折行无溢出', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      var changes = 0;

      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: 290,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    KonataPillButton.secondary(
                      key: const ValueKey('touch_button'),
                      label: '测试按钮',
                      compact: true,
                      onPressed: () => changes++,
                    ),
                    KonataDropdown<int>(
                      key: const ValueKey('touch_dropdown'),
                      value: 0,
                      options: const <KonataDropdownOption<int>>[
                        KonataDropdownOption<int>(value: 0, label: '选项甲'),
                        KonataDropdownOption<int>(value: 1, label: '选项乙'),
                      ],
                      onChanged: (_) => changes++,
                    ),
                    KonataSegmentedCapsule<int>(
                      selected: 0,
                      options: const <KonataSegmentOption<int>>[
                        KonataSegmentOption<int>(value: 0, label: '跟随系统代理默认'),
                        KonataSegmentOption<int>(value: 1, label: '自定义本地代理'),
                        KonataSegmentOption<int>(value: 2, label: '不使用代理'),
                      ],
                      onChanged: (_) => changes++,
                    ),
                    KonataSwitch(
                      key: const ValueKey('touch_switch'),
                      value: false,
                      onChanged: (_) => changes++,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        tester.getSize(find.byKey(const ValueKey('touch_button'))).height,
        greaterThanOrEqualTo(48),
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('touch_dropdown'))).height,
        greaterThanOrEqualTo(48),
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('touch_switch'))).height,
        greaterThanOrEqualTo(48),
      );
      await tester.tap(find.text('测试按钮'));
      await tester.tap(find.text('不使用代理'));
      await tester.tap(find.byKey(const ValueKey('touch_switch')));
      expect(changes, 3);
    });

    testWidgets('KonataDraggableScrollbar 左键拖拽滚动与 KonataDropdown 长列表点选', (
      tester,
    ) async {
      final controller = ScrollController();
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        _wrapApp(
          Center(
            child: SizedBox(
              width: 320,
              height: 220,
              child: KonataDraggableScrollbar(
                controller: controller,
                builder: (_, ctrl) => ListView.builder(
                  controller: ctrl,
                  itemExtent: 44,
                  itemCount: 40,
                  itemBuilder: (_, index) => SizedBox(
                    height: 44,
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text('列表条目 $index'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final box = tester.getRect(find.byType(KonataDraggableScrollbar));
      final dragStart = Offset(box.right - 4.75, box.top + 18);
      final gesture = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await gesture.addPointer(location: dragStart);
      await tester.pump();
      await gesture.down(dragStart);
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.moveBy(const Offset(0, 110));
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.up();
      await gesture.removePointer();
      await tester.pumpAndSettle();
      expect(controller.offset, greaterThan(100.0));

      String? selected = 'opt_0';
      final options = List<KonataDropdownOption<String>>.generate(
        26,
        (i) => KonataDropdownOption<String>(
          value: 'opt_$i',
          label: '选项 $i',
          subtitle: '子目录_$i',
        ),
      );

      await tester.pumpWidget(
        _wrapApp(
          Center(
            child: StatefulBuilder(
              builder: (context, setState) => SizedBox(
                width: 240,
                child: KonataDropdown<String>(
                  value: selected,
                  options: options,
                  onChanged: (next) => setState(() => selected = next),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(KonataDropdown<String>));
      await tester.pumpAndSettle();

      final ddBox = tester.getRect(find.byType(KonataDraggableScrollbar).last);
      final ddDrag = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await ddDrag.addPointer(
        location: Offset(ddBox.right - 4.75, ddBox.top + 18),
      );
      await tester.pump();
      await ddDrag.down(Offset(ddBox.right - 4.75, ddBox.top + 18));
      await tester.pump(const Duration(milliseconds: 50));
      await ddDrag.moveBy(const Offset(0, 260));
      await tester.pump(const Duration(milliseconds: 50));
      await ddDrag.up();
      await tester.pumpAndSettle();

      await tester.tap(find.text('选项 25'));
      await tester.pumpAndSettle();
      expect(selected, 'opt_25');
    });

    testWidgets('长菜单上下避让触发按钮，支持原位关闭与滚动选择', (tester) async {
      tester.view.physicalSize = const Size(600, 420);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      for (final alignment in [Alignment.topRight, Alignment.bottomRight]) {
        int? selected;
        await tester.pumpWidget(
          _wrapApp(
            Align(
              alignment: alignment,
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Builder(
                  builder: (anchorCtx) => KonataPillButton.primary(
                    label: '更多操作',
                    onPressed: () async {
                      selected = await showKonataGlassMenu<int>(
                        anchorContext: anchorCtx,
                        items: [
                          for (var i = 0; i < 20; i++)
                            KonataGlassMenuItem(value: i, label: '动作 $i'),
                        ],
                      );
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        final anchor = tester.getRect(find.text('更多操作'));
        await tester.tap(find.text('更多操作'));
        await tester.pumpAndSettle();
        final scroll = find.byType(SingleChildScrollView).last;
        final bounds = tester.getRect(scroll);
        expect(bounds.overlaps(anchor), isFalse);
        expect(tester.takeException(), isNull);
        await tester.tapAt(anchor.center);
        await tester.pumpAndSettle();
        expect(find.text('动作 0'), findsNothing);
        expect(selected, isNull);

        await tester.tap(find.text('更多操作'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('动作 19'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('动作 19'));
        await tester.pumpAndSettle();
        expect(selected, 19);
        expect(find.text('动作 0'), findsNothing);
      }
    });

    testWidgets('KonataGlassMenu 浅色主题逐帧划过严格单行高亮零残影', (tester) async {
      Color? tileBg(Finder textFinder) {
        final tile = find.ancestor(
          of: textFinder,
          matching: find.byType(KonataPopoverOptionTile),
        );
        final container = tester.widget<Container>(
          find.descendant(of: tile, matching: find.byType(Container)).first,
        );
        final deco = container.decoration;
        return deco is BoxDecoration ? deco.color : null;
      }

      await tester.pumpWidget(
        _wrapApp(
          Center(
            child: Builder(
              builder: (anchorCtx) => KonataPillButton.primary(
                label: '打开菜单',
                onPressed: () {
                  showKonataGlassMenu<String>(
                    anchorContext: anchorCtx,
                    items: const <KonataGlassMenuItem<String>>[
                      KonataGlassMenuItem<String>(value: 'a', label: '菜单项甲'),
                      KonataGlassMenuItem<String>(value: 'b', label: '菜单项乙'),
                      KonataGlassMenuItem<String>(value: 'c', label: '菜单项丙'),
                    ],
                  );
                },
              ),
            ),
          ),
          dark: false,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('打开菜单'));
      await tester.pumpAndSettle();

      final lightHover = KonataPlaybackTokens.hoverFill(KonataPalette.light);
      final pointer = TestPointer(20, PointerDeviceKind.mouse);
      for (final active in const <String>['菜单项甲', '菜单项乙', '菜单项丙']) {
        await tester.sendEventToBinding(
          pointer.hover(tester.getCenter(find.text(active))),
        );
        await tester.pump();
        for (final label in const <String>['菜单项甲', '菜单项乙', '菜单项丙']) {
          expect(
            tileBg(find.text(label)),
            equals(label == active ? lightHover : Colors.transparent),
          );
        }
      }
      await tester.tap(find.text('菜单项甲'));
      await tester.pumpAndSettle();
    });

    testWidgets('KonataDraggableDialog 1px 即刻拖拽、越界钳制、双击归位与输入隔离', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final textCtrl = TextEditingController(text: '划选隔离文本');
      addTearDown(textCtrl.dispose);
      var closed = false;

      await tester.pumpWidget(
        _wrapApp(
          Center(
            child: KonataGlassDialog(
              title: '可拖拽弹窗',
              width: 420,
              onClose: () => closed = true,
              child: TextField(controller: textCtrl),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      Offset dialogOrigin() => tester.getTopLeft(
        find.descendant(
          of: find.byType(KonataDraggableDialog),
          matching: find.byType(ClipRRect),
        ),
      );

      final centerOrigin = dialogOrigin();
      final g1 = await tester.startGesture(
        tester.getCenter(find.text('可拖拽弹窗')),
      );
      await g1.moveBy(const Offset(30, 16));
      await tester.pump();
      await g1.up();
      await tester.pump();
      expect(dialogOrigin().dx - centerOrigin.dx, closeTo(30.0, 2.0));
      expect(dialogOrigin().dy - centerOrigin.dy, closeTo(16.0, 2.0));

      final beforeFieldDrag = dialogOrigin();
      await tester.drag(find.byType(TextField), const Offset(80, 0));
      await tester.pump();
      expect(dialogOrigin().dx, closeTo(beforeFieldDrag.dx, 0.5));

      final titleFinder = find.text('可拖拽弹窗');
      await tester.tap(titleFinder);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tap(titleFinder);
      await tester.pumpAndSettle();
      expect(dialogOrigin().dx, closeTo(centerOrigin.dx, 0.5));
      expect(dialogOrigin().dy, closeTo(centerOrigin.dy, 0.5));

      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pump();
      expect(closed, isTrue);
    });

    testWidgets('KonataToastScope 居中弹出关闭与 KonataWindowResizeScope 实时缩放模糊挂起', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final toastCtrl = KonataToastController();
      addTearDown(toastCtrl.dispose);
      final resizing = ValueNotifier<bool>(false);
      addTearDown(resizing.dispose);

      await tester.pumpWidget(
        KonataToastScope(
          controller: toastCtrl,
          child: KonataWindowResizeScope(
            resizingListenable: resizing,
            child: MaterialApp(
              theme: KonataTheme.darkTheme(),
              home: Scaffold(
                body: Stack(
                  children: <Widget>[
                    Center(
                      child: KonataAdaptiveBackdropBlur(
                        filter: KonataTheme.blurFilterControl,
                        child: const Column(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            KonataSpecBadge(
                              label: 'HEVC · 10bit',
                              highlighted: true,
                            ),
                            EpisodeCategoryBadge(isSpecial: false),
                            KonataOsdStrokedText('帧率 23.976'),
                            SizedBox(
                              width: 48,
                              height: 48,
                              child: KonataCdDiscPlaceholder(),
                            ),
                            BangumiScoreWordmarkBadge(score: 8.6),
                            EllipsisTextWithTooltip(
                              text: '超长作品标题测试',
                              style: TextStyle(fontSize: 13),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const KonataToastViewport(),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final adaptiveFilterFinder = find
          .descendant(
            of: find.byType(KonataAdaptiveBackdropBlur),
            matching: find.byType(BackdropFilter),
          )
          .first;
      expect(
        tester.widget<BackdropFilter>(adaptiveFilterFinder).enabled,
        isTrue,
      );
      resizing.value = true;
      await tester.pump();
      expect(
        tester.widget<BackdropFilter>(adaptiveFilterFinder).enabled,
        isFalse,
      );
      resizing.value = false;
      await tester.pump();
      expect(
        tester.widget<BackdropFilter>(adaptiveFilterFinder).enabled,
        isTrue,
      );

      toastCtrl.show('网络异常测试', isError: true);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('网络异常测试'), findsOneWidget);

      final closeFinder = find.byKey(const ValueKey('konata_toast_close'));
      final closeSize = tester.getSize(closeFinder);
      expect(closeSize.width, greaterThanOrEqualTo(48));
      expect(closeSize.height, greaterThanOrEqualTo(48));
      await tester.tap(closeFinder);
      await tester.pumpAndSettle();
      expect(find.text('网络异常测试'), findsNothing);
    });
  });
}

Future<void>? _dropdownGeometryFont;

Finder _geometryMenu() => find.descendant(
  of: find.byType(CompositedTransformFollower),
  matching: find.byType(KonataGlassPanel),
);

Finder _geometryMenuText(String text) =>
    find.descendant(of: _geometryMenu(), matching: find.text(text));

RenderParagraph _geometryParagraph(WidgetTester tester, String label) =>
    tester.renderObject<RenderParagraph>(_geometryMenuText(label));

void _expectDropdownFullLabel(WidgetTester tester, String label) {
  final p = _geometryParagraph(tester, label);
  expect(p.didExceedMaxLines, isFalse, reason: label);
  final tail = p.getBoxesForSelection(
    TextSelection(baseOffset: label.length - 1, extentOffset: label.length),
  );
  expect(tail, isNotEmpty, reason: '$label 末字必须实际绘制');
  final list = find.descendant(
    of: _geometryMenu(),
    matching: find.byType(ListView),
  );
  final clip = tester.getRect(_geometryMenu()).intersect(tester.getRect(list));
  for (final box in tail) {
    final a = p.localToGlobal(box.toRect().topLeft);
    final b = p.localToGlobal(box.toRect().bottomRight);
    expect(a.dx, greaterThanOrEqualTo(clip.left - 0.5), reason: label);
    expect(a.dy, greaterThanOrEqualTo(clip.top - 0.5), reason: label);
    expect(b.dx, lessThanOrEqualTo(clip.right + 0.5), reason: label);
    expect(b.dy, lessThanOrEqualTo(clip.bottom + 0.5), reason: label);
  }
}

void _registerDropdownGeometryRegression() {
  group('设置及播放公共下拉几何', () {
    for (final (name, width, label, alternate) in const [
      ('重采样精度', 140.0, '28-bit (推荐)', '24-bit (高精)'),
      ('画质档位', 214.0, '高保真 · EWA Lanczos', '标准 · Spline36'),
      ('输出模式', 180.0, 'HDMI / S/PDIF 透传', '系统共享输出'),
    ]) {
      testWidgets('$name 的实字完整且勾位不挤压所选行', (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1100, 900);
        addTearDown(tester.view.reset);
        await tester.runAsync(
          () => _dropdownGeometryFont ??= () async {
            final font = File(
              '../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf',
            );
            final loader = FontLoader(KonataTheme.uiFontFamily)
              ..addFont(font.readAsBytes().then(ByteData.sublistView));
            await loader.load();
          }(),
        );
        final picked = <int>[];
        var current = 0;
        final trigger = find.byType(KonataDropdown<int>);
        await tester.pumpWidget(
          _wrapApp(
            Center(
              child: StatefulBuilder(
                builder: (context, setState) {
                  return SizedBox(
                    width: width,
                    child: KonataDropdown<int>(
                      value: current,
                      dense: name == '重采样精度',
                      menuWidth: width,
                      options: [
                        KonataDropdownOption(value: 0, label: label),
                        KonataDropdownOption(value: 1, label: alternate),
                      ],
                      onChanged: (value) {
                        picked.add(value);
                        setState(() => current = value);
                      },
                    ),
                  );
                },
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.getSize(trigger).width, width);

        Future<void> open() async {
          await tester.tap(trigger);
          await tester.pumpAndSettle();
          expect(tester.getSize(_geometryMenu()).width, width);
          expect(
            tester.getTopLeft(_geometryMenu()).dx,
            closeTo(tester.getTopLeft(trigger).dx, 0.5),
          );
          expect(tester.takeException(), isNull);
        }

        await open();
        final before = _geometryParagraph(tester, label);
        final textX = before.localToGlobal(Offset.zero).dx;
        final firstMaxWidth = before.constraints.maxWidth;
        final mark = find.descendant(
          of: _geometryMenu(),
          matching: find.byIcon(Icons.check_rounded),
        );
        expect(mark, findsOneWidget);
        expect(
          tester.getTopLeft(mark).dx,
          greaterThanOrEqualTo(textX + before.size.width - 0.5),
        );
        _expectDropdownFullLabel(tester, label);
        _expectDropdownFullLabel(tester, alternate);
        expect(
          before.constraints.maxWidth,
          closeTo(
            _geometryParagraph(tester, alternate).constraints.maxWidth,
            0.5,
          ),
        );
        await tester.tap(_geometryMenuText(alternate));
        await tester.pumpAndSettle();
        expect(_geometryMenu(), findsNothing);
        expect(picked, [1]);
        await open();
        final after = _geometryParagraph(tester, label);
        expect(after.localToGlobal(Offset.zero).dx, closeTo(textX, 0.5));
        expect(after.constraints.maxWidth, closeTo(firstMaxWidth, 0.5));
        _expectDropdownFullLabel(tester, alternate);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(_geometryMenu(), findsNothing);
        expect(picked, [1]);
      });
    }

    testWidgets('下拉复开后仅关闭自身并把焦点还给原键盘路径', (tester) async {
      final previous = FocusNode(debugLabel: '原入口');
      final next = FocusNode(debugLabel: '下一入口');
      addTearDown(previous.dispose);
      addTearDown(next.dispose);
      var outsideTaps = 0;
      final selections = <int>[];
      final trigger = find.byType(KonataDropdown<int>);
      await tester.pumpWidget(
        _wrapApp(
          Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => outsideTaps++,
                ),
              ),
              Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Focus(
                      focusNode: previous,
                      child: const SizedBox(height: 12, width: 24),
                    ),
                    SizedBox(
                      width: 180,
                      child: KonataDropdown<int>(
                        value: 0,
                        options: const [
                          KonataDropdownOption(value: 0, label: '原选项'),
                        ],
                        onChanged: selections.add,
                      ),
                    ),
                    Focus(
                      focusNode: next,
                      child: const SizedBox(height: 12, width: 24),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      );
      previous.requestFocus();
      await tester.pumpAndSettle();
      expect(previous.hasPrimaryFocus, isTrue);

      await tester.tap(trigger);
      await tester.pumpAndSettle();
      expect(previous.hasPrimaryFocus, isFalse);
      expect(_geometryMenu(), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(_geometryMenu(), findsNothing);
      expect(trigger, findsOneWidget);
      expect(previous.hasPrimaryFocus, isTrue);

      await tester.tap(trigger);
      await tester.pumpAndSettle();
      expect(_geometryMenu(), findsOneWidget);
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(_geometryMenu(), findsNothing);
      expect(previous.hasPrimaryFocus, isTrue);
      expect(outsideTaps, 0);
      expect(selections, isEmpty);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(next.hasPrimaryFocus, isTrue);
    });

    testWidgets('双侧切口和键盘短视口只裁安全宽高并保留滚动点选', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(300, 228);
      const notch = FakeViewPadding(left: 37, top: 15, right: 41);
      tester.view.padding = notch;
      tester.view.viewPadding = notch;
      tester.view.viewInsets = const FakeViewPadding(bottom: 86);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final picked = <int>[];
      var backgroundTaps = 0;
      var current = 0;
      final trigger = find.byType(KonataDropdown<int>);
      await tester.pumpWidget(
        _wrapApp(
          Stack(
            children: [
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => backgroundTaps++,
                ),
              ),
              Positioned(
                left: 67,
                top: 76,
                width: 140,
                child: StatefulBuilder(
                  builder: (context, setState) {
                    return KonataDropdown<int>(
                      value: current,
                      menuWidth: 240,
                      options: [
                        for (var i = 0; i < 12; i++)
                          KonataDropdownOption(value: i, label: '第$i项'),
                      ],
                      onChanged: (value) {
                        picked.add(value);
                        setState(() => current = value);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(trigger);
      await tester.pumpAndSettle();
      final bounds = tester.getRect(_geometryMenu());
      expect(bounds.left, greaterThanOrEqualTo(37 + 12 - 0.5));
      expect(bounds.right, lessThanOrEqualTo(300 - 41 - 12 + 0.5));
      expect(bounds.top, greaterThanOrEqualTo(15 + 12 - 0.5));
      expect(bounds.bottom, lessThanOrEqualTo(228 - 86 - 12 + 0.5));
      expect(bounds.width, closeTo(300 - 37 - 41 - 24, 0.5));
      expect(tester.getSize(trigger).width, 140);
      expect(tester.takeException(), isNull);
      final scrollable = find.descendant(
        of: _geometryMenu(),
        matching: find.byType(Scrollable),
      );
      final last = _geometryMenuText('第11项');
      await tester.scrollUntilVisible(
        last,
        38,
        maxScrolls: 40,
        scrollable: scrollable,
      );
      await Scrollable.ensureVisible(tester.element(last), alignment: 0.5);
      await tester.pumpAndSettle();
      final position = tester.state<ScrollableState>(scrollable).position;
      final list = find.descendant(
        of: _geometryMenu(),
        matching: find.byType(ListView),
      );
      final listBounds = tester.getRect(list);
      expect(position.viewportDimension, closeTo(listBounds.height, 0.5));
      expect(position.pixels, greaterThan(position.minScrollExtent));
      expect(position.maxScrollExtent - position.pixels, lessThan(48));
      final row = find.ancestor(
        of: last,
        matching: find.byType(KonataPopoverOptionTile),
      );
      final rowBounds = tester.getRect(row);
      expect(rowBounds.height, greaterThanOrEqualTo(48));
      final paragraph = _geometryParagraph(tester, '第11项');
      expect(paragraph.didExceedMaxLines, isFalse);
      final glyphs = paragraph.getBoxesForSelection(
        const TextSelection(baseOffset: 0, extentOffset: 4),
      );
      expect(glyphs, isNotEmpty);
      var ink = Rect.fromPoints(
        paragraph.localToGlobal(glyphs.first.toRect().topLeft),
        paragraph.localToGlobal(glyphs.first.toRect().bottomRight),
      );
      for (final glyph in glyphs.skip(1)) {
        ink = ink.expandToInclude(
          Rect.fromPoints(
            paragraph.localToGlobal(glyph.toRect().topLeft),
            paragraph.localToGlobal(glyph.toRect().bottomRight),
          ),
        );
      }
      final target = bounds
          .intersect(listBounds)
          .intersect(rowBounds)
          .intersect(ink);
      expect(target.width, greaterThanOrEqualTo(ink.width - 0.5));
      expect(target.height, greaterThanOrEqualTo(ink.height * 0.9));
      expect(target.height, greaterThan(16));
      debugPrint(
        '下拉末项：滚动=${position.pixels}/${position.maxScrollExtent}，视口=${position.viewportDimension}，行=${rowBounds.height}，字形=${ink.size}，可点=${target.size}',
      );
      await tester.tapAt(target.center);
      await tester.pumpAndSettle();
      expect(_geometryMenu(), findsNothing);
      expect(picked, [11]);
      expect(backgroundTaps, 0);
      expect(tester.widget<KonataDropdown<int>>(trigger).value, 11);
    });
  });
}

class _CjkPillRecordingContext extends PaintingContext {
  _CjkPillRecordingContext(super.layer, super.bounds);

  void finish() => stopRecordingIfNeeded();
}

class _CjkPillFontManifest extends CachingAssetBundle {
  _CjkPillFontManifest(this.canonical);

  final bool canonical;
  int reads = 0;

  @override
  Future<ByteData> load(String key) async {
    expect(key, 'FontManifest.json');
    reads++;
    final path = canonical
        ? 'assets/fonts/KonataNotoCJK-VF.ttf'
        : 'assets/fonts/other.ttf';
    final manifest = '[{"family":"KonataNotoCJK","fonts":[{"asset":"$path"}]}]';
    return ByteData.sublistView(Uint8List.fromList(manifest.codeUnits));
  }
}

void _registerCjkPillInkContract() {
  testWidgets('紧凑次级按钮仅按需修正有随包字形的绘制，不改布局和点击', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1100, 800);
    addTearDown(tester.view.reset);
    await tester.runAsync(
      () => _dropdownGeometryFont ??= () async {
        final font = File(
          '../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf',
        );
        await (FontLoader(
          KonataTheme.uiFontFamily,
        )..addFont(font.readAsBytes().then(ByteData.sublistView))).load();
      }(),
    );
    final semantics = tester.ensureSemantics();
    final canonical = _CjkPillFontManifest(true);
    final altered = _CjkPillFontManifest(false);
    const key = ValueKey('cjk-pill-ink');
    const label = '测试连通';
    var clicks = 0;

    Future<({double ink, Rect rect, Rect text, Rect semantic, bool tap})> show({
      required _CjkPillFontManifest manifest,
      required bool optIn,
      String text = label,
      bool enabled = true,
      bool icon = false,
      bool trailing = false,
      bool compact = true,
      double width = 320,
      double scale = 1,
      String family = KonataTheme.uiFontFamily,
    }) async {
      await tester.pumpWidget(
        _wrapApp(
          Builder(
            builder: (context) {
              return MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(textScaler: TextScaler.linear(scale)),
                child: DefaultAssetBundle(
                  bundle: manifest,
                  child: DefaultTextStyle.merge(
                    style: TextStyle(
                      fontFamily: family,
                      fontFamilyFallback: const [KonataTheme.uiFontFamily],
                    ),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: width),
                        child: KonataPillButton.secondary(
                          key: key,
                          label: text,
                          compact: compact,
                          alignCompactCjkLabelInk: optIn,
                          icon: icon ? Icons.star : null,
                          trailing: trailing ? const SizedBox(width: 2) : null,
                          onPressed: enabled ? () => clicks++ : null,
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final labelFinder = find.text(text);
      final paragraph = tester.renderObject<RenderParagraph>(labelFinder);
      final target = paragraph.parent! as RenderBox;
      final bounds = Offset.zero & target.size;
      final layer = OffsetLayer();
      final paint = _CjkPillRecordingContext(layer, bounds);
      target.paint(paint, Offset.zero);
      paint.finish();
      final center = (await tester.runAsync(() async {
        final image = await layer.toImage(bounds);
        try {
          final rgba = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          var sum = 0;
          var weighted = 0.0;
          for (var y = 0; y < image.height; y++) {
            for (var x = 0; x < image.width; x++) {
              final alpha = rgba.getUint8((image.width * y + x) * 4 + 3);
              if (alpha > 2) {
                sum += alpha;
                weighted += alpha * (y + 0.5);
              }
            }
          }
          expect(sum, greaterThan(0));
          return weighted / sum;
        } finally {
          image.dispose();
        }
      }))!;
      final node = tester.getSemantics(labelFinder);
      final data = node.getSemanticsData();
      expect(data.label, contains(text));
      return (
        ink: center,
        rect: tester.getRect(find.byKey(key)),
        text: tester.getRect(labelFinder),
        semantic: node.rect,
        tap: data.hasAction(ui.SemanticsAction.tap),
      );
    }

    try {
      final original = await show(manifest: canonical, optIn: false);
      expect(canonical.reads, 0);
      final opted = await show(manifest: canonical, optIn: true);
      expect(opted.ink, closeTo(original.ink - 1, 0.02));
      expect(
        (opted.rect, opted.text, opted.semantic, opted.tap),
        (original.rect, original.text, original.semantic, original.tap),
      );
      await tester.tapAt(original.rect.topLeft + const Offset(5, 4));
      await tester.pump();
      await tester.tapAt(original.rect.center);
      await tester.pump();
      expect(clicks, 2);
      expect((await show(manifest: altered, optIn: true)).ink, original.ink);
      for (final (text, enabled, icon, trailing, compact, width, scale, family)
          in const [
            (
              'gyp Latin',
              true,
              false,
              false,
              true,
              320.0,
              1.0,
              KonataTheme.uiFontFamily,
            ),
            (
              '网络 Test',
              true,
              false,
              false,
              true,
              320.0,
              1.0,
              KonataTheme.uiFontFamily,
            ),
            (
              '丂',
              true,
              false,
              false,
              true,
              320.0,
              1.0,
              KonataTheme.uiFontFamily,
            ),
            (
              label,
              false,
              false,
              false,
              true,
              320.0,
              1.0,
              KonataTheme.uiFontFamily,
            ),
            (
              label,
              true,
              true,
              false,
              true,
              320.0,
              1.0,
              KonataTheme.uiFontFamily,
            ),
            (
              label,
              true,
              false,
              true,
              true,
              320.0,
              1.0,
              KonataTheme.uiFontFamily,
            ),
            (
              label,
              true,
              false,
              false,
              false,
              320.0,
              1.0,
              KonataTheme.uiFontFamily,
            ),
            (
              '网络目录测试连接网络目录',
              true,
              false,
              false,
              true,
              105.0,
              1.0,
              KonataTheme.uiFontFamily,
            ),
            (
              label,
              true,
              false,
              false,
              true,
              320.0,
              0.9,
              KonataTheme.uiFontFamily,
            ),
            (label, true, false, false, true, 320.0, 1.0, 'AbsentPrimaryFont'),
          ]) {
        Future<({double ink, Rect rect, Rect text, Rect semantic, bool tap})>
        take(bool optIn) => show(
          manifest: canonical,
          optIn: optIn,
          text: text,
          enabled: enabled,
          icon: icon,
          trailing: trailing,
          compact: compact,
          width: width,
          scale: scale,
          family: family,
        );
        expect(await take(true), await take(false), reason: text);
      }
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      expect(
        await show(manifest: canonical, optIn: true),
        await show(manifest: canonical, optIn: false),
      );
      expect(canonical.reads, 1);
      expect(altered.reads, 1);
      expect(clicks, 2);
    } finally {
      semantics.dispose();
    }
  });
}
