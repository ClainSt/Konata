import 'dart:async';
import 'dart:convert';

import '../domain/lyric_candidate.dart';
import '../domain/lyric_candidate_scorer.dart';
import '../domain/lyric_cleaner.dart';
import '../domain/lyric_search_query.dart';
import 'lyric_http_transport.dart';

/// LRCLIB 开源同步歌词检索（支持精确时长匹配，未命中自动回退搜索接口并保留纯文本候选）。
class LrclibLyricProvider {
  /// 创建检索器。
  const LrclibLyricProvider(this._transport);

  final LyricHttpTransport _transport;

  /// 先尝试精确接口；只有身份相符的同步候选才能省略后续关键词搜索。
  Future<List<LyricCandidate>> fetchCandidates(LyricSearchQuery query) async {
    final hasExactArgs =
        query.artist.trim().isNotEmpty &&
        query.durationSeconds != null &&
        query.durationSeconds! > 0;
    final exact = hasExactArgs ? await getExact(query) : null;
    if (exact != null &&
        exact.isSynced &&
        LyricCandidateScorer.identityEvidence(query, exact) ==
            LyricIdentityEvidence.confirmed) {
      return [exact];
    }

    if (exact == null) return search(query);
    final List<LyricCandidate> searched;
    try {
      searched = await _search(query, allowMalformedFallback: true);
    } on TimeoutException {
      // 补充搜索超时不丢弃已取得的精确候选，后续仍按原身份规则采用。
      return [exact];
    }
    if (searched.isEmpty) return [exact];
    if (!exact.isSynced ||
        searched.any((hit) => hit.sourceId == exact.sourceId)) {
      return searched;
    }
    return [...searched, exact];
  }

  /// 按曲名、歌手与整秒时长精确获取单曲歌词；未命中或非成功状态返回 `null`。
  Future<LyricCandidate?> getExact(
    LyricSearchQuery query, {
    String? titleOverride,
    String? artistOverride,
  }) async {
    final trackName = (titleOverride ?? query.title).trim();
    final artistName = (artistOverride ?? query.artist).trim();
    final duration = query.durationSeconds;
    if (trackName.isEmpty ||
        artistName.isEmpty ||
        duration == null ||
        duration <= 0) {
      return null;
    }

    final uri = Uri.parse(LyricLookupConfig.lrclibGetEndpoint).replace(
      queryParameters: {
        'track_name': trackName,
        'artist_name': artistName,
        'duration': '${duration.round()}',
      },
    );
    final resp = await _transport.get(
      uri,
      headers: const {'User-Agent': LyricLookupConfig.userAgent},
      timeout: LyricLookupConfig.requestTimeout,
    );
    if (resp.statusCode != 200) return null;
    final decoded = jsonDecode(
      utf8.decode(resp.bodyBytes, allowMalformed: true),
    );
    if (decoded is! Map) return null;
    return _parseItem(decoded, fallbackTitle: trackName, fallbackIndex: 0);
  }

  /// 按曲名与歌手关键词搜索，返回同步歌词候选以及仅含纯文本的备选候选。
  Future<List<LyricCandidate>> search(
    LyricSearchQuery query, {
    String? titleOverride,
    String? artistOverride,
  }) => _search(
    query,
    titleOverride: titleOverride,
    artistOverride: artistOverride,
  );

  Future<List<LyricCandidate>> _search(
    LyricSearchQuery query, {
    String? titleOverride,
    String? artistOverride,
    bool allowMalformedFallback = false,
  }) async {
    final trackName = (titleOverride ?? query.title).trim();
    final artistName = (artistOverride ?? query.artist).trim();
    if (trackName.isEmpty) return const [];

    final uri = Uri.parse(LyricLookupConfig.lrclibSearchEndpoint).replace(
      queryParameters: {
        'track_name': trackName,
        if (artistName.isNotEmpty) 'artist_name': artistName,
      },
    );
    final resp = await _transport.get(
      uri,
      headers: const {'User-Agent': LyricLookupConfig.userAgent},
      timeout: LyricLookupConfig.requestTimeout,
    );
    if (resp.statusCode != 200) return const [];
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(resp.bodyBytes, allowMalformed: true));
    } on FormatException {
      if (!allowMalformedFallback) rethrow;
      // 仅在保留已有精确候选的补充搜索中忽略无效的响应正文。
      return const [];
    }
    if (decoded is! List) return const [];

    final out = <LyricCandidate>[];
    for (final item in decoded) {
      if (item is! Map) continue;
      final parsed = _parseItem(
        item,
        fallbackTitle: trackName,
        fallbackIndex: out.length,
      );
      if (parsed != null) out.add(parsed);
    }
    return out;
  }

  static LyricCandidate? _parseItem(
    Map<dynamic, dynamic> item, {
    required String fallbackTitle,
    required int fallbackIndex,
  }) {
    final isInstrumental = item['instrumental'] == true;
    final rawSynced = (item['syncedLyrics'] as String? ?? '').trim();
    final rawPlain = (item['plainLyrics'] as String? ?? '').trim();
    if (rawSynced.isEmpty && rawPlain.isEmpty) return null;

    final trackName = (item['trackName'] as String? ?? '').trim();
    final duration = item['duration'];
    final baseId = '${item['id'] ?? fallbackIndex}';
    final title = trackName.isNotEmpty ? trackName : fallbackTitle;
    final artist = (item['artistName'] as String? ?? '').trim();
    final album = (item['albumName'] as String? ?? '').trim();
    final durationSec = duration is num ? duration.toDouble() : null;

    if (rawSynced.isNotEmpty) {
      final cleaned = LyricCleaner.clean(rawSynced);
      if (!cleaned.isPlaceholder) {
        return LyricCandidate(
          source: LyricSource.lrclib,
          sourceId: baseId,
          title: title,
          artist: artist,
          album: album,
          durationSeconds: durationSec,
          lrcContent: cleaned.cleanedLrc,
          plainLyrics: rawPlain,
          isSynced: true,
          isInstrumental: isInstrumental,
          credits: cleaned.credits,
        );
      }
    }

    if (rawPlain.isNotEmpty && LyricCleaner.isValidPlainLyrics(rawPlain)) {
      return LyricCandidate(
        source: LyricSource.lrclib,
        sourceId: baseId,
        title: title,
        artist: artist,
        album: album,
        durationSeconds: durationSec,
        lrcContent: '',
        plainLyrics: LyricCleaner.decodeHtmlEntities(rawPlain),
        isSynced: false,
        isInstrumental: isInstrumental,
      );
    }
    return null;
  }
}
