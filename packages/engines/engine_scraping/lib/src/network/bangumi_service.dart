import 'dart:convert';

import 'package:konata_contracts/konata_contracts.dart';

import '../models/bangumi_music_track.dart';
import '../pipeline/scrape_performance.dart';
import '../scraping/bangumi_models.dart';
import '../scraping/search_query_sanitizer.dart';
import 'metadata_response.dart';

// 进行中的查询接受并发复用，已完成的后台结果按有效期复用。
final class _BangumiMemoEntry {
  late final Future<Object?> result;
  DateTime? expiresAt;
}

// 搜索摘要和关联列表的复用间隔不同。按键数和条目总数双重限额，避免长列表挤占整轮内存。
final class _ScanLists {
  _ScanLists(this.maxKeys, this.maxRows);

  final int maxKeys;
  final int maxRows;
  final pending = <String, _BangumiMemoEntry>{};
  final _values = <String, List<Object?>>{};
  int _rows = 0;

  List<Object?>? read(String key) {
    final value = _values.remove(key);
    if (value != null) _values[key] = value;
    return value;
  }

  void store(String key, List<Object?> value) {
    if (value.length > maxRows) return;
    _rows -= _values.remove(key)?.length ?? 0;
    while (_values.length >= maxKeys || _rows + value.length > maxRows) {
      _rows -= _values.remove(_values.keys.first)!.length;
    }
    _values[key] = value;
    _rows += value.length;
  }
}

/// Bangumi 官方在线 API 服务（官方地址优先 + 社区镜像自动回退；严格只拉取条目/单集/关联元数据，不请求角色与声优接口）。
class BangumiService {
  /// 创建 Bangumi 在线服务实例。
  BangumiService({required KonataHttpClientPort httpClient, DateTime Function()? nowProvider})
    : _http = httpClient,
      _now = nowProvider ?? DateTime.now;
  final DateTime Function() _now;
  static const _emptyLifetime = Duration(minutes: 1);
  static const _positiveLifetime = Duration(minutes: 30);

  static const Map<String, String> _bgmHeaders = {
    'User-Agent': 'ClainSt/Konata (+https://github.com/ClainSt/Konata)',
    'Accept': 'application/json',
  };
  static const int _maxMemoEntries = 240;
  static const String _bangumiBucketKey = 'bangumi';

  // 批量扫描仅收紧备用线路的等待时间，单线路和手动操作保留原有容错时间。
  Duration? _scanTimeout(RequestPriority priority, Uri primary, Uri? backup) =>
      priority == RequestPriority.background &&
          ScrapeMeter.current != null &&
          backup != null &&
          backup.scheme.isNotEmpty &&
          backup.host.isNotEmpty &&
          backup.host != primary.host
      ? const Duration(seconds: 6)
      : null;

  final KonataHttpClientPort _http;

  final _scanSearches = Expando<_ScanLists>();
  final _scanRelations = Expando<_ScanLists>();

  _ScanLists? _listsFor(ScrapeMeter? scan, String key) {
    if (scan == null) return null;
    if (key.startsWith('search:')) return _scanSearches[scan] ??= _ScanLists(512, 2400);
    if (key.startsWith('related:')) return _scanRelations[scan] ??= _ScanLists(1536, 16384);
    return null;
  }

  final _sharedMemo = <String, _BangumiMemoEntry>{};
  final _scopedMemos = Expando<Map<String, _BangumiMemoEntry>>();

  // 按扫描会话隔离，保留同轮请求合并，下一轮重新查询已恢复的线路和更新的分集。
  Map<String, _BangumiMemoEntry> get _memo {
    final scope = ScrapeRequestScope.current;
    if (scope == null) return _sharedMemo;
    return _scopedMemos[scope] ??= <String, _BangumiMemoEntry>{};
  }

