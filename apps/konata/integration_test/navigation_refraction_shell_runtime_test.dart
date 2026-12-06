import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show
        TargetPlatform,
        debugDefaultTargetPlatformOverride,
        debugPrintSynchronously;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('实际平板主壳保留工作区避让及低频背景回退', (tester) async {
    final result = <String, Object?>{
      'passed': false,
      'windowsHost': Platform.isWindows,
      'nativeAndroidVerified': false,
      'cases': <Object>[],
    };
    final key = GlobalKey();
    var size = const Size(700, 640);
    var highContrast = false;
    var selected = 0;
    var dark = true;
    late StateSetter update;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(1600, 1600);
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
            return MaterialApp(
              theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
              home: Align(
                alignment: Alignment.topLeft,
                child: SizedBox.fromSize(
                  size: size,
                  child: MediaQuery(
                    data: MediaQueryData(
                      size: size,
                      devicePixelRatio: 2,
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
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          if (hasShader() == on) break;
        }
        await tester.pumpAndSettle();
        expect(hasShader(), on, reason: '平板光学必须真实生效或明确回退');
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
          expect(
            tester.layers.whereType<BackdropFilterLayer>().any(
              (layer) => layer.filter == KonataTheme.blurFilterCapsule,
            ),
            isFalse,
            reason: '平板低频背景回退不得增加高斯模糊',
          );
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
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('正式手机主壳导航在真实宿主中的背层折射与回退', (tester) async {
    final report = <String, Object?>{
      'actualShell': true,
      'nativeAndroidVerified': false,
      'hardwareVerified': false,
      'windowsHost': Platform.isWindows,
      'productionDefaultEnabled': false,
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
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      expect(Platform.isWindows, isTrue);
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
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 50));
          if (!optical || hasShader()) break;
        }
        await tester.pumpAndSettle();
        if (optical) {
          expect(hasShader(), isTrue, reason: '真实主壳必须应用运行时着色器，不能静默直通');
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
        if (mode != 'on') expect(hasShader(), isFalse, reason: '关闭或高对比必须回退');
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
      binding.reportData = {'navigationShell': report};
      debugPrintSynchronously('NAVIGATION_SHELL=${jsonEncode(report)}');
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });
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
