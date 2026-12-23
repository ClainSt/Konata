part of 'library_controller.dart';

final class _EditionGroupEvidence {
  static final _revisionSuffix = RegExp(r'\s*(?:\[(?:v\d+|rev|remux|repack)\]|[\s_-]v\d+)$');
  static final _separators = RegExp(r'[\s._\-‐‑‒–—·]+');
  static final _wrapped = RegExp(r'^\[([^\[\]]+)\]$');
  static const _unknown = {'', 'unknown', 'na', 'n/a', 'null', 'none', '未知', '未识别', '无'};
  static const _languageOnly = {
    'chs',
    'cht',
    'sc',
    'tc',
    'jpsc',
    'jptc',
    'zho',
    'chi',
    'zh',
    'zhcn',
    'zhtw',
    'zhhans',
    'zhhant',
    'cjk',
    'jpn',
    'eng',
    '简',
    '繁',
    '简体',
    '繁体',
    '简中',
    '繁中',
    '中文字幕',
  };

  final releases = <String>{};
  final subtitles = <String>{};

  void add(MediaVariant variant) {
    final release = _normalizedGroup(variant.releaseGroup);
    final subtitle = _normalizedGroup(variant.subtitleGroup);
    if (release != null) releases.add(release);
    if (subtitle != null && !_languageOnly.contains(subtitle)) {
      subtitles.add(subtitle);
    }
  }

  static String? _normalizedGroup(String? raw) {
    if (raw == null) return null;
    final folded = String.fromCharCodes(
      raw.runes.map((rune) => rune >= 0xff01 && rune <= 0xff5e ? rune - 0xfee0 : rune),
    ).trim().toLowerCase();
    final stripped = folded.replaceFirst(_revisionSuffix, '').trim();
    final label = _wrapped.firstMatch(stripped)?.group(1) ?? stripped;
    if (BdripParser.isNonGroupLabel(label)) return null;
    final group = label.replaceAll(_separators, '');
    return _unknown.contains(group) ? null : group;
  }
}
