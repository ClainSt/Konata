import '../scraping/directory_analyzer.dart';

/// 作品匹配的跨语种标题规范化、篇章桥接及载体词规则；不负责候选评分或绑定决策。
abstract final class WorkMatcherTitleRules {
  static final movieWord = RegExp(
    r'剧场版|劇場版|映画|gekijou?ban|movie|film',
    caseSensitive: false,
  );

  static final RegExp whitespace = RegExp(r'\s+');

  static final _zhChapterDigitPattern = RegExp(
    r'第\s*([一二三四五六七八九十])\s*([章部话話卷巻回期季])',
  );

  static const _zhSingleDigit = <String, String>{
    '一': '1',
    '二': '2',
    '三': '3',
    '四': '4',
    '五': '5',
    '六': '6',
    '七': '7',
    '八': '8',
    '九': '9',
    '十': '10',
  };

  /// 跨源比对用标题规范键：剥离剧场版载体词并将中文数字章节（如 `第五章`）归一为阿拉伯数字（`第5章`）。
  static String canonTitleKey(String raw) {
    final normalizedChapter = raw
        .replaceAll(movieWord, ' ')
        .replaceAllMapped(
          _zhChapterDigitPattern,
          (m) => '第${_zhSingleDigit[m.group(1)!] ?? m.group(1)!}${m.group(2)!}',
        );
    return DirectoryAnalyzer.normalize(normalizedChapter);
  }

  /// 生成罗马音篇章名与中文/日文篇章后缀之间的双向扩展查询候选。
  /// (e.g. "Danganronpa 3 - Mirai Hen" <-> "Danganronpa 3 未来篇").
  static List<String> expandRomajiArcQueries(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    final out = <String>[];
    final seen = <String>{trimmed.toLowerCase()};
    void add(String candidate) {
      final clean = candidate.replaceAll(whitespace, ' ').trim();
      if (clean.isEmpty) return;
      if (seen.add(clean.toLowerCase())) out.add(clean);
    }

    for (final (romaji, queryArc, cjkNorms) in _romajiArcBridges) {
      final stem = romaji.endsWith('hen')
          ? romaji.substring(0, romaji.length - 3)
          : '';
      final romajiRegex = _romajiArcPattern(romaji, stem);
      if (romajiRegex.hasMatch(trimmed)) {
        add(trimmed.replaceAll(romajiRegex, ' $queryArc '));
        add(queryArc);
      }
      for (final cjk in cjkNorms) {
        if (trimmed.contains(cjk)) {
          final spacedRomaji = stem.isNotEmpty
              ? '${stem[0].toUpperCase()}${stem.substring(1)} Hen'
              : romaji;
          add(trimmed.replaceAll(cjk, ' $spacedRomaji '));
        }
      }
    }
    return out;
  }

  static RegExp _romajiArcPattern(String romaji, String stem) => stem.isNotEmpty
      ? RegExp(
          '(?<![a-z0-9])${RegExp.escape(stem)}[\\s\\-]*hen(?![a-z0-9])',
          caseSensitive: false,
        )
      : RegExp(
          '(?<![a-z0-9])${RegExp.escape(romaji)}(?![a-z0-9])',
          caseSensitive: false,
        );

  /// 提取与 `[raw]` 中罗马音篇章词汇相对应的规范中日文篇章后缀（如 `未来篇`、`未来編`）。
  /// 提升带有罗马音副标题资源的线上检索命中率。
  static List<String> romajiArcSuffixesFor(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    final out = <String>{};
    for (final (romaji, queryArc, cjkNorms) in _romajiArcBridges) {
      final stem = romaji.endsWith('hen')
          ? romaji.substring(0, romaji.length - 3)
          : '';
      if (_romajiArcPattern(romaji, stem).hasMatch(trimmed)) {
        out.add(queryArc);
        out.addAll(cjkNorms);
      }
    }
    return out.toList();
  }

  static String canonCjk(String value) {
    final len = value.length;
    if (len == 0) return value;
    var firstHit = -1;
    for (var i = 0; i < len; i++) {
      final code = value.codeUnitAt(i);
      if (code >= 0x4E00 && _cjkCanonCodeMap.containsKey(code)) {
        firstHit = i;
        break;
      }
    }
    if (firstHit < 0) return value;
    final buf = StringBuffer()..write(value.substring(0, firstHit));
    for (var i = firstHit; i < len; i++) {
      final code = value.codeUnitAt(i);
      buf.writeCharCode(_cjkCanonCodeMap[code] ?? code);
    }
    return buf.toString();
  }

  static List<String> expandNormArcs(String norm) {
    if (norm.isEmpty) return const <String>[''];
    final canon = canonCjk(norm);
    var hasAscii = false;
    var hasCjk = false;
    for (var i = 0; i < canon.length; i++) {
      final c = canon.codeUnitAt(i);
      if ((c >= 0x61 && c <= 0x7A) || (c >= 0x41 && c <= 0x5A)) {
        hasAscii = true;
      } else if (c >= 0x4E00) {
        hasCjk = true;
      }
      if (hasAscii && hasCjk) break;
    }
    // 只有包含 `hen` 或 `篇` 的标题才可能命中罗马音/中日文篇章桥接，绝大多数标题直接零分配返回。
    final mayHaveRomajiArc = hasAscii && canon.contains('hen');
    final mayHaveCjkArc = hasCjk && canon.contains('篇');
    if (!mayHaveRomajiArc && !mayHaveCjkArc) {
      return canon == norm ? <String>[norm] : <String>[norm, canon];
    }
    final out = <String>{norm, canon};
    for (final (romaji, canonCjks) in _precomputedArcBridges) {
      if (mayHaveRomajiArc && canon.contains(romaji)) {
        for (final cc in canonCjks) {
          out.add(canon.replaceAll(romaji, cc));
        }
      }
      if (mayHaveCjkArc) {
        for (final cc in canonCjks) {
          if (canon.contains(cc)) {
            out.add(canon.replaceAll(cc, romaji));
          }
        }
      }
    }
    return out.toList(growable: false);
  }

