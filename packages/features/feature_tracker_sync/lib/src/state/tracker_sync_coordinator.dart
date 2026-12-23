import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:konata_contracts/konata_contracts.dart';
import 'package:konata_storage/konata_storage.dart';

import '../data/bangumi_browser_authorization.dart';
import '../data/bangumi_oauth_client.dart';
import '../data/bangumi_queue_batch.dart';
import '../data/bangumi_queue_progress.dart';
import '../data/bangumi_sync_client.dart';
import '../data/bangumi_sync_config_store.dart';
import '../data/bangumi_sync_models.dart';
import '../data/bangumi_tracker_provider.dart';
import '../data/tracker_completion_batch.dart';

part 'tracker_sync_coordinator_queue.dart';
part 'tracker_sync_coordinator_reconciliation.dart';

/// 多追番平台外部条目编号解析回调。
typedef TrackerSubjectResolver = String? Function(String trackerId, WorkRecord work);

/// 多平台追番进度同步协调器（状态层严格保持零 Riverpod）。
///
/// 职责包括：
/// 1. 监听 [DomainEventBus] 的 [EpisodeCompletionChangedEvent] 并自动写入持久化队列；
/// 2. 管理多个 [ProgressTrackerProvider] 的分发与指数退避重试；
/// 3. 检测 401/403 鉴权失效并立即暂停重试，提示用户重新绑定 PAT；
/// 4. 编排单作品与全库双向对齐同步。
final class TrackerSyncCoordinator extends ChangeNotifier {
  /// 创建追番同步协调器。
  TrackerSyncCoordinator({
    required this._databases,
    required this._domainEventBus,
    required this._diagnosticLog,
    required this._configStore,
    required this._client,
    BangumiTrackerProvider? bangumiProvider,
    this._authorizationFlow,
    List<ProgressTrackerProvider> additionalProviders = const <ProgressTrackerProvider>[],
    TrackerSubjectResolver? subjectResolver,
    this._autoFlushOnEvent = true,
    this._autoFlushInterval,
    DateTime Function()? clock,
  }) : _subjectResolver = subjectResolver ?? defaultSubjectResolver,
       _clock = clock ?? DateTime.now {
    final primary = bangumiProvider ?? BangumiTrackerProvider(configStore: _configStore, client: _client);
    _providers[primary.trackerId] = primary;
    for (final provider in additionalProviders) {
      _providers[provider.trackerId] = provider;
    }

    _config = _configStore.readConfig();
    final persistedAuth = _configStore.readAuthState();
    if (persistedAuth.authInvalid) {
      _authInvalidByTracker[BangumiTrackerProvider.trackerKey] = true;
      _authMessageByTracker[BangumiTrackerProvider.trackerKey] = persistedAuth.authError ?? 'Bangumi PAT 已失效，请重新绑定';
    }

    _pendingBangumiItems = _databases.userState.trackerSyncQueue.listDueForTracker(
      BangumiTrackerProvider.trackerKey,
      nowMs: nonRetryableNextRetryAtMs,
      limit: -1,
    );

    _eventSub = _domainEventBus.on<EpisodeCompletionChangedEvent>().listen(_onEpisodeCompletionEvent);
    _configSub = _configStore.watchConfig().listen(_onConfigUpdated);
    _queueSub = _databases.userState.trackerSyncQueue
        .watchForTracker(BangumiTrackerProvider.trackerKey)
        .listen(_onBangumiQueueUpdated);

    unawaited(_refreshTokenPresence());
  }

  /// 指数退避间隔（秒）：30 秒、2 分钟、10 分钟、30 分钟。
  static const List<int> backoffDelaySeconds = <int>[30, 120, 600, 1800];

  /// 单个队列项的最大自动重试次数。
  static const int maxRetryAttempts = 6;

  /// 不可自动重试项（例如 401/403 或超出上限）使用的远期哨兵时间戳。
  static const int nonRetryableNextRetryAtMs = 0x3FFFFFFFFFFFFFFF;

