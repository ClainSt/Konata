import 'dart:math' as math;

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'playback_media_identity.dart';
import 'sync_models.dart';
import 'sync_work_aliases.dart';

part 'playback_history_sync_slice_records.dart';
part 'playback_history_sync_slice_targets.dart';

/// 播放历史与观看进度同步切片贡献者（`sliceId: 'playback_history_slice'`）。
///
/// 基于 `PlaybackRecordDao.listAllWithTombstones()`，完整支持：
/// - 跨数据源（`tmdb:` / `bgm:` / 标题）等价作品聚类合流；
/// - 完播态单调或合并（`isCompleted` 一旦完成绝不回退未看）；
/// - 最大观看进度保留（`max(positionSeconds)`）；
/// - 软删除墓碑裁决（阻止旧记录复活，同时允许删除后重播重新激活）。
final class PlaybackHistorySyncSlice implements SyncSliceContributor<PlaybackHistoryMergePlan> {
  static const _audioPrefix = 'cd::';
  static final _cueTrackId = RegExp(r'^(?:cd|audio)::.+(?:#cue:|::track_)([0-9]+)$');

  /// 创建绑定三库存储器的播放历史同步切片实例。
  const PlaybackHistorySyncSlice({required KonataDatabaseBundle this._databases, this._nowMs});

  /// 创建仅用于元数据声明与纯函数合并规划的未绑定切片实例。
  const PlaybackHistorySyncSlice.unbound() : _databases = null, _nowMs = null;

  /// 切片稳定唯一标识。
  static const String id = 'playback_history_slice';

  /// 跨设备同步墓碑默认保留天数（超过 90 天可自动裁剪回收）。
  static const int tombstoneRetentionDays = 90;

  final KonataDatabaseBundle? _databases;
  final int Function()? _nowMs;

  @override
  String get sliceId => id;

  @override
  String get displayName => '观看进度与播放历史';

  @override
  int get schemaVersion => 1;

