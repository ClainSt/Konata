import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'sync_models.dart';
import 'webdav_credential_stage_journal.dart';

/// 不含密码的已观察配置版本，仅仓储能够创建和比较。
final class WebDavConfigRevision {
  const WebDavConfigRevision._(this._record);
  final ScopedPrefRecord? _record;
}

/// 配置值与其读取时的原始行版本，供控制器安全提交或开始网络操作。
final class WebDavConfigSnapshot {
  const WebDavConfigSnapshot._(this.config, this.revision);

  final WebDavSyncConfig config;
  final WebDavConfigRevision revision;
}

/// 安全存储读取失败，区别于凭据确实不存在；原异常仅供本机故障处理。
final class WebDavCredentialReadException implements Exception {
  /// 保留原始异常，禁止将其内容输出至界面或诊断。
  const WebDavCredentialReadException(this.cause, {this.revision});

  /// 确认读取失败时的配置版本，恢复密码不得作用于另一个配置版本。
  final WebDavConfigRevision? revision;

  /// 底层安全存储异常。
  final Object cause;

  /// 不含底层异常文本或凭据的用户提示。
  static const message = '无法读取 WebDAV 安全存储，请重试';

  @override
  String toString() => message;
}

/// 保存失败或提交后的旧凭据清理失败；不暴露底层异常内容。
final class WebDavConfigSaveException implements Exception {
  /// 创建配置写入异常，保留故障原因及是否必须重新读取生效配置。
  const WebDavConfigSaveException(
    this.message,
    this.cause, {
    this.requiresReload = false,
  });

  /// 安全的用户提示。
  final String message;

  /// 原始异常仅供本机故障分类。
  final Object cause;

  /// 提交结果未确认或已切换版本，控制器不得继续使用旧配置。
  final bool requiresReload;

  @override
  String toString() => message;
}

typedef _StoredWebDavConfig = ({
  WebDavSyncConfig config,
  String? credentialKey,
  String? retiredKey,
});

typedef _StoredSnapshot = ({
  _StoredWebDavConfig value,
  ScopedPrefRecord? record,
});

/// WebDAV 配置与密码采用不可变凭据版本：先写入独立安全存储槽，
/// 再原子提交非敏感配置和引用。旧密码不会与新服务器地址组合。
final class WebDavSyncConfigRepository {
  /// 创建 WebDAV 同步配置仓储。
  const WebDavSyncConfigRepository({
    required this._scopedPrefs,
    required this._secureStorage,
    this._storageRoot,
  });

  /// 非敏感同步配置在 ScopedPrefsStore 中的固定命名空间。
  static const String prefsNamespace = 'sync_webdav';

  /// 旧版固定凭据键，仅用于读取与迁移历史配置。
  static const String passwordSecretKey = 'konata_sync_webdav_password_secret';

  static const _versionPrefix = '${passwordSecretKey}_v2_';
  static final _versionKeyPattern = RegExp('^$_versionPrefix[0-9a-f]{32}\$');

  final ScopedPrefsStore _scopedPrefs;
  final SecureStoragePort _secureStorage;
  final StorageRootPort? _storageRoot;

  // 同一宿主内的配置读取、发布及清理串行，避免清理仍被读取的旧版本。
  static Future<void>? _tail;

  static Future<T> _serialize<T>(Future<T> Function() action) {
    final result = _tail?.then((_) => action()) ?? Future<T>.sync(action);
    // 调用方持有原始结果及异常；队列只等待上一操作结束。
    final tail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _tail = tail;
    unawaited(
      tail.then((_) {
        if (identical(_tail, tail)) _tail = null;
      }),
    );
    return result;
  }

