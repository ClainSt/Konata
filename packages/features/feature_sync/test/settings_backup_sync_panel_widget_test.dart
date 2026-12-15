import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:feature_sync/feature_sync.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

final class _RecoverableVault implements SecureStoragePort {
  final _delegate = InMemorySecureStorage();
  bool unavailable = false;
  final unreadable = <String>{};
  bool failDelete = false;
  int mutations = 0;
  Completer<void>? writeEntered;
  Completer<void>? writeBarrier;

  @override
  Future<String?> read(String key) async {
    if (unavailable || unreadable.contains(key)) {
      throw StateError('fixture-sensitive-native-detail');
    }
    return _delegate.read(key);
  }

  @override
  Future<void> write(String key, String? value) async {
    mutations++;
    final entered = writeEntered;
    if (entered != null && !entered.isCompleted) entered.complete();
    await writeBarrier?.future;
    await _delegate.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    mutations++;
    if (failDelete) throw StateError('fixture-native-cleanup-detail');
    await _delegate.delete(key);
    unreadable.remove(key);
  }

  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) =>
      _delegate.readAllWithPrefix(prefix);
}

final class _RecordingBackupFilePort implements BackupFilePort {
  String? pathToPick;
  String? pathToSave = r'C:\virtual\exported_backup.konata';
  String? lastSavedFileName;
  Uint8List? lastSavedBytes;

  @override
  Future<String?> pickBackupFile({
    String? dialogTitle,
    List<String> allowedExtensions = const <String>['konata', 'json'],
  }) async {
    return pathToPick;
  }

  @override
  Future<String?> saveFile({
    required String fileName,
    required Uint8List bytes,
    String? dialogTitle,
  }) async {
    lastSavedFileName = fileName;
    lastSavedBytes = bytes;
    return pathToSave;
  }
}

final class _FakeWidgetExtraSlice
    implements SyncSliceContributor<List<Map<String, Object?>>> {
  final Map<String, Map<String, Object?>> entries =
      <String, Map<String, Object?>>{};

  @override
  String get sliceId => 'lyric_overrides_slice';

  @override
  String get displayName => '歌词人工修正';

  @override
  int get schemaVersion => 1;

  @override
  Future<SyncSlicePayload> exportSlice({required String localDeviceId}) async {
    return SyncSlicePayload(
      sliceId: sliceId,
      schemaVersion: schemaVersion,
      exportedAtMs: 1000,
      sourceDeviceId: localDeviceId,
      data: <String, Object?>{'items': entries.values.toList(growable: false)},
    );
  }

  @override
  SyncMergePlan<List<Map<String, Object?>>> planMerge({
    required SyncSlicePayload local,
    required SyncSlicePayload remote,
  }) {
    final remoteList = (remote.data['items'] as List<Object?>?) ?? const [];
    final localMap = <String, Object?>{
      for (final item in ((local.data['items'] as List<Object?>?) ?? const []))
        if (item is Map) item['id'].toString(): item,
    };
    final updates = <Map<String, Object?>>[];
    for (final raw in remoteList) {
      if (raw is! Map) continue;
      final item = SyncSanitizer.coerceStringKeyMap(raw);
      if (!localMap.containsKey(item['id'].toString())) {
        updates.add(item);
      }
    }
    return SyncMergePlan<List<Map<String, Object?>>>(
      sliceId: sliceId,
      insertCount: updates.length,
      updateCount: 0,
      deleteCount: 0,
      skippedCount: 0,
      planData: List<Map<String, Object?>>.unmodifiable(updates),
    );
  }

  @override
  SyncApplyCompletion applyMergePlan(
    SyncTransactionContext tx,
    SyncMergePlan<List<Map<String, Object?>>> plan,
  ) {
    for (final item in plan.planData) {
      entries[item['id'].toString()] = item;
    }
    return SyncApplyCompletion.completed;
  }
}

final class _WidgetFakeWebDavServer {
  Completer<void>? firstRequest;
  int manifestReads = 0;
  final Map<String, Uint8List> files = <String, Uint8List>{};

  http.Client createClient() => _WidgetFakeHttpClient(this);
}

