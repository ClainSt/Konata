import 'dart:async';
import 'dart:convert';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:flutter/foundation.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_design_system/konata_design_system.dart';
import 'package:konata_storage/konata_storage.dart';

import '../data/photos_cleanup_scanner.dart';
import '../data/settings_network_repository.dart';
import '../data/settings_prefs.dart';

/// 连通性探测目标标识常量。
abstract final class NetworkProbeTargets {
  /// TMDB 官方及备用 API 接口。
  static const String tmdbApi = 'tmdb_api';

  /// TMDB 官方及备用图片节点。
  static const String tmdbImage = 'tmdb_image';

  /// Bangumi 官方及备用 API 接口。
  static const String bangumiApi = 'bangumi_api';

  /// Bangumi 官方及备用封面图片节点。
  static const String bangumiImage = 'bangumi_image';

  /// Fanart 接口节点。
  static const String fanartApi = 'fanart_api';

  /// Fanart 图片节点。
  static const String fanartImage = 'fanart_image';
}

/// 可选外部网络连通探测回调（供宿主覆盖或单元测试模拟）。
typedef NetworkConnectivityProbe =
    Future<ConnectivityReport> Function(String targetId);

/// 通用设置控制器（状态层严格保持零 Riverpod）。
///
/// 统筹外观与主题持久化、详情展示偏好持久化、网络与元数据凭据存取、
/// 离线动画映射表检查、图片占用统计清理、脱敏诊断日志导出与外链打开。
final class SettingsController extends ChangeNotifier {
  /// 创建通用设置控制器。
  SettingsController({
    required KonataDatabaseBundle databases,
    required ScopedPrefsStore scopedPrefs,
    required SecureStoragePort secureStorage,
    required this._httpClient,
    required PhotosStorage photosStorage,
    required this._backupFilePort,
    required this._urlOpener,
    required this._diagnosticLog,
    this._appVersion = KonataAppVersion.release,
    this._onThemeModeChanged,
    this._onAmbientBackdropChanged,
    this._onWindowMaterialChanged,
    this._onNetworkConfigChanged,
    this._connectivityProbeOverride,
    StorageRootPort? storageRoot,
    Future<Uint8List?> Function(String assetPath)? bundledMappingAssetLoader,
  }) : _appearanceRepo = SettingsAppearanceRepository(scopedPrefs),
       _networkRepo = SettingsNetworkRepository(
         scopedPrefs: scopedPrefs,
         secureStorage: secureStorage,
       ),
       _photosScanner = PhotosCleanupScanner(
         photosStorage: photosStorage,
         workDao: databases.library.works,
       ),
       _mappingUpdater = BangumiTmdbMapUpdater(
         storageRoot: storageRoot ?? const PortableStorageRootService(),
         prefsStore: scopedPrefs,
         bundledAssetLoader: bundledMappingAssetLoader,
       ) {
    _appearance = _appearanceRepo.read();
    _networkConfig = _httpClient.config;
    _appearanceSub = _appearanceRepo.watch().listen((next) {
      _appearance = next;
      _safeNotify();
    });
    unawaited(initialize());
  }

  final KonataHttpClientPort _httpClient;
  final BackupFilePort _backupFilePort;
  final UrlOpenerPort _urlOpener;
  final DiagnosticLogPort _diagnosticLog;
  final String _appVersion;
  final ValueChanged<ThemeMode>? _onThemeModeChanged;
  final ValueChanged<bool>? _onAmbientBackdropChanged;
  final ValueChanged<KonataWindowMaterial>? _onWindowMaterialChanged;
  final ValueChanged<KonataNetworkConfig>? _onNetworkConfigChanged;
  final NetworkConnectivityProbe? _connectivityProbeOverride;

  final SettingsAppearanceRepository _appearanceRepo;
  final SettingsNetworkRepository _networkRepo;
  final PhotosCleanupScanner _photosScanner;
  final BangumiTmdbMapUpdater _mappingUpdater;

  StreamSubscription<SettingsAppearancePrefs>? _appearanceSub;
  bool _disposed = false;

  late SettingsAppearancePrefs _appearance;
  late KonataNetworkConfig _networkConfig;
  KonataNetworkConfig? _networkEditDraft;
  bool _isLoadingNetwork = true;
  bool _isSavingNetwork = false;
  bool _networkConfigAvailable = false;
  String? _networkConfigError;
  bool _invalidNetworkDraft = false;
  final _unreadableNetworkKeys = <String>{};
  Future<void>? _networkLoadFuture;
  Future<bool> _networkSaveTail = Future<bool>.value(true);

