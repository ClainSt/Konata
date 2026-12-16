import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata/bootstrap/windows_window_host.dart';

import 'support/large_track_runtime_audit.dart';
import 'support/windows_test_host.dart';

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
      await showTestWindow();
      boot = await startWindowsTestHost(root, host: host, bridge: WindowsD3d11VideoBridge());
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
          const script = String.fromEnvironment('KONATA_PLAYBACK_CAPTURE_SCRIPT');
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