  /// 默认外部条目编号解析规则。
  static String? defaultSubjectResolver(String trackerId, WorkRecord work) {
    if (trackerId == BangumiTrackerProvider.trackerKey) {
      return work.bangumiId != null && work.bangumiId! > 0 ? work.bangumiId.toString() : null;
    }
    return null;
  }

  final KonataDatabaseBundle _databases;
  final DomainEventBus _domainEventBus;
  final DiagnosticLogPort _diagnosticLog;
  final BangumiSyncConfigStore _configStore;
  final BangumiSyncClient _client;
  final BangumiAuthorizationFlow? _authorizationFlow;
  final TrackerSubjectResolver _subjectResolver;
  final bool _autoFlushOnEvent;
  final Duration? _autoFlushInterval;
  final DateTime Function() _clock;

  final Map<String, ProgressTrackerProvider> _providers = <String, ProgressTrackerProvider>{};
  final Map<String, bool> _authInvalidByTracker = <String, bool>{};
  final Map<String, String> _authMessageByTracker = <String, String>{};

  StreamSubscription<EpisodeCompletionChangedEvent>? _eventSub;
  StreamSubscription<BangumiSyncConfig>? _configSub;
  StreamSubscription<List<TrackerSyncQueueItem>>? _queueSub;
  Timer? _autoFlushTimer;
  bool _autoFlushPending = false;
  Future<void> _serialChain = Future<void>.value();

  late BangumiSyncConfig _config;
  bool _hasToken = false;
  bool _localCredentialUnavailable = false;
  int _tokenPresenceEpoch = 0;
  bool _hasOAuthSession = false;
  bool _hasPendingOAuth = false;
  bool _isOAuthAuthorizing = false;
  bool _isVerifyingOAuthAccount = false;
  bool get isVerifyingOAuthAccount => _isVerifyingOAuthAccount;
  bool _isAwaitingOAuthBrowser = false;
  int _oauthLoginEpoch = 0;
  bool _isBusy = false;
  bool _disposed = false;
  List<TrackerSyncQueueItem> _pendingBangumiItems = const <TrackerSyncQueueItem>[];
  String? _statusMessage;
  BangumiLibrarySyncReport? _lastReport;
  BangumiSyncProgress? _progress;

  /// 当前全库进度，结束后改由最近一次报告展示。
  BangumiSyncProgress? get progress => _progress;

  /// 当前 Bangumi 同步配置快照。
  BangumiSyncConfig get config => _config;

  /// 安全存储中是否已配置 PAT。
  bool get hasToken => _hasToken;

  /// 当前是否有网络验证、队列冲刷或全库同步正在执行。
  bool get isBusy => _isBusy || _isOAuthAuthorizing;

  bool get oauthAvailable => _authorizationFlow != null && _configStore.oauthSession != null;
  bool get hasOAuthSession => _hasOAuthSession;

  /// 开发验收模式只展示配置状态，不向界面暴露已保存密钥。
  bool get localOAuthSetupRequired => _configStore.localOAuthClientId != null && !_hasLocalOAuthSecret;
  bool get localOAuthConfigurable => _configStore.localOAuthClientId != null;
  bool _hasLocalOAuthSecret = false;

  Future<void> configureLocalOAuth(String value) => _enqueueSerial(() async {
    if (_isOAuthAuthorizing || _isBusy) {
      throw const BangumiOAuthException('请等待当前同步或授权操作结束');
    }
    await _configStore.saveLocalOAuthSecret(value);
    await _refreshTokenPresence();
  });
  bool get hasPendingOAuth => _hasPendingOAuth;
  bool get isOAuthAuthorizing => _isOAuthAuthorizing;
  bool get isAwaitingOAuthBrowser => _isAwaitingOAuthBrowser;

  /// Bangumi 是否处于鉴权失效待重绑状态。
  bool get authInvalid =>
      _localCredentialUnavailable || (_authInvalidByTracker[BangumiTrackerProvider.trackerKey] ?? false);

