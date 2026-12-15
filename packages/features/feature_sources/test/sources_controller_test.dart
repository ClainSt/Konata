import 'dart:async';
import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_sources/feature_sources.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

class _FakeGateway implements MediaSourceGateway {
  _FakeGateway({
    this.testConnectionError,
    this.probeException,
    this.closeError,
    this.entries = const <RemoteEntry>[],
  });

  final String? testConnectionError;
  final Object? probeException;
  final Object? closeError;
  final List<RemoteEntry> entries;
  int listCalls = 0;
  int closeCalls = 0;

  @override
  Future<void> close() async {
    closeCalls++;
    if (closeError != null) throw closeError!;
  }

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    listCalls++;
    return entries;
  }

  @override
  Future<String?> readTextFile(
    String relativePath, {
    int maxBytes = 256 * 1024,
  }) async => null;

  @override
  Future<String?> testConnection() async {
    if (probeException != null) throw probeException!;
    return testConnectionError;
  }
}

class _FakeGatewayFactory implements MediaSourceGatewayFactoryPort {
  _FakeGatewayFactory(this._builder);

  final MediaSourceGateway Function(
    MediaSourceView source,
    String? passwordOverride,
    bool clearPassword,
  )
  _builder;

  String? lastPasswordOverride;

  @override
  Future<MediaSourceGateway> create(
    MediaSourceView source, {
    String? passwordOverride,
    bool clearPassword = false,
  }) async {
    lastPasswordOverride = passwordOverride;
    return _builder(source, passwordOverride, clearPassword);
  }
}

class _FailingDeleteCredentialStore extends SourceCredentialStore {
  const _FailingDeleteCredentialStore({required super.storage});

  @override
  Future<void> deletePassword(String sourceId) async {
    throw StateError('synthetic-sensitive-error-value');
  }
}

