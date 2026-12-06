import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  for (final size in [
    const Size(390, 780),
    const Size(844, 390),
    const Size(1024, 700),
  ]) {
    testWidgets('实验导航保留布局、原滤镜回退与页面交互：$size', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      expect(
        ui.ImageFilter.isShaderFilterSupported,
        isFalse,
        reason: '此项仅验证不支持运行时着色器的回退',
      );
      final pageKey = GlobalKey();
      final backdropKey = BackdropKey();
      var selected = 0;
      var enabled = false;
      var highContrast = false;
      late StateSetter change;
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: StatefulBuilder(
            builder: (context, setState) {
              change = setState;
              return MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(highContrast: highContrast),
                child: BackdropGroup(
                  backdropKey: backdropKey,
                  child: KonataAdaptiveShell(
                    navItems: KonataNavItem.defaults,
                    pages: [
                      KeyedSubtree(
                        key: pageKey,
                        child: const Center(child: Text('媒体库页面')),
                      ),
                      const Center(child: Text('媒体源页面')),
                      const SizedBox(),
                      const SizedBox(),
                    ],
                    selectedIndex: selected,
                    onSelectedIndexChanged: (index) =>
                        setState(() => selected = index),
                    onToggleTheme: () {},
                    navigationRefractionEnabled: enabled,
                  ),
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();
      final nav = find.byType(CapsuleNavigation);
      final before = tester.getRect(nav);
      expect(find.text('媒体库页面'), findsOneWidget);
      change(() => enabled = true);
      await tester.pumpAndSettle();
      expect(tester.getRect(nav), before);
      final phone = size.shortestSide < 600;
      expect(tester.widget<CapsuleNavigation>(nav).navigationRefraction, phone);
      final body = find.byType(KonataNavigationRefractionScope);
      expect(body, findsOneWidget);
      final pageElement = pageKey.currentContext;
      final navState = tester.state(nav);
      if (phone) {
        final blur = find.descendant(
          of: nav,
          matching: find.byType(KonataAdaptiveBackdropBlur),
        );
        expect(blur, findsOneWidget);
        expect(
          tester.widget<KonataAdaptiveBackdropBlur>(blur).navigationRefraction,
          isTrue,
        );
        expect(
          tester.layers.whereType<BackdropFilterLayer>().any(
            (layer) =>
                layer.backdropKey == backdropKey &&
                layer.filter == KonataTheme.blurFilterCapsule,
          ),
          isTrue,
          reason: '能力不足必须保留原分组高斯模糊',
        );
      } else {
        expect(
          find.descendant(
            of: nav,
            matching: find.byType(KonataAdaptiveBackdropBlur),
          ),
          findsNothing,
        );
      }
      change(() => highContrast = true);
      await tester.pumpAndSettle();
      expect(pageKey.currentContext, same(pageElement));
      expect(tester.state(nav), same(navState));
      expect(tester.getRect(nav), before);
      await tester.tap(find.byKey(const ValueKey('capsule_nav_sources')));
      await tester.pumpAndSettle();
      expect(selected, 1);
      expect(find.text('媒体源页面'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
