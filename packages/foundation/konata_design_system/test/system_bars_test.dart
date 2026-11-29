import 'package:flutter/foundation.dart';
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
