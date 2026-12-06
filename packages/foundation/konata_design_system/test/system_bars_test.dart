import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  testWidgets('系统栏前景按实际安全区颜色选择，不影响内容几何和键盘避让', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    const dark = Color(0xFF16161B);
    const light = Color(0xFFF5F3EF);
    final content = GlobalKey();
    Widget host(
      Color top,
      Color bottom, {
      bool keyboard = false,
      bool paint = true,
    }) => MaterialApp(
      theme: KonataTheme.lightTheme(),
      home: MediaQuery(
        data: MediaQueryData(
          size: const Size(800, 600),
          padding: EdgeInsets.only(top: 24, bottom: keyboard ? 0 : 20),
          viewInsets: EdgeInsets.only(bottom: keyboard ? 240 : 0),
        ),
        child: KonataSystemBars(
          statusSurface: top,
          navigationSurface: bottom,
          paintSafeArea: paint,
          child: SizedBox.expand(key: content),
        ),
      ),
    );
    await tester.pumpWidget(host(dark, light));
    final rect = tester.getRect(find.byKey(content));
    final element = content.currentContext;
    final topFinder = find.byKey(const ValueKey('konata_status_bar_surface'));
    final bottomFinder = find.byKey(
      const ValueKey('konata_navigation_bar_surface'),
    );
    final region = find.byType(AnnotatedRegion<SystemUiOverlayStyle>);
    SystemUiOverlayStyle style() =>
        tester.widget<AnnotatedRegion<SystemUiOverlayStyle>>(region).value;
    expect(style().statusBarIconBrightness, Brightness.light);
    expect(style().systemNavigationBarIconBrightness, Brightness.dark);
    expect(tester.widget<ColoredBox>(topFinder).color, dark);
    expect(tester.widget<ColoredBox>(bottomFinder).color, light);
    expect(tester.getRect(topFinder).height, 24);
    expect(tester.getRect(bottomFinder).height, 20);
    expect(tester.getRect(topFinder).top, rect.top);
    expect(tester.getRect(bottomFinder).bottom, rect.bottom);

    await tester.pumpWidget(host(light, dark));
    expect(style().statusBarIconBrightness, Brightness.dark);
    expect(style().systemNavigationBarIconBrightness, Brightness.light);
    expect(content.currentContext, same(element));
    expect(tester.getRect(find.byKey(content)), rect);

    await tester.pumpWidget(host(light, dark, keyboard: true));
    expect(bottomFinder, findsNothing);
    expect(topFinder, findsOneWidget);
    expect(tester.getRect(find.byKey(content)), rect);

    await tester.pumpWidget(host(light, light, paint: false));
    expect(topFinder, findsNothing);
    expect(bottomFinder, findsNothing);
    expect(style().statusBarIconBrightness, Brightness.dark);
    expect(tester.takeException(), isNull);
  });

  testWidgets('主壳环境光延伸到状态栏并保持深浅前景', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(390, 780);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 24, bottom: 20);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPadding);
    for (final dark in [true, false]) {
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
          home: KonataAdaptiveShell(
            navItems: KonataNavItem.defaults,
            pages: const [
              Align(alignment: Alignment.topLeft, child: Text('内容')),
              SizedBox.expand(),
              SizedBox.expand(),
              SizedBox.expand(),
            ],
            selectedIndex: 0,
            onSelectedIndexChanged: (_) {},
            onToggleTheme: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('konata_status_bar_surface')),
        findsNothing,
      );
      expect(find.byType(KonataAmbientShellBackdrop), findsOneWidget);
      expect(tester.getTopLeft(find.text('内容')).dy, greaterThanOrEqualTo(24));
      final style = tester
          .widget<AnnotatedRegion<SystemUiOverlayStyle>>(
            find.byType(AnnotatedRegion<SystemUiOverlayStyle>),
          )
          .value;
      expect(
        style.statusBarIconBrightness,
        dark ? Brightness.light : Brightness.dark,
      );
      expect(style.statusBarColor, const Color(0x00000000));
      expect(tester.takeException(), isNull);
    }
  });

  for (final (viewport, dark) in [
    (const Size(360, 680), false),
    (const Size(360, 680), true),
    (const Size(840, 700), false),
    (const Size(840, 700), true),
  ]) {
    testWidgets('安卓主壳手势区底色交界连续且手势仍可辨：$viewport / $dark', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view
        ..physicalSize = viewport
        ..devicePixelRatio = 1
        ..padding = const FakeViewPadding(top: 24, bottom: 20)
        ..viewPadding = const FakeViewPadding(top: 24, bottom: 20);
      addTearDown(tester.view.reset);
      const scene = ValueKey<String>('主壳手势区像素');
      const page = ValueKey<String>('延展到下方的内容');
      final pageColor = dark
          ? const Color(0xFF59687B)
          : const Color(0xFFC9DCF0);
      var pageTaps = 0;
      Widget host({bool hidden = false}) => MaterialApp(
        theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
        home: RepaintBoundary(
          key: scene,
          child: KonataAdaptiveShell(
            navItems: KonataNavItem.defaults,
            pages: [
              GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => pageTaps++,
                child: ColoredBox(key: page, color: pageColor),
              ),
              const SizedBox.expand(),
              const SizedBox.expand(),
              const SizedBox.expand(),
            ],
            selectedIndex: 0,
            onSelectedIndexChanged: (_) {},
            onToggleTheme: () {},
            navigationHidden: hidden,
          ),
        ),
      );

      await tester.pumpWidget(host());
      await tester.pumpAndSettle();
      final navbar = find.byType(CapsuleNavigation);
      final navRect = tester.getRect(navbar);
      final content = tester.getRect(find.byKey(page));
      final boundaryY = viewport.height.toInt() - 20;
      final probeX = viewport.width.toInt() - 28;
      final vertical = viewport.shortestSide >= 600;
      expect(tester.widget<CapsuleNavigation>(navbar).vertical, vertical);
      expect(navRect.bottom, lessThanOrEqualTo(boundaryY));
      expect(content.bottom, viewport.height);
      if (vertical) expect(content.left, greaterThan(navRect.right));
      final region = find.byType(AnnotatedRegion<SystemUiOverlayStyle>);
      final style = tester
          .widget<AnnotatedRegion<SystemUiOverlayStyle>>(region)
          .value;
      expect(style.systemNavigationBarColor, const Color(0x00000000));
      expect(style.systemNavigationBarDividerColor, const Color(0x00000000));
      expect(style.systemNavigationBarContrastEnforced, isFalse);
      expect(
        style.systemNavigationBarIconBrightness,
        dark ? Brightness.light : Brightness.dark,
      );
      final colors = await _gesturePixels(tester, scene, probeX, [
        boundaryY - 18,
        boundaryY - 2,
        boundaryY + 1,
        boundaryY + 14,
      ]);
      expect(colors[0], pageColor);
      final navigation = tester.widget<KonataSystemBars>(
        find.byType(KonataSystemBars),
      );
      expect(colors[3], navigation.navigationSurface);
      final luminance = colors[3].computeLuminance();
      final contrast = dark
          ? 1.05 / (luminance + .05)
          : (luminance + .05) / .05;
      expect(contrast, greaterThanOrEqualTo(4.5));
      await tester.tapAt(Offset(probeX.toDouble(), boundaryY - 3.0));
      expect(pageTaps, 1);
      var crossing = 0;
      for (final shift in [0, 8, 16]) {
        crossing +=
            (((colors[1].toARGB32() >> shift) & 255) -
                    ((colors[2].toARGB32() >> shift) & 255))
                .abs();
      }
      debugPrint('主壳手势区跨界色差：$viewport 暗色 $dark，RGB 总差 $crossing');
      expect(crossing, lessThanOrEqualTo(28), reason: '上下相邻像素未被另画一条纯色硬切色带');
      final solidBand = find.byKey(
        const ValueKey('konata_navigation_bar_surface'),
      );
      expect(solidBand, findsNothing);

      await tester.pumpWidget(host(hidden: true));
      await tester.pumpAndSettle();
      expect(navbar, findsNothing);
      expect(solidBand, findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('原画状态栏保护层保持最坏背景对比度并渐隐，不改变内容布局', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final content = GlobalKey();
    final finder = find.byKey(const ValueKey('konata_status_bar_scrim'));
    for (final dark in [true, false]) {
      for (final inset in [24.0, 40.0, 0.0]) {
        await tester.pumpWidget(
          Directionality(
            textDirection: TextDirection.ltr,
            child: MediaQuery(
              data: MediaQueryData(padding: EdgeInsets.only(top: inset)),
              child: KonataSystemBars(
                statusSurface: dark
                    ? const Color(0xFF000000)
                    : const Color(0xFFFFFFFF),
                navigationSurface: const Color(0xFF000000),
                statusTreatment: KonataStatusBarTreatment.artworkScrim,
                child: SizedBox.expand(key: content),
              ),
            ),
          ),
        );
        expect(
          find.byKey(const ValueKey('konata_status_bar_surface')),
          findsNothing,
        );
        expect(tester.getSize(find.byKey(content)), const Size(800, 600));
        final style = tester
            .widget<AnnotatedRegion<SystemUiOverlayStyle>>(
              find.byType(AnnotatedRegion<SystemUiOverlayStyle>),
            )
            .value;
        expect(
          style.statusBarIconBrightness,
          dark ? Brightness.light : Brightness.dark,
        );
        if (inset == 0) {
          expect(finder, findsNothing);
          continue;
        }
        final gradient =
            (tester.widget<DecoratedBox>(finder).decoration as BoxDecoration)
                    .gradient!
                as LinearGradient;
        final color = gradient.colors.first;
        expect(color.a, lessThan(1));
        expect(gradient.colors[1], color);
        expect(gradient.colors.last.a, 0);
        expect(
          gradient.stops![1] * tester.getSize(finder).height,
          closeTo(inset, 0.01),
        );
        final worst = Color.alphaBlend(
          color,
          dark ? const Color(0xFFFFFFFF) : const Color(0xFF000000),
        );
        final luminance = worst.computeLuminance();
        final contrast = dark
            ? 1.05 / (luminance + 0.05)
            : (luminance + 0.05) / 0.05;
        expect(contrast, greaterThanOrEqualTo(4.5));
        expect(tester.takeException(), isNull);
      }
    }
  });

  testWidgets('Windows 不安装 Android 系统栏标注或绘制安全区', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    await tester.pumpWidget(
      const KonataSystemBars(
        statusSurface: Color(0xFFFFFFFF),
        navigationSurface: Color(0xFF000000),
        child: SizedBox.expand(),
      ),
    );
    expect(find.byType(AnnotatedRegion<SystemUiOverlayStyle>), findsNothing);
    expect(tester.takeException(), isNull);
  });
}

Future<List<Color>> _gesturePixels(
  WidgetTester tester,
  Key key,
  int sampleX,
  List<int> sampleY,
) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(key));
  return (await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: 1);
    try {
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      return [
        for (final y in sampleY)
          Color(
            bytes.getUint32((y * image.width + sampleX) * 4) >> 8 | 0xFF000000,
          ),
      ];
    } finally {
      image.dispose();
    }
  }))!;
}
