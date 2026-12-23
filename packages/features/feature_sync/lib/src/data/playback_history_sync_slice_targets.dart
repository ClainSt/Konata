part of 'playback_history_sync_slice.dart';

typedef _PlaybackTarget = ({
  SyncPlaybackHistoryItem item,
  WorkId? workId,
  String episodeId,
  String variantId,
  String title,
});

/// 只在本次恢复事务内复用。按库中原顺序保留首个命中，避免同名或跨季时改选版本。
final class _LocalPlaybackTargets {
  _LocalPlaybackTargets(this._library, this._workId, this._audioOnly);

  final LibraryDatabase _library;
  final WorkId _workId;
  final bool _audioOnly;
  late final _variants = _library.mediaVariants.listByWork(_workId, assetKind: _audioOnly ? AssetKind.cdAlbum : null);
  late final _firstVariant = _indexVariants();
  late final _variantEpisodes = {
    for (final variant in _variants)
      if (variant.episodeId != null) variant.id.value: variant.episodeId,
  };

  Map<EpisodeId, String> _indexVariants() {
    final result = <EpisodeId, String>{};
    for (final variant in _variants) {
      final id = variant.episodeId;
      if (id != null) result[id] ??= variant.id.value;
    }
    return result;
  }

  String? matchVideo(SyncPlaybackHistoryItem item, EpisodeId episode) {
    if (item.workId == _workId.value && _variantEpisodes[item.variantId] == episode) {
      return item.variantId;
    }
    return _firstVariant[episode];
  }

  late final _episodes = _indexEpisodes();

  ({
    Map<String, EpisodeRecord> byId,
    Map<(int, int?, String), EpisodeRecord> extras,
    Map<(int, int?), EpisodeRecord> bySeason,
    Map<int, EpisodeRecord> mainByNumber,
    EpisodeRecord? onlyMain,
  })
  _indexEpisodes() {
    final byId = <String, EpisodeRecord>{};
    final extras = <(int, int?, String), EpisodeRecord>{};
    final bySeason = <(int, int?), EpisodeRecord>{};
    final mainByNumber = <int, EpisodeRecord>{};
    EpisodeRecord? onlyMain;
    var count = 0;
    for (final episode in _library.episodes.listByWork(_workId)) {
      byId[episode.id.value] = episode;
      final number = episode.episodeNumber;
      final slot = (episode.seasonNumber, number);
      if (episode.category != EpisodeCategory.main) {
        extras[(episode.seasonNumber, number, PlaybackMediaIdentity.video(episode))] ??= episode;
        bySeason[slot] ??= episode;
        continue;
      }
      if (bySeason[slot]?.category != EpisodeCategory.main) {
        bySeason[slot] = episode;
      }
      count++;
      onlyMain = episode;
      if (number != null) mainByNumber[number] ??= episode;
    }
    return (
      byId: byId,
      extras: extras,
      bySeason: bySeason,
      mainByNumber: mainByNumber,
      onlyMain: count == 1 ? onlyMain : null,
    );
  }

  EpisodeRecord? matchEpisode(SyncPlaybackHistoryItem item) {
    if (item.workId == _workId.value) {
      final exact = _episodes.byId[item.episodeId];
      if (exact != null) return exact;
    }
    final number = item.episodeNumber;
    final suffix = PlaybackMediaIdentity.suffix(item.playbackKey);
    if (suffix.startsWith('::extra=')) {
      return _episodes.extras[(item.seasonNumber, number, suffix)];
    }
    return _episodes.bySeason[(item.seasonNumber, number)] ??
        (number == null ? _episodes.onlyMain : _episodes.mainByNumber[number]);
  }

  late final _cds = _audioOnly
      ? _variants
      : [
          for (final v in _variants)
            if (v.assetKind == AssetKind.cdAlbum) v,
        ];
  late final _cdById = {for (final v in _cds) v.id.value: v};
  late final _cdByAlbum = _indexAlbums();

  Map<String, MediaVariantRecord> _indexAlbums() {
    final index = <String, MediaVariantRecord>{};
    for (final cd in _cds) {
      index[PlaybackMediaIdentity.audio(cd.relativePath)] ??= cd;
    }
    return index;
  }

  final _cdByTitle = <String, MediaVariantRecord>{};
  int _nextTitle = 0;

  MediaVariantRecord? matchAudio(SyncPlaybackHistoryItem item) {
    if (_cds.isEmpty) return null;
    if (item.workId == _workId.value) {
      final exact = _cdById[item.variantId];
      if (exact != null) return exact;
    }
    final suffix = PlaybackMediaIdentity.suffix(item.playbackKey);
    // 本机尚未挂载该专辑时保留原轨道，不能改写其他专辑的同名曲目。
    if (suffix.isNotEmpty) return _cdByAlbum[suffix];
    if (_cds.length == 1) return _cds.first;
    final wanted = SyncSanitizer.normalizeTitleKey(item.episodeTitle);
    if (wanted.isEmpty) return null;
    final previous = _cdByTitle[wanted];
    if (previous != null) return previous;
    // 单条历史命中后就停止，后续查询只需处理尚未计算过曲名的文件。
    while (_nextTitle < _cds.length) {
      final v = _cds[_nextTitle++];
      final dot = v.fileName.lastIndexOf('.');
      final name = dot > 0 ? v.fileName.substring(0, dot) : v.fileName;
      final key = SyncSanitizer.normalizeTitleKey(name);
      _cdByTitle[key] ??= v;
      if (key == wanted) return v;
    }
    return null;
  }
}
