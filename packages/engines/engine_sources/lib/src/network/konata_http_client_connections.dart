part of 'konata_http_client.dart';

extension _KonataHttpClientConnections on KonataHttpClient {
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
      for (final endpoint in KonataHttpClient._dohJsonEndpoints) {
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
      final match = endpoint == null
          ? KonataHttpClient._plainProxy.firstMatch(_effectiveProxyDirectiveForUri(uri))
          : null;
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
}
