import 'dart:math' as math;

import 'package:engine_playback/engine_playback.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import 'audio_playback_models.dart';

/// 基于路径层级的轻量 CD 专辑分组结果。
class AudioAlbumGroupInfo {
  /// 创建 CD 专辑分组描述。
  const AudioAlbumGroupInfo({
    required this.albumKey,
    required this.chipLabel,
    this.discLabel,
  });

  /// 稳定的小写化路径分组键。
  final String albumKey;

  /// 用于界面的精简专辑标题。
  final String chipLabel;

  /// 若位于多碟子目录（如 `CD1`/`Disc 2`），记录碟片标签。
  final String? discLabel;
}

/// 纯函数音频播放队列构建器（支持普通音轨、孤立 `.cue` 与伴随 `.cue` 动态分轨展开/收起）。
abstract final class AudioPlaybackQueueBuilder {
  static final RegExp _trackNumPrefixRegex = RegExp(
    r'^(?:\d{1,2}[-.]\d{1,3}|\d{1,3})[\s._-]+',
  );
  static final RegExp _genericTrackStemRegex = RegExp(
    r'^(?:track|tr|disc|cd)?[\s._-]*\d{1,3}$',
    caseSensitive: false,
  );
  static final RegExp _discFolderRegex = RegExp(
    r'^(?:disc|cd|disk)\s*(\d+)$',
    caseSensitive: false,
  );
  static final RegExp _containerFolderRegex = RegExp(
    r'^(?:cd|cds|music|ost|soundtrack|bgm|scans?|booklet|extras?|specials?|sp|bonus)$',
    caseSensitive: false,
  );

  /// 剥离音轨文件名前置曲目编号（例如 `01. Track` -> `Track`）。
  static String stripAudioTrackNumberPrefix(String fileName) {
    return _stripTrackPrefix(p.basenameWithoutExtension(fileName).trim());
  }

  static String _stripTrackPrefix(String stem) {
    final stripped = stem.replaceFirst(_trackNumPrefixRegex, '').trim();
    return stripped.isEmpty ? stem : stripped;
  }

  /// 判断剥去后缀与编号后的纯文本是否仅剩下通用轨道代号（如 `Track01`）。
  static bool isGenericTrackStem(String stem) {
    final trimmed = stem.trim();
    if (trimmed.isEmpty) return true;
    return _genericTrackStemRegex.hasMatch(trimmed);
  }

  /// 从变体相对路径提炼专辑键与展示标题，避免跨目录串碟。
  static AudioAlbumGroupInfo resolveAlbumGroup(
    String relativePath, {
    required String fallbackAlbumTitle,
  }) {
    final normalized = normalizeQueuePath(relativePath);
    return _albumFromDirectory(p.posix.dirname(normalized), fallbackAlbumTitle);
  }

  static AudioAlbumGroupInfo _albumFromDirectory(
    String dirPath,
    String fallbackAlbumTitle,
  ) {
    if (dirPath.isEmpty || dirPath == '.') {
      return AudioAlbumGroupInfo(
        albumKey: 'root',
        chipLabel: fallbackAlbumTitle,
      );
    }
    final trimmed = dirPath
        .split('/')
        .where((s) => s.trim().isNotEmpty)
        .toList();
    if (trimmed.isEmpty) {
      return AudioAlbumGroupInfo(
        albumKey: 'root',
        chipLabel: fallbackAlbumTitle,
      );
    }

    String? discLabel;
    final discMatch = _discFolderRegex.firstMatch(trimmed.last.trim());
    if (discMatch != null && trimmed.length >= 2) {
      discLabel = 'Disc ${discMatch.group(1)}';
      trimmed.removeLast();
    }

    while (trimmed.length > 1 && _containerFolderRegex.hasMatch(trimmed.last)) {
      trimmed.removeLast();
    }

    final rawAlbum = trimmed.last.trim();
    final albumKey = trimmed.map((s) => s.toLowerCase()).join('/');
    return AudioAlbumGroupInfo(
      albumKey: albumKey.isEmpty ? 'root' : albumKey,
      chipLabel: rawAlbum.isEmpty ? fallbackAlbumTitle : rawAlbum,
      discLabel: discLabel,
    );
  }

