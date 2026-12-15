import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

const _history = {PlaybackHistorySyncSlice.id};

KonataBackupService _service(KonataDatabaseBundle db) => KonataBackupService(
  databases: db,
  scopedPrefs: ScopedPrefsStore(db.userState),
  deviceStore: SyncDeviceStore(db.userState.syncMeta, nowMs: () => 3000),
  nowMs: () => 3000,
);

void _seed(
  KonataDatabaseBundle db, {
  required bool backup,
  required int total,
  required bool audio,
}) {
  final device = backup ? 'remote' : 'local';
  final src = SourceId(device);
  final work = WorkId(device);
  db.library.mediaSources.upsert(
    MediaSourceRecord(
      id: src,
      kind: MediaSourceKind.local,
      label: device,
      location: 'D:/测试/$device',
    ),
  );
  db.library.works.upsert(
    WorkRecord(
      id: work,
      title: '系列',
      tmdbId: 71,
      tmdbMediaType: TmdbMediaType.tv,
      matchedSeason: 1,
    ),
  );
  db.library.engine.runTransaction((tx) {
    for (var i = total; i > 0; i--) {
      final file =
          'Track-${i.toString().padLeft(4, '0')}.${audio ? 'flac' : 'mkv'}';
      final ep = EpisodeId('$device-e$i');
      if (!audio) {
        db.library.episodes.upsertInTx(
          tx,
          EpisodeRecord(
            id: ep,
            workId: work,
            seasonNumber: 1,
            episodeNumber: i,
          ),
        );
      }
      db.library.mediaVariants.upsertInTx(
        tx,
        MediaVariantRecord(
          id: VariantId('$device-v$i'),
          sourceId: src,
          workId: work,
          episodeId: audio ? null : ep,
          relativePath: 'Media/$file',
          fileName: file,
          fileSize: 1024,
          assetKind: audio ? AssetKind.cdAlbum : AssetKind.video,
        ),
      );
    }
  });
  if (backup) {
    db.userState.engine.runTransaction((tx) {
      for (var i = 1; i <= total; i++) {
        db.userState.playbackRecords.upsertInTx(
          tx,
          PlaybackRecordEntity(
            id: 'r$i',
            workId: work,
            variantId: VariantId('$device-v$i'),
            episodeId: EpisodeId(audio ? 'cd::$device-v$i' : '$device-e$i'),
            episodeNumber: i,
            seasonNumber: audio ? 0 : 1,
            episodeTitle: 'Track ${i.toString().padLeft(4, '0')}',
            positionSeconds: i,
            durationSeconds: 3000,
            playedAtMs: 1000 + i,
            updatedAtMs: 1000 + i,
          ),
        );
      }
    });
  }
}

