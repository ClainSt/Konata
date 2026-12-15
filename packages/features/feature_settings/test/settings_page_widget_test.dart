import 'dart:async';
import 'dart:io';

import 'package:engine_sources/engine_sources.dart';
import 'package:feature_settings/feature_settings.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';
import 'package:path/path.dart' as p;

import 'support/test_storage_root.dart';

final class _StubNavigator implements AppNavigator {
  @override
  Future<void> openAudioPlayer({
    required WorkId workId,
    VariantId? variantId,
    int? initialCueTrackIndex,
    int? initialPositionSeconds,
  }) async {}

  @override
  Future<void> openSettings({String? sectionId}) async {}

  @override
  Future<void> openVideoPlayer({
    required WorkId workId,
    EpisodeId? episodeId,
    VariantId? variantId,
  }) async {}

  @override
  Future<void> openWorkDetail(WorkId workId, {String? initialTabId}) async {}

  @override
  Future<bool> pop() async => true;

  @override
  Future<void> switchNavSection(String sectionId) async {}
}

final class _StubHttpClient implements KonataHttpClientPort {
  KonataNetworkConfig _config = const KonataNetworkConfig();

  @override
  KonataNetworkConfig get config => _config;

  @override
  void updateConfig(KonataNetworkConfig next) {
    _config = next;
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
  final List<String> savedFiles = <String>[];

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
    savedFiles.add(fileName);
    return '/tmp/$fileName';
  }
}

final class _FakeUrlOpener implements UrlOpenerPort {
  final List<Uri> openedUris = <Uri>[];

  @override
  Future<bool> openExternalUrl(Uri uri) async {
    openedUris.add(uri);
    return true;
  }
}

final class _StubLog implements DiagnosticLogPort {
  @override
  void clear() {}

  @override
  Future<String> buildJsonBundle() async => '{"status":"ok"}';

  @override
  Future<String> buildTextReport() async => 'diagnostic ok';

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
  }) {}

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
  void setVerbose(bool enabled) {}

  @override
  List<DiagnosticEvent> snapshotEvents() => const <DiagnosticEvent>[];

  @override
  List<DiagnosticFaultSummary> summarizeFaults() =>
      const <DiagnosticFaultSummary>[];

  @override
  DiagnosticSummaryCounts get summaryCounts => const DiagnosticSummaryCounts(
    totalEvents: 1,
    warningCount: 0,
    errorCount: 0,
    breadcrumbCount: 0,
  );

  @override
  bool get verboseEnabled => false;
}

Widget _buildHarness({
  required FeatureSettingsDependencies deps,
  required KonataToastController toastCtrl,
  required Widget child,
}) {
  return ProviderScope(
    overrides: [featureSettingsDependenciesProvider.overrideWithValue(deps)],
    child: MaterialApp(
      theme: KonataTheme.darkTheme(),
      home: KonataToastScope(
        controller: toastCtrl,
        child: Scaffold(body: child),
      ),
    ),
  );
}

/// 模拟单个凭据不可读，保留真实存储与写入记录。
final class _WidgetCredentialVault implements SecureStoragePort {
  final values = <String, String>{};
  final unavailable = <String>{};
  final mutations = <String>[];
  Completer<void>? writeGate;

  @override
  Future<String?> read(String key) async {
    if (unavailable.contains(key)) throw StateError('synthetic unreadable');
    return values[key];
  }

  @override
  Future<void> write(String key, String? value) async {
    mutations.add(key);
    await writeGate?.future;
    if (value == null || value.isEmpty) {
      values.remove(key);
    } else {
      values[key] = value;
    }
    unavailable.remove(key);
  }

  @override
  Future<void> delete(String key) => write(key, null);

  @override
  Future<Map<String, String>> readAllWithPrefix(String prefix) async => {
    for (final entry in values.entries)
      if (entry.key.startsWith(prefix) && !unavailable.contains(entry.key))
        entry.key: entry.value,
  };
}

