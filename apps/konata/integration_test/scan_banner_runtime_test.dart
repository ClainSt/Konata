import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:engine_sources/engine_sources.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:feature_sources/feature_sources.dart';
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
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

// 只替换在线元数据响应，保留真实本地目录、扫描流水线、数据库和宿主装配。
final class _OfflineMetadataClient extends KonataHttpClient {
  _OfflineMetadataClient() : super(config: const KonataNetworkConfig());

  int requests = 0;

  @override
  Future<KonataHttpResponse> sendWithFallback({
    required String method,
    required Uri primaryUri,
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) async {
    requests++;
    if (primaryUri.path.endsWith('/search/subjects')) {
      return KonataHttpResponse.text('{"data":[],"total":0}');
    }
    return KonataHttpResponse.text('{}', statusCode: 404);
  }
}

const _captureKey = ValueKey('native_scan_banner_capture');
const _sourceLabel = '本地动画收藏媒体源·高码率原盘及特典归档';
const _sourceId = SourceId.trusted('native-scan-banner');
const _androidPackage = 'com.anime.konata.android_scan_audit.validation';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('真实宿主媒体源扫描终态布局与交互', (tester) async {
    final windows = Platform.isWindows;
    expect(windows || Platform.isAndroid, isTrue);
    const run = String.fromEnvironment('KONATA_SCAN_BANNER_RUN');
    const outputPath = String.fromEnvironment('KONATA_SCAN_BANNER_CAPTURE');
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
    final root = await parent.createTemp('konata-scan-banner-');
    final source = Directory('${root.path}/media');
    final folder = Directory('${source.path}/KonataScanFixture');
    await folder.create(recursive: true);
    // 仅用于目录扫描和文件分类，不作为真实播放或解码样本。
    final sample = File('${folder.path}/KonataScanFixture - 01.mkv');
    final sampleBytes = List<int>.generate(4096, (index) => index % 251);
    await sample.writeAsBytes(sampleBytes, flush: true);
    final originalModified = sample.lastModifiedSync();

    final client = _OfflineMetadataClient();
    KonataBootstrapContext? boot;
    final records = <Map<String, Object?>>[];
    final page = find.byType(SourcesPage);
    final banner = find.byType(ScrapeProgressBanner);
    final status = find.byKey(const ValueKey('scan_result_status'));
    final name = find.byKey(const ValueKey('scan_result_source'));
    final counts = find.byKey(const ValueKey('scan_result_counts'));
    Finder within(Finder finder) =>
        find.descendant(of: banner, matching: finder);
    final inspect = within(find.widgetWithText(KonataPillButton, '查看详情'));
    final dismiss = within(
      find.byWidgetPredicate(
        (widget) => widget is KonataTooltip && widget.message == '关闭提示',
      ),
    );
    final progress = find.textContaining('扫描与刮削进度');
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
          '/data/user/0/$_androidPackage/files/konata-scan-$run-$stage.ack',
        );
        expect(ack.existsSync(), isFalse);
        debugPrint(
          'SCAN_BANNER_CAPTURE=$run/$stage/${view.physicalSize.width.toInt()}x${view.physicalSize.height.toInt()}',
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
        httpClient: client,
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
      bootstrap.databases.library.mediaSources.upsert(
        MediaSourceRecord(
          id: _sourceId,
          kind: MediaSourceKind.local,
          label: _sourceLabel,
          location: source.path,
          createdAtMs: 1,
          updatedAtMs: 1,
        ),
      );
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
      Finder nav(String id) => find.byKey(ValueKey('$navPrefix$id'));
      await tap(nav('sources'));
      await until(
        () =>
            page.evaluate().length == 1 &&
            find.text('选择目录').evaluate().length == 1,
        '真实媒体源首页未打开',
      );
      final providers = ProviderScope.containerOf(tester.element(page));
      final controller = providers.read(sourceScrapeControllerProvider);
      expect(controller.phase, isA<ScrapeIdlePhase>());
      if (!windows) debugPrint('SCAN_BANNER_READY=$run');
      await tap(find.widgetWithText(KonataPillButton, '选择目录'));
      final row = find.byWidgetPredicate(
        (widget) =>
            widget is SourceBrowserEntryRow &&
            widget.entry.name == 'KonataScanFixture',
      );
      await until(() => row.evaluate().length == 1, '本地真实夹具目录未列出');
      await tap(find.descendant(of: row, matching: find.byType(Checkbox)));
      await tap(find.byKey(const ValueKey('source_start_scan')));
      await tap(find.widgetWithText(KonataPillButton, '仅用 Bangumi 扫描'));
      await until(
        () => controller.phase is ScrapeCompletedPhase,
        '扫描未完成：${controller.phase}',
      );
      final phase = controller.phase;
      expect(phase.sourceId, _sourceId.value);
      expect(phase.scannedDirectories, greaterThan(0));
      expect(phase.foundFiles, greaterThan(0));
      expect(phase.totalWorks, 1);
      expect(phase.processedWorks, phase.totalWorks);
      expect(
        phase.matchedWorks + phase.reviewWorks + phase.unmatchedWorks,
        phase.totalWorks,
      );
      expect(client.requests, greaterThan(0));
      await tap(find.widgetWithText(KonataPillButton, '关闭'));
      await until(
        () => progress.evaluate().isEmpty && banner.evaluate().length == 1,
        '终态卡片未出现',
      );
      final labels = [
        '作品 ${phase.processedWorks}/${phase.totalWorks}',
        '已匹配 ${phase.matchedWorks}',
        '待复核 ${phase.reviewWorks}',
        '未识别 ${phase.unmatchedWorks}',
      ];

      // 真实宿主常规验收读取系统字体，不注入测试倍率。
      final nativeFontScale = tester.platformDispatcher.textScaleFactor;
      final nativeScaler = MediaQueryData.fromView(view).textScaler;
      const normal = KonataPlaybackTokens.desktopNormalWindowMinSize;
      const wide = Size(1280, 800);
      for (final (stage, theme, requested) in <(String, ThemeMode, Size?)>[
        ('dark', ThemeMode.dark, windows ? normal : null),
        if (windows) ...[
          ('wide-dark', ThemeMode.dark, wide),
          ('wide-light', ThemeMode.light, wide),
        ],
        ('light', ThemeMode.light, windows ? normal : null),
      ]) {
        providers.read(settingsControllerProvider).setThemeMode(theme);
        if (requested != null) {
          final window = wm.WindowManager.instance.getCurrent()!;
          window.setSize(wm.SizeToNative(requested).toNative(), false);
          await until(() {
            final actual = logicalSize();
            return (actual.width - requested.width).abs() < 40 &&
                (actual.height - requested.height).abs() < 40;
          }, '真实窗口未达到请求尺寸：$stage');
          final outer = wm.NativeSizeToSize(window.size).toSize();
          expect(outer.width, closeTo(requested.width, 2));
          expect(outer.height, closeTo(requested.height, 2));
          expect(wm.NativeSizeToSize(window.minimumSize).toSize(), normal);
        }
        await frames();
        expect(controller.phase, same(phase));
        final context = tester.element(banner);
        expect(context.palette.isDark, theme == ThemeMode.dark);
        final scaler = MediaQuery.textScalerOf(context);
        for (final size in [10.0, 14.0, 26.0]) {
          expect(scaler.scale(size), closeTo(nativeScaler.scale(size), 0.01));
        }
        expect(tester.platformDispatcher.textScaleFactor, nativeFontScale);
        final pageTitle = find.text('媒体源管理');
        assertFullText(pageTitle, '媒体源管理');
        assertFullText(name, _sourceLabel);
        assertFullText(status, '扫描完成');
        expect(within(find.text('刮削完成')), findsNothing);
        for (final label in labels) {
          assertFullText(within(find.text(label)), label);
        }
        final statusRect = tester.getRect(status);
        final inspectRect = tester.getRect(inspect);
        final dismissRect = tester.getRect(dismiss);
        final inline =
            (statusRect.center.dy - inspectRect.center.dy).abs() <= 2 &&
            (statusRect.center.dy - dismissRect.center.dy).abs() <= 2;
        if (logicalSize().width >= 375) expect(inline, isTrue);
        expect(statusRect.overlaps(inspectRect), isFalse);
        expect(statusRect.overlaps(dismissRect), isFalse);
        expect(inspectRect.overlaps(dismissRect), isFalse);
        for (final rect in [statusRect, inspectRect, dismissRect]) {
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(logicalSize().width));
          expect(tester.getRect(counts).top, greaterThanOrEqualTo(rect.bottom));
        }
        expect(tester.getRect(name).bottom, lessThanOrEqualTo(statusRect.top));
        expect(inspect.hitTestable(), findsOneWidget);
        expect(dismiss.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await capture(stage);
        records.add({
          'stage': stage,
          if (requested != null) ...{
            'requested_outer_width': requested.width,
            'requested_outer_height': requested.height,
          },
          'font_scale': nativeFontScale,
          'effective_body_14': scaler.scale(14),
          'effective_title_26': scaler.scale(26),
          'page_title_font_size': tester
              .widget<Text>(pageTitle)
              .style
              ?.fontSize,
          'logical_width': logicalSize().width,
          'logical_height': logicalSize().height,
          'physical_width': view.physicalSize.width,
          'physical_height': view.physicalSize.height,
          'device_pixel_ratio': view.devicePixelRatio,
          'inline': inline,
          'name': geometry(name),
          'status': geometry(status),
          'inspect': geometry(inspect),
          'dismiss': geometry(dismiss),
          'counts': geometry(counts),
        });
      }

      // 保留测试框架异常处理，逐步记录真实渲染错误的完整定位信息。
      final originalErrorHandler = FlutterError.onError;
      var interaction = '查看详情';
      FlutterError.onError = (details) {
        debugPrintSynchronously(
          'SCAN_INTERACTION_ERROR=$interaction\n$details',
        );
        originalErrorHandler?.call(details);
      };
      try {
        await tap(inspect);
        expect(progress, findsOneWidget);
        expect(tester.takeException(), isNull, reason: interaction);
        final pane = find.byType(ScanVisitedFoldersPane);
        final scope = find.descendant(
          of: pane,
          matching: find.text('已勾选扫描作用域 (1)'),
        );
        final directory = find.descendant(
          of: pane,
          matching: find.text('KonataScanFixture'),
        );
        final paneScroll = find.descendant(
          of: pane,
          matching: find.byType(Scrollable),
        );
        expect(paneScroll, findsOneWidget);
        await tester.scrollUntilVisible(directory, 80, scrollable: paneScroll);
        await frames();
        expect(directory.hitTestable(), findsOneWidget);
        await capture('detail-directory');
        await tester.ensureVisible(scope);
        await frames();
        expect(scope.hitTestable(), findsOneWidget);
        await capture('detail-scope');
        expect(tester.takeException(), isNull, reason: interaction);
        interaction = '详情返回';
        await tap(find.widgetWithText(KonataPillButton, '关闭'));
        await until(
          () =>
              progress.evaluate().isEmpty &&
              inspect.hitTestable().evaluate().length == 1,
          '详情返回失败',
        );
        expect(controller.phase, same(phase));
        expect(tester.takeException(), isNull, reason: interaction);
        interaction = '关闭终态';
        await tap(dismiss);
        expect(banner, findsNothing);
        expect(controller.phase, isA<ScrapeIdlePhase>());
        final cardName = find.text(_sourceLabel);
        expect(cardName, findsOneWidget);
        await tester.ensureVisible(cardName);
        await frames();
        assertFullText(cardName, _sourceLabel);
        expect(cardName.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull, reason: interaction);
        await capture('source-card');
        interaction = '媒体库';
        await tap(nav('library'));
        expect(tester.takeException(), isNull, reason: interaction);
        interaction = '重新进入媒体源';
        await tap(nav('sources'));
        expect(banner, findsNothing);
        expect(controller.phase, isA<ScrapeIdlePhase>());
        expect(tester.takeException(), isNull, reason: interaction);
      } finally {
        FlutterError.onError = originalErrorHandler;
      }
      expect(await sample.readAsBytes(), sampleBytes);
      expect(sample.lastModifiedSync(), originalModified);
      expect(tester.takeException(), isNull);
      final result = {
        'run': run,
        'platform': platform.name,
        'fixture': '真实本地目录扫描与文件分类，隔离空元数据响应，非播放样本',
        'capture_kind': windows
            ? 'native-window-flutter-client'
            : 'physical-display',
        'font_scale_is_local_override': false,
        'system_font_scale': nativeFontScale,
        'detail_directory_reachable': true,
        'detail_scope_reachable': true,
        'source_card_name_full': true,
        'scanned_directories': phase.scannedDirectories,
        'found_files': phase.foundFiles,
        'total_works': phase.totalWorks,
        'processed_works': phase.processedWorks,
        'matched_works': phase.matchedWorks,
        'review_works': phase.reviewWorks,
        'unmatched_works': phase.unmatchedWorks,
        'metadata_requests': client.requests,
        'cases': records,
        'detail_open_return': true,
        'terminal_dismissed': true,
        'no_repeat_on_reentry': true,
        'source_unchanged': true,
      };
      binding.reportData = result;
      if (windows) {
        await File(
          '$outputPath/scan-banner-evidence.json',
        ).writeAsString(jsonEncode(result));
      } else {
        // 完整报告不经可能截断的系统日志；宿主确认读取后才退出运行器。
        final report = File(
          '/data/user/0/$_androidPackage/files/konata-scan-$run-report.b64',
        );
        final ack = File(
          '/data/user/0/$_androidPackage/files/konata-scan-$run-report.ack',
        );
        expect(report.existsSync(), isFalse);
        expect(ack.existsSync(), isFalse);
        await report.writeAsString(
          base64Encode(utf8.encode(jsonEncode(result))),
          flush: true,
        );
        debugPrint('SCAN_BANNER_REPORT_READY=$run');
        await until(ack.existsSync, '宿主未确认完整验收报告');
        await ack.delete();
        await report.delete();
      }
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await frames();
      await boot?.dispose();
      if (boot == null) client.close();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
