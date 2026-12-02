import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:material_ui/material_ui.dart' show ScrollbarTheme;

const _captureKey = ValueKey('settings_acceptance_capture');

Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _capture(WidgetTester tester, String name) async {
  final root = Platform.environment['KONATA_SETTINGS_CAPTURE'];
  if (root == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_captureKey),
  );
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = (await image.toByteData(format: ImageByteFormat.png))!;
      Directory(root).createSync(recursive: true);
      File('$root/$name.png').writeAsBytesSync(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
    } finally {
      image.dispose();
    }
  });
}

Future<void> _openSettings(
  WidgetTester tester,
  KonataPlatform platform,
  Size size,
  double scale,
  Brightness brightness,
) async {
  final android = platform != KonataPlatform.windows;
  debugDefaultTargetPlatformOverride = android
      ? TargetPlatform.android
      : TargetPlatform.windows;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  tester.platformDispatcher.textScaleFactorTestValue = scale;
  tester.platformDispatcher.platformBrightnessTestValue = brightness;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
  await tester.runAsync(() async {
    final font = FontLoader('KonataNotoCJK')
      ..addFont(
        File(
          'assets/fonts/KonataNotoCJK-VF.ttf',
        ).readAsBytes().then(ByteData.sublistView),
      );
    await font.load();
    final icons = FontLoader('MaterialIcons')
      ..addFont(
        File(
          'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
        ).readAsBytes().then(ByteData.sublistView),
      );
    await icons.load();
  });
  final root = Directory('.dart_tool/settings_acceptance')
    ..createSync(recursive: true);
  final directory = root.createTempSync('case_');
  addTearDown(() => directory.deleteSync(recursive: true));
  final bootstrap = (await tester.runAsync(
    () => KonataBootstrapContext.initialize(
      platform: platform,
      storageRoot: PortableStorageRootService(overrideRootPath: directory.path),
      secureStorage: InMemorySecureStorage(),
      useInMemoryDatabases: true,
      autoStartDetailWarmupAndBackfill: false,
      autoStartOngoingWorksSync: false,
    ),
  ))!;
  addTearDown(() => tester.runAsync(bootstrap.dispose));
  saveAppearancePrefs(
    bootstrap.scopedPrefs,
    HostAppearanceState(
      themeMode: brightness == Brightness.light
          ? ThemeMode.light
          : ThemeMode.dark,
    ),
  );
  await tester.pumpWidget(
    RepaintBoundary(
      key: _captureKey,
      child: KonataBootstrapApp(
        bootstrap: bootstrap,
        platformLabel: android ? 'Android' : 'Windows',
      ),
    ),
  );
  await _frames(tester);
  await tester.tap(
    find.byKey(ValueKey('${android ? 'capsule' : 'desktop'}_nav_settings')),
  );
  await _frames(tester);
  expect(find.byType(SettingsPage), findsOneWidget);
  expect(
    tester.element(find.byType(SettingsPage)).palette.isDark,
    brightness == Brightness.dark,
  );
}

Finder _category(String id) => find.byKey(ValueKey('settings_category_$id'));

AdaptiveSettingsContainer<String> _container(WidgetTester tester) =>
    tester.widget<AdaptiveSettingsContainer<String>>(
      find.byType(AdaptiveSettingsContainer<String>),
    );

Future<void> _select(WidgetTester tester, String id) async {
  final row = _category(id);
  await tester.ensureVisible(row);
  await _frames(tester);
  final rect = tester.getRect(row);
  await tester.tapAt(Offset(rect.right - 5, rect.center.dy));
  await _frames(tester);
}

bool _categoryHasKeyboardFocus(WidgetTester tester, String id) {
  final element = tester.element(_category(id));
  var found = false;
  FocusManager.instance.primaryFocus?.context?.visitAncestorElements((
    ancestor,
  ) {
    if (identical(ancestor, element)) {
      found = true;
      return false;
    }
    return true;
  });
  return found;
}