  static const _networkCredentialLabels = {
    SettingsNetworkRepository.tmdbCredentialKey: 'TMDB API 密钥',
    SettingsNetworkRepository.fanartClientKeyStorageKey: 'Fanart 个人客户端密钥',
    SettingsNetworkRepository.fanartApiKeyOverrideStorageKey: 'Fanart 自定义项目密钥',
  };
  Future<PhotosCleanupSnapshot>? _photoScan;
  bool _isExportingDiagnostics = false;
  bool _isUpdatingMapping = false;
  String? _photosRootPath;
  PhotosCleanupSnapshot? _photosSnapshot;
  BangumiTmdbSnapshot? _mappingSnapshot;
  BangumiTmdbUpdateResult? _mappingUpdateResult;
  final Map<String, ConnectivityReport> _probeReports =
      <String, ConnectivityReport>{};
  final Set<String> _probingTargets = <String>{};
  int _networkRevision = 0;

  /// 应用当前展示版本号。
  String get appVersion => _appVersion;

  /// 当前主题外观配置。
  SettingsAppearancePrefs get appearance => _appearance;

  /// 当前生效的主题模式。
  ThemeMode get themeMode => _appearance.themeMode;

  /// 当前是否开启柔和流光背景。
  bool get ambientBackdropEnabled => _appearance.ambientBackdropEnabled;

  /// 当前 Windows 桌面原生 DWM 窗口材质。
  KonataWindowMaterial get windowMaterial => _appearance.windowMaterial;

  /// 当前加载的网络与元数据配置。
  KonataNetworkConfig get networkConfig => _networkConfig;

  /// 面板重建时恢复最后一次提交的草稿。网络请求只使用已保存的配置。
  KonataNetworkConfig get networkEditorConfig =>
      _networkEditDraft ?? _networkConfig;

  /// 是否正在读取安全凭据存储中的网络配置。
  bool get isLoadingNetwork => _isLoadingNetwork;

  /// 是否正在保存网络配置。
  bool get isSavingNetwork => _isSavingNetwork;

  /// 非敏感网络配置已成功加载，允许编辑；单个密钥不可读不阻断其他字段。
  bool get networkConfigAvailable => _networkConfigAvailable;

  /// 整体读取或写入失败后的安全提示；必须重新读取后才可继续编辑。
  String? get networkConfigError => _networkConfigError;

  /// 不可读密钥的显示名称；空值仅用于显示，不表示存储中的凭据已删除。
  List<String> get unreadableNetworkCredentialLabels => [
    for (final key in _unreadableNetworkKeys)
      _networkCredentialLabels[key] ?? '网络密钥',
  ];

  /// 是否正在扫描图片缓存目录。
  bool get isScanningPhotos => _photoScan != null;

  /// 是否正在生成并导出脱敏诊断日志。
  bool get isExportingDiagnostics => _isExportingDiagnostics;

  /// 是否正在检查离线动画映射表增量更新。
  bool get isUpdatingMapping => _isUpdatingMapping;

  /// 最近解析到的本地图片存储根目录路径。
  String? get photosRootPath => _photosRootPath;

  /// 最近一次图片磁盘占用扫描快照。
  PhotosCleanupSnapshot? get photosSnapshot => _photosSnapshot;

  /// 当前已加载的离线动画映射表快照。
  BangumiTmdbSnapshot? get mappingSnapshot => _mappingSnapshot;

  /// 最近一次离线映射表检查更新结果。
  BangumiTmdbUpdateResult? get mappingUpdateResult => _mappingUpdateResult;

  /// 各个探测目标的最新连通性测速报告。
  Map<String, ConnectivityReport> get probeReports =>
      Map<String, ConnectivityReport>.unmodifiable(_probeReports);

  /// 判定指定节点是否正在测速。
  bool isProbingTarget(String targetId) => _probingTargets.contains(targetId);

  /// 诊断日志详细模式是否已开启。
  bool get verboseDiagnosticsEnabled => _diagnosticLog.verboseEnabled;

  /// 当前诊断日志统计计数。
  DiagnosticSummaryCounts get diagnosticCounts => _diagnosticLog.summaryCounts;

