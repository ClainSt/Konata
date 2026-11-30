import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:engine_sources/engine_sources.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

const _id = SourceId.trusted('fixture-source');
const _old = MediaSourceView(
  id: _id,
  kind: MediaSourceKind.webdav,
  label: '旧媒体源',
  location: 'https://old.fixture.invalid/dav',
  username: 'fixture-old-user',
);
const _next = MediaSourceView(
  id: _id,
  kind: MediaSourceKind.webdav,
  label: '新媒体源',
  location: 'https://new.fixture.invalid/dav',
  username: 'fixture-new-user',
);
const _legacyKey = 'konata_v2_source_secret_fixture-source';
const _boundKey = 'konata_v3_source_secret_fixture-source';

class _PausedVault implements SecureStoragePort {
  final delegate = InMemorySecureStorage({_legacyKey: 'fixture-old-password'});
  final reading = Completer<void>();
  final resume = Completer<void>();

  @override
  Future<String?> read(String key) async {
    if (key == _legacyKey && !reading.isCompleted) {
      reading.complete();
      await resume.future;
    }
    return delegate.read(key);
  }

  @override
  Future<void> write(String key, String? value) => delegate.write(key, value);
  @override
  Future<void> delete(String key) => delegate.delete(key);
  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) =>
      delegate.readAllWithPrefix(prefix);
}