  (Uri, Uri?) _endpoints(String subPath, [Map<String, String>? query]) {
    final primaryBase = Uri.parse('${TmdbNetworkConfig.defaultBangumiApiBase}$subPath');
    final primary = query == null ? primaryBase : primaryBase.replace(queryParameters: query);

    final backupRaw = _http.config.normalizedBangumiBackupApiBase;
    Uri? backup;
    if (backupRaw.isNotEmpty) {
      final parsed = Uri.tryParse('$backupRaw$subPath');
      if (parsed != null) {
        backup = query == null ? parsed : parsed.replace(queryParameters: query);
      }
    }
    return (primary, backup);
  }

  /// 按关键词搜索 Bangumi 动画条目（`type: [2]`；发送前自动净化连字符消除 `-word` 排除陷阱）。
  Future<List<BangumiSubjectCandidate>> searchSubjects(
    String keyword, {
    RequestPriority priority = RequestPriority.background,
  }) async {
    final sanitized = SearchQuerySanitizer.sanitize(keyword);
    final trimmed = sanitized.isNotEmpty ? sanitized : keyword.trim();
    if (trimmed.isEmpty) return const [];

    final key = 'search:${trimmed.toLowerCase()}';
    final rawList = await _memoized(key, priority, () async {
      final (primaryUri, backupUri) = _endpoints('/search/subjects');
      final response = await _http.postWithFallback(
        primaryUri,
        backupUri: backupUri,
        headers: _bgmHeaders,
        body: jsonEncode({
          'keyword': trimmed,
          'filter': {
            'type': [2],
          },
        }),
        priority: priority,
        dedupeKey: 'bgm:$key',
        bucketKey: _bangumiBucketKey,
        timeoutOverride: _scanTimeout(priority, primaryUri, backupUri),
      );
      if (response.statusCode == 404) return const <BangumiSubjectCandidate>[];
      const operation = 'Bangumi 搜索';
      final body = readMetadataJson<Map<String, Object?>>(response, operation);
      final rows = metadataRows(body['data'], operation);
      return [for (final row in rows.take(10)) _readSubject(row, operation)];
    });

    return List.of(rawList as List<BangumiSubjectCandidate>);
  }

  /// 多级渐进回退搜索 Bangumi（净化原词 -> 剥离第X部分/季后缀 -> 核心主词/副标题），按 `id` 去重合并。
  Future<List<BangumiSubjectCandidate>> searchSubjectsProgressive(
    String rawQuery, {
    RequestPriority priority = RequestPriority.interactive,
  }) async {
    final tiers = SearchQuerySanitizer.buildBangumiFallbackQueries(rawQuery);
    if (tiers.isEmpty) return const [];

    final merged = <int, BangumiSubjectCandidate>{};
    void collect(List<BangumiSubjectCandidate> hits) {
      for (final item in hits) {
        if (item.id > 0) merged.putIfAbsent(item.id, () => item);
      }
    }

    final firstHits = await searchSubjects(tiers.first, priority: priority);
    collect(firstHits);

    if (tiers.length >= 2) {
      final baseClean = SearchQuerySanitizer.sanitize(tiers[1]).toLowerCase();
      final hasExactBase = merged.values.any((item) {
        final cn = SearchQuerySanitizer.sanitize(item.nameCn).toLowerCase();
        final orig = SearchQuerySanitizer.sanitize(item.name).toLowerCase();
        return cn == baseClean || orig == baseClean;
      });
      if (merged.isEmpty || merged.length < 3 || !hasExactBase) {
        final secondHits = await searchSubjects(tiers[1], priority: priority);
        collect(secondHits);
      }
    }

    if (tiers.length > 2 && merged.length < 2) {
      for (final term in tiers.skip(2)) {
        final extraHits = await searchSubjects(term, priority: priority);
        collect(extraHits);
        if (merged.length >= 8) break;
      }
    }

    return merged.values.toList(growable: false);
  }

