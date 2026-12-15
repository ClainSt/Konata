import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 在异步播放或接力前后确认仍指向同一部作品、分集及物理文件。改名和下载海报不打断播放。
final class VideoPlaybackBinding {
  VideoPlaybackBinding({
    required this.library,
    required this.work,
    required this.episode,
    required this.variant,
    required this.source,
  });

  final LibraryDatabase library;
  final WorkRecord work;
  final EpisodeRecord episode;
  final MediaVariantRecord variant;
  final MediaSourceRecord source;
  int? _revision;
  bool _valid = true;

  /// 仅在媒体库写入后再查，发现过期则本次会话的后续回调也不再接收。
  bool get isCurrent {
    if (!_valid || library.engine.isClosed) return false;
    final revision = library.engine.changeBus.revision;
    if (_revision == revision) return true;
    final current = library.episodes.findById(episode.id);
    final file = library.mediaVariants.findById(variant.id);
    final origin = library.mediaSources.findById(source.id);
    // 未编排的独立视频没有实际分集记录，只能使用本文件生成的临时集号。
    final sameEpisode = variant.episodeId == null
        ? current == null && episode.id.value == 'ep:${variant.id.value}'
        : variant.episodeId == episode.id &&
              current != null &&
              current.workId == work.id &&
              current.category == episode.category &&
              current.extraType == episode.extraType &&
              current.seasonNumber == episode.seasonNumber &&
              current.episodeNumber == episode.episodeNumber &&
              current.episodeNumberEnd == episode.episodeNumberEnd;
    _valid =
        library.works.findById(work.id) != null &&
        sameEpisode &&
        episode.workId == work.id &&
        variant.workId == work.id &&
        variant.sourceId == source.id &&
        variant.assetKind == AssetKind.video &&
        file != null &&
        file.assetKind == AssetKind.video &&
        file.workId == work.id &&
        file.episodeId == variant.episodeId &&
        file.sourceId == source.id &&
        file.relativePath == variant.relativePath &&
        file.fileSize == variant.fileSize &&
        file.remoteFileId == variant.remoteFileId &&
        origin != null &&
        origin.kind == source.kind &&
        origin.location == source.location &&
        origin.username == source.username;
    _revision = revision;
    return _valid;
  }
}
