import 'dart:async';
import 'dart:io';

import 'package:feature_history/feature_history.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

final class _FakeNavigator implements AppNavigator {
  final List<({WorkId workId, EpisodeId? episodeId, VariantId? variantId})>
  videoCalls =
      <({WorkId workId, EpisodeId? episodeId, VariantId? variantId})>[];
  final List<
    ({
      WorkId workId,
      VariantId? variantId,
      int? initialCueTrackIndex,
      int? initialPositionSeconds,
    })
  >
  audioCalls =
      <
        ({
          WorkId workId,
          VariantId? variantId,
          int? initialCueTrackIndex,
          int? initialPositionSeconds,
        })
      >[];
  final List<WorkId> detailCalls = <WorkId>[];

  @override
  Future<void> openAudioPlayer({
    required WorkId workId,
    VariantId? variantId,
    int? initialCueTrackIndex,
    int? initialPositionSeconds,
  }) async {
    audioCalls.add((
      workId: workId,
      variantId: variantId,
      initialCueTrackIndex: initialCueTrackIndex,
      initialPositionSeconds: initialPositionSeconds,
    ));
  }

  @override
  Future<void> openSettings({String? sectionId}) async {}

  @override
  Future<void> openVideoPlayer({
    required WorkId workId,
    EpisodeId? episodeId,
    VariantId? variantId,
  }) async {
    videoCalls.add((
      workId: workId,
      episodeId: episodeId,
      variantId: variantId,
    ));
  }

  @override
  Future<void> openWorkDetail(WorkId workId, {String? initialTabId}) async {
    detailCalls.add(workId);
  }

  @override
  Future<bool> pop() async => true;

  @override
  Future<void> switchNavSection(String sectionId) async {}
}

final class _StubLog implements DiagnosticLogPort {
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
  late KonataDatabaseBundle db;
  late _FakeNavigator navigator;
  late DateTime fixedNow;

