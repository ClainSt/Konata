import 'dart:async';
import 'dart:convert';

import 'package:konata_contracts/konata_contracts.dart';

/// 媒体源密码仅保存在本机安全存储中；绑定连接身份而非展示名称。
class SourceCredentialStore {
  const SourceCredentialStore({required this._storage});

  final SecureStoragePort _storage;

  static final _tails = <String, Future<void>>{};

  String _key(String sourceId) => 'konata_v2_source_secret_$sourceId';
  String _boundKey(String sourceId) => 'konata_v3_source_secret_$sourceId';

  static bool usesPassword(MediaSourceKind kind) =>
      kind == MediaSourceKind.webdav || kind == MediaSourceKind.smb;

  static String _identity(MediaSourceView source) =>
      jsonEncode([source.kind.name, source.location, source.username ?? '']);

  static bool sameConnection(MediaSourceView? a, MediaSourceView? b) =>
      a == null || b == null
      ? a == b
      : a.id == b.id && _identity(a) == _identity(b);

  static SourceAccessException _stale() => const SourceAccessException(
    SourceAccessProblemKind.authentication,
    '媒体源连接信息已改变，请重新选择媒体源',
  );

  /// 同一宿主内串行化指定源的读取、发布和删除，不阻塞其他媒体源。
  Future<T> withSourceLock<T>(String sourceId, Future<T> Function() action) {
    final result = (_tails[sourceId] ?? Future<void>.value()).then(
      (_) => action(),
    );
    final tail = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _tails[sourceId] = tail;
    unawaited(
      tail.then((_) {
        if (identical(_tails[sourceId], tail)) _tails.remove(sourceId);
      }),
    );
    return result;
  }

  Map<String, String?>? _decode(String? raw) {
    if (raw == null) return null;
    try {
      final data = jsonDecode(raw);
      if (data is! Map<String, dynamic> || data['version'] != 1) {
        throw const FormatException();
      }
      final entries = data['entries'];
      if (entries is! Map<String, dynamic> || entries.isEmpty) {
        throw const FormatException();
      }
      return Map<String, String?>.from(entries);
    } catch (_) {
      // 解析异常原文可能携带安全存储内容，禁止向外传播。
      throw const FormatException('媒体源凭据绑定无法读取');
    }
  }

  Future<void> _writeBound(String id, Map<String, String?> entries) async {
    final raw = jsonEncode({'version': 1, 'entries': entries});
    await _storage.write(_boundKey(id), raw);
    if (await _storage.read(_boundKey(id)) != raw) {
      throw StateError('媒体源凭据绑定写入未通过读回校验');
    }
  }

  String? _resolveBound(Map<String, String?> entries, MediaSourceView source) {
    final identity = _identity(source);
    if (!entries.containsKey(identity)) throw _stale();
    return entries[identity];
  }

  /// 仅允许当前持久连接身份读取凭据，异步读取后再次核验。
  /// 旧版裸槽仅在没有绑定记录、且当前身份已经由宿主确认时读取。
  Future<String?> readForSource(
    MediaSourceView source, {
    MediaSourceView? Function(SourceId id)? currentSource,
  }) => withSourceLock(source.id.value, () async {
    void requireCurrent() {
      if (currentSource != null &&
          !sameConnection(source, currentSource(source.id))) {
        throw _stale();
      }
    }

    requireCurrent();
    final bound = _decode(await _storage.read(_boundKey(source.id.value)));
    final password = bound == null
        ? await _storage.read(_key(source.id.value))
        : _resolveBound(bound, source);
    requireCurrent();
    if (bound == null && currentSource != null && password != null) {
      // 旧槽首次经持久身份核验后迁移，不再随同一 ID 的地址变动而转移。
      await _writeBound(source.id.value, {_identity(source): password});
      requireCurrent();
      await _retireLegacy(source.id.value);
      requireCurrent();
    }
    return password;
  });

