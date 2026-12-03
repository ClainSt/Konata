import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/foundation.dart' show listEquals;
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

const _package = 'com.anime.konata.android_detail_audit.validation';
const _speeds = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0];

/// 独立无压缩AVI，包含完整帧索引；无需编码器、网络或用户媒体。
Uint8List _fixture() {
  const width = 160;
  const height = 90;
  const fps = 10;
  const frames = 320;
  const frameBytes = width * height * 3;
  Uint8List words(List<int> values) {
    final data = ByteData(values.length * 4);
    for (var i = 0; i < values.length; i++) {
      data.setUint32(i * 4, values[i], Endian.little);
    }
    return data.buffer.asUint8List();
  }

  Uint8List chunk(String tag, List<int> body) =>
      (BytesBuilder(copy: false)
            ..add(ascii.encode(tag))
            ..add(words([body.length]))
            ..add(body)
            ..add(List.filled(body.length % 2, 0)))
          .takeBytes();
  Uint8List list(String tag, List<int> body) =>
      chunk('LIST', [...ascii.encode(tag), ...body]);

  final avih = chunk(
    'avih',
    words([
      1000000 ~/ fps,
      frameBytes * fps,
      0,
      16,
      frames,
      0,
      1,
      frameBytes,
      width,
      height,
      0,
      0,
      0,
      0,
    ]),
  );
  final rect = ByteData(8)
    ..setInt16(4, width, Endian.little)
    ..setInt16(6, height, Endian.little);
  final strh = chunk('strh', [
    ...ascii.encode('vidsDIB '),
    ...words([0, 0, 0, 1, fps, 0, frames, frameBytes, 0xffffffff, 0]),
    ...rect.buffer.asUint8List(),
  ]);
  final format = ByteData(40)
    ..setUint32(0, 40, Endian.little)
    ..setInt32(4, width, Endian.little)
    ..setInt32(8, height, Endian.little)
    ..setUint16(12, 1, Endian.little)
    ..setUint16(14, 24, Endian.little)
    ..setUint32(20, frameBytes, Endian.little);
  final hdrl = list('hdrl', [
    ...avih,
    ...list('strl', [...strh, ...chunk('strf', format.buffer.asUint8List())]),
  ]);
  final movie = BytesBuilder(copy: false)..add(ascii.encode('movi'));
  final index = BytesBuilder(copy: false);
  for (var frame = 0; frame < frames; frame++) {
    final pixels = Uint8List(frameBytes);
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        final offset = (y * width + x) * 3;
        final stripe = (x + frame) % width < 18;
        pixels[offset] = stripe ? 255 : 36;
        pixels[offset + 1] = stripe ? 200 : (x * 255 ~/ width);
        pixels[offset + 2] = y * 255 ~/ height;
      }
    }
    index.add(ascii.encode('00db'));
    index.add(words([16, movie.length, frameBytes]));
    movie.add(chunk('00db', pixels));
  }
  final body = BytesBuilder(copy: false)
    ..add(ascii.encode('AVI '))
    ..add(hdrl)
    ..add(chunk('LIST', movie.takeBytes()))
    ..add(chunk('idx1', index.takeBytes()));
  return chunk('RIFF', body.takeBytes());
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('真实平板画面比例与全部倍速可选且不重载', (tester) async {
    expect(Platform.isAndroid, isTrue);
    const run = String.fromEnvironment('KONATA_PICTURE_RUN');
    expect(run, matches(RegExp(r'^[0-9a-f]{32}$')));
    final parent = Directory(
      await (await createAndroidStorageRoot()).resolveAppRootPath(),
    );
    expect(parent.path, contains(_package));
    final root = await parent.createTemp('konata-picture-');
    final host = AndroidPlaybackWindowAdapter();
    final view = tester.view;
    final fontScale = tester.platformDispatcher.textScaleFactor;
    KonataBootstrapContext? bootstrap;
    ActiveVideoSessionManager? manager;
    StreamSubscription<MpvClientEvent>? subscription;
    Future<void> frames() async {
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Future<void> until(bool Function() ready, String reason) async {
      final watch = Stopwatch()..start();
      while (!ready() && watch.elapsed < const Duration(seconds: 30)) {
        await tester.pump(const Duration(milliseconds: 100));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      expect(ready(), isTrue, reason: reason);
    }

    Future<void> tap(Finder finder) async {
      await until(
        () => finder.hitTestable().evaluate().length == 1,
        '控件不可点击：$finder',
      );
      await tester.tap(finder.hitTestable());
      await frames();
    }

    Future<void> capture(String stage) async {
      await frames();
      final ack = File(
        '/data/user/0/$_package/files/konata-picture-$run-$stage.ack',
      );
      expect(ack.existsSync(), isFalse);
      debugPrint(
        'PICTURE_CAPTURE=$run/$stage/${view.physicalSize.width.toInt()}x${view.physicalSize.height.toInt()}',
      );
      await until(ack.existsSync, '真实屏幕截图未确认');
      await ack.delete();
    }

    try {
      await until(() {
        final size = view.physicalSize;
        return size.width > size.height &&
            size.shortestSide / view.devicePixelRatio >= 600 &&
            (size.shortestSide - view.display.size.shortestSide).abs() <= 1 &&
            (size.longestSide - view.display.size.longestSide).abs() <= 1;
      }, '真实横屏全屏尚未稳定');
      debugPrint('PICTURE_READY=$run');
      final mediaDir = Directory('${root.path}/media')..createSync();
      final media = File('${mediaDir.path}/01.avi');
      final original = _fixture();
      await media.writeAsBytes(original, flush: true);
      final modified = media.lastModifiedSync();
      final boot = await KonataBootstrapContext.initialize(
        platform: KonataPlatform.androidTablet,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        filePicker: const NoopFilePickerPort(),
        backupFilePort: const NoopBackupFilePort(),
        urlOpener: const NoopUrlOpenerPort(),
        hostWindow: host,
        androidSurfacePort: AndroidVideoSurfaceAdapter(),
        androidAudioRoutePort: AndroidAudioRouteAdapter(),
        androidAudioFocusPort: AndroidAudioFocusAdapter(),
        androidMediaSessionPort: AndroidMediaSessionAdapter(),
        androidPipPort: AndroidPipAdapter(),
        useInMemoryDatabases: true,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      bootstrap = boot;
      const work = WorkId.trusted('picture-work');
      const episode = EpisodeId.trusted('picture-episode');
      const source = SourceId.trusted('picture-source');
      const variant = VariantId.trusted('picture-variant');
      final db = boot.databases.library;
      db.mediaSources.upsert(
        MediaSourceRecord(
          id: source,
          kind: MediaSourceKind.local,
          label: '独立画面测试',
          location: mediaDir.path,
        ),
      );
      db.works.upsert(
        const WorkRecord(
          id: work,
          title: '画面比例与倍速验收',
          tmdbMediaType: TmdbMediaType.tv,
          scrapeStatus: ScrapeStatus.matched,
        ),
      );
      db.episodes.upsert(
        const EpisodeRecord(
          id: episode,
          workId: work,
          seasonNumber: 1,
          episodeNumber: 1,
          category: EpisodeCategory.main,
          title: '画面',
        ),
      );
      db.mediaVariants.upsert(
        MediaVariantRecord(
          id: variant,
          workId: work,
          episodeId: episode,
          sourceId: source,
          relativePath: '01.avi',
          fileName: '01.avi',
          fileSize: original.length,
          assetKind: AssetKind.video,
        ),
      );
      await tester.pumpWidget(
        KonataBootstrapApp(bootstrap: boot, platformLabel: 'androidTablet'),
      );
      final shell = find.byType(KonataAdaptiveShell);
      await until(() => shell.evaluate().isNotEmpty, '生产宿主未挂载');
      final container = ProviderScope.containerOf(tester.element(shell));
      final sessions = container.read(activeVideoSessionManagerProvider);
      manager = sessions;
      unawaited(
        container
            .read(appNavigatorProvider)
            .openVideoPlayer(
              workId: work,
              episodeId: episode,
              variantId: variant,
            ),
      );
      await until(
        () => sessions.controller?.state.hasFirstFrame == true,
        '真实libmpv未完成视频首帧',
      );
      final video = sessions.controller!;
      final client = boot.playbackEngine.activeNativeClient!;
      double position() => client.getPropertyDouble('time-pos') ?? -1;
      await video.setPlaying(false);
      await video.seekToSeconds(10);
      await until(
        () =>
            position() >= 9.8 &&
            position() <= 10.2 &&
            client.getPropertyFlag('pause') == true,
        '真实暂停定位未完成',
      );
      final initialPosition = position();
      final nativePath = client.getPropertyString('path');
      expect(nativePath, endsWith('01.avi'));
      expect(client.getPropertyDouble('duration'), closeTo(32, .2));
      var reloads = 0;
      subscription = client.events.listen((event) {
        if (event is MpvFileLoadedEvent) reloads++;
      });
      final sheet = find.byKey(const ValueKey('video_side_sheet'));
      final content = find.byKey(const ValueKey('video_side_sheet_content'));
      final open = find.byKey(const ValueKey('video_top_video_sheet_button'));
      final aspect = find.byType(KonataDropdown<VideoAspectMode>);
      final speed = find.byType(KonataDropdown<double>);
      final menu = find.descendant(
        of: find.byType(CompositedTransformFollower),
        matching: find.byType(KonataGlassPanel),
      );
      await tap(open);
      await until(() => sheet.evaluate().length == 1, '画面侧栏未打开');
      final scroller = find
          .descendant(of: content, matching: find.byType(Scrollable))
          .first;
      Future<void> show(
        Finder finder,
        Finder scrollable, {
        double delta = 120,
      }) async {
        if (finder.evaluate().isEmpty) {
          await tester.scrollUntilVisible(
            finder,
            delta,
            scrollable: scrollable,
          );
        }
        await tester.ensureVisible(finder);
        await frames();
        expect(finder.hitTestable(), findsOneWidget);
      }

      await show(aspect, scroller);
      final size = view.physicalSize / view.devicePixelRatio;
      expect(tester.platformDispatcher.textScaleFactor, fontScale);
      expect(
        MediaQuery.textScalerOf(tester.element(aspect)).scale(20),
        closeTo(MediaQueryData.fromView(view).textScaler.scale(20), .01),
      );
      expect(
        tester
            .widget<KonataDropdown<VideoAspectMode>>(aspect)
            .options
            .map((o) => o.value),
        orderedEquals(VideoAspectMode.values),
      );
      Future<void> choose<T>(
        Finder control,
        String label,
        String selected, {
        String? shot,
      }) async {
        await show(control, scroller);
        await tap(control);
        await until(() => menu.evaluate().length == 1, '下拉菜单未打开');
        final bounds = tester.getRect(menu);
        expect(bounds.left, greaterThanOrEqualTo(0));
        expect(bounds.right, lessThanOrEqualTo(size.width));
        expect(bounds.top, greaterThanOrEqualTo(0));
        expect(bounds.bottom, lessThanOrEqualTo(size.height));
        final list = find
            .descendant(of: menu, matching: find.byType(Scrollable))
            .first;
        final previous = find.descendant(
          of: menu,
          matching: find.text(selected),
        );
        await show(previous, list);
        final row = find.ancestor(
          of: previous,
          matching: find.byType(KonataPopoverOptionTile),
        );
        expect(tester.widget<KonataPopoverOptionTile>(row).selected, isTrue);
        final labels = tester
            .widget<KonataDropdown<T>>(control)
            .options
            .map((o) => o.label)
            .toList();
        final option = find.descendant(of: menu, matching: find.text(label));
        await show(
          option,
          list,
          delta: labels.indexOf(label) < labels.indexOf(selected) ? -120 : 120,
        );
        if (shot != null) await capture(shot);
        await tap(option);
        await until(() => menu.evaluate().isEmpty, '下拉未关闭');
        expect(tester.takeException(), isNull);
      }

      for (final mode in VideoAspectMode.values) {
        await choose<VideoAspectMode>(
          aspect,
          mode.label,
          video.state.aspectMode.label,
          shot: mode == VideoAspectMode.cover ? 'aspect-menu' : null,
        );
        expect(video.state.aspectMode, mode);
        expect(
          tester.widget<KonataDropdown<VideoAspectMode>>(aspect).value,
          mode,
        );
        expect(
          client.getPropertyFlag('keepaspect'),
          mode != VideoAspectMode.stretch,
        );
        expect(
          client.getPropertyDouble('panscan'),
          closeTo(mode == VideoAspectMode.cover ? 1 : 0, .001),
        );
        final nativeRatio = client.getPropertyDouble('video-aspect-override');
        expect(
          nativeRatio,
          closeTo(switch (mode) {
            VideoAspectMode.ratio16x9 => 16 / 9,
            VideoAspectMode.ratio4x3 => 4 / 3,
            _ => -1,
          }, .001),
        );
      }
      await show(speed, scroller);
      expect(
        tester
            .widget<KonataDropdown<double>>(speed)
            .options
            .map((o) => o.value),
        orderedEquals(_speeds),
      );
      for (final rate in _speeds) {
        await choose<double>(
          speed,
          '${rate}x',
          '${video.state.speed}x',
          shot: rate == 3 ? 'speed-menu' : null,
        );
        expect(video.state.speed, rate);
        expect(client.getPropertyDouble('speed'), closeTo(rate, .001));
        expect(
          video.env.preferencesStore.read().qualityConfig.defaultSpeed,
          rate,
        );
      }
      await choose<double>(speed, '1.25x', '${video.state.speed}x');
      final close = find.descendant(
        of: sheet,
        matching: find.byType(KonataGlassCloseButton),
      );
      await tap(close);
      await until(() => sheet.evaluate().isEmpty, '画面侧栏未关闭');
      await tap(open);
      await show(aspect, scroller);
      expect(
        tester.widget<KonataDropdown<VideoAspectMode>>(aspect).value,
        VideoAspectMode.ratio4x3,
      );
      await show(speed, scroller);
      expect(tester.widget<KonataDropdown<double>>(speed).value, 1.25);
      await capture('restored');
      await tap(close);
      expect(sessions.controller, same(video));
      expect(boot.playbackEngine.activeNativeClient, same(client));
      expect(client.getPropertyString('path'), nativePath);
      expect(position(), closeTo(initialPosition, .5));
      expect(reloads, 0);
      await video.setPlaying(true);
      await until(() => position() > initialPosition + .6, '菜单操作后真实时钟未继续');
      await video.setPlaying(false);
      expect(reloads, 0);
      expect(listEquals(await media.readAsBytes(), original), isTrue);
      expect(media.lastModifiedSync(), modified);
      expect(tester.takeException(), isNull);
      final report = {
        'run': run,
        'platform': 'androidTablet',
        'width': size.width,
        'height': size.height,
        'font_scale': fontScale,
        'font_scale_is_local_override': false,
        'aspect_count': VideoAspectMode.values.length,
        'speed_count': _speeds.length,
        'aspect_restored': true,
        'speed_restored': true,
        'source_unchanged': true,
        'native_properties': true,
        'session_retained': true,
        'file_reloads': reloads,
        'clock_before': initialPosition,
        'clock_after': position(),
      };
      binding.reportData = report;
      debugPrint('PICTURE_EVIDENCE=${jsonEncode(report)}');
    } finally {
      await subscription?.cancel();
      if (manager?.hasActiveSession == true) {
        await manager!.closeActiveSession();
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      await bootstrap?.dispose();
      await host.setPreferredLandscape(false);
      await root.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 5)));
}
