import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_contracts/konata_contracts.dart'
    show EpisodeTitleFormatter, MediaSourceLocation;
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import 'detail_artwork_edits.dart';
import 'detail_frame_commit.dart';
import 'main_episode_frame_extractor.dart';

/// 正片视频抽帧补图编排服务（零 Riverpod，严格仅对 `EpisodeCategory.main` 正片抽帧，绝不碰特典）。
final class MainEpisodeFrameBackfillService {
  /// 创建正片抽帧编排服务。
  MainEpisodeFrameBackfillService({
    required this._repository,
    required this._photosStorage,
    required this._extractor,
    this.onWorkUpdated,
  });

  final LibraryRepository _repository;
  final PhotosStorage _photosStorage;
  final MainEpisodeFrameExtractor _extractor;

  /// 当作品或分集剧照落盘更新时触发的轻量通知回调。
  final void Function(String workId)? onWorkUpdated;

  final Set<String> _inFlightWorkIds = <String>{};

  static const int _maxRemoteAutoEpisodes = 5;
  static const int _maxLocalAutoEpisodes = 8;

  /// 是否属于旧版自动随机背景图缓存。
  static bool isLegacyAutoBackdropPath(String? path) =>
      VideoFrameSamplePlan.isLegacyAutoBackdropPath(path);

  /// 是否属于旧版低清自动抽帧单集剧照。
  static bool isLegacyAutoEpisodeStillPath(String? path) =>
      VideoFrameSamplePlan.isLegacyAutoEpisodeStillPath(path);

  /// 是否属于任意版本的本地自动视频抽帧剧照（含 `video_still_*.png` 与 `thumbnails/` 落盘缓存）。
  static bool isAutoExtractedEpisodeStillPath(String? path) {
    if (VideoFrameSamplePlan.isAutoExtractedStillPath(path)) return true;
    final norm = (path ?? '').trim().replaceAll('\\', '/').toLowerCase();
    return norm.contains('/thumbnails/');
  }

  /// 判断 TMDB 已匹配剧集是否存在尚待从 TMDB 官方季接口补拉的正片剧照或占位集名。
  static bool needsTmdbEpisodeStillBackfill({
    required Work work,
    required List<Episode> episodes,
  }) {
    if (work.tmdbId == null ||
        work.tmdbId! <= 0 ||
        work.tmdbMediaType != TmdbMediaType.tv ||
        work.matchedSeason == 0) {
      return false;
    }
    for (final ep in episodes) {
      if (ep.category != EpisodeCategory.main) continue;
      if (ep.episodeNumber == null || ep.episodeNumber! <= 0) continue;
      final targetSeason = ep.seasonNumber > 0
          ? ep.seasonNumber
          : (work.matchedSeason != null && work.matchedSeason! > 0
                ? work.matchedSeason!
                : 0);
      if (targetSeason <= 0) continue;
      final still = ep.stillPath?.trim() ?? '';
      if (still.isEmpty || isAutoExtractedEpisodeStillPath(still)) {
        return true;
      }
      if (EpisodeTitleFormatter.isGenericEpisodePlaceholder(ep.title ?? '')) {
        return true;
      }
    }
    return false;
  }

  /// 判断作品是否存在可用官方竖版封面。
  static bool hasOfficialPoster(Work work) {
    return (work.posterPath?.trim().isNotEmpty ?? false) ||
        (work.bangumiPosterPath?.trim().isNotEmpty ?? false);
  }

  /// 判断作品是否已拥有有效的非自动横版背景图。
  static bool hasOfficialLandscapeBackdrop(Work work) {
    final bg = work.backdropPath?.trim() ?? '';
    return bg.isNotEmpty &&
        !isLegacyAutoBackdropPath(bg) &&
        (work.backdropLocked ||
            !p.basename(bg).startsWith('video_frame_auto_v2_src_'));
  }

  /// 判断单集正片是否需要自动补抽剧照（绝不对 `EpisodeCategory.extra` 特典返回真）。
  static bool needsAutoMainEpisodeStill(Episode ep) {
    if (ep.category != EpisodeCategory.main) return false;
    final still = ep.stillPath?.trim() ?? '';
    return still.isEmpty || isLegacyAutoEpisodeStillPath(still);
  }

