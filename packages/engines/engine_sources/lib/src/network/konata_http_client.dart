import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:konata_contracts/konata_contracts.dart';

import 'bangumi_image_probe.dart';
import 'custom_proxy.dart';
import 'domain_cooldown_registry.dart';
import 'metadata_tunnel.dart';
import 'priority_http_scheduler.dart';
import 'request_observer.dart';

part 'konata_http_client_connections.dart';
part 'konata_http_client_requests.dart';

/// 兼容旧称呼的客户端类型别名，统一指向 [KonataHttpClient]。
typedef TmdbHttpClient = KonataHttpClient;

/// 支持「官方优先 + 备用地址自动容灾回退 + 冷却窗口 + 优先级调度」的统一 HTTP 客户端。
class KonataHttpClient implements KonataHttpClientPort {
  /// 创建客户端实例（支持注入 [httpClient] 与独立 [cooldownRegistry] 便于离线单测）。
  KonataHttpClient({
    required this._config,
    PriorityHttpScheduler? scheduler,
    http.Client? httpClient,
    DomainCooldownRegistry? cooldownRegistry,
    this.primaryTimeout = const Duration(seconds: 3, milliseconds: 500),
    this.backupTimeout = const Duration(seconds: 12),
    int? maxTransientTransportRetries,
    this.transientRetryDelay = const Duration(milliseconds: 250),
    DateTime Function()? nowProvider,
    this._systemProxyResolver,
    this._diagnosticLog,
  }) : _scheduler = scheduler ?? PriorityHttpScheduler(),
       _injectedClient = httpClient,
       _cooldown = cooldownRegistry ?? DomainCooldownRegistry(),
       maxTransientTransportRetries = maxTransientTransportRetries ?? (httpClient == null ? 1 : 0),
       _now = nowProvider ?? DateTime.now;

  // 共用调度器时，各客户端与不同配置下的请求也要分开。
  static int _nextScope = 0;
  int _scope = _nextScope++;

  KonataNetworkConfig _config;
  final PriorityHttpScheduler _scheduler;
  final http.Client? _injectedClient;
  final DomainCooldownRegistry _cooldown;
  final DateTime Function() _now;
  DateTime? _nextBangumiProbe;
  final SystemProxyResolver? _systemProxyResolver;
  final DiagnosticLogPort? _diagnosticLog;

  /// 官方主链路单次请求超时阈值（默认 3.5 秒以快速感知受阻并切向备用地址）。
  final Duration primaryTimeout;

  /// 备用链路及无备选单链路超时阈值。
  final Duration backupTimeout;

  /// 备用或单链路遇到瞬态 TLS 握手或连接中断时的快速重试次数（超时不重试）。
  final int maxTransientTransportRetries;

  /// 瞬态传输中断重试前的短暂等待间隔。
  final Duration transientRetryDelay;

  http.Client? _cachedIoClient;
  final _metadataClients = <String, ({Uri proxy, http.Client client})>{};
  late Set<String> _metadataOrigins = _configuredOrigins(_config);
  late Uri? _customProxy = _config.customProxyEndpoint;

  // 仅为已配置的刮削站点建立独立连接池。协议、主机和端口共同隔离连接。
  static Set<String> _configuredOrigins(KonataNetworkConfig config) => {
    for (final base in [
      KonataNetworkConfig.defaultApiBase,
      KonataNetworkConfig.defaultTmdbBackupApiBase,
      KonataNetworkConfig.defaultBangumiApiBase,
      KonataNetworkConfig.defaultBangumiBackupApiBase,
      KonataNetworkConfig.defaultFanartApiBase,
      KonataNetworkConfig.defaultImageBase,
      KonataNetworkConfig.defaultBangumiImageBase,
      KonataNetworkConfig.defaultFanartImageBase,
      config.tmdbBackupApiBase,
      config.tmdbBackupImageBase,
      config.bangumiBackupApiBase,
      config.bangumiBackupImageBase,
      config.normalizedFanartBackupApiBase,
      config.fanartBackupImageBase,
    ])
      if (Uri.tryParse(base.trim()) case final uri?
          when uri.scheme == 'https' && uri.host.isNotEmpty && uri.userInfo.isEmpty)
        uri.origin,
  };

