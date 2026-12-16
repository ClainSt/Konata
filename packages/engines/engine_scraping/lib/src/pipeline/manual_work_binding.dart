import 'dart:developer' as developer;

import 'package:konata_contracts/konata_contracts.dart';

import '../matching/directory_grouper.dart';
import '../models/episode.dart';
import '../models/media_source.dart';
import '../models/media_variant.dart';
import '../models/tmdb_models.dart';
import '../models/work.dart';
import '../network/bangumi_service.dart';
import '../network/tmdb_service.dart';
import '../parsing/release_groups.dart';
import '../scraping/bangumi_models.dart';
import 'library_repository.dart';
import 'manual_episode_mapping.dart';
import 'scrape_compute_worker.dart';
import 'series_auto_linker.dart';

typedef _ReviewTarget = ({int tmdbId, TmdbMediaType mediaType});

/// 手动选定的番组，混合绑定时再指定母系列与季集映射。
base class BangumiMatchRequest {
  const BangumiMatchRequest({required this.bangumiSubject});

  /// 提供独立标题、封面、评分与简介的番组。
  final BangumiSubjectCandidate bangumiSubject;
}

/// `Bangumi` 独立条目与 `TMDB` 指定季/集的双源混合绑定请求。
final class HybridMatchRequest extends BangumiMatchRequest {
  /// 创建双源混合绑定请求。
  const HybridMatchRequest({
    required super.bangumiSubject,
    required this.tmdbDetail,
    required this.tmdbSeasonNumber,
    required this.startEpisodeNumber,
    this.customSlotsByVariantId,
  });

  /// 选定的 `TMDB` 母系列作品详情。
  final TmdbWorkDetail tmdbDetail;

  /// 目标 `TMDB` 季号（例如特别篇为 `0`）。
  final int tmdbSeasonNumber;

  /// 起始映射 `TMDB` 集号。
  final int startEpisodeNumber;

  /// 可选按物理版本主键显式覆盖的目标季号与集号。
  final Map<String, ({int season, int episode})>? customSlotsByVariantId;
}

/// 手动指定番组或组合元数据时保留请求前的作品和文件归属。
final class ManualWorkBinding {
  ManualWorkBinding._(
    this._repository,
    this.original,
    this._variants,
    this._episodes,
    this._sources,
    this._reviewTarget,
  );

  final LibraryRepository _repository;

  /// 对照用户开始修改时看到的作品。
  final Work original;
  final Map<String, MediaVariant> _variants;
  final Map<String, Episode> _episodes;
  final Map<String, MediaSource?> _sources;
  final _ReviewTarget? _reviewTarget;

  /// 基于请求前的剧集编排推导匹配条件，不在联网后重新取样。
  Iterable<Episode> get episodes => _episodes.values;

  /// 用同一份本地文件清单重建目录和校验归属。
  List<MediaVariant> get variants => _variants.values.toList(growable: false);

  Future<List<GroupedWorkFolder>>? _folders;
  late final _filesByPath = {for (final file in _variants.values) (file.sourceId, file.relativePath): file};

  /// 一次操作只解析一次文件清单，保留各媒体源独立的剧集槽位和解析结果。
  Future<List<GroupedWorkFolder>> groupedFolders(ScrapeComputeWorker worker) =>
      _folders ??= _groupExistingVariants(worker);

  /// 解析过程中重建的文件没有持久化锁，拆分前须以原始物理版本为准。
  bool protectedFile(MediaVariant file) {
    final v = _filesByPath[(file.sourceId, file.relativePath)];
    return v == null || v.mappingLocked || v.workLocked || v.scopeLocked;
  }

  // 作品可包含多个来源的版本。每个相对路径都必须与各自的来源共同参与归组。
  Future<List<GroupedWorkFolder>> _groupExistingVariants(ScrapeComputeWorker worker) async {
    final files = <String, List<ScannedFileInput>>{};
    for (final v in _variants.values) {
      (files[v.sourceId] ??= []).add(
        ScannedFileInput(
          relativePath: v.relativePath,
          fileName: v.fileName,
          fileSize: v.fileSize,
          remoteFileId: v.remoteFileId,
          assetKind: v.assetKind,
          externalSubtitles: v.externalSubtitles,
          subtitleGroupHint: v.subtitleGroup,
        ),
      );
    }
    final result = <GroupedWorkFolder>[];
    for (final entry in files.entries) {
      result.addAll(await worker.groupFiles(sourceId: entry.key, files: entry.value));
    }
    final seen = <(String, String)>{};
    for (final folder in result) {
      for (final v in folder.variants) {
        final key = (v.sourceId, v.relativePath);
        // 解析器只能返回本次快照中的文件，不能凭同名路径创建新版本或领取另一部作品的文件。
        if (!_filesByPath.containsKey(key) || !seen.add(key)) {
          throw ScrapeWorkConflict(original.id);
        }
      }
    }
    return List.unmodifiable(result);
  }

