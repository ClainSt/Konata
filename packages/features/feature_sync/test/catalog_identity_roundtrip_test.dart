import 'package:engine_sources/engine_sources.dart';
import 'package:feature_sync/feature_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

const _path = 'Show/EP01.mkv';

enum _Kind { source, series, work, episode, variant }

void _add(
  KonataDatabaseBundle db, {
  String source = 'source',
  String series = 'series',
  String work = 'work',
  String episode = 'ep',
  String variant = 'file',
  String path = _path,
  MediaSourceKind kind = MediaSourceKind.webdav,
  String location = 'https://example.invalid/media',
  _Kind? removed,
  int time = 1000,
}) {
  final src = SourceId(source);
  final wid = WorkId(work);
  final eid = EpisodeId(episode);
  final group = SeriesGroupId(series);
  db.library.mediaSources.upsert(
    MediaSourceRecord(
      id: src,
      kind: kind,
      location: location,
      label: '媒体源',
      updatedAtMs: time,
      deletedAtMs: removed == _Kind.source ? time : null,
    ),
  );
  if (removed == _Kind.source) return;
  db.library.seriesGroups.upsert(
    SeriesGroupRecord(
      id: group,
      title: '系列',
      tmdbCollectionId: 51,
      updatedAtMs: time,
      deletedAtMs: removed == _Kind.series ? time : null,
    ),
  );
  if (removed == _Kind.series) return;
  db.library.works.upsert(
    WorkRecord(
      id: wid,
      title: '作品',
      bangumiId: 88,
      seriesId: group,
      updatedAtMs: time,
      deletedAtMs: removed == _Kind.work ? time : null,
    ),
  );
  if (removed == _Kind.work) return;
  db.library.episodes.upsert(
    EpisodeRecord(
      id: eid,
      workId: wid,
      seasonNumber: 1,
      episodeNumber: 1,
      updatedAtMs: time,
      deletedAtMs: removed == _Kind.episode ? time : null,
    ),
  );
  if (removed == _Kind.episode) return;
  db.library.mediaVariants.upsert(
    MediaVariantRecord(
      id: VariantId(variant),
      workId: wid,
      sourceId: src,
      episodeId: eid,
      relativePath: path,
      fileName: path.split('/').last,
      fileSize: 1,
      updatedAtMs: time,
      workLocked: true,
      deletedAtMs: removed == _Kind.variant ? time : null,
    ),
  );
}

Future<void> _apply(KonataDatabaseBundle from, KonataDatabaseBundle to, {bool overwrite = false}) async {
  final source = LibraryCatalogSyncSlice(libraryDb: from.library);
  final target = LibraryCatalogSyncSlice(libraryDb: to.library);
  final r = await source.exportSlice(localDeviceId: 'source');
  final l = await target.exportSlice(localDeviceId: 'target');
  final plan = overwrite ? target.planOverwrite(local: l, remote: r) : target.planMerge(local: l, remote: r);
  to.library.engine.runTransaction((tx) {
    target.applyMergePlan(
      DatabaseBundleSyncTransactionContext(localDeviceId: 'target', appliedAtMs: 7000, libraryTx: tx),
      plan,
    );
  });
}

void _addExtra(
  KonataDatabaseBundle db,
  String id,
  String file, {
  String source = 'source',
  String work = 'work',
  String? variant,
  String key = 'extra:pv',
  bool locked = false,
  bool workLocked = false,
  int time = 1000,
}) {
  db.library.episodes.upsert(
    EpisodeRecord(
      id: EpisodeId(id),
      workId: WorkId(work),
      canonicalKey: key,
      seasonNumber: 1,
      episodeNumber: 1,
      category: EpisodeCategory.extra,
      extraType: ExtraKind.pv,
      title: '预告',
      updatedAtMs: 1000,
      sourceDeviceId: 'origin',
    ),
  );
  db.library.mediaVariants.upsert(
    MediaVariantRecord(
      id: VariantId(variant ?? file),
      workId: WorkId(work),
      sourceId: SourceId(source),
      episodeId: EpisodeId(id),
      relativePath: 'Show/$file.mkv',
      fileName: '$file.mkv',
      fileSize: 100,
      mappingLocked: locked,
      workLocked: workLocked,
      updatedAtMs: time,
      sourceDeviceId: 'origin',
    ),
  );
}