  @override
  Future<SyncSlicePayload> exportSlice({required String localDeviceId}) async {
    final db = _databases;
    if (db == null) {
      throw StateError('PlaybackHistorySyncSlice 未绑定数据库，无法执行导出');
    }

    final records = db.userState.playbackRecords.listAllWithTombstones();
    // 只读音频路径和记录引用的分集，避开无关视频版本及字幕数据。
    final works = records.isEmpty ? const <WorkRecord>[] : db.library.works.listAllWithTombstones();
    final audioPaths = records.isEmpty
        ? const <VariantId, String>{}
        : db.library.mediaVariants.listPathsByAssetKind(AssetKind.cdAlbum, includeDeleted: true);
    final episodes = db.library.episodes.findByIds(
      records
          .where((r) => !audioPaths.containsKey(r.variantId) && !r.episodeId.value.startsWith(_audioPrefix))
          .map((r) => r.episodeId),
      includeDeleted: true,
    );
    final audioKeys = <VariantId, String>{};
    final workById = <String, WorkRecord>{for (final w in works) w.id.value: w};
    final identities = <String, ({String primary, List<String> secondary})>{};

    final items = <SyncPlaybackHistoryItem>[];
    for (final rec in records) {
      final work = workById[rec.workId.value];
      final audioPath = audioPaths[rec.variantId];
      final isAudio =
          audioPath != null ||
          rec.episodeId.value.startsWith(_audioPrefix) ||
          rec.id.startsWith(_audioPrefix) ||
          rec.id.startsWith('audio::') ||
          rec.episodeId.value.startsWith('audio::');

      final String primaryWorkKey;
      final List<String> secondaryKeys;
      if (work != null) {
        // 同一作品的多条历史共享本次快照的规范身份，不跨次缓存。
        final identity = identities.putIfAbsent(work.id.value, () {
          final primary = SyncSanitizer.primaryWorkKeyFor(work);
          return (
            primary: primary,
            secondary: SyncSanitizer.allWorkKeysFor(work).where((key) => key != primary).toList(growable: false),
          );
        });
        primaryWorkKey = identity.primary;
        secondaryKeys = identity.secondary;
      } else {
        primaryWorkKey = _extractWorkKeyFromPlaybackCanonical(rec.canonicalKey, rec.workId.value);
        secondaryKeys = const <String>[];
      }

      final episode = episodes[rec.episodeId];
      final mediaKey = audioPath != null
          ? audioKeys.putIfAbsent(rec.variantId, () => PlaybackMediaIdentity.audio(audioPath))
          : episode != null && !isAudio
          ? PlaybackMediaIdentity.video(episode)
          : PlaybackMediaIdentity.suffix(rec.canonicalKey);
      final playbackKey =
          SyncSanitizer.buildPlaybackKey(
            canonicalWorkKey: primaryWorkKey,
            seasonNumber: rec.seasonNumber,
            episodeNumber: rec.episodeNumber,
            isAudio: isAudio,
            audioTrackHint: isAudio ? rec.episodeTitle : null,
          ) +
          mediaKey;

      final updatedAtMs = rec.updatedAtMs > 0 ? rec.updatedAtMs : rec.playedAtMs;
      items.add(
        SyncPlaybackHistoryItem(
          id: rec.id,
          playbackKey: playbackKey,
          canonicalWorkKey: primaryWorkKey,
          secondaryWorkKeys: secondaryKeys,
          workId: rec.workId.value,
          episodeId: rec.episodeId.value,
          variantId: rec.variantId.value,
          seasonNumber: rec.seasonNumber,
          episodeNumber: rec.episodeNumber,
          isAudio: isAudio,
          episodeTitle: rec.episodeTitle,
          sourceKind: rec.sourceKind,
          playedAtMs: rec.playedAtMs,
          positionSeconds: rec.positionSeconds,
          durationSeconds: rec.durationSeconds,
          isCompleted: rec.isCompleted,
          updatedAtMs: updatedAtMs,
          sourceDeviceId: rec.sourceDeviceId.isEmpty ? localDeviceId : rec.sourceDeviceId,
          deletedAtMs: rec.deletedAtMs,
        ),
      );
    }

    items.sort((a, b) => a.playbackKey.compareTo(b.playbackKey));
    final now = _nowMs?.call() ?? DateTime.now().millisecondsSinceEpoch;
    return SyncSlicePayload(
      sliceId: sliceId,
      schemaVersion: schemaVersion,
      exportedAtMs: now,
      sourceDeviceId: localDeviceId,
      data: <String, Object?>{
        'records': <Map<String, Object?>>[for (final item in items) item.toJson()],
      },
    );
  }