  /// 本机安全存储不可读，不等同于服务端拒绝鉴权。
  bool get localCredentialUnavailable => _localCredentialUnavailable;

  /// Bangumi 鉴权失效或本机凭据不可读提示文案。
  String? get authErrorMessage => _localCredentialUnavailable
      ? BangumiLocalCredentialUnavailable.message
      : _authMessageByTracker[BangumiTrackerProvider.trackerKey];

  /// 界面展示的最近操作反馈文案。
  String? get statusMessage => _statusMessage;

  /// 最近一次全库同步执行报告。
  BangumiLibrarySyncReport? get lastReport => _lastReport;

  /// 当前 Bangumi 待同步或暂停队列快照。
  List<TrackerSyncQueueItem> get pendingBangumiItems => _pendingBangumiItems;

  /// 当前 Bangumi 队列总条目数。
  int get pendingCount => _pendingBangumiItems.length;

  // 旧版写入请求的媒体类型被拒绝，允许手动补推，其他暂停原因仍需单独处理。
  bool _canManuallyRetry(TrackerSyncQueueItem item) =>
      item.nextRetryAtMs < nonRetryableNextRetryAtMs ||
      (item.trackerId == BangumiTrackerProvider.trackerKey &&
          ((item.lastError?.startsWith('Bangumi 接口失败（415）：') ?? false) || item.lastError == 'Bangumi 接口返回状态码 415'));

  /// 可继续重试的 Bangumi 队列条目数。
  int get retryablePendingCount => _pendingBangumiItems.where(_canManuallyRetry).length;

  /// 因 401/403 或永久错误暂停的队列条目数。
  int get pausedPendingCount => pendingCount - retryablePendingCount;

  /// 已注册的追番同步提供者只读映射。
  Map<String, ProgressTrackerProvider> get providers => Map<String, ProgressTrackerProvider>.unmodifiable(_providers);

  /// 指定追番平台是否处于鉴权失效暂停状态。
  bool isTrackerAuthInvalid(String trackerId) => _authInvalidByTracker[trackerId] ?? false;

  /// 动态注册额外第三方追番平台提供者。
  void registerProvider(ProgressTrackerProvider provider) {
    _providers[provider.trackerId] = provider;
    _safeNotify();
  }

  /// 等待当前串行事件与队列任务执行完毕（主要供测试同步观测）。
  Future<void> waitForIdle() async {
    Future<void> last;
    do {
      await Future<void>.delayed(Duration.zero);
      last = _serialChain;
      await last;
    } while (!identical(last, _serialChain));
  }

  /// 刷新并加载最新配置与凭据状态。
  Future<void> reload() async {
    _config = _configStore.readConfig();
    await _refreshTokenPresence();
    _pendingBangumiItems = _databases.userState.trackerSyncQueue.listDueForTracker(
      BangumiTrackerProvider.trackerKey,
      nowMs: nonRetryableNextRetryAtMs,
      limit: -1,
    );
    _safeNotify();
  }

  /// 更新 Bangumi 非敏感同步开关或模式。
  Future<void> updateConfig(BangumiSyncConfig next) async {
    _config = next;
    await _configStore.saveConfig(next);
    _safeNotify();
  }

  /// 绑定并验证新的 Bangumi PAT；验证成功后重置因鉴权暂停的队列条目。
  Future<BangumiUserProfile> bindAndVerifyToken(String rawToken) => _enqueueSerial(() => _bindAndVerifyToken(rawToken));