void main() {
  test('旧播放队列不能把新地址的密码交给旧地址网关', () async {
    final vault = InMemorySecureStorage({_legacyKey: 'fixture-old-password'});
    final credentials = SourceCredentialStore(storage: vault);
    MediaSourceView? current = _old;
    final factory = MediaSourceGatewayFactory(
      credentialStore: credentials,
      currentSource: (_) => current,
    );
    final existing = await factory.create(_old) as WebDavSourceGateway;
    addTearDown(existing.close);
    expect(existing.password == 'fixture-old-password', isTrue);
    expect(await vault.read(_legacyKey), isNull);
    expect(await vault.read(_boundKey), isNotNull);

    await credentials.publishSource(
      next: _next,
      previous: _old,
      currentSource: (_) => current,
      publish: () async {
        current = _next;
      },
      password: 'fixture-new-password',
    );
    expect(existing.password == 'fixture-old-password', isTrue);
    final fresh = await factory.create(_next) as WebDavSourceGateway;
    addTearDown(fresh.close);
    expect(fresh.password == 'fixture-new-password', isTrue);
    await expectLater(
      factory.create(_old),
      throwsA(isA<SourceAccessException>()),
    );
    current = null;
    await expectLater(
      factory.create(_next),
      throwsA(isA<SourceAccessException>()),
    );
  });

  test('异步读取旧槽期间源变化必须拒绝且不迁移至错误身份', () async {
    final vault = _PausedVault();
    final credentials = SourceCredentialStore(storage: vault);
    MediaSourceView current = _old;
    final factory = MediaSourceGatewayFactory(
      credentialStore: credentials,
      currentSource: (_) => current,
    );
    final pending = factory.create(_old);
    final rejected = expectLater(
      pending,
      throwsA(isA<SourceAccessException>()),
    );
    await vault.reading.future;
    current = _next;
    vault.resume.complete();
    await rejected;
    expect(await vault.delegate.read(_legacyKey), 'fixture-old-password');
    expect(await vault.delegate.read(_boundKey), isNull);
  });

  test('发布失败保留旧槽，提交结果不明时不删除可能生效的绑定', () async {
    final vault = InMemorySecureStorage({_legacyKey: 'fixture-old-password'});
    final credentials = SourceCredentialStore(storage: vault);
    MediaSourceView current = _old;
    Future<String?> read(MediaSourceView view) =>
        credentials.readForSource(view, currentSource: (_) => current);
    await expectLater(
      credentials.publishSource(
        next: _next,
        previous: _old,
        currentSource: (_) => current,
        publish: () async {
          throw StateError('夹具提交失败');
        },
        password: 'fixture-new-password',
      ),
      throwsStateError,
    );
    expect(await vault.read(_boundKey), isNull);
    expect(await read(_old), 'fixture-old-password');
    await expectLater(
      credentials.publishSource(
        next: _next,
        previous: _old,
        currentSource: (_) => current,
        publish: () async {
          current = _next;
          throw StateError('夹具提交结果不明');
        },
        password: 'fixture-new-password',
      ),
      throwsStateError,
    );
    expect(await read(_next), 'fixture-new-password');
    await expectLater(read(_old), throwsA(isA<SourceAccessException>()));
  });

  test('发布期间旧队列取密等待，提交后拒绝旧身份且不覆盖新发布', () async {
    final credentials = SourceCredentialStore(
      storage: InMemorySecureStorage({_legacyKey: 'fixture-old-password'}),
    );
    MediaSourceView current = _old;
    final entered = Completer<void>();
    final release = Completer<void>();
    final publishing = credentials.publishSource(
      next: _next,
      previous: _old,
      currentSource: (_) => current,
      password: 'fixture-new-password',
      publish: () async {
        entered.complete();
        await release.future;
        current = _next;
      },
    );
    await entered.future;
    final stale = credentials.readForSource(
      _old,
      currentSource: (_) => current,
    );
    final rejected = expectLater(stale, throwsA(isA<SourceAccessException>()));
    final second = credentials.publishSource(
      next: _old,
      previous: _old,
      currentSource: (_) => current,
      password: 'fixture-stale-password',
      publish: () async {
        fail('过期保存不得进入提交');
      },
    );
    final secondRejected = expectLater(
      second,
      throwsA(isA<SourceAccessException>()),
    );
    release.complete();
    await publishing;
    await rejected;
    await secondRejected;
    expect(
      await credentials.readForSource(_next, currentSource: (_) => current),
      'fixture-new-password',
    );
  });

  test('更换服务器不隐式迁移密码，同身份改名保留且清除不复活旧槽', () async {
    final vault = InMemorySecureStorage({_legacyKey: 'fixture-old-password'});
    final credentials = SourceCredentialStore(storage: vault);
    MediaSourceView current = _old;
    await expectLater(
      credentials.publishSource(
        next: _next,
        previous: _old,
        currentSource: (_) => current,
        publish: () async {
          fail('未经明确授权不能发布新地址');
        },
      ),
      throwsA(isA<SourceAccessException>()),
    );
    const renamed = MediaSourceView(
      id: _id,
      kind: MediaSourceKind.webdav,
      label: '仅改名',
      location: 'https://old.fixture.invalid/dav',
      username: 'fixture-old-user',
    );
    await credentials.publishSource(
      next: renamed,
      previous: _old,
      currentSource: (_) => current,
      publish: () async {
        current = renamed;
      },
    );
    expect(
      await credentials.readForSource(renamed, currentSource: (_) => current),
      'fixture-old-password',
    );
    await credentials.publishSource(
      next: _next,
      previous: renamed,
      currentSource: (_) => current,
      publish: () async {
        current = _next;
      },
      clearPassword: true,
    );
    await vault.write(_legacyKey, 'fixture-retired-password');
    expect(
      await credentials.readForSource(_next, currentSource: (_) => current),
      isNull,
    );
    await credentials.deletePassword(_id.value);
    expect(await vault.read(_legacyKey), isNull);
    expect(await vault.read(_boundKey), isNull);
  });

  test('真实旧流租约在编辑后仍使用原认证，新请求不污染旧会话', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final expectedAuth =
        'Basic ${base64Encode(utf8.encode('fixture-user:fixture-old-password'))}';
    final auths = <String>[];
    final payload = List<int>.generate(64, (i) => i);
    final sub = server.listen((request) async {
      final auth = request.headers.value(HttpHeaders.authorizationHeader);
      if (auth != null) auths.add(auth);
      final response = request.response;
      response.headers.set(HttpHeaders.etagHeader, '"fixture-v1"');
      if (auth != expectedAuth) {
        response.statusCode = 401;
        response.headers.set(
          HttpHeaders.wwwAuthenticateHeader,
          'Basic realm="fixture"',
        );
      } else if (request.method == 'HEAD') {
        response.contentLength = payload.length;
      } else {
        final range = RegExp(
          r'^bytes=(\d+)-(\d+)$',
        ).firstMatch(request.headers.value(HttpHeaders.rangeHeader) ?? '');
        final start = range == null ? 0 : int.parse(range.group(1)!);
        final end = range == null
            ? payload.length - 1
            : int.parse(range.group(2)!).clamp(start, payload.length - 1);
        response.statusCode = 206;
        response.headers.set(
          HttpHeaders.contentRangeHeader,
          'bytes $start-$end/${payload.length}',
        );
        response.add(payload.sublist(start, end + 1));
      }
      await response.close();
    });
    addTearDown(sub.cancel);
    final root = await Directory('.dart_tool').createTemp('source-lease-');
    addTearDown(() => root.delete(recursive: true));
    final bridge = LocalStreamBridge(
      storageRoot: PortableStorageRootService(overrideRootPath: root.path),
    );
    addTearDown(bridge.close);
    final old = MediaSourceView(
      id: _id,
      kind: MediaSourceKind.webdav,
      label: '旧媒体源',
      location: 'http://127.0.0.1:${server.port}/dav',
      username: 'fixture-user',
    );
    MediaSourceView current = old;
    final credentials = SourceCredentialStore(
      storage: InMemorySecureStorage({_legacyKey: 'fixture-old-password'}),
    );
    final factory = MediaSourceGatewayFactory(
      credentialStore: credentials,
      currentSource: (_) => current,
    );
    final gateway = await factory.create(old) as WebDavSourceGateway;
    final lease = await bridge.registerSession(
      gateway: gateway,
      relativePath: 'track.flac',
      fileName: 'track.flac',
      knownLength: payload.length,
      ownsGateway: true,
    );
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    Future<void> readRange(int start, int end) async {
      final request = await client.getUrl(lease.url);
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
      final response = await request.close();
      expect(response.statusCode, 206);
      expect(
        await response.fold<List<int>>([], (a, b) => a..addAll(b)),
        payload.sublist(start, end + 1),
      );
    }

    await readRange(0, 7);
    await credentials.publishSource(
      next: _next,
      previous: old,
      currentSource: (_) => current,
      publish: () async {
        current = _next;
      },
      password: 'fixture-new-password',
    );
    await expectLater(
      factory.create(old),
      throwsA(isA<SourceAccessException>()),
    );
    await readRange(32, 39);
    expect(auths, isNotEmpty);
    expect(auths.every((auth) => auth == expectedAuth), isTrue);
    await bridge.unregisterSession(lease.token);
    expect(bridge.activeSessionCount, 0);
    await expectLater(
      gateway.openByteRange('track.flac', start: 0, endInclusive: 7),
      throwsStateError,
    );
  });
}
