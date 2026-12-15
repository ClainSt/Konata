import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:konata_contracts/konata_contracts.dart';

import 'bangumi_sync_models.dart';

/// Bangumi 官方 API 直连客户端。
///
/// 安全约束：所有请求固定直连官方地址 `https://api.bgm.tv`，绝不使用第三方中转站，
/// 并在异常与日志输出前自动剥离 Bearer PAT 凭据。
final class BangumiSyncClient {
  /// 创建 Bangumi 官方直连客户端。
  ///
  /// 生产环境通过 [httpClientPort] 复用统一连接池与代理设置；单元测试可注入 [httpClient]。
  BangumiSyncClient({
    KonataHttpClientPort? httpClientPort,
    http.Client? httpClient,
    this._diagnosticLog,
    this._userAgent = defaultUserAgent,
  }) : _httpClientPort = httpClientPort,
       _rawHttpClient =
           httpClient ?? (httpClientPort == null ? http.Client() : null),
       _ownsRawClient = httpClientPort == null && httpClient == null;

  /// Bangumi 官方 API 根地址。
  static const String officialApiBase =
      KonataNetworkConfig.defaultBangumiApiBase;

  /// 默认请求标识头。
  static const String defaultUserAgent =
      'Konata/3.0 (https://github.com/clainst/Konata)';

  final KonataHttpClientPort? _httpClientPort;
  final http.Client? _rawHttpClient;
  final bool _ownsRawClient;
  final DiagnosticLogPort? _diagnosticLog;
  final String _userAgent;
  static int _requestId = 0;

  /// 验证 PAT 有效性并获取当前登录 Bangumi 账号信息（`GET /v0/me`）。
  Future<BangumiUserProfile> verifyToken(
    String token, {
    Duration? timeout,
  }) async {
    final trimmed = token.trim();
    if (trimmed.isEmpty) {
      throw const BangumiAuthException(
        statusCode: 401,
        message: 'Bangumi PAT 不能为空',
      );
    }

    final response = await _sendJson(
      method: 'GET',
      path: '/v0/me',
      token: trimmed,
      requestTimeout: timeout,
    );
    final payload = _decodeJsonMap(response.bodyText, tokenToRedact: trimmed);
    final id = _asInt(payload['id']);
    final username = (payload['username'] ?? '').toString().trim();
    final nickname = (payload['nickname'] ?? '').toString().trim();
    if (id == null || (username.isEmpty && nickname.isEmpty)) {
      throw const BangumiApiException(
        message: 'Bangumi 用户信息响应格式无效',
        retryable: false,
      );
    }

    String? avatarUrl;
    final avatar = payload['avatar'];
    if (avatar is Map) {
      avatarUrl = (avatar['large'] ?? avatar['medium'] ?? avatar['small'])
          ?.toString()
          .trim();
      if (avatarUrl != null && avatarUrl.isEmpty) {
        avatarUrl = null;
      }
    }

    return BangumiUserProfile(
      id: id,
      username: username,
      nickname: nickname.isEmpty ? username : nickname,
      avatarUrl: avatarUrl,
    );
  }

