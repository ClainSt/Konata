import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

import 'support/large_track_runtime_audit.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('Windows 真实 60 字幕与 20 音轨搜索切换', (tester) async {
    expect(Platform.isWindows, isTrue);
    const fixture = String.fromEnvironment('KONATA_PLAYBACK_FIXTURE');
    expect(fixture, isNotEmpty);
    final source = File('$fixture/01.mkv');
    final sourceModified = source.lastModifiedSync();
    final parent = File(Platform.resolvedExecutable).parent;
    final root = await parent.createTemp('konata-multitrack-audit-');
    final material = WindowMaterialController();
    final host = WindowsPlaybackWindowAdapter(materialController: material);
    KonataBootstrapContext? boot;
    try {
      final mediaDir = Directory('${root.path}/media')..createSync();
      final media = await source.copy('${mediaDir.path}/01.mkv');
      await acrylic.Window.initialize();
      final win = wm.WindowManager.instance.getCurrent()!;
      win.isFullScreen = false;
      if (win.isMaximized) win.unmaximize();
      win.titleBarStyle = wm.TitleBarStyle.hidden;
      win.isWindowControlButtonsVisible = false;
      win.minimumSize = wm.SizeToNative(
        KonataPlaybackTokens.desktopNormalWindowMinSize,
      ).toNative();
      win.setSize(wm.SizeToNative(const Size(1280, 800)).toNative(), false);
      win.center();
      win.show();
      boot = await KonataBootstrapContext.initialize(
        platform: KonataPlatform.windows,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        filePicker: const NoopFilePickerPort(),
        backupFilePort: const NoopBackupFilePort(),
        urlOpener: const NoopUrlOpenerPort(),
        hostWindow: host,
        desktopSurfaceBridge: WindowsD3d11VideoBridge(),
        desktopProfileDelegate: createWindowsMpvProfileDelegate(),
        legacyCodePageDecoder: windowsLegacyCodePageDecoder,
        useInMemoryDatabases: true,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      final result = await auditLargeTrackRuntime(
        tester: tester,
        bootstrap: boot,
        app: KonataBootstrapApp(
          bootstrap: boot,
          platformLabel: 'Windows',
          windowHost: WindowsWindowHost(materialController: material),
        ),
        media: media,
        capture: (stage) async {
          const script = String.fromEnvironment(
            'KONATA_PLAYBACK_CAPTURE_SCRIPT',
          );
          expect(script, isNotEmpty, reason: '真实轨道验收必须保留窗口截图');
          final shot = await Process.run('powershell.exe', [
            '-NoProfile',
            '-File',
            script,
            '-AppPid',
            '$pid',
            '-Stage',
            stage,
          ]);
          expect(shot.exitCode, 0, reason: shot.stderr.toString());
          expect(File(shot.stdout.toString().trim()).existsSync(), isTrue);
        },
      );
      expect(source.lastModifiedSync(), sourceModified);
      binding.reportData = result;
      debugPrint('MULTITRACK_RUNTIME_EVIDENCE: $result');
    } finally {
      await boot?.dispose();
      await host.exitDesktopMiniWindow();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