  Future<BangumiUserProfile> _bindAndVerifyToken(String rawToken) async {
    if (await _configStore.oauthSession?.hasSession() == true) {
      throw const BangumiOAuthException('请先退出网页授权，再切换至手动绑定');
    }
    final token = rawToken.trim();
    if (token.isEmpty) {
      throw const BangumiAuthException(statusCode: 401, message: '请输入 Bangumi PAT');
    }

    _setBusy(true);
    try {
      final profile = await _client.verifyToken(token);
      final queueOwner = _pendingQueueOwner();
      if (queueOwner != null && queueOwner != profile.id) {
        throw const BangumiOAuthException('仍有原账号的待同步进度，请使用原账号登录');
      }
      await _configStore.saveToken(token);
      _tokenPresenceEpoch++;
      _rememberQueueAccount(profile.id);
      _hasToken = true;
      _localCredentialUnavailable = false;
      if (_config.verifiedProfile?.id != profile.id) _lastReport = null;
      _config = _config.copyWith(
        enabled: true,
        verifiedProfile: profile,
        clearLastFullSyncAt: _config.verifiedProfile?.id != profile.id,
      );
      await _configStore.saveConfig(_config);

      final nowMs = _clock().toUtc().millisecondsSinceEpoch;
      _authInvalidByTracker[BangumiTrackerProvider.trackerKey] = false;
      _authMessageByTracker.remove(BangumiTrackerProvider.trackerKey);
      _configStore.writeAuthState(authInvalid: false, updatedAtMs: nowMs);

      _rearmPausedBangumiItems();
      _statusMessage = '已验证并绑定账号 ${profile.nickname}';
      _diagnosticLog.logEvent(
        subsystem: DiagnosticSubsystem.tracker,
        code: 'TRACKER_TOKEN_VERIFIED',
        message: 'Bangumi PAT 验证通过并完成绑定',
        source: 'TrackerSyncCoordinator',
      );
      return profile;
    } on BangumiAuthException catch (error) {
      final safeMsg = _sanitizeError(error.message, extraSecret: token);
      // 验证的是用户刚输入的凭据，不能据此停用仍在使用的其他凭据。
      if (await _configStore.readLegacyToken() == token) {
        _authInvalidByTracker[BangumiTrackerProvider.trackerKey] = true;
        _authMessageByTracker[BangumiTrackerProvider.trackerKey] = safeMsg;
        _configStore.writeAuthState(
          authInvalid: true,
          authError: safeMsg,
          updatedAtMs: _clock().toUtc().millisecondsSinceEpoch,
        );
      }
      _statusMessage = safeMsg;
      rethrow;
    } on BangumiApiException catch (error) {
      _statusMessage = _sanitizeError(error.message, extraSecret: token);
      rethrow;
    } finally {
      _setBusy(false);
    }
  }

  /// 浏览器等待不占用队列锁，仅在交换完成后串行提交待验证授权。
  Future<BangumiUserProfile> signInWithOAuth() async {
    final flow = _authorizationFlow;
    final session = _configStore.oauthSession;
    if (flow == null || session == null || _isOAuthAuthorizing) {
      throw const BangumiOAuthException('当前无法开始 Bangumi 网页授权');
    }
    final epoch = ++_oauthLoginEpoch;
    _isOAuthAuthorizing = true;
    _isAwaitingOAuthBrowser = true;
    _safeNotify();
    try {
      final tokens = await flow.authorize();
      _isAwaitingOAuthBrowser = false;
      _safeNotify();
      return await _enqueueSerial(() async {
        if (_disposed || epoch != _oauthLoginEpoch) {
          throw const BangumiOAuthException('已取消 Bangumi 网页授权');
        }
        await session.stageAuthorization(tokens);
        _hasPendingOAuth = true;
        _safeNotify();
        return _confirmOAuthAuthorization();
      });
    } finally {
      _isOAuthAuthorizing = false;
      _isAwaitingOAuthBrowser = false;
      await _refreshTokenPresence();
    }
  }

  void cancelOAuthAuthorization() {
    _oauthLoginEpoch++;
    _authorizationFlow?.cancel();
  }

  Future<void> discardPendingOAuth() => _enqueueSerial(() async {
    await _configStore.oauthSession?.discardPendingAuthorization();
    await _refreshTokenPresence();
  });

  /// 确认已交换的网页授权，并在身份校验成功后恢复原账号的同步。
  Future<BangumiUserProfile> confirmOAuthAuthorization() => _enqueueSerial(_confirmOAuthAuthorization);