  /// 拉取单个 Bangumi 条目完整信息（含 `infobox` 别名、开播日期、封面大图与简介）。
  Future<BangumiSubjectCandidate?> getSubjectDetail(
    int subjectId, {
    RequestPriority priority = RequestPriority.background,
  }) async {
    if (subjectId <= 0) return null;
    final key = 'subject:$subjectId';
    final raw = await _memoized(key, priority, () async {
      final (primaryUri, backupUri) = _endpoints('/subjects/$subjectId');
      final response = await _http.getWithFallback(
        primaryUri,
        backupUri: backupUri,
        headers: _bgmHeaders,
        priority: priority,
        dedupeKey: 'bgm:$key',
        bucketKey: _bangumiBucketKey,
        timeoutOverride: _scanTimeout(priority, primaryUri, backupUri),
      );
      if (response.statusCode == 404) return null;
      const operation = 'Bangumi 条目详情';
      final row = readMetadataJson<Map<String, Object?>>(response, operation);
      if (row['id'] != subjectId) {
        throw MetadataResponseError('Bangumi 条目详情的编号与请求不符');
      }
      return _readSubject(row, operation);
    });

    return raw as BangumiSubjectCandidate?;
  }

  /// 拉取指定条目的分集。季序判断、音乐取样可指定数量，未指定时按实际返回数取完整列表。
  Future<List<BangumiEpisodeEntry>> getSubjectEpisodes(
    int subjectId, {
    int? type = 0,
    int? limit,
    RequestPriority priority = RequestPriority.background,
  }) async {
    if (subjectId <= 0 || (limit != null && limit <= 0)) return const [];
    final prefix = 'episodes:$subjectId:${type ?? 'all'}:';
    final fullKey = '${prefix}full';
    if (ScrapeMeter.current == null && priority == RequestPriority.interactive) {
      // 手动取样不能把旧整季键误用为样本的存放位置。仍在请求中的整季可以安全截取。
      _sharedMemo.removeWhere((key, entry) => key.startsWith(prefix) && entry.expiresAt != null);
    }
    final full = _memo[fullKey];
    final key = limit == null || (full != null && (full.expiresAt?.isAfter(_now()) ?? true))
        ? fullKey
        : '$prefix$limit';
    final raw = await _memoized(
      key,
      priority,
      () => _loadEpisodes(subjectId, type, key == fullKey ? null : limit, priority, prefix),
    );
    final episodes = raw as List<BangumiEpisodeEntry>;
    return List.of(limit == null ? episodes : episodes.take(limit));
  }

  Future<List<BangumiEpisodeEntry>> _loadEpisodes(
    int subjectId,
    int? type,
    int? limit,
    RequestPriority priority,
    String prefix,
  ) async {
    const operation = 'Bangumi 分集';
    const pageSize = 100;
    const maxPages = 100;
    final episodes = <BangumiEpisodeEntry>[];
    final seen = <int>{};
    int? expected;
    for (var page = 0; page < maxPages; page++) {
      final offset = episodes.length;
      final take = limit == null ? pageSize : (limit - offset).clamp(1, pageSize);
      final query = <String, String>{
        'subject_id': subjectId.toString(),
        'limit': take.toString(),
        if (offset > 0) 'offset': offset.toString(),
        if (type != null) 'type': type.toString(),
      };
      final (primaryUri, backupUri) = _endpoints('/episodes', query);
      final response = await _http.getWithFallback(
        primaryUri,
        backupUri: backupUri,
        headers: _bgmHeaders,
        priority: priority,
        dedupeKey: 'bgm:$prefix$take:$offset',
        bucketKey: _bangumiBucketKey,
        timeoutOverride: _scanTimeout(priority, primaryUri, backupUri),
      );
      if (response.statusCode == 404 && offset == 0) return const [];
      final body = readMetadataJson<Map<String, Object?>>(response, operation);
      final total = body['total'];
      final size = body['limit'];
      if ((body.containsKey('offset') && (body['offset'] is! int || body['offset'] != offset)) ||
          (size != null && (size is! int || size <= 0)) ||
          (body.containsKey('total') && (total is! int || total < 0)) ||
          (expected != null && total != expected)) {
        throw MetadataResponseError('Bangumi 分集分页信息无效或已变更');
      }
      expected ??= total as int?;
      for (final row in metadataRows(body['data'], operation)) {
        final id = metadataId(row['id'], operation);
        if (!seen.add(id)) throw MetadataResponseError('Bangumi 分集包含重复编号');
        if (row['subject_id'] != null && row['subject_id'] != subjectId) {
          throw MetadataResponseError('Bangumi 分集所属条目与请求不符');
        }
        final ep = row['ep'];
        final sort = row['sort'];
        if ((ep != null && (ep is! num || !ep.isFinite)) ||
            (sort != null && (sort is! num || !sort.isFinite)) ||
            (row['type'] != null && row['type'] is! int)) {
          throw MetadataResponseError('Bangumi 分集的集号或类型无效');
        }
        episodes.add(
          BangumiEpisodeEntry(
            id: id,
            ep: (ep as num?)?.toDouble(),
            sort: (sort as num?)?.toDouble(),
            type: row['type'] as int? ?? 0,
            name: (row['name'] ?? '').toString().trim(),
            nameCn: (row['name_cn'] ?? '').toString().trim(),
            airDate: _parseFullDate(row['airdate']),
          ),
        );
      }
      // 后续页缺失时抛错，让缓存移除本次请求，不能将前半部当作整季。
      final count = episodes.length - offset;
      if (expected != null) {
        if (episodes.length == expected) return episodes;
        if (count == 0 || episodes.length > expected) {
          throw MetadataResponseError('Bangumi 分集列表不完整或已变更');
        }
      } else if (count < (size is int && size < take ? size : take)) {
        return episodes;
      }
      if (limit != null && episodes.length >= limit) return episodes;
    }
    throw MetadataResponseError('Bangumi 分集页数超出范围');
  }