  static final _plainProxy = RegExp(r'^PROXY ([a-zA-Z0-9.-]+:[0-9]+)$', caseSensitive: false);

  static const List<String> _dohJsonEndpoints = <String>['https://223.5.5.5/resolve', 'https://1.1.1.1/dns-query'];
  final Map<String, ({String directive, DateTime expiresAt})> _androidProxyCache =
      <String, ({String directive, DateTime expiresAt})>{};
  final Map<String, ({InternetAddress address, DateTime expiresAt})> _dohResolvedCache =
      <String, ({InternetAddress address, DateTime expiresAt})>{};

  @override
  KonataNetworkConfig get config => _config;

  /// 当前关联的域名冷却表（供测试校验冷却状态）。
  DomainCooldownRegistry get cooldownRegistry => _cooldown;

  // 设置页重新读入同样的值时，不能切断正在运行的扫描或追番任务。
  bool _sameSettings(KonataNetworkConfig next) =>
      _config.credential == next.credential &&
      _config.tmdbBackupApiBase == next.tmdbBackupApiBase &&
      _config.tmdbBackupImageBase == next.tmdbBackupImageBase &&
      _config.bangumiBackupApiBase == next.bangumiBackupApiBase &&
      _config.bangumiBackupImageBase == next.bangumiBackupImageBase &&
      _config.fanartClientKey == next.fanartClientKey &&
      _config.fanartApiKeyOverride == next.fanartApiKeyOverride &&
      _config.fanartBackupApiBase == next.fanartBackupApiBase &&
      _config.fanartBackupImageBase == next.fanartBackupImageBase &&
      _config.proxyMode == next.proxyMode &&
      _config.proxyUrl == next.proxyUrl;

  void _requireCurrent(int scope) {
    if (scope != _scope) throw http.RequestAbortedException(null);
  }

  @override
  void updateConfig(KonataNetworkConfig next) {
    if (_sameSettings(next)) return;
    _scope = _nextScope++;
    _config = next;
    _metadataOrigins = _configuredOrigins(next);
    _customProxy = next.customProxyEndpoint;
    _cooldown.clearAll();
    _nextBangumiProbe = null;
    _androidProxyCache.clear();
    _dohResolvedCache.clear();
    _resetConnections();
  }

  @override
  Future<KonataHttpResponse> get(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) {
    return getWithFallback(uri, headers: headers, priority: priority, dedupeKey: dedupeKey, bucketKey: bucketKey);
  }

