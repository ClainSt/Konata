import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/large_track_runtime_audit.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('Android 真实 60 字幕与 20 音轨搜索切换', (tester) async {
    expect(Platform.isAndroid, isTrue);
    const fixtureUrl = String.fromEnvironment('KONATA_ANDROID_AUDIT_URL');
    expect(fixtureUrl, startsWith('http://127.0.0.1:'));
    final parent = Directory(
      await (await createAndroidStorageRoot()).resolveAppRootPath(),
    );
    await parent.create(recursive: true);
    final root = await parent.createTemp('konata-multitrack-audit-');
    final surface = AndroidVideoSurfaceAdapter();
    final route = AndroidAudioRouteAdapter();
    final host = AndroidPlaybackWindowAdapter();
    final http = HttpClient()..connectionTimeout = const Duration(seconds: 10);
    KonataBootstrapContext? boot;
    try {
      final mediaDir = Directory('${root.path}/media')..createSync();
      final media = File('${mediaDir.path}/01.mkv');
      final response = await (await http.getUrl(
        Uri.parse('$fixtureUrl/media/01.mkv'),
      )).close();
      expect(response.statusCode, 200);
      await response.pipe(media.openWrite());
      final view = binding.platformDispatcher.views.first;
      final platform =
          view.physicalSize.shortestSide / view.devicePixelRatio >= 600
          ? KonataPlatform.androidTablet
          : KonataPlatform.androidPhone;
      boot = await KonataBootstrapContext.initialize(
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
      final result = await auditLargeTrackRuntime(
        tester: tester,
        bootstrap: boot,
        app: KonataBootstrapApp(bootstrap: boot, platformLabel: platform.name),
        media: media,
        capture: (stage) async {
          final shot = await (await http.getUrl(
            Uri.parse('$fixtureUrl/capture/$stage'),
          )).close();
          expect(
            shot.statusCode,
            200,
            reason: await utf8.decoder.bind(shot).join(),
          );
        },
      );
      binding.reportData = result;
      debugPrint('MULTITRACK_RUNTIME_EVIDENCE: $result');
    } finally {
      await boot?.dispose();
      if (boot == null) {
        route.dispose();
        await surface.dispose();
      }
      http.close(force: true);
      await host.setPreferredLandscape(false);
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
