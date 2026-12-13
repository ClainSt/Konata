import 'dart:collection';

import 'package:engine_scraping/engine_scraping.dart';

/// 媒体库海报墙内置模糊与前缀精准搜索匹配器（零外部状态依赖）。
///
/// 支持前缀语法：
/// - `tmdb:<id>`：按 TMDB 编号精准检索；
/// - `bgm:<id>` / `bangumi:<id>`：按 Bangumi 条目编号精准检索；
/// - `group:<压制组>` / `压制组:<压制组>`：按字幕组或压制组精准检索；
/// - 其余关键字自动兼容全角/半角折算、多词空格分词及中文标题/原名/年份/压制组排序。
abstract final class LibrarySearchMatcher {
  static final RegExp _tmdbPrefixRe = RegExp(r'^tmdb[:\-](\d+)$');
  static final RegExp _bgmPrefixRe = RegExp(r'^(?:bgm|bangumi)[:\-](\d+)$');
  static final RegExp _groupPrefixRe = RegExp(r'^(?:group|压制组)[:\-](.+)$');
  static final RegExp _whitespaceRe = RegExp(r'\s+');

  /// 仅在出现全角字符时按原顺序重建标题。常见中英文和单个半角空格可跳过空白折叠。
  static String normalizeForSearch(String input) {
    final text = input.trim();
    if (text.isEmpty) return '';
    StringBuffer? buffer;
    var copyFrom = 0;
    var mayNeedCollapse = false;
    var wasSpace = false;
    for (var i = 0; i < text.length; i++) {
      var code = text.codeUnitAt(i);
      if (code == 0x3000 || (code >= 0xff01 && code <= 0xff5e)) {
        code = code == 0x3000 ? 32 : code - 0xfee0;
        buffer ??= StringBuffer();
        if (copyFrom < i) buffer.write(text.substring(copyFrom, i));
        buffer.writeCharCode(code);
        copyFrom = i + 1;
      }
      if (code == 32) {
        if (wasSpace) mayNeedCollapse = true;
        wasSpace = true;
      } else {
        // 控制字符及可能包含其他空白的区段仍交给原有空白规则处理。
        if (code < 32 || (code >= 128 && code < 0x3000) || code == 0xfeff) {
          mayNeedCollapse = true;
        }
        wasSpace = false;
      }
    }
    if (buffer != null && copyFrom < text.length) {
      buffer.write(text.substring(copyFrom));
    }
    final folded = (buffer?.toString() ?? text).toLowerCase();
    return mayNeedCollapse
        ? folded.replaceAll(_whitespaceRe, ' ').trim()
        : folded;
  }

  /// 对单部作品计算检索命中等级（数字越小优先级越高；未命中返回 null）。
  static int? matchRank({
    required Work work,
    required List<String> releaseGroups,
    required String rawQuery,
  }) => _compile(rawQuery).rank(work, releaseGroups)?.index;

  /// 每轮检索只解析一次查询，避免每部作品重复运行正则与分词。
  static _CompiledQuery _compile(String rawQuery) {
    final query = normalizeForSearch(rawQuery);
    if (query.isEmpty) return const _CompiledQuery(_QueryKind.empty);
    final tmdb = _tmdbPrefixRe.firstMatch(query);
    if (tmdb != null) {
      return _CompiledQuery(_QueryKind.tmdb, id: int.tryParse(tmdb.group(1)!));
    }
    final bgm = _bgmPrefixRe.firstMatch(query);
    if (bgm != null) {
      return _CompiledQuery(_QueryKind.bgm, id: int.tryParse(bgm.group(1)!));
    }
    final group = _groupPrefixRe.firstMatch(query);
    return _CompiledQuery(
      group == null ? _QueryKind.general : _QueryKind.group,
      terms: (group?.group(1) ?? query)
          .split(_whitespaceRe)
          .where((s) => s.isNotEmpty)
          .toList(growable: false),
    );
  }

