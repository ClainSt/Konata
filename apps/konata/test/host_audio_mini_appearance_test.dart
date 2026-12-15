import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, debugPrintSynchronously;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/feature_registry.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

const _capture = ValueKey('host_audio_mini_raster');
const _desktop = ValueKey('audio_desktop_mini_stage');
const _disc = ValueKey('mini_audio_disc_surface');
const _capsule = ValueKey('mini_audio_expanded_capsule');
const _heading = ValueKey('mini_audio_track_title');
const _viewScale = 2.0;
const _fullSize = Size(1000, 720);
const _trackPath = 'CD/01. Probe A.flac';

final class _WindowPort implements PlaybackHostWindowPort {
  _WindowPort(this.setViewport);

  final void Function(Size) setViewport;
  final sizes = <Size>[];
  int exits = 0;

  @override
  Future<bool> isFullScreen() async => false;

  @override
  Future<void> enterDesktopMiniWindow({
    required double width,
    required double height,
  }) async {
    final size = Size(width, height);
    sizes.add(size);
    setViewport(size);
  }

  @override
  Future<void> exitDesktopMiniWindow() async {
    exits++;
    setViewport(_fullSize);
  }

  @override
  Future<void> setAlwaysOnTop(bool enable) async {}

  @override
  Future<void> setFullScreen(bool enable) async {}

  @override
  Future<void> setKeepScreenOn(bool enable) async {}

  @override
  Future<void> setPreferredLandscape(bool landscape) async {}
}

// 只保留这一条内存测试媒体；任何字节读取都不能打开文件或网络。
final class _MemorySource
    implements
        MediaSourceGatewayFactoryPort,
        MediaSourceGateway,
        ByteRangeReadableGateway {
  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async => _MemorySource();

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async =>
      const [];

  @override
  Future<String?> readTextFile(
    String relativePath, {
    int maxBytes = 256 * 1024,
  }) async => null;

  @override
  Future<int?> probeFileLength(String relativePath) async =>
      relativePath == _trackPath ? 4096 : null;

  @override
  Future<Stream<List<int>>> openByteRange(
    String relativePath, {
    required int start,
    int? endInclusive,
  }) async => const Stream<List<int>>.empty();

  @override
  Future<String?> testConnection() async => null;

  @override
  Future<void> close() async {}
}

final class _MemoryBridge implements LocalStreamBridgePort {
  final _opened = <String, ByteRangeReadableGateway>{};

  @override
  int? get port => null;

  @override
  int get activeSessionCount => _opened.length;

  @override
  Future<({String token, Uri url})> registerSession({
    required ByteRangeReadableGateway gateway,
    required String relativePath,
    required String fileName,
    int? knownLength,
    bool ownsGateway = false,
    MediaSourceKind sourceKind = MediaSourceKind.webdav,
  }) async {
    expect(relativePath, _trackPath);
    expect(ownsGateway, isTrue);
    expect(_opened, isEmpty);
    const token = 'mini-audio-memory';
    _opened[token] = gateway;
    return (token: token, url: Uri.https('audio-fixture.invalid', '/$token'));
  }

  @override
  Future<bool> prewarmSessionMetadata(
    String token, {
    int headBytes = 1024 * 1024,
    int tailBytes = 512 * 1024,
  }) async => _opened.containsKey(token);

  @override
  Future<void> unregisterSession(String token) async {
    await _opened.remove(token)?.close();
  }

  @override
  Future<void> close() async {
    for (final token in _opened.keys.toList()) {
      await unregisterSession(token);
    }
  }

  @override
  Never noSuchMethod(Invocation invocation) =>
      throw UnsupportedError('未允许的内存流操作：${invocation.memberName}');
}

// 真实引擎和控制器从公开注入口取得此端口，不能触达原生播放库。
final class _PlaybackPort implements LibMpvClient, LibMpvUnobservable {
  final _fields = <String, Object>{};
  final pauseWrites = <bool>[];
  final loaded = <String>[];

  @override
  final int handleAddress = 1;

  @override
  bool isInitialized = false;

  @override
  bool isDisposed = false;

  final _events = StreamController<MpvClientEvent>.broadcast(sync: true);

  @override
  Stream<MpvClientEvent> get events => _events.stream;