  /// 当前诊断故障摘要条目列表。
  List<DiagnosticFaultSummary> get diagnosticFaults =>
      _diagnosticLog.summarizeFaults();

  /// 初始化异步状态：载入安全凭据区、映射表快照与本地图片统计。
  Future<void> initialize() async {
    await loadNetworkConfig();
    if (_disposed) return;
    await loadMappingSnapshot();
    if (!_disposed) await refreshPhotosStorage();
  }

  /// 切换并持久化主题模式，同时通知宿主壳层更新。
  void setThemeMode(ThemeMode next) {
    if (_appearance.themeMode == next) {
      return;
    }
    _appearance = _appearance.copyWith(themeMode: next);
    _appearanceRepo.save(_appearance);
    _onThemeModeChanged?.call(next);
    _safeNotify();
  }

  /// 切换并持久化柔和流光背景开关，同时通知宿主壳层更新。
  void setAmbientBackdropEnabled(bool enabled) {
    if (_appearance.ambientBackdropEnabled == enabled) {
      return;
    }
    _appearance = _appearance.copyWith(ambientBackdropEnabled: enabled);
    _appearanceRepo.save(_appearance);
    _onAmbientBackdropChanged?.call(enabled);
    _safeNotify();
  }

  /// 保持并持久化统一的 Windows 桌面透明亚克力底衬（忽略旧云母等切换变体）。
  void setWindowMaterial(KonataWindowMaterial next) {
    const normalized = KonataWindowMaterial.acrylic;
    if (_appearance.windowMaterial == normalized) {
      return;
    }
    _appearance = _appearance.copyWith(windowMaterial: normalized);
    _appearanceRepo.save(_appearance);
    _onWindowMaterialChanged?.call(normalized);
    _safeNotify();
  }

  /// 合并并发加载请求，并在已排队的保存完成后重新读取生效配置。
  Future<void> loadNetworkConfig() {
    final current = _networkLoadFuture;
    if (current != null) return current;
    if (_disposed) return Future<void>.value();
    _isLoadingNetwork = true;
    _invalidateNetworkProbes();
    final future = _performNetworkLoad();
    _networkLoadFuture = future;
    _safeNotify();
    unawaited(
      future.whenComplete(() {
        if (identical(_networkLoadFuture, future)) _networkLoadFuture = null;
      }),
    );
    return future;
  }

  Future<void> _performNetworkLoad() async {
    try {
      // 等待已提交的编辑意图，防止旧读取结果反向覆盖新保存。
      await _networkSaveTail;
      if (_disposed) return;
      final failures = <String, ({Object error, StackTrace stack})>{};
      String? addressWarning;
      final loaded = await _networkRepo.load(
        onInvalidAddresses: (labels) {
          addressWarning = '已忽略旧设置中的无效地址（${labels.join('、')}），请确认后重新填写';
        },
        onCredentialReadFailure: (key, error, stack) {
          failures[key] = (error: error, stack: stack);
        },
      );
      if (_disposed) return;
      _unreadableNetworkKeys
        ..clear()
        ..addAll(failures.keys);
      _networkEditDraft = null;
      _networkConfig = loaded;
      _httpClient.updateConfig(loaded);
      _networkConfigAvailable = true;
      _networkConfigError = addressWarning;
      _invalidNetworkDraft = false;
      for (final failure in failures.entries) {
        _recordNetworkFault(
          code: 'SETTINGS_NETWORK_CREDENTIAL_READ_FAILED',
          message: '无法读取本机网络密钥',
          error: failure.value.error,
          stack: failure.value.stack,
          context: {'credential': _networkCredentialLabels[failure.key]},
        );
      }
    } catch (error, stack) {
      if (_disposed) return;
      _networkConfigAvailable = false;
      _networkConfigError = '无法读取网络设置，请重试';
      _recordNetworkFault(
        code: 'SETTINGS_NETWORK_LOAD_FAILED',
        message: _networkConfigError!,
        error: error,
        stack: stack,
      );
    } finally {
      _isLoadingNetwork = false;
      _safeNotify();
    }
  }

  void _recordNetworkFault({
    required String code,
    required String message,
    required Object error,
    required StackTrace stack,
    Map<String, Object?> context = const {},
  }) {
    // 安全存储异常可能携带原始密钥，只保留错误类型、槽位与堆栈。
    _diagnosticLog.logError(
      subsystem: DiagnosticSubsystem.network,
      code: code,
      message: message,
      error: StateError(error.runtimeType.toString()),
      stackTrace: stack,
      source: 'SettingsController',
      context: context,
    );
  }

