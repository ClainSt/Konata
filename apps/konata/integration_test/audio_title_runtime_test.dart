import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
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

const _boundary = ValueKey('audio_title_native_capture');

/// 私有静音PCM夹具，通过真实解码时钟验证交互，不涉及物理听感。
Future<void> _silentWave(File target) async {
  const dataLength = 48000 * 2 * 120;
  final header = ByteData(44);
  for (final (offset, tag) in [(0, 'RIFF'), (8, 'WAVEfmt '), (36, 'data')]) {
    for (var i = 0; i < tag.length; i++) {
      header.setUint8(offset + i, tag.codeUnitAt(i));
    }
  }
  header.setUint32(4, dataLength + 36, Endian.little);
  header.setUint32(16, 16, Endian.little);
  header.setUint16(20, 1, Endian.little);
  header.setUint16(22, 1, Endian.little);
  header.setUint32(24, 48000, Endian.little);
  header.setUint32(28, 96000, Endian.little);
  header.setUint16(32, 2, Endian.little);
  header.setUint16(34, 16, Endian.little);
  header.setUint32(40, dataLength, Endian.little);
  final file = await target.open(mode: FileMode.write);
  try {
    await file.writeFrom(header.buffer.asUint8List());
    await file.truncate(dataLength + 44);
  } finally {
    await file.close();
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  testWidgets('真实本地音频长曲名、格式与控件可达', (tester) async {
    final windows = Platform.isWindows;
    expect(windows || Platform.isAndroid, isTrue);
    const run = String.fromEnvironment('KONATA_AUDIO_TITLE_RUN');
    const capturePath = String.fromEnvironment('KONATA_AUDIO_TITLE_CAPTURE');
    const package = 'com.anime.konata.android_detail_audit.validation';
    final view = tester.view;
    final nativeScale = tester.platformDispatcher.textScaleFactor;
    final nativeScaler = MediaQueryData.fromView(view).textScaler;
    final parent = windows
        ? File(Platform.resolvedExecutable).parent
        : Directory(
            await (await createAndroidStorageRoot()).resolveAppRootPath(),
          );
    if (windows) {
      expect(capturePath, isNotEmpty);
      expect(Directory(capturePath).listSync(), isEmpty);
    } else {
      expect(parent.path, contains(package));
      expect(run, matches(RegExp(r'^[0-9a-f]{32}$')));
    }
    final root = await parent.createTemp('konata-audio-title-');
    final material = windows ? WindowMaterialController() : null;
    final host = windows
        ? WindowsPlaybackWindowAdapter(materialController: material!)
        : AndroidPlaybackWindowAdapter();
    KonataBootstrapContext? bootstrap;
    AudioPlaybackController? controller;
    final evidence = <String, Object?>{};
    Future<void> frames() async {
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> until(bool Function() ready, String reason) async {
      final watch = Stopwatch()..start();
      while (!ready() && watch.elapsed < const Duration(seconds: 25)) {
        await tester.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(ready(), isTrue, reason: reason);
    }

    Future<void> capture(String stage) async {
      await frames();
      if (!windows) {
        final ack = File(
          '/data/user/0/$package/files/konata-audio-$run-$stage.ack',
        );
        expect(ack.existsSync(), isFalse);
        debugPrint(
          'AUDIO_TITLE_CAPTURE=$run/$stage/${view.physicalSize.width.toInt()}x${view.physicalSize.height.toInt()}',
        );
        await until(ack.existsSync, '真实屏幕截图未确认');
        await ack.delete();
        return;
      }
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(_boundary),
      );
      final image = await boundary.toImage(pixelRatio: view.devicePixelRatio);
      try {
        expect(image.width, closeTo(view.physicalSize.width, 2));
        expect(image.height, closeTo(view.physicalSize.height, 2));
        final data = (await image.toByteData(format: ui.ImageByteFormat.png))!;
        final file = File('$capturePath/$stage.png');
        expect(file.existsSync(), isFalse);
        await file.writeAsBytes(
          data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
          flush: true,
        );
      } finally {
        image.dispose();
      }
    }

    try {
      wm.Window? window;
      const minimum = KonataPlaybackTokens.desktopNormalWindowMinSize;
      if (windows) {
        await acrylic.Window.initialize();
        window = wm.WindowManager.instance.getCurrent()!;
        window.isFullScreen = false;
        if (window.isMaximized) window.unmaximize();
        window.titleBarStyle = wm.TitleBarStyle.hidden;
        window.isWindowControlButtonsVisible = false;
        window.minimumSize = wm.SizeToNative(minimum).toNative();
        window.setSize(
          wm.SizeToNative(const Size(1280, 800)).toNative(),
          false,
        );
        window.center();
        window.show();
      } else {
        await until(() {
          final size = view.physicalSize;
          return size.shortestSide / view.devicePixelRatio >= 600 &&
              (size.shortestSide - view.display.size.shortestSide).abs() <= 1 &&
              (size.longestSide - view.display.size.longestSide).abs() <= 1;
        }, '真实平板全屏尚未稳定');
      }
      final platform = windows
          ? KonataPlatform.windows
          : KonataPlatform.androidTablet;
      final boot = await KonataBootstrapContext.initialize(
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
      bootstrap = boot;
      const longTitle =
          'Watch Me (Long Version for the Special Anniversary Concert) 完整纪念演奏会限定录音版本';
      const fileName = '$longTitle.wav';
      final media = await Directory(
        '${root.path}/media/CD',
      ).create(recursive: true);
      final file = File('${media.path}/$fileName');
      await _silentWave(file);
      final before = (file.lengthSync(), file.lastModifiedSync());
      const work = WorkId.trusted('audio-title-work');
      const source = SourceId.trusted('audio-title-source');
      final db = boot.databases.library;
      db.mediaSources.upsert(
        MediaSourceRecord(
          id: source,
          kind: MediaSourceKind.local,
          label: '独立静音音轨',
          location: media.parent.path,
        ),
      );
      db.works.upsert(
        const WorkRecord(
          id: work,
          title: '音频长曲名验收',
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
      db.mediaVariants.upsert(
        MediaVariantRecord(
          id: const VariantId.trusted('audio-title-variant'),
          workId: work,
          sourceId: source,
          relativePath: 'CD/$fileName',
          fileName: fileName,
          fileSize: file.lengthSync(),
          assetKind: AssetKind.cdAlbum,
        ),
      );
      await tester.pumpWidget(
        RepaintBoundary(
          key: _boundary,
          child: KonataBootstrapApp(
            bootstrap: boot,
            platformLabel: platform.name,
            windowHost: windows
                ? WindowsWindowHost(materialController: material!)
                : null,
          ),
        ),
      );
      await until(
        () => find.byType(KonataAdaptiveShell).evaluate().isNotEmpty,
        '主界面未就绪',
      );
      final providers = ProviderScope.containerOf(
        tester.element(find.byType(KonataAdaptiveShell)),
      );
      final player = providers.read(audioPlaybackControllerProvider);
      controller = player;
      unawaited(
        providers.read(appNavigatorProvider).openAudioPlayer(workId: work),
      );
      await until(
        () =>
            player.snapshot.status == AudioPlaybackStatus.playing &&
            player.currentTrackPositionSeconds > .4 &&
            player.snapshot.formattedAudioSpec.isNotEmpty,
        '本地静音PCM真实播放未就绪',
      );
      await player.setPlaying(false);
      await until(() => !player.playingListenable.value, '真实暂停未完成');
      final item = player.snapshot.currentItem!;
      expect(item.title, contains(longTitle));
      final client = boot.playbackEngine.activeNativeClient;
      expect(client, isNotNull);
      final position = player.currentTrackPositionSeconds;
      final cases = <Map<String, Object?>>[];
      final windowsSizes = [const Size(1280, 800), minimum];
      if (!windows) debugPrint('AUDIO_TITLE_READY=$run');
      for (
        var index = 0;
        index < (windows ? windowsSizes.length : 1);
        index++
      ) {
        if (windows) {
          final size = windowsSizes[index];
          window!.setSize(wm.SizeToNative(size).toNative(), false);
          await until(() {
            final current = wm.NativeSizeToSize(window!.size).toSize();
            return (current.width - size.width).abs() <= 2 &&
                (current.height - size.height).abs() <= 2;
          }, '真实Windows窗口尺寸未稳定');
          await frames();
        }
        final size = view.physicalSize / view.devicePixelRatio;
        final wide = size.width >= 720 && size.width >= size.height;
        final title = find.byKey(const ValueKey('audio_track_heading_title'));
        final badge = find.byKey(
          ValueKey(wide ? 'audio_format_badge' : 'audio_portrait_format_badge'),
        );
        final play = find.byKey(
          ValueKey(
            wide
                ? 'audio_desktop_play_pause_button'
                : 'audio_portrait_play_pause_button',
          ),
        );
        final queue = find.byKey(
          ValueKey(
            wide ? 'audio_desktop_queue_button' : 'audio_portrait_queue_button',
          ),
        );
        final stage = find.byKey(
          ValueKey(
            wide ? 'audio_desktop_queue_stage' : 'audio_portrait_queue_stage',
          ),
        );
        await until(
          () => title.evaluate().length == 1 && badge.evaluate().length == 1,
          '播控信息未就绪',
        );
        final rect = tester.getRect(title);
        final format = tester.getRect(badge);
        expect(tester.widget<Text>(title).data, item.title);
        expect(tester.widget<Text>(title).maxLines, 1);
        expect(rect.right, lessThanOrEqualTo(format.left));
        expect((rect.center.dy - format.center.dy).abs(), lessThan(2));
        final badgeText = find.descendant(
          of: badge,
          matching: find.byType(Text),
        );
        expect(
          tester.renderObject<RenderParagraph>(badgeText).didExceedMaxLines,
          isFalse,
        );
        expect(play.hitTestable(), findsOneWidget);
        expect(queue.hitTestable(), findsOneWidget);
        expect(tester.platformDispatcher.textScaleFactor, nativeScale);
        final scaler = MediaQuery.textScalerOf(tester.element(title));
        expect(scaler.scale(20), closeTo(nativeScaler.scale(20), .01));
        final prefix = windows ? (index == 0 ? 'wide-' : 'minimum-') : '';
        await capture('${prefix}stage');
        TestGesture? mouse;
        if (windows) {
          mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
          await mouse.addPointer(location: Offset.zero);
          await mouse.moveTo(rect.center);
          await tester.pump(const Duration(seconds: 2));
        } else {
          await tester.longPress(title);
        }
        await until(
          () => find.text(item.title).evaluate().length == 2,
          '完整曲名提示未出现',
        );
        final tip = find.text(item.title).last;
        final paragraph = tester.renderObject<RenderParagraph>(tip);
        expect(paragraph.didExceedMaxLines, isFalse);
        expect(tester.getRect(tip).left, greaterThanOrEqualTo(0));
        expect(tester.getRect(tip).right, lessThanOrEqualTo(size.width));
        await capture('${prefix}full-title');
        await mouse?.removePointer();
        await tester.tap(queue);
        await until(() => stage.evaluate().isNotEmpty, '队列控制不可达');
        await capture('${prefix}queue');
        await tester.tap(queue);
        await until(() => stage.evaluate().isEmpty, '队列未恢复');
        expect(player.snapshot.currentItem?.itemId, item.itemId);
        expect(boot.playbackEngine.activeNativeClient, same(client));
        expect(player.currentTrackPositionSeconds, closeTo(position, 1));
        expect(tester.takeException(), isNull);
        cases.add({
          'width': size.width,
          'height': size.height,
          'wide': wide,
          'font_scale': nativeScale,
        });
      }
      expect((file.lengthSync(), file.lastModifiedSync()), before);
      evidence.addAll({
        'run': run,
        'platform': platform.name,
        'system_font_scale': nativeScale,
        'font_scale_is_local_override': false,
        'title_complete': true,
        'format_complete': true,
        'controls_reachable': true,
        'session_retained': true,
        'source_files_unchanged': true,
        'cases': cases,
      });
      binding.reportData = evidence;
      if (windows) {
        await File(
          '$capturePath/audio-title-evidence.json',
        ).writeAsString(jsonEncode(evidence), flush: true);
      } else {
        debugPrint('AUDIO_TITLE_EVIDENCE=${jsonEncode(evidence)}');
      }
    } finally {
      await controller?.stopAndClose();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await bootstrap?.dispose();
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
