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

  Future<http.Response> _executeWithFallback({
    required bool allowBangumiProbe,
    required int scope,
    required String method,
    required Uri primaryUri,
    required Uri? backupUri,
    required Map<String, String> headers,
    Object? body,
    Duration? timeoutOverride,
  }) async {
    _requireCurrent(scope);
    final effectiveBackup = _usableBackup(primaryUri, backupUri);
    final effectiveBackupTimeout = timeoutOverride ?? backupTimeout;
    final effectivePrimaryTimeout = (timeoutOverride != null && timeoutOverride < primaryTimeout)
        ? timeoutOverride
        : primaryTimeout;
    if (effectiveBackup == null) {
      return _sendWithTransientRetry(
        scope: scope,
        method: method,
        uri: primaryUri,
        headers: headers,
        body: body,
        timeout: effectiveBackupTimeout,
      );
    }

    if (_cooldown.isCoolingDown(primaryUri.host, _now())) {
      final http.Response viaBackup;
      try {
        viaBackup = await _sendWithTransientRetry(
          scope: scope,
          method: method,
          uri: effectiveBackup,
          headers: headers,
          body: body,
          timeout: effectiveBackupTimeout,
        );
      } catch (e) {
        _requireCurrent(scope);
        // 批量刮削遇到备用超时，用当前只读请求探活官方。先占用时间窗口，避免并发超时同时探活。
        if (allowBangumiProbe && e is TimeoutException) {
          final now = _now();
          if ((_nextBangumiProbe?.isAfter(now) ?? false) || !_cooldown.isCoolingDown(primaryUri.host, now)) {
            rethrow;
          }
          _nextBangumiProbe = now.add(const Duration(seconds: 30));
          final probe = await _sendSingle(
            scope: scope,
            method: method,
            uri: primaryUri,
            headers: headers,
            body: body,
            timeout: effectivePrimaryTimeout,
          );
          _requireCurrent(scope);
          if (probe.statusCode >= 200 && probe.statusCode < 300) {
            _cooldown.clearHost(primaryUri.host);
            return probe;
          }
          rethrow;
        }
        // 备用链路偶发单次握手或套接字波动不立即解除主域名冷却，连续多次异常再重新探活主域名。
        if (_isFallbackTriggerError(e)) {
          _cooldown.recordBackupServerError(primaryUri.host);
        }
        rethrow;
      }
      if (scope != _scope) return viaBackup;
      // 备用地址返回重定向时立即解除冷却改回官方重试；
      // 备用偶发单次 5xx 不立刻破坏官方阻断冷却，连续多次 5xx 才解除冷却重新探活。
      if (viaBackup.statusCode >= 300 && viaBackup.statusCode < 400) {
        _cooldown.clearHost(primaryUri.host);
      } else if (viaBackup.statusCode >= 500) {
        if (!_cooldown.recordBackupServerError(primaryUri.host)) {
          return viaBackup;
        }
      } else {
        _cooldown.resetBackupServerError(primaryUri.host);
        return viaBackup;
      }
    }

    final http.Response response;
    try {
      response = await _sendSingle(
        scope: scope,
        method: method,
        uri: primaryUri,
        headers: headers,
        body: body,
        timeout: effectivePrimaryTimeout,
      );
    } catch (e) {
      if (_isFallbackTriggerError(e)) {
        _requireCurrent(scope);
        _cooldown.markBlocked(primaryUri.host, _now());
        return _sendWithTransientRetry(
          scope: scope,
          method: method,
          uri: effectiveBackup,
          headers: headers,
          body: body,
          timeout: effectiveBackupTimeout,
        );
      }
      rethrow;
    }
    // 主链路返回 5xx 时切向备用地址；备用请求在 try 之外，异常直接上抛而不重复回退。
    if (response.statusCode >= 500) {
      _requireCurrent(scope);
      _cooldown.markBlocked(primaryUri.host, _now());
      return _sendWithTransientRetry(
        scope: scope,
        method: method,
        uri: effectiveBackup,
        headers: headers,
        body: body,
        timeout: effectiveBackupTimeout,
      );
    }
    return response;
  }

  /// 对备用或单链路执行受限瞬态传输重试（仅针对握手与连接中断，超时与 429 不重试）。
  Future<http.Response> _sendWithTransientRetry({
    required int scope,
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    required Duration timeout,
    Object? body,
  }) async {
    var attempt = 0;
    while (true) {
      try {
        return await _sendSingle(
          scope: scope,
          method: method,
          uri: uri,
          headers: headers,
          body: body,
          timeout: timeout,
        );
      } catch (error) {
        _requireCurrent(scope);
        if (attempt >= maxTransientTransportRetries || !_isTransientTransportReset(error)) {
          rethrow;
        }
        attempt++;
        if (transientRetryDelay > Duration.zero) {
          await Future<void>.delayed(transientRetryDelay);
        }
      }
    }
  }

  bool _isTransientTransportReset(Object error) {
    if (error is RateLimitedHttpException || error is TimeoutException || error is http.RequestAbortedException) {
      return false;
    }
    return error is HandshakeException ||
        error is TlsException ||
        error is SocketException ||
        error is HttpException ||
        error is http.ClientException;
  }

  Future<http.Response> _sendSingle({
    required int scope,
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    required Duration timeout,
    Object? body,
  }) async {
    _requireCurrent(scope);
    if (_injectedClient == null && Platform.isAndroid && _config.proxyMode == ProxyMode.system) {
      await _warmAndroidSystemProxy(uri, scope);
    }

    final upperMethod = method.toUpperCase();
    final hasBodyVerb = upperMethod == 'POST' || upperMethod == 'PUT' || upperMethod == 'PATCH';
    final finalHeaders = <String, String>{
      'Accept': 'application/json',
      if (hasBodyVerb) 'Content-Type': 'application/json',
      'User-Agent': Platform.isAndroid ? 'Konata/2.0 (Android)' : 'Konata/2.0 (Windows)',
      ...headers,
    };

    Future<http.Response> dispatch() async {
      _requireCurrent(scope);
      final client = _getClient(uri);
      // 每次尝试独立取消，主站超时不能连带中止备用站或同池的其他请求。
      final abort = Completer<void>();
      final request = http.AbortableRequest(upperMethod, uri, abortTrigger: abort.future)..headers.addAll(finalHeaders);
      if (upperMethod != 'GET' && body != null) {
        if (body is String) {
          request.body = body;
        } else if (body is List) {
          request.bodyBytes = body.cast<int>();
        } else if (body is Map) {
          request.bodyFields = body.cast<String, String>();
        } else {
          throw ArgumentError('不支持的请求正文类型');
        }
      }

      // 响应头与正文共用一次超时预算，超时后立即通知传输层释放连接槽位。
      return client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(
            timeout,
            onTimeout: () {
              abort.complete();
              throw TimeoutException('等待网络响应超时', timeout);
            },
          );
    }

    http.Response response;
    try {
      response = await (RequestAttempts.current?.measure(dispatch) ?? dispatch());
    } catch (error) {
      _requireCurrent(scope);
      if (_injectedClient == null &&
          _config.proxyMode != ProxyMode.custom &&
          _isDnsLookupError(error) &&
          _effectiveProxyDirectiveForUri(uri) == 'DIRECT') {
        final resolved = await _resolveHostViaDoh(uri.host, scope);
        if (resolved != null) {
          try {
            response = await (RequestAttempts.current?.measure(dispatch) ?? dispatch());
          } catch (retryError) {
            throw _sanitizeThrownError(retryError);
          }
        } else {
          throw _sanitizeThrownError(error);
        }
      } else {
        throw _sanitizeThrownError(error);
      }
    }

    // 已送达的写入保留成功回执，过时的读取或错误不得触发重试、降级或冷却。
    if (upperMethod == 'GET' || response.statusCode >= 300) {
      _requireCurrent(scope);
    }
    if (response.statusCode == 429) {
      final retrySec = int.tryParse(response.headers['retry-after'] ?? '') ?? 1;
      final bodyText = response.body.length > 512 ? response.body.substring(0, 512) : response.body;
      final relayError = (response.headers['x-konata-relay-error'] ?? '').trim().toLowerCase();
      final contentType = (response.headers['content-type'] ?? '').trim().toLowerCase();
      final isQuota =
          relayError != 'rate_limited' &&
          (bodyText.contains('1027') ||
              bodyText.toLowerCase().contains('quota_exceeded') ||
              (uri.path.contains('/fanart/') && !contentType.contains('application/json')));
      throw RateLimitedHttpException(
        Duration(seconds: retrySec.clamp(1, 30)),
        'HTTP 429',
        response.headers,
        bodyText,
        isQuota,
      );
    }
    return response;
  }

  Object _sanitizeThrownError(Object error) {
    if (error is http.ClientException) {
      final safeMsg = NetworkErrorSanitizer.redactSecrets(error.message);
      final rawUri = error.uri?.toString();
      final safeUri = rawUri == null ? null : Uri.tryParse(NetworkErrorSanitizer.redactSecrets(rawUri));
      // 请求取消是显式生命周期信号，脱敏时保留类型而非转成普通传输异常。
      if (error is http.RequestAbortedException) {
        return http.RequestAbortedException(safeUri);
      }
      return http.ClientException(safeMsg, safeUri);
    }
    return error;
  }

  bool _isDnsLookupError(Object error) {
    final text = error.toString().toLowerCase();
    return text.contains('failed host lookup') || text.contains('no address associated with hostname');
  }

  Uri? _usableBackup(Uri primary, Uri? backup) {
    if (backup == null) return null;
    if (backup.scheme.isEmpty || backup.host.isEmpty) return null;
    if (backup.toString() == primary.toString()) return null;
    return backup;
  }

  bool _isFallbackTriggerError(Object error) {
    if (error is RateLimitedHttpException || error is http.RequestAbortedException) {
      return false;
    }
    return error is TimeoutException ||
        error is SocketException ||
        error is HandshakeException ||
        error is TlsException ||
        error is HttpException ||
        error is http.ClientException;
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

  Future<ConnectivityReport> _probeSimplePair({
    required String primaryBase,
    required String backupBase,
    required String probePath,
    Map<String, String> headers = const <String, String>{},
  }) => _probeEndpointPair(
    primaryUri: Uri.parse('$primaryBase$probePath'),
    backupUri: backupBase.isNotEmpty ? Uri.tryParse('$backupBase$probePath') : null,
    headers: headers,
  );

  /// 兼容旧调用的连通测试入口（等同于 [testTmdbApiConnectivity]）。
  Future<ConnectivityReport> testConnectivity() => testTmdbApiConnectivity();

  Future<ConnectivityReport> _probeEndpointPair({
    required Uri primaryUri,
    required Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    bool checkAuthErrors = false,
  }) async {
    final scope = _scope;
    final safePrimaryAddr = NetworkErrorSanitizer.redactSecrets(primaryUri.toString());
    final usableBackup = _usableBackup(primaryUri, backupUri);
    final sw = Stopwatch()..start();
    try {
      final resp = await _sendSingle(
        scope: scope,
        method: 'GET',
        uri: primaryUri,
        headers: headers,
        timeout: usableBackup == null ? backupTimeout : primaryTimeout,
      );
      sw.stop();
      if (resp.statusCode == 200) {
        _cooldown.clearHost(primaryUri.host);
        return ConnectivityReport(
          reachable: true,
          latencyMs: sw.elapsedMilliseconds,
          usedBackup: false,
          resolvedAddress: safePrimaryAddr,
          statusSummary: '官方直连成功 (${sw.elapsedMilliseconds}ms)',
        );
      }
      if (checkAuthErrors && (resp.statusCode == 401 || resp.statusCode == 403)) {
        _cooldown.clearHost(primaryUri.host);
        return ConnectivityReport(
          reachable: false,
          latencyMs: sw.elapsedMilliseconds,
          resolvedAddress: safePrimaryAddr,
          errorMessage: 'API 密钥无效 (HTTP ${resp.statusCode})',
          statusSummary: '官方地址连通，但 API 密钥无效 (HTTP ${resp.statusCode})',
        );
      }
      if (resp.statusCode < 500) {
        return ConnectivityReport(
          reachable: false,
          latencyMs: sw.elapsedMilliseconds,
          resolvedAddress: safePrimaryAddr,
          errorMessage: 'HTTP ${resp.statusCode}',
          statusSummary: '官方返回 HTTP ${resp.statusCode}',
        );
      }
    } catch (error, stackTrace) {
      // 官方网络错误或超时，继续探测备用地址。
      _logRecoverable('probe_primary_failed', '官方主链路探测失败，尝试备用链路', error, stackTrace);
    } finally {
      sw.stop();
    }

    if (scope != _scope) {
      return ConnectivityReport(
        reachable: false,
        latencyMs: sw.elapsedMilliseconds,
        errorMessage: '网络设置已变更',
        statusSummary: '本次测试已取消',
      );
    }
    if (usableBackup == null) {
      return ConnectivityReport(
        reachable: false,
        latencyMs: sw.elapsedMilliseconds,
        errorMessage: '官方地址无法连接且未配置有效备用地址',
        statusSummary: '官方地址无法连接，且未配置有效备用地址',
      );
    }

    final safeBackupAddr = NetworkErrorSanitizer.redactSecrets(usableBackup.toString());
    final backupSw = Stopwatch()..start();
    try {
      final bResp = await _sendSingle(
        scope: scope,
        method: 'GET',
        uri: usableBackup,
        headers: headers,
        timeout: backupTimeout,
      );
      backupSw.stop();
      if (bResp.statusCode == 200) {
        return ConnectivityReport(
          reachable: true,
          latencyMs: backupSw.elapsedMilliseconds,
          usedBackup: true,
          resolvedAddress: safeBackupAddr,
          statusSummary: '官方不可达，已自动回退备用地址连通 (${backupSw.elapsedMilliseconds}ms)',
        );
      }
      if (checkAuthErrors && (bResp.statusCode == 401 || bResp.statusCode == 403)) {
        return ConnectivityReport(
          reachable: false,
          latencyMs: backupSw.elapsedMilliseconds,
          usedBackup: true,
          resolvedAddress: safeBackupAddr,
          errorMessage: '备用地址返回密钥无效 (HTTP ${bResp.statusCode})',
          statusSummary: '官方不可达，备用地址返回密钥无效 (HTTP ${bResp.statusCode})',
        );
      }
      return ConnectivityReport(
        reachable: false,
        latencyMs: backupSw.elapsedMilliseconds,
        usedBackup: true,
        resolvedAddress: safeBackupAddr,
        errorMessage: 'HTTP ${bResp.statusCode}',
        statusSummary: '官方不可达，备用地址返回 HTTP ${bResp.statusCode}',
      );
    } catch (_) {
      backupSw.stop();
      return ConnectivityReport(
        reachable: false,
        latencyMs: backupSw.elapsedMilliseconds,
        errorMessage: '官方与备用地址均无法连接',
        statusSummary: '官方与备用地址均无法连接（请检查密钥/备用地址或代理）',
      );
    }
  }

  /// 查询并短期缓存移动端系统无线网络 HTTP 代理配置（兼容未开启全局隧道的系统代理）。
  Future<void> _warmAndroidSystemProxy(Uri uri, int scope) async {
    final resolver = _systemProxyResolver;
    if (resolver == null) return;
    if (uri.scheme != 'http' && uri.scheme != 'https') return;
    final key = uri.origin;
    final now = _now();
    final cached = _androidProxyCache[key];
    if (cached != null && now.isBefore(cached.expiresAt)) {
      return;
    }
    try {
      final directive = await resolver(uri);
      if (scope != _scope) return;
      if (directive != null && directive.trim().isNotEmpty) {
        _androidProxyCache[key] = (directive: directive.trim(), expiresAt: now.add(const Duration(seconds: 30)));
      }
    } catch (error, stackTrace) {
      // 单元测试或后台无宿主绑定环境回退至环境变量探测。
      _logRecoverable('android_proxy_warn', '系统代理查询失败，回退环境变量', error, stackTrace);
    }
  }

  String _effectiveProxyDirectiveForUri(Uri uri) {
    switch (_config.proxyMode) {
      case ProxyMode.none:
        return 'DIRECT';
      case ProxyMode.custom:
        final proxy = _customProxy;
        if (proxy == null) throw const HttpException('自定义代理地址无效');
        final host = proxy.host.contains(':') ? '[${proxy.host}]' : proxy.host;
        return 'PROXY $host:${proxy.port}';
      case ProxyMode.system:
        if (Platform.isAndroid) {
          final key = uri.origin;
          final cached = _androidProxyCache[key];
          if (cached != null && _now().isBefore(cached.expiresAt)) {
            return cached.directive;
          }
        }
        return HttpClient.findProxyFromEnvironment(uri);
    }
  }

  InternetAddress? _lookupCachedDohAddress(String host) {
    final key = host.trim().toLowerCase();
    if (key.isEmpty) return null;
    final entry = _dohResolvedCache[key];
    if (entry == null) return null;
    if (!_now().isBefore(entry.expiresAt)) {
      _dohResolvedCache.remove(key);
      return null;
    }
    return entry.address;
  }

  /// 当本地域名解析失败时，通过加密 DoH 接口解析目标域名 IPv4 地址并缓存。
  Future<InternetAddress?> _resolveHostViaDoh(String host, int scope) async {
    final normalized = host.trim().toLowerCase();
    if (normalized.isEmpty || InternetAddress.tryParse(normalized) != null) {
      return null;
    }
    final existing = _lookupCachedDohAddress(normalized);
    if (existing != null) return existing;

    final dohClient = HttpClient()
      ..connectionTimeout = const Duration(milliseconds: 2200)
      ..findProxy = (_) => 'DIRECT';
    try {
      for (final endpoint in _dohJsonEndpoints) {
        _requireCurrent(scope);
        try {
          final queryUri = Uri.parse(
            endpoint,
          ).replace(queryParameters: <String, String>{'name': normalized, 'type': 'A'});
          final req = await dohClient.getUrl(queryUri).timeout(const Duration(milliseconds: 2200));
          req.headers.set('Accept', 'application/dns-json');
          final resp = await req.close().timeout(const Duration(milliseconds: 2200));
          if (resp.statusCode != 200) {
            await resp.drain<void>().timeout(const Duration(milliseconds: 2000));
            continue;
          }
          final payload = await utf8.decoder.bind(resp).join().timeout(const Duration(milliseconds: 2000));
          final decoded = jsonDecode(payload);
          if (decoded is! Map) continue;
          final answers = decoded['Answer'];
          if (answers is! List) continue;
          for (final item in answers) {
            if (item is! Map) continue;
            final data = item['data']?.toString().trim() ?? '';
            final addr = InternetAddress.tryParse(data);
            if (addr != null) {
              if (scope != _scope) return null;
              _dohResolvedCache[normalized] = (address: addr, expiresAt: _now().add(const Duration(minutes: 10)));
              return addr;
            }
          }
        } catch (error, stackTrace) {
          // 单个公共 DoH 节点不可达时继续尝试备选节点。
          _logRecoverable('doh_node_failed', '公共 DoH 节点解析失败', error, stackTrace);
        }
      }
    } finally {
      dohClient.close(force: true);
    }
    return null;
  }

  http.Client _getClient(Uri uri) {
    if (_injectedClient != null) return _injectedClient;
    final manual = _config.proxyMode == ProxyMode.custom;
    final endpoint = manual ? _customProxy : null;
    if (manual && endpoint == null) {
      throw const HttpException('自定义代理地址无效');
    }
    if (uri.scheme == 'https' &&
        _metadataOrigins.contains(uri.origin) &&
        (endpoint == null || endpoint.scheme == 'http' || endpoint.scheme == 'https')) {
      // 仅接管单一无认证的代理地址，保留系统提供的多路线或认证指令。
      final match = endpoint == null ? _plainProxy.firstMatch(_effectiveProxyDirectiveForUri(uri)) : null;
      final proxy = endpoint ?? (match == null ? null : Uri.tryParse('http://${match[1]}'));
      if (proxy != null && proxy.port > 0 && proxy.port <= 65535) {
        final cached = _metadataClients[uri.origin];
        if (cached != null && cached.proxy == proxy) return cached.client;
        cached?.client.close();
        final client = _createClient(origin: uri.origin, proxy: proxy);
        _metadataClients[uri.origin] = (proxy: proxy, client: client);
        return client;
      }
    }
    return _cachedIoClient ??= _createClient(customProxy: endpoint);
  }

  http.Client _createClient({String? origin, Uri? proxy, Uri? customProxy}) {
    final ioClient = HttpClient()
      ..connectionTimeout = backupTimeout
      ..maxConnectionsPerHost = 8
      ..idleTimeout = const Duration(seconds: 10);
    if (customProxy != null) {
      configureCustomProxy(ioClient, customProxy, backupTimeout);
      return IOClient(ioClient);
    }
    // 目标站点由连接工厂建立代理隧道，跨站重定向重新按系统配置选择线路。
    ioClient.findProxy = (url) =>
        origin != null && url.origin == origin ? 'DIRECT' : _effectiveProxyDirectiveForUri(url);
    ioClient.connectionFactory = (Uri url, String? proxyHost, int? proxyPort) {
      if (proxy != null && url.origin == origin) {
        return startMetadataTunnel(url, proxy, backupTimeout);
      }
      if (proxyHost != null && proxyPort != null) {
        if (proxy?.scheme == 'https') {
          return SecureSocket.startConnect(proxyHost, proxyPort);
        }
        return Socket.startConnect(proxyHost, proxyPort);
      }
      final isHttps = url.scheme.toLowerCase() == 'https';
      final defaultPort = isHttps ? 443 : 80;
      final port = url.hasPort ? url.port : defaultPort;
      final dohAddress = _lookupCachedDohAddress(url.host);
      if (dohAddress != null) {
        final socketFuture = Socket.connect(dohAddress, port, timeout: primaryTimeout).then<Socket>((rawSocket) async {
          if (!isHttps) return rawSocket;
          try {
            return await SecureSocket.secure(rawSocket, host: url.host);
          } catch (_) {
            rawSocket.destroy();
            rethrow;
          }
        });
        return Future<ConnectionTask<Socket>>.value(ConnectionTask.fromSocket(socketFuture, () {}));
      }
      if (isHttps) {
        return SecureSocket.startConnect(url.host, port);
      }
      return Socket.startConnect(url.host, port);
    };
    return IOClient(ioClient);
  }

  void _logRecoverable(String code, String message, Object error, StackTrace stackTrace) {
    final logger = _diagnosticLog;
    if (logger != null) {
      logger.logEvent(
        subsystem: DiagnosticSubsystem.network,
        code: code,
        message: message,
        severity: DiagnosticSeverity.debug,
        source: 'engine_sources:konata_http_client',
        error: error,
        stackTrace: stackTrace,
      );
      return;
    }
    developer.log(message, name: 'konata.http_client', error: error, stackTrace: stackTrace);
  }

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