  /// 载入当前生效的 Bangumi ↔ TMDB 离线映射表快照。
  Future<void> loadMappingSnapshot() async {
    try {
      final snapshot = await _mappingUpdater.loadActiveSnapshot();
      if (_disposed) {
        return;
      }
      _mappingSnapshot = snapshot;
      _safeNotify();
    } catch (_) {
      // 无内置资产或离线环境保持空态兜底，不阻断设置页初始化。
    }
  }

  /// 手动检查并更新离线动画映射表增量快照。
  Future<BangumiTmdbUpdateResult> checkBangumiTmdbMappingUpdate() async {
    _isUpdatingMapping = true;
    _safeNotify();
    try {
      final result = await _mappingUpdater.checkAndUpdateIfDue(
        force: true,
        networkConfig: _networkConfig,
      );
      if (!_disposed) {
        _mappingUpdateResult = result;
        _mappingSnapshot = result.snapshot;
      }
      return result;
    } finally {
      _isUpdatingMapping = false;
      _safeNotify();
    }
  }

  /// 顺序保存编辑意图；只修改相对已加载配置实际变化的凭据槽。
  Future<bool> saveNetworkConfig(KonataNetworkConfig next) {
    if (_isLoadingNetwork || !_networkConfigAvailable) {
      return Future<bool>.value(false);
    }
    // 返回面板时，前一轮写入可能尚未开始，先同步记录编辑意图。
    _networkEditDraft = next;
    final result = _networkSaveTail.then((_) => _saveLoadedNetworkConfig(next));
    _networkSaveTail = result;
    return result;
  }

  /// 防抖计时结束后写入可能仍未完成，测速等操作须等到最后一次提交生效。
  Future<bool> waitForNetworkSaves() async {
    Future<bool> last;
    do {
      last = _networkSaveTail;
      await last;
    } while (!_disposed && !identical(last, _networkSaveTail));
    return !_disposed &&
        !_isLoadingNetwork &&
        _networkConfigAvailable &&
        !_invalidNetworkDraft;
  }

  // 新配置开始读取或写入时，旧测速就已不能代表当前编辑内容。
  void _invalidateNetworkProbes() {
    _networkRevision++;
    _probeReports.clear();
    _probingTargets.clear();
  }

  /// 用户明确确认后仅清除确认时仍不可读的密钥，不清除其他健康凭据。
  Future<bool> clearUnreadableNetworkCredentials(List<String> confirmedLabels) {
    if (_isLoadingNetwork || !_networkConfigAvailable) {
      return Future<bool>.value(false);
    }
    final result = _networkSaveTail.then<bool>((_) {
      final currentLabels = unreadableNetworkCredentialLabels;
      if (currentLabels.isEmpty ||
          currentLabels.length != confirmedLabels.length ||
          !currentLabels.every(confirmedLabels.contains)) {
        return false;
      }
      return _saveLoadedNetworkConfig(
        _networkConfig,
        clearUnreadable: Set<String>.of(_unreadableNetworkKeys),
      );
    });
    _networkSaveTail = result;
    return result;
  }

