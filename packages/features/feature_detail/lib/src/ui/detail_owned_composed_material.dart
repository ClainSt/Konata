import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:konata_design_system/konata_design_system.dart';

/// 同一绘制时段已经确认的原图、可见裁剪和实际两层渐变。
///
/// 所有矩形均为舞台本地逻辑坐标，惟 `sourceCropPx` 为解码原图 texel。
/// 图片由场景持有；构建材质不克隆，也不在本次绘制之后继续借用。
typedef DetailOwnedComposedMaterialInput = ({
  ui.FragmentProgram program,
  ui.Image artwork,
  Rect sourceCropPx,
  Rect destinationInStage,
  Rect buttonInStage,
  Rect visibleInStage,
  Size stageSize,
  double dpr,
  FilterQuality filterQuality,
  LinearGradient corner,
  LinearGradient drawer,
  TextDirection direction,
});

/// 为横版详情的单枚播放按钮同步制作局部材质。
abstract final class DetailOwnedComposedMaterial {
  /// 由宿主在绘制前加载并缓存，绘制过程中不启动异步加载。
  static const assetKey =
      'packages/feature_detail/shaders/detail_owned_canvas_composition.frag';

  static const _bandDp = 8.0;
  static const _shiftDp = 2.0;
  static const _tapInsetPx = 1.0;

  /// 输入为空、采样范围不可靠或材质未就绪时保留原按钮绘制。
  static KonataPillSurfaceFill? record(DetailOwnedComposedMaterialInput? input) {
    if (input == null) return null;
    try {
      if (!_isAdmissible(input)) return null;
      final picture = _recordPicture(input);
      return KonataPillSurfaceFill.picture(
        picture: picture,
        release: picture.dispose,
      );
    } on StateError {
      return null;
    } on ArgumentError {
      return null;
    } on UnsupportedError {
      return null;
    }
  }

  static bool _isAdmissible(DetailOwnedComposedMaterialInput input) {
    final button = input.buttonInStage;
    final crop = input.sourceCropPx;
    final dst = input.destinationInStage;
    final stage = Offset.zero & input.stageSize;
    final w = input.artwork.width.toDouble();
    final h = input.artwork.height.toDouble();
    final dpr = input.dpr;
    if (!dpr.isFinite ||
        dpr <= 0 ||
        !_validRect(button) ||
        button.width < button.height ||
        button.height < _bandDp * 2 ||
        !_validRect(stage) ||
        !_validRect(input.visibleInStage) ||
        !_validRect(crop) ||
        !_validRect(dst) ||
        w <= 2 ||
        h <= 2 ||
        input.artwork.colorSpace != ui.ColorSpace.sRGB ||
        !_validGradient(input.corner, input.direction) ||
        !_validGradient(input.drawer, input.direction)) {
      return false;
    }
    final texture = Rect.fromLTWH(0, 0, w, h);
    final antiAliasDp = 1 / dpr;
    final coverage = button.inflate(antiAliasDp);
    final sampling = button.inflate(_shiftDp + antiAliasDp);
    if (!_contains(texture, crop) ||
        !_contains(stage, coverage) ||
        !_contains(input.visibleInStage, coverage) ||
        !_contains(dst, sampling)) {
      return false;
    }

    // 先验证整个圆角外接范围（含最坏偏移）；不能把 GPU 拒绝当作正常画面。
    Offset sourceOf(Offset position) => Offset(
      crop.left + (position.dx - dst.left) * crop.width / dst.width,
      crop.top + (position.dy - dst.top) * crop.height / dst.height,
    );
    final source = Rect.fromPoints(
      sourceOf(sampling.topLeft),
      sourceOf(sampling.bottomRight),
    );
    return _contains(crop.deflate(_tapInsetPx), source) &&
        _contains(texture.deflate(0.5), source);
  }

  static bool _validRect(Rect rect) =>
      rect.left.isFinite &&
      rect.top.isFinite &&
      rect.right.isFinite &&
      rect.bottom.isFinite &&
      rect.width.isFinite &&
      rect.height.isFinite &&
      rect.width > 0 &&
      rect.height > 0;

