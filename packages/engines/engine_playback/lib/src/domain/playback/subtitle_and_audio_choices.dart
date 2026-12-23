import 'package:engine_sources/engine_sources.dart' show SourcePathRules;
import 'package:konata_contracts/konata_contracts.dart';
import 'track_preferences.dart';

part 'subtitle_and_audio_choices_semantics.dart';

/// 面向播放器界面与切换菜单的标准化字幕候选项（内嵌与外挂去重统一 + 智能语义提炼）。
class SubtitleChoice {
  /// 创建字幕候选项。
  const SubtitleChoice({
    this.mpvTrackId,
    required this.title,
    this.language = '',
    this.codec = '',
    this.externalPath,
    this.isExternal = false,
    this.isCloudSubset = false,
    this.isDefault = false,
    this.isForced = false,
    this.selected = false,
  });

  /// 已挂载至 libmpv 时的轨道 ID；未挂载的外部文件暂为 null（切换时按需挂载）。
  final int? mpvTrackId;

  /// 显示标题或原始文件名。
  final String title;

  /// 语言标签。
  final String language;

  /// 编码格式（如 `ass` / `subrip` / `pgs` / `vobsub`）。
  final String codec;

  /// 外部字幕路径或 URL。
  final String? externalPath;

  /// 是否属于外挂字幕。
  final bool isExternal;

  /// 是否为经云端字体子集化生成的独立内存对比轨道。
  final bool isCloudSubset;

  /// 是否默认轨。
  final bool isDefault;

  /// 是否强制字幕。
  final bool isForced;

  /// 当前是否激活。
  final bool selected;

  /// 语义化解析结果（语言 + 附加标记 + 字幕组 + 来源格式徽标 + 原始提示）。
  TrackSemanticInfo get semanticInfo => _TrackSemanticExtractor.describeSubtitle(
    title: title,
    language: language,
    codec: codec,
    externalPath: externalPath,
    isExternal: isExternal,
    isDefault: isDefault,
    isForced: isForced,
  );

  /// 界面主展示文本（例如 `简日双语 · UHA-WINGS&VCB-Studio`）。
  String get primaryTitle => semanticInfo.primaryTitle;

  /// 右侧简洁来源/格式角标（例如 `外挂 ASS` / `子集化` / `内封 SRT`）。
  String get sourceFormatBadge => isCloudSubset ? '子集化' : semanticInfo.sourceFormatBadge;

  /// 悬停完整原始文件名或轨道详情提示文案。
  String get rawTooltip => isCloudSubset ? '${semanticInfo.rawTooltip} · 云端子集化字库' : semanticInfo.rawTooltip;

  /// 面向 UI 菜单与无障碍读屏的完整语义描述。
  String get displayLabel => '$primaryTitle [$sourceFormatBadge]${isDefault ? ' · 默认' : ''}';
}

/// 面向播放器界面与切换菜单的标准化音轨候选项（内嵌与 `.mka/.flac` 外挂去重统一 + 智能语义提炼）。
class AudioTrackChoice {
  /// 创建音轨候选项。
  const AudioTrackChoice({
    this.mpvTrackId,
    required this.title,
    this.language = '',
    this.codec = '',
    this.channelCount,
    this.sampleRateHz,
    this.externalPath,
    this.isExternal = false,
    this.isDefault = false,
    this.selected = false,
  });

  /// 已挂载至 libmpv 时的轨道 ID。
  final int? mpvTrackId;

  /// 轨道标题或原始文件名。
  final String title;

  /// 语言代码。
  final String language;

  /// 编解码器。
  final String codec;

  /// 声道数。
  final int? channelCount;

  /// 采样率（Hz）。
  final int? sampleRateHz;

  /// 外挂音频文件路径。
  final String? externalPath;

  /// 是否为外挂音轨。
  final bool isExternal;

  /// 是否默认音轨。
  final bool isDefault;

  /// 当前是否激活。
  final bool selected;

  /// 是否为无损音频格式。
  bool get isLossless => TrackPreferences.isLosslessCodec(codec);

