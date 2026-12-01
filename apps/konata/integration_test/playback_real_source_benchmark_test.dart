import 'dart:async';
import 'dart:io';
import 'dart:ui' show FrameTiming;

import 'package:engine_playback/engine_playback.dart' show EmbeddedMpvSession;
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:feature_scan_viewer/feature_scan_viewer.dart';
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

import 'support/floating_resize_benchmark.dart';
import 'support/supplementary_asset_benchmark.dart';

/// 真实媒体的只读扫描、首帧、跳转与音频进度采样。路径仅由测试参数指定。
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('实际媒体源扫描与播放基准', (tester) async {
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
    final root = await parent.createTemp('konata-real-source-benchmark-');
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
    ActiveVideoSessionManager? manager;
    AudioPlaybackController? audio;
    final samples = <Map<String, Object>>[];
    final failures = <Map<String, String>>[];
    final selected = <String, ScannedFileEntry>{};
    final sources = <String, MediaSourceRecord>{};
    const rounds = int.fromEnvironment('KONATA_REAL_ROUNDS', defaultValue: 5);
    const webdavOnly = bool.fromEnvironment('KONATA_REAL_WEBDAV_FUNCTION');
    List<String> sourceOrder(int round) => webdavOnly
        ? const ['webdav']
        : round.isEven
        ? const ['local', 'webdav']
        : const ['webdav', 'local'];

    Future<void> until(
      bool Function() predicate,
      String reason, {
      int seconds = 45,
    }) async {
      final timeout = Stopwatch()..start();
      while (!predicate() && timeout.elapsed < Duration(seconds: seconds)) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      if (!predicate()) throw StateError(reason);
    }

    void fail(String source, String stage, Object error) {
      final entry = {
        'source': source,
        'stage': stage,
        'error': error.toString(),
      };
      failures.add(entry);
      debugPrint('REAL_SOURCE_FAILURE: $entry');
    }

    try {
      var local = const String.fromEnvironment('KONATA_REAL_LOCAL');
      const dav = String.fromEnvironment('KONATA_REAL_WEBDAV');
      const scanRoot = String.fromEnvironment('KONATA_REAL_WEBDAV_SCAN_ROOT');
      if (!webdavOnly) expect(local, isNotEmpty);
      if (!windows && !webdavOnly) {
        final expectedFolder = local.split('/').last;
        debugPrint('REAL_PICK_DIRECTORY: $expectedFolder');
        final selected = await const HostFilePickerAdapter().pickDirectory(
          dialogTitle: '选择动画测试目录（只读）',
        );
        expect(selected, isNotNull);
        final uri = Uri.parse(selected!);
        expect(uri.scheme, 'content');
        expect(uri.pathSegments.last, 'primary:$expectedFolder');
        local = selected;
      }
      expect(Uri.parse(dav).scheme, 'http');
      expect(scanRoot, isNotEmpty);
      expect(rounds, greaterThan(0));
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
      // 独立媒体源记录，不修改用户真实媒体库或凭据。
      for (final (name, kind, location) in [
        if (!webdavOnly) ('local', MediaSourceKind.local, local),
        ('webdav', MediaSourceKind.webdav, dav),
      ]) {
        final source = MediaSourceRecord(
          id: SourceId.trusted('real-audit-$name'),
          kind: kind,
          label: name,
          location: location,
          username: kind == MediaSourceKind.webdav ? 'anonymous' : null,
          createdAtMs: 1,
          updatedAtMs: 1,
        );
        sources[name] = source;
        db.mediaSources.upsert(source);
      }

      final files = <String, List<ScannedFileEntry>>{};
      for (var round = 0; round < rounds; round++) {
        for (final name in sourceOrder(round)) {
          if (failures.any(
            (x) => x['source'] == name && x['stage'] == 'scan',
          )) {
            continue;
          }
          final source = sources[name]!;
          final gateway = await bootstrap.gatewayFactory.create(
            source.toReadView(),
          );
          try {
            final watch = Stopwatch()..start();
            final result = await const DirectoryScanner().scan(
              gateway,
              scanRoots: name == 'local' ? const [] : [scanRoot],
              enableSnapshotReuse: false,
              enableCheckpointResume: false,
            );
            final elapsed = watch.elapsedMicroseconds;
            if (result.cancelled || result.files.isEmpty) {
              throw StateError('目录未产生可访问媒体：${result.scannedDirectories} 个目录');
            }
            final video = result.files
                .where((e) => e.assetKind == AssetKind.video)
                .length;
            final cds = result.files
                .where((e) => e.assetKind == AssetKind.cdAlbum)
                .length;
            samples.add({
              'source': name,
              'round': round,
              'media': 'scan',
              'elapsed_us': elapsed,
              'directories': result.scannedDirectories,
              'files': result.files.length,
              'videos': video,
              'audio_files': cds,
            });
            files[name] = result.files;
            debugPrint('REAL_SCAN: ${samples.last}');
          } catch (error) {
            fail(name, 'scan', error);
          } finally {
            await gateway.close();
          }
        }
      }

      // 按完整文件名和大小匹配同一物理剧集。
      final localVideos = (files['local'] ?? const <ScannedFileEntry>[])
          .where((f) => f.assetKind == AssetKind.video)
          .toList();
      final remoteVideos = (files['webdav'] ?? const <ScannedFileEntry>[])
          .where((f) => f.assetKind == AssetKind.video)
          .toList();
      localVideos.sort((a, b) => a.relativePath.compareTo(b.relativePath));
      remoteVideos.sort((a, b) => a.relativePath.compareTo(b.relativePath));
      for (final file in localVideos) {
        final matches = remoteVideos.where(
          (r) => r.fileName == file.fileName && r.fileSize == file.fileSize,
        );
        if (matches.isNotEmpty) {
          selected['local'] = file;
          selected['webdav'] = matches.first;
          break;
        }
      }
      if (localVideos.isNotEmpty) {
        selected.putIfAbsent('local', () => localVideos.first);
      }
      if (webdavOnly) {
        // 独立功能验收选作品根目录内的正片，避免误选特典短视频。
        final main = remoteVideos.where(
          (file) =>
              file.relativePath.startsWith('$scanRoot/') &&
              !file.relativePath.substring(scanRoot.length + 1).contains('/'),
        );
        expect(main, isNotEmpty, reason: '真实作品根目录缺少正片');
        selected['webdav'] = main.first;
      } else if (remoteVideos.isNotEmpty) {
        // 本地存储不可读时仍独立测试远程源。
        selected.putIfAbsent('webdav', () => remoteVideos.first);
      }
      if (selected.isEmpty) throw StateError('两个实际媒体源均无可播放视频');
      for (final entry in selected.entries) {
        final name = entry.key;
        final file = entry.value;
        final work = WorkId.trusted('startup-work-$name');
        final episode = EpisodeId.trusted('startup-episode-$name');
        db.works.upsert(
          WorkRecord(
            id: work,
            title: '实际媒体启播 $name',
            tmdbMediaType: TmdbMediaType.tv,
            scrapeStatus: ScrapeStatus.matched,
            updatedAtMs: 1,
          ),
        );
        db.episodes.upsert(
          EpisodeRecord(
            id: episode,
            workId: work,
            seasonNumber: 1,
            episodeNumber: 1,
            category: EpisodeCategory.main,
            title: '01',
            updatedAtMs: 1,
          ),
        );
        db.mediaVariants.upsert(
          MediaVariantRecord(
            id: VariantId.trusted('startup-video-$name'),
            workId: work,
            episodeId: episode,
            sourceId: sources[name]!.id,
            relativePath: file.relativePath,
            fileName: file.fileName,
            fileSize: file.fileSize,
            assetKind: AssetKind.video,
            externalSubtitles: file.externalSubtitles,
            updatedAtMs: 1,
          ),
        );
        debugPrint(
          'REAL_SELECTED: $name ${file.fileName} ${file.fileSize} bytes',
        );
      }

      final cds =
          (files['webdav'] ?? const <ScannedFileEntry>[])
              .where(
                (f) =>
                    f.assetKind == AssetKind.cdAlbum &&
                    f.fileName.toLowerCase().endsWith('.flac') &&
                    f.fileSize > 0,
              )
              .toList()
            ..sort((a, b) => a.relativePath.compareTo(b.relativePath));
      if (cds.isNotEmpty) {
        final file = cds.first;
        db.mediaVariants.upsert(
          MediaVariantRecord(
            id: const VariantId.trusted('startup-audio-webdav'),
            workId: const WorkId.trusted('startup-work-webdav'),
            sourceId: sources['webdav']!.id,
            relativePath: file.relativePath,
            fileName: file.fileName,
            fileSize: file.fileSize,
            assetKind: AssetKind.cdAlbum,
            updatedAtMs: 1,
          ),
        );
        debugPrint(
          'REAL_SELECTED_AUDIO: ${file.fileName} ${file.fileSize} bytes',
        );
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
      for (var round = 0; round < rounds; round++) {
        for (final name in sourceOrder(round)) {
          if (!selected.containsKey(name)) continue;
          // 每轮从零启播，不继承上一轮跳转断点。
          bootstrap.databases.userState.playbackRecords.clearAll(
            deletedAtMs: DateTime.now().millisecondsSinceEpoch,
          );
          final work = WorkId.trusted('startup-work-$name');
          final variant = VariantId.trusted('startup-video-$name');
          final frames = <FrameTiming>[];
          final watch = Stopwatch()..start();
          final firstFrame = Completer<int>();
          void observe() {
            if (sessions.controller?.state.currentVariant.id == variant &&
                sessions.controller?.state.hasFirstFrame == true &&
                !firstFrame.isCompleted) {
              firstFrame.complete(watch.elapsedMicroseconds);
            }
          }

          void timing(List<FrameTiming> batch) => frames.addAll(batch);
          sessions.addListener(observe);
          binding.addTimingsCallback(timing);
          final route = navigator.openVideoPlayer(
            workId: work,
            episodeId: EpisodeId.trusted('startup-episode-$name'),
            variantId: variant,
          );
          try {
            await until(() => firstFrame.isCompleted, '视频首帧未就绪');
            final first = await firstFrame.future;
            await until(() {
              final pos = bootstrap.playbackEngine.activeNativeClient
                  ?.getPropertyDouble('time-pos');
              return pos != null && pos > 0.1 && pos < 5;
            }, 'Video must start from zero and advance on the native clock');
            final ctl = sessions.controller!;
            expect(ctl.state.currentVariant.id, variant);
            await until(
              () => ctl.durationNotifier.value.inSeconds > 120,
              '真实正片时长未就绪',
            );
            final duration = ctl.durationNotifier.value.inSeconds;
            // 跳转必须由原生时钟确认推进，不能仅更新界面。
            const target = 60.0;
            final seekWatch = Stopwatch()..start();
            await ctl.seekToSeconds(target);
            await until(() {
              final pos = bootstrap.playbackEngine.activeNativeClient
                  ?.getPropertyDouble('time-pos');
              return pos != null && pos > target + 0.1 && pos < target + 8;
            }, '实际解码时钟未确认跳转');
            final seekUs = seekWatch.elapsedMicroseconds;
            await Future<void>.delayed(const Duration(milliseconds: 800));
            final result = {
              'round': round,
              'source': name,
              'media': 'video',
              'first_frame_us': first,
              'seek_60s_us': seekUs,
              'duration_seconds': duration,
              'backend': ctl.state.renderBackend,
              'pipeline': pipeline,
              'bytes': selected[name]!.fileSize,
              'subtitle_count': selected[name]!.externalSubtitles.length,
              'build_us': [
                for (final f in frames) f.buildDuration.inMicroseconds,
              ],
              'raster_us': [
                for (final f in frames) f.rasterDuration.inMicroseconds,
              ],
            };
            samples.add(result);
            debugPrint(
              'REAL_VIDEO: $name round=$round first=$first seek=$seekUs duration=$duration',
            );
          } catch (error) {
            fail(name, 'video', error);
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

          if (name != 'webdav' || cds.isEmpty) continue;
          const audioVariant = VariantId.trusted('startup-audio-webdav');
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
            await until(() => progress.isCompleted, '真实 FLAC 播放时钟未推进');
            expect(player.currentTrackDurationSeconds, greaterThan(0));
            final us = await progress.future;
            samples.add({
              'round': round,
              'source': name,
              'media': 'audio',
              'first_progress_over_100ms_us': us,
              'duration_seconds': player.currentTrackDurationSeconds,
              'bytes': cds.first.fileSize,
            });
            debugPrint('REAL_AUDIO: $name round=$round first=$us');
          } catch (error) {
            fail(name, 'audio', error);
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
      if (const bool.fromEnvironment('KONATA_REAL_MINI') &&
          selected.containsKey('local')) {
        const work = WorkId.trusted('startup-work-local');
        const variant = VariantId.trusted('startup-video-local');
        bootstrap.databases.userState.playbackRecords.clearAll(
          deletedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
        final route = navigator.openVideoPlayer(
          workId: work,
          episodeId: const EpisodeId.trusted('startup-episode-local'),
          variantId: variant,
        );
        var collapsed = false;
        try {
          await until(
            () =>
                sessions.controller?.state.hasFirstFrame == true &&
                (bootstrap.playbackEngine.activeNativeClient?.getPropertyDouble(
                          'time-pos',
                        ) ??
                        0) >
                    .1,
            '小窗实播首帧未就绪',
          );
          final ctl = sessions.controller!;
          final client = bootstrap.playbackEngine.activeNativeClient;
          final collapse = find
              .byKey(const ValueKey('video_collapse_button'))
              .hitTestable();
          await until(() => collapse.evaluate().isNotEmpty, '小窗入口未出现');
          await tester.tap(collapse);
          await until(
            () =>
                sessions.shouldShowFloatingMiniPlayer &&
                find
                    .byKey(const ValueKey('video_floating_mini_player'))
                    .evaluate()
                    .isNotEmpty,
            '应用内小窗未出现',
          );
          collapsed = true;
          await route;
          expect(bootstrap.playbackEngine.activeNativeClient, same(client));
          Future<void> resize() async {
            samples.addAll(
              await sampleFloatingResize(
                tester: tester,
                binding: binding,
                controller: ctl,
                touch: !windows,
                nativeClient: () => bootstrap.playbackEngine.activeNativeClient,
                nativePosition: () => bootstrap
                    .playbackEngine
                    .activeNativeClient
                    ?.getPropertyDouble('time-pos'),
              ),
            );
          }

          if (const bool.fromEnvironment('KONATA_PROFILE_SURFACE')) {
            EmbeddedMpvSession.drainAndroidSurfaceProfileSamples();
            await resize();
            final events =
                EmbeddedMpvSession.drainAndroidSurfaceProfileSamples();
            expect(
              events.any((e) => e['name'] == 'Konata.Surface.resize'),
              isTrue,
              reason: '未采集原生尺寸更新耗时',
            );
            binding.reportData = {'surface_trace': events};
          } else {
            await resize();
          }
        } catch (error) {
          fail('local', 'mini_resize', error);
        } finally {
          await sessions.closeActiveSession();
          if (!collapsed) await navigator.pop();
          await route;
          await until(
            () =>
                !sessions.hasActiveSession &&
                bootstrap.streamBridge.activeSessionCount == 0,
            '小窗实播会话未释放',
          );
        }
      }
      if (const bool.fromEnvironment('KONATA_REAL_ASSETS')) {
        for (final name in sourceOrder(0)) {
          if (!files.containsKey(name)) continue;
          try {
            await sampleSupplementaryAssets(
              name: name,
              source: sources[name]!.toReadView(),
              files: files[name]!,
              gatewayFactory: bootstrap.gatewayFactory,
              thumbnails: container.read(scanThumbnailSchedulerProvider),
              lightbox: container.read(scanLightboxLoaderProvider),
              samples: samples,
              fail: fail,
              rounds: rounds,
            );
          } catch (error) {
            fail(name, 'supplementary_assets', error);
          }
        }
      }
      expect(tester.takeException(), isNull);
      binding.reportData = {
        ...?binding.reportData,
        'platform': platform.name,
        'samples': samples,
        'failures': failures,
        'fixture': 'real_media_read_only',
        'selected_files': {
          for (final e in selected.entries)
            e.key: {'name': e.value.fileName, 'bytes': e.value.fileSize},
        },
        'rounds_requested': rounds,
        'scan_scope': {'local': local, 'webdav': scanRoot},
      };
      debugPrint(
        'REAL_SOURCE_SUMMARY: samples=${samples.length} failures=${failures.length}',
      );
      expect(failures, isEmpty, reason: '真实媒体验证存在失败');
      if (webdavOnly) {
        for (final media in ['scan', 'video', 'audio', 'scan_image']) {
          expect(
            samples.any(
              (row) => row['source'] == 'webdav' && row['media'] == media,
            ),
            isTrue,
            reason: '真实远程功能缺少 $media 实证',
          );
        }
      }
    } finally {
      if (audio?.activeListenable.value == true) await audio!.stopAndClose();
      if (manager?.hasActiveSession == true) {
        await manager!.closeActiveSession();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await boot?.dispose();
      if (windows) await host.exitDesktopMiniWindow();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 18)));
}
