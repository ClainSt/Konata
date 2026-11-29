import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';

import 'support/detail_test_fixtures.dart';

const _work = Work(id: 'motion-audit', title: '统一动效验收');
const _bundle = WorkDetailBundle(
  work: _work,
  episodes: [
    Episode(
      id: 'ep-motion',
      workId: 'motion-audit',
      seasonNumber: 1,
      episodeNumber: 1,
      category: EpisodeCategory.main,
      title: '第一话',
    ),
  ],
  variants: [],
  sourcesById: {},
  latestPlayback: null,
);

Widget _motionStage({required bool reduced, required bool compact}) =>
    wrapDetailTestApp(
      child: Builder(
        builder: (context) {
          return MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
            child: _MotionStage(compact: compact),
          );
        },
      ),
    );

class _MotionStage extends StatefulWidget {
  const _MotionStage({required this.compact});
  final bool compact;

  @override
  State<_MotionStage> createState() => _MotionStageState();
}

class _MotionStageState extends State<_MotionStage> {
  bool _expanded = false;
  final _imageLoader = createStubImageLoader();

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
    child: Column(
      children: [
        SizedBox(
          width: double.infinity,
          height: 100,
          child: DetailWideBackdropStage(
            workId: _work.id,
            bgPath: '',
            hasBackdrop: false,
            imageLoader: _imageLoader,
            isDrawerExpanded: _expanded,
          ),
        ),
        DetailBottomDrawer(
          bundle: _bundle,
          imageLoader: _imageLoader,
          displayPreferences: const DetailDisplayPreferences(),
          expanded: _expanded,
          onExpandedChanged: (value) => setState(() => _expanded = value),
          compact: widget.compact,
          onTapEpisode: (_) {},
          onTapCdVariant: (_) {},
          onInspectEpisodeInfo: (_) {},
          onOpenFullList: (_) {},
        ),
        SizedBox(
          width: 270,
          child: InlineExpandableSynopsis(
            text: List.filled(12, '使用同一合成简介核验展开、收起与字体布局。').join(),
            collapsedMaxLines: 2,
          ),
        ),
        const DetailRescrapeProgressPill(
          state: WorkRescrapeSucceeded(
            workId: WorkId.trusted('motion-audit'),
            message: '已完成抓取',
          ),
        ),
      ],
    ),
  );
}

