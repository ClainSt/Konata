import 'dart:convert';
import 'dart:developer' as developer;

import 'package:crypto/crypto.dart';
import 'package:konata_contracts/konata_contracts.dart'
    show EpisodeTitleFormatter;
import 'package:path/path.dart' as p;

import '../formatting/video_frame_selector.dart';
import '../matching/directory_grouper.dart';
import '../matching/episode_remapper.dart';
import '../matching/season_zero_main_matcher.dart';
import '../matching/supplementary_subclassifier.dart';
import '../matching/work_matcher.dart';
import '../models/episode.dart';
import '../models/media_variant.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';
import '../parsing/bdrip_parser.dart';
import '../scraping/artwork_ranker.dart';
import '../scraping/bangumi_models.dart';
import '../scraping/directory_analyzer.dart';
import '../scraping/scrape_rules.dart' as rules;
import 'library_repository.dart';
import 'scrape_transfer.dart';
import 'work_artwork_storage.dart';

/// 单次批量扫描中随成功写入更新的文件索引。扫描开始时的归属快照仍由管线独立保存。
final class ScanVariantIndex {
  ScanVariantIndex(Iterable<MediaVariant> variants)
    : _byId = {for (final variant in variants) variant.id: variant};

  final Map<String, MediaVariant> _byId;
  Map<String, MediaVariant>? _byPath;

  /// 读取当前批次内最新写入的文件。
  MediaVariant? operator [](String id) => _byId[id];

  /// 同源同路径按导入顺序选择，手动锁定文件优先。
  MediaVariant? findByPath(String sourceId, String relativePath) =>
      _paths['$sourceId::$relativePath'];

  Map<String, MediaVariant> get _paths =>
      _byPath ??= ScrapeWorkPersister.indexVariantsByPath(_byId.values);

  /// 在写入成功后更新。发生迁移或锁定优先级改变时，按原始顺序重建以免选错同路径记录。
  void recordPersisted(Iterable<MediaVariant> variants) {
    for (final variant in variants) {
      final previous = _byId[variant.id];
      _byId[variant.id] = variant;
      final paths = _byPath;
      if (paths == null) continue;
      final key = '${variant.sourceId}::${variant.relativePath}';
      if (previous != null &&
          (previous.sourceId != variant.sourceId ||
              previous.relativePath != variant.relativePath ||
              _locked(previous) != _locked(variant))) {
        _byPath = null;
        continue;
      }
      final winner = paths[key];
      if (winner == null ||
          winner.id == variant.id ||
          (!_locked(winner) && _locked(variant))) {
        paths[key] = variant;
      }
    }
  }

  static bool _locked(MediaVariant v) =>
      v.mappingLocked || v.workLocked || v.scopeLocked;
}

/// 刮削结果持久化器。
///
/// 负责将归组作品、季级详情、Top-5 复核候选、逻辑剧集与多版本物理文件写入仓储。
class ScrapeWorkPersister {
  /// 创建持久化器。
  const ScrapeWorkPersister(this._repository, {this._photosStorage});

  final WorkArtworkStoragePort? _photosStorage;

  final LibraryRepository _repository;

  static final RegExp _hanziPattern = RegExp(r'[\u4e00-\u9fff]');
  static final RegExp _japaneseKanaPattern = RegExp(r'[\u3040-\u30ff]');

  static bool _isPreferredChineseText(String? raw) {
    final trimmed = raw?.trim() ?? '';
    return trimmed.isNotEmpty &&
        _hanziPattern.hasMatch(trimmed) &&
        !_japaneseKanaPattern.hasMatch(trimmed);
  }

  static bool _lacksChineseText(String? raw) {
    final trimmed = raw?.trim() ?? '';
    return trimmed.isEmpty ||
        !_hanziPattern.hasMatch(trimmed) ||
        _japaneseKanaPattern.hasMatch(trimmed);
  }

  static String? _nonEmpty(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    return trimmed;
  }

  /// 根据 TMDB 与可选 Bangumi/Fanart 详情及季级身份解析结果构造已匹配的强类型 [Work] 实体。
  static Work buildMatchedWork({
    required String id,
    required TmdbWorkDetail detail,
    GroupedWorkFolder? folder,
    int? matchedSeason,
    TmdbSeasonDetail? seasonDetail,
    ScoredBangumiCandidate? bangumiCandidate,
    int? tvdbIdOverride,
    String? fanartPosterOverride,
    String? fanartPosterFallback,
    String? fanartBackdropOverride,
    String? fanartPortraitBackdropOverride,
    String? fanartLogoOverride,
    String? localPosterFallback,
    int? fallbackYear,
    int? folderTmdbHint,
    required bool isManualLocked,
    bool metadataLocked = false,
    bool posterLocked = false,
    bool backdropLocked = false,
    bool portraitBackdropLocked = false,
    bool logoLocked = false,
    int logoNegativeMask = 0,
  }) {
    final bgmSubject = bangumiCandidate?.subject;
    final bgmPoster = _nonEmpty(bgmSubject?.posterUrl);
    final effectiveTmdbNoFolder = folder == null
        ? ArtworkRanker.resolveEffectiveTmdbPoster(
            detail: detail,
            seasonDetail: seasonDetail,
            matchedSeason: matchedSeason,
          )
        : null;
    final preferBgmNoFolder =
        effectiveTmdbNoFolder != null &&
        bgmPoster != null &&
        (matchedSeason == 0 || effectiveTmdbNoFolder.isSuboptimal);
    final resolved = folder != null
        ? rules.resolveSeasonPresentation(
            folder: folder,
            detail: detail,
            matchedSeason: matchedSeason,
            seasonDetail: seasonDetail,
            bangumiCandidate: bangumiCandidate,
          )
        : (
            title:
                (_lacksChineseText(detail.title) &&
                    _isPreferredChineseText(bgmSubject?.nameCn) &&
                    (detail.mediaType == TmdbMediaType.movie ||
                        matchedSeason == null ||
                        matchedSeason == 1))
                ? bgmSubject!.nameCn.trim()
                : detail.title,
            year: detail.year ?? bgmSubject?.year ?? fallbackYear,
            posterPath: preferBgmNoFolder
                ? bgmPoster
                : (effectiveTmdbNoFolder!.posterPath ?? bgmPoster),
            posterFallback: preferBgmNoFolder
                ? effectiveTmdbNoFolder.posterPath
                : (effectiveTmdbNoFolder.fallbackPosterPath ?? bgmPoster),
            bangumiPosterPath: bgmPoster,
            overview:
                seasonDetail?.overview ??
                detail.overview ??
                bgmSubject?.summary,
          );

    final overrideFanartPoster = _nonEmpty(fanartPosterOverride);
    final resolvedPoster = _nonEmpty(resolved.posterPath);
    final effectiveFanartPoster = _nonEmpty(fanartPosterFallback);
    final effectiveLocalPoster =
        _nonEmpty(localPosterFallback) ?? _nonEmpty(folder?.localPosterPath);
    final effectivePoster =
        overrideFanartPoster ??
        resolvedPoster ??
        effectiveFanartPoster ??
        effectiveLocalPoster;
    String? effectivePosterFallback =
        overrideFanartPoster != null &&
            resolvedPoster != null &&
            resolvedPoster != overrideFanartPoster
        ? resolvedPoster
        : _nonEmpty(resolved.posterFallback);
    if (effectivePosterFallback == null &&
        effectiveFanartPoster != null &&
        effectiveFanartPoster != effectivePoster) {
      effectivePosterFallback = effectiveFanartPoster;
    }
    if (effectivePosterFallback == null &&
        effectiveLocalPoster != null &&
        effectiveLocalPoster != effectivePoster) {
      effectivePosterFallback = effectiveLocalPoster;
    }

    final effectiveMatchedSeason = detail.mediaType == TmdbMediaType.movie
        ? null
        : matchedSeason;
    final tmdbPortraitBackdrop =
        _nonEmpty(seasonDetail?.portraitBackdropPath) ??
        _nonEmpty(detail.portraitBackdropPath) ??
        ArtworkRanker.selectBestTextlessPortraitBackdrop(
          seasonDetail?.candidatePosters ?? const <TmdbArtworkImage>[],
        ) ??
        ArtworkRanker.selectBestTextlessPortraitBackdrop(
          detail.candidatePosters,
        );
    final effectivePortraitBackdrop =
        tmdbPortraitBackdrop ?? _nonEmpty(fanartPortraitBackdropOverride);

    return Work(
      id: id,
      tmdbId: detail.tmdbId,
      tmdbMediaType: detail.mediaType,
      bangumiId: bgmSubject?.id,
      tvdbId: detail.tvdbId ?? tvdbIdOverride,
      matchedSeason: effectiveMatchedSeason,
      title: resolved.title,
      originalTitle: detail.originalTitle ?? bgmSubject?.name,
      year: resolved.year ?? fallbackYear,
      overview: resolved.overview,
      posterPath: effectivePoster,
      posterFallback: effectivePosterFallback,
      bangumiPosterPath: resolved.bangumiPosterPath,
      backdropPath:
          _nonEmpty(fanartBackdropOverride) ?? _nonEmpty(detail.backdropPath),
      portraitBackdropPath: effectivePortraitBackdrop,
      logoPath: _nonEmpty(fanartLogoOverride) ?? _nonEmpty(detail.logoPath),
      voteAverage: detail.voteAverage,
      bangumiScore: bgmSubject?.score,
      folderTmdbHint: folderTmdbHint,
      isManualLocked: isManualLocked,
      metadataLocked: metadataLocked,
      posterLocked: posterLocked,
      backdropLocked: backdropLocked,
      portraitBackdropLocked: portraitBackdropLocked,
      logoLocked: logoLocked,
      logoNegativeMask: logoNegativeMask,
      scrapeStatus: ScrapeStatus.matched,
    );
  }

