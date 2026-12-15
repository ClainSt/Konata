import 'package:feature_history/feature_history.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

final class _FakeNavigator implements AppNavigator {
  final List<WorkId> videoResumedWorks = <WorkId>[];
  final List<WorkId> openedDetails = <WorkId>[];

  @override
  Future<void> openAudioPlayer({
    required WorkId workId,
    VariantId? variantId,
    int? initialCueTrackIndex,
    int? initialPositionSeconds,
  }) async {}

  @override
  Future<void> openSettings({String? sectionId}) async {}

  @override
  Future<void> openVideoPlayer({
    required WorkId workId,
    EpisodeId? episodeId,
    VariantId? variantId,
  }) async {
    videoResumedWorks.add(workId);
  }

  @override
  Future<void> openWorkDetail(WorkId workId, {String? initialTabId}) async {
    openedDetails.add(workId);
  }

  @override
  Future<bool> pop() async => true;

  @override
  Future<void> switchNavSection(String sectionId) async {}
}

final class _FakeLog implements DiagnosticLogPort {
  @override
  void clear() {}

  @override
  Future<String> buildJsonBundle() async => '{}';

  @override
  Future<String> buildTextReport() async => '';

  @override
  void logError({
    required DiagnosticSubsystem subsystem,
    required String code,
    required String message,
    required Object error,
    StackTrace? stackTrace,
    DiagnosticSeverity severity = DiagnosticSeverity.error,
    String? source,
    Map<String, Object?> context = const <String, Object?>{},
  }) {}

  @override
  void logEvent({
    required DiagnosticSubsystem subsystem,
    required String code,
    required String message,
    DiagnosticSeverity severity = DiagnosticSeverity.info,
    String? source,
    Map<String, Object?> context = const <String, Object?>{},
    Object? error,
    StackTrace? stackTrace,
  }) {}

  @override
  void recordBreadcrumb({
    required String category,
    required String label,
    String? source,
    String? detail,
  }) {}

  @override
  void Function() registerSnapshotContributor(
    String sectionId,
    DiagnosticSnapshotContributor contributor,
  ) => () {};

  @override
  void setVerbose(bool enabled) {}

  @override
  List<DiagnosticEvent> snapshotEvents() => const <DiagnosticEvent>[];

  @override
  List<DiagnosticFaultSummary> summarizeFaults() =>
      const <DiagnosticFaultSummary>[];

  @override
  DiagnosticSummaryCounts get summaryCounts => const DiagnosticSummaryCounts(
    totalEvents: 0,
    warningCount: 0,
    errorCount: 0,
    breadcrumbCount: 0,
  );

  @override
  bool get verboseEnabled => false;
}