  /// 宿主注入真实存储根后，所有凭据准备、读取与清理共享跨进程独占权。
  /// 未注入根目录的内存/协议夹具仍可验证独立的 SQLite 条件发布契约。
  Future<T> _runWithJournal<T>(
    Future<T> Function(WebDavCredentialStageJournal? journal) action,
  ) => _serialize(() async {
    final root = _storageRoot;
    if (root == null) return action(null);
    final journal = WebDavCredentialStageJournal(root, _scopedPrefs);
    try {
      return await journal.runExclusive(() async {
        await _recoverPending(journal);
        return action(journal);
      });
    } on WebDavStageJournalException catch (error, stack) {
      Error.throwWithStackTrace(
        WebDavConfigSaveException(
          'WebDAV 凭据准备或回收状态无法确认，请重新读取配置',
          error.cause,
          requiresReload: true,
        ),
        stack,
      );
    }
  });

  Future<void> _recoverPending(WebDavCredentialStageJournal journal) async {
    final slot = journal.readPending();
    if (slot == null) return;
    if (!_versionKeyPattern.hasMatch(slot)) {
      throw const WebDavStageJournalException(
        FormatException('无效的 WebDAV 暂存槽引用'),
      );
    }
    // 只有已取得稳定进程锁且拥有持久登记的槽才可恢复。
    // 生效槽和有退役引用的槽由配置生命周期管理，不按孤立槽删除。
    final stored = _readConfirmed().value;
    if (slot != stored.credentialKey && slot != stored.retiredKey) {
      await _cleanRetired(slot);
    }
    journal.clear(slot);
  }

  static const _prefsSlice = TypedPrefsSlice<_StoredWebDavConfig>(
    namespace: prefsNamespace,
    schemaVersion: 2,
    syncPolicy: SyncPolicy.deviceLocal,
    defaultValue: (
      config: WebDavSyncConfig(),
      credentialKey: null,
      retiredKey: null,
    ),
    encode: _encodeStored,
    decode: _decodeStored,
  );

  static Map<String, Object?> _encodeStored(_StoredWebDavConfig stored) => {
    // 旧客户端不能把新版本引用解释成空密码并自动同步。
    'config': _encodeNonSecretPrefs(stored.config),
    'credentialKey': stored.credentialKey,
    'retiredKey': stored.retiredKey,
  };

  static _StoredWebDavConfig _decodeStored(
    Map<String, Object?> json,
    int schema,
  ) {
    if (schema == 1) {
      return (
        config: _decodeNonSecretPrefs(json, schema),
        credentialKey: passwordSecretKey,
        retiredKey: null,
      );
    }
    if (schema != 2) throw const FormatException('不支持的 WebDAV 配置版本');
    final key = json['credentialKey'] as String?;
    final retired = json['retiredKey'] as String?;
    if (!json.containsKey('credentialKey') ||
        (key != null && !_versionKeyPattern.hasMatch(key)) ||
        (retired != null &&
            (retired == key ||
                (retired != passwordSecretKey &&
                    !_versionKeyPattern.hasMatch(retired))))) {
      throw const FormatException('无效的 WebDAV 凭据版本引用');
    }
    return (
      config: _decodeNonSecretPrefs(
        Map<String, Object?>.from(json['config'] as Map),
        schema,
      ),
      credentialKey: key,
      retiredKey: retired,
    );
  }

  _StoredSnapshot _readStored() =>
      _scopedPrefs.readDeviceLocalSnapshot(_prefsSlice);

  WebDavConfigSaveException _versionConflict({bool cleaned = true}) =>
      WebDavConfigSaveException(
        cleaned
            ? 'WebDAV 配置已被其他实例修改，请重新读取配置'
            : 'WebDAV 配置已被其他实例修改，暂存凭据未能清理，请重新读取配置',
        StateError('WebDAV 配置版本冲突'),
        requiresReload: true,
      );

  _StoredSnapshot _readConfirmed() {
    try {
      return _readStored();
    } catch (error, stack) {
      Error.throwWithStackTrace(
        WebDavConfigSaveException(
          '无法确认 WebDAV 生效配置，请重新读取配置',
          error,
          requiresReload: true,
        ),
        stack,
      );
    }
  }

