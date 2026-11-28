import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:engine_playback/engine_playback.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

/// 使用独立 FFmpeg 参考帧和真实解码参数验证色彩、比例及旋转。
Future<Map<String, Object?>> auditVideoColorReferences({
  required String fixture,
  required KonataBootstrapContext bootstrap,
  required AppNavigator navigator,
  required ActiveVideoSessionManager manager,
  required SourceId sourceId,
  required Future<void> Function(bool Function(), String) until,
  required Future<void> Function(Finder) tapControl,
}) async {
  final directory = Directory('$fixture/color-audit');
  if (!directory.existsSync()) {
    return {'video_color_reference': 'not_run_missing_fixture'};
  }
  final db = bootstrap.databases.library;
  final evidence = <String, Object?>{};
  final geometryEvidence = <String, Object?>{};
  for (final (name, extension, range, high10) in [
    ('bt709-limited', 'mkv', 'limited', false),
    ('bt709-full', 'mkv', 'full', false),
    ('bt709-hi10p', 'mkv', 'limited', true),
    ('geometry-sar', 'mkv', null, false),
    ('geometry-rotate', 'mp4', null, false),
    ('hdr-hlg-vui', 'mkv', null, false),
  ]) {
    final file = File('${directory.path}/$name.$extension');
    final reference = File('${directory.path}/$name.png');
    expect(file.existsSync(), isTrue);
    if (range != null) expect(reference.existsSync(), isTrue);
    final workId = WorkId.trusted('audit-color-$name');
    final episodeId = EpisodeId.trusted('audit-color-episode-$name');
    final variantId = VariantId.trusted('audit-color-variant-$name');
    db.works.upsert(
      WorkRecord(
        id: workId,
        title: name,
        tmdbMediaType: TmdbMediaType.tv,
        scrapeStatus: ScrapeStatus.matched,
        updatedAtMs: 1,
      ),
    );
    db.episodes.upsert(
      EpisodeRecord(
        id: episodeId,
        workId: workId,
        seasonNumber: 1,
        episodeNumber: 1,
        category: EpisodeCategory.main,
        title: name,
        updatedAtMs: 1,
      ),
    );
    db.mediaVariants.upsert(
      MediaVariantRecord(
        id: variantId,
        workId: workId,
        episodeId: episodeId,
        sourceId: sourceId,
        relativePath: 'color-audit/$name.$extension',
        fileName: '$name.$extension',
        fileSize: file.lengthSync(),
        assetKind: AssetKind.video,
        updatedAtMs: 1,
      ),
    );
    unawaited(
      navigator.openVideoPlayer(
        workId: workId,
        episodeId: episodeId,
        variantId: variantId,
      ),
    );
    await until(
      () => manager.controller?.state.hasFirstFrame == true,
      '$name 首帧未就绪',
    );
    final video = manager.controller!;
    final client = bootstrap.playbackEngine.activeNativeClient!;
    await video.setPlaying(false);
    if (range == null) {
      final result = await _auditGeometryAndHlg(name, client, video, until);
      geometryEvidence[name] = result;
      debugPrint('VIDEO_GEOMETRY_HDR $name: $result');
      await tapControl(find.byKey(const ValueKey('video_back_button')));
      await until(() => !manager.hasActiveSession, '$name 会话未关闭');
      expect(client.isDisposed, isTrue);
      continue;
    }
    final matrix = client.getPropertyString('video-params/colormatrix');
    final levels = client.getPropertyString('video-params/colorlevels');
    final primaries = client.getPropertyString('video-params/primaries');
    final pixelFormat = client.getPropertyString('video-params/pixelformat');
    final hwdec = client.getPropertyString('hwdec-current');
    expect(matrix, contains('709'));
    expect(primaries, contains('709'));
    expect(levels, range);
    if (high10) {
      expect(pixelFormat, contains('10'));
      expect(hwdec, anyOf(isNull, '', 'no', 'none'));
    }
    final screenshot = await video.captureScreenshot(
      mode: ScreenshotCaptureMode.pureVideo,
    );
    expect(screenshot?.file, isNotNull, reason: '$name 原画截图失败');
    final difference = await _compareReference(reference, screenshot!.file!);
    final result = {
      'matrix': matrix,
      'range': levels,
      'primaries': primaries,
      'decoded_format': pixelFormat,
      'hwdec': hwdec,
      ...difference,
    };
    debugPrint('VIDEO_COLOR_REFERENCE $name: $result');
    expect(difference['mean_absolute_error'], lessThanOrEqualTo(3.0));
    expect(difference['p95_absolute_error'], lessThanOrEqualTo(6));
    evidence[name] = result;
    await tapControl(find.byKey(const ValueKey('video_back_button')));
    await until(() => !manager.hasActiveSession, '$name 会话未关闭');
    expect(client.isDisposed, isTrue);
  }
  return {
    'video_color_reference': evidence,
    'video_geometry_hlg': geometryEvidence,
  };
}

