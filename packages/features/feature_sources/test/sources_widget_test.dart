import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart' show SourceCredentialStore;
import 'package:feature_sources/feature_sources.dart';
import 'package:feature_sources/src/providers.dart' show ignoredFolderIndexStreamProvider, sourceMetadataProvider;
import 'package:feature_sources/src/ui/scan_progress_tabs.dart' show showMissingFiles;
import 'package:feature_sources/src/ui/source_card.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart'
    show OffsetLayer, PaintingContext, RenderBox, RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/test_storage_root.dart';

class _FakeCloudSignIn implements CloudAccountSignInPort {
  _FakeCloudSignIn(this.onFinish);
  final void Function() onFinish;
  int sendCount = 0;
  int finishCount = 0;
  bool cancelled = false;
  @override
  Future<void> sendSms(String phone, {String? nationalNumber}) async {
    expect(phone, '+8613800101234');
    expect(nationalNumber, '13800101234');
    sendCount++;
  }

  @override
  Future<String> finishSms(String code) async {
    expect(code, '123456');
    finishCount++;
    onFinish();
    return 'guangyapan://account_fixture';
  }

  @override
  void cancel() {
    cancelled = true;
  }
}

class _FakeNavigator implements AppNavigator {
  final List<String> openedSettingsSections = <String>[];
  final List<String> switchedSections = <String>[];
  final List<WorkId> openedWorkDetails = <WorkId>[];

  @override
  Future<void> openAudioPlayer({
    required WorkId workId,
    VariantId? variantId,
    int? initialCueTrackIndex,
    int? initialPositionSeconds,
  }) async {}

  @override
  Future<void> openSettings({String? sectionId}) async {
    openedSettingsSections.add(sectionId ?? '');
  }

  @override
  Future<void> openVideoPlayer({required WorkId workId, EpisodeId? episodeId, VariantId? variantId}) async {}

  @override
  Future<void> openWorkDetail(WorkId workId, {String? initialTabId}) async {
    openedWorkDetails.add(workId);
  }

  @override
  Future<bool> pop() async => true;

  @override
  Future<void> switchNavSection(String sectionId) async {
    switchedSections.add(sectionId);
  }
}

class _FakeFilePicker implements FilePickerPort {
  _FakeFilePicker(this.directoryToReturn);

  final String? directoryToReturn;
  int pickCalls = 0;

  @override
  Future<String?> pickDirectory({String? dialogTitle}) async {
    pickCalls++;
    return directoryToReturn;
  }

  @override
  Future<String?> pickImageFile({String? dialogTitle}) async => null;

  @override
  Future<String?> pickSubtitleFile({String? dialogTitle}) async => null;
}

class _FakeHttpClient implements KonataHttpClientPort {
  KonataNetworkConfig _config = const KonataNetworkConfig();

  @override
  KonataNetworkConfig get config => _config;

  @override
  void updateConfig(KonataNetworkConfig next) {
    _config = next;
  }

  @override
  void close() {}

  @override
  Future<KonataHttpResponse> get(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) async => KonataHttpResponse(statusCode: 200, headers: const <String, String>{}, bodyBytes: Uint8List(0));

  @override
  Future<KonataHttpResponse> getWithFallback(
    Uri primaryUri, {
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) => get(primaryUri);

  @override
  Future<KonataHttpResponse> post(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) => get(uri);

  @override
  Future<KonataHttpResponse> postWithFallback(
    Uri primaryUri, {
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) => get(primaryUri);

  @override
  Future<KonataHttpResponse> sendWithFallback({
    required String method,
    required Uri primaryUri,
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) => get(primaryUri);
}

class _FakeGateway implements MediaSourceGateway {
  _FakeGateway([this.delayed]);
  final Completer<String?>? delayed;
  @override
  Future<void> close() async {}

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    if (relativePath == '2024') {
      return const [
        RemoteEntry(name: 'Frieren', relativePath: '2024/Frieren', isDirectory: true),
        RemoteEntry(name: '01.mkv', relativePath: '2024/01.mkv', isDirectory: false, size: 1024 * 1024 * 512),
      ];
    }
    return const [
      RemoteEntry(name: '2024', relativePath: '2024', isDirectory: true),
      RemoteEntry(name: '剧场版', relativePath: '剧场版', isDirectory: true),
      RemoteEntry(name: 'readme.nfo', relativePath: 'readme.nfo', isDirectory: false, size: 2048),
    ];
  }

  @override
  Future<String?> readTextFile(String relativePath, {int maxBytes = 256 * 1024}) async => null;

  @override
  Future<String?> testConnection() async => await delayed?.future;
}

/// 模拟文件暂时不可用，目录和分段读取可以独立恢复。
class _RecoveringGateway extends _FakeGateway implements ByteRangeReadableGateway {
  bool available = false;
  int reads = 0;

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    if (relativePath.isEmpty) return super.listDirectory(relativePath);
    if (!available) return [];
    return super.listDirectory(relativePath);
  }

  @override
  Future<int?> probeFileLength(String relativePath) async => available ? 512 * 1024 * 1024 : null;

  @override
  Future<Stream<List<int>>> openByteRange(String relativePath, {required int start, int? endInclusive}) async {
    reads++;
    Stream<List<int>> range() async* {
      yield Uint8List(endInclusive! - start + 1);
    }

    return range();
  }
}

class _GatedListing extends _FakeGateway {
  final reply = Completer<List<RemoteEntry>>();
  int calls = 0;
  bool closed = false;
  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) {
    calls++;
    return reply.future;
  }

  @override
  Future<void> close() async {
    closed = true;
  }
}

class _FakeGatewayFactory implements MediaSourceGatewayFactoryPort {
  Completer<String?>? delayed;
  MediaSourceGateway? next;
  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async => next ?? _FakeGateway(delayed);
}

class _StubWidgetPipeline extends ScrapePipeline {
  _StubWidgetPipeline({required super.repository, required KonataHttpClientPort httpClient, required this.onRun})
    : super(
        tmdbService: TmdbService(httpClient: httpClient),
        gatewayBuilder: (_) => throw UnimplementedError(),
      );

  final Future<ScrapeProgress> Function(MediaSource source, ScrapeProgressListener? onProgress) onRun;

  @override
  Future<ScrapeProgress> scanAndScrapeSource(
    MediaSource source, {
    List<String>? scanRootsOverride,
    bool Function()? isCancelled,
    ScrapeProgressListener? onProgress,
    ScrapeWorkPersistedListener? onWorkPersisted,
  }) {
    return onRun(source, onProgress);
  }
}

Future<Widget> _wrapTestApp({
  required FeatureSourcesDependencies deps,
  required KonataToastController toastCtrl,
  required Widget child,
  ThemeData? theme,
  SourceScrapeController? scrapeControllerOverride,
}) async {
  return ProviderScope(
    overrides: [
      featureSourcesDependenciesProvider.overrideWithValue(deps),
      if (scrapeControllerOverride != null) sourceScrapeControllerProvider.overrideWithValue(scrapeControllerOverride),
    ],
    child: MaterialApp(
      theme: theme ?? KonataTheme.darkTheme(),
      home: KonataToastScope(
        controller: toastCtrl,
        child: Scaffold(
          body: Stack(
            children: [
              child,
              KonataToastViewport(controller: toastCtrl),
            ],
          ),
        ),
      ),
    ),
  );
}

final class _SourceFaultVault implements SecureStoragePort {
  final values = <String, String>{};
  final mutations = <String>[];
  bool unreadable = true;
  bool failWrite = false;
  Completer<void>? writeGate;

  @override
  Future<String?> read(String key) async {
    if (unreadable) throw StateError('synthetic-source-password');
    return values[key];
  }

  @override
  Future<void> write(String key, String? value) async {
    if (writeGate != null) await writeGate!.future;
    if (failWrite) throw StateError('内部安全存储模拟错误');
    mutations.add(key);
    unreadable = false;
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete(String key) => write(key, null);

  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) async => {
    for (final entry in values.entries)
      if (entry.key.startsWith(prefix) && !unreadable) entry.key: entry.value,
  };
}

Future<void> _captureScanResult(WidgetTester tester, String name) async {
  final root = Platform.environment['KONATA_SCAN_CAPTURE'];
  if (root == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('scan_result_capture')));
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    try {
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
      Directory(root).createSync(recursive: true);
      File('$root/$name.png').writeAsBytesSync(bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes));
    } finally {
      image.dispose();
    }
  });
}

FeatureSourcesDependencies _scanDependencies([KonataDatabaseBundle? databases]) {
  final db = databases ?? KonataDatabaseBundle.openInMemory();
  addTearDown(db.close);
  final bus = InMemoryDomainEventBus();
  addTearDown(bus.dispose);
  final root = TestStorageRoot('D:/Fixture');
  final prefs = ScopedPrefsStore(db.userState);
  final http = _FakeHttpClient();
  final gateway = _FakeGatewayFactory();
  return FeatureSourcesDependencies(
    databases: db,
    storageRoot: root,
    secureStorage: InMemorySecureStorage(),
    diagnosticLog: DiagnosticLogStore(),
    scopedPrefs: prefs,
    domainEventBus: bus,
    navigator: _FakeNavigator(),
    filePicker: _FakeFilePicker(null),
    httpClient: http,
    gatewayFactory: gateway,
    photosStorage: PhotosStorage(storageRoot: root),
    platform: KonataPlatform.androidPhone,
  );
}

class _ReviewProgressController extends SourceScrapeController {
  _ReviewProgressController(FeatureSourcesDependencies deps, {this.liveReviews = false})
    : super(
        databases: deps.databases,
        storageRoot: deps.storageRoot,
        scopedPrefs: deps.scopedPrefs,
        eventBus: deps.domainEventBus,
        httpClient: deps.httpClient,
        gatewayFactory: deps.gatewayFactory,
      );
  final bool liveReviews;
  List<MediaVariant> missing = const [];

  @override
  List<MediaVariant> missingFor(String? sourceId) => missing;

  final requests = <({String id, StreamController<List<SourcePendingReviewWork>> stream})>[];
  ScrapeTaskPhase _current = const ScrapeIdlePhase();

  @override
  ScrapeTaskPhase get phase => _current;

  void finish(String id) {
    _current = ScrapeCompletedPhase(sourceId: id, sourceLabel: id);
    notifyListeners();
  }

  void scraping(String id, {int count = 0}) {
    _current = ScrapeRunningPhase(sourceId: id, sourceLabel: id, processedWorks: count, totalWorks: 10);
    notifyListeners();
  }

  void progress(String id, {int count = 0}) {
    _current = id.isEmpty
        ? const ScrapeIdlePhase()
        : ScrapeScanningPhase(sourceId: id, sourceLabel: id, scannedDirectories: count);
    notifyListeners();
  }

