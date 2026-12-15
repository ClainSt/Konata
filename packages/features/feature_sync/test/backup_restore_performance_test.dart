import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

const _catalog = {LibraryCatalogSyncSlice.id};
const _mode = KonataRestoreMode.overwrite;
const _local = SourceId.trusted('local');
const _remote = SourceId.trusted('remote');
const _series = SeriesGroupId.trusted('group');

KonataBackupService _service(
  KonataDatabaseBundle db, {
  DomainEventBus? events,
}) => KonataBackupService(
  databases: db,
  scopedPrefs: ScopedPrefsStore(db.userState),
  deviceStore: SyncDeviceStore(db.userState.syncMeta, nowMs: () => 3000),
  nowMs: () => 3000,
  eventBus: events,
);

void _seed(KonataDatabaseBundle db, {required int count, bool backup = false}) {
  final lib = db.library;
  final src = backup ? _remote : _local;
  final time = backup ? 2000 : 1000;
  db.userState.syncMeta.put(
    SyncDeviceStore.metaKeyDeviceId,
    src.value,
    updatedAtMs: time,
  );
  lib.mediaSources.upsert(
    MediaSourceRecord(
      id: src,
      kind: MediaSourceKind.webdav,
      label: backup ? '备份源' : '原库',
      location: 'https://fixture.invalid/dav',
      username: 'test',
      updatedAtMs: time,
    ),
  );
  lib.seriesGroups.upsert(
    SeriesGroupRecord(id: _series, title: '测试系列', updatedAtMs: time),
  );
  lib.ignoredFolders.upsert(
    IgnoredFolderRecord(
      id: '${src.value}::ignore',
      sourceId: src,
      relativePath: 'ignore',
      updatedAtMs: time,
    ),
  );
  lib.engine.runTransaction((tx) {
    for (int i = 0; i < count; i++) {
      final work = WorkId('w$i');
      lib.works.upsertInTx(
        tx,
        WorkRecord(
          id: work,
          title: backup ? '备份作品$i' : '本机作品$i',
          seriesId: _series,
          seriesOrder: i,
          tmdbId: i + 1000,
          tmdbMediaType: TmdbMediaType.tv,
          matchedSeason: 1,
          metadataLocked: i.isEven,
          posterRef: backup
              ? null
              : LocalCustomArtworkRef(localPath: 'photos/$i.jpg'),
          updatedAtMs: time,
        ),
      );
      for (int j = 1; j <= 12; j++) {
        final episode = EpisodeId('w$i-e$j');
        lib.episodes.upsertInTx(
          tx,
          EpisodeRecord(
            id: episode,
            workId: work,
            seasonNumber: 1,
            episodeNumber: j,
            title: '章节$j',
            updatedAtMs: time,
            deletedAtMs: j == 12 ? time : null,
          ),
        );
        final name = 'w$i-e$j';
        lib.mediaVariants.upsertInTx(
          tx,
          MediaVariantRecord(
            id: VariantId(name),
            workId: work,
            episodeId: episode,
            sourceId: src,
            relativePath: '作品$i/$name.mkv',
            fileName: '$name.mkv',
            fileSize: backup ? 1234 : 5678,
            externalSubtitles: ['$name.ass', '$name.srt'],
            workLocked: i.isOdd,
            mappingLocked: j.isOdd,
            scopeLocked: j.isEven,
            updatedAtMs: time,
            deletedAtMs: j == 12 ? time : null,
          ),
        );
      }
    }
  });
  db.userState.playbackRecords.upsert(
    PlaybackRecordEntity(
      id: 'history',
      workId: const WorkId.trusted('w0'),
      episodeId: const EpisodeId.trusted('w0-e1'),
      variantId: const VariantId.trusted('w0-e1'),
      playedAtMs: time,
      positionSeconds: backup ? 44 : 72,
    ),
  );
}

String _digest(LibraryDatabase db) {
  final rows = [
    for (final table in [
      'media_sources',
      'series_groups',
      'works',
      'episodes',
      'media_variants',
      'ignored_folders',
    ])
      db.engine.select('SELECT * FROM $table ORDER BY id').rows,
  ];
  return sha256.convert(utf8.encode(jsonEncode(rows))).toString();
}