/// 核对非方形像素、容器旋转和分数帧率；HLG 只验证真实数字链。
Future<Map<String, Object?>> _auditGeometryAndHlg(
  String name,
  LibMpvClient client,
  VideoPlaybackController video,
  Future<void> Function(bool Function(), String) until,
) async {
  await until(
    () =>
        client.getPropertyInt64('video-params/w') != null &&
        client.getPropertyDouble('container-fps') != null,
    '$name 解码参数尚未就绪',
  );
  final width = client.getPropertyInt64('video-params/w');
  final height = client.getPropertyInt64('video-params/h');
  final dw = client.getPropertyInt64('video-params/dw');
  final dh = client.getPropertyInt64('video-params/dh');
  final par = client.getPropertyDouble('video-params/par');
  final rotate = client.getPropertyInt64('video-params/rotate');
  final fps = client.getPropertyDouble('container-fps');
  final gamma = client.getPropertyString('video-params/gamma');
  final primaries = client.getPropertyString('video-params/primaries');
  final hwFormat = client.getPropertyString('video-params/hw-pixelformat');
  final pixelFormat = client.getPropertyString('video-params/pixelformat');
  final geometry = <String, Object?>{
    'width': width,
    'height': height,
    'display_width': dw,
    'display_height': dh,
    'pixel_aspect': par,
    'rotate': rotate,
    'container_fps': fps,
    'gamma': gamma,
    'primaries': primaries,
    'decoded_format': pixelFormat,
    'hw_format': hwFormat,
  };
  debugPrint('VIDEO_GEOMETRY_INPUT $name: $geometry');
  switch (name) {
    case 'geometry-sar':
      expect((width, height), (480, 360));
      expect((dw, dh), (640, 360));
      expect(par, closeTo(4 / 3, 0.01));
      expect(rotate, 0);
      expect(fps, closeTo(24000 / 1001, 0.002));
    case 'geometry-rotate':
      expect((width, height), (640, 360));
      expect(par, closeTo(1, 0.01));
      // FFmpeg 的逆时针 90° 显示矩阵等于 mpv 顺时针 270°。
      expect(rotate, 270);
      expect(fps, closeTo(30000 / 1001, 0.002));
    case 'hdr-hlg-vui':
      expect((width, height), (640, 360));
      expect(gamma, anyOf(contains('hlg'), contains('arib')));
      expect(primaries, contains('2020'));
      expect(hwFormat ?? pixelFormat, contains('10'));
      expect(fps, closeTo(24, 0.002));
      await until(
        () =>
            video.state.renderBackend == 'd3d11_fp16' ||
            video.state.renderBackend == 'dcomp_fp16',
        'HLG 源未取得真实 FP16 渲染后端',
      );
  }
  final screenshot = await video.captureScreenshot(
    mode: ScreenshotCaptureMode.pureVideo,
  );
  expect(screenshot?.file, isNotNull, reason: '$name 未取得原画');
  final (shotWidth, shotHeight, _) = await _readRgba(screenshot!.file!);
  geometry['screenshot_size'] = [shotWidth, shotHeight];
  geometry['render_backend'] = video.state.renderBackend;
  // 原画截图尺寸与最终窗口物理呈现分开记录，不用截图推断显示器色准。
  return geometry;
}

Future<(int, int, Uint8List)> _readRgba(File file) async {
  final codec = await ui.instantiateImageCodec(await file.readAsBytes());
  try {
    final image = (await codec.getNextFrame()).image;
    try {
      final bytes = (await image.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      return (
        image.width,
        image.height,
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
      );
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

Future<Map<String, num>> _compareReference(File reference, File actual) async {
  final (width, height, expected) = await _readRgba(reference);
  final (actualWidth, actualHeight, observed) = await _readRgba(actual);
  expect((actualWidth, actualHeight), (width, height));
  final errors = <int>[];
  var samples = 0;
  // 色条边缘的色度插值依实现而异；只比较参考帧中的均匀色块内部。
  for (var y = 4; y < height - 4; y += 4) {
    for (var x = 4; x < width - 4; x += 4) {
      final offset = (y * width + x) * 4;
      final neighbors = [-12, 12, -width * 12, width * 12];
      if (neighbors.any(
        (delta) => [0, 1, 2].any(
          (c) =>
              (expected[offset + c] - expected[offset + delta + c]).abs() > 2,
        ),
      )) {
        continue;
      }
      samples++;
      for (var c = 0; c < 3; c++) {
        errors.add((expected[offset + c] - observed[offset + c]).abs());
      }
    }
  }
  expect(samples, greaterThan(1000));
  errors.sort();
  return {
    'sample_pixels': samples,
    'mean_absolute_error': errors.reduce((a, b) => a + b) / errors.length,
    'p95_absolute_error': errors[((errors.length - 1) * 0.95).floor()],
    'max_absolute_error': errors.last,
  };
}