  /// 将新抓取的元数据与既有作品的人工锁定字段合并（仅刷新未锁定字段，主动更换新条目并重置时除外）。
  static Work mergeWorkWithLocks({
    required Work? existing,
    required Work candidate,
    bool resetManualLocks = false,
    bool preserveScanArtwork = false,
    bool preserveBangumiBinding = false,
  }) {
    if (existing == null || resetManualLocks) {
      return candidate;
    }
    final changedTmdb = existing.conflictsWithTmdb(
      candidate.tmdbId,
      candidate.tmdbMediaType,
    );
    final changedSeason =
        existing.tmdbId != null &&
        existing.tmdbId == candidate.tmdbId &&
        candidate.tmdbMediaType == TmdbMediaType.tv &&
        existing.matchedSeason != null &&
        candidate.matchedSeason != null &&
        existing.matchedSeason != candidate.matchedSeason;
    final changedBangumi =
        existing.bangumiId != null &&
        candidate.bangumiId != null &&
        existing.bangumiId != candidate.bangumiId;
    // 改绑或改季后不能把旧番组编号作为缺省值，否则完播会被上报到另一条目。
    final canKeepBinding =
        preserveBangumiBinding || (!changedTmdb && !changedSeason);
    final lockedBinding =
        canKeepBinding && existing.metadataLocked && existing.bangumiId != null;
    final bangumiId = lockedBinding
        ? existing.bangumiId
        : candidate.bangumiId ?? (canKeepBinding ? existing.bangumiId : null);
    final oldBangumi =
        existing.bangumiId != null && existing.bangumiId == bangumiId
        ? existing
        : null;
    final fallback = !changedTmdb && !changedSeason && !changedBangumi
        ? existing
        : null;
    final previousSeries =
        existing.seriesLocked ||
            (!changedTmdb && (!changedBangumi || existing.tmdbId != null))
        ? existing
        : null;
    // 普通扫描只在同一作品、同一季沿用已选图；主动重刮仍可重新择优。
    final sameArtworkIdentity =
        preserveScanArtwork &&
        existing.matchedSeason == candidate.matchedSeason &&
        existing.tmdbId == candidate.tmdbId &&
        existing.tmdbMediaType == candidate.tmdbMediaType &&
        existing.bangumiId == candidate.bangumiId &&
        (candidate.tmdbId != null || candidate.bangumiId != null);
    final keepPoster =
        existing.posterLocked ||
        (sameArtworkIdentity && _nonEmpty(existing.posterPath) != null);
    final nextLogoPath = existing.logoLocked
        ? existing.logoPath
        : (candidate.logoPath ?? fallback?.logoPath);
    final hasResolvedLogo =
        nextLogoPath != null && nextLogoPath.trim().isNotEmpty;
    final nextLogoNegativeMask = hasResolvedLogo
        ? (candidate.logoNegativeMask != 0
              ? candidate.logoNegativeMask
              : (nextLogoPath == existing.logoPath
                    ? existing.logoNegativeMask
                    : 0))
        : (fallback?.logoNegativeMask ?? candidate.logoNegativeMask);
    return candidate.copyWith(
      tvdbId:
          candidate.tvdbId ??
          (changedTmdb || (changedBangumi && candidate.tmdbId == null)
              ? null
              : existing.tvdbId),
      matchedSeason: existing.metadataLocked && !changedTmdb
          ? (existing.matchedSeason ?? candidate.matchedSeason)
          : candidate.matchedSeason,
      title: existing.metadataLocked ? existing.title : candidate.title,
      originalTitle: existing.metadataLocked
          ? existing.originalTitle
          : candidate.originalTitle,
      year: existing.metadataLocked ? existing.year : candidate.year,
      overview: existing.metadataLocked
          ? existing.overview
          : candidate.overview,
      posterPath: keepPoster
          ? existing.posterPath
          : (candidate.posterPath ?? fallback?.posterPath),
      posterFallback: keepPoster
          ? existing.posterFallback
          : (candidate.posterFallback ?? fallback?.posterFallback),
      backdropPath:
          existing.backdropLocked ||
              (sameArtworkIdentity && _nonEmpty(existing.backdropPath) != null)
          ? existing.backdropPath
          : (candidate.backdropPath ?? fallback?.backdropPath),
      portraitBackdropPath:
          existing.portraitBackdropLocked ||
              (sameArtworkIdentity &&
                  _nonEmpty(existing.portraitBackdropPath) != null)
          ? existing.portraitBackdropPath
          : (candidate.portraitBackdropPath ?? fallback?.portraitBackdropPath),
      logoPath: nextLogoPath,
      clearLogoPath: !hasResolvedLogo,
      clearLogoNegative: hasResolvedLogo && nextLogoNegativeMask == 0,
      logoNegativeUntil: hasResolvedLogo ? null : fallback?.logoNegativeUntil,
      logoNegativeMask: nextLogoNegativeMask,
      clearBangumiPosterPath:
          lockedBinding &&
          changedBangumi &&
          oldBangumi?.bangumiPosterPath == null,
      clearBangumiScore:
          lockedBinding && changedBangumi && oldBangumi?.bangumiScore == null,
      bangumiId: bangumiId,
      bangumiPosterPath:
          (lockedBinding && changedBangumi) ||
              (existing.posterLocked && oldBangumi?.bangumiPosterPath != null)
          ? oldBangumi?.bangumiPosterPath
          : (candidate.bangumiPosterPath ?? oldBangumi?.bangumiPosterPath),
      bangumiScore: lockedBinding && changedBangumi
          ? oldBangumi?.bangumiScore
          : (candidate.bangumiScore ?? oldBangumi?.bangumiScore),
      clearSeries: existing.seriesLocked && existing.seriesId == null,
      seriesId: existing.seriesLocked
          ? existing.seriesId
          : (candidate.seriesId ?? previousSeries?.seriesId),
      seriesOrder: existing.seriesLocked
          ? existing.seriesOrder
          : (candidate.seriesOrder ?? previousSeries?.seriesOrder),
      seriesLabel: existing.seriesLocked
          ? existing.seriesLabel
          : (candidate.seriesLabel ?? previousSeries?.seriesLabel),
      seriesLocked: existing.seriesLocked,
      isManualLocked:
          candidate.isManualLocked ||
          existing.isManualLocked ||
          existing.hasFieldLock,
      metadataLocked: existing.metadataLocked,
      posterLocked: existing.posterLocked,
      backdropLocked: existing.backdropLocked,
      portraitBackdropLocked: existing.portraitBackdropLocked,
      logoLocked: existing.logoLocked,
    );
  }

  /// 构造仅命中 Bangumi 在线条目时的强类型 [Work] 实体（支持联合 Fanart.tv / 本地封面保底独立上墙）。
  static Work buildBangumiOnlyWork({
    required String id,
    required GroupedWorkFolder folder,
    required ScoredBangumiCandidate bangumiCandidate,
    required ScrapeStatus status,
    String? reviewReason,
    int? tvdbId,
    String? posterPathOverride,
    String? backdropPath,
    String? portraitBackdropPath,
    String? logoPath,
    required bool isManualLocked,
    bool metadataLocked = false,
    bool posterLocked = false,
    bool backdropLocked = false,
    bool portraitBackdropLocked = false,
    bool logoLocked = false,
  }) {
    final resolved = rules.resolveSeasonPresentation(
      folder: folder,
      bangumiCandidate: bangumiCandidate,
    );
    final subject = bangumiCandidate.subject;
    final overridePoster = _nonEmpty(posterPathOverride);
    final localPoster = _nonEmpty(folder.localPosterPath);
    final effectivePoster =
        _nonEmpty(resolved.posterPath) ?? overridePoster ?? localPoster;
    String? effectiveFallback = _nonEmpty(resolved.posterFallback);
    if (effectiveFallback == null &&
        overridePoster != null &&
        overridePoster != effectivePoster) {
      effectiveFallback = overridePoster;
    }
    if (effectiveFallback == null &&
        localPoster != null &&
        localPoster != effectivePoster) {
      effectiveFallback = localPoster;
    }
    return Work(
      id: id,
      bangumiId: subject.id,
      tvdbId: tvdbId,
      matchedSeason: folder.seasonHint,
      title: resolved.title,
      originalTitle: subject.name.isNotEmpty ? subject.name : null,
      year: resolved.year ?? folder.year,
      overview: resolved.overview,
      posterPath: effectivePoster,
      posterFallback: effectiveFallback,
      bangumiPosterPath: resolved.bangumiPosterPath,
      backdropPath: _nonEmpty(backdropPath),
      portraitBackdropPath: _nonEmpty(portraitBackdropPath),
      logoPath: _nonEmpty(logoPath),
      bangumiScore: subject.score,
      folderTmdbHint: folder.explicitTmdbId,
      isManualLocked: isManualLocked,
      metadataLocked: metadataLocked,
      posterLocked: posterLocked,
      backdropLocked: backdropLocked,
      portraitBackdropLocked: portraitBackdropLocked,
      logoLocked: logoLocked,
      scrapeStatus: status,
      reviewReason: reviewReason,
    );
  }

