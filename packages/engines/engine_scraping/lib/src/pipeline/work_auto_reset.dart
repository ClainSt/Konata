import 'package:konata_contracts/konata_contracts.dart';

import '../matching/directory_grouper.dart';
import '../models/artwork_ref_codec.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';
import '../scraping/artwork_ranker.dart';
import '../scraping/bangumi_models.dart';
import '../scraping/bangumi_tmdb_index.dart';
import 'clear_logo_resolver.dart';
import 'library_repository.dart';
import 'manual_work_binding.dart';
import 'scrape_artwork_enricher.dart';
import 'scrape_work_persister.dart';

/// 仅在手动恢复图片时，比对同一来源的主视觉与无字缩略图。
typedef TextlessVariantSelector = Future<String?> Function(String primary, List<String> candidates);

/// 详情页可单独恢复自动抓取的项目。作品绑定与系列归属由独立操作管理。
enum WorkResetField {
  /// 标题、原名、年份与简介。
  metadata,

  /// 竖版海报。
  poster,

  /// 横版背景。
  backdrop,

  /// 竖版原画。
  portraitBackdrop,

  /// 透明标题。
  logo,

  /// 文件与分集的对应关系。
  mappings;

  /// 已删除、已重绑或同一位置已被其他操作修改时，拒绝覆盖。
  static void verifyArtwork(Work before, Work? now, Set<WorkResetField> fields) {
    if (now == null ||
        before.id != now.id ||
        before.tmdbId != now.tmdbId ||
        before.tvdbId != now.tvdbId ||
        before.tmdbMediaType != now.tmdbMediaType ||
        before.bangumiId != now.bangumiId ||
        before.matchedSeason != now.matchedSeason ||
        (fields.contains(WorkResetField.poster) &&
            (before.posterPath != now.posterPath ||
                before.posterFallback != now.posterFallback ||
                before.posterLocked != now.posterLocked)) ||
        (fields.contains(WorkResetField.backdrop) &&
            (before.backdropPath != now.backdropPath || before.backdropLocked != now.backdropLocked)) ||
        (fields.contains(WorkResetField.portraitBackdrop) &&
            (before.portraitBackdropPath != now.portraitBackdropPath ||
                before.portraitBackdropLocked != now.portraitBackdropLocked)) ||
        (fields.contains(WorkResetField.logo) &&
            (before.logoPath != now.logoPath || before.logoLocked != now.logoLocked))) {
      throw ScrapeWorkConflict(before.id);
    }
  }
}

/// 只为指定字段准备自动值，直到网络请求全部结束前都保留原锁和手动内容。
final class WorkAutoReset {
  /// 使用与后续写入校验相同的快照。
  WorkAutoReset(this.binding, this.fields);

  /// 用户开始操作时的媒体文件和作品版本。
  final ManualWorkBinding binding;

  /// 本次明确要恢复的内容。
  final Set<WorkResetField> fields;

  bool get _poster => fields.contains(WorkResetField.poster);
  bool get _backdrop => fields.contains(WorkResetField.backdrop);
  bool get _portrait => fields.contains(WorkResetField.portraitBackdrop);
  bool get _logo => fields.contains(WorkResetField.logo);

  /// 元数据重置不请求额外的艺术图包。
  bool get metadata => fields.contains(WorkResetField.metadata);

  /// 文件重置仅影响映射，不解除文件归属与附属素材的范围保护。
  bool get mappings => fields.contains(WorkResetField.mappings);

  /// 只有元数据、封面和分集需要访问已绑定的番组。
  bool get needsSubject => metadata || _poster;

