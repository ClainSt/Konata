import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:path/path.dart' as p;

import '../data/konata_backup_service.dart';
import '../data/sync_device_store.dart';
import '../data/sync_models.dart';
import '../data/webdav_sync_config_repository.dart';
import '../data/webdav_sync_transport.dart';
import 'webdav_sync_coordinator.dart';

/// 供设置面板动态展示的切片元信息条目。
final class SyncSliceInfo {
  /// 创建切片元信息条目。
  const SyncSliceInfo({
    required this.sliceId,
    required this.displayName,
    required this.schemaVersion,
  });

  /// 切片稳定唯一标识。
  final String sliceId;

  /// 切片简体中文展示名称。
  final String displayName;

  /// 切片数据结构版本号。
  final int schemaVersion;
}

/// 选中 `.konata` 备份文件并完成干跑解析后的预览数据包。
final class PickedBackupArchiveData {
  /// 创建备份干跑预览数据包。
  const PickedBackupArchiveData({
    required this.fileName,
    required this.bytes,
    required this.report,
    required this.mode,
  });

  /// 所选备份文件名。
  final String fileName;

  /// 原始归档字节流（确认恢复后直接复用）。
  final Uint8List bytes;

  /// 干跑 `planMerge` 生成的恢复变更预览报告。
  final KonataBackupPreviewReport report;

  /// 本次预览采用的目标恢复策略。
  final KonataRestoreMode mode;
}

/// `feature_sync` 备份与同步页面的不可变视图状态快照（零 `Riverpod` 依赖）。
final class SyncBackupState {
  /// 创建同步与备份视图状态。
  const SyncBackupState({
    this.isInitialized = false,
    this.isExporting = false,
    this.isPreparingImport = false,
    this.isRestoring = false,
    this.isTestingWebDav = false,
    this.isSavingWebDav = false,
    this.isSyncingWebDav = false,
    this.deviceId = '',
    this.deviceName = '',
    this.availableSlices = const <SyncSliceInfo>[],
    this.exportSelectedSliceIds = const <String>{},
    this.restoreMode = KonataRestoreMode.smartMerge,
    this.lastLocalBackupAtMs,
    this.lastLocalBackupSummary,
    this.webDavConfig = const WebDavSyncConfig(),
    this.webDavConfigAvailable = false,
    this.webDavCredentialUnavailable = false,
    this.webDavConfigError,
    this.lastWebDavSyncAtMs,
    this.lastWebDavSyncSummary,
    this.webDavTestSuccessMessage,
    this.lastErrorMessage,
  });

  /// 是否已完成初始状态读取。
  final bool isInitialized;

  /// 是否正在执行本地备份导出。
  final bool isExporting;

  /// 是否正在读取并解析待导入备份。
  final bool isPreparingImport;

  /// 是否正在应用备份恢复事务。
  final bool isRestoring;

  /// 是否正在测试 WebDAV 连通性。
  final bool isTestingWebDav;

  /// 是否正在发布 WebDAV 配置及凭据。
  final bool isSavingWebDav;

  /// 是否正在执行 WebDAV 多设备分片同步。
  final bool isSyncingWebDav;

  /// 本机持久化设备标识。
  final String deviceId;

  /// 本机展示名称。
  final String deviceName;

  /// 当前已注册的全部可选同步切片元信息。
  final List<SyncSliceInfo> availableSlices;

  /// 当前勾选用于本地备份导出的切片集合。
  final Set<String> exportSelectedSliceIds;

  /// 默认本地恢复策略。
  final KonataRestoreMode restoreMode;

  /// 最近一次本地备份导出或恢复时间（UTC 毫秒）。
  final int? lastLocalBackupAtMs;

  /// 最近一次本地备份操作摘要。
  final String? lastLocalBackupSummary;

  /// 当前持久化读取的 WebDAV 配置。
  final WebDavSyncConfig webDavConfig;

  /// 配置及凭据均已读取成功；尚未成功时禁止云端操作。
  final bool webDavConfigAvailable;

  /// 仅生效凭据不可读时允许用户明确恢复密码，不允许覆盖损坏的配置。
  final bool webDavCredentialUnavailable;

  /// 配置读取故障单独保留，不能被其他操作清空。
  final String? webDavConfigError;