void main() {
  const overwrite = KonataRestoreMode.overwrite;
  for (final audio in [false, true]) {
    for (final nextMode in KonataRestoreMode.values) {
      test('覆盖后再次导出到第三台设备仍保留同集断点，音频 $audio，还原 $nextMode', () async {
        final source = KonataDatabaseBundle.openInMemory();
        final target = KonataDatabaseBundle.openInMemory();
        final third = KonataDatabaseBundle.openInMemory();
        addTearDown(source.close);
        addTearDown(target.close);
        addTearDown(third.close);
        _seed(source, backup: true, total: 1, audio: audio);
        _seed(target, backup: false, total: 1, audio: audio);
        target.userState.playbackRecords.upsert(
          PlaybackRecordEntity(
            id: 'local::local-e1',
            workId: WorkId('local'),
            variantId: VariantId('local-v1'),
            episodeId: EpisodeId(audio ? 'cd::local-v1' : 'local-e1'),
            episodeNumber: 1,
            seasonNumber: audio ? 0 : 1,
            episodeTitle: 'Track 0001',
            positionSeconds: 50,
            durationSeconds: 3000,
            playedAtMs: 2000,
            updatedAtMs: 2000,
          ),
        );
        final bytes = await _service(source).exportArchiveBytes();
        await _service(target).restoreFromArchiveBytes(bytes, mode: overwrite);
        final second = await _service(target).exportArchiveBytes();
        await _service(third).restoreFromArchiveBytes(second, mode: nextMode);
        for (final db in [target, third]) {
          final records = db.userState.playbackRecords
              .listAllWithTombstones()
              .where((r) => r.deletedAtMs == null);
          expect(records, hasLength(1));
          expect(db.library.works.listVisible(), hasLength(1));
          expect(
            records.single.workId,
            db.library.works.listVisible().single.id,
          );
          final file = db.library.mediaVariants
              .listByWork(records.single.workId)
              .single;
          expect(records.single.variantId, file.id);
          expect(file.relativePath, endsWith(audio ? '.flac' : '.mkv'));
          expect(records.single.positionSeconds, 1);
        }
      });
    }
    test('同时覆盖目录与进度时，断点引用还原后的有效版本，音频 $audio', () async {
      final source = KonataDatabaseBundle.openInMemory();
      final target = KonataDatabaseBundle.openInMemory();
      addTearDown(source.close);
      addTearDown(target.close);
      _seed(source, backup: true, total: 1, audio: audio);
      _seed(target, backup: false, total: 1, audio: audio);
      final bytes = await _service(source).exportArchiveBytes();
      await _service(target).restoreFromArchiveBytes(bytes, mode: overwrite);
      final active = target.library.works.listVisible().single;
      final record = target.userState.playbackRecords
          .listAllWithTombstones()
          .where((r) => r.deletedAtMs == null)
          .single;
      expect(record.workId, active.id);
      expect(
        record.variantId,
        target.library.mediaVariants.listByWork(active.id).single.id,
      );
      expect(record.positionSeconds, 1);
    });
  }
  test('覆盖空备份必须提前展示将要移除的目录和观看记录，智能合并不清除', () async {
    final target = KonataDatabaseBundle.openInMemory();
    final empty = KonataDatabaseBundle.openInMemory();
    addTearDown(target.close);
    addTearDown(empty.close);
    _seed(target, backup: true, total: 2, audio: false);
    final bytes = await _service(empty).exportArchiveBytes(
      sliceIds: {LibraryCatalogSyncSlice.id, PlaybackHistorySyncSlice.id},
    );
    final service = _service(target);
    final merged = await service.previewRestore(bytes);
    expect(merged.totalDeletes, 0);
    final preview = await service.previewRestore(bytes, mode: overwrite);
    final applied = await service.restoreFromArchiveBytes(
      bytes,
      mode: overwrite,
    );
    expect(target.library.works.listVisible(), isEmpty);
    expect(
      target.userState.playbackRecords.listAllWithTombstones().where(
        (r) => r.deletedAtMs == null,
      ),
      isEmpty,
    );
    final counts = {
      for (final entry in preview.slicePreviews)
        if (entry.remoteAvailable) entry.sliceId: entry.deleteCount,
    };
    expect(counts, {
      LibraryCatalogSyncSlice.id: 6,
      PlaybackHistorySyncSlice.id: 2,
    });
    expect({
      for (final entry in applied.sliceOutcomes)
        entry.sliceId: entry.deleteCount,
    }, counts);
  });

  for (final (slice, data) in <(String, Map<String, Object?>)>[
    (
      PlaybackHistorySyncSlice.id,
      {
        'records': [<String, Object?>{}],
      },
    ),
    (PlaybackHistorySyncSlice.id, {'records': false}),
    (
      LibraryCatalogSyncSlice.id,
      {
        'works': [<String, Object?>{}],
      },
    ),
    (
      PrefsSyncSlice.id,
      {
        'entries': [<String, Object?>{}],
      },
    ),
  ]) {
    test('结构异常的覆盖备份应在预览和写入前拦截 $slice $data', () async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      _seed(db, backup: true, total: 1, audio: false);
      final archive = KonataBackupArchive.create(
        exportedAtMs: 1,
        deviceId: 'x',
        deviceName: '测试',
        platform: 'windows',
        appVersion: '1',
        slicePayloads: [
          SyncSlicePayload(
            sliceId: slice,
            schemaVersion: 1,
            sourceDeviceId: 'x',
            exportedAtMs: 1,
            data: data,
          ),
        ],
      );
      final bytes = Uint8List.fromList(
        utf8.encode(jsonEncode(archive.toJson())),
      );
      final service = _service(db);
      await expectLater(
        service.previewRestore(bytes, mode: overwrite),
        throwsFormatException,
      );
      await expectLater(
        service.restoreFromArchiveBytes(bytes, mode: overwrite),
        throwsFormatException,
      );
      expect(db.library.works.listVisible(), hasLength(1));
      expect(
        db.userState.playbackRecords.listAllWithTombstones().single.deletedAtMs,
        isNull,
      );
    });
  }

  test('分批恢复按完整组合键选旧墓碑，第二批的主键命中不能改写第一批归属', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final work = WorkRecord(
      id: WorkId('local'),
      title: '系列',
      tmdbId: 71,
      tmdbMediaType: TmdbMediaType.tv,
    );
    db.library.works.upsert(work);
    final key = SyncSanitizer.primaryWorkKeyFor(work);
    final records = db.userState.playbackRecords;
    PlaybackRecordEntity previous(
      String id,
      String owner,
      String episode,
      int time,
    ) => PlaybackRecordEntity(
      id: id,
      workId: WorkId(owner),
      episodeId: EpisodeId(episode),
      variantId: VariantId('v'),
      playedAtMs: time,
      updatedAtMs: time,
      deletedAtMs: time == 1 ? 1 : null,
    );

    db.userState.engine.runTransaction((tx) {
      records.upsertBatchInTx(tx, [
        previous('newer', 'local', 'part::1', 2),
        previous('tomb', 'local::part', '1', 1),
        previous('moved', 'local', 'before', 3),
        for (var i = 0; i < 4500; i++) previous('r$i', 'local', 'ep$i', 4),
      ]);
    });

    SyncPlaybackHistoryItem incoming(String id, String episode, int position) =>
        SyncPlaybackHistoryItem(
          id: id,
          playbackKey: 'remote::$episode',
          canonicalWorkKey: key,
          workId: 'other',
          episodeId: episode,
          variantId: 'remote-v',
          seasonNumber: 1,
          episodeNumber: position,
          isAudio: false,
          episodeTitle: episode,
          sourceKind: MediaSourceKind.local,
          playedAtMs: 500,
          updatedAtMs: 500,
          positionSeconds: position,
          durationSeconds: 1000,
          isCompleted: false,
        );
    final items = [
      incoming('from', 'part::1', 10),
      incoming('moved', 'after', 11),
      for (var i = 0; i < 230; i++) incoming('remote$i', 'ep$i', i + 1),
      incoming('newer', 'elsewhere', 250),
      incoming('last', 'before', 251),
    ];
    db.userState.engine.runTransaction((tx) {
      PlaybackHistorySyncSlice(databases: db).applyMergePlan(
        DatabaseBundleSyncTransactionContext(
          localDeviceId: 'local',
          appliedAtMs: 1000,
          userStateTx: tx,
        ),
        SyncMergePlan(
          sliceId: PlaybackHistorySyncSlice.id,
          insertCount: 0,
          updateCount: items.length,
          deleteCount: 0,
          skippedCount: 0,
          planData: PlaybackHistoryMergePlan(recordsToUpsert: items),
        ),
      );
    });
    final rows = {
      for (final row in records.listAllWithTombstones()) row.id: row,
    };
    expect(rows, hasLength(4503));
    expect(rows['tomb']!.episodeId.value, 'part::1');
    expect(rows['tomb']!.workId, work.id);
    expect(rows['tomb']!.positionSeconds, 10);
    expect(rows['tomb']!.deletedAtMs, isNull);
    expect(rows['newer']!.episodeId.value, 'elsewhere');
    expect(rows['newer']!.positionSeconds, 250);
    expect(rows['moved']!.episodeId.value, 'before');
    expect(rows['moved']!.positionSeconds, 251);
    for (var i = 0; i < 230; i++) {
      expect(rows['r$i']!.positionSeconds, i + 1);
    }
    expect(rows['r230']!.positionSeconds, 0);
  });

  test('一条历史展开到多部同名作品时，超过预读上限仍完整恢复且别名不重复', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final records = db.userState.playbackRecords;
    final works = [
      for (var i = 0; i < 12; i++)
        WorkRecord(id: WorkId('w$i'), title: '同名', bangumiId: 100 + i),
    ];
    for (final work in works) {
      db.library.works.upsert(work);
    }
    db.userState.engine.runTransaction((tx) {
      records.upsertBatchInTx(tx, [
        for (var i = 0; i < 32; i++)
          PlaybackRecordEntity(
            id: 'old$i',
            workId: works[i % works.length].id,
            episodeId: EpisodeId(i < works.length ? 'target' : 'other$i'),
            variantId: VariantId('v$i'),
            playedAtMs: 10,
          ),
      ]);
    });
    const item = SyncPlaybackHistoryItem(
      id: 'incoming',
      playbackKey: 'key',
      canonicalWorkKey: 'bgm:102',
      secondaryWorkKeys: ['title:同名:0', 'bgm:105', 'title:同名:0'],
      workId: 'remote',
      episodeId: 'target',
      variantId: 'v',
      episodeTitle: '第一集',
      seasonNumber: 1,
      episodeNumber: 1,
      isAudio: false,
      sourceKind: MediaSourceKind.local,
      playedAtMs: 300,
      updatedAtMs: 300,
      positionSeconds: 55,
      durationSeconds: 100,
      isCompleted: false,
    );
    db.userState.engine.runTransaction((tx) {
      final before =
          tx.select('SELECT total_changes()').first.columnAt(0) as int;
      PlaybackHistorySyncSlice(databases: db).applyMergePlan(
        DatabaseBundleSyncTransactionContext(
          localDeviceId: 'local',
          appliedAtMs: 500,
          userStateTx: tx,
        ),
        const SyncMergePlan(
          sliceId: PlaybackHistorySyncSlice.id,
          insertCount: 0,
          updateCount: 1,
          deleteCount: 0,
          skippedCount: 0,
          planData: PlaybackHistoryMergePlan(recordsToUpsert: [item]),
        ),
      );
      expect(
        tx.select('SELECT total_changes()').first.columnAt(0),
        before + works.length,
      );
    });
    final rows = records.listAllWithTombstones();
    expect(rows, hasLength(32));
    expect(
      {
        for (final r in rows)
          if (r.positionSeconds == 55) r.id: r.workId,
      },
      {for (var i = 0; i < works.length; i++) 'old$i': works[i].id},
    );
  });

  test('两万条本地历史中合并单条断点，沿用同分集旧墓碑主键并保留并列记录', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    _seed(db, backup: false, total: 1, audio: false);
    final work = db.library.works.listAll().single;
    final records = db.userState.playbackRecords;
    final slice = PlaybackHistorySyncSlice(databases: db);
    db.userState.engine.runTransaction((tx) {
      records.upsertBatchInTx(
        tx,
        Iterable.generate(
          20000,
          (i) => PlaybackRecordEntity(
            id: 'old-$i',
            workId: work.id,
            episodeId: EpisodeId('local-e${i < 3 ? 1 : i}'),
            variantId: VariantId('old-v$i'),
            episodeTitle: '本机历史 $i',
            playedAtMs: 1000,
            updatedAtMs: i == 0 ? 1000 : 500,
            deletedAtMs: i == 2 ? 500 : null,
            positionSeconds: i,
          ),
        ),
      );
    });
    final plan = SyncMergePlan(
      sliceId: slice.sliceId,
      insertCount: 0,
      updateCount: 1,
      deleteCount: 0,
      skippedCount: 0,
      planData: PlaybackHistoryMergePlan(
        recordsToUpsert: [
          SyncPlaybackHistoryItem(
            id: 'old-3',
            playbackKey: 'remote-key',
            canonicalWorkKey: SyncSanitizer.primaryWorkKeyFor(work),
            workId: 'remote',
            episodeId: 'remote-e1',
            variantId: 'remote-v1',
            seasonNumber: 1,
            episodeNumber: 1,
            isAudio: false,
            episodeTitle: '第一集',
            sourceKind: MediaSourceKind.local,
            playedAtMs: 2000,
            updatedAtMs: 2000,
            positionSeconds: 99,
            durationSeconds: 1000,
            isCompleted: false,
          ),
        ],
      ),
    );
    final samples = <int>[];
    // 每次写入后都回滚，避免后续样本因时间戳和墓碑变化而更换命中行。
    final rollback = Object();
    for (var i = 0; i <= 5; i++) {
      try {
        db.userState.engine.runTransaction<void>((tx) {
          final context = DatabaseBundleSyncTransactionContext(
            localDeviceId: 'local',
            appliedAtMs: 3000,
            userStateTx: tx,
          );
          final watch = Stopwatch()..start();
          slice.applyMergePlan(context, plan);
          watch.stop();
          if (i > 0) samples.add(watch.elapsedMicroseconds);
          final rows = tx.select(
            "SELECT id, position_seconds, deleted_at_ms FROM playback_records "
            "WHERE id IN ('old-0','old-1','old-2','old-3') ORDER BY id",
          );
          expect(rows.rows, [
            ['old-0', 0, null],
            ['old-1', 1, null],
            ['old-2', 99, null],
            ['old-3', 3, null],
          ]);
          throw rollback;
        });
      } catch (e) {
        if (!identical(e, rollback)) rethrow;
      }
    }
    expect(samples, hasLength(5));
    expect(
      records
          .listAllWithTombstones()
          .where((r) => r.deletedAtMs != null)
          .single
          .id,
      'old-2',
    );
    stdout.writeln('两万条历史合并一条断点耗时（微秒）$samples');
  });

  test('混合历史按母轨、本地路径、季号和唯一正片依次定位，重复命中沿用首条版本', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    _seed(db, backup: false, total: 1, audio: false);
    final work = db.library.works.listAll().single;
    final key = SyncSanitizer.primaryWorkKeyFor(work);
    db.library.episodes.upsert(
      EpisodeRecord(
        id: const EpisodeId.trusted('extra'),
        workId: work.id,
        seasonNumber: 2,
        episodeNumber: 1,
        category: EpisodeCategory.extra,
      ),
    );
    void variant(String id, String path, [String? episode]) {
      db.library.mediaVariants.upsert(
        MediaVariantRecord(
          id: VariantId(id),
          sourceId: const SourceId.trusted('local'),
          workId: work.id,
          episodeId: episode == null ? null : EpisodeId(episode),
          relativePath: path,
          fileName: path.split('/').last,
          fileSize: 1000,
          assetKind: episode == null ? AssetKind.cdAlbum : AssetKind.video,
        ),
      );
    }

    variant('sheet', 'C/同 名.cue');
    variant('disc', 'B/整轨.flac');
    variant('first', 'A/同-名.flac');
    variant('second-extra', 'Z/extra.mkv', 'extra');
    variant('first-extra', 'A/extra.mkv', 'extra');
    SyncPlaybackHistoryItem record(
      int n,
      String ep,
      String id, {
      int? season,
      int? number,
      String title = '同名',
      String device = 'local',
    }) => SyncPlaybackHistoryItem(
      id: 'r$n',
      playbackKey: 'key$n',
      canonicalWorkKey: key,
      workId: device,
      episodeId: ep,
      variantId: id,
      seasonNumber: season ?? 0,
      episodeNumber: number,
      isAudio: season == null,
      episodeTitle: title,
      sourceKind: MediaSourceKind.local,
      playedAtMs: n,
      updatedAtMs: n,
      positionSeconds: n,
      durationSeconds: 100,
      isCompleted: false,
    );
    final items = [
      record(1, 'cd::sheet::track_2', 'sheet'),
      record(2, 'cd::disc#cue:4', 'disc'),
      record(3, 'cd::sheet::track_3', 'sheet', device: 'remote'),
      record(4, 'cd::other', 'other', title: '未命中'),
      record(5, 'cd::remote', 'remote'),
      record(6, 'ep1', 'v1', season: 2, number: 1),
      record(7, 'ep2', 'v2', season: 9, number: 1),
      record(8, 'ep3', 'v3', season: 9),
    ];
    db.userState.engine.runTransaction((tx) {
      PlaybackHistorySyncSlice(databases: db).applyMergePlan(
        DatabaseBundleSyncTransactionContext(
          localDeviceId: 'local',
          appliedAtMs: 3000,
          userStateTx: tx,
        ),
        SyncMergePlan(
          sliceId: PlaybackHistorySyncSlice.id,
          insertCount: items.length,
          updateCount: 0,
          deleteCount: 0,
          skippedCount: 0,
          planData: PlaybackHistoryMergePlan(recordsToUpsert: items),
        ),
      );
    });
    final records = db.userState.playbackRecords.listAllWithTombstones();
    expect(records, hasLength(7));
    expect(
      {
        for (final r in records)
          r.episodeId.value: (r.variantId.value, r.positionSeconds),
      },
      {
        'cd::sheet::track_2': ('sheet', 1),
        'cd::disc#cue:4': ('disc', 2),
        'cd::first#cue:3': ('first', 3),
        'cd::other': ('other', 4),
        'cd::first': ('first', 5),
        'extra': ('first-extra', 6),
        'local-e1': ('local-v1', 8),
      },
    );
  });

  for (final audio in [true, false]) {
    final label = audio ? '音频' : '视频';
    test('跨设备按$label的曲名或集号匹配本地物理版本并逐条恢复断点', () async {
      const total = 1000;
      final from = KonataDatabaseBundle.openInMemory();
      addTearDown(from.close);
      _seed(from, backup: true, total: total, audio: audio);
      final bytes = await _service(from).exportArchiveBytes(sliceIds: _history);
      final samples = <int>[];
      for (var round = 0; round <= 5; round++) {
        final db = KonataDatabaseBundle.openInMemory();
        try {
          _seed(db, backup: false, total: total, audio: audio);
          final service = _service(db);
          final watch = Stopwatch()..start();
          await service.restoreFromArchiveBytes(
            bytes,
            selectedSliceIds: _history,
            mode: KonataRestoreMode.overwrite,
          );
          watch.stop();
          if (round > 0) samples.add(watch.elapsedMicroseconds);
          final records = db.userState.playbackRecords.listAllWithTombstones();
          expect(records, hasLength(total));
          final actual = {
            for (final r in records)
              r.id: (
                r.workId.value,
                r.episodeId.value,
                r.variantId.value,
                r.positionSeconds,
              ),
          };
          expect(actual, {
            for (var i = 1; i <= total; i++)
              (audio ? 'cd::local::local-v$i' : 'local::local-e$i'): (
                'local',
                audio ? 'cd::local-v$i' : 'local-e$i',
                'local-v$i',
                i,
              ),
          });
        } finally {
          await db.close();
        }
      }
      stdout.writeln('跨设备恢复千条$label断点耗时（微秒）$samples');
    });
  }
}