  /// 仅复用已明确绑定的条目，恢复图片不能顺带更换作品或季。
  Future<Work> prepare({
    required ScrapeArtworkEnricher enricher,
    TextlessVariantSelector? selectTextlessVariant,
    required BangumiTmdbIndex? mappingIndex,
    required TmdbWorkDetail? detail,
    required TmdbSeasonDetail? season,
    required BangumiSubjectCandidate? subject,
    required GroupedWorkFolder? folder,
  }) async {
    final old = binding.original;
    final art = _poster || _backdrop || _portrait || _logo;
    final remote = detail != null || old.bangumiId != null || old.tvdbId != null;
    var next = old.copyWith(
      metadataLocked: !metadata && old.metadataLocked,
      posterLocked: !_poster && old.posterLocked,
      backdropLocked: !_backdrop && old.backdropLocked,
      portraitBackdropLocked: !_portrait && old.portraitBackdropLocked,
      logoLocked: !_logo && old.logoLocked,
      clearLogoNegative: _logo,
      clearLogoPath: _logo && !remote,
      clearPortraitBackdropPath: _portrait && !remote,
    );
    // 独立的人工选片保护不能因更换单张图而丢失。未绑定的本地作品按剩余锁决定。
    next = next.copyWith(
      isManualLocked:
          (remote && old.isManualLocked) ||
          next.hasFieldLock ||
          (!mappings && binding.variants.any((v) => v.mappingLocked)),
    );
    if (!remote || (!metadata && !art)) return next;

    if (detail != null) {
      final candidate = subject == null
          ? null
          : ScoredBangumiCandidate(subject: subject, score: 100, reasons: const ['existing_bangumi_refresh']);
      final images = art
          ? await enricher.enrichTmdbDetail(
              detail: detail,
              seasonDetail: season,
              matchedSeason: old.matchedSeason,
              bangumiCandidate: candidate,
              priority: RequestPriority.interactive,
              forceRefresh: true,
            )
          : null;
      final auto = ScrapeWorkPersister.buildMatchedWork(
        id: old.id,
        detail: detail,
        matchedSeason: old.matchedSeason,
        seasonDetail: season,
        folder: folder,
        bangumiCandidate: candidate,
        fanartPosterOverride: images?.posterOverride,
        fanartPosterFallback: images?.posterFallback,
        fanartBackdropOverride: images?.backdropOverride,
        fanartPortraitBackdropOverride: images?.portraitBackdropOverride,
        fanartLogoOverride: images?.logoOverride,
        isManualLocked: next.isManualLocked,
      );
      if (selectTextlessVariant == null || (!_poster && !_backdrop)) return _apply(next, auto);
      final summary = detail.seasons.where((s) => s.seasonNumber == old.matchedSeason).firstOrNull;
      final bySeason = ArtworkRanker.hasSeasonPoster(detail, season, old.matchedSeason);
      final sourcePoster = bySeason ? season?.posterPath ?? summary?.posterPath : detail.posterPath;
      // 跨来源决选出的特别篇封面不能用母剧缩略图覆盖。
      final poster = _poster && auto.posterPath == sourcePoster
          ? await _variant(
              selectTextlessVariant,
              bySeason ? season?.defaultPosterPath ?? summary?.posterPath : detail.defaultPosterPath,
              bySeason ? season?.candidatePosters ?? const [] : detail.candidatePosters,
              poster: true,
            )
          : null;
      final backdrop = _backdrop && auto.backdropPath == detail.backdropPath
          ? await _variant(selectTextlessVariant, detail.defaultBackdropPath, detail.candidateBackdrops, poster: false)
          : null;
      return _apply(
        next,
        auto.copyWith(
          posterPath: poster,
          backdropPath: backdrop,
          clearPosterFallback: poster != null && poster == auto.posterFallback,
        ),
      );
    }

    // 没有 TMDB 绑定时，沿用已知番组和 TVDB 来源，不按标题搜索其他条目。
    if (metadata && old.bangumiId != null && subject == null) {
      throw StateError('无法获取已绑定的 Bangumi 条目，已保留手动设置');
    }
    final tvdbId =
        old.tvdbId ?? ScrapeArtworkEnricher.lookupOfflineTvdbId(mappingIndex: mappingIndex, bangumiId: old.bangumiId);
    final fanart = tvdbId != null && (_backdrop || _portrait || _logo || (_poster && subject?.posterUrl == null))
        ? await enricher.fetchFanartBundleIfAvailable(
            mediaType: TmdbMediaType.tv,
            tvdbId: tvdbId,
            priority: RequestPriority.interactive,
            forceRefresh: true,
          )
        : null;
    final logos = ClearLogoResolver.toRankedFanartLogos(
      fanart?.logos ?? const [],
      tmdbId: null,
      tvdbId: tvdbId,
      mediaType: TmdbMediaType.tv,
      matchedSeason: old.matchedSeason,
    );
    return _apply(
      next,
      Work(
        id: old.id,
        title: subject?.displayTitle ?? old.title,
        originalTitle: subject?.name,
        overview: subject?.summary,
        year: subject?.year,
        posterPath: subject?.posterUrl ?? fanart?.bestPosterUrlForSeason(old.matchedSeason),
        bangumiPosterPath: subject?.posterUrl,
        backdropPath: fanart?.bestBackgroundUrlForSeason(old.matchedSeason),
        portraitBackdropPath: fanart == null
            ? null
            : ArtworkRanker.selectFanartTextlessPortraitBackdrop(fanart, matchedSeason: old.matchedSeason),
        logoPath: logos.firstOrNull?.filePath,
      ),
    );
  }

