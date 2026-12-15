import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import '../models/playback_record.dart';
import 'library_repository.dart';

typedef _Slot = (String, String);

/// 先按旧文件归属收集整个批次，再写入各分集最新进度，避免交换编号时第二条读到第一条的结果。
abstract final class ManualPlaybackTransfer {
  /// 必须在资料库和用户库共同持有写事务时执行，资料库已应用最终映射。
  static void apply(
    SqliteTransaction tx, {
    required Map<String, FileReassignment> files,
    required LibraryDatabase library,
    required UserStateDatabase user,
    required List<PlaybackRecord> Function(String) readHistory,
    required PlaybackRecordEntity Function(PlaybackRecord, int) entity,
    required int now,
    required String deviceId,
  }) {
    final owners = <String>{};
    final targetIds = <EpisodeId>{};
    for (final file in files.values) {
      owners
        ..add(file.original.workId)
        ..add(file.next.workId);
      if (file.next.assetKind == AssetKind.video) {
        final ep = file.next.episodeId;
        if (ep == null) throw StateError('视频缺少目标分集');
        targetIds.add(EpisodeId.trusted(ep));
      }
    }
    final targets = library.episodes.findByIds(targetIds);
    for (final file in files.values) {
      final v = file.next;
      if (v.assetKind == AssetKind.video &&
          targets[EpisodeId.trusted(v.episodeId!)]?.workId.value != v.workId) {
        throw StateError('目标分集归属与视频不一致');
      }
    }

    final originalIds = <_Slot, String>{};
    final remain = <_Slot, PlaybackRecord>{};
    final incoming = <_Slot, PlaybackRecord>{};
    final retire = <String>{};
    for (final owner in owners) {
      for (final record in readHistory(owner)) {
        final slot = (owner, record.episodeId);
        originalIds.putIfAbsent(slot, () => record.id);
        final file = files[record.variantId];
        final audio = record.episodeId.startsWith(
          PlaybackRecord.audioEpisodePrefix,
        );
        if (file == null ||
            file.original.workId != owner ||
            (audio
                ? file.original.assetKind != AssetKind.cdAlbum
                : file.original.assetKind != AssetKind.video ||
                      file.original.episodeId != record.episodeId)) {
          // 同集的其他版本、其他作品碰巧同名的分轨或旧文件复用前的记录保持原样。
          remain.putIfAbsent(slot, () => record);
          continue;
        }
        final next = file.next;
        final key = (next.workId, audio ? record.episodeId : next.episodeId!);
        retire.add(record.id);
        final previous = incoming[key];
        if (previous == null || record.playedAt.isAfter(previous.playedAt)) {
          incoming[key] = record;
        }
      }
    }
    final dao = user.playbackRecords;
    for (final item in incoming.entries) {
      final old = remain[item.key];
      final record = item.value;
      if (old != null && !record.playedAt.isAfter(old.playedAt)) continue;
      final (owner, epId) = item.key;
      final audio = epId.startsWith(PlaybackRecord.audioEpisodePrefix);
      final episode = audio ? null : targets[EpisodeId.trusted(epId)]!;
      final preferred = audio
          ? 'cd::$owner::${epId.substring(PlaybackRecord.audioEpisodePrefix.length)}'
          : '$owner::$epId';
      // 同一逻辑位置复用已有主键，跨作品占用时另取可用主键。
      final id =
          old?.id ??
          originalIds[item.key] ??
          dao.availableRecordId(
            preferred,
            workId: WorkId.trusted(owner),
            episodeId: EpisodeId.trusted(epId),
          );
      retire.remove(id);
      final moved = PlaybackRecord(
        id: id,
        workId: owner,
        episodeId: epId,
        variantId: record.variantId,
        seasonNumber: episode?.seasonNumber ?? record.seasonNumber,
        episodeNumber: episode == null
            ? record.episodeNumber
            : episode.episodeNumber,
        episodeTitle: episode?.title ?? record.episodeTitle,
        sourceType: record.sourceType,
        playedAt: record.playedAt,
        positionSeconds: record.positionSeconds,
        durationSeconds: record.durationSeconds,
        isCompleted: record.isCompleted,
      );
      dao.upsertInTx(tx, entity(moved, now));
    }
    for (final id in retire) {
      dao.softDelete(id, deletedAtMs: now, sourceDeviceId: deviceId);
    }
  }
}
