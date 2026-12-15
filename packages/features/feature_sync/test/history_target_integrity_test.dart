import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

KonataBackupService _service(KonataDatabaseBundle db) => KonataBackupService(
  databases: db,
  scopedPrefs: ScopedPrefsStore(db.userState),
  deviceStore: SyncDeviceStore(db.userState.syncMeta, nowMs: () => 8000),
  nowMs: () => 8000,
);

void _seed(
  KonataDatabaseBundle db,
  String key, {
  int? series = 81,
  int season = 1,
  int? bangumiId,
  bool audio = false,
  bool watched = false,
  int position = 20,
  bool alternate = false,
  String? recordId,
}) {
  const source = SourceId.trusted('source');
  final work = WorkId(key);
  final variant = VariantId('$key-file');
  final ep = EpisodeId(audio ? 'cd::${variant.value}' : '$key-ep');
  db.library.mediaSources.upsert(
    const MediaSourceRecord(
      id: source,
      kind: MediaSourceKind.local,
      location: 'D:/test',
      label: '本机',
    ),
  );
  db.library.works.upsert(
    WorkRecord(
      id: work,
      title: '同名作品',
      tmdbId: series,
      tmdbMediaType: series == null ? null : TmdbMediaType.tv,
      matchedSeason: season,
      bangumiId: bangumiId,
    ),
  );
  if (!audio) {
    db.library.episodes.upsert(
      EpisodeRecord(id: ep, workId: work, seasonNumber: 1, episodeNumber: 1),
    );
  }
  for (final secondary in [false, if (alternate) true]) {
    final name = audio ? '曲目.flac' : '第 1 集.mkv';
    db.library.mediaVariants.upsert(
      MediaVariantRecord(
        id: secondary ? VariantId('$key-alt') : variant,
        workId: work,
        sourceId: source,
        episodeId: audio ? null : ep,
        relativePath: '$key/${secondary ? 'A' : 'B'}/$name',
        fileName: name,
        fileSize: 1024,
        assetKind: audio ? AssetKind.cdAlbum : AssetKind.video,
      ),
    );
  }
  if (watched) {
    db.userState.playbackRecords.upsert(
      PlaybackRecordEntity(
        id: recordId ?? '$key::${ep.value}',
        workId: work,
        episodeId: ep,
        variantId: variant,
        seasonNumber: 1,
        episodeNumber: 1,
        episodeTitle: audio ? '曲目' : '第 1 集',
        playedAtMs: 2000,
        updatedAtMs: 2000,
        positionSeconds: position,
        durationSeconds: 90,
      ),
    );
  }
}

void _addSecondRecording(
  KonataDatabaseBundle db,
  String key, {
  required bool audio,
  bool watched = true,
}) {
  final id = VariantId('$key-second');
  final ep = EpisodeId(audio ? 'cd::${id.value}' : '$key-op');
  final work = WorkId(key);
  if (!audio) {
    db.library.episodes.upsert(
      EpisodeRecord(
        id: ep,
        workId: work,
        seasonNumber: 1,
        episodeNumber: 1,
        category: EpisodeCategory.extra,
        extraType: ExtraKind.ncop,
        title: '片头',
      ),
    );
  }
  final name = audio ? '曲目.flac' : '片头.mkv';
  db.library.mediaVariants.upsert(
    MediaVariantRecord(
      id: id,
      workId: work,
      sourceId: const SourceId.trusted('source'),
      episodeId: audio ? null : ep,
      relativePath: '$key/A/$name',
      fileName: name,
      fileSize: 1024,
      assetKind: audio ? AssetKind.cdAlbum : AssetKind.video,
    ),
  );
  if (!watched) return;
  db.userState.playbackRecords.upsert(
    PlaybackRecordEntity(
      id: audio ? 'cd::$key::${id.value}' : '$key::${ep.value}',
      workId: work,
      episodeId: ep,
      variantId: id,
      seasonNumber: 1,
      episodeNumber: 1,
      episodeTitle: audio ? '曲目' : '片头',
      playedAtMs: 3000,
      updatedAtMs: 3000,
      positionSeconds: 39,
      durationSeconds: 108,
    ),
  );
}