  /// 编辑期间用单个安全存储记录暂存旧、新连接的独立凭据。
  /// 持久源信息决定可读取哪一项；发布失败恢复原记录，已有网关不受影响。
  Future<void> publishSource({
    required MediaSourceView next,
    required MediaSourceView? previous,
    required MediaSourceView? Function(SourceId id) currentSource,
    required Future<void> Function() publish,
    String? password,
    bool clearPassword = false,
  }) => withSourceLock(next.id.value, () async {
    final id = next.id.value;
    if (!sameConnection(previous, currentSource(next.id))) throw _stale();
    final same = sameConnection(previous, next);
    final explicit = clearPassword || (password?.isNotEmpty ?? false);
    final nextRemote = usesPassword(next.kind);
    final previousRemote = previous != null && usesPassword(previous.kind);

    if (same && !explicit && nextRemote) {
      // 仅修改名称等非连接信息，不触碰可能暂时不可读的原凭据。
      await publish();
      return;
    }
    if (!previousRemote && !nextRemote) {
      await publish();
      return;
    }

    String? raw;
    Map<String, String?>? original;
    String? oldPassword;
    try {
      raw = await _storage.read(_boundKey(id));
      original = _decode(raw);
      if (previousRemote) {
        oldPassword = original == null
            ? await _storage.read(_key(id))
            : _resolveBound(original, previous);
      }
    } catch (_) {
      if (!(same && explicit && nextRemote)) rethrow;
      // 已确认连接未改变，用户明确替换或清除不可读凭据。
      // 先提交非敏感配置，若提交失败绝不覆盖原安全存储。
      if (!sameConnection(previous, currentSource(next.id))) throw _stale();
      await publish();
      if (!sameConnection(next, currentSource(next.id))) throw _stale();
      await _writeBound(id, {_identity(next): clearPassword ? null : password});
      await _retireLegacy(id);
      return;
    }

    if (!sameConnection(previous, currentSource(next.id))) throw _stale();
    if (!explicit &&
        previousRemote &&
        nextRemote &&
        (previous.kind != next.kind || previous.location != next.location) &&
        oldPassword != null &&
        oldPassword.isNotEmpty) {
      throw const SourceAccessException(
        SourceAccessProblemKind.authentication,
        '更换媒体源地址时，请重新输入密码或明确清除密码',
      );
    }
    final nextPassword = !nextRemote || clearPassword
        ? null
        : explicit
        ? password
        : oldPassword;
    if (same) {
      // 连接未变时先提交非敏感配置，失败不得改动同一身份的凭据。
      await publish();
      if (!sameConnection(next, currentSource(next.id))) throw _stale();
      await _writeBound(id, {_identity(next): nextPassword});
      await _retireLegacy(id);
      return;
    }

    final staged = <String, String?>{
      if (previousRemote) _identity(previous): oldPassword,
      _identity(next): nextPassword,
    };
    await _writeBound(id, staged);
    try {
      if (!sameConnection(previous, currentSource(next.id))) throw _stale();
      await publish();
    } catch (_) {
      // 回滚仅作用于本次暂存，不能覆盖其他发布者已写入的记录。
      final current = _decode(await _storage.read(_boundKey(id)));
      if (sameConnection(previous, currentSource(next.id)) &&
          jsonEncode(current) == jsonEncode(staged)) {
        if (raw == null) {
          await _storage.delete(_boundKey(id));
        } else {
          await _storage.write(_boundKey(id), raw);
        }
      }
      rethrow;
    }
    // 已发布后即使清理中断，旧、新身份也不会交叉读取。
    try {
      if (sameConnection(next, currentSource(next.id))) {
        await _writeBound(id, {_identity(next): nextPassword});
        await _retireLegacy(id);
      }
    } catch (_) {
      // 保留已发布的绑定，不将清理失败误报为配置未发布。
    }
  });

  Future<void> _retireLegacy(String id) async {
    try {
      await _storage.delete(_key(id));
    } catch (_) {
      // 绑定记录优先，遗留槽不会重新参与认证。
    }
  }

  /// 兼容旧槽导入与独立协议测试；已保存媒体源必须使用身份绑定入口。
  Future<void> savePassword(String sourceId, String? password) async {
    if (password == null || password.isEmpty) {
      await _storage.delete(_key(sourceId));
      return;
    }
    await _storage.write(_key(sourceId), password);
  }

  /// 读取旧槽，仅用于遗留兼容和独立协议测试。
  Future<String?> readPassword(String sourceId) =>
      _storage.read(_key(sourceId));

  /// 删除已移除源的全部本机凭据。
  Future<void> deletePassword(String sourceId) async {
    await _storage.delete(_boundKey(sourceId));
    await _storage.delete(_key(sourceId));
  }
}
