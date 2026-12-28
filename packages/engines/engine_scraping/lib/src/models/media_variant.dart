import 'package:engine_sources/engine_sources.dart' show VideoCopies;
import 'package:konata_contracts/konata_contracts.dart';

export 'package:konata_contracts/konata_contracts.dart' show AssetKind, SupplementaryAssetScope;

/// 物理文件与多版本规格领域实体。
class MediaVariant {
  /// 创建物理版本记录实例。
  const MediaVariant({
    required this.id,
    required this.workId,
    this.episodeId,
    required this.sourceId,
    required this.relativePath,
    required this.fileName,
    required this.fileSize,
    this.remoteFileId,
    this.assetKind = AssetKind.video,
    this.releaseGroup,
    this.subtitleGroup,
    this.videoCodec,
    this.bitDepth,
    this.resolution,
    this.audioCodec,
    this.externalSubtitles = const [],
    this.mappingLocked = false,
    this.workLocked = false,
    this.assetScope = SupplementaryAssetScope.workExclusive,
    this.scopeLocked = false,
  });

  /// 文件记录主键。
  final String id;

  /// 所属作品 ID。
  final String workId;

  /// 关联的逻辑剧集 ID（尚未映射或未分集时可空）。
  final String? episodeId;

  /// 所属媒体源 ID。
  final String sourceId;

  /// 相对于媒体源根目录的路径。
  final String relativePath;

  /// 文件名（含扩展名）。
  final String fileName;

  /// 文件字节大小。
  final int fileSize;

  /// 云盘文件稳定标识；非云盘或未知时为空。
  final String? remoteFileId;

  /// 资产类型（视频 / CD 专辑 / 扫图）。
  final AssetKind assetKind;

  /// 压制组名称（如 `VCB-Studio`、`ANK-Raws`）。
  final String? releaseGroup;

  /// 字幕组名称（如 `澄空学园`、`SweetSub`）。
  final String? subtitleGroup;

  /// 视频编码（如 `HEVC`、`AVC`、`AV1`）。
  final String? videoCodec;

  /// 色深（如 `10bit`、`8bit`）。
  final String? bitDepth;

  /// 分辨率（如 `1080p`、`2160p`）。
  final String? resolution;

  /// 音频编码（如 `FLAC`、`AAC`、`OPUS`）。
  final String? audioCodec;

  /// 关联的外挂字幕相对路径列表。
  final List<String> externalSubtitles;

  /// 该文件到逻辑剧集/特典槽位的映射是否已被人工锁定（防止重扫或刷新重置）。
  final bool mappingLocked;

  /// 该物理文件的作品归属是否已被人工锁定（拆分后重扫或刷新严禁合并回原作品）。
  final bool workLocked;

  /// 该物理文件作为附属资源在系列内的可见范围（独享或全系列共享）。
  final SupplementaryAssetScope assetScope;

  /// 该文件在系列内的可见作用域是否已被人工锁定。
  final bool scopeLocked;

  /// 比较同来源同路径的物理文件特征，不受分集改号、作品归属或另附字幕变更影响。
  bool hasSamePhysicalFile(MediaVariant other) =>
      sourceId == other.sourceId &&
      relativePath == other.relativePath &&
      fileName == other.fileName &&
      remoteFileId == other.remoteFileId &&
      fileSize == other.fileSize &&
      assetKind == other.assetKind;

  /// 远端查询返回时复核文件及归属，保护等待期间移动、重绑或锁定的版本。
  bool hasSameScanIdentity(MediaVariant? other) =>
      other != null &&
      id == other.id &&
      workId == other.workId &&
      episodeId == other.episodeId &&
      hasSamePhysicalFile(other) &&
      hasSameSubtitles(other) &&
      assetScope == other.assetScope &&
      mappingLocked == other.mappingLocked &&
      workLocked == other.workLocked &&
      scopeLocked == other.scopeLocked;

  /// 文件归属未变时，仍须写入本次补齐的压制组、字幕组和编码信息。
  bool hasSameScrapeState(MediaVariant other) =>
      hasSameScanIdentity(other) &&
      releaseGroup == other.releaseGroup &&
      subtitleGroup == other.subtitleGroup &&
      videoCodec == other.videoCodec &&
      bitDepth == other.bitDepth &&
      resolution == other.resolution &&
      audioCodec == other.audioCodec;

