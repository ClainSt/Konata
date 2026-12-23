part of 'legacy_backup_migration.dart';

Future<List<Map<String, Object?>>> _convertPlaybacks(
  List<Map<String, Object?>> rows,
  Map<String, Object?> catalog,
  String device,
  Map<String, Object?> localCatalog,
  LegacyCueReader? readCue,
) async {
  final works = _rows(catalog['works'], '作品');
  final trustedCues = {
    for (final row in _rows(localCatalog['variants'], '本机文件'))
      if (row['deletedAtMs'] == null &&
          row['assetKind'] == 'cdAlbum' &&
          KonataMediaExtensions.isCueSheetFile(row['fileName'] as String))
        row['id']: row,
  };
  final trustedLocalSources = {
    for (final row in _rows(localCatalog['mediaSources'], '本机媒体源'))
      if (row['deletedAtMs'] == null && row['kind'] == 'local') row['id'],
  };
  final cueCache = <String, List<LegacyCueTrack>>{};
  final episodes = _rows(catalog['episodes'], '分集');
  final variants = _rows(catalog['variants'], '媒体版本');
  final sources = _rows(catalog['mediaSources'], '媒体源');
  final result = <Map<String, Object?>>[];
  final keys = <String>{};
  final targets = <String>{};
  for (final row in rows) {
    _onlyKeys(row, {
      'playbackKey',
      'canonicalWorkKey',
      'secondaryWorkKeys',
      'seasonNumber',
      'episodeNumber',
      'isAudio',
      'episodeTitle',
      'positionSeconds',
      'durationSeconds',
      'isCompleted',
      'playedAtMs',
      'updatedAtMs',
      'sourceDeviceId',
    }, '播放记录');
    final isAudio = row['isAudio'];
    if (isAudio is! bool) failLegacyBackup('播放媒体类型无效');
    final primary = _string(row['canonicalWorkKey'], '播放作品身份');
    final rawSecondary = row['secondaryWorkKeys'] == null ? <Object?>[] : _list(row['secondaryWorkKeys'], '辅助身份');
    final aliases = {primary, for (final key in rawSecondary) _string(key, '辅助身份')};
    final matches = works.where((w) {
      if (w['deletedAtMs'] != null) return false;
      return aliases.contains(w['canonicalWorkKey']) ||
          (w['secondaryWorkKeys'] is List && (w['secondaryWorkKeys']! as List).any(aliases.contains));
    }).toList();
    if (matches.length != 1) failLegacyBackup('播放记录无法唯一关联作品');
    final work = matches.single;
    final season = _integer(row['seasonNumber'], '季号');
    final number = row['episodeNumber'] == null ? null : _integer(row['episodeNumber'], '集号');
    final title = _string(row['episodeTitle'], '播放标题', allowEmpty: true);
    final workVariants = variants.where((v) => v['workId'] == work['id'] && v['deletedAtMs'] == null);
    final workId = _string(work['id'], '作品标识');
    final Map<String, Object?> variant;
    final String epId;
    final String id;
    if (isAudio) {
      final resolved = await _resolveLegacyAudio(
        workVariants,
        title,
        number,
        trustedCues,
        trustedLocalSources,
        cueCache,
        readCue,
      );
      variant = resolved.variant;
      final variantId = _string(variant['id'], '物理版本');
      final suffix = resolved.track == null ? '' : '#cue:${resolved.track}';
      epId = 'cd::$variantId$suffix';
      id = 'cd::$workId::$variantId$suffix';
    } else {
      final eps = episodes
          .where(
            (e) =>
                e['workId'] == workId &&
                e['deletedAtMs'] == null &&
                e['seasonNumber'] == season &&
                e['episodeNumber'] == number,
          )
          .toList();
      if (eps.length != 1 || eps.single['category'] != 'main') {
        failLegacyBackup('播放记录无法唯一关联正片分集');
      }
      final ep = eps.single;
      final candidates = workVariants.where((v) => v['episodeId'] == ep['id']).toList();
      if (candidates.length != 1 || candidates.single['assetKind'] != 'video') {
        failLegacyBackup('播放记录无法唯一关联物理视频版本');
      }
      variant = candidates.single;
      epId = _string(ep['id'], '分集标识');
      id = '$workId::$epId';
    }
    final srcs = sources.where((s) => s['id'] == variant['sourceId'] && s['deletedAtMs'] == null).toList();
    if (srcs.length != 1) failLegacyBackup('播放记录媒体源不存在');
    final kind = MediaSourceKind.values.where((k) => k.name == srcs.single['kind']).singleOrNull;
    if (kind == null) failLegacyBackup('播放来源无效');
    final legacyKey = SyncSanitizer.buildPlaybackKey(
      canonicalWorkKey: primary,
      seasonNumber: season,
      episodeNumber: isAudio ? null : number,
      isAudio: isAudio,
      audioTrackHint: isAudio ? title : null,
    );
    if (legacyKey != row['playbackKey'] || !keys.add(legacyKey)) {
      failLegacyBackup('旧播放逻辑键无效或重复');
    }
    if (!targets.add(id)) failLegacyBackup('多个旧播放记录指向同一播放条目');
    final pos = _integer(row['positionSeconds'], '播放位置');
    final duration = _integer(row['durationSeconds'], '播放时长');
    if (row['isCompleted'] is! bool) failLegacyBackup('播放完成状态无效');
    result.add(
      SyncPlaybackHistoryItem(
        id: id,
        playbackKey: SyncSanitizer.buildPlaybackKey(
          canonicalWorkKey: primary,
          seasonNumber: season,
          episodeNumber: number,
          isAudio: isAudio,
          audioTrackHint: isAudio ? title : null,
        ),
        canonicalWorkKey: primary,
        secondaryWorkKeys: aliases.where((k) => k != primary).toList(),
        workId: workId,
        episodeId: epId,
        variantId: _string(variant['id'], '物理版本'),
        seasonNumber: season,
        episodeNumber: number,
        isAudio: isAudio,
        episodeTitle: title,
        sourceKind: kind,
        playedAtMs: _integer(row['playedAtMs'], '播放时间'),
        positionSeconds: pos,
        durationSeconds: duration,
        isCompleted: row['isCompleted'] == true,
        updatedAtMs: _integer(row['updatedAtMs'], '播放更新时间'),
        sourceDeviceId: row['sourceDeviceId'] == null ? device : _string(row['sourceDeviceId'], '播放设备'),
      ).toJson(),
    );
  }
  return result;
}

