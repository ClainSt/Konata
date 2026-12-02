import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

const _boundary = ValueKey('native_settings_capture');

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('真实 Windows 设置首页在正常窗口最小尺寸与宽窗往返可用', (tester) async {
    expect(Platform.isWindows, isTrue);
    const outputPath = String.fromEnvironment('KONATA_SETTINGS_NATIVE_CAPTURE');
    expect(outputPath, isNotEmpty);
    final output = Directory(outputPath);
    expect(output.existsSync(), isTrue);
    expect(output.listSync(), isEmpty);
    final root = await File(
      Platform.resolvedExecutable,
    ).parent.createTemp('konata-native-settings-');
    final host = WindowsPlaybackWindowAdapter();
    final bridge = WindowsD3d11VideoBridge();
    KonataBootstrapContext? bootstrap;
    final evidence = <String, Object?>{};
    final page = find.byType(SettingsPage);
    Finder category(String id) => find.byKey(ValueKey('settings_category_$id'));
    final panel = find.byType(SettingsNetworkPanel);
    final back = find.byKey(const ValueKey('settings_detail_back'));
    AdaptiveSettingsContainer<String> container() =>
        tester.widget(find.byType(AdaptiveSettingsContainer<String>));
    Size viewSize() => tester.view.physicalSize / tester.view.devicePixelRatio;
    Future<void> frames() async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> until(bool Function() ready, String reason) async {
      final watch = Stopwatch()..start();
      while (!ready() && watch.elapsed < const Duration(seconds: 15)) {
        await tester.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(ready(), isTrue, reason: reason);
    }

    Future<void> capture(String name) async {
      await frames();
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(_boundary),
      );
      final image = await boundary.toImage(
        pixelRatio: tester.view.devicePixelRatio,
      );
      try {
        final data = (await image.toByteData(format: ImageByteFormat.png))!;
        final file = File('${output.path}/$name.png');
        expect(file.existsSync(), isFalse);
        await file.writeAsBytes(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
          flush: true,
        );
        expect(image.width, closeTo(tester.view.physicalSize.width, 2));
        expect(image.height, closeTo(tester.view.physicalSize.height, 2));
      } finally {
        image.dispose();
      }
    }

    Future<void> select(String id) async {
      final row = category(id);
      await tester.ensureVisible(row);
      await frames();
      expect(row.hitTestable(), findsOneWidget);
      final rect = tester.getRect(row);
      await tester.tapAt(Offset(rect.right - 5, rect.center.dy));
      await frames();
    }

    try {
      await acrylic.Window.initialize();
      final win =
          wm.WindowManager.instance.getCurrent() ??
          (throw StateError('原生窗口未就绪'));
      win.isFullScreen = false;
      if (win.isMaximized) win.unmaximize();
      win.titleBarStyle = wm.TitleBarStyle.hidden;
      win.isWindowControlButtonsVisible = false;
      const minimum = KonataPlaybackTokens.desktopNormalWindowMinSize;
      win.minimumSize = wm.SizeToNative(minimum).toNative();
      win.setSize(wm.SizeToNative(const Size(1280, 800)).toNative(), false);
      win.center();
      win.show();
      bootstrap = await KonataBootstrapContext.initialize(
        platform: KonataPlatform.windows,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        filePicker: const NoopFilePickerPort(),
        backupFilePort: const NoopBackupFilePort(),
        urlOpener: const NoopUrlOpenerPort(),
        hostWindow: host,
        desktopSurfaceBridge: bridge,
        desktopProfileDelegate: createWindowsMpvProfileDelegate(),
        legacyCodePageDecoder: windowsLegacyCodePageDecoder,
        useInMemoryDatabases: true,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      saveAppearancePrefs(
        bootstrap.scopedPrefs,
        const HostAppearanceState(themeMode: ThemeMode.dark),
      );
      await tester.pumpWidget(
        RepaintBoundary(
          key: _boundary,
          child: KonataBootstrapApp(
            bootstrap: bootstrap,
            platformLabel: 'Windows',
          ),
        ),
      );
      await frames();
      await tester.tap(find.byKey(const ValueKey('desktop_nav_settings')));
      await until(() => page.evaluate().length == 1, '真实设置首页未打开');
      final providers = ProviderScope.containerOf(
        tester.element(page),
        listen: false,
      );
      final settings = providers.read(settingsControllerProvider);
      await select('network');
      expect(container().selected, 'network');
      expect(panel, findsOneWidget);
      final initial = viewSize();
      expect(initial.width, greaterThanOrEqualTo(1200));

      final nativeFontScale = tester.platformDispatcher.textScaleFactor;
      final nativeScaler = MediaQueryData.fromView(tester.view).textScaler;
      final scale = nativeScaler.scale(14) / 14;
      for (final (name, requested, theme) in [
        ('wide-dark', const Size(1280, 800), ThemeMode.dark),
        ('wide-light', const Size(1280, 800), ThemeMode.light),
        ('minimum-light', minimum, ThemeMode.light),
        ('restored-wide-dark', const Size(1280, 800), ThemeMode.dark),
      ]) {
        // 只调整真实宿主窗口，系统字体不作进程覆盖。
        settings.setThemeMode(theme);
        win.setSize(wm.SizeToNative(requested).toNative(), false);
        await until(() {
          final actual = viewSize();
          return (actual.width - requested.width).abs() < 40 &&
              (actual.height - requested.height).abs() < 40;
        }, '原生窗口未达到预期尺寸：$name');
        await frames();
        final viewport = viewSize();
        final scaler = MediaQuery.textScalerOf(tester.element(page));
        for (final size in [10.0, 14.0, 26.0]) {
          expect(scaler.scale(size), closeTo(nativeScaler.scale(size), .01));
        }
        expect(tester.platformDispatcher.textScaleFactor, nativeFontScale);
        // 原生最小尺寸约束作用于窗口外框，客户区需单独测量。
        final outer = wm.NativeSizeToSize(win.size).toSize();
        final configuredMinimum = wm.NativeSizeToSize(win.minimumSize).toSize();
        expect(configuredMinimum, minimum);
        expect(outer.width, closeTo(requested.width, 2));
        expect(outer.height, closeTo(requested.height, 2));
        expect(outer.width, greaterThanOrEqualTo(minimum.width - 2));
        expect(outer.height, greaterThanOrEqualTo(minimum.height - 2));
        expect(viewport.width, lessThanOrEqualTo(outer.width + 2));
        expect(viewport.height, lessThanOrEqualTo(outer.height + 2));
        expect(container().selected, 'network');
        final net = tester
            .getSize(find.byType(AdaptiveSettingsContainer<String>))
            .width;
        final categories = container().categories;
        final longest = categories.reduce(
          (a, b) => a.title.length >= b.title.length ? a : b,
        );
        final row = category(longest.value);
        await tester.ensureVisible(row);
        await frames();
        final title = find.descendant(
          of: row,
          matching: find.text(longest.title),
        );
        expect(
          tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
          isFalse,
        );
        expect(tester.getSize(row).height, greaterThanOrEqualTo(48));
        final columns = tester.widget<KonataListTile>(row).trailing == null;
        if (scale <= 1 && net >= 580 && viewport.height >= 500) {
          expect(columns, isTrue);
        }
        if (requested != minimum && scale <= 2) expect(columns, isTrue);
        if (columns) {
          expect(panel, findsOneWidget);
          expect(
            tester.getRect(row).right,
            lessThanOrEqualTo(tester.getRect(panel).left),
          );
          final scrollbar = find
              .ancestor(
                of: panel,
                matching: find.byType(KonataDraggableScrollbar),
              )
              .first;
          expect(
            tester.getSize(scrollbar).width,
            greaterThanOrEqualTo(360 * scale.clamp(1.0, 2.0)),
          );
        } else {
          expect(panel, findsNothing);
          await select('network');
          expect(panel, findsOneWidget);
          expect(back, findsOneWidget);
          await tester.tap(back);
          await frames();
          expect(container().selected, 'network');
          await tester.ensureVisible(row);
          await frames();
        }
        await capture(name);
        if (!columns) {
          await select('network');
          expect(panel, findsOneWidget);
        }
        final cardResults = <Map<String, Object?>>[];
        for (final (cardTitle, action) in [
          ('TMDB API 密钥', '如何获取TMDB API'),
          ('TMDB 服务', '恢复默认'),
          ('Bangumi 服务', '恢复默认'),
          ('Fanart.tv 透明徽标', '获取个人 Key'),
        ]) {
          final text = find.descendant(
            of: panel,
            matching: find.text(cardTitle),
          );
          await tester.ensureVisible(text);
          await frames();
          expect(text, findsOneWidget);
          final paragraph = tester.renderObject<RenderParagraph>(text);
          expect(paragraph.didExceedMaxLines, isFalse);
          for (var i = 0; i < cardTitle.length; i++) {
            expect(
              paragraph.getBoxesForSelection(
                TextSelection(baseOffset: i, extentOffset: i + 1),
              ),
              isNotEmpty,
            );
          }
          final card = find
              .ancestor(of: text, matching: find.byType(KonataSurfaceCard))
              .first;
          final button = find.descendant(of: card, matching: find.text(action));
          expect(button, findsOneWidget);
          await tester.ensureVisible(button);
          await frames();
          expect(button.hitTestable(), findsOneWidget);
          expect(
            tester.getRect(text).overlaps(tester.getRect(button)),
            isFalse,
          );
          final fontSize = tester.widget<Text>(text).style!.fontSize!;
          expect(fontSize, inInclusiveRange(16.5, 18.0));
          cardResults.add({
            'title': cardTitle,
            'font_size': fontSize,
            'complete': true,
          });
          expect(tester.takeException(), isNull);
          if (cardTitle == 'TMDB API 密钥' || cardTitle == 'Fanart.tv 透明徽标') {
            final section = cardTitle.startsWith('TMDB')
                ? 'credential'
                : 'fanart';
            await capture('$name-$section');
          }
        }
        if (!columns) {
          await tester.tap(back);
          await frames();
        }
        evidence[name] = {
          'network_cards': cardResults,
          'physical_width': tester.view.physicalSize.width,
          'physical_height': tester.view.physicalSize.height,
          'device_pixel_ratio': tester.view.devicePixelRatio,
          'outer_width': outer.width,
          'outer_height': outer.height,
          'minimum_width': configuredMinimum.width,
          'minimum_height': configuredMinimum.height,
          'logical_width': viewport.width,
          'logical_height': viewport.height,
          'net_width': net,
          'system_font_scale': nativeFontScale,
          'effective_body_14': scaler.scale(14),
          'category_font_size': tester.widget<Text>(title).style?.fontSize,
          'columns': columns,
          'longest_category': longest.title,
          'selected': container().selected,
          'category_truncated': false,
        };
        expect(tester.takeException(), isNull);
      }
      expect(panel, findsOneWidget);
      expect(container().selected, 'network');
      evidence['native_window_resize'] = true;
      evidence['minimum_unchanged'] = true;
      evidence['font_scale_is_local_override'] = false;
      evidence['system_font_scale'] = nativeFontScale;
      await File(
        '${output.path}/settings-evidence.json',
      ).writeAsString(jsonEncode(evidence), flush: true);
      binding.reportData = evidence;
      debugPrint('WINDOWS_SETTINGS_NATIVE_EVIDENCE=${jsonEncode(evidence)}');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await frames();
      await bootstrap?.dispose();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
