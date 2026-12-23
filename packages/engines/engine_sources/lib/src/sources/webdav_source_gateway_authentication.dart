part of 'webdav_source_gateway.dart';

extension _WebDavSourceGatewayAuthentication on WebDavSourceGateway {
  Future<http.StreamedResponse> _sendSingleWithDigest({
    required String method,
    required Uri uri,
    required bool includeCredentials,
    Map<String, String>? extraHeaders,
    String? body,
    required http.Client activeClient,
    Duration? timeoutOverride,
  }) async {
    final effectiveTimeout = timeoutOverride ?? requestTimeout;
    http.Request build(Map<String, String> headers) {
      final req = http.Request(method, uri)
        ..followRedirects = false
        ..headers.addAll(headers);
      req.headers.putIfAbsent(HttpHeaders.userAgentHeader, () => WebDavGatewayConfig.defaultUserAgent);
      if (body != null && body.isNotEmpty) {
        req.body = body;
      }
      return req;
    }

    Future<http.StreamedResponse> sendWithStaleRetry(Map<String, String> headers) async {
      try {
        return await activeClient.send(build(headers)).timeout(effectiveTimeout);
      } catch (error) {
        // 当池化保活连接被服务端半关闭时，立即换新连接无感重试一次。
        final isStaleSocket = error is SocketException || error is HttpException || error is http.ClientException;
        if (!isStaleSocket) rethrow;
        return activeClient.send(build(headers)).timeout(effectiveTimeout);
      }
    }

    final initialHeaders = includeCredentials
        ? _buildAuthHeaders(method: method, uri: uri, extra: extraHeaders)
        : <String, String>{...?extraHeaders};
    var streamed = await sendWithStaleRetry(initialHeaders);

    if (includeCredentials && streamed.statusCode == 401 && username != null && username!.isNotEmpty) {
      final wwwAuth = streamed.headers['www-authenticate'] ?? streamed.headers['WWW-Authenticate'];
      if (wwwAuth != null && wwwAuth.toLowerCase().contains('digest ')) {
        await WebDavSourceGateway._safeDrainResponse(streamed);
        _lastDigestChallenge = wwwAuth;
        _nonceCount = 0;
        _connectionPool?.rememberDigestChallenge(
          rootUri: _rootUri,
          username: username,
          password: password,
          challenge: wwwAuth,
        );
        final retryHeaders = _buildAuthHeaders(
          method: method,
          uri: uri,
          extra: extraHeaders,
          overrideChallenge: wwwAuth,
        );
        streamed = await sendWithStaleRetry(retryHeaders);
      }
    }
    return streamed;
  }

  Future<http.StreamedResponse> _sendWithDigestRetry(
    http.Request Function(Map<String, String> authHeaders) buildRequest, {
    required String method,
    required Uri uri,
    Map<String, String>? extraHeaders,
    String? body,
    http.Client? client,
    Duration? timeoutOverride,
    void Function(Uri resolvedUri)? onFinalRedirectUri,
  }) async {
    if (_closed) throw StateError('WebDAV 网关已关闭');
    final activeClient = client ?? _client;
    var currentUri = uri;
    var currentMethod = method;
    var allowCredentials = WebDavSourceGateway._isSameOrigin(_rootUri, currentUri);

    for (var hop = 0; hop <= WebDavGatewayConfig.maxRedirects; hop++) {
      if (_closed) throw StateError('WebDAV 网关已关闭');
      final initialBody = body ?? (hop == 0 ? buildRequest(const <String, String>{}).body : null);
      final streamed = await _sendSingleWithDigest(
        method: currentMethod,
        uri: currentUri,
        includeCredentials: allowCredentials,
        extraHeaders: extraHeaders,
        body: (initialBody != null && initialBody.isNotEmpty) ? initialBody : null,
        activeClient: activeClient,
        timeoutOverride: timeoutOverride,
      );

      if (_closed) {
        await streamed.stream.listen(null).cancel();
        throw StateError('WebDAV 网关已关闭');
      }
      if (!WebDavSourceGateway._isRedirectStatus(streamed.statusCode)) {
        if (hop > 0 && (streamed.statusCode == HttpStatus.ok || streamed.statusCode == HttpStatus.partialContent)) {
          onFinalRedirectUri?.call(currentUri);
        }
        return streamed;
      }

      final location = streamed.headers[HttpHeaders.locationHeader] ?? streamed.headers['Location'];
      if (location == null || location.trim().isEmpty) {
        return streamed;
      }

      await WebDavSourceGateway._safeDrainResponse(streamed);
      final nextUri = currentUri.resolve(location.trim());
      // 严格 30x 跨源凭据隔离：一旦跳转至不同协议、主机或端口，立即剥离认证头。
      if (!WebDavSourceGateway._isSameOrigin(_rootUri, nextUri)) {
        allowCredentials = false;
      }
      if (streamed.statusCode == HttpStatus.seeOther) {
        currentMethod = 'GET';
      }
      currentUri = nextUri;
    }

    throw HttpException('WebDAV 重定向次数过多', uri: currentUri);
  }
}
