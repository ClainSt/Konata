part of 'audio_playback_controller.dart';

/// 保存建队时的文件归属。共享专辑允许展示作品与文件的实际归属作品不同。
final class _AudioPlaybackBinding {
  _AudioPlaybackBinding(
    this.library,
    this.workId,
    List<MediaVariantRecord> files,
  ) {
    for (final file in files) {
      if (file.isDeleted || file.assetKind != AssetKind.cdAlbum) continue;
      _files[file.id] = file;
      if (AudioPlaybackQueueBuilder.isCueManifestPath(file.relativePath)) {
        _cues[(
              file.sourceId,
              AudioPlaybackQueueBuilder.normalizeQueuePath(file.relativePath),
            )] =
            file;
      }
    }
  }

  final LibraryDatabase library;
  final WorkId workId;
  final _files = <VariantId, MediaVariantRecord>{};
  final _cues = <(SourceId, String), MediaVariantRecord>{};
  final _checked = <VariantId, bool>{};
  final _sources = <SourceId, MediaSourceRecord?>{};
  final _works = <WorkId, bool>{};
  int? _revision;

  bool _live(WorkId id) => _works[id] ??= library.works.findById(id) != null;

  bool _sameFile(MediaVariantRecord original) {
    final current = library.mediaVariants.findById(original.id);
    return current != null &&
        current.assetKind == AssetKind.cdAlbum &&
        current.workId == original.workId &&
        _live(current.workId) &&
        current.sourceId == original.sourceId &&
        current.relativePath == original.relativePath &&
        current.fileSize == original.fileSize &&
        current.remoteFileId == original.remoteFileId;
  }

  /// 仅在媒体库变化后重查已验证的文件。已确认失效的旧绑定不再写回。
  bool accepts(AudioQueueItem item) {
    if (library.engine.isClosed || item.workId != workId) return false;
    final revision = library.engine.changeBus.revision;
    if (revision != _revision) {
      _checked.removeWhere((_, valid) => valid);
      _sources.clear();
      _works.clear();
      _revision = revision;
    }
    final original = _files[item.variantId];
    if (original == null ||
        original.sourceId != item.sourceId ||
        !_live(workId)) {
      return false;
    }
    final source = _sources[item.sourceId] ??= library.mediaSources.findById(
      item.sourceId,
    );
    if (source == null ||
        source.kind != item.source.kind ||
        source.location != item.source.location ||
        source.username != item.source.username) {
      return false;
    }
    if (!(_checked[original.id] ??= _sameFile(original))) return false;
    if (item.entryVariantId != item.variantId) {
      final header = _files[item.entryVariantId];
      if (header == null || !(_checked[header.id] ??= _sameFile(header))) {
        return false;
      }
    }

    // 孤立清单的虚拟轨与索引共用编号，真实音频路径由清单提供。
    final path = item.cueSheetPath;
    if (path == null || !item.isCueTrack) return true;
    final cue =
        _cues[(
          item.sourceId,
          AudioPlaybackQueueBuilder.normalizeQueuePath(path),
        )];
    return cue != null && (_checked[cue.id] ??= _sameFile(cue));
  }
}