  void position(double seconds) {
    _fields['time-pos'] = seconds;
    _events.add(
      MpvPropertyChangeEvent(
        name: 'time-pos',
        replyUserdata: 10,
        format: MpvFormat.double_,
        doubleValue: seconds,
      ),
    );
  }

  @override
  String errorString(int code) => '软件夹具错误 $code';

  @override
  int initialize() {
    isInitialized = true;
    return 0;
  }

  @override
  int setOptionString(String name, String value) => 0;

  @override
  int setPropertyString(String name, String value) => _set(name, value);

  @override
  int setPropertyFlag(String name, bool value) {
    if (name == 'pause') pauseWrites.add(value);
    return _set(name, value);
  }

  @override
  int setPropertyInt64(String name, int value) => _set(name, value);

  @override
  int setPropertyDouble(String name, double value) => _set(name, value);

  int _set(String name, Object value) {
    _fields[name] = value;
    return 0;
  }

  @override
  String? getPropertyString(String name) => _fields[name] as String?;

  @override
  bool? getPropertyFlag(String name) => _fields[name] as bool?;

  @override
  int? getPropertyInt64(String name) => _fields[name] as int?;

  @override
  double? getPropertyDouble(String name) => _fields[name] as double?;

  @override
  List<MpvTrackInfo> readTrackList() => const [];

  @override
  List<PlaybackChapter> readChapterList({double? totalDurationSeconds}) =>
      const [];

  @override
  List<MpvAudioDevice> readAudioDeviceList() => const [];

  @override
  List<MpvSeekableRange> readDemuxerSeekableRanges() => const [];

  @override
  int observeProperty(int replyUserdata, String name, int format) => 0;

  @override
  int unobserveProperty(int registeredReplyUserdata) => 0;

  @override
  int requestLogMessages(String minLevel) => 0;

  @override
  int command(List<String> args) {
    if (args.first == 'loadfile') {
      loaded.add(args[1]);
      _fields['playlist-count'] = 1;
      _fields['playlist/0/id'] = 3;
    }
    return 0;
  }

  @override
  int commandAsync(int replyUserdata, List<String> args) => command(args);

  @override
  Future<void> dispose() async {
    isDisposed = true;
    await _events.close();
  }
}

final class _Pixels {
  const _Pixels(this.bytes, this.width, this.height, this.origin);

  final ByteData bytes;
  final int width;
  final int height;
  final Offset origin;

  Color at(Offset global) {
    final local = global - origin;
    final x = (local.dx * _viewScale).floor();
    final y = (local.dy * _viewScale).floor();
    expect(x, inInclusiveRange(0, width - 1));
    expect(y, inInclusiveRange(0, height - 1));
    final start = (y * width + x) * 4;
    return Color.fromARGB(
      bytes.getUint8(start + 3),
      bytes.getUint8(start),
      bytes.getUint8(start + 1),
      bytes.getUint8(start + 2),
    );
  }
}

Future<_Pixels> _raster(WidgetTester tester) async {
  final target = find.byKey(_capture);
  final node = tester.renderObject<RenderRepaintBoundary>(target);
  final origin = tester.getTopLeft(target);
  return (await tester.runAsync(() async {
    final image = await node.toImage(pixelRatio: _viewScale);
    try {
      final data = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      return _Pixels(data, image.width, image.height, origin);
    } finally {
      image.dispose();
    }
  }))!;
}

void _expectInk(
  _Pixels raster,
  Rect box,
  Rect surface, {
  required String label,
  required bool dark,
  required double threshold,
}) {
  // 同一行、紧邻原字形外部的空底作参照，避免把渐变或抗锯齿的微差当墨迹。
  final referenceX = box.right + 1.5;
  expect(
    surface.deflate(5).contains(Offset(referenceX, box.center.dy)),
    isTrue,
  );
  var readable = 0;
  var strongest = 1.0;
  for (var y = box.top + .75; y < box.bottom - .5; y += .5) {
    final backdrop = raster.at(Offset(referenceX, y));
    expect(backdrop.a, 1);
    final bg = backdrop.computeLuminance();
    for (var x = box.left + .75; x < box.right - .5; x += .5) {
      final ink = raster.at(Offset(x, y));
      if (ink.a != 1) continue;
      final fg = ink.computeLuminance();
      final contrast = dark ? (fg + .05) / (bg + .05) : (bg + .05) / (fg + .05);
      if (contrast > strongest) strongest = contrast;
      if (contrast >= threshold) readable++;
    }
  }
  expect(
    readable,
    greaterThanOrEqualTo(8),
    reason: '$label 必须有实际像素达到对比 $threshold，峰值 $strongest',
  );
}

