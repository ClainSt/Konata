import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 模拟外部业务模块动态挂载的“歌词人工修正”同步切片。
final class _FakeLyricOverridesSlice
    implements SyncSliceContributor<List<Map<String, Object?>>> {
  _FakeLyricOverridesSlice({this.throwOnApply = false});

  final bool throwOnApply;
  final Map<String, Map<String, Object?>> records =
      <String, Map<String, Object?>>{};

  @override
  String get sliceId => 'lyric_overrides_slice';

  @override
  String get displayName => '歌词人工修正';

  @override
  int get schemaVersion => 1;

  @override
  Future<SyncSlicePayload> exportSlice({required String localDeviceId}) async {
    final items = records.values.toList(growable: false)
      ..sort(
        (a, b) => a['trackKey'].toString().compareTo(b['trackKey'].toString()),
      );
    return SyncSlicePayload(
      sliceId: sliceId,
      schemaVersion: schemaVersion,
      exportedAtMs: 1700000000000,
      sourceDeviceId: localDeviceId,
      data: <String, Object?>{'items': items},
    );
  }

  @override
  SyncMergePlan<List<Map<String, Object?>>> planMerge({
    required SyncSlicePayload local,
    required SyncSlicePayload remote,
  }) {
    final localItems = _coerceItems(local.data['items']);
    final remoteItems = _coerceItems(remote.data['items']);
    final localByKey = <String, Map<String, Object?>>{
      for (final item in localItems) item['trackKey'].toString(): item,
    };
    final toApply = <Map<String, Object?>>[];
    var inserts = 0;
    var updates = 0;
    var skipped = 0;

    for (final remoteItem in remoteItems) {
      final key = remoteItem['trackKey'].toString();
      final localItem = localByKey[key];
      if (localItem == null) {
        inserts++;
        toApply.add(remoteItem);
        continue;
      }
      final remoteTs = (remoteItem['updatedAtMs'] as num?)?.toInt() ?? 0;
      final localTs = (localItem['updatedAtMs'] as num?)?.toInt() ?? 0;
      if (remoteTs > localTs) {
        updates++;
        toApply.add(remoteItem);
      } else {
        skipped++;
      }
    }

    return SyncMergePlan<List<Map<String, Object?>>>(
      sliceId: sliceId,
      insertCount: inserts,
      updateCount: updates,
      deleteCount: 0,
      skippedCount: skipped,
      planData: List<Map<String, Object?>>.unmodifiable(toApply),
      summaryLines: <String>['歌词修正：新增 $inserts 项，更新 $updates 项'],
    );
  }

  @override
  SyncApplyCompletion applyMergePlan(
    SyncTransactionContext tx,
    SyncMergePlan<List<Map<String, Object?>>> plan,
  ) {
    if (throwOnApply) {
      final handle = tx.rawHandleFor('user_state')! as SqliteTransaction;
      handle.execute(
        "INSERT INTO lyric_user_overrides(override_key) VALUES ('audit-first')",
      );
      // 模拟扩展切片已写入一条后第二条违反唯一约束。
      handle.execute(
        "INSERT INTO lyric_user_overrides(override_key) VALUES ('audit-first')",
      );
    }
    for (final item in plan.planData) {
      records[item['trackKey'].toString()] = Map<String, Object?>.of(item);
    }
    return SyncApplyCompletion.completed;
  }

  static List<Map<String, Object?>> _coerceItems(Object? raw) {
    if (raw is! List) return const <Map<String, Object?>>[];
    return <Map<String, Object?>>[
      for (final item in raw)
        if (item is Map) SyncSanitizer.coerceStringKeyMap(item),
    ];
  }
}