  /// 构造无 TMDB 与 Bangumi 主匹配、但凭 Fanart.tv 封面或本地磁盘封面独立上墙的 [Work] 实体。
  static Work buildCoverFallbackWork({
    required String id,
    required GroupedWorkFolder folder,
    required String posterPath,
    int? tvdbId,
    String? backdropPath,
    String? portraitBackdropPath,
    String? logoPath,
    bool isManualLocked = false,
  }) {
    return Work(
      id: id,
      tvdbId: tvdbId,
      matchedSeason: folder.seasonHint,
      title: folder.cleanTitle,
      year: folder.year,
      posterPath: posterPath.trim(),
      backdropPath: _nonEmpty(backdropPath),
      portraitBackdropPath: _nonEmpty(portraitBackdropPath),
      logoPath: _nonEmpty(logoPath),
      folderTmdbHint: folder.explicitTmdbId,
      isManualLocked: isManualLocked,
      scrapeStatus: ScrapeStatus.matched,
    );
  }

  /// 扫描收尾与写库共用同源路径索引，防止已沿用的导入主键被误判为失效。
  static Map<String, MediaVariant> indexVariantsByPath(
    Iterable<MediaVariant> variants,
  ) {
    // 同源同路径已有索引（含旧版或导入 ID）应沿用原身份，避免重复创建文件。
    final sourceVariantByPath = <String, MediaVariant>{};
    for (final variant in variants) {
      final key = '${variant.sourceId}::${variant.relativePath}';
      final previous = sourceVariantByPath[key];
      if (previous == null ||
          (!ScanVariantIndex._locked(previous) &&
              ScanVariantIndex._locked(variant))) {
        sourceVariantByPath[key] = variant;
      }
    }
    return sourceVariantByPath;
  }

  /// 手动改号后原编号派生的标识可能仍在使用，分配新分集时不得覆盖或重复分配。
  static String reserveEpisodeId(Set<String> reserved, String seed) {
    var id = deterministicId(seed);
    for (var suffix = 1; !reserved.add(id); suffix++) {
      id = deterministicId('$seed::$suffix');
    }
    return id;
  }

  /// 计算稳定的确定性 UUID 风格标识，避免重复扫描生成重复记录。
  static String deterministicId(String seed) {
    final digest = sha1.convert(utf8.encode(seed)).toString();
    return '${digest.substring(0, 8)}-'
        '${digest.substring(8, 12)}-'
        '${digest.substring(12, 16)}-'
        '${digest.substring(16, 20)}-'
        '${digest.substring(20, 32)}';
  }

  /// 根据媒体源内已有物理文件映射，定位已存在的 `workId`（用于增量扫描与锁定保护）。
  ///
  /// 批量扫描期间可注入预载的 [workIdByRelPath] 与 [worksById] 索引，避免每部作品执行 O(N) 全表查库；
  /// 当合集拆簇曾被同源强身份归并至其他存活主卡且不与同目录兄弟拆簇冲突时，允许按物理变体映射精准找回该主卡，
  /// 防止后续重扫重复建卡或破坏人工锁定主卡。
  Future<Work?> findExistingWorkForFolder(
    String sourceId,
    GroupedWorkFolder folder, {
    Map<String, String>? workIdByRelPath,
    Map<String, Work>? worksById,
    Set<String>? excludedSplitWorkIds,
  }) async {
    final stableId = deterministicId('$sourceId::${folder.folderRelativePath}');
    final cachedExact = worksById?[stableId];
    if (cachedExact != null) return cachedExact;
    final exact = worksById == null
        ? await _repository.findWorkById(stableId)
        : null;
    if (exact != null) return exact;

    if (folder.isSplitCluster) {
      return _findMergedSplitClusterOwner(
        sourceId: sourceId,
        folder: folder,
        workIdByRelPath: workIdByRelPath,
        worksById: worksById,
        excludedSplitWorkIds: excludedSplitWorkIds,
      );
    }

    if (workIdByRelPath != null) {
      if (workIdByRelPath.isEmpty) return null;
      final hitCountByWorkId = <String, int>{};
      for (final f in folder.variants) {
        final ownerId = workIdByRelPath[f.relativePath];
        if (ownerId == null) continue;
        hitCountByWorkId[ownerId] = (hitCountByWorkId[ownerId] ?? 0) + 1;
      }
      if (hitCountByWorkId.isEmpty) return null;
      String? bestWorkId;
      var bestHitCount = 0;
      for (final entry in hitCountByWorkId.entries) {
        if (entry.value > bestHitCount) {
          bestHitCount = entry.value;
          bestWorkId = entry.key;
        }
      }
      if (bestWorkId == null) return null;
      return worksById?[bestWorkId] ??
          await _repository.findWorkById(bestWorkId);
    }

    final allWorks = await _repository.getAllWorks();
    if (allWorks.isEmpty) return null;

    final filePaths = folder.variants.map((f) => f.relativePath).toSet();
    Work? bestWork;
    var bestHitCount = 0;
    for (final work in allWorks) {
      final variants = await _repository.getVariantsByWork(work.id);
      var hitCount = 0;
      for (final v in variants) {
        if (v.sourceId == sourceId && filePaths.contains(v.relativePath)) {
          hitCount++;
        }
      }
      if (hitCount > bestHitCount) {
        bestHitCount = hitCount;
        bestWork = work;
      }
    }
    return bestWork;
  }

  /// 为曾被方案 A 归并吸收的合集拆簇找回存活主卡：
  /// 严禁抢占未拆分父目录旧 `workId` 或与同物理根目录其他兄弟拆簇共享的冲突 `workId`。
  Future<Work?> _findMergedSplitClusterOwner({
    required String sourceId,
    required GroupedWorkFolder folder,
    Map<String, String>? workIdByRelPath,
    Map<String, Work>? worksById,
    Set<String>? excludedSplitWorkIds,
  }) async {
    final normRoot = (folder.physicalRootFolder ?? '').trim().replaceAll(
      '\\',
      '/',
    );
    final unsplitParentId = normRoot.isEmpty
        ? null
        : deterministicId('$sourceId::$normRoot');

    final resolvedRelMap = workIdByRelPath ?? <String, String>{};
    if (workIdByRelPath == null) {
      final sourceVariants = await _repository.getVariantsBySource(sourceId);
      for (final v in sourceVariants) {
        resolvedRelMap[v.relativePath] = v.workId;
      }
    }
    if (resolvedRelMap.isEmpty) return null;

    final videoOwnerIds = <String>{};
    final hitCountByWorkId = <String, int>{};
    for (final f in folder.variants) {
      final ownerId = resolvedRelMap[f.relativePath];
      if (ownerId == null) continue;
      hitCountByWorkId[ownerId] = (hitCountByWorkId[ownerId] ?? 0) + 1;
      if (f.assetKind == AssetKind.video) {
        videoOwnerIds.add(ownerId);
      }
    }
    if (hitCountByWorkId.isEmpty) return null;

    // 拆簇内视频必须唯一归属于同一目标作品（避免跨作品模糊归属）。
    String? candidateId;
    if (videoOwnerIds.length == 1) {
      candidateId = videoOwnerIds.single;
    } else if (videoOwnerIds.isEmpty && hitCountByWorkId.length == 1) {
      candidateId = hitCountByWorkId.keys.single;
    } else {
      return null;
    }

    if (unsplitParentId != null && candidateId == unsplitParentId) {
      return null;
    }
    if (excludedSplitWorkIds != null &&
        excludedSplitWorkIds.contains(candidateId)) {
      return null;
    }

    final candidate =
        worksById?[candidateId] ?? await _repository.findWorkById(candidateId);
    if (candidate == null || candidate.scrapeStatus != ScrapeStatus.matched) {
      return null;
    }
    final hasIdentity =
        (candidate.tmdbId != null && candidate.tmdbId! > 0) ||
        (candidate.bangumiId != null && candidate.bangumiId! > 0);
    return hasIdentity ? candidate : null;
  }

  // 自动校正只让同季、同分类且跨度相同的进度跟随文件，防止将合并集的完播记到单集。
  static bool _canFollowFile(Episode? previous, Episode? next) {
    if (previous == null ||
        next == null ||
        previous.workId != next.workId ||
        previous.seasonNumber != next.seasonNumber ||
        previous.category != next.category ||
        previous.extraType != next.extraType) {
      return false;
    }
    final start = previous.episodeNumber;
    final target = next.episodeNumber;
    if (start == null ||
        target == null ||
        previous.category == EpisodeCategory.extra) {
      return start == target &&
          previous.episodeNumberEnd == next.episodeNumberEnd;
    }
    return (previous.lastEpisodeNumber! - start) ==
        (next.lastEpisodeNumber! - target);
  }

