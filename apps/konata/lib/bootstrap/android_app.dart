import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'android_platform_bridges.dart';
import 'app_bootstrap.dart';
import 'host_storage_adapters.dart';

/// 启动 Konata v3 Android 专用极薄组装壳（严禁引入任何桌面端插件与 Win32 依赖）。
///
/// 根据当前屏幕最短边自动识别手机（`< 600dp`）或平板（`>= 600dp`）形态，
/// 注入应用支持目录及 Android 底层视频表面、音频路由、音频焦点、原生画中画、
/// 系统通知栏媒体会话与相册发布桥接器。
Future<void> runAndroidKonataApp() async {
  WidgetsFlutterBinding.ensureInitialized();

  final platform = detectAndroidFormFactor(
    ui.PlatformDispatcher.instance.views,
  );
  final storageRoot = await createAndroidStorageRoot();
  const filePicker = HostFilePickerAdapter();
  final bootstrap = await KonataBootstrapContext.initialize(
    platform: platform,
    storageRoot: storageRoot,
    secureStorage: const FlutterSecureStorageAdapter(),
    filePicker: filePicker,
    backupFilePort: filePicker,
    hostWindow: AndroidPlaybackWindowAdapter(),
    androidSurfacePort: AndroidVideoSurfaceAdapter(),
    androidAudioRoutePort: AndroidAudioRouteAdapter(),
    androidMediaSessionPort: AndroidMediaSessionAdapter(),
    androidAudioFocusPort: AndroidAudioFocusAdapter(),
    androidPipPort: AndroidPipAdapter(),
    mediaStorePublisher: const AndroidMediaStorePublisher(),
    pickShaderFiles: filePicker.pickShaderFiles,
  );

  runApp(
    KonataBootstrapApp(
      bootstrap: bootstrap,
      platformLabel: platform == KonataPlatform.androidTablet
          ? 'Android 平板'
          : 'Android 手机',
    ),
  );
}

/// 从物理显示屏识别设备形态，兼容窗口尺寸仅用于页面排版。
KonataPlatform detectAndroidFormFactor(Iterable<ui.FlutterView> views) {
  if (views.isEmpty) {
    return KonataPlatform.androidPhone;
  }
  final view = views.first;
  // 兼容模式下 Flutter 窗口可能被缩成竖屏，设备形态应依据实际显示屏。
  final display = view.display;
  final dpr = display.devicePixelRatio;
  if (dpr <= 0) {
    return KonataPlatform.androidPhone;
  }
  final logicalSize = display.size / dpr;
  return logicalSize.shortestSide >= KonataAdaptiveTokens.tabletBreakpoint
      ? KonataPlatform.androidTablet
      : KonataPlatform.androidPhone;
}