void main() {
  late KonataDatabaseBundle source, target;
  setUp(() {
    source = KonataDatabaseBundle.openInMemory();
    target = KonataDatabaseBundle.openInMemory();
  });
  tearDown(() async {
    await source.close();
    await target.close();
  });

  Future<void> restore({
    bool includeLibrary = false,
    bool overwrite = false,
  }) async {
    final bytes = await _service(source).exportArchiveBytes(
      sliceIds: {
        if (includeLibrary) LibraryCatalogSyncSlice.id,
        PlaybackHistorySyncSlice.id,
      },
    );
    await _service(target).restoreFromArchiveBytes(
      bytes,
      mode: overwrite
          ? KonataRestoreMode.overwrite
          : KonataRestoreMode.smartMerge,
    );
  }

  List<PlaybackRecordEntity> rows() =>
      target.userState.playbackRecords.listRecent(limit: 20);

  for (final audio in [false, true]) {
    for (final overwrite in [false, true]) {
      test('恢复同一作品同名的两个物理版本时保留上次选用的版本，音频 $audio，覆盖 $overwrite', () async {
        _seed(source, 'original', audio: audio, alternate: true, watched: true);
        await restore(includeLibrary: true, overwrite: overwrite);
        expect(rows().single.variantId, VariantId('original-file'));
      });
    }
  }

  for (final audio in [false, true]) {
    final name = audio ? '不同专辑的同名同序号曲目' : '正片与同季同号片头';
    for (final overwrite in [false, true]) {
      for (final withLibrary in [false, true]) {
        test('$name 各自恢复断点，覆盖 $overwrite，含目录 $withLibrary', () async {
          _seed(source, 'foreign', audio: audio, watched: true);
          _addSecondRecording(source, 'foreign', audio: audio);
          if (!withLibrary) {
            _seed(target, 'local', audio: audio);
            _addSecondRecording(target, 'local', audio: audio, watched: false);
          }
          final owner = withLibrary ? 'foreign' : 'local';
          for (var attempt = 0; attempt < 2; attempt++) {
            await restore(includeLibrary: withLibrary, overwrite: overwrite);
            expect(rows(), hasLength(2));
            expect(
              {for (final r in rows()) r.variantId.value: r.positionSeconds},
              {'$owner-file': 20, '$owner-second': 39},
            );
            expect(rows().map((r) => r.workId).toSet(), {WorkId(owner)});
          }
        });
      }
    }
    test('$name 只导入路径排序在后的记录时也应选中所播文件', () async {
      _seed(source, 'foreign', audio: audio, watched: true);
      _seed(target, 'local', audio: audio);
      _addSecondRecording(target, 'local', audio: audio, watched: false);
      await restore();
      expect(rows().single.variantId, VariantId('local-file'));
    });
  }

  for (final audio in [false, true]) {
    test('仅同步历史到空设备再转交第三端仍区分专辑与特典，音频 $audio', () async {
      _seed(source, 'foreign', audio: audio, watched: true);
      _addSecondRecording(source, 'foreign', audio: audio);
      await restore();
      final third = KonataDatabaseBundle.openInMemory();
      addTearDown(third.close);
      _seed(third, 'local', audio: audio);
      _addSecondRecording(third, 'local', audio: audio, watched: false);
      final bytes = await _service(
        target,
      ).exportArchiveBytes(sliceIds: {PlaybackHistorySyncSlice.id});
      await _service(
        third,
      ).restoreFromArchiveBytes(bytes, mode: KonataRestoreMode.smartMerge);
      final items = third.userState.playbackRecords.listRecent(limit: 4);
      expect(
        {for (final r in items) r.variantId.value: r.positionSeconds},
        {'local-file': 20, 'local-second': 39},
      );
    });
  }

  for (final audio in [true, false]) {
    test('缺少专辑或特典摘要的旧备份不能回退本机进度，音频 $audio', () async {
      _seed(target, 'original', audio: audio, watched: audio, position: 40);
      _addSecondRecording(target, 'original', audio: audio, watched: !audio);
      final slice = PlaybackHistorySyncSlice(databases: target);
      final local = await slice.exportSlice(localDeviceId: 'target');
      final row =
          (local.data['records'] as List).single as Map<String, Object?>;
      final key = row['playbackKey'] as String;
      expect(key, contains(audio ? '::album=' : '::extra='));
      expect(row.toString(), isNot(contains('original/B/')));
      final remote = SyncSlicePayload(
        sliceId: slice.sliceId,
        schemaVersion: slice.schemaVersion,
        exportedAtMs: 500,
        sourceDeviceId: 'src',
        data: {
          'records': [
            {
              ...row,
              'playbackKey': key.split(RegExp('::(?:album|extra)=')).first,
              'positionSeconds': 6,
              'playedAtMs': 500,
              'updatedAtMs': 500,
            },
          ],
        },
      );
      final plan = slice.planMerge(local: local, remote: remote);
      expect(plan.planData.recordsToUpsert, isEmpty);
      expect(plan.skippedCount, 1);
      final reversed = slice.planMerge(local: remote, remote: local);
      expect(reversed.updateCount, 1);
      expect(
        reversed.planData.recordsToUpsert.single.positionSeconds,
        audio ? 40 : 39,
      );
    });
  }

  test('同快照内先读到旧墓碑时不得使用其已失效的物理版本', () async {
    _seed(source, 'original', alternate: true, watched: true);
    final slice = PlaybackHistorySyncSlice(databases: source);
    final valid = await slice.exportSlice(localDeviceId: 'src');
    final row = (valid.data['records'] as List).single as Map<String, Object?>;
    final remote = SyncSlicePayload(
      sliceId: slice.sliceId,
      schemaVersion: slice.schemaVersion,
      exportedAtMs: 6000,
      sourceDeviceId: 'src',
      data: {
        'records': [
          {
            ...row,
            'id': 'old',
            'workId': 'old',
            'episodeId': 'old-ep',
            'variantId': 'old-file',
            'deletedAtMs': 1000,
            'updatedAtMs': 1000,
          },
          row,
        ],
      },
    );
    final local = await PlaybackHistorySyncSlice(
      databases: target,
    ).exportSlice(localDeviceId: 'target');
    final plan = slice.planMerge(local: local, remote: remote);
    final item = plan.planData.recordsToUpsert.single;
    expect(item.workId, 'original');
    expect(item.variantId, 'original-file');
    expect(item.episodeId, 'original-ep');
  });

  test('同一作品另一张专辑的一首同名歌曲不能覆盖本机曲目进度', () async {
    _seed(target, 'local', audio: true, watched: true, position: 61);
    _seed(source, 'foreign', audio: true);
    _addSecondRecording(source, 'foreign', audio: true);
    await restore();
    final local = rows().singleWhere(
      (r) => r.variantId == VariantId('local-file'),
    );
    expect(local.positionSeconds, 61);
    expect(
      rows().map((r) => r.variantId),
      contains(VariantId('foreign-second')),
    );
  });

  for (final conflict in ['季号', '番组编号', '同年同名']) {
    test('匹配历史不能把断点串到另一部作品，冲突字段 $conflict', () async {
      final bangumi = conflict == '番组编号';
      _seed(
        source,
        'original',
        series: bangumi ? null : 81,
        bangumiId: bangumi ? 101 : null,
        watched: true,
      );
      _seed(
        target,
        'other',
        series: bangumi
            ? null
            : conflict == '同年同名'
            ? 66
            : 81,
        season: conflict == '季号' ? 2 : 1,
        bangumiId: bangumi ? 102 : null,
      );
      _seed(
        target,
        'correct',
        series: bangumi ? null : 81,
        bangumiId: bangumi ? 101 : null,
      );
      await restore();
      expect(rows().map((r) => r.workId), [WorkId('correct')]);
      expect(rows().single.variantId, VariantId('correct-file'));
    });
  }

  test('同一强身份的两份有效拷贝均接收进度，不能复用另一部作品的记录主键', () async {
    _seed(source, 'copy1', watched: true);
    _seed(target, 'copy1');
    _seed(target, 'copy2');
    await restore();
    expect(
      rows().map((r) => r.workId),
      unorderedEquals([WorkId('copy1'), WorkId('copy2')]),
    );
    for (final row in rows()) {
      expect(row.variantId.value, '${row.workId.value}-file');
      expect(row.episodeId.value, '${row.workId.value}-ep');
    }
  });

  test('没有对应目录的记录主键与本机相撞时，两部作品仍保留独立断点', () async {
    _seed(source, 'original', watched: true, recordId: 'shared');
    _seed(target, 'other', series: 9, watched: true, recordId: 'shared');
    await restore();
    await restore();
    expect(
      rows().map((r) => r.workId),
      unorderedEquals([WorkId('other'), WorkId('original')]),
    );
    expect(rows().firstWhere((r) => r.id == 'shared').workId, WorkId('other'));
  });

  test('相同记录主键属于其他作品时不能覆盖无关断点', () async {
    _seed(source, 'original', watched: true, recordId: 'shared');
    _seed(target, 'other', series: 9, watched: true, recordId: 'shared');
    _seed(target, 'correct');
    await restore();
    expect(
      rows().map((r) => r.workId),
      unorderedEquals([WorkId('other'), WorkId('correct')]),
    );
    expect(rows().firstWhere((r) => r.id == 'shared').workId, WorkId('other'));
  });

  test('只恢复历史后再导出仍然是音频，不能因未挂载母轨而变成正片', () async {
    _seed(source, 'song', audio: true, watched: true);
    await restore();
    final snapshot = await PlaybackHistorySyncSlice(
      databases: target,
    ).exportSlice(localDeviceId: 'other');
    final row = (snapshot.data['records'] as List).single as Map;
    expect(row['isAudio'], isTrue);
    expect(row['playbackKey'], contains('::audio::'));
    expect(rows().single.episodeId, EpisodeId('cd::song-file'));
  });

  for (final changed in ['季号', '番组编号']) {
    test('已播放的同名作品仅共享一个外部编号时分别保留进度，冲突字段 $changed', () async {
      _seed(
        target,
        'other',
        season: changed == '季号' ? 2 : 1,
        bangumiId: changed == '番组编号' ? 111 : 112,
        watched: true,
        position: 40,
      );
      _seed(target, 'correct', bangumiId: 112);
      _seed(source, 'original', bangumiId: 112, watched: true);
      await restore();
      await restore();
      expect(
        {for (final r in rows()) r.workId.value: r.positionSeconds},
        {'other': 40, 'correct': 20},
      );
    });
  }

  for (final changed in ['季号', '番组编号']) {
    test('仅一个外部编号相同而 $changed 冲突时不合并作品卡片', () async {
      _seed(
        target,
        'other',
        season: changed == '季号' ? 2 : 1,
        bangumiId: changed == '番组编号' ? 111 : 112,
      );
      _seed(source, 'original', bangumiId: 112, watched: true);
      await restore(includeLibrary: true);
      expect(target.library.works.listVisible(), hasLength(2));
      expect(rows().map((r) => r.workId), [WorkId('original')]);
    });
  }
}