  /// 标准化队列路径（统一正斜杠并消除前导斜杠）。
  static String normalizeQueuePath(String raw) {
    final normalized = raw.replaceAll('\\', '/').trim();
    return normalized.startsWith('/') ? normalized.substring(1) : normalized;
  }

  /// 根据队列条目计算友好的展示曲目标题（兼容泛化文件名并保留扩展多碟信息）。
  static String resolveAudioTrackTitle({
    required String fileName,
    required String relativePath,
    required String albumTitle,
    String? cueTrackTitle,
    AudioAlbumGroupInfo? resolvedGroup,
  }) {
    if (cueTrackTitle != null && cueTrackTitle.trim().isNotEmpty) {
      return cueTrackTitle.trim();
    }
    final baseStem = p.basenameWithoutExtension(fileName);
    final stripped = _stripTrackPrefix(baseStem.trim());
    if (!isGenericTrackStem(stripped)) {
      return stripped;
    }
    final group =
        resolvedGroup ??
        resolveAlbumGroup(relativePath, fallbackAlbumTitle: albumTitle);
    return group.discLabel != null
        ? '${group.chipLabel} · ${group.discLabel} · $baseStem'
        : baseStem;
  }

  /// 获取某队列条目真实对应的物理音频文件相对路径。
  static String resolvePhysicalMediaPath(AudioQueueItem item) {
    return item.variant.relativePath;
  }

  /// 判断路径后缀是否为 `.cue` 分轨索引清单。
  static bool isCueManifestPath(String relativePath) {
    return p.extension(relativePath).toLowerCase() == '.cue';
  }

  /// 判断两条队列项目是否指向同一媒体源与同一物理流（用于分轨天然连续接力）。
  static bool isSamePhysicalStream(AudioQueueItem? a, AudioQueueItem? b) {
    if (a == null || b == null) return false;
    return a.sourceId == b.sourceId &&
        normalizeQueuePath(resolvePhysicalMediaPath(a)) ==
            normalizeQueuePath(resolvePhysicalMediaPath(b));
  }

  /// 从已解析 `.cue` 清单提取位于同目录的候选音频兄弟路径列表（小写去重）。
  static List<String> extractDirectCueSiblingPaths(
    CueSheet sheet,
    String cueRelativePath,
  ) {
    final cueDir = p.posix.dirname(normalizeQueuePath(cueRelativePath));
    final seen = <String>{};
    final result = <String>[];
    for (final track in sheet.tracks) {
      final rawFile = track.fileName.trim();
      if (rawFile.isEmpty) continue;
      final candidateName = p.posix.basename(rawFile.replaceAll('\\', '/'));
      if (candidateName.isEmpty) continue;
      final joined = cueDir == '.' || cueDir.isEmpty
          ? candidateName
          : '$cueDir/$candidateName';
      final lower = joined.toLowerCase();
      if (seen.add(lower)) {
        result.add(joined);
      }
    }
    return result;
  }

