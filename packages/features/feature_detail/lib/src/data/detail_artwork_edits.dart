import 'dart:developer' as developer;
import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:konata_storage/konata_storage.dart';

/// 选图、裁切与抽帧都可能跨越多次详情刷新。保存时只核对绑定和目标图，
/// 其他图片、评分和作品信息均从事务中的最新版本保留。
abstract final class DetailArtworkEdits {
  // 本机文件不会随备份传到其他设备。只有备用槽空缺时才补上原在线封面。
  static String? _retainedPoster(Work current, String? replacement) {
    if (current.posterFallback?.trim().isNotEmpty == true ||
        ArtworkRefCodec.fromPath(replacement) is! LocalCustomArtworkRef) {
      return null;
    }
    return ArtworkRefCodec.portablePosterPath(current.posterPath);
  }

  /// 磁盘处理结束后再开启写事务。单集作品的抽帧背景和默认剧照必须一起提交。
  static Future<void> commit({
    required LibraryRepository repository,
    required Work expected,
    String? poster,
    String? backdrop,
    String? portrait,
    String? logo,
    bool Function(Episode)? shareWithSingleEpisode,
  }) async {
    final fields = {
      if (poster != null) WorkResetField.poster,
      if (backdrop != null) WorkResetField.backdrop,
      if (portrait != null) WorkResetField.portraitBackdrop,
      if (logo != null) WorkResetField.logo,
    };
    if (fields.isEmpty) return;
    await repository.runInTransaction(() async {
      final latest = await repository.findWorkById(expected.id);
      WorkResetField.verifyArtwork(expected, latest, fields);
      final current = latest!;
      await repository.upsertWork(
        current.copyWith(
          posterPath: poster,
          posterFallback: _retainedPoster(current, poster),
          backdropPath: backdrop,
          portraitBackdropPath: portrait,
          logoPath: logo,
          posterLocked: poster != null || current.posterLocked,
          backdropLocked: backdrop != null || current.backdropLocked,
          portraitBackdropLocked: portrait != null || current.portraitBackdropLocked,
          logoLocked: logo != null || current.logoLocked,
          clearLogoNegative: logo != null,
          isManualLocked: true,
        ),
        expected: current,
      );
      if (shareWithSingleEpisode != null && backdrop != null) {
        final ep = (await repository.getEpisodesByWork(
          current.id,
        )).where((e) => e.category == EpisodeCategory.main).singleOrNull;
        if (ep != null && shareWithSingleEpisode(ep)) {
          await repository.upsertEpisode(ep.copyWith(stillPath: backdrop));
        }
      }
    });
  }

  /// 只清理由本次操作新建、但没有被提交引用的文件。发布后的通知失败不能误删生效图片。
  static Future<String> saveLocal({
    required LibraryRepository repository,
    required PhotosStorage photos,
    required Work expected,
    required WorkResetField field,
    required Future<File> Function() save,
    bool Function(Episode)? shareWithSingleEpisode,
  }) async {
    final folder = switch (field) {
      WorkResetField.poster || WorkResetField.portraitBackdrop => PhotoSubfolder.posters,
      WorkResetField.backdrop => PhotoSubfolder.backdrops,
      WorkResetField.logo => PhotoSubfolder.logos,
      _ => throw ArgumentError.value(field),
    };
    WorkResetField.verifyArtwork(expected, await repository.findWorkById(expected.id), {field});
    final file = await save();
    try {
      await commit(
        repository: repository,
        expected: expected,
        poster: field == WorkResetField.poster ? file.path : null,
        portrait: field == WorkResetField.portraitBackdrop ? file.path : null,
        backdrop: field == WorkResetField.backdrop ? file.path : null,
        logo: field == WorkResetField.logo ? file.path : null,
        shareWithSingleEpisode: shareWithSingleEpisode,
      );
    } catch (_) {
      try {
        final now = await repository.findWorkById(expected.id);
        if (now == null ||
            ![now.posterPath, now.portraitBackdropPath, now.backdropPath, now.logoPath].contains(file.path)) {
          await photos.deleteManagedArtworkFile(workId: expected.id, subfolder: folder, path: file.path);
        }
      } catch (error) {
        developer.log('未能清理未提交的自定义图片', name: 'konata.detail_artwork_edits', error: error);
      }
      rethrow;
    }
    return file.path;
  }
}