  static bool _sameEpisodeSource(Work? before, Work work) {
    if (before == null) return true;
    if (before.id != work.id) return false;
    if (before.tmdbId != null && work.tmdbId != null) {
      return before.tmdbId == work.tmdbId &&
          before.tmdbMediaType == work.tmdbMediaType &&
          before.matchedSeason == work.matchedSeason;
    }
    if (before.bangumiId != null) return before.bangumiId == work.bangumiId;
    return before.tmdbId == null &&
        work.tmdbId == null &&
        work.bangumiId == null;
  }

  /// 同步一个作品文件夹下的所有逻辑剧集、特典（Season 0 对齐）与多版本物理文件。
  ///
  /// 全部剧集与物理文件写入收口至单一 SQLite 事务批量提交；当提供 [preloadedSourceVariantsById]
  /// 时直接复用内存中的源级变体索引并同步维护更新，消除批量扫描期间重复反序列化整源数据。
  /// 若调用方持有外层事务，传入 [deferredStillCleanup]，提交成功后再清理本地抽帧。
  /// 跨作品连续写入时直接传入 [scanIndex]，避免逐作品重建整源路径表。
  Future<void> syncEpisodesAndVariants({
    required Work work,
    Work? previousWork,
    required GroupedWorkFolder folder,
    required List<TmdbEpisodeDetail> tmdbEpisodes,
    List<BangumiEpisodeEntry> bangumiEpisodes = const [],
    EpisodeRemapPlan? remapPlan,
    String? seasonName,
    bool resetManualLocks = false,
    Map<String, MediaVariant>? preloadedSourceVariantsById,
    ScanVariantIndex? scanIndex,
    ScrapeTransfer? transfer,
    List<String>? deferredStillCleanup,
  }) async {
    assert(scanIndex == null || preloadedSourceVariantsById == null);
    final keepMetadata = _sameEpisodeSource(previousWork, work);
    final tmdbByKey = <String, TmdbEpisodeDetail>{
      for (final ep in tmdbEpisodes)
        '${ep.seasonNumber}:${ep.episodeNumber}': ep,
    };
    var bgmSourceList = bangumiEpisodes
        .where((e) => e.type == 0)
        .toList(growable: false);
    // 与 SeasonZeroMainMatcher 保持同源：部分特别篇/OVA 在 Bangumi 仅登记为 SP（type == 1）时允许回退。
    if (bgmSourceList.isEmpty && work.matchedSeason == 0) {
      bgmSourceList = bangumiEpisodes
          .where((e) => e.type == 1)
          .toList(growable: false);
    }
    final bgmByEp = BangumiEpisodeEntry.indexByNumber(bgmSourceList);
    final seasonZeroEpisodes = tmdbEpisodes
        .where((e) => e.seasonNumber == 0)
        .toList(growable: false);
    final existingVariants = await _repository.getVariantsByWork(work.id);
    final existingVariantById = <String, MediaVariant>{
      for (final v in existingVariants) v.id: v,
    };
    // 自动归组使用扫描时的路径索引。若期间移动、移除或锁定文件，
    // 旧扫描结果不能重新创建文件记录，也不能覆盖新的归属。
    if (scanIndex != null) {
      final currentPaths = indexVariantsByPath(existingVariants);
      for (final file in folder.variants) {
        final original = scanIndex.findByPath(file.sourceId, file.relativePath);
        final current = currentPaths['${file.sourceId}::${file.relativePath}'];
        if (original == null) {
          if (current != null) throw ScrapeWorkConflict(work.id);
          continue;
        }
        final actual = original.workId == work.id
            ? existingVariantById[original.id]
            : await _repository.findVariantById(original.id);
        if (!original.hasSameScanIdentity(actual)) {
          throw ScrapeWorkConflict(work.id);
        }
      }
    }
    final Map<String, MediaVariant> sourceVariantById;
    if (scanIndex != null) {
      sourceVariantById = scanIndex._byId;
    } else if (preloadedSourceVariantsById != null) {
      sourceVariantById = preloadedSourceVariantsById;
    } else {
      sourceVariantById = <String, MediaVariant>{};
      final sourceIds = {for (final v in folder.variants) v.sourceId};
      for (final sid in sourceIds) {
        final list = await _repository.getVariantsBySource(sid);
        for (final sv in list) {
          sourceVariantById[sv.id] = sv;
        }
      }
    }
    final sourceVariantByPath =
        scanIndex?._paths ?? indexVariantsByPath(sourceVariantById.values);
    String resolveVariantId(MediaVariant variant) {
      final key = '${variant.sourceId}::${variant.relativePath}';
      final id = sourceVariantByPath[key]?.id ?? deterministicId(key);
      final old = sourceVariantById[id];
      if (old != null &&
          (old.sourceId != variant.sourceId ||
              old.relativePath != variant.relativePath)) {
        throw ScrapeWorkConflict(work.id);
      }
      return id;
    }

    final existingEpisodes = await _repository.getEpisodesByWork(work.id);
    final episodeById = <String, Episode>{
      for (final ep in existingEpisodes) ep.id: ep,
    };
    final newEpisodeIds = <String>{};
    final newVariantIds = <String>{};
    // 导入和跨设备同步的分集主键可能与本机计算值不同。第 0 季的独立正片也要保留原编号。
    // 只复用同季、集号和范围均唯一的正片，存在歧义或附带区分标记时仍用原有拆槽规则。
    final mainIds = <(int, int, int?), String?>{};
    for (final ep in existingEpisodes) {
      final number = ep.episodeNumber;
      if (ep.category != EpisodeCategory.main ||
          ep.extraType != null ||
          ep.seasonNumber < 0 ||
          number == null) {
        continue;
      }
      final slot = (ep.seasonNumber, number, ep.episodeNumberEnd);
      mainIds[slot] = mainIds.containsKey(slot) ? null : ep.id;
    }

    final parsedByVariantId = <String, ParsedBdripRelease>{};
    final strongMainEpisodes = <int>{};
    final extraVariants = <MediaVariant>[];
    final seasonZeroMainVariants = <MediaVariant>[];
    final collectSeasonZeroMain =
        work.matchedSeason == 0 && seasonZeroEpisodes.isNotEmpty;
    for (final rawVariant in folder.variants) {
      if (rawVariant.assetKind != AssetKind.video) continue;
      final parsed = BdripParser.parseFileName(
        rawVariant.fileName,
        relativePath: rawVariant.relativePath,
        folderTitle: folder.cleanTitle,
        folderSeasonHint: folder.seasonHint,
      );
      parsedByVariantId[rawVariant.id] = parsed;
      final preSlot = folder.slotAssignmentsByPath[rawVariant.relativePath];
      if (preSlot != null) {
        if (preSlot.category == EpisodeCategory.main &&
            preSlot.episodeNumber != null) {
          final lastCovered = preSlot.episodeEnd ?? preSlot.episodeNumber!;
          final first = preSlot.episodeNumber!;
          for (var offset = 0; offset <= lastCovered - first; offset++) {
            strongMainEpisodes.add(first + offset);
          }
        }
      } else if (parsed.category == EpisodeCategory.main &&
          parsed.episode != null) {
        final first = parsed.episode!;
        final last = parsed.episodeEnd ?? first;
        for (var offset = 0; offset <= last - first; offset++) {
          strongMainEpisodes.add(first + offset);
        }
      }

      final vId = resolveVariantId(rawVariant);
      final globalExisting = sourceVariantById[vId];
      if (!resetManualLocks &&
          globalExisting != null &&
          globalExisting.workId != work.id &&
          (globalExisting.workLocked || globalExisting.scopeLocked)) {
        continue;
      }
      final existingVariant = existingVariantById[vId];
      if (!resetManualLocks &&
          existingVariant != null &&
          existingVariant.mappingLocked &&
          existingVariant.episodeId != null) {
        continue;
      }
      final slotCategory = preSlot?.category ?? parsed.category;
      if (slotCategory == EpisodeCategory.extra) {
        extraVariants.add(rawVariant);
      } else if (collectSeasonZeroMain &&
          slotCategory == EpisodeCategory.main) {
        seasonZeroMainVariants.add(rawVariant);
      }
    }
    final mappedSpecialsByPath = rules.mapSpecialEpisodes(
      work: work,
      extraVariants: extraVariants,
      seasonZeroEpisodes: seasonZeroEpisodes,
      seasonName: seasonName,
    );
    final mappedSeasonZeroMainByPath = seasonZeroMainVariants.isEmpty
        ? const <String, TmdbEpisodeDetail>{}
        : SeasonZeroMainMatcher.match(
            work: work,
            folder: folder,
            mainVariants: seasonZeroMainVariants,
            seasonZeroEpisodes: seasonZeroEpisodes,
            bangumiEpisodes: bangumiEpisodes,
          );
    final claimedSeasonZeroEpNums = <int>{
      for (final ep in mappedSeasonZeroMainByPath.values) ep.episodeNumber,
    };

    final episodesToUpsert = <String, Episode>{};
    final variantsToUpsert = <MediaVariant>[];
    final movedBySource = <String, Map<String, Episode?>>{};
    final supersededLocalStills = <String>[];

    // 统计无集号正片数量：仅单部电影/单正片特征才折叠为同一 `'feature'` 槽位，
    // 防止 Extras/OVA 合集（如《头文字D Extras》7 篇、《Extra Stage I/II》）被误合并成同一集的“多版本”。
    final unnumberedMainStemKeys = <String>{};
    for (final rawVariant in folder.variants) {
      if (rawVariant.assetKind != AssetKind.video) continue;
      final preSlot = folder.slotAssignmentsByPath[rawVariant.relativePath];
      final parsed0 = parsedByVariantId[rawVariant.id];
      final cat = preSlot?.category ?? parsed0?.category;
      final epNum = preSlot != null ? preSlot.episodeNumber : parsed0?.episode;
      if (cat == EpisodeCategory.main && epNum == null) {
        unnumberedMainStemKeys.add(_extraCollisionKey(rawVariant.fileName));
      }
    }
    final allowCollapseUnnumberedToSingleFeature =
        work.tmdbMediaType == TmdbMediaType.movie ||
        (folder.inventory?.shape == WorkShape.feature &&
            (folder.inventory?.main.length ?? 0) <= 1) ||
        unnumberedMainStemKeys.length <= 1;

    for (final rawVariant in folder.variants) {
      String? episodeId;
      ParsedBdripRelease? parsed;
      final variantId = resolveVariantId(rawVariant);
      final globalExisting = sourceVariantById[variantId];
      if (!resetManualLocks &&
          globalExisting != null &&
          globalExisting.workId != work.id &&
          (globalExisting.workLocked || globalExisting.scopeLocked)) {
        continue;
      }
      final existingVariant = existingVariantById[variantId];
      final existingAssignedEp =
          existingVariant != null && existingVariant.episodeId != null
          ? episodeById[existingVariant.episodeId!]
          : null;
      final lockedExistingEp =
          (!resetManualLocks &&
              existingVariant != null &&
              existingVariant.mappingLocked &&
              existingAssignedEp != null)
          ? existingAssignedEp
          : null;
      // 轻量目录增量同步未拉取 TMDB 单集清单（tmdbEpisodes 为空）时，严格保护已对齐 TMDB Season 0
      // 的特典剧集（如《小加速世界 1..8》及官方剧照）与 Season 0 正片，绝不重置回裸 SP01..SP08。
      final preservedMatchedEpWhenTmdbEmpty =
          (!resetManualLocks &&
              lockedExistingEp == null &&
              tmdbEpisodes.isEmpty &&
              existingAssignedEp != null &&
              ((existingAssignedEp.category == EpisodeCategory.extra &&
                      (existingAssignedEp.stillPath?.trim().isNotEmpty ??
                          false)) ||
                  (work.matchedSeason == 0 &&
                      existingAssignedEp.category == EpisodeCategory.main &&
                      ((existingAssignedEp.stillPath?.trim().isNotEmpty ??
                              false) ||
                          (existingAssignedEp.title?.trim().isNotEmpty ==
                                  true &&
                              !EpisodeTitleFormatter.isGenericEpisodePlaceholder(
                                existingAssignedEp.title!,
                              ))))))
          ? existingAssignedEp
          : null;
      final keptExistingEp =
          lockedExistingEp ?? preservedMatchedEpWhenTmdbEmpty;
      // 用户明确锁定的空位即使更换文件也不参与自动分集，保留锁本身和文件属性更新。
      final preserveEmptyLock =
          !resetManualLocks &&
          existingVariant != null &&
          existingVariant.mappingLocked &&
          existingVariant.episodeId == null;
      final preserveVariantLock = lockedExistingEp != null || preserveEmptyLock;

      if (rawVariant.assetKind == AssetKind.video && !preserveEmptyLock) {
        parsed = parsedByVariantId[rawVariant.id]!;
        var resolved = _ResolvedEpisodeSlot(
          seasonNumber: keptExistingEp?.seasonNumber ?? 1,
          episodeNumber: keptExistingEp?.episodeNumber,
          episodeEnd: keptExistingEp?.episodeNumberEnd,
          category: keptExistingEp?.category ?? EpisodeCategory.main,
          extraType: keptExistingEp?.extraType,
        );
        InterspersedSpecialMapping? specialMapping;

        if (keptExistingEp == null) {
          final preSlot = folder.slotAssignmentsByPath[rawVariant.relativePath];
          final _ResolvedEpisodeSlot resolved0;
          if (preSlot != null) {
            var targetSeason = preSlot.seasonNumber;
            var targetEp = preSlot.episodeNumber;
            var targetEpEnd = preSlot.category == EpisodeCategory.main
                ? preSlot.episodeEnd
                : null;
            if (preSlot.category == EpisodeCategory.main) {
              if (work.tmdbMediaType == TmdbMediaType.movie &&
                  folder.mainEpisodeNumbers.length <= 1) {
                targetSeason = 1;
                targetEp = null;
                targetEpEnd = null;
              } else if (work.matchedSeason != null &&
                  work.matchedSeason! >= 0) {
                targetSeason = work.matchedSeason!;
              }
            }
            resolved0 = _ResolvedEpisodeSlot(
              seasonNumber: targetSeason,
              episodeNumber: targetEp,
              episodeEnd: targetEp == null ? null : targetEpEnd,
              category: preSlot.category,
              extraType: preSlot.extraType,
              fractionalLabel: preSlot.fractionalLabel,
              extraTitleHint: preSlot.extraTitleHint,
              unnumberedStemKey: preSlot.category == EpisodeCategory.extra
                  ? (preSlot.unnumberedStemKey ??
                        (targetEp == null
                            ? _extraCollisionKey(rawVariant.fileName)
                            : null))
                  : (targetEp == null
                        ? (preSlot.unnumberedStemKey ??
                              _extraCollisionKey(rawVariant.fileName))
                        : null),
            );
          } else {
            final restoreToMain = shouldRestoreWeakExtraToMain(
              parsed,
              strongMainEpisodes,
            );
            resolved0 = _resolveEpisodeSlot(
              parsed: parsed,
              forceMain: restoreToMain,
              fallbackSeason: work.matchedSeason ?? folder.seasonHint ?? 1,
              isSingleMovieWork:
                  work.tmdbMediaType == TmdbMediaType.movie &&
                  folder.mainEpisodeNumbers.length <= 1,
              fileNameForKey: rawVariant.fileName,
              relativePathForKey: rawVariant.relativePath,
              folderTitle: folder.cleanTitle,
            );
          }

          resolved = resolved0;
          if (resolved.category == EpisodeCategory.main &&
              resolved.episodeNumber != null) {
            specialMapping = remapPlan?.resolveSpecial(
              resolved.seasonNumber,
              resolved.episodeNumber!,
            );
            if (specialMapping != null) {
              final bgmTitle = specialMapping.bangumiEpisode?.displayName
                  .trim();
              resolved = _ResolvedEpisodeSlot(
                seasonNumber: 0,
                episodeNumber:
                    specialMapping.tmdbSpecialEpisodeNumber ??
                    resolved0.episodeNumber,
                category: EpisodeCategory.extra,
                extraType: ExtraKind.sp,
                extraTitleHint: (bgmTitle != null && bgmTitle.isNotEmpty)
                    ? bgmTitle
                    : specialMapping.fallbackTitle,
                unnumberedStemKey:
                    specialMapping.tmdbSpecialEpisodeNumber == null
                    ? 'interspersed_${resolved0.episodeNumber}'
                    : null,
              );
            } else {
              final remapped = remapPlan?.resolve(
                resolved.seasonNumber,
                resolved.episodeNumber!,
              );
              // 多集合并区间：两端都能映射到同一目标季才保留区间，否则退化为起始集单集。
              final rangeEnd = resolved.episodeEnd;
              final remappedEnd = rangeEnd == null || remapPlan == null
                  ? rangeEnd
                  : remapPlan.resolveEpisodeEnd(
                      resolved.seasonNumber,
                      resolved.episodeNumber!,
                      rangeEnd,
                    );
              if (remapped != null) {
                resolved = _ResolvedEpisodeSlot(
                  seasonNumber: remapped.seasonNumber,
                  episodeNumber: remapped.episodeNumber,
                  episodeEnd: remappedEnd,
                  category: resolved.category,
                  extraType: resolved.extraType,
                  fractionalLabel: resolved.fractionalLabel,
                  extraTitleHint: resolved.extraTitleHint,
                );
              } else if (rangeEnd != remappedEnd) {
                resolved = _ResolvedEpisodeSlot(
                  seasonNumber: resolved.seasonNumber,
                  episodeNumber: resolved.episodeNumber,
                  episodeEnd: remappedEnd,
                  category: resolved.category,
                  extraType: resolved.extraType,
                  fractionalLabel: resolved.fractionalLabel,
                  extraTitleHint: resolved.extraTitleHint,
                  unnumberedStemKey: resolved.unnumberedStemKey,
                );
              }
            }
          }
        }

        final localEpBeforeSeasonZeroMap = resolved.episodeNumber;
        final mappedSeasonZeroMain =
            (work.matchedSeason == 0 &&
                resolved.category == EpisodeCategory.main &&
                keptExistingEp == null &&
                specialMapping == null)
            ? mappedSeasonZeroMainByPath[rawVariant.relativePath]
            : null;
        if (mappedSeasonZeroMain != null) {
          resolved = _ResolvedEpisodeSlot(
            seasonNumber: 0,
            episodeNumber: mappedSeasonZeroMain.episodeNumber,
            episodeEnd: null,
            category: EpisodeCategory.main,
            extraType: null,
          );
        }
        final mappedSpecial =
            (resolved.category == EpisodeCategory.extra &&
                keptExistingEp == null &&
                specialMapping == null)
            ? mappedSpecialsByPath[rawVariant.relativePath]
            : null;
        final isSingleMovieFeature =
            resolved.category == EpisodeCategory.main &&
            resolved.episodeNumber == null &&
            allowCollapseUnnumberedToSingleFeature;
        final extraTagDisambiguator = _extraSubTagKey(
          resolved.category,
          resolved.extraType,
          resolved.extraTitleHint,
        );
        final isUnmappedExtra =
            resolved.category == EpisodeCategory.extra &&
            mappedSpecial == null &&
            specialMapping == null;
        // 若另一正片已通过 SeasonZeroMainMatcher 占用了相同集号，当前未映射正片必须独立成槽，
        // 严禁碰撞合并进已绑定 TMDB 特别篇成为虚假“多版本”。
        final collidesWithClaimedSeasonZero =
            work.matchedSeason == 0 &&
            resolved.category == EpisodeCategory.main &&
            keptExistingEp == null &&
            mappedSeasonZeroMain == null &&
            resolved.episodeNumber != null &&
            claimedSeasonZeroEpNums.contains(resolved.episodeNumber);
        final stemKey = isSingleMovieFeature
            ? 'feature'
            : isUnmappedExtra
            ? (resolved.unnumberedStemKey ??
                  SupplementarySubclassifier.buildExtraCanonicalMergeKey(
                    fileName: rawVariant.fileName,
                    relativePath: rawVariant.relativePath,
                    extraType: resolved.extraType,
                    titleHint: resolved.extraTitleHint,
                    workTitle: work.title,
                  ))
            : collidesWithClaimedSeasonZero
            ? 's0_local_${resolved.episodeNumber}'
            : (resolved.episodeNumber == null
                  ? (resolved.unnumberedStemKey ??
                        _extraCollisionKey(rawVariant.fileName))
                  : (specialMapping != null
                        ? (resolved.unnumberedStemKey ?? extraTagDisambiguator)
                        : extraTagDisambiguator));
        final key =
            '${resolved.category.name}:${resolved.seasonNumber}:${resolved.episodeNumber ?? 'unnumbered'}${resolved.episodeEnd == null ? '' : '-${resolved.episodeEnd}'}:${resolved.extraType?.name ?? ''}:$stemKey';
        final number = resolved.episodeNumber;
        final knownId =
            resolved.category == EpisodeCategory.main &&
                number != null &&
                resolved.extraType == null &&
                resolved.fractionalLabel == null &&
                specialMapping == null &&
                stemKey.isEmpty
            ? mainIds[(resolved.seasonNumber, number, resolved.episodeEnd)]
            : null;
        final metaOverride =
            (resolved.category == EpisodeCategory.main &&
                resolved.episodeNumber != null &&
                keptExistingEp == null &&
                specialMapping == null &&
                mappedSeasonZeroMain == null)
            ? remapPlan?.resolveMetadataTarget(
                resolved.seasonNumber,
                resolved.episodeNumber!,
              )
            : null;
        final blockBlindSeasonZeroLookup =
            work.matchedSeason == 0 &&
            resolved.category == EpisodeCategory.main &&
            keptExistingEp == null &&
            mappedSeasonZeroMain == null &&
            seasonZeroEpisodes.length > 1;
        final tmdbEp =
            mappedSpecial ??
            mappedSeasonZeroMain ??
            (metaOverride != null
                ? ((metaOverride.tmdbSeasonNumber != null &&
                          metaOverride.tmdbEpisodeNumber != null)
                      ? tmdbByKey['${metaOverride.tmdbSeasonNumber}:${metaOverride.tmdbEpisodeNumber}']
                      : null)
                : (!blockBlindSeasonZeroLookup &&
                          (resolved.category == EpisodeCategory.main ||
                              specialMapping != null ||
                              keptExistingEp != null) &&
                          resolved.episodeNumber != null
                      ? tmdbByKey['${resolved.seasonNumber}:${resolved.episodeNumber}']
                      : null));
        final bgmEp =
            specialMapping?.bangumiEpisode ??
            (resolved.category == EpisodeCategory.main
                ? ((localEpBeforeSeasonZeroMap != null ||
                          resolved.episodeNumber != null)
                      ? (bgmByEp[localEpBeforeSeasonZeroMap ??
                                resolved.episodeNumber!] ??
                            (mappedSeasonZeroMain != null &&
                                    bgmSourceList.length == 1
                                ? bgmSourceList.single
                                : null))
                      : (bgmSourceList.length == 1
                            ? bgmSourceList.single
                            : null))
                : null);

        final defaultTitle = _buildDefaultEpisodeTitle(
          resolved,
          workTitle: work.title,
          fileName: !isSingleMovieFeature ? rawVariant.fileName : null,
        );
        final resolvedEpNumber =
            mappedSpecial?.episodeNumber ?? resolved.episodeNumber;
        final tmdbTitle = tmdbEp?.title.trim();
        final bgmTitle = bgmEp?.displayName.trim();
        final bgmCnTitle = bgmEp?.nameCn.trim();
        final rangeEnd =
            (resolved.category == EpisodeCategory.main &&
                resolved.episodeNumber != null &&
                specialMapping == null)
            ? resolved.episodeEnd
            : null;
        // 手动改号、跨季和合并集可能保留了原主键。寻找与当前槽位相符或尚未使用的标识。
        final seed = '${work.id}::$key';
        var epId = keptExistingEp?.id ?? knownId ?? deterministicId(seed);
        var episode = episodeById[epId];
        if (keptExistingEp == null && knownId == null) {
          for (
            var suffix = 1;
            episode != null &&
                (episode.seasonNumber != resolved.seasonNumber ||
                    episode.episodeNumber != resolvedEpNumber ||
                    episode.episodeNumberEnd != rangeEnd ||
                    episode.category != resolved.category ||
                    episode.extraType != resolved.extraType);
            suffix++
          ) {
            epId = deterministicId('$seed::$suffix');
            episode = episodeById[epId];
          }
        }
        if (episode == null) newEpisodeIds.add(epId);
        final rangeInfo = (rangeEnd == null)
            ? null
            : _composeRangeMetadata(
                season: resolved.seasonNumber,
                start: resolved.episodeNumber!,
                end: rangeEnd,
                tmdbByKey: tmdbByKey,
                bgmByEp: bgmByEp,
              );
        final String desiredTitle;
        if (rangeInfo?.title != null) {
          desiredTitle = rangeInfo!.title!;
        } else if (metaOverride != null &&
            metaOverride.preferBangumiTitle &&
            bgmTitle != null &&
            bgmTitle.isNotEmpty) {
          desiredTitle = bgmTitle;
        } else if (specialMapping != null) {
          final hasTmdbCjk = _isPreferredChineseText(tmdbTitle);
          if (tmdbTitle != null &&
              tmdbTitle.isNotEmpty &&
              (hasTmdbCjk || bgmTitle == null || bgmTitle.isEmpty)) {
            desiredTitle = tmdbTitle;
          } else if (bgmTitle != null && bgmTitle.isNotEmpty) {
            desiredTitle = bgmTitle;
          } else {
            desiredTitle = defaultTitle;
          }
        } else if (tmdbTitle != null && tmdbTitle.isNotEmpty) {
          final tmdbNeedsChinese =
              _japaneseKanaPattern.hasMatch(tmdbTitle) ||
              EpisodeTitleFormatter.isGenericEpisodePlaceholder(tmdbTitle);
          final bgmHasRealChinese =
              _isPreferredChineseText(bgmCnTitle) &&
              !EpisodeTitleFormatter.isGenericEpisodePlaceholder(bgmCnTitle!);
          desiredTitle = (tmdbNeedsChinese && bgmHasRealChinese)
              ? bgmCnTitle
              : tmdbTitle;
        } else {
          desiredTitle = (bgmTitle != null && bgmTitle.isNotEmpty)
              ? bgmTitle
              : defaultTitle;
        }

        // 轻量增量、缺集和占位名不能覆盖已获得的资料。跨作品、跨季或重新映射时不借用旧资料。
        final prior =
            keepMetadata &&
                metaOverride == null &&
                episode != null &&
                episode.seasonNumber == resolved.seasonNumber &&
                episode.episodeNumber == resolvedEpNumber &&
                episode.episodeNumberEnd == rangeEnd &&
                episode.category == resolved.category &&
                episode.extraType == resolved.extraType
            ? episode
            : null;
        final oldTitle = _nonEmpty(prior?.title);
        final keepTitle =
            oldTitle != null &&
            !EpisodeTitleFormatter.isGenericEpisodePlaceholder(oldTitle) &&
            (desiredTitle == defaultTitle ||
                EpisodeTitleFormatter.isGenericEpisodePlaceholder(
                  desiredTitle,
                ) ||
                (rangeEnd != null && rangeInfo?.title == null));
        final still = _nonEmpty(tmdbEp?.stillPath);
        if (still != null &&
            episode?.stillPath != null &&
            episode!.stillPath != still &&
            isAutoExtractedLocalStillPath(episode.stillPath!)) {
          supersededLocalStills.add(episode.stillPath!);
        }
        final overview =
            rangeInfo != null &&
                !rangeInfo.completeOverview &&
                _nonEmpty(prior?.overview) != null
            ? prior!.overview
            : _nonEmpty(rangeInfo?.overview) ??
                  _nonEmpty(tmdbEp?.overview) ??
                  prior?.overview;
        final updated = Episode(
          id: epId,
          workId: work.id,
          seasonNumber: resolved.seasonNumber,
          episodeNumber: resolvedEpNumber,
          episodeNumberEnd: rangeEnd,
          category: resolved.category,
          extraType: resolved.extraType,
          title: keepTitle ? oldTitle : desiredTitle,
          overview: overview,
          stillPath: still ?? prior?.stillPath,
        );
        if (!updated.hasSameScrapeState(episode)) {
          episodesToUpsert[epId] = updated;
          episodeById[epId] = updated;
        }
        episodeId = epId;
      }

      // 同一来源的同一文件可能在匹配期间补齐了编码信息，文件被替换后不得沿用。
      final prior = existingVariant ?? globalExisting;
      final sameFile = prior != null && prior.hasSamePhysicalFile(rawVariant)
          ? prior
          : null;
      final subtitleGroup =
          rawVariant.subtitleGroup ??
          parsed?.subtitleGroup ??
          _extractSubtitleGroupFromPaths(rawVariant.externalSubtitles) ??
          (sameFile != null && sameFile.hasSameSubtitles(rawVariant)
              ? sameFile.subtitleGroup
              : null);
      final variant = MediaVariant(
        id: variantId,
        workId: work.id,
        episodeId: episodeId,
        sourceId: rawVariant.sourceId,
        relativePath: rawVariant.relativePath,
        fileName: rawVariant.fileName,
        fileSize: rawVariant.fileSize,
        remoteFileId: rawVariant.remoteFileId,
        assetKind: rawVariant.assetKind,
        releaseGroup:
            rawVariant.releaseGroup ??
            parsed?.releaseGroup ??
            sameFile?.releaseGroup,
        subtitleGroup: subtitleGroup,
        videoCodec:
            rawVariant.videoCodec ?? parsed?.videoCodec ?? sameFile?.videoCodec,
        bitDepth: rawVariant.bitDepth ?? parsed?.bitDepth ?? sameFile?.bitDepth,
        resolution:
            rawVariant.resolution ?? parsed?.resolution ?? sameFile?.resolution,
        audioCodec:
            rawVariant.audioCodec ?? parsed?.audioCodec ?? sameFile?.audioCodec,
        externalSubtitles: rawVariant.externalSubtitles,
        mappingLocked: preserveVariantLock,
        workLocked: existingVariant?.workLocked ?? rawVariant.workLocked,
        assetScope: (existingVariant != null && existingVariant.scopeLocked)
            ? existingVariant.assetScope
            : rawVariant.assetScope,
        scopeLocked: existingVariant?.scopeLocked ?? rawVariant.scopeLocked,
      );
      if (globalExisting == null) newVariantIds.add(variant.id);
      variantsToUpsert.add(variant);
      if (transfer != null &&
          sameFile != null &&
          sameFile.workId == work.id &&
          variant.assetKind == AssetKind.video &&
          sameFile.episodeId != null &&
          sameFile.episodeId != variant.episodeId &&
          _canFollowFile(existingAssignedEp, episodeById[variant.episodeId])) {
        transfer.reassignments[variant.id] = (
          original: sameFile,
          next: variant,
        );
      }
      if (globalExisting != null &&
          globalExisting.workId != work.id &&
          globalExisting.sourceId == variant.sourceId &&
          globalExisting.relativePath == variant.relativePath) {
        movedBySource.putIfAbsent(globalExisting.workId, () => {})[variant.id] =
            episodeById[variant.episodeId];
      }
    }

    // 派生标识可能已被其他作品或来源沿用。只按新增主键批量核对，避免重新读取整个来源。
    Future<void> verifyNewIds() async {
      if ((newEpisodeIds.isNotEmpty &&
              (await _repository.getEpisodesByIds(
                newEpisodeIds.toList(growable: false),
              )).isNotEmpty) ||
          (newVariantIds.isNotEmpty &&
              (await _repository.getVariantsByIds(
                newVariantIds.toList(growable: false),
              )).isNotEmpty)) {
        throw ScrapeWorkConflict(work.id);
      }
    }

    if (transfer != null) {
      await verifyNewIds();
      transfer.episodes.addAll(episodesToUpsert.values);
      transfer.variants.addAll(variantsToUpsert);
      transfer.cleanupWorkIds.add(work.id);
      transfer.recordMoves(work.id, movedBySource);
      deferredStillCleanup!.addAll(supersededLocalStills);
      if (scanIndex != null) {
        transfer.afterCommit.add(
          () => scanIndex.recordPersisted(variantsToUpsert),
        );
      }
      return;
    }

    await _repository.runInTransaction(() async {
      await verifyNewIds();
      if (episodesToUpsert.isNotEmpty) {
        await _repository.upsertEpisodesBatch(
          episodesToUpsert.values.toList(growable: false),
        );
      }
      if (variantsToUpsert.isNotEmpty) {
        await _repository.upsertMediaVariantsBatch(variantsToUpsert);
      }
      await _repository.deleteOrphanEpisodes(work.id);
    });

    // 播放记录独立存放，等待最外层资料库提交后再按文件迁移，拆分回滚时保留原进度。
    if (movedBySource.isNotEmpty) {
      void moveHistory() {
        for (final entry in movedBySource.entries) {
          _repository.migrateWorkPlaybackHistory(
            sourceWorkId: entry.key,
            movedVariantEpisodesByTarget: {work.id: entry.value},
            sourceRetired: false,
          );
        }
      }

      if (_repository case final LibraryCommitHooks hooks) {
        hooks.afterCommit(moveHistory);
      } else {
        moveHistory();
      }
    }

    if (deferredStillCleanup != null) {
      deferredStillCleanup.addAll(supersededLocalStills);
    } else if (supersededLocalStills.isNotEmpty) {
      await deleteSupersededStills(work.id, supersededLocalStills);
    }

    if (scanIndex != null || preloadedSourceVariantsById != null) {
      void publish() {
        scanIndex?.recordPersisted(variantsToUpsert);
        if (preloadedSourceVariantsById != null) {
          for (final variant in variantsToUpsert) {
            preloadedSourceVariantsById[variant.id] = variant;
          }
        }
      }

      if (_repository case final LibraryCommitHooks hooks) {
        hooks.afterCommit(publish);
      } else {
        publish();
      }
    }
  }