  /// 根据专辑音乐变体列表构建音频队列，自动整合或隐身配对 `.cue` 清单头。
  static List<AudioQueueItem> buildInitialQueue({
    required WorkRecord work,
    required List<MediaVariantRecord> variants,
    required Map<String, MediaSourceView> sourceById,
    MediaVariantRecord? initialVariant,
    CueSheet? initialCueSheet,
    int? initialCueTrackIndex,
    String? activeAlbumKey,
  }) {
    final files = [
      for (final v in variants)
        if (v.assetKind == AssetKind.cdAlbum) _QueueFile(v),
    ];
    if (files.isEmpty) return const [];

    final albums = <String, AudioAlbumGroupInfo>{};
    AudioAlbumGroupInfo albumOf(_QueueFile file) => albums[file.directory] ??=
        _albumFromDirectory(file.directory, work.title);

    var sorted = files;
    final selected = activeAlbumKey?.trim().toLowerCase();
    if (selected != null && selected.isNotEmpty) {
      final matched = files
          .where((f) => albumOf(f).albumKey == selected)
          .toList();
      if (matched.isNotEmpty) sorted = matched;
    }
    // 排序使用原始路径。清单匹配单独统一斜杠，保留原有同路径顺序。
    sorted.sort((a, b) => a.sortKey.compareTo(b.sortKey));

    final cues = <_QueueFile>[];
    final audios = <_QueueFile>[];
    for (final file in sorted) {
      (file.isCue ? cues : audios).add(file);
    }

    final paired = <(SourceId, String), String>{};
    final orphans = <_QueueFile>[];
    if (cues.isNotEmpty) {
      final byPath = {for (final audio in audios) audio.key: audio};
      // 同名配对失败时才建立目录索引。来源独立，多个候选保持歧义。
      late final unique = _uniqueAudioByDirectory(audios);
      for (final cue in cues) {
        final source = cue.variant.sourceId;
        final directory = cue.directory.toLowerCase();
        final pair =
            _findSameNameAudio(source, cue.path, directory, byPath) ??
            unique[(source, directory)];
        if (pair == null) {
          orphans.add(cue);
        } else {
          paired[pair.key] ??= cue.variant.relativePath;
        }
      }
    }

    final items = <AudioQueueItem>[];
    for (final file in audios.followedBy(orphans)) {
      final v = file.variant;
      final source = sourceById[v.sourceId.value];
      if (source == null) continue;
      final group = albumOf(file);
      items.add(
        AudioQueueItem(
          itemId: v.id.value,
          workId: work.id,
          sourceId: v.sourceId,
          variantId: v.id,
          title: resolveAudioTrackTitle(
            fileName: v.fileName,
            relativePath: v.relativePath,
            albumTitle: group.chipLabel,
            resolvedGroup: group,
          ),
          artist: '',
          album: group.chipLabel,
          albumKey: group.albumKey,
          fileName: v.fileName,
          relativePath: v.relativePath,
          source: source,
          variant: v,
          cueSheetPath: file.isCue
              ? v.relativePath
              : paired.isEmpty
              ? null
              : paired[file.key],
          knownFileSize: v.fileSize,
          posterRef: work.posterRef,
          posterFallback: work.posterFallback,
          bangumiSubjectId: work.bangumiId,
        ),
      );
    }
    if (initialVariant == null || initialCueSheet == null) return items;
    return expandInitialCue(
      queue: items,
      work: work,
      initialVariant: initialVariant,
      sheet: initialCueSheet,
    );
  }

  /// 直接在已配对的队列上展开首播清单。轨号只用于后续定位，孤立清单仍需另行解析宿主。
  static List<AudioQueueItem> expandInitialCue({
    required List<AudioQueueItem> queue,
    required WorkRecord work,
    required MediaVariantRecord initialVariant,
    required CueSheet sheet,
  }) {
    if (sheet.tracks.isEmpty) return queue;
    final target = normalizeQueuePath(
      initialVariant.relativePath,
    ).toLowerCase();
    List<AudioQueueItem>? expanded;
    for (var i = 0; i < queue.length; i++) {
      final item = queue[i];
      final cue = item.cueSheetPath;
      if (cue == null ||
          item.isCueTrack ||
          item.sourceId != initialVariant.sourceId ||
          p.extension(item.fileName).toLowerCase() == '.cue' ||
          (normalizeQueuePath(item.relativePath).toLowerCase() != target &&
              normalizeQueuePath(cue).toLowerCase() != target)) {
        expanded?.add(item);
        continue;
      }
      expanded ??= queue.sublist(0, i);
      expanded.addAll(
        _buildExpandedCueTrackItems(
          work: work,
          audioVariant: item.variant,
          audioSource: item.source,
          cueRelativePath: cue,
          sheet: sheet,
          albumTitle: item.album,
          albumKey: item.albumKey,
        ),
      );
    }
    return expanded ?? queue;
  }

