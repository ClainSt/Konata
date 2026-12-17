import 'package:konata_contracts/konata_contracts.dart';

import 'fanart_models.dart';

/// 作品艺术图路径与强类型 [ArtworkRef] 的双向映射工具。
///
/// 统一处理 TMDB 相对路径/URL、Bangumi 封面 URL、Fanart 高清图 URL
/// 以及本机自定义图片或文件夹封面到 `konata_contracts` 契约引用的无损转换。
abstract final class ArtworkRefCodec {
  /// 当用户仅锁定空槽位（例如锁定无图/纯文字徽标兜底）时写入的本机占位路径标识。
  static const String lockedEmptySentinel = 'konata://locked-empty';

  /// 将存储/刮削阶段的字符串路径与锁定标记编码为 [ArtworkRef]。
  static ArtworkRef? fromPath(String? path, {bool locked = false, ArtworkSource? explicitSource}) {
    final trimmed = path?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      if (!locked) return null;
      return const ArtworkRef.localCustom(localPath: lockedEmptySentinel, locked: true);
    }
    if (explicitSource != null && !_isLocalCoverScheme(trimmed)) {
      return ArtworkRef.remote(source: explicitSource, uri: trimmed, locked: locked);
    }
    final inferred = inferRemoteSource(trimmed);
    if (inferred != null) {
      return ArtworkRef.remote(source: inferred, uri: trimmed, locked: locked);
    }
    return ArtworkRef.localCustom(localPath: trimmed, locked: locked);
  }

  /// 从 [ArtworkRef] 提取对应的远程 URI 或本机自定义路径；锁定空槽位占位还原为 `null`。
  static String? toPath(ArtworkRef? ref) {
    return switch (ref) {
      RemoteArtworkRef(:final uri) => uri,
      LocalCustomArtworkRef(:final localPath) => localPath == lockedEmptySentinel ? null : localPath,
      null => null,
    };
  }

  /// 从各槽位引用分别还原兼容字段（路径与锁定开关）。
  static ({
    String? posterPath,
    bool posterLocked,
    String? backdropPath,
    bool backdropLocked,
    String? portraitBackdropPath,
    bool portraitBackdropLocked,
    String? logoPath,
    bool logoLocked,
  })
  unpackWorkArtworks({
    ArtworkRef? posterRef,
    ArtworkRef? backdropRef,
    ArtworkRef? portraitBackdropRef,
    ArtworkRef? logoRef,
  }) {
    return (
      posterPath: toPath(posterRef),
      posterLocked: posterRef?.locked ?? false,
      backdropPath: toPath(backdropRef),
      backdropLocked: backdropRef?.locked ?? false,
      portraitBackdropPath: toPath(portraitBackdropRef),
      portraitBackdropLocked: portraitBackdropRef?.locked ?? false,
      logoPath: toPath(logoRef),
      logoLocked: logoRef?.locked ?? false,
    );
  }

  /// 仅比较图片身份，保留实际加载路径。不同尺寸的同一张原图共用标识。
  static String imageKey(String? path) {
    final raw = path?.trim() ?? '';
    if (!raw.startsWith('http')) return raw;
    final uri = Uri.tryParse(raw);
    if (uri == null) return raw;
    if (uri.host == 'image.tmdb.org' && uri.path.startsWith('/t/p/') && uri.pathSegments.length == 4) {
      return '/${uri.pathSegments.last}';
    }
    if (uri.host.endsWith('.fanart.tv') || uri.host == 'fanart.tv') return FanartUrlHelper.toOriginalUrl(raw);
    return raw;
  }

  static final _tmdbImagePath = RegExp(r'^/[a-z0-9_-]+\.(?:jpe?g|png|webp)$', caseSensitive: false);
  static final _imageExtension = RegExp(r'\.(?:jpe?g|png|webp)$', caseSensitive: false);
  static final _bangumiCover = RegExp(r'^/(?:r/\d+(?:x\d+)?/)?pic/cover/');

  static final _unsafePoster = RegExp(r'[\x00-\x1f\x7f?#@]');

  /// 异机自动补图仅接受已知图源的公开路径。忽略损坏的旧地址和带签名的临时链接。
  static String? portablePosterPath(String? raw) {
    final path = raw?.trim();
    if (path == null || _unsafePoster.hasMatch(path)) return null;
    try {
      return isKnownRemotePath(path) ? path : null;
    } on FormatException {
      return null;
    }
  }

  /// 允许自动替换前，仅认图片服务已知路径。旧库读取时的宽松来源推断不能用作覆盖依据。
  static bool isKnownRemotePath(String? path) {
    final raw = path?.trim() ?? '';
    if (raw.isEmpty || raw.contains(r'\')) return false;
    if (raw.startsWith('/')) return _tmdbImagePath.hasMatch(raw);
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        (uri.scheme != 'https' && uri.scheme != 'http') ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        !_imageExtension.hasMatch(uri.path)) {
      return false;
    }
    return switch (uri.host) {
      'image.tmdb.org' => uri.path.startsWith('/t/p/') && uri.pathSegments.length == 4,
      'assets.fanart.tv' => uri.path.startsWith('/fanart/') || uri.path.startsWith('/preview/'),
      'lain.bgm.tv' || 'lain.bangumi.tv' => _bangumiCover.hasMatch(uri.path),
      _ => false,
    };
  }

  /// 根据路径前缀或域名推断远程艺术图来源；非远端路径返回 `null`。
  static ArtworkSource? inferRemoteSource(String path) {
    final trimmed = path.trim();
    if (trimmed.isEmpty || _isLocalCoverScheme(trimmed)) {
      return null;
    }
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('http://') || lower.startsWith('https://')) {
      final host = Uri.tryParse(trimmed)?.host.toLowerCase() ?? '';
      if (host.contains('fanart.tv')) {
        return ArtworkSource.fanart;
      }
      if (host.contains('bgm.tv') || host.contains('bangumi.tv')) {
        return ArtworkSource.bangumi;
      }
      return ArtworkSource.tmdb;
    }
    if (trimmed.startsWith('/') &&
        !trimmed.startsWith('//') &&
        !trimmed.startsWith('/Users/') &&
        !trimmed.startsWith('/home/') &&
        !trimmed.startsWith('/storage/') &&
        !trimmed.startsWith('/var/') &&
        !trimmed.startsWith('/tmp/') &&
        trimmed.indexOf('/', 1) == -1) {
      return ArtworkSource.tmdb;
    }
    return null;
  }

  static bool _isLocalCoverScheme(String value) {
    return value.toLowerCase().startsWith('cover://');
  }
}
