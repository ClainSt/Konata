import 'dart:async';
import 'dart:convert';

import 'package:engine_sources/engine_sources.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:test/test.dart';

void main() {
  final uri = Uri.https('local.invalid', '/lookup');
  const config = KonataNetworkConfig(proxyMode: ProxyMode.none);
  const bg = RequestPriority.background;
  late KonataHttpClient client;
  late List<http.Request> requests;

  setUp(() {
    requests = [];
    client = KonataHttpClient(
      config: config,
      httpClient: MockClient((request) async {
        requests.add(request);
        return http.Response(
          jsonEncode([
            request.method,
            request.url.path,
            request.headers['X-Mode'],
            request.headers['Authorization'],
            request.body,
          ]),
          200,
        );
      }),
    );
  });
  tearDown(() => client.close());

  String data(KonataHttpResponse response) => utf8.decode(response.bodyBytes);

  test('同一网址不同请求头不能相互复用，完全相同的读取仍共享', () async {
    final results = await Future.wait([
      client.get(uri, headers: {'X-Mode': 'a', 'Authorization': 'Bearer one'}),
      client.get(uri, headers: {'X-Mode': 'b', 'Authorization': 'Bearer one'}),
      client.get(uri, headers: {'X-Mode': 'b', 'Authorization': 'Bearer two'}),
      client.get(uri, headers: {'Authorization': 'Bearer one', 'X-Mode': 'a'}),
      client.get(uri),
    ]);
    expect(requests, hasLength(4));
    expect(data(results.first), data(results[3]));
    expect(results.map(data).toSet(), hasLength(4));
    expect(data(results.last), isNot(contains('Bearer')));
  });

  test('自定义合并键不能跨方法、网址或搜索正文合并', () async {
    const key = 'lookup';
    final results = await Future.wait([
      client.get(uri, dedupeKey: key),
      client.get(uri.resolve('/detail'), dedupeKey: key),
      client.post(uri, dedupeKey: key, body: '{"name":"x"}'),
      client.post(uri, dedupeKey: key, body: '{"name":"y"}'),
      client.post(uri, dedupeKey: key, body: '{"name":"x"}'),
    ]);
    expect(results.map(data).toSet(), hasLength(4));
    expect(requests, hasLength(4));
  });

  test('备用线路、超时预算或退避策略不同的读取独立调度', () async {
    final backup = Uri.https('secondary.invalid', '/lookup');
    await Future.wait([
      client.get(uri),
      client.getWithFallback(uri, backupUri: backup),
      client.getWithFallback(uri, timeoutOverride: const Duration(seconds: 1)),
      client.getWithFallback(uri, retryOnRateLimit: false),
    ]);
    expect(requests, hasLength(4));
  });

  test('请求排队后修改调用方的正文和请求头不影响已提交内容', () async {
    final headers = {'X-Mode': 'initial'};
    final payload = <int>[49];
    final result = client.post(uri, headers: headers, body: payload);
    headers['X-Mode'] = 'changed';
    payload[0] = 50;
    expect(jsonDecode(data(await result)), [
      'POST',
      '/lookup',
      'initial',
      null,
      '1',
    ]);
  });

  test('不同客户端即使共用一个调度器也不共用响应', () async {
    final scheduler = PriorityHttpScheduler();
    KonataHttpClient create(String name) => KonataHttpClient(
      config: config,
      scheduler: scheduler,
      httpClient: MockClient((_) async => http.Response(name, 200)),
    );
    final first = create('first');
    final second = create('second');
    addTearDown(first.close);
    addTearDown(second.close);
    final results = await Future.wait([first.get(uri), second.get(uri)]);
    expect(results.map(data), ['first', 'second']);
  });

  test('同一个合并键在不同域桶和不同结果类型中独立执行', () async {
    final scheduler = PriorityHttpScheduler();
    final results = await Future.wait<Object>([
      scheduler.schedule<String>(
        bg,
        () async => 'a',
        dedupeKey: 'lookup',
        bucketKey: 'tmdb',
      ),
      scheduler.schedule<String>(
        bg,
        () async => 'b',
        dedupeKey: 'lookup',
        bucketKey: 'bangumi',
      ),
      scheduler.schedule<int>(
        bg,
        () async => 3,
        dedupeKey: 'lookup',
        bucketKey: 'tmdb',
      ),
      scheduler.schedule<String>(
        bg,
        () async => 'd',
        dedupeKey: 'lookup',
        bucketKey: ' TMDB ',
      ),
    ]);
    expect(results, ['a', 'b', 3, 'a']);
  });

  test('前台并发配置为零时仍能执行一次，不能永远停在队列', () async {
    final scheduler = PriorityHttpScheduler(interactiveConcurrency: 0);
    final value = await scheduler
        .schedule(RequestPriority.interactive, () async => 1)
        .timeout(const Duration(milliseconds: 400));
    expect(value, 1);
    expect(scheduler.interactiveActiveCount, 0);
  });

  test('收到限流后先标记冷却再放行排队请求，不阻塞其他来源', () async {
    final scheduler = PriorityHttpScheduler(backgroundConcurrency: 1);
    final started = Completer<void>();
    final release = Completer<void>();
    var attempts = 0;
    final watch = Stopwatch();
    final first = scheduler.schedule(bg, () async {
      if (++attempts == 1) {
        started.complete();
        await release.future;
        watch.start();
        throw const RateLimitedHttpException(
          Duration(milliseconds: 250),
          'HTTP 429',
        );
      }
      return 'ok';
    }, bucketKey: 'tmdb');
    await started.future;
    final second = scheduler.schedule(
      bg,
      () async => watch.elapsedMilliseconds,
      bucketKey: 'tmdb',
    );
    await Future<void>.delayed(Duration.zero);
    release.complete();
    final third = await scheduler.schedule(
      bg,
      () async => 'unblocked',
      bucketKey: 'bangumi',
    );
    expect(third, 'unblocked');
    final delay = await second;
    expect(await first, 'ok');
    expect(delay, greaterThanOrEqualTo(225));
    expect(scheduler.backgroundActiveCount, 0);
  });

  for (final action in ['切换代理', '释放连接', '重复加载同一设置']) {
    test('$action 时排队请求不能跨配置发送，相同设置不丢请求', () async {
      final scheduler = PriorityHttpScheduler(backgroundConcurrency: 1);
      final hold = Completer<void>();
      final started = Completer<void>();
      final gate = scheduler.schedule(bg, () async {
        started.complete();
        await hold.future;
      });
      await started.future;
      final called = <String>[];
      final transport = KonataHttpClient(
        config: config,
        scheduler: scheduler,
        httpClient: MockClient((request) async {
          called.add(request.url.path);
          return http.Response('ok', 200);
        }),
      );
      addTearDown(transport.close);
      final pending = transport.get(uri.resolve('/old'));
      await Future<void>.delayed(Duration.zero);
      switch (action) {
        case '切换代理':
          transport.updateConfig(
            const KonataNetworkConfig(
              proxyMode: ProxyMode.custom,
              proxyUrl: 'http://127.0.0.1:9000',
            ),
          );
        case '释放连接':
          transport.close();
        default:
          transport.updateConfig(config.copyWith());
      }
      final done = expectLater(
        pending,
        action == '重复加载同一设置'
            ? completes
            : throwsA(isA<http.RequestAbortedException>()),
      );
      hold.complete();
      await gate;
      await done;
      if (action != '释放连接') {
        await transport.get(uri.resolve('/new'));
      }
      expect(called, [
        if (action == '重复加载同一设置') '/old',
        if (action != '释放连接') '/new',
      ]);
    });
  }

  for (final mode in ['服务错误', '连接中断', '冷却重试']) {
    test('配置切换后不让旧请求因$mode 再发往备用线路或重试', () async {
      final started = Completer<void>();
      final release = Completer<void>();
      final called = <String>[];
      final transport = KonataHttpClient(
        config: config,
        maxTransientTransportRetries: 1,
        transientRetryDelay: Duration.zero,
        httpClient: MockClient((request) async {
          called.add(request.url.host);
          if (called.length > 1) return http.Response('ok', 200);
          started.complete();
          await release.future;
          if (mode == '连接中断') throw http.ClientException('interrupted');
          return http.Response('err', mode == '冷却重试' ? 429 : 503);
        }),
      );
      addTearDown(transport.close);
      final pending = transport.getWithFallback(
        uri,
        backupUri: mode == '服务错误'
            ? Uri.https('old-backup.invalid', '/lookup')
            : null,
      );
      await started.future;
      transport.updateConfig(const KonataNetworkConfig(credential: 'another'));
      final done = expectLater(
        pending,
        throwsA(isA<http.RequestAbortedException>()),
      );
      release.complete();
      await done;
      expect(called, ['local.invalid']);
      expect(
        transport.cooldownRegistry.isCoolingDown(uri.host, DateTime.now()),
        isFalse,
      );
    });
  }

  test('过时的连通测试不能把旧配置的请求发往备用地址', () async {
    final called = <String>[];
    final started = Completer<void>();
    final release = Completer<void>();
    final transport = KonataHttpClient(
      config: config,
      httpClient: MockClient((r) async {
        called.add(r.url.host);
        if (!started.isCompleted) started.complete();
        await release.future;
        return http.Response('err', 503);
      }),
    );
    addTearDown(transport.close);
    final probe = transport.testTmdbApiConnectivity();
    await started.future;
    transport.updateConfig(const KonataNetworkConfig(credential: 'another'));
    release.complete();
    final report = await probe;
    expect(report.reachable, isFalse);
    expect(called, hasLength(1));
  });
  test('已提交的写入在切换设置后收到成功回执，不应按失败重复推送', () async {
    final sent = Completer<void>();
    final ack = Completer<void>();
    var writes = 0;
    final transport = KonataHttpClient(
      config: config,
      httpClient: MockClient((r) async {
        writes++;
        sent.complete();
        await ack.future;
        return http.Response('', 204);
      }),
    );
    addTearDown(transport.close);
    final pending = transport.sendWithFallback(
      method: 'PATCH',
      primaryUri: uri,
      body: '{}',
    );
    await sent.future;
    transport.updateConfig(const KonataNetworkConfig(credential: 'another'));
    ack.complete();
    expect((await pending).statusCode, 204);
    expect(writes, 1);
  });
}