  /// 在队列中定位初始起播索引（优先匹配目标轨号、其次匹配初始变体）。
  static int resolveTargetQueueIndex({
    required List<AudioQueueItem> queue,
    MediaVariantRecord? initialVariant,
    int? initialCueTrackIndex,
  }) {
    if (queue.isEmpty) return -1;
    if (initialVariant != null) {
      final targetLower = normalizeQueuePath(
        initialVariant.relativePath,
      ).toLowerCase();
      bool matches(AudioQueueItem item) =>
          item.variantId == initialVariant.id ||
          (item.sourceId == initialVariant.sourceId &&
              (normalizeQueuePath(item.cueSheetPath ?? '').toLowerCase() ==
                      targetLower ||
                  normalizeQueuePath(item.relativePath).toLowerCase() ==
                      targetLower));
      if (initialCueTrackIndex != null) {
        final trackHit = queue.indexWhere(
          (item) => item.cueTrackIndex == initialCueTrackIndex && matches(item),
        );
        if (trackHit >= 0) return trackHit;
      }
      final exactHit = queue.indexWhere(matches);
      if (exactHit >= 0) return exactHit;
    }
    return 0;
  }

  /// 生成当前队列的物理播放顺序表（支持顺序模式与确定起点随机洗牌）。
  static List<int> buildPlayOrder({
    required int length,
    required int currentIndex,
    required bool shuffle,
    math.Random? random,
  }) {
    if (length <= 0) return const [];
    if (!shuffle) return List<int>.generate(length, (i) => i);
    final rng = random ?? math.Random();
    if (currentIndex < 0 || currentIndex >= length) {
      return List<int>.generate(length, (i) => i)..shuffle(rng);
    }
    // 首位固定，余下元素保持原始顺序后原地洗牌，随机数的取值范围和次数不变。
    final order = List<int>.generate(
      length,
      (i) => i == 0 ? currentIndex : (i <= currentIndex ? i - 1 : i),
    );
    for (var last = length - 1; last > 1; last--) {
      final pick = 1 + rng.nextInt(last);
      final tail = order[last];
      order[last] = order[pick];
      order[pick] = tail;
    }
    return order;
  }

  /// 播放顺序是队列下标的排列。优先核对已知游标、顺序位置和随机起点。
  static int playOrderPosition(List<int> order, int index, {int? hint}) {
    if (index < 0 || index >= order.length) return -1;
    if (hint != null &&
        hint >= 0 &&
        hint < order.length &&
        order[hint] == index) {
      return hint;
    }
    if (order[index] == index) return index;
    if (order.first == index) return 0;
    return order.indexOf(index);
  }

  /// 针对队列中的未展开 `.cue` 清单头或伴随清单，就地替换展开虚拟分轨列表。
  static ({List<AudioQueueItem> queue, int insertedStart, int insertedCount})
  expandCueTracksInQueue({
    required List<AudioQueueItem> queue,
    required int targetIndex,
    required WorkRecord work,
    required AudioQueueItem resolvedAudioHost,
    required CueSheet sheet,
    required String cueRelativePath,
  }) {
    if (targetIndex < 0 ||
        targetIndex >= queue.length ||
        sheet.tracks.isEmpty) {
      return (queue: queue, insertedStart: targetIndex, insertedCount: 0);
    }

    final hostItem = queue[targetIndex];
    final expandedItems = _buildExpandedCueTrackItems(
      work: work,
      audioVariant: resolvedAudioHost.variant,
      audioSource: resolvedAudioHost.source,
      cueRelativePath: cueRelativePath,
      sheet: sheet,
      albumTitle: hostItem.album,
      albumKey: hostItem.albumKey,
    );
    if (expandedItems.isEmpty) {
      return (queue: queue, insertedStart: targetIndex, insertedCount: 0);
    }

    final nextQueue = List<AudioQueueItem>.from(queue);
    nextQueue.replaceRange(targetIndex, targetIndex + 1, expandedItems);
    return (
      queue: nextQueue,
      insertedStart: targetIndex,
      insertedCount: expandedItems.length,
    );
  }

  /// 同一清单路径可能存在于不同来源或对应多份物理音轨，不能跨版本合并。
  static bool sameCueGroup(AudioQueueItem a, AudioQueueItem b) {
    if (!a.isCueTrack ||
        !b.isCueTrack ||
        a.sourceId != b.sourceId ||
        a.variantId != b.variantId) {
      return false;
    }
    final left = a.cueSheetPath ?? a.relativePath;
    final right = b.cueSheetPath ?? b.relativePath;
    return left == right ||
        normalizeQueuePath(left).toLowerCase() ==
            normalizeQueuePath(right).toLowerCase();
  }