  /// 查询关联条目列表（前传 / 续集 / 剧场版 / 番外篇等，用于分期分割识别与系列编组）。
  Future<List<BangumiRelatedSubject>> getRelatedSubjects(
    int subjectId, {
    RequestPriority priority = RequestPriority.background,
  }) async {
    if (subjectId <= 0) return const [];
    final key = 'related:$subjectId';
    final raw = await _memoized(key, priority, () async {
      final (primaryUri, backupUri) = _endpoints('/subjects/$subjectId/subjects');
      final response = await _http.getWithFallback(
        primaryUri,
        backupUri: backupUri,
        headers: _bgmHeaders,
        priority: priority,
        dedupeKey: 'bgm:$key',
        bucketKey: _bangumiBucketKey,
        timeoutOverride: _scanTimeout(priority, primaryUri, backupUri),
      );
      if (response.statusCode == 404) return const <BangumiRelatedSubject>[];
      const operation = 'Bangumi 关联条目';
      final decoded = readMetadataJson<List<Object?>>(response, operation);
      final items = <BangumiRelatedSubject>[];
      for (final item in metadataRows(decoded, operation)) {
        final relation = (item['relation'] ?? '').toString().trim();
        final id = metadataId(item['id'], operation);
        if (relation.isNotEmpty) {
          items.add(
            BangumiRelatedSubject(
              id: id,
              relation: relation,
              name: (item['name'] ?? '').toString().trim(),
              nameCn: (item['name_cn'] ?? '').toString().trim(),
            ),
          );
        }
      }
      return List<BangumiRelatedSubject>.unmodifiable(items);
    });
    return raw is List<BangumiRelatedSubject> ? raw : const [];
  }

  static const Set<String> _musicRelationLabels = <String>{'片头曲', '片尾曲', '插入歌', '原声集', '角色歌', '印象曲', '广播剧'};

