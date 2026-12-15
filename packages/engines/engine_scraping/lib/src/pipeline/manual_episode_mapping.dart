import '../matching/directory_grouper.dart';
import '../matching/supplementary_subclassifier.dart';
import '../models/episode.dart';
import '../models/media_variant.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';
import '../parsing/bdrip_parser.dart';
import '../scraping/bangumi_models.dart';
import '../scraping/cloud_media_file_classifier.dart';
import '../scraping/scrape_rules.dart' show resolveExtraSlotAssignment;
import 'scrape_work_persister.dart';

/// 详情页和媒体库使用同一份分集归属。先在事务外解析，提交时只替换通过复核的文件映射。
final class ManualEpisodeMapping {
  ManualEpisodeMapping._();

  final _episodes = <String, Episode>{};
  final _byVariant = <String, String>{};

  /// 同一集的多个版本只需写一条逻辑分集。
  List<Episode> get episodes => _episodes.values.toList(growable: false);

  /// 以提交时的文件记录为准，保留解析期间补齐的编码、字幕等字段。
  List<MediaVariant> applyTo(List<MediaVariant> current) => [
    for (final v in current)
      if (_byVariant[v.id] case final id?)
        v.copyWith(episodeId: id, mappingLocked: true, workLocked: true),
  ];