  /// 仅折叠指定版本的连续子轨，未指定位置时选中首个匹配组。
  static ({List<AudioQueueItem> queue, int newCurrentIndex})
  collapseCueTracksInQueue({
    required List<AudioQueueItem> queue,
    required int currentIndex,
    required String cueRelativePath,
    int? groupIndex,
  }) {
    final normTarget = normalizeQueuePath(cueRelativePath).toLowerCase();
    bool matches(AudioQueueItem item) =>
        item.isCueTrack &&
        normalizeQueuePath(item.cueSheetPath ?? '').toLowerCase() == normTarget;
    final index = groupIndex ?? queue.indexWhere(matches);
    if (index < 0 || index >= queue.length || !matches(queue[index])) {
      return (queue: queue, newCurrentIndex: currentIndex);
    }
    var firstIdx = index;
    var lastIdx = index;
    final selected = queue[index];
    while (firstIdx > 0 && sameCueGroup(queue[firstIdx - 1], selected)) {
      firstIdx--;
    }
    while (lastIdx + 1 < queue.length &&
        sameCueGroup(queue[lastIdx + 1], selected)) {
      lastIdx++;
    }
    final firstTrack = queue[firstIdx];
    final currentWasInsideGroup =
        currentIndex >= firstIdx && currentIndex <= lastIdx;
    final collapsedHeader = AudioQueueItem(
      itemId: firstTrack.variantId.value,
      workId: firstTrack.workId,
      sourceId: firstTrack.sourceId,
      variantId: firstTrack.variantId,
      title: resolveAudioTrackTitle(
        fileName: firstTrack.fileName,
        relativePath: firstTrack.relativePath,
        albumTitle: firstTrack.album,
      ),
      artist: firstTrack.artist,
      album: firstTrack.album,
      albumKey: firstTrack.albumKey,
      fileName: firstTrack.fileName,
      relativePath: firstTrack.relativePath,
      source: firstTrack.source,
      variant: firstTrack.variant,
      cueSheetPath: cueRelativePath,
      knownFileSize: firstTrack.knownFileSize,
      cueExpanded: false,
      posterRef: firstTrack.posterRef,
      posterFallback: firstTrack.posterFallback,
      bangumiSubjectId: firstTrack.bangumiSubjectId,
    );

    final removedCount = lastIdx - firstIdx;
    final nextQueue = List<AudioQueueItem>.from(queue);
    nextQueue.replaceRange(firstIdx, lastIdx + 1, [collapsedHeader]);
    int nextIndex = currentIndex;
    if (currentWasInsideGroup) {
      nextIndex = firstIdx;
    } else if (currentIndex > lastIdx) {
      nextIndex = currentIndex - removedCount;
    }
    return (queue: nextQueue, newCurrentIndex: nextIndex);
  }

  /// 生成用于展示层渲染的列表行，支持分轨组插入统一列表头。
  static List<AudioQueueDisplayRow> buildDisplayRows({
    required List<AudioQueueItem> queue,
    required int currentIndex,
  }) {
    final rows = <AudioQueueDisplayRow>[];
    AudioQueueItem? activeCueGroup;
    var ordinal = 0;
    for (var i = 0; i < queue.length; i++) {
      final item = queue[i];
      if (!item.isCueTrack) {
        activeCueGroup = null;
        rows.add(
          AudioQueueDisplayRow(
            kind: item.cueSheetPath != null
                ? AudioQueueDisplayRowKind.cueHeader
                : AudioQueueDisplayRowKind.singleTrack,
            queueIndex: i,
            item: item,
            displayOrdinal: ++ordinal,
            isActive: i == currentIndex,
          ),
        );
        continue;
      }

      if (activeCueGroup == null || !sameCueGroup(activeCueGroup, item)) {
        activeCueGroup = item;
        rows.add(
          AudioQueueDisplayRow(
            kind: AudioQueueDisplayRowKind.cueHeader,
            queueIndex: i,
            item: item,
            displayOrdinal: ++ordinal,
            isActive: false,
          ),
        );
      }
      rows.add(
        AudioQueueDisplayRow(
          kind: AudioQueueDisplayRowKind.cueTrack,
          queueIndex: i,
          item: item,
          displayOrdinal: null,
          isActive: i == currentIndex,
        ),
      );
    }
    return rows;
  }

