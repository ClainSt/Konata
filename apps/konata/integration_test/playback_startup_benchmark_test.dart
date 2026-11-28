import 'dart:async';
import 'dart:io';
import 'dart:ui' show FrameTiming;

import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

import 'support/playback_audit_webdav.dart';

/// 实际路由到播放器首帧及音频时钟推进。五轮交错采样，始终使用独立数据库与合成素材。
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('独立启播基准：本地与回环 WebDAV', (tester) async {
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
        : Directory(
            await (await createAndroidStorageRoot()).resolveAppRootPath(),
          );
    await parent.create(recursive: true);
    final root = await parent.createTemp('konata-startup-benchmark-');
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
    KonataBootstrapContext? boot;
    PlaybackAuditWebDav? server;
    ActiveVideoSessionManager? manager;
    AudioPlaybackController? audio;
    final samples = <Map<String, Object>>[];
    Future<void> until(bool Function() predicate, String reason) async {
      final timeout = Stopwatch()..start();
      while (!predicate() && timeout.elapsed < const Duration(seconds: 25)) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(predicate(), isTrue, reason: reason);
    }

    try {
      String fixture;
      if (windows) {
        fixture = const String.fromEnvironment('KONATA_PLAYBACK_FIXTURE');
        expect(fixture, isNotEmpty);
      } else {
        const url = String.fromEnvironment('KONATA_ANDROID_AUDIT_URL');
        expect(url, startsWith('http://127.0.0.1:'));
        fixture = '${root.path}/fixture';
        final http = HttpClient()
          ..connectionTimeout = const Duration(seconds: 10);
        try {
          for (final name in ['01.mkv', '01.sc.ass', 'CD/01.flac']) {
            final file = File('$fixture/$name');
            await file.parent.create(recursive: true);
            final response = await (await http.getUrl(
              Uri.parse('$url/media/$name'),
            )).close();
            expect(response.statusCode, 200);
            await response.pipe(file.openWrite());
          }
        } finally {
          http.close(force: true);
        }
      }
      server = await PlaybackAuditWebDav.start(fixture, includeVideo: true);
      final bootstrap = await KonataBootstrapContext.initialize(
        platform: platform,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        filePicker: const NoopFilePickerPort(),
        backupFilePort: const NoopBackupFilePort(),
        urlOpener: const NoopUrlOpenerPort(),
        hostWindow: host,
        desktopSurfaceBridge: windows ? WindowsD3d11VideoBridge() : null,
        desktopProfileDelegate: windows
            ? createWindowsMpvProfileDelegate()
            : null,
        legacyCodePageDecoder: windows ? windowsLegacyCodePageDecoder : null,
        androidSurfacePort: windows ? null : AndroidVideoSurfaceAdapter(),
        androidAudioRoutePort: windows ? null : AndroidAudioRouteAdapter(),
        androidAudioFocusPort: windows ? null : AndroidAudioFocusAdapter(),
        androidMediaSessionPort: windows ? null : AndroidMediaSessionAdapter(),
        androidPipPort: windows ? null : AndroidPipAdapter(),
        useInMemoryDatabases: true,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      boot = bootstrap;
      final db = bootstrap.databases.library;
      for (final kind in [MediaSourceKind.local, MediaSourceKind.webdav]) {
        final name = kind.name;
        final sourceId = SourceId.trusted('startup-source-$name');
        final workId = WorkId.trusted('startup-work-$name');
        final episodeId = EpisodeId.trusted('startup-episode-$name');
        db.mediaSources.upsert(
          MediaSourceRecord(
            id: sourceId,
            kind: kind,
            label: '合成夹具 $name',
            location: kind == MediaSourceKind.local
                ? fixture
                : server.rootUri.toString(),
            createdAtMs: 1,
            updatedAtMs: 1,
          ),
        );
        db.works.upsert(
          WorkRecord(
            id: workId,
            title: '启播采样 $name',
            tmdbMediaType: TmdbMediaType.tv,
            scrapeStatus: ScrapeStatus.matched,
            updatedAtMs: 1,
          ),
        );
        db.episodes.upsert(
          EpisodeRecord(
            id: episodeId,
            workId: workId,
            seasonNumber: 1,
            episodeNumber: 1,
            category: EpisodeCategory.main,
            title: '01',
            updatedAtMs: 1,
          ),
        );
        for (final (type, path, asset) in [
          ('video', '01.mkv', AssetKind.video),
          ('audio', 'CD/01.flac', AssetKind.cdAlbum),
        ]) {
          final file = File('$fixture/$path');
          db.mediaVariants.upsert(
            MediaVariantRecord(
              id: VariantId.trusted('startup-$type-$name'),
              workId: workId,
              episodeId: asset == AssetKind.video ? episodeId : null,
              sourceId: sourceId,
              relativePath: path,
              fileName: file.uri.pathSegments.last,
              fileSize: await file.length(),
              assetKind: asset,
              updatedAtMs: 1,
            ),
          );
        }
      }
      await tester.pumpWidget(
        KonataBootstrapApp(
          bootstrap: bootstrap,
          platformLabel: platform.name,
          windowHost: windows
              ? WindowsWindowHost(materialController: material!)
              : null,
        ),
      );
      await until(
        () => find.byType(KonataAdaptiveShell).evaluate().isNotEmpty,
        '主界面未就绪',
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(KonataAdaptiveShell)),
      );
      final navigator = container.read(appNavigatorProvider);
      final sessions = container.read(activeVideoSessionManagerProvider);
      final player = container.read(audioPlaybackControllerProvider);
      manager = sessions;
      audio = player;
      final prefs = container.read(videoPlaybackPreferencesStoreProvider);
      prefs.setVolumeAndMute(volume: 0.05);
      await player.setVolume(5);
      final pipeline = prefs.read().qualityConfig.outputPipelineMode.name;
      for (var round = 0; round < 5; round++) {
        for (final name
            in round.isEven ? ['local', 'webdav'] : ['webdav', 'local']) {
          final work = WorkId.trusted('startup-work-$name');
          final variant = VariantId.trusted('startup-video-$name');
          final rangesBefore = server.rangeRequests;
          final watch = Stopwatch()..start();
          final firstFrame = Completer<int>();
          void observe() {
            if (sessions.controller?.state.currentVariant.id == variant &&
                sessions.controller?.state.hasFirstFrame == true &&
                !firstFrame.isCompleted) {
              firstFrame.complete(watch.elapsedMicroseconds);
            }
          }

          final frames = <FrameTiming>[];
          void timing(List<FrameTiming> batch) => frames.addAll(batch);
          sessions.addListener(observe);
          binding.addTimingsCallback(timing);
          final route = navigator.openVideoPlayer(
            workId: work,
            episodeId: EpisodeId.trusted('startup-episode-$name'),
            variantId: variant,
          );
          int videoUs;
          try {
            await until(() => firstFrame.isCompleted, '视频首帧失败 $name');
            videoUs = await firstFrame.future;
            await until(
              () =>
                  (sessions.controller?.positionNotifier.value.inMilliseconds ??
                      0) >
                  100,
              '视频解码时钟未推进 $name',
            );
            expect(sessions.controller!.state.currentVariant.id, variant);
            final backend = sessions.controller!.state.renderBackend;
            expect(backend, isNotEmpty);
            // 等待引擎尾批帧时间，单独统计首帧及路由渲染耗时。
            await Future<void>.delayed(const Duration(milliseconds: 650));
            samples.add({
              'round': round,
              'source': name,
              'media': 'video',
              'first_frame_us': videoUs,
              'pipeline': pipeline,
              'backend': backend,
              'ranges': server.rangeRequests - rangesBefore,
              'build_us': [
                for (final f in frames) f.buildDuration.inMicroseconds,
              ],
              'raster_us': [
                for (final f in frames) f.rasterDuration.inMicroseconds,
              ],
            });
          } finally {
            sessions.removeListener(observe);
            binding.removeTimingsCallback(timing);
            await sessions.closeActiveSession();
            await navigator.pop();
            await route;
            await until(
              () =>
                  !sessions.hasActiveSession &&
                  find.byType(EmbeddedVideoPage).evaluate().isEmpty,
              '视频关闭失败',
            );
            await until(
              () => bootstrap.streamBridge.activeSessionCount == 0,
              '流会话泄漏',
            );
          }

          final audioVariant = VariantId.trusted('startup-audio-$name');
          final audioRangesBefore = server.rangeRequests;
          final audioWatch = Stopwatch()..start();
          final progress = Completer<int>();
          void observeAudio() {
            if (player.snapshot.currentItem?.variantId == audioVariant &&
                player.playingListenable.value &&
                player.positionListenable.value.inMilliseconds > 100 &&
                !progress.isCompleted) {
              progress.complete(audioWatch.elapsedMicroseconds);
            }
          }

          player.positionListenable.addListener(observeAudio);
          final audioRoute = navigator.openAudioPlayer(
            workId: work,
            variantId: audioVariant,
            initialPositionSeconds: 0,
          );
          try {
            await until(() => progress.isCompleted, '音频解码时钟未推进 $name');
            expect(player.currentTrackDurationSeconds, greaterThan(0));
            samples.add({
              'round': round,
              'source': name,
              'media': 'audio',
              'first_progress_over_100ms_us': await progress.future,
              'ranges': server.rangeRequests - audioRangesBefore,
            });
          } finally {
            player.positionListenable.removeListener(observeAudio);
            await player.stopAndClose();
            await navigator.pop();
            await audioRoute;
            await until(
              () =>
                  !player.activeListenable.value &&
                  find.byType(ImmersiveAudioPage).evaluate().isEmpty,
              '音频关闭失败',
            );
            await until(
              () => bootstrap.streamBridge.activeSessionCount == 0,
              '音频流会话泄漏',
            );
          }
        }
      }
      expect(samples, hasLength(20));
      expect(server.rangeRequests, greaterThan(0));
      expect(server.methods.difference({'HEAD', 'GET', 'PROPFIND'}), isEmpty);
      expect(tester.takeException(), isNull);
      binding.reportData = {
        'platform': platform.name,
        'samples': samples,
        'fixture': 'synthetic',
        'measurement':
            'in-process session restart; first round includes first use, not OS cold start',
      };
      debugPrint('STARTUP_BENCHMARK: ${binding.reportData}');
    } finally {
      if (audio?.activeListenable.value == true) await audio!.stopAndClose();
      if (manager?.hasActiveSession == true) {
        await manager!.closeActiveSession();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await boot?.dispose();
      await server?.close();
      if (windows) await host.exitDesktopMiniWindow();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 6)));
}
