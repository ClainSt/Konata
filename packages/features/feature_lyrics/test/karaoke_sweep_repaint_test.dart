import 'package:engine_playback/engine_playback.dart';
import 'package:feature_lyrics/feature_lyrics.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

class _Progress extends ValueNotifier<double> {
  _Progress(super.value);

  bool get listening => hasListeners;
}

/// 即使时钟按当前进度比较相等，通知也只来自实际绑定的对象。
class _EqualProgress extends _Progress {
  _EqualProgress(super.value);

  @override
  bool operator ==(Object other) =>
      other is _EqualProgress && other.value == value;

  @override
  int get hashCode => value.hashCode;
}

const _words = [
  TimedLyricSpan(text: '风', startSeconds: 11, endSeconds: 12),
  TimedLyricSpan(text: '铃', startSeconds: 14, endSeconds: 15),
];

Widget _line(
  _Progress source, {
  List<TimedLyricSpan> words = _words,
  double start = 10,
  double end = 16,
}) => Directionality(
  textDirection: TextDirection.ltr,
  child: MediaQuery(
    data: const MediaQueryData(),
    child: Center(
      child: ImmersiveKaraokeSweepText(
        text: '风铃',
        baseStyle: const TextStyle(fontSize: 24, color: Color(0x55ffffff)),
        litStyle: const TextStyle(fontSize: 24, color: Color(0xffffffff)),
        progress: source,
        windowStartSeconds: start,
        windowEndSeconds: end,
        spans: words,
      ),
    ),
  ),
);

void main() {
  testWidgets('只换进度相等的时钟也迁移监听并同步下一帧', (tester) async {
    final first = _EqualProgress(.5);
    final second = _EqualProgress(.5);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    await tester.pumpWidget(_line(first));
    await tester.pumpWidget(_line(second));
    expect(first.listening, isFalse);
    expect(second.listening, isTrue);
    final paint = tester.renderObject(find.byType(CustomPaint));
    first.value = .8;
    expect(paint.debugNeedsPaint, isFalse);
    second.value = .75;
    expect(paint.debugNeedsPaint, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(second.listening, isFalse);
  });

  testWidgets('同一和声随窗口切换停顿过滤和连续绘制', (tester) async {
    const words = [
      TimedLyricSpan(
        text: '风铃',
        startSeconds: 12,
        endSeconds: 14,
        isHarmony: true,
      ),
    ];
    final source = _Progress(.07);
    addTearDown(source.dispose);
    await tester.pumpWidget(_line(source, words: words));
    final paint = tester.renderObject(find.byType(CustomPaint));
    source.value = .2;
    expect(paint.debugNeedsPaint, isFalse);
    await tester.pumpWidget(_line(source, words: words, start: 12, end: 14));
    source.value = .21;
    expect(paint.debugNeedsPaint, isTrue);
    await tester.pump();
    await tester.pumpWidget(_line(source, words: words));
    source.value = .23;
    expect(paint.debugNeedsPaint, isFalse);
    source.value = .5;
    expect(paint.debugNeedsPaint, isTrue);
    await tester.pump();
    await tester.pumpWidget(const SizedBox.shrink());
    expect(source.listening, isFalse);
  });

  testWidgets('逐字前奏、字间及尾音停顿不重绘，跨段与向后跳转立即重绘', (tester) async {
    final source = _Progress(.02);
    addTearDown(source.dispose);
    await tester.pumpWidget(_line(source));
    final paint = tester.renderObject(find.byType(CustomPaint));
    Future<void> step(double value, bool dirty) async {
      source.value = value;
      expect(paint.debugNeedsPaint, dirty, reason: '进度 $value');
      await tester.pump();
      expect(paint.debugNeedsPaint, isFalse);
    }

    await step(.1, false);
    await step(.2, true);
    await step(.21, true);
    await step(.4, true);
    await step(.6, false);
    await step(.41, false);
    await step(.71, true);
    await step(.9, true);
    await step(.97, false);
    await step(1, true);
    await step(.5, true);
    await step(.23, true);
    await step(0, true);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(source.listening, isFalse);
  });

  testWidgets('更换时钟、窗口和逐字数据后不复用旧停顿范围', (tester) async {
    final first = _Progress(.5);
    final second = _Progress(.45);
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    await tester.pumpWidget(_line(first));
    final paint = tester.renderObject(find.byType(CustomPaint));
    first.value = .55;
    expect(paint.debugNeedsPaint, isFalse);
    await tester.pumpWidget(_line(second, start: 11, end: 12));
    expect(first.listening, isFalse);
    expect(second.listening, isTrue);
    second.value = .5;
    expect(paint.debugNeedsPaint, isTrue);
    await tester.pump();
    await tester.pumpWidget(
      _line(
        second,
        words: const [
          TimedLyricSpan(text: '风', startSeconds: 10, endSeconds: 14),
          TimedLyricSpan(text: '铃', startSeconds: 12, endSeconds: 15),
        ],
      ),
    );
    second.value = .54;
    expect(paint.debugNeedsPaint, isTrue);
    await tester.pump();
    await tester.pumpWidget(_line(second, words: const []));
    second.value = .55;
    expect(paint.debugNeedsPaint, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(second.listening, isFalse);
  });
}
