import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:feature_detail/src/data/artwork_visual_match.dart';
import 'package:flutter_test/flutter_test.dart';

Future<Uint8List> _png({
  bool title = false,
  bool mirror = false,
  bool collage = false,
  bool other = false,
  bool wide = false,
  bool blank = false,
  bool transparent = false,
  int scale = 1,
}) async {
  final recorder = ui.PictureRecorder();
  final width = wide ? 320 : 160;
  final height = wide ? 180 : 240;
  final canvas = ui.Canvas(recorder)..scale(scale * width / 160, scale * height / 240);
  final paint = ui.Paint();
  void rect(double x, double y, double w, double h, int color) =>
      canvas.drawRect(ui.Rect.fromLTWH(x, y, w, h), paint..color = ui.Color(color));

  void scene() {
    rect(0, 0, 160, 240, 0xff1a3552);
    canvas.drawCircle(const ui.Offset(104, 73), 59, paint..color = const ui.Color(0xfff8ab6a));
    for (var i = 0; i < 11; i++) {
      final h = 12.0 + (i * 37 % 64);
      rect(i * 16, 174 - h, 13, h, 0xff5789a0);
    }
    canvas.drawOval(const ui.Rect.fromLTWH(18, 38, 76, 184), paint..color = const ui.Color(0xff982f44));
    canvas.drawCircle(const ui.Offset(65, 71), 27, paint..color = const ui.Color(0xfff6dab3));
    for (var i = 0; i < 5; i++) {
      rect(7 + i * 22, 190.0 + i * 7, 46, 5, 0xff66cdcd);
    }
  }

  void mirroredScene() {
    canvas.save();
    canvas.translate(160, 0);
    canvas.scale(-1, 1);
    scene();
    canvas.restore();
  }

  if (blank) {
    if (!transparent) rect(0, 0, 160, 240, 0xff1a3552);
  } else if (other) {
    rect(0, 0, 160, 240, 0xff1a3552);
    for (var y = 0; y < 10; y++) {
      for (var x = 0; x < 8; x++) {
        rect(x * 20, y * 24, 18, 22, (x + y).isEven ? 0xfff8ab6a : 0xff982f44);
      }
    }
  } else if (mirror) {
    mirroredScene();
  } else {
    scene();
    if (collage) {
      canvas.clipRect(const ui.Rect.fromLTWH(80, 0, 80, 120));
      mirroredScene();
    }
    if (title) {
      // 用笔画模拟跨下方两个象限的标题，避免依赖系统字库。
      for (var i = 0; i < 7; i++) {
        final x = 14.0 + i * 19;
        rect(x, 177, 16, 5, 0xffffffff);
        rect(x + 5, 182, 5, 21, 0xffffffff);
        rect(x, 189, 16, 4, 0xffffffff);
      }
      rect(29, 208, 102, 3, 0xffffebad);
      canvas.drawColor(const ui.Color(0x05000000), ui.BlendMode.srcOver);
    }
  }
  final picture = recorder.endRecording();
  ui.Image? image;
  try {
    image = await picture.toImage(width * scale, height * scale);
    return Uint8List.sublistView((await image.toByteData(format: ui.ImageByteFormat.png))!);
  } finally {
    image?.dispose();
    picture.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const compare = ArtworkVisualMatch.compare;
  const minimum = ArtworkVisualMatch.minimumScore;

  test('单图重选只接受同构图候选，下载失败和镜像图均不覆盖主图', () async {
    final files = {'主图': await _png(title: true), '无字': await _png(), '同色异图': await _png(mirror: true)};
    Future<Uint8List> load(String key) async => files[key]!;
    const find = ArtworkVisualMatch.findVariant;
    expect(await find('主图', ['损坏', '同色异图', '无字'], load), '无字');
    expect(await find('主图', ['损坏', '同色异图'], load), isNull);
    expect(await find('损坏', ['无字'], load), isNull);
  });

  test('同一构图允许分辨率不同和局部标题遮挡，双向比对一致', () async {
    final clean = await _png();
    final labeled = await _png(title: true, scale: 2);
    expect(await compare(clean, clean), closeTo(1, 0.0001));
    final score = await compare(labeled, clean);
    expect(score, inInclusiveRange(minimum, 1));
    expect(await compare(clean, labeled), score);
  });

  test('横图也能识别局部标题，横竖比例不符和同色调的另一幅作品不会误选', () async {
    final clean = await _png(wide: true);
    final score = await compare(clean, await _png(wide: true, title: true));
    expect(score, inInclusiveRange(minimum, 1));
    expect(await compare(clean, await _png()), 0);
    expect(await compare(clean, await _png(other: true, wide: true)), inClosedOpenRange(0, minimum));
  });

  test('同色调相同色块的镜像构图和仅替换四分之一画面的拼贴均不能通过', () async {
    final clean = await _png();
    final mirror = await compare(clean, await _png(mirror: true));
    final collage = await compare(clean, await _png(collage: true));
    expect(mirror, inClosedOpenRange(0, minimum));
    expect(collage, inClosedOpenRange(0, minimum));
  });

  test('纯色、透明、空数据和损坏图片都不能作为匹配证据', () async {
    final clean = await _png();
    final blank = await _png(blank: true);
    expect(await compare(blank, blank), isNull);
    expect(await compare(clean, blank), isNull);
    expect(await compare(await _png(blank: true, transparent: true), clean), isNull);
    expect(await compare(clean, Uint8List(0)), isNull);
    expect(await compare(Uint8List.sublistView(clean, 0, 30), clean), isNull);
  });
}
