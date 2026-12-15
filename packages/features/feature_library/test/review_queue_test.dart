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

ScrapeCandidateSummary _candidate(int id, [String workId = 'w_0']) =>
    ScrapeCandidateSummary(
      workId: workId,
      tmdbId: id,
      mediaType: TmdbMediaType.tv,
      title: '候选$id',
      rank: 1,
      score: .93,
    );

class _Management implements WorkManagementController {
  int loads = 0;
  final retries = <String>[];
  Completer<RematchWorkResult>? pending;
  @override
  Future<RematchWorkResult> rematchReviewWork(
    String workId, {
    Work? expectedWork,
  }) {
    expect(expectedWork?.id, workId);
    retries.add(workId);
    pending = Completer<RematchWorkResult>();
    return pending!.future;
  }

  void respond([RematchWorkOutcome outcome = RematchWorkOutcome.networkError]) {
    pending!.complete(RematchWorkResult(outcome: outcome));
  }

  int variants = 0;
  int candidates = 0;
  final lookups = <String>[];
  final countBatches = <int>[];
  Completer<List<ScrapeCandidateSummary>>? candidateGate;
  bool failLoad = false;
  bool hasResults = false;
  @override
  Future<Map<String, int>> loadReviewCandidateCounts(List<String> ids) async {
    countBatches.add(ids.length);
    candidates += ids.length;
    return {
      if (hasResults)
        for (final id in ids) id: 1,
    };
  }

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
    lookups.add(workId);
    if (failLoad) throw StateError('候选已失效');
    if (candidateGate != null) return candidateGate!.future;
    return hasResults ? [_candidate(303, workId)] : const [];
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
  test('候选数量支持跨批、重复与无候选作品，不混入其他作品', () async {
    final deps = _dependencies();
    final repo = StorageScrapeRepository(deps.databases);
    final ids = List.generate(857, (i) => 'w_$i');
    final expected = <String, int>{};
    for (final id in [ids[0], ids[399], ids[400], ids.last, 'other', "名称'/?"]) {
      final values = [
        for (var n = 1; n <= 3; n++)
          ScrapeCandidateSummary(
            workId: id,
            tmdbId: n,
            mediaType: TmdbMediaType.tv,
            title: '候选$n',
            rank: n,
            score: .9,
          ),
      ];
      await repo.saveScrapeCandidates(id, values);
      if (id != 'other') expected[id] = values.length;
    }
    expect(await repo.getReviewCandidateCounts([]), isEmpty);
    expect(
      await repo.getReviewCandidateCounts([...ids, ...ids, "名称'/?"]),
      expected,
    );
    await repo.clearScrapeCandidates(ids[400]);
    expected.remove(ids[400]);
    expect(await repo.getReviewCandidateCounts(["名称'/?", ...ids]), expected);
  });