void main() {
  late KonataDatabaseBundle db;
  late InMemorySecureStorage secureStorage;
  late SourceCredentialStore credentialStore;
  late ScopedPrefsStore prefs;
  late InMemoryDomainEventBus eventBus;

  setUp(() {
    db = KonataDatabaseBundle.openInMemory();
    secureStorage = InMemorySecureStorage();
    credentialStore = SourceCredentialStore(storage: secureStorage);
    prefs = ScopedPrefsStore(db.userState);
    eventBus = InMemoryDomainEventBus();
  });

  tearDown(() async {
    await eventBus.dispose();
    await db.close();
  });

  test('取消忽略按媒体源和目录匹配历史映射主键并保留墓碑', () async {
    const local = SourceId.trusted('local-ignore-source');
    const other = SourceId.trusted('other-ignore-source');
    for (final source in [local, other]) {
      db.library.mediaSources.upsert(
        MediaSourceRecord(
          id: source,
          kind: MediaSourceKind.webdav,
          label: source.value,
          location: 'https://fixture.invalid/${source.value}',
          updatedAtMs: 1000,
        ),
      );
    }
    void put(String id, SourceId source, String path, {int? deleted}) {
      db.library.ignoredFolders.upsert(
        IgnoredFolderRecord(
          id: id,
          canonicalKey: id,
          sourceId: source,
          relativePath: path,
          createdAtMs: 1000,
          updatedAtMs: 2000,
          sourceDeviceId: 'remote',
          deletedAtMs: deleted,
        ),
      );
    }

    put('legacy-foreign::SP', local, 'SP');
    put('local-ignore-source::SP', local, 'SP');
    put('old-tombstone::SP', local, 'SP', deleted: 1500);
    put('local-ignore-source::SP2', local, 'SP2');
    put('other-ignore-source::SP', other, 'SP');

    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: _FakeGatewayFactory((_, _, _) => _FakeGateway()),
      eventBus: eventBus,
      scopedPrefs: prefs,
      nowMs: () => 5000,
      sourceDeviceId: 'local',
    );
    addTearDown(controller.dispose);

    final events = <List<String>>[];
    final sub = controller.watchIgnoredFolders(local.value).listen(events.add);
    addTearDown(sub.cancel);
    final indexed = <List<String>>[];
    final stream = controller.watchIgnoredFolderIndex().listen((index) {
      final paths = index[local.value];
      expect(index[local.value], same(paths));
      expect(index[other.value], ['SP']);
      indexed.add(paths);
    });
    addTearDown(stream.cancel);
    await Future<void>.delayed(Duration.zero);
    expect(events.single, ['SP', 'SP', 'SP2']);
    expect(indexed.single, events.single);
    expect(indexed.single.clear, throwsUnsupportedError);
    expect(events.single.clear, throwsUnsupportedError);
    put('other-ignore-source::SP', other, 'SP');
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(2));
    expect(events.last, same(events.first));
    expect(indexed, hasLength(2));
    expect(indexed.last, same(indexed.first));
    await controller.removeIgnoredFolder(local.value, 'SP');
    await Future<void>.delayed(Duration.zero);
    expect(events.last, ['SP2']);
    expect(events.first, ['SP', 'SP', 'SP2']);
    final localRows = db.library.ignoredFolders.listBySource(
      local,
      includeDeleted: true,
    );
    final changed = localRows.where(
      (row) => row.relativePath == 'SP' && row.id != 'old-tombstone::SP',
    );
    expect(changed.length, 2);
    expect(changed.every((row) => row.deletedAtMs == 5000), isTrue);
    expect(changed.every((row) => row.updatedAtMs == 5000), isTrue);
    expect(changed.every((row) => row.sourceDeviceId == 'local'), isTrue);
    expect(changed.every((row) => row.createdAtMs == 1000), isTrue);
    expect(
      localRows.singleWhere((row) => row.id == 'old-tombstone::SP').deletedAtMs,
      1500,
    );
    expect(
      db.library.ignoredFolders
          .listBySource(local)
          .map((row) => row.relativePath),
      ['SP2'],
    );
    expect(
      db.library.ignoredFolders.listBySource(other).single.relativePath,
      'SP',
    );
    put('local-ignore-source::SP2', local, 'SP3');
    await Future<void>.delayed(Duration.zero);
    expect(events.last, ['SP3']);
    expect(indexed, events);
  });

  test('1246 项大目录往返复用同一浏览网关，关闭后重新读取', () async {
    final gateways = <_FakeGateway>[];
    final entries = List.generate(
      1246,
      (i) => RemoteEntry(
        name: 'Anime $i',
        relativePath: 'Anime $i',
        isDirectory: true,
        size: 0,
      ),
    );
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      eventBus: eventBus,
      scopedPrefs: prefs,
      gatewayFactory: _FakeGatewayFactory((source, pwd, clear) {
        final gateway = _FakeGateway(entries: entries);
        gateways.add(gateway);
        return gateway;
      }),
    );
    addTearDown(controller.dispose);
    Future<SourceDirectoryBrowseSession> open() =>
        controller.openDirectoryBrowseSession(
          kind: MediaSourceKind.cloudDrive,
          location: 'guangyapan://account_fixture',
        );
    final session = await open();
    addTearDown(session.close);
    final first = await session.listDirectory('Anime', includeFiles: true);
    await session.listDirectory('', includeFiles: true);
    final cached = await session.listDirectory('Anime', includeFiles: true);
    expect(first.length, 1246);
    expect(identical(first, cached), isTrue);
    expect(gateways.length, 1);
    expect(gateways.single.listCalls, 2);
    await session.close();
    expect(gateways.single.closeCalls, 1);
    await expectLater(session.listDirectory('Anime'), throwsStateError);
    final refreshed = await open();
    addTearDown(refreshed.close);
    expect(
      (await refreshed.listDirectory('Anime', includeFiles: true)).length,
      1246,
    );
    expect(gateways.length, 2);
    expect(gateways.last.listCalls, 1);
  });

  test('目录浏览缓存受条目和目录数量限制', () async {
    final gateway = _FakeGateway(
      entries: List.generate(
        1246,
        (i) => RemoteEntry(
          name: 'Anime $i',
          relativePath: 'Anime $i',
          isDirectory: true,
          size: 0,
        ),
      ),
    );
    final session = SourceDirectoryBrowseSession(gateway);
    addTearDown(session.close);
    for (var i = 0; i < 10; i++) {
      await session.listDirectory('folder$i', includeFiles: true);
    }
    expect(gateway.listCalls, 10);
    await session.listDirectory('folder9', includeFiles: true);
    expect(gateway.listCalls, 10);
    await session.listDirectory('folder0', includeFiles: true);
    expect(gateway.listCalls, 11);
  });

  test('媒体源校验拒绝无效地址并隔离凭据（密码绝不写入 SQLite）', () async {
    final gatewayFactory = _FakeGatewayFactory(
      (source, pwd, clear) => _FakeGateway(),
    );
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: gatewayFactory,
      eventBus: eventBus,
      scopedPrefs: prefs,
      nowMs: () => 1000,
    );
    addTearDown(controller.dispose);

    final autoLabel = await controller.saveSource(
      kind: MediaSourceKind.local,
      label: '   ',
      location: 'D:/Anime',
    );
    expect(autoLabel.success, isTrue);
    expect(autoLabel.source!.label, '本地目录');

    final badWebDav = await controller.saveSource(
      kind: MediaSourceKind.webdav,
      label: '网盘',
      location: 'ftp://example.com/dav',
    );
    expect(badWebDav.success, isFalse);

    final badSmb = await controller.saveSource(
      kind: MediaSourceKind.smb,
      label: '局域网',
      location: 'smb://192.168.1.2/../secret',
    );
    expect(badSmb.success, isFalse);

    final events = <MediaSourceChangedEvent>[];
    final sub = eventBus.on<MediaSourceChangedEvent>().listen(events.add);
    addTearDown(() => unawaited(sub.cancel()));

    final created = await controller.saveSource(
      kind: MediaSourceKind.webdav,
      label: '极空间 WebDAV',
      location: 'https://nas.local:5006/anime/',
      username: 'otaku',
      password: 'top-secret-password',
    );
    expect(created.success, isTrue);
    final src = created.source!;

    expect(await controller.readSavedPassword(src.id), 'top-secret-password');
    final sqliteRows = db.library.engine.select(
      'SELECT * FROM media_sources WHERE id = ?;',
      <Object?>[src.id],
    );
    expect(sqliteRows.length, 1);
    expect(sqliteRows.first.values.join('|'), isNot(contains('top-secret')));

    final dup = await controller.saveSource(
      kind: MediaSourceKind.webdav,
      label: '重复网盘',
      location: 'https://nas.local:5006/anime',
    );
    expect(dup.success, isFalse);

    await controller.saveSource(
      existingId: src.id,
      kind: MediaSourceKind.webdav,
      label: '极空间新版',
      location: src.location,
      username: 'otaku2',
      password: '',
    );
    expect(await controller.readSavedPassword(src.id), 'top-secret-password');

    await controller.saveSource(
      existingId: src.id,
      kind: MediaSourceKind.webdav,
      label: '极空间匿名版',
      location: src.location,
      clearPassword: true,
    );
    expect(await controller.readSavedPassword(src.id), isNull);

    await Future<void>.delayed(Duration.zero);
    expect(events.map((e) => e.reason), ['created', 'updated', 'updated']);
  });

  for (final change in ['改名', '密码', '改址']) {
    test('同一毫秒提交$change后，拒绝旧表单再次保存或删除', () async {
      final controller = SourcesController(
        databases: db,
        credentialStore: credentialStore,
        gatewayFactory: _FakeGatewayFactory((_, _, _) => _FakeGateway()),
        eventBus: eventBus,
        scopedPrefs: prefs,
        nowMs: () => 10,
      );
      addTearDown(controller.dispose);
      final original = (await controller.saveSource(
        kind: MediaSourceKind.webdav,
        label: '初始',
        location: 'https://fixture.invalid/a',
        password: 'old',
      )).source!;
      final events = <MediaSourceChangedEvent>[];
      final sub = eventBus.on<MediaSourceChangedEvent>().listen(events.add);
      addTearDown(sub.cancel);
      final first = await controller.saveSource(
        existingId: original.id,
        expectedSource: original,
        kind: original.kind,
        label: change == '改名' ? '新名称' : original.label,
        location: change == '改址'
            ? 'https://fixture.invalid/b'
            : original.location,
        password: 'first',
      );
      expect(first.success, isTrue);
      expect(first.source!.updatedAtMs, greaterThan(original.updatedAtMs));
      final stale = await controller.saveSource(
        existingId: original.id,
        expectedSource: original,
        kind: original.kind,
        label: '过期名称',
        location: original.location,
        password: 'late',
      );
      expect(stale.success, isFalse);
      expect(stale.errorMessage, contains('媒体源已变化'));
      await expectLater(
        controller.deleteSource(original.id, expectedSource: original),
        throwsStateError,
      );
      expect(await controller.readSavedPassword(original.id), 'first');
      final saved = (await StorageScrapeRepository(
        db,
      ).findSourceById(original.id))!;
      expect(saved.label, first.source!.label);
      expect(saved.location, first.source!.location);
      await Future<void>.delayed(Duration.zero);
      expect(events.map((x) => x.reason), ['updated']);
      final result = await controller.deleteSource(
        original.id,
        expectedSource: saved,
      );
      expect(result.cleanupComplete, isTrue);
      expect(await controller.readSavedPassword(original.id), isNull);
    });
  }

  test('同个来源并发编辑时只发布首次提交的凭据及配置', () async {
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: _FakeGatewayFactory((_, _, _) => _FakeGateway()),
      eventBus: eventBus,
      scopedPrefs: prefs,
      nowMs: () => 10,
    );
    addTearDown(controller.dispose);
    final original = (await controller.saveSource(
      kind: MediaSourceKind.webdav,
      label: '初始',
      location: 'https://fixture.invalid/a',
      password: 'old',
    )).source!;
    final results = await Future.wait([
      for (var i = 0; i < 4; i++)
        controller.saveSource(
          existingId: original.id,
          expectedSource: original,
          kind: original.kind,
          label: '编辑$i',
          location: original.location,
          password: 'value-$i',
        ),
    ]);
    expect(results.where((result) => result.success), hasLength(1));
    expect(results.first.success, isTrue);
    expect(await controller.readSavedPassword(original.id), 'value-0');
    expect(
      (await StorageScrapeRepository(db).findSourceById(original.id))!.label,
      '编辑0',
    );
  });

  for (final same in [true, false]) {
    test(same ? '同时新建同地址来源只保留一次提交' : '同时新建不同地址的自动名称各自唯一', () async {
      final controller = SourcesController(
        databases: db,
        credentialStore: credentialStore,
        gatewayFactory: _FakeGatewayFactory((_, _, _) => _FakeGateway()),
        eventBus: eventBus,
        scopedPrefs: prefs,
        nowMs: () => 1000,
      );
      addTearDown(controller.dispose);
      final events = <MediaSourceChangedEvent>[];
      final sub = eventBus.on<MediaSourceChangedEvent>().listen(events.add);
      addTearDown(sub.cancel);
      final results = await Future.wait([
        for (var i = 0; i < 4; i++)
          controller.saveSource(
            kind: MediaSourceKind.webdav,
            label: '',
            location: same
                ? 'https://fixture.invalid/dav'
                : 'https://fixture.invalid/dav$i',
            username: 'demo',
            password: 'value-$i',
          ),
      ]);
      await Future<void>.delayed(Duration.zero);
      final sources = await StorageScrapeRepository(db).getMediaSources();
      expect(sources, hasLength(same ? 1 : 4));
      expect(sources.map((s) => s.label).toSet(), hasLength(sources.length));
      expect(results.where((res) => res.success), hasLength(sources.length));
      expect(events, hasLength(sources.length));
      for (final (i, res) in results.indexed) {
        if (!res.success) {
          expect(res.errorMessage, contains('相同地址'));
          continue;
        }
        expect(await controller.readSavedPassword(res.source!.id), 'value-$i');
      }
    });
  }

  test('媒体源改址提交失败保留旧凭据，草稿禁止借用旧认证', () async {
    final gateways = <MediaSourceView>[];
    final factory = _FakeGatewayFactory((source, password, clear) {
      gateways.add(source);
      return _FakeGateway();
    });
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: factory,
      eventBus: eventBus,
      scopedPrefs: prefs,
    );
    addTearDown(controller.dispose);
    final created = await controller.saveSource(
      kind: MediaSourceKind.webdav,
      label: '旧源',
      location: 'https://old.fixture.invalid/dav',
      username: 'fixture-user',
      password: 'fixture-old-password',
    );
    expect(created.success, isTrue);
    final old = created.source!;
    const nextLocation = 'https://next.fixture.invalid/dav';
    final denied = await controller.testConnection(
      sourceId: old.id,
      kind: old.kind,
      location: nextLocation,
      username: old.username,
    );
    expect(denied.success, isFalse);
    expect(gateways, isEmpty);
    await expectLater(
      controller.openDirectoryBrowseSession(
        sourceId: old.id,
        kind: old.kind,
        location: nextLocation,
        username: old.username,
      ),
      throwsA(isA<SourceAccessException>()),
    );
    final explicit = await controller.testConnection(
      sourceId: old.id,
      kind: old.kind,
      location: nextLocation,
      username: old.username,
      password: 'fixture-new-password',
    );
    expect(explicit.success, isTrue);
    expect(factory.lastPasswordOverride, 'fixture-new-password');
    expect(await controller.readSavedPassword(old.id), 'fixture-old-password');
    db.library.engine.execute("""
      CREATE TRIGGER reject_source_edit BEFORE UPDATE ON media_sources
      BEGIN SELECT RAISE(ABORT, '夹具媒体源提交失败'); END;
    """);
    final failed = await controller.saveSource(
      existingId: old.id,
      kind: old.kind,
      label: '新源',
      location: nextLocation,
      username: old.username,
      password: 'fixture-new-password',
    );
    expect(failed.success, isFalse);
    expect(
      db.library.mediaSources.findById(SourceId.trusted(old.id))!.location,
      old.location,
    );
    expect(await controller.readSavedPassword(old.id), 'fixture-old-password');
    db.library.engine.execute('DROP TRIGGER reject_source_edit');
    final changed = await controller.saveSource(
      existingId: old.id,
      kind: old.kind,
      label: '新源',
      location: nextLocation,
      username: old.username,
      password: 'fixture-new-password',
    );
    expect(changed.success, isTrue);
    expect(await controller.readSavedPassword(old.id), 'fixture-new-password');
    final actual = MediaSourceGatewayFactory(
      credentialStore: credentialStore,
      currentSource: (id) => db.library.mediaSources.findById(id)?.toReadView(),
    );
    await expectLater(
      actual.create(
        MediaSourceView(
          id: SourceId.trusted(old.id),
          kind: old.kind,
          label: old.label,
          location: old.location,
          username: old.username,
        ),
      ),
      throwsA(isA<SourceAccessException>()),
    );
    final fresh =
        await actual.create(
              db.library.mediaSources
                  .findById(SourceId.trusted(old.id))!
                  .toReadView(),
            )
            as WebDavSourceGateway;
    addTearDown(fresh.close);
    expect(fresh.password == 'fixture-new-password', isTrue);
  });
  test('光鸭新源需授权且不保存普通密码，编辑禁止替换绑定', () async {
    var authorized = false;
    final gatewayFactory = _FakeGatewayFactory((source, pwd, clear) {
      expect(source.username, isNull);
      expect(pwd, isNull);
      return _FakeGateway(testConnectionError: authorized ? null : '本机未授权');
    });
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: gatewayFactory,
      eventBus: eventBus,
      scopedPrefs: prefs,
    );
    addTearDown(controller.dispose);
    final denied = await controller.saveSource(
      kind: MediaSourceKind.cloudDrive,
      label: '光鸭',
      location: 'guangyapan://account_a',
    );
    expect(denied.success, isFalse);
    expect(await StorageScrapeRepository(db).getMediaSources(), isEmpty);
    authorized = true;
    final added = await controller.saveSource(
      kind: MediaSourceKind.cloudDrive,
      label: '光鸭',
      location: 'guangyapan://account_a',
      username: 'should-not-save',
      password: 'should-not-save',
    );
    expect(added.success, isTrue);
    final id = added.source!.id;
    expect(added.source!.username, isNull);
    expect(await controller.readSavedPassword(id), isNull);
    final rebound = await controller.saveSource(
      existingId: id,
      kind: MediaSourceKind.cloudDrive,
      label: '替换绑定',
      location: 'guangyapan://account_b',
    );
    expect(rebound.success, isFalse);
    final converted = await controller.saveSource(
      existingId: id,
      kind: MediaSourceKind.local,
      label: '替换类型',
      location: 'D:/Anime',
    );
    expect(converted.success, isFalse);
    final edited = await controller.saveSource(
      existingId: id,
      kind: MediaSourceKind.cloudDrive,
      label: '新名称',
      location: 'guangyapan://account_a',
    );
    expect(edited.success, isTrue);
    expect(edited.source!.label, '新名称');
  });

  test('云盘留空自动编号，保留已有名称与账号地址', () async {
    final repo = StorageScrapeRepository(db);
    const legacyId =
        'gya_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'legacy_cloud',
        kind: MediaSourceKind.cloudDrive,
        label: legacyId,
        location: 'guangyapan://$legacyId',
      ),
    );
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: _FakeGatewayFactory(
        (source, pwd, clear) => _FakeGateway(),
      ),
      eventBus: eventBus,
      scopedPrefs: prefs,
    );
    addTearDown(controller.dispose);
    for (var i = 2; i <= 3; i++) {
      final result = await controller.saveSource(
        kind: MediaSourceKind.cloudDrive,
        label: ' ',
        location: 'guangyapan://account_$i',
      );
      expect(result.success, isTrue);
      expect(result.source!.label, '光鸭云盘$i');
    }
    final custom = await controller.saveSource(
      kind: MediaSourceKind.cloudDrive,
      label: '收藏归档',
      location: 'guangyapan://account_custom',
    );
    expect(custom.source!.label, '收藏归档');
    final sources = await repo.getMediaSources();
    expect(sources.firstWhere((s) => s.id == 'legacy_cloud').label, legacyId);
    expect(
      sources.firstWhere((s) => s.id == 'legacy_cloud').location,
      'guangyapan://$legacyId',
    );
    final next = await controller.saveSource(
      kind: MediaSourceKind.cloudDrive,
      label: '',
      location: 'guangyapan://account_next',
    );
    expect(next.source!.label, '光鸭云盘4');
  });

  test('所有协议留空名称按类型编号', () async {
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: _FakeGatewayFactory(
        (source, pwd, clear) => _FakeGateway(),
      ),
      eventBus: eventBus,
      scopedPrefs: prefs,
    );
    addTearDown(controller.dispose);
    for (final (kind, label, first, second) in [
      (MediaSourceKind.local, '本地目录', 'D:/Alpha', 'D:/Beta'),
      (
        MediaSourceKind.webdav,
        'WebDAV',
        'http://example.test/a',
        'http://example.test/b',
      ),
      (
        MediaSourceKind.smb,
        'SMB',
        'smb://example.test/a',
        'smb://example.test/b',
      ),
      (
        MediaSourceKind.cloudDrive,
        '光鸭云盘',
        'guangyapan://account_alpha',
        'guangyapan://account_beta',
      ),
    ]) {
      final a = await controller.saveSource(
        kind: kind,
        label: '',
        location: first,
      );
      final b = await controller.saveSource(
        kind: kind,
        label: ' ',
        location: second,
      );
      expect(a.source?.label, label);
      expect(b.source?.label, '${label}2');
    }
  });

  test('连通性测试保留探测失败原因，独立报告释放失败', () async {
    for (final gateway in [
      _FakeGateway(
        testConnectionError: '认证被拒绝 password=mySecret123',
        closeError: StateError('释放失败 password=cleanupSecret'),
      ),
      _FakeGateway(
        probeException: StateError('认证被拒绝 password=mySecret123'),
        closeError: StateError('释放失败 password=cleanupSecret'),
      ),
      _FakeGateway(closeError: StateError('释放失败 password=cleanupSecret')),
    ]) {
      final controller = SourcesController(
        databases: db,
        credentialStore: credentialStore,
        eventBus: eventBus,
        gatewayFactory: _FakeGatewayFactory((_, _, _) => gateway),
      );
      try {
        final result = await controller.testConnection(
          kind: MediaSourceKind.webdav,
          location: 'https://dav.example.com/anime',
        );
        expect(result.success, isFalse);
        expect(result.message, contains('释放'));
        if (gateway.testConnectionError != null ||
            gateway.probeException != null) {
          expect(result.message, contains('认证被拒绝'));
        } else {
          expect(result.message, contains('连接成功'));
        }
        expect(result.message, isNot(contains('mySecret123')));
        expect(result.message, isNot(contains('cleanupSecret')));
        expect(gateway.closeCalls, 1);
      } finally {
        controller.dispose();
      }
    }
  });

  test('目录列举使用本地自然排序且忽略隐藏目录，连通测试自动脱敏密码', () async {
    final gatewayFactory = _FakeGatewayFactory(
      (source, pwd, clear) => _FakeGateway(
        testConnectionError: '连接超时 password=mySecret123',
        entries: const [
          RemoteEntry(
            name: '.Trash',
            relativePath: '.Trash',
            isDirectory: true,
          ),
          RemoteEntry(
            name: 'Season 10',
            relativePath: 'Season 10',
            isDirectory: true,
          ),
          RemoteEntry(
            name: 'Season 2',
            relativePath: 'Season 2',
            isDirectory: true,
          ),
          RemoteEntry(
            name: 'readme.txt',
            relativePath: 'readme.txt',
            isDirectory: false,
          ),
        ],
      ),
    );
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: gatewayFactory,
      eventBus: eventBus,
    );
    addTearDown(controller.dispose);

    final testRes = await controller.testConnection(
      kind: MediaSourceKind.webdav,
      location: 'https://dav.example.com/anime',
      password: 'mySecret123',
    );
    expect(testRes.success, isFalse);
    expect(testRes.message, isNot(contains('mySecret123')));
    expect(gatewayFactory.lastPasswordOverride, 'mySecret123');

    final dirs = await controller.listDirectory(
      kind: MediaSourceKind.webdav,
      location: 'https://dav.example.com/anime',
    );
    expect(dirs.map((d) => d.name), ['Season 2', 'Season 10']);

    final allEntries = await controller.listDirectory(
      kind: MediaSourceKind.webdav,
      location: 'https://dav.example.com/anime',
      includeFiles: true,
    );
    expect(allEntries.map((e) => e.name), [
      'Season 2',
      'Season 10',
      'readme.txt',
    ]);
  });

  test('来源统计仅复用订阅内稳定快照，按来源去重并排除作品与文件墓碑', () async {
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: _FakeGatewayFactory((_, _, _) => _FakeGateway()),
      eventBus: eventBus,
      scopedPrefs: prefs,
    );
    addTearDown(controller.dispose);
    final library = db.library;
    for (final id in ['a', 'b', 'empty']) {
      library.mediaSources.upsert(
        MediaSourceRecord(
          id: SourceId.trusted(id),
          kind: MediaSourceKind.local,
          label: id,
          location: 'D:/$id',
        ),
      );
    }
    void putWork(String id, ScrapeStatus status, {int? deleted}) {
      library.works.upsert(
        WorkRecord(
          id: WorkId.trusted(id),
          title: '同名作品',
          scrapeStatus: status,
          isManualLocked: id == 'first',
          deletedAtMs: deleted,
        ),
      );
    }

    void put(
      String id,
      String owner,
      String source,
      String path,
      AssetKind kind, {
      int? deleted,
    }) {
      library.mediaVariants.upsert(
        MediaVariantRecord(
          id: VariantId.trusted(id),
          workId: WorkId.trusted(owner),
          sourceId: SourceId.trusted(source),
          relativePath: path,
          fileName: id,
          fileSize: 42,
          assetKind: kind,
          deletedAtMs: deleted,
        ),
      );
    }

    putWork('first', ScrapeStatus.needsReview);
    putWork('second', ScrapeStatus.matched);
    putWork('gone', ScrapeStatus.needsReview, deleted: 1);
    putWork('no-files', ScrapeStatus.unmatched);
    put('movie', 'first', 'a', '同路.mkv', AssetKind.video);
    put('shared', 'second', 'a', '同路.mkv', AssetKind.video);
    put('scan', 'second', 'a', '同路.mkv', AssetKind.scanGallery);
    put('cd', 'second', 'a', 'CD', AssetKind.cdAlbum);
    put('other-case', 'second', 'a', 'cd', AssetKind.scanGallery);
    put('foreign', 'first', 'b', '同路.mkv', AssetKind.scanGallery);
    put('removed', 'no-files', 'empty', '旧视频', AssetKind.video, deleted: 1);
    put('ghost', 'gone', 'a', '已删除', AssetKind.video);

    final events = <Map<String, SourceLibraryStats>>[];
    final sub = controller.watchSourceStats().listen(events.add);
    addTearDown(sub.cancel);
    await Future<void>.delayed(Duration.zero);
    (int, int, int, int) counts(String source) {
      final entry = events.last[source]!;
      return (
        entry.workCount,
        entry.reviewCount,
        entry.videoCount,
        entry.totalFileCount,
      );
    }

    expect(events.single.keys, ['a', 'b']);
    expect(events.single.clear, throwsUnsupportedError);
    expect(counts('a'), (2, 1, 1, 3));
    expect(counts('b'), (1, 1, 0, 1));
    putWork('first', ScrapeStatus.matched);
    putWork('second', ScrapeStatus.needsReview);
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(3));
    expect(events[1], same(events[2]));
    expect(events[1], isNot(same(events[0])));
    expect(counts('a'), (2, 1, 1, 3));
    expect(counts('b'), (1, 0, 0, 1));

    put('movie', 'first', 'b', '同路.mkv', AssetKind.video);
    await Future<void>.delayed(Duration.zero);
    expect(counts('a'), (1, 1, 1, 3));
    expect(counts('b'), (1, 0, 1, 1));
    library.mediaVariants.softDelete(
      const VariantId.trusted('shared'),
      deletedAtMs: 2,
    );
    await Future<void>.delayed(Duration.zero);
    expect(counts('a'), (1, 1, 0, 3));
    final engine = library.engine;
    void changeStatus() => engine.execute(
      'UPDATE ${WorksSchema.table} SET ${WorksSchema.colScrapeStatus} = ? WHERE ${WorksSchema.colId} = ?',
      [ScrapeStatus.matched.name, 'second'],
    );
    void signal() => engine.changeBus.notifyTables(const {WorksSchema.table});
    final beforeTx = events.length;
    final committed = events.last;
    engine.execute('BEGIN');
    try {
      changeStatus();
      signal();
      await Future<void>.delayed(Duration.zero);
      // 写入方的待复核数确实变为零。面向来源页的统计流只能发布已提交的计数。
      expect(
        library.works.findById(const WorkId.trusted('second'))!.scrapeStatus,
        ScrapeStatus.matched,
      );
      expect(engine.readSnapshotToken, isNull);
      expect(events, hasLength(beforeTx));
      expect(counts('a'), (1, 1, 0, 3));
    } finally {
      engine.execute('ROLLBACK');
    }
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(beforeTx + 1));
    expect(events.last, same(committed));
    signal();
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(beforeTx + 2));
    expect(counts('a'), (1, 1, 0, 3));
    engine.execute('BEGIN');
    try {
      changeStatus();
      signal();
      await Future<void>.delayed(Duration.zero);
      expect(events, hasLength(beforeTx + 2));
      expect(counts('a'), (1, 1, 0, 3));
    } finally {
      engine.execute('COMMIT');
    }
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(beforeTx + 3));
    expect(counts('a'), (1, 0, 0, 3));
    changeStatus();
    signal();
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(beforeTx + 4));
    expect(counts('a'), (1, 0, 0, 3));
    putWork('second', ScrapeStatus.matched, deleted: 3);
    await Future<void>.delayed(Duration.zero);
    expect(events.last.keys, ['b']);
    expect(counts('b'), (1, 0, 1, 1));
    library.mediaVariants.softDelete(
      const VariantId.trusted('movie'),
      deletedAtMs: 4,
    );
    await Future<void>.delayed(Duration.zero);
    expect(counts('b'), (1, 0, 0, 1));
    final before = events.last;
    final count = events.length;
    put('foreign', 'first', 'b', '改名.mkv', AssetKind.scanGallery);
    await Future<void>.delayed(Duration.zero);
    expect(events, hasLength(count + 1));
    expect(events.last, same(before));
    put('foreign', 'first', 'a', '改名.mkv', AssetKind.scanGallery);
    await Future<void>.delayed(Duration.zero);
    expect(events.last.keys, ['a']);
    expect(counts('a'), (1, 0, 0, 1));
    put('booklet', 'first', 'a', '附册', AssetKind.scanGallery);
    await Future<void>.delayed(Duration.zero);
    expect(counts('a'), (1, 0, 0, 2));
    put('second-booklet', 'no-files', 'a', '附册', AssetKind.scanGallery);
    await Future<void>.delayed(Duration.zero);
    expect(counts('a'), (2, 0, 0, 2));
    // 单独一本附册不需要匹配。同一来源下补回有效视频后才显示未识别作品。
    put('video-back', 'no-files', 'a', '正片.mkv', AssetKind.video);
    await Future<void>.delayed(Duration.zero);
    expect(counts('a'), (2, 1, 1, 3));
    put('video-back', 'no-files', 'b', '正片.mkv', AssetKind.video);
    await Future<void>.delayed(Duration.zero);
    expect(counts('a'), (2, 0, 0, 2));
    expect(counts('b'), (1, 1, 1, 1));
    library.mediaVariants.softDelete(
      const VariantId.trusted('video-back'),
      deletedAtMs: 5,
    );
    await Future<void>.delayed(Duration.zero);
    expect(events.last.keys, ['a']);
    expect(counts('a'), (2, 0, 0, 2));
  });

  test('媒体源统计流准确聚合关联作品数、视频数与待复核条目数', () async {
    final gatewayFactory = _FakeGatewayFactory((_, _, _) => _FakeGateway());
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: gatewayFactory,
      eventBus: eventBus,
      scopedPrefs: prefs,
      nowMs: () => 2000,
    );
    addTearDown(controller.dispose);

    final created = await controller.saveSource(
      kind: MediaSourceKind.local,
      label: '统计验证盘',
      location: 'D:/StatsAnime',
    );
    final source = created.source!;

    final repo = StorageScrapeRepository(db);
    await repo.upsertWork(
      const Work(
        id: 'w_stats_1',
        title: '已匹配作品',
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await repo.upsertWork(
      const Work(
        id: 'w_stats_2',
        title: '待复核作品',
        scrapeStatus: ScrapeStatus.needsReview,
      ),
    );
    await repo.upsertMediaVariant(
      MediaVariant(
        id: 'v_stats_1',
        workId: 'w_stats_1',
        sourceId: source.id,
        relativePath: '01.mkv',
        fileName: '01.mkv',
        fileSize: 100,
      ),
    );
    await repo.upsertMediaVariant(
      MediaVariant(
        id: 'v_stats_2',
        workId: 'w_stats_2',
        sourceId: source.id,
        relativePath: '02.mkv',
        fileName: '02.mkv',
        fileSize: 200,
      ),
    );
    await repo.upsertMediaVariant(
      MediaVariant(
        id: 'v_stats_3',
        workId: 'w_stats_1',
        sourceId: source.id,
        relativePath: 'Scans/01.jpg',
        fileName: '01.jpg',
        fileSize: 50,
        assetKind: AssetKind.scanGallery,
      ),
    );

    final statsMap = await controller.watchSourceStats().first;
    final stats = statsMap[source.id];
    expect(stats, isNotNull);
    expect(stats!.workCount, 2);
    expect(stats.videoCount, 2);
    expect(stats.totalFileCount, 3);
    expect(stats.reviewCount, 1);
  });

  test('删除一个来源不误删除仍有其他来源的作品和分集', () async {
    final tempDir = Directory.systemTemp.createTempSync(
      'konata_source_shared_',
    );
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final original = File('${tempDir.path}/other.mkv')
      ..writeAsBytesSync([1, 2, 3]);
    final repo = StorageScrapeRepository(db, nowMs: () => 1000);
    for (final id in ['source_a', 'source_b']) {
      await repo.upsertMediaSource(
        MediaSource(
          id: id,
          kind: MediaSourceKind.local,
          label: id,
          location: '${tempDir.path}/$id',
        ),
      );
    }
    await repo.upsertWork(const Work(id: 'work_shared', title: '共享作品'));
    for (var i = 1; i <= 2; i++) {
      await repo.upsertEpisode(
        Episode(
          id: 'shared_ep_$i',
          workId: 'work_shared',
          seasonNumber: 1,
          episodeNumber: i,
        ),
      );
      await repo.upsertMediaVariant(
        MediaVariant(
          id: 'variant_a_$i',
          workId: 'work_shared',
          sourceId: 'source_a',
          episodeId: 'shared_ep_$i',
          relativePath: '$i.mkv',
          fileName: '$i.mkv',
          fileSize: 3,
        ),
      );
    }
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'variant_b_1',
        workId: 'work_shared',
        sourceId: 'source_b',
        episodeId: 'shared_ep_1',
        relativePath: 'other.mkv',
        fileName: 'other.mkv',
        fileSize: 3,
      ),
    );
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: _FakeGatewayFactory((_, _, _) => _FakeGateway()),
      eventBus: eventBus,
      scopedPrefs: prefs,
      nowMs: () => 5000,
    );
    addTearDown(controller.dispose);
    await controller.deleteSource('source_a');
    expect((await controller.listSources()).map((s) => s.id), ['source_b']);
    expect(await repo.findWorkById('work_shared'), isNotNull);
    expect((await repo.getEpisodesByWork('work_shared')).map((e) => e.id), [
      'shared_ep_1',
    ]);
    expect((await repo.getVariantsByWork('work_shared')).map((v) => v.id), [
      'variant_b_1',
    ]);
    expect(original.readAsBytesSync(), [1, 2, 3]);
  });

  test('关系提交后凭据清理异常不能阻断缓存清理及领域通知', () async {
    final repo = StorageScrapeRepository(db);
    await repo.upsertMediaSource(
      const MediaSource(
        id: 'source_cleanup',
        kind: MediaSourceKind.local,
        label: '隔离测试',
        location: 'isolated-source',
      ),
    );
    await repo.upsertWork(const Work(id: 'work_cleanup', title: '隔离作品'));
    await repo.upsertMediaVariant(
      const MediaVariant(
        id: 'variant_cleanup',
        sourceId: 'source_cleanup',
        workId: 'work_cleanup',
        relativePath: 'file.mkv',
        fileName: 'file.mkv',
        fileSize: 3,
      ),
    );
    await repo.saveScrapeCandidates('work_cleanup', const [
      ScrapeCandidateSummary(
        workId: 'work_cleanup',
        tmdbId: 101,
        mediaType: TmdbMediaType.tv,
        title: '隔离候选',
        score: 0.92,
        rank: 1,
        reasons: ['title_exact'],
      ),
    ]);
    final failingStore = _FailingDeleteCredentialStore(storage: secureStorage);
    await failingStore.savePassword('source_cleanup', 'isolated-credential');
    SourceScopePrefs.writeLastScannedAtMs(prefs, 'source_cleanup', 1000);
    final log = DiagnosticLogStore();
    final controller = SourcesController(
      databases: db,
      credentialStore: failingStore,
      gatewayFactory: _FakeGatewayFactory((_, _, _) => _FakeGateway()),
      eventBus: eventBus,
      scopedPrefs: prefs,
      diagnosticLog: log,
      nowMs: () => 5000,
    );
    addTearDown(controller.dispose);
    final sourceEvents = <MediaSourceChangedEvent>[];
    final workEvents = <LibraryWorkChangedEvent>[];
    final sourceSub = eventBus.on<MediaSourceChangedEvent>().listen(
      sourceEvents.add,
    );
    final workSub = eventBus.on<LibraryWorkChangedEvent>().listen(
      workEvents.add,
    );
    addTearDown(sourceSub.cancel);
    addTearDown(workSub.cancel);

    final result = await controller.deleteSource('source_cleanup');
    expect(result.cleanupComplete, isFalse);
    expect(result.failedCleanupSteps, {SourceDeletionCleanupStep.credentials});
    await Future<void>.delayed(Duration.zero);
    expect(await controller.listSources(), isEmpty);
    expect(await repo.getAllWorks(), isEmpty);
    expect(await repo.getScrapeCandidates('work_cleanup'), isEmpty);
    expect(SourceScopePrefs.readLastScannedAt(prefs, 'source_cleanup'), isNull);
    expect(
      await failingStore.readPassword('source_cleanup'),
      'isolated-credential',
    );
    expect(sourceEvents.map((e) => e.reason), ['deleted']);
    expect(workEvents.map((e) => e.reason), ['source_deleted']);
    expect(
      log.snapshotEvents().map((e) => e.code),
      contains('source_delete_cleanup_failed'),
    );
    expect(
      await log.buildJsonBundle(),
      isNot(contains('synthetic-sensitive-error-value')),
    );
  });

  test('移除媒体源写入软删除墓碑与清凭据，严禁删除物理媒体文件', () async {
    final tempDir = Directory.systemTemp.createTempSync('konata_src_ro_');
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });
    final physicalFile = File('${tempDir.path}/episode01.mkv');
    physicalFile.writeAsStringSync('keep-user-media-safe');

    final gatewayFactory = _FakeGatewayFactory((_, _, _) => _FakeGateway());
    final controller = SourcesController(
      databases: db,
      credentialStore: credentialStore,
      gatewayFactory: gatewayFactory,
      eventBus: eventBus,
      scopedPrefs: prefs,
      nowMs: () => 5000,
    );
    addTearDown(controller.dispose);

    final saved = await controller.saveSource(
      kind: MediaSourceKind.local,
      label: '只读盘',
      location: tempDir.path,
    );
    final source = saved.source!;
    await controller.addIgnoredFolder(source.id, 'SP');

    final repo = StorageScrapeRepository(db);
    await repo.upsertWork(
      const Work(
        id: 'w_ro_1',
        title: '轻音少女',
        scrapeStatus: ScrapeStatus.matched,
      ),
    );
    await repo.upsertEpisode(
      const Episode(
        id: 'ep_ro_1',
        workId: 'w_ro_1',
        seasonNumber: 1,
        episodeNumber: 1,
      ),
    );
    await repo.upsertMediaVariant(
      MediaVariant(
        id: 'var_ro_1',
        workId: 'w_ro_1',
        episodeId: 'ep_ro_1',
        sourceId: source.id,
        relativePath: 'episode01.mkv',
        fileName: 'episode01.mkv',
        fileSize: physicalFile.lengthSync(),
      ),
    );

    final workEvents = <LibraryWorkChangedEvent>[];
    final workSub = eventBus.on<LibraryWorkChangedEvent>().listen(
      workEvents.add,
    );
    addTearDown(() => unawaited(workSub.cancel()));

    await credentialStore.savePassword(source.id, 'isolated-test-value');
    List<Map<String, Object?>> snapshot() => [
      for (final table in [
        'media_sources',
        'ignored_folders',
        'works',
        'episodes',
        'media_variants',
      ])
        for (final row in db.library.engine.select(
          'SELECT * FROM $table ORDER BY id',
        ))
          Map<String, Object?>.from(row),
    ];
    final before = snapshot();
    final changes = <Set<String>>[];
    final changeSub = db.library.engine.changeBus.stream.listen(changes.add);
    addTearDown(changeSub.cancel);
    db.library.engine.execute("""
      CREATE TRIGGER reject_source_work BEFORE UPDATE ON works
      WHEN NEW.id = 'w_ro_1' AND NEW.deleted_at_ms IS NOT NULL
      BEGIN SELECT RAISE(ABORT, '注入来源删除末端失败'); END;
    """);
    await expectLater(
      controller.deleteSource(source.id),
      throwsA(predicate((error) => error.toString().contains('注入来源删除末端失败'))),
    );
    await Future<void>.delayed(Duration.zero);
    expect(snapshot(), before);
    expect(changes, isEmpty);
    expect(workEvents, isEmpty);
    expect(
      await credentialStore.readPassword(source.id),
      'isolated-test-value',
    );
    expect(physicalFile.readAsStringSync(), 'keep-user-media-safe');
    db.library.engine.execute('DROP TRIGGER reject_source_work');

    final result = await controller.deleteSource(source.id);
    expect(result.cleanupComplete, isTrue);
    expect(result.failedCleanupSteps, isEmpty);
    await Future<void>.delayed(Duration.zero);
    expect(await credentialStore.readPassword(source.id), isNull);
    expect(
      changes.first,
      containsAll([
        'media_sources',
        'ignored_folders',
        'works',
        'episodes',
        'media_variants',
      ]),
    );

    expect(await controller.listSources(), isEmpty);
    expect(await controller.listIgnoredFolders(source.id), isEmpty);
    expect(await repo.getAllWorks(), isEmpty);
    expect(await repo.getAllVariants(), isEmpty);
    expect(workEvents.any((e) => e.workId.value == 'w_ro_1'), isTrue);

    final tombstoned = db.library.mediaSources.listAll(includeDeleted: true);
    expect(tombstoned.length, 1);
    expect(tombstoned.first.deletedAtMs, 5000);
    expect(physicalFile.existsSync(), isTrue);
    expect(physicalFile.readAsStringSync(), 'keep-user-media-safe');
  });
}
