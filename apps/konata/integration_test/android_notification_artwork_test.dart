import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:konata/bootstrap/android_platform_bridges.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/host_storage_adapters.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

const _package = 'com.anime.konata.android_audit.validation';
const _probeDirectory = 'konata-notification-audit';

/// 静音 PCM 夹具仍走真实解码与播放会话，不产生可听声音或访问媒体库。
Future<void> _writeSilentWave(File target) async {
  const rate = 48000;
  const length = rate * 2 * 90;
  final header = ByteData(44);
  void ascii(int offset, String value) {
    for (var index = 0; index < value.length; index++) {
      header.setUint8(offset + index, value.codeUnitAt(index));
    }
  }

  ascii(0, 'RIFF');
  header.setUint32(4, length + 36, Endian.little);
  ascii(8, 'WAVEfmt ');
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, rate, Endian.little);
  header.setUint32(28, rate * 2, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  header.setUint32(40, length, Endian.little);
  final stream = target.openWrite();
  try {
    stream.add(header.buffer.asUint8List());
    final chunk = Uint8List(rate * 2);
    for (var second = 0; second < 90; second++) {
      stream.add(chunk);
    }
    await stream.flush();
  } finally {
    await stream.close();
  }
}

/// 独立目录封面与无封面目录分离，避免共用作品海报造成误判。
Future<void> _writeCover(File target) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 360, 360),
    Paint()..color = const Color(0xFF242445),
  );
  canvas.drawRect(
    const Rect.fromLTWH(0, 0, 360, 40),
    Paint()..color = const Color(0xFF111111),
  );
  canvas.drawRect(
    const Rect.fromLTWH(100, 60, 160, 112),
    Paint()..color = const Color(0xFFF2C6A0),
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(360, 360);
  try {
    final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    await target.writeAsBytes(
      data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
    );
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('Android 真实通知在无封面切曲后清除旧图', (tester) async {
    expect(Platform.isAndroid, isTrue);
    const visualAudit = bool.fromEnvironment(
      'KONATA_NOTIFICATION_VISUAL_AUDIT',
    );
    const captureUrl = String.fromEnvironment('KONATA_ANDROID_AUDIT_URL');
    if (visualAudit) expect(captureUrl, startsWith('http://127.0.0.1:'));
    final parent = Directory(
      await (await createAndroidStorageRoot()).resolveAppRootPath(),
    );
    expect(parent.path.split(Platform.pathSeparator), contains(_package));
    final probeDirectory = Directory('${parent.path}/$_probeDirectory');
    expect(probeDirectory.existsSync(), isTrue, reason: '隔离原生探针未创建私有目录');
    final request = File('${probeDirectory.path}/request.json');
    expect(request.existsSync(), isFalse);
    final root = await parent.createTemp('konata-notification-artwork-audit-');
    final media = Directory('${root.path}/media');
    final covered = await Directory(
      '${media.path}/CD 01',
    ).create(recursive: true);
    final uncovered = await Directory(
      '${media.path}/CD 02',
    ).create(recursive: true);
    final paths = visualAudit
        ? [
            'CD 01/KonataAuditCoverMarker.wav',
            'CD 02/KonataAuditNoCoverMarker.wav',
          ]
        : ['CD 01/01.wav', 'CD 02/02.wav'];
    await _writeSilentWave(File('${media.path}/${paths[0]}'));
    await _writeSilentWave(File('${media.path}/${paths[1]}'));
    final cover = File('${covered.path}/cover.png');
    await _writeCover(cover);
    expect(uncovered.listSync(), hasLength(1));
    final files = [
      for (final path in paths) File('${media.path}/$path'),
      cover,
    ];
    final before = {
      for (final file in files)
        file.path: (file.lengthSync(), file.lastModifiedSync()),
    };
    final surface = AndroidVideoSurfaceAdapter();
    final audioRoute = AndroidAudioRouteAdapter();
    KonataBootstrapContext? bootstrap;
    AudioPlaybackController? player;
    var seq = 0;

    Future<void> until(bool Function() predicate, String reason) async {
      final watch = Stopwatch()..start();
      while (!predicate() && watch.elapsed < const Duration(seconds: 25)) {
        await tester.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(predicate(), isTrue, reason: reason);
    }

    Future<Map<String, dynamic>> probe([String action = 'state']) async {
      final id = ++seq;
      final reply = File('${probeDirectory.path}/response-$id.json');
      expect(reply.existsSync(), isFalse);
      await request.writeAsString(
        jsonEncode({'seq': id, 'action': action}),
        flush: true,
      );
      await until(reply.existsSync, '原生通知探针未响应');
      final result =
          jsonDecode(await reply.readAsString()) as Map<String, dynamic>;
      await reply.delete();
      expect(result['seq'], id);
      expect(result['error'], isNull);
      return result;
    }

    Future<Map<String, dynamic>> visualStep(String action) async {
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 5);
      try {
        final response = await (await client.getUrl(
          Uri.parse('$captureUrl/$action'),
        )).close().timeout(const Duration(seconds: 40));
        final body = await utf8.decoder.bind(response).join();
        final result = jsonDecode(body) as Map<String, dynamic>;
        if (action.startsWith('capture/') && response.statusCode == 500) {
          expect(result['matched'], isFalse, reason: '截图探针错误必须明确标记未匹配');
          return result;
        }
        expect(response.statusCode, 200, reason: '系统视觉探针执行失败：$action $body');
        expect(result['matched'], isTrue);
        return result;
      } finally {
        client.close(force: true);
      }
    }

    Future<Map<String, dynamic>> awaitNative(
      bool Function(Map<String, dynamic>) predicate,
      String reason,
    ) async {
      final watch = Stopwatch()..start();
      var value = await probe();
      while (!predicate(value) && watch.elapsed < const Duration(seconds: 15)) {
        await tester.pump(const Duration(milliseconds: 200));
        await Future<void>.delayed(const Duration(milliseconds: 200));
        value = await probe();
      }
      expect(predicate(value), isTrue, reason: '$reason: $value');
      return value;
    }

    try {
      final view = binding.platformDispatcher.views.first;
      final platform =
          view.physicalSize.shortestSide / view.devicePixelRatio >= 600
          ? KonataPlatform.androidTablet
          : KonataPlatform.androidPhone;
      final boot = await KonataBootstrapContext.initialize(
        platform: platform,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        filePicker: const NoopFilePickerPort(),
        backupFilePort: const NoopBackupFilePort(),
        urlOpener: const NoopUrlOpenerPort(),
        hostWindow: AndroidPlaybackWindowAdapter(),
        androidSurfacePort: surface,
        androidAudioRoutePort: audioRoute,
        androidAudioFocusPort: AndroidAudioFocusAdapter(),
        androidMediaSessionPort: AndroidMediaSessionAdapter(),
        androidPipPort: AndroidPipAdapter(),
        useInMemoryDatabases: true,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      bootstrap = boot;
      final db = boot.databases.library;
      const work = WorkRecord(
        id: WorkId.trusted('notification-artwork-audit'),
        title: '独立通知栏验收',
        tmdbMediaType: TmdbMediaType.tv,
        scrapeStatus: ScrapeStatus.matched,
      );
      const source = SourceId.trusted('notification-artwork-source');
      db.mediaSources.upsert(
        MediaSourceRecord(
          id: source,
          kind: MediaSourceKind.local,
          label: '隔离合成音轨',
          location: media.path,
        ),
      );
      db.works.upsert(work);
      final variants = <MediaVariantRecord>[
        for (var index = 0; index < paths.length; index++)
          MediaVariantRecord(
            id: VariantId.trusted('notification-artwork-$index'),
            workId: work.id,
            sourceId: source,
            relativePath: paths[index],
            fileName: paths[index].split('/').last,
            assetKind: AssetKind.cdAlbum,
            fileSize: File('${media.path}/${paths[index]}').lengthSync(),
          ),
      ];
      for (final variant in variants) {
        db.mediaVariants.upsert(variant);
      }
      await tester.pumpWidget(
        KonataBootstrapApp(bootstrap: boot, platformLabel: platform.name),
      );
      await until(
        () => find.byType(KonataAdaptiveShell).evaluate().isNotEmpty,
        '主界面未就绪',
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(KonataAdaptiveShell)),
      );
      final controller = container.read(audioPlaybackControllerProvider);
      player = controller;
      unawaited(
        controller.playCdCollection(
          work: work,
          variants: variants,
          sources: [
            MediaSourceView(
              id: source,
              kind: MediaSourceKind.local,
              label: '隔离合成音轨',
              location: media.path,
            ),
          ],
          initialVariant: variants.first,
        ),
      );
      await until(
        () =>
            controller.snapshot.status == AudioPlaybackStatus.playing &&
            controller.snapshot.cover is MemoryAudioCover &&
            controller.currentTrackPositionSeconds > 0.3,
        '首曲真实播放或目录封面未就绪',
      );
      expect(controller.snapshot.queue, hasLength(2));
      final firstTitle = controller.snapshot.currentItem!.title;
      final coveredState = await awaitNative(
        (state) =>
            state['present'] == true &&
            state['notificationTitle'] == firstTitle &&
            state['sessionTitle'] == firstTitle &&
            state['largeIcon'] == true &&
            state['albumArt'] == true &&
            state['displayArt'] == true &&
            state['playbackState'] == 3,
        '首曲原生通知未显示实际封面',
      );
      expect(coveredState['artWidth'], greaterThan(0));
      expect(coveredState['artHeight'], greaterThan(0));

      await controller.playQueueIndex(1);
      await until(
        () =>
            controller.snapshot.currentIndex == 1 &&
            controller.snapshot.status == AudioPlaybackStatus.playing &&
            controller.snapshot.cover is EmptyAudioCover &&
            controller.currentTrackPositionSeconds > 0.3,
        '第二首无封面音轨未真实播放',
      );
      final secondTitle = controller.snapshot.currentItem!.title;
      expect(secondTitle, isNot(firstTitle));
      bool noArtwork(Map<String, dynamic> state) =>
          state['present'] == true &&
          state['notificationTitle'] == secondTitle &&
          state['sessionTitle'] == secondTitle &&
          state['largeIcon'] == false &&
          state['albumArt'] == false &&
          state['displayArt'] == false;
      final emptyPlaying = await awaitNative(
        (state) => noArtwork(state) && state['playbackState'] == 3,
        '切换无封面曲目后仍保留旧封面',
      );
      if (visualAudit) {
        expect(secondTitle, contains('KonataAuditNoCoverMarker'));
        final firstVisual = await visualStep('capture/playing');
        await probe('pause');
        await until(
          () => controller.snapshot.status == AudioPlaybackStatus.paused,
          '系统视觉验收暂停未生效',
        );
        final paused = await awaitNative(
          (state) => noArtwork(state) && state['playbackState'] == 2,
          '暂停时原生通知仍有旧封面',
        );
        final pausedVisual = await visualStep('capture/paused');
        final initialNightMode = paused['nightMode'];
        expect(initialNightMode, isIn([16, 32]));
        final targetNight = initialNightMode == 32 ? 16 : 32;
        await visualStep('theme/${targetNight == 32 ? 'yes' : 'no'}');
        final themed = await awaitNative(
          (state) =>
              noArtwork(state) &&
              state['nightMode'] == targetNight &&
              state['playbackState'] == 2,
          '系统主题切换后仍需保留无封面暂停态',
        );
        debugPrint(
          'ANDROID_NOTIFICATION_THEME_EVIDENCE=${jsonEncode({'platform': platform.name, 'before': initialNightMode, 'after': themed['nightMode'], 'albumArt': themed['albumArt'], 'largeIcon': themed['largeIcon'], 'displayArt': themed['displayArt'], 'playbackState': themed['playbackState']})}',
        );
        final themedVisual = await visualStep('capture/theme-switched');
        await controller.stopAndClose();
        await awaitNative((state) => state['present'] == false, '停止后通知未移除');
        for (final file in files) {
          expect((
            file.lengthSync(),
            file.lastModifiedSync(),
          ), before[file.path]);
        }
        expect(tester.takeException(), isNull);
        final evidence = {
          'platform': platform.name,
          'beforeNightMode': initialNightMode,
          'afterNightMode': themed['nightMode'],
          'playing': firstVisual,
          'paused': pausedVisual,
          'themeSwitched': themedVisual,
          'sourceFilesUnchanged': true,
        };
        binding.reportData = evidence;
        debugPrint(
          'ANDROID_NOTIFICATION_VISUAL_EVIDENCE=${jsonEncode(evidence)}',
        );
        for (final capture in [firstVisual, pausedVisual, themedVisual]) {
          expect(capture['matched'], isTrue, reason: '系统通知卡片视觉验收未闭环：$capture');
          expect(capture['oldArtworkPresent'], isFalse);
        }
        return;
      }
      await probe('pause');
      await until(
        () => controller.snapshot.status == AudioPlaybackStatus.paused,
        '系统会话暂停未生效',
      );
      final emptyPaused = await awaitNative(
        (state) => noArtwork(state) && state['playbackState'] == 2,
        '暂停时旧封面复现',
      );
      await probe('play');
      await until(
        () => controller.snapshot.status == AudioPlaybackStatus.playing,
        '系统会话恢复未生效',
      );
      final emptyResumed = await awaitNative(
        (state) => noArtwork(state) && state['playbackState'] == 3,
        '恢复播放时旧封面复现',
      );
      await controller.playQueueIndex(0);
      await until(
        () =>
            controller.snapshot.currentIndex == 0 &&
            controller.snapshot.cover is MemoryAudioCover &&
            controller.snapshot.status == AudioPlaybackStatus.playing,
        '回切首曲未恢复封面',
      );
      final recovered = await awaitNative(
        (state) =>
            state['notificationTitle'] == firstTitle &&
            state['sessionTitle'] == firstTitle &&
            state['largeIcon'] == true &&
            state['albumArt'] == true &&
            state['displayArt'] == true,
        '原生通知回切时未恢复封面',
      );
      await controller.stopAndClose();
      await awaitNative((state) => state['present'] == false, '停止后原生通知未移除');
      for (final file in files) {
        expect((file.lengthSync(), file.lastModifiedSync()), before[file.path]);
      }
      expect(tester.takeException(), isNull);
      final evidence = {
        'platform': platform.name,
        'covered': coveredState,
        'emptyPlaying': emptyPlaying,
        'emptyPaused': emptyPaused,
        'emptyResumed': emptyResumed,
        'coveredAgain': recovered,
        'sourceFilesUnchanged': true,
      };
      binding.reportData = evidence;
      debugPrint(
        'ANDROID_NOTIFICATION_ARTWORK_EVIDENCE=${jsonEncode(evidence)}',
      );
    } finally {
      await player?.stopAndClose();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await bootstrap?.dispose();
      if (bootstrap == null) {
        audioRoute.dispose();
        await surface.dispose();
      }
      if (request.existsSync()) await request.delete();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