  /// 保留已有映射引用的季号，按需获取季度详情。
  Iterable<int> get seasons => _episodes.values.map((ep) => ep.seasonNumber);

  /// 保留用户核对过的元数据，作品写入成功后才丢弃复核候选。
  static Future<Work> acceptReview(LibraryRepository repository, String workId, {Work? expected}) async {
    late final Work accepted;
    await repository.applyManualEdit(workId, (edit) async {
      final current = await repository.findWorkById(workId);
      if (current == null ||
          current.scrapeStatus == ScrapeStatus.matched ||
          (expected != null && !current.hasSameScrapeState(expected))) {
        throw ScrapeWorkConflict(workId);
      }
      accepted = current.copyWith(
        isManualLocked: true,
        metadataLocked: true,
        clearReviewReason: true,
        scrapeStatus: ScrapeStatus.matched,
      );
      edit.work = (work: accepted, expected: current);
      edit.candidates = const [];
    });
    return accepted;
  }

  /// 在请求详情之前记录映射，解析词表也在写事务之外准备。
  static Future<ManualWorkBinding> begin(
    LibraryRepository repository,
    String workId, {
    Work? expected,
    ({int tmdbId, TmdbMediaType mediaType})? reviewTarget,
  }) async {
    final work = await repository.findWorkById(workId);
    if (work == null) {
      if (expected != null || reviewTarget != null) {
        throw ScrapeWorkConflict(workId);
      }
      throw StateError('作品不存在');
    }
    if (expected != null && !work.hasSameScrapeState(expected)) {
      throw ScrapeWorkConflict(workId);
    }
    return capture(repository, work, reviewTarget: reviewTarget);
  }

  /// 沿用调用方已读到的作品版本，在匹配候选之前记下文件、来源与分集。
  static Future<ManualWorkBinding> capture(
    LibraryRepository repository,
    Work work, {
    ({int tmdbId, TmdbMediaType mediaType})? reviewTarget,
  }) async {
    final workId = work.id;
    final variants = await repository.getVariantsByWork(workId);
    final episodes = await repository.getEpisodesByWork(workId);
    await ReleaseGroups.prepare();
    final binding = ManualWorkBinding._(
      repository,
      work,
      {for (final variant in variants) variant.id: variant},
      {for (final ep in episodes) ep.id: ep},
      {for (final id in variants.map((v) => v.sourceId).toSet()) id: await repository.findSourceById(id)},
      reviewTarget,
    );
    if (reviewTarget != null) await binding._checkReviewTarget(reviewTarget);
    return binding;
  }

  /// 先补齐选定番组和目标季，网络缺失时仍可用本地文件与已选摘要完成手动绑定。
  Future<Work> bindBangumi(
    BangumiMatchRequest request, {
    required BangumiService bangumi,
    required TmdbService tmdb,
    bool lockSelectedPoster = false,
    bool tolerateSeriesFailure = false,
    Future<String?> Function(BangumiSubjectCandidate)? lookupBackdrop,
  }) async {
    const priority = RequestPriority.interactive;
    final hybrid = request is HybridMatchRequest ? request : null;
    final detail = hybrid?.tmdbDetail;
    var subject = request.bangumiSubject;
    if (subject.score == null || (subject.summary ?? '').trim().isEmpty || subject.posterUrl == null) {
      try {
        subject = await bangumi.getSubjectDetail(subject.id, priority: priority) ?? subject;
      } catch (error) {
        _logFallback('补充番组详情失败，继续使用既有摘要', error);
      }
    }
    TmdbSeasonDetail? season;
    if (hybrid != null && hybrid.tmdbDetail.mediaType == TmdbMediaType.tv) {
      try {
        season = await tmdb.getSeasonDetail(hybrid.tmdbDetail.tmdbId, hybrid.tmdbSeasonNumber, priority: priority);
      } catch (error) {
        _logFallback('目标季详情不可用，继续使用番组和本地信息', error);
      }
    }
    var entries = const <BangumiEpisodeEntry>[];
    try {
      entries = await bangumi.getSubjectEpisodes(subject.id, type: null, priority: priority);
    } catch (error) {
      _logFallback('番组分集不可用，继续使用目标季和本地信息', error);
    }

    var updated = build(
      subject: subject,
      tmdb: detail,
      season: season,
      seasonNumber: hybrid?.tmdbSeasonNumber,
      lockSelectedPoster: lockSelectedPoster,
    );
    if (hybrid == null &&
        lookupBackdrop != null &&
        !updated.backdropLocked &&
        (updated.backdropPath ?? '').trim().isEmpty) {
      final backdrop = await lookupBackdrop(subject);
      if (backdrop != null) updated = updated.copyWith(backdropPath: backdrop);
    }
    await commitWithEpisodes(
      updated,
      bangumiEpisodes: entries,
      season: season,
      startEpisodeNumber: hybrid?.startEpisodeNumber ?? 1,
      customSlots: hybrid?.customSlotsByVariantId,
    );
    try {
      await SeriesAutoLinker.reconcileAll(
        repository: _repository,
        bangumiService: bangumi,
        tmdbCollectionIdByTmdbId: {
          if (detail != null && (detail.collectionId ?? 0) > 0) detail.tmdbId: detail.collectionId!,
        },
        focusBangumiIds: {if ((updated.bangumiId ?? 0) > 0) updated.bangumiId!},
        focusWorkIds: {updated.id},
      );
    } catch (error) {
      if (!tolerateSeriesFailure) rethrow;
      _logFallback('手动绑定已提交，系列归组未完成', error);
    }
    return updated;
  }