  /// 文件扫描和手动匹配都不能覆盖等待期间发生的字幕变更。
  bool hasSameSubtitles(MediaVariant other) {
    final subtitles = other.externalSubtitles;
    if (identical(externalSubtitles, subtitles)) return true;
    if (externalSubtitles.length != subtitles.length) return false;
    for (var i = 0; i < subtitles.length; i++) {
      if (externalSubtitles[i] != subtitles[i]) return false;
    }
    return true;
  }

  /// 只折叠同一作品和同一来源的副本，不跨手动绑定或来源合并。
  static Map<MediaVariant, MediaVariant> copyPairs(Iterable<MediaVariant> values) => VideoCopies.pairs(
    values.where((v) => v.assetKind == AssetKind.video && !v.mappingLocked && !v.workLocked && !v.scopeLocked),
    path: (v) => v.relativePath.replaceAll('\\', '/'),
    size: (v) => v.fileSize,
    source: (v) => (v.sourceId, v.workId),
  );

  /// 原件或同集副本仍在且大小一致时，已清理的冗余项无需报缺。
  static Set<String> coveredCopyIds(Map<MediaVariant, MediaVariant> pairs, int? Function(String path) currentSize) {
    final covered = <String>{};
    for (final pair in pairs.entries) {
      final original = pair.value;
      final copy = pair.key;
      final originalSize = currentSize(original.relativePath);
      final copySize = currentSize(copy.relativePath);
      if (originalSize == original.fileSize && (copySize == null || copySize == copy.fileSize)) {
        covered.add(copy.id);
      } else if (originalSize == null &&
          copySize == copy.fileSize &&
          original.episodeId != null &&
          original.episodeId == copy.episodeId) {
        // 只留下已绑定到同一集的副本时，保留原件的记录，继续处理其他剧集。
        covered.add(original.id);
      }
    }
    // 多份副本只留一份时，其他已移除的同集副本也由它覆盖。顺序不影响结果。
    if (pairs.length > 1 && covered.isNotEmpty) {
      for (final pair in pairs.entries) {
        if (covered.contains(pair.value.id) &&
            pair.key.episodeId == pair.value.episodeId &&
            currentSize(pair.key.relativePath) == null) {
          covered.add(pair.key.id);
        }
      }
    }
    return covered;
  }

  /// 旧库可能已收录下载副本，只在展示时折叠，不触碰物理文件和历史记录。
  static List<MediaVariant> distinctVersions(List<MediaVariant> values) {
    final copies = copyPairs(values);
    return copies.isEmpty ? values : values.where((v) => !copies.containsKey(v)).toList();
  }

  /// 复制并按需替换物理版本字段。
  MediaVariant copyWith({
    String? workId,
    String? episodeId,
    bool clearEpisodeId = false,
    String? relativePath,
    String? fileName,
    int? fileSize,
    String? remoteFileId,
    AssetKind? assetKind,
    List<String>? externalSubtitles,
    bool? mappingLocked,
    bool? workLocked,
    SupplementaryAssetScope? assetScope,
    bool? scopeLocked,
  }) {
    return MediaVariant(
      id: id,
      workId: workId ?? this.workId,
      episodeId: clearEpisodeId ? null : (episodeId ?? this.episodeId),
      sourceId: sourceId,
      relativePath: relativePath ?? this.relativePath,
      fileName: fileName ?? this.fileName,
      fileSize: fileSize ?? this.fileSize,
      remoteFileId: remoteFileId ?? this.remoteFileId,
      assetKind: assetKind ?? this.assetKind,
      releaseGroup: releaseGroup,
      subtitleGroup: subtitleGroup,
      videoCodec: videoCodec,
      bitDepth: bitDepth,
      resolution: resolution,
      audioCodec: audioCodec,
      externalSubtitles: externalSubtitles ?? this.externalSubtitles,
      mappingLocked: mappingLocked ?? this.mappingLocked,
      workLocked: workLocked ?? this.workLocked,
      assetScope: assetScope ?? this.assetScope,
      scopeLocked: scopeLocked ?? this.scopeLocked,
    );
  }
}
