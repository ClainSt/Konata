import 'dart:async';

import 'package:engine_scraping/engine_scraping.dart';
import 'package:engine_sources/engine_sources.dart';
import 'package:flutter/foundation.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import 'source_scope_prefs.dart';

/// 识别旧版从光鸭账号地址提取的自动名称。
bool isLegacyCloudSourceLabel(MediaSource source) =>
    source.kind == MediaSourceKind.cloudDrive &&
    RegExp(r'^gya_[0-9a-f]{64}$').hasMatch(source.label) &&
    Uri.tryParse(source.location)?.host == source.label;

/// 按已占用名称分配最小可用编号。
String nextSourceLabel(MediaSourceKind kind, Set<String> used) {
  final base = defaultSourceLabel(kind);
  if (!used.contains(base)) return base;
  for (var i = 2; ; i++) {
    final label = '$base$i';
    if (!used.contains(label)) return label;
  }
}

/// 旧自动名称仅在展示层替换，不触碰源标识或授权信息。
List<MediaSource> friendlySourceLabels(List<MediaSource> sources) {
  final used = sources
      .where((s) => !isLegacyCloudSourceLabel(s))
      .map((s) => s.label)
      .toSet();
  final aliases = <String, String>{};
  final legacy = sources.where(isLegacyCloudSourceLabel).toList()
    ..sort((a, b) => a.id.compareTo(b.id));
  for (final source in legacy) {
    final label = nextSourceLabel(source.kind, used);
    used.add(label);
    aliases[source.id] = label;
  }
  return [
    for (final source in sources)
      if (aliases.containsKey(source.id))
        source.copyWith(label: aliases[source.id])
      else
        source,
  ];
}

final class _DuplicateSource implements Exception {
  const _DuplicateSource(this.message);
  final String message;
}

/// 打开窗口后，其他操作已经修改或移除了同一来源。
final class SourceEditConflict extends StateError {
  SourceEditConflict() : super('媒体源已变化，请重新打开后再试');
}

/// 媒体源保存或编辑操作结果。
@immutable
class SourceActionResult {
  /// 构造媒体源操作结果。
  const SourceActionResult({
    required this.success,
    this.source,
    this.errorMessage,
  });

  /// 操作是否成功完成。
  final bool success;

  /// 已提交的来源快照。后续凭据写入失败时仍返回它，供原窗口安全重试。
  final MediaSource? source;

  /// 失败时展示给用户的中文错误原因。
  final String? errorMessage;
}

/// 媒体源关系已提交后，独立存储中未完成的清理步骤。
enum SourceDeletionCleanupStep {
  /// 扫描配置。
  metadata,

  /// 安全存储凭据。
  credentials,

  /// 已移除作品的刮削候选。
  scrapeCandidates,
}

/// 库内删除已提交的结果，不将后置清理失败伪装成事务回滚。
@immutable
class SourceDeletionResult {
  /// 保存未完成的清理步骤；关系事务未提交时不会产生该结果。
  SourceDeletionResult(Set<SourceDeletionCleanupStep> failedCleanupSteps)
    : failedCleanupSteps = Set.unmodifiable(failedCleanupSteps);

  /// 尚未完成的独立清理步骤。
  final Set<SourceDeletionCleanupStep> failedCleanupSteps;

  /// 全部独立清理是否成功。
  bool get cleanupComplete => failedCleanupSteps.isEmpty;
}

/// 媒体源连通性测试结果。
@immutable
class SourceTestResult {
  /// 构造连通性测试结果。
  const SourceTestResult({required this.success, required this.message});

  /// 是否成功连上媒体源根目录。
  final bool success;

  /// 中文结果摘要或诊断提示。
  final String message;
}

/// 单个媒体源在本地媒体库中的作品与物理文件统计摘要。
@immutable
class SourceLibraryStats {
  /// 构造媒体源入库统计摘要。
  const SourceLibraryStats({
    this.workCount = 0,
    this.videoCount = 0,
    this.totalFileCount = 0,
    this.reviewCount = 0,
  });

  /// 该媒体源关联的未删除作品总数。
  final int workCount;

  /// 该媒体源下正片/特典视频文件数。
  final int videoCount;

  /// 该媒体源下全部已索引物理文件数（含音频与扫图）。
  final int totalFileCount;