final class _WidgetFakeHttpClient extends http.BaseClient {
  _WidgetFakeHttpClient(this._server);
  final _WidgetFakeWebDavServer _server;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final method = request.method.toUpperCase();
    final path = request.url.path;
    if (method == 'GET' && path.endsWith('/manifest.json')) {
      _server.manifestReads++;
      if (_server.manifestReads == 1) await _server.firstRequest?.future;
    }
    if (method == 'MKCOL') {
      return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 201);
    }
    if (method == 'GET') {
      final data = _server.files[path];
      if (data == null) {
        return http.StreamedResponse(
          Stream<List<int>>.value(const <int>[]),
          404,
        );
      }
      return http.StreamedResponse(
        Stream<List<int>>.value(data),
        200,
        contentLength: data.length,
        headers: {'etag': '"${base64Encode(data)}"'},
      );
    }
    if (method == 'DELETE') {
      _server.files.remove(path);
      return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 204);
    }
    if (method == 'PUT') {
      final body = await request.finalize().toBytes();
      final previous = _server.files[path];
      final ifMatch = request.headers['if-match'];
      if (ifMatch != null &&
          (previous == null || ifMatch != '"${base64Encode(previous)}"')) {
        return http.StreamedResponse(
          Stream<List<int>>.value(const <int>[]),
          412,
        );
      }
      if (request.headers['if-none-match'] == '*' && previous != null) {
        return http.StreamedResponse(
          Stream<List<int>>.value(const <int>[]),
          412,
        );
      }
      _server.files[path] = Uint8List.fromList(body);
      return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 201);
    }
    return http.StreamedResponse(Stream<List<int>>.value(const <int>[]), 405);
  }
}