  /// 语义化解析结果（语言 + 评论/主音轨标记 + 声道 + 来源格式徽标）。
  TrackSemanticInfo get semanticInfo => _TrackSemanticExtractor.describeAudio(
    title: title,
    language: language,
    codec: codec,
    channelCount: channelCount,
    externalPath: externalPath,
    isExternal: isExternal,
  );

  /// 界面主展示文本（例如 `日语 · 2ch` / `日语 · 评论 · 2ch`）。
  String get primaryTitle => semanticInfo.primaryTitle;

  /// 右侧简洁来源/格式角标（例如 `内封 FLAC` / `外挂 MKA`）。
  String get sourceFormatBadge => semanticInfo.sourceFormatBadge;

  /// 悬停完整原始文件名或轨道详情提示文案。
  String get rawTooltip => semanticInfo.rawTooltip;

  /// 面向 UI 菜单与无障碍读屏的一行描述文案。
  String get displayLabel => '$primaryTitle [$sourceFormatBadge]';
}

/// 同源外挂字幕与外挂音轨文件发现与合并去重构建器（纯字符串规则，跨本地与 WebDAV/SMB）。
class SubtitleAndAudioChoices {
  SubtitleAndAudioChoices._();

  /// 支持的外挂字幕扩展名集合（统一引用领域权威常量表）。
  static const Set<String> subtitleExtensions = KonataMediaExtensions.subtitle;

  /// 支持挂载为外部音轨的扩展名集合（传递给 `audio-files-append`）。
  static const Set<String> externalAudioExtensions = KonataMediaExtensions.externalAudio;

  /// 提取小写文件扩展名（含点号，如 `.ass`）。
  static String extensionOf(String pathOrName) => KonataMediaExtensions.extensionOf(pathOrName);

  /// 提取不含目录与最终扩展名的文件名。
  static String stemOf(String pathOrName) {
    final normalized = pathOrName.replaceAll('\\', '/');
    final fileName = normalized.split('/').last;
    final dot = fileName.lastIndexOf('.');
    return dot <= 0 ? fileName : fileName.substring(0, dot);
  }

  /// 检查 [candidatePath] 是否与 [videoPath] 构成同名或带语言/音轨后缀的外挂音轨匹配。
  static List<String> findMatchingExternalAudioPaths({
    required String videoRelativePath,
    required Iterable<String> candidatePaths,
  }) {
    final videoDir = SourcePathRules.parentDirOf(videoRelativePath).toLowerCase();
    final videoStem = stemOf(videoRelativePath).toLowerCase();
    if (videoStem.isEmpty) return const [];

    final matched = <String>[];
    final seenNormalized = <String>{};

    for (final raw in candidatePaths) {
      final candidate = raw.replaceAll('\\', '/');
      final ext = extensionOf(candidate);
      if (!externalAudioExtensions.contains(ext)) continue;

      final candDir = SourcePathRules.parentDirOf(candidate).toLowerCase();
      final inSameDir = candDir == videoDir;
      final inAudioSubdir =
          videoDir.isEmpty && (candDir == 'audio' || candDir == 'sp audio') ||
          (videoDir.isNotEmpty && (candDir == '$videoDir/audio' || candDir == '$videoDir/sp audio'));
      if (!inSameDir && !inAudioSubdir) continue;

      final candStem = stemOf(candidate).toLowerCase();
      final matchesStem =
          candStem == videoStem ||
          candStem.startsWith('$videoStem.') ||
          candStem.startsWith('${videoStem}_') ||
          candStem.startsWith('$videoStem ') ||
          candStem.startsWith('$videoStem[');
      if (!matchesStem) continue;

      final key = candidate.toLowerCase();
      if (seenNormalized.add(key)) {
        matched.add(raw);
      }
    }
    matched.sort();
    return matched;
  }