  /// 判断整部作品在详情页是否需要对正片执行自动抽帧补图（仅针对 `EpisodeCategory.main`）。
  static bool shouldBackfillMainEpisodeFrames({
    required Work work,
    required List<Episode> episodes,
    List<MediaVariant> variants = const [],
    Map<String, MediaSource> sourcesById = const {},
  }) {
    final hasPoster = hasOfficialPoster(work);
    final needLegacyBgCleanup =
        hasPoster &&
        !work.backdropLocked &&
        isLegacyAutoBackdropPath(work.backdropPath);
    if (needLegacyBgCleanup) return true;

    final mainEpisodes = episodes
        .where((e) => e.category == EpisodeCategory.main)
        .toList(growable: false);
    if (mainEpisodes.isEmpty) return false;

    final needZeroPosterBackdrop =
        !hasPoster &&
        !work.backdropLocked &&
        (work.backdropPath == null || work.backdropPath!.trim().isEmpty);
    if (needZeroPosterBackdrop) return true;

    // 旧记录仍可能引用已在设置页清理的可再生图片，进入详情后先进行本地检查。
    if (variants.isNotEmpty &&
        sourcesById.isNotEmpty &&
        ((!hasPoster &&
                !work.backdropLocked &&
                p
                    .basename(work.backdropPath ?? '')
                    .startsWith('video_frame_auto_v2_src_')) ||
            mainEpisodes.any(
              (ep) =>
                  VideoFrameSamplePlan.isAutoExtractedStillPath(ep.stillPath),
            ))) {
      return true;
    }
    if (mainEpisodes.length == 1 && hasOfficialLandscapeBackdrop(work)) {
      return false;
    }
    return mainEpisodes.any(needsAutoMainEpisodeStill);
  }