  @override
  SyncMergePlan<PlaybackHistoryMergePlan> planMerge({
    required SyncSlicePayload local,
    required SyncSlicePayload remote,
    bool overwrite = false,
  }) {
    final localItems = _parseItems(local.data);
    final remoteItems = _parseItems(remote.data, strict: overwrite);

    // 1. 构建跨数据源强身份键（tmdb: 与 bgm:）并查集聚类。
    final aliasUnion = SyncWorkAliases();
    // 覆盖时不能让旧库的别名把备份中不同的作品合并。
    if (!overwrite) {
      for (final item in localItems) {
        aliasUnion.register(item.canonicalWorkKey, item.secondaryWorkKeys);
      }
    }
    for (final item in remoteItems) {
      aliasUnion.register(item.canonicalWorkKey, item.secondaryWorkKeys);
    }

    (String, String?) baseKey(SyncPlaybackHistoryItem item) {
      final (repWorkKey, qualifier) = aliasUnion.resolve(item.canonicalWorkKey, item.secondaryWorkKeys);
      final key = SyncSanitizer.buildPlaybackKey(
        canonicalWorkKey: repWorkKey,
        seasonNumber: item.seasonNumber,
        episodeNumber: item.episodeNumber,
        isAudio: item.isAudio,
        audioTrackHint: item.isAudio ? item.episodeTitle : null,
      );
      return (key, qualifier);
    }

    // 缺少专辑、特典信息的记录先按原分集对齐。仅有一个明确专辑时可跨设备补足。
    final byEpisode = <(String, String), String>{};
    final singleAlbum = <(String, String?), String>{};
    final all = localItems.followedBy(remoteItems);
    final needsAlbum = all.any((item) => item.isAudio && PlaybackMediaIdentity.suffix(item.playbackKey).isEmpty);
    for (final item in all) {
      if (item.isAudio && !needsAlbum) continue;
      final suffix = PlaybackMediaIdentity.suffix(item.playbackKey);
      if (suffix.isEmpty) continue;
      byEpisode[(item.workId, item.episodeId)] = suffix;
      if (item.isAudio) {
        final key = baseKey(item);
        final previous = singleAlbum[key];
        singleAlbum[key] = previous == null || previous == suffix ? suffix : '';
      }
    }

    (String, String?) buildClusterKey(SyncPlaybackHistoryItem item) {
      final key = baseKey(item);
      var suffix = PlaybackMediaIdentity.suffix(item.playbackKey);
      if (suffix.isEmpty && byEpisode.isNotEmpty) {
        suffix = byEpisode[(item.workId, item.episodeId)] ?? (item.isAudio ? singleAlbum[key] : null) ?? '';
      }
      return suffix.isEmpty ? key : (key.$1 + suffix, key.$2);
    }

    // 必须先在各端合并同键记录。更新时间会参与后续的跨端墓碑裁决。
    Map<(String, String?), SyncPlaybackHistoryItem> cluster(List<SyncPlaybackHistoryItem> items) {
      final byKey = <(String, String?), SyncPlaybackHistoryItem>{};
      for (final item in items) {
        final key = buildClusterKey(item);
        final existing = byKey[key];
        final entry = item.playbackKey == key.$1 ? item : item.copyWith(playbackKey: key.$1);
        byKey[key] = existing == null ? entry : _mergeTwoItems(existing, entry, sameSnapshot: true);
      }
      return byKey;
    }

    final localByCluster = cluster(localItems);
    final remoteByCluster = cluster(remoteItems);

    if (overwrite) {
      // 覆盖时重建的同集断点必须比旧主键的删除标记新，否则再次备份会误判为已删。
      // 本地快照在还原事务取时后导出。只更新存在冲突的同步时间，保留实际播放时间。
      for (final item in localItems) {
        final key = buildClusterKey(item);
        final replacement = remoteByCluster[key];
        if (replacement == null || replacement.isDeleted) continue;
        if (!item.isDeleted && item.workId == replacement.workId && item.episodeId == replacement.episodeId) {
          continue;
        }
        final deletedAt = item.isDeleted ? item.effectiveTimestampMs : local.exportedAtMs;
        if (replacement.effectiveTimestampMs <= deletedAt) {
          remoteByCluster[key] = replacement.copyWith(updatedAtMs: deletedAt + 1);
        }
      }
      final removed = localByCluster.entries
          .where((e) => !e.value.isDeleted && (remoteByCluster[e.key]?.isDeleted ?? true))
          .length;
      final active = remoteByCluster.entries.where((e) => !e.value.isDeleted);
      final updated = active.where((e) => localByCluster[e.key]?.isDeleted == false).length;
      return SyncMergePlan<PlaybackHistoryMergePlan>(
        sliceId: sliceId,
        insertCount: active.length - updated,
        updateCount: updated,
        deleteCount: removed,
        skippedCount: 0,
        planData: PlaybackHistoryMergePlan(
          recordsToUpsert: List.unmodifiable(remoteByCluster.values),
          clearExistingBeforeApply: true,
        ),
        summaryLines: ['观看进度（覆盖还原）：重建 ${active.length} 条，移除 $removed 条'],
      );
    }

    final toUpsert = <SyncPlaybackHistoryItem>[];
    var insertCount = 0;
    var updateCount = 0;
    var deleteCount = 0;
    var skippedCount = 0;

    for (final entry in remoteByCluster.entries) {
      final key = entry.key;
      final remoteItem = entry.value;
      final localItem = localByCluster[key];

      if (localItem == null) {
        if (remoteItem.isDeleted) {
          // 远端墓碑同步至本机持久化，防止后续其他旧设备再次复活。
          toUpsert.add(remoteItem);
          skippedCount++;
        } else {
          insertCount++;
          toUpsert.add(remoteItem);
        }
        continue;
      }

      // 两端待写字段已经相同时，合并不会触发写入。字段不同仍需按胜方再判断。
      if (!_itemMateriallyChanged(localItem, remoteItem)) {
        skippedCount++;
        continue;
      }
      final merged = _mergeTwoItems(localItem, remoteItem);
      if (!_itemMateriallyChanged(localItem, merged)) {
        skippedCount++;
        continue;
      }

      if (!localItem.isDeleted && merged.isDeleted) {
        deleteCount++;
      } else if (localItem.isDeleted && !merged.isDeleted) {
        insertCount++;
      } else {
        updateCount++;
      }
      toUpsert.add(merged);
    }

    return SyncMergePlan<PlaybackHistoryMergePlan>(
      sliceId: sliceId,
      insertCount: insertCount,
      updateCount: updateCount,
      deleteCount: deleteCount,
      skippedCount: skippedCount,
      planData: PlaybackHistoryMergePlan(recordsToUpsert: List<SyncPlaybackHistoryItem>.unmodifiable(toUpsert)),
      summaryLines: <String>['播放进度：新增 $insertCount 条，更新 $updateCount 条，删除 $deleteCount 条，跳过 $skippedCount 条'],
    );
  }

