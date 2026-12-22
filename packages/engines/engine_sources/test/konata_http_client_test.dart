import 'dart:async';
import 'dart:io';

import 'package:engine_sources/engine_sources.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

void main() {
  test('批量刮削备用超时时及时探活已恢复的官方线路，后续请求不再空等', () async {
    final hosts = <String>[];
    final client = KonataHttpClient(
      config: const KonataNetworkConfig(),
      httpClient: MockClient((request) async {
        hosts.add(request.url.host);
        if (request.url.host == 'backup.example') throw TimeoutException('备用超时');
        return http.Response('{}', 200);
      }),
    );
    addTearDown(client.close);
    client.cooldownRegistry.markBlocked('api.bgm.tv');
    for (var i = 0; i < 3; i++) {
      await client.getWithFallback(
        Uri.parse('https://api.bgm.tv/v0/subjects/$i/subjects'),
        backupUri: Uri.parse('https://backup.example/v0/subjects/$i/subjects'),
        bucketKey: 'bangumi',
        timeoutOverride: const Duration(seconds: 6),
      );
    }
    expect(hosts, ['backup.example', 'api.bgm.tv', 'api.bgm.tv', 'api.bgm.tv']);
  });

  test('主备均超时时并发请求只探活一次，等待窗口结束后可恢复', () async {
    var now = DateTime.utc(2026);
    var probes = 0;
    final client = KonataHttpClient(
      config: const KonataNetworkConfig(),
      nowProvider: () => now,
      httpClient: MockClient((request) async {
        if (request.url.host == 'api.bgm.tv' && ++probes > 1) return http.Response('{}', 200);
        throw TimeoutException('线路超时');
      }),
    );
    addTearDown(client.close);
    client.cooldownRegistry.markBlocked('api.bgm.tv', now);
    Future<KonataHttpResponse> query(int i) => client.getWithFallback(
      Uri.parse('https://api.bgm.tv/v0/subjects/$i'),
      backupUri: Uri.parse('https://backup.example/v0/subjects/$i'),
      bucketKey: 'bangumi',
      timeoutOverride: const Duration(seconds: 6),
    );
    await Future.wait([for (var i = 0; i < 8; i++) expectLater(query(i), throwsA(isA<TimeoutException>()))]);
    expect(probes, 1);
    now = now.add(const Duration(seconds: 31));
    expect((await query(9)).statusCode, 200);
    expect(probes, 2);
  });

  test('仅允许后台只读搜索探活，保持中文搜索正文且不重放写入', () async {
    const body = '{"keyword":"星空"}';
    final seen = <String>[];
    final client = KonataHttpClient(
      config: const KonataNetworkConfig(),
      httpClient: MockClient((request) async {
        seen.add(request.url.host);
        if (request.url.host == 'backup.example') throw TimeoutException('备用超时');
        expect(request.body, body);
        return http.Response('{}', 200);
      }),
    );
    addTearDown(client.close);
    client.cooldownRegistry.markBlocked('api.bgm.tv');
    Future<KonataHttpResponse> send(String path, RequestPriority priority) => client.postWithFallback(
      Uri.parse('https://api.bgm.tv/v0/$path'),
      backupUri: Uri.parse('https://backup.example/v0/$path'),
      body: body,
      priority: priority,
      bucketKey: 'bangumi',
      timeoutOverride: const Duration(seconds: 6),
    );
    await expectLater(send('collections', RequestPriority.background), throwsA(isA<TimeoutException>()));
    await expectLater(send('search/subjects', RequestPriority.interactive), throwsA(isA<TimeoutException>()));
    expect((await send('search/subjects', RequestPriority.background)).statusCode, 200);
    expect(seen, ['backup.example', 'backup.example', 'backup.example', 'api.bgm.tv']);
  });

  group('Bangumi 图片连通测试', () {
    const grid = '/r/100/pic/cover/l/c4/ca/1_d2tF2.jpg';
    const official = 'https://lain.bgm.tv';
    const backup = 'https://mirror.example/prefix';
    http.Response cover() => http.Response.bytes([255, 216, 255, 217], 200, headers: {'content-type': 'image/jpeg'});

    KonataHttpClient createClient(Future<http.Response> Function(http.Request) handler) {
      final client = KonataHttpClient(
        config: const KonataNetworkConfig(bangumiBackupImageBase: '$backup/'),
        httpClient: MockClient(handler),
      );
      addTearDown(client.close);
      return client;
    }

    test('使用条目一的缩略图，官方成功无需请求备用', () async {
      final calls = <String>[];
      final client = createClient((request) async {
        calls.add(request.url.toString());
        return request.url.path == grid ? cover() : http.Response('', 404);
      });
      final report = await client.testBangumiImageConnectivity();
      expect(report.reachable, isTrue);
      expect(report.usedBackup, isFalse);
      expect(calls, ['$official$grid']);
    });

    test('封面更换时从条目接口刷新路径并重新测试官方站', () async {
      const changed = '/r/100/pic/cover/l/c4/ca/1_new.jpg';
      final calls = <String>[];
      final client = createClient((request) async {
        calls.add(request.url.toString());
        if (request.url.path == '/v0/subjects/1') {
          return http.Response('{"images":{"grid":"$official$changed"}}', 200);
        }
        return request.url.path == changed ? cover() : http.Response('', 404);
      });
      final report = await client.testBangumiImageConnectivity();
      expect(report.reachable, isTrue);
      expect(calls, ['$official$grid', 'https://api.bgm.tv/v0/subjects/1', '$official$changed']);
    });

    test('官方缺图时忽略接口中的第三方地址，仍实测配置的备用站', () async {
      final calls = <String>[];
      final client = createClient((request) async {
        calls.add(request.url.toString());
        if (request.url.path == '/v0/subjects/1') {
          return http.Response('{"images":{"grid":"https://other.invalid/not-a-cover"}}', 200);
        }
        return request.url.toString() == '$backup$grid' ? cover() : http.Response('', 404);
      });
      final report = await client.testBangumiImageConnectivity();
      expect(report.reachable, isTrue);
      expect(report.usedBackup, isTrue);
      expect(calls, ['$official$grid', 'https://api.bgm.tv/v0/subjects/1', '$backup$grid']);
      expect(report.displayText, contains('备用'));
    });

    test('测试期间切换网络设置后不再访问旧的备用站', () async {
      final calls = <String>[];
      late final KonataHttpClient client;
      client = createClient((request) async {
        calls.add(request.url.toString());
        client.updateConfig(const KonataNetworkConfig());
        return http.Response('', 404);
      });
      final report = await client.testBangumiImageConnectivity();
      expect(report.reachable, isFalse);
      expect(report.displayText, contains('取消'));
      expect(calls, ['$official$grid']);
    });

    test('拦截页面和备用站缺图均不能报成功', () async {
      final client = createClient(
        (request) async => request.url.host == 'lain.bgm.tv'
            ? http.Response('<html>blocked</html>', 200, headers: {'content-type': 'text/html'})
            : http.Response('', 404),
      );
      final report = await client.testBangumiImageConnectivity();
      expect(report.reachable, isFalse);
      expect(report.usedBackup, isTrue);
      expect(report.displayText, contains('404'));
    });
  });

  for (final method in ['GET', 'POST', 'PUT', 'PATCH', 'DELETE']) {
    for (final headersReceived in [false, true]) {
      test('$method 超时主动释放连接，已收到响应头=$headersReceived', () async {
        final release = Completer<void>();
        final calls = <String>[];
        var aborted = false;
        final client = KonataHttpClient(
          config: const KonataNetworkConfig(),
          maxTransientTransportRetries: 2,
          httpClient: MockClient.streaming((req, body) async {
            calls.add(req.method);
            expect(await body.toBytes(), method == 'GET' ? isEmpty : [0, 255]);
            if (req case http.Abortable(:final abortTrigger?)) {
              unawaited(
                abortTrigger.then((_) {
                  aborted = true;
                  if (!release.isCompleted) release.complete();
                }),
              );
            }
            if (!headersReceived) await release.future;
            return http.StreamedResponse(Stream.fromFuture(release.future.then((_) => [1])), 200);
          }),
        );
        addTearDown(() {
          if (!release.isCompleted) release.complete();
          client.close();
        });
        await expectLater(
          client.sendWithFallback(
            method: method,
            primaryUri: Uri.parse('https://slow.example/metadata'),
            body: method == 'GET' ? null : [0, 255],
            timeoutOverride: const Duration(milliseconds: 20),
          ),
          throwsA(isA<TimeoutException>()),
        );
        await Future<void>.delayed(Duration.zero);
        expect(calls, [method]);
        expect(aborted, isTrue);
      });
    }
  }

  test('主站超时仅取消主站请求，备用站继续接收完整的中文检索词', () async {
    final cancelled = <String>[];
    final hosts = <String>[];
    final release = Completer<void>();
    final client = KonataHttpClient(
      config: const KonataNetworkConfig(),
      primaryTimeout: const Duration(milliseconds: 20),
      httpClient: MockClient.streaming((req, body) async {
        hosts.add(req.url.host);
        expect(await body.bytesToString(), '第十二集');
        if (req case http.Abortable(:final abortTrigger?)) {
          unawaited(
            abortTrigger.then((_) {
              cancelled.add(req.url.host);
              if (!release.isCompleted) release.complete();
            }),
          );
        }
        if (req.url.host == 'slow.example') await release.future;
        return http.StreamedResponse(Stream.value([42]), 200);
      }),
    );
    addTearDown(() {
      if (!release.isCompleted) release.complete();
      client.close();
    });
    final result = await client.postWithFallback(
      Uri.parse('https://slow.example/search'),
      backupUri: Uri.parse('https://ok.example/search'),
      body: '第十二集',
    );
    expect(result.bodyBytes, [42]);
    expect(hosts, ['slow.example', 'ok.example']);
    expect(cancelled, ['slow.example']);
  });

  for (final hasBackup in [false, true]) {
    test('已明确取消的请求不重试或标记域名阻断，备用链路=$hasBackup', () async {
      final primary = Uri.parse('https://primary.example/image.jpg?api_key=cancel_test_secret');
      final backup = Uri.parse('https://backup.example/image.jpg');
      final requests = <Uri>[];
      final client = KonataHttpClient(
        config: const KonataNetworkConfig(),
        maxTransientTransportRetries: 2,
        transientRetryDelay: Duration.zero,
        httpClient: MockClient((request) async {
          requests.add(request.url);
          throw http.RequestAbortedException(request.url);
        }),
      );
      addTearDown(client.close);
      await expectLater(
        client.getWithFallback(primary, backupUri: hasBackup ? backup : null, priority: RequestPriority.interactive),
        throwsA(
          isA<http.RequestAbortedException>().having(
            (error) => error.toString(),
            '凭据脱敏',
            isNot(contains('cancel_test_secret')),
          ),
        ),
      );
      expect(requests, [primary]);
      expect(client.cooldownRegistry.isCoolingDown(primary.host, DateTime.now()), isFalse);
    });
  }

  group('PriorityHttpScheduler 优先级隔离、分域分桶与限流退避', () {
    test('前台请求不等待后台分桶并发上限', () async {
      final scheduler = PriorityHttpScheduler(
        interactiveConcurrency: 4,
        backgroundConcurrency: 2,
        backgroundBucketConcurrency: const <String, int>{'tmdb': 1},
      );
      expect(scheduler.concurrencyLimitForBucket('tmdb'), 1);
      expect(scheduler.concurrencyLimitForBucket('unknown'), 2);

      final gate = Completer<void>();
      final bgStarted = Completer<void>();
      final bgFuture = scheduler.schedule<String>(RequestPriority.background, () async {
        bgStarted.complete();
        await gate.future;
        return 'bg';
      }, bucketKey: 'tmdb');
      await bgStarted.future;
      expect(scheduler.backgroundActiveCount, 1);

      final fgResult = await scheduler.schedule<String>(RequestPriority.interactive, () async {
        expect(scheduler.interactiveActiveCount, 1);
        return 'fg';
      });
      expect(fgResult, 'fg');

      gate.complete();
      expect(await bgFuture, 'bg');
      expect(scheduler.backgroundActiveCount, 0);
    });

    test('后台同 dedupeKey 在途去重合并，429 按 Retry-After 退避重试，日额度耗尽立即上抛', () async {
      final scheduler = PriorityHttpScheduler(maxRetries: 2);
      var sharedCount = 0;
      final gate = Completer<void>();

      final f1 = scheduler.schedule<int>(RequestPriority.background, () async {
        sharedCount += 1;
        await gate.future;
        return sharedCount;
      }, dedupeKey: 'k1');
      final f2 = scheduler.schedule<int>(RequestPriority.background, () async {
        sharedCount += 1;
        return sharedCount;
      }, dedupeKey: 'k1');
      gate.complete();
      expect(await Future.wait(<Future<int>>[f1, f2]), <int>[1, 1]);
      expect(sharedCount, 1);

      var attempts = 0;
      final retried = await scheduler.schedule<String>(RequestPriority.background, () async {
        attempts += 1;
        if (attempts == 1) {
          throw const RateLimitedHttpException(Duration(milliseconds: 20), 'HTTP 429');
        }
        return 'ok';
      }, bucketKey: 'bangumi');
      expect(retried, 'ok');
      expect(attempts, 2);

      var quotaAttempts = 0;
      await expectLater(
        scheduler.schedule<String>(RequestPriority.background, () async {
          quotaAttempts += 1;
          throw const RateLimitedHttpException(Duration(seconds: 1), 'HTTP 429', <String, String>{}, '1027', true);
        }, bucketKey: 'fanart'),
        throwsA(isA<RateLimitedHttpException>().having((e) => e.isQuotaExhausted, 'isQuotaExhausted', isTrue)),
      );
      expect(quotaAttempts, 1);
    });
  });

  group('KonataHttpClient 主备回退、域名冷却与统一响应', () {
    test('主链路网络异常自动切换备用并进入冷却，备用连续 5xx 解除冷却，配置变更清空冷却', () async {
      var now = DateTime.utc(2026, 11, 24, 12, 0, 0);
      final requestedHosts = <String>[];
      var failPrimary = true;
      var backupStatus = 200;

      final mockClient = MockClient((request) async {
        requestedHosts.add(request.url.host);
        if (request.url.host == 'api.themoviedb.org') {
          if (failPrimary) {
            throw const SocketException('主站超时不可达');
          }
          return http.Response('{"ok":true,"from":"primary"}', 200);
        }
        return http.Response('{"ok":true,"from":"backup"}', backupStatus);
      });

      final TmdbHttpClient client = KonataHttpClient(
        config: const KonataNetworkConfig(credential: 'v3_secret_key'),
        httpClient: mockClient,
        nowProvider: () => now,
      );

      final primaryUri = Uri.parse('https://api.themoviedb.org/3/tv/1');
      final backupUri = Uri.parse('https://api.tmdb.org/3/tv/1');

      // 1. 首次请求主站抛错 -> 回退备用成功，并标记主域名冷却。
      final r1 = await client.getWithFallback(primaryUri, backupUri: backupUri);
      expect(r1, isA<KonataHttpResponse>());
      expect(r1.statusCode, 200);
      expect(r1.body, contains('backup'));
      expect(requestedHosts, <String>['api.themoviedb.org', 'api.tmdb.org']);
      expect(client.cooldownRegistry.isCoolingDown('api.themoviedb.org', now), isTrue);

      // 2. 冷却窗口内直接走备用，不浪费时间探测主站。
      requestedHosts.clear();
      final r2 = await client.getWithFallback(primaryUri, backupUri: backupUri);
      expect(r2.body, contains('backup'));
      expect(requestedHosts, <String>['api.tmdb.org']);

      // 3. 备用连续返回 3 次 502 后自动解除主站冷却，第四次重新探活主站。
      backupStatus = 502;
      failPrimary = false;
      for (var i = 0; i < DomainCooldownRegistry.backupErrorStreakToUnblock; i++) {
        await client.getWithFallback(primaryUri, backupUri: backupUri, dedupeKey: 'streak_$i');
      }
      expect(client.cooldownRegistry.isCoolingDown('api.themoviedb.org', now), isFalse);

      requestedHosts.clear();
      final rRecovered = await client.getWithFallback(primaryUri, backupUri: backupUri, dedupeKey: 'recovered');
      expect(rRecovered.body, contains('primary'));
      expect(requestedHosts, <String>['api.themoviedb.org']);

      // 4. 冷却过期或 updateConfig 会重置冷却表。
      client.cooldownRegistry.markBlocked('api.themoviedb.org', now);
      now = now.add(const Duration(minutes: 11));
      expect(client.cooldownRegistry.isCoolingDown('api.themoviedb.org', now), isFalse);
      client.cooldownRegistry.markBlocked('api.themoviedb.org', now);
      client.updateConfig(const KonataNetworkConfig(proxyMode: ProxyMode.none));
      expect(client.cooldownRegistry.isCoolingDown('api.themoviedb.org', now), isFalse);
      client.close();
    });

    test('支持 POST 主备回退、429 额度识别与连通性测试报告', () async {
      final mockClient = MockClient((request) async {
        if (request.method == 'POST' && request.url.host == 'primary.invalid') {
          return http.Response('err', 503);
        }
        if (request.method == 'POST' && request.url.host == 'backup.valid') {
          return http.Response('{"created":true}', 201);
        }
        if (request.url.path.endsWith('/configuration')) {
          return http.Response('{"images":{}}', 200);
        }
        if (request.url.path.contains('/fanart/')) {
          return http.Response(
            '<html>cf 1027</html>',
            429,
            headers: const <String, String>{'content-type': 'text/html', 'retry-after': '5'},
          );
        }
        return http.Response('{}', 404);
      });

      final client = KonataHttpClient(
        config: const KonataNetworkConfig(credential: 'test_key'),
        httpClient: mockClient,
      );

      final postRes = await client.postWithFallback(
        Uri.parse('https://primary.invalid/search'),
        backupUri: Uri.parse('https://backup.valid/search'),
        body: '{"q":"konata"}',
      );
      expect(postRes.statusCode, 201);
      expect(postRes.body, contains('created'));

      final report = await client.testTmdbApiConnectivity();
      expect(report.reachable, isTrue);
      expect(report.usedBackup, isFalse);
      expect(report.displayText, contains('官方直连成功'));

      final fanartReport = await client.testFanartApiConnectivity();
      expect(fanartReport.reachable, isFalse);
      expect(fanartReport.displayText, contains('额度'));
      client.close();
    });
  });
}
