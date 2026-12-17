import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import 'detail_manual_edits.dart';

/// 抽帧时选中的分集、文件与媒体源。按物理身份复用缓存，改标题或评分不需要重新抽帧。
final class DetailFrameSource {
  DetailFrameSource._(this.work, this.episode, this.variant, this.source);

  /// 抽帧请求所依据的作品。
  final Work work;

  /// 抽帧请求所依据的逻辑集。
  final Episode episode;

  /// 实际用于抽帧的物理文件。
  final MediaVariant variant;

  /// 读取该文件所用媒体源。
  final MediaSource source;

  /// 不使用账户、地址或片名作为文件名。
  late final String cacheKey = jsonEncode([
    work.id,
    work.tmdbId,
    work.tmdbMediaType?.name,
    work.bangumiId,
    work.matchedSeason,
    episode.id,
    episode.seasonNumber,
    episode.episodeNumber,
    episode.episodeNumberEnd,
    variant.id,
    variant.relativePath,
    variant.fileSize,
    variant.remoteFileId,
    source.id,
    source.kind.name,
    source.location,
    source.username,
  ]);

  /// 原图的来源是否仍与已保存的自动剧照一致。
  bool get needsStill {
    final path = episode.stillPath?.trim() ?? '';
    if (path.isEmpty || VideoFrameSamplePlan.isLegacyAutoEpisodeStillPath(path)) {
      return true;
    }
    final name = p.basename(path);
    if (!name.startsWith('video_still_v2_src_')) return false;
    final expected = PhotosStorage.videoFrameName(cacheKey, backdrop: false, webp: name.endsWith('.webp'));
    return name != expected && !name.startsWith('${p.basenameWithoutExtension(expected)}_pick_');
  }

  /// 默认只选正片，手动补图显式指定特典。相同大小用稳定的主键裁定。
  static List<DetailFrameSource> select(
    Work work,
    List<Episode> episodes,
    List<MediaVariant> variants,
    Map<String, MediaSource> sources, {
    EpisodeCategory category = EpisodeCategory.main,
  }) {
    final chosen = <String, MediaVariant>{};
    for (final v in variants) {
      final id = v.episodeId;
      if (v.workId != work.id ||
          id == null ||
          v.assetKind != AssetKind.video ||
          sources[v.sourceId]?.id != v.sourceId) {
        continue;
      }
      final previous = chosen[id];
      if (previous == null ||
          v.fileSize > previous.fileSize ||
          (v.fileSize == previous.fileSize && v.id.compareTo(previous.id) < 0)) {
        chosen[id] = v;
      }
    }
    return [
      for (final ep in episodes)
        if (ep.workId == work.id && ep.category == category)
          if (chosen[ep.id] case final variant?) DetailFrameSource._(work, ep, variant, sources[variant.sourceId]!),
    ];
  }

  /// 当前自动背景已不属于任何正片来源，后续可从当前视频重新获取。
  static bool staleBackdrop(Work work, List<DetailFrameSource> inputs) {
    final name = p.basename(work.backdropPath ?? '');
    return !work.backdropLocked &&
        inputs.isNotEmpty &&
        name.startsWith('video_frame_auto_v2_src_') &&
        !inputs.any(
          (item) => PhotosStorage.videoFrameName(item.cacheKey, backdrop: true, webp: name.endsWith('.webp')) == name,
        );
  }
}

/// 已完成磁盘写入的画面。剧照或背景可以独立缺省。
typedef DetailPreparedFrame = ({DetailFrameSource input, String? still, String? backdrop});

/// 仅提交仍属于当前文件的结果。网络、视频解码和文件操作均在事务外执行。
Future<({bool backdrop, List<(String?, String)> stills})> commitDetailFrames({
  required LibraryRepository repository,
  required Work work,
  required List<DetailPreparedFrame> frames,
  required bool Function() cancelled,
}) async {
  const empty = (backdrop: false, stills: <(String?, String)>[]);
  if (frames.isEmpty || cancelled()) return empty;
  return repository.runInTransaction(() async {
    final now = await repository.findWorkById(work.id);
    if (now == null || cancelled()) return empty;
    WorkResetField.verifyArtwork(work, now, const {});
    final eps = {
      for (final ep in await repository.getEpisodesByIds([for (final f in frames) f.input.episode.id])) ep.id: ep,
    };
    final variants = {
      for (final v in await repository.getVariantsByIds([for (final f in frames) f.input.variant.id])) v.id: v,
    };
    final sources = {
      for (final id in frames.map((f) => f.input.source.id).toSet()) id: await repository.findSourceById(id),
    };
    final edits = <Episode>[];
    final stills = <(String?, String)>[];
    String? backdrop;
    for (final frame in frames) {
      final item = frame.input;
      final ep = eps[item.episode.id];
      if (ep == null ||
          !DetailManualEdits.sameMapping(item.episode, ep) ||
          !item.variant.hasSameScanIdentity(variants[item.variant.id]) ||
          !item.source.hasSameConnection(sources[item.source.id])) {
        continue;
      }
      if (frame.still != null &&
          ep.stillPath == item.episode.stillPath &&
          (item.needsStill || VideoFrameSamplePlan.isAutoExtractedStillPath(ep.stillPath))) {
        edits.add(ep.copyWith(stillPath: frame.still));
        stills.add((ep.stillPath, frame.still!));
      }
      if (!now.backdropLocked &&
          now.backdropPath == work.backdropPath &&
          (now.posterPath?.trim().isEmpty ?? true) &&
          (now.bangumiPosterPath?.trim().isEmpty ?? true)) {
        backdrop ??= frame.backdrop;
      }
    }
    if (cancelled()) return empty;
    if (backdrop != null) {
      await repository.upsertWork(now.copyWith(backdropPath: backdrop), expected: now);
    }
    if (edits.isNotEmpty) await repository.upsertEpisodesBatch(edits);
    return (backdrop: backdrop != null, stills: stills);
  });
}

/// 只检查受管缩略图目录中的自动剧照。大量分集的磁盘检查在后台执行。
Future<Set<String>> missingVideoStills(String directory, Set<String> names) {
  return Isolate.run(
    () => {
      for (final name in names)
        if (!isReadableVideoFrame(File(p.join(directory, name)))) name,
    },
  );
}

/// 校验本机生成的图片头和结尾，避免残缺文件被反复作为有效缓存引用。
bool isReadableVideoFrame(File file) {
  try {
    if (FileSystemEntity.typeSync(file.path, followLinks: false) != FileSystemEntityType.file) {
      return false;
    }
    final handle = file.openSync();
    try {
      final length = handle.lengthSync();
      final header = handle.readSync(32);
      if (ImageHeaderParser.parseDimensions(header) == null) return false;
      if (PhotosStorage.detectImageExtension(header) == '.webp') {
        final data = ByteData.sublistView(header);
        final size = data.getUint32(16, Endian.little);
        return length >= 26 &&
            data.getUint32(4, Endian.little) == length - 8 &&
            String.fromCharCodes(header, 12, 16) == 'VP8L' &&
            size + size % 2 + 20 == length;
      }
      if (length < 45) return false;
      handle.setPositionSync(length - 8);
      return String.fromCharCodes(handle.readSync(4)) == 'IEND';
    } finally {
      handle.closeSync();
    }
  } on FileSystemException {
    return false;
  }
}
