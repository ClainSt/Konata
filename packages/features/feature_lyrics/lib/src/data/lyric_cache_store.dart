import 'package:konata_storage/konata_storage.dart';

import '../domain/lyric_candidate.dart';
import '../domain/lyric_offset_resolver.dart';
import 'lyric_http_transport.dart';

/// 歌词缓存条目状态。
enum LyricCacheStatus {
  /// 已命中并保存了歌词正文。
  found,

  /// 各来源均有响应但无合格候选（负缓存，按有效期重试）。
  notFound,
}

/// 持久化的单曲歌词检索结果（含单曲偏移与用户手动锁定标记，保障用户修改永不被自动流程覆盖）。
class LyricCacheEntry {
  /// 创建缓存条目。
  const LyricCacheEntry({
    required this.trackKey,
    required this.status,
    required this.engineVersion,
    required this.updatedAt,
    this.songKey,
    this.source,
    this.sourceId = '',
    this.lrcContent = '',
    this.score = 0.0,
    this.offsetMillis = 0,
    this.userOffsetLocked = false,
    this.userEdited = false,
  });

  /// 物理曲目键。
  final String trackKey;

  /// 跨文件共享的歌曲身份键（时长未知时为空）。
  final String? songKey;

  /// 缓存状态。
  final LyricCacheStatus status;

  /// 命中来源（未命中时为空）。
  final LyricSource? source;

  /// 来源内部歌曲标识。
  final String sourceId;

  /// 增强 LRC 正文。
  final String lrcContent;

  /// 命中候选得分。
  final double score;

  /// 生成该条目时的歌词引擎版本。
  final int engineVersion;

  /// 最近写入时间。
  final DateTime updatedAt;

  /// 单曲级手动时间轴偏移（毫秒，正值使歌词提前、负值使歌词延后）。
  final int offsetMillis;

  /// 单曲偏移是否由用户主动锁定（自动更新缓存时必须保留）。
  final bool userOffsetLocked;

  /// 当前歌词是否由用户手动切换候选或编辑锁定（自动检索与引擎版本升级绝不覆盖）。
  final bool userEdited;

  /// 复制并修改局部字段。
  LyricCacheEntry copyWith({
    String? songKey,
    LyricCacheStatus? status,
    LyricSource? source,
    String? sourceId,
    String? lrcContent,
    double? score,
    int? engineVersion,
    DateTime? updatedAt,
    int? offsetMillis,
    bool? userOffsetLocked,
    bool? userEdited,
  }) {
    return LyricCacheEntry(
      trackKey: trackKey,
      songKey: songKey ?? this.songKey,
      status: status ?? this.status,
      source: source ?? this.source,
      sourceId: sourceId ?? this.sourceId,
      lrcContent: lrcContent ?? this.lrcContent,
      score: score ?? this.score,
      engineVersion: engineVersion ?? this.engineVersion,
      updatedAt: updatedAt ?? this.updatedAt,
      offsetMillis: offsetMillis ?? this.offsetMillis,
      userOffsetLocked: userOffsetLocked ?? this.userOffsetLocked,
      userEdited: userEdited ?? this.userEdited,
    );
  }
}

/// 歌词检索结果与三级偏移持久化仓储接口。
abstract interface class LyricCacheRepository {
  /// 按物理曲目键读取缓存或用户手选覆盖。
  Future<LyricCacheEntry?> findByTrackKey(String trackKey);

  /// 按歌曲身份键读取任一已命中在线缓存（跨文件复用同一首歌）。
  Future<LyricCacheEntry?> findFoundBySongKey(String songKey);

  /// 写入或覆盖在线缓存或用户手选锁定条目。
  Future<void> save(LyricCacheEntry entry, {bool preserveTrackOffset = false});

  /// 仅查询用户锁定的单曲偏移，无锁定值时返回空。
  Future<int?> findLockedTrackOffset(String trackKey);

  /// 读取指定专辑键的专辑级歌词偏移（毫秒，不存在返回 0）。
  Future<int> findAlbumOffsetMillis(
    String albumKey, {
    String? fallbackAlbumKey,
  });

  /// 持久化指定专辑键的专辑级歌词偏移（毫秒，为 0 时记录软删除墓碑）。
  Future<void> saveAlbumOffsetMillis(
    String albumKey,
    int offsetMillis, {
    String? fallbackAlbumKey,
    String? clearTrackKey,
  });

  /// 仅更新单曲偏移与偏移锁定标记（不覆盖已有歌词正文与用户编辑状态）。
  Future<void> updateTrackOffset(
    String trackKey, {
    required int offsetMillis,
    required bool userOffsetLocked,
  });

