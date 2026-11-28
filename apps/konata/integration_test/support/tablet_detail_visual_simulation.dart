import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'detail_visual_parity_audit.dart';

/// Windows 测试进程仅模拟平板宿主和逻辑视口，不冒充 Android 平板真机。
void registerTabletDetailVisualSimulation() {
  for (final (label, size) in [
    ('landscape', const Size(1280, 800)),
    ('portrait', const Size(768, 1024)),
  ]) {
    testWidgets('平板 $label 同素材逻辑视口截图模拟', (tester) async {
      expect(Platform.isWindows, isTrue);
      const fixture = String.fromEnvironment('KONATA_PLAYBACK_FIXTURE');
      const captureScript = String.fromEnvironment(
        'KONATA_PLAYBACK_CAPTURE_SCRIPT',
      );
      expect(fixture, isNotEmpty);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final root = await File(
        Platform.resolvedExecutable,
      ).parent.createTemp('konata-tablet-visual-sim-');
      KonataBootstrapContext? bootstrap;
      final repaintKey = GlobalKey();
      final previousPlatform = debugDefaultTargetPlatformOverride;
      try {
        // 逻辑尺寸与 UI 平台均显式覆写，防止误把桌面壳层当作平板。
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        expect(KonataAdaptiveTokens.isAndroid, isTrue);
        final boot = await KonataBootstrapContext.initialize(
          platform: KonataPlatform.androidTablet,
          storageRoot: PortableStorageRootService(overrideRootPath: root.path),
          secureStorage: InMemorySecureStorage(),
          filePicker: const NoopFilePickerPort(),
          backupFilePort: const NoopBackupFilePort(),
          urlOpener: const NoopUrlOpenerPort(),
          useInMemoryDatabases: true,
          autoStartDetailWarmupAndBackfill: false,
          autoStartOngoingWorksSync: false,
        );
        bootstrap = boot;
        await tester.pumpWidget(
          RepaintBoundary(
            key: repaintKey,
            child: KonataBootstrapApp(
              bootstrap: boot,
              platformLabel: 'Android',
            ),
          ),
        );
        for (
          var i = 0;
          i < 50 && find.byType(KonataAdaptiveShell).evaluate().isEmpty;
          i++
        ) {
          await tester.pump(const Duration(milliseconds: 100));
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        final shell = find.byType(KonataAdaptiveShell);
        expect(shell, findsOneWidget);
        final navigation = find.byType(CapsuleNavigation);
        expect(navigation, findsOneWidget);
        expect(tester.widget<CapsuleNavigation>(navigation).vertical, isTrue);
        final container = ProviderScope.containerOf(tester.element(shell));
        Future<void> capture(String stage) async {
          await tester.pump(const Duration(milliseconds: 450));
          final boundary =
              repaintKey.currentContext!.findRenderObject()!
                  as RenderRepaintBoundary;
          expect(boundary.size, size);
          final image = await boundary.toImage(pixelRatio: 1);
          try {
            expect(
              (image.width, image.height),
              (size.width.toInt(), size.height.toInt()),
            );
            final bytes = (await image.toByteData(
              format: ui.ImageByteFormat.png,
            ))!;
            if (captureScript.isNotEmpty) {
              final output = File(captureScript).parent;
              final file = File('${output.path}/tablet-$label-$stage.png');
              expect(file.existsSync(), isFalse);
              await file.writeAsBytes(
                bytes.buffer.asUint8List(
                  bytes.offsetInBytes,
                  bytes.lengthInBytes,
                ),
              );
            }
          } finally {
            image.dispose();
          }
        }

        final evidence = await auditDetailVisualParity(
          tester: tester,
          bootstrap: boot,
          container: container,
          fixture: Directory(fixture),
          capture: capture,
        );
        expect(evidence['dark_navigation_layout'], 'vertical');
        expect(evidence['light_navigation_layout'], 'vertical');
        debugPrint('TABLET_SIMULATION_EVIDENCE $label: $evidence');
      } finally {
        try {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await bootstrap?.dispose();
          await root.delete(recursive: true);
        } finally {
          debugDefaultTargetPlatformOverride = previousPlatform;
        }
      }
    }, timeout: const Timeout(Duration(minutes: 3)));
  }
}
