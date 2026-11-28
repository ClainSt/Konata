import 'dart:async';
import 'dart:typed_data';

import 'package:feature_player_audio/feature_player_audio.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const _warm = ArtworkAuroraPalette(
  primaryArgb: 0xFFC06030,
  secondaryArgb: 0xFFD08040,
  accentArgb: 0xFFE09050,
  surfaceTintArgb: 0xFF803020,
  quadrantTopLeftArgb: 0xFFC04030,
  quadrantTopRightArgb: 0xFFD05040,
  quadrantBottomLeftArgb: 0xFFA03020,
  quadrantBottomRightArgb: 0xFFB06040,
);
const _cool = ArtworkAuroraPalette(
  primaryArgb: 0xFF3060C0,
  secondaryArgb: 0xFF4080D0,
  accentArgb: 0xFF5090E0,
  surfaceTintArgb: 0xFF203080,
  quadrantTopLeftArgb: 0xFF3040C0,
  quadrantTopRightArgb: 0xFF4050D0,
  quadrantBottomLeftArgb: 0xFF2030A0,
  quadrantBottomRightArgb: 0xFF4060B0,
);

class _PaletteCache extends ArtworkPaletteCache {
  final pending = <String, Completer<ArtworkAuroraPalette>>{};

  @override
  ArtworkAuroraPalette? peek(String cacheKey) => switch (cacheKey) {
    'warm' => _warm,
    'cool' => _cool,
    _ => null,
  };

  @override
  Future<ArtworkAuroraPalette> getOrExtract(
    String cacheKey,
    Uint8List encodedBytes,
  ) =>
      pending.putIfAbsent(cacheKey, Completer<ArtworkAuroraPalette>.new).future;
}

class _Foreground extends StatefulWidget {
  const _Foreground({super.key});

  @override
  State<_Foreground> createState() => _ForegroundState();
}

class _ForegroundState extends State<_Foreground> {
  int builds = 0;

  @override
  Widget build(BuildContext context) {
    builds++;
    return const SizedBox.expand();
  }
}

Widget _stage({
  required String tag,
  required _PaletteCache cache,
  required Widget foreground,
  bool reduce = false,
}) => MediaQuery(
  data: MediaQueryData(size: const Size(800, 600), disableAnimations: reduce),
  child: Directionality(
    textDirection: TextDirection.ltr,
    child: AudioAuroraBackdrop(
      cover: MemoryAudioCover(Uint8List.fromList([1])),
      coverVariantTag: tag,
      paletteCache: cache,
      child: foreground,
    ),
  ),
);

List<Color> _glowColors(WidgetTester tester) {
  final boxes = tester.widgetList<DecoratedBox>(
    find.descendant(
      of: find.byKey(const ValueKey('salt_audio_aurora_backdrop')),
      matching: find.byType(DecoratedBox),
    ),
  );
  return boxes
      .map((box) => box.decoration)
      .whereType<BoxDecoration>()
      .map((decoration) => decoration.gradient)
      .whereType<RadialGradient>()
      .take(5)
      .map((gradient) => gradient.colors.first)
      .toList(growable: false);
}

List<Color> _expected(ArtworkAuroraPalette p) => [
  Color(p.quadrantTopLeftArgb).withValues(alpha: .56),
  Color(p.quadrantTopRightArgb).withValues(alpha: .48),
  Color(p.quadrantBottomLeftArgb).withValues(alpha: .44),
  Color(p.quadrantBottomRightArgb).withValues(alpha: .52),
  Color(p.accentArgb).withValues(alpha: .14),
];

void main() {
  testWidgets('四象限与中心高光从当前颜色连续过渡，快速反向不跳色', (tester) async {
    final cache = _PaletteCache();
    final key = GlobalKey<_ForegroundState>();
    final foreground = _Foreground(key: key);
    await tester.pumpWidget(
      _stage(tag: 'warm', cache: cache, foreground: foreground),
    );
    await tester.pumpAndSettle();
    final state = key.currentState!;
    final builds = state.builds;
    expect(_glowColors(tester), _expected(_warm));
    await tester.pumpWidget(
      _stage(tag: 'cool', cache: cache, foreground: foreground),
    );
    expect(_glowColors(tester), _expected(_warm), reason: '切换首帧不应跳到目标色');
    await tester.pump(const Duration(milliseconds: 130));
    final intermediate = _glowColors(tester);
    expect(intermediate, hasLength(5));
    for (var i = 0; i < 5; i++) {
      expect(intermediate[i], isNot(_expected(_warm)[i]));
      expect(intermediate[i], isNot(_expected(_cool)[i]));
    }
    await tester.pumpWidget(
      _stage(tag: 'warm', cache: cache, foreground: foreground),
    );
    expect(_glowColors(tester), intermediate, reason: '反向从当前显示颜色开始');
    await tester.pumpAndSettle();
    expect(_glowColors(tester), _expected(_warm));
    expect(key.currentState, same(state));
    expect(state.builds, builds, reason: '色板过渡不应逐帧重建前景');
    expect(tester.binding.transientCallbackCount, 0);
    expect(tester.takeException(), isNull);
  });

  testWidgets('系统减弱动态效果立即结束在目标色，且静态切换不残留动画', (tester) async {
    final cache = _PaletteCache();
    final key = GlobalKey<_ForegroundState>();
    final foreground = _Foreground(key: key);
    await tester.pumpWidget(
      _stage(tag: 'warm', cache: cache, foreground: foreground),
    );
    await tester.pumpAndSettle();
    final state = key.currentState;
    await tester.pumpWidget(
      _stage(tag: 'cool', cache: cache, foreground: foreground),
    );
    await tester.pump(const Duration(milliseconds: 80));
    expect(_glowColors(tester), isNot(_expected(_cool)));
    await tester.pumpWidget(
      _stage(tag: 'cool', cache: cache, foreground: foreground, reduce: true),
    );
    expect(_glowColors(tester), _expected(_cool));
    await tester.pumpWidget(
      _stage(tag: 'warm', cache: cache, foreground: foreground, reduce: true),
    );
    expect(_glowColors(tester), _expected(_warm));
    await tester.pump();
    expect(tester.binding.transientCallbackCount, 0);
    expect(key.currentState, same(state));
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧封面异步取色结果不能覆盖当前封面', (tester) async {
    final cache = _PaletteCache();
    const foreground = SizedBox.expand();
    await tester.pumpWidget(
      _stage(
        tag: 'pending',
        cache: cache,
        foreground: foreground,
        reduce: true,
      ),
    );
    expect(cache.pending.containsKey('pending'), isTrue);
    await tester.pumpWidget(
      _stage(tag: 'cool', cache: cache, foreground: foreground, reduce: true),
    );
    expect(_glowColors(tester), _expected(_cool));
    cache.pending['pending']!.complete(_warm);
    await tester.pumpAndSettle();
    expect(_glowColors(tester), _expected(_cool));
    expect(tester.takeException(), isNull);
  });
}
