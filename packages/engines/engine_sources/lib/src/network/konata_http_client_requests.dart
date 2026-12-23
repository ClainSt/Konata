part of 'konata_http_client.dart';

extension _KonataHttpClientRequests on KonataHttpClient {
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
}