void main() {
  testWidgets('五百条记录在连续提交时合并刷新，标签休眠期间不重建并在切回时一次追平', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);
    const source = SourceId.trusted('isolated');
    db.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: source,
        kind: MediaSourceKind.local,
        label: '隔离来源',
        location: 'D:/test',
      ),
    );
    final records = <PlaybackRecordEntity>[];
    db.library.engine.runTransaction((tx) {
      for (var i = 0; i < 500; i++) {
        final work = WorkId('work_${i ~/ 10}');
        final ep = EpisodeId('episode_$i');
        final variant = VariantId('variant_$i');
        if (i % 10 == 0) {
          db.library.works.upsertInTx(tx, WorkRecord(id: work, title: '作品$i'));
        }
        db.library.episodes.upsertInTx(
          tx,
          EpisodeRecord(
            id: ep,
            workId: work,
            seasonNumber: 1,
            episodeNumber: i % 10 + 1,
          ),
        );
        db.library.mediaVariants.upsertInTx(
          tx,
          MediaVariantRecord(
            id: variant,
            episodeId: ep,
            workId: work,
            sourceId: source,
            relativePath: '$i.mkv',
            fileName: '$i.mkv',
            fileSize: 100,
            assetKind: AssetKind.video,
          ),
        );
        records.add(
          PlaybackRecordEntity(
            id: 'r$i',
            workId: work,
            episodeId: ep,
            variantId: variant,
            playedAtMs: 1735000000000 + i,
            episodeTitle: '回放$i',
          ),
        );
      }
    });
    db.userState.engine.runTransaction((tx) {
      for (final record in records) {
        db.userState.playbackRecords.upsertInTx(tx, record);
      }
    });
    final deps = FeatureHistoryDependencies(
      databases: db,
      navigator: _FakeNavigator(),
      diagnosticLog: _FakeLog(),
      platform: KonataPlatform.windows,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [featureHistoryDependenciesProvider.overrideWithValue(deps)],
        child: MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: visible,
              child: const PlaybackHistoryPage(),
              builder: (_, enabled, child) => TickerMode(
                enabled: enabled,
                child: Offstage(offstage: !enabled, child: child),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final page = tester.element(find.byType(PlaybackHistoryPage));
    final controller = ProviderScope.containerOf(
      page,
      listen: false,
    ).read(historyControllerProvider);
    expect(controller.totalCount, 500);
    var changes = 0;
    void changed() => changes++;
    controller.addListener(changed);
    final notifications = <int>[];
    final foreground = <int>[];
    final hidden = <int>[];
    var revision = 0;
    Future<int> burst() async {
      revision++;
      changes = 0;
      final stopwatch = Stopwatch()..start();
      for (var i = 0; i < 16; i++) {
        db.library.works.upsert(
          WorkRecord(id: records.last.workId, title: '更新$revision-$i'),
        );
      }
      final last = records.last;
      db.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: last.id,
          workId: last.workId,
          episodeId: last.episodeId,
          variantId: last.variantId,
          playedAtMs: last.playedAtMs + revision,
          episodeTitle: '更新后的分集$revision',
          positionSeconds: revision,
          durationSeconds: 3600,
        ),
      );
      await tester.idle();
      stopwatch.stop();
      await tester.pumpAndSettle();
      return stopwatch.elapsedMicroseconds;
    }

    for (final active in [true, false]) {
      visible.value = active;
      await tester.pumpAndSettle();
      for (var round = 0; round < 6; round++) {
        final elapsed = await burst();
        if (round > 0) {
          (active ? foreground : hidden).add(elapsed);
          notifications.add(changes);
        }
        if (active) {
          final first = controller.dayGroups.first.works.first.latestItem;
          expect(first.workTitle, '更新$revision-15');
          expect(first.record.positionSeconds, revision);
        }
      }
    }
    changes = 0;
    visible.value = true;
    await tester.pumpAndSettle();
    final first = controller.dayGroups.first.works.first.latestItem;
    expect(first.workTitle, '更新$revision-15');
    expect(first.record.positionSeconds, revision);
    controller.removeListener(changed);
    debugPrint(
      '历史窗口五百条，十六次作品写入和一次进度更新，前台微秒$foreground，休眠微秒$hidden，刷新次数$notifications，切回$changes',
    );
    expect(notifications, [1, 1, 1, 1, 1, 0, 0, 0, 0, 0]);
    expect(changes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('首屏五百条全是视频时，仍能在音频页加载较早的记录', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    db.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: SourceId.trusted('s'),
        kind: MediaSourceKind.local,
        label: '测试',
        location: 'D:/test',
      ),
    );
    db.library.works.upsert(
      const WorkRecord(id: WorkId.trusted('album'), title: '早期音频'),
    );
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('ost'),
        sourceId: SourceId.trusted('s'),
        workId: WorkId.trusted('album'),
        relativePath: 'ost.flac',
        fileName: 'ost.flac',
        fileSize: 100,
        assetKind: AssetKind.cdAlbum,
      ),
    );
    db.userState.engine.runTransaction((tx) {
      for (var i = 0; i <= 500; i++) {
        db.userState.playbackRecords.upsertInTx(
          tx,
          PlaybackRecordEntity(
            id: i == 0 ? 'cd::album::ost' : 'v$i',
            workId: WorkId(i == 0 ? 'album' : 'video'),
            episodeId: EpisodeId(i == 0 ? 'cd::ost' : 'ep$i'),
            variantId: VariantId(i == 0 ? 'ost' : 'v$i'),
            playedAtMs: 100000 + i,
          ),
        );
      }
    });
    final deps = FeatureHistoryDependencies(
      databases: db,
      navigator: _FakeNavigator(),
      diagnosticLog: _FakeLog(),
      platform: KonataPlatform.windows,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [featureHistoryDependenciesProvider.overrideWithValue(deps)],
        child: MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: const Scaffold(body: PlaybackHistoryPage()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('音频'));
    await tester.pumpAndSettle();
    expect(find.text('加载更早的记录'), findsOneWidget);
    await tester.tap(find.text('加载更早的记录'));
    await tester.pumpAndSettle();
    expect(find.text('早期音频'), findsOneWidget);
    expect(find.text('加载更早的记录'), findsNothing);
  });

  for (final (label, size, scale, platform, target, compact) in [
    (
      '手机竖屏',
      const Size(375.4, 834.5),
      1.0,
      KonataPlatform.androidPhone,
      TargetPlatform.android,
      true,
    ),
    (
      '手机大字体压力',
      const Size(375.4, 834.5),
      2.0,
      KonataPlatform.androidPhone,
      TargetPlatform.android,
      true,
    ),
    (
      '平板竖屏',
      const Size(812.8, 1219.2),
      1.0,
      KonataPlatform.androidTablet,
      TargetPlatform.android,
      false,
    ),
    (
      '平板横屏',
      const Size(1219.2, 812.8),
      1.0,
      KonataPlatform.androidTablet,
      TargetPlatform.android,
      false,
    ),
    (
      '桌面最小窗口',
      const Size(947, 613.5),
      1.0,
      KonataPlatform.windows,
      TargetPlatform.windows,
      false,
    ),
  ]) {
    testWidgets('时间轴长标题与展开内容适配 $label', (tester) async {
      debugDefaultTargetPlatformOverride = target;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final navigator = _FakeNavigator();
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      const title = '测试作品超长名称完整阅读与播放记录响应式文字层级验证第一季特别篇剧场版收藏纪念合集';
      const workId = WorkId.trusted('history-responsive-work');
      db.library.works.upsert(const WorkRecord(id: workId, title: title));
      final now = DateTime.now().millisecondsSinceEpoch;
      for (var i = 1; i <= 2; i++) {
        db.userState.playbackRecords.upsert(
          PlaybackRecordEntity(
            id: 'history-responsive-$i',
            workId: workId,
            episodeId: EpisodeId.trusted('episode-$i'),
            variantId: VariantId.trusted('variant-$i'),
            episodeNumber: i,
            episodeTitle: '第$i话完整的长标题测试',
            playedAtMs: now - i * 60000,
            positionSeconds: 180,
            durationSeconds: 1440,
          ),
        );
      }
      final deps = FeatureHistoryDependencies(
        databases: db,
        navigator: navigator,
        diagnosticLog: _FakeLog(),
        platform: platform,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            featureHistoryDependenciesProvider.overrideWithValue(deps),
          ],
          child: MaterialApp(
            theme: KonataTheme.darkTheme(),
            home: KonataToastScope(
              controller: toast,
              child: const Scaffold(body: PlaybackHistoryPage()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final titleFinder = find.text(title);
      expect(titleFinder, findsOneWidget);
      await tester.ensureVisible(titleFinder);
      await tester.pumpAndSettle();
      final paragraph = tester.renderObject<RenderParagraph>(titleFinder);
      expect(paragraph.didExceedMaxLines, isFalse, reason: '时间轴作品全名不可省略');
      for (var i = 0; i < title.length; i++) {
        expect(
          paragraph.getBoxesForSelection(
            TextSelection(baseOffset: i, extentOffset: i + 1),
          ),
          isNotEmpty,
        );
      }
      final card = find.byType(HistoryWorkTimelineCard);
      expect(
        tester.widget<HistoryWorkTimelineCard>(card).compact,
        compact,
        reason: '紧凑布局应由净空间决定',
      );
      await tester.tap(titleFinder.hitTestable());
      await tester.pumpAndSettle();
      final episode = find.byType(HistoryExpandedEpisodeRow).first;
      await tester.ensureVisible(episode);
      await tester.pumpAndSettle();
      expect(episode.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(episode.hitTestable());
      await tester.pumpAndSettle();
      expect(navigator.videoResumedWorks.single, workId);
    });
  }
  testWidgets('正片记录滚轮只移动横向列表，到达两端也不带动外页，移出后恢复纵向滚动', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1200, 700);
    addTearDown(tester.view.reset);
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final navigator = _FakeNavigator();
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    const title = '加速世界';
    const workId = WorkId.trusted('history-responsive-work');
    db.library.works.upsert(const WorkRecord(id: workId, title: title));
    final now = DateTime.now().millisecondsSinceEpoch;
    for (var i = 1; i <= 12; i++) {
      db.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: 'history-responsive-$i',
          workId: workId,
          episodeId: EpisodeId.trusted('episode-$i'),
          variantId: VariantId.trusted('variant-$i'),
          episodeNumber: i,
          episodeTitle: '第$i话完整的长标题测试',
          playedAtMs: now - i * 60000,
          positionSeconds: 180,
          durationSeconds: 1440,
        ),
      );
    }
    for (var i = 1; i <= 20; i++) {
      final id = WorkId.trusted('other-$i');
      db.library.works.upsert(WorkRecord(id: id, title: '其他作品$i'));
      db.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: 'record-$i',
          workId: id,
          episodeId: EpisodeId.trusted('other-ep-$i'),
          variantId: VariantId.trusted('other-var-$i'),
          episodeNumber: 1,
          playedAtMs: now - (60 + i) * 60000,
          positionSeconds: 10,
          durationSeconds: 1440,
        ),
      );
    }
    final deps = FeatureHistoryDependencies(
      databases: db,
      navigator: navigator,
      diagnosticLog: _FakeLog(),
      platform: KonataPlatform.windows,
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [featureHistoryDependenciesProvider.overrideWithValue(deps)],
        child: MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: KonataToastScope(
            controller: toast,
            child: const Scaffold(body: PlaybackHistoryPage()),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final titleFinder = find.text(title);
    expect(titleFinder, findsOneWidget);
    await tester.ensureVisible(titleFinder);
    await tester.pumpAndSettle();

    await tester.tap(titleFinder.hitTestable());
    await tester.pumpAndSettle();
    final row = find.byType(HistoryExpandedEpisodeRow).first;
    final inner = Scrollable.of(
      tester.element(row),
      axis: Axis.horizontal,
    ).position;
    final outer = Scrollable.of(
      tester.element(row),
      axis: Axis.vertical,
    ).position;
    final inside = tester.getCenter(row);
    final outside = tester.getCenter(titleFinder);
    final start = outer.pixels;
    expect(outer.extentAfter, greaterThan(120));
    expect(inner.extentAfter, greaterThan(120));
    Future<void> wheel(Offset at, Offset delta) async {
      await tester.sendEventToBinding(
        PointerScrollEvent(position: at, scrollDelta: delta),
      );
      await tester.pumpAndSettle();
    }

    await wheel(inside, const Offset(0, 120));
    expect(inner.pixels, 120);
    expect(outer.pixels, start);
    await wheel(inside, const Offset(50, 0));
    expect(inner.pixels, 170);
    inner.jumpTo(inner.maxScrollExtent);
    await tester.pumpAndSettle();
    await wheel(inside, const Offset(0, 120));
    expect(outer.pixels, start);
    inner.jumpTo(0);
    await tester.pumpAndSettle();
    await wheel(inside, const Offset(0, -120));
    expect(outer.pixels, start);
    await wheel(outside, const Offset(0, 120));
    expect(outer.pixels, greaterThan(start));
    expect(inner.pixels, 0);
  });

  testWidgets('播放记录时间轴页面适配四组视口并支持展开续播与清空墓碑', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final navigator = _FakeNavigator();
    final today = DateTime.now();
    final now = DateTime(today.year, today.month, today.day, 12);

    db.library.works.upsert(
      const WorkRecord(id: WorkId.trusted('w_1'), title: '灵能百分百'),
    );
    db.library.works.upsert(
      const WorkRecord(id: WorkId.trusted('w_2'), title: '轻音少女'),
    );
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'p_today_1',
        workId: const WorkId.trusted('w_1'),
        episodeId: const EpisodeId.trusted('ep_1'),
        variantId: const VariantId.trusted('v_1'),
        playedAtMs: now.toUtc().millisecondsSinceEpoch,
        episodeNumber: 1,
        episodeTitle: '自称灵能力者·灵幻新隆',
        positionSeconds: 180,
        durationSeconds: 1440,
      ),
    );
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'p_today_2',
        workId: const WorkId.trusted('w_1'),
        episodeId: const EpisodeId.trusted('ep_2'),
        variantId: const VariantId.trusted('v_2'),
        playedAtMs: now
            .subtract(const Duration(minutes: 25))
            .toUtc()
            .millisecondsSinceEpoch,
        episodeNumber: 2,
        episodeTitle: '关于青春的烦恼',
        positionSeconds: 90,
        durationSeconds: 1440,
      ),
    );
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'p_yesterday',
        workId: const WorkId.trusted('w_2'),
        episodeId: const EpisodeId.trusted('ep_k1'),
        variantId: const VariantId.trusted('v_k1'),
        playedAtMs: now
            .subtract(const Duration(days: 1))
            .toUtc()
            .millisecondsSinceEpoch,
        episodeNumber: 5,
        episodeTitle: '顾问老师！',
        positionSeconds: 1440,
        durationSeconds: 1440,
        isCompleted: true,
      ),
    );

    expect(featureHistoryManifest.id, equals('feature_history'));
    expect(featureHistoryManifest.navSections.single.id, equals('history'));
    expect(featureHistoryManifest.navSections.single.order, equals(30));

    final deps = FeatureHistoryDependencies(
      databases: db,
      navigator: navigator,
      diagnosticLog: _FakeLog(),
      platform: KonataPlatform.windows,
    );

    const viewports = <Size>[
      Size(390, 780),
      Size(780, 390),
      Size(1024, 700),
      Size(1440, 900),
    ];

    for (final viewport in viewports) {
      tester.view.physicalSize = viewport;
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final toastController = KonataToastController();
      addTearDown(toastController.dispose);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            featureHistoryDependenciesProvider.overrideWithValue(deps),
          ],
          child: MaterialApp(
            theme: KonataTheme.darkTheme(),
            home: KonataToastScope(
              controller: toastController,
              child: Scaffold(
                body:
                    featureHistoryManifest.navSections.single.viewBuilder(
                          const ViewSlotContext(),
                        )
                        as Widget,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('播放记录'), findsOneWidget);
      expect(
        find.text(now.toIso8601String().substring(0, 10).replaceAll('-', '.')),
        findsOneWidget,
      );
      expect(
        find.text(
          now
              .subtract(const Duration(days: 1))
              .toIso8601String()
              .substring(0, 10)
              .replaceAll('-', '.'),
        ),
        findsOneWidget,
      );
      expect(find.text('灵能百分百'), findsOneWidget);
      expect(find.text('轻音少女'), findsOneWidget);
    }

    // 在桌面视口交互：点击分组卡展开子集、点击续播并执行清空墓碑。
    await tester.tap(find.text('灵能百分百'));
    await tester.pumpAndSettle();
    expect(find.textContaining('关于青春的烦恼'), findsOneWidget);

    await tester.tap(find.byType(HistoryExpandedEpisodeRow).first);
    await tester.pump();
    expect(navigator.videoResumedWorks.first.value, equals('w_1'));

    await tester.tap(find.byIcon(Icons.delete_sweep_outlined));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选当前'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认删除 (3)'));
    await tester.pumpAndSettle();
    expect(find.text('清理所选播放记录'), findsOneWidget);
    await tester.tap(find.text('确认清理 (3)'));
    await tester.pumpAndSettle();

    expect(find.text('暂无播放记录'), findsOneWidget);
    final tombstones = db.userState.playbackRecords.listAllWithTombstones();
    expect(tombstones.length, equals(3));
    expect(tombstones.every((r) => r.isDeleted), isTrue);
  });

  testWidgets('支持介质胶囊过滤、横向展开抽屉与批量标记已看已听状态持久化', (tester) async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final navigator = _FakeNavigator();
    final today = DateTime.now();
    final now = DateTime(today.year, today.month, today.day, 12);

    db.library.works.upsert(
      const WorkRecord(
        id: WorkId.trusted('w_v'),
        title: '葬送的芙莉莲',
        year: 2023,
        updatedAtMs: 100,
      ),
    );
    db.library.works.upsert(
      const WorkRecord(
        id: WorkId.trusted('w_a'),
        title: '孤独摇滚精选',
        year: 2022,
        updatedAtMs: 100,
      ),
    );
    db.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: SourceId.trusted('src_1'),
        kind: MediaSourceKind.local,
        label: '本地',
        location: 'D:/Media',
      ),
    );
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep_v1'),
        workId: WorkId.trusted('w_v'),
        seasonNumber: 1,
        episodeNumber: 1,
        category: EpisodeCategory.main,
        title: '冒险的终点',
        updatedAtMs: 100,
      ),
    );
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('var_v1'),
        workId: WorkId.trusted('w_v'),
        episodeId: EpisodeId.trusted('ep_v1'),
        sourceId: SourceId.trusted('src_1'),
        relativePath: 'Frieren/01.mkv',
        fileName: '01.mkv',
        fileSize: 1024,
        assetKind: AssetKind.video,
        updatedAtMs: 100,
      ),
    );
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('var_a1'),
        workId: WorkId.trusted('w_a'),
        sourceId: SourceId.trusted('src_1'),
        relativePath: 'Bocchi/Disc 1/01.flac',
        fileName: '01.flac',
        fileSize: 512,
        assetKind: AssetKind.cdAlbum,
        updatedAtMs: 100,
      ),
    );

    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'rec_v1',
        workId: const WorkId.trusted('w_v'),
        episodeId: const EpisodeId.trusted('ep_v1'),
        variantId: const VariantId.trusted('var_v1'),
        seasonNumber: 1,
        episodeNumber: 1,
        episodeTitle: '冒险的终点',
        sourceKind: MediaSourceKind.local,
        playedAtMs: now.toUtc().millisecondsSinceEpoch,
        positionSeconds: 300,
        durationSeconds: 1440,
      ),
    );
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'rec_a1',
        workId: const WorkId.trusted('w_a'),
        episodeId: const EpisodeId.trusted('ep_a1'),
        variantId: const VariantId.trusted('var_a1'),
        seasonNumber: 0,
        episodeTitle: '青春コンプレックス',
        sourceKind: MediaSourceKind.local,
        playedAtMs: now
            .subtract(const Duration(minutes: 10))
            .toUtc()
            .millisecondsSinceEpoch,
        positionSeconds: 80,
        durationSeconds: 200,
      ),
    );

    db.library.works.upsert(
      const WorkRecord(
        id: WorkId.trusted('w_v2'),
        title: '第二部动画',
        updatedAtMs: 100,
      ),
    );
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep_v2'),
        workId: WorkId.trusted('w_v2'),
        seasonNumber: 1,
        episodeNumber: 1,
        category: EpisodeCategory.main,
        title: '第二部第一话',
        updatedAtMs: 100,
      ),
    );
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('var_v2'),
        workId: WorkId.trusted('w_v2'),
        episodeId: EpisodeId.trusted('ep_v2'),
        sourceId: SourceId.trusted('src_1'),
        relativePath: 'Other/01.mkv',
        fileName: '01.mkv',
        fileSize: 1024,
        assetKind: AssetKind.video,
        updatedAtMs: 100,
      ),
    );
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'rec_v2',
        workId: const WorkId.trusted('w_v2'),
        episodeId: const EpisodeId.trusted('ep_v2'),
        variantId: const VariantId.trusted('var_v2'),
        seasonNumber: 1,
        episodeNumber: 1,
        episodeTitle: '第二部第一话',
        playedAtMs: now
            .subtract(const Duration(minutes: 5))
            .toUtc()
            .millisecondsSinceEpoch,
        positionSeconds: 120,
        durationSeconds: 1440,
      ),
    );

    final deps = FeatureHistoryDependencies(
      databases: db,
      navigator: navigator,
      diagnosticLog: _FakeLog(),
      platform: KonataPlatform.windows,
    );
    final toastController = KonataToastController();
    addTearDown(toastController.dispose);

    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ProviderScope(
        overrides: [featureHistoryDependenciesProvider.overrideWithValue(deps)],
        child: MaterialApp(
          theme: KonataTheme.darkTheme(),
          home: KonataToastScope(
            controller: toastController,
            child: Scaffold(
              body:
                  featureHistoryManifest.navSections.single.viewBuilder(
                        const ViewSlotContext(),
                      )
                      as Widget,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.byType(HistoryDaySectionView), findsOneWidget);
    expect(find.byType(HistoryWorkTimelineCard), findsNWidgets(2));
    expect(find.text('全部'), findsNothing);
    expect(find.text('孤独摇滚精选'), findsNothing);
    final videoCard = find.byWidgetPredicate(
      (w) => w is HistoryWorkTimelineCard && w.group.workTitle == '葬送的芙莉莲',
    );
    final otherCard = find.byWidgetPredicate(
      (w) => w is HistoryWorkTimelineCard && w.group.workTitle == '第二部动画',
    );
    expect(tester.getTopLeft(videoCard).dy, tester.getTopLeft(otherCard).dy);
    expect(
      tester.getTopLeft(videoCard).dx,
      isNot(tester.getTopLeft(otherCard).dx),
    );
    await tester.tap(find.text('葬送的芙莉莲'));
    await tester.pumpAndSettle();
    final singleRow = find.byType(HistoryExpandedEpisodeRow);
    expect(singleRow, findsOneWidget);
    expect(
      tester.getSize(singleRow).width,
      greaterThan(tester.getSize(videoCard).width - 30),
    );
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('音频'));
    await tester.pumpAndSettle();
    expect(find.text('孤独摇滚精选'), findsOneWidget);
    expect(find.text('葬送的芙莉莲'), findsNothing);
    expect(find.text('标记为已听'), findsOneWidget);
    await tester.tap(find.text('孤独摇滚精选'));
    await tester.pumpAndSettle();
    expect(find.byType(HistoryExpandedEpisodeRow), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.byIcon(Icons.done_all_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选当前'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('标为已完播'));
    await tester.pumpAndSettle();
    expect(find.text('已听完'), findsOneWidget);
    expect(
      db.userState.playbackRecords
          .listAllWithTombstones()
          .where((r) => r.isCompleted)
          .length,
      1,
    );

    await tester.tap(find.text('视频'));
    await tester.pumpAndSettle();
    expect(find.text('标记为已看'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.done_all_rounded));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全选当前'));
    await tester.pumpAndSettle();
    await tester.tap(find.textContaining('标为已完播'));
    await tester.pumpAndSettle();
    expect(find.text('已看完'), findsWidgets);
    expect(
      db.userState.playbackRecords.listAllWithTombstones().every(
        (r) => r.isCompleted,
      ),
      isTrue,
    );
  });
}