  // 比对失败时保留主视觉。无主图、主图尺寸错误时沿用刮削器的回退结果。
  static Future<String?> _variant(
    TextlessVariantSelector select,
    String? reference,
    List<TmdbArtworkImage> images, {
    required bool poster,
  }) async {
    bool valid(String path) => path.startsWith('/') && ArtworkRefCodec.isKnownRemotePath(path);
    final primary = reference?.trim() ?? '';
    if (!valid(primary)) return null;
    final original = images.where((item) => item.filePath.trim() == primary).firstOrNull;
    bool usable(TmdbArtworkImage image) => poster
        ? !ArtworkRanker.isTmdbPosterLowResOrMissing(selectedPosterPath: image.filePath, candidatePosters: [image])
        : ArtworkRanker.backdropQualityTier(image) != BackdropQualityTier.lowResOrMalformed;
    if (original != null && !usable(original)) return null;
    if (original != null && ArtworkRanker.isTextlessLanguage(original.isoLanguage)) return primary;
    final paths = images
        .where(
          (item) =>
              ArtworkRanker.isTextlessLanguage(item.isoLanguage) &&
              item.width != null &&
              item.height != null &&
              usable(item),
        )
        .map((item) => item.filePath.trim())
        .where((path) => path != primary && valid(path))
        .toSet()
        .take(4)
        .toList();
    if (paths.isEmpty) return primary;
    try {
      final path = await select(primary, paths).timeout(const Duration(seconds: 4));
      if (path != null && paths.contains(path)) return path;
    } catch (_) {
      // 缩略图比对不可用时仍能恢复默认图。
    }
    return primary;
  }

  Work _apply(Work next, Work auto) {
    // 缺图和请求失败都不能通过清空原图来表示成功。
    if ((_poster && _empty(auto.posterPath)) ||
        (_backdrop && _empty(auto.backdropPath)) ||
        (_portrait && _empty(auto.portraitBackdropPath)) ||
        (_logo && _empty(auto.logoPath))) {
      throw StateError('未取得可用的自动图片，已保留手动设置');
    }
    final replaceFallback =
        _poster && (_empty(next.posterFallback) || ArtworkRefCodec.isKnownRemotePath(next.posterFallback));
    return next.copyWith(
      title: metadata && !_empty(auto.title) ? auto.title : null,
      originalTitle: metadata ? auto.originalTitle : null,
      year: metadata ? auto.year : null,
      overview: metadata ? auto.overview : null,
      posterPath: _poster ? auto.posterPath : null,
      posterFallback: replaceFallback ? auto.posterFallback : null,
      clearPosterFallback: replaceFallback && auto.posterFallback == null,
      bangumiPosterPath: _poster ? auto.bangumiPosterPath : null,
      backdropPath: _backdrop ? auto.backdropPath : null,
      portraitBackdropPath: _portrait ? auto.portraitBackdropPath : null,
      logoPath: _logo ? auto.logoPath : null,
    );
  }

  static bool _empty(String? value) => value == null || value.trim().isEmpty;
}