  @override
  SyncApplyCompletion applyMergePlan(SyncTransactionContext tx, SyncMergePlan<PlaybackHistoryMergePlan> plan) {
    final items = plan.planData.recordsToUpsert;
    if (!plan.hasChanges && items.isEmpty && !plan.planData.clearExistingBeforeApply) {
      return SyncApplyCompletion.completed;
    }
    final db = _databases;
    if (db == null) {
      throw StateError('PlaybackHistorySyncSlice 未绑定数据库，无法应用合并计划');
    }

    final handle = tx.rawHandleFor('user_state');
    if (handle is! SqliteTransaction) {
      throw StateError('播放历史同步缺少宿主写事务');
    }
    _applyInTransaction(db, handle, tx, plan.planData);
    return SyncApplyCompletion.completed;
  }

  void _applyInTransaction(
    KonataDatabaseBundle db,
    SqliteTransaction userTx,
    SyncTransactionContext txCtx,
    PlaybackHistoryMergePlan planData,
  ) {
    if (planData.clearExistingBeforeApply) {
      userTx.execute(
        '''
UPDATE ${PlaybackRecordsSchema.table}
SET ${PlaybackRecordsSchema.colDeletedAtMs} = ?,
    ${PlaybackRecordsSchema.colUpdatedAtMs} = ?,
    ${PlaybackRecordsSchema.colSourceDeviceId} = ?
WHERE ${PlaybackRecordsSchema.colDeletedAtMs} IS NULL;
''',
        <Object?>[txCtx.appliedAtMs, txCtx.appliedAtMs, txCtx.localDeviceId],
        const <String>{PlaybackRecordsSchema.table},
      );
    }

    if (planData.recordsToUpsert.isEmpty) return;
    db.userState.playbackRecords.upsertBatchInTx(userTx, _resolvedRecords(db, userTx, planData.recordsToUpsert));
  }

