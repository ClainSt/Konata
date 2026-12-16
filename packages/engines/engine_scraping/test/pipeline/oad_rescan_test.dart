import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

const _tv = '进击的巨人 (2013) {tmdb-1429}';
const _oad = '进击的巨人 OADs (2013) {tmdb-1429}';
const _numbers = ['3.5', '3.25', '3.75', '0.5A', '0.5B', '16.5A', '16.5B', '？？？'];
const _bonus = '$_oad/SPs/[DMG&EMD&BeanSub&VCB-Studio] Shingeki no Kyojin [NCOP01][Ma10p_1080p][x265_flac].mkv';

String _path(int n, bool oad) {
  final group = oad ? 'DMG&EMD&BeanSub&VCB-Studio' : 'DMG&EMD&VCB-Studio';
  final tag = oad ? 'OAD0$n(${_numbers[n - 1]})' : n.toString().padLeft(2, '0');
  return '${oad ? _oad : _tv}/[$group] Shingeki no Kyojin [$tag][Ma10p_1080p][x265_flac].mkv';
}

TmdbService _tmdb({required bool rateLimited}) {
  const show = {
    'id': 1429,
    'name': '进击的巨人',
    'original_name': '進撃の巨人',
    'first_air_date': '2013-04-07',
    'seasons': [
      {'season_number': 0, 'name': '特别篇', 'episode_count': 8},
      {'season_number': 1, 'name': '第一季', 'episode_count': 25},
    ],
  };
  final client = KonataHttpClient(
    config: const KonataNetworkConfig(credential: 'fixture', tmdbBackupApiBase: ''),
    scheduler: PriorityHttpScheduler(maxRetries: 0),
    httpClient: MockClient((request) async {
      if (rateLimited) return jsonResponse({'error': '请求过多'}, 429);
      final path = request.url.path;
      if (path.endsWith('/tv/1429')) return jsonResponse(show);
      if (path.endsWith('/search/tv') || path.endsWith('/search/multi')) {
        return jsonResponse({
          'results': [
            {...show, 'media_type': 'tv'},
          ],
        });
      }
      for (final season in [0, 1]) {
        if (path.endsWith('/tv/1429/season/$season')) {
          return jsonResponse({
            'season_number': season,
            'episodes': [
              for (var n = 1; n <= (season == 0 ? _numbers.length : 25); n++)
                {'season_number': season, 'episode_number': n, 'name': season == 0 ? '特别调查记录$n' : '正片$n'},
            ],
          });
        }
      }
      return jsonResponse({}, 404);
    }),
  );
  addTearDown(client.close);
  return TmdbService(httpClient: client);
}