  /// 首页确定总量，后续最多三页并行。只有分页完整且没有重复、缺行、总数漂移时，
  /// 才用空值表示已确认未收藏。缺键表示未知，调用方必须逐部核对。
  Future<Map<int, BangumiCollectionType?>> fetchCollectionIndex({
    required String token,
    required String username,
    required Set<int> subjects,
    void Function(int loaded, int total)? onProgress,
  }) async {
    final index = <int, BangumiCollectionType?>{};
    if (subjects.isEmpty || _userPath(username) == '-') return index;
    const limit = 50;
    final seen = <int>{};
    int? total;
    final budget = subjects.length.clamp(8, 80) * limit;
    Future<Map<String, Object?>?> readPage(int offset) async {
      try {
        final response = await _sendJson(
          method: 'GET',
          path: '/v0/users/${_userPath(username)}/collections',
          token: token,
          queryParameters: {
            'subject_type': '2',
            'limit': '$limit',
            'offset': '$offset',
          },
        );
        return _decodeJsonMap(response.bodyText, tokenToRedact: token);
      } on BangumiApiException {
        return null;
      }
    }

    var offset = 0;
    while (offset < budget && index.length < subjects.length) {
      final offsets = [
        for (
          var i = offset;
          i < offset + limit * 3 && i < budget && i < (total ?? 1);
          i += limit
        )
          i,
      ];
      if (offsets.isEmpty) break;
      final pages = await Future.wait(offsets.map(readPage));
      for (final page in pages) {
        if (page == null) return index;
        final count = _asInt(page['total']);
        final data = page['data'];
        if (count == null ||
            count < 0 ||
            data is! List ||
            (total != null && count != total) ||
            (page.containsKey('offset') && _asInt(page['offset']) != offset) ||
            data.length != (count - offset).clamp(0, limit)) {
          return index;
        }
        total = count;
        for (final row in data) {
          if (row is! Map) return index;
          final id = _asInt(row['subject_id']);
          final type = BangumiCollectionType.fromApiValue(_asInt(row['type']));
          if (id == null ||
              id <= 0 ||
              type == null ||
              !seen.add(id) ||
              (row.containsKey('subject_type') &&
                  _asInt(row['subject_type']) != 2)) {
            return index;
          }
          if (subjects.contains(id)) index[id] = type;
        }
        offset += data.length;
        onProgress?.call(offset, count);
        if (offset == count) {
          for (final id in subjects) {
            index.putIfAbsent(id, () => null);
          }
          return index;
        }
      }
    }
    return index;
  }

  static String _userPath(String? username) =>
      username != null && RegExp(r'^[A-Za-z0-9_]+$').hasMatch(username)
      ? username
      : '-';

  /// 查询当前用户对指定条目的收藏状态；未收藏时返回 `null`。
  Future<BangumiCollectionType?> fetchUserSubjectCollection({
    required String token,
    required int subjectId,
    String? username,
  }) async {
    final response = await _sendJson(
      method: 'GET',
      path: '/v0/users/${_userPath(username)}/collections/$subjectId',
      token: token,
      allowNotFound: true,
    );
    if (response.statusCode == 404) {
      return null;
    }
    final payload = _decodeJsonMap(response.bodyText, tokenToRedact: token);
    final collection = BangumiCollectionType.fromApiValue(
      _asInt(payload['type']),
    );
    if (collection == null ||
        (payload.containsKey('subject_id') &&
            _asInt(payload['subject_id']) != subjectId)) {
      throw const BangumiApiException(message: 'Bangumi 收藏信息缺失或与条目不符，已停止同步');
    }
    return collection;
  }

  /// 创建或更新当前用户对指定条目的收藏状态。
  Future<void> upsertUserSubjectCollection({
    required String token,
    required int subjectId,
    required BangumiCollectionType type,
  }) async {
    await _sendJson(
      method: 'POST',
      path: '/v0/users/-/collections/$subjectId',
      token: token,
      jsonBody: <String, Object?>{'type': type.apiValue},
    );
  }

