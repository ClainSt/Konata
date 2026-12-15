import 'dart:io';
import 'dart:typed_data';

import 'package:engine_playback/engine_playback.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart'
    show KonataThumbnailByteLru;
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import 'audio_playback_models.dart';
import 'smart_cover_alignment.dart';

/// 曲目辅助资产（封面、随附/内嵌歌词文本与容器内嵌曲目标签）解析结果。
class ResolvedTrackAuxiliaryResult {
  /// 构造曲目辅助资产解析结果。
  const ResolvedTrackAuxiliaryResult({
    required this.cover,
    this.coverBytes,
    this.coverCacheKey,
    this.extractedLyricsText,
    this.metadataTitle,
    this.metadataArtist,
    this.metadataAlbum,
    this.metadataDurationSeconds,
    this.siblings = const [],
  });

  /// 对外渲染用封面源对象。
  final AudioCoverSource cover;

  /// 若存在本地或内嵌可用封面字节，透传供流光配色与构图裁剪使用。
  final Uint8List? coverBytes;

  /// 封面对应的确定性缓存键（供色板与构图裁剪去重）。
  final String? coverCacheKey;

  /// 若探测到随附 `.lrc` 或内嵌歌词，以标准 LRC 或纯文本透传给歌词端口。
  final String? extractedLyricsText;

  /// 从容器头部提取的内嵌曲名。
  final String? metadataTitle;

  /// 从容器头部提取的内嵌演唱者。
  final String? metadataArtist;

  /// 从容器头部提取的内嵌专辑名。
  final String? metadataAlbum;

  /// 从容器头部提取的精确曲目时长（秒）。
  final double? metadataDurationSeconds;

  /// 同目录扫描缓存（用于下一次切歌避免重复目录枚举）。
  final List<RemoteEntry> siblings;
}

/// 专辑封面与音频附属资源管理服务（零状态框架依赖）。
///
/// 遵循三级封面回退序：`内嵌音频封面` -> `专辑目录封面` -> `作品托管海报 / 空占位`，
/// 并通过内存 LRU 与可选 `PhotosStorage` 磁盘缓存避免反复跨网关读取字节流。
class AudioPlaybackAssets {
  /// 未命中本机海报时使用宿主已有的受管图片加载器。
  AudioPlaybackAssets({this.posterLoader, this.legacyDecoder});

  final Future<Uint8List?> Function(String path, String workId)? posterLoader;
  final LegacyCodePageDecoder? legacyDecoder;
  final Map<String, Future<Uint8List?>> _posterCropsInFlight = {};

  /// 图片同时按张数和底层缓冲区大小计费，目录清单另设总条目预算。
  static const int maxMemoryCacheEntries = 48;
  final _coverMemoryCache = KonataThumbnailByteLru(
    maxEntries: maxMemoryCacheEntries,
    maxBytesPerEntry: 8 * 1024 * 1024,
  );
  final _directories = _AlbumDirectories();
  final _tracksUsingFolder = <String>{};
  MediaSourceGatewayFactoryPort? _activeFactory;
  Object? _session;
  int _generation = 0;
  ({Object session, CueAudioHeaderBuffer header})? _cueBuffer;
  final Map<
    ({
      int generation,
      String coverKey,
      CueAudioHeaderBuffer? header,
      bool probeLyrics,
      String? lyricItemId,
      String? cueTrackTitle,
    }),
    Future<ResolvedTrackAuxiliaryResult>
  >
  _inFlightAuxiliary = {};