  Future<BangumiUserProfile> _confirmOAuthAuthorization() async {
    final session = _configStore.oauthSession;
    if (session == null) {
      throw const BangumiOAuthException('尚未配置 Bangumi 网页授权');
    }
    _isVerifyingOAuthAccount = true;
    _setBusy(true);
    try {
      final legacy = await _configStore.readLegacyToken();
      var expectedId = _pendingQueueOwner() ?? _config.verifiedProfile?.id;
      if (expectedId == -1 || (expectedId == null && legacy == null && _hasQueuedBangumiItems())) {
        throw const BangumiOAuthException('旧队列账号归属未确认，已暂停绑定以保护待同步记录');
      }
      if (legacy != null && expectedId == null) {
        expectedId = (await _client.verifyToken(legacy)).id;
      }
      final profile = await session.confirmAuthorization(expectedAccountId: expectedId);
      _rememberQueueAccount(profile.id);
      if (_config.verifiedProfile?.id != profile.id) _lastReport = null;
      _config = _config.copyWith(
        enabled: true,
        verifiedProfile: profile,
        clearLastFullSyncAt: _config.verifiedProfile?.id != profile.id,
      );
      await _configStore.saveConfig(_config);
      _tokenPresenceEpoch++;
      _hasToken = true;
      _localCredentialUnavailable = false;
      final nowMs = _clock().toUtc().millisecondsSinceEpoch;
      _authInvalidByTracker.remove(BangumiTrackerProvider.trackerKey);
      _authMessageByTracker.remove(BangumiTrackerProvider.trackerKey);
      _configStore.writeAuthState(authInvalid: false, updatedAtMs: nowMs);
      _rearmPausedBangumiItems();
      _statusMessage = '已登录 Bangumi 账号 ${profile.nickname}';
      return profile;
    } finally {
      _isVerifyingOAuthAccount = false;
      _setBusy(false);
      await _refreshTokenPresence();
    }
  }

  /// 退出当前 Bangumi 登录并清理账号展示信息。
  Future<void> unbindToken() {
    cancelOAuthAuthorization();
    return _enqueueSerial(_unbindToken);
  }

  Future<void> _unbindToken() async {
    _setBusy(true);
    try {
      // 先记录积压队列归属，再清除凭据，防止退出后不同账号继承旧队列。
      final owner = _hasQueuedBangumiItems()
          ? (_configStore.readQueueAccountId() ??
                await _configStore.oauthSession?.activeAccountId() ??
                _config.verifiedProfile?.id ??
                -1)
          : null;
      _configStore.writeQueueAccountId(owner, updatedAtMs: _clock().toUtc().millisecondsSinceEpoch);
      await _configStore.deleteToken();
      _tokenPresenceEpoch++;
      _hasToken = false;
      _localCredentialUnavailable = false;
      _hasOAuthSession = false;
      _hasPendingOAuth = false;
      _lastReport = null;
      _config = _config.copyWith(clearVerifiedProfile: true, clearLastFullSyncAt: true);
      await _configStore.saveConfig(_config);

      final nowMs = _clock().toUtc().millisecondsSinceEpoch;
      _authInvalidByTracker.remove(BangumiTrackerProvider.trackerKey);
      _authMessageByTracker.remove(BangumiTrackerProvider.trackerKey);
      _configStore.writeAuthState(authInvalid: false, updatedAtMs: nowMs);
      _statusMessage = '已退出 Bangumi 登录';
    } finally {
      _setBusy(false);
    }
  }

  /// 冲刷已到重试窗口的追番队列。
  ///
  /// 当 [includeBackoffScheduled] 为 `true`（如用户点击手动一键补推）时，
  /// 会立刻重发处于退避等待中的条目，但绝不会跳过 401/403 暂停标记。
  Future<int> flushDueQueue({String? trackerId, bool includeBackoffScheduled = false, DateTime? nowOverride}) {
    return _enqueueSerial(
      () => _flushDueQueueInternal(
        trackerId: trackerId,
        includeBackoffScheduled: includeBackoffScheduled,
        nowOverride: nowOverride,
      ),
    );
  }

