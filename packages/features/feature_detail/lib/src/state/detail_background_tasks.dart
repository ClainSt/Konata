import 'dart:async';
import 'dart:developer' as developer;

import 'package:engine_sources/engine_sources.dart';
import 'package:flutter/foundation.dart';

import '../data/detail_display_preferences.dart';
import '../data/detail_frame_commit.dart';
import '../data/detail_work_actions.dart';
import '../data/main_episode_frame_backfill_service.dart';
import '../data/main_episode_frame_extractor.dart';
import 'detail_supplementary_view_data.dart';

/// 在同一详情页内跟踪当前条目、媒体文件和展示偏好，避免进度刷新重复联网或解码。
final class DetailBackgroundTasks {
  DetailBackgroundTasks(this._warmup, this._actions, this._fill);

  final WorkDetailWarmupService _warmup;
  final DetailWorkActionsService _actions;
  final Future<bool> Function(WorkDetailBundle, bool Function()) _fill;

  Object? _warmupCatalog;
  Object? _scoreTarget;
  Object? _frameCatalog;
  List<Object>? _frameInputs;
  WorkDetailBundle? _pending;
  bool _running = false;

  /// 取消本页面的旧回调，其他页面仍可使用共享的预热服务。
  void cancel() {
    _warmupCatalog = null;
    _scoreTarget = null;
    _resetFrames();
  }

  void _resetFrames() {
    _frameCatalog = null;
    _frameInputs = null;
    _pending = null;
  }

  /// 目录发生变化时才分析文件和分集，单独修改展示选项也能启停相应任务。
  void refresh(
    WorkDetailBundle? current,
    DetailDisplayPreferences prefs, {
    required bool selectingFrames,
  }) {
    if (current == null) {
      cancel();
      return;
    }
    final work = current.work;
    if (!prefs.autoSilentWarmup) {
      _warmupCatalog = null;
    } else if (!identical(_warmupCatalog, current.variants)) {
      _warmupCatalog = current.variants;
      _guard(
        '预热字幕目录',
        () => _warmup.warmupForTargets(
          targets: [
            for (final v in current.variants)
              WarmupVariantTarget(
                sourceId: v.sourceId,
                relativePath: v.relativePath,
                assetKind: v.assetKind,
              ),
          ],
          sourcesById: {
            for (final entry in current.sourcesById.entries)
              entry.key: projectMediaSourceView(entry.value),
          },
          isCancelled: () => !identical(_warmupCatalog, current.variants),
        ),
      );
    }

    final target = (
      work.id,
      work.bangumiId,
      work.tmdbId,
      work.tmdbMediaType,
      work.matchedSeason,
      work.title,
      work.originalTitle,
      work.year,
      work.isManualLocked,
      work.metadataLocked,
      work.posterLocked,
    );
    if (work.bangumiScore != null) {
      _scoreTarget = null;
    } else if (_scoreTarget != target) {
      _scoreTarget = target;
      _guard(
        '补充作品评分',
        () => _actions.ensureWorkBangumiScore(
          work.id,
          isCancelled: () => _scoreTarget != target,
        ),
      );
    }

    if (selectingFrames || !prefs.showEpisodeStillThumbnails) {
      _resetFrames();
      return;
    }
    if (identical(current.variants, _frameCatalog)) return;
    _frameCatalog = current.variants;
    final inputs = <Object>[
      (
        work.id,
        work.tmdbId,
        work.bangumiId,
        work.matchedSeason,
        work.backdropLocked,
        MainEpisodeFrameBackfillService.hasOfficialPoster(work),
        MainEpisodeFrameBackfillService.hasOfficialLandscapeBackdrop(work),
        MainEpisodeFrameBackfillService.isLegacyAutoBackdropPath(
          work.backdropPath,
        ),
      ),
      for (final item in DetailFrameSource.select(
        work,
        current.episodes,
        current.variants,
        current.sourcesById,
      ))
        (
          item.cacheKey,
          // 自己写入的自动剧照不应取消同批剩余剧集。
          MainEpisodeFrameBackfillService.isAutoExtractedEpisodeStillPath(
                item.episode.stillPath,
              )
              ? null
              : item.episode.stillPath,
        ),
    ];
    if (listEquals(_frameInputs, inputs)) return;
    _frameInputs = inputs;
    _pending = current;
    if (!_running) unawaited(_drainFrames());
  }

  // 当前批次退出后只补最新一批，避免换绑时被同一作品的在途互斥挡住。
  Future<void> _drainFrames() async {
    _running = true;
    try {
      while (_pending != null) {
        final bundle = _pending!;
        _pending = null;
        final key = _frameInputs;
        try {
          await _fill(bundle, () => !identical(_frameInputs, key));
        } catch (error, trace) {
          _log('补充分集剧照', error, trace);
        }
      }
    } finally {
      _running = false;
    }
  }

  void _guard(String task, Future<void> Function() run) {
    unawaited(
      Future.sync(run).catchError((Object error, StackTrace trace) {
        _log(task, error, trace);
      }),
    );
  }

  static void _log(String task, Object error, StackTrace trace) {
    developer.log(
      '$task失败（${error.runtimeType}）',
      name: 'konata.detail_background',
      stackTrace: trace,
    );
  }
}
