import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

/// 桌面播放与详情测试预置相同的窗口边界、标题栏和最小尺寸。
Future<wm.Window> showTestWindow({Size size = const Size(1280, 800)}) async {
  await acrylic.Window.initialize();
  final win = wm.WindowManager.instance.getCurrent() ?? (throw StateError('原生测试窗口未就绪'));
  win.isFullScreen = false;
  if (win.isMaximized) win.unmaximize();
  win.titleBarStyle = wm.TitleBarStyle.hidden;
  win.isWindowControlButtonsVisible = false;
  win.minimumSize = wm.SizeToNative(KonataPlaybackTokens.desktopNormalWindowMinSize).toNative();
  win.setSize(wm.SizeToNative(size).toNative(), false);
  win.center();
  win.show();
  return win;
}

/// 保留真实播放桥接，仅持久化测试显式使用落盘数据库。
Future<KonataBootstrapContext> startWindowsTestHost(
  Directory root, {
  required WindowsPlaybackWindowAdapter host,
  required WindowsD3d11VideoBridge bridge,
  bool memory = true,
}) => KonataBootstrapContext.initialize(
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
  useInMemoryDatabases: memory,
  autoStartDetailWarmupAndBackfill: false,
  autoStartOngoingWorksSync: false,
);

const playbackCaptureScript = String.fromEnvironment('KONATA_PLAYBACK_CAPTURE_SCRIPT');

/// 真实桌面播放时等待指定状态，再通过同一宿主脚本采集原生窗口。
final class PlaybackWindowProbe {
  PlaybackWindowProbe(this.tester, {this.requireCapture = false});

  final WidgetTester tester;
  final bool requireCapture;
  final evidence = <String, Object?>{};

  Future<void> until(bool Function() condition, String reason, {int seconds = 20}) async {
    final timer = Stopwatch()..start();
    while (!condition() && timer.elapsed.inSeconds < seconds) {
      await tester.pump(const Duration(milliseconds: 100));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    expect(condition(), isTrue, reason: reason);
  }

  Future<void> capture(String stage) async {
    if (requireCapture) {
      expect(playbackCaptureScript, isNotEmpty);
    } else if (playbackCaptureScript.isEmpty) {
      return;
    }
    await tester.pump(const Duration(milliseconds: 450));
    final result = await Process.run('powershell.exe', [
      '-NoProfile',
      '-File',
      playbackCaptureScript,
      '-AppPid',
      '$pid',
      '-Stage',
      stage,
    ]);
    if (requireCapture) {
      expect(result.exitCode, 0, reason: result.stderr.toString());
    }
    if (result.exitCode != 0) {
      debugPrint('截图未取得：$stage，${result.stderr}');
      return;
    }
    evidence['capture_$stage'] = result.stdout.toString().trim();
  }
}
