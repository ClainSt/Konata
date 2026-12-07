import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show
        TargetPlatform,
        debugDefaultTargetPlatformOverride,
        debugPrintSynchronously,
        kDebugMode;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets(
    'Windows 顶栏实际背层折射、拖拽控制交互与回退',
    skip: !Platform.isWindows,
    (tester) async {
    final result = <String, Object?>{
      'passed': false,
      'windowsHost': Platform.isWindows,
      'cases': <Object>[],
    };
    final boundaryKey = GlobalKey();
    final headerKey = GlobalKey();
    var selected = 0;
    var dark = true;
    var highContrast = false;
    var refraction = true;
    var dragHits = 0;
    var controlHits = 0;
    var themeToggles = 0;
    var searchQuery = '';
    late StateSetter update;
    final timings = <ui.FrameTiming>[];
    void onTimings(List<ui.FrameTiming> batch) => timings.addAll(batch);
    binding.addTimingsCallback(onTimings);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(1280, 720);
    try {
      expect(Platform.isWindows, isTrue);
      expect(ui.ImageFilter.isShaderFilterSupported, isTrue);
      final program = await ui.FragmentProgram.fromAsset(
        'packages/konata_design_system/shaders/navigation_edge_refraction.frag',
      );
      final shader = program.fragmentShader();
      final shaderType = ui.ImageFilter.shader(shader).runtimeType;
      shader.dispose();
      bool hasShader() => tester.layers.whereType<BackdropFilterLayer>().any(
        (layer) => layer.filter?.runtimeType == shaderType,
      );

      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return RepaintBoundary(
              key: boundaryKey,
              child: MaterialApp(
                theme: dark
                    ? KonataTheme.darkTheme()
                    : KonataTheme.lightTheme(),
                home: MediaQuery(
                  data: MediaQueryData(
                    size: const Size(1280, 720),
                    devicePixelRatio: 1.0,
                    highContrast: highContrast,
                  ),
                  child: KonataAdaptiveShell(
                    navItems: KonataNavItem.defaults,
                    selectedIndex: selected,
                    onSelectedIndexChanged: (i) => setState(() => selected = i),
                    searchQuery: searchQuery,
                    onSearchChanged: (q) => setState(() => searchQuery = q),
                    onToggleTheme: () => setState(() => themeToggles++),
                    navigationRefractionEnabled: refraction,
                    windowDragBackground: GestureDetector(
                      key: const ValueKey('win_topbar_drag_area'),
                      behavior: HitTestBehavior.translucent,
                      onTap: () => dragHits++,
                      child: const SizedBox.expand(),
                    ),
                    trailingWindowControls: KonataGlassCapsule(
                      key: const ValueKey('win_controls_pill'),
                      radius: KonataTheme.radiusPill,
                      showShadow: true,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 3,
                      ),
                      child: GestureDetector(
                        key: const ValueKey('win_controls_btn'),
                        behavior: HitTestBehavior.opaque,
                        onTap: () => controlHits++,
                        child: const SizedBox(
                          width: 32,
                          height: 32,
                          child: Icon(Icons.close_rounded, size: 16),
                        ),
                      ),
                    ),
                    pages: <Widget>[
                      Stack(
                        fit: StackFit.expand,
                        children: <Widget>[
                          const Positioned.fill(
                            child: CustomPaint(
                              painter: _StripePainter(Offset.zero),
                            ),
                          ),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: <Widget>[
                              KeyedSubtree(
                                key: headerKey,
                                child: const KonataPageHeader(title: '全部作品'),
                              ),
                            ],
                          ),
                        ],
                      ),
                      const SizedBox.expand(),
                      const SizedBox.expand(),
                      const SizedBox.expand(),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      );

      Future<void> settle(bool expectShader) async {
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          if (hasShader() == expectShader) break;
        }
        await tester.pumpAndSettle();
        expect(
          hasShader(),
          expectShader,
          reason: 'Windows 顶栏着色器状态与预期不符 ($expectShader)',
        );
      }

      for (final isDark in [true, false]) {
        update(() {
          dark = isDark;
          highContrast = false;
          refraction = true;
          selected = 0;
        });
        await settle(true);

        // 验证至少 3 枚顶栏玻璃胶囊均已挂载且页面标题正确避让顶栏。
        final navCapsule = find.byKey(const ValueKey('top_nav_glass_capsule'));
        final utilCapsule = find.byKey(
          const ValueKey('top_nav_utility_glass_capsule'),
        );
        final winCapsule = find.byKey(const ValueKey('win_controls_pill'));
        expect(navCapsule, findsOneWidget);
        expect(utilCapsule, findsOneWidget);
        expect(winCapsule, findsOneWidget);

        final navRect = tester.getRect(navCapsule);
        final utilRect = tester.getRect(utilCapsule);
        final headerRect = tester.getRect(find.byKey(headerKey));
        expect(
          headerRect.top,
          greaterThanOrEqualTo(0),
        );
        final titleRect = tester.getRect(find.text('全部作品'));
        expect(
          titleRect.top,
          greaterThanOrEqualTo(KonataTheme.topNavHeight),
          reason: '悬浮玻璃顶栏不得遮挡页面标题',
        );

        // 真实 GPU 像素采样：折射开启 vs 关闭时的胶囊边缘像素差异与中心稳定验证。
        Future<Uint8List> snap() async {
          final boundary =
              boundaryKey.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          final img = await boundary.toImage(pixelRatio: 1.0);
          try {
            final bytes = await img.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            );
            return bytes!.buffer.asUint8List();
          } finally {
            img.dispose();
          }
        }

        final onRgba = await snap();
        update(() => highContrast = true);
        await settle(false);
        final fallbackRgba = await snap();
        update(() => highContrast = false);
        await settle(true);

        var edgeDiff = 0;
        for (var y = navRect.top.round(); y < navRect.bottom.round(); y++) {
          for (var x = navRect.left.round(); x < navRect.right.round(); x++) {
            final idx = (y * 1280 + x) * 4;
            final dr = (onRgba[idx] - fallbackRgba[idx]).abs();
            final dg = (onRgba[idx + 1] - fallbackRgba[idx + 1]).abs();
            final db = (onRgba[idx + 2] - fallbackRgba[idx + 2]).abs();
            if (dr + dg + db > 12) edgeDiff++;
          }
        }
        expect(edgeDiff, greaterThan(40), reason: 'Windows 顶栏玻璃边缘必须产生真实像素折射');

        // 空白区拖拽、三键按钮、搜索、主题、切页交互均保持可点。
        final emptyDragPoint = Offset(
          (navRect.right + utilRect.left) * 0.5,
          navRect.center.dy,
        );
        final beforeDrag = dragHits;
        await tester.tapAt(emptyDragPoint);
        await tester.pump();
        expect(dragHits, beforeDrag + 1);

        final beforeCtrl = controlHits;
        await tester.tap(find.byKey(const ValueKey('win_controls_btn')));
        await tester.pump();
        expect(controlHits, beforeCtrl + 1);

        final beforeTheme = themeToggles;
        await tester.tap(find.byTooltip(isDark ? '浅色模式' : '深色模式'));
        await tester.pump();
        expect(themeToggles, beforeTheme + 1);

        await tester.tap(find.byTooltip('搜索媒体库'));
        await settle(true);
        expect(find.byKey(const ValueKey('top_nav_search_text_field')), findsOneWidget);
        await tester.tap(find.byTooltip('清空并收起'));
        await settle(true);

        await tester.tap(find.byKey(const ValueKey('desktop_nav_settings')));
        await settle(true);
        expect(selected, 3);

        (result['cases'] as List<Object>).add({
          'dark': isDark,
          'navRect': [navRect.left, navRect.top, navRect.width, navRect.height],
          'titleTop': titleRect.top,
          'edgeDiffPixels': edgeDiff,
        });
      }

      // 独立高刷动画帧时间探测（不掺杂截图像素回读耗时）：切换页签 + 展开/收起搜索 + 悬停高光扫掠。
      timings.clear();
      final rssBefore = ProcessInfo.currentRss;
      final testGesture = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      await testGesture.addPointer(
        location: tester.getCenter(
          find.byKey(const ValueKey('top_nav_glass_capsule')),
        ),
      );
      await tester.pump();
      final rect = tester.getRect(
        find.byKey(const ValueKey('top_nav_glass_capsule')),
      );
      for (var step = 0; step < 6; step++) {
        await testGesture.moveTo(
          Offset(
            rect.left + rect.width * (0.15 + step * 0.14),
            rect.center.dy,
          ),
        );
        await tester.pump(const Duration(milliseconds: 8));
      }
      await testGesture.removePointer();
      await tester.tap(find.byKey(const ValueKey('desktop_nav_library')));
      for (var f = 0; f < 30; f++) {
        await tester.pump(const Duration(milliseconds: 8));
      }
      await tester.pumpAndSettle();
      final rssAfter = ProcessInfo.currentRss;
      if (timings.isNotEmpty) {
        result.addAll(_summarizeTimings(timings, rssBefore, rssAfter));
      }

      // 补充验证详情/浮层圆角玻璃容器 (KonataGlassPanel + KonataGlassCapsule rounded SDF)
      // 在同一受控域下也可触发真实圆角边缘折射及高对比安全回退。
      update(() {});
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: MediaQuery(
            data: const MediaQueryData(
              size: Size(900, 620),
              devicePixelRatio: 1.0,
            ),
            child: KonataNavigationRefractionScope(
              enabled: true,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  const Positioned.fill(
                    child: CustomPaint(painter: _StripePainter(Offset.zero)),
                  ),
                  Center(
                    child: LayoutBuilder(
                      builder: (context, constraints) => Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          const KonataGlassCapsule(
                            key: ValueKey('probe_detail_capsule'),
                            radius: 24,
                            padding: EdgeInsets.symmetric(
                              horizontal: 18,
                              vertical: 10,
                            ),
                            child: Text('正片 12'),
                          ),
                          const SizedBox(height: 16),
                          KonataGlassPanel(
                            key: const ValueKey('probe_glass_panel'),
                            corners: BorderRadius.circular(18),
                            width: 240,
                            height: 64,
                            child: const Center(child: Text('液态玻璃浮层')),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await settle(true);
      final shaderCount = tester.layers
          .whereType<BackdropFilterLayer>()
          .where((l) => l.filter?.runtimeType == shaderType)
          .length;
      expect(
        shaderCount,
        2,
        reason: 'LayoutBuilder 下详情胶囊与 KonataGlassPanel 均应接入统一圆角 SDF 折射',
      );
      result['unifiedGlassSurfaces'] = shaderCount;
      result['passed'] = true;
    } catch (e) {
      result['error'] = e.toString();
      rethrow;
    } finally {
      binding.removeTimingsCallback(onTimings);
      debugPrintSynchronously('WINDOWS_TOPBAR_OPTICS=${jsonEncode(result)}');
      await tester.pumpWidget(const SizedBox.shrink());
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('实际平板主壳保留工作区避让及低频背景回退', (tester) async {
    final result = <String, Object?>{
      'passed': false,
      'windowsHost': Platform.isWindows,
      'nativeAndroidVerified': Platform.isAndroid,
      'hardwareVerified': Platform.isAndroid,
      'cases': <Object>[],
    };
    final key = GlobalKey();
    var size = const Size(700, 640);
    var highContrast = false;
    var selected = 0;
    var dark = true;
    late StateSetter update;
    if (kDebugMode && !Platform.isAndroid) {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
    }
    final dpr = Platform.isAndroid ? tester.view.devicePixelRatio : 2.0;
    if (!Platform.isAndroid) {
      tester.view.devicePixelRatio = 2;
      tester.view.physicalSize = const Size(1600, 1600);
    }
    try {
      expect(Platform.isWindows || Platform.isAndroid, isTrue);
      expect(ui.ImageFilter.isShaderFilterSupported, isTrue);
      final program = await ui.FragmentProgram.fromAsset(
        'packages/konata_design_system/shaders/navigation_edge_refraction.frag',
      );
      final shader = program.fragmentShader();
      final shaderType = ui.ImageFilter.shader(shader).runtimeType;
      shader.dispose();
      bool hasShader() => tester.layers.whereType<BackdropFilterLayer>().any(
        (layer) => layer.filter?.runtimeType == shaderType,
      );
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return MaterialApp(
              theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
              home: Align(
                alignment: Alignment.topLeft,
                child: SizedBox.fromSize(
                  size: size,
                  child: MediaQuery(
                    data: MediaQueryData(
                      size: size,
                      devicePixelRatio: dpr,
                      highContrast: highContrast,
                    ),
                    child: BackdropGroup(
                      child: KonataAdaptiveShell(
                        navItems: KonataNavItem.defaults,
                        pages: [
                          KeyedSubtree(
                            key: key,
                            child: const SizedBox.expand(),
                          ),
                          const SizedBox.expand(),
                          const SizedBox.expand(),
                          const SizedBox.expand(),
                        ],
                        selectedIndex: selected,
                        onSelectedIndexChanged: (i) =>
                            setState(() => selected = i),
                        onToggleTheme: () {},
                        navigationRefractionEnabled: true,
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      );
      Future<void> settle(bool on) async {
        if (kDebugMode) {
          for (var i = 0; i < 40; i++) {
            await tester.pump(const Duration(milliseconds: 50));
            if (hasShader() == on) break;
          }
          await tester.pumpAndSettle();
          expect(hasShader(), on, reason: '平板光学必须真实生效或明确回退');
        } else {
          for (var i = 0; i < 6; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          await tester.pumpAndSettle();
        }
      }

      await settle(true);
      for (final candidate in [const Size(700, 640), const Size(640, 700)]) {
        for (final themeDark in [true, false]) {
          update(() {
            size = candidate;
            dark = themeDark;
            selected = 0;
          });
          await settle(true);
          final nav = find.byType(CapsuleNavigation);
          final rect = tester.getRect(nav);
          expect(tester.widget<CapsuleNavigation>(nav).vertical, isTrue);
          final page = tester.getRect(find.byKey(key));
          expect(
            rect.right,
            lessThanOrEqualTo(page.left),
            reason: '平板工作区必须继续避让胶囊',
          );
          final before = tester.state(nav);
          final pageElement = key.currentContext;
          update(() => highContrast = true);
          await settle(false);
          if (kDebugMode) {
            expect(
              tester.layers.whereType<BackdropFilterLayer>().any(
                (layer) => layer.filter == KonataTheme.blurFilterCapsule,
              ),
              isFalse,
              reason: '平板低频背景回退不得增加高斯模糊',
            );
          }
          expect(tester.state(nav), same(before));
          expect(key.currentContext, same(pageElement));
          expect(tester.getRect(nav), rect);
          update(() => highContrast = false);
          await settle(true);
          expect(tester.state(nav), same(before));
          await tester.tap(find.byKey(const ValueKey('capsule_nav_sources')));
          await settle(true);
          expect(selected, 1);
          (result['cases'] as List<Object>).add({
            'size': [size.width, size.height],
            'dark': dark,
            'rect': [rect.left, rect.top, rect.width, rect.height],
            'pageLeft': page.left,
            'shaderApplied': true,
            'fallback': true,
          });
          expect(tester.takeException(), isNull);
        }
      }
      result['passed'] = true;
    } catch (e) {
      result['error'] = e.toString();
      rethrow;
    } finally {
      debugPrintSynchronously('TABLET_SHELL=${jsonEncode(result)}');
      await tester.pumpWidget(const SizedBox.shrink());
      if (!Platform.isAndroid) {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
      if (kDebugMode && !Platform.isAndroid) {
        debugDefaultTargetPlatformOverride = null;
      }
    }
  });

  testWidgets('正式手机主壳导航在真实宿主中的背层折射与回退', (tester) async {
    final report = <String, Object?>{
      'actualShell': true,
      'nativeAndroidVerified': Platform.isAndroid,
      'hardwareVerified': Platform.isAndroid,
      'windowsHost': Platform.isWindows,
      'productionDefaultEnabled':
          KonataNavigationRefractionScope.prototypeEnabled,
      'passed': false,
      'cases': <Object>[],
    };
    final captureKey = GlobalKey();
    final shellKey = GlobalKey();
    const navKey = ValueKey('capsule_nav_sources');
    var phase = Offset.zero;
    var enabled = true;
    var hidden = false;
    var highContrast = false;
    var dark = true;
    var size = const Size(360, 600);
    var selected = 1;
    late StateSetter update;
    if (kDebugMode && !Platform.isAndroid) {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
    }
    try {
      expect(Platform.isWindows || Platform.isAndroid, isTrue);
      expect(ui.ImageFilter.isShaderFilterSupported, isTrue);
      final dpr = tester.view.devicePixelRatio;
      report['dpr'] = dpr;
      final program = await ui.FragmentProgram.fromAsset(
        'packages/konata_design_system/shaders/navigation_edge_refraction.frag',
      );
      final probeShader = program.fragmentShader();
      final shaderType = ui.ImageFilter.shader(probeShader).runtimeType;
      probeShader.dispose();
      bool hasShader() => tester.layers.whereType<BackdropFilterLayer>().any(
        (layer) => layer.filter?.runtimeType == shaderType,
      );
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return MaterialApp(
              theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
              home: Align(
                alignment: Alignment.topLeft,
                child: RepaintBoundary(
                  key: captureKey,
                  child: SizedBox.fromSize(
                    size: size,
                    child: MediaQuery(
                      data: MediaQueryData(
                        size: size,
                        devicePixelRatio: dpr,
                        highContrast: highContrast,
                      ),
                      child: BackdropGroup(
                        child: KonataAdaptiveShell(
                          key: shellKey,
                          navItems: KonataNavItem.defaults,
                          pages: List<Widget>.generate(
                            4,
                            (_) => CustomPaint(
                              painter: _StripePainter(phase),
                              child: const SizedBox.expand(),
                            ),
                          ),
                          selectedIndex: selected,
                          onSelectedIndexChanged: (index) =>
                              setState(() => selected = index),
                          onToggleTheme: () {},
                          navigationRefractionEnabled: enabled,
                          navigationHidden: hidden,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      );
      Future<void> settle({bool optical = false}) async {
        if (kDebugMode) {
          for (var i = 0; i < 40; i++) {
            await tester.pump(const Duration(milliseconds: 50));
            if (!optical || hasShader()) break;
          }
          await tester.pumpAndSettle();
          if (optical) {
            expect(hasShader(), isTrue, reason: '真实主壳必须应用运行时着色器，不能静默直通');
          }
        } else {
          for (var i = 0; i < 6; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          await tester.pumpAndSettle();
        }
      }

      Future<_Pixels> capture(Offset value, String mode) async {
        update(() {
          phase = value;
          enabled = mode != 'legacy';
          hidden = mode == 'plain';
          highContrast = mode == 'contrast';
        });
        await settle(optical: mode == 'on');
        if (kDebugMode && mode != 'on') {
          expect(hasShader(), isFalse, reason: '关闭或高对比必须回退');
        }
        final boundary =
            captureKey.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: dpr);
        try {
          final data = await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          expect(data, isNotNull);
          return _Pixels(data!, image.width, image.height, dpr);
        } finally {
          image.dispose();
        }
      }

      await settle(optical: true);
      for (final candidate in [const Size(360, 600), const Size(520, 360)]) {
        for (final themeDark in [true, false]) {
          update(() {
            size = candidate;
            dark = themeDark;
          });
          await settle(optical: true);
          final nav = find.byType(CapsuleNavigation);
          final root = tester.getRect(find.byKey(captureKey));
          final rect = tester.getRect(nav).shift(-root.topLeft);
          expect(rect.center.dx, closeTo(size.width / 2, .01));
          final navState = tester.state(nav);
          final plain = <_Pixels>[], blur = <_Pixels>[], on = <_Pixels>[];
          for (final value in [
            const Offset(.32, .61),
            const Offset(3.07, 2.73),
            const Offset(4.72, 5.81),
            const Offset(6.92, 8.41),
          ]) {
            plain.add(await capture(value, 'plain'));
            blur.add(await capture(value, 'legacy'));
            on.add(await capture(value, 'on'));
          }
          final row = <String, Object?>{
            'size': [size.width, size.height],
            'dark': dark,
            'rect': [rect.left, rect.top, rect.width, rect.height],
            'probes': <Object>[],
          };
          (report['cases'] as List<Object>).add(row);
          final probes = [
            _Probe('左缘', Offset(rect.left + 4.4, rect.center.dy), 0, 1),
            _Probe('右缘', Offset(rect.right - 4.4, rect.center.dy), 0, -1),
            _Probe('上缘', Offset(rect.center.dx, rect.top + 4.4), 1, 1),
            _Probe('下缘', Offset(rect.center.dx, rect.bottom - 4.4), 1, -1),
          ];
          // 实际主题着色降低透光对比，拟合允许实际增益而非把亮度变化当位移。
          for (final probe in probes) {
            final b = _fit(probe, plain, blur), r = _fit(probe, plain, on);
            (row['probes'] as List<Object>).add({
              'name': probe.name,
              'sign': probe.sign,
              'blur': b.toJson(),
              'refraction': r.toJson(),
            });
          }
          // 先记录四边全部结果，再执行断言，保留失败诊断。
          for (final probe in probes) {
            final b = _fit(probe, plain, blur), r = _fit(probe, plain, on);
            expect(r.offVariance, greaterThan(150), reason: probe.name);
            expect(
              r.shift * probe.sign,
              inInclusiveRange(.5, 3.05),
              reason: probe.name,
            );
            expect(r.improvement, greaterThan(.16), reason: probe.name);
            expect(r.loss, lessThan(.48), reason: probe.name);
            expect(r.loss + .08, lessThan(b.loss), reason: probe.name);
          }
          // 高对比回退不能重建页面或丢失导航状态。
          final beforeState = tester.state(nav);
          await capture(phase, 'contrast');
          expect(tester.state(nav), same(beforeState));
          await capture(phase, 'on');
          expect(tester.state(nav), same(beforeState));
          expect(tester.getRect(nav).shift(-root.topLeft), rect);
          expect(navState, isNotNull);
          await tester.tap(find.byKey(const ValueKey('capsule_nav_settings')));
          await settle(optical: true);
          expect(selected, 3);
          await tester.tap(find.byKey(navKey));
          await settle(optical: true);
          expect(selected, 1);
          expect(tester.takeException(), isNull);
        }
      }
      report['passed'] = true;
    } catch (e) {
      report['error'] = e.toString();
      rethrow;
    } finally {
      final merged = Map<String, dynamic>.from(
        binding.reportData ?? const <String, dynamic>{},
      )..['navigationShell'] = report;
      binding.reportData = merged;
      debugPrintSynchronously('NAVIGATION_SHELL=${jsonEncode(report)}');
      await tester.pumpWidget(const SizedBox.shrink());
      if (kDebugMode && !Platform.isAndroid) {
        debugDefaultTargetPlatformOverride = null;
      }
    }
  });

  testWidgets('平板竖向胶囊与统一圆角玻璃真实 GPU 边缘位移及高刷性能', (tester) async {
    final report = <String, Object?>{
      'passed': false,
      'nativeAndroidVerified': Platform.isAndroid,
      'hardwareVerified': Platform.isAndroid,
      'windowsHost': Platform.isWindows,
      'refreshHz': tester.view.display.refreshRate,
      'dpr': tester.view.devicePixelRatio,
      'surfaces': <Object>[],
    };
    final captureKey = GlobalKey();
    final capsuleKey = GlobalKey();
    const detailCapsuleKey = ValueKey('tablet_probe_detail_capsule');
    const glassPanelKey = ValueKey('tablet_probe_glass_panel');
    var phase = Offset.zero;
    var enabled = true;
    var hidden = false;
    var dark = true;
    var selected = 0;
    late StateSetter update;
    final timings = <ui.FrameTiming>[];
    void onTimings(List<ui.FrameTiming> batch) => timings.addAll(batch);
    if (kDebugMode && !Platform.isAndroid) {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
    }
    try {
      expect(Platform.isWindows || Platform.isAndroid, isTrue);
      expect(ui.ImageFilter.isShaderFilterSupported, isTrue);
      final dpr = tester.view.devicePixelRatio;
      final program = await ui.FragmentProgram.fromAsset(
        'packages/konata_design_system/shaders/navigation_edge_refraction.frag',
      );
      final probeShader = program.fragmentShader();
      final shaderType = ui.ImageFilter.shader(probeShader).runtimeType;
      probeShader.dispose();
      bool hasShaderCount(int expected) =>
          tester.layers
              .whereType<BackdropFilterLayer>()
              .where((layer) => layer.filter?.runtimeType == shaderType)
              .length ==
          expected;

      const stageSize = Size(640, 480);
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return MaterialApp(
              theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
              home: DefaultTextStyle(
                style: const TextStyle(
                  fontSize: 14,
                  decoration: TextDecoration.none,
                ),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: RepaintBoundary(
                    key: captureKey,
                    child: SizedBox.fromSize(
                      size: stageSize,
                      child: MediaQuery(
                        data: MediaQueryData(
                          size: stageSize,
                          devicePixelRatio: dpr,
                        ),
                        child: KonataNavigationRefractionScope(
                          enabled: enabled,
                          child: Stack(
                            fit: StackFit.expand,
                            children: <Widget>[
                              Positioned.fill(
                                child: CustomPaint(
                                  painter: _StripePainter(phase),
                                ),
                              ),
                              if (!hidden) ...<Widget>[
                                Positioned(
                                  left: 16,
                                  top: 110,
                                  child: CapsuleNavigation(
                                    key: capsuleKey,
                                    vertical: true,
                                    alreadySoftBackdrop: false,
                                    navigationRefraction: enabled,
                                    items: KonataNavItem.defaults,
                                    selectedIndex: selected,
                                    onSelected: (index) =>
                                        setState(() => selected = index),
                                  ),
                                ),
                                const Positioned(
                                  left: 160,
                                  top: 140,
                                  child: KonataGlassCapsule(
                                    key: detailCapsuleKey,
                                    radius: 24,
                                    padding: EdgeInsets.symmetric(
                                      horizontal: 24,
                                      vertical: 14,
                                    ),
                                    child: Text('正片 12'),
                                  ),
                                ),
                                Positioned(
                                  left: 160,
                                  top: 240,
                                  child: Builder(
                                    builder: (context) => KonataGlassPanel(
                                      key: glassPanelKey,
                                      corners: BorderRadius.circular(18),
                                      surfaceColor:
                                          context.palette.glassOverlay,
                                      width: 240,
                                      height: 84,
                                      child: const Center(
                                        child: Text('统一液态玻璃面板'),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      );

      Future<void> settle({required bool optical}) async {
        if (kDebugMode) {
          for (var i = 0; i < 40; i++) {
            await tester.pump(const Duration(milliseconds: 50));
            if (!optical || hasShaderCount(3)) break;
          }
          await tester.pumpAndSettle();
          if (optical) {
            expect(hasShaderCount(3), isTrue, reason: '竖向胶囊与统一圆角容器均须启用运行时着色器');
          }
        } else {
          for (var i = 0; i < 6; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          await tester.pumpAndSettle();
        }
      }

      Future<_Pixels> capture(Offset value, String mode) async {
        update(() {
          phase = value;
          enabled = mode != 'legacy';
          hidden = mode == 'plain';
        });
        await settle(optical: mode == 'on');
        if (kDebugMode && mode != 'on') {
          expect(hasShaderCount(0), isTrue, reason: '关闭折射时不能残留着色器');
        }
        final boundary =
            captureKey.currentContext!.findRenderObject()!
                as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: dpr);
        try {
          final data = await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          );
          expect(data, isNotNull);
          return _Pixels(data!, image.width, image.height, dpr);
        } finally {
          image.dispose();
        }
      }

      await settle(optical: true);
      final root = tester.getRect(find.byKey(captureKey));
      final targets = <(String, Rect)>[
        ('tabletVerticalCapsule', tester.getRect(find.byKey(capsuleKey)).shift(-root.topLeft)),
        ('unifiedGlassCapsule', tester.getRect(find.byKey(detailCapsuleKey)).shift(-root.topLeft)),
        ('unifiedGlassPanel', tester.getRect(find.byKey(glassPanelKey)).shift(-root.topLeft)),
      ];

      final pendingChecks =
          <({String reason, double offVariance, double signedShift, double improvement, double loss, double blurLoss})>[];
      for (final isDark in [true, false]) {
        update(() => dark = isDark);
        await settle(optical: true);
        final plain = <_Pixels>[], blur = <_Pixels>[], on = <_Pixels>[];
        for (final value in [
          const Offset(.32, .61),
          const Offset(3.07, 2.73),
          const Offset(4.72, 5.81),
          const Offset(6.92, 8.41),
        ]) {
          plain.add(await capture(value, 'plain'));
          blur.add(await capture(value, 'legacy'));
          on.add(await capture(value, 'on'));
        }
        for (final target in targets) {
          final rect = target.$2;
          final probes = [
            _Probe('左缘', Offset(rect.left + 4.4, rect.center.dy), 0, 1),
            _Probe('右缘', Offset(rect.right - 4.4, rect.center.dy), 0, -1),
            _Probe('上缘', Offset(rect.center.dx, rect.top + 4.4), 1, 1),
            _Probe('下缘', Offset(rect.center.dx, rect.bottom - 4.4), 1, -1),
          ];
          final probeRows = <Object>[];
          final surfaceRow = <String, Object?>{
            'surface': target.$1,
            'dark': isDark,
            'rect': [rect.left, rect.top, rect.width, rect.height],
            'probes': probeRows,
          };
          (report['surfaces'] as List<Object>).add(surfaceRow);
          for (final probe in probes) {
            final b = _fit(probe, plain, blur), r = _fit(probe, plain, on);
            probeRows.add({
              'name': probe.name,
              'sign': probe.sign,
              'blur': b.toJson(),
              'refraction': r.toJson(),
            });
            pendingChecks.add((
              reason: '${target.$1}(dark=$isDark):${probe.name}',
              offVariance: r.offVariance,
              signedShift: r.shift * probe.sign,
              improvement: r.improvement,
              loss: r.loss,
              blurLoss: b.loss,
            ));
            debugPrintSynchronously(
              'TABLET_PROBE dark=$isDark surface=${target.$1} edge=${probe.name} shift=${r.shift * probe.sign} loss=${r.loss.toStringAsFixed(3)} zero=${r.zeroLoss.toStringAsFixed(3)} imp=${r.improvement.toStringAsFixed(3)} blurLoss=${b.loss.toStringAsFixed(3)} contrast=${r.contrastRatio.toStringAsFixed(3)}',
            );
          }
        }
      }

      // 独立高刷动画帧时间与内存探测：切换平板主壳页签。
      final nativeSize = tester.view.physicalSize / dpr;
      var shellTab = 0;
      await tester.pumpWidget(
        StatefulBuilder(
          builder: (context, setState) {
            update = setState;
            return MaterialApp(
              theme: KonataTheme.darkTheme(),
              home: SizedBox.fromSize(
                size: nativeSize,
                child: BackdropGroup(
                  child: KonataAdaptiveShell(
                    navItems: KonataNavItem.defaults,
                    pages: const [
                      SizedBox.expand(child: Center(child: Text('tab0'))),
                      SizedBox.expand(child: Center(child: Text('tab1'))),
                      SizedBox.expand(child: Center(child: Text('tab2'))),
                      SizedBox.expand(child: Center(child: Text('tab3'))),
                    ],
                    selectedIndex: shellTab,
                    onSelectedIndexChanged: (i) => setState(() => shellTab = i),
                    onToggleTheme: () {},
                    navigationRefractionEnabled: true,
                  ),
                ),
              ),
            );
          },
        ),
      );
      await tester.pumpAndSettle();
      binding.addTimingsCallback(onTimings);
      final rssBefore = ProcessInfo.currentRss;
      for (final keyName in [
        'capsule_nav_sources',
        'capsule_nav_history',
        'capsule_nav_settings',
        'capsule_nav_library',
      ]) {
        await tester.tap(find.byKey(ValueKey(keyName)));
        for (var f = 0; f < 24; f++) {
          await tester.pump(const Duration(milliseconds: 8));
        }
      }
      await tester.pumpAndSettle();
      final rssAfter = ProcessInfo.currentRss;
      binding.removeTimingsCallback(onTimings);
      if (timings.isNotEmpty) {
        report.addAll(_summarizeTimings(timings, rssBefore, rssAfter));
      }
      report['nativeViewport'] = [nativeSize.width, nativeSize.height];
      debugPrintSynchronously(
        'TABLET_TIMING=${jsonEncode({'refreshHz': report['refreshHz'], 'nativeViewport': report['nativeViewport'], 'pureMotionFrameCount': report['pureMotionFrameCount'], 'pureMotionP95BuildMs': report['pureMotionP95BuildMs'], 'pureMotionP95RasterMs': report['pureMotionP95RasterMs'], 'pureMotionP95TotalMs': report['pureMotionP95TotalMs'], 'rssDeltaMb': report['rssDeltaMb']})}',
      );
      for (final check in pendingChecks) {
        expect(check.offVariance, greaterThan(150), reason: check.reason);
        expect(
          check.signedShift,
          inInclusiveRange(.5, 3.05),
          reason: check.reason,
        );
        expect(check.improvement, greaterThan(.16), reason: check.reason);
        expect(check.loss, lessThan(.48), reason: check.reason);
        expect(check.loss + .08, lessThan(check.blurLoss), reason: check.reason);
      }
      expect(tester.takeException(), isNull);
      report['passed'] = true;
    } catch (e) {
      report['error'] = e.toString();
      rethrow;
    } finally {
      final merged = Map<String, dynamic>.from(
        binding.reportData ?? const <String, dynamic>{},
      )..['tabletOpticsHardware'] = report;
      binding.reportData = merged;
      debugPrintSynchronously('TABLET_OPTICS_HARDWARE=${jsonEncode(report)}');
      await tester.pumpWidget(const SizedBox.shrink());
      if (kDebugMode && !Platform.isAndroid) {
        debugDefaultTargetPlatformOverride = null;
      }
    }
  });

  testWidgets('根级按需折射域覆盖 Overlay 侧边抽屉/菜单与全屏重绘边界下的音频胶囊', (tester) async {
    final program = await ui.FragmentProgram.fromAsset(
      'packages/konata_design_system/shaders/navigation_edge_refraction.frag',
    );
    final probeShader = program.fragmentShader();
    final shaderType = ui.ImageFilter.shader(probeShader).runtimeType;
    probeShader.dispose();
    int shaderCount() => tester.layers
        .whereType<BackdropFilterLayer>()
        .where((layer) => layer.filter?.runtimeType == shaderType)
        .length;

    final domainFinder = find.byWidgetPredicate(
      (w) => w.runtimeType.toString() == '_NavigationOpticsDomain',
    );
    RenderClipRect findDomainBox() =>
        tester.renderObject<RenderClipRect>(domainFinder);

    await tester.pumpWidget(
      MaterialApp(
        theme: KonataTheme.darkTheme(),
        builder: (context, child) => KonataNavigationRefractionScope(
          enabled: true,
          demandActivated: true,
          child: child ?? const SizedBox.shrink(),
        ),
        home: Builder(
          builder: (pageCtx) => Stack(
            fit: StackFit.expand,
            children: <Widget>[
              const CustomPaint(painter: _StripePainter(Offset.zero)),
              // 模拟 AudioAuroraBackdrop 的整屏零偏移 RepaintBoundary。
              RepaintBoundary(
                child: Align(
                  alignment: Alignment.bottomCenter,
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 24),
                    child: KonataGlassCapsule(
                      key: const ValueKey('overlay_probe_capsule'),
                      radius: 28,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 20,
                        vertical: 12,
                      ),
                      child: GestureDetector(
                        onTap: () => showKonataGlassDialog<void>(
                          context: pageCtx,
                          builder: (_) => const KonataGlassDialog(
                            title: '歌词与音频菜单',
                            child: Text('测试弹窗内容'),
                          ),
                        ),
                        child: const Text('音频胶囊'),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(findDomainBox().clipBehavior, Clip.antiAliasWithSaveLayer);
    if (kDebugMode) {
      expect(
        shaderCount(),
        1,
        reason: '整屏 RepaintBoundary 内的音频胶囊应继续命中根级折射域着色器',
      );
    }

    await tester.tap(find.text('音频胶囊'));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 35));
    }
    await tester.pumpAndSettle();
    expect(find.text('歌词与音频菜单'), findsOneWidget);
    if (kDebugMode) {
      expect(
        shaderCount(),
        greaterThanOrEqualTo(2),
        reason: 'rootNavigator 弹出的 KonataGlassDialog 也必须接入液态玻璃着色器',
      );
    }

    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('歌词与音频菜单'), findsNothing);
    if (kDebugMode) {
      expect(shaderCount(), 1);
    }
    expect(tester.takeException(), isNull);
  });
}

Map<String, Object> _summarizeTimings(
  List<ui.FrameTiming> timings,
  int rssBefore,
  int rssAfter,
) {
  final totals = timings.map((t) => t.totalSpan.inMicroseconds / 1000.0).toList()
    ..sort();
  final builds =
      timings.map((t) => t.buildDuration.inMicroseconds / 1000.0).toList()
        ..sort();
  final rasters =
      timings.map((t) => t.rasterDuration.inMicroseconds / 1000.0).toList()
        ..sort();
  return {
    'pureMotionFrameCount': totals.length,
    'pureMotionP95TotalMs':
        totals[(totals.length * 0.95).floor().clamp(0, totals.length - 1)],
    'pureMotionP95BuildMs':
        builds[(builds.length * 0.95).floor().clamp(0, builds.length - 1)],
    'pureMotionP95RasterMs':
        rasters[(rasters.length * 0.95).floor().clamp(0, rasters.length - 1)],
    'rssDeltaMb': (rssAfter - rssBefore) / (1024 * 1024),
  };
}

class _StripePainter extends CustomPainter {
  const _StripePainter(this.phase);
  final Offset phase;

  @override
  void paint(Canvas canvas, Size size) {
    // 两通道编码横纵不对称格线，合成底图不依赖图片或外部纹理。
    final x = Offset(phase.dx, 0);
    final y = Offset(0, phase.dy);
    final rect = Offset.zero & size;
    const stops = [0.0, .12, .29, .51, .70, .86, 1.0];
    canvas.drawRect(
      rect,
      Paint()
        ..shader = ui.Gradient.linear(
          x,
          x + const Offset(8.8, 0),
          [
            for (final r in [43, 222, 51, 177, 86, 215, 43])
              Color.fromARGB(255, r, 0, 21),
          ],
          stops,
          TileMode.repeated,
        ),
    );
    canvas.drawRect(
      rect,
      Paint()
        ..blendMode = BlendMode.plus
        ..shader = ui.Gradient.linear(
          y,
          y + const Offset(0, 10.4),
          [
            for (final g in [58, 212, 82, 197, 45, 143, 58])
              Color.fromARGB(255, 0, g, 0),
          ],
          stops,
          TileMode.repeated,
        ),
    );
  }

  @override
  bool shouldRepaint(covariant _StripePainter oldDelegate) =>
      phase != oldDelegate.phase;
}

class _Pixels {
  const _Pixels(this.bytes, this.width, this.height, this.dpr);
  final ByteData bytes;
  final int width;
  final int height;
  final double dpr;

  double sample(Offset point, int channel) {
    final x = (point.dx * dpr - .5).clamp(0.0, width - 1.0);
    final y = (point.dy * dpr - .5).clamp(0.0, height - 1.0);
    final a = x.floor();
    final b = y.floor();
    final c = math.min(a + 1, width - 1);
    final d = math.min(b + 1, height - 1);
    final dx = x - a;
    final dy = y - b;
    double value(int px, int py) =>
        bytes.getUint8((py * width + px) * 4 + channel).toDouble();
    return (value(a, b) * (1 - dx) + value(c, b) * dx) * (1 - dy) +
        (value(a, d) * (1 - dx) + value(c, d) * dx) * dy;
  }
}

class _Probe {
  const _Probe(this.name, this.at, this.channel, this.sign);
  final String name;
  final Offset at;
  final int channel;
  final int sign;

  Offset _position(double normal, double along) =>
      at + (channel == 0 ? Offset(normal, along) : Offset(along, normal));

  List<double> values(_Pixels source, [double shift = 0]) => [
    for (final normal in [-1.5, -1.0, -.5, 0.0, .5, 1.0, 1.5])
      for (final along in [-2.0, 0.0, 2.0])
        source.sample(_position(normal + shift, along), channel),
  ];
}

class _Fit {
  const _Fit(
    this.shift,
    this.loss,
    this.zeroLoss,
    this.offVariance,
    this.contrastRatio,
  );
  final double shift;
  final double loss;
  final double zeroLoss;
  final double offVariance;
  final double contrastRatio;

  double get improvement => zeroLoss - loss;

  Map<String, Object> toJson() => {
    '采样位移逻辑像素': shift,
    '拟合残差': loss,
    '零位移残差': zeroLoss,
    '残差净改善': improvement,
    '关闭时图案方差': offVariance,
    '对比度比例': contrastRatio,
  };
}

double _mean(List<double> values) =>
    values.fold(0.0, (a, b) => a + b) / values.length;

List<double> _centered(List<double> values) {
  final mean = _mean(values);
  return [for (final value in values) value - mean];
}

double _energy(List<double> values) => values.fold(0.0, (a, b) => a + b * b);

_Fit _fit(_Probe probe, List<_Pixels> off, List<_Pixels> actual) {
  final y = [for (final frame in actual) _centered(probe.values(frame))];
  final yEnergy = y.fold(0.0, (sum, values) => sum + _energy(values));
  final xEnergy = off.fold(
    0.0,
    (sum, frame) => sum + _energy(_centered(probe.values(frame))),
  );
  // 每相位消去均值并允许有限增益误差，单纯提亮不算位移。
  double error(double offset) {
    var loss = 0.0;
    for (var k = 0; k < off.length; k++) {
      final x = _centered(probe.values(off[k], offset));
      var covariance = 0.0;
      for (var j = 0; j < x.length; j++) {
        covariance += x[j] * y[k][j];
      }
      final gain = (covariance / math.max(_energy(x), 1.0)).clamp(.12, 1.50);
      for (var j = 0; j < x.length; j++) {
        final residual = y[k][j] - x[j] * gain;
        loss += residual * residual;
      }
    }
    return loss / math.max(yEnergy, 1.0);
  }

  final zero = error(0);
  var best = zero;
  var shift = 0.0;
  for (var step = -24; step <= 24; step++) {
    final candidate = step / 8;
    final score = error(candidate);
    if (score < best - 1e-9) {
      best = score;
      shift = candidate;
    }
  }
  return _Fit(
    shift,
    best,
    zero,
    xEnergy / (y.length * y.first.length),
    math.sqrt(yEnergy / math.max(xEnergy, 1.0)),
  );
}