  /// 明确指定的映射优先。自动补号必须跳过文件中已声明的集号与合并区间。
  static ManualEpisodeMapping build({
    required Work previous,
    required Work work,
    required Map<String, Episode> previousEpisodes,
    required List<MediaVariant> variants,
    required List<BangumiEpisodeEntry> bangumiEpisodes,
    TmdbSeasonDetail? season,
    int startEpisodeNumber = 1,
    Map<String, ({int season, int episode})>? customSlots,
  }) {
    final result = ManualEpisodeMapping._();
    final videos = _sortedVideoVariants(variants);
    if (startEpisodeNumber < 1) throw StateError('起始集号必须为正整数');
    if (customSlots != null && customSlots.isNotEmpty) {
      final ids = videos.map((v) => v.id).toSet();
      if (customSlots.keys.any((id) => !ids.contains(id))) {
        throw StateError('手动指定的文件不存在或已移走，请重新打开匹配窗口');
      }
    }
    final reserved = previousEpisodes.keys.toSet();
    final generated = <String, String>{};
    String allocate(String seed) => generated.putIfAbsent(
      seed,
      () => ScrapeWorkPersister.reserveEpisodeId(reserved, seed),
    );
    final groups = _partitionVideosForManualBind(
      videos,
      workTitle: work.title,
      forcedMainVariantIds: customSlots?.keys.toSet() ?? const {},
    );
    final pure = work.tmdbId == null;
    final sameSubject =
        work.bangumiId != null && work.bangumiId == previous.bangumiId;
    final sameSeason =
        !pure &&
        previous.tmdbId == work.tmdbId &&
        previous.tmdbMediaType == work.tmdbMediaType &&
        previous.matchedSeason == work.matchedSeason;
    final tmdbByNumber = {
      for (final ep in season?.episodes ?? const <TmdbEpisodeDetail>[])
        (ep.seasonNumber, ep.episodeNumber): ep,
    };
    var main = bangumiEpisodes
        .where((item) => item.type == 0)
        .toList(growable: false);
    if (main.isEmpty && (pure || work.matchedSeason == 0)) {
      main = bangumiEpisodes
          .where((item) => item.type == 1)
          .toList(growable: false);
    }
    final byNumber = BangumiEpisodeEntry.indexByNumber(main);
    final base = startEpisodeNumber;
    final defaultSeason = work.matchedSeason ?? 1;
    final useParsed =
        pure || work.tmdbMediaType == TmdbMediaType.tv && defaultSeason > 0;
    final parsedNumbers = [
      for (final entry in groups.mains)
        if (useParsed &&
            (entry.parsed.episode ?? 0) > 0 &&
            customSlots?[entry.variant.id] == null)
          entry.parsed.episode!,
    ];
    final shift = base > 1 && parsedNumbers.isNotEmpty
        ? base - parsedNumbers.reduce((a, b) => a < b ? a : b)
        : 0;
    final used = <({int first, int last})>[];
    final slots = <String, ({int season, int episode, int? end})>{};
    for (final entry in groups.mains) {
      final override = customSlots?[entry.variant.id];
      final parsed = entry.parsed;
      final first = parsed.episode;
      if (override == null && (!useParsed || first == null || first <= 0)) {
        continue;
      }
      final number = override?.episode ?? (first! + shift);
      final target = override?.season ?? defaultSeason;
      if (target < 0 || number <= 0) throw StateError('手动指定的季号或集号无效');
      final last = parsed.episodeEnd;
      final end = override == null && last != null && last > first!
          ? last + shift
          : null;
      if (end != null && end <= number) throw StateError('顺延后的合并集区间无效');
      slots[entry.variant.id] = (season: target, episode: number, end: end);
      if (target == defaultSeason) {
        used.add((first: number, last: end ?? number));
      }
    }

    // 只复用同一作品、同季、同一集号区间的主键，重绑不能使已有断点失去引用。
    final known = <(int, int, int?), Episode?>{};
    for (final old in previousEpisodes.values) {
      final number = old.episodeNumber;
      if (old.category != EpisodeCategory.main ||
          number == null ||
          old.extraType != null) {
        continue;
      }
      final key = (old.seasonNumber, number, old.episodeNumberEnd);
      known[key] = known.containsKey(key) ? null : old;
    }
    // 顺延补号按区间跳过已占位置，避免按最高集号展开或在整数上界回绕。
    used.sort((a, b) => a.first.compareTo(b.first));
    var index = 0;
    var next = base;
    for (final entry in groups.mains) {
      final variant = entry.variant;
      final slot = slots[variant.id];
      if (slot == null) {
        while (index < used.length && used[index].first <= next) {
          final last = used[index++].last;
          if (last >= next) next = last + 1;
        }
        if (next < 1) throw StateError('没有可用的正整数集号，请核对起始集');
      }
      final number = slot?.episode ?? next++;
      final target = slot?.season ?? defaultSeason;
      final end = slot?.end;
      final old = previousEpisodes[variant.episodeId];
      final existing =
          old != null &&
              old.category == EpisodeCategory.main &&
              old.extraType == null &&
              old.seasonNumber == target &&
              old.episodeNumber == number &&
              old.episodeNumberEnd == end
          ? old
          : known[(target, number, end)];
      final fallback = sameSubject || sameSeason ? existing : null;
      final id =
          existing?.id ??
          allocate(
            '${work.id}::main:$target:$number${end == null ? '' : '-$end'}::',
          );
      final tmdb = tmdbByNumber[(target, number)];
      final bgm =
          byNumber[number] ??
          (shift != 0 && slot != null && customSlots?[variant.id] == null
              ? byNumber[number - shift]
              : null);
      final title = _firstNonEmpty([
        tmdb?.title,
        bgm?.displayName,
        fallback?.title,
        groups.mains.length == 1 && entry.parsed.episode == null
            ? work.title
            : null,
        end == null ? '第 $number 话' : '第 $number–$end 话',
      ])!;
      result._episodes[id] = Episode(
        id: id,
        workId: work.id,
        seasonNumber: target,
        episodeNumber: number,
        episodeNumberEnd: end,
        title: title,
        overview: _firstNonEmpty([
          tmdb?.overview,
          fallback?.overview,
          work.overview,
        ]),
        stillPath: _firstNonEmpty([
          tmdb?.stillPath,
          fallback?.stillPath,
          if (work.tmdbMediaType == TmdbMediaType.movie) work.backdropPath,
        ]),
      );
      result._byVariant[variant.id] = id;
    }
    for (final entry in groups.extras) {
      result._addExtra(
        allocate: allocate,
        workId: work.id,
        workTitle: work.title,
        variant: entry.variant,
        parsed: entry.parsed,
        old: previousEpisodes[entry.variant.episodeId],
      );
    }
    return result;
  }