void main() {
  test('规范摘要递归排序字符串键并保留混合键同名时的最终值', () {
    final payload = <String, Object?>{
      '音': [
        null,
        '雪🎵',
        <Object?, Object?>{1: '旧', '1': '新', null: false},
      ],
      'a': <String, Object?>{'y': 2.5, 'x': true},
    };
    const canonical =
        '{"a":{"x":true,"y":2.5},"音":[null,"雪🎵",{"1":"新","null":false}]}';
    expect(SyncSanitizer.canonicalJsonEncode(payload), canonical);
    expect(
      SyncSanitizer.computeMapSha256(payload),
      sha256.convert(utf8.encode(canonical)).toString(),
    );
    expect(
      SyncSanitizer.computeSliceDataSha256(
        sliceId: 'id',
        schemaVersion: 2,
        data: payload,
      ),
      sha256
          .convert(
            utf8.encode('{"data":$canonical,"schemaVersion":2,"sliceId":"id"}'),
          )
          .toString(),
    );
  });

  test('相邻行按各自字段排序，跨块字符、不同键名和重复引用均保留', () {
    final title = '字' * 340 + '🎧\u0000\n"\\\ud800';
    final row = <String, Object?>{'z': title, 'a': -0.0};
    final payload = <String, Object?>{
      'rows': [
        row,
        {'z': null, 'a': 1.5},
        {'z': '异名', 'b': false},
        {'b': true, 'z': 42},
        {
          'z': '新增',
          'b': [3, 2, 1],
          'a': null,
        },
        row,
      ],
    };
    final expected = jsonEncode({
      'rows': [
        {'a': -0.0, 'z': title},
        {'a': 1.5, 'z': null},
        {'b': false, 'z': '异名'},
        {'b': true, 'z': 42},
        {
          'a': null,
          'b': [3, 2, 1],
          'z': '新增',
        },
        {'a': -0.0, 'z': title},
      ],
    });
    expect(SyncSanitizer.canonicalJsonEncode(payload), expected);
    final digest = sha256.convert(utf8.encode(expected)).toString();
    expect(SyncSanitizer.computeMapSha256(payload), digest);
    expect(
      SyncSanitizer.computeMapSha256(
        jsonDecode(expected) as Map<String, Object?>,
      ),
      digest,
    );
    expect(row.keys, ['z', 'a']);
    row['a'] = 1;
    expect(SyncSanitizer.computeMapSha256(payload), isNot(digest));
  });

  test('同名字符串身份键按旧版规则保留最后一值，非法数字仍拒绝编码', () {
    final row = Map<String, Object?>.identity()
      ..[String.fromCharCodes([97, 98])] = '旧'
      ..[String.fromCharCodes([97, 98])] = '新';
    final payload = <String, Object?>{
      'rows': [row, row],
    };
    const expected = '{"rows":[{"ab":"新"},{"ab":"新"}]}';
    expect(SyncSanitizer.canonicalJsonEncode(payload), expected);
    expect(
      SyncSanitizer.computeMapSha256(payload),
      sha256.convert(utf8.encode(expected)).toString(),
    );
    for (final value in [
      double.nan,
      double.infinity,
      double.negativeInfinity,
    ]) {
      expect(
        () => SyncSanitizer.computeMapSha256({
          'rows': [
            {'a': value},
          ],
        }),
        throwsA(isA<JsonUnsupportedObjectError>()),
      );
    }
  });

  test('明文及压缩备份仅跳过开头的字节序标记，字段内的标记保留', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    _seed(db, count: 2, backup: true);
    final service = _service(db);
    final bytes = await service.exportArchiveBytes(
      sliceIds: _catalog,
      compressGzip: false,
    );
    final json = jsonDecode(utf8.decode(bytes)) as Map<String, Object?>;
    json['deviceName'] = '\ufeff主机🎧';
    final content = utf8.encode('\ufeff${jsonEncode(json)}');
    for (final data in [content, Uint8List.fromList(gzip.encode(content))]) {
      final parsed = await service.decodeAndVerifyArchiveBytes(data);
      expect(parsed.toJson(), json);
      await service.previewRestore(data, mode: KonataRestoreMode.smartMerge);
    }
  });

  test('校验和预览先识别损坏压缩流，再区分无效编码和无效 JSON，不改变媒体库', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    _seed(db, count: 2);
    final service = _service(db);
    final digest = _digest(db.library);
    final invalid = Uint8List.fromList([0x7b, 0x21, 0xc3, 0x28]);
    final json = utf8.encode('{"字段":true,}');
    final corrupt = Uint8List.fromList(gzip.encode(invalid));
    corrupt[corrupt.length - 8] ^= 1;
    for (final (data, message) in [
      (Uint8List(0), '备份文件为空'),
      (invalid, '备份文件编码不是有效的 UTF-8 文本'),
      (Uint8List.fromList(gzip.encode(invalid)), '备份文件编码不是有效的 UTF-8 文本'),
      (json, '备份文件不是有效的 JSON 格式'),
      (Uint8List.fromList(gzip.encode(json)), '备份文件不是有效的 JSON 格式'),
      (corrupt, '备份压缩数据已损坏，无法解压'),
    ]) {
      final rejected = throwsA(
        isA<FormatException>().having((e) => e.message, '错误说明', message),
      );
      await expectLater(service.decodeAndVerifyArchiveBytes(data), rejected);
      await expectLater(service.previewRestore(data, mode: _mode), rejected);
      expect(_digest(db.library), digest);
    }
  });

  test('目录明文及压缩导出保持原始 JSON 字节，分别可校验还原', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    _seed(db, count: 8, backup: true);
    final service = _service(db);
    final plain = await service.exportArchiveBytes(
      sliceIds: _catalog,
      compressGzip: false,
    );
    final compressed = await service.exportArchiveBytes(sliceIds: _catalog);
    final archive = await service.decodeAndVerifyArchiveBytes(plain);
    final expected = utf8.encode(jsonEncode(archive.toJson()));
    expect(plain, orderedEquals(expected));
    expect(compressed, orderedEquals(gzip.encode(expected)));
    final restored = await service.decodeAndVerifyArchiveBytes(compressed);
    expect(restored.toJson(), archive.toJson());
  });

  test('预览后原地篡改同一份明文归档仍拒绝恢复，本机坏字幕也在写入前拒绝', () async {
    final local = KonataDatabaseBundle.openInMemory();
    final backup = KonataDatabaseBundle.openInMemory();
    addTearDown(local.close);
    addTearDown(backup.close);
    _seed(local, count: 2);
    _seed(backup, count: 1, backup: true);
    final service = _service(local);
    final bytes = await _service(
      backup,
    ).exportArchiveBytes(sliceIds: _catalog, compressGzip: false);
    final digest = _digest(local.library);
    await service.previewRestore(bytes, mode: _mode);
    final original = utf8.decode(bytes);
    final changed = original.replaceFirst('备份作品0', '备份作品9');
    expect(changed, isNot(original));
    bytes.setAll(0, utf8.encode(changed));
    await expectLater(
      service.restoreFromArchiveBytes(bytes, mode: _mode),
      throwsA(
        isA<FormatException>().having(
          (e) => e.message,
          '校验',
          contains('SHA-256'),
        ),
      ),
    );
    expect(_digest(local.library), digest);
    bytes.setAll(0, utf8.encode(original));
    local.library.engine.execute(
      "UPDATE media_variants SET external_subtitles_json = '[' WHERE id = 'w0-e1'",
    );
    final damaged = _digest(local.library);
    await expectLater(
      service.restoreFromArchiveBytes(bytes, mode: _mode),
      throwsFormatException,
    );
    expect(_digest(local.library), damaged);
    expect(
      local.userState.syncMeta.get(SyncDeviceStore.metaKeyLocalBackupLastAtMs),
      isNull,
    );
  });

  test('磁盘库覆盖还原从压缩归档到双库提交，校验预览、关系、墓碑和未选历史', () async {
    final backup = KonataDatabaseBundle.openInMemory();
    addTearDown(backup.close);
    _seed(backup, count: 50, backup: true);
    final bytes = await _service(backup).exportArchiveBytes();
    final base = Directory('.dart_tool/restore_perf').absolute
      ..createSync(recursive: true);
    final verify = <int>[], preview = <int>[], restore = <int>[];
    // 六张表按主键排序后对原始行做摘要，覆盖仅在本机保留的字段。
    const expected =
        'cba6b30fc035c215ffb1969f7de0ab47216535dc723aababe9f3d8faeb232d7c';
    for (var i = 0; i <= 5; i++) {
      final root = base.createTempSync('fixture_');
      final paths = PortableStorageRootService(overrideRootPath: root.path);
      var db = await KonataDatabaseBundle.openFromStorageRoot(paths);
      try {
        _seed(db, count: 100);
        final service = _service(db);
        final current = _digest(db.library);
        final timer = Stopwatch()..start();
        final archive = await service.decodeAndVerifyArchiveBytes(bytes);
        timer.stop();
        if (i > 0) verify.add(timer.elapsedMicroseconds);
        expect(archive.slices.keys, contains(LibraryCatalogSyncSlice.id));
        timer
          ..reset()
          ..start();
        final report = await service.previewRestore(
          bytes,
          mode: _mode,
          sliceIds: _catalog,
        );
        timer.stop();
        if (i > 0) preview.add(timer.elapsedMicroseconds);
        // 同址媒体源、系列和忽略目录保留标识，每部含十一组有效分集与文件。
        const activeRows = 50 * (1 + 11 * 2);
        expect(report.totalInserts, 0);
        expect(report.totalUpdates, activeRows + 3);
        expect(report.totalDeletes, activeRows);
        expect(_digest(db.library), current);
        timer
          ..reset()
          ..start();
        final outcome = await service.restoreFromArchiveBytes(
          bytes,
          mode: _mode,
          selectedSliceIds: _catalog,
        );
        timer.stop();
        if (i > 0) restore.add(timer.elapsedMicroseconds);
        expect(outcome.updatedSliceIds, _catalog);
        expect(outcome.sliceOutcomes.single.insertCount, report.totalInserts);
        expect(outcome.totalUpdates, report.totalUpdates);
        expect(outcome.totalDeletes, report.totalDeletes);
        await db.close();
        db = await KonataDatabaseBundle.openFromStorageRoot(paths);
        final lib = db.library;
        final digest = _digest(lib);
        expect(digest, expected);
        expect(lib.works.listAll(), hasLength(50));
        expect(
          lib.works.findById(const WorkId.trusted('w0'))!.posterRef,
          isNull,
        );
        final archived = lib.works.findById(
          const WorkId.trusted('w50'),
          includeDeleted: true,
        )!;
        expect(archived.deletedAtMs, 3000);
        expect(archived.posterRef, isA<LocalCustomArtworkRef>());
        expect(archived.metadataLocked, isTrue);
        expect(lib.mediaSources.listAll().single.id, _local);
        expect(lib.ignoredFolders.listAll().single.id, 'local::ignore');
        final v = lib.mediaVariants.findById(const VariantId.trusted('w1-e1'))!;
        expect(v.sourceId, _local);
        expect(v.fileSize, 1234);
        expect(v.externalSubtitles, ['w1-e1.ass', 'w1-e1.srt']);
        expect(v.workLocked && v.mappingLocked, isTrue);
        expect(
          lib.episodes
              .findById(
                const EpisodeId.trusted('w51-e12'),
                includeDeleted: true,
              )!
              .deletedAtMs,
          1000,
        );
        expect(
          db.userState.playbackRecords
              .listAllWithTombstones()
              .single
              .positionSeconds,
          72,
        );
        expect(
          db.userState.syncMeta
              .get(SyncDeviceStore.metaKeyLocalBackupLastAtMs)
              ?.value,
          '3000',
        );
      } finally {
        await db.close();
        root.deleteSync(recursive: true);
      }
    }
    stdout.writeln('恢复后六表摘要 $expected');
    stdout.writeln('归档解压与完整性校验耗时（微秒）$verify');
    stdout.writeln('目录覆盖预览耗时（微秒）$preview');
    stdout.writeln('目录覆盖恢复含双库提交耗时（微秒）$restore');
  });

  test('覆盖时保留旧墓碑、已删除作品下的分集、原始版本字段和跨批次同址映射', () async {
    final local = KonataDatabaseBundle.openInMemory();
    final backup = KonataDatabaseBundle.openInMemory();
    addTearDown(local.close);
    addTearDown(backup.close);
    _seed(local, count: 1);
    _seed(backup, count: 0, backup: true);
    final lib = local.library;
    const id = WorkId.trusted('w0');
    lib.works.upsert(
      const WorkRecord(
        id: id,
        title: '已有墓碑',
        deletedAtMs: 501,
        updatedAtMs: 501,
      ),
    );
    const json = '[ "保留.ass", 7 ]';
    lib.engine.execute(
      "UPDATE media_variants SET external_subtitles_json = ?, mapping_locked = 2, asset_kind = ? WHERE id = ?",
      [json, 'future', 'w0-e1'],
    );
    for (final target in [local, backup]) {
      final source = target == local ? _local : _remote;
      target.library.engine.runTransaction((tx) {
        for (int i = 0; i < (target == local ? 1003 : 501); i++) {
          target.library.ignoredFolders.upsertInTx(
            tx,
            IgnoredFolderRecord(
              id: '${source.value}::dir$i',
              sourceId: source,
              relativePath: 'dir$i',
              updatedAtMs: target == local ? 1000 : 2000,
              deletedAtMs: target == backup && i == 500 ? 2000 : null,
            ),
          );
        }
      });
    }
    final bytes = await _service(backup).exportArchiveBytes(sliceIds: _catalog);
    await _service(local).restoreFromArchiveBytes(bytes, mode: _mode);
    expect(lib.works.findById(id, includeDeleted: true)!.deletedAtMs, 501);
    expect(
      lib.episodes.findById(const EpisodeId.trusted('w0-e1'))!.updatedAtMs,
      1000,
    );
    final raw = lib.engine
        .select("SELECT * FROM media_variants WHERE id='w0-e1'")
        .single;
    expect(raw['deleted_at_ms'], 3000);
    expect(raw['updated_at_ms'], 3000);
    expect(raw['source_device_id'], _local.value);
    expect(raw['external_subtitles_json'], json);
    expect(raw['asset_kind'], 'future');
    expect(raw['mapping_locked'], 2);
    final restored = lib.mediaVariants.findById(
      const VariantId.trusted('w0-e1'),
      includeDeleted: true,
    )!;
    expect(restored.externalSubtitles, ['保留.ass']);
    expect(restored.mappingLocked, isTrue);
    expect(restored.assetKind, AssetKind.video);
    final folders = {
      for (final f in lib.ignoredFolders.listAll(includeDeleted: true))
        f.id: f.deletedAtMs,
    };
    expect(folders, hasLength(1004));
    expect(folders['local::dir500'], 2000);
    for (int i = 0; i < 1003; i++) {
      if (i == 500) continue;
      expect(folders['local::dir$i'], i < 500 ? null : 3000, reason: '目录$i');
    }
  });

  test('清理后写入变体失败，两库都回滚，不登记恢复成功或发出变更通知', () async {
    final local = KonataDatabaseBundle.openInMemory();
    final backup = KonataDatabaseBundle.openInMemory();
    final bus = InMemoryDomainEventBus();
    addTearDown(local.close);
    addTearDown(backup.close);
    addTearDown(bus.dispose);
    _seed(local, count: 3);
    _seed(backup, count: 2, backup: true);
    final bytes = await _service(backup).exportArchiveBytes(sliceIds: _catalog);
    final lib = local.library;
    final original = _digest(lib);
    final events = <Object>[];
    for (final stream in [
      lib.engine.changeBus.stream,
      local.userState.engine.changeBus.stream,
      bus.stream,
    ]) {
      final sub = stream.listen(events.add);
      addTearDown(sub.cancel);
    }
    lib.engine.execute(
      "CREATE TRIGGER reject_item BEFORE INSERT ON media_variants "
      "WHEN NEW.id='w1-e5' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END;",
    );
    await expectLater(
      _service(local, events: bus).restoreFromArchiveBytes(bytes, mode: _mode),
      throwsA(
        predicate<Object>((e) => e.toString().contains('fixture failure')),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(events, isEmpty);
    expect(_digest(lib), original);
    expect(
      local.userState.syncMeta.get(SyncDeviceStore.metaKeyLocalBackupLastAtMs),
      isNull,
    );
    expect(
      local.userState.syncMeta.get(
        SyncDeviceStore.metaKeyLocalBackupLastSummary,
      ),
      isNull,
    );
    expect(
      local.userState.playbackRecords
          .listAllWithTombstones()
          .single
          .positionSeconds,
      72,
    );
  });
}
