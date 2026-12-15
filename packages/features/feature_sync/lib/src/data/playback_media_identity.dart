import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import 'sync_models.dart';

/// 在播放键中区分同号特典、不同专辑同名曲目。只同步摘要，不写入原始目录。
abstract final class PlaybackMediaIdentity {
  static final _suffix = RegExp(r'::(?:album|extra)=[a-f0-9]{32}$');
  static final _disc = RegExp(
    r'^(?:disc|cd|disk)\s*\d+$',
    caseSensitive: false,
  );

  static String suffix(String? key) {
    if (key == null || !key.contains('=')) return '';
    return _suffix.firstMatch(key)?.group(0) ?? '';
  }

  static String _digest(String value) =>
      sha256.convert(utf8.encode(value)).toString().substring(0, 32);

  static String audio(String relativePath) {
    final path = relativePath.replaceAll('\\', '/');
    final dir = p.posix.dirname(path);
    var album = p.posix.basename(dir);
    if (_disc.hasMatch(album)) {
      album = '${p.posix.basename(p.posix.dirname(dir))}/$album';
    }
    final stem = p.posix.basenameWithoutExtension(path);
    return '::album=${_digest('$album/$stem')}';
  }

  static String video(EpisodeRecord episode) {
    if (episode.category != EpisodeCategory.extra) return '';
    final title = SyncSanitizer.normalizeTitleKey(episode.title ?? '');
    final kind = episode.extraType?.name ?? '';
    return '::extra=${_digest('$kind/$title')}';
  }
}