  /// 最近一次 WebDAV 同步时间（UTC 毫秒）。
  final int? lastWebDavSyncAtMs;

  /// 最近一次 WebDAV 同步摘要。
  final String? lastWebDavSyncSummary;

  /// 最近一次测试连接的成功提示。
  final String? webDavTestSuccessMessage;

  /// 最近一次操作异常提示（脱敏后中文说明）。
  final String? lastErrorMessage;

  /// 当前是否存在任意阻塞式后台操作。
  bool get isBusy =>
      isExporting ||
      isPreparingImport ||
      isRestoring ||
      isTestingWebDav ||
      isSavingWebDav ||
      isSyncingWebDav;

  /// 复制并修改指定状态字段。
  SyncBackupState copyWith({
    bool? isInitialized,
    bool? isExporting,
    bool? isPreparingImport,
    bool? isRestoring,
    bool? isTestingWebDav,
    bool? isSavingWebDav,
    bool? isSyncingWebDav,
    String? deviceId,
    String? deviceName,
    List<SyncSliceInfo>? availableSlices,
    Set<String>? exportSelectedSliceIds,
    KonataRestoreMode? restoreMode,
    int? lastLocalBackupAtMs,
    String? lastLocalBackupSummary,
    WebDavSyncConfig? webDavConfig,
    bool? webDavConfigAvailable,
    bool? webDavCredentialUnavailable,
    String? webDavConfigError,
    bool clearWebDavConfigError = false,
    int? lastWebDavSyncAtMs,
    String? lastWebDavSyncSummary,
    String? webDavTestSuccessMessage,
    bool clearWebDavTestSuccessMessage = false,
    String? lastErrorMessage,
    bool clearLastErrorMessage = false,
  }) {
    return SyncBackupState(
      isInitialized: isInitialized ?? this.isInitialized,
      isExporting: isExporting ?? this.isExporting,
      isPreparingImport: isPreparingImport ?? this.isPreparingImport,
      isRestoring: isRestoring ?? this.isRestoring,
      isTestingWebDav: isTestingWebDav ?? this.isTestingWebDav,
      isSavingWebDav: isSavingWebDav ?? this.isSavingWebDav,
      isSyncingWebDav: isSyncingWebDav ?? this.isSyncingWebDav,
      deviceId: deviceId ?? this.deviceId,
      deviceName: deviceName ?? this.deviceName,
      availableSlices: availableSlices ?? this.availableSlices,
      exportSelectedSliceIds:
          exportSelectedSliceIds ?? this.exportSelectedSliceIds,
      restoreMode: restoreMode ?? this.restoreMode,
      lastLocalBackupAtMs: lastLocalBackupAtMs ?? this.lastLocalBackupAtMs,
      lastLocalBackupSummary:
          lastLocalBackupSummary ?? this.lastLocalBackupSummary,
      webDavConfig: webDavConfig ?? this.webDavConfig,
      webDavConfigAvailable:
          webDavConfigAvailable ?? this.webDavConfigAvailable,
      webDavCredentialUnavailable:
          webDavCredentialUnavailable ?? this.webDavCredentialUnavailable,
      webDavConfigError: clearWebDavConfigError
          ? null
          : webDavConfigError ?? this.webDavConfigError,
      lastWebDavSyncAtMs: lastWebDavSyncAtMs ?? this.lastWebDavSyncAtMs,
      lastWebDavSyncSummary:
          lastWebDavSyncSummary ?? this.lastWebDavSyncSummary,
      webDavTestSuccessMessage: clearWebDavTestSuccessMessage
          ? null
          : (webDavTestSuccessMessage ?? this.webDavTestSuccessMessage),
      lastErrorMessage: clearLastErrorMessage
          ? null
          : (lastErrorMessage ?? this.lastErrorMessage),
    );
  }
}

