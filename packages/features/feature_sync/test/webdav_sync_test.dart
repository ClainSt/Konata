import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_sync/feature_sync.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 内存态伪 WebDAV 服务器（支持 MKCOL、GET、PUT、Digest 质询重放与按文件路径精确统计流量）。
final class _InMemoryWebDavServer {
  _InMemoryWebDavServer({this.requireDigestAuth = false});

  final bool requireDigestAuth;
  final String expectedUsername = 'konata';

  final Set<String> createdDirs = <String>{};
  final Map<String, Uint8List> files = <String, Uint8List>{};
  final List<String> requestLog = <String>[];
  bool includeEtags = true;
  bool weakEtags = false;
  bool corruptManifestOnSave = false;
  void Function()? beforeManifestPut;
  String Function(String path, Uint8List bytes)? headTag;
  final conditionalReads = <String, String>{};
  final manifestWrites = <({String path, String? ifMatch, String? ifNoneMatch})>[];
  bool denyWrites = false;
  bool denyDirectoryCreation = false;
  bool rejectConditionalOverwrite = false;
  bool ignoreConditionalCreate = false;
  bool ignoreShardConditionalCreate = false;
  bool mutateOnConditionalCreateConflict = false;
  bool denyShardWrites = false;
  String? initialProbeFailure;
  bool failShardProbeOnly = false;
  bool rejectProbeDelete = false;
  bool rejectExistingShardsWith405 = false;
  Completer<void>? manifestBarrier;
  int waitingManifestPuts = 0;
  int conflicts = 0;
  int forcedManifestConflicts = 0;
  String? redirectManifestTo;
  String? redirectMethod;
  String? redirectResourceTo;
  ({int status, String location})? Function(http.BaseRequest request)? redirectRequest;
  final List<Uri> requestUris = [];

  String etag(Uint8List bytes) => '"${base64Encode(bytes)}"';

  http.Client createClient() => _FakeWebDavClient(this);

  Future<http.StreamedResponse> handle(http.BaseRequest request) async {
    final path = request.url.path;
    final method = request.method.toUpperCase();
    requestLog.add('$method $path');
    requestUris.add(request.url);
    final target = redirectRequest?.call(request);
    if (target != null) {
      return http.StreamedResponse(const Stream.empty(), target.status, headers: {'location': target.location});
    }
    if (redirectMethod == method &&
        redirectResourceTo != null &&
        (method == 'MKCOL' || path.contains('konata-probe-') || path.endsWith('/manifest.json'))) {
      return http.StreamedResponse(
        Stream<List<int>>.value(const <int>[]),
        307,
        headers: {'location': redirectResourceTo!},
      );
    }
    final redirect = redirectManifestTo;
    if (method == 'GET' && path.endsWith('/manifest.json') && redirect != null) {
      return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 307, headers: {'location': redirect});
    }

    if (requireDigestAuth && !_isAuthorized(request)) {
      const challenge = 'Digest realm="konata-sync", qop="auth", nonce="konata-nonce-01", opaque="konata-opaque"';
      return http.StreamedResponse(
        Stream<List<int>>.value(const <int>[]),
        401,
        headers: const <String, String>{'www-authenticate': challenge},
      );
    }

    if (method == 'MKCOL') {
      final created = !denyDirectoryCreation && createdDirs.add(path);
      return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), created ? 201 : 405);
    }
    if (method == 'PROPFIND') {
      if (request.headers['depth'] == '1' && createdDirs.contains(path)) {
        final prefix = path.endsWith('/') ? path : '$path/';
        final listed = files.keys.where((key) => key.startsWith(prefix) && !key.substring(prefix.length).contains('/'));
        final xml =
            '<D:multistatus xmlns:D="DAV:">'
            '<D:response><D:href>$path</D:href></D:response>'
            '${listed.map((key) => '<D:response><D:href>$key</D:href></D:response>').join()}'
            '</D:multistatus>';
        return http.StreamedResponse(Stream.value(utf8.encode(xml)), 207);
      }
      return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), createdDirs.contains(path) ? 207 : 404);
    }

    if (method == 'HEAD' && headTag != null) {
      final data = files[path];
      return http.StreamedResponse(
        const Stream.empty(),
        data == null ? 404 : 200,
        headers: {if (data != null) 'ETag': headTag!(path, data)},
      );
    }
    if (method == 'GET') {
      final data = files[path];
      if (data == null) {
        return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 404);
      }
      final ifMatch = request.headers['if-match'];
      if (ifMatch != null) {
        conditionalReads[path] = ifMatch;
        if (ifMatch != etag(data)) return http.StreamedResponse(const Stream.empty(), 412);
      }
      return http.StreamedResponse(
        Stream<List<int>>.value(data),
        200,
        contentLength: data.length,
        headers: {if (includeEtags) 'etag': weakEtags ? 'W/${etag(data)}' : etag(data)},
      );
    }

    if (method == 'DELETE') {
      final current = files[path];
      final ifMatch = request.headers['if-match'];
      if (ifMatch != null && (current == null || etag(current) != ifMatch)) {
        return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 412);
      }
      if (rejectProbeDelete && path.contains('konata-probe-')) {
        return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 403);
      }
      files.remove(path);
      return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 204);
    }
    if (method == 'PUT') {
      if (denyWrites || (denyShardWrites && path.endsWith('.json.gz'))) {
        return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 405);
      }
      final bytes = await request.finalize().toBytes();
      final manifest = RegExp(r'/manifest(?:-[0-9a-f]{32}-\d+)?\.json$').hasMatch(path);
      if (manifest) {
        beforeManifestPut?.call();
        manifestWrites.add((
          path: path,
          ifMatch: request.headers['if-match'],
          ifNoneMatch: request.headers['if-none-match'],
        ));
      }
      if (manifest && forcedManifestConflicts > 0) {
        forcedManifestConflicts--;
        conflicts++;
        return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 412);
      }
      final barrier = manifestBarrier;
      if (manifest && barrier != null && waitingManifestPuts < 2) {
        waitingManifestPuts++;
        if (waitingManifestPuts == 2) barrier.complete();
        await barrier.future.timeout(const Duration(seconds: 5));
      }
      final old = files[path];
      if (rejectExistingShardsWith405 && old != null && path.endsWith('.json.gz')) {
        return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 405);
      }
      final ifMatch = request.headers['if-match'];
      final ifNoneMatch = request.headers['if-none-match'];
      if (rejectConditionalOverwrite && ifMatch != null) {
        return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 501);
      }
      if (path.contains('konata-probe-') &&
          ifNoneMatch == '*' &&
          old == null &&
          (!failShardProbeOnly || path.endsWith('.json.gz'))) {
        switch (initialProbeFailure) {
          case 'before':
            throw http.ClientException('模拟首次创建请求中断');
          case 'after':
            files[path] = Uint8List.fromList(bytes);
            throw http.ClientException('模拟首次创建响应丢失');
          case 'foreign':
            files[path] = Uint8List.fromList([1, 2, 3]);
            throw http.ClientException('模拟首次创建响应丢失');
          case 'conflict':
            files[path] = Uint8List.fromList([1, 2, 3]);
            return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 412);
        }
      }
      final createConflict = ifNoneMatch == '*' && old != null;
      if (createConflict && mutateOnConditionalCreateConflict) {
        files[path] = Uint8List.fromList(bytes);
      }
      if ((ifMatch != null && (old == null || etag(old) != ifMatch)) ||
          (createConflict &&
              !ignoreConditionalCreate &&
              !(ignoreShardConditionalCreate && path.endsWith('.json.gz')))) {
        // 仅统计正式清单的并发冲突；探测的预期拒绝不是发布冲突。
        if (manifest) conflicts++;
        return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 412);
      }
      files[path] = Uint8List.fromList(manifest && corruptManifestOnSave ? bytes.sublist(0, bytes.length - 1) : bytes);
      return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 201);
    }

    return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 405);
  }

  bool _isAuthorized(http.BaseRequest request) {
    final auth = request.headers[HttpHeaders.authorizationHeader] ?? '';
    if (auth.startsWith('Digest ') && auth.contains('username="$expectedUsername"') && auth.contains('response=')) {
      return true;
    }
    return false;
  }

  int countRequests(String methodPrefix, {String? pathContains}) {
    return requestLog.where((entry) {
      if (!entry.startsWith('$methodPrefix ')) return false;
      if (pathContains != null && !entry.contains(pathContains)) return false;
      return true;
    }).length;
  }
}

final class _FakeWebDavClient extends http.BaseClient {
  _FakeWebDavClient(this._server);
  final _InMemoryWebDavServer _server;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) => _server.handle(request);
}

final class _WriteFaultVault implements SecureStoragePort {
  final delegate = InMemorySecureStorage();
  bool failWrite = false;
  bool failAfterMutation = false;
  bool failDelete = false;
  final unreadable = <String>{};
  Future<void> Function(String key)? beforeRead;
  Future<void> Function(String key)? afterWrite;

  @override
  Future<String?> read(String key) async {
    await beforeRead?.call(key);
    if (unreadable.contains(key)) throw StateError('fixture-unreadable-slot');
    return delegate.read(key);
  }

  @override
  Future<void> write(String key, String? value) async {
    if (failWrite && !failAfterMutation) {
      throw StateError('fixture-native-write-detail');
    }
    await delegate.write(key, value);
    await afterWrite?.call(key);
    if (failWrite) throw StateError('fixture-native-write-detail');
  }

  @override
  Future<void> delete(String key) async {
    if (failDelete) throw StateError('fixture-native-delete-detail');
    await delegate.delete(key);
    unreadable.remove(key);
  }

  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) => delegate.readAllWithPrefix(prefix);
}