  /// 仅在剧照替换已提交后回收托管文件，避免事务回滚后剧照丢失。
  Future<void> deleteSupersededStills(
    String workId,
    Iterable<String> paths,
  ) async {
    if (_photosStorage == null) return;
    // 合集或多集文件可共用抽帧。保留仍被引用的图片，同一文件最多清理一次。
    final protectedPaths = {
      for (final episode in await _repository.getEpisodesByWork(workId))
        if (isAutoExtractedLocalStillPath(episode.stillPath?.trim()))
          p.canonicalize(episode.stillPath!.trim()),
    };
    for (final staleStill in paths) {
      if (!protectedPaths.add(p.canonicalize(staleStill.trim()))) continue;
      try {
        await _photosStorage.deleteManagedStill(workId, staleStill);
      } catch (error) {
        developer.log(
          '清理已被官方剧照替换的本地抽帧文件失败已忽略',
          name: 'konata.scrape_work_persister',
          error: error,
        );
      }
    }
  }

  /// 生成待人工复核的前五名摘要，交由作品写入流程在提交后发布。
  static List<ScrapeCandidateSummary> topCandidates(
    String workId,
    List<ScoredTmdbCandidate> candidates,
  ) {
    final top = candidates.take(5).toList();
    final summaries = <ScrapeCandidateSummary>[];
    for (var i = 0; i < top.length; i++) {
      final item = top[i];
      int? episodeCount;
      if (item.detail.mediaType == TmdbMediaType.movie) {
        episodeCount = 1;
      } else if (item.detail.seasons.isNotEmpty) {
        final mainTotal = item.detail.seasons
            .where((s) => s.seasonNumber > 0)
            .fold<int>(0, (sum, s) => sum + s.episodeCount);
        if (mainTotal > 0) episodeCount = mainTotal;
      }
      summaries.add(
        ScrapeCandidateSummary(
          workId: workId,
          tmdbId: item.detail.tmdbId,
          mediaType: item.detail.mediaType,
          title: item.detail.title,
          originalTitle: item.detail.originalTitle,
          year: item.detail.year,
          posterPath: item.detail.posterPath,
          episodeCount: episodeCount,
          score: item.score,
          rank: i + 1,
          reasons: item.reasons,
        ),
      );
    }
    return summaries;
  }