Widget _wrapForTest({
  required Widget child,
  required KonataToastController toastController,
  required FeatureSyncDependencies dependencies,
  bool isDark = true,
}) {
  final themeData = isDark ? KonataTheme.darkTheme() : KonataTheme.lightTheme();
  return ProviderScope(
    overrides: [
      featureSyncDependenciesProvider.overrideWithValue(dependencies),
    ],
    child: KonataToastScope(
      controller: toastController,
      child: KonataBottomClearanceScope(
        bottomClearance: 0,
        child: MaterialApp(
          theme: themeData,
          home: Scaffold(
            body: Stack(
              children: <Widget>[
                child,
                KonataToastViewport(controller: toastController),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

void main() {
  group('featureSyncManifest 与 SettingsBackupSyncPanel 组件测试', () {
    test('featureSyncManifest 正确声明设置入口与三个内置同步切片', () {
      expect(featureSyncManifest.id, 'feature_sync');
      expect(featureSyncManifest.settingsSections, hasLength(1));
      expect(featureSyncManifest.settingsSections.single.id, 'backup_sync');
      expect(
        featureSyncManifest.syncSlices.map((s) => s.sliceId),
        equals(<String>[
          'prefs_slice',
          'playback_history_slice',
          'library_catalog_slice',
        ]),
      );
    });

    test('安全存储读取异常不是空密码，恢复后保留原配置与凭据', () async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final vault = _RecoverableVault();
      final repo = WebDavSyncConfigRepository(
        scopedPrefs: ScopedPrefsStore(db.userState),
        secureStorage: vault,
      );
      await repo.save(
        const WebDavSyncConfig(
          enabled: true,
          baseUrl: 'https://dav.example.com/root',
          username: 'fixture',
          password: 'fixture-secret',
        ),
      );
      final mutations = vault.mutations;
      vault.unavailable = true;
      await expectLater(
        repo.load(),
        throwsA(
          isA<WebDavCredentialReadException>()
              .having((error) => error.cause, '原始异常', isA<StateError>())
              .having(
                (error) => error.toString(),
                '脱敏提示',
                allOf(
                  contains('安全存储'),
                  isNot(contains('fixture-sensitive-native-detail')),
                ),
              ),
        ),
      );
      expect(vault.mutations, mutations);
      vault.unavailable = false;
      expect((await repo.load()).password, 'fixture-secret');
    });

    testWidgets('凭据读取失败阻断云同步与保存，保留本地备份并允许重试', (tester) async {
      tester.view.physicalSize = const Size(1024, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final prefs = ScopedPrefsStore(db.userState);
      final vault = _RecoverableVault();
      final repo = WebDavSyncConfigRepository(
        scopedPrefs: prefs,
        secureStorage: vault,
      );
      await repo.save(
        const WebDavSyncConfig(
          enabled: true,
          baseUrl: 'https://dav.example.com/root',
          username: 'fixture',
          password: 'fixture-secret',
          autoSyncOnStartup: true,
          autoSyncOnPlaybackStop: false,
          autoSyncIntervalMinutes: 0,
        ),
      );
      final mutations = vault.mutations;
      vault.unavailable = true;
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      final server = _WidgetFakeWebDavServer();
      final log = DiagnosticLogStore();
      var requests = 0;
      await tester.pumpWidget(
        _wrapForTest(
          toastController: toast,
          dependencies: FeatureSyncDependencies(
            databases: db,
            scopedPrefs: prefs,
            secureStorage: vault,
            diagnosticLog: log,
            httpClientFactory: (_) {
              requests++;
              return server.createClient();
            },
          ),
          child: const SettingsBackupSyncPanel(),
        ),
      );
      await tester.pumpAndSettle();
      expect(requests, 0);
      expect(vault.mutations, mutations);
      expect(find.byKey(const Key('webdav_save_button')), findsNothing);
      expect(find.byKey(const Key('webdav_sync_now_button')), findsNothing);
      expect(find.byKey(const Key('webdav_password_field')), findsNothing);
      expect(find.textContaining('安全存储'), findsOneWidget);
      expect(
        find.textContaining('fixture-sensitive-native-detail'),
        findsNothing,
      );
      expect(
        tester
            .widget<KonataPillButton>(
              find.byKey(const Key('export_konata_button')),
            )
            .onPressed,
        isNotNull,
      );
      final controller = ProviderScope.containerOf(
        tester.element(find.byType(SettingsBackupSyncPanel)),
      ).read(syncBackupControllerProvider);
      expect(controller.state.isInitialized, isTrue);
      expect(controller.state.webDavConfigAvailable, isFalse);
      const draft = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://dav.example.com/root',
      );
      await expectLater(
        controller.saveWebDavConfig(draft),
        throwsA(isA<WebDavSyncException>()),
      );
      await expectLater(
        controller.testWebDavConnection(draft),
        throwsA(isA<WebDavSyncException>()),
      );
      expect(
        await controller.syncNow(draftConfig: draft, silent: true),
        isNull,
      );
      controller.notifyPlaybackStopped();
      await tester.pumpAndSettle();
      expect(requests, 0);
      expect(vault.mutations, mutations);
      final diagnostic = await log.buildJsonBundle();
      expect(diagnostic, contains('sync.webdav.config.read_failed'));
      expect(diagnostic, isNot(contains('fixture-sensitive-native-detail')));
      expect(diagnostic, isNot(contains('fixture-secret')));
      vault.unavailable = false;
      final retry = find.byKey(const Key('webdav_retry_config_button'));
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      final password = tester.widget<KonataSoftTextField>(
        find.byKey(const Key('webdav_password_field')),
      );
      expect(password.controller!.text, 'fixture-secret');
      expect(controller.state.webDavConfigAvailable, isTrue);
      expect(controller.state.webDavConfigError, isNull);
      expect(controller.state.lastErrorMessage, isNull);
      expect(find.byKey(const Key('webdav_save_button')), findsOneWidget);
      expect(vault.mutations, mutations);
      expect(requests, 0);
      expect(tester.takeException(), isNull);

      // 单槽损坏时通过界面明确恢复，取消清除不修改原配置。
      final row = db.userState.scopedPrefs.findByNamespace('sync_webdav')!;
      final activeKey =
          (jsonDecode(row.payloadJson) as Map)['credentialKey'] as String;
      vault.unreadable.add(activeKey);
      await expectLater(
        controller.saveWebDavConfig(controller.state.webDavConfig),
        throwsA(isA<WebDavCredentialReadException>()),
      );
      await tester.pumpAndSettle();
      expect(controller.state.webDavCredentialUnavailable, isTrue);
      final clear = find.text('清除密码');
      await tester.ensureVisible(clear);
      await tester.tap(clear);
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消').last);
      await tester.pumpAndSettle();
      expect(vault.mutations, mutations);
      final replacement = find.descendant(
        of: find.byKey(const Key('webdav_recovery_password_field')),
        matching: find.byType(EditableText),
      );
      await tester.ensureVisible(replacement);
      await tester.enterText(replacement, 'replacement-fixture');
      final save = find.text('保存新密码');
      await tester.ensureVisible(save);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(controller.state.webDavConfigAvailable, isTrue);
      expect(
        controller.state.webDavConfig.baseUrl,
        'https://dav.example.com/root',
      );
      expect(controller.state.webDavConfig.username, 'fixture');
      expect(controller.state.webDavConfig.password, 'replacement-fixture');
      expect(vault.mutations, mutations + 2);
      expect(requests, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('健康配置启动自动同步一次，重读不重复启动', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final prefs = ScopedPrefsStore(db.userState);
      final vault = _RecoverableVault();
      final repo = WebDavSyncConfigRepository(
        scopedPrefs: prefs,
        secureStorage: vault,
      );
      await repo.save(
        const WebDavSyncConfig(
          enabled: true,
          baseUrl: 'https://dav.example.com/root',
          password: 'fixture-secret',
          autoSyncOnStartup: true,
        ),
      );
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      final server = _WidgetFakeWebDavServer();
      var requests = 0;
      await tester.pumpWidget(
        _wrapForTest(
          toastController: toast,
          dependencies: FeatureSyncDependencies(
            databases: db,
            scopedPrefs: prefs,
            secureStorage: vault,
            httpClientFactory: (_) {
              requests++;
              return server.createClient();
            },
          ),
          child: const SettingsBackupSyncPanel(),
        ),
      );
      await tester.pumpAndSettle();
      final controller = ProviderScope.containerOf(
        tester.element(find.byType(SettingsBackupSyncPanel)),
      ).read(syncBackupControllerProvider);
      expect(controller.state.webDavConfigAvailable, isTrue);
      expect(requests, greaterThan(0));
      expect(controller.state.lastWebDavSyncAtMs, isNotNull);
      expect(controller.state.isBusy, isFalse);
      final completedRequests = requests;
      await controller.retryWebDavConfig();
      await controller.initialize(triggerStartupAutoSync: true);
      await tester.pumpAndSettle();
      expect(requests, completedRequests);
      expect(tester.takeException(), isNull);
    });

    testWidgets('已加载配置被其他仓储替换后禁止旧表单保存与网络操作', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final prefs = ScopedPrefsStore(db.userState);
      final vault = _RecoverableVault();
      final repo = WebDavSyncConfigRepository(
        scopedPrefs: prefs,
        secureStorage: vault,
      );
      const old = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://dav.example.com/old',
        password: 'old-fixture-secret',
      );
      await repo.save(old);
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      final server = _WidgetFakeWebDavServer();
      var requests = 0;
      await tester.pumpWidget(
        _wrapForTest(
          toastController: toast,
          dependencies: FeatureSyncDependencies(
            databases: db,
            scopedPrefs: prefs,
            secureStorage: vault,
            httpClientFactory: (_) {
              requests++;
              return server.createClient();
            },
          ),
          child: const SettingsBackupSyncPanel(),
        ),
      );
      await tester.pumpAndSettle();
      final controller = ProviderScope.containerOf(
        tester.element(find.byType(SettingsBackupSyncPanel)),
      ).read(syncBackupControllerProvider);
      final winner = old.copyWith(baseUrl: 'https://other.example.com/new');
      for (final operation in ['save', 'test', 'sync']) {
        await repo.save(winner);
        final mutations = vault.mutations;
        if (operation == 'save') {
          await expectLater(
            controller.saveWebDavConfig(old),
            throwsA(isA<WebDavConfigSaveException>()),
          );
        } else if (operation == 'test') {
          await expectLater(
            controller.testWebDavConnection(old),
            throwsA(isA<WebDavConfigSaveException>()),
          );
        } else {
          expect(await controller.syncNow(silent: true), isNull);
        }
        expect(requests, 0);
        expect(vault.mutations, mutations);
        expect(controller.state.webDavConfigAvailable, isFalse);
        expect((await repo.load()).baseUrl, winner.baseUrl);
        await controller.retryWebDavConfig();
        expect(controller.state.webDavConfig.baseUrl, winner.baseUrl);
        await repo.save(old);
        // 重新加载后再次制造另一次已发布配置变更。
        await controller.syncNow(silent: true);
        expect(controller.state.webDavConfigAvailable, isFalse);
        await controller.retryWebDavConfig();
        expect(controller.state.webDavConfig.baseUrl, old.baseUrl);
      }
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('停播后切换服务器不会把旧事件发送到新地址', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final prefs = ScopedPrefsStore(db.userState);
      final vault = _RecoverableVault();
      final repo = WebDavSyncConfigRepository(
        scopedPrefs: prefs,
        secureStorage: vault,
      );
      const old = WebDavSyncConfig(
        enabled: true,
        autoSyncOnPlaybackStop: true,
        autoSyncOnStartup: false,
        autoSyncIntervalMinutes: 0,
        baseUrl: 'https://dav.example.com/old',
        password: 'old-fixture-secret',
      );
      await repo.save(old);
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      final server = _WidgetFakeWebDavServer();

      await tester.pumpWidget(
        _wrapForTest(
          toastController: toast,
          dependencies: FeatureSyncDependencies(
            databases: db,
            scopedPrefs: prefs,
            secureStorage: vault,
            httpClientFactory: (_) {
              return server.createClient();
            },
          ),
          child: const SettingsBackupSyncPanel(),
        ),
      );
      await tester.pumpAndSettle();
      final controller = ProviderScope.containerOf(
        tester.element(find.byType(SettingsBackupSyncPanel)),
      ).read(syncBackupControllerProvider);
      controller.notifyPlaybackStopped();
      await controller.saveWebDavConfig(
        old.copyWith(baseUrl: 'https://new.example.com/new'),
      );
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(server.manifestReads, 0);
      controller.notifyPlaybackStopped();
      await tester.pump(const Duration(seconds: 3));
      await tester.pumpAndSettle();
      expect(server.manifestReads, 1);
    });
    testWidgets('停播上传在忙碌操作结束后执行一次', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final prefs = ScopedPrefsStore(db.userState);
      final vault = _RecoverableVault();
      final repo = WebDavSyncConfigRepository(
        scopedPrefs: prefs,
        secureStorage: vault,
      );
      const old = WebDavSyncConfig(
        enabled: true,
        autoSyncOnPlaybackStop: true,
        autoSyncOnStartup: false,
        autoSyncIntervalMinutes: 0,
        baseUrl: 'https://dav.example.com/old',
        password: 'old-fixture-secret',
      );
      await repo.save(old);
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      final server = _WidgetFakeWebDavServer();

      await tester.pumpWidget(
        _wrapForTest(
          toastController: toast,
          dependencies: FeatureSyncDependencies(
            databases: db,
            scopedPrefs: prefs,
            secureStorage: vault,
            httpClientFactory: (_) {
              return server.createClient();
            },
          ),
          child: const SettingsBackupSyncPanel(),
        ),
      );
      await tester.pumpAndSettle();
      final controller = ProviderScope.containerOf(
        tester.element(find.byType(SettingsBackupSyncPanel)),
      ).read(syncBackupControllerProvider);
      final gate = Completer<void>();
      server.firstRequest = gate;
      final pending = controller.syncNow();
      await tester.pump();
      expect(server.manifestReads, 1);
      await expectLater(
        controller.restoreBackupBytes(
          Uint8List(0),
          selectedSliceIds: {PlaybackHistorySyncSlice.id},
        ),
        throwsA(isA<WebDavSyncException>()),
      );
      expect(controller.state.isSyncingWebDav, isTrue);
      controller.notifyPlaybackStopped();
      controller.notifyPlaybackStopped();
      await tester.pump(const Duration(seconds: 3));
      expect(server.manifestReads, 1);
      gate.complete();
      await tester.pump();
      await pending;
      await tester.pumpAndSettle();
      expect(server.manifestReads, 2);
    });

    testWidgets('配置发布挂起时阻止旧配置自动同步和重复操作', (tester) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final prefs = ScopedPrefsStore(db.userState);
      final vault = _RecoverableVault();
      final repo = WebDavSyncConfigRepository(
        scopedPrefs: prefs,
        secureStorage: vault,
      );
      const old = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://dav.example.com/old',
        password: 'old-fixture-secret',
      );
      await repo.save(old);
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      final server = _WidgetFakeWebDavServer();
      var requests = 0;
      await tester.pumpWidget(
        _wrapForTest(
          toastController: toast,
          dependencies: FeatureSyncDependencies(
            databases: db,
            scopedPrefs: prefs,
            secureStorage: vault,
            httpClientFactory: (_) {
              requests++;
              return server.createClient();
            },
          ),
          child: const SettingsBackupSyncPanel(),
        ),
      );
      await tester.pumpAndSettle();
      final controller = ProviderScope.containerOf(
        tester.element(find.byType(SettingsBackupSyncPanel)),
      ).read(syncBackupControllerProvider);
      final entered = Completer<void>();
      final barrier = Completer<void>();
      vault.writeEntered = entered;
      vault.writeBarrier = barrier;
      final next = old.copyWith(
        baseUrl: 'https://other.example.com/new',
        password: 'new-fixture-secret',
      );
      final pending = controller.saveWebDavConfig(next);
      try {
        await entered.future;
        expect(await controller.syncNow(silent: true), isNull);
        await expectLater(
          controller.testWebDavConnection(old),
          throwsA(isA<WebDavSyncException>()),
        );
        expect(controller.state.isBusy, isTrue);
        expect(requests, 0);
      } finally {
        barrier.complete();
        await pending;
        vault.writeBarrier = null;
        vault.writeEntered = null;
      }
      await tester.pumpAndSettle();
      expect(controller.state.webDavConfig.baseUrl, next.baseUrl);
      expect(controller.state.webDavConfig.password, next.password);
      expect(controller.state.isBusy, isFalse);
      expect(requests, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('已提交的新配置清理旧凭据失败，控制器停用旧配置直到重读成功', (tester) async {
      tester.view.physicalSize = const Size(1024, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final prefs = ScopedPrefsStore(db.userState);
      final vault = _RecoverableVault();
      final repo = WebDavSyncConfigRepository(
        scopedPrefs: prefs,
        secureStorage: vault,
      );
      const original = WebDavSyncConfig(
        enabled: true,
        baseUrl: 'https://dav.example.com/old',
        password: 'old-fixture-secret',
      );
      await repo.save(original);
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      final log = DiagnosticLogStore();
      final server = _WidgetFakeWebDavServer();
      var requests = 0;
      await tester.pumpWidget(
        _wrapForTest(
          toastController: toast,
          dependencies: FeatureSyncDependencies(
            databases: db,
            scopedPrefs: prefs,
            secureStorage: vault,
            diagnosticLog: log,
            httpClientFactory: (_) {
              requests++;
              return server.createClient();
            },
          ),
          child: const SettingsBackupSyncPanel(),
        ),
      );
      await tester.pumpAndSettle();
      final controller = ProviderScope.containerOf(
        tester.element(find.byType(SettingsBackupSyncPanel)),
      ).read(syncBackupControllerProvider);
      expect(controller.state.webDavConfigAvailable, isTrue);
      final next = original.copyWith(
        baseUrl: 'https://other.example.com/new',
        password: 'new-fixture-secret',
      );
      vault.failDelete = true;
      await expectLater(
        controller.syncNow(draftConfig: next),
        throwsA(isA<WebDavConfigSaveException>()),
      );
      await tester.pumpAndSettle();
      expect(controller.state.webDavConfigAvailable, isFalse);
      expect(controller.state.isSyncingWebDav, isFalse);
      expect(find.textContaining('旧凭据清理失败'), findsOneWidget);
      expect(find.byKey(const Key('webdav_sync_now_button')), findsNothing);
      expect(await controller.syncNow(silent: true), isNull);
      expect(requests, 0);
      final diagnostic = await log.buildJsonBundle();
      expect(diagnostic, contains('sync.webdav.config.read_failed'));
      expect(diagnostic, isNot(contains('fixture-native-cleanup-detail')));
      expect(diagnostic, isNot(contains('old-fixture-secret')));
      expect(diagnostic, isNot(contains('new-fixture-secret')));
      vault.failDelete = false;
      final retry = find.byKey(const Key('webdav_retry_config_button'));
      await tester.ensureVisible(retry);
      await tester.tap(retry);
      await tester.pumpAndSettle();
      expect(controller.state.webDavConfigAvailable, isTrue);
      expect(controller.state.webDavConfig.baseUrl, next.baseUrl);
      expect(controller.state.webDavConfig.password, next.password);
      expect(controller.state.lastErrorMessage, isNull);
      expect(controller.state.webDavConfigError, isNull);
      expect(
        tester
            .widget<KonataSoftTextField>(
              find.byKey(const Key('webdav_url_field')),
            )
            .controller!
            .text,
        next.baseUrl,
      );
      expect(
        tester
            .widget<KonataSoftTextField>(
              find.byKey(const Key('webdav_password_field')),
            )
            .controller!
            .text,
        next.password,
      );
      expect(
        (await vault.readAllWithPrefix(
          WebDavSyncConfigRepository.passwordSecretKey,
        )).values,
        ['new-fixture-secret'],
      );
      expect(requests, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('多端视口与明暗主题（1440x900 / 1024x700 / 390x780 / 844x390）零溢出渲染', (
      tester,
    ) async {
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final prefs = ScopedPrefsStore(db.userState);
      final secure = InMemorySecureStorage();
      final extra = _FakeWidgetExtraSlice();

      final cases = <({Size size, bool dark})>[
        (size: const Size(1440, 900), dark: true),
        (size: const Size(1024, 700), dark: false),
        (size: const Size(390, 780), dark: true),
        (size: const Size(844, 390), dark: false),
      ];

      for (final item in cases) {
        tester.view.physicalSize = item.size;
        tester.view.devicePixelRatio = 1.0;

        final toastCtrl = KonataToastController();
        await tester.pumpWidget(
          _wrapForTest(
            toastController: toastCtrl,
            isDark: item.dark,
            dependencies: FeatureSyncDependencies(
              databases: db,
              scopedPrefs: prefs,
              secureStorage: secure,
              extraSlices: <SyncSliceContributor<Object?>>[extra],
            ),
            child: const SingleChildScrollView(
              padding: EdgeInsets.symmetric(
                horizontal: KonataAdaptiveTokens.horizontalInset,
              ),
              child: SettingsBackupSyncPanel(embedded: true),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final cards = find.byType(KonataSurfaceCard);
        expect(cards, findsNWidgets(2));
        for (final card in [cards.first, cards.last]) {
          expect(
            tester.getTopLeft(card).dx,
            closeTo(KonataAdaptiveTokens.horizontalInset, 0.1),
          );
          expect(
            tester.getSize(card).width,
            closeTo(
              item.size.width - 2 * KonataAdaptiveTokens.horizontalInset,
              0.1,
            ),
          );
        }
        expect(
          find.descendant(
            of: find.byType(SettingsBackupSyncPanel),
            matching: find.byType(SingleChildScrollView),
          ),
          findsNothing,
        );
        expect(find.textContaining('本机设备：'), findsNothing);
        final items = find.byKey(const Key('webdav_sync_items'));
        expect(
          find.descendant(of: items, matching: find.byType(KonataPillButton)),
          findsNothing,
        );
        expect(
          find.descendant(
            of: items,
            matching: find.byIcon(Icons.chevron_right_rounded),
          ),
          findsOneWidget,
        );
        await tester.ensureVisible(items);
        await tester.tap(
          find.descendant(of: items, matching: find.text('同步项目')),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('webdav_items_confirm')), findsOneWidget);
        await tester.tap(find.byKey(const Key('webdav_items_cancel')));
        await tester.pumpAndSettle();

        expect(find.text('创建备份与恢复'), findsOneWidget);
        expect(find.text('WebDAV 同步'), findsOneWidget);
        expect(find.text('歌词人工修正'), findsNothing);
        expect(tester.takeException(), isNull);
        toastCtrl.dispose();
      }
      tester.view.reset();
    });

    testWidgets('交互覆盖：选择性导出 .konata、干跑预览弹窗确认恢复、以及 WebDAV 凭据存储与立即同步', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      // 构造远端设备 A 的一份待导入归档（包含偏好、媒体库与自定义歌词修正切片）。
      final sourceDb = KonataDatabaseBundle.openInMemory();
      addTearDown(sourceDb.close);
      final sourcePrefs = ScopedPrefsStore(sourceDb.userState);
      const appearanceSlice = TypedPrefsSlice<Map<String, Object?>>(
        namespace: 'appearance',
        schemaVersion: 1,
        syncPolicy: SyncPolicy.portable,
        defaultValue: <String, Object?>{},
        encode: _identityEncode,
        decode: _identityDecode,
      );
      sourcePrefs.write(appearanceSlice, <String, Object?>{
        'themeMode': 'dark',
      });
      sourceDb.library.works.upsert(
        WorkRecord(id: WorkId('w-import'), title: '白箱', updatedAtMs: 5000),
      );
      final sourceExtra = _FakeWidgetExtraSlice();
      sourceExtra.entries['ovr-1'] = <String, Object?>{
        'id': 'ovr-1',
        'line': '第 1 行校对',
      };
      final sourceService = KonataBackupService(
        databases: sourceDb,
        scopedPrefs: sourcePrefs,
        deviceStore: SyncDeviceStore(sourceDb.userState.syncMeta),
        extraSlices: <SyncSliceContributor<Object?>>[sourceExtra],
      );
      final incomingArchiveBytes = await sourceService.exportArchiveBytes();

      // 本地目标设备 B 容器配置。
      final targetDb = KonataDatabaseBundle.openInMemory();
      addTearDown(targetDb.close);
      final targetPrefs = ScopedPrefsStore(targetDb.userState);
      final secureStorage = InMemorySecureStorage();
      final eventBus = InMemoryDomainEventBus();
      addTearDown(eventBus.dispose);
      final localExtra = _FakeWidgetExtraSlice();
      final filePort = _RecordingBackupFilePort()
        ..pathToPick = '/virtual/import_sample.konata';
      final fakeWebDavServer = _WidgetFakeWebDavServer();
      final toastCtrl = KonataToastController();
      addTearDown(toastCtrl.dispose);

      final events = <SyncCompletedEvent>[];
      final sub = eventBus.stream.listen((e) {
        if (e is SyncCompletedEvent) events.add(e);
      });
      addTearDown(sub.cancel);

      await tester.pumpWidget(
        _wrapForTest(
          toastController: toastCtrl,
          dependencies: FeatureSyncDependencies(
            databases: targetDb,
            scopedPrefs: targetPrefs,
            secureStorage: secureStorage,
            backupFilePort: filePort,
            eventBus: eventBus,
            extraSlices: <SyncSliceContributor<Object?>>[localExtra],
            httpClientFactory: (_) => fakeWebDavServer.createClient(),
            readFileBytes: (_) async => incomingArchiveBytes,
            nowMs: () => 1700000100000,
          ),
          child: const SettingsBackupSyncPanel(),
        ),
      );
      await tester.pumpAndSettle();

      final exportBtn = find.byKey(const Key('export_konata_button'));
      final exportCatalogToggle = find.byKey(
        const Key('export_slice_library_catalog_slice'),
      );
      expect(exportCatalogToggle, findsNothing);
      await tester.ensureVisible(exportBtn);
      await tester.tap(exportBtn);
      await tester.pumpAndSettle();
      expect(exportCatalogToggle, findsOneWidget);
      await tester.tap(exportCatalogToggle);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('export_backup_cancel_button')));
      await tester.pumpAndSettle();
      expect(exportCatalogToggle, findsNothing);
      expect(filePort.lastSavedBytes, isNull);

      await tester.tap(exportBtn);
      await tester.pumpAndSettle();
      expect(tester.widget<KonataSwitch>(exportCatalogToggle).value, isTrue);
      await tester.tap(exportCatalogToggle);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('export_backup_confirm_button')));
      await tester.pumpAndSettle();
      expect(exportCatalogToggle, findsNothing);
      expect(filePort.lastSavedFileName, endsWith('.konata'));
      expect(filePort.lastSavedBytes, isNotNull);
      final exportedArchive = KonataBackupArchive.parseAndVerify(
        utf8.decode(gzip.decode(filePort.lastSavedBytes!)),
      );
      expect(
        exportedArchive.sliceIds,
        isNot(contains('library_catalog_slice')),
      );
      expect(exportedArchive.sliceIds, contains('lyric_overrides_slice'));

      // 2. 点击“导入并预览恢复”，校验干跑预览弹窗、切换模式及确认仅应用勾选切片。
      final importBtn = find.byKey(const Key('import_konata_button'));
      await tester.ensureVisible(importBtn);
      await tester.tap(importBtn);
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('restore_preview_confirm_button')),
        findsOneWidget,
      );
      expect(find.textContaining('预计累计变更'), findsOneWidget);

      // 在弹窗中切换至覆盖还原再切回智能合并，并取消勾选 library_catalog_slice。
      await tester.tap(find.text('覆盖还原'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('智能合并'));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const Key('preview_slice_library_catalog_slice')),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('restore_preview_confirm_button')));
      await tester.pumpAndSettle();

      expect(
        find.byKey(const Key('restore_preview_confirm_button')),
        findsNothing,
      );
      expect(targetPrefs.read(appearanceSlice)['themeMode'], 'dark');
      expect(localExtra.entries['ovr-1']?['line'], '第 1 行校对');
      expect(targetDb.library.works.listVisible(), isEmpty);
      expect(events, isNotEmpty);

      // 3. 填写 WebDAV 配置与密码，测试连接、保存配置并立即双向同步。
      final webDavSwitch = find.byKey(const Key('webdav_enabled_switch'));
      await tester.ensureVisible(webDavSwitch);
      await tester.tap(webDavSwitch);
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('webdav_url_field')),
        'https://dav.example.com/root',
      );
      await tester.enterText(
        find.byKey(const Key('webdav_remote_dir_field')),
        'konata-cloud',
      );
      await tester.enterText(
        find.byKey(const Key('webdav_username_field')),
        'widget_user',
      );
      await tester.enterText(
        find.byKey(const Key('webdav_password_field')),
        'widget-secret-password',
      );
      await tester.pumpAndSettle();

      final items = find.byKey(const Key('webdav_sync_items'));
      final catalog = find.byKey(
        const Key('webdav_slice_library_catalog_slice'),
      );
      expect(catalog, findsNothing);
      final fields = [
        'webdav_url_field',
        'webdav_remote_dir_field',
        'webdav_username_field',
        'webdav_password_field',
      ];
      for (var i = 1; i < fields.length; i++) {
        expect(
          tester.getTopLeft(find.byKey(Key(fields[i]))).dy,
          greaterThan(tester.getBottomLeft(find.byKey(Key(fields[i - 1]))).dy),
        );
      }
      await tester.ensureVisible(items);
      await tester.tap(
        find.descendant(of: items, matching: find.text('已选 4 / 4')),
      );
      await tester.pumpAndSettle();
      await tester.tap(catalog);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('webdav_items_cancel')));
      await tester.pumpAndSettle();
      expect(catalog, findsNothing);
      await tester.tap(
        find.descendant(of: items, matching: find.text('已选 4 / 4')),
      );
      await tester.pumpAndSettle();
      expect(tester.widget<KonataSwitch>(catalog).value, isTrue);
      await tester.tap(catalog);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('webdav_items_confirm')));
      await tester.pumpAndSettle();
      expect(catalog, findsNothing);
      expect(find.text('已选 3 / 4'), findsOneWidget);
      final testBtn = find.byKey(const Key('webdav_test_button'));
      await tester.ensureVisible(testBtn);
      await tester.tap(testBtn);
      await tester.pumpAndSettle();
      expect(find.textContaining('连接成功'), findsOneWidget);

      final saveBtn = find.byKey(const Key('webdav_save_button'));
      await tester.ensureVisible(saveBtn);
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();

      expect(
        (await secureStorage.readAllWithPrefix(
          WebDavSyncConfigRepository.passwordSecretKey,
        )).values,
        ['widget-secret-password'],
      );
      final webDavPrefRow = targetDb.userState.scopedPrefs.findByNamespace(
        'sync_webdav',
      );
      expect(webDavPrefRow, isNotNull);
      expect(
        webDavPrefRow!.payloadJson,
        isNot(contains('widget-secret-password')),
      );

      await tester.enterText(
        find.byKey(const Key('webdav_url_field')),
        'https://widget_user:fixture-secret@dav.example.com/root',
      );
      await tester.ensureVisible(saveBtn);
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.textContaining('不含内嵌认证'), findsWidgets);
      expect(
        targetDb.userState.scopedPrefs
            .findByNamespace('sync_webdav')!
            .payloadJson,
        webDavPrefRow.payloadJson,
      );
      expect(
        (await secureStorage.readAllWithPrefix(
          WebDavSyncConfigRepository.passwordSecretKey,
        )).values,
        ['widget-secret-password'],
      );
      await tester.enterText(
        find.byKey(const Key('webdav_url_field')),
        'https://dav.example.com/root',
      );
      await tester.pumpAndSettle();

      final syncBtn = find.byKey(const Key('webdav_sync_now_button'));
      await tester.ensureVisible(syncBtn);
      await tester.tap(syncBtn);
      await tester.pumpAndSettle();

      expect(
        fakeWebDavServer.files.containsKey('/root/konata-cloud/manifest.json'),
        isTrue,
      );
      expect(tester.takeException(), isNull);

      // 等待 Toast 自动退场定时器自然完成，防止挂起定时器报错。
      await tester.pump(const Duration(seconds: 5));
    });
  });
}

Map<String, Object?> _identityEncode(Map<String, Object?> value) => value;
Map<String, Object?> _identityDecode(
  Map<String, Object?> json,
  int schemaVersion,
) => json;