  /// 查询动画主条目关联的音乐条目曲目清单（复用已记忆化接口，限制最多 6 张碟以控流）。
  Future<List<BangumiMusicTrack>> getRelatedMusicTracks(
    int animeSubjectId, {
    int maxMusicSubjects = 6,
    RequestPriority priority = RequestPriority.background,
  }) async {
    if (animeSubjectId <= 0) return const [];
    final key = 'music_tracks:$animeSubjectId:$maxMusicSubjects';
    final raw = await _memoized(key, priority, () async {
      final related = await getRelatedSubjects(animeSubjectId, priority: priority);
      final musicSubjects = <BangumiRelatedSubject>[
        for (final r in related)
          if (_musicRelationLabels.contains(r.relation)) r,
      ];
      if (musicSubjects.isEmpty) return const <BangumiMusicTrack>[];
      final limited = musicSubjects.take(maxMusicSubjects).toList();
      final tracks = <BangumiMusicTrack>[];
      for (final subj in limited) {
        final eps = await getSubjectEpisodes(subj.id, type: null, limit: 60, priority: priority);
        for (final ep in eps) {
          final trackNo = (ep.sort ?? ep.ep)?.round();
          if (ep.name.isEmpty && ep.nameCn.isEmpty) continue;
          tracks.add(
            BangumiMusicTrack(
              subjectId: subj.id,
              subjectTitle: subj.name,
              subjectTitleCn: subj.nameCn,
              relation: subj.relation,
              trackNumber: trackNo != null && trackNo > 0 ? trackNo : null,
              title: ep.name,
              titleCn: ep.nameCn,
            ),
          );
        }
      }
      return List<BangumiMusicTrack>.unmodifiable(tracks);
    });
    return raw is List<BangumiMusicTrack> ? raw : const [];
  }

  /// 查询续集条目 ID 列表（用于分割放送识别，不查询任何角色或制作人员接口）。
  Future<List<int>> getSequelSubjectIds(int subjectId, {RequestPriority priority = RequestPriority.background}) async {
    final related = await getRelatedSubjects(subjectId, priority: priority);
    return [
      for (final item in related)
        if (item.relation == '续集') item.id,
    ];
  }

  /// 将 Bangumi 原始 JSON 对象解析为纯领域 `BangumiSubjectCandidate`。
  static BangumiSubjectCandidate parseSubjectJson(Map<String, Object?> row) => _parseSubject(row);

  static BangumiSubjectCandidate _parseSubject(Map<String, Object?> row) {
    final id = (row['id'] as num?)?.toInt() ?? 0;
    final name = (row['name'] ?? '').toString().trim();
    final nameCn = (row['name_cn'] ?? '').toString().trim();
    final title = nameCn.isNotEmpty ? nameCn : name;

    final aliases = <String>[];
    final seenAlias = <String>{};
    void addAlias(String v) {
      final t = v.trim();
      if (t.isEmpty) return;
      if (seenAlias.add(t.toLowerCase())) aliases.add(t);
    }

    if (name.isNotEmpty) addAlias(name);
    if (nameCn.isNotEmpty) addAlias(nameCn);

    var airDate = _parseFullDate(row['date']);
    var year = _parseYear(row['date']);
    final platform = (row['platform'] ?? '').toString().trim();
    final platformLower = platform.toLowerCase();
    var isSpecialFormat = platformLower == 'ova' || platformLower == 'oad';

    final tags = row['tags'];
    if (!isSpecialFormat && tags is List) {
      for (final t in tags.whereType<Map<Object?, Object?>>()) {
        final tName = (t['name'] ?? '').toString().trim().toLowerCase();
        if (tName == 'ova' || tName == 'oad') {
          isSpecialFormat = true;
          break;
        }
      }
    }

    final infobox = row['infobox'];
    if (infobox is List) {
      for (final item in infobox.whereType<Map<Object?, Object?>>()) {
        final key = (item['key'] ?? '').toString().trim().toLowerCase();
        final value = item['value'];
        if (const {'别名', '中文名', 'alias', 'aliases'}.contains(key)) {
          if (value is String) {
            addAlias(value);
          } else if (value is List) {
            for (final v in value.whereType<Map<Object?, Object?>>()) {
              final text = (v['v'] ?? '').toString();
              addAlias(text);
            }
          }
        } else if (key.contains('放送开始') || key.contains('上映年度') || key.contains('发售日')) {
          year ??= _parseYear(value);
          airDate ??= _parseFullDate(value);
        }
      }
    }

    if (!isSpecialFormat) {
      final ovaWord = RegExp(r'(?<![a-z0-9])(?:ova|oad)(?![a-z0-9])', caseSensitive: false);
      isSpecialFormat = ovaWord.hasMatch(title) || aliases.any(ovaWord.hasMatch);
    }

    final eps = (row['total_episodes'] as num?)?.toInt() ?? (row['eps'] as num?)?.toInt();
    double? score;
    final rating = row['rating'];
    if (rating is Map) {
      final rawScore = (rating['score'] as num?)?.toDouble();
      if (rawScore != null && rawScore > 0) {
        score = rawScore;
      }
    }

    return BangumiSubjectCandidate(
      id: id,
      name: name,
      nameCn: nameCn,
      year: year,
      airDate: airDate,
      totalEpisodes: eps,
      summary: _nonEmpty(row['summary']?.toString()),
      posterUrl: _extractPosterUrl(row['images']),
      score: score,
      aliases: List.unmodifiable(aliases),
      platform: platform.isEmpty ? null : platform,
      isSpecialFormat: isSpecialFormat,
    );
  }

