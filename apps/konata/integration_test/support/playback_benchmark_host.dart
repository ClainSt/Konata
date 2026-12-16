import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:window_manager/window_manager.dart' as wm;

import 'android_test_host.dart';
import 'windows_test_host.dart';

/// 两套播放基准使用相同的窗口与平台桥接。素材准备完毕后才启动内存数据库与播放器。
Future<
  ({
    Directory root,
    KonataPlatform platform,
    PlaybackHostWindowPort host,
    WindowMaterialController? material,
    Future<KonataBootstrapContext> Function() start,
  })
>
preparePlaybackBenchmark(WidgetsBinding binding, String prefix) async {
  final windows = Platform.isWindows;
  expect(windows || Platform.isAndroid, isTrue);
  final view = binding.platformDispatcher.views.first;
  final platform = windows
      ? KonataPlatform.windows
      : view.physicalSize.shortestSide / view.devicePixelRatio >= 600
      ? KonataPlatform.androidTablet
      : KonataPlatform.androidPhone;
  final parent = windows
      ? File(Platform.resolvedExecutable).parent
      : Directory(await (await createAndroidStorageRoot()).resolveAppRootPath());
  await parent.create(recursive: true);
  final root = await parent.createTemp(prefix);
  final material = windows ? WindowMaterialController() : null;
  final PlaybackHostWindowPort host;
  if (windows) {
    await acrylic.Window.initialize();
    final window = wm.WindowManager.instance.getCurrent()!;
    window.isFullScreen = false;
    if (window.isMaximized) window.unmaximize();
    window.titleBarStyle = wm.TitleBarStyle.hidden;
    window.setSize(wm.SizeToNative(const Size(1280, 800)).toNative(), false);
    window.center();
    window.show();
    host = WindowsPlaybackWindowAdapter(materialController: material!);
  } else {
    host = AndroidPlaybackWindowAdapter();
  }

  Future<KonataBootstrapContext> start() {
    if (host is WindowsPlaybackWindowAdapter) {
      return startWindowsTestHost(root, host: host, bridge: WindowsD3d11VideoBridge());
    }
    return startAndroidTestHost(
      root,
      platform,
      host: host as AndroidPlaybackWindowAdapter,
      surface: AndroidVideoSurfaceAdapter(),
      route: AndroidAudioRouteAdapter(),
    );
  }

  return (root: root, platform: platform, host: host, material: material, start: start);
}