void main() {
  group('PrefsSyncSlice 白名单过滤、敏感凭据隔离与合并策略', () {
    late KonataDatabaseBundle db;
    late ScopedPrefsStore prefs;
    late PrefsSyncSlice slice;

    setUp(() {
      db = KonataDatabaseBundle.openInMemory();
      prefs = ScopedPrefsStore(db.userState);
      slice = PrefsSyncSlice(
        userStateDb: db.userState,
        scopedPrefs: prefs,
        nowMs: () => 5000,
      );
    });

    tearDown(() async {
      await db.close();
    });

    test('严格剔除 deviceLocal 命名空间、WebDAV 密码及本机绝对路径键值', () async {
      const appearanceSlice = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'appearance',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.portable,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );
      const webDavLocalSlice = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'sync_webdav',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.deviceLocal,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );
      const blockedSecretsSlice = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'secrets',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.portable,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );

      prefs.write(appearanceSlice, <String, Object?>{
        'themeMode': 'dark',
        'cardDensity': 'compact',
        'api_key': 'secret-tmdb-key-should-strip',
        'pat': 'ghp_1234567890',
        'mpv_path': r'C:\Tools\mpv\mpv.exe',
        'custom_cover_path': '/Users/alice/Pictures/cover.jpg',
        'extra_url': 'https://alice:hunter2@dav.example.com/dav',
      }, sourceDeviceId: 'dev-a');

      prefs.write(webDavLocalSlice, <String, Object?>{
        'baseUrl': 'https://dav.example.com',
        'password': 'top-secret-password',
      }, sourceDeviceId: 'dev-a');

      prefs.write(blockedSecretsSlice, <String, Object?>{
        'token': 'should-never-export',
      }, sourceDeviceId: 'dev-a');

      final exported = await slice.exportSlice(localDeviceId: 'dev-a');
      final encoded = jsonEncode(exported.toJson());

      expect(encoded, contains('themeMode'));
      expect(encoded, contains('compact'));
      expect(encoded, isNot(contains('secret-tmdb-key-should-strip')));
      expect(encoded, isNot(contains('ghp_1234567890')));
      expect(encoded, isNot(contains(r'mpv.exe')));
      expect(encoded, isNot(contains('/Users/alice/Pictures/cover.jpg')));
      expect(encoded, isNot(contains('hunter2')));
      expect(encoded, isNot(contains('sync_webdav')));
      expect(encoded, isNot(contains('top-secret-password')));
      expect(encoded, isNot(contains('should-never-export')));
    });

    test('按 LWW 合并可同步命名空间并绝不覆写本机 deviceLocal 配置', () async {
      const localOnlyNs = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'feature_detail.display',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.deviceLocal,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );
      const portableNs = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'appearance',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.portable,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );

      prefs.write(localOnlyNs, <String, Object?>{'showBitrate': false});
      prefs.write(portableNs, <String, Object?>{'themeMode': 'light'});

      final localPayload = await slice.exportSlice(localDeviceId: 'dev-local');
      const remotePayload = SyncSlicePayload(
        sliceId: PrefsSyncSlice.id,
        schemaVersion: 1,
        exportedAtMs: 9999999999999,
        sourceDeviceId: 'dev-remote',
        data: <String, Object?>{
          'entries': <Map<String, Object?>>[
            <String, Object?>{
              'namespace': 'feature_detail.display',
              'schemaVersion': 1,
              'payload': <String, Object?>{'showBitrate': true},
              'updatedAtMs': 9999999999999,
              'sourceDeviceId': 'dev-remote',
            },
            <String, Object?>{
              'namespace': 'appearance',
              'schemaVersion': 1,
              'payload': <String, Object?>{
                'themeMode': 'dark',
                'password': 'leaked',
              },
              'updatedAtMs': 9999999999999,
              'sourceDeviceId': 'dev-remote',
            },
          ],
        },
      );

      final plan = slice.planMerge(local: localPayload, remote: remotePayload);
      db.userState.engine.runTransaction((tx) {
        slice.applyMergePlan(
          DatabaseBundleSyncTransactionContext(
            localDeviceId: 'dev-local',
            appliedAtMs: 6000,
            userStateTx: tx,
          ),
          plan,
        );
      });

      expect(prefs.read(portableNs)['themeMode'], 'dark');
      expect(prefs.read(portableNs).containsKey('password'), isFalse);
      expect(prefs.read(localOnlyNs)['showBitrate'], isFalse);
    });
  });

  test('旧版偏好归档可智能合并和覆盖还原，覆盖后旧值不会重新出现', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final prefs = ScopedPrefsStore(db.userState);
    const detail = TypedPrefsSlice<Map<String, Object?>>(
      namespace: 'feature_detail.display',
      schemaVersion: 1,
      syncPolicy: SyncPolicy.portable,
      mergeByField: true,
      defaultValue: {},
      encode: _identityEncode,
      decode: _identityDecode,
    );
    prefs.write(detail, {
      'showCdTab': false,
      'showScanTab': false,
    }, updatedAtMs: 100);
    final service = KonataBackupService(
      databases: db,
      scopedPrefs: prefs,
      deviceStore: SyncDeviceStore(db.userState.syncMeta),
    );
    final slice = PrefsSyncSlice(userStateDb: db.userState, scopedPrefs: prefs);
    final previous = await slice.exportSlice(localDeviceId: 'device-a');
    final archive = KonataBackupArchive.create(
      exportedAtMs: 200,
      deviceId: 'legacy',
      deviceName: '旧设备',
      platform: 'windows',
      appVersion: 'legacy',
      slicePayloads: [
        const SyncSlicePayload(
          sliceId: PrefsSyncSlice.id,
          schemaVersion: 1,
          exportedAtMs: 200,
          sourceDeviceId: 'legacy',
          data: {
            'entries': [
              {
                'namespace': 'feature_detail.display',
                'schemaVersion': 1,
                'payload': {'showCdTab': true, 'showOverview': false},
                'updatedAtMs': 200,
                'sourceDeviceId': 'legacy',
              },
            ],
          },
        ),
      ],
    );
    final bytes = Uint8List.fromList(utf8.encode(jsonEncode(archive.toJson())));
    await service.restoreFromArchiveBytes(
      bytes,
      mode: KonataRestoreMode.smartMerge,
    );
    expect(prefs.read(detail), {
      'showCdTab': false,
      'showScanTab': false,
      'showOverview': false,
    });
    await service.restoreFromArchiveBytes(
      bytes,
      mode: KonataRestoreMode.overwrite,
    );
    expect(prefs.read(detail), {'showCdTab': true, 'showOverview': false});
    final current = await slice.exportSlice(localDeviceId: 'device-a');
    expect(
      slice.planMerge(local: current, remote: previous).hasChanges,
      isFalse,
    );
  });

  test('偏好合并规划后发生的本机编辑在事务中保留', () async {
    final db = KonataDatabaseBundle.openInMemory();
    final peer = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    addTearDown(peer.close);
    final prefs = ScopedPrefsStore(db.userState);
    final peerPrefs = ScopedPrefsStore(peer.userState);
    final localSlice = PrefsSyncSlice(
      userStateDb: db.userState,
      scopedPrefs: prefs,
    );
    final peerSlice = PrefsSyncSlice(
      userStateDb: peer.userState,
      scopedPrefs: peerPrefs,
    );
    const detail = TypedPrefsSlice<Map<String, Object?>>(
      namespace: 'feature_detail.display',
      schemaVersion: 1,
      syncPolicy: SyncPolicy.portable,
      mergeByField: true,
      defaultValue: {},
      encode: _identityEncode,
      decode: _identityDecode,
    );
    prefs.write(detail, {'showCdTab': true}, updatedAtMs: 100);
    peerPrefs.write(detail, {'showScanTab': false}, updatedAtMs: 200);
    final plan = localSlice.planMerge(
      local: await localSlice.exportSlice(localDeviceId: 'device-a'),
      remote: await peerSlice.exportSlice(localDeviceId: 'device-b'),
    );
    prefs.write(detail, {'showCdTab': false}, updatedAtMs: 300);
    db.userState.engine.runTransaction((tx) {
      localSlice.applyMergePlan(
        DatabaseBundleSyncTransactionContext(
          localDeviceId: 'device-a',
          appliedAtMs: 400,
          userStateTx: tx,
        ),
        plan,
      );
    });
    expect(prefs.read(detail), {'showCdTab': false, 'showScanTab': false});
  });

  group('PlaybackHistorySyncSlice 跨源聚类、完播态与墓碑规则', () {
    late KonataDatabaseBundle dbA;
    late KonataDatabaseBundle dbB;
    late PlaybackHistorySyncSlice sliceA;
    late PlaybackHistorySyncSlice sliceB;

    setUp(() {
      dbA = KonataDatabaseBundle.openInMemory();
      dbB = KonataDatabaseBundle.openInMemory();
      sliceA = PlaybackHistorySyncSlice(databases: dbA, nowMs: () => 5000);
      sliceB = PlaybackHistorySyncSlice(databases: dbB, nowMs: () => 5000);
    });

    tearDown(() async {
      await dbA.close();
      await dbB.close();
    });

    test('跨数据源等价作品合流保留完播态、最大观看进度并遵守软删除墓碑裁决', () async {
      // 设备 A 以 TMDB 主体保存第 1 集（已完播）与第 2 集（观看 90 秒后软删除）。
      final srcA = SourceId('src-a');
      final workA = WorkId('work-a');
      final epA1 = EpisodeId('ep-a-1');
      final epA2 = EpisodeId('ep-a-2');
      final varA1 = VariantId('var-a-1');
      final varA2 = VariantId('var-a-2');

      dbA.library.mediaSources.upsert(
        MediaSourceRecord(
          id: srcA,
          kind: MediaSourceKind.local,
          label: '本地 A',
          location: r'D:\AnimeA',
        ),
      );
      dbA.library.works.upsert(
        WorkRecord(
          id: workA,
          tmdbId: 95479,
          tmdbMediaType: TmdbMediaType.tv,
          bangumiId: 425998,
          matchedSeason: 1,
          title: '葬送的芙莉莲',
          updatedAtMs: 1000,
        ),
      );
      dbA.library.episodes.upsert(
        EpisodeRecord(
          id: epA1,
          workId: workA,
          seasonNumber: 1,
          episodeNumber: 1,
          title: '冒险的终结',
        ),
      );
      dbA.library.episodes.upsert(
        EpisodeRecord(
          id: epA2,
          workId: workA,
          seasonNumber: 1,
          episodeNumber: 2,
          title: '倒也不必是魔法',
        ),
      );
      dbA.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: '${workA.value}::${epA1.value}',
          canonicalKey: 'tmdb:tv:95479:s1::s1::e1',
          workId: workA,
          episodeId: epA1,
          variantId: varA1,
          seasonNumber: 1,
          episodeNumber: 1,
          episodeTitle: '冒险的终结',
          sourceKind: MediaSourceKind.local,
          playedAtMs: 1500,
          positionSeconds: 1380,
          durationSeconds: 1440,
          isCompleted: true,
          updatedAtMs: 1500,
          sourceDeviceId: 'dev-a',
        ),
      );
      dbA.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: '${workA.value}::${epA2.value}',
          canonicalKey: 'tmdb:tv:95479:s1::s1::e2',
          workId: workA,
          episodeId: epA2,
          variantId: varA2,
          seasonNumber: 1,
          episodeNumber: 2,
          episodeTitle: '倒也不必是魔法',
          sourceKind: MediaSourceKind.local,
          playedAtMs: 1600,
          positionSeconds: 90,
          durationSeconds: 1440,
          isCompleted: false,
          updatedAtMs: 1600,
          sourceDeviceId: 'dev-a',
        ),
      );
      dbA.userState.playbackRecords.softDelete(
        '${workA.value}::${epA2.value}',
        deletedAtMs: 3000,
        sourceDeviceId: 'dev-a',
      );

      // 设备 B 同作品通过 Bangumi 身份存储第 1 集（更新时间戳但未完播且进度较小）与第 2 集旧进度。
      final workB = WorkId('work-b');
      final epB1 = EpisodeId('ep-b-1');
      final epB2 = EpisodeId('ep-b-2');
      final varB1 = VariantId('var-b-1');
      final varB2 = VariantId('var-b-2');

      dbB.library.works.upsert(
        WorkRecord(
          id: workB,
          bangumiId: 425998,
          title: '葬送のフリーレン',
          updatedAtMs: 2000,
        ),
      );
      dbB.library.episodes.upsert(
        EpisodeRecord(
          id: epB1,
          workId: workB,
          seasonNumber: 1,
          episodeNumber: 1,
          title: '冒险的终结',
        ),
      );
      dbB.library.episodes.upsert(
        EpisodeRecord(
          id: epB2,
          workId: workB,
          seasonNumber: 1,
          episodeNumber: 2,
          title: '倒也不必是魔法',
        ),
      );
      dbB.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: '${workB.value}::${epB1.value}',
          canonicalKey: 'bgm:425998::s1::e1',
          workId: workB,
          episodeId: epB1,
          variantId: varB1,
          seasonNumber: 1,
          episodeNumber: 1,
          episodeTitle: '冒险的终结',
          sourceKind: MediaSourceKind.webdav,
          playedAtMs: 2800,
          positionSeconds: 320,
          durationSeconds: 1440,
          isCompleted: false,
          updatedAtMs: 2800,
          sourceDeviceId: 'dev-b',
        ),
      );
      dbB.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: '${workB.value}::${epB2.value}',
          canonicalKey: 'bgm:425998::s1::e2',
          workId: workB,
          episodeId: epB2,
          variantId: varB2,
          seasonNumber: 1,
          episodeNumber: 2,
          episodeTitle: '倒也不必是魔法',
          sourceKind: MediaSourceKind.webdav,
          playedAtMs: 2000,
          positionSeconds: 200,
          durationSeconds: 1440,
          isCompleted: false,
          updatedAtMs: 2000,
          sourceDeviceId: 'dev-b',
        ),
      );

      final remoteA = await sliceA.exportSlice(localDeviceId: 'dev-a');
      final localB = await sliceB.exportSlice(localDeviceId: 'dev-b');
      final plan = sliceB.planMerge(local: localB, remote: remoteA);

      dbB.userState.engine.runTransaction((tx) {
        sliceB.applyMergePlan(
          DatabaseBundleSyncTransactionContext(
            localDeviceId: 'dev-b',
            appliedAtMs: 5000,
            userStateTx: tx,
          ),
          plan,
        );
      });

      final activeB = dbB.userState.playbackRecords
          .listAllWithTombstones()
          .where((r) => !r.isDeleted)
          .toList();
      expect(activeB, hasLength(1));
      expect(activeB.single.episodeId, epB1);
      expect(activeB.single.isCompleted, isTrue);
      expect(activeB.single.positionSeconds, 1380);

      final allWithTombstonesB = dbB.userState.playbackRecords
          .listAllWithTombstones();
      final deletedEp2 = allWithTombstonesB.firstWhere(
        (r) => r.episodeId == epB2,
      );
      expect(deletedEp2.deletedAtMs, 3000);
    });
  });

  test('同步目录仅移除首尾斜杠和外围空白，保留路径内部内容', () {
    for (final (raw, expected) in [
      ('', ''),
      ('   ', ''),
      (r'///\\/', ''),
      (' \t//动画/第 1 季\\特典///\n', '动画/第 1 季/特典'),
      (r'\\A\\B///C\', 'A//B///C'),
      ('/ 保留空白 /', ' 保留空白 '),
      ('\u3000／目录／\u3000', '／目录／'),
      (' //🎬/01.mkv// ', '🎬/01.mkv'),
      ('单个文件.mkv', '单个文件.mkv'),
    ]) {
      expect(SyncSanitizer.normalizeRelativePath(raw), expected, reason: raw);
    }
  });

  group('LibraryCatalogSyncSlice 媒体库完整同步与 ArtworkRef 安全铁律', () {
    late KonataDatabaseBundle dbA;
    late KonataDatabaseBundle dbB;
    late LibraryCatalogSyncSlice sliceA;
    late LibraryCatalogSyncSlice sliceB;

    setUp(() {
      dbA = KonataDatabaseBundle.openInMemory();
      dbB = KonataDatabaseBundle.openInMemory();
      sliceA = LibraryCatalogSyncSlice(
        libraryDb: dbA.library,
        nowMs: () => 5000,
      );
      sliceB = LibraryCatalogSyncSlice(
        libraryDb: dbB.library,
        nowMs: () => 5000,
      );
    });

    tearDown(() async {
      await dbA.close();
      await dbB.close();
    });

    test('先匹配相同分集标识，再对齐已有和本次新建的分集，变体指向最终本机分集', () async {
      const work = WorkId.trusted('work');
      const source = SourceId.trusted('source');
      for (final db in [dbA.library, dbB.library]) {
        db.mediaSources.upsert(
          const MediaSourceRecord(
            id: source,
            kind: MediaSourceKind.local,
            label: '本地',
            location: 'D:/fixture',
          ),
        );
        db.works.upsert(const WorkRecord(id: work, title: '作品'));
      }
      void episode(LibraryDatabase db, String id, int number) {
        db.episodes.upsert(
          EpisodeRecord(
            id: EpisodeId.trusted(id),
            workId: work,
            seasonNumber: 1,
            episodeNumber: number,
          ),
        );
      }

      episode(dbB.library, 'a', 1);
      episode(dbB.library, 'b-local', 2);
      for (final (id, number) in [
        ('a', 1),
        ('b-remote', 2),
        ('c', 3),
        ('d', 3),
      ]) {
        episode(dbA.library, id, number);
        dbA.library.mediaVariants.upsert(
          MediaVariantRecord(
            id: VariantId.trusted('file-$id'),
            workId: work,
            episodeId: EpisodeId.trusted(id),
            sourceId: source,
            relativePath: ' \\正片\\$id.mkv// ',
            fileName: '$id.mkv',
            fileSize: 1,
          ),
        );
      }
      final local = await sliceB.exportSlice(localDeviceId: 'b');
      final remote = await sliceA.exportSlice(localDeviceId: 'a');
      final plan = sliceB.planMerge(local: local, remote: remote);
      expect(plan.planData.episodesToUpsert.map((e) => e.id), ['c']);
      expect(
        {
          for (final v in plan.planData.variantsToUpsert)
            v.relativePath: v.episodeId,
        },
        {
          '正片/a.mkv': 'a',
          '正片/b-remote.mkv': 'b-local',
          '正片/c.mkv': 'c',
          '正片/d.mkv': 'c',
        },
      );
      dbB.library.engine.runTransaction((tx) {
        sliceB.applyMergePlan(
          DatabaseBundleSyncTransactionContext(
            localDeviceId: 'b',
            appliedAtMs: 5000,
            libraryTx: tx,
          ),
          plan,
        );
      });
      final applied = await sliceB.exportSlice(localDeviceId: 'b');
      expect(
        sliceB.planMerge(local: applied, remote: remote).hasChanges,
        isFalse,
      );
    });

    for (final oldWorkLocked in [false, true]) {
      for (final scenario in [
        (time: 3000, unbound: false),
        (time: 2000, unbound: false),
        (time: 3000, unbound: true),
        if (!oldWorkLocked) (time: 1000, unbound: false),
      ]) {
        test('跨设备作品归属及分集必须成对收敛（旧归属锁：$oldWorkLocked，场景：$scenario）', () async {
          const oldWork = WorkId.trusted('old-owner');
          const newWork = WorkId.trusted('new-owner');
          const oldEpisode = EpisodeId.trusted('old-episode');
          const newEpisode = EpisodeId.trusted('new-episode');
          const source = SourceId.trusted('shared-source');
          const variant = VariantId.trusted('same-file');
          for (final db in [dbA.library, dbB.library]) {
            db.mediaSources.upsert(
              const MediaSourceRecord(
                id: source,
                kind: MediaSourceKind.local,
                label: '隔离来源',
                location: 'D:/readonly',
              ),
            );
            db.works.upsert(
              const WorkRecord(id: oldWork, title: '旧作品', updatedAtMs: 1000),
            );
            db.works.upsert(
              const WorkRecord(id: newWork, title: '新作品', updatedAtMs: 1000),
            );
            db.episodes.upsert(
              const EpisodeRecord(
                id: oldEpisode,
                workId: oldWork,
                seasonNumber: 1,
                episodeNumber: 1,
                updatedAtMs: 1000,
              ),
            );
            db.episodes.upsert(
              const EpisodeRecord(
                id: newEpisode,
                workId: newWork,
                seasonNumber: 2,
                episodeNumber: 7,
                updatedAtMs: 1000,
              ),
            );
          }
          dbA.library.mediaVariants.upsert(
            MediaVariantRecord(
              id: variant,
              workId: oldWork,
              episodeId: oldEpisode,
              sourceId: source,
              relativePath: 'A/01.mkv',
              fileName: '01.mkv',
              fileSize: 100,
              mappingLocked: true,
              workLocked: oldWorkLocked,
              updatedAtMs: 2000,
              sourceDeviceId: 'dev-a',
            ),
          );
          dbB.library.mediaVariants.upsert(
            MediaVariantRecord(
              id: variant,
              workId: newWork,
              episodeId: scenario.unbound ? null : newEpisode,
              sourceId: source,
              relativePath: 'A/01.mkv',
              fileName: '01.mkv',
              fileSize: 100,
              mappingLocked: false,
              workLocked: true,
              updatedAtMs: scenario.time,
              sourceDeviceId: 'dev-b',
            ),
          );
          final a = await sliceA.exportSlice(localDeviceId: 'dev-a');
          final b = await sliceB.exportSlice(localDeviceId: 'dev-b');
          final planA = sliceA.planMerge(local: a, remote: b);
          final planB = sliceB.planMerge(local: b, remote: a);
          dbA.library.engine.runTransaction((tx) {
            sliceA.applyMergePlan(
              DatabaseBundleSyncTransactionContext(
                localDeviceId: 'dev-a',
                appliedAtMs: 5000,
                libraryTx: tx,
              ),
              planA,
            );
          });
          dbB.library.engine.runTransaction((tx) {
            sliceB.applyMergePlan(
              DatabaseBundleSyncTransactionContext(
                localDeviceId: 'dev-b',
                appliedAtMs: 5000,
                libraryTx: tx,
              ),
              planB,
            );
          });
          for (final db in [dbA.library, dbB.library]) {
            final merged = db.mediaVariants.findById(variant)!;
            expect(merged.workId, newWork);
            expect(merged.episodeId, scenario.unbound ? null : newEpisode);
            expect(merged.workLocked, isTrue);
            expect(merged.mappingLocked, isFalse);
            expect(merged.updatedAtMs, scenario.time);
            expect(merged.sourceDeviceId, 'dev-b');
            if (merged.episodeId != null) {
              expect(
                db.episodes.findById(merged.episodeId!)?.workId,
                merged.workId,
              );
            }
          }
          final afterA = await sliceA.exportSlice(localDeviceId: 'dev-a');
          final afterB = await sliceB.exportSlice(localDeviceId: 'dev-b');
          expect(
            sliceA.planMerge(local: afterA, remote: afterB).hasChanges,
            isFalse,
          );
          expect(
            sliceB.planMerge(local: afterB, remote: afterA).hasChanges,
            isFalse,
          );
          expect(
            sliceA.planMerge(local: afterA, remote: a).hasChanges,
            isFalse,
          );
          expect(
            sliceB.planMerge(local: afterB, remote: a).hasChanges,
            isFalse,
          );
        });
      }
    }

    for (final scenario in [
      (
        label: '双方人工锁按时间',
        aLocked: true,
        bLocked: true,
        aEp: 'ep-one',
        bEp: 'ep-two',
        bTime: 3000,
        bDevice: 'dev-b',
        winnerB: true,
      ),
      (
        label: '同时间按设备标识',
        aLocked: true,
        bLocked: true,
        aEp: 'ep-one',
        bEp: 'ep-two',
        bTime: 2000,
        bDevice: 'dev-b',
        winnerB: true,
      ),
      (
        label: '同时间同设备按分集槽位',
        aLocked: true,
        bLocked: true,
        aEp: 'ep-one',
        bEp: 'ep-two',
        bTime: 2000,
        bDevice: 'dev-a',
        winnerB: true,
      ),
      (
        label: '较旧人工锁优先',
        aLocked: true,
        bLocked: false,
        aEp: 'ep-one',
        bEp: 'ep-two',
        bTime: 3000,
        bDevice: 'dev-b',
        winnerB: false,
      ),
      (
        label: '较新人工锁明确空绑定',
        aLocked: true,
        bLocked: true,
        aEp: 'ep-one',
        bEp: null,
        bTime: 3000,
        bDevice: 'dev-b',
        winnerB: true,
      ),
      (
        label: '较旧人工空绑定优先',
        aLocked: false,
        bLocked: true,
        aEp: 'ep-one',
        bEp: null,
        bTime: 1000,
        bDevice: 'dev-b',
        winnerB: true,
      ),
      (
        label: '自动映射冲突按时间',
        aLocked: false,
        bLocked: false,
        aEp: 'ep-one',
        bEp: 'ep-two',
        bTime: 3000,
        bDevice: 'dev-b',
        winnerB: true,
      ),
      (
        label: '自动空映射不抹去有效分集',
        aLocked: false,
        bLocked: false,
        aEp: 'ep-one',
        bEp: null,
        bTime: 3000,
        bDevice: 'dev-b',
        winnerB: false,
      ),
      (
        label: '相同映射更新裁决版本',
        aLocked: true,
        bLocked: true,
        aEp: 'ep-one',
        bEp: 'ep-one',
        bTime: 3000,
        bDevice: 'dev-b',
        winnerB: true,
      ),
    ]) {
      test('同作品分集映射双向收敛：${scenario.label}', () async {
        const work = WorkId.trusted('same-owner');
        const source = SourceId.trusted('same-source');
        const variant = VariantId.trusted('same-file');
        for (final db in [dbA.library, dbB.library]) {
          db.mediaSources.upsert(
            const MediaSourceRecord(
              id: source,
              kind: MediaSourceKind.local,
              label: '隔离来源',
              location: 'D:/readonly',
            ),
          );
          db.works.upsert(
            const WorkRecord(id: work, title: '作品', updatedAtMs: 1000),
          );
          for (final (id, number) in [('ep-one', 1), ('ep-two', 2)]) {
            db.episodes.upsert(
              EpisodeRecord(
                id: EpisodeId.trusted(id),
                workId: work,
                seasonNumber: 1,
                episodeNumber: number,
                updatedAtMs: 1000,
              ),
            );
          }
        }
        for (final (db, ep, locked, time, device) in [
          (dbA.library, scenario.aEp, scenario.aLocked, 2000, 'dev-a'),
          (
            dbB.library,
            scenario.bEp,
            scenario.bLocked,
            scenario.bTime,
            scenario.bDevice,
          ),
        ]) {
          db.mediaVariants.upsert(
            MediaVariantRecord(
              id: variant,
              workId: work,
              episodeId: ep == null ? null : EpisodeId.trusted(ep),
              sourceId: source,
              relativePath: 'A/01.mkv',
              fileName: '01.mkv',
              fileSize: 100,
              workLocked: true,
              mappingLocked: locked,
              updatedAtMs: time,
              sourceDeviceId: device,
            ),
          );
        }
        final a = await sliceA.exportSlice(localDeviceId: 'dev-a');
        final b = await sliceB.exportSlice(localDeviceId: 'dev-b');
        final planA = sliceA.planMerge(local: a, remote: b);
        final planB = sliceB.planMerge(local: b, remote: a);
        dbA.library.engine.runTransaction((tx) {
          sliceA.applyMergePlan(
            DatabaseBundleSyncTransactionContext(
              localDeviceId: 'dev-a',
              appliedAtMs: 5000,
              libraryTx: tx,
            ),
            planA,
          );
        });
        dbB.library.engine.runTransaction((tx) {
          sliceB.applyMergePlan(
            DatabaseBundleSyncTransactionContext(
              localDeviceId: 'dev-b',
              appliedAtMs: 5000,
              libraryTx: tx,
            ),
            planB,
          );
        });
        final expectedEpisode = scenario.winnerB ? scenario.bEp : scenario.aEp;
        for (final db in [dbA.library, dbB.library]) {
          final merged = db.mediaVariants.findById(variant)!;
          expect(merged.workId, work);
          expect(merged.episodeId?.value, expectedEpisode);
          expect(merged.workLocked, isTrue);
          expect(
            merged.mappingLocked,
            scenario.winnerB ? scenario.bLocked : scenario.aLocked,
          );
          expect(merged.updatedAtMs, scenario.winnerB ? scenario.bTime : 2000);
          expect(
            merged.sourceDeviceId,
            scenario.winnerB ? scenario.bDevice : 'dev-a',
          );
          expect(merged.relativePath, 'A/01.mkv');
        }
        final afterA = await sliceA.exportSlice(localDeviceId: 'dev-a');
        final afterB = await sliceB.exportSlice(localDeviceId: 'dev-b');
        expect(
          sliceA.planMerge(local: afterA, remote: afterB).hasChanges,
          isFalse,
        );
        expect(
          sliceB.planMerge(local: afterB, remote: afterA).hasChanges,
          isFalse,
        );
        for (final stale in [a, b]) {
          expect(
            sliceA.planMerge(local: afterA, remote: stale).hasChanges,
            isFalse,
          );
          expect(
            sliceB.planMerge(local: afterB, remote: stale).hasChanges,
            isFalse,
          );
        }
      });
    }

    for (final scenario in [
      (
        label: '较新活跃记录恢复实际归属',
        aDeleted: true,
        bDeleted: false,
        aTime: 2000,
        bTime: 3000,
        parentDeleted: false,
        winnerB: true,
      ),
      (
        label: '较新独立墓碑阻止复活',
        aDeleted: true,
        bDeleted: false,
        aTime: 3000,
        bTime: 2000,
        parentDeleted: false,
        winnerB: false,
      ),
      (
        label: '同时间墓碑优先于活跃记录',
        aDeleted: true,
        bDeleted: false,
        aTime: 2000,
        bTime: 2000,
        parentDeleted: false,
        winnerB: false,
      ),
      (
        label: '双墓碑较新关系优先',
        aDeleted: true,
        bDeleted: true,
        aTime: 2000,
        bTime: 3000,
        parentDeleted: false,
        winnerB: true,
      ),
      (
        label: '双墓碑同时间按设备裁决',
        aDeleted: true,
        bDeleted: true,
        aTime: 2000,
        bTime: 2000,
        parentDeleted: false,
        winnerB: true,
      ),
      (
        label: '旧作品墓碑不覆盖已迁走文件',
        aDeleted: true,
        bDeleted: false,
        aTime: 3000,
        bTime: 1500,
        parentDeleted: true,
        winnerB: true,
      ),
      (
        label: '旧作品遗留活跃关系不覆盖已迁走文件',
        aDeleted: false,
        bDeleted: false,
        aTime: 3000,
        bTime: 1500,
        parentDeleted: true,
        winnerB: true,
      ),
    ]) {
      test('变体墓碑双向收敛：${scenario.label}', () async {
        const oldWork = WorkId.trusted('old-owner');
        const newWork = WorkId.trusted('new-owner');
        const oldEpisode = EpisodeId.trusted('old-episode');
        const newEpisode = EpisodeId.trusted('new-episode');
        const source = SourceId.trusted('same-source');
        const variant = VariantId.trusted('same-file');
        for (final db in [dbA.library, dbB.library]) {
          db.mediaSources.upsert(
            const MediaSourceRecord(
              id: source,
              kind: MediaSourceKind.local,
              label: '隔离来源',
              location: 'D:/readonly',
            ),
          );
          db.works.upsert(
            const WorkRecord(id: oldWork, title: '旧作品', updatedAtMs: 1000),
          );
          db.works.upsert(
            const WorkRecord(id: newWork, title: '新作品', updatedAtMs: 1000),
          );
          db.episodes.upsert(
            const EpisodeRecord(
              id: oldEpisode,
              workId: oldWork,
              seasonNumber: 1,
              episodeNumber: 1,
              updatedAtMs: 1000,
            ),
          );
          db.episodes.upsert(
            const EpisodeRecord(
              id: newEpisode,
              workId: newWork,
              seasonNumber: 1,
              episodeNumber: 2,
              updatedAtMs: 1000,
            ),
          );
        }
        if (scenario.parentDeleted) {
          dbA.library.works.softDelete(
            oldWork,
            deletedAtMs: 3000,
            sourceDeviceId: 'dev-a',
          );
        }
        for (final (db, work, episode, deleted, time, device) in [
          (
            dbA.library,
            oldWork,
            oldEpisode,
            scenario.aDeleted,
            scenario.aTime,
            'dev-a',
          ),
          (
            dbB.library,
            newWork,
            newEpisode,
            scenario.bDeleted,
            scenario.bTime,
            'dev-b',
          ),
        ]) {
          db.mediaVariants.upsert(
            MediaVariantRecord(
              id: variant,
              workId: work,
              episodeId: episode,
              sourceId: source,
              relativePath: 'A/01.mkv',
              fileName: '01.mkv',
              fileSize: 100,
              remoteFileId: 'stable-file',
              mappingLocked: device == 'dev-b',
              workLocked: true,
              updatedAtMs: time,
              sourceDeviceId: device,
              deletedAtMs: deleted ? time : null,
            ),
          );
        }
        final a = await sliceA.exportSlice(localDeviceId: 'dev-a');
        final b = await sliceB.exportSlice(localDeviceId: 'dev-b');
        final planA = sliceA.planMerge(local: a, remote: b);
        final planB = sliceB.planMerge(local: b, remote: a);
        dbA.library.engine.runTransaction((tx) {
          sliceA.applyMergePlan(
            DatabaseBundleSyncTransactionContext(
              localDeviceId: 'dev-a',
              appliedAtMs: 5000,
              libraryTx: tx,
            ),
            planA,
          );
        });
        dbB.library.engine.runTransaction((tx) {
          sliceB.applyMergePlan(
            DatabaseBundleSyncTransactionContext(
              localDeviceId: 'dev-b',
              appliedAtMs: 5000,
              libraryTx: tx,
            ),
            planB,
          );
        });
        final winnerDeleted = scenario.winnerB
            ? scenario.bDeleted
            : scenario.aDeleted;
        final winnerTime = scenario.winnerB ? scenario.bTime : scenario.aTime;
        for (final db in [dbA.library, dbB.library]) {
          final merged = db.mediaVariants.findById(
            variant,
            includeDeleted: true,
          )!;
          expect(merged.workId, scenario.winnerB ? newWork : oldWork);
          expect(merged.episodeId, scenario.winnerB ? newEpisode : oldEpisode);
          expect(merged.mappingLocked, scenario.winnerB);
          expect(merged.workLocked, isTrue);
          expect(merged.updatedAtMs, winnerTime);
          expect(merged.sourceDeviceId, scenario.winnerB ? 'dev-b' : 'dev-a');
          expect(merged.deletedAtMs, winnerDeleted ? winnerTime : null);
          expect(merged.sourceId, source);
          expect(merged.remoteFileId, 'stable-file');
          expect(merged.relativePath, 'A/01.mkv');
          if (!winnerDeleted) {
            expect(db.works.findById(merged.workId), isNotNull);
            expect(
              db.episodes.findById(merged.episodeId!)?.workId,
              merged.workId,
            );
          }
          if (scenario.parentDeleted) {
            expect(db.works.findById(oldWork), isNull);
            expect(db.episodes.findById(oldEpisode), isNull);
          }
        }
        final afterA = await sliceA.exportSlice(localDeviceId: 'dev-a');
        final afterB = await sliceB.exportSlice(localDeviceId: 'dev-b');
        expect(
          sliceA.planMerge(local: afterA, remote: afterB).hasChanges,
          isFalse,
        );
        expect(
          sliceB.planMerge(local: afterB, remote: afterA).hasChanges,
          isFalse,
        );
        for (final stale in [a, b]) {
          expect(
            sliceA.planMerge(local: afterA, remote: stale).hasChanges,
            isFalse,
          );
          expect(
            sliceB.planMerge(local: afterB, remote: stale).hasChanges,
            isFalse,
          );
        }
      });
    }

    for (final overwrite in [false, true]) {
      for (final invalid in ['跨作品分集', '缺失分集', '已删除分集']) {
        test('目录预览拒绝$invalid（覆盖恢复：$overwrite）', () async {
          const work = WorkId.trusted('work-a');
          const otherWork = WorkId.trusted('work-b');
          const episode = EpisodeId.trusted('episode-a');
          const otherEpisode = EpisodeId.trusted('episode-b');
          const source = SourceId.trusted('source');
          const variant = VariantId.trusted('variant');
          dbA.library.mediaSources.upsert(
            const MediaSourceRecord(
              id: source,
              kind: MediaSourceKind.local,
              label: '隔离来源',
              location: 'D:/readonly',
            ),
          );
          for (final id in [work, otherWork]) {
            dbA.library.works.upsert(WorkRecord(id: id, title: id.value));
          }
          dbA.library.episodes.upsert(
            const EpisodeRecord(
              id: episode,
              workId: work,
              seasonNumber: 1,
              episodeNumber: 1,
            ),
          );
          dbA.library.episodes.upsert(
            const EpisodeRecord(
              id: otherEpisode,
              workId: otherWork,
              seasonNumber: 1,
              episodeNumber: 1,
            ),
          );
          dbA.library.mediaVariants.upsert(
            const MediaVariantRecord(
              id: variant,
              workId: work,
              episodeId: episode,
              sourceId: source,
              relativePath: 'A/01.mkv',
              fileName: '01.mkv',
              fileSize: 100,
              updatedAtMs: 2000,
            ),
          );
          dbB.library.works.upsert(
            const WorkRecord(id: WorkId.trusted('local-kept'), title: '本机作品'),
          );
          final remote = await sliceA.exportSlice(localDeviceId: 'dev-a');
          final local = await sliceB.exportSlice(localDeviceId: 'dev-b');
          final bad = SyncSlicePayload(
            sliceId: remote.sliceId,
            schemaVersion: remote.schemaVersion,
            exportedAtMs: remote.exportedAtMs,
            sourceDeviceId: remote.sourceDeviceId,
            data: {
              ...remote.data,
              'variants': [
                for (final raw in remote.data['variants'] as List)
                  {
                    ...SyncSanitizer.coerceStringKeyMap(raw),
                    'episodeId': switch (invalid) {
                      '跨作品分集' => 'episode-b',
                      '缺失分集' => 'missing-episode',
                      _ => 'episode-a',
                    },
                  },
              ],
              if (invalid == '已删除分集')
                'episodes': [
                  for (final raw in remote.data['episodes'] as List)
                    {
                      ...SyncSanitizer.coerceStringKeyMap(raw),
                      if (SyncSanitizer.coerceStringKeyMap(raw)['id'] ==
                          'episode-a') ...{
                        'updatedAtMs': 3000,
                        'deletedAtMs': 3000,
                      },
                    },
                ],
            },
          );
          expect(
            () => overwrite
                ? sliceB.planOverwrite(local: local, remote: bad)
                : sliceB.planMerge(local: local, remote: bad),
            throwsFormatException,
          );
          expect(
            (await sliceB.exportSlice(localDeviceId: 'dev-b')).data,
            local.data,
          );
        });
      }
    }

    test('两份合法目录合并后不得产生指向分集墓碑的活跃变体', () async {
      const work = WorkId.trusted('work');
      const episode = EpisodeId.trusted('episode');
      const source = SourceId.trusted('source');
      for (final db in [dbA.library, dbB.library]) {
        db.mediaSources.upsert(
          const MediaSourceRecord(
            id: source,
            kind: MediaSourceKind.local,
            label: '隔离来源',
            location: 'D:/readonly',
          ),
        );
        db.works.upsert(const WorkRecord(id: work, title: '作品'));
        db.episodes.upsert(
          const EpisodeRecord(
            id: episode,
            workId: work,
            seasonNumber: 1,
            episodeNumber: 1,
            updatedAtMs: 1000,
          ),
        );
      }
      dbB.library.mediaVariants.upsert(
        const MediaVariantRecord(
          id: VariantId.trusted('variant'),
          workId: work,
          episodeId: episode,
          sourceId: source,
          relativePath: 'A/01.mkv',
          fileName: '01.mkv',
          fileSize: 100,
          updatedAtMs: 2000,
        ),
      );
      dbA.library.episodes.softDelete(
        episode,
        deletedAtMs: 3000,
        sourceDeviceId: 'dev-a',
      );
      final remote = await sliceA.exportSlice(localDeviceId: 'dev-a');
      final local = await sliceB.exportSlice(localDeviceId: 'dev-b');
      expect(
        () => sliceB.planMerge(local: local, remote: remote),
        throwsFormatException,
      );
      expect(
        (await sliceB.exportSlice(localDeviceId: 'dev-b')).data,
        local.data,
      );
    });

    for (final overwrite in [false, true]) {
      for (final invalid in ['重复作品标识', '重复变体标识', '重复活跃路径', '同址源重映射后路径冲突']) {
        test('目录预览拒绝$invalid（覆盖恢复：$overwrite）', () async {
          const source = SourceId.trusted('remote-source');
          const localSource = SourceId.trusted('local-source');
          const work = WorkId.trusted('work');
          const variant = VariantId.trusted('variant');
          dbA.library.mediaSources.upsert(
            const MediaSourceRecord(
              id: source,
              kind: MediaSourceKind.local,
              label: '远端来源',
              location: 'D:/readonly',
            ),
          );
          dbA.library.works.upsert(const WorkRecord(id: work, title: '作品'));
          dbA.library.mediaVariants.upsert(
            const MediaVariantRecord(
              id: variant,
              workId: work,
              sourceId: source,
              relativePath: 'A/01.mkv',
              fileName: '01.mkv',
              fileSize: 100,
            ),
          );
          dbB.library.mediaSources.upsert(
            const MediaSourceRecord(
              id: localSource,
              kind: MediaSourceKind.local,
              label: '本机来源',
              location: 'D:/readonly',
            ),
          );
          dbB.library.works.upsert(
            const WorkRecord(id: WorkId.trusted('kept'), title: '本机作品'),
          );
          final remote = await sliceA.exportSlice(localDeviceId: 'dev-a');
          final local = await sliceB.exportSlice(localDeviceId: 'dev-b');
          final sourceRow = SyncSanitizer.coerceStringKeyMap(
            (remote.data['mediaSources'] as List).single,
          );
          final variantRow = SyncSanitizer.coerceStringKeyMap(
            (remote.data['variants'] as List).single,
          );
          final bad = SyncSlicePayload(
            sliceId: remote.sliceId,
            schemaVersion: remote.schemaVersion,
            exportedAtMs: remote.exportedAtMs,
            sourceDeviceId: remote.sourceDeviceId,
            data: {
              ...remote.data,
              if (invalid == '重复作品标识')
                'works': [
                  ...(remote.data['works'] as List),
                  (remote.data['works'] as List).single,
                ],
              if (invalid != '重复作品标识')
                'variants': [
                  variantRow,
                  {
                    ...variantRow,
                    'id': invalid == '重复变体标识' ? 'variant' : 'variant-two',
                    'relativePath': invalid == '重复变体标识'
                        ? 'B/02.mkv'
                        : 'a/01.mkv',
                    if (invalid == '同址源重映射后路径冲突')
                      'sourceId': 'remote-source-two',
                  },
                ],
              if (invalid == '同址源重映射后路径冲突')
                'mediaSources': [
                  sourceRow,
                  {...sourceRow, 'id': 'remote-source-two'},
                ],
            },
          );
          expect(
            () => overwrite
                ? sliceB.planOverwrite(local: local, remote: bad)
                : sliceB.planMerge(local: local, remote: bad),
            throwsFormatException,
          );
          expect(
            (await sliceB.exportSlice(localDeviceId: 'dev-b')).data,
            local.data,
          );
        });
      }
    }

    for (final scenario in ['交叉命中', '历史墓碑遮蔽', '删除归属歧义', '派生标识碰撞']) {
      test('目录物理身份匹配：$scenario', () async {
        const source = SourceId.trusted('source');
        const otherSource = SourceId.trusted('other-source');
        const work = WorkId.trusted('work');
        const incomingId = VariantId.trusted('incoming');
        const activeId = VariantId.trusted('active');
        const historicalId = VariantId.trusted('z-historical');
        for (final db in [dbA.library, dbB.library]) {
          db.mediaSources.upsert(
            const MediaSourceRecord(
              id: source,
              kind: MediaSourceKind.local,
              label: '隔离来源',
              location: 'D:/readonly',
            ),
          );
          db.mediaSources.upsert(
            const MediaSourceRecord(
              id: otherSource,
              kind: MediaSourceKind.local,
              label: '其他隔离来源',
              location: 'D:/readonly-other',
            ),
          );
          db.works.upsert(const WorkRecord(id: work, title: '作品'));
        }
        dbA.library.mediaVariants.upsert(
          MediaVariantRecord(
            id: incomingId,
            workId: work,
            sourceId: source,
            relativePath: 'A/01.mkv',
            fileName: '01.mkv',
            fileSize: 100,
            updatedAtMs: 4000,
            deletedAtMs: scenario == '删除归属歧义' ? 4000 : null,
            sourceDeviceId: 'dev-a',
          ),
        );
        if (scenario == '交叉命中' || scenario == '派生标识碰撞') {
          dbB.library.mediaVariants.upsert(
            MediaVariantRecord(
              id: incomingId,
              workId: work,
              sourceId: scenario == '交叉命中' ? source : otherSource,
              relativePath: 'B/02.mkv',
              fileName: '02.mkv',
              fileSize: 100,
              updatedAtMs: 1000,
            ),
          );
        }
        dbB.library.mediaVariants.upsert(
          MediaVariantRecord(
            id: scenario == '派生标识碰撞'
                ? const VariantId.trusted('source::incoming')
                : activeId,
            workId: work,
            sourceId: source,
            relativePath: scenario == '派生标识碰撞' ? 'C/03.mkv' : 'A/01.mkv',
            fileName: scenario == '派生标识碰撞' ? '03.mkv' : '01.mkv',
            fileSize: 100,
            updatedAtMs: 1000,
          ),
        );
        if (scenario == '历史墓碑遮蔽' || scenario == '删除归属歧义') {
          dbB.library.mediaVariants.upsert(
            const MediaVariantRecord(
              id: historicalId,
              workId: work,
              sourceId: source,
              relativePath: 'A/01.mkv',
              fileName: '01.mkv',
              fileSize: 100,
              updatedAtMs: 2000,
              deletedAtMs: 2000,
            ),
          );
        }
        final remote = await sliceA.exportSlice(localDeviceId: 'dev-a');
        final local = await sliceB.exportSlice(localDeviceId: 'dev-b');
        if (scenario != '历史墓碑遮蔽') {
          expect(
            () => sliceB.planMerge(local: local, remote: remote),
            throwsFormatException,
          );
          expect(
            (await sliceB.exportSlice(localDeviceId: 'dev-b')).data,
            local.data,
          );
          return;
        }
        final plan = sliceB.planMerge(local: local, remote: remote);
        dbB.library.engine.runTransaction((tx) {
          sliceB.applyMergePlan(
            DatabaseBundleSyncTransactionContext(
              localDeviceId: 'dev-b',
              appliedAtMs: 5000,
              libraryTx: tx,
            ),
            plan,
          );
        });
        expect(
          dbB.library.mediaVariants.listBySource(source).map((v) => v.id),
          [activeId],
        );
        expect(dbB.library.mediaVariants.findById(activeId)?.updatedAtMs, 4000);
        expect(
          dbB.library.mediaVariants
              .findById(historicalId, includeDeleted: true)
              ?.deletedAtMs,
          2000,
        );
      });
    }

    test('旧端仅发送作品墓碑时收敛本机子关系并保持同系列其他作品', () async {
      const work = WorkId.trusted('deleted-parent');
      const sibling = WorkId.trusted('kept-parent');
      const source = SourceId.trusted('same-source');
      const series = SeriesGroupId.trusted('same-series');
      const ep = EpisodeId.trusted('deleted-episode');
      const variant = VariantId.trusted('deleted-variant');
      const moved = VariantId.trusted('moved-variant');
      for (final db in [dbA.library, dbB.library]) {
        db.mediaSources.upsert(
          const MediaSourceRecord(
            id: source,
            kind: MediaSourceKind.local,
            label: '测试',
            location: 'D:/readonly',
          ),
        );
        db.seriesGroups.upsert(
          const SeriesGroupRecord(id: series, title: '系列'),
        );
        db.works.upsert(
          const WorkRecord(
            id: work,
            title: '移除',
            seriesId: series,
            updatedAtMs: 1000,
          ),
        );
        db.works.upsert(
          const WorkRecord(
            id: sibling,
            title: '保留',
            seriesId: series,
            updatedAtMs: 1000,
          ),
        );
      }
      dbB.library.episodes.upsert(
        const EpisodeRecord(
          id: ep,
          workId: work,
          seasonNumber: 1,
          episodeNumber: 1,
          updatedAtMs: 1100,
        ),
      );
      dbB.library.mediaVariants.upsert(
        const MediaVariantRecord(
          id: variant,
          workId: work,
          episodeId: ep,
          sourceId: source,
          relativePath: 'A/01.mkv',
          fileName: '01.mkv',
          fileSize: 100,
          updatedAtMs: 1100,
        ),
      );
      dbB.library.mediaVariants.upsert(
        const MediaVariantRecord(
          id: moved,
          workId: sibling,
          sourceId: source,
          relativePath: 'B/02.mkv',
          fileName: '02.mkv',
          fileSize: 100,
          updatedAtMs: 1500,
        ),
      );
      dbA.library.works.softDelete(
        work,
        deletedAtMs: 2000,
        sourceDeviceId: 'dev-a',
      );
      final remote = await sliceA.exportSlice(localDeviceId: 'dev-a');
      final local = await sliceB.exportSlice(localDeviceId: 'dev-b');
      final plan = sliceB.planMerge(local: local, remote: remote);
      expect(plan.deleteCount, 3);
      dbB.library.engine.runTransaction((tx) {
        sliceB.applyMergePlan(
          DatabaseBundleSyncTransactionContext(
            localDeviceId: 'dev-b',
            appliedAtMs: 5000,
            libraryTx: tx,
          ),
          plan,
        );
      });
      expect(dbB.library.works.findById(work), isNull);
      expect(dbB.library.episodes.listByWork(work), isEmpty);
      expect(dbB.library.mediaVariants.listByWork(work), isEmpty);
      expect(dbB.library.mediaVariants.listBySource(source).single.id, moved);
      expect(dbB.library.works.listBySeries(series).single.id, sibling);
      expect(
        dbB.library.mediaVariants
            .findById(variant, includeDeleted: true)
            ?.deletedAtMs,
        2000,
      );
      // 远端后来补发旧归属的文件墓碑，本机已转移的文件仍必须保留。
      dbA.library.mediaVariants.upsert(
        const MediaVariantRecord(
          id: moved,
          workId: work,
          sourceId: source,
          relativePath: 'B/02.mkv',
          fileName: '02.mkv',
          fileSize: 100,
          updatedAtMs: 3000,
          deletedAtMs: 3000,
          sourceDeviceId: 'dev-a',
        ),
      );
      final late = await sliceA.exportSlice(localDeviceId: 'dev-a');
      final after = await sliceB.exportSlice(localDeviceId: 'dev-b');
      final latePlan = sliceB.planMerge(local: after, remote: late);
      dbB.library.engine.runTransaction((tx) {
        sliceB.applyMergePlan(
          DatabaseBundleSyncTransactionContext(
            localDeviceId: 'dev-b',
            appliedAtMs: 5000,
            libraryTx: tx,
          ),
          latePlan,
        );
      });
      expect(dbB.library.mediaVariants.findById(moved)?.workId, sibling);
      expect(
        sliceB.planMerge(local: after, remote: remote).hasChanges,
        isFalse,
      );
    });
    test('旧版目录切片隐藏标记不再参与合并或重新导出', () async {
      dbA.library.works.upsert(
        const WorkRecord(
          id: WorkId.trusted('legacy-work'),
          title: '历史作品',
          scrapeStatus: ScrapeStatus.matched,
          updatedAtMs: 100,
        ),
      );
      final exported = await sliceA.exportSlice(localDeviceId: 'dev-a');
      final oldWork = SyncSanitizer.coerceStringKeyMap(
        (exported.data['works'] as List).single,
      );
      final legacy = SyncSlicePayload(
        sliceId: exported.sliceId,
        schemaVersion: exported.schemaVersion,
        exportedAtMs: exported.exportedAtMs,
        sourceDeviceId: exported.sourceDeviceId,
        data: {
          ...exported.data,
          'works': [
            {...oldWork, 'isHidden': true, 'keepHidden': true},
          ],
        },
      );
      final local = await sliceB.exportSlice(localDeviceId: 'dev-b');
      final plan = sliceB.planMerge(local: local, remote: legacy);
      dbB.library.engine.runTransaction((tx) {
        sliceB.applyMergePlan(
          DatabaseBundleSyncTransactionContext(
            localDeviceId: 'dev-b',
            appliedAtMs: 5000,
            libraryTx: tx,
          ),
          plan,
        );
      });
      expect(dbB.library.works.listVisible().single.id.value, 'legacy-work');
      final reexported = await sliceB.exportSlice(localDeviceId: 'dev-b');
      final item = SyncSanitizer.coerceStringKeyMap(
        (reexported.data['works'] as List).single,
      );
      expect(item.containsKey('isHidden'), isFalse);
      expect(item.containsKey('keepHidden'), isFalse);
    });
    test('ArtworkRef.localCustom 序列化严格输出 null，同时保留远程海报与人工锁定态', () async {
      final srcId = SourceId('src-webdav-a');
      final seriesId = SeriesGroupId('series-monogatari');
      final workId = WorkId('work-bakemonogatari');
      final epId = EpisodeId('ep-1');
      final varId = VariantId('var-1');

      dbA.library.mediaSources.upsert(
        MediaSourceRecord(
          id: srcId,
          kind: MediaSourceKind.webdav,
          label: '主力 NAS',
          location:
              'https://user:secret-inline-pass@nas.example.com/anime?sig=fixture-signature#fixture-fragment',
          username: 'alice',
          updatedAtMs: 1000,
          sourceDeviceId: 'dev-a',
        ),
      );
      dbA.library.seriesGroups.upsert(
        SeriesGroupRecord(
          id: seriesId,
          canonicalKey: 'tmdb:col:9001',
          title: '物语系列',
          tmdbCollectionId: 9001,
          updatedAtMs: 1000,
          sourceDeviceId: 'dev-a',
        ),
      );
      dbA.library.works.upsert(
        WorkRecord(
          id: workId,
          canonicalKey: 'tmdb:tv:46195:s1',
          tmdbId: 46195,
          tmdbMediaType: TmdbMediaType.tv,
          matchedSeason: 1,
          title: '化物语',
          year: 2009,
          posterRef: const ArtworkRef.localCustom(
            localPath: 'photos/custom_poster_secret.jpg',
            locked: true,
          ),
          backdropRef: const ArtworkRef.localCustom(
            localPath: r'C:\Users\alice\Pictures\local_backdrop.png',
            locked: true,
          ),
          logoRef: const ArtworkRef.remote(
            source: ArtworkSource.fanart,
            uri: 'https://assets.fanart.tv/bakemonogatari_logo.png',
            locked: true,
          ),
          bangumiPosterPath: 'https://lain.bgm.tv/pic/cover/l/12/34/1671.jpg',
          folderTmdbHint: 46195,
          isManualLocked: true,
          metadataLocked: true,
          scrapeStatus: ScrapeStatus.matched,
          seriesId: seriesId,
          seriesOrder: 1,
          seriesLabel: '第 1 作',
          seriesLocked: true,
          updatedAtMs: 2000,
          sourceDeviceId: 'dev-a',
        ),
      );
      dbA.library.episodes.upsert(
        EpisodeRecord(
          id: epId,
          workId: workId,
          seasonNumber: 1,
          episodeNumber: 1,
          title: '黑仪螃蟹 其壹',
          stillPath: '/tmdb_still_1.jpg',
          updatedAtMs: 2000,
          sourceDeviceId: 'dev-a',
        ),
      );
      dbA.library.mediaVariants.upsert(
        MediaVariantRecord(
          id: varId,
          workId: workId,
          episodeId: epId,
          sourceId: srcId,
          relativePath: 'Monogatari/01.mkv',
          fileName: '01.mkv',
          fileSize: 987654321,
          mappingLocked: true,
          workLocked: true,
          scopeLocked: true,
          externalSubtitles: const <String>['Monogatari/01.sc.ass'],
          updatedAtMs: 2000,
          sourceDeviceId: 'dev-a',
        ),
      );

      final exported = await sliceA.exportSlice(localDeviceId: 'dev-a');
      final jsonStr = jsonEncode(exported.toJson());

      expect(jsonStr, isNot(contains('custom_poster_secret.jpg')));
      expect(jsonStr, isNot(contains('local_backdrop.png')));
      expect(jsonStr, isNot(contains('secret-inline-pass')));
      expect(jsonStr, isNot(contains('fixture-signature')));
      expect(jsonStr, isNot(contains('fixture-fragment')));
      expect(jsonStr, contains('bakemonogatari_logo.png'));

      final worksList = exported.data['works']! as List<Object?>;
      final exportedWork = SyncSanitizer.coerceStringKeyMap(worksList.single);
      expect(exportedWork['posterRef'], isNull);
      expect(exportedWork['backdropRef'], isNull);
      expect(exportedWork['logoRef'], isA<Map<Object?, Object?>>());

      // 设备 B 本机预先存在同址 WebDAV 媒体源（本地 ID 不同），合并后必须复用本地 sourceId 保留凭据绑定。
      final localSrcB = SourceId('local-src-b-99');
      dbB.library.mediaSources.upsert(
        MediaSourceRecord(
          id: localSrcB,
          kind: MediaSourceKind.webdav,
          label: '旧标签',
          location: 'https://nas.example.com/anime/',
          createdAtMs: 500,
          updatedAtMs: 500,
          sourceDeviceId: 'dev-b',
        ),
      );

      final localB = await sliceB.exportSlice(localDeviceId: 'dev-b');
      final plan = sliceB.planMerge(local: localB, remote: exported);

      dbB.library.engine.runTransaction((libTx) {
        sliceB.applyMergePlan(
          DatabaseBundleSyncTransactionContext(
            localDeviceId: 'dev-b',
            appliedAtMs: 5000,
            libraryTx: libTx,
          ),
          plan,
        );
      });

      final mergedWorks = dbB.library.works.listVisible();
      expect(mergedWorks, hasLength(1));
      final wB = mergedWorks.single;
      expect(wB.title, '化物语');
      expect(wB.posterRef, isNull);
      expect(wB.backdropRef, isNull);
      expect((wB.logoRef! as RemoteArtworkRef).locked, isTrue);
      expect(wB.isManualLocked, isTrue);
      expect(wB.metadataLocked, isTrue);
      expect(wB.seriesLocked, isTrue);
      expect(wB.seriesLabel, '第 1 作');

      final variantsB = dbB.library.mediaVariants.listByWork(wB.id);
      expect(variantsB, hasLength(1));
      expect(variantsB.single.sourceId, localSrcB);
      expect(variantsB.single.mappingLocked, isTrue);
      expect(variantsB.single.workLocked, isTrue);
      expect(variantsB.single.scopeLocked, isTrue);
    });

    test('portraitBackdropRef 支持远程同步往返、本地自定义图脱敏剔除与旧版 JSON 兼容', () async {
      final remoteWorkId = WorkId('work-portrait-remote');
      final localWorkId = WorkId('work-portrait-local');

      dbA.library.works.upsert(
        WorkRecord(
          id: remoteWorkId,
          canonicalKey: 'tmdb:tv:1001:s1',
          tmdbId: 1001,
          tmdbMediaType: TmdbMediaType.tv,
          matchedSeason: 1,
          title: '远程竖版原画作品',
          portraitBackdropRef: const ArtworkRef.remote(
            source: ArtworkSource.tmdb,
            uri: '/textless_portrait_2k.jpg',
            locked: true,
          ),
          scrapeStatus: ScrapeStatus.matched,
          updatedAtMs: 3000,
          sourceDeviceId: 'dev-a',
        ),
      );
      dbA.library.works.upsert(
        WorkRecord(
          id: localWorkId,
          canonicalKey: 'tmdb:tv:1002:s1',
          tmdbId: 1002,
          tmdbMediaType: TmdbMediaType.tv,
          matchedSeason: 1,
          title: '本地自定义竖版原画作品',
          portraitBackdropRef: const ArtworkRef.localCustom(
            localPath: 'photos/secret_portrait_custom.jpg',
            locked: true,
          ),
          scrapeStatus: ScrapeStatus.matched,
          updatedAtMs: 3000,
          sourceDeviceId: 'dev-a',
        ),
      );

      final exported = await sliceA.exportSlice(localDeviceId: 'dev-a');
      final encoded = jsonEncode(exported.toJson());
      expect(encoded, contains('/textless_portrait_2k.jpg'));
      expect(encoded, isNot(contains('secret_portrait_custom.jpg')));

      final localB = await sliceB.exportSlice(localDeviceId: 'dev-b');
      final plan = sliceB.planMerge(local: localB, remote: exported);
      dbB.library.engine.runTransaction((libTx) {
        sliceB.applyMergePlan(
          DatabaseBundleSyncTransactionContext(
            localDeviceId: 'dev-b',
            appliedAtMs: 5000,
            libraryTx: libTx,
          ),
          plan,
        );
      });

      final remoteMerged = dbB.library.works.findById(remoteWorkId);
      expect(remoteMerged, isNotNull);
      expect(remoteMerged!.portraitBackdropRef, isA<RemoteArtworkRef>());
      final remoteRef = remoteMerged.portraitBackdropRef! as RemoteArtworkRef;
      expect(remoteRef.uri, '/textless_portrait_2k.jpg');
      expect(remoteRef.locked, isTrue);

      final localMerged = dbB.library.works.findById(localWorkId);
      expect(localMerged, isNotNull);
      expect(localMerged!.portraitBackdropRef, isNull);

      // 兼容旧版未包含 portraitBackdropRef 字段的同步载荷。
      const legacyPayload = SyncSlicePayload(
        sliceId: LibraryCatalogSyncSlice.id,
        schemaVersion: 1,
        exportedAtMs: 6000,
        sourceDeviceId: 'dev-legacy',
        data: <String, Object?>{
          'sources': <Object?>[],
          'seriesGroups': <Object?>[],
          'works': <Map<String, Object?>>[
            <String, Object?>{
              'id': 'work-legacy-no-portrait',
              'canonicalKey': 'tmdb:tv:1003:s1',
              'tmdbId': 1003,
              'tmdbMediaType': 'tv',
              'title': '旧版载荷作品',
              'scrapeStatus': 'matched',
              'updatedAtMs': 6000,
            },
          ],
          'episodes': <Object?>[],
          'variants': <Object?>[],
        },
      );
      final localBeforeLegacy = await sliceB.exportSlice(
        localDeviceId: 'dev-b',
      );
      final legacyPlan = sliceB.planMerge(
        local: localBeforeLegacy,
        remote: legacyPayload,
      );
      dbB.library.engine.runTransaction((libTx) {
        sliceB.applyMergePlan(
          DatabaseBundleSyncTransactionContext(
            localDeviceId: 'dev-b',
            appliedAtMs: 7000,
            libraryTx: libTx,
          ),
          legacyPlan,
        );
      });
      final legacyWork = dbB.library.works.findById(
        WorkId('work-legacy-no-portrait'),
      );
      expect(legacyWork, isNotNull);
      expect(legacyWork!.portraitBackdropRef, isNull);
    });
  });

  group('KonataBackupService .konata 选择性导出、干跑预览、原子事务与扩展切片', () {
    late KonataDatabaseBundle dbA;
    late KonataDatabaseBundle dbB;
    late ScopedPrefsStore prefsA;
    late ScopedPrefsStore prefsB;
    late InMemoryDomainEventBus eventBusB;

    setUp(() {
      dbA = KonataDatabaseBundle.openInMemory();
      dbB = KonataDatabaseBundle.openInMemory();
      prefsA = ScopedPrefsStore(dbA.userState);
      prefsB = ScopedPrefsStore(dbB.userState);
      eventBusB = InMemoryDomainEventBus();
    });

    tearDown(() async {
      await eventBusB.dispose();
      await dbA.close();
      await dbB.close();
    });

    test('文件大小、流式解压及未来切片版本拒绝，目标库保持不变', () async {
      final service = KonataBackupService(
        databases: dbB,
        scopedPrefs: prefsB,
        deviceStore: SyncDeviceStore(dbB.userState.syncMeta),
      );
      const work = WorkId.trusted('protected-work');
      dbB.library.works.upsert(const WorkRecord(id: work, title: '原有收藏'));
      final dir = await Directory.systemTemp.createTemp('backup-size-');
      addTearDown(() => dir.delete(recursive: true));
      final oversized = File('${dir.path}/oversized.konata');
      final handle = await oversized.open(mode: FileMode.write);
      try {
        await handle.truncate(KonataBackupService.maxArchiveBytes + 1);
      } finally {
        await handle.close();
      }
      await expectLater(
        KonataBackupService.readArchiveFile(oversized.path),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('32 MiB'),
          ),
        ),
      );
      await expectLater(
        service.decodeAndVerifyArchiveBytes(
          Uint8List(KonataBackupService.maxArchiveBytes + 1),
        ),
        throwsFormatException,
      );
      final encoded = _TestByteSink();
      final compressor = gzip.encoder.startChunkedConversion(encoded);
      final block = Uint8List(1024 * 1024);
      for (
        var i = 0;
        i <= KonataBackupService.maxDecodedArchiveBytes ~/ block.length;
        i++
      ) {
        compressor.add(block);
      }
      compressor.close();
      await expectLater(
        service.decodeAndVerifyArchiveBytes(encoded.bytes.takeBytes()),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            contains('128 MiB'),
          ),
        ),
      );
      final futureArchive = KonataBackupArchive.create(
        exportedAtMs: 1000,
        deviceId: 'future',
        deviceName: 'fixture',
        platform: 'android',
        appVersion: 'future',
        slicePayloads: [
          const SyncSlicePayload(
            sliceId: 'library_catalog_slice',
            schemaVersion: 99,
            exportedAtMs: 1000,
            sourceDeviceId: 'future',
            data: {},
          ),
        ],
      );
      final futureBytes = Uint8List.fromList(
        utf8.encode(jsonEncode(futureArchive.toJson())),
      );
      for (final mode in KonataRestoreMode.values) {
        await expectLater(
          service.previewRestore(futureBytes, mode: mode),
          throwsFormatException,
        );
        await expectLater(
          service.restoreFromArchiveBytes(futureBytes, mode: mode),
          throwsFormatException,
        );
      }
      expect(dbB.library.works.listVisible().single.id, work);
      expect(dbB.library.works.listVisible().single.title, '原有收藏');
    });

    test('校验和正确但内外切片标识不一致时拒绝，格式版本必须是整数', () async {
      final source = KonataBackupService(
        databases: dbA,
        scopedPrefs: prefsA,
        deviceStore: SyncDeviceStore(dbA.userState.syncMeta),
      );
      final bytes = await source.exportArchiveBytes(compressGzip: false);
      final original = SyncSanitizer.coerceStringKeyMap(
        jsonDecode(utf8.decode(bytes)) as Map,
      );
      final slices = SyncSanitizer.coerceStringKeyMap(original['slices']);
      final item = SyncSanitizer.coerceStringKeyMap(
        slices['library_catalog_slice'],
      );
      item['sliceId'] = 'playback_history_slice';
      slices['library_catalog_slice'] = item;
      final mismatched = {
        ...original,
        'slices': slices,
        'payloadSha256': SyncSanitizer.computeMapSha256(slices),
      };
      expect(
        () => KonataBackupArchive.parseAndVerify(jsonEncode(mismatched)),
        throwsFormatException,
      );
      for (final invalid in [3.5, '3', 0, -1]) {
        expect(
          () => KonataBackupArchive.parseAndVerify(
            jsonEncode({...original, 'schemaVersion': invalid}),
          ),
          throwsFormatException,
        );
      }
    });

    test('支持选择性切片导出、SHA-256 篡改拒绝、干跑预览不改库、原子应用与发布 SyncCompletedEvent', () async {
      final extraA = _FakeLyricOverridesSlice();
      extraA.records['track::clannad::op'] = <String, Object?>{
        'trackKey': 'track::clannad::op',
        'offsetMs': -250,
        'updatedAtMs': 4000,
      };
      final extraB = _FakeLyricOverridesSlice();

      const appearanceSlice = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'appearance',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.portable,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );
      prefsA.write(appearanceSlice, <String, Object?>{'themeMode': 'dark'});
      dbA.library.works.upsert(
        WorkRecord(
          id: WorkId('w-clannad'),
          title: 'CLANNAD',
          updatedAtMs: 4000,
        ),
      );

      final serviceA = KonataBackupService(
        databases: dbA,
        scopedPrefs: prefsA,
        deviceStore: SyncDeviceStore(dbA.userState.syncMeta, nowMs: () => 4000),
        extraSlices: <SyncSliceContributor<Object?>>[extraA],
        nowMs: () => 4000,
      );
      final serviceB = KonataBackupService(
        databases: dbB,
        scopedPrefs: prefsB,
        deviceStore: SyncDeviceStore(dbB.userState.syncMeta, nowMs: () => 5000),
        extraSlices: <SyncSliceContributor<Object?>>[extraB],
        nowMs: () => 5000,
        eventBus: eventBusB,
      );

      // 仅导出 prefs_slice 与外部自定义切片 lyric_overrides_slice，跳过 library_catalog_slice。
      final gzipBytes = await serviceA.exportArchiveBytes(
        sliceIds: const <String>{'prefs_slice', 'lyric_overrides_slice'},
      );
      expect(gzipBytes.sublist(0, 2), equals(<int>[0x1f, 0x8b]));

      final decodedJson = utf8.decode(gzip.decode(gzipBytes));
      final archive = KonataBackupArchive.parseAndVerify(decodedJson);
      expect(
        archive.sliceIds,
        equals(<String>['prefs_slice', 'lyric_overrides_slice']),
      );
      expect(archive.slices.containsKey('library_catalog_slice'), isFalse);

      // 篡改归档内容应立即触发 SHA-256 完整性校验失败。
      final tamperedMap = archive.toJson();
      final tamperedSlices = SyncSanitizer.coerceStringKeyMap(
        tamperedMap['slices'],
      );
      final tamperedLyric = SyncSanitizer.coerceStringKeyMap(
        tamperedSlices['lyric_overrides_slice'],
      );
      tamperedLyric['schemaVersion'] = 99;
      tamperedSlices['lyric_overrides_slice'] = tamperedLyric;
      tamperedMap['slices'] = tamperedSlices;
      final tamperedBytes = Uint8List.fromList(
        gzip.encode(utf8.encode(jsonEncode(tamperedMap))),
      );
      await expectLater(
        () => serviceB.previewRestore(tamperedBytes),
        throwsA(isA<FormatException>()),
      );

      // 干跑预览阶段应准确返回各切片变更数且绝不修改目标数据库与外部切片内存。
      final preview = await serviceB.previewRestore(gzipBytes);
      expect(preview.totalInserts, 2);
      expect(
        preview.slicePreviews
            .firstWhere((s) => s.sliceId == 'library_catalog_slice')
            .remoteAvailable,
        isFalse,
      );
      expect(prefsB.read(appearanceSlice), isEmpty);
      expect(extraB.records, isEmpty);

      // 确认恢复后原子写入并触发 SyncCompletedEvent。
      final events = <DomainEvent>[];
      final sub = eventBusB.stream.listen(events.add);
      addTearDown(() => sub.cancel());

      final outcome = await serviceB.restoreFromArchiveBytes(
        gzipBytes,
        selectedSliceIds: const <String>{
          'prefs_slice',
          'lyric_overrides_slice',
        },
      );
      await Future<void>.delayed(Duration.zero);

      expect(outcome.channel, SyncChannelIds.localBackup);
      expect(
        outcome.updatedSliceIds,
        equals(<String>{'prefs_slice', 'lyric_overrides_slice'}),
      );
      expect(prefsB.read(appearanceSlice)['themeMode'], 'dark');
      expect(extraB.records['track::clannad::op']?['offsetMs'], -250);
      expect(dbB.library.works.listVisible(), isEmpty);

      final syncEvents = events.whereType<SyncCompletedEvent>().toList();
      expect(syncEvents, hasLength(1));
      expect(syncEvents.single.channel, SyncChannelIds.localBackup);
      expect(
        syncEvents.single.updatedSliceIds,
        equals(<String>{'prefs_slice', 'lyric_overrides_slice'}),
      );
    });

    test('统一写事务内若外部切片抛出异常，内置表改动必须同步回滚保持原子性', () async {
      const appearanceSlice = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'appearance',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.portable,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );
      prefsA.write(appearanceSlice, <String, Object?>{'themeMode': 'dark'});
      final extraA = _FakeLyricOverridesSlice();
      extraA.records['track::rollback'] = <String, Object?>{
        'trackKey': 'track::rollback',
        'offsetMs': 120,
        'updatedAtMs': 4000,
      };

      final serviceA = KonataBackupService(
        databases: dbA,
        scopedPrefs: prefsA,
        deviceStore: SyncDeviceStore(dbA.userState.syncMeta, nowMs: () => 4000),
        extraSlices: <SyncSliceContributor<Object?>>[extraA],
      );
      final archiveBytes = await serviceA.exportArchiveBytes();

      final failingExtraB = _FakeLyricOverridesSlice(throwOnApply: true);
      final serviceB = KonataBackupService(
        databases: dbB,
        scopedPrefs: prefsB,
        deviceStore: SyncDeviceStore(dbB.userState.syncMeta, nowMs: () => 5000),
        extraSlices: <SyncSliceContributor<Object?>>[failingExtraB],
      );

      await expectLater(
        () => serviceB.restoreFromArchiveBytes(archiveBytes),
        throwsA(
          predicate<Object>(
            (e) => e.toString().contains('UNIQUE constraint failed'),
          ),
        ),
      );
      expect(prefsB.read(appearanceSlice), isEmpty);
      expect(
        dbB.userState.lyricUserOverrides.listAll(includeDeleted: true),
        isEmpty,
      );
    });

    test('备份恢复首次提交失败时用户库和成功标记必须回滚', () async {
      const appearanceSlice = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'appearance',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.portable,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );
      prefsA.write(appearanceSlice, <String, Object?>{'themeMode': 'dark'});
      dbA.library.works.upsert(
        const WorkRecord(id: WorkId.trusted('commit-fixture'), title: '隔离作品'),
      );
      final source = KonataBackupService(
        databases: dbA,
        scopedPrefs: prefsA,
        deviceStore: SyncDeviceStore(dbA.userState.syncMeta),
      );
      final targetStore = SyncDeviceStore(dbB.userState.syncMeta);
      final target = KonataBackupService(
        databases: dbB,
        scopedPrefs: prefsB,
        deviceStore: targetStore,
        eventBus: eventBusB,
      );
      final archive = await source.exportArchiveBytes();
      final events = <DomainEvent>[];
      final sub = eventBusB.stream.listen(events.add);
      addTearDown(sub.cancel);
      dbB.library.engine.execute(
        'CREATE TABLE commit_fixture(work_id TEXT NOT NULL REFERENCES works(id) DEFERRABLE INITIALLY DEFERRED);',
      );
      dbB.library.engine.execute(
        "CREATE TRIGGER commit_fixture_trigger AFTER INSERT ON works BEGIN INSERT INTO commit_fixture VALUES ('missing-work'); END;",
      );
      await expectLater(
        target.restoreFromArchiveBytes(archive),
        throwsA(
          predicate<Object>(
            (error) =>
                error.toString().contains('FOREIGN KEY constraint failed'),
          ),
        ),
      );
      await Future<void>.delayed(Duration.zero);
      expect(dbB.library.works.listVisible(), isEmpty);
      expect(prefsB.read(appearanceSlice), isEmpty);
      expect(
        targetStore.readMeta(SyncDeviceStore.metaKeyLocalBackupLastAtMs),
        isNull,
      );
      expect(
        targetStore.readMeta(SyncDeviceStore.metaKeyLocalBackupLastSummary),
        isNull,
      );
      expect(events.whereType<SyncCompletedEvent>(), isEmpty);
      dbB.library.engine.execute('DROP TRIGGER commit_fixture_trigger;');
      await target.restoreFromArchiveBytes(archive);
      await Future<void>.delayed(Duration.zero);
      expect(dbB.library.works.listVisible().single.title, '隔离作品');
      expect(prefsB.read(appearanceSlice)['themeMode'], 'dark');
      expect(
        targetStore.readMeta(SyncDeviceStore.metaKeyLocalBackupLastAtMs),
        isNotNull,
      );
      expect(events.whereType<SyncCompletedEvent>(), hasLength(1));
    });

    test('扩展切片同步失败不得留下已提交的双库内置表', () async {
      const appearanceSlice = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'appearance',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.portable,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );
      prefsA.write(appearanceSlice, <String, Object?>{'themeMode': 'dark'});
      dbA.library.works.upsert(
        const WorkRecord(id: WorkId.trusted('rollback-work'), title: '隔离作品'),
      );
      final extraA = _FakeLyricOverridesSlice();
      extraA.records['track::rollback'] = <String, Object?>{
        'trackKey': 'track::rollback',
        'offsetMs': 120,
        'updatedAtMs': 4000,
      };

      final serviceA = KonataBackupService(
        databases: dbA,
        scopedPrefs: prefsA,
        deviceStore: SyncDeviceStore(dbA.userState.syncMeta, nowMs: () => 4000),
        extraSlices: <SyncSliceContributor<Object?>>[extraA],
      );
      final archiveBytes = await serviceA.exportArchiveBytes();

      final failingExtraB = _FakeLyricOverridesSlice(throwOnApply: true);
      final serviceB = KonataBackupService(
        databases: dbB,
        scopedPrefs: prefsB,
        deviceStore: SyncDeviceStore(dbB.userState.syncMeta, nowMs: () => 5000),
        extraSlices: <SyncSliceContributor<Object?>>[failingExtraB],
      );

      await expectLater(
        () => serviceB.restoreFromArchiveBytes(archiveBytes),
        throwsA(
          predicate<Object>(
            (e) => e.toString().contains('UNIQUE constraint failed'),
          ),
        ),
      );
      expect(prefsB.read(appearanceSlice), isEmpty);
      expect(
        dbB.userState.lyricUserOverrides.listAll(includeDeleted: true),
        isEmpty,
      );
      expect(dbB.library.works.listVisible(), isEmpty);
      expect(
        dbB.userState.syncMeta.get(SyncDeviceStore.metaKeyLocalBackupLastAtMs),
        isNull,
      );
    });

    test('覆盖还原模式会重建所选切片数据，但保留同址媒体源 ID 且不动本机 deviceLocal 配置', () async {
      const webDavSlice = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'sync_webdav',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.deviceLocal,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );
      prefsB.write(webDavSlice, <String, Object?>{
        'baseUrl': 'https://keep.me',
      });
      dbB.library.works.upsert(
        WorkRecord(
          id: WorkId('w-old-local'),
          title: '旧本地作品',
          updatedAtMs: 9000,
        ),
      );

      dbA.library.works.upsert(
        WorkRecord(id: WorkId('w-snap'), title: '快照作品', updatedAtMs: 1000),
      );
      final serviceA = KonataBackupService(
        databases: dbA,
        scopedPrefs: prefsA,
        deviceStore: SyncDeviceStore(dbA.userState.syncMeta),
      );
      final serviceB = KonataBackupService(
        databases: dbB,
        scopedPrefs: prefsB,
        deviceStore: SyncDeviceStore(dbB.userState.syncMeta),
      );

      final snapBytes = await serviceA.exportArchiveBytes(
        sliceIds: const <String>{'library_catalog_slice', 'prefs_slice'},
      );
      await serviceB.restoreFromArchiveBytes(
        snapBytes,
        mode: KonataRestoreMode.overwrite,
      );

      final visibleB = dbB.library.works.listVisible();
      expect(visibleB.map((w) => w.title), equals(<String>['快照作品']));
      expect(prefsB.read(webDavSlice)['baseUrl'], 'https://keep.me');
    });
  });
}

Map<String, Object?> _identityEncode(Map<String, Object?> value) => value;
Map<String, Object?> _identityDecode(
  Map<String, Object?> json,
  int schemaVersion,
) => json;

final class _TestByteSink implements Sink<List<int>> {
  final BytesBuilder bytes = BytesBuilder(copy: false);
  @override
  void add(List<int> data) => bytes.add(data);
  @override
  void close() {}
}
