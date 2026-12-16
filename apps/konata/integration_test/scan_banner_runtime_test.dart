import 'dart:io';

import 'package:engine_sources/engine_sources.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:feature_sources/feature_sources.dart';
import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/runtime_screen_probe.dart';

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
    const run = String.fromEnvironment('KONATA_SCAN_BANNER_RUN');
    const outputPath = String.fromEnvironment('KONATA_SCAN_BANNER_CAPTURE');
    final probe = RuntimeScreenProbe(
      tester,
      id: 'scan-banner',
      ackId: 'scan',
      marker: 'SCAN_BANNER',
      run: run,
      outputPath: outputPath,
      captureKey: _captureKey,
      androidPackage: _androidPackage,
    );
    final windows = probe.windows;
    final root = await probe.createRoot();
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
    Finder within(Finder finder) => find.descendant(of: banner, matching: finder);
    final inspect = within(find.widgetWithText(KonataPillButton, '查看详情'));
    final dismiss = within(find.byWidgetPredicate((widget) => widget is KonataTooltip && widget.message == '关闭提示'));
    final progress = find.textContaining('扫描与刮削进度');
    final view = tester.view;
    try {
      final bootstrap = await probe.start(root, httpClient: client);
      boot = bootstrap;
      final platform = bootstrap.platform;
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
      saveAppearancePrefs(bootstrap.scopedPrefs, const HostAppearanceState(themeMode: ThemeMode.dark));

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
      await probe.tap(nav('sources'));
      await probe.until(() => page.evaluate().length == 1 && find.text('选择目录').evaluate().length == 1, '真实媒体源首页未打开');
      final providers = ProviderScope.containerOf(tester.element(page));
      final controller = providers.read(sourceScrapeControllerProvider);
      expect(controller.phase, isA<ScrapeIdlePhase>());
      if (!windows) debugPrint('SCAN_BANNER_READY=$run');
      await probe.tap(find.widgetWithText(KonataPillButton, '选择目录'));
      final row = find.byWidgetPredicate(
        (widget) => widget is SourceBrowserEntryRow && widget.entry.name == 'KonataScanFixture',
      );
      await probe.until(() => row.evaluate().length == 1, '本地真实夹具目录未列出');
      await probe.tap(find.descendant(of: row, matching: find.byType(Checkbox)));
      await probe.tap(find.byKey(const ValueKey('source_start_scan')));
      await probe.tap(find.widgetWithText(KonataPillButton, '仅用 Bangumi 扫描'));
      await probe.until(() => controller.phase is ScrapeCompletedPhase, '扫描未完成：${controller.phase}');
      final phase = controller.phase;
      expect(phase.sourceId, _sourceId.value);
      expect(phase.scannedDirectories, greaterThan(0));
      expect(phase.foundFiles, greaterThan(0));
      expect(phase.totalWorks, 1);
      expect(phase.processedWorks, phase.totalWorks);
      expect(phase.matchedWorks + phase.reviewWorks + phase.unmatchedWorks, phase.totalWorks);
      expect(client.requests, greaterThan(0));
      await probe.tap(find.widgetWithText(KonataPillButton, '关闭'));
      await probe.until(() => progress.evaluate().isEmpty && banner.evaluate().length == 1, '终态卡片未出现');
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
        if (windows) ...[('wide-dark', ThemeMode.dark, wide), ('wide-light', ThemeMode.light, wide)],
        ('light', ThemeMode.light, windows ? normal : null),
      ]) {
        providers.read(settingsControllerProvider).setThemeMode(theme);
        if (requested != null) {
          await probe.resize(requested, stage, minimum: normal);
        }
        await probe.frames();
        expect(controller.phase, same(phase));
        final context = tester.element(banner);
        expect(context.palette.isDark, theme == ThemeMode.dark);
        final scaler = MediaQuery.textScalerOf(context);
        for (final size in [10.0, 14.0, 26.0]) {
          expect(scaler.scale(size), closeTo(nativeScaler.scale(size), 0.01));
        }
        expect(tester.platformDispatcher.textScaleFactor, nativeFontScale);
        final pageTitle = find.text('媒体源管理');
        probe.assertFullText(pageTitle, '媒体源管理');
        probe.assertFullText(name, _sourceLabel);
        probe.assertFullText(status, '扫描完成');
        expect(within(find.text('刮削完成')), findsNothing);
        for (final label in labels) {
          probe.assertFullText(within(find.text(label)), label);
        }
        final statusRect = tester.getRect(status);
        final inspectRect = tester.getRect(inspect);
        final dismissRect = tester.getRect(dismiss);
        final inline =
            (statusRect.center.dy - inspectRect.center.dy).abs() <= 2 &&
            (statusRect.center.dy - dismissRect.center.dy).abs() <= 2;
        if (probe.logicalSize().width >= 375) expect(inline, isTrue);
        expect(statusRect.overlaps(inspectRect), isFalse);
        expect(statusRect.overlaps(dismissRect), isFalse);
        expect(inspectRect.overlaps(dismissRect), isFalse);
        for (final rect in [statusRect, inspectRect, dismissRect]) {
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(probe.logicalSize().width));
          expect(tester.getRect(counts).top, greaterThanOrEqualTo(rect.bottom));
        }
        expect(tester.getRect(name).bottom, lessThanOrEqualTo(statusRect.top));
        expect(inspect.hitTestable(), findsOneWidget);
        expect(dismiss.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await probe.capture(stage);
        records.add({
          'stage': stage,
          if (requested != null) ...{
            'requested_outer_width': requested.width,
            'requested_outer_height': requested.height,
          },
          'font_scale': nativeFontScale,
          'effective_body_14': scaler.scale(14),
          'effective_title_26': scaler.scale(26),
          'page_title_font_size': tester.widget<Text>(pageTitle).style?.fontSize,
          ...probe.dimensions,
          'inline': inline,
          'name': probe.geometry(name),
          'status': probe.geometry(status),
          'inspect': probe.geometry(inspect),
          'dismiss': probe.geometry(dismiss),
          'counts': probe.geometry(counts),
        });
      }

      // 保留测试框架异常处理，逐步记录真实渲染错误的完整定位信息。
      final originalErrorHandler = FlutterError.onError;
      var interaction = '查看详情';
      FlutterError.onError = (details) {
        debugPrintSynchronously('SCAN_INTERACTION_ERROR=$interaction\n$details');
        originalErrorHandler?.call(details);
      };
      try {
        await probe.tap(inspect);
        expect(progress, findsOneWidget);
        expect(tester.takeException(), isNull, reason: interaction);
        final pane = find.byType(ScanVisitedFoldersPane);
        final scope = find.descendant(of: pane, matching: find.text('已勾选扫描作用域 (1)'));
        final directory = find.descendant(of: pane, matching: find.text('KonataScanFixture'));
        final paneScroll = find.descendant(of: pane, matching: find.byType(Scrollable));
        expect(paneScroll, findsOneWidget);
        await tester.scrollUntilVisible(directory, 80, scrollable: paneScroll);
        await probe.frames();
        expect(directory.hitTestable(), findsOneWidget);
        await probe.capture('detail-directory');
        await tester.ensureVisible(scope);
        await probe.frames();
        expect(scope.hitTestable(), findsOneWidget);
        await probe.capture('detail-scope');
        expect(tester.takeException(), isNull, reason: interaction);
        interaction = '详情返回';
        await probe.tap(find.widgetWithText(KonataPillButton, '关闭'));
        await probe.until(() => progress.evaluate().isEmpty && inspect.hitTestable().evaluate().length == 1, '详情返回失败');
        expect(controller.phase, same(phase));
        expect(tester.takeException(), isNull, reason: interaction);
        interaction = '关闭终态';
        await probe.tap(dismiss);
        expect(banner, findsNothing);
        expect(controller.phase, isA<ScrapeIdlePhase>());
        final cardName = find.text(_sourceLabel);
        expect(cardName, findsOneWidget);
        await tester.ensureVisible(cardName);
        await probe.frames();
        probe.assertFullText(cardName, _sourceLabel);
        expect(cardName.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull, reason: interaction);
        await probe.capture('source-card');
        interaction = '媒体库';
        await probe.tap(nav('library'));
        expect(tester.takeException(), isNull, reason: interaction);
        interaction = '重新进入媒体源';
        await probe.tap(nav('sources'));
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
        'capture_kind': windows ? 'native-window-flutter-client' : 'physical-display',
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
      await probe.report(binding, result);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await probe.frames();
      await boot?.dispose();
      if (boot == null) client.close();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