Future<({Map<String, Object?> variant, int? track})> _resolveLegacyAudio(
  Iterable<Map<String, Object?>> workVariants,
  String title,
  int? number,
  Map<Object?, Map<String, Object?>> trustedCues,
  Set<Object?> trustedLocalSources,
  Map<String, List<LegacyCueTrack>> cueCache,
  LegacyCueReader? readCue,
) async {
  final titleKey = SyncSanitizer.normalizeTitleKey(title);
  if (titleKey.isEmpty) failLegacyBackup('旧音频缺少可用于匹配的曲名');
  final matches = <({Map<String, Object?> variant, int? track})>[];
  final referencedIds = <Object?>{};
  for (final variant in workVariants) {
    if (variant['assetKind'] != 'cdAlbum') continue;
    final fileName = _string(variant['fileName'], '音频文件名');
    if (KonataMediaExtensions.isCueSheetFile(fileName)) {
      final cueId = _string(variant['id'], 'CUE 标识');
      final trusted = trustedCues[cueId];
      if (readCue == null ||
          trusted == null ||
          !trustedLocalSources.contains(variant['sourceId']) ||
          trusted['sourceId'] != variant['sourceId'] ||
          trusted['workId'] != variant['workId'] ||
          trusted['relativePath'] != variant['relativePath']) {
        failLegacyBackup('旧音频所属作品含 CUE，归档无法区分普通曲目与分轨；请先索引本机清单');
      }
      var tracks = cueCache[cueId];
      if (tracks == null) {
        if (cueCache.length >= 64) failLegacyBackup('旧音频 CUE 核验超出单次上限');
        tracks = await readCue(cueId);
        if (tracks == null || tracks.isEmpty || tracks.length > 99) {
          failLegacyBackup('本机 CUE 清单无法安全读取');
        }
        cueCache[cueId] = tracks;
      }
      final numbers = <int>{};
      final dir = p.posix.dirname(SyncSanitizer.normalizeRelativePath(variant['relativePath'] as String));
      for (final track in tracks) {
        final ref = track.fileName.replaceAll('\\', '/');
        if (track.number < 1 ||
            track.number > 99 ||
            !numbers.add(track.number) ||
            ref.isEmpty ||
            ref.startsWith('/') ||
            ref.contains(':') ||
            ref.contains('\x00') ||
            ref.split('/').contains('..')) {
          failLegacyBackup('本机 CUE 分轨编号或文件引用不合法');
        }
        final expected = p.posix.normalize(p.posix.join(dir, ref));
        final physical = workVariants
            .where(
              (v) =>
                  v['assetKind'] == 'cdAlbum' &&
                  v['sourceId'] == variant['sourceId'] &&
                  SyncSanitizer.normalizeRelativePath(v['relativePath'] as String) == expected &&
                  KonataMediaExtensions.isPlayableAudioFile(v['fileName'] as String),
            )
            .toList();
        if (physical.length != 1) failLegacyBackup('本机 CUE 母轨无法唯一关联索引文件');
        referencedIds.add(physical.single['id']);
        if (number == track.number && SyncSanitizer.normalizeTitleKey(track.title) == titleKey) {
          matches.add((variant: physical.single, track: track.number));
        }
      }
      continue;
    }
    final dot = fileName.lastIndexOf('.');
    final stem = dot > 0 ? fileName.substring(0, dot) : fileName;
    if (SyncSanitizer.normalizeTitleKey(stem) == titleKey) {
      matches.add((variant: variant, track: null));
    }
  }
  if (matches.any((match) => match.track == null && referencedIds.contains(match.variant['id']))) {
    failLegacyBackup('旧音频同时指向整轨文件与 CUE，无法安全区分');
  }
  if (matches.length != 1 ||
      !KonataMediaExtensions.isPlayableAudioFile(matches.single.variant['fileName']! as String)) {
    failLegacyBackup('旧音频无法按曲名唯一关联可播放文件');
  }
  return matches.single;
}