Future<void> _loadBundledFont(String family, String path) async {
  final file = File(path);
  if (!file.existsSync()) throw StateError('缺少实际软件验收字体：$path');
  final font = FontLoader(family)
    ..addFont(file.readAsBytes().then(ByteData.sublistView));
  await font.load();
}

void main() {
  for (final platform in KonataPlatform.values) {
    testWidgets('$platform 在定时保存前离开应用也要保留音轨断点，不能复活手动清空的记录', (tester) async {
      final database = KonataDatabaseBundle.openInMemory();
      final records = database.userState.playbackRecords;
      final bridge = _MemoryBridge();
      final client = _PlaybackPort();
      final controller = await tester.runAsync(() async {
        final engine = UnifiedPlaybackEngine();
        final instance = AudioPlaybackController(
          preferences: AudioPlaybackPreferences(
            store: ScopedPrefsStore(database.userState),
          ),
          database: database,
          assets: AudioPlaybackAssets(),
          engine: engine,
          safetyCoordinator: AudiophileSafetyCoordinator(
            engine: engine,
            isWindowsOverride: true,
          ),
          gatewayFactory: _MemorySource(),
          streamBridge: bridge,
          isWindowsOverride: true,
          mpvClientFactoryOverride: () => client,
        );
        const work = WorkId.trusted('work');
        const source = SourceId.trusted('source');
        const album = WorkRecord(id: work, title: '退出测试');
        const origin = MediaSourceRecord(
          id: source,
          kind: MediaSourceKind.webdav,
          label: '内存曲目',
          location: 'https://audio-fixture.invalid/',
        );
        final file = MediaVariantRecord(
          id: VariantId('track'),
          workId: work,
          sourceId: source,
          relativePath: _trackPath,
          fileName: '01. Probe A.flac',
          fileSize: 4096,
          assetKind: AssetKind.cdAlbum,
        );
        database.library.works.upsert(album);
        database.library.mediaSources.upsert(origin);
        database.library.mediaVariants.upsert(file);
        await instance.playCdCollection(
          work: album,
          variants: [file],
          sources: [origin.toReadView()],
        );
        return instance;
      });
      if (controller == null) fail('音频夹具未能启动');
      try {
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              audioPlaybackControllerProvider.overrideWithValue(controller),
            ],
            child: MaterialApp(
              theme: KonataTheme.lightTheme(),
              home: Scaffold(
                body: Stack(
                  children: [
                    buildHostFloatingPlaybackOverlay(
                      registry: FeatureRegistry([featurePlayerAudioManifest]),
                      platform: platform,
                      videoStageOpen: false,
                      audioStageOpen: true,
                      onActiveMiniKindChanged: (_) {},
                      onExpandVideoStage: (_, _, _) {},
                      onExpandAudioStage: () {},
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        Future<void> leave() async {
          if (platform == KonataPlatform.windows) {
            expect(
              await tester.binding.handleRequestAppExit(),
              ui.AppExitResponse.exit,
            );
          } else {
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.hidden,
            );
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.paused,
            );
            tester.binding.handleAppLifecycleStateChanged(
              AppLifecycleState.resumed,
            );
          }
          await tester.pump();
        }

        client.position(12);
        expect(records.listRecent().single.positionSeconds, 12);
        client.position(18);
        expect(controller.currentTrackPositionSeconds, 18);
        expect(records.listRecent().single.positionSeconds, 12);
        await leave();
        expect(records.listRecent().single.positionSeconds, 18);
        expect(controller.playingListenable.value, isTrue);
        records.clearAll(deletedAtMs: DateTime.now().millisecondsSinceEpoch);
        await leave();
        expect(records.listRecent(), isEmpty);
        client.position(22);
        await tester.pumpWidget(const SizedBox.shrink());
        await leave();
        expect(records.listRecent(), isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          await controller.stopAndClose();
          controller.dispose();
          await bridge.close();
          await database.close();
        });
      }
    });
  }

  testWidgets('Windows 真宿主音频小窗明暗墨迹清晰且不重启同一播放会话', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    tester.view.devicePixelRatio = _viewScale;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    addTearDown(tester.view.reset);

    await tester.runAsync(() async {
      await _loadBundledFont(
        'KonataNotoCJK',
        'assets/fonts/KonataNotoCJK-VF.ttf',
      );
      await _loadBundledFont(
        'MaterialIcons',
        'build/unit_test_assets/fonts/MaterialIcons-Regular.otf',
      );
    });

    void setViewport(Size size) => tester.view.physicalSize = size * _viewScale;
    setViewport(_fullSize);

    final window = _WindowPort(setViewport);
    final database = KonataDatabaseBundle.openInMemory();
    final bridge = _MemoryBridge();
    final clients = <_PlaybackPort>[];
    late final UnifiedPlaybackEngine engine;
    AudioPlaybackController? ownedController;
    ({Object error, StackTrace stack})? setupFailure;
    final themeMode = ValueNotifier(ThemeMode.dark);
    final audioOpen = ValueNotifier(false);
    final registry = FeatureRegistry([featurePlayerAudioManifest]);
    final workId = WorkId('host-audio-palette');
    final sourceId = SourceId('host-audio-memory');
    final mini = find.byKey(_capsule);
    final desktop = find.byKey(_desktop);
    final heading = find.byKey(_heading);
    Finder control(String label) => find.descendant(
      of: mini,
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is KonataCapsuleIconButton && widget.tooltip == label,
        description: '真实小窗播控按钮「$label」',
      ),
    );
    Finder glyph(String label) =>
        find.descendant(of: control(label), matching: find.byType(Icon));
    Finder buttonSemantics(String label) => find.descendant(
      of: control(label),
      matching: find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.label == label,
        description: '真实小窗按钮语义「$label」',
      ),
    );

    ({Object error, StackTrace stack})? bodyFailure;
    ({Object error, StackTrace stack})? cleanupFailure;

    void report(String stage, Object error, StackTrace stack) {
      debugPrintSynchronously('[mini-host-fixture] $stage: $error');
      debugPrintSynchronously(stack.toString());
    }

    void rememberCleanup(String stage, Object error, StackTrace stack) {
      cleanupFailure ??= (error: error, stack: stack);
      report(stage, error, stack);
    }

    try {
      final started = await tester.runAsync(() async {
        try {
          // 播放内核的串行 Future 从创建到首次播放都归真实事件循环。
          engine = UnifiedPlaybackEngine();
          final safety = AudiophileSafetyCoordinator(
            engine: engine,
            isWindowsOverride: true,
          );
          final instance = AudioPlaybackController(
            preferences: AudioPlaybackPreferences(
              store: ScopedPrefsStore(database.userState),
            ),
            assets: AudioPlaybackAssets(),
            engine: engine,
            safetyCoordinator: safety,
            gatewayFactory: _MemorySource(),
            streamBridge: bridge,
            windowPort: window,
            isWindowsOverride: true,
            mpvClientFactoryOverride: () {
              final client = _PlaybackPort();
              clients.add(client);
              return client;
            },
          );
          ownedController = instance;
          await instance.playCdCollection(
            work: WorkRecord(id: workId, title: '软件宿主测试'),
            variants: [
              MediaVariantRecord(
                id: VariantId('host-audio-track'),
                workId: workId,
                sourceId: sourceId,
                relativePath: _trackPath,
                fileName: '01. Probe A.flac',
                fileSize: 4096,
                assetKind: AssetKind.cdAlbum,
              ),
            ],
            sources: [
              MediaSourceView(
                id: sourceId,
                kind: MediaSourceKind.webdav,
                label: '内存曲目',
                location: 'https://audio-fixture.invalid/',
              ),
            ],
          );
          return instance;
        } catch (error, stack) {
          setupFailure = (error: error, stack: stack);
          return null;
        }
      });
      if (started == null) {
        final original = setupFailure;
        if (original != null) {
          Error.throwWithStackTrace(original.error, original.stack);
        }
        throw StateError('真实异步播放夹具未返回会话');
      }
      final controller = started;
      final item = controller.snapshot.currentItem!;
      final client = clients.single;
      expect(engine.activeNativeClient, same(client));
      expect(client.loaded, hasLength(1));
      expect(controller.playingListenable.value, isTrue);
      final mediaEpoch = engine.physicalMediaEpoch;

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            audioPlaybackControllerProvider.overrideWithValue(controller),
          ],
          child: ValueListenableBuilder<ThemeMode>(
            valueListenable: themeMode,
            builder: (context, mode, child) => MaterialApp(
              theme: KonataTheme.lightTheme(),
              darkTheme: KonataTheme.darkTheme(),
              themeMode: mode,
              themeAnimationDuration: Duration.zero,
              scrollBehavior: const KonataScrollBehavior(),
              home: const Scaffold(body: SizedBox.expand()),
              builder: (context, route) => RepaintBoundary(
                key: _capture,
                child: buildHostDesktopAudioSurface(
                  registry: registry,
                  platform: KonataPlatform.windows,
                  audioStageOpen: audioOpen,
                  onExpandAudioStage: () => audioOpen.value = true,
                  onCloseAudioStage: () => audioOpen.value = false,
                  child: Stack(
                    children: [
                      route!,
                      Material(
                        type: MaterialType.transparency,
                        child: buildHostFloatingPlaybackOverlay(
                          registry: registry,
                          platform: KonataPlatform.windows,
                          videoStageOpen: false,
                          audioStageOpen: false,
                          onActiveMiniKindChanged: (_) {},
                          onExpandVideoStage: (_, _, _) => fail('单音频会话不应启动视频'),
                          onExpandAudioStage: () => audioOpen.value = true,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(desktop, findsNothing);
      expect(find.byKey(_disc), findsOneWidget);
      await controller.setDesktopMiniWindow(true);
      await tester.pump();
      expect(desktop, findsOneWidget);
      expect(find.byKey(_disc), findsOneWidget);
      expect(window.sizes, [const Size(72, 72)]);
      await tester.tap(find.byKey(_disc));
      await tester.pumpAndSettle();
      expect(mini, findsOneWidget);
      expect(find.descendant(of: desktop, matching: mini), findsOneWidget);
      expect(find.byType(MiniAudioBar), findsOneWidget);
      expect(window.sizes, hasLength(2));

      final miniElement = tester.element(mini);
      final widthRequests = List<Size>.of(window.sizes);
      final bounds = tester.getRect(mini);
      final title = tester.getRect(heading);
      // 桌面根小窗在 Navigator 的 Overlay 外，实际使用语义标签。
      for (final label in ['暂停', '收起', '上一曲']) {
        expect(control(label).hitTestable(), findsOneWidget);
        expect(buttonSemantics(label), findsOneWidget);
        expect(glyph(label), findsOneWidget);
      }
      final primary = tester.getRect(glyph('暂停'));
      final secondary = tester.getRect(glyph('收起'));
      final empty = Offset(title.right + 1.5, title.center.dy);
      final outside = bounds.topLeft - const Offset(3, 3);
      expect(bounds.deflate(5).contains(empty), isTrue);
      expect(tester.getRect(find.byKey(_capture)).contains(outside), isTrue);
      expect(empty.dx, lessThan(tester.getRect(glyph('上一曲')).left));

      Color? darkBase;
      for (final dark in [true, false, true]) {
        themeMode.value = dark ? ThemeMode.dark : ThemeMode.light;
        await tester.pumpAndSettle();
        expect(find.byType(MiniAudioBar), findsOneWidget);
        expect(tester.element(mini), same(miniElement));
        expect(tester.getRect(mini), bounds);
        expect(tester.getRect(heading), title);
        expect(tester.getRect(glyph('暂停')), primary);
        expect(tester.getRect(glyph('收起')), secondary);
        expect(tester.element(mini).palette.isDark, dark);
        expect(window.sizes, widthRequests);
        expect(window.exits, 0);
        expect(clients.single, same(client));
        expect(engine.activeNativeClient, same(client));
        expect(engine.physicalMediaEpoch, mediaEpoch);
        expect(controller.snapshot.currentItem, same(item));
        expect(client.loaded, hasLength(1));

        final raster = await _raster(tester);
        final base = raster.at(empty);
        expect(base.a, 1);
        expect(raster.at(outside).a, 0, reason: '胶囊外侧仍是透明的宿主区域');
        if (dark) {
          expect(base.computeLuminance(), lessThan(.16));
          darkBase ??= base;
          expect(base, darkBase);
        } else {
          expect(base.computeLuminance(), greaterThan(.72));
        }
        for (final (label, rect, ratio) in [
          ('曲名', title, 4.5),
          ('主图标：暂停', primary, 3.0),
          ('次图标：收起', secondary, 3.0),
        ]) {
          _expectInk(
            raster,
            rect,
            bounds,
            label: label,
            dark: dark,
            threshold: ratio,
          );
        }
        expect(tester.takeException(), isNull);
      }

      final pauseWrites = client.pauseWrites.length;
      await tester.tap(control('暂停').hitTestable());
      await tester.pumpAndSettle();
      expect(client.pauseWrites.skip(pauseWrites), [true]);
      expect(controller.playingListenable.value, isFalse);
      expect(control('播放'), findsOneWidget);
      expect(engine.activeNativeClient, same(client));
      expect(engine.physicalMediaEpoch, mediaEpoch);
      expect(controller.snapshot.currentItem?.itemId, item.itemId);
      expect(client.loaded, hasLength(1));
      expect(tester.takeException(), isNull);
    } catch (error, stack) {
      bodyFailure = (error: error, stack: stack);
      // 先记录首错，避免释放链中断时只留下超时而看不到实际断言。
      report('测试体首错', error, stack);
    } finally {
      try {
        await tester.pumpWidget(const SizedBox.shrink());
      } catch (error, stack) {
        rememberCleanup('卸载真实宿主失败', error, stack);
      }

      try {
        // 仅释放链走真实事件循环；保持原有的停止、销毁、关网桥、关库顺序。
        final released = await tester.runAsync(() async {
          const limit = Duration(seconds: 8);
          Future<void> release(
            String stage,
            Future<void> Function() close,
          ) async {
            try {
              await close().timeout(limit);
            } catch (error, stack) {
              rememberCleanup(stage, error, stack);
            }
          }

          final instance = ownedController;
          if (instance != null) {
            final wasDesktop = instance.snapshot.layoutDesktopMiniWindow;
            final exitsBefore = window.exits;
            await release('停止播放失败', () async {
              await instance.stopAndClose();
              if (engine.activeNativeClient != null ||
                  engine.liveNativeClientCount != 0 ||
                  clients.any((client) => !client.isDisposed) ||
                  instance.activeListenable.value ||
                  instance.snapshot.layoutDesktopMiniWindow ||
                  window.exits != exitsBefore + (wasDesktop ? 1 : 0)) {
                throw StateError('真实停止完成但仍有播放器或桌面窗口状态未释放');
              }
            });
            try {
              instance.dispose();
            } catch (error, stack) {
              rememberCleanup('释放播放控制器失败', error, stack);
            }
          }
          await release('关闭内存流网桥失败', () async {
            await bridge.close();
            if (bridge.activeSessionCount != 0) {
              throw StateError('网桥关闭后仍有内存流会话');
            }
          });
          await release('关闭内存数据库失败', database.close);
          return cleanupFailure == null;
        });
        if (released != true && cleanupFailure == null) {
          rememberCleanup(
            '释放阶段未返回成功',
            StateError('真实异步释放未完成'),
            StackTrace.current,
          );
        }
      } catch (error, stack) {
        rememberCleanup('运行真实异步释放失败', error, stack);
      } finally {
        for (final dispose in [themeMode.dispose, audioOpen.dispose]) {
          try {
            dispose();
          } catch (error, stack) {
            rememberCleanup('释放测试监听器失败', error, stack);
          }
        }
      }
    }
    final firstFailure = bodyFailure ?? cleanupFailure;
    if (firstFailure != null) {
      Error.throwWithStackTrace(firstFailure.error, firstFailure.stack);
    }
  });
}