  // 每次产出后立即在同一事务中写入，再按原次序更新后续记录的主键匹配表。
  Iterable<PlaybackRecordEntity> _resolvedRecords(
    KonataDatabaseBundle db,
    SqliteTransaction userTx,
    List<SyncPlaybackHistoryItem> items,
  ) sync* {
    final targets = _resolveTargets(db, items).iterator;
    const countSql = 'SELECT COUNT(*) FROM ${PlaybackRecordsSchema.table}';
    final localCount = userTx.select(countSql).first.columnAt(0) as int;
    // 同一分集标识可能命中多部作品。仅在目标不超过本地历史的十六分之一时分批查找，
    // 并限制预读条数，防止一条历史匹配过多本地作品。
    final limit = math.min(localCount ~/ 16, 4096);
    final prefetch = items.length <= limit;
    final pending = <_PlaybackTarget>[];
    if (prefetch) {
      while (pending.length <= limit && targets.moveNext()) {
        pending.add(targets.current);
      }
    }
    final sparse = prefetch && pending.length <= limit;
    final existingByWorkEp = <String, String>{};
    final owners = <String, String>{};
    // 所有批次都在第一次写入前读取，避免前面写入的记录改变后面的旧主键归属。
    if (localCount > 0) {
      _loadExisting(userTx, sparse ? pending : null, existingByWorkEp, owners);
    }

    var index = 0;
    while (index < pending.length || (!sparse && targets.moveNext())) {
      final target = index < pending.length ? pending[index++] : targets.current;
      final item = target.item;
      final workId = target.workId;
      final episodeId = target.episodeId;
      final owner = workId?.value ?? item.workId;
      final workEp = '$owner::$episodeId';
      // 同一进度可展开到本机的多个副本，但一条主键只能由一部作品使用。
      final existing = owners[item.id];
      final reuse = existing == owner || (workId == null && existing == null);
      final recordId = existingByWorkEp[workEp] ?? (reuse ? item.id : _recordId(target, workEp));
      if (recordId != existingByWorkEp[workEp] && owners[recordId] != null && owners[recordId] != owner) {
        throw const FormatException('播放记录编号与其他作品冲突，已取消还原');
      }
      yield PlaybackRecordEntity(
        id: recordId,
        canonicalKey: item.playbackKey,
        workId: workId ?? WorkId.trusted(item.workId),
        episodeId: EpisodeId.trusted(episodeId),
        variantId: VariantId.trusted(target.variantId),
        seasonNumber: item.seasonNumber,
        episodeNumber: item.episodeNumber,
        episodeTitle: target.title,
        sourceKind: item.sourceKind,
        playedAtMs: item.playedAtMs,
        positionSeconds: item.positionSeconds,
        durationSeconds: item.durationSeconds,
        isCompleted: item.isCompleted,
        updatedAtMs: item.updatedAtMs,
        sourceDeviceId: item.sourceDeviceId,
        deletedAtMs: item.deletedAtMs,
      );
      existingByWorkEp[workEp] = recordId;
      owners[recordId] = owner;
    }
  }

  static String _recordId(_PlaybackTarget target, String workEp) {
    final ep = target.episodeId;
    if (!target.item.isAudio || !ep.startsWith(_audioPrefix)) return workEp;
    final owner = target.workId?.value ?? target.item.workId;
    return '$_audioPrefix$owner::${ep.substring(_audioPrefix.length)}';
  }