  /// 为缺少正片剧照的作品自动执行正片流式抽帧补图（严格限定 `EpisodeCategory.main`，绝不抽特典）。
  Future<bool> backfillMissingMainVisuals({
    required Work work,
    required List<Episode> episodes,
    required List<MediaVariant> variants,
    required Map<String, MediaSource> sourcesById,
    bool Function()? isCancelled,
  }) async {
    if (!_inFlightWorkIds.add(work.id)) return false;
    bool cancelled() => isCancelled?.call() ?? false;

    try {
      if (cancelled()) return false;
      final hasPoster = hasOfficialPoster(work);
      var anyChanged = false;

      if (hasPoster &&
          !work.backdropLocked &&
          isLegacyAutoBackdropPath(work.backdropPath)) {
        final latestWork = await _repository.findWorkById(work.id);
        if (latestWork != null &&
            !cancelled() &&
            hasOfficialPoster(latestWork) &&
            !latestWork.backdropLocked &&
            isLegacyAutoBackdropPath(latestWork.backdropPath)) {
          WorkResetField.verifyArtwork(work, latestWork, {
            WorkResetField.backdrop,
          });
          await _repository.upsertWork(
            latestWork.copyWith(clearBackdropPath: true),
            expected: latestWork,
          );
          anyChanged = true;
          onWorkUpdated?.call(work.id);
          try {
            await _photosStorage.deleteManagedArtworkFile(
              workId: work.id,
              subfolder: PhotoSubfolder.backdrops,
              path: latestWork.backdropPath!,
            );
          } catch (error) {
            developer.log(
              '清理旧版抽帧背景缓存失败已忽略',
              name: 'konata.main_episode_frame_backfill',
              error: error,
            );
          }
        }
      }

      final mainCount = episodes
          .where(
            (ep) => ep.workId == work.id && ep.category == EpisodeCategory.main,
          )
          .length;
      final inputs = DetailFrameSource.select(
        work,
        episodes,
        variants,
        sourcesById,
      );
      if (inputs.isEmpty || cancelled()) return anyChanged;
      final canSetBackdrop = !hasPoster && !work.backdropLocked;
      final bgName = p.basename(work.backdropPath ?? '');
      final autoBackdrop = bgName.startsWith('video_frame_auto_v2_src_');
      final backdropDir = canSetBackdrop && (bgName.isEmpty || autoBackdrop)
          ? await _photosStorage.resolveSubfolderDirectory(
              work.id,
              PhotoSubfolder.backdrops,
              title: work.title,
            )
          : null;
      final needBackdrop =
          backdropDir != null &&
          (bgName.isEmpty ||
              DetailFrameSource.staleBackdrop(work, inputs) ||
              !isReadableVideoFrame(File(p.join(backdropDir.path, bgName))));
      final skipStill =
          mainCount == 1 && hasOfficialLandscapeBackdrop(work) && !needBackdrop;
      if (skipStill && !needBackdrop) return anyChanged;
      final thumbDir = await _photosStorage.resolveSubfolderDirectory(
        work.id,
        PhotoSubfolder.thumbnails,
        title: work.title,
      );
      final names = <String>{
        for (final item in inputs)
          if (!item.needsStill &&
              VideoFrameSamplePlan.isAutoExtractedStillPath(
                item.episode.stillPath,
              ))
            p.basename(item.episode.stillPath!),
      };
      final missing = names.isEmpty
          ? const <String>{}
          : await missingVideoStills(thumbDir.path, names);
      bool needsStill(DetailFrameSource item) =>
          item.needsStill ||
          (missing.isNotEmpty &&
              missing.contains(p.basename(item.episode.stillPath ?? '')));
      if (cancelled()) return anyChanged;

      final pending = <String, DetailFrameSource>{};
      final cached = <DetailPreparedFrame>[];
      var backdropSaved = false;
      var remoteCount = 0;

      Future<void> publish(List<DetailPreparedFrame> frames) async {
        final result = await commitDetailFrames(
          repository: _repository,
          work: work,
          frames: frames,
          cancelled: cancelled,
        );
        if (!result.backdrop && result.stills.isEmpty) return;
        anyChanged = true;
        backdropSaved = backdropSaved || result.backdrop;
        onWorkUpdated?.call(work.id);
        for (final (oldPath, newPath) in result.stills) {
          await _deleteLegacyStillIfNeeded(work.id, oldPath, newPath);
        }
      }

      final targets = <DetailFrameSource>[];
      for (final item in inputs) {
        if (!needsStill(item)) continue;
        final source = item.source;
        if (!MediaSourceLocation.usesDirectPath(source.kind, source.location)) {
          if (remoteCount >= _maxRemoteAutoEpisodes) continue;
          remoteCount++;
        }
        targets.add(item);
        if (targets.length == _maxLocalAutoEpisodes) break;
      }
      if (needBackdrop && targets.isEmpty) targets.add(inputs.first);
      if (targets.isEmpty) return anyChanged;
      String? cachedPath(
        Directory? dir,
        DetailFrameSource item, {
        required bool backdrop,
      }) {
        if (dir == null) return null;
        final file = File(
          p.join(
            dir.path,
            PhotosStorage.videoFrameName(item.cacheKey, backdrop: backdrop),
          ),
        );
        return isReadableVideoFrame(file) ? file.path : null;
      }

      var cachedBackdrop = false;
      for (final item in targets) {
        if (cancelled()) return anyChanged;
        final still = needsStill(item)
            ? cachedPath(thumbDir, item, backdrop: false)
            : null;
        final bg = !needBackdrop || cachedBackdrop
            ? null
            : cachedPath(backdropDir, item, backdrop: true);
        if (still != null || bg != null) {
          cached.add((input: item, still: still, backdrop: bg));
        }
        cachedBackdrop = cachedBackdrop || bg != null;
        if (needsStill(item) && still == null) pending[item.episode.id] = item;
      }
      if (cached.isNotEmpty) await publish(cached);
      if (needBackdrop && !backdropSaved && pending.isEmpty) {
        pending[targets.first.episode.id] = targets.first;
      }

      if (pending.isNotEmpty && !cancelled()) {
        final highResolution = needBackdrop && !backdropSaved;
        await _extractor.extractBestMainFramesBatch(
          tasks: [
            for (final item in pending.values)
              MainEpisodeFrameTask(
                key: item.episode.id,
                variant: item.variant,
                source: item.source,
              ),
          ],
          sampleCount: 5,
          targetWidth: highResolution
              ? MainEpisodeFrameExtractor.defaultBackdropWidth
              : MainEpisodeFrameExtractor.defaultStillWidth,
          targetHeight: highResolution
              ? MainEpisodeFrameExtractor.defaultBackdropHeight
              : MainEpisodeFrameExtractor.defaultStillHeight,
          isCancelled: isCancelled,
          onExtracted: (id, bytes) async {
            final item = pending[id];
            if (item == null || bytes.isEmpty || cancelled()) return;
            Future<String> writeFrame(bool backdrop) async =>
                (await _photosStorage.saveVideoFrame(
                  workId: work.id,
                  cacheKey: item.cacheKey,
                  bytes: bytes,
                  backdrop: backdrop,
                  title: work.title,
                )).path;
            final bg = needBackdrop && !backdropSaved
                ? await writeFrame(true)
                : null;
            if (cancelled()) return;
            final still =
                needsStill(item) &&
                    !cached.any((f) => f.input == item && f.still != null)
                ? await writeFrame(false)
                : null;
            await publish([(input: item, still: still, backdrop: bg)]);
          },
        );
      }
      return anyChanged;
    } catch (error) {
      developer.log(
        '正片自动抽帧补图失败，保持清晰海报兜底',
        name: 'konata.main_episode_frame_backfill',
        error: error,
      );
      return false;
    } finally {
      _inFlightWorkIds.remove(work.id);
    }
  }