  // 每个分桶只在当前查询中使用，沿用首个非空列表并依次追加较低等级的命中。
  static List<T> _ordered<T>(List<List<T>> buckets) {
    List<T>? result;
    for (final bucket in buckets) {
      if (bucket.isEmpty) continue;
      if (result == null) {
        result = bucket;
      } else {
        result.addAll(bucket);
      }
    }
    return UnmodifiableListView<T>(result ?? buckets.first);
  }

  /// 四级命中分桶保持原始顺序，无须为每个命中项分配排序记录。
  static List<T> filterAndRank<T>({
    required List<T> items,
    required Work Function(T item) workOf,
    required List<String> Function(T item) releaseGroupsOf,
    required String rawQuery,
  }) {
    if (rawQuery.trim().isEmpty) return items;
    final query = _compile(rawQuery);
    final buckets = List.generate(_MatchRank.values.length, (_) => <T>[]);
    for (final item in items) {
      final rank = query.rank(workOf(item), releaseGroupsOf(item));
      if (rank != null) buckets[rank.index].add(item);
    }
    return _ordered(buckets);
  }
}

/// 当前有序海报墙快照的检索索引；只在该快照内复用归一化字段。
/// 查询结果仍按原有四级相关性和输入顺序排列。
final class LibrarySearchIndex<T> {
  LibrarySearchIndex({
    required List<T> items,
    required Work Function(T item) workOf,
    required List<String> Function(T item) releaseGroupsOf,
  }) : _items = List<T>.unmodifiable(items),
       _entries = [
         for (final item in items)
           _SearchFields<T>(item, workOf(item), releaseGroupsOf(item)),
       ];

  final List<T> _items;
  final List<_SearchFields<T>> _entries;
  late final Map<int, List<T>> _tmdbIndex = _buildIdIndex(
    (work) => work.tmdbId,
  );
  late final Map<int, List<T>> _bgmIndex = _buildIdIndex(
    (work) => work.bangumiId,
  );

  Map<int, List<T>> _buildIdIndex(int? Function(Work) idOf) {
    final index = <int, List<T>>{};
    for (final entry in _entries) {
      final id = idOf(entry.work);
      if (id != null) (index[id] ??= <T>[]).add(entry.item);
    }
    return index;
  }

  // 构建后不再追加条目。按需创建只读视图，保留同编号作品顺序。
  List<T> _findById(Map<int, List<T>> index, int? id) {
    final hits = index[id];
    if (id == null || hits == null) return List<T>.empty(growable: false);
    if (hits is UnmodifiableListView<T>) return hits;
    return index[id] = UnmodifiableListView<T>(hits);
  }

  _CompiledQuery? _lastQuery;
  List<_SearchFields<T>>? _lastCandidates;

  /// 对同一快照重复搜索，不重新处理已归一化的作品字段。
  List<T> search(String rawQuery) {
    if (rawQuery.trim().isEmpty) return _items;
    final query = LibrarySearchMatcher._compile(rawQuery);
    if (query.kind == _QueryKind.tmdb) {
      return _findById(_tmdbIndex, query.id);
    }
    if (query.kind == _QueryKind.bgm) {
      return _findById(_bgmIndex, query.id);
    }
    final previous = _lastQuery;
    // 仅当新查询包含旧查询的全部约束时缩小候选；保留原始顺序，重新计算相关性。
    final canRefine =
        previous != null &&
        previous.kind == query.kind &&
        previous.terms.every(
          (old) => query.terms.any((term) => term.contains(old)),
        );
    final candidates = canRefine ? _lastCandidates! : _entries;
    final matched = <_SearchFields<T>>[];
    final buckets = List.generate(_MatchRank.values.length, (_) => <T>[]);
    for (final entry in candidates) {
      final rank = query.rank(entry.work, entry.releaseGroups, prepared: entry);
      if (rank != null) {
        buckets[rank.index].add(entry.item);
        matched.add(entry);
      }
    }
    _lastQuery = query;
    _lastCandidates = matched;
    return LibrarySearchMatcher._ordered(buckets);
  }
}