void main() {
  testWidgets('真实设置桌面分类可由键盘聚焦激活，缩放往返保留选中项', (tester) async {
    await _openSettings(
      tester,
      KonataPlatform.windows,
      const Size(1440, 900),
      1,
      Brightness.dark,
    );
    for (
      var i = 0;
      i < 60 && !_categoryHasKeyboardFocus(tester, 'network');
      i++
    ) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
    }
    expect(_categoryHasKeyboardFocus(tester, 'network'), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _frames(tester);
    expect(_container(tester).selected, 'network');
    expect(find.byType(SettingsNetworkPanel), findsOneWidget);
    for (final (width, scale, columns) in const [
      (579.0, 1.0, false),
      (581.0, 1.0, true),
      (939.0, 2.0, false),
      (941.0, 2.0, true),
      (1440.0, 2.0, true),
    ]) {
      tester.view.physicalSize = Size(width, 900);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      await _frames(tester);
      expect(_container(tester).selected, 'network');
      expect(
        find.byType(SettingsNetworkPanel),
        columns ? findsOneWidget : findsNothing,
      );
      final row = _category('network');
      final tile = tester.widget<KonataListTile>(row);
      expect(tile.trailing == null, columns);
      final title = find.descendant(of: row, matching: find.text('刮削与网络'));
      expect(
        tester.renderObject<RenderParagraph>(title).didExceedMaxLines,
        isFalse,
      );
      if (!columns) {
        await _select(tester, 'network');
        expect(
          find.byKey(const ValueKey('settings_detail_back')),
          findsOneWidget,
        );
        expect(find.byType(SettingsNetworkPanel), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('settings_detail_back')));
        await _frames(tester);
        expect(_container(tester).selected, 'network');
        expect(_categoryHasKeyboardFocus(tester, 'network'), isTrue);
      }
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester);
  });

  testWidgets('真实手机窄窗进入网络设置，模拟键盘收放及返回保留输入与分类', (tester) async {
    await _openSettings(
      tester,
      KonataPlatform.androidPhone,
      const Size(390, 780),
      2,
      Brightness.light,
    );
    await _select(tester, 'network');
    final panel = find.byType(SettingsNetworkPanel);
    expect(panel, findsOneWidget);
    expect(find.byKey(const ValueKey('capsule_nav_settings')), findsNothing);
    final editor = find
        .descendant(of: panel, matching: find.byType(EditableText))
        .first;
    await tester.ensureVisible(editor);
    await tester.tap(editor);
    await _frames(tester);
    final state = tester.state<EditableTextState>(editor);
    final focus = tester.widget<EditableText>(editor).focusNode;
    expect(focus.hasFocus, isTrue);
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await _frames(tester);
    expect(tester.state<EditableTextState>(editor), same(state));
    expect(focus.hasFocus, isTrue);
    await tester.enterText(editor, 'konata-widget-test');
    expect(
      tester.widget<EditableText>(editor).controller.text,
      'konata-widget-test',
    );
    tester.view.resetViewInsets();
    await _frames(tester);
    expect(tester.state<EditableTextState>(editor), same(state));
    expect(focus.hasFocus, isTrue);
    focus.unfocus();
    await _frames(tester);
    await tester.tap(find.byKey(const ValueKey('settings_detail_back')));
    await _frames(tester);
    expect(_container(tester).selected, 'network');
    expect(find.byKey(const ValueKey('capsule_nav_settings')), findsOneWidget);
    await _select(tester, 'network');
    expect(find.byType(SettingsNetworkPanel), findsOneWidget);
    final help = find.text('如何获取TMDB API');
    await tester.ensureVisible(help);
    await tester.tap(help);
    await _frames(tester);
    expect(find.text('如何获取 TMDB API 密钥'), findsOneWidget);
    final authorization = find.textContaining('两种凭证任意复制一种');
    expect(authorization, findsOneWidget);
    await tester.ensureVisible(authorization);
    await _frames(tester);
    expect(
      tester.renderObject<RenderParagraph>(authorization).didExceedMaxLines,
      isFalse,
    );
    await _capture(tester, 'phone-portrait-2x-light-tmdb-help');
    await tester.tap(find.text('我知道了'));
    await _frames(tester);
    expect(find.text('如何获取 TMDB API 密钥'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester);
  });

  testWidgets('真实关于面板保留默认列表字号与完整 TMDB 授权说明', (tester) async {
    await _openSettings(
      tester,
      KonataPlatform.androidPhone,
      const Size(390, 780),
      2,
      Brightness.light,
    );
    await _select(tester, 'about');
    final tile = find.byKey(const ValueKey('settings_about_tmdb_tile'));
    expect(tile, findsOneWidget);
    await tester.ensureVisible(tile);
    await _frames(tester);
    final title = find.descendant(of: tile, matching: find.text('TMDB'));
    expect(
      tester.widget<Text>(title).style?.fontSize,
      KonataTheme.fontSizeSubtitle,
    );
    final disclaimer = find.descendant(
      of: tile,
      matching: find.textContaining('This product uses the TMDB API'),
    );
    expect(disclaimer, findsOneWidget);
    await _capture(tester, 'phone-portrait-2x-light-about');
    expect(
      tester.renderObject<RenderParagraph>(disclaimer).didExceedMaxLines,
      isFalse,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await _frames(tester);
  });

  for (final (platform, size, scale, brightness, name, columns) in const [
    (
      KonataPlatform.androidPhone,
      Size(375.4, 834.5),
      1.0,
      Brightness.light,
      'phone-actual-portrait-light',
      false,
    ),
    (
      KonataPlatform.androidTablet,
      Size(812.8, 1219.2),
      1.0,
      Brightness.light,
      'tablet-actual-portrait-light',
      true,
    ),
    (
      KonataPlatform.androidTablet,
      Size(1219.2, 812.8),
      1.0,
      Brightness.dark,
      'tablet-actual-landscape-dark',
      true,
    ),
    (
      KonataPlatform.windows,
      Size(1440, 900),
      1.0,
      Brightness.dark,
      'windows-wide-1x-dark',
      true,
    ),
    (
      KonataPlatform.windows,
      Size(1050, 900),
      2.0,
      Brightness.light,
      'windows-wide-2x-light',
      true,
    ),
    (
      KonataPlatform.windows,
      Size(570, 780),
      1.0,
      Brightness.light,
      'windows-narrow-1x-light',
      false,
    ),
    (
      KonataPlatform.androidPhone,
      Size(390, 780),
      2.0,
      Brightness.dark,
      'phone-portrait-2x-dark',
      false,
    ),
    (
      KonataPlatform.androidPhone,
      Size(780, 390),
      1.0,
      Brightness.light,
      'phone-landscape-1x-light',
      false,
    ),
    (
      KonataPlatform.androidTablet,
      Size(800, 1280),
      2.0,
      Brightness.light,
      'tablet-portrait-2x-light',
      false,
    ),
    (
      KonataPlatform.androidTablet,
      Size(1280, 800),
      2.0,
      Brightness.dark,
      'tablet-landscape-2x-dark',
      true,
    ),
  ]) {
    testWidgets('真实设置首页分类与详情几何 $name', (tester) async {
      await _openSettings(tester, platform, size, scale, brightness);
      final container = _container(tester);
      final longest = container.categories.reduce(
        (a, b) => a.title.length >= b.title.length ? a : b,
      );
      final target = _category(longest.value);
      await tester.ensureVisible(target);
      await _frames(tester);
      final title = find.descendant(
        of: target,
        matching: find.text(longest.title),
      );
      final row = tester.getRect(target);
      final titleWidget = tester.widget<Text>(title);
      final paragraph = tester.renderObject<RenderParagraph>(title);
      final netWidth = tester
          .getSize(find.byType(AdaptiveSettingsContainer<String>))
          .width;
      final rail = tester.widget<KonataListTile>(target);
      expect(rail.trailing == null, columns, reason: '夹具预期设置布局：$name');
      final back = find.byKey(const ValueKey('settings_detail_back'));
      expect(back, findsNothing);
      final clipped = paragraph.didExceedMaxLines;
      await _capture(tester, '$name-home');
      for (final category in container.categories) {
        final item = _category(category.value);
        await tester.ensureVisible(item);
        await _frames(tester);
        final text = find.descendant(
          of: item,
          matching: find.text(category.title),
        );
        final rect = tester.getRect(item);
        final textRect = tester.getRect(text);
        expect(rect.height, greaterThanOrEqualTo(48));
        expect(
          tester.renderObject<RenderParagraph>(text).didExceedMaxLines,
          isFalse,
        );
        final icons = find.descendant(of: item, matching: find.byType(Icon));
        for (var i = 0; i < icons.evaluate().length; i++) {
          expect(textRect.overlaps(tester.getRect(icons.at(i))), isFalse);
        }
      }
      await _select(tester, longest.value);
      final selectedPanel = find.byWidgetPredicate(
        (widget) =>
            widget is KeyedSubtree &&
            widget.key == ValueKey<String>(longest.value),
      );
      expect(selectedPanel, findsOneWidget);
      expect(target, columns ? findsOneWidget : findsNothing);
      expect(back, columns ? findsNothing : findsOneWidget);
      if (!columns) {
        await tester.tap(back);
        await _frames(tester);
        expect(target, findsOneWidget);
      }
      expect(_container(tester).selected, longest.value);
      await _select(tester, 'network');
      final panel = find.byType(SettingsNetworkPanel);
      expect(panel, findsOneWidget);
      final panelWidth = tester.getSize(panel).width;
      final outer = find
          .ancestor(of: panel, matching: find.byType(KonataDraggableScrollbar))
          .first;
      final outerWidth = tester.getSize(outer).width;
      final outerContext = tester.element(outer);
      final gutter =
          KonataTheme.scrollbarMaxThickness +
          KonataTheme.scrollbarContentGap +
          (ScrollbarTheme.of(outerContext).crossAxisMargin ?? 0.0) +
          MediaQuery.paddingOf(outerContext).right;
      final inset = gutter > KonataAdaptiveTokens.horizontalInset
          ? gutter
          : KonataAdaptiveTokens.horizontalInset;
      expect(
        panelWidth,
        closeTo(outerWidth - 2 * inset, 0.01),
        reason: '业务面板扣除对称滚动轨道留白',
      );
      expect(_category('network'), columns ? findsOneWidget : findsNothing);
      expect(back, columns ? findsNothing : findsOneWidget);
      await _capture(tester, '$name-network');
      debugPrint(
        '设置几何 样本=$name 净宽=$netWidth 分类=${longest.title} 行=${row.width}×${row.height} 字号=${titleWidget.style?.fontSize} 右栏=$outerWidth 业务面板=$panelWidth 留白=$inset 双栏=$columns 截断=$clipped',
      );
      expect(row.height, greaterThanOrEqualTo(48));
      expect(clipped, isFalse);
      expect(
        titleWidget.style?.fontSize,
        closeTo(KonataTypography.forSpace(size).categoryTitle, 0.001),
      );
      expect(tester.takeException(), isNull);
      if (!columns) {
        await tester.tap(back);
        await _frames(tester);
        expect(_category('network'), findsOneWidget);
      } else {
        final minimumReservedWidth = 360 * scale.clamp(1.0, 2.0);
        expect(outerWidth, greaterThanOrEqualTo(minimumReservedWidth));
        expect(
          panelWidth,
          greaterThanOrEqualTo(minimumReservedWidth - 2 * inset),
        );
        expect(
          tester.getRect(_category('network')).right,
          lessThanOrEqualTo(tester.getRect(outer).left),
        );
      }
      expect(_container(tester).selected, 'network');
      await tester.pumpWidget(const SizedBox.shrink());
      await _frames(tester);
    });
  }
}