  /// 该媒体源下待复核及未人工确认的未识别作品数。
  final int reviewCount;

  /// 是否已有任何入库记录。
  bool get hasAnyIndexed => workCount > 0 || totalFileCount > 0;

  bool _sameCounts(SourceLibraryStats? other) =>
      other != null &&
      workCount == other.workCount &&
      reviewCount == other.reviewCount &&
      videoCount == other.videoCount &&
      totalFileCount == other.totalFileCount;
}

/// 忽略目录按来源惰性读取。一次表变更只让当前仍展示的来源重新查询。
final class IgnoredFolderIndex {
  IgnoredFolderIndex._(this._controller, this._previous);

  final SourcesController _controller;
  final Map<String, List<String>> _previous;
  final Map<String, List<String>> _loaded = {};

  /// 同一来源的路径排序与重复项均未改变时，沿用上一轮的只读列表。
  List<String> operator [](String sourceId) => _loaded.putIfAbsent(
    sourceId,
    () => _controller._readIgnoredPaths(sourceId, _previous[sourceId]),
  );
}

/// 媒体源核心业务控制器（零 `Riverpod` 纯构造注入状态机）。
///
/// 职责边界：
/// - 负责 Local / WebDAV / SMB 媒体源增删改查、地址格式校验与重名校验；
/// - 敏感密码仅通过 `SourceCredentialStore` 写入 `SecureStoragePort`，绝不落入 SQLite 或日志；
/// - 移除媒体源仅在本地数据库写软删除墓碑并清理孤立索引，绝不删除用户物理媒体文件；
/// - 变更后通过 `DomainEventBus` 发布 `MediaSourceChangedEvent` 与受影响的 `LibraryWorkChangedEvent`。
class SourcesController extends ChangeNotifier {
  /// 创建媒体源控制器。
  SourcesController({
    required this.databases,
    required this.credentialStore,
    required this.gatewayFactory,
    required this.eventBus,
    this.scopedPrefs,
    this.diagnosticLog,
    this.sourceDeviceId = '',
    int Function()? nowMs,
  }) : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch),
       _repository = StorageScrapeRepository(
         databases,
         sourceDeviceId: sourceDeviceId,
         nowMs: nowMs,
       );

  /// 三库合一存储句柄。
  final KonataDatabaseBundle databases;

  /// 受保护的凭据读写仓储。
  final SourceCredentialStore credentialStore;

  /// 跨协议媒体源只读网关工厂。
  final MediaSourceGatewayFactoryPort gatewayFactory;

  /// 跨模块领域事件总线。
  final DomainEventBus eventBus;

  /// 可选分作用域配置存储（持久化子目录作用域与最近扫描时间）。
  final ScopedPrefsStore? scopedPrefs;

  /// 可选诊断日志端口。
  final DiagnosticLogPort? diagnosticLog;

  /// 当前设备标识，写入数据库软删除与变更追踪元数据。
  final String sourceDeviceId;

  final int Function() _nowMs;
  final StorageScrapeRepository _repository;

  static int _idSequence = 0;
  static final RegExp _trailingSlashes = RegExp(r'/+$');
  static final RegExp _leadingSlashes = RegExp(r'^/+');
  static final RegExp _digitsPattern = RegExp(r'\d+');

  /// 持续监听当前未删除的媒体源列表（按创建时间升序）。
  Stream<List<MediaSource>> watchSources() {
    return databases.library.mediaSources.watchAll().asyncMap(
      (_) => _repository.getMediaSources(),
    );
  }

  /// 实时监听各媒体源关联的作品数、视频数与待复核计数统计快照。
  Stream<Map<String, SourceLibraryStats>> watchSourceStats() {
    final engine = databases.library.engine;
    Object? snapshot;
    Map<String, SourceLibraryStats>? previous;
    return engine.watchQuery<Map<String, SourceLibraryStats>>(
      tables: const <String>{MediaVariantsSchema.table, WorksSchema.table},
      query: (_) {
        // 多次提交排队时保留每次通知，同一稳定快照只统计一次。事务中的通知等提交或回滚后再查询。
        final before = engine.readSnapshotToken;
        final cached = previous;
        if (before != null && cached != null && before == snapshot) {
          return cached;
        }
        previous = null;
        // 先按来源和路径排列，减少两次路径去重时的随机插入。作品按表内唯一行号去重，
        // 同一路径可属于多个作品，视频与全部文件的路径集合仍须分别统计。
        final rs = engine.selectRepeated(
          '''
SELECT source_id, COUNT(DISTINCT work_row) AS work_count,
       COUNT(DISTINCT work_row) FILTER (WHERE status = ? OR (status = ? AND manual = 0 AND kind = ?)) AS review_count,
       COUNT(DISTINCT path) FILTER (WHERE kind = ?) AS video_count,
       COUNT(DISTINCT path) AS total_file_count
FROM (
  SELECT mv.${MediaVariantsSchema.colSourceId} AS source_id,
         w.rowid AS work_row,
         w.${WorksSchema.colScrapeStatus} AS status,
         w.${WorksSchema.colIsManualLocked} AS manual,
         mv.${MediaVariantsSchema.colRelativePath} AS path,
         mv.${MediaVariantsSchema.colAssetKind} AS kind
  FROM ${MediaVariantsSchema.table} mv
  JOIN ${WorksSchema.table} w ON w.${WorksSchema.colId} = mv.${MediaVariantsSchema.colWorkId}
  WHERE w.${WorksSchema.colDeletedAtMs} IS NULL
    AND mv.${MediaVariantsSchema.colDeletedAtMs} IS NULL
  ORDER BY source_id, path
)
GROUP BY source_id;
''',
          <Object?>[
            ScrapeStatus.needsReview.name,
            ScrapeStatus.unmatched.name,
            AssetKind.video.name,
            AssetKind.video.name,
          ],
        );
        final map = <String, SourceLibraryStats>{};
        for (final row in rs) {
          final sid = row['source_id'] as String?;
          if (sid == null || sid.isEmpty) continue;
          map[sid] = SourceLibraryStats(
            workCount: (row['work_count'] as int?) ?? 0,
            reviewCount: (row['review_count'] as int?) ?? 0,
            videoCount: (row['video_count'] as int?) ?? 0,
            totalFileCount: (row['total_file_count'] as int?) ?? 0,
          );
        }
        // 标题和路径变更未必改变计数。仍然逐次发送查询结果，内容相同时沿用只读对象，
        // 让界面跳过重复刷新，同时保留错误恢复和事务回滚后的通知。
        final result =
            cached != null &&
                cached.length == map.length &&
                map.keys.every((id) => map[id]!._sameCounts(cached[id]))
            ? cached
            : Map<String, SourceLibraryStats>.unmodifiable(map);
        if (before != null && before == engine.readSnapshotToken) {
          snapshot = before;
          previous = result;
        }
        return result;
      },
    );
  }

  /// 一次性查询全部有效媒体源。
  Future<List<MediaSource>> listSources() {
    return _repository.getMediaSources();
  }

  /// 按 ID 查找媒体源。
  Future<MediaSource?> findSource(String sourceId) {
    return _repository.findSourceById(sourceId);
  }

  List<String> _readIgnoredPaths(String sourceId, List<String>? previous) {
    final rows = databases.library.engine.selectRepeated(
      '''
SELECT ${IgnoredFoldersSchema.colRelativePath}
FROM ${IgnoredFoldersSchema.table}
WHERE ${IgnoredFoldersSchema.colSourceId} = ?
  AND ${IgnoredFoldersSchema.colDeletedAtMs} IS NULL
ORDER BY ${IgnoredFoldersSchema.colRelativePath};
''',
      [sourceId],
    );
    if (rows.isEmpty) return const [];
    final paths = [for (final row in rows) row.columnAt(0) as String];
    if (previous != null && listEquals(previous, paths)) return previous;
    return List<String>.unmodifiable(paths);
  }

  /// 卡片初次挂载和休眠转场时立即读取所需的目录。
  IgnoredFolderIndex ignoredFolderIndex() =>
      IgnoredFolderIndex._(this, const {});

  /// 卡片共用目录变更通知，只保留上一轮已读取的路径，不串联历史查询。
  Stream<IgnoredFolderIndex> watchIgnoredFolderIndex() {
    Map<String, List<String>> previous = const {};
    return databases.library.engine.watchQuery(
      tables: const {IgnoredFoldersSchema.table},
      query: (_) {
        final index = IgnoredFolderIndex._(this, previous);
        previous = index._loaded;
        return index;
      },
    );
  }

  /// 单独订阅某个来源时逐次交付不可变路径，保留提交时的快照。
  Stream<List<String>> watchIgnoredFolders(String sourceId) {
    List<String>? previous;
    return databases.library.engine.watchQuery(
      tables: const {IgnoredFoldersSchema.table},
      query: (_) => previous = _readIgnoredPaths(sourceId, previous),
    );
  }

  /// 查询指定媒体源下全部已忽略相对目录。
  Future<List<String>> listIgnoredFolders(String sourceId) {
    return _repository.getIgnoredFolders(sourceId);
  }

  /// 读取指定媒体源最近一次扫库完成时间。
  DateTime? readLastScannedAt(String sourceId) {
    return SourceScopePrefs.readLastScannedAt(scopedPrefs, sourceId);
  }

  MediaSourceView? _currentSource(SourceId id) =>
      databases.library.mediaSources.findById(id)?.toReadView();

  /// 读取当前连接的已存密码，供编辑器确认保留状态。
  Future<String?> readSavedPassword(String sourceId) async {
    final source = _currentSource(SourceId.trusted(sourceId));
    if (source == null || !SourceCredentialStore.usesPassword(source.kind)) {
      return null;
    }
    return credentialStore.readForSource(source, currentSource: _currentSource);
  }

  Future<String?> _draftPassword(
    MediaSourceView view, {
    required String? password,
    required bool clearPassword,
    required String? sourceId,
  }) async {
    if (!SourceCredentialStore.usesPassword(view.kind) || clearPassword) {
      return null;
    }
    if (password != null && password.isNotEmpty) return password;
    if (sourceId == null || sourceId.isEmpty) return null;
    final current = _currentSource(view.id);
    if (!SourceCredentialStore.sameConnection(current, view)) {
      throw const SourceAccessException(
        SourceAccessProblemKind.authentication,
        '连接信息已改变，请重新输入密码或明确清除密码',
      );
    }
    return credentialStore.readForSource(view, currentSource: _currentSource);
  }

  /// 校验并归一化用户输入的本地路径或远程服务地址。
  ValidatedSourceLocation validateLocation(
    MediaSourceKind kind,
    String rawLocation,
  ) {
    return SourceLocationValidator.validate(kind, rawLocation);
  }

  // 旧云盘来源的自动展示名与数据库不同。真实连接和版本仍必须一致。
  static bool _unchanged(MediaSource? current, MediaSource? expected) {
    if (current == null || expected == null) return current == expected;
    return current.hasSameConnection(expected) &&
        current.updatedAtMs == expected.updatedAtMs &&
        current.createdAt == expected.createdAt &&
        (current.label == expected.label || isLegacyCloudSourceLabel(current));
  }

  /// 新建或编辑保存一条媒体源记录，并同步维护安全凭据与领域事件。
  Future<SourceActionResult> saveSource({
    String? existingId,
    MediaSource? expectedSource,
    required MediaSourceKind kind,
    required String label,
    required String location,
    String? username,
    String? password,
    bool clearPassword = false,
  }) async {
    var trimmedLabel = label.trim();

    final validated = SourceLocationValidator.validate(kind, location);
    if (!validated.isValid) {
      return SourceActionResult(
        success: false,
        errorMessage: validated.errorMessage ?? '媒体源地址格式无效',
      );
    }

    final normalizedLoc = _normalizeComparableLocation(
      kind,
      validated.normalizedLocation,
    );
    String? duplicate(List<MediaSource> sources) {
      for (final item in sources) {
        if (item.id != existingId &&
            item.kind == kind &&
            _normalizeComparableLocation(item.kind, item.location) ==
                normalizedLoc) {
          return '已存在相同地址的媒体源「${item.label}」';
        }
      }
      return null;
    }

    final existingSources = await _repository.getMediaSources();
    final existing = existingSources
        .where((s) => s.id == existingId)
        .firstOrNull;
    if (expectedSource != null && !_unchanged(existing, expectedSource)) {
      return SourceActionResult(
        success: false,
        errorMessage: SourceEditConflict().message,
      );
    }
    final conflict = duplicate(existingSources);
    if (conflict != null) {
      return SourceActionResult(success: false, errorMessage: conflict);
    }
    final automatic = trimmedLabel.isEmpty;
    String chooseLabel(List<MediaSource> sources) => nextSourceLabel(kind, {
      for (final item in friendlySourceLabels(sources))
        if (item.id != existingId) item.label,
    });
    if (automatic) trimmedLabel = chooseLabel(existingSources);
    final previousView = existing == null
        ? null
        : MediaSourceView(
            id: SourceId.trusted(existing.id),
            kind: existing.kind,
            label: existing.label,
            location: existing.location,
            username: existing.username,
          );
    if (existingId != null && existing == null) {
      return const SourceActionResult(
        success: false,
        errorMessage: '媒体源已移除，请重新打开媒体源列表',
      );
    }
    final id =
        existing?.id ??
        existingId ??
        'src_${kind.name}_${_nowMs()}_${++_idSequence}';

    if (kind == MediaSourceKind.cloudDrive ||
        existing?.kind == MediaSourceKind.cloudDrive) {
      if (existing != null &&
          (existing.kind != kind ||
              _normalizeComparableLocation(existing.kind, existing.location) !=
                  normalizedLoc)) {
        return const SourceActionResult(
          success: false,
          errorMessage: '云盘媒体源的账号与根目录不可更换，请添加独立媒体源',
        );
      }
      if (existing == null) {
        final result = await testConnection(
          kind: kind,
          location: validated.normalizedLocation,
        );
        if (!result.success) {
          return SourceActionResult(
            success: false,
            errorMessage: result.message,
          );
        }
      }
    }

    final cleanUsername = _cleanOptionalText(username);
    final entity = MediaSource(
      id: id,
      kind: kind,
      label: trimmedLabel,
      location: validated.normalizedLocation,
      username:
          kind == MediaSourceKind.local || kind == MediaSourceKind.cloudDrive
          ? null
          : cleanUsername,
      createdAt:
          existing?.createdAt ?? DateTime.fromMillisecondsSinceEpoch(_nowMs()),
    );

    MediaSource? saved;
    String? failure;
    try {
      await credentialStore.publishSource(
        next: MediaSourceView(
          id: SourceId.trusted(id),
          kind: entity.kind,
          label: entity.label,
          location: entity.location,
          username: entity.username,
        ),
        previous: previousView,
        currentSource: _currentSource,
        publish: () async {
          saved = await _repository.runInTransaction(() async {
            // 连通性校验与安全存储等待期间，其他来源也可能完成了保存。
            final sources = await _repository.getMediaSources();
            final current = sources.where((s) => s.id == id).firstOrNull;
            if (!_unchanged(current, existing)) throw SourceEditConflict();
            final duplicateMessage = duplicate(sources);
            if (duplicateMessage != null) {
              throw _DuplicateSource(duplicateMessage);
            }
            final target = automatic
                ? entity.copyWith(label: chooseLabel(sources))
                : entity;
            await _repository.upsertMediaSource(target);
            return (await _repository.findSourceById(id))!;
          });
        },
        password: password,
        clearPassword: clearPassword,
      );
    } on SourceEditConflict catch (error) {
      return SourceActionResult(success: false, errorMessage: error.message);
    } on _DuplicateSource catch (error) {
      return SourceActionResult(success: false, errorMessage: error.message);
    } catch (error) {
      final published = saved != null;
      failure = published
          ? '来源设置已保存，登录凭据未能确认，请重试'
          : error is SourceAccessException
          ? DiagnosticTextSanitizer.redactSecrets(error.message)
          : '保存媒体源失败，请稍后重试';
      diagnosticLog?.logEvent(
        subsystem: DiagnosticSubsystem.source,
        severity: DiagnosticSeverity.error,
        code: published ? 'source_credentials_pending' : 'source_save_failed',
        message: published ? '来源已保存，凭据写入未确认' : '保存媒体源失败',
        source: 'SourcesController.saveSource',
        context: {'errorType': error.runtimeType.toString()},
      );
    }
    if (saved != null) {
      eventBus.publish(
        MediaSourceChangedEvent(
          sourceId: SourceId.trusted(id),
          reason: existing == null ? 'created' : 'updated',
          occurredAtMs: _nowMs(),
        ),
      );
      notifyListeners();
    }
    return SourceActionResult(
      success: failure == null,
      source: saved,
      errorMessage: failure,
    );
  }

  /// 添加一个在后续扫库中跳过的相对目录路径。
  Future<void> addIgnoredFolder(String sourceId, String relativePath) async {
    final clean = _normalizeRelativePath(relativePath);
    if (clean.isEmpty) return;
    await _repository.addIgnoredFolder(sourceId, clean);
    eventBus.publish(
      MediaSourceChangedEvent(
        sourceId: SourceId.trusted(sourceId),
        reason: 'ignored_folder_added',
        occurredAtMs: _nowMs(),
      ),
    );
    notifyListeners();
  }

  /// 恢复一个此前被忽略的相对目录路径（采用软删除墓碑标记）。
  Future<void> removeIgnoredFolder(String sourceId, String relativePath) async {
    final clean = _normalizeRelativePath(relativePath);
    if (clean.isEmpty) return;
    await _repository.removeIgnoredFolder(sourceId, clean);
    eventBus.publish(
      MediaSourceChangedEvent(
        sourceId: SourceId.trusted(sourceId),
        reason: 'ignored_folder_removed',
        occurredAtMs: _nowMs(),
      ),
    );
    notifyListeners();
  }

  /// 测试目标媒体源配置是否可正常连接（编辑状态下支持沿用已存密码）。
  Future<SourceTestResult> testConnection({
    String? sourceId,
    required MediaSourceKind kind,
    required String location,
    String? username,
    String? password,
    bool clearPassword = false,
  }) async {
    final validated = SourceLocationValidator.validate(kind, location);
    if (!validated.isValid) {
      return SourceTestResult(
        success: false,
        message: validated.errorMessage ?? '地址格式无效',
      );
    }

    final view = MediaSourceView(
      id: SourceId.trusted(sourceId ?? 'probe_${_nowMs()}'),
      kind: kind,
      label: '连通性测试',
      location: validated.normalizedLocation,
      username:
          kind == MediaSourceKind.local || kind == MediaSourceKind.cloudDrive
          ? null
          : _cleanOptionalText(username),
    );

    try {
      final passwordOverride = await _draftPassword(
        view,
        password: password,
        clearPassword: clearPassword,
        sourceId: sourceId,
      );

      final gateway = await gatewayFactory.create(
        view,
        passwordOverride: passwordOverride,
        clearPassword:
            clearPassword ||
            (SourceCredentialStore.usesPassword(kind) &&
                passwordOverride == null),
      );
      SourceTestResult result;
      ({Object error, StackTrace stack})? probeError;
      try {
        final failure = await gateway.testConnection().timeout(
          const Duration(seconds: 12),
        );
        result = failure == null || failure.trim().isEmpty
            ? const SourceTestResult(success: true, message: '连接成功，可正常读取媒体源目录')
            : SourceTestResult(
                success: false,
                message: DiagnosticTextSanitizer.redactSecrets(failure),
              );
      } catch (error, stack) {
        final safeError = DiagnosticTextSanitizer.redactSecrets('$error');
        result = SourceTestResult(success: false, message: '连接失败：$safeError');
        probeError = (error: error, stack: stack);
      }
      // 探测结果与释放结果分别报告，不允许清理异常覆盖实际连接原因。
      ({Object error, StackTrace stack})? releaseError;
      try {
        await gateway.close();
      } catch (error, stack) {
        releaseError = (error: error, stack: stack);
        result = SourceTestResult(
          success: false,
          message: '${result.message}；释放测试连接失败，请重试',
        );
      }
      if (probeError != null) {
        diagnosticLog?.logError(
          subsystem: DiagnosticSubsystem.source,
          code: 'source_probe_failed',
          message: '媒体源连通性探测失败',
          error: probeError.error,
          stackTrace: probeError.stack,
          source: 'SourcesController.testConnection',
        );
      }
      if (releaseError != null) {
        diagnosticLog?.logError(
          subsystem: DiagnosticSubsystem.source,
          code: 'source_probe_release_failed',
          message: '释放连通性测试网关失败',
          error: releaseError.error,
          stackTrace: releaseError.stack,
          source: 'SourcesController.testConnection',
        );
      }
      return result;
    } catch (error) {
      final safeError = DiagnosticTextSanitizer.redactSecrets('$error');
      return SourceTestResult(success: false, message: '连接失败：$safeError');
    }
  }

  /// 列出指定媒体源相对路径下的条目列表（默认仅子目录；开启 [includeFiles] 时目录优先返回）。
  Future<List<RemoteEntry>> listDirectory({
    String? sourceId,
    required MediaSourceKind kind,
    required String location,
    String? username,
    String? password,
    bool clearPassword = false,
    String relativePath = '',
    bool includeFiles = false,
  }) async {
    final session = await openDirectoryBrowseSession(
      sourceId: sourceId,
      kind: kind,
      location: location,
      username: username,
      password: password,
      clearPassword: clearPassword,
    );
    try {
      return await session.listDirectory(
        relativePath,
        includeFiles: includeFiles,
      );
    } finally {
      await session.close();
    }
  }

  /// 打开由调用方负责关闭的目录浏览会话；仅供交互式浏览，扫库仍独立创建网关。
  Future<SourceDirectoryBrowseSession> openDirectoryBrowseSession({
    String? sourceId,
    required MediaSourceKind kind,
    required String location,
    String? username,
    String? password,
    bool clearPassword = false,
  }) async {
    final validated = SourceLocationValidator.validate(kind, location);
    if (!validated.isValid) {
      throw StateError(validated.errorMessage ?? '媒体源地址无效');
    }

    final view = MediaSourceView(
      id: SourceId.trusted(sourceId ?? 'browse_${_nowMs()}'),
      kind: kind,
      label: '目录浏览',
      location: validated.normalizedLocation,
      username:
          kind == MediaSourceKind.local || kind == MediaSourceKind.cloudDrive
          ? null
          : _cleanOptionalText(username),
    );

    final passwordOverride = await _draftPassword(
      view,
      password: password,
      clearPassword: clearPassword,
      sourceId: sourceId,
    );

    final gateway = await gatewayFactory.create(
      view,
      passwordOverride: passwordOverride,
      clearPassword:
          clearPassword ||
          (SourceCredentialStore.usesPassword(kind) &&
              passwordOverride == null),
    );
    return SourceDirectoryBrowseSession(gateway);
  }

  /// 软删除媒体源及其关联索引与安全凭据（绝不触碰或删除物理媒体文件）。
  Future<SourceDeletionResult> deleteSource(
    String sourceId, {
    MediaSource? expectedSource,
  }) => credentialStore.withSourceLock(
    sourceId,
    () => _deleteSourceLocked(sourceId, expectedSource),
  );

  Future<SourceDeletionResult> _deleteSourceLocked(
    String sourceId,
    MediaSource? expectedSource,
  ) async {
    final now = _nowMs();
    final deletedWorkIds = _repository.deleteSourceRelations(
      sourceId,
      validate: (current) {
        if (expectedSource != null && !_unchanged(current, expectedSource)) {
          throw SourceEditConflict();
        }
      },
    );
    final failedSteps = <SourceDeletionCleanupStep>{};

    // 关系提交后各存储独立清理，一个失败不得阻断其他步骤及变更通知。
    Future<void> attempt(
      SourceDeletionCleanupStep step,
      FutureOr<void> Function() cleanup,
    ) async {
      try {
        await cleanup();
      } catch (error) {
        failedSteps.add(step);
        diagnosticLog?.logEvent(
          subsystem: DiagnosticSubsystem.source,
          code: 'source_delete_cleanup_failed',
          message: '媒体源索引已移除，独立存储清理未完成',
          severity: DiagnosticSeverity.warn,
          source: 'SourcesController.deleteSource',
          // 不记录安全存储异常原文、凭据或媒体路径。
          context: {
            'step': step.name,
            'errorType': error.runtimeType.toString(),
          },
        );
      }
    }

    await attempt(
      SourceDeletionCleanupStep.metadata,
      () => SourceScopePrefs.removeSourceMetadata(scopedPrefs, sourceId),
    );
    await attempt(
      SourceDeletionCleanupStep.credentials,
      () => credentialStore.deletePassword(sourceId),
    );
    for (final workId in deletedWorkIds) {
      await attempt(
        SourceDeletionCleanupStep.scrapeCandidates,
        () => _repository.clearScrapeCandidates(workId),
      );
    }

    eventBus.publish(
      MediaSourceChangedEvent(
        sourceId: SourceId.trusted(sourceId),
        reason: 'deleted',
        occurredAtMs: now,
      ),
    );
    for (final workId in deletedWorkIds) {
      eventBus.publish(
        LibraryWorkChangedEvent(
          workId: WorkId.trusted(workId),
          reason: 'source_deleted',
          occurredAtMs: now,
        ),
      );
    }
    notifyListeners();
    return SourceDeletionResult(failedSteps);
  }

  /// 对目录名执行本地自然数段与大小写折叠排序，供目录选择器稳定排列子目录。
  static int compareNaturalFolderName(String a, String b) {
    final na = a.trim().toLowerCase();
    final nb = b.trim().toLowerCase();
    final matchesA = _digitsPattern.allMatches(na).toList(growable: false);
    final matchesB = _digitsPattern.allMatches(nb).toList(growable: false);
    if (matchesA.isEmpty || matchesB.isEmpty) {
      return na.compareTo(nb);
    }
    final segsA = _tokenizeNatural(na);
    final segsB = _tokenizeNatural(nb);
    final len = segsA.length < segsB.length ? segsA.length : segsB.length;
    for (var i = 0; i < len; i++) {
      final pa = segsA[i];
      final pb = segsB[i];
      final numA = int.tryParse(pa);
      final numB = int.tryParse(pb);
      if (numA != null && numB != null) {
        if (numA != numB) return numA.compareTo(numB);
        if (pa.length != pb.length) return pa.length.compareTo(pb.length);
      } else {
        final cmp = pa.compareTo(pb);
        if (cmp != 0) return cmp;
      }
    }
    return segsA.length.compareTo(segsB.length);
  }

  static List<String> _tokenizeNatural(String input) {
    final parts = <String>[];
    var cursor = 0;
    for (final match in _digitsPattern.allMatches(input)) {
      if (match.start > cursor) {
        parts.add(input.substring(cursor, match.start));
      }
      parts.add(match.group(0)!);
      cursor = match.end;
    }
    if (cursor < input.length) {
      parts.add(input.substring(cursor));
    }
    return parts;
  }

  static String? _cleanOptionalText(String? raw) {
    final trimmed = raw?.trim();
    if (trimmed == null || trimmed.isEmpty) return null;
    return trimmed;
  }

  static String _normalizeRelativePath(String raw) {
    return raw
        .trim()
        .replaceAll('\\', '/')
        .replaceAll(_leadingSlashes, '')
        .replaceAll(_trailingSlashes, '');
  }

  static String _normalizeComparableLocation(
    MediaSourceKind kind,
    String location,
  ) {
    final trimmed = location.trim().replaceAll('\\', '/');
    if (kind == MediaSourceKind.local) {
      return trimmed.replaceAll(_trailingSlashes, '').toLowerCase();
    }
    return trimmed.replaceAll(_trailingSlashes, '');
  }
}

