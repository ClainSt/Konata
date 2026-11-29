import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_design_system/konata_design_system.dart';

double contrast(Color foreground, Color background) {
  final a = Color.alphaBlend(foreground, background).computeLuminance();
  final b = background.computeLuminance();
  return a > b ? (a + .05) / (b + .05) : (b + .05) / (a + .05);
}

void main() {
  test('桌面透光底色随主题连续插值且保留透明全局画布', () {
    const dark = KonataPalette.dark;
    const light = KonataPalette.light;
    for (final t in [.0, .25, .49, .5, .51, .75, 1.0]) {
      final palette = dark.lerp(light, t);
      expect(
        palette.desktopShellCanvas,
        Color.lerp(dark.desktopShellCanvas, light.desktopShellCanvas, t),
      );
      expect(palette.canvas, Colors.transparent);
      expect(
        palette.copyWith(textPrimary: Colors.red).desktopShellCanvas,
        palette.desktopShellCanvas,
      );
    }
  });

  for (final dark in [false, true]) {
    for (final ambient in [false, true]) {
      testWidgets('桌面复杂背景文字对比：$dark/$ambient', (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        await tester.pumpWidget(
          MaterialApp(
            theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
            home: KonataAdaptiveShell(
              navItems: KonataNavItem.defaults,
              pages: const [
                SizedBox.expand(),
                SizedBox.expand(),
                SizedBox.expand(),
                SizedBox.expand(),
              ],
              selectedIndex: 0,
              onSelectedIndexChanged: (_) {},
              onToggleTheme: () {},
              desktopAmbientBackdropEnabled: ambient,
            ),
          ),
        );
        await tester.pumpAndSettle();
        final context = tester.element(find.byType(KonataTopNavBar));
        final palette = context.palette;
        final canvas = tester
            .widget<Scaffold>(find.byType(Scaffold))
            .backgroundColor!;
        expect(canvas.a, lessThan(1), reason: '必须保留原生材质透光');
        expect(palette.canvas, Colors.transparent, reason: '不改变全局视频挖空与透明路由');
        final glass = find.byKey(const ValueKey('desktop_navigation_glass'));
        expect(glass, findsOneWidget);
        final capsule = tester.widget<KonataGlassCapsule>(glass);
        expect(capsule.alreadySoftBackdrop, isTrue);
        expect(capsule.showBorder, isTrue);
        final material = tester
            .widgetList<DecoratedBox>(
              find.descendant(of: glass, matching: find.byType(DecoratedBox)),
            )
            .map((widget) => widget.decoration)
            .whereType<BoxDecoration>()
            .singleWhere((decoration) => decoration.gradient != null);
        final gradient = material.gradient! as LinearGradient;
        expect(gradient.colors.every((color) => color.a < 1), isTrue);
        expect(material.border, isNotNull);
        expect(
          find.descendant(
            of: glass,
            matching: find.byType(KonataAdaptiveBackdropBlur),
          ),
          findsNothing,
        );
        expect(
          tester.getSize(glass).height,
          lessThanOrEqualTo(KonataTheme.topNavHeight),
        );
        expect(
          find.byType(KonataAmbientShellBackdrop),
          ambient ? findsOneWidget : findsNothing,
        );
        const substrates = [
          Color(0xFF000000),
          Color(0xFFFFFFFF),
          Color(0xFF808080),
          Color(0xFFFF0000),
          Color(0xFF00FF00),
          Color(0xFF0000FF),
          Color(0xFF00FFFF),
          Color(0xFFFF00FF),
          Color(0xFFFFFF00),
        ];
        for (final substrate in substrates) {
          final base = Color.alphaBlend(canvas, substrate);
          final samples = <Color>[base];
          if (ambient) {
            // 三个光晕分别取最大叠加强度，额外覆盖保守的同点叠加边界。
            final glows = dark
                ? [
                    KonataTheme.ambientShellDarkGlowA,
                    KonataTheme.ambientShellDarkGlowB,
                    KonataTheme.ambientShellDarkGlowC,
                  ]
                : [
                    KonataTheme.ambientShellLightGlowA,
                    KonataTheme.ambientShellLightGlowB,
                    KonataTheme.ambientShellLightGlowC,
                  ];
            final alpha = (dark ? .24 : .42) * .62;
            var combined = base;
            for (var i = 0; i < glows.length; i++) {
              final glow = glows[i].withValues(
                alpha: alpha * [1.0, .92, .8][i],
              );
              samples.add(Color.alphaBlend(glow, base));
              combined = Color.alphaBlend(glow, combined);
            }
            samples.add(combined);
          }
          for (final sample in samples) {
            for (final tint in gradient.colors) {
              final glassBackground = Color.alphaBlend(tint, sample);
              final selectionBackground = Color.alphaBlend(
                palette.textPrimary.withValues(alpha: dark ? .13 : .09),
                glassBackground,
              );
              expect(
                contrast(palette.textSecondary, glassBackground),
                greaterThanOrEqualTo(4.5),
              );
              expect(
                contrast(palette.textPrimary, selectionBackground),
                greaterThanOrEqualTo(4.5),
              );
            }
            final card = Color.alphaBlend(palette.surface, sample);
            // 按真实表面层级检查反光端点，滑块必须叠在轨道上计算对比度。
            final controls = [
              (
                base: palette.softFill,
                hovered: false,
                foreground: palette.textMuted,
              ),
              (
                base: palette.secondaryButtonBg,
                hovered: false,
                foreground: palette.textPrimary,
              ),
              (
                base: palette.secondaryButtonHoverBg,
                hovered: true,
                foreground: palette.textPrimary,
              ),
              (
                base: palette.surfaceHover,
                hovered: true,
                foreground: palette.textSecondary,
              ),
            ];
            for (final cardTint in KonataTheme.opticalSheenGradient(
              palette,
              baseColor: palette.surface,
            ).colors) {
              final controlBackdrop = Color.alphaBlend(cardTint, sample);
              for (final control in controls) {
                final sheen = KonataTheme.controlSheenGradient(
                  palette,
                  baseColor: control.base,
                  hovered: control.hovered,
                );
                for (final tint in sheen.colors) {
                  expect(
                    contrast(
                      control.foreground,
                      Color.alphaBlend(tint, controlBackdrop),
                    ),
                    greaterThanOrEqualTo(4.5),
                    reason: '控件底色:${control.base} 背景:$controlBackdrop',
                  );
                }
              }
              final track = KonataTheme.controlSheenGradient(
                palette,
                baseColor: KonataPlaybackTokens.segmentedTrackSurface(palette),
              );
              final thumb = KonataTheme.controlSheenGradient(
                palette,
                baseColor: KonataTheme.segmentedThumbSurface(palette),
              );
              for (final tint in track.colors) {
                final trackBackground = Color.alphaBlend(tint, controlBackdrop);
                expect(
                  contrast(palette.textSecondary, trackBackground),
                  greaterThanOrEqualTo(4.5),
                );
                for (final fill in thumb.colors) {
                  expect(
                    contrast(
                      palette.textPrimary,
                      Color.alphaBlend(fill, trackBackground),
                    ),
                    greaterThanOrEqualTo(4.5),
                  );
                }
              }
            }
            for (final background in [
              sample,
              card,
              Color.alphaBlend(palette.surfaceHover, sample),
              Color.alphaBlend(palette.softFill, card),
              Color.alphaBlend(palette.secondaryButtonBg, card),
              Color.alphaBlend(palette.secondaryButtonHoverBg, sample),
            ]) {
              for (final text in [
                palette.textPrimary,
                palette.textSecondary,
                palette.textMuted,
              ]) {
                expect(
                  contrast(text, background),
                  greaterThanOrEqualTo(4.5),
                  reason:
                      '主题:$dark 光晕:$ambient 底色:$substrate 背景:$background 文字:$text',
                );
              }
            }
          }
        }
        expect(tester.binding.transientCallbackCount, 0);
        expect(tester.takeException(), isNull);
      });
    }
    testWidgets('移动主壳保留原有实底：$dark', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      await tester.pumpWidget(
        MaterialApp(
          theme: dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme(),
          home: KonataAdaptiveShell(
            navItems: KonataNavItem.defaults,
            pages: const [
              SizedBox.expand(),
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
        tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
        dark ? KonataTheme.cinemaObsidian : KonataTheme.themePreviewLightCanvas,
      );
      expect(find.byType(CapsuleNavigation), findsOneWidget);
      expect(find.byType(KonataAmbientShellBackdrop), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
}