  /// 构建或读取指定曲目的封面与内嵌/随附歌词资源。
  /// 仅指定物理会话时跨分轨复用母轨首段，更换物理文件或重开会话须更换标识。
  Future<ResolvedTrackAuxiliaryResult> resolveTrackAuxiliary({
    required AudioQueueItem item,
    required MediaSourceGatewayFactoryPort gatewayFactory,
    PhotosStorage? photosStorage,
    ArtworkCacheStore? artworkCacheStore,
    bool probeLyrics = true,
    Object? physicalSession,
  }) {
    final memKey = _buildCoverMemoryKey(item);
    // 工厂切换可能刷新账户授权，不能把旧实例正在读取的清单当作当前结果。
    if (!identical(_activeFactory, gatewayFactory)) {
      if (_activeFactory != null) clearCaches();
      _activeFactory = gatewayFactory;
    }
    if (physicalSession != null && physicalSession != _session) {
      _generation++;
      _session = physicalSession;
      _cueBuffer = null;
    }
    CueAudioHeaderBuffer? header;
    if (item.isCueTrack && physicalSession != null) {
      final current = _cueBuffer;
      if (current != null &&
          current.session == physicalSession &&
          current.header.matches(item.source, item.variant, gatewayFactory)) {
        header = current.header;
      } else {
        header = CueAudioHeaderBuffer(
          source: item.source,
          variant: item.variant,
          gatewayFactory: gatewayFactory,
        );
        _cueBuffer = (session: physicalSession, header: header);
      }
    } else if (physicalSession != null) {
      _cueBuffer = null;
    }
    // 封面按物理文件共享，但歌词提取依赖逻辑曲目及 CUE 曲名。
    // 不同分轨不得共用含歌词的在途结果，同轨重复请求仍可去重。
    final inflightKey = (
      generation: _generation,
      coverKey: memKey,
      header: header,
      probeLyrics: probeLyrics,
      lyricItemId: probeLyrics ? item.itemId : null,
      cueTrackTitle: probeLyrics ? item.cueTrackTitle : null,
    );
    final pending = _inFlightAuxiliary[inflightKey];
    if (pending != null) return pending;

    final future =
        _resolveInternal(
          generation: _generation,
          item: item,
          memKey: memKey,
          cueHeader: header,
          gatewayFactory: gatewayFactory,
          photosStorage: photosStorage,
          artworkCacheStore: artworkCacheStore,
          probeLyrics: probeLyrics,
        ).whenComplete(() {
          _inFlightAuxiliary.remove(inflightKey);
        });
    _inFlightAuxiliary[inflightKey] = future;
    return future;
  }

  /// 读取并在需要时将作品托管海报或本地自定义图片字节拉入内存，用于无法直接展示网络图时的兜底。
  Future<Uint8List?> resolveManagedPosterBytes({
    required AudioQueueItem item,
    PhotosStorage? photosStorage,
    ArtworkCacheStore? artworkCacheStore,
  }) async {
    final posterRef = item.posterRef;
    if (posterRef is LocalCustomArtworkRef) {
      final path = posterRef.localPath.trim();
      if (path.isNotEmpty) {
        try {
          final file = File(path);
          if (file.existsSync()) {
            final bytes = await file.readAsBytes();
            if (bytes.isNotEmpty) return bytes;
          }
        } catch (_) {}
      }
      if (photosStorage != null && path.isNotEmpty) {
        try {
          final bytes = await photosStorage.readLocalWorkFile(
            workId: item.workId.value,
            subfolder: PhotoSubfolder.posters,
            fileName: p.basename(path),
          );
          if (bytes != null && bytes.isNotEmpty) return bytes;
        } catch (_) {}
      }
    }
    if (posterRef is RemoteArtworkRef && artworkCacheStore != null) {
      try {
        final bytes = await artworkCacheStore.read(
          posterRef.uri,
          owner: item.workId.value,
          subfolder: PhotoSubfolder.posters,
        );
        if (bytes != null && bytes.isNotEmpty) return bytes;
      } catch (_) {}
    }
    if (photosStorage != null && posterRef is RemoteArtworkRef) {
      try {
        final bytes = await photosStorage.readArtwork(
          workId: item.workId.value,
          subfolder: PhotoSubfolder.posters,
          cacheKey: posterRef.uri,
        );
        if (bytes != null && bytes.isNotEmpty) return bytes;
      } catch (_) {}
    }
    final fallback = item.posterFallback?.trim() ?? '';
    if (fallback.isNotEmpty) {
      try {
        final file = File(fallback);
        if (file.existsSync()) {
          final bytes = await file.readAsBytes();
          if (bytes.isNotEmpty) return bytes;
        }
      } catch (_) {}
    }
    final loader = posterLoader;
    if (loader != null) {
      final candidates = <String>{
        if (posterRef is RemoteArtworkRef) posterRef.uri,
        if (fallback.isNotEmpty) fallback,
      };
      for (final candidate in candidates) {
        final uri = Uri.tryParse(candidate);
        if (uri == null ||
            (uri.hasScheme && uri.scheme != 'http' && uri.scheme != 'https')) {
          continue;
        }
        try {
          final bytes = await loader(candidate, item.workId.value);
          if (bytes != null && bytes.isNotEmpty) return bytes;
        } catch (_) {}
      }
    }
    return null;
  }

  /// 加载并解析 `.cue` 清单文件（自动使用 Windows 本地代码页回退以兼容日语/中文旧清单）。
  Future<CueSheet?> loadCueSheet({
    required MediaSourceView source,
    required String cueRelativePath,
    required MediaSourceGatewayFactoryPort gatewayFactory,
    int? knownFileSize,
  }) {
    return AudioAssetExtractor.loadCueSheet(
      source: source,
      cueRelativePath: cueRelativePath,
      gatewayFactory: gatewayFactory,
      knownFileSize: knownFileSize,
      legacyDecoder: legacyDecoder,
    );
  }