  static String? _extractPosterUrl(Object? images) {
    if (images is! Map) return null;
    for (final key in const ['large', 'common', 'medium']) {
      final url = images[key]?.toString().trim();
      if (url != null && url.startsWith('https://')) {
        return url;
      }
    }
    return null;
  }

  static String? _parseFullDate(Object? raw) {
    if (raw == null) return null;
    final m = RegExp(r'((?:19|20)\d{2})\D+(\d{1,2})\D+(\d{1,2})').firstMatch(raw.toString());
    if (m == null) return null;
    final y = m.group(1)!;
    final mo = m.group(2)!.padLeft(2, '0');
    final d = m.group(3)!.padLeft(2, '0');
    return '$y-$mo-$d';
  }

  static int? _parseYear(Object? raw) {
    if (raw == null) return null;
    final m = RegExp(r'(19|20)\d{2}').firstMatch(raw.toString());
    return m == null ? null : int.tryParse(m.group(0)!);
  }

  static BangumiSubjectCandidate _readSubject(Map<String, Object?> row, String operation) {
    metadataId(row['id'], operation);
    try {
      return _parseSubject(row);
    } on TypeError {
      throw MetadataResponseError('$operation返回了无效的条目信息');
    }
  }

  static String? _nonEmpty(String? raw) {
    final trimmed = raw?.trim();
    return (trimmed == null || trimmed.isEmpty) ? null : trimmed;
  }

  Future<Object?> _memoized(String key, RequestPriority priority, Future<Object?> Function() load) {
    final scan = ScrapeMeter.current;
    final lists = _listsFor(scan, key);
    final completed = lists?.read(key);
    if (completed != null) {
      scan?.cache(true);
      return Future.value(completed);
    }
    final memo = lists?.pending ?? _memo;
    final shared = identical(memo, _sharedMemo);
    if (!shared && scan == null) _sharedMemo.remove(key);
    final cached = memo.remove(key);
    // 同一轮任务只请求一次。前台点击重新读取，后台短时复用已确认的空结果。
    if (cached != null &&
        (cached.expiresAt == null || (priority == RequestPriority.background && cached.expiresAt!.isAfter(_now())))) {
      scan?.cache(true);
      memo[key] = cached;
      return cached.result;
    }
    scan?.cache(false);
    if (memo.length >= _maxMemoEntries) memo.remove(memo.keys.first);
    final entry = _BangumiMemoEntry();
    Future<Object?> fetch() async {
      try {
        final result = await Future.sync(load);
        // 在途请求仍合并。完成后只保留解析结果，避免跨阶段持有异步任务的上下文。
        if (lists != null && result is List<Object?> && identical(memo[key], entry)) {
          lists.store(key, result);
          memo.remove(key);
        } else if (shared) {
          final empty = result == null || (result is List<Object?> && result.isEmpty);
          entry.expiresAt = _now().add(empty ? _emptyLifetime : _positiveLifetime);
        }
        return result;
      } catch (_) {
        if (identical(memo[key], entry)) memo.remove(key);
        rethrow;
      }
    }

    entry.result = fetch();
    memo[key] = entry;
    return entry.result;
  }
}