  Future<bool> _saveLoadedNetworkConfig(
    KonataNetworkConfig next, {
    Set<String> clearUnreadable = const {},
  }) async {
    if (!_networkConfigAvailable) return false;
    // 用户可能尚在输入。无效草稿不写任何槽位，也不能拿上次的有效地址测速。
    final addressError = SettingsNetworkRepository.addressValidationError(next);
    if (addressError != null) {
      _invalidateNetworkProbes();
      _invalidNetworkDraft = true;
      _networkConfigError = addressError;
      _safeNotify();
      return false;
    }
    _isSavingNetwork = true;
    _invalidateNetworkProbes();
    _safeNotify();
    try {
      final previous = SettingsNetworkRepository.credentialValues(
        _networkConfig,
      );
      final changed = {
        ...clearUnreadable,
        for (final entry in SettingsNetworkRepository.credentialValues(
          next,
        ).entries)
          if (entry.value != previous[entry.key]) entry.key,
      };
      // 不可读槽位加载为空；没有实际输入的留空字段绝不能覆盖原密文。
      await _networkRepo.save(next, credentialKeys: changed);
      _unreadableNetworkKeys.removeAll(changed);
      if (_disposed) return true;
      _networkConfigError = null;
      _invalidNetworkDraft = false;
      if (identical(_networkEditDraft, next)) _networkEditDraft = null;
      _networkConfig = next;
      _httpClient.updateConfig(next);
      _onNetworkConfigChanged?.call(next);
      _diagnosticLog.logEvent(
        subsystem: DiagnosticSubsystem.network,
        code: 'SETTINGS_NETWORK_SAVED',
        message: '已更新网络代理、备用镜像与元数据凭据配置',
        source: 'SettingsController',
      );
      return true;
    } catch (error, stack) {
      // 分槽写入可能已部分提交；禁止继续以旧快照自动保存，等待明确重新读取。
      _networkConfigAvailable = false;
      _networkConfigError = '网络设置保存失败，请重新读取后再编辑';
      _recordNetworkFault(
        code: 'SETTINGS_NETWORK_SAVE_FAILED',
        message: _networkConfigError!,
        error: error,
        stack: stack,
      );
      return false;
    } finally {
      _isSavingNetwork = false;
      _safeNotify();
    }
  }

  /// 恢复默认网络镜像与代理设置（保留已保存的 TMDB 与 Fanart 密钥）。
  Future<void> resetMirrorsAndProxyPreservingKeys() async {
    const defaults = KonataNetworkConfig();
    final next = _networkConfig.copyWith(
      tmdbBackupApiBase: defaults.tmdbBackupApiBase,
      tmdbBackupImageBase: defaults.tmdbBackupImageBase,
      bangumiBackupApiBase: defaults.bangumiBackupApiBase,
      bangumiBackupImageBase: defaults.bangumiBackupImageBase,
      fanartBackupApiBase: defaults.fanartBackupApiBase,
      fanartBackupImageBase: defaults.fanartBackupImageBase,
      proxyMode: defaults.proxyMode,
      proxyUrl: defaults.proxyUrl,
    );
    await saveNetworkConfig(next);
  }

  /// 对指定目标执行连通性测速探测并更新报告快照。
  Future<ConnectivityReport> runConnectivityProbe(String targetId) async {
    final revision = _networkRevision;
    _probingTargets.add(targetId);
    _safeNotify();
    try {
      final ConnectivityReport report;
      final override = _connectivityProbeOverride;
      if (override != null) {
        report = await override(targetId);
      } else if (_httpClient is KonataHttpClient) {
        report = await switch (targetId) {
          NetworkProbeTargets.tmdbApi => _httpClient.testTmdbApiConnectivity(),
          NetworkProbeTargets.tmdbImage =>
            _httpClient.testTmdbImageConnectivity(),
          NetworkProbeTargets.bangumiApi =>
            _httpClient.testBangumiApiConnectivity(),
          NetworkProbeTargets.bangumiImage =>
            _httpClient.testBangumiImageConnectivity(),
          NetworkProbeTargets.fanartApi =>
            _httpClient.testFanartApiConnectivity(),
          NetworkProbeTargets.fanartImage =>
            _httpClient.testFanartImageConnectivity(),
          _ => _httpClient.testTmdbApiConnectivity(),
        };
      } else {
        report = await _probeWithGenericPort(targetId);
      }

      if (!_disposed && revision == _networkRevision) {
        _probeReports[targetId] = report;
      }
      return report;
    } finally {
      if (revision == _networkRevision) {
        _probingTargets.remove(targetId);
        _safeNotify();
      }
    }
  }

  /// 同一轮刷新复用后台统计，清理后的扫描独立于先前仍在读取的旧目录。
  Future<PhotosCleanupSnapshot> refreshPhotosStorage({
    bool afterCleanup = false,
  }) {
    final active = _photoScan;
    if (active != null && !afterCleanup) return active;
    late final Future<PhotosCleanupSnapshot> request;
    request = _photosScanner
        .scanSnapshot()
        .then((snapshot) {
          if (!_disposed && identical(_photoScan, request)) {
            _photosSnapshot = snapshot;
            _photosRootPath = snapshot.globalStats.rootPath;
          }
          return snapshot;
        })
        .whenComplete(() {
          if (identical(_photoScan, request)) {
            _photoScan = null;
            _safeNotify();
          }
        });
    _photoScan = request;
    _safeNotify();
    return request;
  }