  static void _logFallback(String message, Object error) {
    developer.log('$message（${error.runtimeType}）', name: 'konata.manual_work_binding');
  }

  /// 以本次明确选中的来源重建绑定，空值只允许回退到同一来源的同一条目。
  Work build({
    required BangumiSubjectCandidate subject,
    TmdbWorkDetail? tmdb,
    TmdbSeasonDetail? season,
    int? seasonNumber,
    bool lockSelectedPoster = false,
  }) {
    final previousSubject = original.bangumiId == subject.id ? original : null;
    final previousTmdb = tmdb != null && original.tmdbId == tmdb.tmdbId && original.tmdbMediaType == tmdb.mediaType
        ? original
        : null;
    final matchedSeason = tmdb?.mediaType == TmdbMediaType.tv ? seasonNumber : null;
    final sameSeason = previousTmdb != null && previousTmdb.matchedSeason == matchedSeason;
    final fallback = sameSeason || (tmdb == null && previousSubject != null) ? original : null;
    final previousGroup = original.seriesLocked || previousSubject != null || previousTmdb != null ? original : null;
    final overview = [
      subject.summary,
      season?.overview,
      tmdb?.overview,
      previousSubject?.overview,
      fallback?.overview,
    ].map((s) => s?.trim()).whereType<String>().where((s) => s.isNotEmpty).firstOrNull;
    final seasonYear = DateTime.tryParse(season?.airDate ?? '')?.year;
    final poster = subject.posterUrl ?? season?.posterPath ?? tmdb?.posterPath;
    return Work(
      id: original.id,
      tmdbId: tmdb?.tmdbId,
      tmdbMediaType: tmdb?.mediaType,
      tvdbId: tmdb?.tvdbId ?? previousTmdb?.tvdbId,
      matchedSeason: matchedSeason,
      bangumiId: subject.id,
      title: subject.displayTitle.isNotEmpty ? subject.displayTitle : (tmdb?.title ?? original.title),
      originalTitle: subject.name.isNotEmpty ? subject.name : (tmdb?.originalTitle ?? previousSubject?.originalTitle),
      year: subject.year ?? seasonYear ?? tmdb?.year ?? previousSubject?.year ?? fallback?.year,
      overview: overview,
      posterPath: original.posterLocked ? original.posterPath : (poster ?? fallback?.posterPath),
      posterFallback: season?.posterPath ?? tmdb?.posterPath ?? fallback?.posterFallback ?? subject.posterUrl,
      bangumiPosterPath: subject.posterUrl ?? previousSubject?.bangumiPosterPath,
      backdropPath: original.backdropLocked ? original.backdropPath : (tmdb?.backdropPath ?? fallback?.backdropPath),
      portraitBackdropPath: original.portraitBackdropLocked
          ? original.portraitBackdropPath
          : (season?.portraitBackdropPath ?? tmdb?.portraitBackdropPath ?? fallback?.portraitBackdropPath),
      logoPath: original.logoLocked ? original.logoPath : (tmdb?.logoPath ?? fallback?.logoPath),
      voteAverage: tmdb?.voteAverage ?? previousTmdb?.voteAverage,
      bangumiScore: subject.score ?? previousSubject?.bangumiScore,
      isManualLocked: true,
      metadataLocked: true,
      posterLocked: original.posterLocked || (lockSelectedPoster && poster != null),
      backdropLocked: original.backdropLocked,
      portraitBackdropLocked: original.portraitBackdropLocked,
      logoLocked: original.logoLocked,
      seriesId: previousGroup?.seriesId,
      seriesLabel: previousGroup?.seriesLabel,
      seriesOrder: previousGroup?.seriesOrder,
      seriesLocked: original.seriesLocked,
      scrapeStatus: ScrapeStatus.matched,
    );
  }