  /// 任何配置读取异常或版本变化都禁止继续使用已加载的旧快照。
  void requireCurrent(WebDavConfigRevision revision) {
    if (_readConfirmed().record != revision._record) throw _versionConflict();
  }

  void _requireUnchanged(_StoredSnapshot snapshot) =>
      requireCurrent(WebDavConfigRevision._(snapshot.record));

  _StoredSnapshot _readForWrite(WebDavConfigRevision? expected) {
    // 未绑定版本的直接仓储调用保留严格读取异常；已加载的表单必须停止使用旧版本。
    if (expected == null) return _readStored();
    final actual = _readConfirmed();
    if (actual.record != expected._record) throw _versionConflict();
    return actual;
  }

  Future<String?> _readCredential(String key) async {
    try {
      return await _secureStorage.read(key);
    } catch (error, stack) {
      Error.throwWithStackTrace(WebDavCredentialReadException(error), stack);
    }
  }

  Future<String> _activePassword(_StoredSnapshot snapshot) async {
    final key = snapshot.value.credentialKey;
    final String? password;
    try {
      password = key == null ? null : await _readCredential(key);
    } on WebDavCredentialReadException catch (error, stack) {
      // 旧槽在读取期间被另一实例退役时，不应误报当前生效密码损坏。
      _requireUnchanged(snapshot);
      Error.throwWithStackTrace(
        WebDavCredentialReadException(
          error.cause,
          revision: WebDavConfigRevision._(snapshot.record),
        ),
        stack,
      );
    }
    _requireUnchanged(snapshot);
    if (key == null || key == passwordSecretKey) return password ?? '';
    if (password == null || password.isEmpty) {
      throw WebDavCredentialReadException(
        StateError('生效凭据版本缺失'),
        revision: WebDavConfigRevision._(snapshot.record),
      );
    }
    return password;
  }

  Future<void> _cleanRetired(String? key) async {
    if (key == null) return;
    try {
      try {
        if (await _readCredential(key) == null) return;
      } on WebDavCredentialReadException {
        // 已提交配置明确不再引用此槽；即使旧密文不可读也可以清理。
      }
      await _secureStorage.delete(key);
    } catch (error, stack) {
      Error.throwWithStackTrace(
        WebDavConfigSaveException(
          'WebDAV 旧凭据清理失败，请重新读取配置',
          error,
          requiresReload: true,
        ),
        stack,
      );
    }
  }

  /// 读取已提交配置；旧凭据清理中断时允许显式重试。
  Future<WebDavSyncConfig> load() async => (await loadSnapshot()).config;

  Future<WebDavConfigSnapshot> loadSnapshot() => _runWithJournal((_) async {
    final stored = _readStored();
    await _cleanRetired(stored.value.retiredKey);
    final password = await _activePassword(stored);
    return WebDavConfigSnapshot._(
      stored.value.config.copyWith(password: password),
      WebDavConfigRevision._(stored.record),
    );
  });

  static WebDavSyncConfig _normalize(WebDavSyncConfig config) {
    final normalized = config.copyWith(
      baseUrl: config.baseUrl.trim(),
      remoteDir: config.normalizedRemoteDir,
      username: config.username.trim(),
      autoSyncIntervalMinutes: WebDavSyncConfig.normalizeIntervalMinutes(
        config.autoSyncIntervalMinutes,
      ),
    );
    if ((normalized.enabled || normalized.baseUrl.isNotEmpty) &&
        !normalized.hasValidServerUrl) {
      throw const FormatException('请输入有效且不含内嵌认证或查询的 WebDAV 地址');
    }
    if (normalized.validatedRemoteSegments == null) {
      throw const FormatException('同步目录包含无效路径片段');
    }
    return normalized;
  }