  /// 清理选中的图片类别（可选限定单个作品），完成后自动重算统计。
  Future<int> clearPhotoCategories(
    Set<PhotoStorageCategory> categories, {
    String? workId,
  }) async {
    final removed = await _photosScanner.clearCategories(
      categories,
      workId: workId,
    );
    await refreshPhotosStorage(afterCleanup: true);
    _diagnosticLog.logEvent(
      subsystem: DiagnosticSubsystem.storage,
      code: 'PHOTOS_CUSTOM_CLEANUP',
      message: '已清理 $removed 个缓存图片文件',
      source: 'SettingsController',
      context: <String, Object?>{
        'removedFiles': removed,
        'categories': categories.map((c) => c.dirName).toList(),
        'workId': ?workId,
      },
    );
    return removed;
  }

  /// 按指定作品目录集合与图片分类精确清理缓存，返回清理文件数与释放字节数。
  Future<({int removedFiles, int freedBytes})> clearCustomPhotos({
    required Set<String> workDirKeys,
    required Set<PhotoStorageCategory> categories,
  }) async {
    final result = await _photosScanner.clearCustomPhotos(
      workDirKeys: workDirKeys,
      categories: categories,
    );
    await refreshPhotosStorage(afterCleanup: true);
    _diagnosticLog.logEvent(
      subsystem: DiagnosticSubsystem.storage,
      code: 'PHOTOS_CUSTOM_CLEANUP',
      message: '已清理 ${result.removedFiles} 张图片',
      source: 'SettingsController',
      context: <String, Object?>{
        'removedFiles': result.removedFiles,
        'freedBytes': result.freedBytes,
        'works': workDirKeys.length,
        'categories': categories.map((c) => c.dirName).toList(),
      },
    );
    return result;
  }

  /// 一键清理所有可再生缓存图片（剧照与扫图微缩图）。
  Future<int> clearRegenerableCaches() async {
    final removed = await _photosScanner.clearRegenerableCaches();
    await refreshPhotosStorage(afterCleanup: true);
    return removed;
  }

  /// 切换诊断日志详细级别开关。
  void setDiagnosticVerbose(bool enabled) {
    _diagnosticLog.setVerbose(enabled);
    _safeNotify();
  }

  /// 清空当前内存中的诊断运行事件。
  void clearDiagnosticLogs() {
    _diagnosticLog.clear();
    _safeNotify();
  }

  /// 生成严格脱敏后的精简诊断定位摘要（供一键复制到剪贴板）。
  Future<String> buildCompactDiagnosticSummary() async {
    final counts = _diagnosticLog.summaryCounts;
    final faults = _diagnosticLog.summarizeFaults();
    final events = _diagnosticLog.snapshotEvents();
    final secrets = await _networkRepo.readCurrentSecretsForRedaction();

    final buf = StringBuffer()
      ..writeln('Konata $_appVersion 问题摘要')
      ..writeln(DiagnosticReadableReport.overview(counts));
    if (faults.isNotEmpty) {
      buf.writeln('最近问题：');
      for (final fault in faults.take(5)) {
        buf.writeln('- ${DiagnosticReadableReport.formatFault(fault)}');
      }
    }
    if (events.isNotEmpty) {
      final start = events.length > 12 ? events.length - 12 : 0;
      buf.writeln('最近运行记录：');
      for (final ev in events.sublist(start)) {
        buf.writeln('- ${DiagnosticReadableReport.formatEvent(ev)}');
      }
    }
    if (faults.isNotEmpty) {
      buf.writeln(
        '问题编号（供开发者查询）：${faults.take(5).map((f) => f.code).join('、')}',
      );
    }
    return _redactDiagnosticText(buf.toString(), secrets);
  }

