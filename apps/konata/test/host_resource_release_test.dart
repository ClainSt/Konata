import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:engine_playback/engine_playback.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:feature_player_video/feature_player_video.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata/bootstrap/app_bootstrap.dart';
import 'package:konata/bootstrap/feature_manifest_registry.dart';
import 'package:konata/bootstrap/feature_runtime_wiring.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('启动预加载单个密钥故障不丢失其他密钥与代理镜像', () async {
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final vault = _PreloadFaultVault();
    final prefs = ScopedPrefsStore(db.userState);
    final repo = SettingsNetworkRepository(scopedPrefs: prefs, secureStorage: vault);
    const saved = KonataNetworkConfig(
      credential: 'fixture-tmdb',
      fanartClientKey: 'fixture-healthy',
      proxyMode: ProxyMode.custom,
      proxyUrl: 'http://127.0.0.1:7890',
      tmdbBackupApiBase: 'https://fixture.invalid/tmdb',
    );
    await repo.save(saved);
    vault.failRead = true;
    final client = _TrackingHttpClient();
    addTearDown(client.close);
    final log = DiagnosticLogStore();
    final result = await preloadFeatureRuntimeSettings(
      scopedPrefs: prefs,
      secureStorage: vault,
      httpClient: client,
      diagnosticLog: log,
    );
    expect(result.credential, isEmpty);
    expect(result.fanartClientKey, saved.fanartClientKey);
    expect(result.proxyMode, saved.proxyMode);
    expect(result.proxyUrl, saved.proxyUrl);
    expect(result.tmdbBackupApiBase, saved.tmdbBackupApiBase);
    expect(client.config, same(result));
    expect(vault.values[SettingsNetworkRepository.tmdbCredentialKey], saved.credential);
    final report = await log.buildTextReport();
    expect(report, contains('STARTUP_NETWORK_CREDENTIAL_READ_FAILED'));
    expect(report, isNot(contains('fixture-sensitive-exception')));
  });

  test('原生表面释放异常不阻断后续关闭，并发退出只执行一次', () async {
    final root = Directory.systemTemp.createTempSync('konata_host_release_');
    addTearDown(() => root.deleteSync(recursive: true));
    final surface = _FailingSurface();
    final boot = await KonataBootstrapContext.initialize(
      platform: KonataPlatform.androidPhone,
      storageRoot: PortableStorageRootService(overrideRootPath: root.path),
      secureStorage: InMemorySecureStorage(),
      androidSurfacePort: surface,
      useInMemoryDatabases: true,
      autoStartDetailWarmupAndBackfill: false,
      autoStartOngoingWorksSync: false,
    );
    final pool = boot.webDavPool;
    final origin = Uri.parse('https://dav.example.invalid/');
    pool.acquireClient(rootUri: origin);
    final first = boot.dispose();
    final second = boot.dispose();
    final results = await Future.wait([
      for (final future in [first, second]) future.then<Object?>((_) => null, onError: (Object error) => error),
    ]);
    expect(results, [same(surface.failure), same(surface.failure)]);
    expect(surface.disposeCount, 1);
    expect(pool.activeHostCount, 0);
    expect(() => pool.acquireClient(rootUri: origin), throwsStateError);
    expect(boot.databases.library.engine.isClosed, isTrue);
    expect(boot.databases.userState.engine.isClosed, isTrue);
  });

  test('装配失败释放已取得资源且保留原始异常', () async {
    final root = Directory.systemTemp.createTempSync('konata_host_init_');
    addTearDown(() => root.deleteSync(recursive: true));
    final failure = StateError('fixture initialization failure');
    final surface = _FailingSurface();
    final client = _TrackingHttpClient();
    KonataDatabaseBundle? acquired;
    addTearDown(() async {
      final databases = acquired;
      if (databases != null && !databases.library.engine.isClosed) {
        await databases.close();
      }
      if (client.closeCount == 0) client.close();
    });
    await expectLater(
      KonataBootstrapContext.initialize(
        platform: KonataPlatform.androidPhone,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        httpClient: client,
        androidSurfacePort: surface,
        useInMemoryDatabases: true,
        externalPlayerStoreBuilder: (databases) {
          acquired = databases;
          throw failure;
        },
      ),
      throwsA(same(failure)),
    );
    expect(acquired, isNotNull);
    expect(acquired!.library.engine.isClosed, isTrue);
    expect(acquired!.userState.engine.isClosed, isTrue);
    expect(acquired!.isCacheOpen, isFalse);
    expect(surface.disposeCount, 1);
    expect(client.closeCount, 1);
  });

  test('根路径解析提前失败也释放已移交的平台与网络资源', () async {
    final root = _FailingStorageRoot();
    final surface = _FailingSurface();
    final client = _TrackingHttpClient();
    addTearDown(() {
      if (client.closeCount == 0) client.close();
    });
    await expectLater(
      KonataBootstrapContext.initialize(
        platform: KonataPlatform.androidPhone,
        storageRoot: root,
        secureStorage: InMemorySecureStorage(),
        httpClient: client,
        androidSurfacePort: surface,
        useInMemoryDatabases: true,
      ),
      throwsA(same(root.failure)),
    );
    expect(surface.disposeCount, 1);
    expect(client.closeCount, 1);
  });

  testWidgets('切后台保留本次字幕，系统退出先取消请求并等待清理，直接分离也会清理', (tester) async {
    final root = Directory.systemTemp.createTempSync('konata_subset_lifecycle_');
    addTearDown(() => root.deleteSync(recursive: true));
    final engine = UnifiedPlaybackEngine();
    final token = engine.acquireTaskToken(PlaybackTaskDomain.cloudSubset);
    final client = _SessionProbe(() => engine.isTaskAlive(token));
    final boot = (await tester.runAsync(
      () => KonataBootstrapContext.initialize(
        platform: KonataPlatform.windows,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        cloudSubsetCoordinator: CloudSubsetCoordinator(playbackEngine: engine, cloudClient: client),
        featureRegistry: FeatureRegistry([]),
        useInMemoryDatabases: true,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      ),
    ))!;
    addTearDown(() => tester.runAsync(boot.dispose));
    await tester.pumpWidget(KonataBootstrapApp(bootstrap: boot, platformLabel: 'Windows'));
    final transition = tester.binding.handleAppLifecycleStateChanged;
    transition(AppLifecycleState.hidden);
    transition(AppLifecycleState.paused);
    transition(AppLifecycleState.resumed);
    await tester.pump();
    expect(client.events, ['open']);
    expect(engine.isTaskAlive(token), isTrue);

    AppExitResponse? response;
    final exit = tester.binding.handleRequestAppExit().then((value) => response = value);
    await tester.pump();
    expect(client.events, ['open', 'cancelled']);
    expect(response, isNull);
    await tester.pump(const Duration(milliseconds: 10));
    await exit;
    expect(response, AppExitResponse.exit);
    expect(client.events.last, 'closed');
    expect(boot.databases.userState.engine.isClosed, isFalse);
    // 模拟系统退出被其他观察者取消后，又收到独立的宿主分离通知。
    client.events.clear();
    transition(AppLifecycleState.detached);
    await tester.pump(const Duration(milliseconds: 10));
    expect(client.events, ['cancelled', 'closed']);
    transition(AppLifecycleState.resumed);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('内置字幕服务可直接使用，本机撤权后重启不受偏好同步影响', () async {
    final root = Directory.systemTemp.createTempSync('konata_subset_default_');
    addTearDown(() => root.deleteSync(recursive: true));
    final endpoint = Uri.parse(defaultFontSubsetEndpoint);
    for (final first in [true, false]) {
      final boot = await KonataBootstrapContext.initialize(
        platform: KonataPlatform.windows,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      try {
        final auth = boot.cloudSubsetCoordinator.cloudClient.authorizationStore;
        await auth.ensureHydrated();
        final prefs = VideoPlaybackPreferencesStore(boot.scopedPrefs).read();
        expect(prefs.enableCloudSubset, isTrue);
        expect(prefs.authorizedCloudSubsetOrigins, [defaultFontSubsetOrigin]);
        expect(auth.isAuthorized(endpoint), first);
        expect(auth.isAuthorized(endpoint.replace(scheme: 'http')), isFalse);
        expect(auth.isAuthorized(endpoint.replace(port: 8443)), isFalse);
        expect(auth.isAuthorized(endpoint.replace(host: 'custom.example')), isFalse);
        if (first) {
          boot.cloudSubsetCoordinator.revokeOriginAndCancel(endpoint);
          await auth.flushPendingPersistence();
          expect(auth.isAuthorized(endpoint), isFalse);
        }
      } finally {
        await boot.dispose();
      }
    }
  });

  for (final platform in KonataPlatform.values) {
    test('宿主 ${platform.name} 启动回收旧字幕，退出清理本次字幕并释放共享 WebDAV 连接池', () async {
      final root = Directory.systemTemp.createTempSync('konata_host_release_');
      addTearDown(() => root.deleteSync(recursive: true));
      final cache = Directory('${root.path}/cache/cloud_subset')..createSync(recursive: true);
      final old = File('${cache.path}/${'a' * 12}_${'b' * 40}.ass')..writeAsStringSync('old');
      final original = File('${cache.path}/original.ass')..writeAsStringSync('original');
      final boot = await KonataBootstrapContext.initialize(
        platform: platform,
        storageRoot: PortableStorageRootService(overrideRootPath: root.path),
        secureStorage: InMemorySecureStorage(),
        useInMemoryDatabases: true,
        autoStartDetailWarmupAndBackfill: false,
        autoStartOngoingWorksSync: false,
      );
      final pool = boot.webDavPool;
      final origin = Uri.parse('https://dav.example.invalid/');
      late final File current;
      try {
        final auth = boot.cloudSubsetCoordinator.cloudClient.authorizationStore;
        await auth.ensureHydrated();
        expect(auth.authorizedOriginKeys, [defaultFontSubsetOrigin]);
        expect(old.existsSync(), isFalse);
        final session = cache.listSync().whereType<Directory>().single;
        current = File('${session.path}/${'c' * 64}.ass')..writeAsStringSync('current');
        boot.cloudSubsetCoordinator.cancelAllCloudSubsetTasks();
        expect(current.existsSync(), isTrue);
        pool.acquireClient(rootUri: origin);
        expect(pool.activeHostCount, 1);
        expect(boot.databases.isCacheOpen, isFalse);
      } finally {
        await boot.dispose();
      }
      expect(current.existsSync(), isFalse);
      expect(original.readAsStringSync(), 'original');
      expect(pool.activeHostCount, 0);
      expect(() => pool.acquireClient(rootUri: origin), throwsStateError);
    });
  }
}

final class _SessionProbe extends FontInAssCloudClient {
  _SessionProbe(this.isActive) : super(authorizationStore: CloudSubsetAuthorizationStore());

  final bool Function() isActive;
  final events = <String>[];

  @override
  Future<void> initializeSessionCache() async => events.add('open');

  @override
  Future<void> disposeSessionCache() async {
    events.add(isActive() ? 'active' : 'cancelled');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    events.add('closed');
  }
}

final class _PreloadFaultVault implements SecureStoragePort {
  final values = <String, String>{};
  bool failRead = false;

  @override
  Future<String?> read(String key) async {
    if (failRead && key == SettingsNetworkRepository.tmdbCredentialKey) {
      throw StateError('fixture-sensitive-exception');
    }
    return values[key];
  }

  @override
  Future<void> write(String key, String? value) async {
    if (value == null) {
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

  @override
  Future<void> delete(String key) async => values.remove(key);

  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) async => {
    for (final entry in values.entries)
      if (entry.key.startsWith(prefix)) entry.key: entry.value,
  };
}

final class _FailingSurface implements AndroidVideoSurfacePort {
  final failure = StateError('fixture surface release failure');
  int disposeCount = 0;

  @override
  Future<void> dispose() async {
    disposeCount++;
    await Future<void>.delayed(Duration.zero);
    throw failure;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _TrackingHttpClient extends KonataHttpClient {
  _TrackingHttpClient() : super(config: const KonataNetworkConfig());

  int closeCount = 0;

  @override
  void close() {
    closeCount++;
    super.close();
  }
}

final class _FailingStorageRoot implements StorageRootPort {
  final failure = StateError('fixture root resolution failure');

  @override
  Future<String> resolveAppRootPath() async => throw failure;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