  /// 普通保存必须成功读取现有生效凭据，不得隐式覆盖损坏密码。
  Future<WebDavConfigSnapshot> save(
    WebDavSyncConfig config, {
    String sourceDeviceId = '',
    WebDavConfigRevision? expectedRevision,
  }) => _runWithJournal((journal) async {
    final normalized = _normalize(config);
    final previous = _readForWrite(expectedRevision);
    await _cleanRetired(previous.value.retiredKey);
    final previousPassword = await _activePassword(previous);
    return _publish(
      normalized,
      previous,
      previousPassword: previousPassword,
      sourceDeviceId: sourceDeviceId,
      journal: journal,
    );
  });

  /// 仅在当前生效凭据确实不可读时接受用户明确恢复意图。
  /// 保留原非敏感配置；留空只有明确清除时才允许，不能通过此入口覆盖健康密码。
  Future<WebDavConfigSnapshot> recoverPassword(
    String password, {
    required bool clearPassword,
    String sourceDeviceId = '',
    WebDavConfigRevision? expectedRevision,
  }) => _runWithJournal((journal) async {
    if (clearPassword ? password.isNotEmpty : password.isEmpty) {
      throw const FormatException('请输入新密码或明确选择清除');
    }
    final previous = _readForWrite(expectedRevision);
    final next = _normalize(previous.value.config.copyWith(password: password));
    await _cleanRetired(previous.value.retiredKey);
    try {
      await _activePassword(previous);
    } on WebDavCredentialReadException {
      return _publish(
        next,
        previous,
        previousPassword: null,
        sourceDeviceId: sourceDeviceId,
        journal: journal,
      );
    }
    throw const FormatException('已存密码已恢复可读，请重新读取配置');
  });

  /// 生效配置和凭据引用通过同一配置行发布；暂存写入未确认时不改变旧引用。
  Future<WebDavConfigSnapshot> _publish(
    WebDavSyncConfig normalized,
    _StoredSnapshot previous, {
    required String? previousPassword,
    required String sourceDeviceId,
    required WebDavCredentialStageJournal? journal,
  }) async {
    final previousKey = previous.value.credentialKey;
    final reuse =
        previousKey != null &&
        previousKey != passwordSecretKey &&
        normalized.password == previousPassword;
    final nextKey = normalized.password.isEmpty
        ? null
        : reuse
        ? previousKey
        : _newCredentialKey();
    final stagedKey = nextKey != previousKey ? nextKey : null;
    if (stagedKey != null) {
      // 必须先持久登记；异常退出后才有证据只回收本次准备的槽。
      journal?.register(stagedKey);
      try {
        await _secureStorage.write(stagedKey, normalized.password);
        if (await _readCredential(stagedKey) != normalized.password) {
          throw StateError('暂存凭据未通过读回校验');
        }
      } catch (error, stack) {
        final cleaned = await _discardStage(stagedKey);
        var unchanged = false;
        try {
          unchanged = _readStored().record == previous.record;
        } catch (_) {
          // 无法核实当前生效配置时禁止继续使用旧快照。
        }
        Error.throwWithStackTrace(
          WebDavConfigSaveException(
            !unchanged
                ? 'WebDAV 凭据保存失败，配置需重新读取'
                : cleaned
                ? 'WebDAV 凭据保存失败，原配置未改变'
                : 'WebDAV 凭据保存失败，暂存凭据未能清理',
            error,
            requiresReload: !unchanged,
          ),
          stack,
        );
      }
    }
    final retired = previousKey != nextKey ? previousKey : null;
    final _StoredWebDavConfig nextStored = (
      config: normalized.copyWith(password: ''),
      credentialKey: nextKey,
      retiredKey: retired,
    );
    final bool published;
    try {
      published = _scopedPrefs.writeDeviceLocalIfUnchanged(
        _prefsSlice,
        nextStored,
        expected: previous.record,
        sourceDeviceId: sourceDeviceId,
      );
    } catch (error, stack) {
      // 提交异常时先确认引用是否仍为旧版本，不删除可能已生效的凭据。
      var knownOld = false;
      try {
        knownOld = _readStored().record == previous.record && stagedKey != null;
      } catch (_) {
        // 无法读取提交结果时保留安全存储中的候选，交由重新读取确定。
      }
      final cleaned = knownOld ? await _discardStage(stagedKey!) : false;
      Error.throwWithStackTrace(
        WebDavConfigSaveException(
          cleaned ? 'WebDAV 配置保存失败，原配置未改变' : 'WebDAV 配置提交结果需重新确认，请重新读取配置',
          error,
          requiresReload: !cleaned,
        ),
        stack,
      );
    }
    if (!published) {
      // 条件发布明确失败，只回收本次生成且从未发布的独立槽。
      final cleaned = stagedKey == null || await _discardStage(stagedKey);
      throw _versionConflict(cleaned: cleaned);
    }
    // 此时新配置已生效；旧引用仍保存在同一行，重启可继续清理。
    // 发布后只确认本次意图对应的配置，不能把其他实例的新地址作为本次保存结果。
    final committed = _readConfirmed();
    if (jsonEncode(_encodeStored(committed.value)) !=
        jsonEncode(_encodeStored(nextStored))) {
      throw _versionConflict();
    }
    await _cleanRetired(retired);
    final password = await _activePassword(committed);
    if (stagedKey != null) journal?.clear(stagedKey);
    return WebDavConfigSnapshot._(
      committed.value.config.copyWith(password: password),
      WebDavConfigRevision._(committed.record),
    );
  }