  String _extraCollisionKey(String fileName) {
    final bracketExtras = RegExp(r'\[([^\]]+)\]')
        .allMatches(fileName)
        .map((m) => m.group(1)!.trim().toLowerCase())
        .where(
          (t) =>
              t.isNotEmpty &&
              !RegExp(
                r'^(?:ma10p|hi10p|10bit|8bit|x264|x265|hevc|avc|flac|aac|ac3|dts|\d+x\d+|\d+p|[0-9a-f]{8})$',
              ).hasMatch(t),
        )
        .join('_');
    final strippedStem = fileName
        .toLowerCase()
        .replaceAll(RegExp(r'\[[^\]]+\]|\([^)]+\)'), ' ')
        .replaceAll(RegExp(r'\.[^.]+$'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (bracketExtras.isEmpty) return strippedStem;
    return '$strippedStem::$bracketExtras';
  }

  static String _extraSubTagKey(
    EpisodeCategory category,
    ExtraKind? extraType,
    String? titleHint,
  ) {
    if (category != EpisodeCategory.extra || titleHint == null) return '';
    final upper = titleHint.trim().toUpperCase().replaceAll(RegExp(r'\s+'), '');
    if (upper.startsWith('TVCM')) return 'tvcm';
    if (upper.startsWith('BDCM')) return 'bdcm';
    if (upper.startsWith('PVCM')) return 'pvcm';
    if (upper.startsWith('CM')) return 'cm';
    if (upper.startsWith('TRAILER')) return 'trailer';
    if (upper.startsWith('TEASER')) return 'teaser';
    if (upper.startsWith('WEBPREVIEW')) return 'webpreview';
    if (upper.startsWith('PREVIEW') || upper.startsWith('预告')) {
      return 'preview';
    }
    if (upper.startsWith('SPOT')) return 'spot';
    if (upper.startsWith('PV')) return 'pv';
    if (upper.startsWith('MENUEX')) return 'menuex';
    if (upper.startsWith('MENU')) return 'menu';
    if (upper.startsWith('NCOPED')) return 'ncoped';
    if (upper.startsWith('NCOP')) return 'ncop';
    if (upper.startsWith('NCED')) return 'nced';
    if (upper.startsWith('MAKING')) return 'making';
    if (upper.startsWith('INTERVIEW') || upper.startsWith('IV')) {
      return 'interview';
    }
    if (upper.startsWith('DIGEST')) return 'digest';
    if (upper.startsWith('EVENT')) return 'event';
    return '';
  }

  _ResolvedEpisodeSlot _resolveEpisodeSlot({
    required ParsedBdripRelease parsed,
    bool forceMain = false,
    int fallbackSeason = 1,
    bool isSingleMovieWork = false,
    String? fileNameForKey,
    String? relativePathForKey,
    String? folderTitle,
  }) {
    if (parsed.category == EpisodeCategory.extra && !forceMain) {
      if (fileNameForKey != null) {
        final slot = rules.resolveExtraSlotAssignment(
          fileName: fileNameForKey,
          relativePath: relativePathForKey ?? fileNameForKey,
          parsed: parsed,
          folderCleanTitle: folderTitle,
        );
        return _ResolvedEpisodeSlot(
          seasonNumber: slot.seasonNumber,
          episodeNumber: slot.episodeNumber,
          category: slot.category,
          extraType: slot.extraType,
          fractionalLabel: slot.fractionalLabel,
          extraTitleHint: slot.extraTitleHint,
          unnumberedStemKey: slot.unnumberedStemKey,
        );
      }
      final isSeasonZeroSpecial =
          parsed.extraType == ExtraKind.ova ||
          parsed.extraType == ExtraKind.sp ||
          parsed.extraType == ExtraKind.mv;
      return _ResolvedEpisodeSlot(
        seasonNumber: isSeasonZeroSpecial ? 0 : parsed.season,
        episodeNumber: parsed.episode,
        category: EpisodeCategory.extra,
        extraType: parsed.extraType,
        fractionalLabel: parsed.fractionalEpisode,
      );
    }

    return _ResolvedEpisodeSlot(
      seasonNumber: isSingleMovieWork
          ? 1
          : (fallbackSeason == 0 || (forceMain && parsed.season == 0)
                ? fallbackSeason
                : parsed.season),
      episodeNumber: isSingleMovieWork ? null : parsed.episode,
      episodeEnd: isSingleMovieWork || parsed.episode == null
          ? null
          : parsed.episodeEnd,
      category: EpisodeCategory.main,
      extraType: null,
      unnumberedStemKey: parsed.episode == null && fileNameForKey != null
          ? _extraCollisionKey(fileNameForKey)
          : null,
    );
  }

  /// 判断路径是否为本地自动视频抽帧生成的剧照缓存（`video_still_*.png`）。
  static bool isAutoExtractedLocalStillPath(String? path) =>
      VideoFrameSamplePlan.isAutoExtractedStillPath(path);

  String _buildDefaultEpisodeTitle(
    _ResolvedEpisodeSlot slot, {
    String? workTitle,
    String? fileName,
  }) {
    if (slot.fractionalLabel != null && slot.fractionalLabel!.isNotEmpty) {
      return 'SP ${slot.fractionalLabel}';
    }
    if (slot.category == EpisodeCategory.extra) {
      final hint = slot.extraTitleHint?.trim();
      if (hint != null && hint.isNotEmpty) {
        return hint;
      }
      final label = (slot.extraType?.name ?? 'EXTRA').toUpperCase();
      if (slot.episodeNumber == null) return label;
      return '$label ${slot.episodeNumber.toString().padLeft(2, '0')}';
    }
    if (slot.episodeNumber == null) {
      if (fileName != null && fileName.trim().isNotEmpty) {
        final cleaned = BdripParser.parseFileName(fileName).cleanTitle.trim();
        if (cleaned.isNotEmpty) return cleaned;
      }
      final trimmed = workTitle?.trim();
      if (trimmed != null && trimmed.isNotEmpty) return trimmed;
      return '正片';
    }
    if (slot.episodeEnd != null) {
      return '第 ${slot.episodeNumber}-${slot.episodeEnd} 话';
    }
    return '第 ${slot.episodeNumber} 话';
  }

  /// 为多集合并条目合成标题与简介。
  ///
  /// 标题：优先 TMDB 各集标题、缺失回退 Bangumi 标题；跨度 2–3 集用 ` / ` 连接，
  /// 更大跨度用 `{首集标题} ～ {末集标题}`；任一所需标题缺失则返回 `null`（由调用方回退默认标题）。
  /// 简介：跨度不超过 3 集时用空行连接各集简介，否则 `null`（沿用首集简介）。
  static ({String? title, String? overview, bool completeOverview})
  _composeRangeMetadata({
    required int season,
    required int start,
    required int end,
    required Map<String, TmdbEpisodeDetail> tmdbByKey,
    required Map<int, BangumiEpisodeEntry> bgmByEp,
  }) {
    String? titleOf(int ep) {
      final tmdb = tmdbByKey['$season:$ep']?.title.trim();
      if (tmdb != null && tmdb.isNotEmpty) return tmdb;
      final bgm = bgmByEp[ep]?.displayName.trim();
      if (bgm != null && bgm.isNotEmpty) return bgm;
      return null;
    }

    final span = end - start + 1;
    var completeOverview = false;
    String? title;
    if (span <= 3) {
      final titles = [
        for (var delta = 0; delta < span; delta++) titleOf(start + delta),
      ];
      if (titles.every((t) => t != null)) title = titles.join(' / ');
    } else {
      final first = titleOf(start);
      final last = titleOf(end);
      if (first != null && last != null) title = '$first ～ $last';
    }
    String? overview;
    if (span <= 3) {
      final parts = [
        for (var offset = 0; offset < span; offset++)
          ?_nonEmpty(tmdbByKey['$season:${start + offset}']?.overview),
      ];
      completeOverview = parts.length == span;
      if (parts.isNotEmpty) overview = parts.join('\n\n');
    }
    return (
      title: title,
      overview: overview,
      completeOverview: completeOverview,
    );
  }

  String? _extractSubtitleGroupFromPaths(List<String> paths) {
    for (final path in paths) {
      final fileName = path.split('/').last;
      final parsed = BdripParser.parseFileName(fileName);
      if (parsed.subtitleGroup != null && parsed.subtitleGroup!.isNotEmpty) {
        return parsed.subtitleGroup;
      }
      if (parsed.releaseGroup != null && parsed.releaseGroup!.isNotEmpty) {
        return parsed.releaseGroup;
      }
    }
    return null;
  }
}

class _ResolvedEpisodeSlot {
  const _ResolvedEpisodeSlot({
    required this.seasonNumber,
    required this.episodeNumber,
    required this.category,
    required this.extraType,
    this.episodeEnd,
    this.fractionalLabel,
    this.extraTitleHint,
    this.unnumberedStemKey,
  });

  final int seasonNumber;
  final int? episodeNumber;

  /// 多集合并区间的结束集（仅正片）。
  final int? episodeEnd;
  final EpisodeCategory category;
  final ExtraKind? extraType;
  final String? fractionalLabel;
  final String? extraTitleHint;
  final String? unnumberedStemKey;
}