  /// 按选中的番组与季度重新关联视频，统一两个入口的正片、特典和播放记录处理。
  Future<void> commitWithEpisodes(
    Work updated, {
    required List<BangumiEpisodeEntry> bangumiEpisodes,
    TmdbSeasonDetail? season,
    int startEpisodeNumber = 1,
    Map<String, ({int season, int episode})>? customSlots,
  }) async {
    final mapping = ManualEpisodeMapping.build(
      previous: original,
      work: updated,
      previousEpisodes: _episodes,
      variants: variants,
      bangumiEpisodes: bangumiEpisodes,
      season: season,
      startEpisodeNumber: startEpisodeNumber,
      customSlots: customSlots,
    );
    await commitMappingUpdate(
      updated,
      prepare: (edit, current) async {
        final changed = mapping.applyTo(current);
        if (changed.isEmpty) return;
        final byId = {for (final v in current) v.id: v};
        for (final v in changed) {
          edit.assign(byId[v.id]!, v);
        }
        for (final ep in mapping.episodes) {
          edit.episodes[ep.id] = ep;
        }
        edit.removeOrphanEpisodes = true;
      },
    );
  }

  /// 多来源的文件先一起核对并编排，再一次性更新分集和播放记录。
  Future<void> commitMappingUpdate(
    Work updated, {
    required Future<void> Function(ManualLibraryEdit, List<MediaVariant>) prepare,
    bool clearCandidates = true,
  }) async {
    if (original.id != updated.id) throw StateError('作品身份已更改');
    await _repository.applyManualEdit(original.id, (edit) async {
      final current = await checkFiles();
      edit.work = (work: updated, expected: original);
      if (clearCandidates) edit.candidates = const [];
      await prepare(edit, current);
      final created = edit.episodes.keys.where((id) => !_episodes.containsKey(id)).toList();
      if (created.isNotEmpty && (await _repository.getEpisodesByIds(created)).isNotEmpty) {
        throw StateError('目标分集已被其他作品占用，请重新打开匹配窗口');
      }
    });
  }

  // 其他页面可以只替换候选而不改动作品。选中的条目仍在列表中时，重排不影响采纳。
  Future<void> _checkReviewTarget(_ReviewTarget target) async {
    final list = await _repository.getScrapeCandidates(original.id);
    if (!list.any(
      (item) => item.workId == original.id && item.tmdbId == target.tmdbId && item.mediaType == target.mediaType,
    )) {
      throw ScrapeWorkConflict(original.id);
    }
  }

  /// 写事务内验证联网期间没有发生来源替换、分集编辑或文件迁移。
  Future<List<MediaVariant>> checkFiles() async {
    if (_reviewTarget case final target?) {
      await _checkReviewTarget(target);
    }
    for (final entry in _sources.entries) {
      final source = entry.value;
      final current = await _repository.findSourceById(entry.key);
      if (source == null ? current != null : !source.hasSameConnection(current)) {
        throw ScrapeWorkConflict(original.id);
      }
    }
    final episodes = await _repository.getEpisodesByWork(original.id);
    if (episodes.length != _episodes.length || episodes.any((ep) => !ep.hasSameScrapeState(_episodes[ep.id]))) {
      throw ScrapeWorkConflict(original.id);
    }
    final current = await _repository.getVariantsByWork(original.id);
    if (current.length != _variants.length || current.any((v) => !v.hasSameScanIdentity(_variants[v.id]))) {
      throw ScrapeWorkConflict(original.id);
    }
    return current;
  }

  /// 作品、分集与文件归属必须同时生效，失败时保留原待复核候选。
  Future<void> commit(
    Work updated, {
    Future<void> Function(List<MediaVariant> variants)? writeEpisodes,
    bool clearCandidates = true,
  }) async {
    await _repository.runInTransaction(() async {
      final current = await checkFiles();
      await _repository.upsertWork(updated, expected: original);
      if (writeEpisodes != null) await writeEpisodes(current);
      if (clearCandidates) await _repository.clearScrapeCandidates(original.id);
    });
  }
}