/// 备份导出、干跑预览恢复与 WebDAV 自动/手动同步核心控制器（纯 `ChangeNotifier`，零 `Riverpod` 依赖）。
final class SyncBackupController extends ChangeNotifier {
  /// 创建备份与同步状态控制器。
  SyncBackupController({
    required this._backupService,
    required this._configRepository,
    required this._webDavCoordinator,
    required this._deviceStore,
    this._backupFilePort = const NoopBackupFilePort(),
    this._diagnosticLog,
    Future<Uint8List> Function(String path)? readFileBytes,
    int Function()? nowMs,
  }) : _readFileBytes = readFileBytes ?? _defaultReadFileBytes,
       _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);

  final KonataBackupService _backupService;
  final WebDavSyncConfigRepository _configRepository;
  final WebDavSyncCoordinator _webDavCoordinator;
  final SyncDeviceStore _deviceStore;
  final BackupFilePort _backupFilePort;
  final DiagnosticLogPort? _diagnosticLog;
  final Future<Uint8List> Function(String path) _readFileBytes;
  final int Function() _nowMs;

  SyncBackupState _state = const SyncBackupState();
  Timer? _periodicTimer;
  Timer? _playbackStopDebounce;
  WebDavSyncConfig? _pendingStop;
  bool _disposed = false;
  bool _configLoadInFlight = false;
  WebDavConfigRevision? _configRevision;

  /// 当前同步与备份状态快照。
  SyncBackupState get state => _state;

  /// 读取持久化设备信息、切片注册清单及 WebDAV 配置，并按需开启后台定时同步。
  Future<void> initialize({bool triggerStartupAutoSync = false}) async {
    final deviceId = _deviceStore.getOrCreateDeviceId();
    final deviceName = _deviceStore.resolveLocalDeviceName();

    final sliceInfos = <SyncSliceInfo>[
      for (final slice in _backupService.registeredSlices)
        SyncSliceInfo(
          sliceId: slice.sliceId,
          displayName: slice.displayName,
          schemaVersion: slice.schemaVersion,
        ),
    ];

    final allSliceIds = <String>{for (final info in sliceInfos) info.sliceId};
    final selectedExport = _state.exportSelectedSliceIds.isEmpty
        ? allSliceIds
        : _state.exportSelectedSliceIds.where(allSliceIds.contains).toSet();

    _setState(
      _state.copyWith(
        isInitialized: true,
        deviceId: deviceId,
        deviceName: deviceName,
        availableSlices: List<SyncSliceInfo>.unmodifiable(sliceInfos),
        exportSelectedSliceIds: Set<String>.unmodifiable(selectedExport),
        lastLocalBackupAtMs: int.tryParse(
          _deviceStore.readMeta(SyncDeviceStore.metaKeyLocalBackupLastAtMs) ??
              '',
        ),
        lastLocalBackupSummary: _deviceStore.readMeta(
          SyncDeviceStore.metaKeyLocalBackupLastSummary,
        ),
        lastWebDavSyncAtMs: int.tryParse(
          _deviceStore.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs) ?? '',
        ),
        lastWebDavSyncSummary: _deviceStore.readMeta(
          SyncDeviceStore.metaKeyWebDavLastSummary,
        ),
      ),
    );

    await _loadWebDavConfig(triggerStartupAutoSync: triggerStartupAutoSync);
  }

  /// 安全存储恢复后重新读取原配置，不因重试而主动发起启动同步。
  Future<void> retryWebDavConfig() => _loadWebDavConfig();

  Future<void> _loadWebDavConfig({bool triggerStartupAutoSync = false}) async {
    if (_disposed ||
        _configLoadInFlight ||
        !_state.isInitialized ||
        _state.isBusy ||
        _state.webDavConfigAvailable) {
      return;
    }
    _configLoadInFlight = true;
    _setState(_state.copyWith(clearWebDavConfigError: true));
    var shouldSyncOnStartup = false;
    try {
      final snapshot = await _configRepository.loadSnapshot();
      if (_disposed) return;
      _configRevision = snapshot.revision;
      final config = snapshot.config;
      _setState(
        _state.copyWith(
          webDavConfig: config,
          webDavConfigAvailable: true,
          webDavCredentialUnavailable: false,
          clearWebDavConfigError: true,
        ),
      );
      _reschedulePeriodicTimer();
      shouldSyncOnStartup =
          triggerStartupAutoSync &&
          config.enabled &&
          config.autoSyncOnStartup &&
          config.hasValidServerUrl;
    } catch (error) {
      _recordConfigReadFailure(error);
    } finally {
      _configLoadInFlight = false;
      if (_pendingStop != null) scheduleMicrotask(_flushPendingStop);
    }
    // 配置读取完成后才交接同步操作，不能由读取期间的互斥门禁吞掉启动同步。
    if (shouldSyncOnStartup && !_disposed) {
      unawaited(syncNow(silent: true));
    }
  }

  void _recordConfigReadFailure(Object error) {
    final credentialFailure =
        error is WebDavCredentialReadException && error.revision != null;
    _configRevision = error is WebDavCredentialReadException
        ? error.revision
        : null;
    final message = switch (error) {
      WebDavCredentialReadException() => WebDavCredentialReadException.message,
      WebDavConfigSaveException() => error.message,
      _ => '无法读取 WebDAV 配置，请重试',
    };
    _periodicTimer?.cancel();
    _periodicTimer = null;
    _playbackStopDebounce?.cancel();
    _playbackStopDebounce = null;
    _pendingStop = null;
    _setState(
      _state.copyWith(
        webDavConfigAvailable: false,
        webDavCredentialUnavailable: credentialFailure,
        webDavConfigError: message,
        clearWebDavTestSuccessMessage: true,
      ),
    );
    _diagnosticLog?.logEvent(
      subsystem: DiagnosticSubsystem.sync,
      code: 'sync.webdav.config.read_failed',
      message: message,
      severity: DiagnosticSeverity.warn,
      source: 'SyncBackupController._recordConfigReadFailure',
      context: <String, Object?>{
        'credentialFailure': credentialFailure,
        'errorType': switch (error) {
          WebDavCredentialReadException() => error.cause.runtimeType.toString(),
          WebDavConfigSaveException() => error.cause.runtimeType.toString(),
          _ => error.runtimeType.toString(),
        },
      },
    );
  }

  /// 恢复当前已保存配置的密码，不使用未加载的表单默认值，也不主动发起同步。
  Future<void> recoverWebDavPassword(
    String password, {
    required bool clearPassword,
  }) async {
    if (_disposed ||
        _configLoadInFlight ||
        _state.isBusy ||
        _state.webDavConfigAvailable ||
        !_state.webDavCredentialUnavailable) {
      throw const WebDavSyncException('当前没有可恢复的 WebDAV 密码，请重新读取配置');
    }
    _configLoadInFlight = true;
    _setState(
      _state.copyWith(
        webDavCredentialUnavailable: false,
        clearWebDavConfigError: true,
      ),
    );
    try {
      final deviceId = _state.deviceId.isEmpty
          ? _deviceStore.getOrCreateDeviceId()
          : _state.deviceId;
      final snapshot = await _configRepository.recoverPassword(
        password,
        clearPassword: clearPassword,
        sourceDeviceId: deviceId,
        expectedRevision: _configRevision!,
      );
      if (_disposed) return;
      _configRevision = snapshot.revision;
      final config = snapshot.config;
      _setState(
        _state.copyWith(
          deviceId: deviceId,
          webDavConfig: config,
          webDavConfigAvailable: true,
          webDavCredentialUnavailable: false,
          clearWebDavConfigError: true,
          clearLastErrorMessage: true,
          clearWebDavTestSuccessMessage: true,
        ),
      );
      _reschedulePeriodicTimer();
    } catch (error) {
      _recordConfigReadFailure(error);
      rethrow;
    } finally {
      _configLoadInFlight = false;
      if (_pendingStop != null) scheduleMicrotask(_flushPendingStop);
    }
  }

  void _requireWebDavConfig() {
    if (!_state.webDavConfigAvailable) {
      throw WebDavSyncException(_state.webDavConfigError ?? 'WebDAV 配置尚未读取完成');
    }
  }

  /// 切换本地导出切片勾选状态。
  void toggleExportSlice(String sliceId, bool selected) {
    final next = Set<String>.of(_state.exportSelectedSliceIds);
    if (selected) {
      next.add(sliceId);
    } else {
      next.remove(sliceId);
    }
    _setState(
      _state.copyWith(exportSelectedSliceIds: Set<String>.unmodifiable(next)),
    );
  }

  /// 批量设置本地导出切片勾选集合。
  void setExportSelectedSliceIds(Set<String> sliceIds) {
    _setState(
      _state.copyWith(
        exportSelectedSliceIds: Set<String>.unmodifiable(sliceIds),
      ),
    );
  }

  /// 更新本地恢复默认策略。
  void setRestoreMode(KonataRestoreMode mode) {
    _setState(_state.copyWith(restoreMode: mode));
  }

  /// 打包选定切片为 `.konata` 归档并通过 `BackupFilePort.saveFile` 导出，用户取消则返回 `null`。
  Future<String?> exportBackupToFilePort({Set<String>? sliceIds}) async {
    _requireIdleOperation();
    final targetIds = sliceIds ?? _state.exportSelectedSliceIds;
    _setState(_state.copyWith(isExporting: true, clearLastErrorMessage: true));
    try {
      final bytes = await _backupService.exportArchiveBytes(
        sliceIds: targetIds,
      );
      final now = DateTime.fromMillisecondsSinceEpoch(_nowMs());
      final suffix = _formatFileTimestamp(now);
      final savedPath = await _backupFilePort.saveFile(
        fileName: 'konata_backup_$suffix.konata',
        bytes: bytes,
        dialogTitle: '导出 Konata 备份文件',
      );
      if (savedPath == null || savedPath.trim().isEmpty) {
        return null;
      }

      final nowMsValue = _nowMs();
      final summary = '已导出 ${targetIds.length} 个切片（${p.basename(savedPath)}）';
      _deviceStore.writeMeta(
        SyncDeviceStore.metaKeyLocalBackupLastAtMs,
        '$nowMsValue',
        updatedAtMs: nowMsValue,
      );
      _deviceStore.writeMeta(
        SyncDeviceStore.metaKeyLocalBackupLastSummary,
        summary,
        updatedAtMs: nowMsValue,
      );
      _setState(
        _state.copyWith(
          lastLocalBackupAtMs: nowMsValue,
          lastLocalBackupSummary: summary,
        ),
      );
      return savedPath;
    } catch (error) {
      _setState(_state.copyWith(lastErrorMessage: _toUserError(error)));
      rethrow;
    } finally {
      _setState(_state.copyWith(isExporting: false));
    }
  }

  /// 通过 `BackupFilePort.pickBackupFile` 选择 `.konata` 文件并执行干跑预览，取消选择返回 `null`。
  Future<PickedBackupArchiveData?> pickAndPreviewBackup({
    KonataRestoreMode? mode,
  }) async {
    _requireIdleOperation();
    _setState(
      _state.copyWith(isPreparingImport: true, clearLastErrorMessage: true),
    );
    try {
      final selectedPath = await _backupFilePort.pickBackupFile(
        dialogTitle: '选择 Konata 备份文件',
        allowedExtensions: const <String>['konata', 'json'],
      );
      if (selectedPath == null || selectedPath.trim().isEmpty) {
        return null;
      }
      final bytes = await _readFileBytes(selectedPath);
      final effectiveMode = mode ?? _state.restoreMode;
      final report = await _backupService.previewRestore(
        bytes,
        mode: effectiveMode,
      );
      return PickedBackupArchiveData(
        fileName: p.basename(selectedPath),
        bytes: bytes,
        report: report,
        mode: effectiveMode,
      );
    } catch (error) {
      _setState(_state.copyWith(lastErrorMessage: _toUserError(error)));
      rethrow;
    } finally {
      _setState(_state.copyWith(isPreparingImport: false));
    }
  }

  /// 对给定内存字节流执行导入前干跑 `planMerge` 预览（适用于重新切换恢复模式刷新计数）。
  Future<PickedBackupArchiveData> previewBackupBytes(
    Uint8List bytes, {
    required String fileName,
    KonataRestoreMode? mode,
  }) async {
    _requireIdleOperation();
    _setState(
      _state.copyWith(isPreparingImport: true, clearLastErrorMessage: true),
    );
    try {
      final effectiveMode = mode ?? _state.restoreMode;
      final report = await _backupService.previewRestore(
        bytes,
        mode: effectiveMode,
      );
      return PickedBackupArchiveData(
        fileName: fileName,
        bytes: bytes,
        report: report,
        mode: effectiveMode,
      );
    } catch (error) {
      _setState(_state.copyWith(lastErrorMessage: _toUserError(error)));
      rethrow;
    } finally {
      _setState(_state.copyWith(isPreparingImport: false));
    }
  }

  /// 应用选定切片的备份恢复并在落盘后刷新元信息摘要。
  Future<KonataSyncOutcome> restoreBackupBytes(
    Uint8List bytes, {
    required Set<String> selectedSliceIds,
    KonataRestoreMode? mode,
  }) async {
    _requireIdleOperation();
    _setState(_state.copyWith(isRestoring: true, clearLastErrorMessage: true));
    try {
      final outcome = await _backupService.restoreFromArchiveBytes(
        bytes,
        selectedSliceIds: selectedSliceIds,
        mode: mode ?? _state.restoreMode,
      );
      _setState(
        _state.copyWith(
          lastLocalBackupAtMs: int.tryParse(
            _deviceStore.readMeta(SyncDeviceStore.metaKeyLocalBackupLastAtMs) ??
                '',
          ),
          lastLocalBackupSummary: _deviceStore.readMeta(
            SyncDeviceStore.metaKeyLocalBackupLastSummary,
          ),
        ),
      );
      return outcome;
    } catch (error) {
      _setState(_state.copyWith(lastErrorMessage: _toUserError(error)));
      rethrow;
    } finally {
      _setState(_state.copyWith(isRestoring: false));
    }
  }

  /// 持久化保存 WebDAV 配置（URL/用户名/开关写入 `ScopedPrefsStore`，密码仅写入 `SecureStoragePort`）。
  Future<void> saveWebDavConfig(WebDavSyncConfig config) async {
    _requireWebDavConfig();
    _requireIdleOperation();
    _setState(_state.copyWith(isSavingWebDav: true));
    try {
      await _saveWebDavConfig(config);
    } finally {
      _setState(_state.copyWith(isSavingWebDav: false));
    }
  }

  void _requireIdleOperation() {
    if (_disposed || _configLoadInFlight || _state.isBusy) {
      throw const WebDavSyncException('已有备份或同步操作正在执行，请稍后重试');
    }
  }

  // 立即同步携带草稿时已持有同步操作状态，复用同一发布路径。
  Future<void> _saveWebDavConfig(WebDavSyncConfig config) async {
    final deviceId = _state.deviceId.isEmpty
        ? _deviceStore.getOrCreateDeviceId()
        : _state.deviceId;
    final WebDavConfigSnapshot saved;
    try {
      saved = await _configRepository.save(
        config,
        sourceDeviceId: deviceId,
        expectedRevision: _configRevision!,
      );
    } catch (error) {
      if (_state.webDavConfigAvailable &&
          (error is WebDavCredentialReadException ||
              (error is WebDavConfigSaveException && error.requiresReload))) {
        _recordConfigReadFailure(error);
      } else if (_state.webDavConfigAvailable) {
        _setState(
          _state.copyWith(
            clearWebDavTestSuccessMessage: true,
            lastErrorMessage: _toUserError(error),
          ),
        );
      }
      rethrow;
    }
    _configRevision = saved.revision;
    _setState(
      _state.copyWith(
        deviceId: deviceId,
        webDavConfig: saved.config,
        clearWebDavTestSuccessMessage: true,
        clearLastErrorMessage: true,
      ),
    );
    _reschedulePeriodicTimer();
  }

  void _requireCurrentWebDavRevision() {
    try {
      _configRepository.requireCurrent(_configRevision!);
    } catch (error) {
      _recordConfigReadFailure(error);
      rethrow;
    }
  }

  /// 测试当前表单或已保存的 WebDAV 配置连通性。
  Future<void> testWebDavConnection(WebDavSyncConfig config) async {
    _requireWebDavConfig();
    _requireIdleOperation();
    _setState(
      _state.copyWith(
        isTestingWebDav: true,
        clearWebDavTestSuccessMessage: true,
        clearLastErrorMessage: true,
      ),
    );
    try {
      _requireCurrentWebDavRevision();
      await _webDavCoordinator.testConnection(config);
      _setState(_state.copyWith(webDavTestSuccessMessage: '连接成功，已验证同步目录读写'));
    } catch (error) {
      _setState(_state.copyWith(lastErrorMessage: _toUserError(error)));
      rethrow;
    } finally {
      _setState(_state.copyWith(isTestingWebDav: false));
    }
  }

  /// 触发一次 WebDAV 多设备双向同步（若传入草稿配置则先持久化保存再执行）。
  Future<KonataSyncOutcome?> syncNow({
    WebDavSyncConfig? draftConfig,
    bool silent = false,
  }) async {
    if (silent &&
        (_disposed ||
            !_state.webDavConfigAvailable ||
            _state.isBusy ||
            _configLoadInFlight)) {
      return null;
    }
    _requireWebDavConfig();
    _requireIdleOperation();
    _setState(
      _state.copyWith(isSyncingWebDav: true, clearLastErrorMessage: true),
    );
    try {
      if (draftConfig != null) {
        await _saveWebDavConfig(draftConfig);
      }
      _requireCurrentWebDavRevision();
      final activeConfig = _state.webDavConfig;
      final outcome = await _webDavCoordinator.syncNow(activeConfig);
      _setState(
        _state.copyWith(
          lastWebDavSyncAtMs: int.tryParse(
            _deviceStore.readMeta(SyncDeviceStore.metaKeyWebDavLastSyncMs) ??
                '',
          ),
          lastWebDavSyncSummary: _deviceStore.readMeta(
            SyncDeviceStore.metaKeyWebDavLastSummary,
          ),
        ),
      );
      return outcome;
    } catch (error) {
      if (_state.webDavConfigAvailable) {
        _setState(_state.copyWith(lastErrorMessage: _toUserError(error)));
      }
      if (!silent) {
        rethrow;
      }
      return null;
    } finally {
      _setState(_state.copyWith(isSyncingWebDav: false));
    }
  }

  /// 通知播放停止，若启用“停播自动同步”则在防抖后静默触发一次上传同步。
  void notifyPlaybackStopped() {
    if (_disposed) return;
    final config = _state.webDavConfig;
    if (!_state.webDavConfigAvailable ||
        !config.enabled ||
        !config.autoSyncOnPlaybackStop ||
        !config.hasValidServerUrl) {
      return;
    }
    _pendingStop = null;
    _playbackStopDebounce?.cancel();
    _playbackStopDebounce = Timer(const Duration(seconds: 2), () {
      _pendingStop = config;
      _flushPendingStop();
    });
  }

  void _flushPendingStop() {
    if (_pendingStop == null ||
        _disposed ||
        _state.isBusy ||
        _configLoadInFlight) {
      return;
    }
    final requested = _pendingStop!;
    _pendingStop = null;
    final config = _state.webDavConfig;
    // 防抖和排队期间切换目标后，旧的停播事件不能上传到新账户。
    if (requested.baseUrl != config.baseUrl ||
        requested.remoteDir != config.remoteDir ||
        requested.username != config.username ||
        requested.password != config.password) {
      return;
    }
    if (_state.webDavConfigAvailable &&
        config.enabled &&
        config.autoSyncOnPlaybackStop &&
        config.hasValidServerUrl) {
      unawaited(syncNow(silent: true));
    }
  }

  void _reschedulePeriodicTimer() {
    _periodicTimer?.cancel();
    _periodicTimer = null;
    final config = _state.webDavConfig;
    if (!_state.webDavConfigAvailable ||
        !config.enabled ||
        config.autoSyncIntervalMinutes <= 0 ||
        !config.hasValidServerUrl) {
      return;
    }
    _periodicTimer = Timer.periodic(
      Duration(minutes: config.autoSyncIntervalMinutes),
      (_) {
        if (!_disposed) {
          unawaited(syncNow(silent: true));
        }
      },
    );
  }

  void _setState(SyncBackupState next) {
    if (_disposed) return;
    _state = next;
    notifyListeners();
    if (_pendingStop != null) scheduleMicrotask(_flushPendingStop);
  }

  @override
  void dispose() {
    _disposed = true;
    _periodicTimer?.cancel();
    _playbackStopDebounce?.cancel();
    super.dispose();
  }

  static Future<Uint8List> _defaultReadFileBytes(String path) =>
      KonataBackupService.readArchiveFile(path);

  static String _formatFileTimestamp(DateTime dt) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${dt.year}${two(dt.month)}${two(dt.day)}_${two(dt.hour)}${two(dt.minute)}';
  }

  static String _toUserError(Object error) {
    if (error is WebDavCredentialReadException) {
      return WebDavCredentialReadException.message;
    }
    if (error is WebDavConfigSaveException) return error.message;
    if (error is WebDavSyncException) {
      return error.message;
    }
    if (error is FormatException) {
      return error.message;
    }
    if (error is ArgumentError) {
      return error.message?.toString() ?? '参数无效';
    }
    return NetworkErrorSanitizer.toUserMessage(error);
  }
}