  /// 合并内嵌字幕与外挂字幕文件列表，对已作为 VobSub `.idx+.sub` 配对及同源文件派生的 `memory://` 内存轨（如 OpenCC 繁简转换）精准去重，
  /// 同时将云端子集化内存轨保留为独立对比条目（角标显示为「子集化」），便于原字幕与子集化字幕随时切换对比。
  static List<SubtitleChoice> mergeSubtitles({
    required List<MpvTrackInfo> mpvTracks,
    required List<String> discoveredExternalPaths,
    Map<int, String> mountedSourcePathsByTrackId = const {},
    Set<int> cloudSubsetTrackIds = const {},
    int? authoritativeSelectedTrackId,
  }) {
    final results = <SubtitleChoice>[];
    final mountedKeys = <String>{};
    final indexByMountedSlotKey = <String, int>{};

    for (final track in mpvTracks) {
      if (track.type != MpvTrackType.subtitle) continue;
      final mappedSource = mountedSourcePathsByTrackId[track.id];
      final isCloudSubset = cloudSubsetTrackIds.contains(track.id);
      final rawExt = track.externalFilename;
      final isMemoryPseudoPath = rawExt != null && rawExt.trim().startsWith('memory://');
      final hasMappedSource = mappedSource != null && mappedSource.trim().isNotEmpty;
      final effectiveExtPath = hasMappedSource ? mappedSource.trim() : (isMemoryPseudoPath ? null : rawExt);

      String? sourceDedupKey;
      if (effectiveExtPath != null && effectiveExtPath.isNotEmpty) {
        sourceDedupKey = _normalizeDedupKey(effectiveExtPath);
        mountedKeys.add(sourceDedupKey);
      }
      final trimmedTitle = track.title.trim();
      if ((track.isExternal || isMemoryPseudoPath || hasMappedSource) && trimmedTitle.isNotEmpty) {
        mountedKeys.add(_normalizeDedupKey(trimmedTitle));
      }

      // 经内存引擎由同一外挂物理文件派生的轨道统一保留原始文件名作为标题，避免 `[简]`/`[繁]`/`[子集]` 后缀污染语种识别。
      final canonicalSourceFileName = hasMappedSource ? effectiveExtPath!.replaceAll('\\', '/').split('/').last : '';
      final fallbackTitle = canonicalSourceFileName.isNotEmpty
          ? canonicalSourceFileName
          : (trimmedTitle.isNotEmpty
                ? trimmedTitle
                : (effectiveExtPath != null && effectiveExtPath.isNotEmpty
                      ? effectiveExtPath.replaceAll('\\', '/').split('/').last
                      : ''));

      final isSelected = authoritativeSelectedTrackId != null
          ? (authoritativeSelectedTrackId > 0 && track.id == authoritativeSelectedTrackId)
          : track.selected;

      final choice = SubtitleChoice(
        mpvTrackId: track.id,
        title: fallbackTitle,
        language: track.lang,
        codec: track.codec,
        externalPath: effectiveExtPath,
        isExternal: track.isExternal || isMemoryPseudoPath || hasMappedSource,
        isCloudSubset: isCloudSubset,
        isDefault: track.isDefault,
        isForced: track.isForced,
        selected: isSelected,
      );

      // 同一外挂源文件同时存在原文轨与 OpenCC/调轴派生轨时合并为唯一一行；
      // 云端子集化轨采用独立槽位键保留在原轨紧邻下方，实现原字幕与子集化字幕的真实往返对比。
      if (hasMappedSource && sourceDedupKey != null) {
        final slotKey = isCloudSubset ? '$sourceDedupKey::cloud_subset' : sourceDedupKey;
        final existingIdx = indexByMountedSlotKey[slotKey];
        if (existingIdx != null) {
          if (choice.selected && !results[existingIdx].selected) {
            results[existingIdx] = choice;
          }
          continue;
        }
        if (isCloudSubset) {
          final originalIdx = indexByMountedSlotKey[sourceDedupKey];
          if (originalIdx != null && originalIdx + 1 <= results.length) {
            final insertAt = originalIdx + 1;
            results.insert(insertAt, choice);
            // 同步后移索引，确保后续同源查找位置准确。
            for (final entry in indexByMountedSlotKey.entries.toList()) {
              if (entry.value >= insertAt) {
                indexByMountedSlotKey[entry.key] = entry.value + 1;
              }
            }
            indexByMountedSlotKey[slotKey] = insertAt;
            continue;
          }
        }
        indexByMountedSlotKey[slotKey] = results.length;
      }

      results.add(choice);
    }

    // 处理 .idx/.sub VobSub 成对文件：存在同名 .idx 时跳过独立 .sub
    final idxStems = <String>{};
    for (final p in discoveredExternalPaths) {
      if (extensionOf(p) == '.idx') {
        idxStems.add(_stemDirKey(p));
      }
    }

    for (final path in discoveredExternalPaths) {
      final ext = extensionOf(path);
      if (!subtitleExtensions.contains(ext)) continue;
      if (ext == '.sub' && idxStems.contains(_stemDirKey(path))) {
        continue;
      }
      final key = _normalizeDedupKey(path);
      if (mountedKeys.contains(key)) continue;
      mountedKeys.add(key);

      final fileName = path.replaceAll('\\', '/').split('/').last;
      final extCodec = ext.isNotEmpty ? ext.substring(1) : '';
      results.add(
        SubtitleChoice(
          title: fileName,
          codec: extCodec == 'idx' ? 'vobsub' : extCodec,
          externalPath: path,
          isExternal: true,
        ),
      );
    }

    return results;
  }