  Future<void> _deleteLegacyStillIfNeeded(
    String workId,
    String? oldStill,
    String newStill,
  ) async {
    if (oldStill == null ||
        oldStill == newStill ||
        !isLegacyAutoEpisodeStillPath(oldStill)) {
      return;
    }
    try {
      await _photosStorage.deleteManagedArtworkFile(
        workId: workId,
        subfolder: PhotoSubfolder.thumbnails,
        path: oldStill,
      );
    } catch (error) {
      developer.log(
        '清理旧版抽帧剧照缓存失败已忽略',
        name: 'konata.main_episode_frame_backfill',
        error: error,
      );
    }
  }

  /// 为「编辑背景图」弹窗从作品首个正片视频抽取多张候选画面（严格排除特典视频）。
  Future<List<VideoFrameSample>> extractBackdropCandidatesForWork(
    String workId, {
    int sampleCount = 8,
    double phaseOffset = 0.0,
    bool Function()? isCancelled,
  }) async {
    final episodes = await _repository.getEpisodesByWork(workId);
    final mainEpisodeIds = <String>{
      for (final e in episodes)
        if (e.category == EpisodeCategory.main) e.id,
    };
    if (mainEpisodeIds.isEmpty) return const <VideoFrameSample>[];

    final variants = await _repository.getVariantsByWork(workId);
    final mainVideos = variants
        .where(
          (v) =>
              v.assetKind == AssetKind.video &&
              v.episodeId != null &&
              mainEpisodeIds.contains(v.episodeId),
        )
        .toList();
    if (mainVideos.isEmpty) return const <VideoFrameSample>[];

    final epOrder = <String, int>{};
    for (var i = 0; i < episodes.length; i++) {
      epOrder[episodes[i].id] = i;
    }
    mainVideos.sort((a, b) {
      final oa = epOrder[a.episodeId] ?? 999999;
      final ob = epOrder[b.episodeId] ?? 999999;
      if (oa != ob) return oa.compareTo(ob);
      return b.fileSize.compareTo(a.fileSize);
    });
    final chosenVariant = mainVideos.first;
    final source = await _repository.findSourceById(chosenVariant.sourceId);

    return _extractor.extractCandidateFrames(
      variant: chosenVariant,
      source: source,
      sampleCount: sampleCount,
      phaseOffset: phaseOffset,
      isCancelled: isCancelled,
    );
  }

  /// 将用户在弹窗中选中的正片抽帧落盘至 `backdrops/` 并持久化为锁定背景图。
  Future<String> applyExtractedBackdropFrame({
    required Work work,
    required Uint8List pngBytes,
  }) async {
    if (pngBytes.isEmpty) {
      throw StateError('选中的抽帧画面为空');
    }
    final savedPath = await DetailArtworkEdits.saveLocal(
      repository: _repository,
      photos: _photosStorage,
      expected: work,
      field: WorkResetField.backdrop,
      shareWithSingleEpisode: needsAutoMainEpisodeStill,
      save: () => _photosStorage.saveCustomArtwork(
        workId: work.id,
        subfolder: PhotoSubfolder.backdrops,
        bytes: pngBytes,
        extension: '.png',
        title: work.title,
      ),
    );
    onWorkUpdated?.call(work.id);
    return savedPath;
  }
}