  static String _newCredentialKey() {
    final random = Random.secure();
    final id = List.generate(
      16,
      (_) => random.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '$_versionPrefix$id';
  }

  Future<bool> _discardStage(String key) async {
    try {
      await _secureStorage.delete(key);
      return true;
    } catch (_) {
      // 调用方保留原写入异常，并明确报告暂存清理未确认。
      return false;
    }
  }

  static Map<String, Object?> _encodeNonSecretPrefs(WebDavSyncConfig value) {
    return <String, Object?>{
      'enabled': value.enabled,
      'baseUrl': value.baseUrl.trim(),
      'remoteDir': value.normalizedRemoteDir,
      'username': value.username.trim(),
      'autoSyncOnStartup': value.autoSyncOnStartup,
      'autoSyncOnPlaybackStop': value.autoSyncOnPlaybackStop,
      'autoSyncIntervalMinutes': WebDavSyncConfig.normalizeIntervalMinutes(
        value.autoSyncIntervalMinutes,
      ),
      if (value.selectedSliceIds != null)
        'selectedSliceIds': (value.selectedSliceIds!.toList()..sort()),
    };
  }

  static WebDavSyncConfig _decodeNonSecretPrefs(
    Map<String, Object?> json,
    int storedSchemaVersion,
  ) {
    final rawSelected = json['selectedSliceIds'];
    Set<String>? selectedIds;
    if (rawSelected is List) {
      selectedIds = <String>{
        for (final item in rawSelected)
          if (item.toString().trim().isNotEmpty) item.toString().trim(),
      };
    }
    return WebDavSyncConfig(
      enabled: json['enabled'] == true,
      baseUrl: (json['baseUrl'] as String? ?? '').trim(),
      remoteDir:
          (json['remoteDir'] as String? ?? WebDavSyncConfig.defaultRemoteDir)
              .trim(),
      username: (json['username'] as String? ?? '').trim(),
      password: '',
      autoSyncOnStartup: json['autoSyncOnStartup'] == true,
      autoSyncOnPlaybackStop: json['autoSyncOnPlaybackStop'] == true,
      autoSyncIntervalMinutes: WebDavSyncConfig.normalizeIntervalMinutes(
        (json['autoSyncIntervalMinutes'] as num?)?.toInt() ?? 0,
      ),
      selectedSliceIds: selectedIds,
    );
  }
}