  @override
  Future<KonataHttpResponse> getWithFallback(
    Uri primaryUri, {
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) => sendWithFallback(
    method: 'GET',
    primaryUri: primaryUri,
    backupUri: backupUri,
    headers: headers,
    priority: priority,
    dedupeKey: dedupeKey ?? primaryUri.toString(),
    bucketKey: bucketKey,
    retryOnRateLimit: retryOnRateLimit,
    timeoutOverride: timeoutOverride,
  );

  @override
  Future<KonataHttpResponse> post(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) => postWithFallback(
    uri,
    headers: headers,
    body: body,
    priority: priority,
    dedupeKey: dedupeKey,
    bucketKey: bucketKey,
  );

  // 调度可能在下一轮事件循环才发出请求，正文和请求头要以提交时为准。
  static Object? _snapshotBody(Object? body) => switch (body) {
    null || String() => body,
    List() => Uint8List.fromList(body.cast<int>()),
    Map() => Map<String, String>.unmodifiable(body.cast<String, String>()),
    _ => throw ArgumentError('不支持的请求正文类型'),
  };

  // 业务键仅用于区分相同请求。凭据与搜索内容参与比较但不以明文存入调度表。
  String _requestKey(
    String key,
    String method,
    Uri primary,
    Uri? backup,
    Map<String, String> headers,
    Object? body,
    Duration? timeout,
  ) {
    final names = headers.keys.toList()..sort();
    final identity = [
      _scope,
      key,
      method,
      primary.toString(),
      backup?.toString(),
      for (final name in names) [name, headers[name]],
      switch (body) {
        Uint8List() => ['bytes', sha256.convert(body).toString()],
        _ => body,
      },
      timeout?.inMicroseconds,
    ];
    return sha256.convert(utf8.encode(jsonEncode(identity))).toString();
  }

  @override
  Future<KonataHttpResponse> sendWithFallback({
    required String method,
    required Uri primaryUri,
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) {
    final scope = _scope;
    final verb = method.toUpperCase();
    final requestHeaders = Map<String, String>.unmodifiable(headers);
    final Object? payload;
    try {
      payload = verb == 'GET' ? null : _snapshotBody(body);
    } catch (error, stack) {
      return Future.error(error, stack);
    }
    final sharedKey = dedupeKey == null || priority != RequestPriority.background
        ? null
        : _requestKey(dedupeKey, verb, primaryUri, backupUri, requestHeaders, payload, timeoutOverride);
    Future<KonataHttpResponse> execute() async {
      final response = await _executeWithFallback(
        scope: scope,
        allowBangumiProbe:
            priority == RequestPriority.background &&
            bucketKey == 'bangumi' &&
            timeoutOverride != null &&
            primaryUri.origin == Uri.parse(KonataNetworkConfig.defaultBangumiApiBase).origin &&
            (verb == 'GET' || (verb == 'POST' && primaryUri.path == '/v0/search/subjects')),
        method: verb,
        primaryUri: primaryUri,
        backupUri: backupUri,
        headers: requestHeaders,
        body: payload,
        timeoutOverride: timeoutOverride,
      );
      return _toKonataResponse(response);
    }

    final observer = RequestObserver.current;
    RequestAttempts? attempts;
    if (observer != null) {
      final key = dedupeKey ?? '';
      final stage = switch (bucketKey) {
        'fanart' => '艺术图',
        'tmdb' when key.contains('/season/') => '分集',
        'tmdb' when key.contains('images') => '详情含图集',
        'tmdb' when key.startsWith('/search/') => '搜索',
        'bangumi' when key.startsWith('bgm:episodes:') => '分集',
        'bangumi' when key.startsWith('bgm:search:') => '搜索',
        'bangumi' when key.startsWith('bgm:related:') => '关联',
        _ => '详情',
      };
      if (bucketKey != null) {
        attempts = RequestAttempts(observer, bucketKey, stage);
      }
    }
    return _scheduler.schedule<KonataHttpResponse>(
      priority,
      attempts == null ? execute : () => runZoned(execute, zoneValues: {RequestAttempts: attempts}),
      dedupeKey: sharedKey,
      bucketKey: bucketKey,
      retryOnRateLimit: retryOnRateLimit,
    );
  }

  @override
  Future<KonataHttpResponse> postWithFallback(
    Uri primaryUri, {
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) => sendWithFallback(
    method: 'POST',
    primaryUri: primaryUri,
    backupUri: backupUri,
    headers: headers,
    body: body,
    priority: priority,
    dedupeKey: dedupeKey,
    bucketKey: bucketKey,
    retryOnRateLimit: retryOnRateLimit,
    timeoutOverride: timeoutOverride,
  );

  static KonataHttpResponse _toKonataResponse(http.Response response) {
    return KonataHttpResponse(
      statusCode: response.statusCode,
      bodyBytes: response.bodyBytes,
      headers: response.headers,
      reasonPhrase: response.reasonPhrase,
    );
  }

  /// 探测 TMDB 接口（官方优先，受阻自动回退备用地址）。
  Future<ConnectivityReport> testTmdbApiConnectivity() {
    final primaryBase = Uri.parse('${KonataNetworkConfig.defaultApiBase}/configuration');
    final backupRaw = _config.normalizedTmdbBackupApiBase;
    final backupBase = backupRaw.isNotEmpty ? Uri.tryParse('$backupRaw/configuration') : null;

    final queryParams = <String, String>{};
    final headers = <String, String>{};
    switch (_config.credentialKind) {
      case TmdbCredentialKind.v3ApiKey:
        queryParams['api_key'] = _config.credential.trim();
      case TmdbCredentialKind.v4BearerToken:
        headers['Authorization'] = 'Bearer ${_config.credential.trim()}';
      case TmdbCredentialKind.none:
        break;
    }

    Uri decorate(Uri uri) => queryParams.isEmpty
        ? uri
        : uri.replace(queryParameters: <String, String>{...uri.queryParameters, ...queryParams});

    return _probeEndpointPair(
      primaryUri: decorate(primaryBase),
      backupUri: backupBase == null ? null : decorate(backupBase),
      headers: headers,
      checkAuthErrors: true,
    );
  }

  /// 探测 TMDB 图片服务器（官方优先，受阻自动回退备用图片地址）。
  Future<ConnectivityReport> testTmdbImageConnectivity() => _probeSimplePair(
    primaryBase: KonataNetworkConfig.defaultImageBase,
    backupBase: _config.normalizedTmdbBackupImageBase,
    probePath: '/w92/wwemzKWzjKYJFfCeiB57q3r4Bcm.png',
    headers: const <String, String>{'Accept': 'image/*,*/*'},
  );

  /// 探测 Bangumi 接口（官方优先，受阻自动回退社区镜像）。
  Future<ConnectivityReport> testBangumiApiConnectivity() => _probeSimplePair(
    primaryBase: KonataNetworkConfig.defaultBangumiApiBase,
    backupBase: _config.normalizedBangumiBackupApiBase,
    probePath: '/subjects/1',
    headers: const <String, String>{
      'User-Agent': 'ClainSt/Konata (+https://github.com/ClainSt/Konata)',
      'Accept': 'application/json',
    },
  );

  /// 探测 Bangumi 图片服务器（官方优先，受阻自动回退备用图片镜像）。
  Future<ConnectivityReport> testBangumiImageConnectivity() async {
    final scope = _scope;
    final report = await probeBangumiImage(
      this,
      isCurrent: () => scope == _scope,
      primaryTimeout: primaryTimeout,
      backupTimeout: backupTimeout,
    );
    if (scope == _scope && report.reachable && !report.usedBackup) {
      _cooldown.clearHost(Uri.parse(KonataNetworkConfig.defaultBangumiImageBase).host);
    }
    return report;
  }

  /// 探测 Fanart 透明徽标接口（自定义 `api-key` 时走官方优先加备用回退，否则探测无状态中继）。
  Future<ConnectivityReport> testFanartApiConnectivity() async {
    // 使用长期稳定公开动画电影条目《千与千寻》(TMDB 129) 作为最小探活目标。
    const probePath = '/movies/129';
    final headers = <String, String>{'Accept': 'application/json'};
    final clientKey = _config.fanartClientKey.trim();
    if (clientKey.isNotEmpty) {
      headers['client-key'] = clientKey;
    }

    if (_config.hasCustomFanartApiKey) {
      headers['api-key'] = _config.effectiveFanartApiKey;
      final primary = Uri.parse('${KonataNetworkConfig.defaultFanartApiBase}$probePath');
      final rawBackup = _config.normalizedFanartDirectBackupApiBase;
      final backup = rawBackup.isNotEmpty
          ? Uri.tryParse(rawBackup.endsWith('/v3') ? '$rawBackup$probePath' : '$rawBackup/v3$probePath')
          : null;
      return _probeEndpointPair(primaryUri: primary, backupUri: backup, headers: headers, checkAuthErrors: true);
    }

    final relayBase = _config.normalizedFanartBackupApiBase;
    if (relayBase.isEmpty) {
      return const ConnectivityReport(
        reachable: false,
        latencyMs: 0,
        errorMessage: '未配置内置中继地址，可在高级设置填写自定义项目 API Key 或中继地址',
        statusSummary: '未配置中继地址或自定义项目 API Key',
      );
    }
    final trimmedBase = relayBase.replaceAll(RegExp(r'/+$'), '');
    final String relayUrl;
    if (trimmedBase.endsWith('/fanart/v3')) {
      relayUrl = '$trimmedBase$probePath';
    } else if (trimmedBase.endsWith('/fanart')) {
      relayUrl = '$trimmedBase/v3$probePath';
    } else if (trimmedBase.endsWith('/v3')) {
      relayUrl = '$trimmedBase$probePath';
    } else {
      relayUrl = '$trimmedBase/fanart/v3$probePath';
    }
    final scope = _scope;
    final relayUri = Uri.parse(relayUrl);
    final sw = Stopwatch()..start();
    try {
      final resp = await _sendSingle(
        scope: scope,
        method: 'GET',
        uri: relayUri,
        headers: headers,
        timeout: backupTimeout,
      );
      sw.stop();
      if (resp.statusCode == 200) {
        return ConnectivityReport(
          reachable: true,
          latencyMs: sw.elapsedMilliseconds,
          resolvedAddress: NetworkErrorSanitizer.redactSecrets(relayUri.toString()),
          statusSummary: '无状态中继连通成功 (${sw.elapsedMilliseconds}ms)',
        );
      }
      if (resp.statusCode == 401 || resp.statusCode == 403) {
        return ConnectivityReport(
          reachable: false,
          latencyMs: sw.elapsedMilliseconds,
          errorMessage: '密钥无效或被拒 (HTTP ${resp.statusCode})',
          statusSummary: '中继连通，但密钥无效 (HTTP ${resp.statusCode})',
        );
      }
      return ConnectivityReport(
        reachable: false,
        latencyMs: sw.elapsedMilliseconds,
        errorMessage: 'HTTP ${resp.statusCode}',
        statusSummary: '中继返回 HTTP ${resp.statusCode}，可在高级设置填自定义 API Key 直连',
      );
    } on RateLimitedHttpException catch (e) {
      sw.stop();
      final msg = e.isQuotaExhausted
          ? '内置中继今日免费额度已达上限，请填个人 Key 或在高级设置填写自定义 API Key 直连'
          : '内置中继当前请求频繁 (HTTP 429)，请稍后重试或填写个人 Key';
      return ConnectivityReport(
        reachable: false,
        latencyMs: sw.elapsedMilliseconds,
        errorMessage: msg,
        statusSummary: msg,
      );
    } catch (_) {
      sw.stop();
      return ConnectivityReport(
        reachable: false,
        latencyMs: sw.elapsedMilliseconds,
        errorMessage: '无法连接内置中继，请检查代理或在高级设置填写自定义 API Key',
        statusSummary: '无法连接内置中继（请检查网络/代理或改用自定义 API Key）',
      );
    }
  }

  /// 探测 Fanart 图片服务器（官方优先，受阻自动回退备用图片反代）。
  Future<ConnectivityReport> testFanartImageConnectivity() => _probeSimplePair(
    primaryBase: KonataNetworkConfig.defaultFanartImageBase,
    backupBase: _config.normalizedFanartBackupImageBase,
    probePath: '/fanart/movies/129/hdmovielogo/spirited-away-5215d8259099b.png',
    headers: const <String, String>{'Accept': 'image/*,*/*'},
  );

  /// 兼容旧调用的连通测试入口（等同于 [testTmdbApiConnectivity]）。
  Future<ConnectivityReport> testConnectivity() => testTmdbApiConnectivity();

  @override
  void close() {
    _scope = _nextScope++;
    _resetConnections();
  }

  void _resetConnections() {
    for (final entry in _metadataClients.values) {
      entry.client.close();
    }
    _metadataClients.clear();
    _cachedIoClient?.close();
    _cachedIoClient = null;
  }
}