  static void _loadExisting(
    SqliteTransaction tx,
    List<_PlaybackTarget>? targets,
    Map<String, String> existingByWorkEp,
    Map<String, String> owners,
  ) {
    const id = PlaybackRecordsSchema.colId;
    const work = PlaybackRecordsSchema.colWorkId;
    const episode = PlaybackRecordsSchema.colEpisodeId;
    const table = PlaybackRecordsSchema.table;
    const updated = PlaybackRecordsSchema.colUpdatedAtMs;

    // 保留墓碑，时间相同按主键排序，每个组合键仍由最后一行决定。
    void readRows(String filter, List<String> arguments, Set<String>? wanted) {
      for (final row
          in tx
              .select(
                "SELECT $id, $work || '::' || $episode, $work FROM $table "
                "${filter}ORDER BY $updated DESC, $id ASC",
                arguments,
              )
              .rows) {
        final recordId = row[0] as String;
        final key = row[1] as String;
        // 按传入主键命中的行可能属于其他批次，不能覆盖其分集选择。
        if (wanted == null || wanted.contains(key)) {
          existingByWorkEp[key] = recordId;
        }
        owners[recordId] = row[2] as String;
      }
    }

    if (targets == null) {
      readRows('', const [], null);
      return;
    }
    // 按参数数量分批，给含多个分隔符的单个标识预留空间。过长时回到完整查询。
    final ids = <String>{};
    final episodes = <String>{};
    final keys = <String>{};
    void flush() {
      if (keys.isEmpty) return;
      String slots(int n) => List.filled(n, '?').join(',');
      readRows('WHERE $episode IN (${slots(episodes.length)}) OR $id IN (${slots(ids.length)}) ', [
        ...episodes,
        ...ids,
      ], keys);
      ids.clear();
      episodes.clear();
      keys.clear();
    }

    for (final target in targets) {
      final owner = target.workId?.value ?? target.item.workId;
      final key = '$owner::${target.episodeId}';
      ids.add(target.item.id);
      ids.add(_recordId(target, key));
      // 分隔符可能属于任意一侧，同一组合键的所有分集候选必须一起排序。
      if (keys.add(key)) {
        if (key.length > 2048) {
          readRows('', const [], null);
          return;
        }
        for (var i = key.indexOf('::'); i >= 0; i = key.indexOf('::', i + 1)) {
          episodes.add(key.substring(i + 2));
          if (episodes.length + ids.length > 800) {
            readRows('', const [], null);
            return;
          }
        }
      }
      if (episodes.length + ids.length >= 400) flush();
    }
    flush();
  }

  Iterable<_PlaybackTarget> _resolveTargets(KonataDatabaseBundle db, List<SyncPlaybackHistoryItem> items) sync* {
    final localWorks = db.library.works.listAll(includeDeleted: false);
    final worksByKey = <String, List<WorkRecord>>{};
    for (final work in localWorks) {
      for (final key in SyncSanitizer.allWorkKeysFor(work)) {
        worksByKey.putIfAbsent(key, () => <WorkRecord>[]).add(work);
      }
    }

    final targetsByWork = <WorkId, _LocalPlaybackTargets>{};
    final audioOnly = items.every((item) => item.isAudio);

    for (final item in items) {
      final matchedWorks = _resolveWorks(item, worksByKey);
      if (matchedWorks.isEmpty) {
        yield (
          item: item,
          workId: null,
          episodeId: item.episodeId,
          variantId: item.variantId,
          title: item.episodeTitle,
        );
        continue;
      }

      for (final work in matchedWorks) {
        final targets = targetsByWork.putIfAbsent(work.id, () => _LocalPlaybackTargets(db.library, work.id, audioOnly));
        String? targetEpisodeId;
        String? targetVariantId;
        String? targetTitle;

        if (item.isAudio) {
          final trackMatch = _cueTrackId.firstMatch(item.episodeId);
          final cdVariant = targets.matchAudio(item);
          targetVariantId = cdVariant?.id.value ?? item.variantId;
          if (cdVariant != null) {
            final isCueSheet = KonataMediaExtensions.isCueSheetFile(cdVariant.fileName);
            final explicitTrack = trackMatch == null ? null : int.tryParse(trackMatch.group(1)!);
            // 整轨音频承载多条 CUE 分轨，换成本地版本时仍须保留轨号。
            final track = explicitTrack ?? (isCueSheet ? item.episodeNumber : null);
            final suffix = track == null ? '' : (isCueSheet ? '::track_$track' : '#cue:$track');
            targetEpisodeId = '$_audioPrefix$targetVariantId$suffix';
          } else {
            targetEpisodeId = item.episodeId;
          }
          targetTitle = item.episodeTitle.isNotEmpty ? item.episodeTitle : (cdVariant?.fileName ?? '');
        } else {
          final matchedEp = targets.matchEpisode(item);
          if (matchedEp != null) {
            targetEpisodeId = matchedEp.id.value;
            targetTitle = item.episodeTitle.isNotEmpty ? item.episodeTitle : (matchedEp.title ?? work.title);
            targetVariantId = targets.matchVideo(item, matchedEp.id);
          } else {
            targetEpisodeId = item.episodeId;
            targetTitle = item.episodeTitle;
          }
          targetVariantId ??= item.variantId;
        }

        yield (item: item, workId: work.id, episodeId: targetEpisodeId, variantId: targetVariantId, title: targetTitle);
      }
    }
  }