  static Map<(SourceId, String), _QueueFile?> _uniqueAudioByDirectory(
    List<_QueueFile> audios,
  ) {
    final unique = <(SourceId, String), _QueueFile?>{};
    for (final audio in audios) {
      final directory = (audio.variant.sourceId, audio.directory.toLowerCase());
      unique[directory] = unique.containsKey(directory) ? null : audio;
    }
    return unique;
  }

  static _QueueFile? _findSameNameAudio(
    SourceId sourceId,
    String cueNorm,
    String cueDir,
    Map<(SourceId, String), _QueueFile> audioByLowerPath,
  ) {
    final cueStem = p.basenameWithoutExtension(cueNorm).toLowerCase();

    for (final ext in const ['.flac', '.wav', '.ape', '.wv', '.m4a', '.mp3']) {
      final exactCandidate = cueDir == '.'
          ? '$cueStem$ext'
          : '$cueDir/$cueStem$ext';
      final exact = audioByLowerPath[(sourceId, exactCandidate)];
      if (exact != null) return exact;
    }

    return null;
  }

  static List<AudioQueueItem> _buildExpandedCueTrackItems({
    required WorkRecord work,
    required MediaVariantRecord audioVariant,
    required MediaSourceView audioSource,
    required String cueRelativePath,
    required CueSheet sheet,
    required String albumTitle,
    required String albumKey,
  }) {
    final resolvedAlbum = sheet.title.trim().isNotEmpty
        ? sheet.title.trim()
        : albumTitle;
    final items = <AudioQueueItem>[];
    for (var i = 0; i < sheet.tracks.length; i++) {
      final track = sheet.tracks[i];
      final startSec = track.startSeconds;
      double? endSec = track.endSeconds;
      double estDurationSec = track.durationSeconds ?? 0.0;
      if (endSec == null && i + 1 < sheet.tracks.length) {
        final nextStart = sheet.tracks[i + 1].startSeconds;
        if (nextStart > startSec) {
          endSec = nextStart;
          estDurationSec = nextStart - startSec;
        }
      }
      final trackTitle = track.title.trim().isNotEmpty
          ? track.title.trim()
          : 'Track ${track.trackNumber.toString().padLeft(2, '0')}';
      final trackArtist = track.performer.trim().isNotEmpty
          ? track.performer.trim()
          : sheet.performer;

      items.add(
        AudioQueueItem(
          itemId: '${audioVariant.id.value}#cue:${track.trackNumber}',
          workId: work.id,
          sourceId: audioVariant.sourceId,
          variantId: audioVariant.id,
          title: trackTitle,
          artist: trackArtist,
          album: resolvedAlbum,
          albumKey: albumKey,
          fileName: audioVariant.fileName,
          relativePath: audioVariant.relativePath,
          source: audioSource,
          variant: audioVariant,
          isCueTrack: true,
          cueSheetPath: cueRelativePath,
          cueTrackIndex: track.trackNumber,
          cueTrackTitle: trackTitle,
          startSeconds: startSec,
          endSeconds: endSec,
          durationSeconds: estDurationSec,
          knownFileSize: audioVariant.fileSize,
          cueExpanded: true,
          posterRef: work.posterRef,
          posterFallback: work.posterFallback,
          bangumiSubjectId: work.bangumiId,
        ),
      );
    }
    return items;
  }
}

// 仅在一次建队中保留每个文件用到的路径形式。分碟标题使用原大小写。
final class _QueueFile {
  _QueueFile(this.variant);
  final MediaVariantRecord variant;
  late final isCue = p.extension(variant.fileName).toLowerCase() == '.cue';
  late final sortKey = variant.relativePath.toLowerCase();
  late final path = AudioPlaybackQueueBuilder.normalizeQueuePath(
    variant.relativePath,
  );
  late final directory = p.posix.dirname(path);
  late final key = (
    variant.sourceId,
    identical(path, variant.relativePath) ? sortKey : path.toLowerCase(),
  );
}
