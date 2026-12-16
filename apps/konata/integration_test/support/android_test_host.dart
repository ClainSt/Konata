import 'dart:io';

import 'package:konata/bootstrap/android_platform_bridges.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 移动端使用独立临时根和内存数据库，保持真实渲染、音频与画中画通道。
Future<KonataBootstrapContext> startAndroidTestHost(
  Directory root,
  KonataPlatform platform, {
  required AndroidPlaybackWindowAdapter host,
  required AndroidVideoSurfaceAdapter surface,
  required AndroidAudioRouteAdapter route,
}) => KonataBootstrapContext.initialize(
  platform: platform,
  storageRoot: PortableStorageRootService(overrideRootPath: root.path),
  secureStorage: InMemorySecureStorage(),
  filePicker: const NoopFilePickerPort(),
  backupFilePort: const NoopBackupFilePort(),
  urlOpener: const NoopUrlOpenerPort(),
  hostWindow: host,
  androidSurfacePort: surface,
  androidAudioRoutePort: route,
  androidAudioFocusPort: AndroidAudioFocusAdapter(),
  androidMediaSessionPort: AndroidMediaSessionAdapter(),
  androidPipPort: AndroidPipAdapter(),
  useInMemoryDatabases: true,
  autoStartDetailWarmupAndBackfill: false,
  autoStartOngoingWorksSync: false,
);
