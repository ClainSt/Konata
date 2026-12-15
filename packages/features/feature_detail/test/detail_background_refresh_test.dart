import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:feature_detail/feature_detail.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import 'support/detail_test_fixtures.dart';

const _id = WorkId.trusted('subject');
const _work = Work(
  id: 'subject',
  title: '第一季',
  posterPath: '/cover.jpg',
  bangumiId: 12,
  bangumiScore: 7.1,
);
const _episode = Episode(
  id: 'ep',
  workId: 'subject',
  category: EpisodeCategory.main,
  seasonNumber: 1,
  episodeNumber: 1,
);
const _file = MediaVariant(
  id: 'v',
  workId: 'subject',
  episodeId: 'ep',
  sourceId: 'src',
  relativePath: 'Show/a.mkv',
  fileName: 'a.mkv',
  fileSize: 256,
);
Future<void> _settle() =>
    Future<void>.delayed(const Duration(milliseconds: 180));

Future<void> _until(FutureOr<bool> Function() ready) async {
  for (var i = 0; i < 100; i++) {
    if (await ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late DetailTestHarness h;
  late DetailDisplayPreferencesStore prefs;
  late int extracts;
  setUp(() async {
    h = await DetailTestHarness.create();
    prefs = DetailDisplayPreferencesStore(h.scopedPrefs);
    await h.repository.upsertWork(_work);
    extracts = 0;
  });
  Future<void> seedVideo({bool remote = false}) async {
    final root = h.tempRoot.path;
    if (!remote) {
      Directory(p.join(root, 'Show')).createSync(recursive: true);
      for (final item in ['a.mkv', 'b.mkv']) {
        File(p.join(root, 'Show', item)).writeAsBytesSync(Uint8List(256));
      }
    }
    await h.repository.upsertMediaSource(
      MediaSource(
        id: 'src',
        kind: remote ? MediaSourceKind.webdav : MediaSourceKind.local,
        label: '测试',
        location: remote ? 'https://one.invalid' : root,
      ),
    );
    await h.repository.upsertEpisode(_episode);
    await h.repository.upsertMediaVariant(_file);
  }

  WorkDetailController create({Future<void> Function()? onEncode}) =>
      h.createController(
        _id,
        autoStartWarmupAndBackfill: true,
        extractor: MainEpisodeFrameExtractor(
          streamBridge: h.streamBridge,
          gatewayFactory: h.gatewayFactory,
          logStore: h.diagnosticLog,
          pngEncoder: (_) async {
            if (onEncode != null) await onEncode();
            return kMinimalValidPngBytes;
          },
          clientFactory: () {
            extracts++;
            return FakeSoftwareFrameMpvClient(
              seekDelay: const Duration(milliseconds: 1),
              onEnterSession: () {},
              onExitSession: () {},
            );
          },
        ),
      );
  Future<String?> still() async =>
      (await h.repository.getEpisodesByWork(_work.id)).single.stillPath;
  Future<double?> score() async =>
      (await h.repository.findWorkById(_work.id))!.bangumiScore;

  for (final wait in [false, true]) {
    test('同页换绑后读取新条目评分且忽略旧响应，旧请求等待 $wait', () async {
      final gate = Completer<void>();
      final seen = <int>[];
      if (wait) {
        await h.repository.upsertWork(_work.copyWith(clearBangumiScore: true));
      }
      h.httpClient.setHandler((method, uri) async {
        final id = int.parse(uri.pathSegments.last);
        seen.add(id);
        if (id == 12) await gate.future;
        return KonataHttpResponse.text(
          jsonEncode({
            'id': id,
            'name': '测试',
            'type': 2,
            'platform': 'TV',
            'rating': {'score': id == 12 ? 7.1 : 8.8},
          }),
          statusCode: 200,
        );
      });
      final ctrl = create();
      await ctrl.load();
      if (wait) await _until(() => seen.isNotEmpty);
      await h.repository.upsertWork(
        _work.copyWith(bangumiId: 34, clearBangumiScore: true, title: '第二季'),
      );
      await ctrl.load();
      await _settle();
      gate.complete();
      await _settle();
      await ctrl.load();
      await ctrl.load();
      expect(await score(), 8.8);
      expect(seen, [if (wait) 12, 34]);
      expect(ctrl.bundle?.work.bangumiId, 34);
    });
  }

  for (final missing in [true, false]) {
    test('退出详情后不再发布迟到评分或追加搜索，条目缺失 $missing', () async {
      await h.repository.upsertWork(_work.copyWith(clearBangumiScore: true));
      final release = Completer<void>();
      final entered = Completer<void>();
      var calls = 0;
      h.httpClient.setHandler((method, uri) async {
        if (!entered.isCompleted) entered.complete();
        calls++;
        await release.future;
        return KonataHttpResponse.text(
          missing
              ? '{}'
              : '{"id":12,"name":"测试","type":2,"rating":{"score":7.5}}',
          statusCode: missing ? 404 : 200,
        );
      });
      final ctrl = create();
      await ctrl.load();
      await entered.future.timeout(const Duration(seconds: 3));
      ctrl.dispose();
      release.complete();
      await _settle();
      expect(calls, 1);
      expect(await score(), isNull);
    });
  }

  test('打开另一部作品后退出旧页不会取消新页的目录预热', () async {
    final ctrl = create();
    await ctrl.load();
    ctrl.dispose();
    final result = await h.warmupService.warmupDirectory(
      source: const MediaSourceView(
        id: SourceId.trusted('next'),
        kind: MediaSourceKind.webdav,
        location: 'https://next.invalid',
        label: '下一部',
      ),
      dirRelativePath: 'Next',
      expectedGeneration: 0,
    );
    expect(result, isNotNull);
  });

  test('评分回写失败只结束本次补齐，不泄露未捕获异步异常', () async {
    await h.repository.upsertWork(_work.copyWith(clearBangumiScore: true));
    h.databases.library.engine.execute("""
      CREATE TRIGGER reject_score BEFORE UPDATE ON works BEGIN
        SELECT RAISE(ABORT, '模拟写入冲突');
      END;
    """);
    var calls = 0;
    h.httpClient.setHandler((method, uri) async {
      calls++;
      return KonataHttpResponse.text(
        '{"id":12,"name":"测试","type":2,"rating":{"score":7.5}}',
        statusCode: 200,
      );
    });
    final ctrl = create();
    await ctrl.load();
    await _settle();
    expect(calls, 1);
    expect(await score(), isNull);
    expect(ctrl.loadError, isNull);
  });

  test('同页开启静默预热或更换媒体源后刷新远程目录缓存', () async {
    prefs.setAutoSilentWarmup(false);
    prefs.setShowEpisodeStillThumbnails(false);
    await seedVideo(remote: true);
    final ctrl = create();
    await ctrl.load();
    await _settle();
    final service = h.warmupService;
    expect(service.lookupDirectorySnapshot('src', 'Show'), isNull);
    prefs.setAutoSilentWarmup(true);
    await _settle();
    final initial = service.lookupDirectorySnapshot('src', 'Show');
    expect(initial?.source?.location, 'https://one.invalid');
    final src = await h.repository.findSourceById('src');
    await h.repository.upsertMediaSource(
      src!.copyWith(location: 'https://two.invalid'),
    );
    await ctrl.load();
    await _settle();
    final next = service.lookupDirectorySnapshot('src', 'Show');
    expect(next?.source?.location, 'https://two.invalid');
    expect(
      next?.source?.updatedAtMs,
      (await h.repository.findSourceById('src'))!.updatedAtMs,
    );
    expect(extracts, 0);
  });

  test('打开剧照选项后补图，后续刷新不重复解码', () async {
    prefs.setShowEpisodeStillThumbnails(false);
    await seedVideo();
    final ctrl = create();
    await ctrl.load();
    await _settle();
    expect(extracts, 0);
    await ctrl.setShowEpisodeStillThumbnails(true);
    await _until(() async => await still() != null);
    expect(await still(), isNotNull);
    await ctrl.load();
    await _settle();
    expect(extracts, 1);
  });

  test('抽帧在途更换视频文件后自动补新文件，旧图不能覆盖', () async {
    await seedVideo();
    final gate = Completer<void>();
    final start = Completer<void>();
    final ctrl = create(
      onEncode: () async {
        if (!start.isCompleted) start.complete();
        await gate.future;
      },
    );
    await ctrl.load();
    await start.future.timeout(const Duration(seconds: 3));
    await h.repository.upsertMediaVariant(
      _file.copyWith(relativePath: 'Show/b.mkv', fileName: 'b.mkv'),
    );
    await ctrl.load();
    gate.complete();
    await _until(() async => await still() != null);
    expect(await still(), isNotNull);
    expect(extracts, 2);
    await _settle();
    expect(extracts, 2);
  });

  test('关闭剧照显示时不发布在途抽帧，重新打开会自动恢复', () async {
    await seedVideo();
    final gate = Completer<void>();
    final start = Completer<void>();
    final ctrl = create(
      onEncode: () async {
        if (!start.isCompleted) start.complete();
        await gate.future;
      },
    );
    await ctrl.load();
    await start.future.timeout(const Duration(seconds: 3));
    await ctrl.setShowEpisodeStillThumbnails(false);
    await _settle();
    gate.complete();
    await _settle();
    expect(await still(), isNull);
    await ctrl.setShowEpisodeStillThumbnails(true);
    await _until(() async => await still() != null);
    expect(await still(), isNotNull);
  });
}
