part of 'webdav_sync_transport.dart';

extension _WebDavSyncTransportHttp on WebDavSyncTransport {
  Future<http.Response> _sendWithAuth({
    required WebDavSyncConfig config,
    required String method,
    required Uri uri,
    Map<String, String> headers = const <String, String>{},
    List<int>? body,
  }) async {
    final pool = _effectivePool;
    final rootUri = WebDavSyncTransport._requireBaseUri(config);
    final username = config.username.trim();
    final password = config.password;
    final ownsClient = _clientFactory != null;
    final client = ownsClient
        ? _clientFactory(config)
        : pool.acquireClient(rootUri: rootUri, username: username, password: password);

    try {
      final authenticated = username.isNotEmpty || password.isNotEmpty;
      var challenge = authenticated
          ? pool.readDigestChallenge(rootUri: rootUri, username: username, password: password)
          : null;
      var current = uri;
      for (var hop = 0; ; hop++) {
        // 目录规范化会改变请求路径，必须按本跳实际地址生成 Digest。
        String? digest(String? value) => WebDavDigestAuth.buildAuthorizationHeader(
          wwwAuthenticateHeader: value,
          method: method,
          uri: current,
          username: username,
          password: password,
        );
        Future<http.Response> send(String? auth) => _executeSingleRequest(
          client: client,
          method: method,
          uri: current,
          headers: headers,
          authHeader: auth,
          body: body,
        );

        var response = await send(
          authenticated ? digest(challenge) ?? WebDavSyncTransport._buildBasicAuthHeader(username, password) : null,
        );
        if (response.statusCode == 401 && authenticated) {
          final incoming = WebDavSyncTransport._readCaseInsensitiveHeader(response.headers, 'www-authenticate');
          final retry = digest(incoming);
          if (incoming != null && retry != null) {
            challenge = incoming;
            pool.rememberDigestChallenge(rootUri: rootUri, username: username, password: password, challenge: incoming);
            response = await send(retry);
          }
        }

        // HEAD 只补查原文件的强标记，任何跳转都不能给原正文提供版本凭证。
        if (method == 'HEAD' || !WebDavSyncTransport._isRedirect(response.statusCode)) return response;
        final location = WebDavSyncTransport._readCaseInsensitiveHeader(response.headers, 'location')?.trim();
        if (location == null || location.isEmpty) return response;
        if (hop >= WebDavGatewayConfig.maxRedirects) throw WebDavSyncException('WebDAV 重定向次数过多（$method）');
        current = WebDavSyncTransport._resolveRedirect(current, method, location, response.statusCode);
      }
    } on WebDavSyncException {
      rethrow;
    } catch (error) {
      throw WebDavSyncException(NetworkErrorSanitizer.toUserMessage(error, prefix: 'WebDAV 请求失败'));
    } finally {
      if (ownsClient) {
        client.close();
      }
    }
  }

  Future<http.Response> _executeSingleRequest({
    required http.Client client,
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    required String? authHeader,
    required List<int>? body,
  }) async {
    final req = http.Request(method, uri)
      ..followRedirects = false
      ..headers[HttpHeaders.acceptEncodingHeader] = 'identity'
      ..headers[HttpHeaders.cacheControlHeader] = 'no-cache, no-transform'
      ..headers[HttpHeaders.userAgentHeader] = WebDavGatewayConfig.defaultUserAgent;
    req.headers.addAll(headers);
    if (authHeader != null && authHeader.isNotEmpty) {
      req.headers[HttpHeaders.authorizationHeader] = authHeader;
    }
    if (body != null) {
      req.bodyBytes = body;
    }

    final streamed = await client.send(req).timeout(_requestTimeout);
    final isShard = method == 'GET' && uri.path.endsWith('.json.gz');
    return _readBoundedResponse(
      streamed,
      isShard ? WebDavSyncTransport.maxShardBytes : WebDavSyncTransport.maxManifestBytes,
      isShard ? '同步分片超过 32 MiB 安全上限' : '同步响应超过 4 MiB 安全上限',
    );
  }

  /// 限制声明长度、实际累计长度和整个正文接收时间。
  Future<http.Response> _readBoundedResponse(http.StreamedResponse streamed, int limit, String message) async {
    if ((streamed.contentLength ?? 0) > limit) {
      await streamed.stream.listen((_) {}).cancel();
      throw WebDavSyncException(message);
    }
    final bytes = BytesBuilder(copy: false);
    final result = Completer<Uint8List>();
    late final StreamSubscription<List<int>> subscription;
    void reject(Object error, [StackTrace? stack]) {
      if (result.isCompleted) {
        return;
      }
      result.completeError(error, stack);
      // 已确定失败，不让连接取消过程阻塞错误返回。
      unawaited(subscription.cancel().catchError((Object _) {}));
    }

    final timer = Timer(_requestTimeout, () => reject(const WebDavSyncException('WebDAV 响应读取超时')));
    try {
      subscription = streamed.stream.listen(
        (chunk) {
          if (result.isCompleted) {
            return;
          }
          if (chunk.length > limit - bytes.length) {
            reject(WebDavSyncException(message));
            return;
          }
          bytes.add(chunk);
        },
        onError: (Object error, StackTrace stack) => reject(error, stack),
        onDone: () {
          if (!result.isCompleted) {
            result.complete(bytes.takeBytes());
          }
        },
        cancelOnError: true,
      );
      return http.Response.bytes(
        await result.future,
        streamed.statusCode,
        headers: streamed.headers,
        request: streamed.request,
        isRedirect: streamed.isRedirect,
        persistentConnection: streamed.persistentConnection,
        reasonPhrase: streamed.reasonPhrase,
      );
    } finally {
      timer.cancel();
    }
  }
}