void main() {
  const protected = ['人工绑定', '元数据锁', '系列锁', '分集锁', '归属锁', '范围锁'];
  for (final mode in [
    '新库',
    '新库双版本',
    '新库含特典',
    '旧库',
    '旧库含特典',
    '旧卡占用特别篇目录编号',
    '局部重扫',
    '仅正片有归属锁',
    '进度写入失败',
    '限流后恢复',
    ...protected,
  ]) {
    test('独立 OAD 目录重扫时区分正片版本并保留人工锁定 · $mode', () async {
      final db = openTestScrapeDatabase();
      final repo = db.repository;
      final dir = await Directory.systemTemp.createTemp('oad_rescan_');
      addTearDown(() => dir.delete(recursive: true));
      final source = MediaSource(id: 'src', kind: MediaSourceKind.local, label: '测试', location: dir.path);
      await repo.upsertMediaSource(source);
      final seeded = !mode.startsWith('新库');
      final locked = protected.contains(mode);
      final dual = mode == '新库双版本';
      final bonus = mode.endsWith('含特典');
      bool workLocked(bool oad) => oad ? mode == '归属锁' : mode == '仅正片有归属锁';
      final oldRoot = mode == '旧卡占用特别篇目录编号' ? _oad : _tv;
      final oldId = ScrapeWorkPersister.deterministicId('src::$oldRoot');
      if (seeded) {
        await repo.upsertWork(
          Work(
            id: oldId,
            title: '进击的巨人',
            tmdbId: 1429,
            tmdbMediaType: TmdbMediaType.tv,
            matchedSeason: 1,
            isManualLocked: mode == '人工绑定',
            metadataLocked: mode == '元数据锁',
            seriesLocked: mode == '系列锁',
            scrapeStatus: ScrapeStatus.matched,
          ),
        );
        if (bonus) {
          await repo.upsertEpisode(
            Episode(
              id: 'extra',
              workId: oldId,
              seasonNumber: 0,
              episodeNumber: 1,
              category: EpisodeCategory.extra,
              extraType: ExtraKind.ncop,
            ),
          );
        }
      }
      String alternate(int n) =>
          _path(n, false).replaceFirst(_tv, '[Moozzi2] $_tv').replaceFirst('[DMG&EMD&VCB-Studio]', '[Moozzi2]');
      for (var n = 1; n <= 25; n++) {
        if (seeded) {
          await repo.upsertEpisode(Episode(id: 'ep$n', workId: oldId, seasonNumber: 1, episodeNumber: n));
        }
        for (final path in [
          _path(n, false),
          if (n <= _numbers.length) _path(n, true),
          if (dual) alternate(n),
          if (bonus && n == 1) _bonus,
        ]) {
          final file = File('${dir.path}/$path');
          await file.parent.create(recursive: true);
          await file.writeAsString('1');
          if (!seeded) continue;
          final oad = path.startsWith('$_oad/');
          await repo.upsertMediaVariant(
            MediaVariant(
              id: path == _bonus
                  ? 'bonus'
                  : oad
                  ? 'oad$n'
                  : 'tv$n',
              workId: oldId,
              episodeId: path == _bonus ? 'extra' : 'ep$n',
              sourceId: source.id,
              relativePath: path,
              fileName: path.split('/').last,
              fileSize: 1,
              mappingLocked: oad && mode == '分集锁',
              workLocked: workLocked(oad),
              scopeLocked: oad && mode == '范围锁',
            ),
          );
        }
        // 第一集最后播放的是特别篇，第二集最后播放的是正片。只有前者随文件迁移。
        if (seeded && n < 3) {
          await repo.recordPlayback(
            PlaybackRecord(
              id: 'progress$n',
              workId: oldId,
              episodeId: 'ep$n',
              variantId: n == 1 ? 'oad1' : 'tv2',
              seasonNumber: 1,
              episodeNumber: n,
              episodeTitle: '第$n集',
              sourceType: source.kind,
              playedAt: DateTime.fromMillisecondsSinceEpoch(1000 + n),
              positionSeconds: 100 + n,
              durationSeconds: 1320,
            ),
          );
        }
      }

      ScrapePipeline pipeline({bool rateLimited = false}) => ScrapePipeline(
        repository: repo,
        tmdbService: _tmdb(rateLimited: rateLimited),
        gatewayBuilder: (s) async => TestLocalSourceGateway(rootPath: s.location),
        computeWorker: const ScrapeComputeWorker(useIsolate: false),
      );
      if (mode == '进度写入失败' || mode == '限流后恢复') {
        final original = await repo.getAllVariants();
        if (mode == '进度写入失败') {
          final user = db.bundle.userState.engine;
          user.execute(
            "CREATE TEMP TRIGGER reject_progress BEFORE INSERT ON playback_records BEGIN SELECT RAISE(ABORT,'进度写入失败'); END;",
          );
          await expectLater(
            pipeline().scanAndScrapeSource(source),
            throwsA(predicate<Object>((e) => e.toString().contains('进度写入失败'))),
          );
          user.execute('DROP TRIGGER reject_progress;');
        } else {
          await pipeline(rateLimited: true).scanAndScrapeSource(source);
        }
        expect((await repo.getAllWorks()).single.id, oldId);
        final after = {for (final v in await repo.getAllVariants()) v.id: v};
        expect(after, hasLength(original.length));
        for (final v in original) {
          expect(v.hasSameScanIdentity(after[v.id]), isTrue);
        }
        expect(await repo.getAllEpisodes(), hasLength(25));
        expect((await repo.getPlaybacksByWork(oldId)).map((p) => p.id), unorderedEquals(['progress1', 'progress2']));
      }
      final scan = pipeline();
      Map<String, (String, String, String?)>? first;
      for (final pass in [1, 2]) {
        final result = await scan.scanAndScrapeSource(
          source,
          scanRootsOverride: mode == '局部重扫' && pass == 1 ? [_oad] : null,
        );
        expect(result.phase, ScrapePhase.completed);
        final works = await repo.getAllWorks();
        final files = await repo.getAllVariants();
        final episodes = {for (final e in await repo.getAllEpisodes()) e.id: e};
        expect(works.map((w) => w.matchedSeason), unorderedEquals([1, if (!locked) 0]), reason: '第 $pass 次扫描');
        expect(works.every((w) => w.tmdbId == 1429 && w.scrapeStatus == ScrapeStatus.matched), isTrue);
        final tv = works.singleWhere((w) => w.matchedSeason == 1);
        if (seeded) expect(tv.id, oldId);
        expect(tv.isManualLocked, mode == '人工绑定');
        expect(tv.metadataLocked, mode == '元数据锁');
        expect(tv.seriesLocked, mode == '系列锁');
        expect(files, hasLength(25 + _numbers.length + (dual ? 25 : 0) + (bonus ? 1 : 0)));
        expect(episodes, hasLength(25 + (locked ? 0 : _numbers.length) + (bonus ? 1 : 0)));
        final current = {for (final v in files) v.relativePath: (v.id, v.workId, v.episodeId)};
        if (first != null) expect(current, first);
        first = current;
        if (bonus) {
          final extra = episodes[current[_bonus]!.$3]!;
          expect(extra.workId, works.singleWhere((w) => w.matchedSeason == 0).id);
          expect(extra.category, EpisodeCategory.extra);
          expect(extra.extraType, ExtraKind.ncop);
          if (seeded) expect(current[_bonus]!.$1, 'bonus');
        }
        for (var n = 1; n <= 25; n++) {
          if (dual) {
            final second = current[alternate(n)]!;
            final main = current[_path(n, false)]!;
            expect(second.$1, isNot(main.$1));
            expect(second.$2, tv.id);
            expect(second.$3, main.$3);
          }
          for (final oad in [false, if (n <= _numbers.length) true]) {
            final file = files.singleWhere((v) => v.relativePath == _path(n, oad));
            final season = oad && !locked ? 0 : 1;
            expect(file.workId, works.singleWhere((w) => w.matchedSeason == season).id);
            if (seeded) expect(file.id, oad ? 'oad$n' : 'tv$n');
            expect(file.mappingLocked, oad && mode == '分集锁');
            expect(file.workLocked, workLocked(oad));
            expect(file.scopeLocked, oad && mode == '范围锁');
            final episode = episodes[file.episodeId]!;
            expect(episode.workId, file.workId);
            expect(episode.seasonNumber, season);
            expect(episode.episodeNumber, n, reason: file.fileName);
            expect(episode.category, EpisodeCategory.main);
            if (season == 0) expect(episode.title, '特别调查记录$n', reason: file.fileName);
            if (seeded && season == 1) expect(episode.id, 'ep$n');
          }
        }
        if (!seeded) continue;
        final history = await repo.getPlaybackHistory();
        expect(history, hasLength(2));
        for (final n in [1, 2]) {
          final file = files.singleWhere((v) => v.relativePath == _path(n, n == 1));
          final saved = history.singleWhere((record) => record.variantId == file.id);
          expect(saved.workId, file.workId);
          expect(saved.episodeId, file.episodeId);
          expect(saved.seasonNumber, episodes[file.episodeId]!.seasonNumber);
          expect(saved.positionSeconds, 100 + n);
        }
      }
    });
  }
}
