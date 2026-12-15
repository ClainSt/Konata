import 'package:engine_scraping/engine_scraping.dart';

import '../data/library_models.dart';

/// 作品手动混搭（Bangumi × TMDB）与纯 Bangumi 绑定执行辅助器（零 `Riverpod`）。
///
/// 负责双源/单源元数据拉取、分集与特典槽位重建、人工锁定落盘及系列关系自动重算。
final class WorkManualBindHelper {
  /// 构造手动绑定执行辅助器。
  const WorkManualBindHelper({
    required this.repository,
    required this.httpClient,
    this.tmdbServiceOverride,
    this.bangumiServiceOverride,
  });

  /// 媒体库持久化仓储。
  final LibraryRepository repository;

  /// 受控 HTTP 客户端端口。
  final KonataHttpClientPort httpClient;

  /// 可选测试替换用 TMDB 客户端。
  final TmdbService? tmdbServiceOverride;

  /// 可选测试替换用 Bangumi 客户端。
  final BangumiService? bangumiServiceOverride;

  /// 执行 Bangumi 独立条目 × TMDB 母系列双源混合绑定并写入永久人工锁。
  Future<Work> executeHybridBind({
    required String workId,
    required HybridMatchRequest request,
  }) async {
    final binding = await ManualWorkBinding.begin(repository, workId);

    final bgm =
        bangumiServiceOverride ?? BangumiService(httpClient: httpClient);
    final tmdb = tmdbServiceOverride ?? TmdbService(httpClient: httpClient);

    var subject = request.bangumiSubject;
    if (subject.score == null ||
        subject.summary == null ||
        subject.summary!.trim().isEmpty ||
        subject.posterUrl == null) {
      try {
        final detail = await bgm.getSubjectDetail(
          subject.id,
          priority: RequestPriority.interactive,
        );
        if (detail != null) subject = detail;
      } catch (_) {}
    }

    final tmdbDetail = request.tmdbDetail;
    TmdbSeasonDetail? seasonDetail;
    if (tmdbDetail.mediaType == TmdbMediaType.tv) {
      try {
        seasonDetail = await tmdb.getSeasonDetail(
          tmdbDetail.tmdbId,
          request.tmdbSeasonNumber,
          priority: RequestPriority.interactive,
        );
      } catch (_) {
        seasonDetail = null;
      }
    }

    var bgmEpisodes = const <BangumiEpisodeEntry>[];
    try {
      bgmEpisodes = await bgm.getSubjectEpisodes(
        subject.id,
        type: null,
        priority: RequestPriority.interactive,
      );
    } catch (_) {
      bgmEpisodes = const <BangumiEpisodeEntry>[];
    }

    final updated = binding.build(
      subject: subject,
      tmdb: tmdbDetail,
      season: seasonDetail,
      seasonNumber: request.tmdbSeasonNumber,
      lockSelectedPoster: true,
    );
    await binding.commitWithEpisodes(
      updated,
      bangumiEpisodes: bgmEpisodes,
      season: seasonDetail,
      startEpisodeNumber: request.startEpisodeNumber,
      customSlots: request.customSlotsByVariantId,
    );

    try {
      await SeriesAutoLinker.reconcileAll(
        repository: repository,
        bangumiService: bgm,
        tmdbCollectionIdByTmdbId: {
          if (tmdbDetail.collectionId != null && tmdbDetail.collectionId! > 0)
            tmdbDetail.tmdbId: tmdbDetail.collectionId!,
        },
        focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
        focusWorkIds: {updated.id},
      );
    } catch (_) {}

    return (await repository.findWorkById(workId)) ?? updated;
  }