  /// 合并内嵌音轨与外挂 `.mka/.flac` 音轨列表并去重。
  static List<AudioTrackChoice> mergeAudioTracks({
    required List<MpvTrackInfo> mpvTracks,
    required List<String> discoveredExternalAudioPaths,
  }) {
    final results = <AudioTrackChoice>[];
    final mountedKeys = <String>{};

    for (final track in mpvTracks) {
      if (track.type != MpvTrackType.audio) continue;
      final extPath = track.externalFilename;
      if (extPath != null && extPath.isNotEmpty) {
        mountedKeys.add(_normalizeDedupKey(extPath));
      }
      final fallbackTitle = track.title.trim().isNotEmpty
          ? track.title.trim()
          : (extPath != null && extPath.isNotEmpty ? extPath.replaceAll('\\', '/').split('/').last : '');
      results.add(
        AudioTrackChoice(
          mpvTrackId: track.id,
          title: fallbackTitle,
          language: track.lang,
          codec: track.codec,
          channelCount: track.channelCount,
          sampleRateHz: track.sampleRateHz,
          externalPath: extPath,
          isExternal: track.isExternal,
          isDefault: track.isDefault,
          selected: track.selected,
        ),
      );
    }

    for (final path in discoveredExternalAudioPaths) {
      final ext = extensionOf(path);
      if (!externalAudioExtensions.contains(ext)) continue;
      final key = _normalizeDedupKey(path);
      if (mountedKeys.contains(key)) continue;
      mountedKeys.add(key);

      final fileName = path.replaceAll('\\', '/').split('/').last;
      results.add(
        AudioTrackChoice(
          title: fileName,
          codec: ext.isNotEmpty ? ext.substring(1) : '',
          externalPath: path,
          isExternal: true,
        ),
      );
    }

    return results;
  }

  static String _normalizeDedupKey(String raw) {
    final normalized = raw.replaceAll('\\', '/').trim();
    // 针对本地 HTTP 网桥代理 URL（可能含 query token），取解码后的文件名做辅助去重键。
    final withoutQuery = normalized.split('?').first;
    final tail = withoutQuery.split('/').last;
    try {
      return Uri.decodeComponent(tail).toLowerCase();
    } catch (_) {
      return tail.toLowerCase();
    }
  }

  static String _stemDirKey(String path) {
    final normalized = path.replaceAll('\\', '/').toLowerCase();
    final dot = normalized.lastIndexOf('.');
    return dot > 0 ? normalized.substring(0, dot) : normalized;
  }
}
