import 'dart:async';

import 'package:feature_lyrics/feature_lyrics.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import 'support/lyrics_test_helpers.dart';

void main() {
  late KonataDatabaseBundle db;
  late StorageLyricCacheRepository repo;
  late LyricDisplayController controller;
  setUp(() {
    db = KonataDatabaseBundle.openInMemory();
    repo = StorageLyricCacheRepository.fromBundle(db);
    controller = LyricDisplayController(
      resolver: LyricsResolver(
        cacheRepository: repo,
        sourcesFactory: () async => const [],
      ),
      preferencesStore: LyricsPreferencesStore(ScopedPrefsStore(db.userState)),
    );
  });
  tearDown(() async {
    controller.dispose();
    await db.close();
  });

  Future<void> play(
    String track, {
    String source = 'source1',
    String work = 'work1',
    String? album = 'root',
  }) => controller.resolveForTrack(
    LyricTrackQuery(
      trackKey: track,
      sourceId: SourceId(source),
      workId: WorkId(work),
      title: '曲目',
      albumKey: album,
      embeddedLrcText: kSampleJapaneseLrc,
    ),
  );
  int albumMs() => controller.state.offsetSnapshot.albumOffsetMillis;
  int trackMs() => controller.state.offsetSnapshot.trackOffsetMillis;

  test('只读偏移无需启动歌词缓存库', () async {
    final resolver = LyricsResolver(
      cacheRepository: repo,
      sourcesFactory: () async => const [],
    );
    await resolver.saveTrackOffset('a', offsetMillis: 150);
    expect(db.isCacheOpen, isFalse);
    final offsets = await resolver.readPersistedOffsets(
      trackKey: 'a',
      albumKey: 'root',
    );
    expect(offsets.trackOffsetMillis, 150);
    expect(db.isCacheOpen, isFalse);
  });

  test('在线检索开始时读取的旧值不能覆盖等待期间手动修改的偏移', () async {
    final started = Completer<void>();
    final finish = Completer<void>();
    final resolver = LyricsResolver(
      cacheRepository: repo,
      sourcesFactory: () async {
        started.complete();
        await finish.future;
        return const [];
      },
    );
    await resolver.saveTrackOffset('a', offsetMillis: 150);
    controller.dispose();
    controller = LyricDisplayController(
      resolver: resolver,
      preferencesStore: LyricsPreferencesStore(ScopedPrefsStore(db.userState)),
    );
    final loading = controller.resolveForTrack(
      const LyricTrackQuery(
        trackKey: 'a',
        title: '青春コンプレックス',
        albumKey: 'root',
      ),
    );
    await started.future.timeout(const Duration(seconds: 2));
    expect(trackMs(), 150);
    await controller.setTrackOffsetMillis(300);
    finish.complete();
    await loading;
    expect(trackMs(), 300);
    await play('a');
    expect(trackMs(), 300);
  });

  for (final scope in ['track', 'album']) {
    test('连续写入均失败后回到磁盘上的最后有效值 $scope', () async {
      await play('a');
      final adjust = scope == 'track'
          ? controller.setTrackOffsetMillis
          : controller.setAlbumOffsetMillis;
      await adjust(100);
      db.userState.engine.execute('''
CREATE TRIGGER block_offset BEFORE INSERT ON lyric_user_overrides
WHEN NEW.scope = '$scope' BEGIN SELECT RAISE(ABORT, '模拟写入失败'); END;
''');
      await Future.wait([adjust(200), adjust(300)]);
      expect(scope == 'track' ? trackMs() : albumMs(), 100);
      await play('a');
      expect(scope == 'track' ? trackMs() : albumMs(), 100);
    });
  }

  test('监听偏移调整时立即切换到另一张专辑，保存仍归属原专辑', () async {
    await play('a');
    Future<void>? switched;
    void switchOnce() {
      if (albumMs() == 200 && controller.state.activeQuery?.trackKey == 'a') {
        switched = play('b', work: 'work2');
      }
    }

    controller.addListener(switchOnce);
    await controller.setAlbumOffsetMillis(200);
    await switched;
    controller.removeListener(switchOnce);
    expect(controller.state.activeQuery?.trackKey, 'b');
    expect(albumMs(), 0);
    await play('a');
    expect(albumMs(), 200);
  });

  for (final size in const [
    Size(1440, 900),
    Size(1024, 700),
    Size(700, 1024),
    Size(390, 780),
    Size(780, 390),
  ]) {
    testWidgets('校准页在写入失败时准确提示，缺少专辑时禁用操作 $size', (tester) async {
      debugDefaultTargetPlatformOverride = size.width == 1440
          ? TargetPlatform.windows
          : TargetPlatform.android;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(() {
        debugDefaultTargetPlatformOverride = null;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      await play('a');
      await controller.setTrackOffsetMillis(400);
      db.userState.engine.execute('''
CREATE TRIGGER block_offset BEFORE INSERT ON lyric_user_overrides
WHEN NEW.scope = 'album' BEGIN SELECT RAISE(ABORT, '模拟写入失败'); END;
''');
      await tester.pumpWidget(
        wrapLyricsTestApp(
          child: ImmersiveLyricControlSheet(
            controller: controller,
            onClose: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('三级时间轴校准'));
      await tester.pumpAndSettle();
      final apply = find.byKey(const ValueKey('lyric_apply_to_album_button'));
      await tester.ensureVisible(apply);
      await tester.pumpAndSettle();
      await tester.tap(apply);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(find.text('保存失败，已保留原偏移'), findsOneWidget);
      expect(find.text('已将当前偏移应用至整张专辑'), findsNothing);
      expect((trackMs(), albumMs()), (400, 0));
      await tester.pump(const Duration(seconds: 4));
      await play('b', album: null);
      await controller.setTrackOffsetMillis(300);
      await tester.pumpAndSettle();
      expect(tester.widget<KonataPillButton>(apply).onPressed, isNull);
      final step = find.byKey(const ValueKey('lyric_album_offset_plus_100'));
      await tester.scrollUntilVisible(
        step,
        90,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(find.text('当前曲目没有可用的专辑信息'), findsOneWidget);
      await tester.tap(step);
      await tester.pumpAndSettle();
      expect((trackMs(), albumMs()), (300, 0));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final changeWork in [true, false]) {
    test('同一专辑多首曲目共用偏移，不串到其他作品或来源的根目录，切换作品 $changeWork', () async {
      await play('a');
      await controller.setAlbumOffsetMillis(400);
      await play('b');
      expect(albumMs(), 400);
      await play(
        'c',
        source: changeWork ? 'source1' : 'source2',
        work: changeWork ? 'work2' : 'work1',
      );
      expect(albumMs(), 0);
      await controller.setAlbumOffsetMillis(-200);
      await play('a');
      expect(albumMs(), 400);
    });
  }

  test('用本地目录分组的专辑偏移不会在同步数据中暴露目录', () async {
    await play('a', album: '个人收藏/私有目录');
    await controller.setAlbumOffsetMillis(500);
    final saved = db.userState.lyricUserOverrides.listAll().single;
    expect(saved.overrideKey, isNot(contains('私有目录')));
    expect(saved.albumKey, isNot(contains('私有目录')));
    await play('b', album: '个人收藏/私有目录');
    expect(albumMs(), 500);
  });

  test('已有偏移可继续使用，在新设备分组上归零后不再从旧值复活，也不清除其他分组', () async {
    await repo.saveAlbumOffsetMillis('root', 600);
    await play('a');
    expect(albumMs(), 600);
    await controller.setAlbumOffsetMillis(0);
    await play('b');
    expect(albumMs(), 0);
    await play('c', source: 'source2');
    expect(albumMs(), 600);
    await controller.setAlbumOffsetMillis(800);
    await play('a');
    expect(albumMs(), 0);
  });

  test('没有可用专辑时禁止用一键应用清空单曲偏移', () async {
    await play('a', album: null);
    await controller.setTrackOffsetMillis(400);
    await controller.promoteCurrentOffsetToAlbum();
    expect(trackMs(), 400);
    expect(albumMs(), 0);
    await play('a', album: null);
    expect(trackMs(), 400);
  });

  for (final failing in ['album', 'track']) {
    test('升格偏移任一步失败都保留原单曲与专辑校准，失败位置 $failing', () async {
      await play('a');
      await controller.setAlbumOffsetMillis(100);
      await controller.setTrackOffsetMillis(400);
      final operation = failing == 'track' ? 'UPDATE' : 'INSERT';
      db.userState.engine.execute('''
CREATE TRIGGER block_offset BEFORE $operation ON lyric_user_overrides
WHEN NEW.scope = '$failing' BEGIN SELECT RAISE(ABORT, '模拟写入失败'); END;
''');
      await controller.promoteCurrentOffsetToAlbum();
      expect((trackMs(), albumMs()), (400, 100));
      await play('a');
      expect((trackMs(), albumMs()), (400, 100));
    });
  }

  test('快速升格后立即再次微调，新调整不得被前一个异步清零覆盖', () async {
    await play('a');
    await controller.setTrackOffsetMillis(400);
    final promotion = controller.promoteCurrentOffsetToAlbum();
    final adjustment = controller.setTrackOffsetMillis(100);
    await Future.wait([promotion, adjustment]);
    expect((trackMs(), albumMs()), (100, 400));
    await play('a');
    expect((trackMs(), albumMs()), (100, 400));
  });
}
