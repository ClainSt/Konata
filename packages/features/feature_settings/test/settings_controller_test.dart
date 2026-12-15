import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:engine_sources/engine_sources.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import 'support/test_storage_root.dart';

final class _PhotoRoots extends Fake implements StorageRootPort {
  _PhotoRoots(this.path);

  final String path;
  int calls = 0;
  Completer<String>? next;
  @override
  Future<String> resolvePhotosDirPath() {
    calls++;
    final held = next;
    next = null;
    return held?.future ?? Future.value(path);
  }
}

final class _FakeHttpClient implements KonataHttpClientPort {
  KonataNetworkConfig _config = const KonataNetworkConfig();
  final List<KonataNetworkConfig> updatedConfigs = <KonataNetworkConfig>[];

  @override
  KonataNetworkConfig get config => _config;

  @override
  void updateConfig(KonataNetworkConfig next) {
    _config = next;
    updatedConfigs.add(next);
  }

  @override
  void close() {}

  @override
  Future<KonataHttpResponse> get(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) async => KonataHttpResponse(
    statusCode: 200,
    headers: const <String, String>{},
    bodyBytes: Uint8List(0),
  );

  @override
  Future<KonataHttpResponse> getWithFallback(
    Uri primaryUri, {
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) async => KonataHttpResponse(
    statusCode: 200,
    headers: const <String, String>{},
    bodyBytes: Uint8List(0),
  );

  @override
  Future<KonataHttpResponse> post(
    Uri uri, {
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
  }) async => KonataHttpResponse(
    statusCode: 200,
    headers: const <String, String>{},
    bodyBytes: Uint8List(0),
  );

  @override
  Future<KonataHttpResponse> postWithFallback(
    Uri primaryUri, {
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) async => KonataHttpResponse(
    statusCode: 200,
    headers: const <String, String>{},
    bodyBytes: Uint8List(0),
  );

  @override
  Future<KonataHttpResponse> sendWithFallback({
    required String method,
    required Uri primaryUri,
    Uri? backupUri,
    Map<String, String> headers = const <String, String>{},
    Object? body,
    RequestPriority priority = RequestPriority.background,
    String? dedupeKey,
    String? bucketKey,
    bool retryOnRateLimit = true,
    Duration? timeoutOverride,
  }) async => KonataHttpResponse(
    statusCode: 200,
    headers: const <String, String>{},
    bodyBytes: Uint8List(0),
  );
}

final class _FakeBackupFilePort implements BackupFilePort {
  final List<({String fileName, Uint8List bytes, String? dialogTitle})> saved =
      <({String fileName, Uint8List bytes, String? dialogTitle})>[];

  @override
  Future<String?> pickBackupFile({
    String? dialogTitle,
    List<String> allowedExtensions = const <String>[],
  }) async => null;

  @override
  Future<String?> saveFile({
    required String fileName,
    required Uint8List bytes,
    String? dialogTitle,
  }) async {
    saved.add((fileName: fileName, bytes: bytes, dialogTitle: dialogTitle));
    return 'D:/Exports/$fileName';
  }
}

final class _FakeUrlOpener implements UrlOpenerPort {
  final List<Uri> opened = <Uri>[];

  @override
  Future<bool> openExternalUrl(Uri uri) async {
    opened.add(uri);
    return true;
  }
}

final class _SensitiveDiagnosticLog implements DiagnosticLogPort {
  bool _verbose = false;
  int _events = 2;

  @override
  void clear() {
    _events = 0;
  }

  String? jsonPayload;

  @override
  Future<String> buildJsonBundle() async =>
      jsonPayload ??
      jsonEncode(<String, Object?>{
        'path': r'C:\Users\sakura\Videos\Anime\ep01.mkv',
        'tmdbError': 'api_key=tmdb_secret_key_abc123&token=my_fanart_key_xyz',
      });

  @override
  Future<String> buildTextReport() async =>
      r'Local file C:\Users\sakura\desktop failed with token=my_fanart_key_xyz';

  @override
  void logError({
    required DiagnosticSubsystem subsystem,
    required String code,
    required String message,
    required Object error,
    StackTrace? stackTrace,
    DiagnosticSeverity severity = DiagnosticSeverity.error,
    String? source,
    Map<String, Object?> context = const <String, Object?>{},
  }) {}

  @override
  void logEvent({
    required DiagnosticSubsystem subsystem,
    required String code,
    required String message,
    DiagnosticSeverity severity = DiagnosticSeverity.info,
    String? source,
    Map<String, Object?> context = const <String, Object?>{},
    Object? error,
    StackTrace? stackTrace,
  }) {
    _events++;
  }

  @override
  void recordBreadcrumb({
    required String category,
    required String label,
    String? source,
    String? detail,
  }) {}

  @override
  void Function() registerSnapshotContributor(
    String sectionId,
    DiagnosticSnapshotContributor contributor,
  ) => () {};

  @override
  void setVerbose(bool enabled) {
    _verbose = enabled;
  }

  @override
  List<DiagnosticEvent> snapshotEvents() => const <DiagnosticEvent>[];

  @override
  List<DiagnosticFaultSummary> summarizeFaults() =>
      const <DiagnosticFaultSummary>[];

  @override
  DiagnosticSummaryCounts get summaryCounts => DiagnosticSummaryCounts(
    totalEvents: _events,
    warningCount: 1,
    errorCount: 0,
    breadcrumbCount: 0,
  );

  @override
  bool get verboseEnabled => _verbose;
}

/// 故障注入仅作用于指定凭据槽，记录实际写入与删除。
final class _FaultingNetworkVault implements SecureStoragePort {
  final values = <String, String>{};
  final unavailable = <String>{};
  final mutations = <String>[];
  final writeFailures = <String>{};

  @override
  Future<String?> read(String key) async {
    if (unavailable.contains(key)) {
      throw StateError('synthetic-unreadable-credential');
    }
    return values[key];
  }

  @override
  Future<void> write(String key, String? value) async {
    mutations.add(key);
    if (writeFailures.contains(key)) {
      throw StateError('synthetic write failure');
    }
    if (value == null || value.isEmpty) {
      values.remove(key);
    } else {
      values[key] = value;
    }
    unavailable.remove(key);
  }

  @override
  Future<void> delete(String key) async => write(key, null);

  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) async => {
    for (final entry in values.entries)
      if (entry.key.startsWith(prefix) && !unavailable.contains(entry.key))
        entry.key: entry.value,
  };
}

void main() {
  late Directory tempDir;
  late KonataDatabaseBundle db;
  late ScopedPrefsStore scopedPrefs;
  late InMemorySecureStorage secureStorage;
  late _FakeHttpClient httpClient;
  late PhotosStorage photosStorage;
  late _FakeBackupFilePort backupFilePort;
  late _FakeUrlOpener urlOpener;
  late _SensitiveDiagnosticLog diagnosticLog;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('konata_settings_unit_');
    db = KonataDatabaseBundle.openInMemory();
    scopedPrefs = ScopedPrefsStore(db.userState);
    secureStorage = InMemorySecureStorage();
    httpClient = _FakeHttpClient();
    photosStorage = PhotosStorage(storageRoot: TestStorageRoot(tempDir.path));
    backupFilePort = _FakeBackupFilePort();
    urlOpener = _FakeUrlOpener();
    diagnosticLog = _SensitiveDiagnosticLog();
  });

  tearDown(() async {
    await db.close();
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  test('主题与流光设置持久落盘并触发宿主变更回调', () async {
    final themes = <ThemeMode>[];
    final ambients = <bool>[];

    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: secureStorage,
      httpClient: httpClient,
      photosStorage: photosStorage,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
      onThemeModeChanged: themes.add,
      onAmbientBackdropChanged: ambients.add,
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    controller.setThemeMode(ThemeMode.light);
    expect(controller.ambientBackdropEnabled, isFalse);
    controller.setAmbientBackdropEnabled(true);
    controller.setAmbientBackdropEnabled(false);

    expect(themes, equals(<ThemeMode>[ThemeMode.light]));
    expect(ambients, equals(<bool>[true, false]));

    final persisted = SettingsAppearanceRepository(scopedPrefs).read();
    expect(persisted.themeMode, equals(ThemeMode.light));
    expect(persisted.ambientBackdropEnabled, isFalse);
  });

  test('Windows 窗口材质统一收口至透明亚克力且旧云母配置兼容回落', () async {
    final materials = <KonataWindowMaterial>[];

    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: secureStorage,
      httpClient: httpClient,
      photosStorage: photosStorage,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
      onWindowMaterialChanged: materials.add,
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    controller.setThemeMode(ThemeMode.light);
    controller.setAmbientBackdropEnabled(false);
    controller.setWindowMaterial(KonataWindowMaterial.mica);
    controller.setWindowMaterial(KonataWindowMaterial.tabbed);

    expect(materials, isEmpty);
    expect(controller.windowMaterial, equals(KonataWindowMaterial.acrylic));

    final decodedLegacy = SettingsAppearancePrefs.fromJson(const {
      'themeMode': 'dark',
      'ambientBackdropEnabled': true,
      'windowMaterial': 'mica',
    });
    expect(decodedLegacy.windowMaterial, equals(KonataWindowMaterial.acrylic));

    final persisted = SettingsAppearanceRepository(scopedPrefs).read();
    expect(persisted.themeMode, equals(ThemeMode.light));
    expect(persisted.ambientBackdropEnabled, isFalse);
    expect(persisted.windowMaterial, equals(KonataWindowMaterial.acrylic));
  });

  test('单项网络凭据不可读时仍加载健康设置，留空不覆盖且可重新授权', () async {
    const damaged = SettingsNetworkRepository.tmdbCredentialKey;
    const healthy = SettingsNetworkRepository.fanartClientKeyStorageKey;
    final vault = _FaultingNetworkVault()
      ..values[damaged] = 'unreadable-original'
      ..values[healthy] = 'healthy-fanart'
      ..unavailable.add(damaged);
    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: vault,
      httpClient: httpClient,
      photosStorage: photosStorage,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    expect(controller.isLoadingNetwork, isFalse);
    expect(controller.networkConfig.credential, isEmpty);
    expect(controller.networkConfig.fanartClientKey, 'healthy-fanart');
    expect(httpClient.config.fanartClientKey, 'healthy-fanart');
    expect(controller.photosSnapshot, isNotNull);
    final safeRedactionFailure = throwsA(
      predicate<Object>(
        (error) =>
            error.toString().contains('无法确认日志脱敏范围') &&
            !error.toString().contains('synthetic-unreadable-credential'),
      ),
    );
    await expectLater(
      controller.buildCompactDiagnosticSummary(),
      safeRedactionFailure,
    );
    await expectLater(
      controller.exportDiagnosticBundle(),
      safeRedactionFailure,
    );
    expect(backupFilePort.saved, isEmpty);
    expect(controller.isExportingDiagnostics, isFalse);
    await controller.saveNetworkConfig(
      controller.networkConfig.copyWith(
        proxyMode: ProxyMode.custom,
        proxyUrl: 'http://127.0.0.1:7890',
      ),
    );
    expect(vault.mutations, isEmpty);
    expect(vault.values[damaged], 'unreadable-original');
    expect(vault.values[healthy], 'healthy-fanart');
    expect(httpClient.config.proxyMode, ProxyMode.custom);

    await controller.saveNetworkConfig(
      controller.networkConfig.copyWith(credential: 'replacement'),
    );
    expect(vault.mutations, [damaged]);
    expect(await vault.read(damaged), 'replacement');
    await controller.loadNetworkConfig();
    expect(controller.networkConfig.credential, 'replacement');
    expect(controller.networkConfig.fanartClientKey, 'healthy-fanart');
  });

  test('网络设置部分写入失败后停止旧快照保存，重读实际生效值', () async {
    const tmdb = SettingsNetworkRepository.tmdbCredentialKey;
    const fanart = SettingsNetworkRepository.fanartClientKeyStorageKey;
    final vault = _FaultingNetworkVault()
      ..values[tmdb] = 'old-tmdb'
      ..values[fanart] = 'old-fanart'
      ..writeFailures.add(fanart);
    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: vault,
      httpClient: httpClient,
      photosStorage: photosStorage,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(
      await controller.saveNetworkConfig(
        controller.networkConfig.copyWith(
          credential: 'new-tmdb',
          fanartClientKey: 'new-fanart',
        ),
      ),
      isFalse,
    );
    expect(controller.networkConfigAvailable, isFalse);
    expect(controller.networkConfigError, contains('保存失败'));
    expect(vault.values[tmdb], 'new-tmdb');
    expect(vault.values[fanart], 'old-fanart');
    final mutations = List<String>.of(vault.mutations);
    expect(
      await controller.saveNetworkConfig(const KonataNetworkConfig()),
      isFalse,
    );
    expect(vault.mutations, mutations);
    vault.writeFailures.clear();
    await controller.loadNetworkConfig();
    expect(controller.networkConfigAvailable, isTrue);
    expect(controller.networkConfig.credential, 'new-tmdb');
    expect(controller.networkConfig.fanartClientKey, 'old-fanart');
    expect(controller.networkConfigError, isNull);
  });

  test('仅明确确认的不可读密钥允许清除，健康密钥保持不变', () async {
    const tmdb = SettingsNetworkRepository.tmdbCredentialKey;
    const fanart = SettingsNetworkRepository.fanartClientKeyStorageKey;
    final vault = _FaultingNetworkVault()
      ..values[tmdb] = 'old-tmdb'
      ..values[fanart] = 'old-fanart'
      ..unavailable.add(tmdb);
    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: vault,
      httpClient: httpClient,
      photosStorage: photosStorage,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(controller.unreadableNetworkCredentialLabels, ['TMDB API 密钥']);
    expect(
      await controller.clearUnreadableNetworkCredentials(['其他密钥']),
      isFalse,
    );
    expect(vault.mutations, isEmpty);
    expect(
      await controller.clearUnreadableNetworkCredentials(
        controller.unreadableNetworkCredentialLabels,
      ),
      isTrue,
    );
    expect(vault.mutations, [tmdb]);
    expect(vault.values[tmdb], isNull);
    expect(vault.values[fanart], 'old-fanart');
    expect(controller.unreadableNetworkCredentialLabels, isEmpty);
  });

  test('代理与镜像的内嵌凭据必须在任何存储变更前拒绝，正常编辑可立即恢复', () async {
    final vault = _FaultingNetworkVault();
    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: vault,
      httpClient: httpClient,
      photosStorage: photosStorage,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    const original = KonataNetworkConfig(
      credential: 'old',
      proxyMode: ProxyMode.custom,
      proxyUrl: '127.0.0.1:7890',
    );
    expect(await controller.saveNetworkConfig(original), isTrue);
    vault.mutations.clear();
    const hidden = 'HIDDEN';
    for (final next in [
      original.copyWith(proxyUrl: 'socks5://name:$hidden@fixture.invalid:1080'),
      original.copyWith(proxyUrl: 'name:$hidden@127.0.0.1:8080'),
      original.copyWith(
        tmdbBackupApiBase: 'https://server.invalid/art?token=$hidden',
      ),
      original.copyWith(
        tmdbBackupImageBase: 'https://$hidden@server.invalid/art',
      ),
      original.copyWith(
        bangumiBackupApiBase: 'https://server.invalid/api#secret=$hidden',
      ),
      original.copyWith(
        bangumiBackupImageBase: 'https://server.invalid/images?sig=$hidden',
      ),
      original.copyWith(
        fanartBackupApiBase: 'https://name:$hidden@server.invalid/api',
      ),
      original.copyWith(fanartBackupImageBase: 'file:///D:/$hidden'),
      original.copyWith(proxyUrl: '127.0.0.1:99999'),
    ]) {
      expect(
        await controller.saveNetworkConfig(next.copyWith(credential: 'new')),
        isFalse,
      );
      expect(controller.networkConfigAvailable, isTrue);
      expect(await controller.waitForNetworkSaves(), isFalse);
      expect(controller.networkConfigError, isNotNull);
      expect(controller.networkConfigError, isNot(contains(hidden)));
      expect(vault.mutations, isEmpty);
      expect(vault.values[SettingsNetworkRepository.tmdbCredentialKey], 'old');
      expect(httpClient.config, same(original));
      expect(
        db.userState.scopedPrefs
            .findByNamespace('feature_settings.network')!
            .payloadJson,
        isNot(contains(hidden)),
      );
    }
    final fixed = original.copyWith(
      credential: 'new',
      proxyUrl: 'socks5://[::1]:1080',
    );
    expect(await controller.saveNetworkConfig(fixed), isTrue);
    expect(controller.networkConfigError, isNull);
    expect(await controller.waitForNetworkSaves(), isTrue);
    expect(httpClient.config, same(fixed));
    expect(vault.values[SettingsNetworkRepository.tmdbCredentialKey], 'new');
  });

  test('直接写入网络仓库同样拒绝将私密地址带入可同步偏好', () async {
    final vault = _FaultingNetworkVault();
    final repo = SettingsNetworkRepository(
      scopedPrefs: scopedPrefs,
      secureStorage: vault,
    );
    await expectLater(
      repo.save(
        const KonataNetworkConfig(
          credential: 'key',
          proxyUrl: 'socks5://guest:HIDDEN@test.invalid:1080',
        ),
      ),
      throwsA(
        isA<FormatException>().having(
          (e) => e.toString(),
          '不包含原始地址',
          isNot(contains('HIDDEN')),
        ),
      ),
    );
    expect(vault.mutations, isEmpty);
    expect(
      db.userState.scopedPrefs.findByNamespace('feature_settings.network'),
      isNull,
    );
  });

  test('载入老网络设置只隔离无效地址，保留有效镜像和本机密钥，用户修改前不重写', () async {
    final pref = TypedPrefsSlice<Map<String, Object?>>(
      namespace: 'feature_settings.network',
      schemaVersion: 1,
      syncPolicy: SyncPolicy.portable,
      defaultValue: const {},
      encode: (data) => data,
      decode: (data, _) => data,
    );
    const valid = 'https://example.invalid/mirror';
    const previous = <String, Object?>{
      'proxyMode': 'custom',
      'proxyUrl': 'guest:HIDDEN@localhost:7890',
      'bangumiBackupApiBase': valid,
      'tmdbBackupImageBase': 'https://example.invalid/images?key=HIDDEN',
    };
    scopedPrefs.write(pref, previous);
    final vault = _FaultingNetworkVault()
      ..values[SettingsNetworkRepository.tmdbCredentialKey] = 'existing';
    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: vault,
      httpClient: httpClient,
      photosStorage: photosStorage,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    expect(controller.networkConfigAvailable, isTrue);
    expect(controller.networkConfigError, contains('已忽略'));
    expect(controller.networkConfigError, isNot(contains('HIDDEN')));
    expect(httpClient.config.bangumiBackupApiBase, valid);
    expect(httpClient.config.credential, 'existing');
    expect(httpClient.config.proxyMode, ProxyMode.system);
    expect(httpClient.config.proxyUrl, isEmpty);
    expect(
      httpClient.config.tmdbBackupImageBase,
      KonataNetworkConfig.defaultTmdbBackupImageBase,
    );
    expect(scopedPrefs.read(pref), previous);
    expect(vault.mutations, isEmpty);
    expect(
      await controller.saveNetworkConfig(
        controller.networkConfig.copyWith(proxyMode: ProxyMode.none),
      ),
      isTrue,
    );
    expect(controller.networkConfigError, isNull);
    expect(scopedPrefs.read(pref)['bangumiBackupApiBase'], valid);
    expect(jsonEncode(scopedPrefs.read(pref)), isNot(contains('HIDDEN')));
    expect(vault.mutations, isEmpty);
  });

  test('网络凭据与代理镜像分离持久化且脱敏诊断包剥离敏感信息', () async {
    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: secureStorage,
      httpClient: httpClient,
      photosStorage: photosStorage,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
      connectivityProbeOverride: (targetId) async => ConnectivityReport(
        reachable: true,
        latencyMs: 36,
        resolvedAddress: targetId,
      ),
    );
    addTearDown(controller.dispose);
    await controller.initialize();

    const nextNetwork = KonataNetworkConfig(
      credential: 'tmdb_secret_key_abc123',
      fanartClientKey: 'my_fanart_key_xyz',
      proxyMode: ProxyMode.custom,
      proxyUrl: 'http://127.0.0.1:7890',
      tmdbBackupApiBase: 'https://mirror.example.com/tmdb',
    );
    await controller.saveNetworkConfig(nextNetwork);

    expect(
      await secureStorage.read(SettingsNetworkRepository.tmdbCredentialKey),
      equals('tmdb_secret_key_abc123'),
    );
    expect(
      await secureStorage.read(
        SettingsNetworkRepository.fanartClientKeyStorageKey,
      ),
      equals('my_fanart_key_xyz'),
    );

    final rawPrefsJson = db.userState.scopedPrefs
        .findByNamespace('feature_settings.network')
        ?.payloadJson;
    expect(rawPrefsJson, isNotNull);
    expect(rawPrefsJson, isNot(contains('tmdb_secret_key_abc123')));
    expect(rawPrefsJson, isNot(contains('my_fanart_key_xyz')));
    expect(httpClient.config.proxyMode, equals(ProxyMode.custom));

    final probe = await controller.runConnectivityProbe(
      NetworkProbeTargets.tmdbApi,
    );
    expect(probe.reachable, isTrue);
    expect(probe.latencyMs, equals(36));

    final exportedPath = await controller.exportDiagnosticBundle(asJson: true);
    expect(exportedPath, isNotNull);
    expect(backupFilePort.saved.length, equals(1));
    final exportedText = utf8.decode(backupFilePort.saved.single.bytes);
    expect(exportedText, isNot(contains('tmdb_secret_key_abc123')));
    expect(exportedText, isNot(contains('my_fanart_key_xyz')));
    expect(exportedText, isNot(contains('sakura')));
    expect(exportedText, contains('<USER_HOME>'));

    final textReportPath = await controller.exportDiagnosticBundle(
      asJson: false,
    );
    expect(textReportPath, isNotNull);
    final plainText = utf8.decode(backupFilePort.saved.last.bytes);
    expect(plainText, isNot(contains('my_fanart_key_xyz')));
    expect(plainText, isNot(contains(r'C:\Users\sakura')));
    expect(plainText, contains('<USER_HOME>'));
  });

  test('导出按字段脱敏，转义凭据、会话头与相同前缀不能破坏 JSON 或泄露后缀', () async {
    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: secureStorage,
      httpClient: httpClient,
      photosStorage: photosStorage,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    const base = 'fakePREFIX';
    const extended = '${base}HIDDEN';
    const special = r'escaped\"HIDDEN';
    await controller.saveNetworkConfig(
      const KonataNetworkConfig(
        credential: base,
        fanartClientKey: extended,
        fanartApiKeyOverride: special,
      ),
    );
    diagnosticLog.jsonPayload = jsonEncode({
      'items': [
        {'note': 'caseA $extended caseB $special'},
        {'header': 'Cookie: name=HIDDEN; path=HIDDEN'},
        {
          'headers': {'client-key': 'itemHIDDEN'},
        },
        {'trace': r'c:\users\HIDDEN\sample'},
      ],
      'success': true,
      'count': 4,
      'status': '成功',
    });
    await controller.exportDiagnosticBundle();
    final exported = utf8.decode(backupFilePort.saved.single.bytes);
    final decoded = jsonDecode(exported) as Map;
    expect(exported, isNot(contains('HIDDEN')));
    expect(exported, isNot(contains(base)));
    expect(decoded['success'], isTrue);
    expect(decoded['status'], '成功');
    expect(decoded['count'], 4);
    expect(decoded['items'], hasLength(4));
    expect(
      ((decoded['items'] as List).first as Map)['note'],
      contains('caseB'),
    );
    diagnosticLog.jsonPayload = '{"message":"HIDDEN';
    await expectLater(
      controller.exportDiagnosticBundle(),
      throwsA(
        isA<FormatException>().having(
          (e) => e.toString(),
          '错误摘要',
          isNot(contains('HIDDEN')),
        ),
      ),
    );
    expect(backupFilePort.saved, hasLength(1));
    expect(controller.isExportingDiagnostics, isFalse);
  });

  test('重复刷新共用扫描，清理完成后旧统计迟到不能覆盖新结果', () async {
    final root = (await photosStorage.resolveRootDirectory()).path;
    final old = Directory(p.join(tempDir.path, '之前'))
      ..createSync(recursive: true);
    File(p.join(old.path, '作品 [a]', 'scans', '01.jpg'))
      ..createSync(recursive: true)
      ..writeAsBytesSync([1]);
    final roots = _PhotoRoots(root);
    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: secureStorage,
      httpClient: httpClient,
      photosStorage: PhotosStorage(storageRoot: roots),
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
    );
    addTearDown(controller.dispose);
    await controller.initialize();
    final held = Completer<String>();
    roots.next = held;
    final first = controller.refreshPhotosStorage();
    final second = controller.refreshPhotosStorage();
    try {
      expect(controller.isScanningPhotos, isTrue);
      expect(first, same(second));
      await Future<void>.delayed(Duration.zero);
      await controller.clearRegenerableCaches();
      expect(controller.isScanningPhotos, isFalse);
      expect(controller.photosSnapshot!.globalStats.totalFiles, 0);
    } finally {
      held.complete(old.path);
      await Future.wait([first, second]);
    }
    expect((await first).globalStats.totalFiles, 1);
    expect(controller.photosSnapshot!.globalStats.totalFiles, 0);
    expect(controller.photosRootPath, root);
    expect(controller.isScanningPhotos, isFalse);
  });

  test('图片清理估算排除手选图、临时文件和非图片，分类与一键清理后仍可读', () async {
    final root = await photosStorage.resolveRootDirectory();
    final selected = await photosStorage.saveCustomArtwork(
      workId: 'work_c',
      title: '合成',
      subfolder: PhotoSubfolder.thumbnails,
      bytes: Uint8List.fromList([1, 2, 3]),
    );
    final dir = selected.parent;
    File make(String name) =>
        File(p.join(dir.path, name))..writeAsBytesSync([5, 6]);
    make('ep1.jpg');
    final interrupted = make('temp.jpg.part.999');
    final other = make('notes.txt');
    final backdrop =
        File(p.join(root.path, '合成 [work_c]', 'backdrops', 'custom_123.png'))
          ..createSync(recursive: true)
          ..writeAsBytesSync([9]);
    final scanner = PhotosCleanupScanner(
      photosStorage: photosStorage,
      workDao: db.library.works,
    );
    final snapshot = await scanner.scanSnapshot();
    expect(snapshot.globalStats.totalFiles, 3);
    expect(snapshot.globalStats.totalBytes, 6);
    expect(snapshot.globalStats.regenerableFiles, 1);
    expect(snapshot.globalStats.regenerableBytes, 2);
    final entry = snapshot.workEntries.single;
    expect(entry.totalBytes, 2);
    expect(entry.totalFiles, 1);
    final removed = await scanner.clearRegenerableCaches();
    expect(removed, 1);
    expect(await scanner.clearCategories({PhotoStorageCategory.backdrops}), 0);
    expect((await scanner.scanSnapshot()).workEntries, isEmpty);
    expect(backdrop.readAsBytesSync(), [9]);
    expect(selected.readAsBytesSync(), [1, 2, 3]);
    expect(interrupted.existsSync(), isTrue);
    expect(other.existsSync(), isTrue);
  });

  test('图片统计扫描识别孤儿目录并支持按作品目录与分类精准清理', () async {
    db.library.works.upsert(
      const WorkRecord(id: WorkId.trusted('work_a'), title: '轻音少女'),
    );
    final photosRoot = await photosStorage.resolveRootDirectory();
    final workPoster = File(
      p.join(photosRoot.path, '轻音少女 [work_a]', 'posters', 'cover.jpg'),
    )..createSync(recursive: true);
    workPoster.writeAsBytesSync(List<int>.filled(400, 1));

    final workThumb = File(
      p.join(photosRoot.path, '轻音少女 [work_a]', 'thumbnails', 'ep1.jpg'),
    )..createSync(recursive: true);
    workThumb.writeAsBytesSync(List<int>.filled(900, 2));

    final orphanScan = File(
      p.join(photosRoot.path, '已移除旧番 [work_orphan]', 'scans', 'page1.webp'),
    )..createSync(recursive: true);
    orphanScan.writeAsBytesSync(List<int>.filled(700, 3));

    final external = Directory(p.join(tempDir.path, 'external-media'))
      ..createSync();
    final original = File(p.join(external.path, 'original.jpg'))
      ..writeAsStringSync('媒体源');
    final linkedDir = Directory(p.join(photosRoot.path, '目录链接 [linked]'))
      ..createSync();
    final link = Link(p.join(linkedDir.path, 'thumbnails'));
    if (Platform.isWindows) {
      final result = await Process.run('cmd.exe', [
        '/c',
        'mklink',
        '/J',
        link.path,
        external.path,
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    } else {
      await link.create(external.path);
    }
    addTearDown(() async {
      if (Platform.isWindows) {
        await Process.run('cmd.exe', ['/c', 'rmdir', link.path]);
      } else {
        await link.delete();
      }
    });
    final controller = SettingsController(
      databases: db,
      scopedPrefs: scopedPrefs,
      secureStorage: secureStorage,
      httpClient: httpClient,
      photosStorage: photosStorage,
      backupFilePort: backupFilePort,
      urlOpener: urlOpener,
      diagnosticLog: diagnosticLog,
      storageRoot: TestStorageRoot(tempDir.path),
    );
    addTearDown(controller.dispose);
    await controller.refreshPhotosStorage();

    final snapshot = controller.photosSnapshot!;
    expect(snapshot.globalStats.totalFiles, equals(3));
    expect(snapshot.globalStats.totalBytes, equals(2000));
    expect(snapshot.workEntries.length, equals(2));
    expect(
      snapshot.workEntries
          .where((e) => e.workId == 'work_orphan')
          .single
          .isOrphan,
      isTrue,
    );

    final customResult = await controller.clearCustomPhotos(
      workDirKeys: const <String>{'轻音少女 [work_a]', '目录链接 [linked]'},
      categories: const <PhotoStorageCategory>{PhotoStorageCategory.thumbnails},
    );
    expect(customResult.removedFiles, equals(1));
    expect(customResult.freedBytes, equals(900));
    expect(workPoster.existsSync(), isTrue);
    expect(workThumb.existsSync(), isFalse);
    expect(orphanScan.existsSync(), isTrue);

    final removed = await controller.clearRegenerableCaches();
    expect(removed, equals(1));
    expect(orphanScan.existsSync(), isFalse);
    expect(original.readAsStringSync(), '媒体源');
  });
}