  /// 清空内存图片与目录项缓存。
  void clearCaches() {
    _coverMemoryCache.clear();
    _directories.clear();
    _tracksUsingFolder.clear();
    releaseCueHeader();
  }

  /// 停止播放或切换到普通音轨时立即释放当前母轨的首段。
  void releaseCueHeader() {
    _generation++;
    _session = null;
    _cueBuffer = null;
  }

  Future<ResolvedTrackAuxiliaryResult> _resolveInternal({
    required int generation,
    required AudioQueueItem item,
    required String memKey,
    required CueAudioHeaderBuffer? cueHeader,
    required MediaSourceGatewayFactoryPort gatewayFactory,
    PhotosStorage? photosStorage,
    ArtworkCacheStore? artworkCacheStore,
    required bool probeLyrics,
  }) async {
    // 允许旧请求返回给原调用方，但切换母轨或清缓存后不能把旧目录和封面写回。
    bool canPublish() =>
        generation == _generation &&
        (cueHeader == null || identical(cueHeader, _cueBuffer?.header));

    Future<Uint8List?> readCover(Object key, String diskKey) async {
      final hit = _coverMemoryCache.get(key);
      if (hit != null || photosStorage == null) return hit;
      try {
        final bytes = await photosStorage.readArtwork(
          workId: item.workId.value,
          subfolder: PhotoSubfolder.thumbnails,
          cacheKey: diskKey,
          title: item.album,
        );
        if (bytes != null && bytes.isNotEmpty) {
          if (canPublish()) _coverMemoryCache.put(key, bytes);
          return bytes;
        }
      } catch (_) {
        // 读取本地缓存失败时继续按来源探测。
      }
      return null;
    }

    var cachedCover = await readCover(memKey, memKey);
    var resolvedKey = memKey;
    final albumKey = CdArtworkCacheKeys.album(
      source: item.source,
      relativePath: item.variant.relativePath,
    );
    final albumSlot = (item.workId.value, albumKey);
    final folder = cachedCover == null
        ? await readCover(albumSlot, albumKey)
        : null;
    // 只跳过已经探测过的物理曲目，新曲目仍须独立读取内嵌封面与歌词。
    if (folder != null && _tracksUsingFolder.contains(memKey)) {
      cachedCover = folder;
      resolvedKey = albumKey;
    }
    final needNetworkProbe = cachedCover == null || probeLyrics;
    String? extractedLyrics;
    String? metadataTitle;
    String? metadataArtist;
    String? metadataAlbum;
    double? metadataDurationSeconds;
    List<RemoteEntry> siblings = const [];

    if (needNetworkProbe &&
        p.extension(item.relativePath).toLowerCase() != '.cue') {
      final dirKey = _buildDirCacheKey(item);
      final cachedSiblings = _directories.get(dirKey);
      try {
        final aux = await AudioAssetExtractor.loadTrackAuxiliaryAssets(
          source: item.source,
          variant: item.variant,
          gatewayFactory: gatewayFactory,
          cueTrackTitle: item.cueTrackTitle,
          cueHeader: cueHeader,
          probeEmbeddedCover: cachedCover == null,
          probeEmbeddedLyrics: probeLyrics,
          probeEmbeddedTags: true,
          probeFolderCover: cachedCover == null && folder == null,
          cachedSiblings: cachedSiblings,
          legacyDecoder: legacyDecoder,
        );
        metadataTitle = aux.metadataTitle;
        metadataArtist = aux.metadataArtist;
        metadataAlbum = aux.metadataAlbum;
        metadataDurationSeconds = aux.metadataDurationSeconds;
        siblings =
            cachedSiblings ??
            List<RemoteEntry>.unmodifiable(aux.siblings ?? const []);
        if (cachedSiblings == null && siblings.isNotEmpty && canPublish()) {
          _directories.put(dirKey, siblings);
        }
        final resolvedBytes = aux.embeddedCover ?? folder ?? aux.folderCover;
        if (cachedCover == null &&
            resolvedBytes != null &&
            resolvedBytes.isNotEmpty) {
          cachedCover = resolvedBytes;
          final embedded = aux.embeddedCover != null;
          if (!embedded) resolvedKey = albumKey;
          if (canPublish()) {
            _coverMemoryCache.put(embedded ? memKey : albumSlot, resolvedBytes);
            _tracksUsingFolder.remove(memKey);
            if (!embedded) {
              _tracksUsingFolder.add(memKey);
              if (_tracksUsingFolder.length > maxMemoryCacheEntries) {
                _tracksUsingFolder.remove(_tracksUsingFolder.first);
              }
            }
          }
          if (photosStorage != null &&
              canPublish() &&
              (embedded || folder == null)) {
            try {
              await photosStorage.writeArtwork(
                workId: item.workId.value,
                subfolder: PhotoSubfolder.thumbnails,
                cacheKey: resolvedKey,
                bytes: resolvedBytes,
                extension: _guessImageExtension(resolvedBytes),
                title: item.album,
              );
            } catch (_) {
              // 不阻断当前歌曲的封面显示。
            }
          }
        }
        if (probeLyrics) {
          extractedLyrics = aux.lyricsText;
        }
      } catch (_) {
        // 单轨探测失败时保留已读取的目录图。
      }
    }
    if (cachedCover == null && folder != null) {
      cachedCover = folder;
      resolvedKey = albumKey;
    }

    ResolvedTrackAuxiliaryResult buildResult(
      AudioCoverSource cover, {
      Uint8List? coverBytes,
      String? coverCacheKey,
    }) {
      return ResolvedTrackAuxiliaryResult(
        cover: cover,
        coverBytes: coverBytes,
        coverCacheKey: coverCacheKey,
        extractedLyricsText: extractedLyrics,
        metadataTitle: metadataTitle,
        metadataArtist: metadataArtist,
        metadataAlbum: metadataAlbum,
        metadataDurationSeconds: metadataDurationSeconds,
        siblings: siblings,
      );
    }

    if (cachedCover != null && cachedCover.isNotEmpty) {
      return buildResult(
        MemoryAudioCover(cachedCover),
        coverBytes: cachedCover,
        coverCacheKey: resolvedKey,
      );
    }

    final fallbackPosterBytes = await resolveManagedPosterBytes(
      item: item,
      photosStorage: photosStorage,
      artworkCacheStore: artworkCacheStore,
    );
    if (fallbackPosterBytes != null && fallbackPosterBytes.isNotEmpty) {
      // 作品海报的内容变化与音轨专属封面分开缓存，不把衍生图写回原海报。
      final key =
          'poster-square::${item.workId.value}::${fallbackPosterBytes.length}::${Object.hashAll(fallbackPosterBytes)}';
      final square =
          _coverMemoryCache.get(key) ??
          await (_posterCropsInFlight[key] ??=
              SmartCoverFraming.cropPosterToSquare(
                fallbackPosterBytes,
              ).whenComplete(() {
                _posterCropsInFlight.remove(key);
              }));
      if (square != null && square.isNotEmpty) {
        if (canPublish()) _coverMemoryCache.put(key, square);
        return buildResult(
          MemoryAudioCover(square),
          coverBytes: square,
          coverCacheKey: key,
        );
      }
    }

    if (item.posterRef != null ||
        (item.posterFallback != null &&
            item.posterFallback!.trim().isNotEmpty)) {
      return buildResult(
        ManagedPosterAudioCover(
          artworkRef: item.posterRef,
          fallbackUrl: item.posterFallback,
        ),
      );
    }

    return buildResult(const EmptyAudioCover());
  }