  void _addExtra({
    required String Function(String seed) allocate,
    required String workId,
    required String workTitle,
    required MediaVariant variant,
    required ParsedBdripRelease parsed,
    required Episode? old,
  }) {
    final slot = resolveExtraSlotAssignment(
      fileName: variant.fileName,
      relativePath: variant.relativePath,
      parsed: parsed,
      folderCleanTitle: workTitle,
    );
    final stemKey =
        slot.unnumberedStemKey ??
        SupplementarySubclassifier.buildExtraCanonicalMergeKey(
          fileName: variant.fileName,
          relativePath: variant.relativePath,
          extraType: slot.extraType,
          titleHint: slot.extraTitleHint,
          workTitle: workTitle,
        );
    final key = allocate(
      '$workId::extra:${slot.seasonNumber}:${slot.episodeNumber ?? 'unnumbered'}:${slot.extraType?.name ?? ''}:$stemKey',
    );
    final label = (slot.extraType?.name ?? 'EXTRA').toUpperCase();
    final title = _firstNonEmpty(<String?>[
      slot.fractionalLabel != null && slot.fractionalLabel!.isNotEmpty
          ? 'SP ${slot.fractionalLabel}'
          : null,
      slot.extraTitleHint,
      slot.episodeNumber != null
          ? '$label ${slot.episodeNumber.toString().padLeft(2, '0')}'
          : label,
    ])!;

    final previous =
        old != null &&
            old.category == EpisodeCategory.extra &&
            old.seasonNumber == slot.seasonNumber &&
            old.episodeNumber == slot.episodeNumber &&
            old.extraType == slot.extraType
        ? old
        : null;
    final id = previous?.id ?? key;
    _episodes[id] = Episode(
      id: id,
      workId: workId,
      seasonNumber: slot.seasonNumber,
      episodeNumber: slot.episodeNumber,
      category: EpisodeCategory.extra,
      extraType: slot.extraType,
      title: previous?.title ?? title,
      overview: previous?.overview,
      stillPath: previous?.stillPath,
    );
    _byVariant[variant.id] = id;
  }

  static List<MediaVariant> _sortedVideoVariants(List<MediaVariant> variants) {
    final list =
        variants
            .where((v) => v.assetKind == AssetKind.video)
            .toList(growable: false)
          ..sort(
            (a, b) => a.relativePath.toLowerCase().compareTo(
              b.relativePath.toLowerCase(),
            ),
          );
    return list;
  }

  static ({
    List<({MediaVariant variant, ParsedBdripRelease parsed})> mains,
    List<({MediaVariant variant, ParsedBdripRelease parsed})> extras,
  })
  _partitionVideosForManualBind(
    List<MediaVariant> videoVariants, {
    required String workTitle,
    Set<String> forcedMainVariantIds = const <String>{},
  }) {
    final parsedEntries = [
      for (final v in videoVariants)
        (
          variant: v,
          parsed: BdripParser.parseFileName(
            v.fileName,
            relativePath: v.relativePath,
            folderTitle: workTitle,
          ),
        ),
    ];
    final strongMainEps = <int>{
      for (final e in parsedEntries)
        if (e.parsed.category == EpisodeCategory.main &&
            e.parsed.episode != null)
          e.parsed.episode!,
    };
    final mains = <({MediaVariant variant, ParsedBdripRelease parsed})>[];
    final extras = <({MediaVariant variant, ParsedBdripRelease parsed})>[];
    for (final entry in parsedEntries) {
      final forced = forcedMainVariantIds.contains(entry.variant.id);
      final normRel = entry.variant.relativePath.replaceAll('\\', '/');
      final slash = normRel.lastIndexOf('/');
      final parentDir = slash > 0 ? normRel.substring(0, slash) : '';
      final isExtra =
          CloudMediaFileClassifier.classifyAsset(
            parentDir,
            entry.variant.fileName,
            'video',
            videoCount: videoVariants.length,
          ) ==
          'extra';
      final isMain =
          forced ||
          (!isExtra &&
              (entry.parsed.category == EpisodeCategory.main ||
                  shouldRestoreWeakExtraToMain(entry.parsed, strongMainEps)));
      if (isMain) {
        mains.add(entry);
      } else {
        extras.add(entry);
      }
    }
    // 只有特别篇本身组成作品时才允许把它作为正片。片头、片尾和预告仍属附加内容。
    if (mains.isEmpty && extras.isNotEmpty) {
      for (final entry in extras) {
        final parsed = entry.parsed;
        if (parsed.fractionalEpisode == null &&
            (parsed.extraType == null ||
                parsed.extraType == ExtraKind.ova ||
                parsed.extraType == ExtraKind.sp)) {
          mains.add(entry);
        }
      }
      final promoted = mains.map((v) => v.variant.id).toSet();
      extras.removeWhere((e) => promoted.contains(e.variant.id));
    }
    return (mains: mains, extras: extras);
  }

  static String? _firstNonEmpty(List<String?> values) {
    for (final raw in values) {
      final clean = raw?.trim();
      if (clean != null && clean.isNotEmpty) return clean;
    }
    return null;
  }
}