  testWidgets('展开候选后收起再展开，先发后到的旧结果不能覆盖新结果', (tester) async {
    _init(tester);
    final library = _Library(_Queue(1, network: false));
    addTearDown(library.dispose);
    final gate = Completer<List<ScrapeCandidateSummary>>();
    final mgmt = _Management()
      ..hasResults = true
      ..candidateGate = gate;
    await _open(tester, library, mgmt);
    await tester.tap(find.text('展开候选 (1)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 360));
    await tester.tap(find.text('收起候选'));
    await tester.pumpAndSettle();
    mgmt.candidateGate = null;
    await tester.tap(find.text('展开候选 (1)'));
    await tester.pumpAndSettle();
    expect(find.text('TMDB #303'), findsOneWidget);
    gate.complete([_candidate(102)]);
    await tester.pumpAndSettle();
    expect(find.text('TMDB #303'), findsOneWidget);
    expect(find.text('TMDB #102'), findsNothing);
    expect(mgmt.lookups, ['w_0', 'w_0']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('展开中的复核项重新匹配时，旧的迟到请求不能覆盖本次匹配', (tester) async {
    _init(tester);
    final library = _Library(_Queue(1));
    addTearDown(library.dispose);
    final gate = Completer<List<ScrapeCandidateSummary>>();
    final mgmt = _Management()
      ..hasResults = true
      ..candidateGate = gate;
    await _open(tester, library, mgmt);
    await tester.tap(find.text('展开候选 (1)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 360));
    await tester.tap(find.text('重新匹配'));
    await tester.pump();
    mgmt.candidateGate = null;
    mgmt.pending!.complete(
      const RematchWorkResult(
        outcome: RematchWorkOutcome.needsReview,
        candidateCount: 1,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('TMDB #303'), findsOneWidget);
    gate.complete([_candidate(102)]);
    await tester.pumpAndSettle();
    expect(find.text('TMDB #303'), findsOneWidget);
    expect(find.text('TMDB #102'), findsNothing);
    expect(mgmt.lookups, ['w_0', 'w_0']);
    await tester.pump(const Duration(seconds: 4));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('仅展开时取单部候选，重复加载期间不可采纳旧候选，失败可重试', (tester) async {
    _init(tester);
    final library = _Library(_Queue(1, network: false));
    addTearDown(library.dispose);
    final mgmt = _Management()..hasResults = true;
    await _open(tester, library, mgmt);
    expect(mgmt.lookups, isEmpty);
    await tester.tap(find.text('展开候选 (1)'));
    await tester.pumpAndSettle();
    expect(mgmt.lookups, ['w_0']);
    expect(find.text('TMDB #303'), findsOneWidget);
    await tester.tap(find.text('收起候选'));
    await tester.pumpAndSettle();
    final gate = Completer<List<ScrapeCandidateSummary>>();
    mgmt.candidateGate = gate;
    await tester.tap(find.text('展开候选 (1)'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(find.text('采纳'), findsNothing);
    expect(find.text('正在读取候选条目…'), findsOneWidget);
    gate.complete([_candidate(404)]);
    await tester.pumpAndSettle();
    expect(find.text('TMDB #404'), findsOneWidget);
    expect(find.text('TMDB #303'), findsNothing);
    await tester.tap(find.text('收起候选'));
    await tester.pumpAndSettle();
    mgmt.candidateGate = null;
    mgmt.failLoad = true;
    await tester.tap(find.text('展开候选 (1)'));
    await tester.pumpAndSettle();
    expect(find.text('采纳'), findsNothing);
    expect(tester.takeException(), isNull);
    mgmt.failLoad = false;
    await tester.tap(find.text('候选读取失败，点击重试'));
    await tester.pumpAndSettle();
    expect(find.text('TMDB #303'), findsOneWidget);
    expect(mgmt.lookups, hasLength(4));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('同一复核队列内候选和文件发生变化，折叠计数和展开内容都跟随实际提交', (tester) async {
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
    final queue = _Queue(1, network: false);
    final library = _Library(queue);
    addTearDown(library.dispose);
    await repo.upsertWork(queue.first);
    const source = MediaSource(
      id: 's',
      kind: MediaSourceKind.local,
      label: '影片',
      location: 'D:/video',
    );
    await repo.upsertMediaSource(source);
    await repo.saveScrapeCandidates('w_0', [_candidate(39)]);
    await _open(tester, library, management, dependencies: deps);
    expect(find.text('未记录目录'), findsOneWidget);
    await tester.tap(find.text('展开候选 (1)'));
    await tester.pumpAndSettle();
    expect(find.text('TMDB #39'), findsOneWidget);
    await repo.saveScrapeCandidates('w_0', [_candidate(42)]);
    library.refresh(_Queue(1, network: false));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.text('TMDB #42'), findsOneWidget);
    expect(find.text('TMDB #39'), findsNothing);
    await repo.clearScrapeCandidates('w_0');
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'v1',
        workId: 'w_0',
        sourceId: 's',
        relativePath: '本篇/01.mkv',
        fileName: '01.mkv',
        fileSize: 1,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.text('TMDB #42'), findsNothing);
    expect(find.text('[影片] 本篇'), findsOneWidget);
    expect(find.text('1 个文件'), findsOneWidget);
    await repo.upsertMediaSource(source.copyWith(label: '资料库'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.text('[资料库] 本篇'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('连续变更候选只合并重读计数，不重扫目录或加载折叠项，关闭弹窗后停止', (tester) async {
    _init(tester);
    final deps = _dependencies();
    final repo = StorageScrapeRepository(deps.databases);
    final library = _Library(_Queue(130));
    addTearDown(library.dispose);
    final management = _Management();
    await _open(tester, library, management, dependencies: deps);
    expect(management.countBatches, [128, 2]);
    for (var i = 1; i <= 20; i++) {
      await repo.saveScrapeCandidates('w_0', [_candidate(i)]);
    }
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(management.countBatches, [128, 2, 128, 2]);
    expect(management.variants, 130);
    expect(management.loads, 1);
    expect(management.lookups, isEmpty);
    await repo.clearScrapeCandidates('w_0');
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 1));
    expect(management.countBatches, [128, 2, 128, 2]);
  });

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
    expect(management.candidates, 8);
    expect(management.lookups, isEmpty);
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
    expect(management.lookups, isEmpty);
    expect(management.countBatches, [128, 128, 128, 128, 128, 128, 128, 104]);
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