  /// 解除用户手动选定锁定，允许后续自动检索重新评估（保留已锁定的单曲偏移）。
  Future<void> unlockUserEdit(String trackKey);
}

/// 基于双库分离架构的歌词存储实现：
/// - 用户手选歌词与单曲/专辑偏移落盘至 `user_state.db`，清空或重置 `cache.db` 时严禁丢失；
/// - 自动在线检索命中与负缓存落盘至惰性打开的 `cache.db`。
class StorageLyricCacheRepository implements LyricCacheRepository {
  /// 使用双库访问句柄构造歌词持久化仓储。
  StorageLyricCacheRepository({
    required this._userStateDb,
    required this._cacheDbProvider,
    this._isCacheOpen,
    this.localDeviceId = '',
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  /// 直接基于统一三库组合构建（保持惰性缓存库在冷启动与只读偏移场景下不提前打开）。
  factory StorageLyricCacheRepository.fromBundle(
    KonataDatabaseBundle bundle, {
    String localDeviceId = '',
    DateTime Function()? now,
  }) {
    return StorageLyricCacheRepository(
      userStateDb: bundle.userState,
      cacheDbProvider: () => bundle.cache,
      isCacheOpen: () => bundle.isCacheOpen,
      localDeviceId: localDeviceId,
      now: now,
    );
  }

  final UserStateDatabase _userStateDb;
  final CacheDatabase Function() _cacheDbProvider;
  final bool Function()? _isCacheOpen;
  final DateTime Function() _now;

  /// 本机设备标识（写入用户覆盖记录以便多设备同步）。
  final String localDeviceId;

  /// 构造单曲覆盖记录主键。
  static String trackOverrideKey(String trackKey) => 'track::$trackKey';

  /// 构造专辑覆盖记录主键。
  static String albumOverrideKey(String albumKey) => 'album::$albumKey';

  LyricUserOverrideDao get _overrides => _userStateDb.lyricUserOverrides;

  @override
  Future<LyricCacheEntry?> findByTrackKey(String trackKey) async {
    final override = _overrides.findByKey(trackOverrideKey(trackKey));
    if (override != null &&
        override.userEdited &&
        (override.lrcContent ?? '').trim().isNotEmpty) {
      LyricCacheEntryRecord? cacheMeta;
      if (_isCacheOpen?.call() ?? false) {
        try {
          cacheMeta = _cacheDbProvider().lyricCache.findByTrackKey(trackKey);
          if (cacheMeta?.lrcContent != override.lrcContent) cacheMeta = null;
        } on Object {
          // 用户库中的歌词可直接使用，缓存异常时仅缺少来源说明。
          cacheMeta = null;
        }
      }
      return LyricCacheEntry(
        trackKey: trackKey,
        songKey: cacheMeta?.songKey,
        status: LyricCacheStatus.found,
        source: _parseLyricSource(cacheMeta?.source) ?? LyricSource.local,
        sourceId: cacheMeta?.sourceId ?? '',
        lrcContent: override.lrcContent!,
        score: cacheMeta?.score ?? 1.0,
        engineVersion: LyricLookupConfig.engineVersion,
        updatedAt: DateTime.fromMillisecondsSinceEpoch(
          override.updatedAtMs,
          isUtc: true,
        ),
        offsetMillis: override.userOffsetLocked ? override.offsetMillis : 0,
        userOffsetLocked: override.userOffsetLocked,
        userEdited: true,
      );
    }

    final cacheRec = _cacheDbProvider().lyricCache.findByTrackKey(trackKey);
    if (cacheRec == null) {
      if (override != null && override.userOffsetLocked) {
        return LyricCacheEntry(
          trackKey: trackKey,
          status: LyricCacheStatus.notFound,
          engineVersion: 0,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(
            override.updatedAtMs,
            isUtc: true,
          ),
          offsetMillis: override.offsetMillis,
          userOffsetLocked: true,
          userEdited: false,
        );
      }
      return null;
    }

    return _mapCacheRecord(
      cacheRec,
      offsetMillis: override?.userOffsetLocked == true
          ? override!.offsetMillis
          : 0,
      userOffsetLocked: override?.userOffsetLocked ?? false,
    );
  }

  @override
  Future<LyricCacheEntry?> findFoundBySongKey(String songKey) async {
    final cacheRec = _cacheDbProvider().lyricCache.findBestHitBySongKey(
      songKey,
    );
    if (cacheRec == null) return null;
    // 兼容旧缓存，手选候选可能是另一录音版本，不能用作跨文件自动命中。
    final scoped = _overrides.findByKey(trackOverrideKey(cacheRec.trackKey));
    if (scoped?.userEdited == true) return null;
    return _mapCacheRecord(cacheRec);
  }

  @override
  Future<void> save(
    LyricCacheEntry entry, {
    bool preserveTrackOffset = false,
  }) async {
    final nowMs = entry.updatedAt.toUtc().millisecondsSinceEpoch;
    if (entry.userEdited) {
      final key = trackOverrideKey(entry.trackKey);
      _userStateDb.engine.runTransaction((tx) {
        // 手选只改正文。最后一次偏移可能在候选解析返回之前才刚写入。
        final offset = preserveTrackOffset
            ? _overrides.findLockedTrackOffset(key)
            : entry.offsetMillis;
        _overrides.upsertInTx(
          tx,
          LyricUserOverrideRecord(
            overrideKey: key,
            scope: LyricOverrideScope.track,
            trackKey: entry.trackKey,
            lrcContent: entry.lrcContent,
            offsetMillis: LyricOffsetSnapshot.clampTrackOrAlbum(offset ?? 0),
            userOffsetLocked: preserveTrackOffset
                ? offset != null
                : entry.userOffsetLocked,
            userEdited: true,
            updatedAtMs: nowMs,
            sourceDeviceId: localDeviceId,
            deletedAtMs: null,
          ),
        );
      });
    }

    try {
      _cacheDbProvider().lyricCache.upsert(
        LyricCacheEntryRecord(
          trackKey: entry.trackKey,
          songKey: entry.songKey,
          status: entry.status == LyricCacheStatus.found
              ? LyricCacheHitStatus.hit
              : LyricCacheHitStatus.miss,
          source: entry.source?.name,
          sourceId: entry.sourceId,
          lrcContent: entry.lrcContent,
          score: entry.score,
          // 手选正文仅在用户库中生效，缓存副本只补充来源信息。
          engineVersion: entry.userEdited ? 0 : entry.engineVersion,
          updatedAtMs: nowMs,
        ),
      );
    } on Object {
      if (!entry.userEdited) rethrow;
      // 正文已在用户库提交，缓存库写入失败不改变锁定结果。
    }
  }

  @override
  Future<int?> findLockedTrackOffset(String trackKey) async =>
      _overrides.findLockedTrackOffset(trackOverrideKey(trackKey));

  @override
  Future<int> findAlbumOffsetMillis(
    String albumKey, {
    String? fallbackAlbumKey,
  }) async {
    final trimmed = albumKey.trim();
    if (trimmed.isEmpty) return 0;
    final rec = _overrides.findByKey(
      albumOverrideKey(trimmed),
      includeDeleted: true,
    );
    if (rec != null) return rec.isDeleted ? 0 : rec.offsetMillis;
    // 旧数据只有目录名。尚未为此作品和来源单独校准时沿用原值。
    final fallback = fallbackAlbumKey?.trim() ?? '';
    if (fallback.isEmpty || fallback == trimmed) return 0;
    return _overrides.findByKey(albumOverrideKey(fallback))?.offsetMillis ?? 0;
  }

  @override
  Future<void> saveAlbumOffsetMillis(
    String albumKey,
    int offsetMillis, {
    String? fallbackAlbumKey,
    String? clearTrackKey,
  }) async {
    final trimmed = albumKey.trim();
    if (trimmed.isEmpty) return;
    final key = albumOverrideKey(trimmed);
    final clamped = LyricOffsetSnapshot.clampTrackOrAlbum(offsetMillis);
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    // 提升专辑偏移和解除当前单曲校准必须一起提交，写入失败时保留两项原值。
    _userStateDb.engine.runTransaction((tx) {
      if (clamped != 0) {
        _overrides.upsertInTx(
          tx,
          LyricUserOverrideRecord(
            overrideKey: key,
            scope: LyricOverrideScope.album,
            albumKey: trimmed,
            offsetMillis: clamped,
            userOffsetLocked: true,
            userEdited: false,
            updatedAtMs: nowMs,
            sourceDeviceId: localDeviceId,
          ),
        );
      } else {
        final previous = _overrides.findByKey(key, includeDeleted: true);
        final fallback = fallbackAlbumKey?.trim() ?? '';
        if (previous != null && !previous.isDeleted) {
          _overrides.softDeleteInTx(
            tx,
            key,
            deletedAtMs: nowMs,
            sourceDeviceId: localDeviceId,
          );
        } else if (previous == null &&
            fallback.isNotEmpty &&
            fallback != trimmed &&
            _overrides.findByKey(albumOverrideKey(fallback)) != null) {
          // 单独归零不能改动其他来源的旧偏移，使用本组删除标记阻止再次回退。
          _overrides.upsertInTx(
            tx,
            LyricUserOverrideRecord(
              overrideKey: key,
              scope: LyricOverrideScope.album,
              albumKey: trimmed,
              updatedAtMs: nowMs,
              sourceDeviceId: localDeviceId,
              deletedAtMs: nowMs,
            ),
          );
        }
      }
      if (clearTrackKey != null) {
        _writeTrackOffset(tx, clearTrackKey, 0, false, nowMs);
      }
    });
  }

  @override
  Future<void> updateTrackOffset(
    String trackKey, {
    required int offsetMillis,
    required bool userOffsetLocked,
  }) async {
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    _userStateDb.engine.runTransaction(
      (tx) => _writeTrackOffset(
        tx,
        trackKey,
        offsetMillis,
        userOffsetLocked,
        nowMs,
      ),
    );
  }

  void _writeTrackOffset(
    SqliteTransaction tx,
    String trackKey,
    int offsetMillis,
    bool userOffsetLocked,
    int nowMs,
  ) {
    final key = trackOverrideKey(trackKey);
    final clamped = LyricOffsetSnapshot.clampTrackOrAlbum(offsetMillis);
    final existing = _overrides.findByKey(key, includeDeleted: true);
    final preserveEdited =
        existing != null && existing.deletedAtMs == null && existing.userEdited;

    if (clamped == 0 && !userOffsetLocked && !preserveEdited) {
      if (existing != null && existing.deletedAtMs == null) {
        _overrides.softDeleteInTx(
          tx,
          key,
          deletedAtMs: nowMs,
          sourceDeviceId: localDeviceId,
        );
      }
      return;
    }

    _overrides.upsertInTx(
      tx,
      LyricUserOverrideRecord(
        overrideKey: key,
        scope: LyricOverrideScope.track,
        trackKey: trackKey,
        lrcContent: preserveEdited ? existing.lrcContent : null,
        offsetMillis: clamped,
        userOffsetLocked: userOffsetLocked,
        userEdited: preserveEdited,
        updatedAtMs: nowMs,
        sourceDeviceId: localDeviceId,
        deletedAtMs: null,
      ),
    );
  }

  @override
  Future<void> unlockUserEdit(String trackKey) async {
    final key = trackOverrideKey(trackKey);
    final nowMs = _now().toUtc().millisecondsSinceEpoch;
    final existing = _overrides.findByKey(key);
    if (existing != null) {
      if (existing.userOffsetLocked || existing.offsetMillis != 0) {
        _overrides.upsert(
          LyricUserOverrideRecord(
            overrideKey: key,
            scope: LyricOverrideScope.track,
            trackKey: trackKey,
            lrcContent: null,
            offsetMillis: existing.offsetMillis,
            userOffsetLocked: existing.userOffsetLocked,
            userEdited: false,
            updatedAtMs: nowMs,
            sourceDeviceId: localDeviceId,
            deletedAtMs: null,
          ),
        );
      } else {
        _overrides.softDelete(
          key,
          deletedAtMs: nowMs,
          sourceDeviceId: localDeviceId,
        );
      }
    }

    if (_isCacheOpen?.call() ?? false) {
      try {
        final cacheDao = _cacheDbProvider().lyricCache;
        final cached = cacheDao.findByTrackKey(trackKey);
        if (cached != null && cached.engineVersion != 0) {
          cacheDao.upsert(
            LyricCacheEntryRecord(
              trackKey: cached.trackKey,
              songKey: cached.songKey,
              status: cached.status,
              source: cached.source,
              sourceId: cached.sourceId,
              lrcContent: cached.lrcContent,
              score: cached.score,
              engineVersion: 0,
              updatedAtMs: nowMs,
            ),
          );
        }
      } on Object {
        // 用户库已提交解锁，旧缓存失效失败时仍允许立即重新匹配。
      }
    }
  }

  static LyricCacheEntry _mapCacheRecord(
    LyricCacheEntryRecord rec, {
    int offsetMillis = 0,
    bool userOffsetLocked = false,
  }) {
    return LyricCacheEntry(
      trackKey: rec.trackKey,
      songKey: rec.songKey,
      status: rec.status == LyricCacheHitStatus.hit
          ? LyricCacheStatus.found
          : LyricCacheStatus.notFound,
      source: _parseLyricSource(rec.source),
      sourceId: rec.sourceId,
      lrcContent: rec.lrcContent,
      score: rec.score,
      engineVersion: rec.engineVersion,
      updatedAt: DateTime.fromMillisecondsSinceEpoch(
        rec.updatedAtMs,
        isUtc: true,
      ),
      offsetMillis: offsetMillis,
      userOffsetLocked: userOffsetLocked,
      userEdited: false,
    );
  }

  static LyricSource? _parseLyricSource(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    for (final value in LyricSource.values) {
      if (value.name == raw) return value;
    }
    return null;
  }
}