  setUp(() {
    db = KonataDatabaseBundle.openInMemory();
    navigator = _FakeNavigator();
    fixedNow = DateTime(2026, 7, 10, 20, 0);

    db.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: SourceId.trusted('src_1'),
        kind: MediaSourceKind.local,
        label: '本地测试盘',
        location: 'D:/Anime',
      ),
    );
    db.library.works.upsert(
      const WorkRecord(
        id: WorkId.trusted('w_frieren'),
        title: '葬送的芙莉莲',
        originalTitle: '葬送のフリーレン',
        tmdbMediaType: TmdbMediaType.tv,
      ),
    );
    db.library.mediaSources.upsert(
      const MediaSourceRecord(
        id: SourceId.trusted('src_1'),
        kind: MediaSourceKind.local,
        label: '本地测试盘',
        location: 'D:/Anime',
      ),
    );
    db.library.works.upsert(
      const WorkRecord(
        id: WorkId.trusted('w_bocchi'),
        title: '孤独摇滚！',
        originalTitle: 'ぼっち・ざ・ろっく！',
        tmdbMediaType: TmdbMediaType.tv,
      ),
    );
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep_f1'),
        workId: WorkId.trusted('w_frieren'),
        seasonNumber: 1,
        episodeNumber: 1,
        title: '冒险的终点',
      ),
    );
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep_f2'),
        workId: WorkId.trusted('w_frieren'),
        seasonNumber: 1,
        episodeNumber: 2,
        title: '就算不是魔法也没关系',
      ),
    );
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('v_f1'),
        workId: WorkId.trusted('w_frieren'),
        episodeId: EpisodeId.trusted('ep_f1'),
        sourceId: SourceId.trusted('src_1'),
        relativePath: '/Frieren/01.mkv',
        fileName: 'Frieren.E01.mkv',
        fileSize: 1024,
        assetKind: AssetKind.video,
      ),
    );
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('v_b_ost'),
        workId: WorkId.trusted('w_bocchi'),
        sourceId: SourceId.trusted('src_1'),
        relativePath: '/Bocchi/CD/01.flac',
        fileName: '青春コンプレックス.flac',
        fileSize: 512,
        assetKind: AssetKind.cdAlbum,
      ),
    );

    final today1 = DateTime(2026, 7, 10, 19, 30).toUtc().millisecondsSinceEpoch;
    final today2 = DateTime(2026, 7, 10, 18, 10).toUtc().millisecondsSinceEpoch;
    final yesterday = DateTime(
      2026,
      7,
      9,
      22,
      15,
    ).toUtc().millisecondsSinceEpoch;
    final older = DateTime(2026, 7, 3, 14, 0).toUtc().millisecondsSinceEpoch;

    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'rec_1',
        workId: const WorkId.trusted('w_frieren'),
        episodeId: const EpisodeId.trusted('ep_f1'),
        variantId: const VariantId.trusted('v_f1'),
        playedAtMs: today1,
        seasonNumber: 1,
        episodeNumber: 1,
        episodeTitle: '冒险的终点',
        positionSeconds: 700,
        durationSeconds: 1440,
      ),
    );
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'rec_2',
        workId: const WorkId.trusted('w_frieren'),
        episodeId: const EpisodeId.trusted('ep_f2'),
        variantId: const VariantId.trusted('v_f1'),
        playedAtMs: today2,
        seasonNumber: 1,
        episodeNumber: 2,
        episodeTitle: '就算不是魔法也没关系',
        positionSeconds: 1400,
        durationSeconds: 1440,
        isCompleted: true,
      ),
    );
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'rec_cd',
        workId: const WorkId.trusted('w_bocchi'),
        episodeId: const EpisodeId.trusted('cd::v_b_ost#cue:2'),
        variantId: const VariantId.trusted('v_b_ost'),
        playedAtMs: yesterday,
        seasonNumber: 0,
        episodeNumber: 1,
        episodeTitle: '青春情结',
        positionSeconds: 95,
        durationSeconds: 215,
      ),
    );
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'rec_old',
        workId: const WorkId.trusted('w_frieren'),
        episodeId: const EpisodeId.trusted('ep_f1'),
        variantId: const VariantId.trusted('v_f1'),
        playedAtMs: older,
        seasonNumber: 1,
        episodeNumber: 1,
        episodeTitle: '冒险的终点',
        positionSeconds: 300,
        durationSeconds: 1440,
      ),
    );
  });

  tearDown(() async {
    await db.close();
  });

  test('迁移到其他作品的剧集不参与原作品的检索与配图，即使两部都在当前窗口', () {
    const migrated = EpisodeId.trusted('ep_moved');
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: migrated,
        workId: WorkId.trusted('w_bocchi'),
        seasonNumber: 1,
        title: '新归属下的分集标题',
        stillPath: 'new-still.jpg',
      ),
    );
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'old-entry',
        workId: const WorkId.trusted('w_frieren'),
        episodeId: migrated,
        variantId: const VariantId.trusted('v_f1'),
        episodeTitle: '迁移前的播放快照',
        playedAtMs: fixedNow.millisecondsSinceEpoch,
      ),
    );
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      clock: () => fixedNow,
      recentLimit: 1,
    );
    addTearDown(controller.dispose);
    HistoryEntryView first() =>
        controller.dayGroups.first.works.first.items.first;
    expect(first().stillPath, isNull);
    controller.loadOlderRecords();
    expect(controller.audioCount, 1);
    expect(first().record.id, 'old-entry');
    expect(first().stillPath, isNull);
    controller.setSearchQuery('新归属下的分集标题');
    expect(controller.dayGroups, isEmpty);
    controller.setSearchQuery('迁移前的播放快照');
    expect(first().record.id, 'old-entry');
  });

  test('由物理版本识别的旧音轨在折叠摘要和展开标题都使用音频格式', () {
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'legacy-audio',
        workId: const WorkId.trusted('w_bocchi'),
        episodeId: const EpisodeId.trusted('legacy-episode'),
        variantId: const VariantId.trusted('v_b_ost'),
        seasonNumber: 0,
        episodeNumber: 7,
        playedAtMs: fixedNow.millisecondsSinceEpoch,
      ),
    );
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      clock: () => fixedNow,
      initialFilter: HistoryMediaFilter.audio,
    );
    addTearDown(controller.dispose);
    final group = controller.dayGroups.first.works.first;
    expect(group.isAudioGroup, isTrue);
    expect(group.latestItem.episodeSubtitle, 'CD 音轨');
    expect(group.collapsedSummary, startsWith('CD 音轨 - '));
  });

  test('只更新分集、物理版本时，现有时间轴也应刷新', () async {
    final ctrl = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      clock: () => fixedNow,
    );
    addTearDown(ctrl.dispose);
    await Future<void>.delayed(Duration.zero);
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep_f1'),
        workId: WorkId.trusted('w_frieren'),
        seasonNumber: 1,
        episodeNumber: 1,
        title: '修正后的分集标题',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    ctrl.setSearchQuery('修正后的分集标题');
    expect(ctrl.dayGroups, isNotEmpty);
    db.library.mediaVariants.upsert(
      const MediaVariantRecord(
        id: VariantId.trusted('v_f1'),
        workId: WorkId.trusted('w_frieren'),
        episodeId: EpisodeId.trusted('ep_f1'),
        sourceId: SourceId.trusted('src_1'),
        relativePath: 'updated.mkv',
        fileName: 'updated.mkv',
        fileSize: 1024,
        assetKind: AssetKind.video,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      ctrl.dayGroups.first.works.first.items.first.variant?.fileName,
      'updated.mkv',
    );
  });

  test('同步首屏只构建一次，作品变更与新记录沿用当前窗口大小', () async {
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      clock: () => fixedNow,
      recentLimit: 2,
    );
    addTearDown(controller.dispose);
    var changes = 0;
    controller.addListener(() => changes++);
    expect(controller.totalCount, 2);
    await Future<void>.delayed(Duration.zero);
    expect(changes, 0);
    controller.refresh(limit: 1);
    expect(() => controller.refresh(limit: -1), throwsRangeError);
    expect(controller.totalCount, 1);
    HistoryEntryView first() =>
        controller.dayGroups.single.works.single.items.single;
    expect(first().episode?.title, '冒险的终点');
    expect(first().variant?.fileName, 'Frieren.E01.mkv');
    db.library.works.softDelete(
      const WorkId.trusted('w_frieren'),
      deletedAtMs: 1,
    );
    await Future<void>.delayed(Duration.zero);
    expect(first().work?.isDeleted, isTrue);
    expect(first().workTitle, '葬送的芙莉莲');
    expect(first().episode, isNull);
    expect(first().variant, isNull);
    expect(first().record.episodeTitle, '冒险的终点');
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: 'moved',
        workId: const WorkId.trusted('w_frieren'),
        episodeId: const EpisodeId.trusted('ep_moved'),
        variantId: const VariantId.trusted('v_b_ost'),
        episodeTitle: '播放时的标题',
        playedAtMs: fixedNow.millisecondsSinceEpoch,
      ),
    );
    db.library.episodes.upsert(
      const EpisodeRecord(
        id: EpisodeId.trusted('ep_moved'),
        workId: WorkId.trusted('w_bocchi'),
        seasonNumber: 1,
        title: '迁移后的标题',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(first().record.id, 'moved');
    expect(first().episode, isNull);
    expect(first().variant?.fileName, '青春コンプレックス.flac');
    expect(controller.audioCount, 1);
    controller.setSearchQuery('迁移后的标题');
    expect(controller.dayGroups, isEmpty);
    controller.setSearchQuery('播放时的标题');
    expect(first().record.id, 'moved');
    controller.refresh(limit: 0);
    db.userState.playbackRecords.softDelete('moved', deletedAtMs: 2);
    await Future<void>.delayed(Duration.zero);
    expect(controller.totalCount, 0);
    expect(controller.dayGroups, isEmpty);
  });

  test('分组软删除只移除当日选项，另一端的墓碑和窗口外选项保留各自语义', () async {
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      clock: () => fixedNow,
      sourceDeviceId: 'local',
    );
    addTearDown(controller.dispose);
    controller.selectAllVisible();
    final today = controller.dayGroups.first.works.single;
    controller.toggleGroupExpanded(today.groupKey);
    final records = db.userState.playbackRecords;
    records.softDelete('rec_1', deletedAtMs: 90, sourceDeviceId: 'other');
    controller.softDeleteGroup(today);
    expect(controller.isGroupExpanded(today.groupKey), isFalse);
    expect(controller.selectedRecordIds, {'rec_old', 'rec_cd'});
    expect(controller.totalCount, 2);
    controller.refresh(limit: 1);
    expect(controller.totalCount, 1);
    controller.softDeleteSelected();
    await Future<void>.delayed(Duration.zero);
    expect(controller.totalCount, 0);
    expect(controller.isSelectionMode, isFalse);
    final all = records.listAllWithTombstones();
    expect(
      all.where((r) => r.isDeleted && r.sourceDeviceId == 'local'),
      hasLength(3),
    );
    final other = all.singleWhere((r) => r.id == 'rec_1');
    expect(other.deletedAtMs, 90);
    expect(other.sourceDeviceId, 'other');
  });

  test('批量移除最近一百条后回填窗口，保留全部同步墓碑', () async {
    const limit = 100;
    final records = db.userState.playbackRecords;
    final now = fixedNow.millisecondsSinceEpoch;
    final samples = <int>[];
    final changes = <int>[];
    for (var round = 0; round <= 5; round++) {
      db.userState.engine.runTransaction((tx) {
        for (var i = 0; i < limit * 2; i++) {
          records.upsertInTx(
            tx,
            PlaybackRecordEntity(
              id: 'batch-$i',
              workId: const WorkId.trusted('w_frieren'),
              episodeId: const EpisodeId.trusted('ep_f1'),
              variantId: const VariantId.trusted('v_f1'),
              episodeNumber: 1,
              episodeTitle: '冒险的终点',
              positionSeconds: i,
              durationSeconds: 1440,
              playedAtMs: now + i,
            ),
          );
        }
      });
      final controller = HistoryController(
        databases: db,
        navigator: navigator,
        diagnosticLog: _StubLog(),
        recentLimit: limit,
        clock: () => fixedNow,
        sourceDeviceId: 'local',
      );
      try {
        await Future<void>.delayed(Duration.zero);
        controller.selectAllVisible();
        expect(controller.selectedRecordIds.length, limit);
        var count = 0;
        controller.addListener(() => count++);
        final timer = Stopwatch()..start();
        controller.softDeleteSelected();
        await Future<void>.delayed(Duration.zero);
        if (round > 0) {
          samples.add(timer.elapsedMicroseconds);
          changes.add(count);
        }
        expect(controller.totalCount, limit);
        expect(count, 2);
        expect(controller.isSelectionMode, isFalse);
        expect(
          controller.dayGroups.single.works.single.items.map(
            (e) => e.record.id,
          ),
          List.generate(limit, (i) => 'batch-${limit - i - 1}'),
        );
        final deleted = records.listAllWithTombstones().where(
          (r) => r.isDeleted,
        );
        expect(deleted, hasLength(limit));
        expect(
          deleted.every(
            (r) => r.deletedAtMs == now && r.sourceDeviceId == 'local',
          ),
          isTrue,
        );
      } finally {
        controller.dispose();
      }
    }
    stdout.writeln('批量移除 $limit 条并回填耗时（微秒）$samples，通知次数$changes');
  });

  test('大库刷新只展示最近窗口，保留正片总数与文件名检索', () {
    final now = fixedNow.millisecondsSinceEpoch;
    db.library.engine.runTransaction((tx) {
      for (var i = 0; i < 200; i++) {
        final work = WorkId.trusted('work_$i');
        db.library.works.upsertInTx(tx, WorkRecord(id: work, title: '作品$i'));
        for (var j = 0; j < 12; j++) {
          final index = i * 12 + j;
          final episode = EpisodeId.trusted('episode_$index');
          db.library.episodes.upsertInTx(
            tx,
            EpisodeRecord(
              id: episode,
              workId: work,
              seasonNumber: 1,
              episodeNumber: j + 1,
            ),
          );
          db.library.mediaVariants.upsertInTx(
            tx,
            MediaVariantRecord(
              id: VariantId.trusted('variant_$index'),
              workId: work,
              episodeId: episode,
              sourceId: const SourceId.trusted('src_1'),
              relativePath: '/$i/视频$index.mkv',
              fileName: '视频$index.mkv',
              fileSize: 1024,
              assetKind: AssetKind.video,
            ),
          );
        }
      }
    });
    db.userState.engine.runTransaction((tx) {
      for (var i = 0; i < 2400; i++) {
        db.userState.playbackRecords.upsertInTx(
          tx,
          PlaybackRecordEntity(
            id: 'record_$i',
            workId: WorkId.trusted('work_${i ~/ 12}'),
            episodeId: EpisodeId.trusted('episode_$i'),
            variantId: VariantId.trusted('variant_$i'),
            playedAtMs: now + i,
            deletedAtMs: i.isOdd ? now + 3000 : null,
          ),
        );
      }
    });
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      clock: () => fixedNow,
    );
    addTearDown(controller.dispose);
    for (final limit in [100, 500]) {
      controller.refresh(limit: limit);
      final samples = <int>[];
      for (var i = 0; i < 5; i++) {
        final timer = Stopwatch()..start();
        controller.refresh(limit: limit);
        samples.add(timer.elapsedMicroseconds);
        final groups = controller.dayGroups.single.works;
        expect(groups.every((group) => group.mainEpisodeCount == 12), isTrue);
        expect(
          groups.expand((group) => group.items).map((item) => item.record.id),
          List.generate(limit, (j) => 'record_${2398 - 2 * j}'),
        );
      }
      stdout.writeln('历史刷新 $limit 条耗时（微秒）$samples');
    }
    controller.setSearchQuery('视频2398.mkv');
    expect(
      controller.dayGroups.single.works.single.items.single.record.id,
      'record_2398',
    );
  });

  test('五百条历史从折叠到完整展开保持时间、标题与进度', () {
    const work = WorkId.trusted('w_frieren');
    final now = fixedNow.millisecondsSinceEpoch;
    final entries = List.generate(
      500,
      (i) => PlaybackRecordEntity(
        id: 'p$i',
        workId: work,
        episodeId: EpisodeId('ep$i'),
        variantId: VariantId('v$i'),
        playedAtMs: now - i * 1000,
        episodeNumber: i + 1,
        episodeTitle: '第 ${i + 1} 集 章节$i',
        durationSeconds: 1000,
        positionSeconds: 500,
      ),
    );
    final works = {work: db.library.works.findById(work)!};
    final collapsed = <int>[];
    final expanded = <int>[];
    for (var i = 0; i <= 5; i++) {
      final timer = Stopwatch()..start();
      final group = HistoryTimelineGrouper.buildGroups(
        records: entries,
        worksById: works,
        episodesById: const {},
        variantsById: const {},
        mainEpisodeCounts: const {work: 500},
        now: fixedNow,
      ).single.works.single;
      final summary = group.collapsedSummary;
      if (i > 0) collapsed.add(timer.elapsedMicroseconds);
      final rows = [
        for (final row in group.items)
          (
            row.playedTimeLabel,
            row.episodeSubtitle,
            row.progressLabel,
            row.progressRatio,
          ),
      ];
      if (i > 0) expanded.add(timer.elapsedMicroseconds);
      expect(summary, contains('20:00'));
      expect(rows.first.$1, '20:00');
      expect(rows.last.$1, '19:51');
      expect(rows.last.$2, contains('章节499'));
      expect(
        rows.every((r) => r.$3 == '看到 08:20 / 16:40' && r.$4 == 0.5),
        isTrue,
      );
    }
    stdout.writeln('历史 500 条折叠与全部展开总耗时（微秒）$collapsed，$expanded');
  });

  test('按今天/昨天/具体日期二级分组并正确过滤检索和续播路由', () async {
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      clock: () => fixedNow,
    );
    addTearDown(controller.dispose);

    expect(controller.totalCount, equals(4));
    expect(controller.videoCount, equals(3));
    expect(controller.audioCount, equals(1));
    expect(controller.dayGroups.length, equals(3));
    expect(controller.dayGroups[0].dayTitle, equals('今天'));
    expect(controller.dayGroups[0].works.single.entryCount, equals(2));
    expect(controller.dayGroups[1].dayTitle, equals('昨天'));
    expect(controller.dayGroups[1].works.single.isAudioGroup, isTrue);
    expect(controller.dayGroups[2].dayTitle, equals('2026.07.03'));

    // 按媒体分类与关键字筛选。
    controller.setFilter(HistoryMediaFilter.audio);
    expect(controller.dayGroups.length, equals(1));
    expect(controller.dayGroups.single.works.single.workTitle, equals('孤独摇滚！'));

    controller.setFilter(HistoryMediaFilter.all);
    controller.setSearchQuery('フリーレン');
    expect(controller.dayGroups.length, equals(2));

    controller.setSearchQuery('');
    final todayVideoItem = controller.dayGroups.first.works.first.latestItem;
    await controller.resumePlayback(todayVideoItem);
    expect(navigator.videoCalls.length, equals(1));
    expect(navigator.videoCalls.single.workId.value, equals('w_frieren'));
    expect(navigator.videoCalls.single.episodeId?.value, equals('ep_f1'));

    final yesterdayAudioItem = controller.dayGroups[1].works.first.latestItem;
    await controller.resumePlayback(yesterdayAudioItem);
    expect(navigator.audioCalls.length, equals(1));
    expect(navigator.audioCalls.single.workId.value, equals('w_bocchi'));
    expect(
      navigator.audioCalls.single.initialPositionSeconds,
      95,
      reason: '历史音频续播必须传递已保存断点',
    );
    expect(navigator.audioCalls.single.initialCueTrackIndex, 2);
    for (final (id, episode, completed, seconds, track) in [
      ('ordinary', 'cd::v_b_ost', false, 12, null),
      ('legacy', 'cd::v_b_ost::track_3', false, 95, 3),
      ('completed', 'cd::v_b_ost#cue:2', true, 0, 2),
    ]) {
      db.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: id,
          workId: const WorkId.trusted('w_bocchi'),
          episodeId: EpisodeId.trusted(episode),
          variantId: const VariantId.trusted('v_b_ost'),
          playedAtMs: fixedNow.millisecondsSinceEpoch,
          positionSeconds: completed ? 215 : seconds,
          durationSeconds: 215,
          isCompleted: completed,
        ),
      );
      controller.refresh();
      final entry = controller.dayGroups
          .expand((d) => d.works)
          .expand((w) => w.items)
          .singleWhere((e) => e.record.id == id);
      await controller.resumePlayback(entry);
      final call = navigator.audioCalls.last;
      expect(call.initialPositionSeconds, seconds);
      expect(call.initialCueTrackIndex, track);
      expect(call.variantId?.value, 'v_b_ost');
    }

    await controller.openWorkDetail(const WorkId.trusted('w_frieren'));
    expect(navigator.detailCalls.single.value, equals('w_frieren'));
  });

  test('旧版 CUE 续播优先使用记录中的同作品清单，失效时回退物理版本', () async {
    const workId = WorkId.trusted('w_bocchi');
    const physicalId = VariantId.trusted('v_b_ost');
    const cueId = VariantId.trusted('legacy-cue');
    const otherWorkCueId = VariantId.trusted('other-work-cue');
    for (final (variantId, owner) in [
      (cueId, workId),
      (otherWorkCueId, const WorkId.trusted('w_frieren')),
    ]) {
      db.library.mediaVariants.upsert(
        MediaVariantRecord(
          id: variantId,
          workId: owner,
          sourceId: const SourceId.trusted('src_1'),
          relativePath: 'CD/${variantId.value}.cue',
          fileName: '${variantId.value}.cue',
          fileSize: 128,
          assetKind: AssetKind.cdAlbum,
        ),
      );
    }
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
    );
    addTearDown(controller.dispose);

    Future<void> resume(String episodeId, VariantId expectedId) async {
      db.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: 'legacy-cue-resume',
          workId: workId,
          episodeId: EpisodeId.trusted(episodeId),
          variantId: physicalId,
          playedAtMs: fixedNow.millisecondsSinceEpoch,
          positionSeconds: 23,
          durationSeconds: 100,
        ),
      );
      controller.refresh();
      final entry = controller.dayGroups
          .expand((day) => day.works)
          .expand((work) => work.items)
          .singleWhere((item) => item.record.id == 'legacy-cue-resume');
      await controller.resumePlayback(entry);
      final call = navigator.audioCalls.last;
      expect(call.workId, workId);
      expect(call.variantId, expectedId);
      expect(call.initialCueTrackIndex, 3);
      expect(call.initialPositionSeconds, 23);
    }

    await resume('cd::legacy-cue::track_3', cueId);
    await resume('cd::other-work-cue::track_3', physicalId);
    await resume('cd::legacy-cue#cue:3', physicalId);
    db.library.mediaVariants.softDelete(
      cueId,
      deletedAtMs: fixedNow.millisecondsSinceEpoch,
    );
    await resume('cd::legacy-cue::track_3', physicalId);
  });

  test('并发软删除后标记已完成应保留墓碑', () {
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
    );
    addTearDown(controller.dispose);
    db.userState.playbackRecords.softDelete(
      'rec_old',
      deletedAtMs: 1770000000010,
    );
    expect(
      db.userState.playbackRecords
          .listAllWithTombstones()
          .singleWhere((r) => r.id == 'rec_old')
          .isDeleted,
      isTrue,
    );
    controller.markRecordCompleted('rec_old');
    expect(
      db.userState.playbackRecords
          .listAllWithTombstones()
          .singleWhere((r) => r.id == 'rec_old')
          .isDeleted,
      isTrue,
      reason: '另一写入方提交的墓碑须保留',
    );
  });

  test('已选播放记录移出最近窗口后仍按稳定主键标记', () async {
    final records = db.userState.playbackRecords;
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      sourceDeviceId: 'win_selected',
      clock: () => fixedNow,
      recentLimit: 1,
    );
    addTearDown(controller.dispose);

    String visibleRecordId() =>
        controller.dayGroups.single.works.single.latestItem.record.id;
    expect(visibleRecordId(), 'rec_1');
    controller.enterSelectionMode(
      action: HistorySelectionAction.markCompleted,
      initialRecordId: visibleRecordId(),
    );
    final currentWindowUpdated = Completer<void>();
    void onHistoryChanged() {
      if (!currentWindowUpdated.isCompleted && visibleRecordId() == 'rec_new') {
        currentWindowUpdated.complete();
      }
    }

    controller.addListener(onHistoryChanged);
    final latest = PlaybackRecordEntity(
      id: 'rec_new',
      workId: const WorkId.trusted('w_bocchi'),
      episodeId: const EpisodeId.trusted('cd::v_b_ost#cue:2'),
      variantId: const VariantId.trusted('v_b_ost'),
      playedAtMs: fixedNow.millisecondsSinceEpoch,
      positionSeconds: 31,
      durationSeconds: 215,
      updatedAtMs: 87,
      sourceDeviceId: 'sync_new',
    );
    try {
      records.upsert(latest);
      await currentWindowUpdated.future.timeout(const Duration(seconds: 5));
    } finally {
      controller.removeListener(onHistoryChanged);
    }
    expect(visibleRecordId(), 'rec_new');
    expect(controller.selectedRecordIds, {'rec_1'});

    controller.markSelectedCompleted();

    expect(controller.isSelectionMode, isFalse);
    expect(controller.totalCount, 1);
    expect(visibleRecordId(), 'rec_new');
    final rows = {
      for (final row in records.listAllWithTombstones()) row.id: row,
    };
    expect(rows['rec_1']!.isCompleted, isTrue, reason: '移出显示窗口的仍有效已选记录必须持久化');
    expect(rows['rec_1']!.positionSeconds, 1440);
    expect(rows['rec_1']!.updatedAtMs, fixedNow.millisecondsSinceEpoch);
    expect(rows['rec_1']!.sourceDeviceId, 'win_selected');
    final newer = rows['rec_new']!;
    expect(
      (
        newer.isCompleted,
        newer.positionSeconds,
        newer.updatedAtMs,
        newer.sourceDeviceId,
      ),
      (
        false,
        latest.positionSeconds,
        latest.updatedAtMs,
        latest.sourceDeviceId,
      ),
    );
  });

  test('标记已有记录仅改完成字段并以提交后有效行的时长为准', () {
    final records = db.userState.playbackRecords;
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      sourceDeviceId: 'win_selected',
      clock: () => fixedNow,
    );
    addTearDown(controller.dispose);
    controller.enterSelectionMode(
      initialRecordId: 'rec_1',
      action: HistorySelectionAction.markCompleted,
    );
    for (final id in ['rec_cd', 'rec_old', 'rec_missing']) {
      controller.toggleRecordSelected(id);
    }

    // 同一事件轮中由另一个入口提交，历史控制器还未收到异步刷新。
    const edited = PlaybackRecordEntity(
      id: 'rec_1',
      canonicalKey: 'test:stable:new-canonical',
      workId: WorkId.trusted('w_frieren'),
      episodeId: EpisodeId.trusted('ep_f2'),
      variantId: VariantId.trusted('v_f1'),
      playedAtMs: 1770000000010,
      seasonNumber: 2,
      episodeNumber: 3,
      episodeTitle: '别的入口更新后的标题',
      sourceKind: MediaSourceKind.smb,
      positionSeconds: 18,
      durationSeconds: 1980,
      updatedAtMs: 1770000000020,
      sourceDeviceId: 'sync_remote',
    );
    const unknownDuration = PlaybackRecordEntity(
      id: 'rec_cd',
      workId: WorkId.trusted('w_bocchi'),
      episodeId: EpisodeId.trusted('cd::v_b_ost#cue:2'),
      variantId: VariantId.trusted('v_b_ost'),
      playedAtMs: 1770000000009,
      episodeTitle: '尚未取得时长',
      positionSeconds: 57,
      durationSeconds: 0,
    );
    records.upsert(edited);
    records.upsert(unknownDuration);
    records.softDelete(
      'rec_old',
      deletedAtMs: 1770000000030,
      sourceDeviceId: 'sync_delete',
    );

    controller.markSelectedCompleted();

    final rows = {
      for (final row in records.listAllWithTombstones()) row.id: row,
    };
    expect(rows.length, 4);
    expect(rows.containsKey('rec_missing'), isFalse);
    final updated = rows['rec_1']!;
    expect(updated.isCompleted, isTrue);
    expect(updated.positionSeconds, edited.durationSeconds);
    expect(updated.durationSeconds, edited.durationSeconds);
    expect(updated.episodeTitle, edited.episodeTitle);
    expect(updated.playedAtMs, edited.playedAtMs);
    expect(updated.canonicalKey, edited.canonicalKey);
    expect(updated.episodeId, edited.episodeId);
    expect(updated.seasonNumber, edited.seasonNumber);
    expect(updated.episodeNumber, edited.episodeNumber);
    expect(updated.sourceKind, edited.sourceKind);
    expect(updated.updatedAtMs, fixedNow.millisecondsSinceEpoch);
    expect(updated.sourceDeviceId, 'win_selected');
    expect(rows['rec_cd']!.isCompleted, isTrue);
    expect(rows['rec_cd']!.positionSeconds, unknownDuration.positionSeconds);
    final tombstone = rows['rec_old']!;
    expect(tombstone.deletedAtMs, 1770000000030);
    expect(tombstone.updatedAtMs, 1770000000030);
    expect(tombstone.sourceDeviceId, 'sync_delete');
    expect(tombstone.isCompleted, isFalse);
    final notSelected = rows['rec_2']!;
    expect(notSelected.positionSeconds, 1400);
    expect(notSelected.updatedAtMs, 0);
    expect(notSelected.sourceDeviceId, isEmpty);
  });

  test('单条软删除与清空全部均落盘跨设备同步墓碑', () {
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      sourceDeviceId: 'win_dev_1',
      clock: () => fixedNow,
    );
    addTearDown(controller.dispose);

    controller.softDeleteRecord('rec_old');
    expect(controller.totalCount, equals(3));
    final tombstonesAfterSingle = db.userState.playbackRecords
        .listAllWithTombstones()
        .where((r) => r.id == 'rec_old')
        .single;
    expect(tombstonesAfterSingle.isDeleted, isTrue);
    expect(
      tombstonesAfterSingle.deletedAtMs,
      equals(fixedNow.toUtc().millisecondsSinceEpoch),
    );
    expect(tombstonesAfterSingle.sourceDeviceId, equals('win_dev_1'));

    controller.clearAllHistory();
    expect(controller.totalCount, equals(0));
    expect(controller.dayGroups, isEmpty);
    final allTombstones = db.userState.playbackRecords.listAllWithTombstones();
    expect(allTombstones.length, equals(4));
    expect(allTombstones.every((r) => r.isDeleted), isTrue);
  });

  test('支持单条、分组与多选批量标记为已看或已听并持久化更新状态', () {
    final controller = HistoryController(
      databases: db,
      navigator: navigator,
      diagnosticLog: _StubLog(),
      sourceDeviceId: 'win_dev_1',
      clock: () => fixedNow,
    );
    addTearDown(controller.dispose);

    controller.markRecordCompleted('rec_cd');
    final bocchiRec = db.userState.playbackRecords
        .listAllWithTombstones()
        .where((r) => r.id == 'rec_cd')
        .single;
    expect(bocchiRec.isCompleted, isTrue);
    expect(bocchiRec.positionSeconds, equals(bocchiRec.durationSeconds));

    controller.enterSelectionMode(
      action: HistorySelectionAction.markCompleted,
      initialRecordId: 'rec_1',
    );
    expect(controller.isSelectionMode, isTrue);
    expect(
      controller.selectionAction,
      equals(HistorySelectionAction.markCompleted),
    );
    controller.toggleRecordSelected('rec_old');
    controller.markSelectedCompleted();

    expect(controller.isSelectionMode, isFalse);
    final updatedToday1 = db.userState.playbackRecords
        .listAllWithTombstones()
        .where((r) => r.id == 'rec_1')
        .single;
    final updatedYesterday = db.userState.playbackRecords
        .listAllWithTombstones()
        .where((r) => r.id == 'rec_old')
        .single;
    expect(updatedToday1.isCompleted, isTrue);
    expect(updatedYesterday.isCompleted, isTrue);
  });
}