/// 旧墓碑没有物理标识，视频按逻辑键解析，音频借助同归档内已解析的记录。
Future<List<Map<String, Object?>>> _mergePlaybackTombstones(
  List<Map<String, Object?>> active,
  List<Map<String, Object?>> tombstones,
  Map<String, Object?> catalog,
  String device,
  Set<String> deletedAliases,
) async {
  final byId = <String, SyncPlaybackHistoryItem>{
    for (final item in active) item['id']! as String: SyncPlaybackHistoryItem.tryFromJson(item)!,
  };
  final audioByLegacyKey = {
    for (final item in byId.values)
      if (item.isAudio)
        SyncSanitizer.buildPlaybackKey(
          canonicalWorkKey: item.canonicalWorkKey,
          seasonNumber: item.seasonNumber,
          episodeNumber: null,
          isAudio: true,
          audioTrackHint: item.episodeTitle,
        ): item,
  };
  final seen = <String>{};
  for (final row in tombstones) {
    _onlyKeys(row, {'entityKey', 'entityType', 'deletedAtMs', 'deviceId'}, '删除墓碑');
    if (row['entityType'] != 'playback') failLegacyBackup('作品或其他旧版墓碑尚不能安全转换');
    final key = _string(row['entityKey'], '删除墓碑标识');
    final deletedAt = _integer(row['deletedAtMs'], '删除时间');
    if (deletedAt == 0) failLegacyBackup('删除时间无效');
    final source = _string(row['deviceId'], '删除设备');
    final audio = audioByLegacyKey[key];
    if (audio != null) {
      if (!seen.add(audio.id)) failLegacyBackup('多个旧删除墓碑指向同一音频条目');
      if (audio.effectiveTimestampMs <= deletedAt) {
        byId[audio.id] = audio.copyWith(updatedAtMs: deletedAt, sourceDeviceId: source, deletedAtMs: deletedAt);
      }
      continue;
    }
    final parsed = RegExp(r'^playback::(.+)::s([0-9]+)::(e[0-9]+|feature)$').firstMatch(key);
    if (parsed == null) failLegacyBackup('旧删除墓碑无法唯一关联播放条目');
    // 作品已按墓碑删除时，其播放墓碑没有可作用的现存条目。
    if (deletedAliases.contains(parsed.group(1))) continue;
    final number = parsed.group(3)!;
    final converted = await _convertPlaybacks(
      [
        {
          'playbackKey': key,
          'canonicalWorkKey': parsed.group(1),
          'seasonNumber': int.parse(parsed.group(2)!),
          if (number != 'feature') 'episodeNumber': int.parse(number.substring(1)),
          'isAudio': false,
          'episodeTitle': '',
          'positionSeconds': 0,
          'durationSeconds': 0,
          'isCompleted': false,
          'playedAtMs': deletedAt,
          'updatedAtMs': deletedAt,
          'sourceDeviceId': source,
        },
      ],
      catalog,
      device,
      catalog,
      null,
    );
    final candidate = SyncPlaybackHistoryItem.tryFromJson(converted.single)!;
    if (!seen.add(candidate.id)) failLegacyBackup('多个旧删除墓碑指向同一物理分集');
    final record = byId[candidate.id];
    if (record != null && record.effectiveTimestampMs > deletedAt) continue;
    byId[candidate.id] = (record ?? candidate).copyWith(
      updatedAtMs: deletedAt,
      sourceDeviceId: source,
      deletedAtMs: deletedAt,
    );
  }
  return [for (final item in byId.values) item.toJson()];
}

String _relative(Object? value) {
  final path = _string(value, '相对路径').replaceAll('\\', '/');
  final decoded = path
      .replaceAll(RegExp('%2e', caseSensitive: false), '.')
      .replaceAll(RegExp('%2f|%5c', caseSensitive: false), '/');
  if (decoded.startsWith('/') ||
      decoded.contains(':') ||
      decoded.split('/').any((s) => s.isEmpty || s == '.' || s == '..')) {
    failLegacyBackup('媒体相对路径不安全');
  }
  return path;
}

List<Object?> _list(Object? value, String name) {
  if (value is! List) failLegacyBackup('$name 结构无效');
  return List<Object?>.of(value);
}

List<Map<String, Object?>> _rows(Object? value, String name) => [
  for (final item in _list(value, name)) requireLegacyBackupObject(item, name),
];

String _string(Object? value, String name, {bool allowEmpty = false}) {
  if (value is! String || (!allowEmpty && value.trim().isEmpty)) {
    failLegacyBackup('$name 无效');
  }
  return value;
}

int _integer(Object? value, String name) {
  if (value is! int || value < 0) failLegacyBackup('$name 无效');
  return value;
}

void _onlyKeys(Map<String, Object?> map, Set<String> allowed, String name) {
  if (!map.keys.every(allowed.contains)) failLegacyBackup('$name 包含尚未映射的字段');
}
