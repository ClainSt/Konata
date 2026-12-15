import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/diagnostics_runtime_bridge.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  for (final rollback in [false, true]) {
    test('诊断统计只包含已提交的有效作品与来源，回滚 $rollback', () async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final store = DiagnosticLogStore();
      final client = KonataHttpClient(config: const KonataNetworkConfig());
      addTearDown(client.close);
      final bridge = HostDiagnosticsRuntimeBridge(
        diagnosticLog: store,
        databases: db,
        httpClient: client,
        uiSnapshotProvider: () => const {},
      );
      addTearDown(bridge.dispose);
      Future<Map<String, String>> counts() async {
        final sections = await store.collectRuntimeSnapshot();
        return sections.singleWhere((s) => s.id == 'library_db').entries;
      }

      const none = {
        'sourcesCount': '0',
        'worksTotal': '0',
        'worksMatched': '0',
        'worksNeedsReview': '0',
      };
      expect(await counts(), none);
      for (final gone in [false, true]) {
        db.library.mediaSources.upsert(
          MediaSourceRecord(
            id: SourceId.trusted('src-$gone'),
            kind: MediaSourceKind.local,
            label: '模拟源',
            location: 'fixture',
            deletedAtMs: gone ? 12 : null,
          ),
        );
        for (final status in [
          ScrapeStatus.matched,
          ScrapeStatus.needsReview,
          ScrapeStatus.unmatched,
        ]) {
          db.library.works.upsert(
            WorkRecord(
              id: WorkId.trusted('w-$status-$gone'),
              title: '作品',
              scrapeStatus: status,
              deletedAtMs: gone ? 10 : null,
            ),
          );
        }
      }
      const original = {
        'sourcesCount': '1',
        'worksTotal': '3',
        'worksMatched': '1',
        'worksNeedsReview': '1',
      };
      expect(await counts(), original);
      final repo = StorageScrapeRepository(db);
      final entered = Completer<void>();
      final finish = Completer<void>();
      final writing = repo.runInTransaction(() async {
        await repo.upsertWork(const Work(id: 'added', title: '新作品'));
        entered.complete();
        await finish.future;
        if (rollback) throw StateError('撤回');
      });
      final completed = rollback
          ? expectLater(writing, throwsStateError)
          : writing;
      await entered.future;
      bool ready = false;
      final during = counts().whenComplete(() => ready = true);
      await Future<void>.delayed(Duration.zero);
      final premature = ready;
      finish.complete();
      await completed;
      final expected = {...original, if (!rollback) 'worksTotal': '4'};
      expect(await during, expected);
      expect(premature, isFalse);
      expect(await counts(), expected);
    });
  }
}
