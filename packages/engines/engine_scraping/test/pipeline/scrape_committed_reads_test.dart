import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:test/test.dart';

import '../support/test_helpers.dart';

void main() {
  for (final rollback in [true, false]) {
    for (final nested in [true, false]) {
      test('外部页面只读到${rollback ? '回滚后的旧值' : '提交后的完整数据'}，嵌套=$nested', () async {
        final db = openTestScrapeDatabase();
        final scanner = db.repository;
        final user = StorageScrapeRepository(db.bundle);
        const src = MediaSource(
          id: 's',
          kind: MediaSourceKind.local,
          label: '原来源',
          location: 'D:/模拟',
        );
        const work = Work(id: 'a', title: '原作品');
        const ep = Episode(
          id: 'e',
          workId: 'a',
          seasonNumber: 1,
          episodeNumber: 1,
          title: '原集名',
        );
        const file = MediaVariant(
          id: 'v',
          workId: 'a',
          episodeId: 'e',
          sourceId: 's',
          relativePath: '剧/01.mkv',
          fileName: '01.mkv',
          fileSize: 100,
        );
        await user.upsertMediaSource(src);
        await user.upsertWork(work);
        await user.upsertEpisode(ep);
        await user.upsertMediaVariant(file);
        final entered = Completer<void>();
        final release = Completer<void>();
        Future<void> scan() async {
          await scanner.upsertWork(work.copyWith(title: '最新作品'));
          await user.upsertMediaSource(src.copyWith(label: '最新来源'));
          await scanner.upsertEpisode(ep.copyWith(title: '新集名'));
          await scanner.upsertMediaVariant(file.copyWith(fileSize: 200));
          await scanner.addIgnoredFolder('s', '增加');
          expect((await user.findWorkById('a'))?.title, '最新作品');
          entered.complete();
          await release.future;
          await scanner.upsertWork(work.copyWith(title: '最终作品'));
          if (rollback) throw StateError('撤销扫描');
        }

        final first = scanner.runInTransaction(() async {
          if (nested) {
            await scanner.runInTransaction(scan);
          } else {
            await scan();
          }
        });
        await entered.future;
        var early = false;
        final reads =
            Future.wait<Object?>([
              user.findWorkById('a'),
              user.getAllWorks(),
              user.getVariantsByWork('a'),
              user.findVariantById('v'),
              user.getAllVariants(),
              user.getVariantsBySource('s'),
              user.getAllEpisodes(),
              user.getEpisodesByWork('a'),
              user.getEpisodesByWorkIds(['a']),
              user.findSourceById('s'),
              user.getMediaSources(),
              user.getIgnoredFolders('s'),
            ]).then((value) {
              early = !release.isCompleted;
              return value;
            });
        await Future<void>.delayed(Duration.zero);
        release.complete();
        if (rollback) {
          await expectLater(first, throwsStateError);
        } else {
          await first;
        }
        final data = await reads;
        for (final v in [(data[0] as Work?)!, (data[1] as List<Work>).single]) {
          expect(v.title, rollback ? '原作品' : '最终作品');
        }
        for (final v in [
          for (final k in [2, 4, 5]) (data[k] as List<MediaVariant>).single,
          data[3] as MediaVariant,
        ]) {
          expect(v.fileSize, rollback ? 100 : 200);
        }
        for (final k in [6, 7, 8]) {
          expect(
            (data[k] as List<Episode>).single.title,
            rollback ? '原集名' : '新集名',
          );
        }
        for (final v in [
          data[9] as MediaSource,
          (data[10] as List<MediaSource>).single,
        ]) {
          expect(v.label, rollback ? '原来源' : '最新来源');
        }
        expect(data[11], rollback ? isEmpty : ['增加']);
        expect(early, isFalse);
      }, timeout: const Timeout(Duration(seconds: 6)));
    }
  }

  for (final rollback in [true, false]) {
    for (final mode in ['创建订阅', '在途通知', '取消订阅']) {
      test('$mode发生在扫描事务期间，只发布${rollback ? '回滚后的旧值' : '提交的最终值'}', () async {
        final db = openTestScrapeDatabase();
        final repo = db.repository;
        final lib = db.bundle.library.engine;
        const work = Work(id: 'w', title: '原作品');
        await repo.upsertWork(work);
        await Future<void>.delayed(Duration.zero);
        final reads = <String>[];
        final snapshots = <String>[];
        StreamSubscription<String>? sub;
        void listen() {
          sub = lib
              .watchQuery<String>(
                tables: const {'works'},
                query: (db) {
                  final value =
                      db
                              .select("SELECT title FROM works WHERE id='w'")
                              .single['title']
                          as String;
                  reads.add(value);
                  return value;
                },
              )
              .listen(snapshots.add);
        }

        if (mode == '在途通知') {
          listen();
          await Future<void>.delayed(Duration.zero);
          reads.clear();
          snapshots.clear();
        }
        final entered = Completer<void>();
        final release = Completer<void>();
        final first = repo.runInTransaction(() async {
          await repo.upsertWork(work.copyWith(title: '中间状态'));
          entered.complete();
          await release.future;
          await repo.upsertWork(work.copyWith(title: '最终'));
          if (rollback) throw StateError('撤销扫描');
        });
        await entered.future;
        if (mode == '在途通知') {
          lib.changeBus.notifyTables({'works'});
        } else {
          listen();
        }
        await Future<void>.delayed(Duration.zero);
        if (mode == '取消订阅') await sub!.cancel();
        release.complete();
        if (rollback) {
          await expectLater(first, throwsStateError);
        } else {
          await first;
        }
        await Future<void>.delayed(Duration.zero);
        await sub!.cancel();
        if (mode == '取消订阅') {
          expect(reads, isEmpty);
          expect(snapshots, isEmpty);
        } else {
          expect(reads, isNotEmpty);
          expect(reads, everyElement(rollback ? '原作品' : '最终'));
          expect(snapshots, reads);
        }
      });
    }
  }
}