  static final List<String> _canonCjkArcSuffixes = List<String>.unmodifiable(
    () {
      final out = <String>{
        for (final (_, queryArc, cjkNorms) in _romajiArcBridges) ...[
          canonCjk(queryArc),
          for (final c in cjkNorms) canonCjk(c),
        ],
      }.toList()..sort((a, b) => b.length.compareTo(a.length));
      return out;
    }(),
  );

  static final List<String> allArcSuffixes = List<String>.unmodifiable(() {
    final out = <String>{
      ..._canonCjkArcSuffixes,
      for (final (romaji, _, _) in _romajiArcBridges) romaji,
    }.toList()..sort((a, b) => b.length.compareTo(a.length));
    return out;
  }());

  static String? extractTrailingCanonArc(String normOrCanon) {
    final canon = canonCjk(normOrCanon);
    for (final arc in _canonCjkArcSuffixes) {
      if (canon.endsWith(arc)) return arc;
    }
    return null;
  }
}

const _romajiArcBridges =
    <(String romaji, String queryArc, List<String> cjkNorms)>[
      ('miraihen', '未来篇', ['未来篇', '未来編']),
      ('zetsubouhen', '绝望篇', ['绝望篇', '絶望編', '絕望篇']),
      ('zetsubohen', '绝望篇', ['绝望篇', '絶望編', '絕望篇']),
      ('kibouhen', '希望篇', ['希望篇', '希望編']),
      ('kibohen', '希望篇', ['希望篇', '希望編']),
      ('kakohen', '过去篇', ['过去篇', '過去編']),
      ('gendaihen', '现代篇', ['现代篇', '現代編']),
      ('shinsouhen', '真相篇', ['真相篇', '真相編']),
      ('kanketsuhen', '完结篇', ['完结篇', '完結編']),
      ('kakuseihen', '觉醒篇', ['觉醒篇', '覚醒編']),
      ('hangekihen', '反击篇', ['反击篇', '反撃編']),
      ('shidouhen', '始动篇', ['始动篇', '始動編']),
      ('tsuiokuhen', '追忆篇', ['追忆篇', '追憶編']),
      ('saishuuhen', '最终篇', ['最终篇', '最終編']),
      ('saishuhen', '最终篇', ['最终篇', '最終編']),
      ('zenpen', '前篇', ['前篇', '前編']),
      ('kouhen', '后篇', ['后篇', '後編', '後篇']),
      ('kohen', '后篇', ['后篇', '後編', '後篇']),
    ];

const _precomputedArcBridges = <(String romaji, List<String> canonCjks)>[
  ('miraihen', ['未来篇']),
  ('zetsubouhen', ['绝望篇']),
  ('zetsubohen', ['绝望篇']),
  ('kibouhen', ['希望篇']),
  ('kibohen', ['希望篇']),
  ('kakohen', ['过去篇', '過去篇']),
  ('gendaihen', ['现代篇', '現代篇']),
  ('shinsouhen', ['真相篇']),
  ('kanketsuhen', ['完结篇', '完結篇']),
  ('kakuseihen', ['觉醒篇']),
  ('hangekihen', ['反击篇']),
  ('shidouhen', ['始动篇']),
  ('tsuiokuhen', ['追忆篇']),
  ('saishuuhen', ['最终篇']),
  ('saishuhen', ['最终篇']),
  ('zenpen', ['前篇']),
  ('kouhen', ['后篇']),
  ('kohen', ['后篇']),
];

const _cjkCanonCodeMap = <int, int>{
  0x7DE8: 0x7BC7, // 編 -> 篇
  0x7D76: 0x7EDD, // 絶 -> 绝
  0x7D55: 0x7EDD, // 絕 -> 绝
  0x5B78: 0x5B66, // 學 -> 学
  0x5712: 0x56ED, // 園 -> 园
  0x528D: 0x5251, // 劍 -> 剑
  0x6AFB: 0x6A31, // 櫻 -> 樱
  0x9F8D: 0x9F99, // 龍 -> 龙
  0x6230: 0x6218, // 戰 -> 战
  0x570B: 0x56FD, // 國 -> 国
  0x5287: 0x5267, // 劇 -> 剧
  0x8A71: 0x8BDD, // 話 -> 话
  0x5F48: 0x5F39, // 彈 -> 弹
  0x6C23: 0x6C14, // 氣 -> 气
  0x60E1: 0x6076, // 惡 -> 恶
  0x7D42: 0x7EC8, // 終 -> 终
  0x908A: 0x8FB9, // 邊 -> 边
  0x5BE6: 0x5B9E, // 實 -> 实
  0x8207: 0x4E0E, // 與 -> 与
  0x89BA: 0x89C9, // 覺 -> 觉
  0x64CA: 0x51FB, // 擊 -> 击
  0x52D5: 0x52A8, // 動 -> 动
  0x61B6: 0x5FC6, // 憶 -> 忆
  0x5F8C: 0x540E, // 後 -> 后
  0x842C: 0x4E07, // 萬 -> 万
  0x9AD4: 0x4F53, // 體 -> 体
  0x865F: 0x53F7, // 號 -> 号
};
