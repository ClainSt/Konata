import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat;

import 'package:flutter/rendering.dart' show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

/// 真实窗口、逐字排版检查和设备截图回执的共同协议。
final class RuntimeScreenProbe {
  RuntimeScreenProbe(
    this.tester, {
    required this.captureKey,
    required this.run,
    required this.outputPath,
    required this.id,
    required this.androidPackage,
    required this.ackId,
    required this.marker,
  });

  final WidgetTester tester;
  final Key captureKey;
  final String run;
  final String outputPath;
  final String id;
  final String androidPackage;
  final String ackId;
  final String marker;
  final bool windows = Platform.isWindows;
  TestFlutterView get view => tester.view;

  Future<Directory> createRoot() async {
    expect(windows || Platform.isAndroid, isTrue);
    final parent = windows
        ? File(Platform.resolvedExecutable).parent
        : Directory(await (await createAndroidStorageRoot()).resolveAppRootPath());
    if (windows) {
      expect(outputPath, isNotEmpty);
      expect(Directory(outputPath).listSync(), isEmpty);
    } else {
      expect(run, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(parent.path, contains(androidPackage));
    }
    await parent.create(recursive: true);
    return parent.createTemp('konata-$id-');
  }

  Future<KonataBootstrapContext> start(Directory root, {KonataHttpClientPort? httpClient}) async {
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
          (windows || (view.physicalSize.shortestSide - view.display.size.shortestSide).abs() <= 1),
      '未建立真实窗口',
    );
    final platform = windows
        ? KonataPlatform.windows
        : logicalSize().shortestSide >= KonataAdaptiveTokens.tabletBreakpoint
        ? KonataPlatform.androidTablet
        : KonataPlatform.androidPhone;
    return KonataBootstrapContext.initialize(
      httpClient: httpClient,
      platform: platform,
      storageRoot: PortableStorageRootService(overrideRootPath: root.path),
      secureStorage: InMemorySecureStorage(),
      filePicker: const NoopFilePickerPort(),
      backupFilePort: const NoopBackupFilePort(),
      urlOpener: const NoopUrlOpenerPort(),
      hostWindow: windows ? WindowsPlaybackWindowAdapter() : AndroidPlaybackWindowAdapter(),
      desktopSurfaceBridge: windows ? WindowsD3d11VideoBridge() : null,
      desktopProfileDelegate: windows ? createWindowsMpvProfileDelegate() : null,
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
  }

  Future<void> resize(Size requested, String stage, {Size? minimum}) async {
    final window = wm.WindowManager.instance.getCurrent()!;
    window.setSize(wm.SizeToNative(requested).toNative(), false);
    await until(() {
      final actual = logicalSize();
      return (actual.width - requested.width).abs() < 40 && (actual.height - requested.height).abs() < 40;
    }, '真实窗口尺寸不符：$stage');
    final outer = wm.NativeSizeToSize(window.size).toSize();
    expect(outer.width, closeTo(requested.width, 2));
    expect(outer.height, closeTo(requested.height, 2));
    if (minimum != null) {
      expect(wm.NativeSizeToSize(window.minimumSize).toSize(), minimum);
    }
  }

  Map<String, double> get dimensions => {
    'logical_width': logicalSize().width,
    'logical_height': logicalSize().height,
    'physical_width': view.physicalSize.width,
    'physical_height': view.physicalSize.height,
    'device_pixel_ratio': view.devicePixelRatio,
  };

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
        paragraph.getBoxesForSelection(TextSelection(baseOffset: i, extentOffset: i + 1)),
        isNotEmpty,
        reason: label,
      );
    }
  }

  Future<void> capture(String stage) async {
    await frames();
    if (windows) {
      final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(captureKey));
      final image = await boundary.toImage(pixelRatio: view.devicePixelRatio);
      try {
        final data = (await image.toByteData(format: ImageByteFormat.png))!;
        final target = File('$outputPath/$stage.png');
        expect(target.existsSync(), isFalse);
        await target.writeAsBytes(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
        expect(image.width, closeTo(view.physicalSize.width, 2));
        expect(image.height, closeTo(view.physicalSize.height, 2));
      } finally {
        image.dispose();
      }
    } else {
      final ack = File('/data/user/0/$androidPackage/files/konata-$ackId-$run-$stage.ack');
      expect(ack.existsSync(), isFalse);
      debugPrint(
        '${marker}_CAPTURE=$run/$stage/${view.physicalSize.width.toInt()}x${view.physicalSize.height.toInt()}',
      );
      await until(ack.existsSync, '未收到真实物理截图确认');
      await ack.delete();
    }
  }

  Future<void> report(IntegrationTestWidgetsFlutterBinding binding, Map<String, Object?> result) async {
    binding.reportData = result;
    if (windows) {
      await File('$outputPath/$id-evidence.json').writeAsString(jsonEncode(result));
    } else {
      // 完整报告不经可能截断的系统日志；宿主确认读取后才退出运行器。
      final report = File('/data/user/0/$androidPackage/files/konata-$ackId-$run-report.b64');
      final ack = File('/data/user/0/$androidPackage/files/konata-$ackId-$run-report.ack');
      expect(report.existsSync(), isFalse);
      expect(ack.existsSync(), isFalse);
      await report.writeAsString(base64Encode(utf8.encode(jsonEncode(result))), flush: true);
      debugPrint('${marker}_REPORT_READY=$run');
      await until(ack.existsSync, '宿主未确认完整验收报告');
      await ack.delete();
      await report.delete();
    }
  }
}