void main() {
  Future<void> showNetworkPanel(
    WidgetTester tester,
    _WidgetCredentialVault vault,
    _StubHttpClient client,
    NetworkConnectivityProbe probe,
  ) async {
    final root = TestStorageRoot('.dart_tool/konata-settings-ui-audit');
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final deps = FeatureSettingsDependencies(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      secureStorage: vault,
      httpClient: client,
      photosStorage: PhotosStorage(storageRoot: root),
      backupFilePort: _FakeBackupFilePort(),
      urlOpener: _FakeUrlOpener(),
      diagnosticLog: _StubLog(),
      navigator: _StubNavigator(),
      currentPlatform: KonataPlatform.windows,
      storageRoot: root,
      connectivityProbeOverride: probe,
    );
    final toast = KonataToastController();
    addTearDown(toast.dispose);
    await tester.pumpWidget(
      _buildHarness(
        deps: deps,
        toastCtrl: toast,
        child: const SingleChildScrollView(child: SettingsNetworkPanel()),
      ),
    );
    await tester.pumpAndSettle();
  }

  group('网络面板切换', () {
    const key = SettingsNetworkRepository.tmdbCredentialKey;
    SettingsController controller(
      _WidgetCredentialVault vault, {
      NetworkConnectivityProbe? probe,
    }) {
      final root = TestStorageRoot('.dart_tool/konata-settings-page-switch');
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final state = SettingsController(
        databases: db,
        scopedPrefs: ScopedPrefsStore(db.userState),
        secureStorage: vault,
        httpClient: _StubHttpClient(),
        photosStorage: PhotosStorage(storageRoot: root),
        backupFilePort: _FakeBackupFilePort(),
        urlOpener: _FakeUrlOpener(),
        diagnosticLog: _StubLog(),
        storageRoot: root,
        connectivityProbeOverride: probe,
      );
      addTearDown(state.dispose);
      return state;
    }

    Future<void> show(WidgetTester tester, SettingsController? state) async {
      await tester.pumpWidget(
        ProviderScope(
          child: MaterialApp(
            theme: KonataTheme.darkTheme(),
            home: Scaffold(
              body: SingleChildScrollView(
                child: state == null
                    ? const SizedBox.shrink()
                    : SettingsNetworkPanel(controller: state),
              ),
            ),
          ),
        ),
      );
      await tester.pump();
    }

    final credential = find.byType(EditableText).first;
    final address = find.byType(EditableText).at(1);

    for (final (size, target) in const [
      (Size(1440, 900), TargetPlatform.windows),
      (Size(1024, 700), TargetPlatform.windows),
      (Size(390, 780), TargetPlatform.android),
      (Size(780, 390), TargetPlatform.android),
    ]) {
      testWidgets('写入未结束就返回，再修改地址不覆盖新凭据 $size', (tester) async {
        debugDefaultTargetPlatformOverride = target;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final vault = _WidgetCredentialVault()
          ..values[key] = 'first'
          ..writeGate = Completer<void>();
        final state = controller(vault);
        await show(tester, state);
        await tester.enterText(credential, 'next');
        await show(tester, null);
        expect(vault.mutations, [key]);
        await show(tester, state);
        final shown = tester.widget<EditableText>(credential).controller.text;
        await tester.enterText(address, 'https://edited.invalid/v1');
        await tester.pump(KonataTheme.settingsAutoSaveDebounce);
        vault.writeGate!.complete();
        await tester.pumpAndSettle();
        expect(vault.values[key], 'next');
        expect(vault.mutations, [key]);
        expect(shown, 'next');
        expect(state.networkConfig.credential, 'next');
        expect(
          state.networkConfig.tmdbBackupApiBase,
          'https://edited.invalid/v1',
        );
      });

      testWidgets('无效草稿重进后仍可编辑，重新读取才恢复上次有效值 $size', (tester) async {
        debugDefaultTargetPlatformOverride = target;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final vault = _WidgetCredentialVault()..values[key] = 'original';
        final state = controller(vault);
        await show(tester, state);
        final previous = state.networkConfig.tmdbBackupApiBase;
        await tester.enterText(credential, 'draft');
        await tester.enterText(address, 'invalid-draft');
        await tester.pump(KonataTheme.settingsAutoSaveDebounce);
        await tester.pumpAndSettle();
        expect(find.textContaining('地址未保存'), findsOneWidget);
        await show(tester, null);
        await show(tester, state);
        expect(
          tester.widget<EditableText>(address).controller.text,
          'invalid-draft',
        );
        expect(
          tester.widget<EditableText>(credential).controller.text,
          'draft',
        );
        expect(await state.waitForNetworkSaves(), isFalse);
        expect(vault.mutations, isEmpty);
        await tester.ensureVisible(find.text('重新读取'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('重新读取'));
        await tester.pumpAndSettle();
        expect(tester.widget<EditableText>(address).controller.text, previous);
        expect(
          tester.widget<EditableText>(credential).controller.text,
          'original',
        );
        expect(await state.waitForNetworkSaves(), isTrue);
      });

      testWidgets('控制器更换时旧输入只交还原控制器，不能写入新配置 $size', (tester) async {
        debugDefaultTargetPlatformOverride = target;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final first = _WidgetCredentialVault()..values[key] = 'one';
        final second = _WidgetCredentialVault()..values[key] = 'two';
        final a = controller(first);
        final b = controller(second);
        await show(tester, a);
        await tester.enterText(credential, 'edited');
        await show(tester, b);
        await tester.pump(KonataTheme.settingsAutoSaveDebounce);
        await tester.pumpAndSettle();
        expect(second.values[key], 'two');
        expect(second.mutations, isEmpty);
        expect(first.values[key], 'edited');
        expect(tester.widget<EditableText>(credential).controller.text, 'two');
      });

      testWidgets('旧输入等待保存时切换控制器，测速不得落到新配置 $size', (tester) async {
        debugDefaultTargetPlatformOverride = target;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final vault = _WidgetCredentialVault()..writeGate = Completer<void>();
        var calls = 0;
        final a = controller(vault);
        final b = controller(
          _WidgetCredentialVault(),
          probe: (target) async {
            calls++;
            return const ConnectivityReport(reachable: true, latencyMs: 1);
          },
        );
        await show(tester, a);
        await tester.enterText(credential, 'changed');
        final button = find.byKey(const ValueKey('probe_tmdb_api'));
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pump();
        await show(tester, b);
        vault.writeGate!.complete();
        await tester.pumpAndSettle();
        expect(calls, 0);
        expect(tester.takeException(), isNull);
      });
    }
  });

  testWidgets('不合规的备用地址保留为可纠正的草稿，测速不得沿用之前的地址', (tester) async {
    final vault = _WidgetCredentialVault();
    final client = _StubHttpClient();
    var probes = 0;
    await showNetworkPanel(tester, vault, client, (target) async {
      probes++;
      return const ConnectivityReport(reachable: true, latencyMs: 5);
    });
    final address = find.byType(EditableText).at(1);
    final button = find.byKey(const ValueKey('probe_tmdb_api'));
    await tester.enterText(address, 'https://name:HIDDEN@host.invalid/v1');
    await tester.pump(KonataTheme.settingsAutoSaveDebounce);
    await tester.pumpAndSettle();
    expect(find.textContaining('地址未保存'), findsOneWidget);
    expect(client.config.tmdbBackupApiBase, isNot(contains('HIDDEN')));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(probes, 0);
    await tester.enterText(address, 'https://host.invalid/v1');
    await tester.pump(KonataTheme.settingsAutoSaveDebounce);
    await tester.pumpAndSettle();
    expect(find.textContaining('地址未保存'), findsNothing);
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(probes, 1);
    expect(client.config.tmdbBackupApiBase, 'https://host.invalid/v1');
    expect(tester.takeException(), isNull);
  });

  for (final success in [true, false]) {
    testWidgets('自动保存仍在写入时测速，${success ? '等新配置生效再发起一次' : '写入失败不使用旧配置'}', (
      tester,
    ) async {
      const tmdb = SettingsNetworkRepository.tmdbCredentialKey;
      final vault = _WidgetCredentialVault()
        ..values[tmdb] = 'fixture-old'
        ..writeGate = Completer<void>();
      final client = _StubHttpClient();
      final seen = <String>[];
      await showNetworkPanel(tester, vault, client, (target) async {
        seen.add(client.config.credential);
        return const ConnectivityReport(reachable: true, latencyMs: 1);
      });
      await tester.enterText(find.byType(EditableText).first, 'fixture-new');
      await tester.pump(KonataTheme.settingsAutoSaveDebounce);
      expect(vault.mutations, [tmdb]);
      expect(client.config.credential, 'fixture-old');
      final button = find.byKey(const ValueKey('probe_tmdb_api'));
      await tester.tap(button);
      await tester.pump();
      expect(seen, isEmpty);
      if (success) {
        vault.writeGate!.complete();
      } else {
        vault.writeGate!.completeError(StateError('模拟写入失败'));
      }
      await tester.pumpAndSettle();
      expect(seen, success ? ['fixture-new'] : isEmpty);
      if (!success) {
        expect(find.textContaining('网络设置保存失败'), findsOneWidget);
        await tester.tap(find.text('重新读取'));
        await tester.pumpAndSettle();
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(seen, ['fixture-old']);
      }
    });
  }

  for (final duringSave in [false, true]) {
    testWidgets('网络配置${duringSave ? '写入期间' : '生效后'}清除旧测速结果，迟到的旧响应也不再显示', (
      tester,
    ) async {
      final gate = Completer<void>();
      final client = _StubHttpClient();
      final probes = <String>[];
      final vault = _WidgetCredentialVault();
      if (duringSave) vault.writeGate = Completer<void>();
      await showNetworkPanel(tester, vault, client, (target) async {
        probes.add(target);
        if (target == NetworkProbeTargets.tmdbImage) await gate.future;
        return ConnectivityReport(
          reachable: true,
          latencyMs: 1,
          statusSummary: '旧测速-$target',
        );
      });
      await tester.tap(find.byKey(const ValueKey('probe_tmdb_api')));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
      expect(find.text('旧测速-tmdb_api'), findsOneWidget);
      final image = find.byKey(const ValueKey('probe_tmdb_image'));
      await tester.ensureVisible(image);
      await tester.pumpAndSettle();
      await tester.tap(image);
      await tester.pump();
      expect(probes, [
        NetworkProbeTargets.tmdbApi,
        NetworkProbeTargets.tmdbImage,
      ]);
      await tester.enterText(find.byType(EditableText).first, 'fixture-new');
      await tester.pump(KonataTheme.settingsAutoSaveDebounce);
      expect(client.config.credential, duringSave ? '' : 'fixture-new');
      gate.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('旧测速-'), findsNothing);
      vault.writeGate?.complete();
      await tester.pumpAndSettle();
      expect(client.config.credential, 'fixture-new');
    });
  }

  for (final (label, size, width, platform, target) in [
    (
      '手机竖屏',
      const Size(375.4, 834.5),
      375.4,
      KonataPlatform.androidPhone,
      TargetPlatform.android,
    ),
    (
      '平板竖屏内容栏',
      const Size(812.8, 1219.2),
      460.0,
      KonataPlatform.androidTablet,
      TargetPlatform.android,
    ),
    (
      '平板分屏窄栏',
      const Size(812.8, 1219.2),
      290.0,
      KonataPlatform.androidTablet,
      TargetPlatform.android,
    ),
    (
      '平板横屏内容栏',
      const Size(1219.2, 812.8),
      900.0,
      KonataPlatform.androidTablet,
      TargetPlatform.android,
    ),
    (
      'Windows 最小窗口内容栏',
      const Size(947, 613.5),
      600.0,
      KonataPlatform.windows,
      TargetPlatform.windows,
    ),
  ]) {
    testWidgets('刮削网络卡头完整可读及操作可达 $label', (tester) async {
      debugDefaultTargetPlatformOverride = target;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final root = Directory('.dart_tool/konata-settings-ui-audit');
      root.createSync(recursive: true);
      final dir = root.createTempSync('responsive-network-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final db = KonataDatabaseBundle.openInMemory();
      addTearDown(db.close);
      final deps = FeatureSettingsDependencies(
        databases: db,
        scopedPrefs: ScopedPrefsStore(db.userState),
        secureStorage: InMemorySecureStorage(),
        httpClient: _StubHttpClient(),
        photosStorage: PhotosStorage(storageRoot: TestStorageRoot(dir.path)),
        backupFilePort: _FakeBackupFilePort(),
        urlOpener: _FakeUrlOpener(),
        diagnosticLog: _StubLog(),
        navigator: _StubNavigator(),
        currentPlatform: platform,
        storageRoot: TestStorageRoot(dir.path),
      );
      final toast = KonataToastController();
      addTearDown(toast.dispose);
      await tester.pumpWidget(
        _buildHarness(
          deps: deps,
          toastCtrl: toast,
          child: Center(
            child: SizedBox(
              width: width,
              child: const SingleChildScrollView(child: SettingsNetworkPanel()),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final (title, action) in [
        ('TMDB API 密钥', '如何获取TMDB API'),
        ('TMDB 服务', '恢复默认'),
        ('Bangumi 服务', '恢复默认'),
        ('Fanart.tv 透明徽标', '获取个人 Key'),
      ]) {
        final text = find.text(title);
        await tester.ensureVisible(text);
        await tester.pumpAndSettle();
        expect(text, findsOneWidget);
        final para = tester.renderObject<RenderParagraph>(text);
        expect(para.didExceedMaxLines, isFalse, reason: '$label / $title 不应截断');
        for (var i = 0; i < title.length; i++) {
          expect(
            para.getBoxesForSelection(
              TextSelection(baseOffset: i, extentOffset: i + 1),
            ),
            isNotEmpty,
          );
        }
        final card = find
            .ancestor(of: text, matching: find.byType(KonataSurfaceCard))
            .first;
        final button = find.descendant(of: card, matching: find.text(action));
        expect(button, findsOneWidget);
        expect(tester.getRect(button).overlaps(tester.getRect(text)), isFalse);
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        expect(button.hitTestable(), findsOneWidget);
        final font = tester.widget<Text>(text).style!.fontSize!;
        expect(font, inInclusiveRange(16.5, 18.0), reason: '统一分区标题语义');
        expect(tester.takeException(), isNull);
      }
    });
  }
  testWidgets('网络密钥读取故障可重试、明确清除且不改健康密钥', (tester) async {
    final root = Directory('.dart_tool/konata-settings-ui-audit');
    root.createSync(recursive: true);
    final dir = root.createTempSync('credential-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    const tmdb = SettingsNetworkRepository.tmdbCredentialKey;
    const fanart = SettingsNetworkRepository.fanartClientKeyStorageKey;
    final vault = _WidgetCredentialVault()
      ..values[tmdb] = 'unreadable'
      ..values[fanart] = 'healthy'
      ..unavailable.add(tmdb);
    final deps = FeatureSettingsDependencies(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      secureStorage: vault,
      httpClient: _StubHttpClient(),
      photosStorage: PhotosStorage(storageRoot: TestStorageRoot(dir.path)),
      backupFilePort: _FakeBackupFilePort(),
      urlOpener: _FakeUrlOpener(),
      diagnosticLog: _StubLog(),
      navigator: _StubNavigator(),
      currentPlatform: KonataPlatform.androidPhone,
      storageRoot: TestStorageRoot(dir.path),
    );
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(390, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final toastCtrl = KonataToastController();
    addTearDown(toastCtrl.dispose);
    await tester.pumpWidget(
      _buildHarness(
        deps: deps,
        toastCtrl: toastCtrl,
        child: const SingleChildScrollView(child: SettingsNetworkPanel()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('TMDB API 密钥无法读取'), findsOneWidget);
    expect(find.text('重新读取'), findsOneWidget);
    expect(vault.mutations, isEmpty);
    await tester.tap(find.text('清除无法读取的密钥'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(vault.mutations, isEmpty);
    await tester.tap(find.text('重新读取'));
    await tester.pumpAndSettle();
    expect(find.textContaining('TMDB API 密钥无法读取'), findsOneWidget);
    await tester.tap(find.text('清除无法读取的密钥'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认清除'));
    await tester.pumpAndSettle();
    expect(vault.mutations, [tmdb]);
    expect(vault.values[tmdb], isNull);
    expect(vault.values[fanart], 'healthy');
    expect(find.textContaining('TMDB API 密钥无法读取'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('桌面端分栏按 order 排列分区并支持窗口材质、显示偏好持久化、诊断导出与外链交互', (tester) async {
    final tempDir = Directory.systemTemp.createTempSync('konata_settings_ui_');
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);

    final backupPort = _FakeBackupFilePort();
    final urlOpener = _FakeUrlOpener();
    final materials = <KonataWindowMaterial>[];
    final ambients = <bool>[];
    final themes = <ThemeMode>[];

    final externalSections = <SettingsSectionContribution>[
      SettingsSectionContribution(
        id: 'display_test_child',
        title: '扩展面板标题',
        iconKey: 'display',
        order: 10,
        parentSectionId: displaySettingsSectionId,
        viewBuilder: (_) => const Text('显示扩展内容'),
      ),
      SettingsSectionContribution(
        id: 'ext_desktop_player',
        title: '外部播放器（仅桌面）',
        subtitle: '仅 Windows 平台可见',
        iconKey: 'player',
        order: 30,
        supportedPlatforms: const <KonataPlatform>{KonataPlatform.windows},
        viewBuilder: (_) => const Text('桌面外部播放器占位面板'),
      ),
      SettingsSectionContribution(
        id: 'ext_sync',
        title: '跨设备同步服务',
        subtitle: '全平台通用的外部注入设置项',
        iconKey: 'sync',
        order: 50,
        viewBuilder: (_) => const Text('外部注入跨设备同步面板'),
      ),
    ];

    final deps = FeatureSettingsDependencies(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      secureStorage: InMemorySecureStorage(),
      httpClient: _StubHttpClient(),
      photosStorage: PhotosStorage(storageRoot: TestStorageRoot(tempDir.path)),
      backupFilePort: backupPort,
      urlOpener: urlOpener,
      diagnosticLog: _StubLog(),
      navigator: _StubNavigator(),
      currentPlatform: KonataPlatform.windows,
      storageRoot: TestStorageRoot(tempDir.path),
      sections: externalSections,
      onThemeModeChanged: themes.add,
      onAmbientBackdropChanged: ambients.add,
      onWindowMaterialChanged: materials.add,
    );

    expect(featureSettingsManifest.id, equals('feature_settings'));
    expect(featureSettingsManifest.navSections.single.id, equals('settings'));
    expect(featureSettingsManifest.settingsSections.length, equals(4));

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final toastCtrl = KonataToastController();
    addTearDown(toastCtrl.dispose);

    await tester.pumpWidget(
      _buildHarness(
        deps: deps,
        toastCtrl: toastCtrl,
        child:
            featureSettingsManifest.navSections.single.viewBuilder(
                  const ViewSlotContext(),
                )
                as Widget,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('外观'), findsOneWidget);
    expect(find.text('显示与存储'), findsOneWidget);
    expect(find.text('刮削与网络'), findsOneWidget);
    expect(find.text('外部播放器（仅桌面）'), findsOneWidget);
    expect(find.text('跨设备同步服务'), findsOneWidget);
    expect(find.text('关于'), findsOneWidget);

    // 验证按 order 升序排列：appearance(10) < display(15) < network(20) < ext_desktop_player(30) < ext_sync(50)。
    final appearanceTop = tester.getTopLeft(find.text('外观')).dy;
    final displayTop = tester.getTopLeft(find.text('显示与存储')).dy;
    final networkTop = tester.getTopLeft(find.text('刮削与网络')).dy;
    final desktopExtTop = tester.getTopLeft(find.text('外部播放器（仅桌面）')).dy;
    final syncExtTop = tester.getTopLeft(find.text('跨设备同步服务')).dy;
    expect(appearanceTop, lessThan(displayTop));
    expect(displayTop, lessThan(networkTop));
    expect(networkTop, lessThan(desktopExtTop));
    expect(desktopExtTop, lessThan(syncExtTop));

    // 默认选中外观面板：三张主题预览卡片与流光氛围开关完整呈现，无云母切换。
    expect(find.text('影院黑曜石'), findsOneWidget);
    expect(find.text('画册米白'), findsOneWidget);
    expect(find.text('自动适配系统'), findsOneWidget);
    expect(find.text('窗口材质'), findsNothing);
    expect(find.text('云母'), findsNothing);
    expect(find.text('云母变体'), findsNothing);
    expect(find.text('流光氛围画布'), findsOneWidget);
    expect(materials, isEmpty);

    await tester.tap(
      find.byKey(const ValueKey('settings_ambient_canvas_switch')),
    );
    await tester.pumpAndSettle();
    expect(ambients, equals(<bool>[true]));

    await tester.tap(find.text('显示与存储'));
    await tester.pumpAndSettle();
    expect(find.text('扩展面板标题'), findsNothing);
    expect(find.text('显示扩展内容'), findsOneWidget);
    expect(find.text('本地图片存储'), findsOneWidget);

    // 切换至外部注入面板。
    await tester.tap(find.text('外部播放器（仅桌面）'));
    await tester.pumpAndSettle();
    expect(find.text('桌面外部播放器占位面板'), findsOneWidget);

    // 切换至「关于」验证结构化诊断包导出与外链打开。
    await tester.tap(find.text('关于'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Schema v3'), findsNothing);
    expect(find.text('供开发者排查问题'), findsOneWidget);
    expect(find.text('版本 1.0.0'), findsOneWidget);
    await tester.tap(find.text('导出日志（JSON）'));
    await tester.pumpAndSettle();
    expect(backupPort.savedFiles.length, equals(1));

    await tester.tap(find.text('ClainSt/Konata'));
    await tester.pump();
    expect(urlOpener.openedUris.single.host, equals('github.com'));
  });

  testWidgets('手机端按平台过滤桌面专属分区、隐藏窗口材质并支持二级页面推入与返回', (tester) async {
    final tempDir = Directory.systemTemp.createTempSync(
      'konata_settings_phone_',
    );
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);
    final detailStates = <bool>[];
    final selectedModes = <ThemeMode>[];

    final deps = FeatureSettingsDependencies(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      secureStorage: InMemorySecureStorage(),
      httpClient: _StubHttpClient(),
      photosStorage: PhotosStorage(storageRoot: TestStorageRoot(tempDir.path)),
      backupFilePort: _FakeBackupFilePort(),
      urlOpener: _FakeUrlOpener(),
      diagnosticLog: _StubLog(),
      navigator: _StubNavigator(),
      currentPlatform: KonataPlatform.androidPhone,
      storageRoot: TestStorageRoot(tempDir.path),
      onThemeModeChanged: selectedModes.add,
      onDetailVisibilityChanged: detailStates.add,
      sections: [
        SettingsSectionContribution(
          id: 'win_only',
          title: 'Windows 桌面独占项',
          iconKey: 'player',
          order: 30,
          supportedPlatforms: const <KonataPlatform>{KonataPlatform.windows},
          viewBuilder: (_) => const SizedBox.shrink(),
        ),
        SettingsSectionContribution(
          id: 'mobile_ext',
          title: '全平台扩展设置',
          subtitle: '支持移动端与桌面端的外部扩展面板',
          iconKey: 'sync',
          order: 50,
          viewBuilder: (_) => const Text('全平台扩展设置正文'),
        ),
      ],
    );

    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(390, 780);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final toastCtrl = KonataToastController();
    addTearDown(toastCtrl.dispose);

    await tester.pumpWidget(
      _buildHarness(
        deps: deps,
        toastCtrl: toastCtrl,
        child: const SettingsPage(),
      ),
    );
    await tester.pumpAndSettle();

    // 桌面独占扩展项必须被严格过滤。
    expect(find.text('Windows 桌面独占项'), findsNothing);
    expect(find.text('全平台扩展设置'), findsOneWidget);

    // 手机一级列表点击进入二级详情路由，且自动隐藏桌面窗口材质区块。
    await tester.tap(find.text('外观'));
    await tester.pumpAndSettle();
    expect(detailStates.last, isTrue);
    expect(find.text('浅色模式'), findsOneWidget);
    expect(find.text('窗口材质'), findsNothing);
    expect(find.text('流光氛围画布'), findsNothing);

    await tester.tap(find.text('浅色模式'));
    await tester.pumpAndSettle();
    expect(selectedModes, equals(<ThemeMode>[ThemeMode.light]));

    // 返回手机一级分类页。
    await tester.tap(find.byKey(const ValueKey('settings_detail_back')));
    await tester.pumpAndSettle();
    expect(detailStates.last, isFalse);
    expect(find.text('全平台扩展设置'), findsOneWidget);
  });

  testWidgets('兼容旧深链 storage 并支持刮削网络测速与自定义图片清理弹窗', (tester) async {
    final tempDir = Directory.systemTemp.createTempSync(
      'konata_settings_deep_',
    );
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);

    final photosStorage = PhotosStorage(
      storageRoot: TestStorageRoot(tempDir.path),
    );
    final photosRoot = await photosStorage.resolveRootDirectory();
    final orphanThumb = File(
      p.join(photosRoot.path, '已移除旧作 [orphan_1]', 'thumbnails', 'ep01.jpg'),
    )..createSync(recursive: true);
    orphanThumb.writeAsBytesSync(List<int>.filled(1024, 5));

    final deps = FeatureSettingsDependencies(
      databases: db,
      scopedPrefs: ScopedPrefsStore(db.userState),
      secureStorage: InMemorySecureStorage(),
      httpClient: _StubHttpClient(),
      photosStorage: photosStorage,
      backupFilePort: _FakeBackupFilePort(),
      urlOpener: _FakeUrlOpener(),
      diagnosticLog: _StubLog(),
      navigator: _StubNavigator(),
      currentPlatform: KonataPlatform.windows,
      storageRoot: TestStorageRoot(tempDir.path),
      connectivityProbeOverride: (targetId) async => ConnectivityReport(
        reachable: true,
        latencyMs: 42,
        resolvedAddress: targetId,
        statusSummary: '官方直连成功 (42ms)',
      ),
    );

    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.physicalSize = const Size(1280, 820);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final toastCtrl = KonataToastController();
    addTearDown(toastCtrl.dispose);

    await tester.pumpWidget(
      _buildHarness(
        deps: deps,
        toastCtrl: toastCtrl,
        child: const SettingsPage(initialSectionId: 'storage'),
      ),
    );
    await tester.pumpAndSettle();

    // 后台文件遍历由独立线程完成，界面动画结束时真实文件读取可能还在继续。
    Future<void> waitForPhotos() async {
      final deadline = Stopwatch()..start();
      while (find.text('统计中...').evaluate().isNotEmpty &&
          deadline.elapsed < const Duration(seconds: 5)) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.text('统计中...'), findsNothing);
    }

    await waitForPhotos();

    // 旧深链 `storage` 自动落地到「显示与存储」面板。
    expect(find.text('本地图片存储'), findsOneWidget);
    expect(find.text('本地图片存储'), findsOneWidget);
    expect(find.text('打开 photos 文件夹'), findsOneWidget);

    // 打开「自定义图片清理」弹窗并执行精确清理。
    await tester.tap(
      find.byKey(const ValueKey('settings_photos_custom_cleanup_button')),
    );
    await tester.pumpAndSettle();
    expect(find.text('自定义图片清理'), findsOneWidget);
    expect(find.text('残留目录'), findsOneWidget);
    await tester.tap(find.text('清理所选'));
    await tester.pumpAndSettle();
    await waitForPhotos();
    expect(orphanThumb.existsSync(), isFalse);

    // 切换至「刮削与网络」并运行连通测速。
    await tester.tap(find.text('刮削与网络'));
    await tester.pumpAndSettle();
    expect(find.text('TMDB API 密钥'), findsOneWidget);
    expect(find.text('离线动画映射表'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('probe_tmdb_api')));
    await tester.pumpAndSettle();
    expect(find.text('官方直连成功 (42ms)'), findsOneWidget);

    expect(tester.takeException(), isNull);
  });

  testWidgets('四端标准视口切换各设置面板保持零溢出与零异常', (tester) async {
    final tempDir = Directory.systemTemp.createTempSync('konata_settings_vp_');
    addTearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    final db = KonataDatabaseBundle.openInMemory();
    addTearDown(db.close);

    final viewports =
        <
          ({
            String label,
            Size size,
            TargetPlatform target,
            KonataPlatform platform,
          })
        >[
          (
            label: '手机竖屏',
            size: const Size(390, 780),
            target: TargetPlatform.android,
            platform: KonataPlatform.androidPhone,
          ),
          (
            label: '手机横屏',
            size: const Size(780, 390),
            target: TargetPlatform.android,
            platform: KonataPlatform.androidPhone,
          ),
          (
            label: '平板横屏',
            size: const Size(1024, 700),
            target: TargetPlatform.android,
            platform: KonataPlatform.androidTablet,
          ),
          (
            label: '桌面宽屏',
            size: const Size(1440, 900),
            target: TargetPlatform.windows,
            platform: KonataPlatform.windows,
          ),
        ];

    for (final vp in viewports) {
      debugDefaultTargetPlatformOverride = vp.target;
      tester.view.physicalSize = vp.size;
      tester.view.devicePixelRatio = 1.0;

      final deps = FeatureSettingsDependencies(
        databases: db,
        scopedPrefs: ScopedPrefsStore(db.userState),
        secureStorage: InMemorySecureStorage(),
        httpClient: _StubHttpClient(),
        photosStorage: PhotosStorage(
          storageRoot: TestStorageRoot(tempDir.path),
        ),
        backupFilePort: _FakeBackupFilePort(),
        urlOpener: _FakeUrlOpener(),
        diagnosticLog: _StubLog(),
        navigator: _StubNavigator(),
        currentPlatform: vp.platform,
        storageRoot: TestStorageRoot(tempDir.path),
      );
      final toastCtrl = KonataToastController();

      await tester.pumpWidget(
        _buildHarness(
          deps: deps,
          toastCtrl: toastCtrl,
          child: const SettingsPage(),
        ),
      );
      await tester.pumpAndSettle();

      if (vp.platform == KonataPlatform.androidPhone) {
        for (final label in const <String>['外观', '显示与存储', '刮削与网络', '关于']) {
          await tester.tap(find.text(label));
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: '${vp.label} 进入「$label」不应发生溢出或异常',
          );
          await tester.tap(find.byKey(const ValueKey('settings_detail_back')));
          await tester.pumpAndSettle();
        }
      } else {
        for (final label in const <String>['外观', '显示与存储', '刮削与网络', '关于']) {
          await tester.tap(find.text(label));
          await tester.pumpAndSettle();
          expect(
            tester.takeException(),
            isNull,
            reason: '${vp.label} 切换「$label」不应发生溢出或异常',
          );
        }
      }

      toastCtrl.dispose();
    }

    debugDefaultTargetPlatformOverride = null;
    tester.view.reset();
  });
}