  /// 手动立即同步单部作品的观看进度（支持本地向远端推送与按模式回补本地完播状态）。
  Future<BangumiWorkSyncResult> syncWork(WorkId workId) {
    return _enqueueSerial(() => _syncWorkInternal(workId));
  }

  /// 仅在展开选择器时读取一次可见作品，不包含未绑定的作品。
  List<({WorkId id, String title, int subject})> selectableWorks() => [
    for (final work in _databases.library.works.listVisible())
      if ((work.bangumiId ?? 0) > 0) (id: work.id, title: work.title, subject: work.bangumiId!),
  ];

  /// 指定作品与全库同步共用对齐规则，不冲刷其他作品队列，不改全库时间。
  Future<BangumiLibrarySyncReport> syncSelectedWorks(Map<WorkId, int> subjects) {
    if (subjects.isEmpty) throw ArgumentError('请先选择作品');
    final selected = Map<WorkId, int>.unmodifiable(subjects);
    return _enqueueSerial(() => _syncAllInternal(ignoreManualGuard: true, selected: selected));
  }

  /// 手动执行全库作品 Bangumi 双向追番对齐。
  Future<BangumiLibrarySyncReport> syncAllLibraryWorks({
    bool checkEveryEpisode = false,
    bool ignoreManualGuard = false,
  }) {
    return _enqueueSerial(
      () => _syncAllInternal(ignoreManualGuard: ignoreManualGuard, checkEveryEpisode: checkEveryEpisode),
    );
  }

  @override
  void dispose() {
    _disposed = true;
    cancelOAuthAuthorization();
    _eventSub?.cancel();
    _configSub?.cancel();
    _queueSub?.cancel();
    _autoFlushTimer?.cancel();
    super.dispose();
  }

  Future<T> _enqueueSerial<T>(Future<T> Function() action) {
    _openCompletions = null;
    final completer = Completer<T>();
    _serialChain = _serialChain.then((_) async {
      if (_disposed) {
        completer.completeError(StateError('TrackerSyncCoordinator 已释放'));
        return;
      }
      try {
        final result = await action();
        if (!completer.isCompleted) {
          completer.complete(result);
        }
      } catch (error, stackTrace) {
        if (!completer.isCompleted) {
          completer.completeError(error, stackTrace);
        }
      }
    });
    return completer.future;
  }

  // 同一轮连续操作先合并入队。其他串行任务到达时封口，避免跨越账号切换。
  List<TrackerCompletion>? _openCompletions;
  final _waitingCompletions = <List<TrackerCompletion>>{};
  Iterable<EpisodeCompletionChangedEvent> get _pendingCompletionEvents =>
      _waitingCompletions.expand((batch) => batch).map((entry) => entry.event);

  Future<void> _refreshTokenPresence() async {
    final epoch = ++_tokenPresenceEpoch;
    try {
      final hasSecret = await _configStore.hasLocalOAuthSecret();
      final present = await _configStore.hasToken();
      final hasOAuth = await _configStore.oauthSession?.hasSession() ?? false;
      final hasPending = await _configStore.oauthSession?.hasPendingAuthorization() ?? false;
      if (_disposed || epoch != _tokenPresenceEpoch) return;
      _hasLocalOAuthSecret = hasSecret;
      _hasOAuthSession = hasOAuth;
      _hasPendingOAuth = hasPending;
      _recordTokenPresence(present, epoch);
    } on BangumiLocalCredentialUnavailable catch (error, stack) {
      _recordLocalCredentialFailure(error, stack, epoch);
    }
  }

  void _recordTokenPresence(bool present, int epoch) {
    if (_disposed || epoch != _tokenPresenceEpoch) return;
    _hasToken = present;
    _localCredentialUnavailable = false;
    _scheduleAutoFlush();
    if (_statusMessage == BangumiLocalCredentialUnavailable.message) {
      _statusMessage = null;
    }
    _safeNotify();
  }

