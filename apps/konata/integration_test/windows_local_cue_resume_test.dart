import 'dart:convert';
import 'dart:io';

import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter/gestures.dart'
    show kSecondaryMouseButton, PointerDeviceKind;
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

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('本地整轨CUE跨进程从历史菜单恢复断点', (tester) async {
    expect(Platform.isWindows, isTrue);
    const fixture = String.fromEnvironment('KONATA_LOCAL_CUE_RESUME_FIXTURE');
    expect(fixture, isNotEmpty, reason: '需要独立的合成媒体测试目录');
    final root = Directory('$fixture/../state');
    final phase = Platform.environment['KONATA_COLD_PHASE'];
    expect(phase, anyOf('writer', 'reader'));
    final writer = phase == 'writer';
    if (writer) {
      expect(root.existsSync(), isFalse);
      root.createSync();
    } else {
      expect(root.existsSync(), isTrue);
    }
    final bridge = WindowsD3d11VideoBridge();
    final materialController = WindowMaterialController();
    final host = WindowsPlaybackWindowAdapter(
      materialController: materialController,
    );
    await acrylic.Window.initialize();
    final win =
        wm.WindowManager.instance.getCurrent() ??
        (throw StateError('原生测试窗口未就绪'));
    win.isFullScreen = false;
    if (win.isMaximized) win.unmaximize();
    win.titleBarStyle = wm.TitleBarStyle.hidden;
    win.isWindowControlButtonsVisible = false;
    win.minimumSize = wm.SizeToNative(
      KonataPlaybackTokens.desktopNormalWindowMinSize,
    ).toNative();
    win.setSize(wm.SizeToNative(const Size(1280, 800)).toNative(), false);
    win.center();
    win.show();
    final bootstrap = await KonataBootstrapContext.initialize(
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
      useInMemoryDatabases: false,
      autoStartDetailWarmupAndBackfill: false,
      autoStartOngoingWorksSync: false,
    );
    Future<void> until(
      bool Function() condition,
      String reason, {
      int seconds = 20,
    }) async {
      final timer = Stopwatch()..start();
      while (!condition() && timer.elapsed.inSeconds < seconds) {
        await tester.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(condition(), isTrue, reason: reason);
    }

    const sourceId = SourceId.trusted('local-cue-source');
    const workId = WorkId.trusted('local-cue-work');
    const variantId = VariantId.trusted('local-cue-audio');
    const work = WorkRecord(id: workId, title: '本地分轨');
    final evidence = <String, Object?>{'pid': pid};
    final db = bootstrap.databases.library;
    if (writer) {
      db.mediaSources.upsert(
        const MediaSourceRecord(
          id: sourceId,
          kind: MediaSourceKind.local,
          label: '本地夹具',
          location: fixture,
        ),
      );
    }
    AudioPlaybackController? cleanup;
    try {
      await tester.pumpWidget(
        KonataBootstrapApp(
          bootstrap: bootstrap,
          platformLabel: 'Windows',
          windowHost: WindowsWindowHost(materialController: materialController),
        ),
      );
      await until(
        () => find.byType(KonataAdaptiveShell).evaluate().isNotEmpty,
        '主界面未挂载',
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(KonataAdaptiveShell)),
      );
      final audio = container.read(audioPlaybackControllerProvider);
      cleanup = audio;
      if (writer) {
        final variant = MediaVariantRecord(
          id: variantId,
          workId: workId,
          sourceId: sourceId,
          relativePath: 'CD/05.wav',
          fileName: '05.wav',
          fileSize: File('$fixture/CD/05.wav').lengthSync(),
          assetKind: AssetKind.cdAlbum,
        );
        db.works.upsert(work);
        db.mediaVariants.upsert(variant);
        final cue = MediaVariantRecord(
          id: const VariantId.trusted('local-cue-sheet'),
          workId: workId,
          sourceId: sourceId,
          relativePath: 'CD/05.cue',
          fileName: '05.cue',
          fileSize: File('$fixture/CD/05.cue').lengthSync(),
          assetKind: AssetKind.cdAlbum,
        );
        db.mediaVariants.upsert(cue);
        await audio.playCdCollection(
          work: work,
          variants: [variant, cue],
          sources: [
            const MediaSourceView(
              id: sourceId,
              kind: MediaSourceKind.local,
              label: '隔离本地目录',
              location: fixture,
            ),
          ],
          initialVariant: cue,
          initialCueTrackIndex: 2,
          startPositionSeconds: 0,
        );

        await until(
          () =>
              audio.snapshot.currentItem?.cueTrackIndex == 2 &&
              audio.currentTrackPositionSeconds >= 2,
          '写入进程未实际播放到第二轨断点',
        );
        evidence['nativeSeconds'] = bootstrap.playbackEngine.activeNativeClient!
            .getPropertyDouble('time-pos');
        await audio.stopAndClose();
      }
      final record = bootstrap.databases.userState.playbackRecords
          .findLatestByWork(workId)!;
      expect(record.isCompleted, isFalse);
      expect(record.episodeNumber, 2);
      expect(record.positionSeconds, inInclusiveRange(2, 6));
      evidence.addAll({
        'id': record.id,
        'track': record.episodeNumber,
        'relativeSeconds': record.positionSeconds,
        'variant': record.variantId.value,
      });
      if (!writer) {
        final prior =
            jsonDecode(File('$fixture/../writer.json').readAsStringSync())
                as Map<String, dynamic>;
        expect(pid, isNot(prior['pid']));
        for (final key in ['id', 'track', 'relativeSeconds', 'variant']) {
          expect(evidence[key], prior[key]);
        }
        expect(bootstrap.playbackEngine.activeNativeClient, isNull);
        final history = find.byKey(const ValueKey('desktop_nav_history'));
        await until(
          () => history.hitTestable().evaluate().length == 1,
          '播放记录入口不可达',
        );
        await tester.tap(history);
        final filter = find.text('音频');
        await until(
          () => filter.hitTestable().evaluate().length == 1,
          '音频筛选不可达',
        );
        await tester.tap(filter);
        final title = find.text('本地分轨');
        await until(
          () => title.hitTestable().evaluate().isNotEmpty,
          '历史页未显示磁盘记录',
        );
        final mouse = await tester.createGesture(
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await mouse.down(tester.getCenter(title));
        await mouse.up();
        final resume = find.text('继续播放最新进度');
        await until(
          () => resume.hitTestable().evaluate().isNotEmpty,
          '卡片续播菜单未出现',
        );
        await tester.tap(resume);
        final engine = bootstrap.playbackEngine;
        double native() =>
            engine.activeNativeClient?.getPropertyDouble('time-pos') ?? 0;
        await until(
          () =>
              audio.snapshot.currentItem?.cueTrackIndex == 2 &&
              native() >= 5 + record.positionSeconds,
          '菜单续播未恢复实际第二轨断点',
        );
        final start = native();
        expect(start, closeTo(5 + record.positionSeconds, 1));
        expect(
          audio.currentTrackPositionSeconds,
          closeTo(record.positionSeconds, 1),
        );
        await until(() => native() > start + 0.4, '续播后原生时钟未前进');
        evidence.addAll({
          'nativeStart': start,
          'nativeLater': native(),
          'queueTracks': audio.snapshot.queue.length,
        });
        expect(audio.snapshot.queue.length, 3);
        await audio.stopAndClose();
      }
      await File(
        '$fixture/../${writer ? 'writer' : 'reader'}.json',
      ).writeAsString(jsonEncode(evidence));
    } finally {
      if (cleanup?.activeListenable.value == true) {
        await cleanup!.stopAndClose();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await bootstrap.dispose();
    }
  });
}
