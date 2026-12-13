import 'dart:async';
import 'dart:collection';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_library/feature_library.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

class _Ports
    implements
        StorageRootPort,
        DiagnosticLogPort,
        AppNavigator,
        KonataHttpClientPort {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

FeatureLibraryDependencies _dependencies() {
  final ports = _Ports();
  final db = KonataDatabaseBundle.openInMemory();
  addTearDown(db.close);
  final events = InMemoryDomainEventBus();
  addTearDown(events.dispose);
  final photos = PhotosStorage(storageRoot: ports);
  return FeatureLibraryDependencies(
    databases: db,
    storageRoot: ports,
    diagnosticLog: ports,
    scopedPrefs: ScopedPrefsStore(db.userState),
    domainEventBus: events,
    navigator: ports,
    httpClient: ports,
    photosStorage: photos,
    artworkCache: ArtworkDiskCache(photosStorage: photos),
    platform: KonataPlatform.windows,
  );
}

class _Queue extends ListBase<Work> {
  _Queue(int count, {bool network = true, String prefix = '条目'})
    : _items = List<Work>.generate(
        count,
        (i) => Work(
          id: 'w_$i',
          title: '$prefix$i',
          scrapeStatus: ScrapeStatus.needsReview,
          reviewReason: network && i.isEven
              ? 'network_error:api_timeout'
              : 'ambiguous',
        ),
      );

  final List<Work> _items;
  int reads = 0;

  @override
  int get length => _items.length;
  @override
  set length(int value) => throw UnsupportedError('只读队列');
  @override
  Work operator [](int index) {
    reads++;
    return _items[index];
  }

  @override
  void operator []=(int index, Work value) => throw UnsupportedError('只读队列');
}

class _Library extends ChangeNotifier implements LibraryController {
  _Library(this.reviewWorks);
  @override
  _Queue reviewWorks;
  int reloads = 0;
  @override
  Future<void> reload() async {
    reloads++;
  }

  void refresh([_Queue? replacement]) {
    if (replacement != null) reviewWorks = replacement;
    notifyListeners();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Management implements WorkManagementController {
  int loads = 0;
  final retries = <String>[];
  Completer<RematchWorkResult>? pending;
  @override
  Future<RematchWorkResult> rematchReviewWork(String workId) {
    retries.add(workId);
    pending = Completer<RematchWorkResult>();
    return pending!.future;
  }

  void respond([RematchWorkOutcome outcome = RematchWorkOutcome.networkError]) {
    pending!.complete(RematchWorkResult(outcome: outcome));
  }

  int variants = 0;
  int candidates = 0;
  Completer<void>? gate;
  Completer<void>? variantGate;

  @override
  Future<Map<String, MediaSource>> loadSourcesById() async {
    loads++;
    if (gate != null) await gate!.future;
    return const {};
  }

  @override
  Future<Map<String, List<ReviewVariantPath>>> loadReviewPaths(
    List<String> ids,
  ) async {
    variants += ids.length;
    if (variantGate != null) await variantGate!.future;
    return const {};
  }

  @override
  Future<List<ScrapeCandidateSummary>> getScrapeCandidates(
    String workId,
  ) async {
    candidates++;
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _open(
  WidgetTester tester,
  _Library library,
  WorkManagementController management, {
  FeatureLibraryDependencies? dependencies,
}) async {
  late BuildContext host;
  final deps = dependencies ?? _dependencies();
  final toasts = KonataToastController();
  addTearDown(toasts.dispose);
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        featureLibraryDependenciesProvider.overrideWithValue(deps),
        libraryControllerProvider.overrideWithValue(library),
        workManagementControllerProvider.overrideWithValue(management),
      ],
      child: MaterialApp(
        theme: KonataTheme.darkTheme(),
        home: KonataToastScope(
          controller: toasts,
          child: Builder(
            builder: (context) {
              host = context;
              return const Scaffold(body: SizedBox.shrink());
            },
          ),
        ),
      ),
    ),
  );
  unawaited(showReviewDialog(host));
  await tester.pumpAndSettle();
  expect(find.text('待复核队列'), findsOneWidget);
}

void _init(WidgetTester tester) {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
}

void main() {
  testWidgets('真实目录批量读取保留来源顺序、所有资产类型、空目录和删除过滤', (tester) async {
    _init(tester);
    final deps = _dependencies();
    final db = deps.databases;
    final repo = StorageScrapeRepository(db);
    final management = WorkManagementController(
      databases: db,
      storageRoot: deps.storageRoot,
      scopedPrefs: deps.scopedPrefs,
      eventBus: deps.domainEventBus,
      httpClient: deps.httpClient,
      photosStorage: deps.photosStorage,
    );
    final queue = _Queue(3, network: false);
    final library = _Library(queue);
    addTearDown(library.dispose);
    for (final work in queue) {
      await repo.upsertWork(work);
    }
    for (final id in ['甲', '乙']) {
      await repo.upsertMediaSource(
        MediaSource(
          id: id,
          kind: MediaSourceKind.local,
          label: id,
          location: 'D:/$id',
        ),
      );
    }
    MediaVariant entry(
      String id,
      String source,
      String work,
      String path,
      AssetKind kind,
    ) => MediaVariant(
      id: id,
      sourceId: source,
      workId: work,
      relativePath: path,
      fileName: path.split('/').last,
      fileSize: 512,
      assetKind: kind,
    );
    await repo.upsertMediaVariantsBatch([
      entry('v3', '乙', 'w_0', '较长目录/01.jpg', AssetKind.scanGallery),
      entry('v2', '乙', 'w_0', '本篇/01.mkv', AssetKind.video),
      entry('v1', '甲', 'w_0', '本篇/01.mkv', AssetKind.video),
      entry('v4', '乙', 'w_0', '短/02.mkv', AssetKind.video),
      entry('v5', '乙', 'w_2', '单曲.flac', AssetKind.cdAlbum),
    ]);
    db.library.mediaVariants.softDelete(
      const VariantId.trusted('v4'),
      deletedAtMs: 50,
    );
    final paths = await management.loadReviewPaths([
      'w_0',
      for (var i = 0; i < 401; i++) 'missing_$i',
      'w_2',
      'w_1',
      'w_0',
    ]);
    expect(paths.keys, unorderedEquals(['w_0', 'w_2']));
    for (final work in queue) {
      final original = await repo.getVariantsByWork(work.id);
      expect(paths[work.id] ?? const [], [
        for (final v in original)
          (
            sourceId: v.sourceId,
            relativePath: v.relativePath,
            fileName: v.fileName,
          ),
      ]);
    }
    await _open(tester, library, management, dependencies: deps);
    expect(find.text('[甲] 本篇'), findsOneWidget);
    expect(find.text('3 个文件'), findsOneWidget);
    expect(find.text('未记录目录'), findsOneWidget);
    expect(find.text('[乙] 单曲.flac'), findsOneWidget);
    expect(find.text('1 个文件'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('网络批量重试逐项更新计数，需复核时仍刷新候选并在结束后重载', (tester) async {
    _init(tester);
    final queue = _Queue(8);
    final library = _Library(queue);
    addTearDown(library.dispose);
    final management = _Management();
    await _open(tester, library, management);
    await tester.tap(find.text('重试网络项 (4)'));
    await tester.pumpAndSettle();
    expect(find.textContaining('（0 / 4）'), findsOneWidget);
    queue.reads = 0;
    management.respond();
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.textContaining('（1 / 4）'), findsOneWidget);
    management.respond(RematchWorkOutcome.matched);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.textContaining('（2 / 4）'), findsOneWidget);
    expect(queue.reads, 0, reason: '只改数字时不重新访问作品卡片');
    management.respond(RematchWorkOutcome.needsReview);
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.textContaining('（3 / 4）'), findsOneWidget);
    expect(management.candidates, 9);
    expect(library.reloads, 0);
    management.respond(RematchWorkOutcome.autoMerged);
    await tester.pumpAndSettle();
    expect(management.retries, ['w_0', 'w_2', 'w_4', 'w_6']);
    expect(library.reloads, 1);
    expect(find.text('重试网络项 (4)'), findsOneWidget);
    expect(find.textContaining('成功 2 条，待复核 1 条，失败 1 条'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
  testWidgets('待复核进度刷新仅访问可见卡片，同内容新队列保持摘要并刷新标题', (tester) async {
    _init(tester);
    final queue = _Queue(1000);
    final library = _Library(queue);
    addTearDown(library.dispose);
    final management = _Management();
    await _open(tester, library, management);
    expect(find.textContaining('有 500 项因网络'), findsOneWidget);
    expect(management.variants, 1000);
    expect(management.candidates, 1000);
    queue.reads = 0;
    for (var i = 0; i < 4; i++) {
      library.refresh();
      await tester.pump();
    }
    expect(queue.reads, 0, reason: '只更新外部状态不应重新创建任何卡片');
    tester.view.physicalSize = const Size(390, 780);
    await tester.pumpAndSettle();
    expect(queue.reads, greaterThan(0), reason: '视口变化必须重新布局可见卡片');
    expect(find.text('条目0'), findsOneWidget);
    expect(management.loads, 1);
    tester.view.physicalSize = const Size(1440, 900);
    await tester.pumpAndSettle();
    library.refresh(_Queue(1000, prefix: '重命名'));
    await tester.pumpAndSettle();
    expect(find.textContaining('重命名0'), findsOneWidget);
    expect(management.loads, 1);
    expect(management.variants, 1000);
    expect(management.candidates, 1000);

    library.refresh(_Queue(1000, network: false));
    await tester.pumpAndSettle();
    expect(find.textContaining('项因网络'), findsNothing);
    expect(management.loads, 2);
    expect(management.variants, 2000);
    expect(management.candidates, 2000);
    library.refresh(_Queue(0));
    await tester.pumpAndSettle();
    expect(find.text('所有扫描作品均已完成精确匹配'), findsOneWidget);
    expect(management.loads, 2);
    library.refresh(_Queue(1000, network: false));
    await tester.pumpAndSettle();
    expect(management.loads, 3, reason: '移出队列再重新加入时重新查询目录和候选');
    expect(management.candidates, 3000);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final same in [false, true]) {
    testWidgets('读取变体时${same ? "只改名保留在途查询" : "更换队列不再查旧候选"}', (tester) async {
      _init(tester);
      final library = _Library(_Queue(300));
      addTearDown(library.dispose);
      final gate = Completer<void>();
      final management = _Management()..variantGate = gate;
      await _open(tester, library, management);
      expect(management.variants, 128);
      library.refresh(_Queue(same ? 300 : 2, prefix: '新标题'));
      await tester.pumpAndSettle();
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('新标题0'), findsOneWidget);
      expect(management.loads, same ? 1 : 2);
      expect(management.variants, same ? 300 : 130);
      expect(management.candidates, same ? 300 : 2);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final close in [false, true]) {
    testWidgets('读取目录期间${close ? "关闭弹窗" : "更换队列"}停止查询失效条目', (tester) async {
      _init(tester);
      final library = _Library(_Queue(100));
      addTearDown(library.dispose);
      final gate = Completer<void>();
      final management = _Management()..gate = gate;
      await _open(tester, library, management);
      expect(management.loads, 1);
      if (close) {
        await tester.tap(find.text('关闭'));
        expect(find.text('待复核队列'), findsOneWidget);
      } else {
        library.refresh(_Queue(2, prefix: '新条目'));
        await tester.pumpAndSettle();
        expect(find.textContaining('有 1 项因网络'), findsOneWidget);
      }
      gate.complete();
      await tester.pumpAndSettle();
      expect(management.variants, close ? 0 : 2);
      expect(management.candidates, close ? 0 : 2);
      expect(management.loads, close ? 1 : 2);
      if (!close) {
        expect(find.textContaining('新条目0'), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    });
  }
}
