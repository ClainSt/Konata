import 'dart:convert';
import 'dart:io';

import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('Android 真实设置输入法开启、输入、删除、关闭与重开', (tester) async {
    expect(Platform.isAndroid, isTrue);
    const run = String.fromEnvironment('KONATA_SETTINGS_IME_RUN');
    expect(run, matches(RegExp(r'^[0-9a-f]{32}$')));
    final parent = Directory(
      await (await createAndroidStorageRoot()).resolveAppRootPath(),
    );
    expect(
      parent.path,
      contains('com.anime.konata.android_settings_audit.validation'),
    );
    await parent.create(recursive: true);
    final root = await parent.createTemp('konata-settings-ime-');
    final surface = AndroidVideoSurfaceAdapter();
    final route = AndroidAudioRouteAdapter();
    final host = AndroidPlaybackWindowAdapter();
    KonataBootstrapContext? boot;
    final evidence = <String, Object?>{};
    final page = find.byType(SettingsPage);
    final panel = find.byType(SettingsNetworkPanel);
    final network = find.byKey(const ValueKey('settings_category_network'));
    final back = find.byKey(const ValueKey('settings_detail_back'));

    Future<void> until(bool Function() ready, String reason) async {
      final watch = Stopwatch()..start();
      while (!ready() && watch.elapsed < const Duration(seconds: 30)) {
        await tester.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(ready(), isTrue, reason: reason);
    }

    Future<void> frames() async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    double inset() =>
        tester.view.viewInsets.bottom / tester.view.devicePixelRatio;

    Future<void> assertBackKeepsPage(
      Finder editor,
      EditableTextState state,
    ) async {
      final watch = Stopwatch()..start();
      double? stableSince;
      // 系统返回只允许收键盘，不能退出 Activity 或切走当前设置路由。
      await until(() {
        expect(binding.lifecycleState, AppLifecycleState.resumed);
        expect(page, findsOneWidget);
        expect(panel, findsOneWidget);
        expect(editor, findsOneWidget);
        expect(tester.state<EditableTextState>(editor), same(state));
        expect(
          tester
              .widget<AdaptiveSettingsContainer<String>>(
                find.byType(AdaptiveSettingsContainer<String>),
              )
              .selected,
          'network',
        );
        if (inset() != 0) {
          stableSince = null;
          return false;
        }
        final elapsed = watch.elapsedMilliseconds.toDouble();
        stableSince ??= elapsed;
        return elapsed - stableSince! >= 6000;
      }, '返回后设置页面未持续保留或系统键盘未稳定关闭');
    }

    Finder editors() =>
        find.descendant(of: panel, matching: find.byType(EditableText));
    Future<void> focusEditor(Finder editor, {bool switching = false}) async {
      await tester.ensureVisible(editor);
      await frames();
      expect(editor.hitTestable(), findsOneWidget);
      final state = tester.state<EditableTextState>(editor);
      final focus = tester.widget<EditableText>(editor).focusNode;
      await tester.tap(editor);
      await until(() {
        expect(editor, findsOneWidget);
        expect(tester.state<EditableTextState>(editor), same(state));
        expect(tester.widget<EditableText>(editor).focusNode, same(focus));
        return inset() > 0 && focus.hasFocus;
      }, '真实设置输入法未展开或焦点未获得');
      var stable = 0;
      double? previous;
      final transition = Stopwatch()..start();
      int zeroSamples = 0;
      final samples = <Map<String, Object?>>[];
      // 不覆盖真实视口、焦点或输入法，连续采样排除键盘动画中的瞬时状态。
      await until(() {
        if (editor.evaluate().length != 1) {
          fail('系统输入法改变视口后编辑器被销毁');
        }
        expect(tester.state<EditableTextState>(editor), same(state));
        expect(tester.widget<EditableText>(editor).focusNode, same(focus));
        expect(focus.hasFocus, isTrue);
        final current = inset();
        if (switching) {
          samples.add({
            'index': samples.length,
            'elapsed_ms': transition.elapsedMilliseconds,
            'inset_dp': current,
            'focus_retained': focus.hasFocus,
          });
          debugPrint(
            'SETTINGS_IME_SWITCH_SAMPLE=$run/${jsonEncode(samples.last)}',
          );
          if (current <= 0) {
            // 不再次点击；仅观测系统切换输入连接是否自行恢复。
            zeroSamples++;
            stable = 0;
            previous = null;
            expect(
              transition.elapsedMilliseconds,
              lessThan(5000),
              reason: '第二编辑器系统输入法未自行恢复',
            );
            return false;
          }
        } else {
          expect(current, greaterThan(0));
        }
        stable = current == previous ? stable + 1 : 0;
        previous = current;
        return stable >= (switching ? 10 : 5);
      }, '输入法遮挡高度未稳定');
      if (switching) {
        evidence['switch_ime_zero_samples'] = zeroSamples;
        evidence['switch_ime_sample_count'] = samples.length;
        evidence['switch_ime_stable_inset'] = inset();
      }
    }

    try {
      // 原生运行器启动时尚未布局，必须等待实际全屏视口后再识别平台。
      final view = tester.view;
      debugPrint(
        'SETTINGS_IME_VIEW_INITIAL=${view.physicalSize}/${view.devicePixelRatio}/${view.display.size}',
      );
      await until(() {
        final size = view.physicalSize;
        final display = view.display.size;
        return size.shortestSide > 0 &&
            view.devicePixelRatio > 0 &&
            display.shortestSide > 0 &&
            (size.shortestSide - display.shortestSide).abs() <= 1 &&
            (size.longestSide - display.longestSide).abs() <= 1;
      }, '实际全屏视口未建立');
      await frames();
      final physical = view.physicalSize;
      final ratio = view.devicePixelRatio;
      final logical = physical / ratio;
      expect(logical.shortestSide, greaterThan(0));
      debugPrint(
        'SETTINGS_IME_VIEW_SETTLED=$physical/$ratio/${view.display.size}',
      );
      final platform =
          logical.shortestSide >= KonataAdaptiveTokens.tabletBreakpoint
          ? KonataPlatform.androidTablet
          : KonataPlatform.androidPhone;
      boot = await KonataBootstrapContext.initialize(
        platform: platform,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        filePicker: const NoopFilePickerPort(),
        backupFilePort: const NoopBackupFilePort(),
        urlOpener: const NoopUrlOpenerPort(),
        hostWindow: host,
        androidSurfacePort: surface,
        androidAudioRoutePort: route,
        androidAudioFocusPort: AndroidAudioFocusAdapter(),
        androidMediaSessionPort: AndroidMediaSessionAdapter(),
        androidPipPort: AndroidPipAdapter(),
        useInMemoryDatabases: true,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      await tester.pumpWidget(
        KonataBootstrapApp(bootstrap: boot, platformLabel: platform.name),
      );
      await frames();
      await tester.tap(find.byKey(const ValueKey('capsule_nav_settings')));
      await until(() => page.evaluate().length == 1, '真实设置首页未打开');
      await tester.ensureVisible(network);
      await frames();
      await tester.tap(network);
      await until(() => panel.evaluate().length == 1, '刮削与网络面板未打开');
      expect(editors().evaluate().length, greaterThanOrEqualTo(2));
      final editor = editors().first;
      expect(tester.widget<EditableText>(editor).controller.text, isEmpty);
      await focusEditor(editor);
      final state = tester.state<EditableTextState>(editor);
      final focus = tester.widget<EditableText>(editor).focusNode;
      final initialInset = inset();
      // 宿主只在独立包为前台时发送普通系统输入；不使用 tester.enterText 注入编辑值。
      debugPrint('SETTINGS_IME_READY=$run/input');
      await until(
        () =>
            tester.widget<EditableText>(editor).controller.text ==
            'konataaudit',
        '未收到真实系统输入',
      );
      expect(tester.state<EditableTextState>(editor), same(state));
      expect(focus.hasFocus, isTrue);
      expect(inset(), greaterThan(0));
      debugPrint('SETTINGS_IME_READY=$run/delete');
      await until(
        () =>
            tester.widget<EditableText>(editor).controller.text == 'konataaudi',
        '未收到真实系统删除',
      );
      expect(focus.hasFocus, isTrue);
      expect(inset(), greaterThan(0));
      debugPrint('SETTINGS_IME_READY=$run/back');
      await assertBackKeepsPage(editor, state);
      evidence['first_back_page_retained'] = true;
      expect(tester.state<EditableTextState>(editor), same(state));
      expect(tester.widget<EditableText>(editor).controller.text, 'konataaudi');
      await focusEditor(editor);
      expect(tester.state<EditableTextState>(editor), same(state));
      expect(tester.widget<EditableText>(editor).controller.text, 'konataaudi');
      final reopenedInset = inset();
      final second = editors().at(1);
      final secondBefore = tester.widget<EditableText>(second).controller.text;
      await focusEditor(second, switching: true);
      final secondState = tester.state<EditableTextState>(second);
      final secondFocus = tester.widget<EditableText>(second).focusNode;
      expect(secondFocus, isNot(same(focus)));
      expect(focus.hasFocus, isFalse);
      debugPrint('SETTINGS_IME_READY=$run/second-input');
      await until(
        () => tester
            .widget<EditableText>(second)
            .controller
            .text
            .contains('konatasecond'),
        '第二编辑器未收到系统输入',
      );
      expect(
        tester.widget<EditableText>(second).controller.text,
        isNot(secondBefore),
      );
      expect(
        tester.widget<EditableText>(second).controller.text,
        contains('konatasecond'),
      );
      expect(tester.state<EditableTextState>(second), same(secondState));
      expect(secondFocus.hasFocus, isTrue);
      expect(focus.hasFocus, isFalse);
      expect(tester.widget<EditableText>(editor).controller.text, 'konataaudi');
      expect(inset(), greaterThan(0));
      evidence['second_system_input'] = true;
      debugPrint('SETTINGS_IME_READY=$run/second-back');
      await assertBackKeepsPage(second, secondState);
      expect(tester.widget<EditableText>(editor).controller.text, 'konataaudi');
      evidence['second_back_page_retained'] = true;
      if (back.evaluate().isNotEmpty) {
        await tester.tap(back);
        await frames();
        expect(network, findsOneWidget);
        expect(
          tester
              .widget<AdaptiveSettingsContainer<String>>(
                find.byType(AdaptiveSettingsContainer<String>),
              )
              .selected,
          'network',
        );
        await tester.ensureVisible(network);
        await tester.tap(network);
        await until(() => panel.evaluate().length == 1, '返回后无法重开网络设置');
      }
      expect(binding.lifecycleState, AppLifecycleState.resumed);
      expect(page, findsOneWidget);
      expect(panel, findsOneWidget);
      expect(tester.takeException(), isNull);
      evidence.addAll({
        'run': run,
        'platform': platform.name,
        'logical_width': logical.width,
        'logical_height': logical.height,
        'physical_width': physical.width,
        'physical_height': physical.height,
        'device_pixel_ratio': ratio,
        'initial_inset': initialInset,
        'reopened_inset': reopenedInset,
        'system_input': true,
        'system_delete': true,
        'system_back': true,
        'same_editor_after_ime': true,
        'switch_editor': true,
        'clipboard_tested': false,
      });
      binding.reportData = evidence;
      debugPrint('SETTINGS_IME_EVIDENCE=${jsonEncode(evidence)}');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await frames();
      await boot?.dispose();
      if (boot == null) {
        route.dispose();
        await surface.dispose();
      }
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 4)));
}