  /// 生成严格脱敏后的诊断报告并经 [BackupFilePort.saveFile] 写入磁盘。
  ///
  /// 返回保存的文件路径；若用户取消保存则返回 `null`。
  Future<String?> exportDiagnosticBundle({bool asJson = true}) async {
    _isExportingDiagnostics = true;
    _safeNotify();
    try {
      final rawReport = asJson
          ? await _diagnosticLog.buildJsonBundle()
          : await _diagnosticLog.buildTextReport();
      final secrets = await _networkRepo.readCurrentSecretsForRedaction();
      final sanitized = asJson
          ? _redactDiagnosticJson(rawReport, secrets)
          : _redactDiagnosticText(rawReport, secrets);

      final now = DateTime.now();
      final stamp =
          '${now.year}'
          '${now.month.toString().padLeft(2, '0')}'
          '${now.day.toString().padLeft(2, '0')}_'
          '${now.hour.toString().padLeft(2, '0')}'
          '${now.minute.toString().padLeft(2, '0')}'
          '${now.second.toString().padLeft(2, '0')}';
      final ext = asJson ? 'json' : 'txt';
      final fileName = 'konata_diagnostics_$stamp.$ext';
      final bytes = Uint8List.fromList(utf8.encode(sanitized));
      return await _backupFilePort.saveFile(
        fileName: fileName,
        bytes: bytes,
        dialogTitle: asJson ? '导出日志（JSON）' : '导出日志（TXT）',
      );
    } finally {
      _isExportingDiagnostics = false;
      _safeNotify();
    }
  }

  /// 通过宿主注入的外链端口在浏览器或文件管理器中打开目标链接。
  Future<bool> openExternalUrl(Uri uri) => _urlOpener.openExternalUrl(uri);

  // 先解析字段再清洗，避免抹掉相邻结构符号或遗漏被 JSON 转义的凭据。
  String _redactDiagnosticJson(String raw, List<String> secrets) {
    try {
      final safe = jsonDecode(
        raw,
        reviver: (key, value) {
          if (key is String && DiagnosticTextSanitizer.isSensitiveKey(key)) {
            return '***';
          }
          return value is String
              ? _redactDiagnosticText(value, secrets)
              : value;
        },
      );
      return const JsonEncoder.withIndent('  ').convert(safe);
    } on FormatException {
      // 默认的解析异常会引用原文片段，不能传递给界面或日志。
      throw const FormatException('诊断报告格式无效，已中止导出');
    }
  }

  String _redactDiagnosticText(String raw, List<String> secrets) {
    var sanitized = raw;
    for (final secret in secrets) {
      sanitized = sanitized.replaceAll(secret, '[REDACTED]');
    }
    return DiagnosticTextSanitizer.redactForExport(sanitized);
  }

  Future<ConnectivityReport> _probeWithGenericPort(String targetId) async {
    final primaryUri = switch (targetId) {
      NetworkProbeTargets.tmdbImage => Uri.parse(
        '${KonataNetworkConfig.defaultImageBase}/w92/wwemzKWzjKYJFfCeiB57q3r4Bcm.png',
      ),
      NetworkProbeTargets.bangumiApi => Uri.parse(
        '${KonataNetworkConfig.defaultBangumiApiBase}/v0/subjects/1',
      ),
      NetworkProbeTargets.bangumiImage => Uri.parse(
        '${KonataNetworkConfig.defaultBangumiImageBase}/pic/cover/c/7f/ce/1_3581p.jpg',
      ),
      NetworkProbeTargets.fanartApi => Uri.parse(
        '${KonataNetworkConfig.defaultFanartApiBase}/movies/129',
      ),
      NetworkProbeTargets.fanartImage => Uri.parse(
        '${KonataNetworkConfig.defaultFanartImageBase}/fanart/movies/129/hdmovielogo/spirited-away-5215d8259099b.png',
      ),
      _ => Uri.parse('${KonataNetworkConfig.defaultApiBase}/configuration'),
    };
    final watch = Stopwatch()..start();
    try {
      final res = await _httpClient.getWithFallback(
        primaryUri,
        priority: RequestPriority.interactive,
        timeoutOverride: const Duration(seconds: 6),
      );
      watch.stop();
      final ok = res.statusCode >= 200 && res.statusCode < 500;
      return ConnectivityReport(
        reachable: ok,
        latencyMs: watch.elapsedMilliseconds,
        resolvedAddress: primaryUri.host,
        statusSummary: 'HTTP ${res.statusCode}',
        errorMessage: ok ? null : '服务响应状态码 ${res.statusCode}',
      );
    } catch (error) {
      watch.stop();
      return ConnectivityReport(
        reachable: false,
        latencyMs: watch.elapsedMilliseconds,
        resolvedAddress: primaryUri.host,
        errorMessage: NetworkErrorSanitizer.redactSecrets(error.toString()),
      );
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _networkEditDraft = null;
    _appearanceSub?.cancel();
    super.dispose();
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }
}