  static SyncPlaybackHistoryItem _mergeTwoItems(
    SyncPlaybackHistoryItem local,
    SyncPlaybackHistoryItem remote, {
    bool sameSnapshot = false,
  }) {
    // 1. 若任一或双方均为软删除墓碑，严格比较时间裁决。
    if (local.isDeleted && remote.isDeleted) {
      final pickRemote = remote.effectiveTimestampMs > local.effectiveTimestampMs;
      if (sameSnapshot) return pickRemote ? remote : local;
      return (pickRemote ? remote : local).copyWith(
        id: local.id,
        workId: local.workId,
        episodeId: local.episodeId,
        variantId: local.variantId,
      );
    }

    if (local.isDeleted || remote.isDeleted) {
      final tomb = local.isDeleted ? local : remote;
      final active = local.isDeleted ? remote : local;
      // 删除时间戳大于等于活跃更新时间戳时，墓碑胜出防止旧进度复活；
      // 若用户删除后再次观看产生更新的时间戳，则活跃记录胜出并清除墓碑。
      final tombWins = tomb.effectiveTimestampMs >= active.effectiveTimestampMs;
      if (sameSnapshot) return tombWins ? tomb : active;
      if (tombWins) {
        return tomb.copyWith(
          id: local.id,
          workId: local.workId,
          episodeId: local.episodeId,
          variantId: local.variantId,
        );
      }
      return active.copyWith(
        id: local.id,
        workId: local.workId,
        episodeId: local.episodeId,
        variantId: local.variantId,
        clearDeletedAtMs: true,
      );
    }

    // 2. 双方均有效时：完播态单调或合并，进度与时长保留最大值，身份键并集归约。
    final allKeys = <String>[
      local.canonicalWorkKey,
      ...local.secondaryWorkKeys,
      remote.canonicalWorkKey,
      ...remote.secondaryWorkKeys,
    ];
    final primaryKey = _pickPreferredWorkKey(allKeys);
    final secondaryKeys = <String>{
      for (final k in allKeys)
        if (k.isNotEmpty && k != primaryKey) k,
    }.toList(growable: false);

    final newer = remote.effectiveTimestampMs >= local.effectiveTimestampMs ? remote : local;
    final older = identical(newer, remote) ? local : remote;

    // 同份快照内沿用最近播放的实体，与另一端合并时保留本机播放入口。
    final owner = sameSnapshot && remote.playedAtMs > local.playedAtMs ? remote : local;
    return owner.copyWith(
      playbackKey: local.playbackKey.isNotEmpty ? local.playbackKey : remote.playbackKey,
      canonicalWorkKey: primaryKey,
      secondaryWorkKeys: secondaryKeys,
      episodeTitle: newer.episodeTitle.isNotEmpty ? newer.episodeTitle : older.episodeTitle,
      playedAtMs: math.max(local.playedAtMs, remote.playedAtMs),
      positionSeconds: math.max(local.positionSeconds, remote.positionSeconds),
      durationSeconds: math.max(local.durationSeconds, remote.durationSeconds),
      isCompleted: local.isCompleted || remote.isCompleted,
      updatedAtMs: math.max(local.updatedAtMs, remote.updatedAtMs),
      sourceDeviceId: newer.sourceDeviceId.isNotEmpty ? newer.sourceDeviceId : older.sourceDeviceId,
      clearDeletedAtMs: true,
    );
  }

  static bool _itemMateriallyChanged(SyncPlaybackHistoryItem local, SyncPlaybackHistoryItem merged) {
    return local.deletedAtMs != merged.deletedAtMs ||
        local.isCompleted != merged.isCompleted ||
        local.positionSeconds != merged.positionSeconds ||
        local.durationSeconds != merged.durationSeconds ||
        local.playedAtMs != merged.playedAtMs ||
        local.episodeTitle != merged.episodeTitle;
  }

