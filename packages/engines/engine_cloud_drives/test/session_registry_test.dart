import 'dart:convert';

import 'package:engine_cloud_drives/engine_cloud_drives.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

import 'support/credential_test_fixtures.dart';

MediaSourceView source(String account, [String root = '123']) =>
    MediaSourceView(
      id: SourceId.trusted('source-$account-$root'),
      kind: MediaSourceKind.cloudDrive,
      label: '云盘',
      location: 'guangyapan://$account/$root',
    );

KonataHttpResponse reply(Map<String, Object?> value, {int status = 200}) =>
    KonataHttpResponse.text(jsonEncode(value), statusCode: status);

void main() {
  test('同一网关复查空目录时重新请求，其他网关仍可共享最新目录', () async {
    var reads = 0;
    final registry = GuangYaSessionRegistry(
      credentials: GuangYaCredentialStore(CredentialTestStorage()),
      spacing: Duration.zero,
      request: (method, uri, headers, body) async {
        if (uri.host == 'account.guangyapan.com') {
          return reply({
            'access_token': 'access',
            'refresh_token': 'token-new',
            'sub': 'user-a',
            'expires_in': 3600,
          });
        }
        final files = [
          if (++reads > 1)
            {
              'fileId': '42',
              'fileName': '01.mkv',
              'resType': 1,
              'fileSize': 1024,
            },
        ];
        return reply({
          'code': 0,
          'data': {'list': files, 'total': files.length},
        });
      },
    );
    addTearDown(registry.close);
    await registry.authorize('account_a', fixture('user-a', 'token-old'));
    final gateway = await registry.create(source('account_a'));
    expect(await gateway.listDirectory(''), isEmpty);
    expect((await gateway.listDirectory('')).single.name, '01.mkv');
    final other = await registry.create(source('account_a'));
    expect((await other.listDirectory('')).single.name, '01.mkv');
    expect(reads, 2);
  });

  test('同一账号多个媒体源共享刷新，关闭单个网关不影响其他网关', () async {
    final store = GuangYaCredentialStore(CredentialTestStorage());
    var refreshes = 0, reads = 0;
    final registry = GuangYaSessionRegistry(
      credentials: store,
      spacing: Duration.zero,
      request: (method, uri, headers, body) async {
        if (uri.host == 'account.guangyapan.com') {
          refreshes++;
          expect(body?['refresh_token'], 'token-old');
          return reply({
            'access_token': 'access',
            'refresh_token': 'token-new',
            'sub': 'user-a',
            'expires_in': 3600,
          });
        }
        reads++;
        expect(headers['Authorization'], 'Bearer access');
        return reply({
          'code': 0,
          'data': {'list': <Object?>[], 'total': 0},
        });
      },
    );
    addTearDown(registry.close);
    await registry.authorize('account_a', fixture('user-a', 'token-old'));
    final gateways = await Future.wait([
      registry.contribution.create(source('account_a')),
      registry.create(source('account_a', '456')),
    ]);
    await Future.wait(gateways.map((g) => g.listDirectory('')));
    expect(refreshes, 1);
    expect(reads, 2);
    expect((await store.read('account_a'))!.refreshToken, 'token-new');
    await gateways.first.close();
    await gateways.last.listDirectory('');
    final next = await registry.create(source('account_a', '789'));
    await next.listDirectory('');
    expect(refreshes, 1);
    await registry.signOut('account_a');
    expect(await store.read('account_a'), isNull);
    await expectLater(
      next.listDirectory(''),
      throwsA(isA<SourceAccessException>()),
    );
    await expectLater(
      registry.create(source('account_a')),
      throwsA(isA<SourceAccessException>()),
    );
  });

  test('注销和重新授权失效旧网关，账号之间不共享凭据', () async {
    final store = GuangYaCredentialStore(CredentialTestStorage());
    final registry = GuangYaSessionRegistry(
      credentials: store,
      spacing: Duration.zero,
      request: (method, uri, headers, body) async {
        if (uri.host == 'account.guangyapan.com') {
          final token = body!['refresh_token'] as String;
          return reply({
            'access_token': 'access-$token',
            'refresh_token': token,
            'sub': token.startsWith('b') ? 'user-b' : 'user-a',
            'expires_in': 3600,
          });
        }
        return reply({
          'code': 0,
          'data': {'list': <Object?>[], 'total': 0},
        });
      },
    );
    addTearDown(registry.close);
    await registry.authorize('account_a', fixture('user-a', 'a-old'));
    await registry.authorize('account_b', fixture('user-b', 'b-old'));
    final a = await registry.create(source('account_a'));
    final b = await registry.create(source('account_b'));
    await a.listDirectory('');
    await b.listDirectory('');
    await registry.authorize(
      'account_a',
      fixture('user-a', 'a-new', client: 'new-app'),
    );
    await expectLater(
      a.listDirectory(''),
      throwsA(isA<SourceAccessException>()),
    );
    final next = await registry.create(source('account_a'));
    await next.listDirectory('');
    await registry.signOut('account_a');
    await b.listDirectory('');
    expect((await store.read('account_b'))!.refreshToken, 'b-old');
    await registry.close();
    await expectLater(
      b.listDirectory(''),
      throwsA(isA<SourceAccessException>()),
    );
    expect(await store.read('account_b'), isNotNull);
  });
  test('同账号同目录跨网关合并请求且重新授权后不复用旧缓存', () async {
    final store = GuangYaCredentialStore(CredentialTestStorage());
    var reads = 0;
    final registry = GuangYaSessionRegistry(
      credentials: store,
      spacing: Duration.zero,
      request: (method, uri, headers, body) async {
        if (uri.host == 'account.guangyapan.com') {
          final token = body!['refresh_token'] as String;
          return reply({
            'access_token': 'access-$token',
            'refresh_token': token,
            'sub': 'user-a',
            'expires_in': 3600,
          });
        }
        reads++;
        return reply({
          'code': 0,
          'data': {'list': <Object?>[], 'total': 0},
        });
      },
    );
    addTearDown(registry.close);
    await registry.authorize('account_a', fixture('user-a', 'a-old'));
    final a = await registry.create(source('account_a'));
    final b = await registry.create(source('account_a'));
    await Future.wait([a.listDirectory(''), b.listDirectory('')]);
    expect(reads, 1);
    await a.close();
    final c = await registry.create(source('account_a'));
    await c.listDirectory('');
    expect(reads, 1);
    await registry.authorize('account_a', fixture('user-a', 'a-new'));
    final d = await registry.create(source('account_a'));
    await d.listDirectory('');
    expect(reads, 2);
  });

  test('非法媒体源地址不读取授权或发送网络请求', () async {
    final registry = GuangYaSessionRegistry(
      credentials: GuangYaCredentialStore(CredentialTestStorage()),
      request: (method, uri, headers, body) async => throw StateError('不应请求'),
    );
    addTearDown(registry.close);
    for (final location in [
      'guangyapan://account_a/123?token=fixture',
      'guangyapan://user:secret@account_a/123',
      'guangyapan://account_a/a/b',
    ]) {
      await expectLater(
        registry.create(
          MediaSourceView(
            id: const SourceId.trusted('source'),
            kind: MediaSourceKind.cloudDrive,
            label: '云盘',
            location: location,
          ),
        ),
        throwsA(isA<SourceAccessException>()),
      );
    }
  });
}