void main() {
  test('真实磁盘与HTTP同步传播忽略目录逻辑墓碑', () async {
    final backend = _InMemoryWebDavServer(requireDigestAuth: true);
    final listener = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => listener.close(force: true));
    final errors = <Object>[];
    final subscription = listener.listen((incoming) async {
      try {
        final request = http.Request(incoming.method, incoming.requestedUri);
        incoming.headers.forEach((name, values) {
          request.headers[name] = values.join(', ');
        });
        request.bodyBytes = await incoming.fold<List<int>>(<int>[], (bytes, chunk) => bytes..addAll(chunk));
        final result = await backend.handle(request);
        final bytes = await result.stream.toBytes();
        incoming.response.statusCode = result.statusCode;
        result.headers.forEach(incoming.response.headers.set);
        incoming.response.contentLength = bytes.length;
        incoming.response.add(bytes);
        await incoming.response.close();
      } catch (error) {
        errors.add(error);
        await incoming.response.close();
      }
    });
    addTearDown(subscription.cancel);
    final parent = Directory('.dart_tool/ignored_folder_network').absolute;
    await parent.create(recursive: true);
    final root = await parent.createTemp('isolated-');
    addTearDown(() => root.delete(recursive: true));
    final pathsA = PortableStorageRootService(overrideRootPath: '${root.path}/a');
    final pathsB = PortableStorageRootService(overrideRootPath: '${root.path}/b');
    var a = await KonataDatabaseBundle.openFromStorageRoot(pathsA);
    addTearDown(() => a.close());
    var b = await KonataDatabaseBundle.openFromStorageRoot(pathsB);
    addTearDown(() => b.close());
    final pool = WebDavConnectionPool();
    addTearDown(pool.dispose);
    final transport = WebDavSyncTransport(connectionPool: pool, requestTimeout: const Duration(seconds: 5));
    final config = WebDavSyncConfig(
      enabled: true,
      baseUrl: 'http://127.0.0.1:${listener.port}/dav',
      remoteDir: 'konata-sync',
      username: 'konata',
      password: 'ignored-network-fixture',
      selectedSliceIds: {LibraryCatalogSyncSlice.id},
    );
    const sourceA = SourceId.trusted('disk-a');
    const sourceB = SourceId.trusted('disk-b');
    const address = 'https://fixture.invalid/dav';
    for (final (db, source, device) in [(a, sourceA, 'device_a'), (b, sourceB, 'device_b')]) {
      db.userState.syncMeta.put(SyncDeviceStore.metaKeyDeviceId, device, updatedAtMs: 1);
      db.library.mediaSources.upsert(
        MediaSourceRecord(
          id: source,
          kind: MediaSourceKind.webdav,
          label: '隔离同址源',
          location: address,
          updatedAtMs: 1000,
        ),
      );
    }

    void put(KonataDatabaseBundle db, SourceId source, String id, String path, {int timestamp = 2000, int? deleted}) {
      db.library.ignoredFolders.upsert(
        IgnoredFolderRecord(
          id: id,
          sourceId: source,
          relativePath: path,
          createdAtMs: 500,
          updatedAtMs: timestamp,
          deletedAtMs: deleted,
          sourceDeviceId: 'fixture',
        ),
      );
    }

    put(a, sourceA, 'disk-a::SP', 'SP');
    put(a, sourceA, 'legacy-a::SP', 'SP', timestamp: 1800);
    put(a, sourceA, 'legacy-deleted-a::SP', 'SP', timestamp: 3000, deleted: 3000);
    put(a, sourceA, 'disk-a::sp', 'sp');
    put(a, sourceA, 'disk-a::SP2', 'SP2');
    put(b, sourceB, 'disk-b::SP', 'SP', timestamp: 1900);
    put(b, sourceB, 'legacy-b::SP', 'SP', timestamp: 1700);
    put(b, sourceB, 'legacy-deleted-b::SP', 'SP', timestamp: 1500, deleted: 1500);

    WebDavSyncCoordinator coordinator(KonataDatabaseBundle db) => WebDavSyncCoordinator(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      deviceStore: SyncDeviceStore(db.userState.syncMeta),
      transport: transport,
      nowMs: () => 9000,
    );

    Set<String> active(KonataDatabaseBundle db, SourceId source) =>
        db.library.ignoredFolders.listBySource(source).map((row) => row.relativePath).toSet();

    List<IgnoredFolderRecord> allSp(KonataDatabaseBundle db, SourceId source) => db.library.ignoredFolders
        .listBySource(source, includeDeleted: true)
        .where((row) => row.relativePath == 'SP')
        .toList();

    await coordinator(a).testConnection(config);
    expect(backend.files, isEmpty);
    final first = await coordinator(a).syncNow(config);
    expect(first.uploadedShards, 1);
    final receive = await coordinator(b).syncNow(config);
    expect(receive.downloadedShards, 1);
    expect(active(b, sourceB), {'SP', 'sp', 'SP2'});
    expect(b.library.mediaSources.listAll().where((row) => row.location == address), hasLength(1));

    // 走实际生产仓储入口取消忽略，随后经真实HTTP同步传播到另一份磁盘库。
    await StorageScrapeRepository(
      b,
      sourceDeviceId: 'device_b',
      nowMs: () => 6000,
    ).removeIgnoredFolder(sourceB.value, 'SP');
    expect(active(b, sourceB), {'sp', 'SP2'});
    expect(allSp(b, sourceB).every((row) => row.deletedAtMs != null), isTrue);
    expect(allSp(b, sourceB).singleWhere((row) => row.id == 'legacy-deleted-b::SP').deletedAtMs, 1500);
    expect(allSp(b, sourceB).where((row) => row.deletedAtMs == 6000), hasLength(2));
    final publish = await coordinator(b).syncNow(config);
    expect(publish.uploadedShards, 1);
    final remoteDelete = await coordinator(a).syncNow(config);
    expect(remoteDelete.downloadedShards, 1);
    expect(active(a, sourceA), {'sp', 'SP2'});
    expect(allSp(a, sourceA).every((row) => row.deletedAtMs != null), isTrue);
    expect(allSp(a, sourceA).where((row) => row.deletedAtMs == 6000).length, greaterThanOrEqualTo(2));
    expect(allSp(a, sourceA).singleWhere((row) => row.id == 'legacy-deleted-a::SP').deletedAtMs, 3000);

    await a.close();
    await b.close();
    a = await KonataDatabaseBundle.openFromStorageRoot(pathsA);
    b = await KonataDatabaseBundle.openFromStorageRoot(pathsB);
    for (final (db, source) in [(a, sourceA), (b, sourceB)]) {
      expect(active(db, source), {'sp', 'SP2'});
      expect(allSp(db, source).every((row) => row.deletedAtMs != null), isTrue);
      for (final engine in [db.library.engine, db.userState.engine]) {
        expect(engine.select('PRAGMA journal_mode;').single.columnAt(0), 'wal');
        expect(engine.select('PRAGMA integrity_check;').single.columnAt(0), 'ok');
        expect(engine.select('PRAGMA foreign_key_check;'), isEmpty);
      }
      expect(db.isCacheOpen, isFalse);
    }
    // 先接收对方合并后的版本，再验证双方无变化不再反复上传或下载。
    await coordinator(b).syncNow(config);
    await coordinator(a).syncNow(config);
    await coordinator(b).syncNow(config);
    for (final db in [a, b]) {
      final unchanged = await coordinator(db).syncNow(config);
      expect(unchanged.uploadedShards, 0);
      expect(unchanged.downloadedShards, 0);
    }
    expect(active(a, sourceA), {'sp', 'SP2'});
    expect(active(b, sourceB), {'sp', 'SP2'});
    expect(backend.countRequests('GET'), greaterThan(0));
    expect(backend.countRequests('PUT'), greaterThan(0));
    expect(errors, isEmpty);
    debugPrint(
      'IGNORED_FOLDER_DISK_NETWORK_EVIDENCE=${jsonEncode({'realLoopbackHttp': true, 'diskWalReopen': true, 'sameAddressSourceMapping': true, 'legacyAliasesDeleted': true, 'caseDistinctPreserved': true, 'oldTombstonePreserved': true, 'noOpSync': true, 'requests': backend.requestLog.length})}',
    );
  });

  group('WebDavSyncConfigRepository 凭据隔离仓储', () {
    late KonataDatabaseBundle db;
    late ScopedPrefsStore prefs;
    late InMemorySecureStorage secureStorage;
    late WebDavSyncConfigRepository repo;

    setUp(() {
      db = KonataDatabaseBundle.openInMemory();
      prefs = ScopedPrefsStore(db.userState);
      secureStorage = InMemorySecureStorage();
      repo = WebDavSyncConfigRepository(scopedPrefs: prefs, secureStorage: secureStorage);
    });

    tearDown(() async {
      await db.close();
    });

    for (final afterMutation in [false, true]) {
      test('安全存储写入异常不提交新地址或替换已生效凭据：$afterMutation', () async {
        final vault = _WriteFaultVault();
        final repository = WebDavSyncConfigRepository(scopedPrefs: prefs, secureStorage: vault);
        const original = WebDavSyncConfig(
          enabled: true,
          baseUrl: 'https://dav.example.com/old',
          username: 'old-user',
          password: 'old-fixture-secret',
        );
        await repository.save(original);
        final before = db.userState.scopedPrefs.findByNamespace('sync_webdav');
        vault.failWrite = true;
        vault.failAfterMutation = afterMutation;
        await expectLater(
          repository.save(
            original.copyWith(
              baseUrl: 'https://other.example.com/new',
              username: 'new-user',
              password: 'new-fixture-secret',
            ),
          ),
          throwsA(
            isA<WebDavConfigSaveException>().having(
              (e) => e.toString(),
              '脱敏提示',
              allOf(contains('保存失败'), isNot(contains('fixture-native-write-detail'))),
            ),
          ),
        );
        expect(db.userState.scopedPrefs.findByNamespace('sync_webdav'), before);
        final reopened = WebDavSyncConfigRepository(scopedPrefs: prefs, secureStorage: vault);
        final loaded = await reopened.load();
        expect(loaded.baseUrl, original.baseUrl);
        expect(loaded.username, original.username);
        expect(loaded.password, original.password);
        expect((await vault.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey)).values, [
          'old-fixture-secret',
        ]);
      });
    }

    test('数据库拒绝提交时原配置行和凭据保留，未发布的暂存槽清理', () async {
      const original = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://dav.example.com/old',
        username: 'old-user',
        password: 'old-fixture-secret',
      );
      await repo.save(original);
      final before = db.userState.scopedPrefs.findByNamespace('sync_webdav');
      final secrets = await secureStorage.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey);
      db.userState.engine.runTransaction((tx) {
        tx.execute(
          "CREATE TRIGGER fail_webdav_prefs BEFORE UPDATE ON scoped_prefs WHEN NEW.namespace = 'sync_webdav' BEGIN SELECT RAISE(ABORT, 'fixture-db-commit-error'); END;",
        );
      });
      await expectLater(
        repo.save(original.copyWith(baseUrl: 'https://other.example.com/new', password: 'new-fixture-secret')),
        throwsA(
          isA<WebDavConfigSaveException>().having(
            (e) => e.toString(),
            '脱敏提示',
            isNot(contains('fixture-db-commit-error')),
          ),
        ),
      );
      expect(db.userState.scopedPrefs.findByNamespace('sync_webdav'), before);
      expect(await secureStorage.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey), secrets);
      expect((await repo.load()).password, original.password);
      expect((await repo.load()).baseUrl, original.baseUrl);
    });

    test('旧版固定凭据只读兼容，成功保存时迁移，旧客户端不会启动新版本同步', () async {
      const oldKey = WebDavSyncConfigRepository.passwordSecretKey;
      db.userState.scopedPrefs.upsert(
        ScopedPrefRecord(
          namespace: 'sync_webdav',
          schemaVersion: 1,
          syncPolicy: SyncPolicy.deviceLocal,
          payloadJson: jsonEncode({
            'enabled': true,
            'baseUrl': 'https://dav.example.com/legacy',
            'username': 'legacy-user',
            'autoSyncOnStartup': true,
          }),
          updatedAtMs: 1,
        ),
      );
      await secureStorage.write(oldKey, 'legacy-fixture-secret');
      final before = db.userState.scopedPrefs.findByNamespace('sync_webdav');
      final old = await repo.load();
      expect(old.password, 'legacy-fixture-secret');
      expect(old.baseUrl, 'https://dav.example.com/legacy');
      expect(db.userState.scopedPrefs.findByNamespace('sync_webdav'), before);
      await repo.save(old);
      final row = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      final payload = jsonDecode(row.payloadJson) as Map;
      expect(row.schemaVersion, 2);
      expect(payload['enabled'], isNull);
      expect(payload['baseUrl'], isNull);
      expect(payload['autoSyncOnStartup'], isNull);
      expect(await secureStorage.read(oldKey), isNull);
      final active = payload['credentialKey'] as String;
      expect(await secureStorage.readAllWithPrefix(oldKey), {active: 'legacy-fixture-secret'});
      expect((await repo.load()).password, old.password);
      await secureStorage.delete(active);
      await expectLater(repo.load(), throwsA(isA<WebDavCredentialReadException>()));
    });

    test('发布后旧密码清理失败可在重新读取时恢复，不返回混合配置', () async {
      final vault = _WriteFaultVault();
      final repository = WebDavSyncConfigRepository(scopedPrefs: prefs, secureStorage: vault);
      const old = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://dav.example.com/old',
        password: 'old-fixture-secret',
      );
      await repository.save(old);
      final original = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      final oldKey = (jsonDecode(original.payloadJson) as Map)['credentialKey'] as String;
      vault.failDelete = true;
      await expectLater(
        repository.save(old.copyWith(baseUrl: 'https://other.example.com/new', password: 'new-fixture-secret')),
        throwsA(isA<WebDavConfigSaveException>().having((e) => e.requiresReload, '需重新读取', true)),
      );
      final committed = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      final payload = jsonDecode(committed.payloadJson) as Map;
      final newKey = payload['credentialKey'] as String;
      expect(payload['retiredKey'], oldKey);
      expect(newKey, isNot(oldKey));
      expect(await vault.read(newKey), 'new-fixture-secret');
      final reopened = WebDavSyncConfigRepository(scopedPrefs: prefs, secureStorage: vault);
      await expectLater(reopened.load(), throwsA(isA<WebDavConfigSaveException>()));
      vault.failDelete = false;
      final loaded = await reopened.load();
      expect(loaded.baseUrl, 'https://other.example.com/new');
      expect(loaded.password, 'new-fixture-secret');
      expect(await vault.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey), {
        newKey: 'new-fixture-secret',
      });
      await reopened.save(loaded.copyWith(password: ''));
      expect((await reopened.load()).password, '');
      expect(await vault.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey), isEmpty);
    });

    test('多仓储并行保存和读取按提交顺序，密码不变时复用生效槽', () async {
      final other = WebDavSyncConfigRepository(scopedPrefs: prefs, secureStorage: secureStorage);
      const first = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://dav.example.com/a',
        password: 'first-fixture-secret',
      );
      final second = first.copyWith(baseUrl: 'https://dav.example.com/b', password: 'second-fixture-secret');
      final saveFirst = repo.save(first);
      final readFirst = other.load();
      final saveSecond = other.save(second);
      final readSecond = repo.load();
      await saveFirst;
      final a = await readFirst;
      await saveSecond;
      final b = await readSecond;
      expect(a.baseUrl, first.baseUrl);
      expect(a.password, first.password);
      expect(b.baseUrl, second.baseUrl);
      expect(b.password, second.password);
      final secrets = await secureStorage.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey);
      expect(secrets.values, ['second-fixture-secret']);
      await repo.save(second.copyWith(autoSyncOnStartup: true));
      expect(await secureStorage.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey), secrets);
    });

    test('损坏配置不可退回默认值或被普通保存覆盖', () async {
      const row = ScopedPrefRecord(
        namespace: 'sync_webdav',
        schemaVersion: 2,
        syncPolicy: SyncPolicy.deviceLocal,
        payloadJson: '{"config":{},"credentialKey":"invalid-reference"}',
        updatedAtMs: 1,
      );
      db.userState.scopedPrefs.upsert(row);
      await expectLater(repo.load(), throwsA(isA<FormatException>()));
      await expectLater(
        repo.save(const WebDavSyncConfig(baseUrl: 'https://fixture.invalid/dav', password: 'new-fixture-secret')),
        throwsA(isA<FormatException>()),
      );
      expect(db.userState.scopedPrefs.findByNamespace('sync_webdav'), row);
      expect(await secureStorage.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey), isEmpty);
    });

    test('已退役且不可读的凭据不阻断健康生效配置恢复', () async {
      final vault = _WriteFaultVault();
      final repository = WebDavSyncConfigRepository(scopedPrefs: prefs, secureStorage: vault);
      const first = WebDavSyncConfig(baseUrl: 'https://fixture.invalid/old', password: 'old-fixture-secret');
      await repository.save(first);
      final row = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      final oldKey = (jsonDecode(row.payloadJson) as Map)['credentialKey'] as String;
      vault.failDelete = true;
      await expectLater(
        repository.save(first.copyWith(baseUrl: 'https://fixture.invalid/new', password: 'new-fixture-secret')),
        throwsA(isA<WebDavConfigSaveException>()),
      );
      vault.failDelete = false;
      vault.unreadable.add(oldKey);
      final active = await repository.load();
      expect(active.baseUrl, 'https://fixture.invalid/new');
      expect(active.password, 'new-fixture-secret');
      expect(await vault.delegate.read(oldKey), isNull);
    });

    test('显式恢复不可读生效密码保留原配置，失败或健康凭据时禁止覆盖', () async {
      final vault = _WriteFaultVault();
      final repository = WebDavSyncConfigRepository(scopedPrefs: prefs, secureStorage: vault);
      const original = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://fixture.invalid/dav',
        remoteDir: 'fixture-directory',
        username: 'fixture-user',
        password: 'old-fixture-secret',
        autoSyncOnStartup: true,
      );
      await repository.save(original);
      final row = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      final oldKey = (jsonDecode(row.payloadJson) as Map)['credentialKey'] as String;
      await expectLater(repository.recoverPassword('wrong', clearPassword: false), throwsA(isA<FormatException>()));
      vault.unreadable.add(oldKey);
      await expectLater(
        repository.save(original.copyWith(password: '')),
        throwsA(isA<WebDavCredentialReadException>()),
      );
      await expectLater(repository.recoverPassword('', clearPassword: false), throwsA(isA<FormatException>()));
      vault.failWrite = true;
      await expectLater(
        repository.recoverPassword('fresh', clearPassword: false),
        throwsA(isA<WebDavConfigSaveException>()),
      );
      expect(db.userState.scopedPrefs.findByNamespace('sync_webdav'), row);
      expect(await vault.delegate.read(oldKey), original.password);
      vault.failWrite = false;
      await repository.recoverPassword('fresh', clearPassword: false);
      final restored = await repository.load();
      expect(restored.baseUrl, original.baseUrl);
      expect(restored.remoteDir, original.remoteDir);
      expect(restored.username, original.username);
      expect(restored.enabled, isTrue);
      expect(restored.autoSyncOnStartup, isTrue);
      expect(restored.password, 'fresh');
      expect(await vault.delegate.read(oldKey), isNull);
      final next = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      final nextKey = (jsonDecode(next.payloadJson) as Map)['credentialKey'] as String;
      vault.unreadable.add(nextKey);
      await repository.recoverPassword('', clearPassword: true);
      final cleared = await repository.load();
      expect(cleared.password, isEmpty);
      expect(cleared.baseUrl, original.baseUrl);
      expect(await vault.delegate.read(nextKey), isNull);
    });

    for (final recovery in [false, true]) {
      test('另一磁盘连接抢先发布后拒绝旧准备结果，清理自身暂存槽：$recovery', () async {
        final parent = Directory('.dart_tool/konata-webdav-cas');
        await parent.create(recursive: true);
        final root = await parent.createTemp('publish-');
        addTearDown(() => root.delete(recursive: true));
        final path = '${root.path}/user_state.db';
        final first = UserStateDatabase.openFile(path);
        addTearDown(first.close);
        final second = UserStateDatabase.openFile(path);
        addTearDown(second.close);
        final vault = _WriteFaultVault();
        final repository = WebDavSyncConfigRepository(scopedPrefs: ScopedPrefsStore(first), secureStorage: vault);
        const original = WebDavSyncConfig(baseUrl: 'https://fixture.invalid/original', password: 'old-secret');
        await repository.save(original);
        final row = first.scopedPrefs.findByNamespace('sync_webdav')!;
        final payload = jsonDecode(row.payloadJson) as Map<String, dynamic>;
        final oldKey = payload['credentialKey'] as String;
        const winnerKey = '${WebDavSyncConfigRepository.passwordSecretKey}_v2_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
        final config = payload['config'] as Map<String, dynamic>;
        config['baseUrl'] = 'https://fixture.invalid/winner';
        payload['credentialKey'] = winnerKey;
        payload['retiredKey'] = oldKey;
        final winner = ScopedPrefRecord(
          namespace: row.namespace,
          schemaVersion: row.schemaVersion,
          syncPolicy: row.syncPolicy,
          payloadJson: jsonEncode(payload),
          updatedAtMs: row.updatedAtMs,
          sourceDeviceId: row.sourceDeviceId,
        );
        if (recovery) vault.unreadable.add(oldKey);
        vault.afterWrite = (key) async {
          vault.afterWrite = null;
          await vault.delegate.write(winnerKey, 'winner-secret');
          second.scopedPrefs.upsert(winner);
          await vault.delegate.delete(oldKey);
          vault.unreadable.remove(oldKey);
        };
        await expectLater(
          recovery
              ? repository.recoverPassword('loser-secret', clearPassword: false)
              : repository.save(original.copyWith(baseUrl: 'https://fixture.invalid/loser', password: 'loser-secret')),
          throwsA(isA<WebDavConfigSaveException>().having((error) => error.requiresReload, '要求重读', isTrue)),
        );
        expect(first.scopedPrefs.findByNamespace('sync_webdav'), winner);
        expect(await vault.delegate.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey), {
          winnerKey: 'winner-secret',
        });
        final loaded = await repository.load();
        expect(loaded.baseUrl, 'https://fixture.invalid/winner');
        expect(loaded.password, 'winner-secret');
      });
    }

    test('读取密码期间另一连接改变地址时拒绝返回过期配置', () async {
      final parent = Directory('.dart_tool/konata-webdav-cas');
      await parent.create(recursive: true);
      final root = await parent.createTemp('read-');
      addTearDown(() => root.delete(recursive: true));
      final path = '${root.path}/user_state.db';
      final first = UserStateDatabase.openFile(path);
      addTearDown(first.close);
      final second = UserStateDatabase.openFile(path);
      addTearDown(second.close);
      final vault = _WriteFaultVault();
      final repository = WebDavSyncConfigRepository(scopedPrefs: ScopedPrefsStore(first), secureStorage: vault);
      await repository.save(const WebDavSyncConfig(baseUrl: 'https://fixture.invalid/old', password: 'fixture-secret'));
      final row = first.scopedPrefs.findByNamespace('sync_webdav')!;
      final payload = jsonDecode(row.payloadJson) as Map<String, dynamic>;
      final config = payload['config'] as Map<String, dynamic>;
      config['baseUrl'] = 'https://fixture.invalid/new';
      final winner = ScopedPrefRecord(
        namespace: row.namespace,
        schemaVersion: row.schemaVersion,
        syncPolicy: row.syncPolicy,
        payloadJson: jsonEncode(payload),
        updatedAtMs: row.updatedAtMs,
        sourceDeviceId: row.sourceDeviceId,
      );
      vault.beforeRead = (key) async {
        vault.beforeRead = null;
        second.scopedPrefs.upsert(winner);
      };
      await expectLater(
        repository.load(),
        throwsA(isA<WebDavConfigSaveException>().having((error) => error.requiresReload, '要求重读', isTrue)),
      );
      expect((await repository.load()).baseUrl, 'https://fixture.invalid/new');
      expect((await repository.load()).password, 'fixture-secret');
    });

    test('恢复确认绑定原不可读版本，其他实例变更后不得覆盖新凭据', () async {
      final vault = _WriteFaultVault();
      final repository = WebDavSyncConfigRepository(scopedPrefs: prefs, secureStorage: vault);
      const original = WebDavSyncConfig(baseUrl: 'https://fixture.invalid/old', password: 'old-secret');
      final originalSnapshot = await repository.save(original);
      final originalRow = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      final originalKey = (jsonDecode(originalRow.payloadJson) as Map)['credentialKey'] as String;
      vault.unreadable.add(originalKey);
      WebDavConfigRevision? failedRevision;
      try {
        await repository.loadSnapshot();
      } on WebDavCredentialReadException catch (error) {
        failedRevision = error.revision;
      }
      expect(failedRevision, isNotNull);
      vault.unreadable.clear();
      await repository.save(original.copyWith(baseUrl: 'https://fixture.invalid/new', password: 'new-secret'));
      final newRow = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      final newKey = (jsonDecode(newRow.payloadJson) as Map)['credentialKey'] as String;
      vault.unreadable.add(newKey);
      final secrets = await vault.delegate.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey);
      await expectLater(
        repository.recoverPassword('stale-confirmation', clearPassword: false, expectedRevision: failedRevision),
        throwsA(isA<WebDavConfigSaveException>().having((error) => error.requiresReload, '要求重读', isTrue)),
      );
      expect(db.userState.scopedPrefs.findByNamespace('sync_webdav'), newRow);
      expect(await vault.delegate.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey), secrets);
      // 已加载的表单遇到损坏配置也必须进入重新读取状态。
      db.userState.scopedPrefs.upsert(
        ScopedPrefRecord(
          namespace: newRow.namespace,
          schemaVersion: 2,
          syncPolicy: newRow.syncPolicy,
          payloadJson: '{"config":{},"credentialKey":"invalid"}',
          updatedAtMs: newRow.updatedAtMs,
        ),
      );
      await expectLater(
        repository.save(original, expectedRevision: originalSnapshot.revision),
        throwsA(isA<WebDavConfigSaveException>().having((error) => error.requiresReload, '要求重读', isTrue)),
      );
      expect(await vault.delegate.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey), secrets);
    });

    test('发布后的旧槽清理期间发生新提交，不把新地址当作本次保存结果', () async {
      final vault = _WriteFaultVault();
      final repository = WebDavSyncConfigRepository(scopedPrefs: prefs, secureStorage: vault);
      const original = WebDavSyncConfig(baseUrl: 'https://fixture.invalid/old', password: 'old-secret');
      await repository.save(original);
      final oldRow = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      final oldKey = (jsonDecode(oldRow.payloadJson) as Map)['credentialKey'] as String;
      vault.afterWrite = (key) async {
        vault.afterWrite = null;
        vault.beforeRead = (readKey) async {
          if (readKey != oldKey) return;
          vault.beforeRead = null;
          final committed = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
          final payload = jsonDecode(committed.payloadJson) as Map<String, dynamic>;
          expect(payload['credentialKey'], key);
          (payload['config'] as Map)['baseUrl'] = 'https://fixture.invalid/winner';
          db.userState.scopedPrefs.upsert(
            ScopedPrefRecord(
              namespace: committed.namespace,
              schemaVersion: committed.schemaVersion,
              syncPolicy: committed.syncPolicy,
              payloadJson: jsonEncode(payload),
              updatedAtMs: committed.updatedAtMs,
              sourceDeviceId: committed.sourceDeviceId,
            ),
          );
        };
      };
      await expectLater(
        repository.save(original.copyWith(baseUrl: 'https://fixture.invalid/next', password: 'next-secret')),
        throwsA(isA<WebDavConfigSaveException>().having((error) => error.requiresReload, '要求重读', isTrue)),
      );
      final active = await repository.load();
      expect(active.baseUrl, 'https://fixture.invalid/winner');
      expect(active.password, 'next-secret');
      expect(await vault.delegate.read(oldKey), isNull);
      expect((await vault.delegate.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey)).values, [
        'next-secret',
      ]);
    });

    test('非法地址及路径保存前拒绝，不改动原偏好或安全凭据', () async {
      const original = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://dav.example.com/root',
        remoteDir: 'konata-cloud',
        username: 'alice',
        password: 'original-secret',
      );
      await repo.save(original);
      final before = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      for (final input in [
        original.copyWith(baseUrl: 'https://alice:fixture-secret@dav.example.com/root'),
        original.copyWith(baseUrl: 'https://dav.example.com/root?token=fixture-secret'),
        original.copyWith(baseUrl: 'https://dav.example.com/root#fixture-secret'),
        original.copyWith(remoteDir: 'backup/../media'),
        original.copyWith(remoteDir: 'backup/%2e%2e'),
        original.copyWith(baseUrl: ''),
      ]) {
        await expectLater(
          repo.save(input.copyWith(password: 'new-secret')),
          throwsA(
            isA<FormatException>().having((e) => e.message.toString(), 'message', isNot(contains('fixture-secret'))),
          ),
        );
        final after = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
        expect(after.payloadJson, before.payloadJson);
        expect(after.updatedAtMs, before.updatedAtMs);
        expect((await secureStorage.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey)).values, [
          'original-secret',
        ]);
      }
      await repo.save(const WebDavSyncConfig());
      expect((await repo.load()).baseUrl, isEmpty);
      expect(await secureStorage.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey), isEmpty);
    });

    test('将非敏感配置存 ScopedPrefsStore(sync_webdav)，密码严格隔离存 SecureStoragePort', () async {
      const input = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://dav.example.com/root',
        remoteDir: '/konata-cloud/',
        username: 'alice',
        password: 'super-secret-webdav-password',
        autoSyncOnStartup: true,
        autoSyncOnPlaybackStop: true,
        autoSyncIntervalMinutes: 15,
        selectedSliceIds: <String>{'prefs_slice', 'playback_history_slice'},
      );

      await repo.save(input, sourceDeviceId: 'dev-win');

      final rawRow = db.userState.scopedPrefs.findByNamespace('sync_webdav');
      expect(rawRow, isNotNull);
      expect(rawRow!.syncPolicy, SyncPolicy.deviceLocal);
      expect(rawRow.payloadJson, contains('https://dav.example.com/root'));
      expect(rawRow.payloadJson, contains('konata-cloud'));
      expect(rawRow.payloadJson, isNot(contains('super-secret-webdav-password')));

      final payload = jsonDecode(rawRow.payloadJson) as Map;
      final key = payload['credentialKey'] as String;
      expect(rawRow.schemaVersion, 2);
      expect(payload['enabled'], isNull);
      expect(key, startsWith('${WebDavSyncConfigRepository.passwordSecretKey}_v2_'));
      final secrets = await secureStorage.readAllWithPrefix(WebDavSyncConfigRepository.passwordSecretKey);
      expect(secrets, {key: 'super-secret-webdav-password'});

      final loaded = await repo.load();
      expect(loaded.enabled, isTrue);
      expect(loaded.baseUrl, 'https://dav.example.com/root');
      expect(loaded.remoteDir, 'konata-cloud');
      expect(loaded.username, 'alice');
      expect(loaded.password, 'super-secret-webdav-password');
      expect(loaded.autoSyncOnStartup, isTrue);
      expect(loaded.autoSyncOnPlaybackStop, isTrue);
      expect(loaded.autoSyncIntervalMinutes, 15);
      expect(loaded.selectedSliceIds, equals(<String>{'prefs_slice', 'playback_history_slice'}));

      // 确保 PrefsSyncSlice 绝不会将 sync_webdav 暴露至同步导出数据中。
      final prefsSlice = PrefsSyncSlice(userStateDb: db.userState, scopedPrefs: prefs);
      final exported = await prefsSlice.exportSlice(localDeviceId: 'dev-win');
      expect(jsonEncode(exported.toJson()), isNot(contains('sync_webdav')));
      expect(jsonEncode(exported.toJson()), isNot(contains('super-secret-webdav-password')));
    });
  });

  group('WebDavSyncTransport & WebDavSyncCoordinator 多设备分片同步与 SHA-256 跳过', () {
    late _InMemoryWebDavServer server;
    late KonataDatabaseBundle dbA;
    late KonataDatabaseBundle dbB;
    late ScopedPrefsStore prefsA;
    late ScopedPrefsStore prefsB;
    late SyncDeviceStore storeA;
    late SyncDeviceStore storeB;
    late InMemoryDomainEventBus eventBusA;
    late InMemoryDomainEventBus eventBusB;
    late WebDavSyncCoordinator coordinatorA;
    late WebDavSyncCoordinator coordinatorB;

    const appearanceSlice = TypedPrefsSlice<Map<String, Object?>>(
      namespace: 'appearance',
      schemaVersion: 1,
      syncPolicy: SyncPolicy.portable,
      defaultValue: <String, Object?>{},
      encode: _identityEncode,
      decode: _identityDecode,
    );

    const webDavConfig = WebDavSyncConfig(
      enabled: true,
      baseUrl: 'https://dav.example.com/dav',
      remoteDir: 'konata-sync',
      username: 'konata',
      password: 'app-secret-password',
    );

    setUp(() {
      server = _InMemoryWebDavServer(requireDigestAuth: true);
      dbA = KonataDatabaseBundle.openInMemory();
      dbB = KonataDatabaseBundle.openInMemory();
      prefsA = ScopedPrefsStore(dbA.userState);
      prefsB = ScopedPrefsStore(dbB.userState);
      dbA.userState.syncMeta.put(SyncDeviceStore.metaKeyDeviceId, 'device_a', updatedAtMs: 1);
      dbB.userState.syncMeta.put(SyncDeviceStore.metaKeyDeviceId, 'device_b', updatedAtMs: 1);
      storeA = SyncDeviceStore(dbA.userState.syncMeta, nowMs: () => 5000);
      storeB = SyncDeviceStore(dbB.userState.syncMeta, nowMs: () => 6000);
      eventBusA = InMemoryDomainEventBus();
      eventBusB = InMemoryDomainEventBus();

      final transport = WebDavSyncTransport(clientFactory: (_) => server.createClient());
      coordinatorA = WebDavSyncCoordinator(
        databases: dbA,
        scopedPrefs: prefsA,
        deviceStore: storeA,
        transport: transport,
        nowMs: () => 5000,
        eventBus: eventBusA,
      );
      coordinatorB = WebDavSyncCoordinator(
        databases: dbB,
        scopedPrefs: prefsB,
        deviceStore: storeB,
        transport: transport,
        nowMs: () => 6000,
        eventBus: eventBusB,
      );
    });

    tearDown(() async {
      await eventBusA.dispose();
      await eventBusB.dispose();
      await dbA.close();
      await dbB.close();
    });

    test('远端清单的空白、编码和格式错误分别报告，不发起写入', () async {
      final transport = WebDavSyncTransport(clientFactory: (_) => server.createClient());
      const path = '/dav/konata-sync/manifest.json';
      for (final (blob, message) in [
        (utf8.encode('\ufeff\u3000\n'), '远端 manifest.json 内容为空，已终止同步'),
        (Uint8List.fromList([0x21, 0xff]), '远端 manifest.json 编码无效'),
        (utf8.encode('{"schemaVersion":}'), '远端 manifest.json 格式损坏'),
        (utf8.encode('null'), '远端 manifest.json 结构无效'),
      ]) {
        server.files[path] = blob;
        await expectLater(
          transport.fetchManifest(webDavConfig),
          throwsA(isA<WebDavSyncException>().having((e) => e.message, '错误说明', message)),
        );
      }
      server.files[path] = utf8.encode('\ufeff${jsonEncode(const WebDavSyncManifest().toJson())}');
      expect((await transport.fetchManifest(webDavConfig)).manifest.slices, isEmpty);
      expect(server.countRequests('PUT'), 0);
    });

    test('分片及清单分块编码保持字节顺序，质询重试后可重新下载', () async {
      final transport = WebDavSyncTransport(clientFactory: (_) => server.createClient());
      final payload = SyncSlicePayload(
        sliceId: PrefsSyncSlice.id,
        schemaVersion: 1,
        exportedAtMs: 900,
        sourceDeviceId: 'device_a',
        data: {
          'title': '动画🎵\u0000\n"\\' * 1500,
          'entries': [1, null, 2.5, false],
        },
      );
      final hash = SyncSanitizer.computeSliceDataSha256(
        sliceId: payload.sliceId,
        schemaVersion: payload.schemaVersion,
        data: payload.data,
      );
      final path = WebDavSyncTransport.buildShardRelativePath(
        sliceId: payload.sliceId,
        deviceId: payload.sourceDeviceId,
        sha256: hash,
      );
      final watermark = WebDavSliceWatermark(
        sliceId: payload.sliceId,
        deviceId: payload.sourceDeviceId,
        deviceName: '播放器',
        platform: 'windows',
        schemaVersion: payload.schemaVersion,
        updatedAtMs: 900,
        shardPath: path,
        sha256: hash,
      );
      await transport.uploadSliceShard(config: webDavConfig, watermark: watermark, payload: payload);
      final expected = utf8.encode(jsonEncode({...payload.toJson(), 'sha256': hash}));
      expect(server.files['/dav/konata-sync/$path'], orderedEquals(gzip.encode(expected)));
      expect(server.countRequests('PUT', pathContains: path), 2);
      final manifest = const WebDavSyncManifest().withEntry(watermark);
      await transport.uploadManifest(
        webDavConfig,
        manifest,
        expected: const WebDavManifestSnapshot(WebDavSyncManifest(), exists: false),
      );
      expect(server.files['/dav/konata-sync/manifest.json'], orderedEquals(utf8.encode(jsonEncode(manifest.toJson()))));
      final downloaded = await transport.downloadSliceShard(webDavConfig, watermark);
      expect(downloaded.payload.toJson(), payload.toJson());
    });

    test('清单超过实际字节上限时不发送请求', () async {
      final transport = WebDavSyncTransport(clientFactory: (_) => server.createClient());
      final watermark = WebDavSliceWatermark(
        sliceId: PrefsSyncSlice.id,
        deviceId: 'device_a',
        deviceName: '名' * (WebDavSyncTransport.maxManifestBytes ~/ 3 + 1),
        platform: 'windows',
        schemaVersion: 1,
        updatedAtMs: 900,
        shardPath: 'slices/prefs_device_a.json.gz',
        sha256: '0' * 64,
      );
      await expectLater(
        transport.uploadManifest(
          webDavConfig,
          const WebDavSyncManifest().withEntry(watermark),
          expected: const WebDavManifestSnapshot(WebDavSyncManifest(), exists: false),
        ),
        throwsA(isA<WebDavSyncException>().having((e) => e.message, '错误说明', '同步清单超过 4 MiB 安全上限')),
      );
      expect(server.requestLog, isEmpty);
    });

    test('连接测试验证真实文件读写并清理探测文件，拒绝只读服务端', () async {
      await coordinatorA.testConnection(webDavConfig);
      expect(server.files, isEmpty);
      expect(server.countRequests('PUT', pathContains: 'konata-probe-'), 6);
      expect(server.countRequests('GET', pathContains: 'konata-probe-'), 3);
      expect(server.countRequests('DELETE', pathContains: 'konata-probe-'), 2);
      expect(server.countRequests('PUT', pathContains: '/slices/konata-probe-'), 2);
      expect(server.countRequests('DELETE', pathContains: '/slices/konata-probe-'), 1);
      server.denyWrites = true;
      await expectLater(
        coordinatorA.testConnection(webDavConfig),
        throwsA(isA<WebDavSyncException>().having((e) => e.statusCode, 'status', 405)),
      );
      expect(server.files, isEmpty);
    });

    test('首次探测响应丢失时仅清理能够确认归属的文件', () async {
      for (final mode in ['before', 'after']) {
        for (final shard in [false, true]) {
          server.initialProbeFailure = mode;
          server.failShardProbeOnly = shard;
          server.requestLog.clear();
          await expectLater(
            coordinatorA.testConnection(webDavConfig),
            throwsA(isA<WebDavSyncException>().having((e) => e.statusCode, 'status', isNull)),
          );
          expect(server.files, isEmpty);
          expect(
            server.countRequests('DELETE', pathContains: 'konata-probe-'),
            (shard ? 1 : 0) + (mode == 'after' ? 1 : 0),
          );
        }
      }
      server.failShardProbeOnly = false;
      for (final mode in ['foreign', 'conflict']) {
        server.initialProbeFailure = mode;
        server.requestLog.clear();
        await expectLater(coordinatorA.testConnection(webDavConfig), throwsA(isA<WebDavSyncException>()));
        expect(server.files.values.single, [1, 2, 3]);
        expect(server.countRequests('DELETE', pathContains: 'konata-probe-'), 0);
        server.files.clear();
      }
    });

    test('首次响应丢失且缺少强标记时不冒险删除测试文件', () async {
      server.initialProbeFailure = 'after';
      server.includeEtags = false;
      await expectLater(
        coordinatorA.testConnection(webDavConfig),
        throwsA(
          isA<WebDavSyncException>()
              .having((e) => e.statusCode, 'status', isNull)
              .having((e) => e.message, 'message', contains('ETag')),
        ),
      );
      expect(server.files, hasLength(1));
      expect(server.countRequests('DELETE', pathContains: 'konata-probe-'), 0);
    });

    test('首次创建响应丢失且归属已确认但清理失败时保留双重错误', () async {
      server.initialProbeFailure = 'after';
      server.rejectProbeDelete = true;
      await expectLater(
        coordinatorA.testConnection(webDavConfig),
        throwsA(
          isA<WebDavSyncException>()
              .having((e) => e.statusCode, 'status', isNull)
              .having((e) => e.message, 'message', contains('HTTP 403')),
        ),
      );
      expect(server.files, hasLength(1));
    });

    test('强实体标记拒绝空白、控制字符及组合标记', () {
      for (final tag in [null, 'W/"weak"', '"a b"', '"a\t"', '"a"\n', '"a","b"', '"a\u0000"', '"中文"']) {
        expect(
          () => WebDavManifestSnapshot(const WebDavSyncManifest(), exists: true, etag: tag).requireWritable(),
          throwsA(isA<WebDavSyncException>()),
        );
      }
      for (final tag in ['""', '"a-1:~"', '"\u0080\u00ff"']) {
        expect(
          () => WebDavManifestSnapshot(const WebDavSyncManifest(), exists: true, etag: tag).requireWritable(),
          returnsNormally,
        );
      }
    });

    test('分片拒绝重复创建的 405 与正式同步复用行为一致', () async {
      server.rejectExistingShardsWith405 = true;
      await coordinatorA.testConnection(webDavConfig);
      expect(server.files, isEmpty);
      expect(server.countRequests('PUT', pathContains: '/slices/konata-probe-'), 2);
    });

    test('条件创建被忽略或冲突后内容被篡改时拒绝连接', () async {
      for (final mode in ['root', 'shard', 'mutate']) {
        server.ignoreConditionalCreate = mode == 'root';
        server.ignoreShardConditionalCreate = mode == 'shard';
        server.mutateOnConditionalCreateConflict = mode == 'mutate';
        await expectLater(coordinatorA.testConnection(webDavConfig), throwsA(isA<WebDavSyncException>()));
        expect(server.files, isEmpty);
        expect(server.countRequests('PUT', pathContains: 'manifest.json'), 0);
      }
    });

    test('实际同步首次发布前拒绝不安全的条件写入能力', () async {
      for (final mode in ['root', 'shard', 'mutate', 'overwrite']) {
        server.ignoreConditionalCreate = mode == 'root';
        server.ignoreShardConditionalCreate = mode == 'shard';
        server.mutateOnConditionalCreateConflict = mode == 'mutate';
        server.rejectConditionalOverwrite = mode == 'overwrite';
        server.requestLog.clear();
        await expectLater(coordinatorA.syncNow(webDavConfig), throwsA(isA<WebDavSyncException>()));
        expect(server.files, isEmpty);
        expect(server.countRequests('PUT', pathContains: 'manifest.json'), 0);
        expect(server.countRequests('PUT', pathContains: 'device_a_'), 0);
        expect(storeA.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
        expect(storeA.readLocalSliceSha256('prefs_slice'), isNull);
      }
    });

    test('实际同步重新发布前重新验证能力且保留原有远端文件', () async {
      await coordinatorA.syncNow(webDavConfig);
      final previous = Map<String, Uint8List>.of(server.files);
      prefsA.write(appearanceSlice, {'themeMode': 'dark'});
      server.ignoreShardConditionalCreate = true;
      server.requestLog.clear();
      await expectLater(coordinatorA.syncNow(webDavConfig), throwsA(isA<WebDavSyncException>()));
      expect(server.files, previous);
      expect(server.countRequests('PUT', pathContains: 'manifest.json'), 0);
      expect(server.countRequests('PUT', pathContains: 'device_a_'), 0);
    });

    test('同设备连续发布复用目录检查且保留两组条件写探测', () async {
      prefsA.write(appearanceSlice, {'themeMode': 'dark'});
      await coordinatorA.syncNow(webDavConfig);
      server.requestLog.clear();
      prefsA.write(appearanceSlice, {'themeMode': 'light'}, sourceDeviceId: 'device_a');
      final result = await coordinatorA.syncNow(webDavConfig);
      expect(result.uploadedShards, 1);
      expect(server.requestLog.length, 14);
      expect(server.countRequests('PUT', pathContains: 'manifest.json'), 1);
      expect(server.manifestWrites.last.ifMatch, isNotNull);
      expect(server.manifestWrites.last.ifNoneMatch, isNull);
      expect(server.requestLog.where((r) => r.contains('konata-probe-')).length, 11);
      expect(server.countRequests('MKCOL'), 0);
    });

    test('实际同步每次发布只探测一次，无变更时零探测', () async {
      final first = await coordinatorA.syncNow(webDavConfig);
      expect(first.uploadedShards, 3);
      expect(server.countRequests('PUT', pathContains: 'konata-probe-'), 6);
      expect(server.countRequests('GET', pathContains: 'konata-probe-'), 3);
      expect(server.countRequests('DELETE', pathContains: 'konata-probe-'), 2);
      expect(server.files.keys.where((path) => path.contains('konata-probe-')), isEmpty);
      server.requestLog.clear();
      final unchanged = await coordinatorA.syncNow(webDavConfig);
      expect(unchanged.uploadedShards, 0);
      expect(server.countRequests('PUT'), 0);
      expect(server.countRequests('GET', pathContains: '/slices/'), 0);
      expect(server.countRequests('DELETE'), 0);
    });

    test('正式同步保留能力探测原始错误与清理错误', () async {
      server.rejectConditionalOverwrite = true;
      server.rejectProbeDelete = true;
      await expectLater(
        coordinatorA.syncNow(webDavConfig),
        throwsA(
          isA<WebDavSyncException>()
              .having((e) => e.statusCode, 'status', 501)
              .having((e) => e.message, 'message', contains('HTTP 403')),
        ),
      );
      expect(server.files.keys.single, contains('konata-probe-'));
      expect(server.countRequests('PUT', pathContains: 'manifest.json'), 0);
      expect(storeA.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
    });

    test('清单目录可写而分片目录拒绝创建时不得通过连接测试', () async {
      server.denyShardWrites = true;
      await expectLater(
        coordinatorA.testConnection(webDavConfig),
        throwsA(isA<WebDavSyncException>().having((e) => e.statusCode, 'status', 405)),
      );
      expect(server.files, isEmpty);
      expect(server.countRequests('PUT', pathContains: 'manifest.json'), 0);
    });

    test('拒绝不支持条件覆盖的 WebDAV，清理测试文件且不修改清单', () async {
      server.rejectConditionalOverwrite = true;
      await expectLater(
        coordinatorA.testConnection(webDavConfig),
        throwsA(isA<WebDavSyncException>().having((e) => e.statusCode, 'status', 501)),
      );
      expect(server.files, isEmpty);
      expect(server.countRequests('PUT', pathContains: 'manifest.json'), 0);
    });

    test('清理失败不得覆盖条件写入的原始错误', () async {
      server.rejectConditionalOverwrite = true;
      server.rejectProbeDelete = true;
      await expectLater(
        coordinatorA.testConnection(webDavConfig),
        throwsA(
          isA<WebDavSyncException>()
              .having((e) => e.statusCode, 'status', 501)
              .having((e) => e.message, 'message', contains('HTTP 403')),
        ),
      );
      expect(server.countRequests('PUT', pathContains: 'manifest.json'), 0);
    });

    test('单独清理失败仍报告错误', () async {
      server.rejectProbeDelete = true;
      await expectLater(
        coordinatorA.testConnection(webDavConfig),
        throwsA(isA<WebDavSyncException>().having((e) => e.statusCode, 'status', 403)),
      );
    });

    test('目录已存在时核实 405，目录无法创建时不得继续上传', () async {
      await coordinatorA.testConnection(webDavConfig);
      final directories = Set<String>.of(server.createdDirs);
      expect(directories, hasLength(2));
      await coordinatorA.testConnection(webDavConfig);
      expect(server.createdDirs, directories);
      // 两次初始化前各核对一次根目录，第二次另有两次已存在目录的可访问性检查。
      expect(server.countRequests('PROPFIND'), 4);
      expect(server.files, isEmpty);

      server.createdDirs.clear();
      server.denyDirectoryCreation = true;
      final puts = server.countRequests('PUT');
      await expectLater(
        coordinatorA.testConnection(webDavConfig),
        throwsA(isA<WebDavSyncException>().having((e) => e.statusCode, 'status', 405)),
      );
      expect(server.countRequests('PUT'), puts);
      expect(server.files, isEmpty);
    });

    test('扩展切片第二条SQL失败时双库回滚，不发布水位或完成事件，重试成功', () async {
      final extensionA = _TransactionFaultSlice(dbA);
      final extensionB = _TransactionFaultSlice(dbB);
      final transport = WebDavSyncTransport(clientFactory: (_) => server.createClient());
      final a = WebDavSyncCoordinator(
        databases: dbA,
        scopedPrefs: prefsA,
        deviceStore: storeA,
        transport: transport,
        extraSlices: [extensionA],
      );
      final b = WebDavSyncCoordinator(
        databases: dbB,
        scopedPrefs: prefsB,
        deviceStore: storeB,
        transport: transport,
        extraSlices: [extensionB],
        eventBus: eventBusB,
      );
      prefsA.write(appearanceSlice, {'themeMode': 'dark'}, sourceDeviceId: 'device_a');
      dbA.library.works.upsert(const WorkRecord(id: WorkId.trusted('rollback-work'), title: '远端作品'));
      extensionA.seed();
      await a.syncNow(webDavConfig);
      final events = <DomainEvent>[];
      final sub = eventBusB.stream.listen(events.add);
      addTearDown(sub.cancel);
      dbB.userState.engine.runTransaction((tx) {
        tx.execute(
          "CREATE TRIGGER audit_fail_second BEFORE INSERT ON lyric_user_overrides WHEN NEW.override_key = 'track::second' BEGIN SELECT RAISE(ABORT, 'audit second write'); END;",
        );
      });
      server.requestLog.clear();
      await expectLater(
        b.syncNow(webDavConfig),
        throwsA(predicate<Object>((e) => e.toString().contains('audit second write'))),
      );
      await Future<void>.delayed(Duration.zero);
      expect(dbB.library.works.listVisible(), isEmpty);
      expect(prefsB.read(appearanceSlice), isEmpty);
      expect(dbB.userState.lyricUserOverrides.listAll(includeDeleted: true), isEmpty);
      for (final slice in a.registeredSlices) {
        expect(storeB.readRemoteSliceSha256(slice.sliceId, 'device_a'), isNull);
        expect(storeB.readLocalSliceSha256(slice.sliceId), isNull);
      }
      expect(storeB.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      expect(events.whereType<SyncCompletedEvent>(), isEmpty);
      expect(server.countRequests('PUT'), 0);
      dbB.userState.engine.runTransaction((tx) => tx.execute('DROP TRIGGER audit_fail_second;'));
      final outcome = await b.syncNow(webDavConfig);
      await Future<void>.delayed(Duration.zero);
      expect(outcome.downloadedShards, 4);
      expect(dbB.library.works.listVisible().single.title, '远端作品');
      expect(prefsB.read(appearanceSlice)['themeMode'], 'dark');
      expect(dbB.userState.lyricUserOverrides.listAll(), hasLength(2));
      expect(events.whereType<SyncCompletedEvent>(), hasLength(1));
    });
    test('WebDAV 首次提交失败时用户库和合并水位必须回滚', () async {
      prefsA.write(appearanceSlice, {'themeMode': 'dark'}, sourceDeviceId: 'device_a');
      dbA.library.works.upsert(const WorkRecord(id: WorkId.trusted('commit-fixture'), title: '隔离作品'));
      await coordinatorA.syncNow(webDavConfig);
      final events = <DomainEvent>[];
      final sub = eventBusB.stream.listen(events.add);
      addTearDown(sub.cancel);
      dbB.library.engine.execute(
        'CREATE TABLE commit_fixture(work_id TEXT NOT NULL REFERENCES works(id) DEFERRABLE INITIALLY DEFERRED);',
      );
      dbB.library.engine.execute(
        "CREATE TRIGGER commit_fixture_trigger AFTER INSERT ON works BEGIN INSERT INTO commit_fixture VALUES ('missing-work'); END;",
      );
      server.requestLog.clear();
      await expectLater(
        coordinatorB.syncNow(webDavConfig),
        throwsA(predicate<Object>((error) => error.toString().contains('FOREIGN KEY constraint failed'))),
      );
      await Future<void>.delayed(Duration.zero);
      expect(dbB.library.works.listVisible(), isEmpty);
      expect(prefsB.read(appearanceSlice), isEmpty);
      for (final slice in coordinatorA.registeredSlices) {
        expect(storeB.readRemoteSliceSha256(slice.sliceId, 'device_a'), isNull);
      }
      expect(storeB.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      expect(events.whereType<SyncCompletedEvent>(), isEmpty);
      expect(server.countRequests('PUT'), 0);
      dbB.library.engine.execute('DROP TRIGGER commit_fixture_trigger;');
      await coordinatorB.syncNow(webDavConfig);
      await Future<void>.delayed(Duration.zero);
      expect(dbB.library.works.listVisible().single.title, '隔离作品');
      expect(prefsB.read(appearanceSlice)['themeMode'], 'dark');
      expect(events.whereType<SyncCompletedEvent>(), hasLength(1));
    });

    test('合并水位失败整轮回滚，文件库恢复后跳过已合并远端分片', () async {
      prefsA.write(appearanceSlice, {'themeMode': 'dark'}, sourceDeviceId: 'device_a');
      dbA.library.works.upsert(const WorkRecord(id: WorkId.trusted('durable-fixture'), title: '恢复作品'));
      await coordinatorA.syncNow(webDavConfig);
      final parent = Directory('.dart_tool/durable_webdav_fixture').absolute;
      parent.createSync(recursive: true);
      final root = parent.createTempSync('case_');
      final paths = PortableStorageRootService(overrideRootPath: root.path);
      var target = await KonataDatabaseBundle.openFromStorageRoot(paths);
      addTearDown(() async {
        await target.close();
        root.deleteSync(recursive: true);
      });
      target.userState.syncMeta.put(SyncDeviceStore.metaKeyDeviceId, 'device_durable_b', updatedAtMs: 1);
      final events = <DomainEvent>[];
      final sub = eventBusB.stream.listen(events.add);
      addTearDown(sub.cancel);

      SyncDeviceStore store() => SyncDeviceStore(target.userState.syncMeta, nowMs: () => 6000);
      WebDavSyncCoordinator coordinator() => WebDavSyncCoordinator(
        databases: target,
        scopedPrefs: ScopedPrefsStore(target.userState),
        deviceStore: store(),
        transport: WebDavSyncTransport(clientFactory: (_) => server.createClient()),
        nowMs: () => 6000,
        eventBus: eventBusB,
      );

      target.userState.engine.execute(
        "CREATE TRIGGER fail_watermark BEFORE INSERT ON sync_meta "
        "WHEN NEW.meta_key LIKE 'webdav_remote_sha256::%' "
        "BEGIN SELECT RAISE(ABORT,'fixture watermark failure'); END;",
      );
      server.requestLog.clear();
      await expectLater(
        coordinator().syncNow(webDavConfig),
        throwsA(predicate<Object>((e) => e.toString().contains('fixture watermark failure'))),
      );
      expect(target.library.works.listVisible(), isEmpty);
      expect(ScopedPrefsStore(target.userState).read(appearanceSlice), isEmpty);
      for (final slice in coordinatorA.registeredSlices) {
        expect(store().readRemoteSliceSha256(slice.sliceId, 'device_a'), isNull);
      }
      expect(server.countRequests('PUT'), 0);
      target.userState.engine.execute('DROP TRIGGER fail_watermark;');
      target.userState.engine.execute(
        'CREATE TEMP TRIGGER fail_marker BEFORE INSERT ON main.konata_pair_applied '
        "BEGIN SELECT RAISE(ABORT,'fixture marker failure'); END;",
      );
      await expectLater(coordinator().syncNow(webDavConfig), throwsStateError);
      expect(() => target.library.works.listVisible(), throwsStateError);
      await Future<void>.delayed(Duration.zero);
      expect(events.whereType<SyncCompletedEvent>(), isEmpty);
      expect(server.countRequests('PUT'), 0);
      await target.close();
      target = await KonataDatabaseBundle.openFromStorageRoot(paths);
      expect(target.library.works.listVisible().single.title, '恢复作品');
      expect(ScopedPrefsStore(target.userState).read(appearanceSlice)['themeMode'], 'dark');
      for (final slice in coordinatorA.registeredSlices) {
        expect(store().readRemoteSliceSha256(slice.sliceId, 'device_a'), isNotNull);
      }
      expect(store().readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      expect(target.library.engine.select('SELECT * FROM konata_pair_decision;'), isEmpty);
      server.requestLog.clear();
      final outcome = await coordinator().syncNow(webDavConfig);
      expect(outcome.downloadedShards, 0);
      expect(
        server.requestLog.where(
          (entry) => entry.startsWith('GET ') && entry.endsWith('.json.gz') && !entry.contains('konata-probe-'),
        ),
        isEmpty,
      );
      expect(target.library.works.listVisible(), hasLength(1));
      expect(store().readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), '6000');
      await Future<void>.delayed(Duration.zero);
      expect(events.whereType<SyncCompletedEvent>(), isEmpty);
    });

    test('旧版或损坏远端清单拒绝同步且绝不上传覆盖', () async {
      const manifestPath = '/dav/konata-sync/manifest.json';
      for (final content in [
        '',
        '{}',
        '{"schemaVersion":1,"devices":{"old":{"deviceId":"old"}}}',
        '{"schemaVersion":3,"slices":{}}',
        '{"schemaVersion":4,"slices":{}}',
        '{"schemaVersion":2,"slices":{"bad":null}}',
        '{"schemaVersion":2,"slices":{"bad":{"sliceId":"prefs_slice","deviceId":"old","schemaVersion":1,"updatedAtMs":1,"shardPath":"slices/old.json.gz","sha256":""}}}',
      ]) {
        final bytes = Uint8List.fromList(utf8.encode(content));
        server.files[manifestPath] = bytes;
        server.requestLog.clear();
        await expectLater(
          coordinatorA.syncNow(webDavConfig),
          throwsA(anyOf(isA<FormatException>(), isA<WebDavSyncException>())),
        );
        expect(server.countRequests('PUT'), 0);
        expect(server.files[manifestPath], orderedEquals(bytes));
      }
    });

    test('支持 Digest 质询重放、规范目录 manifest.json + slices/*.json.gz 写入与双向合流', () async {
      // 设备 A 写入作品、本地自定义封面（应归零为 null）与观看历史，并配置 WebDAV。
      prefsA.write(appearanceSlice, <String, Object?>{'themeMode': 'dark'});
      final workId = WorkId('w-a');
      final epId = EpisodeId('ep-a-1');
      dbA.library.works.upsert(
        WorkRecord(
          id: workId,
          tmdbId: 31910,
          tmdbMediaType: TmdbMediaType.tv,
          matchedSeason: 1,
          title: '轻音少女',
          posterRef: const ArtworkRef.localCustom(localPath: 'photos/device_a_secret_cover.png', locked: true),
          logoRef: const ArtworkRef.remote(source: ArtworkSource.fanart, uri: 'https://assets.fanart.tv/k_on_logo.png'),
          isManualLocked: true,
          updatedAtMs: 4000,
          sourceDeviceId: 'device_a',
        ),
      );
      dbA.library.episodes.upsert(
        EpisodeRecord(id: epId, workId: workId, seasonNumber: 1, episodeNumber: 1, title: '废部！', updatedAtMs: 4000),
      );
      dbA.userState.playbackRecords.upsert(
        PlaybackRecordEntity(
          id: '${workId.value}::${epId.value}',
          canonicalKey: 'tmdb:tv:31910:s1::s1::e1',
          workId: workId,
          episodeId: epId,
          variantId: VariantId('var-a-1'),
          seasonNumber: 1,
          episodeNumber: 1,
          episodeTitle: '废部！',
          sourceKind: MediaSourceKind.local,
          playedAtMs: 4500,
          positionSeconds: 820,
          durationSeconds: 1440,
          isCompleted: false,
          updatedAtMs: 4500,
          sourceDeviceId: 'device_a',
        ),
      );

      final outcomeA = await coordinatorA.syncNow(webDavConfig);
      expect(outcomeA.uploadedShards, 3);
      expect(outcomeA.downloadedShards, 0);

      // 检验远端目录路径、文件清单及严格零凭据/零本地自定义路径泄露。
      expect(server.files.containsKey('/dav/konata-sync/manifest.json'), isTrue);
      expect(
        server.files.keys.any(
          (path) => path.startsWith('/dav/konata-sync/slices/prefs_slice_device_a_') && path.endsWith('.json.gz'),
        ),
        isTrue,
      );
      expect(
        server.files.keys.any(
          (path) =>
              path.startsWith('/dav/konata-sync/slices/playback_history_slice_device_a_') && path.endsWith('.json.gz'),
        ),
        isTrue,
      );
      expect(
        server.files.keys.any(
          (path) =>
              path.startsWith('/dav/konata-sync/slices/library_catalog_slice_device_a_') && path.endsWith('.json.gz'),
        ),
        isTrue,
      );

      for (final entry in server.files.entries) {
        final content = entry.key.endsWith('.gz') ? utf8.decode(gzip.decode(entry.value)) : utf8.decode(entry.value);
        expect(content, isNot(contains('app-secret-password')));
        expect(content, isNot(contains('device_a_secret_cover.png')));
      }

      // 设备 B 执行同步，监听 SyncCompletedEvent 并验证三切片均正确合流落盘。
      final eventsB = <DomainEvent>[];
      final subB = eventBusB.stream.listen(eventsB.add);
      addTearDown(subB.cancel);

      final outcomeB = await coordinatorB.syncNow(webDavConfig);
      await Future<void>.delayed(Duration.zero);

      expect(outcomeB.downloadedShards, 3);
      expect(outcomeB.uploadedShards, 3);
      expect(
        outcomeB.updatedSliceIds,
        equals(<String>{'prefs_slice', 'playback_history_slice', 'library_catalog_slice'}),
      );
      expect(prefsB.read(appearanceSlice)['themeMode'], 'dark');
      final syncedWorkB = dbB.library.works.listVisible().single;
      expect(syncedWorkB.title, '轻音少女');
      expect(syncedWorkB.posterRef, isNull);
      expect((syncedWorkB.logoRef! as RemoteArtworkRef).uri, 'https://assets.fanart.tv/k_on_logo.png');
      expect(syncedWorkB.isManualLocked, isTrue);
      expect(
        dbB.userState.playbackRecords.listAllWithTombstones().where((r) => !r.isDeleted).single.positionSeconds,
        820,
      );

      final syncCompletedB = eventsB.whereType<SyncCompletedEvent>().single;
      expect(syncCompletedB.channel, SyncChannelIds.webDav);
    });

    test('首次同步同时发布，412 重读后保留两个设备全部水位', () async {
      server.manifestBarrier = Completer<void>();
      await Future.wait([coordinatorA.syncNow(webDavConfig), coordinatorB.syncNow(webDavConfig)]);
      final manifest = WebDavSyncManifest.fromJson(
        jsonDecode(utf8.decode(server.files['/dav/konata-sync/manifest.json']!)) as Map<String, Object?>,
      );
      expect(manifest.slices.length, 6);
      expect(manifest.slices.values.map((wm) => wm.deviceId).toSet(), {'device_a', 'device_b'});
      expect(server.conflicts, 1);
      for (final wm in manifest.slices.values) {
        expect(server.files.containsKey('/dav/konata-sync/${wm.shardPath}'), isTrue);
      }
      await coordinatorA.syncNow(webDavConfig);
      await coordinatorB.syncNow(webDavConfig);
    });

    test('已有清单同时更新，保留旧分片字节与双方新水位', () async {
      await coordinatorA.syncNow(webDavConfig);
      await coordinatorB.syncNow(webDavConfig);
      await coordinatorA.syncNow(webDavConfig);
      final previous = Map<String, Uint8List>.of(server.files);
      prefsA.write(appearanceSlice, {'themeMode': 'dark'}, sourceDeviceId: 'device_a');
      prefsB.write(appearanceSlice, {'themeMode': 'light'}, sourceDeviceId: 'device_b');
      server.manifestBarrier = Completer<void>();
      await Future.wait([coordinatorA.syncNow(webDavConfig), coordinatorB.syncNow(webDavConfig)]);
      expect(server.conflicts, 1);
      final manifest = WebDavSyncManifest.fromJson(
        jsonDecode(utf8.decode(server.files['/dav/konata-sync/manifest.json']!)) as Map<String, Object?>,
      );
      expect(manifest.slices.length, 6);
      for (final entry in previous.entries.where((e) => e.key.endsWith('.gz'))) {
        expect(server.files[entry.key], orderedEquals(entry.value));
      }
      expect(
        manifest.findEntry('prefs_slice', 'device_a')!.shardPath,
        isNot(manifest.findEntry('prefs_slice', 'device_b')!.shardPath),
      );
      await coordinatorA.syncNow(webDavConfig);
      await coordinatorB.syncNow(webDavConfig);
    });

    test('旧偏好分片可升级，两端独立编辑合流且重复同步不上传', () async {
      const detail = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'feature_detail.display',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.portable,
        mergeByField: true,
        defaultValue: {'showCdTab': true, 'showScanTab': true},
        encode: _identityEncode,
        decode: _identityDecode,
      );
      const baseline = {'showCdTab': true, 'showScanTab': true, 'density': 'normal'};
      for (final db in [dbA, dbB]) {
        db.userState.scopedPrefs.upsert(
          ScopedPrefRecord(
            namespace: detail.namespace,
            schemaVersion: 1,
            syncPolicy: SyncPolicy.portable,
            payloadJson: jsonEncode(baseline),
            updatedAtMs: 100,
            sourceDeviceId: 'legacy',
          ),
        );
      }
      const legacy = SyncSlicePayload(
        sliceId: PrefsSyncSlice.id,
        schemaVersion: 1,
        exportedAtMs: 900,
        sourceDeviceId: 'legacy',
        data: {
          'entries': [
            {
              'namespace': 'feature_detail.display',
              'schemaVersion': 1,
              'payload': baseline,
              'updatedAtMs': 900,
              'sourceDeviceId': 'legacy',
            },
          ],
        },
      );
      final hash = SyncSanitizer.computeSliceDataSha256(
        sliceId: legacy.sliceId,
        schemaVersion: legacy.schemaVersion,
        data: legacy.data,
      );
      final path = WebDavSyncTransport.buildShardRelativePath(
        sliceId: legacy.sliceId,
        deviceId: legacy.sourceDeviceId,
        sha256: hash,
      );
      final watermark = WebDavSliceWatermark(
        sliceId: legacy.sliceId,
        deviceId: legacy.sourceDeviceId,
        deviceName: '旧设备',
        platform: 'windows',
        schemaVersion: 1,
        updatedAtMs: 900,
        shardPath: path,
        sha256: hash,
      );
      final manifest = const WebDavSyncManifest().withEntry(watermark);
      server.files['/dav/konata-sync/manifest.json'] = Uint8List.fromList(utf8.encode(jsonEncode(manifest.toJson())));
      server.files['/dav/konata-sync/$path'] = Uint8List.fromList(
        gzip.encode(utf8.encode(jsonEncode({...legacy.toJson(), 'sha256': hash}))),
      );

      prefsA.write(detail, {...baseline, 'showCdTab': false, 'density': 'compact'}, updatedAtMs: 200);
      prefsB.write(detail, {...baseline, 'showScanTab': false, 'density': 'wide'}, updatedAtMs: 200);
      final config = webDavConfig.copyWith(selectedSliceIds: {PrefsSyncSlice.id});
      await coordinatorA.syncNow(config);
      await coordinatorB.syncNow(config);
      await coordinatorA.syncNow(config);
      final repeated = await coordinatorB.syncNow(config);
      expect(repeated.uploadedShards, 0);
      for (final prefs in [prefsA, prefsB]) {
        expect(prefs.read(detail), {'showCdTab': false, 'showScanTab': false, 'density': 'wide'});
      }
      final upgraded = WebDavSyncManifest.fromJson(
        jsonDecode(utf8.decode(server.files['/dav/konata-sync/manifest.json']!)) as Map<String, Object?>,
      );
      expect(upgraded.findEntry(PrefsSyncSlice.id, 'device_a')?.schemaVersion, 2);
      expect(upgraded.findEntry(PrefsSyncSlice.id, 'device_b')?.schemaVersion, 2);
      expect(upgraded.findEntry(PrefsSyncSlice.id, 'legacy')?.schemaVersion, 1);
    });

    const manifestRoot = '/dav/konata-sync/manifest';
    String versionPath(int index) {
      final root = jsonDecode(utf8.decode(server.files['$manifestRoot.json']!)) as Map<String, Object?>;
      return '$manifestRoot-${root['rootId']}-$index.json';
    }

    WebDavSyncCoordinator reopenDeviceB() => WebDavSyncCoordinator(
      databases: dbB,
      scopedPrefs: prefsB,
      deviceStore: storeB,
      transport: WebDavSyncTransport(clientFactory: (_) => server.createClient()),
      nowMs: () => 8000,
    );

    for (final mode in ['版本稳定', '读取标记前变更', '读取标记后变更']) {
      test('仅 HEAD 有强 ETag 时用条件 GET 核实同一份清单 · $mode', () async {
        const path = '$manifestRoot.json';
        server.includeEtags = false;
        server.headTag = (_, bytes) => server.etag(bytes);
        await coordinatorA.syncNow(webDavConfig);
        final original = server.files[path]!;
        expect((jsonDecode(utf8.decode(original)) as Map<String, Object?>)['schemaVersion'], 2);
        final changed = Uint8List.fromList([...original, 32]);
        final expectedTag = server.etag(mode == '读取标记前变更' ? changed : original);
        server.headTag = (resource, bytes) {
          if (resource != path) return server.etag(bytes);
          // 变更在取标记前发生，核验请求会成功但正文不同。发生在之后，则服务端返回 412。
          if (mode != '版本稳定') server.files[path] = changed;
          return expectedTag;
        };
        server.requestLog.clear();
        prefsA.write(appearanceSlice, {'themeMode': 'dark'}, sourceDeviceId: 'device_a');
        if (mode == '版本稳定') {
          await coordinatorA.syncNow(webDavConfig);
          expect(server.manifestWrites.last.ifMatch, expectedTag);
          expect(server.manifestWrites.last.path, path);
        } else {
          await expectLater(coordinatorA.syncNow(webDavConfig), throwsA(isA<WebDavSyncException>()));
          expect(server.countRequests('PUT'), 0);
          expect(server.files[path], orderedEquals(changed));
        }
        expect(server.conditionalReads[path], expectedTag);
      });
    }

    void expectAppendOnly() {
      expect(server.manifestWrites, isNotEmpty);
      for (final write in server.manifestWrites) {
        expect(write.ifNoneMatch, '*', reason: write.path);
        expect(write.ifMatch, isNull, reason: write.path);
      }
      expect(server.files.keys.where((p) => p.contains('konata-probe-')), isEmpty);
    }

    for (final weak in [false, true]) {
      test('追加清单支持${weak ? '弱' : '无'} ETag，重开后即使获得强标记也只追加，两设备可互相同步', () async {
        server.includeEtags = weak;
        server.weakEtags = weak;
        await coordinatorA.testConnection(webDavConfig);
        expect(server.files, isEmpty);
        prefsA.write(appearanceSlice, {'themeMode': 'dark'}, updatedAtMs: 1000, sourceDeviceId: 'device_a');
        await coordinatorA.syncNow(webDavConfig);
        final root = Uint8List.fromList(server.files['$manifestRoot.json']!);
        expect((jsonDecode(utf8.decode(root)) as Map<String, Object?>)['schemaVersion'], 3);
        expect(server.files.containsKey(versionPath(1)), isFalse);
        await coordinatorB.syncNow(webDavConfig);
        expect(prefsB.read(appearanceSlice)['themeMode'], 'dark');
        final first = Uint8List.fromList(server.files[versionPath(1)]!);

        server.includeEtags = true;
        server.weakEtags = false;
        final reopened = reopenDeviceB();
        prefsB.write(appearanceSlice, {'themeMode': 'light'}, updatedAtMs: 7000, sourceDeviceId: 'device_b');
        await reopened.syncNow(webDavConfig);
        expect(server.files.containsKey(versionPath(2)), isTrue);
        await coordinatorA.syncNow(webDavConfig);
        expect(prefsA.read(appearanceSlice)['themeMode'], 'light');
        expect(server.files['$manifestRoot.json'], orderedEquals(root));
        expect(server.files[versionPath(1)], orderedEquals(first));
        expectAppendOnly();
      });
    }

    test('追加清单两设备抢占同一序号，412 后重读并保留双方最新水位', () async {
      server.includeEtags = false;
      await coordinatorA.syncNow(webDavConfig);
      final root = Uint8List.fromList(server.files['$manifestRoot.json']!);
      prefsA.write(appearanceSlice, {'themeMode': 'dark'}, sourceDeviceId: 'device_a');
      prefsB.write(appearanceSlice, {'themeMode': 'light'}, sourceDeviceId: 'device_b');
      server.manifestBarrier = Completer<void>();
      await Future.wait([coordinatorA.syncNow(webDavConfig), coordinatorB.syncNow(webDavConfig)]);
      expect(server.conflicts, 1);
      expect(server.files['$manifestRoot.json'], orderedEquals(root));
      expect(server.files.keys, containsAll([versionPath(1), versionPath(2)]));
      final fresh = WebDavSyncTransport(clientFactory: (_) => server.createClient());
      final latest = (await fresh.fetchManifest(webDavConfig)).manifest;
      for (final (id, store) in [('device_a', storeA), ('device_b', storeB)]) {
        final entry = latest.findEntry(PrefsSyncSlice.id, id)!;
        expect(entry.sha256, store.readLocalSliceSha256(PrefsSyncSlice.id));
        expect(server.files.containsKey('/dav/konata-sync/${entry.shardPath}'), isTrue);
      }
      expectAppendOnly();
    });

    test('追加清单写入成功但回读损坏时不记录本机水位或发布同步完成事件', () async {
      server.includeEtags = false;
      await coordinatorA.syncNow(webDavConfig);
      final events = <DomainEvent>[];
      final sub = eventBusB.stream.listen(events.add);
      addTearDown(sub.cancel);
      server.corruptManifestOnSave = true;
      await expectLater(coordinatorB.syncNow(webDavConfig), throwsA(isA<WebDavSyncException>()));
      expect(server.files.containsKey(versionPath(1)), isTrue);
      expect(storeB.readLocalSliceSha256(PrefsSyncSlice.id), isNull);
      expect(storeB.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      await Future<void>.delayed(Duration.zero);
      expect(events.whereType<SyncCompletedEvent>(), isEmpty);
    });

    test('追加清单损坏时拒绝退回根清单继续上传', () async {
      server.includeEtags = false;
      await coordinatorA.syncNow(webDavConfig);
      await coordinatorB.syncNow(webDavConfig);
      final path = versionPath(1);
      expect(server.files.containsKey(path), isTrue);
      server.files[path] = utf8.encode('{"schemaVersion":');
      server.requestLog.clear();
      prefsA.write(appearanceSlice, {'themeMode': 'light'}, sourceDeviceId: 'device_a');
      await expectLater(
        coordinatorA.syncNow(webDavConfig),
        throwsA(anyOf(isA<FormatException>(), isA<WebDavSyncException>())),
      );
      expect(server.countRequests('PUT'), 0);
      expect(server.files[path], orderedEquals(utf8.encode('{"schemaVersion":')));
    });

    test('追加清单中间序号缺失，首次访问的设备不能在缺口重新发布', () async {
      server.includeEtags = false;
      await coordinatorA.syncNow(webDavConfig);
      for (final theme in ['dark', 'light']) {
        prefsA.write(appearanceSlice, {'themeMode': theme}, sourceDeviceId: 'device_a');
        await coordinatorA.syncNow(webDavConfig);
      }
      expect(server.files.remove(versionPath(1)), isNotNull);
      final second = Uint8List.fromList(server.files[versionPath(2)]!);
      server.manifestWrites.clear();
      await expectLater(
        reopenDeviceB().syncNow(webDavConfig),
        throwsA(anyOf(isA<FormatException>(), isA<WebDavSyncException>())),
      );
      expect(server.manifestWrites, isEmpty);
      expect(server.files.containsKey(versionPath(1)), isFalse);
      expect(server.files[versionPath(2)], orderedEquals(second));
      expect(storeB.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
    });

    test('连续缺失两版和遗失根文件均不得重建清单', () async {
      server.includeEtags = false;
      await coordinatorA.syncNow(webDavConfig);
      for (final theme in ['dark', 'light', 'dark']) {
        prefsA.write(appearanceSlice, {'themeMode': theme}, sourceDeviceId: 'device_a');
        await coordinatorA.syncNow(webDavConfig);
      }
      expect(server.files.remove(versionPath(1)), isNotNull);
      expect(server.files.remove(versionPath(2)), isNotNull);
      expect(server.files[versionPath(3)], isNotNull);
      server.manifestWrites.clear();
      await expectLater(reopenDeviceB().syncNow(webDavConfig), throwsFormatException);
      server.files.remove('$manifestRoot.json');
      server.includeEtags = true;
      await expectLater(reopenDeviceB().syncNow(webDavConfig), throwsFormatException);
      expect(server.manifestWrites, isEmpty);
    });

    test('发布期间目录重建，迟到的清单不得污染新目录或记录成功', () async {
      server.includeEtags = false;
      await coordinatorA.syncNow(webDavConfig);
      final old = Map.of(server.files);
      server.files.clear();
      await coordinatorA.syncNow(webDavConfig);
      final replacement = Map.of(server.files);
      server.files
        ..clear()
        ..addAll(old);
      server.beforeManifestPut = () {
        server.beforeManifestPut = null;
        server.files
          ..clear()
          ..addAll(replacement);
      };
      await expectLater(coordinatorB.syncNow(webDavConfig), throwsFormatException);
      expect(storeB.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      expect(server.files[versionPath(1)], isNull);
      await reopenDeviceB().syncNow(webDavConfig);
      expect(server.files[versionPath(1)], isNotNull);
    });

    test('追加清单仍拒绝忽略条件创建或冲突后篡改正文的服务端', () async {
      server.includeEtags = false;
      for (final mode in ['root', 'shard', 'mutate']) {
        server.ignoreConditionalCreate = mode == 'root';
        server.ignoreShardConditionalCreate = mode == 'shard';
        server.mutateOnConditionalCreateConflict = mode == 'mutate';
        await expectLater(coordinatorA.testConnection(webDavConfig), throwsA(isA<WebDavSyncException>()));
        await expectLater(coordinatorA.syncNow(webDavConfig), throwsA(isA<WebDavSyncException>()));
        expect(server.manifestWrites, isEmpty);
        expect(server.files, isEmpty);
        expect(storeA.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      }
    });

    test('无强 ETag 的现有清单拒绝发布且不上传分片', () async {
      await coordinatorA.syncNow(webDavConfig);
      final original = jsonDecode(utf8.decode(server.files['$manifestRoot.json']!)) as Map<String, Object?>;
      expect(original['schemaVersion'], 2);
      server.includeEtags = false;
      server.requestLog.clear();
      final previous = Map<String, Uint8List>.of(server.files);
      prefsA.write(appearanceSlice, {'themeMode': 'light'}, sourceDeviceId: 'device_a');
      await expectLater(coordinatorA.syncNow(webDavConfig), throwsA(isA<WebDavSyncException>()));
      expect(server.countRequests('PUT'), 0);
      expect(server.files, previous);
    });

    test('清单重试耗尽不记录成功，随后复用已存在的完整分片', () async {
      server.forcedManifestConflicts = 4;
      await expectLater(
        coordinatorA.syncNow(webDavConfig),
        throwsA(isA<WebDavSyncException>().having((e) => e.statusCode, 'statusCode', 412)),
      );
      expect(server.conflicts, 4);
      expect(server.files.containsKey('/dav/konata-sync/manifest.json'), isFalse);
      expect(storeA.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      expect(storeA.readLocalSliceSha256('prefs_slice'), isNull);
      final shards = Map<String, Uint8List>.of(server.files);
      expect(shards.length, 3);
      await coordinatorA.syncNow(webDavConfig);
      expect(storeA.readLocalSliceSha256('prefs_slice'), isNotNull);
      for (final entry in shards.entries) {
        expect(server.files[entry.key], orderedEquals(entry.value));
      }
      expect(server.files.length, 4);
    });

    test('拒绝重复创建分片的服务端仅复用完整同版本内容', () async {
      server.forcedManifestConflicts = 4;
      await expectLater(coordinatorA.syncNow(webDavConfig), throwsA(isA<WebDavSyncException>()));
      final shards = Map<String, Uint8List>.of(server.files);
      expect(shards, hasLength(3));
      server.rejectExistingShardsWith405 = true;

      // 损坏的同名文件必须拒绝，不能发布清单或记录同步完成。
      final damagedPath = shards.keys.first;
      server.files[damagedPath] = Uint8List.fromList([1, 2, 3]);
      await expectLater(
        coordinatorA.syncNow(webDavConfig),
        throwsA(isA<WebDavSyncException>().having((e) => e.statusCode, 'status', 405)),
      );
      expect(storeA.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      expect(server.files.containsKey('/dav/konata-sync/manifest.json'), isFalse);

      // 恢复测试夹具中的正确内容，复用时原分片字节不变。
      server.files[damagedPath] = shards[damagedPath]!;
      await coordinatorA.syncNow(webDavConfig);
      expect(storeA.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNotNull);
      for (final entry in shards.entries) {
        expect(server.files[entry.key], orderedEquals(entry.value));
      }
      expect(server.files, hasLength(4));
    });

    test('新分片上传被拒绝时不得发布清单或记录成功', () async {
      server.denyWrites = true;
      await expectLater(
        coordinatorA.syncNow(webDavConfig),
        throwsA(isA<WebDavSyncException>().having((e) => e.statusCode, 'status', 405)),
      );
      expect(server.files, isEmpty);
      expect(storeA.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      expect(storeA.readLocalSliceSha256('prefs_slice'), isNull);
    });

    test('同设备标识的不同会话冲突时仅一个清单发布成功', () async {
      storeB.writeMeta(SyncDeviceStore.metaKeyDeviceId, 'device_a');
      prefsA.write(appearanceSlice, {'themeMode': 'dark'}, sourceDeviceId: 'device_a');
      prefsB.write(appearanceSlice, {'themeMode': 'light'}, sourceDeviceId: 'device_a');
      server.manifestBarrier = Completer<void>();
      final results = await Future.wait([
        coordinatorA.syncNow(webDavConfig).then<Object>((v) => v, onError: (Object e) => e),
        coordinatorB.syncNow(webDavConfig).then<Object>((v) => v, onError: (Object e) => e),
      ]);
      expect(results.whereType<KonataSyncOutcome>(), hasLength(1));
      expect(results.whereType<WebDavSyncException>().single.message, contains('同一设备'));
      final manifest = WebDavSyncManifest.fromJson(
        jsonDecode(utf8.decode(server.files['/dav/konata-sync/manifest.json']!)) as Map<String, Object?>,
      );
      expect(manifest.slices.length, 3);
      expect(manifest.slices.values.every((wm) => wm.deviceId == 'device_a'), isTrue);
    });

    test('HTTP 目录要求 HTTPS 时，测试和同步在发送认证前给出改址提示', () async {
      final plain = webDavConfig.copyWith(baseUrl: 'http://dav.example.com/dav');
      final sentAuth = <bool>[];
      server.redirectRequest = (request) {
        sentAuth.add(request.headers.containsKey('authorization'));
        return (status: 308, location: request.url.replace(scheme: 'https').toString());
      };
      for (final run in [() => coordinatorA.testConnection(plain), () => coordinatorA.syncNow(plain)]) {
        await expectLater(
          run(),
          throwsA(
            isA<WebDavSyncException>().having(
              (e) => e.message,
              'message',
              allOf(contains('308'), contains('https://')),
            ),
          ),
        );
      }
      expect(sentAuth, [false, false]);
      expect(server.countRequests('PROPFIND'), 2);
      expect(server.countRequests('MKCOL'), 0);
      expect(server.countRequests('PUT'), 0);
    });

    test('已复用 HTTP 目录的同步也会重新匿名检查 HTTPS 跳转', () async {
      final plain = webDavConfig.copyWith(baseUrl: 'http://dav.example.com/dav');
      await coordinatorA.syncNow(plain);
      final sentAuth = <bool>[];
      server.redirectRequest = (request) {
        sentAuth.add(request.headers.containsKey('authorization'));
        return (status: 301, location: request.url.replace(scheme: 'https').toString());
      };
      await expectLater(coordinatorA.syncNow(plain), throwsA(isA<WebDavSyncException>()));
      expect(sentAuth, [false]);
    });

    test('目录 301 去掉尾斜杠后保留 MKCOL 与两种 PROPFIND 深度，并按实际地址签名', () async {
      final config = webDavConfig.copyWith(remoteDir: '备份 同步');
      final root = WebDavSyncTransport.resolveRelativeUri(config, 'manifest.json').path;
      final directory = root.substring(0, root.lastIndexOf('/'));
      server.createdDirs.add(directory);
      server.includeEtags = false;
      final followed = <String>{};
      final wrongDigest = <String>[];
      server.redirectRequest = (request) {
        final method = request.method;
        final path = request.url.path;
        final auth = request.headers['authorization'] ?? '';
        final digest = auth.startsWith('Digest ');
        if (digest && !auth.contains('uri="$path"')) wrongDigest.add('$method $path');
        if (method != 'MKCOL' && method != 'PROPFIND') return null;
        if (path.endsWith('/')) return (status: 301, location: path.substring(0, path.length - 1));
        if (digest && path == directory) followed.add('$method ${request.headers['depth'] ?? ''}'.trim());
        return null;
      };
      await coordinatorA.testConnection(config);
      expect(followed, {'MKCOL', 'PROPFIND 0', 'PROPFIND 1'});
      expect(wrongDigest, isEmpty);
      expect(server.createdDirs, contains('$directory/slices'));
      expect(server.files, isEmpty);
    });

    for (final (status, existing) in [(302, false), (307, true)]) {
      test('HEAD 遇 $status 不跟随下载地址，${existing ? '原清单拒绝覆盖' : '空目录可追加'}', () async {
        if (existing) await coordinatorA.syncNow(webDavConfig);
        final previous = Map.of(server.files);
        server.includeEtags = false;
        server.requestLog.clear();
        server.requestUris.clear();
        server.redirectRequest = (request) => request.method == 'HEAD'
            ? (status: status, location: 'https://download.example.com/content?token=temporary')
            : null;
        prefsA.write(appearanceSlice, {'themeMode': 'dark'}, sourceDeviceId: 'device_a');
        if (existing) {
          await expectLater(
            coordinatorA.syncNow(webDavConfig),
            throwsA(isA<WebDavSyncException>().having((e) => e.message, 'message', contains('ETag'))),
          );
          expect(server.countRequests('PUT'), 0);
          expect(server.files, previous);
        } else {
          await coordinatorA.testConnection(webDavConfig);
          await coordinatorA.syncNow(webDavConfig);
          final root = jsonDecode(utf8.decode(server.files['$manifestRoot.json']!)) as Map<String, Object?>;
          expect(root['schemaVersion'], 3);
          expectAppendOnly();
        }
        expect(server.countRequests('HEAD'), greaterThan(0));
        expect(server.requestUris.every((uri) => uri.host == 'dav.example.com' && !uri.hasQuery), isTrue);
      });
    }

    test('目录去尾斜杠不得放宽其他路径、来源或文件重定向', () async {
      for (final (method, target) in [
        ('MKCOL', '/dav/konata-sync//'),
        ('MKCOL', '/dav//konata-sync'),
        ('MKCOL', '/dav/./konata-sync'),
        ('MKCOL', '/dav/other/%2e%2e/konata-sync'),
        ('MKCOL', 'https://other.example.com/dav/konata-sync'),
        ('MKCOL', '/dav/konata-sync?token=temporary'),
        ('MKCOL', '/dav/konata-sync#fragment'),
        for (final method in ['GET', 'PUT', 'DELETE']) (method, ''),
      ]) {
        server.redirectRequest = (request) =>
            request.method == method ? (status: 307, location: target.isEmpty ? '${request.url.path}/' : target) : null;
        server.requestLog.clear();
        await expectLater(
          coordinatorA.testConnection(webDavConfig),
          throwsA(isA<WebDavSyncException>().having((e) => e.message, 'message', contains('重定向'))),
          reason: '$method $target',
        );
        expect(server.countRequests(method), 1, reason: '$method $target');
        server.files.removeWhere((path, _) => path.contains('konata-probe-'));
        expect(server.files, isEmpty);
      }
    });

    test('重定向提示包含请求类型和状态码，不回显凭据、跳转参数或路径', () async {
      server.redirectRequest = (request) => request.method == 'PROPFIND'
          ? (status: 302, location: 'https://private.example.org/sign-in?token=temporary')
          : null;
      await expectLater(
        coordinatorA.testConnection(webDavConfig),
        throwsA(
          isA<WebDavSyncException>().having(
            (error) => error.message,
            '脱敏提示',
            allOf(
              contains('PROPFIND'),
              contains('302'),
              contains('服务器或端口'),
              isNot(contains('private')),
              isNot(contains('sign-in')),
              isNot(contains('temporary')),
            ),
          ),
        ),
      );
      expect(server.requestUris.every((uri) => uri.host == 'dav.example.com'), isTrue);
    });

    test('同源重定向不得将清单和探测写入或删除移至其他资源', () async {
      const mediaPath = '/dav/media/real.mkv';
      final original = Uint8List.fromList([7, 8, 9]);
      server.files[mediaPath] = original;
      for (final method in ['MKCOL', 'GET', 'PUT', 'DELETE']) {
        server.redirectMethod = method;
        server.redirectResourceTo = 'https://dav.example.com$mediaPath';
        server.requestUris.clear();
        await expectLater(
          coordinatorA.testConnection(webDavConfig),
          throwsA(isA<WebDavSyncException>().having((e) => e.message, 'message', contains('重定向'))),
        );
        expect(server.requestUris.any((uri) => uri.path == mediaPath), isFalse);
        expect(server.files[mediaPath], original);
        server.files.removeWhere((path, _) => path.contains('konata-probe-'));
      }
    });

    test('非法同步路径、认证内嵌地址及查询参数在联网前拒绝', () async {
      final invalid = [
        webDavConfig.copyWith(remoteDir: 'backup/../media'),
        webDavConfig.copyWith(baseUrl: 'https://dav.example.com/dav/../media'),
        webDavConfig.copyWith(baseUrl: 'https://dav.example.com/dav/%2e%2e/media'),
        webDavConfig.copyWith(baseUrl: 'https://dav.example.com/dav/%ff'),
        webDavConfig.copyWith(remoteDir: 'backup/%2e%2e/media'),
        webDavConfig.copyWith(remoteDir: 'backup/%2fmedia'),
        webDavConfig.copyWith(baseUrl: 'https://dav.example.com/dav%2fmedia'),
        webDavConfig.copyWith(baseUrl: 'https://dav.example.com/dav%5cmedia'),
        webDavConfig.copyWith(baseUrl: 'https://user:secret@dav.example.com/dav'),
        webDavConfig.copyWith(baseUrl: 'https://dav.example.com/dav?token=secret'),
        webDavConfig.copyWith(baseUrl: 'https://dav.example.com/dav#fragment'),
      ];
      for (final config in invalid) {
        server.requestUris.clear();
        await expectLater(coordinatorA.testConnection(config), throwsA(isA<WebDavSyncException>()));
        expect(server.requestUris, isEmpty);
        expect(server.files, isEmpty);
      }
      final uri = WebDavSyncTransport.resolveRelativeUri(
        webDavConfig.copyWith(baseUrl: 'https://dav.example.com/共享%20资料/', remoteDir: '备份/同步 文件'),
        'manifest.json',
      );
      expect(uri.pathSegments, ['共享 资料', '备份', '同步 文件', 'manifest.json']);
    });

    test('跨站重定向不会发送第二个请求或泄漏凭据', () async {
      for (final target in [
        'https://other.example.com/manifest.json',
        'http://dav.example.com/manifest.json',
        'https://dav.example.com:444/manifest.json',
        'https://user@dav.example.com/manifest.json',
      ]) {
        server.redirectManifestTo = target;
        server.requestUris.clear();
        await expectLater(
          coordinatorA.syncNow(webDavConfig),
          throwsA(isA<WebDavSyncException>().having((e) => e.message, 'message', contains('重定向'))),
        );
        expect(
          server.requestUris.every(
            (u) => u.scheme == 'https' && u.host == 'dav.example.com' && u.port == 443 && u.userInfo.isEmpty,
          ),
          isTrue,
        );
        expect(server.countRequests('PUT'), 0);
      }
    });

    test('声明长度及无长度流式响应超过清单上限时拒绝', () async {
      final chunk = Uint8List(1024 * 1024);
      for (final lengthKnown in [true, false]) {
        var canceled = false;
        final stream = StreamController<List<int>>(
          onCancel: () {
            canceled = true;
          },
        );
        stream.add(chunk);
        if (!lengthKnown) {
          for (var i = 0; i < 4; i++) {
            stream.add(chunk);
          }
        }
        unawaited(stream.close());
        final transport = WebDavSyncTransport(
          clientFactory: (_) => _AuditStreamClient(
            () => http.StreamedResponse(
              stream.stream,
              200,
              contentLength: lengthKnown ? WebDavSyncTransport.maxManifestBytes + 1 : null,
            ),
          ),
        );
        await expectLater(
          transport.fetchManifest(webDavConfig),
          throwsA(isA<WebDavSyncException>().having((e) => e.message, 'message', contains('4 MiB'))),
        );
        expect(canceled, isTrue);
      }
    });

    test('正文停滞时限时退出并取消网络流', () async {
      var canceled = false;
      final stream = StreamController<List<int>>(
        onCancel: () {
          canceled = true;
        },
      );
      stream.add([123]);
      final transport = WebDavSyncTransport(
        clientFactory: (_) => _AuditStreamClient(() => http.StreamedResponse(stream.stream, 200)),
        requestTimeout: const Duration(milliseconds: 100),
      );
      try {
        await expectLater(
          transport.fetchManifest(webDavConfig),
          throwsA(isA<WebDavSyncException>().having((e) => e.message, 'message', contains('超时'))),
        );
        expect(canceled, isTrue);
      } finally {
        await stream.close();
      }
    });

    test('分片压缩大小与流式解压上限拒绝，目标库和远端水位不变', () async {
      await coordinatorA.syncNow(webDavConfig);
      final manifest = WebDavSyncManifest.fromJson(
        jsonDecode(utf8.decode(server.files['/dav/konata-sync/manifest.json']!)) as Map<String, Object?>,
      );
      final entry = manifest.findEntry(PrefsSyncSlice.id, 'device_a')!;
      final path = '/dav/konata-sync/${entry.shardPath}';
      final encoded = _AuditByteSink();
      final compressor = gzip.encoder.startChunkedConversion(encoded);
      final block = Uint8List(1024 * 1024);
      for (var i = 0; i <= WebDavSyncTransport.maxDecodedShardBytes ~/ block.length; i++) {
        compressor.add(block);
      }
      compressor.close();
      final bomb = encoded.bytes.takeBytes();
      expect(bomb.length, lessThan(WebDavSyncTransport.maxShardBytes));
      for (final payload in [(Uint8List(WebDavSyncTransport.maxShardBytes + 1), '32 MiB'), (bomb, '128 MiB')]) {
        server.files[path] = payload.$1;
        server.requestLog.clear();
        await expectLater(
          coordinatorB.syncNow(webDavConfig),
          throwsA(isA<WebDavSyncException>().having((e) => e.message, 'message', contains(payload.$2))),
        );
        expect(server.countRequests('PUT'), 0);
        expect(storeB.readRemoteSliceSha256(PrefsSyncSlice.id, 'device_a'), isNull);
        expect(storeB.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
        expect(dbB.library.works.listVisible(), isEmpty);
        expect(prefsB.read(appearanceSlice), isEmpty);
      }
    });
    test('当前清单含未来切片版本时在下载及合并前拒绝，水位和两库保持不变', () async {
      prefsA.write(appearanceSlice, {'themeMode': 'dark'}, sourceDeviceId: 'device_a');
      dbA.library.works.upsert(const WorkRecord(id: WorkId.trusted('remote-work'), title: '远端作品'));
      await coordinatorA.syncNow(webDavConfig);
      const manifestPath = '/dav/konata-sync/manifest.json';
      final original = WebDavSyncManifest.fromJson(
        jsonDecode(utf8.decode(server.files[manifestPath]!)) as Map<String, Object?>,
      );
      final originalEntry = original.findEntry(PrefsSyncSlice.id, 'device_a')!;
      final envelope =
          jsonDecode(utf8.decode(gzip.decode(server.files['/dav/konata-sync/${originalEntry.shardPath}']!)))
              as Map<String, Object?>;
      envelope['schemaVersion'] = 99;
      final hash = SyncSanitizer.computeSliceDataSha256(
        sliceId: PrefsSyncSlice.id,
        schemaVersion: 99,
        data: envelope['data']! as Map<String, Object?>,
      );
      envelope['sha256'] = hash;
      final path = WebDavSyncTransport.buildShardRelativePath(
        sliceId: PrefsSyncSlice.id,
        deviceId: 'device_a',
        sha256: hash,
      );
      server.files['/dav/konata-sync/$path'] = Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(envelope))));
      final future = original.withEntry(
        WebDavSliceWatermark(
          sliceId: PrefsSyncSlice.id,
          deviceId: 'device_a',
          deviceName: '未来设备',
          platform: 'windows',
          schemaVersion: 99,
          updatedAtMs: 5001,
          shardPath: path,
          sha256: hash,
        ),
      );
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode(future.toJson())));
      server.files[manifestPath] = bytes;
      dbB.library.works.upsert(const WorkRecord(id: WorkId.trusted('keep-work'), title: '本机作品'));
      prefsB.write(appearanceSlice, {'themeMode': 'light'}, sourceDeviceId: 'device_b');
      for (final config in [
        webDavConfig,
        webDavConfig.copyWith(selectedSliceIds: {PrefsSyncSlice.id}),
      ]) {
        server.requestLog.clear();
        await expectLater(
          coordinatorB.syncNow(config),
          throwsA(isA<WebDavSyncException>().having((e) => e.message, 'message', contains('版本不兼容'))),
        );
        expect(server.countRequests('GET', pathContains: '/slices/'), 0);
        expect(server.countRequests('PUT'), 0);
        expect(server.files[manifestPath], orderedEquals(bytes));
        expect(storeB.readRemoteSliceSha256(PrefsSyncSlice.id, 'device_a'), isNull);
        expect(storeB.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
        expect(dbB.library.works.listVisible().single.title, '本机作品');
        expect(prefsB.read(appearanceSlice)['themeMode'], 'light');
      }
      // 降级回同一设备身份也不能用旧结构覆盖自己的未来分片。
      server.requestLog.clear();
      await expectLater(coordinatorA.syncNow(webDavConfig), throwsA(isA<WebDavSyncException>()));
      expect(server.countRequests('PUT'), 0);
      expect(server.files[manifestPath], orderedEquals(bytes));
    });

    test('分片身份不一致即使主体哈希有效也拒绝合并', () async {
      prefsA.write(appearanceSlice, {'themeMode': 'dark'}, sourceDeviceId: 'device_a');
      await coordinatorA.syncNow(webDavConfig);
      final manifest = WebDavSyncManifest.fromJson(
        jsonDecode(utf8.decode(server.files['/dav/konata-sync/manifest.json']!)) as Map<String, Object?>,
      );
      final path = '/dav/konata-sync/${manifest.findEntry('prefs_slice', 'device_a')!.shardPath}';
      final envelope = jsonDecode(utf8.decode(gzip.decode(server.files[path]!))) as Map<String, Object?>;
      envelope['sourceDeviceId'] = 'different_device';
      server.files[path] = Uint8List.fromList(gzip.encode(utf8.encode(jsonEncode(envelope))));
      server.requestLog.clear();
      await expectLater(
        coordinatorB.syncNow(webDavConfig),
        throwsA(isA<WebDavSyncException>().having((e) => e.message, 'message', contains('身份'))),
      );
      expect(server.countRequests('PUT'), 0);
      expect(storeB.readRemoteSliceSha256('prefs_slice', 'device_a'), isNull);
      expect(prefsB.read(appearanceSlice)['themeMode'], isNull);
    });

    test('清单路径越界时拒绝读取非分片资源', () async {
      await coordinatorA.syncNow(webDavConfig);
      const manifestPath = '/dav/konata-sync/manifest.json';
      final manifest = jsonDecode(utf8.decode(server.files[manifestPath]!)) as Map<String, Object?>;
      final slices = manifest['slices']! as Map<String, Object?>;
      final entry = slices['prefs_slice::device_a']! as Map<String, Object?>;
      entry['shardPath'] = '../private.json';
      server.files[manifestPath] = Uint8List.fromList(utf8.encode(jsonEncode(manifest)));
      server.requestLog.clear();
      await expectLater(
        coordinatorB.syncNow(webDavConfig),
        throwsA(isA<WebDavSyncException>().having((e) => e.message, 'message', contains('路径'))),
      );
      expect(server.requestLog.where((e) => e.contains('private.json')), isEmpty);
      expect(server.countRequests('PUT'), 0);
    });

    test('真实回环 HTTP 双向同步及发布前后断线恢复', () async {
      final backend = _InMemoryWebDavServer(requireDigestAuth: true);
      final listener = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => listener.close(force: true));
      var before = true;
      var after = false;
      var truncate = false;
      var failures = 0;
      final errors = <Object>[];
      final encodings = <String?>{};
      final subscription = listener.listen((incoming) async {
        try {
          encodings.add(incoming.headers.value(HttpHeaders.acceptEncodingHeader));
          final request = http.Request(incoming.method, incoming.requestedUri);
          incoming.headers.forEach((name, values) {
            request.headers[name] = values.join(', ');
          });
          request.bodyBytes = await incoming.fold<List<int>>(<int>[], (bytes, chunk) => bytes..addAll(chunk));
          final path = incoming.uri.path;
          final manifestPut = incoming.method == 'PUT' && path.endsWith('/manifest.json');
          if (manifestPut && before && (request.headers['authorization'] ?? '').startsWith('Digest ')) {
            before = false;
            failures++;
            final socket = await incoming.response.detachSocket(writeHeaders: false);
            socket.destroy();
            return;
          }
          final result = await backend.handle(request);
          final bytes = await result.stream.toBytes();
          if (manifestPut && after && result.statusCode == 201) {
            after = false;
            failures++;
            final socket = await incoming.response.detachSocket(writeHeaders: false);
            socket.destroy();
            return;
          }
          if (incoming.method == 'GET' && path.contains('/slices/') && result.statusCode == 200 && truncate) {
            truncate = false;
            failures++;
            final socket = await incoming.response.detachSocket(writeHeaders: false);
            socket.add(ascii.encode('HTTP/1.1 200 OK\r\nContent-Length: ${bytes.length}\r\nConnection: close\r\n\r\n'));
            socket.add(bytes.sublist(0, bytes.length ~/ 2));
            await socket.flush();
            await socket.close();
            return;
          }
          incoming.response.statusCode = result.statusCode;
          result.headers.forEach(incoming.response.headers.set);
          incoming.response.contentLength = bytes.length;
          incoming.response.add(bytes);
          await incoming.response.close();
        } catch (error) {
          errors.add(error);
          try {
            await incoming.response.close();
          } catch (_) {}
        }
      });
      addTearDown(subscription.cancel);
      final poolA = WebDavConnectionPool();
      final poolB = WebDavConnectionPool();
      addTearDown(poolA.dispose);
      addTearDown(poolB.dispose);
      final config = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'http://127.0.0.1:${listener.port}/dav',
        remoteDir: 'konata-sync',
        username: 'konata',
        password: 'loopback-fixture',
      );
      final a = WebDavSyncCoordinator(
        databases: dbA,
        scopedPrefs: prefsA,
        deviceStore: storeA,
        transport: WebDavSyncTransport(connectionPool: poolA, requestTimeout: const Duration(seconds: 5)),
        nowMs: () => 5000,
      );
      final b = WebDavSyncCoordinator(
        databases: dbB,
        scopedPrefs: prefsB,
        deviceStore: storeB,
        transport: WebDavSyncTransport(connectionPool: poolB, requestTimeout: const Duration(seconds: 5)),
        nowMs: () => 6000,
      );
      await a.testConnection(config);
      expect(backend.files, isEmpty);
      expect(backend.countRequests('PUT', pathContains: 'konata-probe-'), 6);
      expect(backend.countRequests('GET', pathContains: 'konata-probe-'), 3);
      expect(backend.countRequests('DELETE', pathContains: 'konata-probe-'), 2);
      expect(backend.countRequests('PUT', pathContains: '/slices/konata-probe-'), 2);
      prefsA.write(appearanceSlice, {'themeMode': 'dark'}, updatedAtMs: 4000, sourceDeviceId: 'device_a');
      const work = WorkId.trusted('loop-work');
      const ep = EpisodeId.trusted('loop-ep');
      const variant = VariantId.trusted('loop-video');
      const source = SourceId.trusted('loop-source');
      dbA.library.mediaSources.upsert(
        const MediaSourceRecord(
          id: source,
          kind: MediaSourceKind.webdav,
          label: '隔离媒体源',
          location: 'https://fixture.example.invalid/dav',
        ),
      );
      dbA.library.works.upsert(
        const WorkRecord(
          id: work,
          title: '回环测试作品',
          tmdbId: 31910,
          tmdbMediaType: TmdbMediaType.tv,
          matchedSeason: 1,
          updatedAtMs: 4000,
        ),
      );
      dbA.library.episodes.upsert(const EpisodeRecord(id: ep, workId: work, seasonNumber: 1, episodeNumber: 1));
      dbA.library.mediaVariants.upsert(
        const MediaVariantRecord(
          id: variant,
          workId: work,
          episodeId: ep,
          sourceId: source,
          relativePath: '01.mkv',
          fileName: '01.mkv',
          fileSize: 1024,
          mappingLocked: true,
        ),
      );
      PlaybackRecordEntity record(int position, int time, String device) => PlaybackRecordEntity(
        id: 'loop-work::loop-ep',
        workId: work,
        episodeId: ep,
        variantId: variant,
        seasonNumber: 1,
        episodeNumber: 1,
        sourceKind: MediaSourceKind.webdav,
        positionSeconds: position,
        durationSeconds: 1440,
        playedAtMs: time,
        updatedAtMs: time,
        sourceDeviceId: device,
      );
      dbA.userState.playbackRecords.upsert(record(820, 4500, 'device_a'));
      const manifestPath = '/dav/konata-sync/manifest.json';
      await expectLater(a.syncNow(config), throwsA(isA<WebDavSyncException>()));
      expect(failures, 1);
      expect(backend.files.containsKey(manifestPath), isFalse);
      expect(storeA.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      expect(storeA.readLocalSliceSha256('prefs_slice'), isNull);
      final orphaned = Map<String, Uint8List>.of(backend.files);
      expect(orphaned, hasLength(3));
      await a.syncNow(config);
      for (final entry in orphaned.entries) {
        expect(backend.files[entry.key], orderedEquals(entry.value));
      }
      expect(backend.files, hasLength(4));
      truncate = true;
      await expectLater(b.syncNow(config), throwsA(isA<WebDavSyncException>()));
      expect(failures, 2);
      expect(dbB.library.works.listVisible(), isEmpty);
      expect(dbB.userState.playbackRecords.listAllWithTombstones(), isEmpty);
      expect(storeB.readRemoteSliceSha256('prefs_slice', 'device_a'), isNull);
      expect(storeB.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      after = true;
      await expectLater(b.syncNow(config), throwsA(isA<WebDavSyncException>()));
      expect(failures, 3);
      expect(storeB.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNull);
      expect(dbB.library.works.listVisible().single.id, work);
      expect(dbB.library.mediaVariants.findById(variant)?.mappingLocked, isTrue);
      expect(dbB.userState.playbackRecords.listAllWithTombstones().single.positionSeconds, 820);
      expect(prefsB.read(appearanceSlice)['themeMode'], 'dark');
      final committed = Uint8List.fromList(backend.files[manifestPath]!);
      backend.requestLog.clear();
      final retry = await b.syncNow(config);
      expect(retry.uploadedShards, 0);
      expect(retry.downloadedShards, 0);
      expect(backend.countRequests('PUT'), 0);
      expect(backend.files[manifestPath], orderedEquals(committed));
      expect(storeB.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs), isNotNull);
      prefsB.write(appearanceSlice, {'themeMode': 'light'}, updatedAtMs: 5500, sourceDeviceId: 'device_b');
      dbB.userState.playbackRecords.upsert(record(900, 5500, 'device_b'));
      await b.syncNow(config);
      await a.syncNow(config);
      expect(prefsA.read(appearanceSlice)['themeMode'], 'light');
      expect(dbA.userState.playbackRecords.listAllWithTombstones().single.positionSeconds, 900);
      await b.syncNow(config);
      backend.requestLog.clear();
      final steady = await b.syncNow(config);
      expect(steady.downloadedShards, 0);
      expect(steady.uploadedShards, 0);
      expect(backend.countRequests('GET', pathContains: '/slices/'), 0);
      expect(backend.countRequests('PUT'), 0);

      // 真实 HTTP 连接切换到不提供标记的新目录，冷启动也应找到最新水位。
      backend.includeEtags = false;
      final append = config.copyWith(remoteDir: 'append', selectedSliceIds: {PrefsSyncSlice.id});
      await a.testConnection(append);
      await a.syncNow(append);
      final first = Uint8List.fromList(backend.files['/dav/append/manifest.json']!);
      for (var i = 0; i < 9; i++) {
        prefsB.write(
          appearanceSlice,
          {'themeMode': i.isEven ? 'dark' : 'light'},
          updatedAtMs: 7000 + i,
          sourceDeviceId: 'device_b',
        );
        await b.syncNow(append);
      }
      final cold = WebDavSyncTransport(connectionPool: poolA);
      final last = await cold.fetchManifest(append);
      expect(
        last.manifest.findEntry(PrefsSyncSlice.id, 'device_b')!.sha256,
        storeB.readLocalSliceSha256(PrefsSyncSlice.id),
      );
      expect(backend.files['/dav/append/manifest.json'], orderedEquals(first));
      expect(
        backend.files.keys.any((key) => key.startsWith('/dav/append/manifest-') && key.endsWith('-9.json')),
        isTrue,
      );
      expect(encodings, {'identity'});
      expect(errors, isEmpty);
    });

    test('SHA-256 校验跳过未变分片，完全未改动时实现零切片下载、零切片上传与零清单覆写', () async {
      prefsA.write(appearanceSlice, <String, Object?>{'themeMode': 'dark'});
      await coordinatorA.syncNow(webDavConfig);
      await coordinatorB.syncNow(webDavConfig);

      // 清空请求日志后，设备 B 再次立即同步：必须零 GET slices/*、零 PUT slices/*、零 PUT manifest.json。
      server.requestLog.clear();
      final noopOutcome = await coordinatorB.syncNow(webDavConfig);
      expect(noopOutcome.downloadedShards, 0);
      expect(noopOutcome.uploadedShards, 0);
      expect(noopOutcome.skippedUnchangedDownloads, 3);
      expect(noopOutcome.skippedUnchangedUploads, 3);
      expect(server.countRequests('GET', pathContains: '/slices/'), 0);
      expect(server.countRequests('PUT', pathContains: '/slices/'), 0);
      expect(server.countRequests('PUT', pathContains: 'manifest.json'), 0);

      // 仅设备 A 修改偏好切片：设备 A 应只上传 prefs_slice（1 个 PUT），设备 B 只下载 prefs_slice（1 个 GET）。
      prefsA.write(appearanceSlice, <String, Object?>{'themeMode': 'light'}, sourceDeviceId: 'device_a');
      server.requestLog.clear();
      final pushA = await coordinatorA.syncNow(webDavConfig);
      expect(pushA.uploadedShards, 1);
      expect(pushA.skippedUnchangedUploads, 2);
      expect(server.countRequests('PUT', pathContains: 'prefs_slice_device_a'), 1);
      expect(server.countRequests('PUT', pathContains: 'playback_history_slice'), 0);

      server.requestLog.clear();
      final pullB = await coordinatorB.syncNow(webDavConfig);
      expect(pullB.downloadedShards, 1);
      expect(pullB.skippedUnchangedDownloads, 2);
      expect(server.countRequests('GET', pathContains: 'prefs_slice_device_a'), 1);
      expect(server.countRequests('GET', pathContains: 'library_catalog_slice'), 0);
      expect(prefsB.read(appearanceSlice)['themeMode'], 'light');
    });
  });
}

Map<String, Object?> _identityEncode(Map<String, Object?> value) => value;
Map<String, Object?> _identityDecode(Map<String, Object?> json, int schemaVersion) => json;

final class _AuditStreamClient extends http.BaseClient {
  _AuditStreamClient(this.response);
  final http.StreamedResponse Function() response;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async => response();
}

final class _AuditByteSink implements Sink<List<int>> {
  final bytes = BytesBuilder(copy: false);

  @override
  void add(List<int> data) => bytes.add(data);

  @override
  void close() {}
}

/// 使用真实事务句柄的扩展切片，测试宿主回滚及失败重试。
final class _TransactionFaultSlice implements SyncSliceContributor<List<String>> {
  _TransactionFaultSlice(this.db);
  final KonataDatabaseBundle db;
  @override
  String get sliceId => 'audit_transaction_slice';
  @override
  String get displayName => '事务故障夹具';
  @override
  int get schemaVersion => 1;
  LyricUserOverrideRecord record(String key) =>
      LyricUserOverrideRecord(overrideKey: key, scope: LyricOverrideScope.track, trackKey: key, updatedAtMs: 1000);
  void seed() {
    for (final key in ['track::first', 'track::second']) {
      db.userState.lyricUserOverrides.upsert(record(key));
    }
  }

  @override
  Future<SyncSlicePayload> exportSlice({required String localDeviceId}) async => SyncSlicePayload(
    sliceId: sliceId,
    schemaVersion: 1,
    exportedAtMs: 1000,
    sourceDeviceId: localDeviceId,
    data: {'keys': db.userState.lyricUserOverrides.listAll().map((r) => r.overrideKey).toList()..sort()},
  );
  @override
  SyncMergePlan<List<String>> planMerge({required SyncSlicePayload local, required SyncSlicePayload remote}) {
    final old = (local.data['keys']! as List).cast<String>().toSet();
    final next = (remote.data['keys']! as List).cast<String>().where((k) => !old.contains(k)).toList();
    return SyncMergePlan(
      sliceId: sliceId,
      insertCount: next.length,
      updateCount: 0,
      deleteCount: 0,
      skippedCount: 0,
      planData: next,
    );
  }

  @override
  SyncApplyCompletion applyMergePlan(SyncTransactionContext tx, SyncMergePlan<List<String>> plan) {
    final handle = tx.rawHandleFor('user_state')! as SqliteTransaction;
    for (final key in plan.planData) {
      db.userState.lyricUserOverrides.upsertInTx(handle, record(key));
    }
    return SyncApplyCompletion.completed;
  }
}