void main() {
  for (final reduced in [false, true]) {
    testWidgets('正片和CD悬停遵循动效设置：$reduced', (tester) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      var taps = 0;
      await tester.pumpWidget(
        wrapDetailTestApp(
          child: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
              child: Center(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    EpisodeDrawerCard(
                      episode: _bundle.episodes.single,
                      variants: const [],
                      imageLoader: createStubImageLoader(),
                      onTap: () => taps++,
                    ),
                    CdDrawerCard(
                      variant: const MediaVariant(
                        id: 'cd-motion',
                        workId: 'motion-audit',
                        sourceId: 'src-motion',
                        relativePath: 'CD/Track.flac',
                        fileName: 'Track.flac',
                        fileSize: 100,
                        assetKind: AssetKind.cdAlbum,
                      ),
                      showSeriesSharedBadge: false,
                      onTap: () => taps++,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(1, 1));
      addTearDown(mouse.removePointer);
      for (final card in [
        find.byType(EpisodeDrawerCard),
        find.byType(CdDrawerCard),
      ]) {
        final animation = find
            .descendant(of: card, matching: find.byType(AnimatedContainer))
            .first;
        final size = tester.getSize(card);
        BoxDecoration decoration() =>
            tester
                    .widget<DecoratedBox>(
                      find
                          .descendant(
                            of: animation,
                            matching: find.byType(DecoratedBox),
                          )
                          .first,
                    )
                    .decoration
                as BoxDecoration;
        final original = decoration();
        await mouse.moveTo(tester.getCenter(card));
        await tester.pump();
        final hovered = tester.widget<AnimatedContainer>(animation);
        expect(
          hovered.duration,
          reduced ? Duration.zero : KonataTheme.motionFast,
        );
        expect(hovered.decoration, isNot(original));
        if (reduced) {
          expect(decoration(), hovered.decoration);
          expect(tester.binding.transientCallbackCount, 0);
        } else {
          await tester.pump(const Duration(milliseconds: 40));
          expect(decoration(), isNot(original));
          expect(decoration(), isNot(hovered.decoration));
        }
        await tester.pumpAndSettle();
        expect(decoration(), hovered.decoration);
        expect(tester.getSize(card), size);
        await tester.tap(card);
        await mouse.moveTo(const Offset(1, 1));
        await tester.pumpAndSettle();
        expect(decoration(), original);
        expect(tester.getSize(card), size);
        expect(tester.binding.transientCallbackCount, 0);
      }
      expect(taps, 2);
      expect(tester.takeException(), isNull);
    });
  }

  for (final viewport in [
    const Size(390, 844),
    const Size(768, 1024),
    const Size(1280, 800),
  ]) {
    testWidgets('减少动态效果时详情舞台即时稳定 $viewport', (tester) async {
      tester.view.physicalSize = viewport;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        _motionStage(reduced: true, compact: viewport.width < 600),
      );
      await tester.pumpAndSettle();
      final stage = find.byType(_MotionStage);
      final sizes = find.descendant(
        of: stage,
        matching: find.byType(AnimatedSize),
      );
      expect(sizes, findsNothing);
      final backdrop = find.descendant(
        of: find.byType(DetailWideBackdropStage),
        matching: find.byType(AnimatedContainer),
      );
      expect(
        tester.widget<AnimatedContainer>(backdrop).duration,
        Duration.zero,
      );
      final progress = find.descendant(
        of: find.byType(DetailRescrapeProgressPill),
        matching: find.byType(AnimatedSwitcher),
      );
      expect(tester.widget<AnimatedSwitcher>(progress).duration, Duration.zero);
      final capsule = find.byKey(const Key('detail_category_capsule'));
      final shared = find.ancestor(
        of: capsule,
        matching: find.byType(KonataGlassCapsule),
      );
      expect(shared, findsOneWidget);
      final glass = tester.widget<KonataGlassCapsule>(shared);
      expect(glass.backdropFilter, KonataTheme.blurFilterControl);
      expect(glass.groupBackdrop, isFalse);
      expect(
        find.ancestor(
          of: capsule,
          matching: find.byType(KonataAdaptiveBackdropBlur),
        ),
        findsOneWidget,
      );
      final drawer = find.byType(DetailBottomDrawer);
      final collapsed = tester.getSize(drawer);
      final collapsedWidth = tester.getSize(capsule).width;
      final episodeTab = find.byKey(const ValueKey('detail_tab_episodes'));
      await tester.tap(episodeTab);
      await tester.pump();
      await tester.pump();
      expect(
        find.byKey(const Key('detail_drawer_expanded_body')),
        findsOneWidget,
      );
      expect(tester.getSize(drawer).height, greaterThan(collapsed.height));
      expect(tester.getSize(capsule).width, greaterThan(collapsedWidth));
      final categoryMotion = find.descendant(
        of: capsule,
        matching: find.byType(AnimatedContainer),
      );
      expect(categoryMotion.evaluate().length, greaterThanOrEqualTo(2));
      for (final widget in tester.widgetList<AnimatedContainer>(
        categoryMotion,
      )) {
        expect(widget.duration, Duration.zero);
      }
      final expandedSize = tester.getSize(drawer);
      final expandedWidth = tester.getSize(capsule).width;
      await tester.pump(const Duration(milliseconds: 100));
      expect(tester.getSize(drawer), expandedSize);
      expect(tester.getSize(capsule).width, expandedWidth);
      await tester.tap(episodeTab);
      await tester.pump();
      await tester.pump();
      expect(tester.getSize(drawer), collapsed);
      expect(tester.getSize(capsule).width, collapsedWidth);
      expect(tester.takeException(), isNull);
      await tester.pumpAndSettle();
      expect(tester.binding.transientCallbackCount, 0);
    });
  }

  testWidgets('普通动效保留渐进反馈并可快速反向', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(_motionStage(reduced: false, compact: false));
    await tester.pumpAndSettle();
    final drawer = find.byType(DetailBottomDrawer);
    final capsule = find.byKey(const Key('detail_category_capsule'));
    final tab = find.byKey(const ValueKey('detail_tab_episodes'));
    final collapsed = tester.getSize(drawer).height;
    final collapsedWidth = tester.getSize(capsule).width;
    await tester.tap(tab);
    await tester.pumpAndSettle();
    final expanded = tester.getSize(drawer).height;
    final expandedWidth = tester.getSize(capsule).width;
    await tester.tap(tab);
    await tester.pumpAndSettle();
    await tester.tap(tab);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 45));
    expect(
      tester.getSize(drawer).height,
      inExclusiveRange(collapsed, expanded),
    );
    expect(
      tester.getSize(capsule).width,
      inExclusiveRange(collapsedWidth, expandedWidth),
    );
    await tester.tap(tab);
    await tester.pump();
    await tester.pumpAndSettle();
    expect(tester.getSize(drawer).height, collapsed);
    expect(tester.getSize(capsule).width, collapsedWidth);
    expect(tester.takeException(), isNull);
    expect(tester.binding.transientCallbackCount, 0);
  });
}