  static String _buildCoverMemoryKey(AudioQueueItem item) =>
      CdArtworkCacheKeys.track(source: item.source, variant: item.variant);

  static String _buildDirCacheKey(AudioQueueItem item) =>
      CdArtworkCacheKeys.directory(
        source: item.source,
        relativePath: item.variant.relativePath,
      );

  static String _guessImageExtension(Uint8List bytes) {
    if (bytes.length >= 4 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return '.png';
    }
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45) {
      return '.webp';
    }
    return '.jpg';
  }
}

/// 仅复用近期访问的专辑目录，频繁切歌不延长清单本身的有效期。
final class _AlbumDirectories {
  static const _maxEntries = 8192;
  static const _maxAlbums = 48;
  static const _ttl = Duration(minutes: 3);
  final _entries = <String, ({List<RemoteEntry> files, Duration expires})>{};
  final _clock = Stopwatch()..start();
  int _count = 0;

  List<RemoteEntry>? get(String key) {
    final hit = _entries.remove(key);
    if (hit == null) return null;
    if (hit.expires <= _clock.elapsed) {
      _count -= hit.files.length;
      return null;
    }
    _entries[key] = hit;
    return hit.files;
  }

  void put(String key, List<RemoteEntry> files) {
    _count -= _entries.remove(key)?.files.length ?? 0;
    if (files.length > _maxEntries) return;
    while (_count + files.length > _maxEntries ||
        _entries.length >= _maxAlbums) {
      _count -= _entries.remove(_entries.keys.first)!.files.length;
    }
    _entries[key] = (files: files, expires: _clock.elapsed + _ttl);
    _count += files.length;
  }

  void clear() {
    _entries.clear();
    _count = 0;
  }
}
