import 'dart:io';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:http/testing.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

final class _Gateway implements MediaSourceGateway {
  final roots = <String>[];
  final files = <String, List<RemoteEntry>>{};
  void Function()? onList;

  @override
  Future<List<RemoteEntry>> listDirectory(String relativePath) async {
    roots.add(relativePath);
    onList?.call();
    return files[relativePath] ?? (throw StateError('意外目录 $relativePath'));
  }

  @override
  Future<String?> readTextFile(String relativePath, {int maxBytes = 256 * 1024}) => throw StateError('巡检不能读取媒体内容');

  @override
  Future<String?> testConnection() async => null;

  @override
  Future<void> close() async {}
}

ScrapePipeline _pipeline(StorageScrapeRepository repo, _Gateway gateway) => ScrapePipeline(
  repository: repo,
  tmdbService: TmdbService(
    httpClient: TmdbHttpClient(
      config: const TmdbNetworkConfig(credential: 'fixture'),
      scheduler: PriorityHttpScheduler(),
      httpClient: MockClient((_) async => throw StateError('不应访问外部网络')),
    ),
  ),
  gatewayBuilder: (_) async => gateway,
  computeWorker: const ScrapeComputeWorker(useIsolate: false),
);

Future<Map<String, Episode>> _refreshFolders(List<String> folders, List<String> names) async {
  final repo = openTestScrapeDatabase().repository;
  await repo.upsertMediaSource(const MediaSource(id: 's', kind: MediaSourceKind.local, label: '模拟', location: 'D:/模拟'));
  await repo.upsertWork(const Work(id: 'w', title: 'Show', isManualLocked: true));
  final gateway = _Gateway();
  for (final dir in folders) {
    final entries = gateway.files[dir] = [];
    for (final file in names) {
      final path = '$dir/$file';
      final size = file.contains('SP') || file.contains('NC') ? 23456789 : 600000000;
      await repo.upsertMediaVariant(
        MediaVariant(id: path, workId: 'w', sourceId: 's', relativePath: path, fileName: file, fileSize: 1),
      );
      entries.add(RemoteEntry(name: file, relativePath: path, isDirectory: false, size: size));
    }
  }
  final result = await _pipeline(repo, gateway).syncSingleWorkDirectory('w');
  expect(result.skippedDueToError, isFalse);
  expect(result.changed, isTrue);
  final eps = {for (final ep in await repo.getEpisodesByWork('w')) ep.id: ep};
  return {for (final f in await repo.getVariantsByWork('w')) f.relativePath: eps[f.episodeId]!};
}