  void _recordLocalCredentialFailure(BangumiLocalCredentialUnavailable error, StackTrace stack, int epoch) {
    if (_disposed || epoch != _tokenPresenceEpoch) return;
    final firstFailure = !_localCredentialUnavailable;
    _hasToken = false;
    _localCredentialUnavailable = true;
    _scheduleAutoFlush();
    _statusMessage = BangumiLocalCredentialUnavailable.message;
    if (firstFailure) {
      _diagnosticLog.logError(
        subsystem: DiagnosticSubsystem.tracker,
        code: 'TRACKER_LOCAL_CREDENTIAL_UNAVAILABLE',
        message: BangumiLocalCredentialUnavailable.message,
        error: error,
        stackTrace: stack,
        severity: DiagnosticSeverity.warn,
        source: 'TrackerSyncCoordinator',
      );
    }
    // 不持久化远端鉴权失效标记，也不修改已排队条目的重试次数。
    _safeNotify();
  }

  Future<bool> _checkProviderConfigured(ProgressTrackerProvider provider, {required bool retainOfflineIntent}) async {
    if (provider.trackerId != BangumiTrackerProvider.trackerKey) {
      return provider.isConfigured();
    }
    final epoch = ++_tokenPresenceEpoch;
    try {
      final configured = await provider.isConfigured();
      _recordTokenPresence(configured, epoch);
      return configured;
    } on BangumiLocalCredentialUnavailable catch (error, stack) {
      _recordLocalCredentialFailure(error, stack, epoch);
      // 入队时保留用户已启用的同步意图，发送时必须等待凭据可读。
      return retainOfflineIntent;
    }
  }

  static Map<EpisodeId, (int, int?, int?)> _mainEpisodeNumbers(List<EpisodeRecord> episodes) => {
    for (final ep in episodes)
      if (!ep.isDeleted && ep.seasonNumber > 0 && ep.category == EpisodeCategory.main)
        ep.id: (ep.seasonNumber, ep.episodeNumber, ep.episodeNumberEnd),
  };

  bool _hasQueuedBangumiItems() => _databases.userState.trackerSyncQueue
      .listDueForTracker(BangumiTrackerProvider.trackerKey, nowMs: nonRetryableNextRetryAtMs, limit: 1)
      .isNotEmpty;

  int? _pendingQueueOwner() {
    if (!_hasQueuedBangumiItems()) return null;
    return _configStore.readQueueAccountId() ?? _config.verifiedProfile?.id;
  }

  void _rememberQueueAccount(int id) {
    _configStore.writeQueueAccountId(id, updatedAtMs: _clock().toUtc().millisecondsSinceEpoch);
  }

  void _rearmPausedBangumiItems() {
    _databases.userState.trackerSyncQueue.rearmPaused(
      BangumiTrackerProvider.trackerKey,
      pausedAtMs: nonRetryableNextRetryAtMs,
    );
    _pendingBangumiItems = _databases.userState.trackerSyncQueue.listDueForTracker(
      BangumiTrackerProvider.trackerKey,
      nowMs: nonRetryableNextRetryAtMs,
      limit: -1,
    );
    _scheduleAutoFlush();
  }

  static bool _looksLikeAuthFailure(String msg) {
    return msg.contains('鉴权失效') || msg.contains('401') || msg.contains('403') || msg.contains('PAT');
  }

  String _sanitizeError(String raw, {String? extraSecret}) {
    var result = raw.trim();
    if (extraSecret != null && extraSecret.isNotEmpty) {
      result = result.replaceAll(extraSecret, '[REDACTED]');
    }
    result = NetworkErrorSanitizer.redactSecrets(result);
    return DiagnosticTextSanitizer.redactSecrets(result);
  }

  void _setBusy(bool value) {
    _isBusy = value;
    _safeNotify();
  }

  void _safeNotify() {
    if (!_disposed) {
      notifyListeners();
    }
  }
}