  static List<SyncPlaybackHistoryItem> _parseItems(Map<String, Object?> data, {bool strict = false}) {
    final rawList = data['records'];
    if (rawList is! List) {
      if (strict) throw const FormatException('播放记录列表缺失或格式错误，已取消覆盖还原');
      return const <SyncPlaybackHistoryItem>[];
    }
    final out = <SyncPlaybackHistoryItem>[];
    for (final raw in rawList) {
      if (raw is! Map) continue;
      final parsed = SyncPlaybackHistoryItem.tryFromJson(
        raw is Map<String, Object?> ? raw : SyncSanitizer.coerceStringKeyMap(raw),
      );
      if (parsed != null) {
        out.add(parsed);
      }
    }
    if (strict && out.length != rawList.length) {
      throw const FormatException('播放记录中有无效条目，已取消覆盖还原');
    }
    return out;
  }

  static String _extractWorkKeyFromPlaybackCanonical(String? canonicalKey, String fallbackWorkId) {
    final raw = canonicalKey?.trim() ?? '';
    if (raw.startsWith('playback::')) {
      final body = raw.substring('playback::'.length);
      final sepIdx = body.indexOf('::s');
      final audioIdx = body.indexOf('::audio::');
      if (audioIdx > 0) return body.substring(0, audioIdx);
      if (sepIdx > 0) return body.substring(0, sepIdx);
    }
    return raw.isNotEmpty ? raw : 'work:$fallbackWorkId';
  }

  static String _pickPreferredWorkKey(List<String> keys) {
    for (final k in keys) {
      if (k.startsWith('tmdb:')) return k;
    }
    for (final k in keys) {
      if (k.startsWith('bgm:')) return k;
    }
    return keys.isEmpty ? '' : keys.first;
  }

  static List<WorkRecord> _resolveWorks(SyncPlaybackHistoryItem item, Map<String, List<WorkRecord>> index) {
    // 每部作品在同一个键下只登记一次，仅合并来自多个键的不同命中列表时需要去重。
    var hits = item.canonicalWorkKey.isEmpty ? null : index[item.canonicalWorkKey];
    Set<String>? seen;
    List<WorkRecord>? result;
    for (final key in item.secondaryWorkKeys) {
      final extra = index[key];
      if (extra == null || identical(hits, extra)) continue;
      if (hits == null) {
        hits = extra;
        continue;
      }
      if (hits.length == 1 && extra.length == 1 && identical(hits.first, extra.first)) {
        continue;
      }
      seen ??= {for (final work in hits) work.id.value};
      result ??= [...hits];
      for (final work in extra) {
        if (seen.add(work.id.value)) result.add(work);
      }
    }
    final matches = result ?? hits;
    if (matches == null) return const [];
    // 标题只负责补足缺失的标识，不能推翻明确的番组、影视编号或季号。
    // 同一来源有多个显式别名时，单一编号不足以判定冲突。
    String? tmdb;
    String? bgm;
    for (final key in item.allWorkKeys) {
      if (key.startsWith('tmdb:')) {
        tmdb = tmdb == null || tmdb == key ? key : '';
      } else if (key.startsWith('bgm:')) {
        bgm = bgm == null || bgm == key ? key : '';
      }
    }
    List<WorkRecord>? compatible;
    for (var i = 0; i < matches.length; i++) {
      final work = matches[i];
      if ((tmdb != null &&
              tmdb.isNotEmpty &&
              work.tmdbId != null &&
              work.tmdbMediaType != null &&
              SyncSanitizer.primaryWorkKeyFor(work) != tmdb) ||
          (bgm != null && bgm.isNotEmpty && work.bangumiId != null && 'bgm:${work.bangumiId}' != bgm)) {
        compatible ??= matches.sublist(0, i);
      } else {
        compatible?.add(work);
      }
    }
    return compatible ?? matches;
  }
}
