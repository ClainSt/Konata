import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:feature_history/feature_history.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

const _captureKey = ValueKey('native_history_capture');
const _title = '动画收藏作品长名称完整显示与响应式播放记录第一季特别篇剧场版纪念合集';
const _otherTitle = '同日另一部动画作品及播放进度';
const _androidPackage = 'com.anime.konata.android_history_audit.validation';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('真实宿主播放记录排版与交互', (tester) async {
    final windows = Platform.isWindows;
    expect(windows || Platform.isAndroid, isTrue);
    const run = String.fromEnvironment('KONATA_HISTORY_RUN');
    const outputPath = String.fromEnvironment('KONATA_HISTORY_CAPTURE');
    final parent = windows
        ? File(Platform.resolvedExecutable).parent
        : Directory(
            await (await createAndroidStorageRoot()).resolveAppRootPath(),
          );
    if (windows) {
      expect(outputPath, isNotEmpty);
      expect(Directory(outputPath).listSync(), isEmpty);
    } else {
      expect(run, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(parent.path, contains(_androidPackage));
    }
    await parent.create(recursive: true);
    final root = await parent.createTemp('konata-history-');
    KonataBootstrapContext? boot;
    final records = <Map<String, Object?>>[];

    final view = tester.view;
    Size logicalSize() => view.physicalSize / view.devicePixelRatio;

    Future<void> frames() async {
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> until(bool Function() ready, String reason) async {
      final watch = Stopwatch()..start();
      while (!ready() && watch.elapsed < const Duration(seconds: 40)) {
        await tester.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(ready(), isTrue, reason: reason);
    }

    Future<void> tap(Finder finder) async {
      await until(() => finder.evaluate().length == 1, '控件未出现：$finder');
      await tester.ensureVisible(finder);
      await frames();
      expect(finder.hitTestable(), findsOneWidget);
      await tester.tap(finder.hitTestable());
      await frames();
    }

    Map<String, double> geometry(Finder finder) {
      final rect = tester.getRect(finder);
      return {'x': rect.left, 'y': rect.top, 'w': rect.width, 'h': rect.height};
    }

    void assertFullText(Finder finder, String label) {
      expect(finder, findsOneWidget);
      final paragraph = tester.renderObject<RenderParagraph>(finder);
      expect(paragraph.didExceedMaxLines, isFalse, reason: label);
      for (var i = 0; i < label.length; i++) {
        expect(
          paragraph.getBoxesForSelection(
            TextSelection(baseOffset: i, extentOffset: i + 1),
          ),
          isNotEmpty,
          reason: label,
        );
      }
    }

    Future<void> capture(String stage) async {
      await frames();
      if (windows) {
        final boundary = tester.renderObject<RenderRepaintBoundary>(
          find.byKey(_captureKey),
        );
        final image = await boundary.toImage(pixelRatio: view.devicePixelRatio);
        try {
          final data = (await image.toByteData(format: ImageByteFormat.png))!;
          final target = File('$outputPath/$stage.png');
          expect(target.existsSync(), isFalse);
          await target.writeAsBytes(
            data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
          );
          expect(image.width, closeTo(view.physicalSize.width, 2));
          expect(image.height, closeTo(view.physicalSize.height, 2));
        } finally {
          image.dispose();
        }
      } else {
        final ack = File(
          '/data/user/0/$_androidPackage/files/konata-history-$run-$stage.ack',
        );
        expect(ack.existsSync(), isFalse);
        debugPrint(
          'HISTORY_CAPTURE=$run/$stage/${view.physicalSize.width.toInt()}x${view.physicalSize.height.toInt()}',
        );
        await until(ack.existsSync, '未收到真实物理截图确认');
        await ack.delete();
      }
    }

    try {
      if (windows) {
        await acrylic.Window.initialize();
        final window = wm.WindowManager.instance.getCurrent()!;
        window.isFullScreen = false;
        if (window.isMaximized) window.unmaximize();
        window.titleBarStyle = wm.TitleBarStyle.hidden;
        const minimum = KonataPlaybackTokens.desktopNormalWindowMinSize;
        window.minimumSize = wm.SizeToNative(minimum).toNative();
        window.setSize(wm.SizeToNative(minimum).toNative(), false);
        window.center();
        window.show();
      }
      await until(
        () =>
            view.physicalSize.shortestSide > 0 &&
            view.devicePixelRatio > 0 &&
            (windows ||
                (view.physicalSize.shortestSide -
                            view.display.size.shortestSide)
                        .abs() <=
                    1),
        '未建立真实窗口',
      );
      final platform = windows
          ? KonataPlatform.windows
          : logicalSize().shortestSide >= KonataAdaptiveTokens.tabletBreakpoint
          ? KonataPlatform.androidTablet
          : KonataPlatform.androidPhone;
      final bootstrap = await KonataBootstrapContext.initialize(
        platform: platform,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        filePicker: const NoopFilePickerPort(),
        backupFilePort: const NoopBackupFilePort(),
        urlOpener: const NoopUrlOpenerPort(),
        hostWindow: windows
            ? WindowsPlaybackWindowAdapter()
            : AndroidPlaybackWindowAdapter(),
        desktopSurfaceBridge: windows ? WindowsD3d11VideoBridge() : null,
        desktopProfileDelegate: windows
            ? createWindowsMpvProfileDelegate()
            : null,
        legacyCodePageDecoder: windows ? windowsLegacyCodePageDecoder : null,
        androidSurfacePort: windows ? null : AndroidVideoSurfaceAdapter(),
        androidAudioRoutePort: windows ? null : AndroidAudioRouteAdapter(),
        androidAudioFocusPort: windows ? null : AndroidAudioFocusAdapter(),
        androidMediaSessionPort: windows ? null : AndroidMediaSessionAdapter(),
        androidPipPort: windows ? null : AndroidPipAdapter(),
        useInMemoryDatabases: false,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      boot = bootstrap;
      final db = bootstrap.databases;
      final today = DateTime.now();
      final now = DateTime(
        today.year,
        today.month,
        today.day,
        12,
      ).millisecondsSinceEpoch;
      const work = WorkId.trusted('history-fixture-long');
      const other = WorkId.trusted('history-fixture-other');
      db.library.works.upsert(const WorkRecord(id: work, title: _title));
      db.library.works.upsert(const WorkRecord(id: other, title: _otherTitle));
      for (var i = 0; i < 4; i++) {
        db.userState.playbackRecords.upsert(
          PlaybackRecordEntity(
            id: 'history-fixture-$i',
            workId: i < 3 ? work : other,
            episodeId: EpisodeId.trusted('history-ep-$i'),
            variantId: VariantId.trusted('history-variant-$i'),
            episodeNumber: i + 1,
            episodeTitle: '第${i + 1}话 真实宿主记录长名称',
            playedAtMs: now - i * 60000,
            positionSeconds: 180 + i * 120,
            durationSeconds: 1440,
          ),
        );
      }
      saveAppearancePrefs(
        bootstrap.scopedPrefs,
        const HostAppearanceState(themeMode: ThemeMode.dark),
      );
      await tester.pumpWidget(
        RepaintBoundary(
          key: _captureKey,
          child: KonataBootstrapApp(
            bootstrap: bootstrap,
            platformLabel: platform.name,
            windowHost: windows ? WindowsWindowHost() : null,
          ),
        ),
      );
      final navPrefix = windows ? 'desktop_nav_' : 'capsule_nav_';
      final page = find.byType(PlaybackHistoryPage);
      final title = find.text(_title);
      final otherTitle = find.text(_otherTitle);
      final heading = find.descendant(
        of: find.byType(AdaptiveActionHeader),
        matching: find.text('播放记录'),
      );
      final cards = find.byType(HistoryWorkTimelineCard);
      final episodes = find.byType(HistoryExpandedEpisodeRow);
      await tap(find.byKey(ValueKey('${navPrefix}history')));
      await until(
        () => page.evaluate().length == 1 && title.evaluate().length == 1,
        '真实播放记录未出现',
      );
      final providers = ProviderScope.containerOf(tester.element(page));
      final controller = providers.read(historyControllerProvider);
      expect(controller.totalCount, 4);
      if (!windows) debugPrint('HISTORY_READY=$run');
      await tap(title);
      expect(controller.expandedGroupKeys.length, 1);
      final expanded = Set<String>.of(controller.expandedGroupKeys);
      final nativeFontScale = tester.platformDispatcher.textScaleFactor;
      final nativeScaler = MediaQueryData.fromView(view).textScaler;
      const normal = KonataPlaybackTokens.desktopNormalWindowMinSize;
      const wide = Size(1280, 800);

      Future<void> inspect(
        String stage,
        ThemeMode theme,
        Size? requested,
      ) async {
        providers.read(settingsControllerProvider).setThemeMode(theme);
        if (requested != null) {
          final window = wm.WindowManager.instance.getCurrent()!;
          window.setSize(wm.SizeToNative(requested).toNative(), false);
          await until(() {
            final actual = logicalSize();
            return (actual.width - requested.width).abs() < 40 &&
                (actual.height - requested.height).abs() < 40;
          }, '真实窗口尺寸不符：$stage');
          final outer = wm.NativeSizeToSize(window.size).toSize();
          expect(outer.width, closeTo(requested.width, 2));
          expect(outer.height, closeTo(requested.height, 2));
        }
        await frames();
        await tester.ensureVisible(title);
        await frames();
        expect(controller.expandedGroupKeys, expanded);
        expect(cards, findsNWidgets(2));
        expect(episodes, findsWidgets);
        expect(tester.element(page).palette.isDark, theme == ThemeMode.dark);
        final scaler = MediaQuery.textScalerOf(tester.element(page));
        for (final size in [10.0, 14.0, 26.0]) {
          expect(scaler.scale(size), closeTo(nativeScaler.scale(size), .01));
        }
        expect(tester.platformDispatcher.textScaleFactor, nativeFontScale);
        assertFullText(title, _title);
        assertFullText(otherTitle, _otherTitle);
        expect(tester.takeException(), isNull, reason: stage);
        final first = tester.getRect(cards.first);
        final second = tester.getRect(cards.last);
        expect(first.overlaps(second), isFalse);
        final header = tester.getRect(find.byType(AdaptiveActionHeader));
        expect(first.top, greaterThanOrEqualTo(header.bottom));
        await capture(stage);
        records.add({
          'stage': stage,
          'font_scale': nativeFontScale,
          'logical_width': logicalSize().width,
          'logical_height': logicalSize().height,
          'physical_width': view.physicalSize.width,
          'physical_height': view.physicalSize.height,
          'device_pixel_ratio': view.devicePixelRatio,
          'page_title_font_size': tester
              .widget<Text>(heading.first)
              .style
              ?.fontSize,
          'work_title_font_size': tester.widget<Text>(title).style?.fontSize,
          'card': geometry(cards.first),
          'two_columns': (first.top - second.top).abs() < 2,
          'expanded_count': controller.expandedGroupKeys.length,
          if (requested != null) 'requested_outer_width': requested.width,
          if (requested != null) 'requested_outer_height': requested.height,
        });
      }

      await inspect('dark', ThemeMode.dark, windows ? normal : null);
      if (windows) {
        await inspect('wide-dark', ThemeMode.dark, wide);
        await inspect('wide-light', ThemeMode.light, wide);
      }
      await inspect('light', ThemeMode.light, windows ? normal : null);
      final headerMark = find.descendant(
        of: find.byType(AdaptiveActionHeader),
        matching: find.byIcon(Icons.done_all_rounded),
      );
      await tap(headerMark);
      expect(controller.isSelectionMode, isTrue);
      await tap(find.text('全选当前'));
      expect(controller.selectedRecordIds.length, 4);
      expect(tester.takeException(), isNull);
      await capture('selection');
      await tap(find.text('标为已完播 (4)'));
      await until(() => !controller.isSelectionMode, '批量标记未退出');
      final stored = db.userState.playbackRecords.listAllWithTombstones();
      expect(stored.length, 4);
      expect(
        stored.every((record) => record.isCompleted && !record.isDeleted),
        isTrue,
      );
      await frames();
      expect(tester.takeException(), isNull);
      await capture('completed');
      final result = {
        'run': run,
        'platform': platform.name,
        'fixture': '隔离持久化数据库的合成播放记录，不启动真实解码',
        'capture_kind': windows
            ? 'native-window-flutter-client'
            : 'physical-display',
        'font_scale_is_local_override': false,
        'system_font_scale': nativeFontScale,
        'full_titles': true,
        'expanded_state_preserved': true,
        'selection_completed': true,
        'persisted_count': stored.length,
        'cases': records,
      };
      binding.reportData = result;
      if (windows) {
        await File(
          '$outputPath/history-evidence.json',
        ).writeAsString(jsonEncode(result));
      } else {
        // 完整报告不经可能截断的系统日志；宿主确认读取后才退出运行器。
        final report = File(
          '/data/user/0/$_androidPackage/files/konata-history-$run-report.b64',
        );
        final ack = File(
          '/data/user/0/$_androidPackage/files/konata-history-$run-report.ack',
        );
        expect(report.existsSync(), isFalse);
        expect(ack.existsSync(), isFalse);
        await report.writeAsString(
          base64Encode(utf8.encode(jsonEncode(result))),
          flush: true,
        );
        debugPrint('HISTORY_REPORT_READY=$run');
        await until(ack.existsSync, '宿主未确认完整验收报告');
        await ack.delete();
        await report.delete();
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await frames();
      await boot?.dispose();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