  /// 将作品绑定到纯 Bangumi 条目（不强绑 TMDB），并静默尝试补齐高清背景图。
  Future<Work> executeBangumiOnlyBind({
    required String workId,
    required BangumiSubjectCandidate bangumiSubject,
  }) async {
    final binding = await ManualWorkBinding.begin(repository, workId);

    final bgm =
        bangumiServiceOverride ?? BangumiService(httpClient: httpClient);
    final tmdb = tmdbServiceOverride ?? TmdbService(httpClient: httpClient);

    var subject = bangumiSubject;
    if (subject.score == null ||
        subject.summary == null ||
        subject.summary!.trim().isEmpty ||
        subject.posterUrl == null) {
      try {
        final detail = await bgm.getSubjectDetail(
          subject.id,
          priority: RequestPriority.interactive,
        );
        if (detail != null) subject = detail;
      } catch (_) {}
    }

    var bgmEpisodes = const <BangumiEpisodeEntry>[];
    try {
      bgmEpisodes = await bgm.getSubjectEpisodes(
        subject.id,
        type: null,
        priority: RequestPriority.interactive,
      );
    } catch (_) {
      bgmEpisodes = const <BangumiEpisodeEntry>[];
    }

    var updated = binding.build(subject: subject, lockSelectedPoster: true);
    if (!updated.backdropLocked &&
        (updated.backdropPath == null ||
            updated.backdropPath!.trim().isEmpty)) {
      final silentBackdrop = await _lookupHighConfidenceTmdbBackdrop(
        tmdb: tmdb,
        subject: subject,
        preferTv: binding.original.tmdbMediaType != TmdbMediaType.movie,
      );
      if (silentBackdrop != null) {
        updated = updated.copyWith(backdropPath: silentBackdrop);
      }
    }

    await binding.commitWithEpisodes(updated, bangumiEpisodes: bgmEpisodes);
    try {
      await SeriesAutoLinker.reconcileAll(
        repository: repository,
        bangumiService: bgm,
        focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
        focusWorkIds: {updated.id},
      );
    } catch (_) {}

    return (await repository.findWorkById(workId)) ?? updated;
  }

  Future<String?> _lookupHighConfidenceTmdbBackdrop({
    required TmdbService tmdb,
    required BangumiSubjectCandidate subject,
    required bool preferTv,
  }) async {
    try {
      final names = <String>[
        if (subject.nameCn.trim().isNotEmpty) subject.nameCn.trim(),
        if (subject.name.trim().isNotEmpty) subject.name.trim(),
      ];
      final queries = <String>[];
      final seen = <String>{};
      for (final raw in names) {
        for (final q in SearchQuerySanitizer.buildBangumiFallbackQueries(raw)) {
          if (seen.add(q.toLowerCase())) queries.add(q);
        }
      }
      if (queries.isEmpty) return null;

      final normBgm = <String>{
        for (final n in names)
          if (DirectoryAnalyzer.normalize(n).isNotEmpty)
            DirectoryAnalyzer.normalize(n),
      };
      for (final q in queries.take(3)) {
        final hits = await tmdb.searchAnime(
          q,
          year: subject.year,
          mediaTypeFilter: preferTv ? TmdbMediaType.tv : null,
          priority: RequestPriority.background,
        );
        for (final hit in hits) {
          final bd = hit.backdropPath?.trim();
          if (bd == null || bd.isEmpty) continue;
          if (hit.genreIds.isNotEmpty && !hit.genreIds.contains(16)) continue;
          if (subject.year != null &&
              hit.year != null &&
              (subject.year! - hit.year!).abs() > 1) {
            continue;
          }
          final hitNorms = <String>[
            DirectoryAnalyzer.normalize(hit.title),
            if (hit.originalTitle != null)
              DirectoryAnalyzer.normalize(hit.originalTitle!),
          ].where((e) => e.isNotEmpty);
          var bestSim = 0.0;
          for (final bn in normBgm) {
            for (final hn in hitNorms) {
              final sim = WorkMatcher.similarity(bn, hn);
              if (sim > bestSim) bestSim = sim;
            }
          }
          if (bestSim >= 0.72) return bd;
        }
      }
    } catch (_) {}
    return null;
  }
}