  /// 拉取指定条目下的分集列表与用户当前观看进度。
  Future<List<BangumiRemoteEpisodeProgress>> fetchSubjectEpisodes({
    required String token,
    required int subjectId,
    int? type,
    int pageSize = 100,
  }) async {
    if (pageSize <= 0) throw RangeError.value(pageSize, 'pageSize');
    final results = <BangumiRemoteEpisodeProgress>[];
    final seen = <int>{};
    var offset = 0;
    int? expected;
    const maxPages = 30;
    const incomplete = BangumiApiException(
      message: 'Bangumi 分集列表不完整或已变更，请稍后重试',
    );

    for (var page = 0; page < maxPages; page++) {
      final queryParams = <String, String>{
        'limit': '$pageSize',
        'offset': '$offset',
        if (type != null) 'episode_type': '$type',
      };
      final response = await _sendJson(
        method: 'GET',
        path: '/v0/users/-/collections/$subjectId/episodes',
        queryParameters: queryParams,
        token: token,
      );
      final payload = _decodeJsonMap(response.bodyText, tokenToRedact: token);
      final data = payload['data'];
      final total = _asInt(payload['total']);
      if (data is! List ||
          (payload.containsKey('offset') &&
              _asInt(payload['offset']) != offset) ||
          (payload.containsKey('total') && (total == null || total < 0)) ||
          (expected != null && expected != total) ||
          (total != null && offset + data.length > total)) {
        throw incomplete;
      }
      expected ??= total;
      for (final item in data) {
        if (item is! Map) throw incomplete;
        final nested = item['episode'];
        if (item.containsKey('episode') && nested is! Map) throw incomplete;
        final epMap = nested is Map ? nested : item;
        final epId = _asInt(epMap['id']);
        if (epId == null ||
            epId <= 0 ||
            !seen.add(epId) ||
            (epMap.containsKey('subject_id') &&
                _asInt(epMap['subject_id']) != subjectId)) {
          throw incomplete;
        }
        // 嵌套响应中的外层类型是观看状态，内层类型是正片或特典，二者不能互换。
        final statusInt = _asInt(
          nested is Map
              ? item['type'] ?? epMap['status']
              : item['status'] ?? item['type'],
        );
        final category = nested is Map || item.containsKey('status')
            ? _asInt(epMap['type'])
            : null;
        final status = BangumiEpisodeWatchStatus.fromApiValue(statusInt);
        if (statusInt != status.apiValue) {
          throw const BangumiApiException(message: 'Bangumi 分集观看状态无效，已停止同步');
        }
        final sort = _asDouble(epMap['sort']);
        final ep = _asDouble(epMap['ep']);
        if ((epMap['sort'] != null && (sort == null || !sort.isFinite)) ||
            (epMap['ep'] != null && (ep == null || !ep.isFinite))) {
          throw incomplete;
        }
        results.add(
          BangumiRemoteEpisodeProgress(
            episodeId: epId,
            type: category ?? type ?? 0,
            sort: sort ?? 0,
            ep: ep ?? sort ?? 0,
            status: status,
            name: (epMap['name_cn'] ?? epMap['name'] ?? '').toString().trim(),
          ),
        );
      }

      // 服务端可能缩小单页数量。总数已知时短页不能代表全部正片已取完。
      offset += data.length;
      if (expected != null) {
        if (offset == expected) return results;
        if (data.isEmpty) throw incomplete;
      } else if (data.length < pageSize) {
        return results;
      }
    }
    throw incomplete;
  }

  /// 更新单个 Bangumi 剧集的观看状态（`PUT /v0/users/-/collections/-/episodes/{episode_id}`）。
  Future<void> setEpisodeStatus({
    required String token,
    required int episodeId,
    required BangumiEpisodeWatchStatus status,
  }) async {
    await _sendJson(
      method: 'PUT',
      path: '/v0/users/-/collections/-/episodes/$episodeId',
      token: token,
      jsonBody: <String, Object?>{'type': status.apiValue},
    );
  }

  /// 批量更新指定条目下多个 Bangumi 剧集的观看状态（`PATCH /v0/users/-/collections/{subject_id}/episodes`）。
  Future<void> patchSubjectEpisodes({
    required String token,
    required int subjectId,
    required List<int> episodeIds,
    required BangumiEpisodeWatchStatus status,
  }) async {
    if (episodeIds.isEmpty) {
      return;
    }
    await _sendJson(
      method: 'PATCH',
      path: '/v0/users/-/collections/$subjectId/episodes',
      token: token,
      jsonBody: <String, Object?>{
        'episode_id': episodeIds,
        'type': status.apiValue,
      },
    );
  }

  /// 释放测试注入的内部连接客户端资源。
  void close() {
    if (_ownsRawClient) {
      _rawHttpClient?.close();
    }
  }