Map<String, String?> _extraFiles(KonataDatabaseBundle db) => {
  for (final file in db.library.mediaVariants.listAll())
    if (file.relativePath != _path) file.fileName: file.episodeId?.value,
};

void _checkActive(KonataDatabaseBundle db) {
  final lib = db.library;
  expect(lib.mediaSources.listAll(), hasLength(1));
  expect(lib.seriesGroups.listAll(), hasLength(1));
  expect(lib.works.listVisible(), hasLength(1));
  expect(lib.episodes.listAll(), hasLength(1));
  expect(lib.mediaVariants.listAll(), hasLength(1));
  final file = lib.mediaVariants.listAll().single;
  expect(file.workLocked, isTrue);
  expect(file.sourceId, lib.mediaSources.listAll().single.id);
  expect(file.workId, lib.works.listVisible().single.id);
  expect(file.episodeId, lib.episodes.listAll().single.id);
  expect(lib.episodes.listAll().single.workId, file.workId);
  expect(lib.works.listVisible().single.seriesId, lib.seriesGroups.listAll().single.id);
}

void main() {
  for (final legacy in ['tmdb:tv:314:s2', 'tmdb:movie:73:s0', 'bgm:561', 'tmdb:tv:73:s2']) {
    test('改绑后的旧编号不参与跨设备匹配 $legacy', () {
      final work = WorkRecord(
        id: const WorkId.trusted('rebind'),
        title: '新作品',
        tmdbId: 73,
        tmdbMediaType: TmdbMediaType.tv,
        matchedSeason: 1,
        bangumiId: 892,
        canonicalKey: legacy,
        updatedAtMs: 1,
      );
      final keys = SyncSanitizer.allWorkKeysFor(work);
      expect(keys, containsAll(['tmdb:tv:73:s1', 'bgm:892']));
      expect(keys, isNot(contains(legacy)));
    });
  }
  test('自定义跨端键与仅有旧键的记录仍可按原标识匹配', () {
    for (final key in ['personal:a', 'bgm:561']) {
      final work = WorkRecord(id: const WorkId.trusted('legacy'), title: '原作', canonicalKey: key, updatedAtMs: 1);
      expect(SyncSanitizer.allWorkKeysFor(work), contains(key));
    }
  });

  late KonataDatabaseBundle source, target;
  setUp(() {
    source = KonataDatabaseBundle.openInMemory();
    target = KonataDatabaseBundle.openInMemory();
  });
  tearDown(() async {
    await source.close();
    await target.close();
  });

  test('空库恢复与重复导入保留同名同编号、跨端键相同或不同的独立特典', () async {
    _add(source);
    _addExtra(source, 'a', 'pv1');
    _addExtra(source, 'b', 'pv2');
    _addExtra(source, 'c', 'pv3', key: 'extra:pv:3');
    for (var i = 0; i < 2; i++) {
      await _apply(source, target);
      expect(target.library.episodes.listAll(), hasLength(4));
      expect(_extraFiles(target), {'pv1.mkv': 'a', 'pv2.mkv': 'b', 'pv3.mkv': 'c'});
    }
    final local = LibraryCatalogSyncSlice(libraryDb: target.library);
    final remote = LibraryCatalogSyncSlice(libraryDb: source.library);
    final plan = local.planMerge(
      local: await local.exportSlice(localDeviceId: 'target'),
      remote: await remote.exportSlice(localDeviceId: 'source'),
    );
    expect(plan.hasChanges, isFalse);
  });

  test('同址源与作品重映射后，跨端编号不同的特典仅按相同文件对齐', () async {
    _add(target);
    _addExtra(target, 'localA', 'pv1');
    _addExtra(target, 'localB', 'pv2');
    _add(source, source: 'remote', work: 'other', episode: 'main');
    for (final file in ['pv1', 'pv3']) {
      _addExtra(source, 'other$file', file, source: 'remote', work: 'other', variant: 'v$file');
    }
    await _apply(source, target);
    await _apply(source, target);
    expect(target.library.episodes.listAll(), hasLength(4));
    expect(_extraFiles(target), {'pv1.mkv': 'localA', 'pv2.mkv': 'localB', 'pv3.mkv': 'otherpv3'});
    await _apply(target, source);
    expect(source.library.episodes.listAll(), hasLength(4));
    expect(_extraFiles(source), {'pv1.mkv': 'otherpv1', 'pv2.mkv': 'localB', 'pv3.mkv': 'otherpv3'});
  });

  for (final first in ['a', 'z']) {
    test('重新导入完整目录修复先前合并到 $first 的特典，反向同步不会误绑', () async {
      _add(source);
      _add(target);
      _addExtra(source, first, 'pv1');
      _addExtra(source, 'b', 'pv2');
      _addExtra(target, first, 'pv1');
      _addExtra(target, first, 'pv2', workLocked: true);
      final expected = {'pv1.mkv': first, 'pv2.mkv': 'b'};
      final full = LibraryCatalogSyncSlice(libraryDb: source.library);
      final reverse = full.planMerge(
        local: await full.exportSlice(localDeviceId: 'source'),
        remote: await LibraryCatalogSyncSlice(libraryDb: target.library).exportSlice(localDeviceId: 'target'),
      );
      final file = reverse.planData.variantsToUpsert.singleWhere((v) => v.id == 'pv2');
      expect(file.episodeId, 'b');
      expect(file.workLocked, isTrue);
      await _apply(source, target);
      await _apply(source, target);
      expect(target.library.episodes.listAll(), hasLength(3));
      expect(_extraFiles(target), expected);
      expect(target.library.mediaVariants.listAll().singleWhere((v) => v.id.value == 'pv2').workLocked, isTrue);
    });
  }

  test('补回同名特典时仍尊重本机手动映射和更新的关系', () async {
    _add(source);
    _add(target);
    _addExtra(source, 'a', 'pv1');
    _addExtra(source, 'b', 'pv2');
    _addExtra(source, 'c', 'pv3');
    _addExtra(target, 'a', 'pv1');
    _addExtra(target, 'a', 'pv2', locked: true);
    _addExtra(target, 'a', 'pv3', time: 2000);
    await _apply(source, target);
    expect(target.library.episodes.listAll(), hasLength(4));
    expect(_extraFiles(target), {'pv1.mkv': 'a', 'pv2.mkv': 'a', 'pv3.mkv': 'a'});
  });

  for (final kind in _Kind.values) {
    test('同内容新版本到达后，旧设备的删除标记不能删除 $kind', () async {
      _add(target);
      _add(source, time: 5000);
      await _apply(source, target);
      final stale = KonataDatabaseBundle.openInMemory();
      addTearDown(stale.close);
      _add(stale, removed: kind, time: 3000);
      await _apply(stale, target);
      _checkActive(target);
    });
  }

  for (final locked in [true, false]) {
    test('智能合并保留本机锁定自定义图，未锁定图仍接受新远程图，锁定 $locked', () async {
      const work = WorkId.trusted('work');
      final custom = ArtworkRef.localCustom(localPath: 'photos/private.jpg', locked: locked);
      const remote = ArtworkRef.remote(source: ArtworkSource.tmdb, uri: '/remote.jpg');
      for (final db in [source, target]) {
        final incoming = identical(db, source);
        final art = incoming ? remote : custom;
        db.library.works.upsert(
          WorkRecord(
            id: work,
            title: incoming ? '已修正' : '原名',
            posterRef: art,
            backdropRef: art,
            portraitBackdropRef: art,
            logoRef: art,
            updatedAtMs: incoming ? 5000 : 1000,
          ),
        );
      }
      await _apply(source, target);
      await _apply(source, target);
      final row = target.library.works.listVisible().single;
      expect(row.title, '已修正');
      final chosen = locked ? custom : remote;
      expect([row.posterRef, row.backdropRef, row.portraitBackdropRef, row.logoRef], everyElement(chosen));
      final slice = LibraryCatalogSyncSlice(libraryDb: target.library);
      final local = await slice.exportSlice(localDeviceId: 'local');
      expect(local.data.toString(), isNot(contains('private.jpg')));
      final other = await LibraryCatalogSyncSlice(libraryDb: source.library).exportSlice(localDeviceId: 'source');
      expect(slice.planMerge(local: local, remote: other).hasChanges, isFalse);
    });
  }

  for (final mode in KonataRestoreMode.values) {
    for (final missing in ['媒体源', '忽略目录所属源', '剧集所属作品', '作品所属系列', '空文件路径']) {
      test('预览 $mode 拦截缺少$missing 的目录，不能悄悄丢掉部分文件', () async {
        _add(source);
        _add(target);
        final src = LibraryCatalogSyncSlice(libraryDb: source.library);
        final dst = LibraryCatalogSyncSlice(libraryDb: target.library);
        final remote = await src.exportSlice(localDeviceId: 'a');
        final local = await dst.exportSlice(localDeviceId: 'b');
        switch (missing) {
          case '媒体源':
            (remote.data['mediaSources'] as List).clear();
          case '忽略目录所属源':
            (remote.data['ignoredFolders'] as List).add({
              'id': 'old',
              'sourceId': 'missing',
              'relativePath': '跳过此处',
              'createdAtMs': 100,
              'updatedAtMs': 100,
            });
          case '剧集所属作品':
            (remote.data['works'] as List).clear();
            (remote.data['variants'] as List).clear();
          case '作品所属系列':
            (remote.data['seriesGroups'] as List).clear();
          case '空文件路径':
            ((remote.data['variants'] as List).single as Map)['relativePath'] = ' ';
        }
        expect(
          () => mode == KonataRestoreMode.overwrite
              ? dst.planOverwrite(local: local, remote: remote)
              : dst.planMerge(local: local, remote: remote),
          throwsFormatException,
        );
        _checkActive(target);
      });
    }
  }

  for (final removed in _Kind.values) {
    for (final oldId in ['a-0', 'z-0']) {
      test('同一快照中已移除的 $removed 不可遮蔽仍在使用的记录，旧编号 $oldId', () async {
        _add(
          source,
          source: removed == _Kind.source ? oldId : 'source',
          series: removed == _Kind.series ? oldId : 'series',
          work: removed == _Kind.work ? oldId : 'work',
          episode: removed == _Kind.episode ? oldId : 'ep',
          variant: removed == _Kind.variant ? oldId : 'file',
          removed: removed,
          time: 5000,
        );
        _add(source);
        _checkActive(source);
        await _apply(source, target);
        _checkActive(target);
        await _apply(source, target);
        _checkActive(target);
        await _apply(target, source);
        _checkActive(source);
      });
    }
  }

  for (final existing in ['prior', 'other']) {
    test('合并前先保留精确编号，再对齐不同设备的有效作品，已有编号 $existing', () async {
      _add(target, work: existing, episode: 'prior-ep', variant: 'local-file');
      _add(source, work: 'prior', removed: _Kind.work, time: 5000);
      _add(source, work: 'survivor');
      await _apply(source, target);
      _checkActive(target);
      await _apply(source, target);
      _checkActive(target);
      await _apply(target, source);
      _checkActive(source);
    });
  }

  test('跨作品分集主键和备用编号都被占用时必须拒绝，不能篡改无关分集', () async {
    _add(source);
    final unrelated = WorkId('other');
    target.library.works.upsert(WorkRecord(id: unrelated, title: '别的作品'));
    for (final key in ['ep', 'work::ep']) {
      target.library.episodes.upsert(
        EpisodeRecord(id: EpisodeId(key), workId: unrelated, seasonNumber: 1, episodeNumber: 2),
      );
    }
    await expectLater(_apply(source, target), throwsFormatException);
    expect(target.library.episodes.listAll().map((e) => e.workId), [unrelated, unrelated]);
    expect(target.library.mediaVariants.listAll(), isEmpty);
  });

  test('只有一条独立删除记录时仍按版本同步到不同编号的同一作品', () async {
    _add(target, work: 'other');
    _add(source, work: 'prior', removed: _Kind.work, time: 5000);
    await _apply(source, target);
    expect(target.library.works.listVisible(), isEmpty);
    expect(target.library.mediaVariants.listAll(), isEmpty);
  });

  for (final overwrite in [false, true]) {
    for (final (kind, location) in [
      (MediaSourceKind.webdav, 'https://nas.invalid/dav'),
      (MediaSourceKind.smb, 'smb://nas.invalid/share'),
    ]) {
      test('同址 $kind 同步标签后仍可使用本机绑定，覆盖 $overwrite', () async {
        final credentials = SourceCredentialStore(storage: InMemorySecureStorage());
        final sourceId = SourceId('local');
        final connection = MediaSourceView(
          id: sourceId,
          kind: kind,
          label: '原名',
          location: '$location/',
          username: 'deviceB',
        );
        MediaSourceView? current(SourceId id) {
          final row = target.library.mediaSources.findById(id);
          if (row == null) return null;
          return MediaSourceView(
            id: id,
            kind: row.kind,
            label: row.label,
            location: row.location,
            username: row.username,
          );
        }

        await credentials.publishSource(
          next: connection,
          previous: null,
          currentSource: current,
          password: 'fixture-only',
          publish: () async {
            target.library.mediaSources.upsert(
              MediaSourceRecord(
                id: sourceId,
                kind: kind,
                label: connection.label,
                location: connection.location,
                username: connection.username,
                updatedAtMs: 1,
              ),
            );
          },
        );
        source.library.mediaSources.upsert(
          MediaSourceRecord(
            id: SourceId('remote'),
            kind: kind,
            label: '更新名称',
            location: location,
            username: 'deviceA',
            updatedAtMs: 2,
          ),
        );
        await _apply(source, target, overwrite: overwrite);
        final next = current(sourceId)!;
        expect(next.label, '更新名称');
        expect(await credentials.readForSource(next, currentSource: current), 'fixture-only');
        expect(next.username, connection.username);
        expect(next.location, connection.location);
      });
    }
    for (final (kind, location) in [
      (MediaSourceKind.webdav, 'https://example.invalid/media'),
      (MediaSourceKind.local, 'content://android.fixture/tree/series'),
      (MediaSourceKind.local, '/storage/emulated/0/series'),
      (MediaSourceKind.cloudDrive, 'openlist://account_01/series'),
    ]) {
      test('目录 $location 的两个仅大小写不同的文件各自保留，覆盖 $overwrite', () async {
        _add(source, kind: kind, location: location);
        _add(source, kind: kind, location: location, variant: 'other', path: 'show/EP01.mkv');
        _add(target, source: 'target', kind: kind, location: location, variant: 'main');
        await _apply(source, target, overwrite: overwrite);
        await _apply(source, target);
        expect(
          target.library.mediaVariants.listAll().map((v) => v.relativePath),
          unorderedEquals([_path, 'show/EP01.mkv']),
        );
      });
    }
  }
}
