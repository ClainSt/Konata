import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:engine_sources/engine_sources.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_acrylic/flutter_acrylic.dart' as acrylic;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/windows_platform_bridges.dart';
import 'package:konata/bootstrap/windows_window_host.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:window_manager/window_manager.dart' as wm;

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

  testWidgets('真实本地视频连续跨会话续播与资源释放', (tester) async {
    expect(Platform.isWindows, isTrue);
    const sourcePath = String.fromEnvironment('KONATA_LOCAL_LIFECYCLE_ROOT');
    expect(sourcePath, isNotEmpty);
    final source = Directory(sourcePath);
    expect(source.existsSync(), isTrue);
    final before = _sourceStats(source);
    expect(before, isNotEmpty);
    final parent = File(Platform.resolvedExecutable).parent;
    final root = await parent.createTemp('konata-local-lifecycle-');
    final material = WindowMaterialController();
    await acrylic.Window.initialize();
    final window = wm.WindowManager.instance.getCurrent()!;
    window.isFullScreen = false;
    if (window.isMaximized) window.unmaximize();
    window.titleBarStyle = wm.TitleBarStyle.hidden;
    window.setSize(wm.SizeToNative(const Size(1280, 800)).toNative(), false);
    window.center();
    window.show();
    final host = WindowsPlaybackWindowAdapter(materialController: material);
    KonataBootstrapContext? boot;
    ActiveVideoSessionManager? manager;
    final evidence = <Map<String, Object>>[];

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
      final bootstrap = await KonataBootstrapContext.initialize(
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
        kind: MediaSourceKind.local,
        label: '真实只读本地源',
        location: source.path,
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
          scanRoots: const [],
          enableSnapshotReuse: false,
          enableCheckpointResume: false,
        );
      } finally {
        await gateway.close();
      }
      expect(scan.cancelled, isFalse);
      final candidates =
          scan.files
              .where((f) => f.assetKind == AssetKind.video && f.fileSize > 0)
              .toList()
            ..sort((a, b) => a.relativePath.compareTo(b.relativePath));
      expect(candidates.length, greaterThanOrEqualTo(2));
      final videos = candidates.take(3).toList();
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
            category: EpisodeCategory.main,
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
          platformLabel: KonataPlatform.windows.name,
          windowHost: WindowsWindowHost(materialController: material),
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
      // 两轮跨文件循环，保持真实解码时钟运行，不采集或比较性能分数。
      for (var lap = 0; lap < 2; lap++) {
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
            await controller.setPlaying(false);
            await until(
              () => client.getPropertyFlag('pause') == true,
              '关闭前暂停未确认',
            );
            final finalPosition = client.getPropertyDouble('time-pos')!;
            expect(controller.state.currentEpisode.id, episode(i));
            expect(controller.state.errorMessage, isNull);
            expect(await sessions.closeActiveSession(), isTrue);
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
              'source_bytes': videos[i].fileSize,
              'subtitle_count': videos[i].externalSubtitles.length,
              'duration': duration,
              'resumed_from': previous ?? 0,
              'paused_at': pausedAt,
              'saved_position': record.positionSeconds,
              'native_clients_after_close': 0,
              'stream_sessions_after_close': 0,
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
      expect(evidence.length, videos.length * 2);
      expect(_sourceStats(source), before);
      expect(tester.takeException(), isNull);
      final result = {
        'platform': 'windows',
        'real_videos': videos.length,
        'sessions': evidence.length,
        'elapsed_seconds': watch.elapsedMilliseconds / 1000,
        'source_files_unchanged': true,
        'steps': evidence,
      };
      binding.reportData = result;
      debugPrint('REAL_LOCAL_LIFECYCLE_EVIDENCE=${jsonEncode(result)}');
    } finally {
      if (manager?.hasActiveSession == true) {
        await manager!.closeActiveSession();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await boot?.dispose();
      await host.exitDesktopMiniWindow();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 8)));
}
