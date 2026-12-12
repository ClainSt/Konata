import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:engine_playback/engine_playback.dart'
    show LibMpvSoftwareFrameSource;
import 'package:engine_sources/engine_sources.dart';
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

import 'support/real_webdav_audio_lifecycle.dart';
import 'support/real_webdav_read_gate.dart';

Map<String, (int, DateTime)> _sourceStats(Directory source) {
  final result = <String, (int, DateTime)>{};
  for (final entry in source.listSync(recursive: true, followLinks: false)) {
    if (entry is! File) continue;
    final stat = entry.statSync();
    result[entry.path] = (stat.size, stat.modified);
  }
  return result;
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('真实视频连续跨会话续播与资源释放', (tester) async {
    const videoRemote = bool.fromEnvironment('KONATA_REAL_WEBDAV_LIFECYCLE');
    const audioOnly = bool.fromEnvironment(
      'KONATA_REAL_WEBDAV_AUDIO_LIFECYCLE',
    );
    const resilience = bool.fromEnvironment('KONATA_REAL_WEBDAV_RESILIENCE');
    expect(!resilience || (videoRemote && !audioOnly), isTrue);
    const remote = videoRemote || audioOnly;
    expect(videoRemote && audioOnly, isFalse);
    const dav = String.fromEnvironment('KONATA_REAL_WEBDAV');
    const scanRoot = String.fromEnvironment('KONATA_REAL_WEBDAV_SCAN_ROOT');
    const sourcePath = String.fromEnvironment('KONATA_LOCAL_LIFECYCLE_ROOT');
    final windows = Platform.isWindows;
    expect(windows || (remote && Platform.isAndroid), isTrue);
    final view = binding.platformDispatcher.views.first;
    final platform = windows
        ? KonataPlatform.windows
        : view.physicalSize.shortestSide / view.devicePixelRatio >= 600
        ? KonataPlatform.androidTablet
        : KonataPlatform.androidPhone;
    final source = remote ? null : Directory(sourcePath);
    if (remote) {
      final uri = Uri.parse(dav);
      expect(uri.scheme, 'http');
      expect(uri.host, '127.0.0.1');
      expect(scanRoot, isNotEmpty);
    } else {
      expect(sourcePath, isNotEmpty);
      expect(source!.existsSync(), isTrue);
    }
    final before = remote ? null : _sourceStats(source!);
    if (!remote) expect(before, isNotEmpty);
    final parent = windows
        ? File(Platform.resolvedExecutable).parent
        : Directory(
            await (await createAndroidStorageRoot()).resolveAppRootPath(),
          );
    await parent.create(recursive: true);
    final root = await parent.createTemp('konata-media-lifecycle-');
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
    RealWebdavReadGate? readGate;
    KonataBootstrapContext? boot;
    ActiveVideoSessionManager? manager;
    final evidence = <Map<String, Object>>[];
    Map<String, Object>? interruption;

    Future<void> until(
      bool Function() predicate,
      String reason, {
      int seconds = 45,
    }) async {
      final watch = Stopwatch()..start();
      while (!predicate() && watch.elapsed < Duration(seconds: seconds)) {
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      expect(predicate(), isTrue, reason: reason);
    }

    try {
      if (resilience) readGate = await RealWebdavReadGate.start(Uri.parse(dav));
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
        useInMemoryDatabases: false,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      boot = bootstrap;
      final db = bootstrap.databases.library;
      final records = bootstrap.databases.userState.playbackRecords;
      const sourceId = SourceId.trusted('lifecycle-local');
      const workId = WorkId.trusted('lifecycle-work');
      final sourceRecord = MediaSourceRecord(
        id: sourceId,
        kind: remote ? MediaSourceKind.webdav : MediaSourceKind.local,
        label: remote ? '真实只读远程源' : '真实只读本地源',
        location: remote ? readGate?.rootUri.toString() ?? dav : source!.path,
        username: remote ? 'anonymous' : null,
        createdAtMs: 1,
        updatedAtMs: 1,
      );
      db.mediaSources.upsert(sourceRecord);
      final gateway = await bootstrap.gatewayFactory.create(
        sourceRecord.toReadView(),
      );
      late DirectoryScanResult scan;
      try {
        scan = await const DirectoryScanner().scan(
          gateway,
          scanRoots: audioOnly
              ? ['$scanRoot/CDs']
              : remote
              ? [scanRoot]
              : const [],
          enableSnapshotReuse: false,
          enableCheckpointResume: false,
        );
      } finally {
        await gateway.close();
      }
      expect(scan.cancelled, isFalse);
      if (audioOnly) {
        binding.reportData = await verifyRealWebdavAudioLifecycle(
          tester: tester,
          bootstrap: bootstrap,
          source: sourceRecord,
          files: scan.files,
          platform: platform,
          hostApp: KonataBootstrapApp(
            bootstrap: bootstrap,
            platformLabel: platform.name,
            windowHost: windows
                ? WindowsWindowHost(materialController: material!)
                : null,
          ),
        );
        return;
      }
      final candidates =
          scan.files
              .where((f) => f.assetKind == AssetKind.video && f.fileSize > 0)
              .toList()
            ..sort((a, b) => a.relativePath.compareTo(b.relativePath));
      expect(candidates.length, greaterThanOrEqualTo(2));
      final List<ScannedFileEntry> videos;
      if (remote) {
        // 真实正片和特典分属不同目录；避免将预告等短片选入续播验证。
        final main = candidates.where(
          (file) =>
              file.relativePath.startsWith('$scanRoot/') &&
              !file.relativePath.substring(scanRoot.length + 1).contains('/'),
        );
        final extra = candidates.where(
          (file) =>
              file.relativePath.startsWith('$scanRoot/SPs/') &&
              file.fileSize > 64 * 1024 * 1024,
        );
        expect(main.length, greaterThanOrEqualTo(2));
        expect(extra, isNotEmpty);
        videos = [...main.take(2), extra.first];
      } else {
        videos = candidates.take(3).toList();
      }
      // 仅列举选中媒体所在目录，核对远程源的文件大小与服务端版本元数据。
      Future<Map<String, (int, DateTime?, String?)>> remoteStats() async {
        final check = await bootstrap.gatewayFactory.create(
          sourceRecord.toReadView(),
        );
        try {
          final paths = videos.map((file) => file.relativePath).toSet();
          final parents = paths
              .map((path) => path.substring(0, path.lastIndexOf('/')))
              .toSet();
          final result = <String, (int, DateTime?, String?)>{};
          for (final parent in parents) {
            for (final entry in await check.listDirectory(parent)) {
              if (!entry.isDirectory && paths.contains(entry.relativePath)) {
                result[entry.relativePath] = (
                  entry.size,
                  entry.modifiedAt,
                  entry.etag,
                );
              }
            }
          }
          expect(result.length, videos.length);
          return result;
        } finally {
          await check.close();
        }
      }

      final remoteBefore = remote ? await remoteStats() : null;
      db.works.upsert(
        const WorkRecord(
          id: workId,
          title: '独立真实媒体生命周期验收',
          tmdbMediaType: TmdbMediaType.tv,
          scrapeStatus: ScrapeStatus.matched,
          updatedAtMs: 1,
        ),
      );
      EpisodeId episode(int i) => EpisodeId.trusted('lifecycle-episode-$i');
      VariantId variant(int i) => VariantId.trusted('lifecycle-video-$i');
      for (var i = 0; i < videos.length; i++) {
        final file = videos[i];
        db.episodes.upsert(
          EpisodeRecord(
            id: episode(i),
            workId: workId,
            seasonNumber: 1,
            episodeNumber: i + 1,
            category: remote && i == 2
                ? EpisodeCategory.extra
                : EpisodeCategory.main,
            extraType: remote && i == 2 ? ExtraKind.sp : null,
            title: '真实视频 ${i + 1}',
            updatedAtMs: 1,
          ),
        );
        db.mediaVariants.upsert(
          MediaVariantRecord(
            id: variant(i),
            workId: workId,
            episodeId: episode(i),
            sourceId: sourceId,
            relativePath: file.relativePath,
            fileName: file.fileName,
            fileSize: file.fileSize,
            assetKind: file.assetKind,
            externalSubtitles: file.externalSubtitles,
            updatedAtMs: 1,
          ),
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
        '独立宿主未挂载',
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(KonataAdaptiveShell)),
      );
      final navigator = container.read(appNavigatorProvider);
      final sessions = container.read(activeVideoSessionManagerProvider);
      manager = sessions;
      container
          .read(videoPlaybackPreferencesStoreProvider)
          .setVolumeAndMute(volume: 0, isMuted: true);
      final saved = <int, int>{};
      Object? retiredClient;
      final watch = Stopwatch()..start();
      // 常规两轮；独立韧性模式增加到十轮，保留全部原生时钟及释放断言。
      const laps = resilience ? 10 : 2;
      for (var lap = 0; lap < laps; lap++) {
        for (var i = 0; i < videos.length; i++) {
          final route = navigator.openVideoPlayer(
            workId: workId,
            episodeId: episode(i),
            variantId: variant(i),
          );
          try {
            await until(
              () =>
                  sessions.controller?.state.hasFirstFrame == true &&
                  sessions.controller?.state.currentVariant.id == variant(i),
              '指定真实物理视频未就绪',
            );
            final controller = sessions.controller!;
            final client = bootstrap.playbackEngine.activeNativeClient!;
            expect(client, isNot(same(retiredClient)));
            expect(bootstrap.playbackEngine.liveNativeClientCount, 1);
            if (remote) {
              expect(bootstrap.streamBridge.activeSessionCount, greaterThan(0));
            }
            await until(
              () => (client.getPropertyDouble('duration') ?? 0) > 45,
              '真实视频时长不足以完成独立续播场景',
            );
            final duration = client.getPropertyDouble('duration')!;
            final previous = saved[i];
            if (previous != null) {
              await until(
                () {
                  final position = client.getPropertyDouble('time-pos') ?? -1;
                  return position >= previous - 1.5 && position <= previous + 4;
                },
                '实际解码未从该分集独立保存的断点继续',
                seconds: 8,
              );
            } else {
              final target = math.min(25.0, duration * .3);
              await controller.seekToSeconds(target);
              await until(() {
                final position = client.getPropertyDouble('time-pos') ?? -1;
                return position >= target - 1 && position <= target + 4;
              }, '首次真实跳转未确认');
            }
            await controller.setPlaying(false);
            await until(
              () => client.getPropertyFlag('pause') == true,
              '原生暂停未确认',
            );
            final pausedAt = client.getPropertyDouble('time-pos')!;
            await Future<void>.delayed(const Duration(seconds: 1));
            expect(
              client.getPropertyDouble('time-pos'),
              closeTo(pausedAt, .25),
            );
            await controller.setPlaying(true);
            await until(
              () => (client.getPropertyDouble('time-pos') ?? 0) > pausedAt + 5,
              '持续真实解码时钟没有推进',
              seconds: 20,
            );
            expect(client.getPropertyFlag('pause'), isFalse);
            if (resilience && lap == 0 && i == 0) {
              final gate = readGate!;
              final lease =
                  bootstrap.playbackEngine.mainStreamLease!.leaseToken;
              final beforeBlocked = gate.blockedReadCount;
              final target = duration * .65;
              gate.holdReads();
              try {
                await controller.seekToSeconds(target);
                await until(
                  () => gate.blockedReadCount > beforeBlocked,
                  '远端真实 Range 字节未被隔离停顿',
                  seconds: 20,
                );
                await until(
                  () =>
                      client.getPropertyFlag('seeking') == true ||
                      client.getPropertyFlag('paused-for-cache') == true,
                  '实际原生播放未进入等待远端读取状态',
                  seconds: 10,
                );
                await Future<void>.delayed(const Duration(seconds: 2));
                expect(
                  client.getPropertyFlag('seeking') == true ||
                      client.getPropertyFlag('paused-for-cache') == true,
                  isTrue,
                );
                expect(
                  bootstrap.playbackEngine.activeNativeClient,
                  same(client),
                );
                expect(controller.state.errorMessage, isNull);
              } finally {
                gate.resumeReads();
              }
              await until(
                () =>
                    client.getPropertyFlag('seeking') != true &&
                    client.getPropertyFlag('paused-for-cache') != true &&
                    (client.getPropertyDouble('time-pos') ?? 0) > target + 1 &&
                    (client.getPropertyDouble('time-pos') ?? 0) < target + 12,
                '真实远端读取恢复后原生时钟未继续推进',
              );
              expect(bootstrap.playbackEngine.activeNativeClient, same(client));
              expect(
                bootstrap.playbackEngine.mainStreamLease!.leaseToken,
                lease,
              );
              expect(controller.state.errorMessage, isNull);
              interruption = {
                'blocked_reads': gate.blockedReadCount - beforeBlocked,
                'blocked_bytes': gate.blockedBytes,
                'seek_target_seconds': target,
                'resumed_seconds': client.getPropertyDouble('time-pos')!,
                'same_native_client': true,
                'same_stream_lease': true,
              };
              debugPrint(
                'REAL_WEBDAV_INTERRUPTION=${jsonEncode(interruption)}',
              );
            }
            await controller.setPlaying(false);
            await until(
              () => client.getPropertyFlag('pause') == true,
              '关闭前暂停未确认',
            );
            final finalPosition = client.getPropertyDouble('time-pos')!;
            expect(controller.state.currentEpisode.id, episode(i));
            expect(controller.state.errorMessage, isNull);
            // 后台页面暂停订阅仍需及时退出，不能占住下一次播放的独占句柄。
            if (resilience && lap == 0 && i < 2) {
              final paused = i == 0
                  ? client.events.listen((_) {})
                  : (client as LibMpvSoftwareFrameSource).softwareRenderUpdates
                        .listen((_) {});
              paused.pause();
              final closing = sessions.closeActiveSession();
              try {
                expect(
                  await closing.timeout(const Duration(seconds: 10)),
                  isTrue,
                  reason: '暂停订阅时仍应完成原生播放器释放',
                );
                expect(client.isDisposed, isTrue);
                expect(bootstrap.playbackEngine.liveNativeClientCount, 0);
              } finally {
                await paused.cancel();
              }
            } else {
              expect(await sessions.closeActiveSession(), isTrue);
            }
            expect(await navigator.pop(), isTrue);
            await route;
            await until(
              () =>
                  !sessions.hasActiveSession &&
                  bootstrap.playbackEngine.liveNativeClientCount == 0 &&
                  bootstrap.streamBridge.activeSessionCount == 0 &&
                  find.byType(EmbeddedVideoPage).evaluate().isEmpty,
              '关闭后实际播放器、流会话或舞台未释放',
            );
            retiredClient = client;
            final record = records.findLatestByEpisode(episode(i));
            expect(record, isNotNull);
            expect(record!.variantId, variant(i));
            expect(record.positionSeconds, closeTo(finalPosition, 2));
            expect(record.isCompleted, isFalse);
            for (final entry in saved.entries) {
              if (entry.key == i) continue;
              expect(
                records
                    .findLatestByEpisode(episode(entry.key))!
                    .positionSeconds,
                entry.value,
                reason: '其他分集的保存断点不应被当前会话覆盖',
              );
            }
            saved[i] = record.positionSeconds;
            evidence.add({
              'lap': lap + 1,
              'video': i + 1,
              if (remote) 'category': i == 2 ? 'extra' : 'main',
              'source_bytes': videos[i].fileSize,
              'subtitle_count': videos[i].externalSubtitles.length,
              'duration': duration,
              'resumed_from': previous ?? 0,
              'paused_at': pausedAt,
              'saved_position': record.positionSeconds,
              'native_clients_after_close': 0,
              'stream_sessions_after_close': 0,
              if (resilience && windows)
                'process_rss_bytes': ProcessInfo.currentRss,
            });
            debugPrint(
              'REAL_LOCAL_LIFECYCLE_STEP=${jsonEncode(evidence.last)}',
            );
          } finally {
            if (sessions.hasActiveSession) {
              await sessions.closeActiveSession();
              await navigator.pop();
              await route;
            }
          }
        }
      }
      expect(evidence.length, videos.length * laps);
      if (resilience) {
        expect(interruption, isNotNull);
        expect(
          readGate!.methods.difference({'GET', 'HEAD', 'PROPFIND'}),
          isEmpty,
        );
      }
      if (remote) {
        expect(await remoteStats(), remoteBefore);
      } else {
        expect(_sourceStats(source!), before);
      }
      expect(tester.takeException(), isNull);
      final result = {
        'platform': platform.name,
        if (remote) 'source': 'webdav',
        'real_videos': videos.length,
        'sessions': evidence.length,
        if (resilience) 'interruption': interruption!,
        'elapsed_seconds': watch.elapsedMilliseconds / 1000,
        if (remote)
          'source_metadata_unchanged': true
        else
          'source_files_unchanged': true,
        'steps': evidence,
      };
      binding.reportData = result;
      const marker = resilience
          ? 'REAL_WEBDAV_RESILIENCE_EVIDENCE'
          : remote
          ? 'REAL_WEBDAV_LIFECYCLE_EVIDENCE'
          : 'REAL_LOCAL_LIFECYCLE_EVIDENCE';
      debugPrint('$marker=${jsonEncode(result)}');
    } finally {
      if (manager?.hasActiveSession == true) {
        await manager!.closeActiveSession();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await boot?.dispose();
      await readGate?.close();
      if (windows) await host.exitDesktopMiniWindow();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 12)));
}
