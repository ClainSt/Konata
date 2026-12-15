/// 同一来源的显式别名可以传递。两个来源之间只接受双向唯一的对应，
/// 避免同一番组编号串联不同季，或同一季串联两个独立番组。
final class SyncWorkAliases {
  final _parent = <String, String>{};
  final _links = <(String, String)>{};
  late final _partners = _indexPartners();

  void register(String primary, List<String> secondary) {
    if (secondary.isEmpty) return;
    String? tmdb = primary.startsWith('tmdb:') ? primary : null;
    String? bgm = primary.startsWith('bgm:') ? primary : null;
    for (final key in secondary) {
      if (key.startsWith('tmdb:')) {
        _join(tmdb ??= key, key);
      } else if (key.startsWith('bgm:')) {
        _join(bgm ??= key, key);
      }
    }
    if (tmdb != null && bgm != null) _links.add((tmdb, bgm));
  }

  Map<String, String> _indexPartners() {
    final partners = <String, String>{};
    void link(String a, String b) {
      final old = partners[a];
      partners[a] = old == null || old == b ? b : '';
    }

    for (final (left, right) in _links) {
      final a = _find(left), b = _find(right);
      link(a, b);
      link(b, a);
    }
    return partners;
  }

  /// 两边的编号均有歧义时保留完整组合，只在本轮分组使用第二个键。
  (String, String?) resolve(String primary, List<String> secondary) {
    String? tmdb = primary.startsWith('tmdb:') ? primary : null;
    String? bgm = primary.startsWith('bgm:') ? primary : null;
    for (final key in secondary) {
      if (key.startsWith('tmdb:')) tmdb ??= key;
      if (key.startsWith('bgm:')) bgm ??= key;
    }
    if (tmdb == null && bgm == null) return (primary, null);
    if (tmdb != null) tmdb = _find(tmdb);
    if (bgm != null) bgm = _find(bgm);
    if (tmdb != null && bgm != null) {
      if (_partners[tmdb] != '') return (tmdb, null);
      if (_partners[bgm] != '') return (bgm, null);
      return (tmdb, bgm);
    }
    if (tmdb != null) return (tmdb, null);
    final other = _partners[bgm];
    return (other != null && _partners[other] == bgm ? other : bgm!, null);
  }

  void _join(String a, String b) {
    if (a == b) return;
    final first = _find(a), second = _find(b);
    if (first != second) _parent[second] = first;
  }

  // 路径折半，长别名链不占用递归栈。
  String _find(String key) {
    var current = key;
    while (true) {
      final next = _parent[current];
      if (next == null) return current;
      final upper = _parent[next];
      if (upper == null) return next;
      _parent[current] = upper;
      current = upper;
    }
  }
}