  Future<_BangumiHttpResult> _sendJson({
    required String method,
    required String path,
    required String token,
    Map<String, String>? queryParameters,
    Map<String, Object?>? jsonBody,
    bool allowNotFound = false,
    Duration? requestTimeout,
  }) async {
    final trimmedToken = token.trim();
    if (trimmedToken.isEmpty) {
      throw const BangumiAuthException(
        statusCode: 401,
        message: 'Bangumi PAT 为空，请重新绑定',
      );
    }

    final base = Uri.parse(officialApiBase);
    final uri = Uri(
      scheme: base.scheme,
      host: base.host,
      port: base.hasPort ? base.port : null,
      path: path,
      queryParameters: queryParameters,
    );

    final encodedBody = jsonBody == null ? null : jsonEncode(jsonBody);
    final headers = <String, String>{
      'Authorization': 'Bearer $trimmedToken',
      'User-Agent': _userAgent,
      'Accept': 'application/json',
      if (encodedBody != null)
        'Content-Type': 'application/json; charset=utf-8',
    };

    try {
      Future<_BangumiHttpResult> send() => _performRequest(
        method: method,
        uri: uri,
        headers: headers,
        encodedBody: encodedBody,
        requestTimeout: requestTimeout,
      );
      // 只重试超时的收藏读取，验证有独立预算，写操作超时不能判断服务端是否已提交。
      final canRetry =
          method == 'GET' &&
          path.contains('/collections') &&
          requestTimeout == null;
      late final _BangumiHttpResult result;
      try {
        try {
          result = requestTimeout == null
              ? await send()
              : await send().timeout(requestTimeout);
        } on TimeoutException {
          if (!canRetry) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 450));
          result = await send();
        }
      } on TimeoutException {
        final operation = method != 'GET'
            ? '提交进度'
            : path.endsWith('/episodes')
            ? '读取分集'
            : path.contains('/collections')
            ? '读取收藏'
            : '验证账号';
        throw BangumiApiException(
          message: canRetry
              ? '$operation超时，自动重试一次后仍未响应。'
              : '$operation超时，请稍后核对状态。',
        );
      }

      if (result.statusCode == 401 || result.statusCode == 403) {
        final msg = result.statusCode == 401
            ? 'Bangumi PAT 无效或已过期（401），请重新绑定'
            : 'Bangumi PAT 权限不足（403），请检查访问权限后重新绑定';
        _logError(
          code: 'BGM_AUTH_FAILED',
          message: msg,
          tokenToRedact: trimmedToken,
          context: <String, Object?>{
            'statusCode': result.statusCode,
            'path': path,
          },
        );
        throw BangumiAuthException(statusCode: result.statusCode, message: msg);
      }

      if (allowNotFound && result.statusCode == 404) {
        return result;
      }

      if (result.statusCode < 200 || result.statusCode >= 300) {
        final detail = _extractServerMessage(
          result.bodyText,
          tokenToRedact: trimmedToken,
        );
        final retryable =
            result.statusCode == 429 ||
            result.statusCode >= 500 ||
            result.statusCode == 408;
        final msg = detail.isEmpty
            ? 'Bangumi 接口返回状态码 ${result.statusCode}'
            : 'Bangumi 接口失败（${result.statusCode}）：$detail';
        _logError(
          code: 'BGM_HTTP_ERROR',
          message: msg,
          tokenToRedact: trimmedToken,
          context: <String, Object?>{
            'statusCode': result.statusCode,
            'retryable': retryable,
            'path': path,
          },
        );
        throw BangumiApiException(
          statusCode: result.statusCode,
          message: msg,
          retryable: retryable,
        );
      }