/// 单个目录弹窗持有的网关与有界目录缓存，关闭时释放，不跨账号或扫库共享。
final class SourceDirectoryBrowseSession {
  SourceDirectoryBrowseSession(this._gateway);
  final MediaSourceGateway _gateway;
  final _cache = <(String, bool), List<RemoteEntry>>{};
  int _cachedEntries = 0;
  bool _closed = false;
  static const _maxDirectories = 32;
  static const _maxEntries = 12000;

  Future<List<RemoteEntry>> listDirectory(
    String path, {
    bool includeFiles = false,
  }) async {
    if (_closed) throw StateError('目录浏览会话已关闭');
    final key = (path, includeFiles);
    final cached = _cache.remove(key);
    if (cached != null) {
      _cache[key] = cached;
      return cached;
    }
    final entries = await _gateway.listDirectory(path);
    if (_closed) throw StateError('目录浏览会话已关闭');
    final filtered =
        entries
            .where(
              (e) => !e.name.startsWith('.') && (includeFiles || e.isDirectory),
            )
            .toList(growable: false)
          ..sort((a, b) {
            if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
            return SourcesController.compareNaturalFolderName(a.name, b.name);
          });
    final result = List<RemoteEntry>.unmodifiable(filtered);
    if (result.length <= _maxEntries) {
      final previous = _cache.remove(key);
      _cachedEntries -= previous?.length ?? 0;
      _cache[key] = result;
      _cachedEntries += result.length;
      while (_cache.length > _maxDirectories || _cachedEntries > _maxEntries) {
        _cachedEntries -= _cache.remove(_cache.keys.first)!.length;
      }
    }
    return result;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _cache.clear();
    _cachedEntries = 0;
    await _gateway.close();
  }
}