  @override
  Stream<List<SourcePendingReviewWork>> watchNeedsReviewForSource(String sourceId, {bool includeUnmatched = false}) {
    expect(includeUnmatched, isTrue);
    if (liveReviews) return super.watchNeedsReviewForSource(sourceId, includeUnmatched: includeUnmatched);
    final stream = StreamController<List<SourcePendingReviewWork>>();
    addTearDown(() => stream.close());
    requests.add((id: sourceId, stream: stream));
    return stream.stream;
  }
}

void main() {
  testWidgets('文件恢复后仅复查路径会清除过期抽检结果，手动复测视频首尾不丢核对报告', (tester) async {
    final deps = _scanDependencies();
    final repo = StorageScrapeRepository(deps.databases);
    const source = MediaSource(id: 'restore', label: '本地目录', kind: MediaSourceKind.local, location: '/media');
    await repo.upsertMediaSource(source);
    await repo.upsertWork(const Work(id: 'work', title: '验收', scrapeStatus: ScrapeStatus.matched));
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'clip',
        workId: 'work',
        sourceId: 'restore',
        relativePath: '2024/01.mkv',
        fileName: '01.mkv',
        fileSize: 512 * 1024 * 1024,
      ),
    );
    final gateway = _RecoveringGateway();
    (deps.gatewayFactory as _FakeGatewayFactory).next = gateway;
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    await tester.pumpWidget(await _wrapTestApp(deps: deps, toastCtrl: toast, child: const SourcesPage()));
    await _pumpFrames(tester);
    final token = repo.scanCatalogToken;
    Future<void> tap(String text) async {
      await tester.tap(find.text(text));
      await _pumpFrames(tester, count: 12);
      await tester.pumpAndSettle();
    }

    await tap('健康检测');
    expect(find.textContaining('抽检视频长度不可用'), findsOneWidget);
    expect(find.textContaining('Bad state:'), findsNothing);
    await tap('核对全部视频');
    expect(find.text('原路径未返回'), findsOneWidget);
    gateway.available = true;
    await tap('仅复查 1 条差异');
    expect(find.textContaining('健康检测未通过'), findsNothing);
    expect(find.text('已复查 1 条视频 · 未发现差异'), findsOneWidget);
    expect(find.textContaining('首尾抽检通过'), findsNothing);
    expect(gateway.reads, 0);
    await tap('重新抽检');
    expect(find.textContaining('首尾抽检通过'), findsOneWidget);
    expect(gateway.reads, 2);
    expect(find.text('已复查 1 条视频 · 未发现差异'), findsOneWidget);
    gateway.available = false;
    await tap('重新核对');
    expect(find.textContaining('首尾抽检通过'), findsNothing);
    expect(find.text('原路径未返回'), findsOneWidget);

    final delayed = Completer<String?>();
    (deps.gatewayFactory as _FakeGatewayFactory).next = _FakeGateway(delayed);
    await tap('重新抽检');
    expect(find.text('正在抽检视频读取…'), findsOneWidget);
    await tap('关闭');
    delayed.complete('迟到的响应');
    await tester.pumpAndSettle();
    expect(find.textContaining('迟到的响应'), findsNothing);
    expect(repo.scanCatalogToken, token);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final size in [const Size(360, 640), const Size(680, 320), const Size(1040, 700)]) {
    testWidgets('健康检测可全量核对和取消，不改原库或触发刮削 $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final deps = _scanDependencies();
      final repo = StorageScrapeRepository(deps.databases);
      const source = MediaSource(
        id: 'health',
        label: '测试动画库',
        kind: MediaSourceKind.webdav,
        location: 'https://nas.example.com/dav',
      );
      await repo.upsertMediaSource(source);
      await repo.upsertWork(const Work(id: 'work', title: '测试动画', scrapeStatus: ScrapeStatus.matched));
      for (final path in ['2024/01.mkv', '2024/02.mkv', '剧场版/影片.mkv', '忽略/视频.mkv']) {
        await repo.upsertMediaVariant(
          MediaVariant(
            id: path,
            workId: 'work',
            sourceId: source.id,
            relativePath: path,
            fileName: path.split('/').last,
            fileSize: 512 * 1024 * 1024,
          ),
        );
      }
      await repo.addIgnoredFolder(source.id, '忽略');
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      await tester.pumpWidget(await _wrapTestApp(deps: deps, toastCtrl: toast, child: const SourcesPage()));
      await _pumpFrames(tester);
      if (size.height == 320) {
        tester.platformDispatcher.textScaleFactorTestValue = 1.4;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      }
      final token = repo.scanCatalogToken;
      await tester.tap(find.text('健康检测'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已知目录 2/2'), findsOneWidget);
      await tester.tap(find.text('核对全部视频'));
      await _pumpFrames(tester, count: 12);
      await tester.pumpAndSettle();
      Future<void> checkIssuePaths() async {
        expect(find.text('2024/02.mkv'), findsOneWidget);
        // 横屏大字号时下一条可能尚未创建，沿实际列表滚动后再检查。
        await tester.ensureVisible(find.text('2024/02.mkv'));
        await tester.pumpAndSettle();
        expect(find.text('剧场版/影片.mkv'), findsOneWidget);
        await tester.ensureVisible(find.text('剧场版/影片.mkv'));
        await tester.pumpAndSettle();
      }

      expect(find.text('已核对 3 条视频 · 2 条差异'), findsOneWidget);
      await checkIssuePaths();
      expect(find.text('忽略/视频.mkv'), findsNothing);
      final retry = find.text('仅复查 2 条差异');
      await tester.ensureVisible(retry);
      await tester.pumpAndSettle();
      await tester.tap(retry);
      await _pumpFrames(tester, count: 12);
      await tester.pumpAndSettle();
      expect(find.text('已复查 2 条视频 · 仍有 2 条差异'), findsOneWidget);
      await checkIssuePaths();
      final blocked = _GatedListing();
      (deps.gatewayFactory as _FakeGatewayFactory).next = blocked;
      await tester.tap(find.text('重新核对'));
      await _pumpFrames(tester);
      expect(blocked.calls, 1);
      await tester.tap(find.text('取消核对'));
      await tester.pump();
      expect(blocked.closed, isTrue);
      blocked.reply.complete([]);
      await tester.pumpAndSettle();
      expect(blocked.calls, 1);
      expect(find.text('健康检测'), findsOneWidget);
      expect(repo.scanCatalogToken, token);
      expect((await repo.getVariantsByWork('work')), hasLength(4));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('忽略目录和扫描时间按来源刷新，休眠退订，回到列表首帧不丢标签', (tester) async {
    final deps = _scanDependencies();
    final db = deps.databases;
    tester.view.physicalSize = const Size(1024, 700);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (var i = 0; i < 32; i++) {
      db.library.mediaSources.upsert(
        MediaSourceRecord(
          id: SourceId.trusted('s$i'),
          kind: MediaSourceKind.local,
          label: '来源$i',
          location: 'D:/目录/$i',
          createdAtMs: i + 1,
        ),
      );
    }
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);
    await tester.pumpWidget(
      await _wrapTestApp(
        deps: deps,
        toastCtrl: toast,
        child: ValueListenableBuilder<bool>(
          valueListenable: visible,
          child: const SourcesPage(),
          builder: (_, enabled, child) => TickerMode(enabled: enabled, child: child!),
        ),
      ),
    );
    await _pumpFrames(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(SourcesPage)), listen: false);
    final controller = container.read(sourcesControllerProvider);
    KonataSurfaceCard surface(String id) => tester.widget<KonataSurfaceCard>(
      find.descendant(
        of: find.byWidgetPredicate((w) => w is MediaSourceCard && w.source.id == id),
        matching: find.byType(KonataSurfaceCard),
      ),
    );
    final other = surface('s1');
    expect(container.read(sourceMetadataProvider(true).exists), isTrue);
    await controller.addIgnoredFolder('s0', '预告片');
    await _pumpFrames(tester);
    expect(find.text('预告片'), findsOneWidget);
    expect(surface('s1'), same(other));
    await tester.tap(find.text('预告片'));
    await _pumpFrames(tester);
    expect(find.text('预告片'), findsNothing);
    expect(surface('s1'), same(other));
    SourceScopePrefs.writeLastScannedAtMs(deps.scopedPrefs, 's0', 1700000000000);
    await _pumpFrames(tester);
    expect(find.textContaining('上次扫描'), findsOneWidget);
    expect(surface('s1'), same(other));
    await controller.addIgnoredFolder('s0', '花絮');
    await _pumpFrames(tester);
    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await _pumpFrames(tester);
    expect(find.text('花絮'), findsNothing);
    expect(container.read(ignoredFolderIndexStreamProvider.exists), isTrue);
    scroll.jumpTo(0);
    await tester.pump();
    expect(find.text('花絮'), findsOneWidget);
    await _pumpFrames(tester);
    expect(container.read(ignoredFolderIndexStreamProvider.exists), isTrue);
    visible.value = false;
    await _pumpFrames(tester);
    expect(container.read(ignoredFolderIndexStreamProvider.exists), isFalse);
    expect(container.read(sourceMetadataProvider(true).exists), isFalse);
    await controller.removeIgnoredFolder('s0', '花絮');
    await controller.addIgnoredFolder('s0', '访谈');
    SourceScopePrefs.removeSourceMetadata(deps.scopedPrefs, 's0');
    await _pumpFrames(tester);
    expect(find.text('花絮'), findsOneWidget);
    expect(find.text('访谈'), findsNothing);
    visible.value = true;
    await tester.pump();
    expect(find.text('访谈'), findsOneWidget);
    expect(find.text('花絮'), findsNothing);
    expect(find.textContaining('上次扫描'), findsNothing);
    await _pumpFrames(tester);
    expect(container.read(sourceMetadataProvider(true).exists), isTrue);
    expect(container.read(ignoredFolderIndexStreamProvider).requireValue['s0'], ['访谈']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('扫描进度只更新横幅，换源、入库、完成和重新扫描会更新卡片', (tester) async {
    final deps = _scanDependencies();
    final db = deps.databases;

    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final id in ['a', 'b']) {
      db.library.mediaSources.upsert(
        MediaSourceRecord(id: SourceId.trusted(id), kind: MediaSourceKind.local, label: '来源$id', location: 'D:/$id'),
      );
    }
    final controller = _ReviewProgressController(deps);
    addTearDown(controller.dispose);
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);
    await tester.pumpWidget(
      await _wrapTestApp(
        deps: deps,
        toastCtrl: toast,
        scrapeControllerOverride: controller,
        child: ValueListenableBuilder<bool>(
          valueListenable: visible,
          child: const SourcesPage(),
          builder: (_, enabled, child) => TickerMode(enabled: enabled, child: child!),
        ),
      ),
    );
    await _pumpFrames(tester);
    MediaSourceCard card(String id) =>
        tester.widgetList<MediaSourceCard>(find.byType(MediaSourceCard)).singleWhere((item) => item.source.id == id);
    KonataPillButton action(String label) =>
        tester.widget<KonataPillButton>(find.ancestor(of: find.text(label), matching: find.byType(KonataPillButton)));
    expect(card('a').anyScanning, isFalse);
    controller.progress('a');
    await _pumpFrames(tester);
    final first = card('a');
    final other = card('b');
    final scroll = tester.widget<CustomScrollView>(find.byType(CustomScrollView));
    expect(first.scanning, isTrue);
    expect(other.scanning, isFalse);
    expect(other.anyScanning, isTrue);
    expect(action('选择目录').onPressed, isNull);
    expect(action('查看进度').onPressed, isNotNull);
    for (var i = 1; i <= 6; i++) {
      controller.progress('a', count: i);
      await tester.pump();
      expect(find.text('目录 $i'), findsOneWidget);
      expect(card('a'), same(first));
      expect(card('b'), same(other));
      expect(tester.widget<CustomScrollView>(find.byType(CustomScrollView)), same(scroll));
    }
    visible.value = false;
    await _pumpFrames(tester);
    controller.progress('a', count: 15);
    await _pumpFrames(tester);
    expect(find.text('目录 6'), findsOneWidget);
    expect(find.text('目录 15'), findsNothing);
    visible.value = true;
    await _pumpFrames(tester);
    expect(find.text('目录 15'), findsOneWidget);
    controller.progress('b', count: 7);
    await tester.pump();
    expect(card('a').scanning, isFalse);
    expect(card('b').scanning, isTrue);
    expect(find.text('目录 7'), findsOneWidget);
    await tester.tap(find.text('查看详情'));
    await _pumpFrames(tester);
    expect(controller.requests.single.id, 'b');
    Navigator.of(tester.element(find.byType(SourcesPage))).pop();
    await _pumpFrames(tester);
    expect(controller.requests.single.stream.hasListener, isFalse);
    db.library.works.upsert(
      const WorkRecord(id: WorkId.trusted('work'), title: '作品', scrapeStatus: ScrapeStatus.needsReview),
    );
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('file'),
        workId: WorkId.trusted('work'),
        sourceId: SourceId.trusted('b'),
        relativePath: '01.mkv',
        fileName: '01.mkv',
        fileSize: 30,
      ),
    );
    await _pumpFrames(tester);
    final updated = card('b');
    expect(updated.stats.reviewCount, 1);
    expect(updated.stats.videoCount, 1);
    expect(find.text('1 部 · 1 视频'), findsOneWidget);
    controller.progress('b', count: 8);
    await tester.pump();
    expect(card('b'), same(updated));
    expect(find.text('目录 8'), findsOneWidget);
    db.library.works.upsert(
      const WorkRecord(id: WorkId.trusted('work'), title: '更新后的标题', scrapeStatus: ScrapeStatus.needsReview),
    );
    controller.progress('b', count: 9);
    await _pumpFrames(tester);
    expect(card('b'), same(updated));
    expect(find.text('目录 9'), findsOneWidget);
    expect(find.text('待复核 1 ↗'), findsOneWidget);
    db.library.works.upsert(
      const WorkRecord(id: WorkId.trusted('work'), title: '更新后的标题', scrapeStatus: ScrapeStatus.matched),
    );
    await _pumpFrames(tester);
    expect(card('b').stats.reviewCount, 0);
    expect(find.text('待复核 1 ↗'), findsNothing);
    controller.finish('b');
    SourceScopePrefs.writeLastScannedAtMs(deps.scopedPrefs, 'b', 1700000000000);
    await _pumpFrames(tester);
    expect(find.text('扫描完成'), findsOneWidget);
    expect(find.textContaining('上次扫描'), findsOneWidget);
    expect(card('b').anyScanning, isFalse);
    expect(card('b').scanning, isFalse);
    expect(find.text('选择目录'), findsNWidgets(2));
    controller.progress('b', count: 1);
    await _pumpFrames(tester);
    expect(card('b').scanning, isTrue);
    expect(action('选择目录').onPressed, isNull);
    controller.progress('');
    await _pumpFrames(tester);
    expect(card('a').anyScanning, isFalse);
    expect(card('b').anyScanning, isFalse);
    expect(find.byType(ScrapeProgressBanner), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('媒体源首页休眠时释放统计订阅，恢复时显示最新统计并保持原计数过渡', (tester) async {
    final deps = _scanDependencies();
    final db = deps.databases;
    const source = SourceId.trusted('test');
    const work = WorkId.trusted('series');
    db.library.mediaSources.upsert(
      const MediaSourceRecord(id: source, kind: MediaSourceKind.local, label: '本地盘', location: 'D:/Fixture'),
    );
    db.library.works.upsert(const WorkRecord(id: work, title: '测试', scrapeStatus: ScrapeStatus.needsReview));
    void add(String id) {
      db.library.mediaVariants.upsert(
        MediaVariantRecord(
          id: VariantId.trusted(id),
          workId: work,
          sourceId: source,
          relativePath: '$id.mkv',
          fileName: '$id.mkv',
          fileSize: 1024,
        ),
      );
    }

    add('first');
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    final active = ValueNotifier(true);
    addTearDown(active.dispose);
    await tester.pumpWidget(
      await _wrapTestApp(
        deps: deps,
        toastCtrl: toast,
        child: ValueListenableBuilder<bool>(
          valueListenable: active,
          child: const SourcesPage(),
          builder: (_, visible, child) => TickerMode(enabled: visible, child: child!),
        ),
      ),
    );
    await _pumpFrames(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(SourcesPage)), listen: false);
    expect(container.read(sourceStatsStreamProvider.exists), isTrue);
    expect(find.text('1 部 · 1 视频'), findsOneWidget);
    expect(find.text('待复核 1 ↗'), findsOneWidget);
    active.value = false;
    await _pumpFrames(tester);
    expect(container.read(sourceStatsStreamProvider.exists), isFalse);
    add('second');
    db.library.works.upsert(const WorkRecord(id: work, title: '已复核', scrapeStatus: ScrapeStatus.matched));
    await _pumpFrames(tester);
    expect(container.read(sourceStatsStreamProvider.exists), isFalse);
    expect(find.text('1 部 · 1 视频'), findsOneWidget);
    active.value = true;
    await tester.pump();
    expect(find.text('1 部 · 1 视频'), findsOneWidget);
    await _pumpFrames(tester);
    expect(container.read(sourceStatsStreamProvider.exists), isTrue);
    expect(find.text('1 部 · 2 视频'), findsOneWidget);
    expect(find.text('待复核 1 ↗'), findsNothing);
    add('third');
    await _pumpFrames(tester);
    expect(find.text('1 部 · 3 视频'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  test('文件库来源统计读取期间提交的变更会刷新，连接关闭前可取消后续读取', () async {
    final temp = await Directory.systemTemp.createTemp('konata_source_stats_');
    addTearDown(() => temp.delete(recursive: true));
    final db = await KonataDatabaseBundle.openFromStorageRoot(PortableStorageRootService(overrideRootPath: temp.path));
    final deps = _scanDependencies(db);
    final container = ProviderContainer(overrides: [featureSourcesDependenciesProvider.overrideWithValue(deps)]);
    addTearDown(container.dispose);
    const source = SourceId.trusted('a');
    const work = WorkId.trusted('work');
    db.library.mediaSources.upsert(
      const MediaSourceRecord(id: source, kind: MediaSourceKind.local, label: '测试', location: 'D:/Fixture'),
    );
    db.library.works.upsert(const WorkRecord(id: work, title: '作品', scrapeStatus: ScrapeStatus.needsReview));
    final loaded = Completer<SourceLibraryStats>();
    final sub = container.listen(sourceStatsStreamProvider, (_, value) {
      if (loaded.isCompleted) return;
      if (value.hasError) loaded.completeError(value.error!, value.stackTrace);
      if (value.value?['a'] case final stats?) loaded.complete(stats);
    });
    await Future<void>.delayed(Duration.zero);
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('v'),
        workId: work,
        sourceId: source,
        relativePath: '01.mkv',
        fileName: '01.mkv',
        fileSize: 100,
      ),
    );
    final result = await loaded.future.timeout(const Duration(seconds: 5));
    expect(result.videoCount, 1);
    expect(result.reviewCount, 1);
    db.library.works.upsert(const WorkRecord(id: work, title: '已复核', scrapeStatus: ScrapeStatus.matched));
    await Future<void>.delayed(Duration.zero);
    sub.close();
    await container.pump();
    expect(container.read(sourceStatsStreamProvider.exists), isFalse);
  });

  testWidgets('扫描时合并来源统计与待复核读取，连续写入仍会刷新，终态和普通编辑立即更新', (tester) async {
    final deps = _scanDependencies();
    final library = deps.databases.library;
    final controller = _ReviewProgressController(deps, liveReviews: true)..scraping('a');
    addTearDown(controller.dispose);
    final sources = SourcesController(
      databases: deps.databases,
      credentialStore: SourceCredentialStore(storage: deps.secureStorage),
      gatewayFactory: deps.gatewayFactory,
      eventBus: deps.domainEventBus,
    );
    addTearDown(sources.dispose);
    const source = SourceId.trusted('a');
    library.mediaSources.upsert(
      const MediaSourceRecord(id: source, kind: MediaSourceKind.local, label: '测试', location: 'D:/Fixture'),
    );
    void addWork(int id) {
      final work = WorkId.trusted('work$id');
      library.works.upsert(WorkRecord(id: work, title: '作品$id', scrapeStatus: ScrapeStatus.needsReview));
      library.mediaVariants.upsert(
        MediaVariantRecord(
          id: VariantId.trusted('video$id'),
          workId: work,
          sourceId: source,
          relativePath: '$id.mkv',
          fileName: '$id.mkv',
          fileSize: 1024,
        ),
      );
    }

    addWork(0);
    final counts = <int>[];
    final queue = <int>[];
    final stats = sources.watchSourceStats(scanner: controller).listen((next) => counts.add(next['a']!.reviewCount));
    final reviews = controller
        .watchNeedsReviewForSource('a', includeUnmatched: true)
        .listen((items) => queue.add(items.length));
    await tester.pump();
    expect(counts, [1]);
    expect(queue, [1]);
    for (var i = 1; i <= 6; i++) {
      addWork(i);
      controller.scraping('a', count: i);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
    }
    expect(counts, [1, 2]);
    expect(queue, [1, 2]);
    await tester.pump(const Duration(milliseconds: 500));
    expect(queue, [1, 2, 7]);
    await tester.pump(const Duration(seconds: 3));
    expect(counts, [1, 2, 7]);

    addWork(7);
    await tester.pump();
    controller.finish('a');
    await tester.pump();
    expect(counts, [1, 2, 7, 8]);
    expect(queue, [1, 2, 7, 8]);
    library.works.upsert(
      const WorkRecord(id: WorkId.trusted('work7'), title: '已复核', scrapeStatus: ScrapeStatus.matched),
    );
    await tester.pump();
    expect(counts.last, 7);
    expect(queue.last, 7);
    controller.scraping('a');
    addWork(8);
    await tester.pump();
    addWork(9);
    await tester.pump();
    unawaited(reviews.cancel());
    unawaited(stats.cancel());
    await tester.pump(const Duration(seconds: 6));
    expect(counts.last, 8);
    expect(queue.last, 8);
  });

  for (final size in [const Size(360, 640), const Size(680, 320), const Size(1040, 700)]) {
    testWidgets('数百条素材缺项时优先展示视频，切换分类和取消移除后保留索引 $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final deps = _scanDependencies();
      final controller = _ReviewProgressController(deps);
      addTearDown(controller.dispose);
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      MediaVariant item(AssetKind kind, int i, String ext) => MediaVariant(
        id: '$ext-$i',
        workId: 'work',
        sourceId: 'a',
        assetKind: kind,
        relativePath: '动画/$i.$ext',
        fileName: '$i.$ext',
        fileSize: 4096,
      );
      controller.missing = [
        for (int i = 1; i <= 284; i++) item(AssetKind.scanGallery, i, 'jpg'),
        for (int i = 1; i <= 50; i++) item(AssetKind.cdAlbum, i, 'flac'),
        for (int i = 1; i <= 4; i++) item(AssetKind.video, i, 'mkv'),
      ];
      await tester.pumpWidget(
        await _wrapTestApp(
          deps: deps,
          toastCtrl: toast,
          scrapeControllerOverride: controller,
          child: Builder(
            builder: (context) =>
                KonataPillButton.secondary(label: '显示文件', onPressed: () => showMissingFiles(context, controller, 'a')),
          ),
        ),
      );
      if (size.height == 320) {
        tester.platformDispatcher.textScaleFactorTestValue = 1.4;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      }
      await tester.tap(find.text('显示文件'));
      await tester.pumpAndSettle();
      expect(find.text('视频 4'), findsOneWidget);
      expect(find.text('音频 50'), findsOneWidget);
      expect(find.text('扫图 284'), findsOneWidget);
      expect(find.text('动画/1.mkv'), findsOneWidget);
      expect(find.text('动画/1.jpg'), findsNothing);
      final select = find.text('扫图 284');
      await tester.ensureVisible(select);
      await tester.pumpAndSettle();
      await tester.tap(select);
      await tester.pumpAndSettle();
      expect(find.text('动画/1.jpg'), findsOneWidget);
      expect(find.text('动画/1.mkv'), findsNothing);
      final button = find.text('移除索引').first;
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.tap(find.text('保留'));
      await tester.pumpAndSettle();
      expect(controller.missing, hasLength(338));
      expect(find.text('动画/1.jpg'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('查看另一来源的复核列表时不能取消当前扫描', (tester) async {
    final deps = _scanDependencies();
    final controller = _ReviewProgressController(deps)..progress('a', count: 7);
    addTearDown(controller.dispose);
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    await tester.pumpWidget(
      await _wrapTestApp(
        deps: deps,
        toastCtrl: toast,
        scrapeControllerOverride: controller,
        child: Builder(
          builder: (context) => KonataPillButton.secondary(
            label: '查看乙',
            onPressed: () => showScanProgressDialog(context, focusSourceId: 'b', initialTabIndex: 1),
          ),
        ),
      ),
    );
    await tester.tap(find.text('查看乙'));
    await _pumpFrames(tester);
    expect(controller.requests.single.id, 'b');
    expect(find.text('取消扫描'), findsNothing);
    expect(find.text('扫描与刮削进度 · a'), findsNothing);
    controller.progress('b');
    await _pumpFrames(tester);
    expect(find.text('取消扫描'), findsOneWidget);
    expect(find.text('扫描与刮削进度 · b'), findsOneWidget);
    controller.finish('a');
    await _pumpFrames(tester);
    expect(find.text('扫描与刮削进度 · a'), findsNothing);
    expect(controller.requests, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('扫描进度复用订阅，切换来源立即清除旧结果，空闲与退出均退订', (tester) async {
    final deps = _scanDependencies();
    final controller = _ReviewProgressController(deps);
    addTearDown(controller.dispose);
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    await tester.pumpWidget(
      await _wrapTestApp(
        deps: deps,
        toastCtrl: toast,
        scrapeControllerOverride: controller,
        child: Builder(
          builder: (context) => KonataPillButton.secondary(
            label: '打开扫描',
            onPressed: () => showScanProgressDialog(context, initialTabIndex: 1),
          ),
        ),
      ),
    );
    controller.progress('a');
    await tester.tap(find.text('打开扫描'));
    await _pumpFrames(tester);
    final a = controller.requests.single;
    expect(a.id, 'a');
    a.stream.add(const [
      SourcePendingReviewWork(
        work: Work(id: 'a', title: '来源甲作品'),
        variantCount: 2,
      ),
    ]);
    await _pumpFrames(tester);
    expect(find.text('来源甲作品'), findsOneWidget);
    for (var i = 1; i <= 6; i++) {
      controller.progress('a', count: i);
      await tester.pump();
    }
    expect(controller.requests, hasLength(1));
    expect(a.stream.hasListener, isTrue);
    controller.progress('b');
    await tester.pump();
    expect(find.text('来源甲作品'), findsNothing);
    expect(a.stream.hasListener, isFalse);
    final b = controller.requests.last;
    expect(b.id, 'b');
    b.stream.add(const [
      SourcePendingReviewWork(
        work: Work(id: 'b', title: '来源乙作品'),
        variantCount: 1,
      ),
    ]);
    await _pumpFrames(tester);
    expect(find.text('来源乙作品'), findsOneWidget);
    controller.progress('');
    await _pumpFrames(tester);
    expect(b.stream.hasListener, isFalse);
    expect(find.text('来源乙作品'), findsNothing);
    controller.progress('b');
    await _pumpFrames(tester);
    expect(controller.requests, hasLength(3));
    expect(controller.requests.last.stream.hasListener, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(controller.requests.last.stream.hasListener, isFalse);
    expect(tester.takeException(), isNull);
  });

  _registerRealSourcePillInkRegression();
  for (final (size, rootCount) in [(const Size(710, 103.5), 1), (const Size(310, 130), 12)]) {
    testWidgets('已扫目录短视口作用域与列表可达 $size', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final roots = List.generate(rootCount, (i) => '扫描作用域-$i');
      final folders = List.generate(40, (i) => '已扫目录-$i');
      await tester.pumpWidget(
        MaterialApp(
          theme: KonataTheme.lightTheme(),
          home: Scaffold(
            body: Center(
              child: SizedBox(
                width: size.width,
                height: size.height,
                child: ScanVisitedFoldersPane(
                  phase: ScrapeCompletedPhase(selectedRoots: roots),
                  visitedFolders: folders,
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('已勾选扫描作用域 ($rootCount)'), findsOneWidget);
      final scrollable = find.byType(Scrollable);
      expect(scrollable, findsOneWidget);
      await tester.scrollUntilVisible(find.text(folders.last), 100, scrollable: scrollable, maxScrolls: 100);
      await tester.pumpAndSettle();
      expect(find.text(folders.last).hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(
        find.text('已勾选扫描作用域 ($rootCount)'),
        -100,
        scrollable: scrollable,
        maxScrolls: 100,
      );
      await tester.pumpAndSettle();
      expect(find.text('已勾选扫描作用域 ($rootCount)').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }
  for (final (name, size, scale, platform, target, inline) in [
    ('phone-actual-portrait', const Size(375.4, 834.5), 1.0, KonataPlatform.androidPhone, TargetPlatform.android, true),
    (
      'tablet-actual-portrait',
      const Size(812.8, 1219.2),
      1.0,
      KonataPlatform.androidTablet,
      TargetPlatform.android,
      true,
    ),
    (
      'tablet-actual-landscape',
      const Size(1219.2, 812.8),
      1.0,
      KonataPlatform.androidTablet,
      TargetPlatform.android,
      true,
    ),
    ('390-1x', const Size(390, 844), 1.0, KonataPlatform.androidPhone, TargetPlatform.android, true),
    ('390-2x', const Size(390, 844), 2.0, KonataPlatform.androidPhone, TargetPlatform.android, true),
    ('320-2x', const Size(320, 700), 2.0, KonataPlatform.androidPhone, TargetPlatform.android, false),
    ('780-1x', const Size(780, 390), 1.0, KonataPlatform.androidPhone, TargetPlatform.android, true),
    ('580-2x', const Size(580, 700), 2.0, KonataPlatform.windows, TargetPlatform.windows, true),
    ('813-2x', const Size(813, 1219), 2.0, KonataPlatform.androidTablet, TargetPlatform.android, true),
  ]) {
    testWidgets('真实媒体源首页扫描完成状态与操作 $name', (tester) async {
      debugDefaultTargetPlatformOverride = target;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      tester.view.padding = const FakeViewPadding(top: 24, bottom: 32);
      addTearDown(tester.view.reset);
      if (Platform.environment['KONATA_SCAN_CAPTURE'] != null) {
        await tester.runAsync(() async {
          final font = FontLoader('KonataNotoCJK')
            ..addFont(
              File('../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf').readAsBytes().then(ByteData.sublistView),
            );
          await font.load();
          final iconPath = Platform.environment['KONATA_DETAIL_CAPTURE_ICONS'];
          if (iconPath != null) {
            final icons = FontLoader('MaterialIcons')..addFont(File(iconPath).readAsBytes().then(ByteData.sublistView));
            await icons.load();
          }
        });
      }
      final root = Directory('.dart_tool/konata-scan-banner');
      root.createSync(recursive: true);
      final dir = root.createTempSync('fixture-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final bus = InMemoryDomainEventBus();
      addTearDown(bus.dispose);
      final storageRoot = TestStorageRoot(dir.path);
      final prefs = ScopedPrefsStore(db.userState);
      final http = _FakeHttpClient();
      final gateway = _FakeGatewayFactory();
      final repo = StorageScrapeRepository(db);
      const source = MediaSource(
        id: 'src_scan_banner',
        kind: MediaSourceKind.local,
        label: '本地动画收藏媒体源·高码率原盘及特典归档',
        location: 'D:/Anime',
      );
      await repo.upsertMediaSource(source);
      final deps = FeatureSourcesDependencies(
        databases: db,
        storageRoot: storageRoot,
        secureStorage: InMemorySecureStorage(),
        diagnosticLog: DiagnosticLogStore(),
        scopedPrefs: prefs,
        domainEventBus: bus,
        navigator: _FakeNavigator(),
        filePicker: _FakeFilePicker(null),
        httpClient: http,
        gatewayFactory: gateway,
        photosStorage: PhotosStorage(storageRoot: storageRoot),
        platform: platform,
      );
      final controller = SourceScrapeController(
        databases: db,
        storageRoot: storageRoot,
        scopedPrefs: prefs,
        eventBus: bus,
        httpClient: http,
        gatewayFactory: gateway,
        mappingLoaderOverride: () async => null,
        pipelineBuilder: ({required repository, required mappingIndex}) => _StubWidgetPipeline(
          repository: repository,
          httpClient: http,
          onRun: (src, _) async => ScrapeProgress(
            phase: ScrapePhase.completed,
            sourceId: src.id,
            sourceLabel: src.label,
            scannedDirectories: 1234,
            foundFiles: 2468,
            totalWorks: 1234,
            processedWorks: 1234,
            matchedWorks: 1000,
            reviewWorks: 234,
          ),
        ),
      );
      addTearDown(controller.dispose);
      await controller.scanSource(source, scanRootsOverride: const ['2024']);
      expect(controller.phase, isA<ScrapeCompletedPhase>());
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('scan_result_capture'),
          child: await _wrapTestApp(
            deps: deps,
            toastCtrl: toast,
            scrapeControllerOverride: controller,
            child: const SourcesPage(),
          ),
        ),
      );
      await _pumpFrames(tester, count: 12);
      await tester.pumpAndSettle();
      final banner = find.byType(ScrapeProgressBanner);
      expect(banner, findsOneWidget);
      Finder within(Finder f) => find.descendant(of: banner, matching: f);
      final sourceName = within(find.byKey(const ValueKey('scan_result_source')));
      final status = within(find.byKey(const ValueKey('scan_result_status')));
      final inspect = within(find.widgetWithText(KonataPillButton, '查看详情'));
      final dismiss = within(find.byWidgetPredicate((widget) => widget is KonataTooltip && widget.message == '关闭提示'));
      final counts = within(find.byKey(const ValueKey('scan_result_counts')));
      await _captureScanResult(tester, 'scan-completed-$name');
      debugPrint(
        '扫描完成 $name 名称=${tester.getRect(sourceName)} 状态=${tester.getRect(status)} 详情=${tester.getRect(inspect)} 关闭=${tester.getRect(dismiss)} 统计=${tester.getRect(counts)}',
      );
      if (inline) {
        expect(tester.getCenter(status).dy, closeTo(tester.getCenter(inspect).dy, 2));
        expect(tester.getCenter(status).dy, closeTo(tester.getCenter(dismiss).dy, 2));
      }
      final statusRect = tester.getRect(status);
      final inspectRect = tester.getRect(inspect);
      final dismissRect = tester.getRect(dismiss);
      expect(statusRect.overlaps(inspectRect), isFalse);
      expect(statusRect.overlaps(dismissRect), isFalse);
      expect(inspectRect.overlaps(dismissRect), isFalse);
      for (final rect in [statusRect, inspectRect, dismissRect]) {
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(size.width));
        expect(tester.getRect(counts).top, greaterThanOrEqualTo(rect.bottom));
      }
      expect(tester.getRect(sourceName).bottom, lessThanOrEqualTo(tester.getRect(status).top));
      expect(tester.renderObject<RenderParagraph>(sourceName).didExceedMaxLines, isFalse);
      expect(within(find.text('扫描完成')), findsOneWidget);
      expect(within(find.text('刮削完成')), findsNothing);
      for (final label in ['作品 1234/1234', '已匹配 1000', '待复核 234', '未识别 0']) {
        expect(within(find.text(label)), findsOneWidget);
      }
      await tester.ensureVisible(inspect);
      await tester.pumpAndSettle();
      expect(inspect.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      if (name == '390-1x') {
        await tester.tap(inspect);
        await _pumpFrames(tester);
        expect(find.textContaining('扫描与刮削进度'), findsOneWidget);
        await tester.tap(find.widgetWithText(KonataPillButton, '关闭'));
        await tester.pumpAndSettle();
        expect(find.textContaining('扫描与刮削进度'), findsNothing);
      }
      await tester.ensureVisible(dismiss);
      await tester.pumpAndSettle();
      expect(dismiss.hitTestable(), findsOneWidget);
      await tester.tap(dismiss);
      await tester.pumpAndSettle();
      expect(find.byType(ScrapeProgressBanner), findsNothing);
      expect(controller.phase, isA<ScrapeIdlePhase>());
      final cardName = find.text(source.label);
      expect(cardName, findsOneWidget);
      await tester.ensureVisible(cardName);
      await tester.pumpAndSettle();
      final cardParagraph = tester.renderObject<RenderParagraph>(cardName);
      expect(cardParagraph.didExceedMaxLines, isFalse, reason: '媒体源卡片名称不可截断');
      for (var i = 0; i < source.label.length; i++) {
        expect(
          cardParagraph.getBoxesForSelection(TextSelection(baseOffset: i, extentOffset: i + 1)),
          isNotEmpty,
          reason: '媒体源名称第 $i 个字形必须可见',
        );
      }
      expect(cardName.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('编辑连接信息会清除上一次测试结果，外部改动后保存必须重新确认', (tester) async {
    final deps = _scanDependencies();
    final repo = StorageScrapeRepository(deps.databases);
    await repo.upsertMediaSource(
      const MediaSource(id: 's', kind: MediaSourceKind.webdav, label: '旧来源', location: 'https://fixture.invalid/a'),
    );
    final snapshot = (await repo.findSourceById('s'))!;
    final toastCtrl = KonataToastController();
    addTearDown(toastCtrl.dispose);
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      await _wrapTestApp(
        deps: deps,
        toastCtrl: toastCtrl,
        child: Builder(
          builder: (context) => KonataPillButton.primary(
            label: '编辑',
            onPressed: () => showSourceEditorDialog(context, existingSource: snapshot),
          ),
        ),
      ),
    );
    await tester.tap(find.text('编辑'));
    await tester.pumpAndSettle();
    final fields = find.descendant(of: find.byType(KonataGlassDialog), matching: find.byType(EditableText));
    await tester.tap(find.text('测试连通'));
    await tester.pumpAndSettle();
    expect(find.textContaining('连接成功'), findsOneWidget);
    await tester.enterText(fields.at(1), 'https://fixture.invalid/b');
    await tester.pumpAndSettle();
    expect(find.textContaining('连接成功'), findsNothing);
    final gate = Completer<String?>();
    (deps.gatewayFactory as _FakeGatewayFactory).delayed = gate;
    await tester.enterText(fields.last, 'value-a');
    await tester.tap(find.text('测试连通'));
    await tester.pump();
    expect(find.text('测试中...'), findsOneWidget);
    await tester.enterText(fields.last, 'value-b');
    gate.complete(null);
    await tester.pumpAndSettle();
    expect(find.textContaining('连接成功'), findsNothing);
    expect(find.text('测试连通'), findsOneWidget);
    deps.databases.library.engine.execute(
      "CREATE TRIGGER reject_source_update BEFORE UPDATE ON media_sources BEGIN SELECT RAISE(ABORT,'模拟数据库私有信息'); END;",
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('模拟数据库私有信息'), findsNothing);
    expect(find.textContaining('保存媒体源失败'), findsOneWidget);
    expect((await repo.findSourceById('s'))!.location, snapshot.location);
    deps.databases.library.engine.execute('DROP TRIGGER reject_source_update;');

    await repo.upsertMediaSource(snapshot.copyWith(label: '已被修改'));
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.textContaining('媒体源已变化'), findsOneWidget);
    expect((await repo.findSourceById('s'))!.label, '已被修改');
    expect((await repo.findSourceById('s'))!.location, snapshot.location);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('媒体源密码不可读时保留原记录，支持重试、替换及明确清除', (tester) async {
    final root = Directory('.dart_tool/konata-source-recovery');
    root.createSync(recursive: true);
    final dir = root.createTempSync('fixture-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final bus = InMemoryDomainEventBus();
    addTearDown(bus.dispose);
    final storageRoot = TestStorageRoot(dir.path);
    const source = MediaSource(
      id: 'src_password_fixture',
      kind: MediaSourceKind.webdav,
      label: '隔离 WebDAV',
      location: 'https://fixture.invalid/dav',
      username: 'fixture-user',
    );
    const passwordKey = 'konata_v2_source_secret_src_password_fixture';
    const boundKey = 'konata_v3_source_secret_src_password_fixture';
    final vault = _SourceFaultVault()..values[passwordKey] = 'old-password';
    final repo = StorageScrapeRepository(db);
    await repo.upsertMediaSource(source);
    final deps = FeatureSourcesDependencies(
      databases: db,
      storageRoot: storageRoot,
      secureStorage: vault,
      diagnosticLog: DiagnosticLogStore(),
      scopedPrefs: ScopedPrefsStore(db.userState),
      domainEventBus: bus,
      navigator: _FakeNavigator(),
      filePicker: _FakeFilePicker(null),
      httpClient: _FakeHttpClient(),
      gatewayFactory: _FakeGatewayFactory(),
      photosStorage: PhotosStorage(storageRoot: storageRoot),
      platform: KonataPlatform.windows,
    );
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final toastCtrl = KonataToastController();
    addTearDown(toastCtrl.dispose);
    await tester.pumpWidget(
      await _wrapTestApp(
        deps: deps,
        toastCtrl: toastCtrl,
        child: Builder(
          builder: (context) => KonataPillButton.primary(
            label: '编辑测试源',
            onPressed: () async {
              final snapshot = await repo.findSourceById(source.id);
              if (context.mounted) {
                await showSourceEditorDialog(context, existingSource: snapshot);
              }
            },
          ),
        ),
      ),
    );
    Future<void> openEditor() async {
      await tester.tap(find.text('编辑测试源'));
      await tester.pumpAndSettle();
      expect(find.textContaining('无法读取已存密码'), findsOneWidget);
      expect(tester.takeException(), isNull);
    }

    await openEditor();
    expect(find.textContaining('synthetic-source-password'), findsNothing);
    await tester.tap(find.text('测试连通'));
    await tester.pumpAndSettle();
    expect(find.textContaining('请重新输入密码或明确清除'), findsOneWidget);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(vault.mutations, isEmpty);
    expect(vault.values[passwordKey], 'old-password');

    await openEditor();
    vault.unreadable = false;
    final retry = find.text('重新读取密码');
    await tester.ensureVisible(retry);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(find.textContaining('已加密存储，留空保持不变'), findsOneWidget);
    expect(vault.mutations, [boundKey, passwordKey]);
    expect(vault.values[passwordKey], isNull);
    expect(
      ((jsonDecode(vault.values[boundKey]!) as Map<String, dynamic>)['entries'] as Map).values.single,
      'old-password',
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    vault.unreadable = true;
    await openEditor();
    final password = find.descendant(of: find.byType(KonataGlassDialog), matching: find.byType(EditableText)).last;
    await tester.ensureVisible(password);
    await tester.enterText(password, 'replacement-password');
    final gate = Completer<void>();
    vault.writeGate = gate;
    vault.failWrite = true;
    await tester.tap(find.text('保存'));
    await tester.pump();
    expect(find.text('保存中...'), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.text('保存中...'), findsOneWidget);
    gate.complete();
    await tester.pumpAndSettle();
    expect(find.textContaining('内部安全存储模拟错误'), findsNothing);
    expect(find.textContaining('凭据未能确认'), findsOneWidget);
    expect(vault.mutations, [boundKey, passwordKey]);
    vault.failWrite = false;
    vault.writeGate = null;
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(vault.mutations, [boundKey, passwordKey, boundKey, passwordKey]);
    expect(vault.values[passwordKey], isNull);
    expect(
      ((jsonDecode(vault.values[boundKey]!) as Map<String, dynamic>)['entries'] as Map).values.single,
      'replacement-password',
    );

    vault.unreadable = true;
    await openEditor();
    final clear = find.text('清除已存储的登录密码');
    await tester.ensureVisible(clear);
    await tester.tap(clear);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(vault.mutations, [boundKey, passwordKey, boundKey, passwordKey, boundKey, passwordKey]);
    expect(vault.values[passwordKey], isNull);
    expect(((jsonDecode(vault.values[boundKey]!) as Map<String, dynamic>)['entries'] as Map).values.single, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('媒体源主页面与编辑弹窗在四组标准视口与明暗双主题下零溢出且交互闭环', (tester) async {
    final tempRoot = Directory.systemTemp.createTempSync('konata_src_ui_');
    addTearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final eventBus = InMemoryDomainEventBus();
    addTearDown(eventBus.dispose);
    final navigator = _FakeNavigator();
    final picker = _FakeFilePicker('D:/NewAnime');
    final storageRoot = TestStorageRoot(tempRoot.path);
    final prefs = ScopedPrefsStore(db.userState);
    final photos = PhotosStorage(storageRoot: storageRoot);

    final repo = StorageScrapeRepository(db);
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'src_ui_1',
        kind: MediaSourceKind.webdav,
        label: '家庭主力 WebDAV 动画库超长名称测试字段',
        location: 'https://nas.example.com:5006/bangumi/collection',
        username: 'admin',
      ),
    );
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'src_ui_2',
        kind: MediaSourceKind.smb,
        label: '客厅 NAS SMB 共享',
        location: 'smb://192.168.1.10/Anime',
      ),
    );
    await repo.addIgnoredFolder('src_ui_1', 'NCOP/2024');
    await repo.upsertWork(
      const Work(
        id: 'w_ui_1',
        title: '葬送的芙莉莲',
        scrapeStatus: ScrapeStatus.needsReview,
        reviewReason: 'ambiguous_candidates',
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'var_ui_1',
        workId: 'w_ui_1',
        sourceId: 'src_ui_1',
        relativePath: 'Frieren/01.mkv',
        fileName: '01.mkv',
        fileSize: 1024,
      ),
    );

    var cloudAuthorized = false;
    var cloudRemovals = 0;
    final fakeSignIn = _FakeCloudSignIn(() => cloudAuthorized = true);
    final deps = FeatureSourcesDependencies(
      databases: db,
      storageRoot: storageRoot,
      secureStorage: InMemorySecureStorage(),
      diagnosticLog: DiagnosticLogStore(),
      scopedPrefs: prefs,
      domainEventBus: eventBus,
      navigator: navigator,
      filePicker: picker,
      httpClient: _FakeHttpClient(),
      gatewayFactory: _FakeGatewayFactory(),
      photosStorage: photos,
      platform: KonataPlatform.windows,
      listCloudAccountLocations: () async =>
          cloudAuthorized ? const [(location: 'guangyapan://account_fixture', maskedPhone: '138****1234')] : const [],
      removeCloudAccountLocation: (location) async {
        expect(location, 'guangyapan://account_fixture');
        cloudRemovals++;
        cloudAuthorized = false;
      },
      createCloudSignIn: (expectedLocation) {
        expect(expectedLocation, isNull);
        return fakeSignIn;
      },
    );

    const viewports = <Size>[Size(390, 780), Size(780, 390), Size(1024, 700), Size(1440, 900)];

    for (final theme in [KonataTheme.darkTheme(), KonataTheme.lightTheme()]) {
      for (final viewport in viewports) {
        tester.view.physicalSize = viewport;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        final toastCtrl = KonataToastController();
        addTearDown(toastCtrl.dispose);

        await tester.pumpWidget(
          await _wrapTestApp(
            deps: deps,
            toastCtrl: toastCtrl,
            theme: theme,
            child: featureSourcesManifest.navSections.first.viewBuilder(const ViewSlotContext()) as Widget,
          ),
        );
        await tester.pumpAndSettle();

        expect(tester.takeException(), isNull);
        expect(find.text('尚未配置 TMDB API 凭证'), findsNothing);
        expect(find.textContaining('家庭主力 WebDAV'), findsOneWidget);
        expect(find.text('WebDAV'), findsOneWidget);
        expect(find.text('SMB 共享'), findsOneWidget);
        expect(find.text('1 部 · 1 视频'), findsOneWidget);
        expect(find.text('全部扫描'), findsNothing);
        expect(find.text('扫库刮削'), findsNothing);
        expect(find.byTooltip('更多媒体源操作'), findsNothing);
        expect(find.text('待复核 1 ↗'), findsOneWidget);
      }
    }

    expect(find.text('去配置'), findsNothing);

    await tester.tap(find.byKey(const Key('sources_add_button')));
    await tester.pumpAndSettle();
    expect(find.descendant(of: find.byType(KonataGlassDialog), matching: find.text('添加媒体源')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('source_kind_dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('光鸭云盘（实验性）'));
    await tester.pumpAndSettle();
    expect(find.textContaining('本机尚无已授权光鸭账号'), findsOneWidget);
    expect(find.textContaining('密码（'), findsNothing);
    expect(find.text('选择范围'), findsNothing);
    expect(tester.getCenter(find.text('登录账号')).dx, lessThan(tester.getCenter(find.text('测试连通').last).dx));
    await tester.tap(find.text('登录账号'));
    await tester.pumpAndSettle();
    expect(find.text('光鸭账号授权'), findsOneWidget);
    final phoneField = find.descendant(of: find.byType(KonataGlassDialog).last, matching: find.byType(EditableText));
    expect(tester.widget<EditableText>(phoneField.first).controller.text, '+86');
    await tester.enterText(phoneField.at(1), '13800101234');
    await tester.tap(find.text('发送验证码'));
    await tester.pumpAndSettle();
    expect(fakeSignIn.sendCount, 1);
    await tester.enterText(phoneField.last, '123456');
    await tester.tap(find.text('确认授权'));
    await tester.pumpAndSettle();
    expect(fakeSignIn.finishCount, 1);
    expect(fakeSignIn.cancelled, isTrue);
    expect(find.text('光鸭账号 1 (138****1234)'), findsOneWidget);
    final removeAccount = find.byKey(const ValueKey('source_remove_cloud_account'));
    expect(removeAccount, findsOneWidget);
    await tester.tap(removeAccount);
    await tester.pumpAndSettle();
    expect(find.text('解除账号授权？'), findsOneWidget);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    expect(cloudRemovals, 0);
    expect(find.text('光鸭账号 1 (138****1234)'), findsOneWidget);

    // 已绑定源的注销不会删除媒体源或索引。
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'cloud_bound_fixture',
        kind: MediaSourceKind.cloudDrive,
        label: '已绑定云盘',
        location: 'guangyapan://account_fixture',
      ),
    );
    await tester.tap(removeAccount);
    await tester.pumpAndSettle();
    expect(find.textContaining('已绑定 1 个媒体源'), findsOneWidget);
    await tester.tap(find.text('确认解除授权'));
    await tester.pumpAndSettle();
    expect(cloudRemovals, 1);
    expect(find.textContaining('本机尚无已授权光鸭账号'), findsOneWidget);
    expect(find.text('光鸭账号 1 (138****1234)'), findsNothing);
    expect((await repo.getMediaSources()).any((source) => source.id == 'cloud_bound_fixture'), isTrue);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const ValueKey('source_kind_dropdown')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('本地目录'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('浏览'));
    await tester.pumpAndSettle();
    expect(picker.pickCalls, 1);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final sourcesAfterAdd = await repo.getMediaSources();
    expect(sourcesAfterAdd.any((s) => s.location == 'D:/NewAnime'), isTrue);
    expect(find.text('本地磁盘'), findsOneWidget);

    // 验证目录范围选择器与已选目录管理面板交互。
    await tester.tap(find.text('选择目录').first);
    await tester.pumpAndSettle();
    expect(find.text('readme.nfo'), findsOneWidget);
    expect(find.text('已选目录 · 0（点击管理）'), findsOneWidget);
    final scanButton = find.byKey(const ValueKey('source_start_scan'));
    expect(tester.widget<KonataPillButton>(scanButton).onPressed, isNull);
    expect(find.byTooltip('选择扫描目录'), findsOneWidget);
    expect(find.text('仅保存范围'), findsNothing);
    expect(find.text('忽略缓存重扫'), findsNothing);

    await tester.tap(find.byType(Checkbox).at(1));
    await tester.pumpAndSettle();
    expect(find.text('扫描'), findsOneWidget);
    expect(tester.widget<KonataPillButton>(scanButton).onPressed, isNotNull);

    await tester.tap(find.byKey(const ValueKey('source_selected_scope_entry')));
    await tester.pumpAndSettle();
    expect(find.text('返回浏览目录'), findsOneWidget);
    expect(find.text('全选'), findsOneWidget);
    expect(find.text('反选'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('source_scope_back_to_browse')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('选择目录'), findsWidgets);
    await tester.tap(find.text('选择目录').first);
    await tester.pumpAndSettle();
    expect(tester.widget<KonataPillButton>(scanButton).onPressed, isNull);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    // 确认期间另一个页面改了来源，旧按钮不能把替换后的来源也移除。
    await tester.tap(find.byTooltip('删除').first);
    await tester.pumpAndSettle();
    final before = await repo.getMediaSources();
    final deleting = before.singleWhere((s) => find.text('移除媒体源「${s.label}」？').evaluate().isNotEmpty);
    await repo.upsertMediaSource(deleting.copyWith(label: '已换名的源'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认移除索引'));
    await tester.pumpAndSettle();
    expect((await repo.findSourceById(deleting.id))?.label, '已换名的源');
    expect(find.textContaining('媒体源已变化'), findsOneWidget);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();

    // 验证移除确认弹窗与安全承诺文案。
    await tester.tap(find.byTooltip('删除').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('安全承诺'), findsOneWidget);
    await tester.tap(find.text('确认移除索引'));
    await tester.pumpAndSettle();
    expect((await repo.getMediaSources()).length, 3);
  });

  testWidgets('扫库进度横幅、全功能扫描进度弹窗及手机横屏双栏目录选择器正常运行', (tester) async {
    final tempRoot = Directory.systemTemp.createTempSync('konata_src_scan_ui_');
    addTearDown(() {
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final eventBus = InMemoryDomainEventBus();
    addTearDown(eventBus.dispose);
    final navigator = _FakeNavigator();
    final storageRoot = TestStorageRoot(tempRoot.path);
    final prefs = ScopedPrefsStore(db.userState);
    final photos = PhotosStorage(storageRoot: storageRoot);

    final repo = StorageScrapeRepository(db);
    const source = MediaSource(id: 'src_scan_ui', kind: MediaSourceKind.local, label: '动画盘', location: 'D:/Anime');
    await repo.upsertMediaSource(source);
    await repo.upsertWork(
      const Work(
        id: 'w_rev_ui',
        title: '孤独摇滚待复核',
        scrapeStatus: ScrapeStatus.needsReview,
        reviewReason: 'close_candidates',
      ),
    );
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'var_rev_ui',
        workId: 'w_rev_ui',
        sourceId: 'src_scan_ui',
        relativePath: 'Bocchi/01.mkv',
        fileName: '01.mkv',
        fileSize: 1024,
      ),
    );

    final fakeHttp = _FakeHttpClient();
    final deps = FeatureSourcesDependencies(
      databases: db,
      storageRoot: storageRoot,
      secureStorage: InMemorySecureStorage(),
      diagnosticLog: DiagnosticLogStore(),
      scopedPrefs: prefs,
      domainEventBus: eventBus,
      navigator: navigator,
      filePicker: _FakeFilePicker(null),
      httpClient: fakeHttp,
      gatewayFactory: _FakeGatewayFactory(),
      photosStorage: photos,
      platform: KonataPlatform.androidPhone,
    );

    List<String>? chosenScanPaths;
    final enteredScrape = Completer<void>();
    final allowFinish = Completer<void>();
    final scrapeController = SourceScrapeController(
      databases: db,
      storageRoot: storageRoot,
      scopedPrefs: prefs,
      eventBus: eventBus,
      httpClient: fakeHttp,
      gatewayFactory: _FakeGatewayFactory(),
      mappingLoaderOverride: () async => null,
      pipelineBuilder: ({required repository, required mappingIndex}) => _StubWidgetPipeline(
        repository: repository,
        httpClient: fakeHttp,
        onRun: (src, onProgress) async {
          onProgress?.call(
            ScrapeProgress(
              phase: ScrapePhase.scraping,
              sourceId: src.id,
              sourceLabel: src.label,
              currentItemName: '葬送的芙莉莲',
              scannedDirectories: 4,
              foundFiles: 30,
              totalWorks: 5,
              processedWorks: 2,
              performance: const ScrapePerformance(
                elapsed: Duration(seconds: 8),
                processing: Duration(seconds: 6),
                requests: {'tmdb · 分集': (count: 2, micros: 1500000)},
                slowest: [(title: '葬送的芙莉莲', micros: 1700000, stage: 'tmdb · 分集')],
                persistMicros: 30000,
                timeouts: 0,
                retries: 1,
                hits: 1,
                lookups: 3,
                skipped: 0,
                failures: 0,
                workMicros: 1900000,
              ),
              matchedWorks: 1,
              unmatchedWorks: 1,
              selectedRoots: const <String>['2024'],
              folderVideoCounts: const <String, int>{'2024/Frieren': 24},
              completedFolders: const <String>{'2024/Frieren'},
            ),
          );
          enteredScrape.complete();
          await allowFinish.future;
          return ScrapeProgress(
            phase: ScrapePhase.completed,
            errorMessage: '1 部已合并，播放历史、作品图片未完整迁移',
            sourceId: src.id,
            sourceLabel: src.label,
            scannedDirectories: 4,
            foundFiles: 30,
            totalWorks: 5,
            processedWorks: 5,
            matchedWorks: 4,
            reviewWorks: 1,
            selectedRoots: const <String>['2024'],
            folderVideoCounts: const <String, int>{'2024/Frieren': 24},
            completedFolders: const <String>{'2024/Frieren'},
          );
        },
      ),
    );
    addTearDown(scrapeController.dispose);
    final scanFuture = scrapeController.scanSource(source, scanRootsOverride: const ['2024']);
    await enteredScrape.future;

    tester.view.physicalSize = const Size(780, 390);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final toastCtrl = KonataToastController();
    addTearDown(toastCtrl.dispose);

    await tester.pumpWidget(
      await _wrapTestApp(
        deps: deps,
        toastCtrl: toastCtrl,
        scrapeControllerOverride: scrapeController,
        child: Builder(
          builder: (context) => ListenableBuilder(
            listenable: scrapeController,
            builder: (context, _) => Column(
              children: [
                ScrapeProgressBanner(
                  phase: scrapeController.phase,
                  onInspectDetail: () => showScanProgressDialog(context, focusSourceId: 'src_scan_ui'),
                  onCancelScan: scrapeController.cancelActiveScan,
                  onDismissTerminal: scrapeController.dismissTerminalBanner,
                ),
                const SizedBox(height: 12),
                KonataPillButton.primary(
                  label: '打开进度',
                  onPressed: () => showScanProgressDialog(context, focusSourceId: 'src_scan_ui'),
                ),
                KonataPillButton.secondary(
                  label: '打开目录',
                  onPressed: () => showSourceFolderPickerDialog(
                    context,
                    sourceId: 'src_scan_ui',
                    kind: MediaSourceKind.local,
                    location: 'D:/Anime',
                    sourceLabel: '动画盘',
                    onScanSelected: (paths) async {
                      chosenScanPaths = paths;
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await _pumpFrames(tester);

    expect(tester.takeException(), isNull);
    expect(find.text('正在刮削'), findsOneWidget);
    expect(find.text('作品 2/5'), findsOneWidget);

    await tester.tap(find.text('打开进度'));
    await _pumpFrames(tester);
    expect(find.text('扫描与刮削进度 · 动画盘'), findsOneWidget);
    expect(find.text('已扫目录 (1)'), findsOneWidget);
    expect(find.text('待复核条目 (1)'), findsOneWidget);
    expect(find.text('2024/Frieren'), findsOneWidget);

    Stream<List<SourcePendingReviewWork>>? reviewStream() => tester
        .widget<StreamBuilder<List<SourcePendingReviewWork>>>(find.byType(StreamBuilder<List<SourcePendingReviewWork>>))
        .stream;
    await tester.tap(find.text('未识别 1 ↗'));
    await _pumpFrames(tester);
    expect(find.text('孤独摇滚待复核'), findsOneWidget);
    await tester.tap(find.text('性能统计'));
    await _pumpFrames(tester);
    expect(find.textContaining('预计剩余 9秒'), findsWidgets);
    expect(find.textContaining('单部平均'), findsOneWidget);
    expect(tester.takeException(), isNull);
    tester.view.physicalSize = const Size(360, 740);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await _pumpFrames(tester);
    expect(tester.takeException(), isNull);
    expect(find.text('性能统计').hitTestable(), findsOneWidget);
    expect(tester.getSize(find.byType(KonataSmoothSectionSwitcher).last).height, greaterThan(100));
    tester.platformDispatcher.clearTextScaleFactorTestValue();
    tester.view.physicalSize = const Size(780, 390);
    await _pumpFrames(tester);
    final beforeTabSwitch = reviewStream();
    expect(beforeTabSwitch, isNotNull);
    await tester.tap(find.text('待复核条目 (1)'));
    await _pumpFrames(tester);
    expect(reviewStream(), same(beforeTabSwitch));
    expect(find.text('孤独摇滚待复核'), findsOneWidget);
    expect(find.text('1 个文件'), findsOneWidget);
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'var_rev_new',
        workId: 'w_rev_ui',
        sourceId: 'src_scan_ui',
        relativePath: 'Bocchi/02.mkv',
        fileName: '02.mkv',
        fileSize: 1024,
      ),
    );
    await _pumpFrames(tester);
    expect(find.text('2 个文件'), findsOneWidget);
    expect(reviewStream(), same(beforeTabSwitch));
    expect(find.text('多个候选分数接近，需人工核实'), findsOneWidget);

    final previous = (await repo.findWorkById('w_rev_ui'))!;
    await repo.upsertWork(previous.copyWith(scrapeStatus: ScrapeStatus.unmatched, clearReviewReason: true));
    await _pumpFrames(tester);
    expect(find.text('待复核条目 (1)'), findsOneWidget);
    expect(find.text('未识别，可手动匹配'), findsOneWidget);
    expect(find.text('2 个文件'), findsOneWidget);
    await tester.tap(find.text('查看详情').last);
    await _pumpFrames(tester);
    expect(navigator.openedWorkDetails, [const WorkId.trusted('w_rev_ui')]);

    allowFinish.complete();
    await scanFuture;
    await _pumpFrames(tester);
    expect(find.text('扫描完成'), findsOneWidget);
    expect(find.text('1 部已合并，播放历史、作品图片未完整迁移'), findsOneWidget);
    expect(find.text('已匹配 4'), findsOneWidget);
    expect(find.text('待复核 1'), findsOneWidget);
    expect(find.text('未识别 0'), findsOneWidget);
    expect(find.byKey(const ValueKey('scan_result_source')), findsOneWidget);

    await tester.tap(find.text('打开目录'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('已选目录 · 0'), findsOneWidget);
    expect(find.text('当前未勾选扫描目录'), findsOneWidget);

    final scan = find.byKey(const ValueKey('source_start_scan'));
    expect(tester.widget<KonataPillButton>(scan).onPressed, isNull);
    expect(chosenScanPaths, isNull);
    // 手机横屏目录浏览侧同样必须明确选中路径才可扫描。
    await tester.tap(find.byType(Checkbox).at(1));
    await tester.pumpAndSettle();
    expect(tester.widget<KonataPillButton>(scan).onPressed, isNotNull);
    await tester.tap(scan);
    await tester.pumpAndSettle();
    expect(chosenScanPaths, isNotNull);
    expect(chosenScanPaths, hasLength(1));
    expect(chosenScanPaths!.single, isNotEmpty);
    expect(tester.takeException(), isNull);
  });
}

Future<void> _pumpFrames(WidgetTester tester, {int count = 6}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

class _SourcePillRecordingContext extends PaintingContext {
  _SourcePillRecordingContext(super.layer, super.bounds);

  void finish() => stopRecordingIfNeeded();
}

class _SourcePillFontManifest extends CachingAssetBundle {
  _SourcePillFontManifest(this.canonical);

  final bool canonical;

  @override
  Future<ByteData> load(String key) async {
    if (key != 'FontManifest.json') return rootBundle.load(key);
    return ByteData.sublistView(
      Uint8List.fromList(
        utf8.encode(
          jsonEncode([
            if (canonical)
              {
                'family': KonataTheme.uiFontFamily,
                'fonts': [
                  {'asset': 'assets/fonts/KonataNotoCJK-VF.ttf'},
                ],
              },
          ]),
        ),
      ),
    );
  }
}

class _PillConnectionGateway extends _FakeGateway implements MediaSourceGatewayFactoryPort {
  final requests = <Completer<String?>>[];

  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async => this;

  @override
  Future<String?> testConnection() {
    final request = Completer<String?>();
    requests.add(request);
    return request.future;
  }
}

typedef _SourcePillInk = ({double box, double highBox, double centroid, List<Object?> geometry});

Future<_SourcePillInk> _captureSourcePillInk(WidgetTester tester, Finder label, double dpr) async {
  expect(label, findsOneWidget);
  final pill = find.ancestor(of: label, matching: find.byType(KonataPillButton));
  final fill = find.descendant(of: pill, matching: find.byType(AnimatedContainer));
  final outer = tester.getRect(fill);
  final labelRect = tester.getRect(label);
  final paragraph = tester.renderObject<RenderParagraph>(label);
  final parent = paragraph.parent! as RenderBox;
  final origin = Offset((labelRect.left * dpr).floorToDouble() / dpr, (labelRect.top * dpr).floorToDouble() / dpr);
  final bounds = Rect.fromLTWH(0, 0, labelRect.right - origin.dx + 1, labelRect.bottom - origin.dy + 1);
  final layer = OffsetLayer();
  final paint = _SourcePillRecordingContext(layer, bounds);
  // 画真实按钮文字的父渲染对象，不在夹具中手动模拟字形位移。
  parent.paint(paint, labelRect.topLeft - origin);
  paint.finish();
  final centers = (await tester.runAsync(() async {
    final image = await layer.toImage(bounds, pixelRatio: dpr);
    try {
      final rgba = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      var lowTop = image.height;
      var lowBottom = -1;
      var highTop = image.height;
      var highBottom = -1;
      var mass = 0;
      var weightedY = 0.0;
      for (var y = 0; y < image.height; y++) {
        for (var x = 0; x < image.width; x++) {
          final alpha = rgba.getUint8((image.width * y + x) * 4 + 3);
          if (alpha > 2) {
            mass += alpha;
            weightedY += alpha * (y + 0.5);
          }
          if (alpha > 12) {
            if (y < lowTop) lowTop = y;
            if (y > lowBottom) lowBottom = y;
          }
          if (alpha > 32) {
            if (y < highTop) highTop = y;
            if (y > highBottom) highBottom = y;
          }
        }
      }
      expect(mass, greaterThan(0));
      expect(lowBottom, greaterThan(lowTop));
      expect(highBottom, greaterThan(highTop));
      final correction = origin.dy - outer.center.dy;
      return (
        low: correction + (lowTop + lowBottom + 1) / (2 * dpr),
        high: correction + (highTop + highBottom + 1) / (2 * dpr),
        mass: correction + weightedY / mass / dpr,
      );
    } finally {
      image.dispose();
    }
  }))!;
  final node = tester.getSemantics(label);
  final semantics = node.getSemanticsData();
  final button = tester.renderObject<RenderBox>(pill);
  final hit = tester.hitTestOnBinding(tester.getCenter(pill)).path;
  return (
    box: centers.low,
    highBox: centers.high,
    centroid: centers.mass,
    geometry: [
      outer,
      labelRect,
      paragraph.size,
      paragraph.didExceedMaxLines,
      semantics.label,
      node.rect,
      semantics.hasAction(ui.SemanticsAction.tap),
      hit.any((entry) => identical(entry.target, button)),
      FocusManager.instance.primaryFocus?.debugLabel,
    ],
  );
}

Future<void>? _confirmedSourcePillFont;

void _registerRealSourcePillInkRegression() {
  for (final (dpr, systemScale) in const [(1.0, 1.0), (1.25, 1.25), (2.0, 2.0)]) {
    for (final dark in [false, true]) {
      testWidgets('真实媒体源卡与编辑器的连通按钮文字光学对齐 $dpr/$dark', (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.windows;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.devicePixelRatio = dpr;
        tester.view.physicalSize = Size(1100 * dpr, 850 * dpr);
        tester.platformDispatcher.textScaleFactorTestValue = systemScale;
        addTearDown(tester.view.reset);
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        await tester.runAsync(
          () => _confirmedSourcePillFont ??= () async {
            final path = File('../../../apps/konata/assets/fonts/KonataNotoCJK-VF.ttf');
            await (FontLoader(KonataTheme.uiFontFamily)..addFont(path.readAsBytes().then(ByteData.sublistView))).load();
          }(),
        );
        final semantics = tester.ensureSemantics();
        final directory = Directory.systemTemp.createTempSync('source-pill-ink-');
        addTearDown(() => directory.deleteSync(recursive: true));
        final storage = TestStorageRoot(directory.path);
        final db = KonataDatabaseBundle.openInMemory();
        addTearDown(db.close);
        final bus = InMemoryDomainEventBus();
        addTearDown(bus.dispose);
        final toast = KonataToastController();
        addTearDown(toast.dispose);
        final gateway = _PillConnectionGateway();
        const source = MediaSource(
          id: 'source-pill-ink-fixture',
          kind: MediaSourceKind.webdav,
          label: '隔离测试目录',
          location: 'https://fixture.invalid/dav',
          username: 'fixture-user',
        );
        await StorageScrapeRepository(db).upsertMediaSource(source);
        final deps = FeatureSourcesDependencies(
          databases: db,
          storageRoot: storage,
          secureStorage: _SourceFaultVault()..unreadable = false,
          diagnosticLog: DiagnosticLogStore(),
          scopedPrefs: ScopedPrefsStore(db.userState),
          domainEventBus: bus,
          navigator: _FakeNavigator(),
          filePicker: _FakeFilePicker(null),
          httpClient: _FakeHttpClient(),
          gatewayFactory: gateway,
          photosStorage: PhotosStorage(storageRoot: storage),
          platform: KonataPlatform.windows,
        );
        final theme = dark ? KonataTheme.darkTheme() : KonataTheme.lightTheme();
        const caption = '测试连通';
        const ordinaryCaption = '测试写入';
        const openCaption = '打开隔离编辑器';
        Future<List<_SourcePillInk>> scenario(bool canonical, {bool exerciseCard = false}) async {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          var cardActivations = 0;
          final busy = ValueNotifier(false);
          addTearDown(busy.dispose);
          final focus = FocusNode(debugLabel: 'source-pill-ink-test-anchor');
          addTearDown(focus.dispose);
          await tester.pumpWidget(
            DefaultAssetBundle(
              bundle: _SourcePillFontManifest(canonical),
              child: await _wrapTestApp(
                deps: deps,
                toastCtrl: toast,
                theme: theme,
                child: Focus(
                  focusNode: focus,
                  child: Column(
                    children: [
                      ValueListenableBuilder<bool>(
                        valueListenable: busy,
                        builder: (context, testing, child) => MediaSourceCard(
                          source: source,
                          stats: const SourceLibraryStats(),
                          testing: testing,
                          scanning: false,
                          anyScanning: false,
                          onScan: () {},
                          onInspectPendingReview: () {},
                          onTest: () {
                            cardActivations++;
                            busy.value = true;
                          },
                          onPickFolders: () {},
                          onEdit: () {},
                          onDelete: () {},
                        ),
                      ),
                      Builder(
                        builder: (context) {
                          return KonataPillButton.primary(
                            label: openCaption,
                            onPressed: () {
                              unawaited(showSourceEditorDialog(context, existingSource: source));
                            },
                          );
                        },
                      ),
                      KonataPillButton.secondary(label: ordinaryCaption, compact: true, onPressed: () {}),
                    ],
                  ),
                ),
              ),
            ),
          );
          await tester.pumpAndSettle();
          focus.requestFocus();
          await tester.pump();
          final card = find.descendant(of: find.byType(MediaSourceCard), matching: find.text('健康检测'));
          final ordinary = find.text(ordinaryCaption);
          final cardInk = await _captureSourcePillInk(tester, card, dpr);
          final ordinaryInk = await _captureSourcePillInk(tester, ordinary, dpr);
          if (exerciseCard) {
            await tester.tap(card);
            await tester.pumpAndSettle();
            final progress = find.descendant(of: find.byType(MediaSourceCard), matching: find.text('检测中...'));
            expect(progress, findsOneWidget);
            await tester.tap(progress);
            await tester.pump();
            expect(cardActivations, 1);
            busy.value = false;
            await tester.pumpAndSettle();
            await tester.tap(card);
            await tester.pumpAndSettle();
            expect(cardActivations, 2);
          }
          return [cardInk, ordinaryInk];
        }

        Future<_SourcePillInk> editor(bool canonical) async {
          await scenario(canonical);
          final open = find.text(openCaption);
          expect(open, findsOneWidget);
          await tester.tap(open);
          await tester.pumpAndSettle();
          final dialog = find.byType(KonataGlassDialog);
          final button = find.descendant(of: dialog, matching: find.text(caption));
          final idle = await _captureSourcePillInk(tester, button, dpr);
          if (canonical) {
            await tester.tap(button);
            await tester.pump();
            expect(gateway.requests, hasLength(1));
            final running = find.descendant(of: dialog, matching: find.text('测试中...'));
            expect(running, findsOneWidget);
            await tester.tap(running);
            await tester.pump();
            expect(gateway.requests, hasLength(1));
            gateway.requests.single.complete('独立软件测试失败');
            await tester.pumpAndSettle();
            expect(find.textContaining('独立软件测试失败'), findsOneWidget);
            await tester.tap(button);
            await tester.pump();
            expect(gateway.requests, hasLength(2));
            gateway.requests.last.complete(null);
            await tester.pumpAndSettle();
          }
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          return idle;
        }

        void centered(_SourcePillInk ink, String tag) {
          expect(ink.box.abs(), lessThanOrEqualTo(1.25), reason: '$tag box=${ink.box.toStringAsFixed(2)}');
          expect(ink.highBox.abs(), lessThanOrEqualTo(1.25), reason: '$tag highBox=${ink.highBox.toStringAsFixed(2)}');
          expect(
            ink.centroid.abs(),
            lessThanOrEqualTo(1.25),
            reason: '$tag centroid=${ink.centroid.toStringAsFixed(2)}',
          );
        }

        try {
          final canonicalPills = await scenario(true, exerciseCard: true);
          final alternatePills = await scenario(false);
          centered(canonicalPills[0], 'card');
          centered(canonicalPills[1], 'ordinary');
          expect(canonicalPills[0].geometry, alternatePills[0].geometry);
          expect(canonicalPills[1].geometry, alternatePills[1].geometry);
          centered(await editor(true), 'editor');
          expect(tester.takeException(), isNull);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          semantics.dispose();
        }
      });
    }
  }
}