      return result;
    } on BangumiAuthException {
      rethrow;
    } on BangumiApiException {
      rethrow;
    } catch (error, stackTrace) {
      final redacted = _sanitize(error.toString(), tokenToRedact: trimmedToken);
      _logError(
        code: 'BGM_TRANSPORT_ERROR',
        message: 'Bangumi 请求网络异常：$redacted',
        error: error,
        stackTrace: stackTrace,
        tokenToRedact: trimmedToken,
        context: <String, Object?>{'path': path},
      );
      throw BangumiApiException(
        message: 'Bangumi 网络连接失败：$redacted',
        retryable: true,
      );
    }
  }

  Future<_BangumiHttpResult> _performRequest({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    required String? encodedBody,
    Duration? requestTimeout,
  }) async {
    final rawClient = _rawHttpClient;
    if (rawClient != null) {
      final req = http.Request(method, uri)..headers.addAll(headers);
      if (encodedBody != null) {
        req.bodyBytes = utf8.encode(encodedBody);
      }
      final streamed = await rawClient
          .send(req)
          .timeout(requestTimeout ?? const Duration(seconds: 15));
      final bytes = await streamed.stream.toBytes().timeout(
        requestTimeout ?? const Duration(seconds: 15),
      );
      return _BangumiHttpResult(
        statusCode: streamed.statusCode,
        bodyText: utf8.decode(bytes, allowMalformed: true),
      );
    }

    final port = _httpClientPort!;
    final KonataHttpResponse res;
    if (method == 'GET') {
      // 严禁传入备用域名，确保追番凭据仅送往 Bangumi 官方服务。
      res = await port.getWithFallback(
        uri,
        backupUri: null,
        headers: headers,
        // 收藏读取进入独立后台队列，共享限流退避，不占满前台验证通道。
        priority: uri.path == '/v0/me'
            ? RequestPriority.interactive
            : RequestPriority.background,
        dedupeKey: 'tracker-read-${_requestId++}',
        bucketKey: 'bangumi_tracker',
        retryOnRateLimit: requestTimeout == null,
        timeoutOverride: requestTimeout ?? const Duration(seconds: 15),
      );
    } else {
      res = await port.sendWithFallback(
        method: method,
        primaryUri: uri,
        backupUri: null,
        headers: headers,
        body: encodedBody == null
            ? null
            : Uint8List.fromList(utf8.encode(encodedBody)),
        priority: RequestPriority.interactive,
        bucketKey: 'bangumi_tracker',
        timeoutOverride: const Duration(seconds: 15),
      );
    }
    return _BangumiHttpResult(
      statusCode: res.statusCode,
      bodyText: utf8.decode(res.bodyBytes, allowMalformed: true),
    );
  }

  Map<String, Object?> _decodeJsonMap(
    String rawBody, {
    required String tokenToRedact,
  }) {
    if (rawBody.trim().isEmpty) {
      return const <String, Object?>{};
    }
    try {
      final decoded = jsonDecode(rawBody);
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
      return const <String, Object?>{};
    } catch (error) {
      final safe = _sanitize(error.toString(), tokenToRedact: tokenToRedact);
      throw BangumiApiException(
        message: 'Bangumi 返回体解析失败：$safe',
        retryable: false,
      );
    }
  }

  String _extractServerMessage(
    String bodyText, {
    required String tokenToRedact,
  }) {
    if (bodyText.trim().isEmpty) {
      return '';
    }
    try {
      final decoded = jsonDecode(bodyText);
      if (decoded is Map) {
        final msg =
            (decoded['description'] ??
                    decoded['message'] ??
                    decoded['title'] ??
                    '')
                .toString()
                .trim();
        return _sanitize(msg, tokenToRedact: tokenToRedact);
      }
    } catch (_) {
      // 忽略非 JSON 错误正文解析失败，回退纯文本脱敏。
    }
    final snippet = bodyText.trim();
    final clipped = snippet.length > 120 ? snippet.substring(0, 120) : snippet;
    return _sanitize(clipped, tokenToRedact: tokenToRedact);
  }

  String _sanitize(String raw, {required String tokenToRedact}) {
    var result = raw;
    if (tokenToRedact.isNotEmpty) {
      result = result.replaceAll(tokenToRedact, '[REDACTED]');
    }
    result = NetworkErrorSanitizer.redactSecrets(result);
    return DiagnosticTextSanitizer.redactSecrets(result);
  }

  void _logError({
    required String code,
    required String message,
    required String tokenToRedact,
    Object? error,
    StackTrace? stackTrace,
    Map<String, Object?> context = const <String, Object?>{},
  }) {
    final log = _diagnosticLog;
    if (log == null) {
      return;
    }
    final safeMsg = _sanitize(message, tokenToRedact: tokenToRedact);
    final safeErr = error == null
        ? safeMsg
        : _sanitize(error.toString(), tokenToRedact: tokenToRedact);
    log.logError(
      subsystem: DiagnosticSubsystem.tracker,
      code: code,
      message: safeMsg,
      error: safeErr,
      stackTrace: stackTrace,
      severity: DiagnosticSeverity.warn,
      source: 'BangumiSyncClient',
      context: context,
    );
  }

  static int? _asInt(Object? raw) {
    if (raw is int) {
      return raw;
    }
    if (raw is num) {
      return raw.isFinite && raw == raw.truncate() ? raw.toInt() : null;
    }
    return int.tryParse(raw?.toString() ?? '');
  }

  static double? _asDouble(Object? raw) {
    if (raw is double) {
      return raw;
    }
    if (raw is num) {
      return raw.toDouble();
    }
    return double.tryParse(raw?.toString() ?? '');
  }
}

final class _BangumiHttpResult {
  const _BangumiHttpResult({required this.statusCode, required this.bodyText});

  final int statusCode;
  final String bodyText;
}