  static bool _contains(Rect outer, Rect inner) =>
      _validRect(outer) &&
      _validRect(inner) &&
      outer.left <= inner.left &&
      outer.top <= inner.top &&
      outer.right >= inner.right &&
      outer.bottom >= inner.bottom;

  static bool _validGradient(LinearGradient gradient, TextDirection direction) {
    final begin = gradient.begin.resolve(direction);
    final end = gradient.end.resolve(direction);
    if (!begin.x.isFinite ||
        !begin.y.isFinite ||
        !end.x.isFinite ||
        !end.y.isFinite ||
        begin == end ||
        gradient.colors.length < 2 ||
        gradient.colors.any(
          (color) =>
              color.colorSpace != ui.ColorSpace.sRGB ||
              !color.a.isFinite ||
              !color.r.isFinite ||
              !color.g.isFinite ||
              !color.b.isFinite,
        ) ||
        gradient.tileMode != TileMode.clamp ||
        gradient.transform != null) {
      return false;
    }
    final stops = gradient.stops;
    if (stops == null) return true;
    if (stops.length != gradient.colors.length) return false;
    var previous = 0.0;
    for (final stop in stops) {
      if (!stop.isFinite || stop < previous || stop > 1) return false;
      previous = stop;
    }
    return true;
  }

  static ui.Picture _recordPicture(DetailOwnedComposedMaterialInput input) {
    final stage = Offset.zero & input.stageSize;
    final button = input.buttonInStage;
    final local = Offset.zero & button.size;
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder, local);
    try {
      canvas.save();
      try {
        canvas.clipRRect(
          RRect.fromRectAndRadius(local, Radius.circular(local.height / 2)),
        );
        canvas.saveLayer(local, Paint());
        try {
          _paintRefraction(canvas, local, input);
          canvas.translate(-button.left, -button.top);
          // 沿原舞台坐标和顺序画各一遍，只在有效光学像素的覆盖率内合成。
          _paintGradient(canvas, stage, button, input.corner, input.direction);
          _paintGradient(canvas, stage, button, input.drawer, input.direction);
        } finally {
          canvas.restore();
        }
      } finally {
        canvas.restore();
      }
      return recorder.endRecording();
    } finally {
      if (recorder.isRecording) recorder.endRecording().dispose();
    }
  }

  static void _paintRefraction(
    Canvas canvas,
    Rect local,
    DetailOwnedComposedMaterialInput input,
  ) {
    final shader = input.program.fragmentShader();
    try {
      final crop = input.sourceCropPx;
      final dst = input.destinationInStage.shift(-input.buttonInStage.topLeft);
      const base = KonataTheme.cinemaObsidian;
      final uniforms = <double>[
        local.width,
        local.height,
        input.artwork.width.toDouble(),
        input.artwork.height.toDouble(),
        crop.left,
        crop.top,
        crop.width,
        crop.height,
        dst.left,
        dst.top,
        dst.width,
        dst.height,
        _bandDp,
        _shiftDp,
        _tapInsetPx,
        base.r,
        base.g,
        base.b,
      ];
      for (var index = 0; index < uniforms.length; index++) {
        shader.setFloat(index, uniforms[index]);
      }
      shader.setImageSampler(
        0,
        input.artwork,
        filterQuality: input.filterQuality,
      );
      canvas.drawRect(local, Paint()..shader = shader);
    } finally {
      shader.dispose();
    }
  }

  static void _paintGradient(
    Canvas canvas,
    Rect stage,
    Rect button,
    LinearGradient gradient,
    TextDirection direction,
  ) {
    final shader = gradient.createShader(stage, textDirection: direction);
    try {
      canvas.drawRect(
        button,
        Paint()
          ..shader = shader
          ..blendMode = BlendMode.srcATop,
      );
    } finally {
      shader.dispose();
    }
  }
}