/// 作品和检索字段共用同一条目，按编号查询不触发标题与压制组文本折算。
final class _SearchFields<T> {
  _SearchFields(this.item, this.work, List<String> releaseGroups)
    : releaseGroups = releaseGroups.isEmpty
          ? const []
          : List<String>.unmodifiable(releaseGroups);

  final T item;
  final Work work;
  final List<String> releaseGroups;
  late final String title = LibrarySearchMatcher.normalizeForSearch(work.title);
  late final String originalTitle = LibrarySearchMatcher.normalizeForSearch(
    work.originalTitle ?? '',
  );
  late final String yearText = work.year?.toString() ?? '';
  late final List<String> groups = [
    for (final group in releaseGroups)
      LibrarySearchMatcher.normalizeForSearch(group),
  ];
}

enum _MatchRank {
  titlePrefix,
  titleContains,
  originalTitle,
  releaseGroupOrYear,
}

enum _QueryKind { empty, tmdb, bgm, group, general }

/// 单次查询的临时解析结果，不缓存作品元数据或跨查询状态。
final class _CompiledQuery {
  const _CompiledQuery(this.kind, {this.id, this.terms = const []});

  final _QueryKind kind;
  final int? id;
  final List<String> terms;

  static bool _groupContains(List<String> groups, String term) {
    for (final group in groups) {
      if (group.contains(term)) return true;
    }
    return false;
  }

  _MatchRank? rank(
    Work work,
    List<String> releaseGroups, {
    _SearchFields<Object?>? prepared,
  }) {
    switch (kind) {
      case _QueryKind.empty:
        return _MatchRank.titlePrefix;
      case _QueryKind.tmdb:
        return id != null && work.tmdbId == id ? _MatchRank.titlePrefix : null;
      case _QueryKind.bgm:
        return id != null && work.bangumiId == id
            ? _MatchRank.titlePrefix
            : null;
      case _QueryKind.group:
        if (terms.isEmpty) return _MatchRank.titlePrefix;
        final normalizedGroups =
            prepared?.groups ??
            [
              for (final group in releaseGroups)
                LibrarySearchMatcher.normalizeForSearch(group),
            ];
        for (final term in terms) {
          if (!_groupContains(normalizedGroups, term)) return null;
        }
        return _MatchRank.titlePrefix;
      case _QueryKind.general:
        final title =
            prepared?.title ??
            LibrarySearchMatcher.normalizeForSearch(work.title);
        // 只有标题未命中时才归一化原名、压制组与年份。
        String? originalTitle;
        String? yearText;
        List<String>? groups;
        var worstRank = _MatchRank.titlePrefix;
        for (final term in terms) {
          final offset = title.indexOf(term);
          if (offset == 0) continue;
          if (offset > 0) {
            if (worstRank.index < _MatchRank.titleContains.index) {
              worstRank = _MatchRank.titleContains;
            }
            continue;
          }
          originalTitle ??=
              prepared?.originalTitle ??
              LibrarySearchMatcher.normalizeForSearch(work.originalTitle ?? '');
          if (originalTitle.contains(term)) {
            if (worstRank.index < _MatchRank.originalTitle.index) {
              worstRank = _MatchRank.originalTitle;
            }
            continue;
          }
          groups ??=
              prepared?.groups ??
              [
                for (final group in releaseGroups)
                  LibrarySearchMatcher.normalizeForSearch(group),
              ];
          yearText ??= prepared?.yearText ?? work.year?.toString() ?? '';
          if (_groupContains(groups, term) ||
              (yearText.isNotEmpty && yearText.contains(term))) {
            worstRank = _MatchRank.releaseGroupOrYear;
            continue;
          }
          return null;
        }
        return worstRank;
    }
  }
}