void main() {
  for (final dirs in [
    ['Show S1', 'Show S2'],
    ['Show 第二季', 'Show 第一季'],
    ['Show Season 1', 'Show Season 3'],
    ['[X] Show', '[Y] Show'],
  ]) {
    test('多目录保留各自正片编号和特典分类 $dirs', () async {
      const files = ['Show - 1.mkv', 'Show - 2.mkv', '特典 1.mkv'];
      final combined = await _refreshFolders(dirs, files);
      expect(combined, hasLength(6));
      for (final dir in dirs) {
        final alone = await _refreshFolders([dir], files);
        for (final path in alone.keys) {
          expect(combined[path]?.hasSameScrapeState(alone[path]), isTrue, reason: path);
        }
        expect(combined['$dir/Show - 1.mkv']!.episodeNumber, 1);
        expect(combined['$dir/Show - 2.mkv']!.episodeNumber, 2);
        expect(combined['$dir/特典 1.mkv']!.category, EpisodeCategory.extra);
      }
      final sameSeason = dirs.first.startsWith('[');
      expect(combined['${dirs.first}/Show - 1.mkv']!.id == combined['${dirs.last}/Show - 1.mkv']!.id, sameSeason);
    });
  }
  test('多个目录合并后保留末集、半集和无字幕片头分类', () async {
    final dirs = ['Show S1', 'Show S2'];
    const files = [
      'Show - 01.mkv',
      'Show - 02.mkv',
      'Show - 03-04.mkv',
      'Show SP01.mkv',
      'Show - 10.5.mkv',
      'Show NCOP1.mkv',
    ];
    final combined = await _refreshFolders(dirs, files);
    for (final dir in dirs) {
      final range = combined['$dir/Show - 03-04.mkv']!;
      expect(range.episodeNumber, 3);
      expect(range.episodeNumberEnd, 4);
      expect(combined['$dir/Show - 10.5.mkv']!.category, EpisodeCategory.extra);
      expect(combined['$dir/Show - 10.5.mkv']!.title, contains('10.5'));
      expect(combined['$dir/Show NCOP1.mkv']!.extraType, ExtraKind.ncop);
      expect(combined['$dir/Show SP01.mkv']!.extraType, ExtraKind.sp);
    }
  });
  for (final mode in ['散放', '旁支无权限', '附带字幕', '嵌套同名', '根和子目录', '加入第二集']) {
    test('单作品巡检只读取根目录散放文件及直属字幕 $mode', () async {
      final repo = openTestScrapeDatabase().repository;
      await repo.upsertMediaSource(
        const MediaSource(id: 's', kind: MediaSourceKind.webdav, label: '测试', location: 'https://fixture.invalid/root'),
      );
      await repo.upsertWork(const Work(id: 'own', title: 'Show', isManualLocked: true));
      final gateway = _Gateway();
      RemoteEntry file(String path) =>
          RemoteEntry(name: path.split('/').last, relativePath: path, isDirectory: false, size: 4096);
      RemoteEntry dir(String path) => RemoteEntry(name: path, relativePath: path, isDirectory: true);
      const name = 'Show - 01.mkv';
      const subtitle = 'Subs/Show - 01.chs.ass';
      final sub = mode == '附带字幕';
      final inner = mode == '根和子目录';
      final more = mode == '加入第二集';
      await repo.upsertMediaVariant(
        const MediaVariant(id: 'v', workId: 'own', sourceId: 's', fileName: name, relativePath: name, fileSize: 4096),
      );
      if (inner) {
        await repo.upsertMediaVariant(
          const MediaVariant(
            id: 'v2',
            workId: 'own',
            sourceId: 's',
            fileName: 'Show - 03.mkv',
            relativePath: '更多/Show - 03.mkv',
            fileSize: 4096,
          ),
        );
      }
      gateway.files[''] = [
        file(name),
        if (more) file('Show - 02.mkv'),
        if (sub) dir('Subs'),
        if (inner) dir('更多'),
        for (var i = 0; i < 15; i++) dir('其他$i'),
      ];
      if (sub) {
        gateway.files['Subs'] = [file(subtitle), dir('Subs/无关'), file('Subs/Show - 04.mkv')];
      }
      if (inner) gateway.files['更多'] = [file('更多/Show - 03.mkv')];
      for (var i = 0; i < 15; i++) {
        if (mode == '旁支无权限') continue;
        gateway.files['其他$i'] = [if (mode == '嵌套同名') file('其他$i/$name')];
      }
      final result = await _pipeline(repo, gateway).syncSingleWorkDirectory('own');
      expect(result.skippedDueToError, isFalse);
      expect(result.changed, more || sub);
      final files = await repo.getVariantsByWork('own');
      expect(
        files.map((f) => f.relativePath),
        unorderedEquals([name, if (more) 'Show - 02.mkv', if (inner) '更多/Show - 03.mkv']),
      );
      expect(files.singleWhere((v) => v.id == 'v').externalSubtitles, sub ? [subtitle] : isEmpty);
      expect(gateway.roots, unorderedEquals(['', if (sub) 'Subs', if (inner) '更多']));
    });
  }
  test('文件库巡检合并多个目录的占用查询，保留字面匹配、事务可见性和超多目录的最后一项', () async {
    final root = await Directory.systemTemp.createTemp('konata-ongoing-');
    addTearDown(() => root.delete(recursive: true));
    final bundle = await KonataDatabaseBundle.openFromStorageRoot(
      PortableStorageRootService(overrideRootPath: root.path),
    );
    addTearDown(bundle.close);
    final repo = StorageScrapeRepository(bundle);
    await repo.upsertMediaSource(
      const MediaSource(id: 's', kind: MediaSourceKind.local, label: '测试', location: 'D:/测试'),
    );
    bundle.library.works.upsert(const WorkRecord(id: WorkId.trusted('own'), title: '本作'));
    bundle.library.works.upsert(const WorkRecord(id: WorkId.trusted('other'), title: '其他'));
    Future<void> add(String owner, String path) => repo.upsertMediaVariant(
      MediaVariant(id: path, workId: owner, sourceId: 's', relativePath: path, fileName: '01.mkv', fileSize: 1),
    );
    const a = r'库\甲%_\01.mkv';
    const b = '库/乙/01.mkv';
    await add('own', '库/乙/02.mkv');
    await add('other', a);
    await add('other', '库/甲00/01.mkv');
    Future<List<String>> matches() => repo.getOtherWorkPaths('s', 'own', containingAny: {'甲%_', '乙'});
    expect(await matches(), [a]);
    await repo.runInTransaction(() async {
      await add('other', b);
      expect(await matches(), unorderedEquals([a, b]));
    });
    expect(await matches(), unorderedEquals([a, b]));
    final many = {for (var i = 0; i < 1100; i++) '目录$i', '乙'};
    expect(await repo.getOtherWorkPaths('s', 'own', containingAny: many), [b]);
    expect(bundle.isCacheOpen, isFalse);
  });

  for (final mode in ['兄弟季', '范围外', '并发占用', '多根', '多根第二目录', '多根并发占用', '源根']) {
    test('$mode目录只保留本作归属，不接管兄弟作品的文件和锁', () async {
      final (:bundle, :repository) = openTestScrapeDatabase();
      final library = bundle.library;
      const source = SourceId.trusted('s');
      const own = WorkId.trusted('own');
      const sibling = WorkId.trusted('sibling');
      library.mediaSources.upsert(
        const MediaSourceRecord(id: source, label: '测试', kind: MediaSourceKind.local, location: 'D:/测试'),
      );
      library.works.upsert(const WorkRecord(id: own, title: 'Show'));
      library.works.upsert(const WorkRecord(id: sibling, title: 'Other'));
      final gateway = _Gateway();
      const parent = "动画/Show_100%'";
      final folder = switch (mode) {
        '兄弟季' => '$parent/Season 1',
        '源根' => '',
        _ => parent,
      };
      String path(String dir, String file) => dir.isEmpty ? file : '$dir/$file';
      RemoteEntry entry(String file) =>
          RemoteEntry(name: file.split('/').last, relativePath: file, isDirectory: false, size: 4096);
      void save(WorkId work, String id, String file) {
        library.mediaVariants.upsert(
          MediaVariantRecord(
            id: VariantId(id),
            workId: work,
            sourceId: source,
            fileName: file.split('/').last,
            relativePath: file,
            fileSize: 4096,
            workLocked: true,
            mappingLocked: true,
          ),
        );
      }

      for (var i = 1; i <= 3; i++) {
        final dir = mode.startsWith('多根') && i == 3 ? '多根目录' : folder;
        final file = path(dir, 'Show - 0$i.mkv');
        save(own, 'v$i', file);
        (gateway.files[dir] ??= []).add(entry(file));
      }
      final other = switch (mode) {
        '兄弟季' => '$parent/Season 2/Other.mkv',
        '范围外' => '无关目录/Other.mkv',
        '多根第二目录' || '多根并发占用' => '多根目录/Show - 04.mkv',
        _ => path(folder, 'Show - 04.mkv'),
      };
      void occupy() => save(sibling, 'locked', other.replaceAll('/', '\\'));
      if (mode.endsWith('并发占用')) {
        gateway.onList = occupy;
      } else {
        occupy();
      }
      if (mode != '兄弟季') gateway.files[other.startsWith('多根目录/') ? '多根目录' : folder]!.add(entry(other));
      final result = await _pipeline(repository, gateway).syncSingleWorkDirectory(own.value);
      expect(result.changed, isFalse);
      expect(result.skippedDueToError, mode.endsWith('并发占用'));
      expect(gateway.roots, unorderedEquals(gateway.files.keys));
      expect((await repository.getVariantsByWork(own.value)).map((v) => v.id), unorderedEquals(['v1', 'v2', 'v3']));
      final protected = (await repository.getVariantsByWork(sibling.value)).single;
      expect(protected.id, 'locked');
      expect(protected.workLocked, isTrue);
      expect(protected.mappingLocked, isTrue);
    });
  }

  test('同源十二部目录未变时仅访问各作品范围，保留所有版本', () async {
    final (:bundle, :repository) = openTestScrapeDatabase();
    const source = SourceId.trusted('s');
    final gateway = _Gateway();
    final library = bundle.library;
    library.mediaSources.upsert(
      const MediaSourceRecord(id: source, label: '测试', kind: MediaSourceKind.local, location: 'D:/测试'),
    );
    library.engine.runTransaction((tx) {
      for (var i = 0; i < 300; i++) {
        final work = WorkId('work-$i');
        library.works.upsertInTx(tx, WorkRecord(id: work, title: '作品$i'));
        final folder = '动画/作品$i';
        for (var j = 1; j <= 12; j++) {
          final filename = '作品$i - $j.mkv';
          final path = '$folder/$filename';
          library.mediaVariants.upsertInTx(
            tx,
            MediaVariantRecord(
              id: VariantId('v-$i-$j'),
              workId: work,
              sourceId: source,
              relativePath: path,
              fileName: filename,
              fileSize: 4096,
              assetKind: AssetKind.video,
            ),
          );
          if (i < 12) {
            (gateway.files[folder] ??= []).add(
              RemoteEntry(name: filename, relativePath: path, isDirectory: false, size: 4096),
            );
          }
        }
      }
    });
    final samples = <int>[];
    for (var round = 0; round <= 5; round++) {
      gateway.roots.clear();
      final pipeline = _pipeline(repository, gateway);
      final timer = Stopwatch()..start();
      final results = [for (var i = 0; i < 12; i++) await pipeline.syncSingleWorkDirectory('work-$i')];
      if (round > 0) samples.add(timer.elapsedMicroseconds);
      expect(results.every((r) => !r.changed && !r.skippedDueToError), isTrue);
      expect(gateway.roots, [for (var i = 0; i < 12; i++) '动画/作品$i']);
    }
    expect(await repository.getVariantsBySource(source.value), hasLength(3600));
    stdout.writeln('同源 3600 版本巡检 12 部无变更耗时（微秒）$samples');
  });
}
