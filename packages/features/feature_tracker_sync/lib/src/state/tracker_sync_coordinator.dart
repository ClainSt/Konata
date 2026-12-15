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

/// 多追番平台外部条目编号解析回调。
typedef TrackerSubjectResolver =
    String? Function(String trackerId, WorkRecord work);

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
    List<ProgressTrackerProvider> additionalProviders =
        const <ProgressTrackerProvider>[],
    TrackerSubjectResolver? subjectResolver,
    this._autoFlushOnEvent = true,
    this._autoFlushInterval,
    DateTime Function()? clock,
  }) : _subjectResolver = subjectResolver ?? defaultSubjectResolver,
       _clock = clock ?? DateTime.now {
    final primary =
        bangumiProvider ??
        BangumiTrackerProvider(configStore: _configStore, client: _client);
    _providers[primary.trackerId] = primary;
    for (final provider in additionalProviders) {
      _providers[provider.trackerId] = provider;
    }

    _config = _configStore.readConfig();
    final persistedAuth = _configStore.readAuthState();
    if (persistedAuth.authInvalid) {
      _authInvalidByTracker[BangumiTrackerProvider.trackerKey] = true;
      _authMessageByTracker[BangumiTrackerProvider.trackerKey] =
          persistedAuth.authError ?? 'Bangumi PAT 已失效，请重新绑定';
    }

    _pendingBangumiItems = _databases.userState.trackerSyncQueue
        .listDueForTracker(
          BangumiTrackerProvider.trackerKey,
          nowMs: nonRetryableNextRetryAtMs,
          limit: -1,
        );

    _eventSub = _domainEventBus.on<EpisodeCompletionChangedEvent>().listen(
      _onEpisodeCompletionEvent,
    );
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
      return work.bangumiId != null && work.bangumiId! > 0
          ? work.bangumiId.toString()
          : null;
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

  final Map<String, ProgressTrackerProvider> _providers =
      <String, ProgressTrackerProvider>{};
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
  List<TrackerSyncQueueItem> _pendingBangumiItems =
      const <TrackerSyncQueueItem>[];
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

  bool get oauthAvailable =>
      _authorizationFlow != null && _configStore.oauthSession != null;
  bool get hasOAuthSession => _hasOAuthSession;

  /// 开发验收模式只展示配置状态，不向界面暴露已保存密钥。
  bool get localOAuthSetupRequired =>
      _configStore.localOAuthClientId != null && !_hasLocalOAuthSecret;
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
      _localCredentialUnavailable ||
      (_authInvalidByTracker[BangumiTrackerProvider.trackerKey] ?? false);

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

  /// 可继续重试的 Bangumi 队列条目数。
  int get retryablePendingCount => _pendingBangumiItems
      .where((item) => item.nextRetryAtMs < nonRetryableNextRetryAtMs)
      .length;

  /// 因 401/403 或永久错误暂停的队列条目数。
  int get pausedPendingCount => _pendingBangumiItems
      .where((item) => item.nextRetryAtMs >= nonRetryableNextRetryAtMs)
      .length;

  /// 已注册的追番同步提供者只读映射。
  Map<String, ProgressTrackerProvider> get providers =>
      Map<String, ProgressTrackerProvider>.unmodifiable(_providers);

  /// 指定追番平台是否处于鉴权失效暂停状态。
  bool isTrackerAuthInvalid(String trackerId) =>
      _authInvalidByTracker[trackerId] ?? false;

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
    _pendingBangumiItems = _databases.userState.trackerSyncQueue
        .listDueForTracker(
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
  Future<BangumiUserProfile> bindAndVerifyToken(String rawToken) =>
      _enqueueSerial(() => _bindAndVerifyToken(rawToken));

  Future<BangumiUserProfile> _bindAndVerifyToken(String rawToken) async {
    if (await _configStore.oauthSession?.hasSession() == true) {
      throw const BangumiOAuthException('请先退出网页授权，再切换至手动绑定');
    }
    final token = rawToken.trim();
    if (token.isEmpty) {
      throw const BangumiAuthException(
        statusCode: 401,
        message: '请输入 Bangumi PAT',
      );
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
  Future<BangumiUserProfile> confirmOAuthAuthorization() =>
      _enqueueSerial(_confirmOAuthAuthorization);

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
      if (expectedId == -1 ||
          (expectedId == null && legacy == null && _hasQueuedBangumiItems())) {
        throw const BangumiOAuthException('旧队列账号归属未确认，已暂停绑定以保护待同步记录');
      }
      if (legacy != null && expectedId == null) {
        expectedId = (await _client.verifyToken(legacy)).id;
      }
      final profile = await session.confirmAuthorization(
        expectedAccountId: expectedId,
      );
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
      _configStore.writeQueueAccountId(
        owner,
        updatedAtMs: _clock().toUtc().millisecondsSinceEpoch,
      );
      await _configStore.deleteToken();
      _tokenPresenceEpoch++;
      _hasToken = false;
      _localCredentialUnavailable = false;
      _hasOAuthSession = false;
      _hasPendingOAuth = false;
      _lastReport = null;
      _config = _config.copyWith(
        clearVerifiedProfile: true,
        clearLastFullSyncAt: true,
      );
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
  Future<int> flushDueQueue({
    String? trackerId,
    bool includeBackoffScheduled = false,
    DateTime? nowOverride,
  }) {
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
      if ((work.bangumiId ?? 0) > 0)
        (id: work.id, title: work.title, subject: work.bangumiId!),
  ];

  /// 指定作品与全库同步共用对齐规则，不冲刷其他作品队列，不改全库时间。
  Future<BangumiLibrarySyncReport> syncSelectedWorks(
    Map<WorkId, int> subjects,
  ) {
    if (subjects.isEmpty) throw ArgumentError('请先选择作品');
    final selected = Map<WorkId, int>.unmodifiable(subjects);
    return _enqueueSerial(
      () => _syncAllInternal(ignoreManualGuard: true, selected: selected),
    );
  }

  /// 手动执行全库作品 Bangumi 双向追番对齐。
  Future<BangumiLibrarySyncReport> syncAllLibraryWorks({
    bool checkEveryEpisode = false,
    bool ignoreManualGuard = false,
  }) {
    return _enqueueSerial(
      () => _syncAllInternal(
        ignoreManualGuard: ignoreManualGuard,
        checkEveryEpisode: checkEveryEpisode,
      ),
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

  void _onEpisodeCompletionEvent(EpisodeCompletionChangedEvent event) {
    if (_disposed) return;
    final entry = TrackerCompletion.capture(_databases, event);
    if (entry == null) return;
    final current = _openCompletions;
    if (current != null) {
      current.add(entry);
      return;
    }
    final batch = [entry];
    _waitingCompletions.add(batch);
    final task = _enqueueSerial(() => _handleCompletionBatch(batch));
    _openCompletions = batch;
    unawaited(
      task.whenComplete(() => _sealCompletions(batch)).catchError((
        Object error,
        StackTrace stack,
      ) {
        if (_disposed) return;
        _diagnosticLog.logError(
          subsystem: DiagnosticSubsystem.tracker,
          code: 'TRACKER_EVENT_QUEUE_FAILED',
          message: '完播事件入队或自动补推失败',
          error: error.runtimeType.toString(),
          stackTrace: stack,
          source: 'TrackerSyncCoordinator',
        );
        _statusMessage = '完播同步中断，请检查待推队列并手动同步';
        _safeNotify();
      }),
    );
  }

  void _sealCompletions(List<TrackerCompletion> batch) {
    if (identical(_openCompletions, batch)) _openCompletions = null;
    _waitingCompletions.remove(batch);
  }

  void _onConfigUpdated(BangumiSyncConfig next) {
    _config = next;
    _scheduleAutoFlush();
    _safeNotify();
  }

  void _onBangumiQueueUpdated(List<TrackerSyncQueueItem> items) {
    _pendingBangumiItems = items;
    _scheduleAutoFlush();
    _safeNotify();
  }

  bool get _automaticSyncEnabled =>
      !_disposed && _config.enabled && _config.autoSyncOnEpisodeComplete;

  // 默认只在最早一条记录到期时唤醒。显式提供轮询周期时仍兼顾其他平台。
  void _scheduleAutoFlush() {
    _autoFlushTimer?.cancel();
    if (!_automaticSyncEnabled || _autoFlushPending) return;
    var delay = _autoFlushInterval;
    if (delay == null || _providers.length == 1) {
      if ((delay == null && !_autoFlushOnEvent) ||
          isTrackerAuthInvalid(BangumiTrackerProvider.trackerKey) ||
          (!_hasToken && !_localCredentialUnavailable)) {
        return;
      }
      var earliest = nonRetryableNextRetryAtMs;
      for (final item in _pendingBangumiItems) {
        earliest = math.min(earliest, item.nextRetryAtMs);
        if (earliest == 0) break;
      }
      if (earliest == nonRetryableNextRetryAtMs) return;
      // 安全存储暂不可用时不消耗队列重试次数，也不能反复立即调度。
      final remaining = earliest - _clock().millisecondsSinceEpoch;
      final minimum = _localCredentialUnavailable
          ? backoffDelaySeconds.first * 1000
          : 1000;
      delay ??= Duration(milliseconds: math.max(minimum, remaining));
    }
    _autoFlushTimer = Timer(delay, () => unawaited(_runAutoFlush()));
  }

  Future<void> _runAutoFlush() async {
    _autoFlushPending = true;
    try {
      await _enqueueSerial(() async {
        // 排队期间可能已关闭同步，或已有手动补推完成。
        if (!_automaticSyncEnabled) return;
        await _flushDueQueueInternal(
          trackerId: _autoFlushInterval == null
              ? BangumiTrackerProvider.trackerKey
              : null,
          automatic: true,
        );
      });
    } catch (error, stack) {
      if (!_disposed) {
        _diagnosticLog.logError(
          subsystem: DiagnosticSubsystem.tracker,
          code: 'TRACKER_AUTO_FLUSH_FAILED',
          message: '自动补推中断，保留待同步记录',
          error: error.runtimeType.toString(),
          stackTrace: stack,
          source: 'TrackerSyncCoordinator',
        );
      }
    } finally {
      _autoFlushPending = false;
      _scheduleAutoFlush();
    }
  }

  Future<void> _refreshTokenPresence() async {
    final epoch = ++_tokenPresenceEpoch;
    try {
      final hasSecret = await _configStore.hasLocalOAuthSecret();
      final present = await _configStore.hasToken();
      final hasOAuth = await _configStore.oauthSession?.hasSession() ?? false;
      final hasPending =
          await _configStore.oauthSession?.hasPendingAuthorization() ?? false;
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

  void _recordLocalCredentialFailure(
    BangumiLocalCredentialUnavailable error,
    StackTrace stack,
    int epoch,
  ) {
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

  Future<bool> _checkProviderConfigured(
    ProgressTrackerProvider provider, {
    required bool retainOfflineIntent,
  }) async {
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

  Future<void> _handleCompletionBatch(List<TrackerCompletion> events) async {
    _config = _configStore.readConfig();
    if (!_automaticSyncEnabled) return;
    final configured = <ProgressTrackerProvider>[];
    for (final provider in _providers.values.toList()) {
      if (await _checkProviderConfigured(provider, retainOfflineIntent: true)) {
        configured.add(provider);
      }
    }
    // 详情页逐集落盘并发送事件，连续标记时收齐本轮微任务。单集无需额外等待。
    if (events.length > 1 && identical(_openCompletions, events)) {
      await Future<void>.delayed(Duration.zero);
    }
    _sealCompletions(events);
    if (!_automaticSyncEnabled || configured.isEmpty) return;
    final nowMs = _clock().toUtc().millisecondsSinceEpoch;
    final items = prepareTrackerCompletions(
      databases: _databases,
      events: events,
      providers: configured,
      resolveSubject: _subjectResolver,
      nowMs: nowMs,
      pausedAtMs: nonRetryableNextRetryAtMs,
      isPaused: isTrackerAuthInvalid,
      authError: (id) => _authMessageByTracker[id],
    );
    if (items.isEmpty) return;
    enqueueTrackerProgressBatch(_databases, items);

    _pendingBangumiItems = _databases.userState.trackerSyncQueue
        .listDueForTracker(
          BangumiTrackerProvider.trackerKey,
          nowMs: nonRetryableNextRetryAtMs,
          limit: -1,
        );
    _safeNotify();

    if (_autoFlushOnEvent) {
      await _flushDueQueueInternal(
        automatic: true,
        nowOverride: DateTime.fromMillisecondsSinceEpoch(nowMs, isUtc: true),
      );
    }
  }

  Future<int> _flushDueQueueInternal({
    String? trackerId,
    bool includeBackoffScheduled = false,
    bool automatic = false,
    DateTime? nowOverride,
  }) async {
    final nowMs = (nowOverride ?? _clock()).toUtc().millisecondsSinceEpoch;
    bool canContinue() => automatic ? _automaticSyncEnabled : !_disposed;
    final targetTrackers = trackerId != null
        ? <String>[trackerId]
        : _providers.keys.toList();

    var succeededCount = 0;
    for (final id in targetTrackers) {
      if (!canContinue()) break;
      final provider = _providers[id];
      if (provider == null) {
        continue;
      }

      if (isTrackerAuthInvalid(id)) {
        if (id == BangumiTrackerProvider.trackerKey) {
          _statusMessage =
              _authMessageByTracker[id] ?? 'Bangumi PAT 已失效，请先重新绑定后再补推';
          _safeNotify();
        }
        continue;
      }

      if (!await _checkProviderConfigured(
        provider,
        retainOfflineIntent: false,
      )) {
        continue;
      }

      final queue = _databases.userState.trackerSyncQueue;
      // 手动补推处理点击时的完整快照，定时补推仍限制单轮工作量。
      final candidates = queue.listDueForTracker(
        id,
        nowMs: includeBackoffScheduled ? nonRetryableNextRetryAtMs - 1 : nowMs,
        limit: includeBackoffScheduled ? -1 : 200,
      );
      final snapshotRevision = _databases.userState.engine.changeBus.revision;
      final batches = <List<TrackerSyncQueueItem>>[];
      final latest = <String, List<TrackerSyncQueueItem>>{};
      final payloads = <String, TrackerProgressPayload>{};
      for (final item in candidates) {
        if (item.nextRetryAtMs >= nonRetryableNextRetryAtMs) continue;
        final decoded = decodeQueueMetadata(item.payloadJson);
        if (provider is BangumiTrackerProvider &&
            (decoded == null || !validBangumiProgress(item, decoded))) {
          batches.add([item]);
          continue;
        }
        final meta = decoded ?? const <String, Object?>{};
        final completed = meta['completed'] is bool
            ? meta['completed'] as bool
            : item.targetStatus == BangumiEpisodeWatchStatus.watched.apiValue;
        payloads[item.queueKey] = TrackerProgressPayload(
          trackerId: item.trackerId,
          externalSubjectId: item.externalSubjectId,
          seasonNumber: item.seasonNumber,
          episodeNumber: item.episodeNumber,
          completed: completed,
          extraMetadata: meta,
        );
        // 同一作品发生正反状态切换时分批，确保写入顺序。
        final prev = latest[item.externalSubjectId];
        if (provider is BangumiTrackerProvider &&
            prev != null &&
            payloads[prev.first.queueKey]!.completed == completed) {
          prev.add(item);
        } else {
          batches.add(latest[item.externalSubjectId] = [item]);
        }
      }

      for (final batch in batches) {
        if (!canContinue()) break;
        final epoch = _tokenPresenceEpoch;
        final List<TrackerSyncResult?> results;
        try {
          results = provider is BangumiTrackerProvider
              ? await pushBangumiQueueBatch(
                  databases: _databases,
                  provider: provider,
                  items: batch,
                  payloads: payloads,
                  snapshotRevision: snapshotRevision,
                  canContinue: () =>
                      canContinue() &&
                      !_pendingCompletionEvents.any(
                        (event) => batch.any(
                          (item) =>
                              payloads[item.queueKey]
                                  ?.extraMetadata['workId'] ==
                              event.workId.value,
                        ),
                      ),
                  resolveSubject: _subjectResolver,
                )
              : [await provider.pushProgress(payloads[batch.single.queueKey]!)];
        } on BangumiPushInterrupted {
          break;
        } on BangumiLocalCredentialUnavailable catch (error, stack) {
          // 凭据可能在探测后变为不可读，当前条目保持原状。
          _recordLocalCredentialFailure(error, stack, epoch);
          break;
        }

        if (_disposed) return succeededCount;
        final succeeded = <String>[];
        final failed =
            <String, ({int retryCount, int nextRetryAtMs, String lastError})>{};
        var stopTracker = false;
        for (var index = 0; index < batch.length; index++) {
          final item = batch[index];
          final result = results[index];
          if (result == null ||
              (snapshotRevision !=
                      _databases.userState.engine.changeBus.revision &&
                  !queue.isCurrent(item))) {
            continue;
          }
          if (result.success) {
            succeeded.add(item.queueKey);
            continue;
          }

          final safeError = _sanitizeError(result.errorMessage ?? '推送追番进度失败');
          final nextRetryCount = item.retryCount + 1;

          final authFailed = provider is BangumiTrackerProvider
              ? BangumiTrackerProvider.isAuthFailure(result)
              : _looksLikeAuthFailure(safeError);
          if (!result.retryable && authFailed) {
            _authInvalidByTracker[id] = true;
            _authMessageByTracker[id] = safeError;
            if (id == BangumiTrackerProvider.trackerKey) {
              _configStore.writeAuthState(
                authInvalid: true,
                authError: safeError,
                updatedAtMs: nowMs,
              );
            }
            failed[item.queueKey] = (
              retryCount: nextRetryCount,
              nextRetryAtMs: nonRetryableNextRetryAtMs,
              lastError: safeError,
            );
            _statusMessage = safeError;
            _diagnosticLog.logEvent(
              subsystem: DiagnosticSubsystem.tracker,
              code: 'TRACKER_QUEUE_PAUSED_AUTH',
              message: '检测到鉴权失效，已暂停追番队列自动重试',
              severity: DiagnosticSeverity.warn,
              source: 'TrackerSyncCoordinator',
              context: <String, Object?>{
                'trackerId': id,
                'queueKey': item.queueKey,
              },
            );
            stopTracker = true;
            break;
          }

          final delayIndex = math.min(
            item.retryCount,
            backoffDelaySeconds.length - 1,
          );
          failed[item.queueKey] = (
            retryCount: nextRetryCount,
            nextRetryAtMs:
                !result.retryable || nextRetryCount >= maxRetryAttempts
                ? nonRetryableNextRetryAtMs
                : nowMs + backoffDelaySeconds[delayIndex] * 1000,
            lastError: safeError,
          );
          _statusMessage = safeError;
        }
        queue.applyFlushResults(succeeded: succeeded, failed: failed);
        succeededCount += succeeded.length;
        if (stopTracker) break;
      }
    }
    if (_disposed) return succeededCount;
    _pendingBangumiItems = _databases.userState.trackerSyncQueue
        .listDueForTracker(
          BangumiTrackerProvider.trackerKey,
          nowMs: nonRetryableNextRetryAtMs,
          limit: -1,
        );
    if (succeededCount > 0 &&
        _authInvalidByTracker[BangumiTrackerProvider.trackerKey] != true) {
      _statusMessage = '已成功补推 $succeededCount 条追番进度';
    }
    _safeNotify();
    return succeededCount;
  }

  Map<String, List<TrackerSyncQueueItem>> _pendingUnwatchedBySubject() {
    final result = <String, List<TrackerSyncQueueItem>>{};
    for (final item in _databases.userState.trackerSyncQueue.listDueForTracker(
      BangumiTrackerProvider.trackerKey,
      nowMs: nonRetryableNextRetryAtMs,
      limit: -1,
    )) {
      if (item.targetStatus == BangumiEpisodeWatchStatus.unwatched.apiValue) {
        (result[item.externalSubjectId] ??= []).add(item);
      }
    }
    return result;
  }

  Future<BangumiWorkSyncResult> _syncWorkInternal(
    WorkId workId, {
    int? expectedSubject,
    List<TrackerSyncQueueItem>? pendingUnwatched,
    bool allowEmptyMatch = false,
    Future<String?> Function()? batchToken,
    Future<Map<int, BangumiCollectionType?>> Function()? batchCollections,
  }) async {
    final work = _databases.library.works.findById(workId);
    if (work == null || work.isDeleted) {
      return BangumiWorkSyncResult(
        workId: workId,
        workTitle: workId.value,
        skippedReason: '作品不存在或已删除',
      );
    }

    final subjectId = work.bangumiId;
    if (subjectId == null || subjectId <= 0) {
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        skippedReason: '未绑定 Bangumi 条目编号',
      );
    }

    if (expectedSubject != null && expectedSubject != subjectId) {
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        skippedReason: '作品绑定已变更',
      );
    }

    if (authInvalid) {
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        authInvalid: true,
        errorMessage: authErrorMessage ?? 'Bangumi PAT 已失效，请重新绑定',
      );
    }

    String? token;
    var pushed = 0;
    var pulled = 0;
    final epoch = ++_tokenPresenceEpoch;
    try {
      token = await (batchToken?.call() ?? _configStore.readToken());
      if (batchToken == null || !_hasToken || token == null || token.isEmpty) {
        _recordTokenPresence(token != null && token.isNotEmpty, epoch);
      }
      if (token == null || token.isEmpty) {
        return BangumiWorkSyncResult(
          workId: work.id,
          workTitle: work.title,
          subjectId: subjectId,
          skippedReason: '尚未登录 Bangumi',
        );
      }

      final library = _databases.library;
      var episodes = library.episodes.listByWork(work.id);
      var episodeRevision = library.engine.changeBus.revision;
      if (!episodes.any(
        (e) =>
            !e.isDeleted &&
            e.category == EpisodeCategory.main &&
            e.seasonNumber > 0,
      )) {
        return BangumiWorkSyncResult(
          workId: work.id,
          workTitle: work.title,
          subjectId: subjectId,
          skippedReason:
              episodes.any(
                (e) =>
                    !e.isDeleted &&
                    e.category == EpisodeCategory.main &&
                    e.seasonNumber == 0,
              )
              ? '仅第 0 季正片'
              : '没有正片',
        );
      }
      final user = _databases.userState;
      final mainIds = _mainEpisodeNumbers(episodes).keys.toSet();
      final completedIds = user.playbackRecords.completedEpisodeIds(
        mainIds,
        workId: work.id,
      );
      var progressRevision = user.engine.changeBus.revision;
      final cancellations =
          pendingUnwatched ??
          _pendingUnwatchedBySubject()[subjectId.toString()] ??
          const <TrackerSyncQueueItem>[];
      var progressChanged = false;
      bool hasNewProgress() {
        if (_pendingCompletionEvents.any(
          (event) =>
              event.workId == work.id && mainIds.contains(event.episodeId),
        )) {
          return true;
        }
        if (progressRevision == user.engine.changeBus.revision) return false;
        progressRevision = user.engine.changeBus.revision;
        return !setEquals(
          completedIds,
          user.playbackRecords.completedEpisodeIds(mainIds, workId: work.id),
        );
      }

      BangumiWorkSyncResult stopped() => BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        pushedEpisodes: pushed,
        skippedReason: progressChanged ? '同步期间观看状态已修改' : '同步已停止',
      );
      bool bindingIntact() {
        if (hasNewProgress()) {
          progressChanged = true;
          return false;
        }
        final current = library.works.findById(work.id);
        if (current == null ||
            current.isDeleted ||
            current.bangumiId != subjectId ||
            current.matchedSeason != work.matchedSeason ||
            current.tmdbMediaType != work.tmdbMediaType) {
          return false;
        }
        // 仅在网络等待期间发生库写入时复核集号与归属。改名可继续，改集、移除和改类须重做对齐。
        final revision = library.engine.changeBus.revision;
        if (revision == episodeRevision) return true;
        final updated = library.episodes.listByWork(work.id);
        if (!mapEquals(
          _mainEpisodeNumbers(episodes),
          _mainEpisodeNumbers(updated),
        )) {
          return false;
        }
        episodes = updated;
        episodeRevision = revision;
        return true;
      }

      if (authInvalid || _disposed) return stopped();
      final index = await batchCollections?.call();
      if (authInvalid || _disposed) return stopped();
      // 缺键代表分页不完整，不能等同于未收藏。同一编号再次出现也要复核前次写入。
      final indexed = index?.containsKey(subjectId) ?? false;
      final cached = index?.remove(subjectId);
      if (allowEmptyMatch && indexed && cached == null) {
        if (!bindingIntact()) return stopped();
        if (completedIds.isEmpty) {
          return BangumiWorkSyncResult(
            workId: work.id,
            workTitle: work.title,
            subjectId: subjectId,
            noProgress: true,
          );
        }
      }
      final remoteEpisodes = await _client.fetchSubjectEpisodes(
        token: token,
        subjectId: subjectId,
        type: 0,
      );
      if (authInvalid || _disposed) return stopped();
      final needsCheck =
          !indexed ||
          (cached == null &&
              (remoteEpisodes.any(
                    (ep) => ep.status == BangumiEpisodeWatchStatus.watched,
                  ) ||
                  completedIds.isNotEmpty));
      final existingCollection = needsCheck
          ? await _client.fetchUserSubjectCollection(
              token: token,
              subjectId: subjectId,
              username: _config.verifiedProfile?.username,
            )
          : cached;
      if (authInvalid || _disposed || !bindingIntact()) return stopped();
      final excluded = pendingBangumiCancellations(
        work,
        episodes,
        cancellations,
      );

      final plan = BangumiEpisodeAligner.buildPlan(
        pendingCancellations: excluded,
        collectionWatched: existingCollection == BangumiCollectionType.collect,
        work: work,
        localEpisodes: episodes,
        completedLocalEpisodeIds: completedIds,
        remoteEpisodes: remoteEpisodes,
        syncMode: _config.syncMode,
      );
      if (plan.matchedLocalEpisodes.isEmpty) {
        return BangumiWorkSyncResult(
          workId: work.id,
          workTitle: work.title,
          subjectId: subjectId,
          skippedReason: excluded.isEmpty ? '未找到可对齐的正片剧集' : '正在同步取消已看状态',
        );
      }

      if (plan.episodeIdsToPushWatched.isNotEmpty) {
        await _client.patchSubjectEpisodes(
          token: token,
          subjectId: subjectId,
          episodeIds: plan.episodeIdsToPushWatched,
          status: BangumiEpisodeWatchStatus.watched,
        );
        pushed = plan.episodeIdsToPushWatched.length;
        // 推送等待期间作品可能被改绑，不再把原条目的观看记录写回新绑定。
        if (authInvalid || _disposed || !bindingIntact()) return stopped();
      }

      if (plan.localEpisodeIdsToPullWatched.isNotEmpty) {
        pulled = _applyPulledEpisodeCompletions(
          inferred: plan.inferredEpisodeIds,
          work: work,
          episodes: episodes,
          pulledEpisodeIds: plan.localEpisodeIdsToPullWatched,
        );
      }

      var collectionUpdated = false;
      // 特典、未绑定季和远端缺号均不代表当前番组有观看进度。
      final localCompletedAfter =
          plan.matchedLocalEpisodes
              .where((ep) => completedIds.contains(ep.id))
              .length +
          pulled;
      final hasAnyCompleted = localCompletedAfter > 0;
      final shouldMarkCollect =
          _config.autoMarkCollectionCompleted &&
          _config.syncMode == BangumiSyncMode.autoCompleteAndPush &&
          plan.allLocalCompletedAfterPull &&
          plan.allRemoteCompletedAfterPush;

      if (shouldMarkCollect &&
          existingCollection != BangumiCollectionType.collect) {
        await _client.upsertUserSubjectCollection(
          token: token,
          subjectId: subjectId,
          type: BangumiCollectionType.collect,
        );
        collectionUpdated = true;
      } else if (hasAnyCompleted &&
          (existingCollection == null ||
              existingCollection == BangumiCollectionType.wish)) {
        await _client.upsertUserSubjectCollection(
          token: token,
          subjectId: subjectId,
          type: BangumiCollectionType.doing,
        );
        collectionUpdated = true;
      }

      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        matchedLocalEpisodeCount: plan.matchedLocalEpisodes.length,
        localCompletedEpisodeCount: localCompletedAfter,
        pushedEpisodes: pushed,
        pulledEpisodes: pulled,
        collectionUpdated: collectionUpdated,
      );
    } on BangumiLocalCredentialUnavailable catch (error, stack) {
      _recordLocalCredentialFailure(error, stack, epoch);
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        authInvalid: true,
        pushedEpisodes: pushed,
        pulledEpisodes: pulled,
        errorMessage: BangumiLocalCredentialUnavailable.message,
      );
    } on BangumiAuthException catch (error) {
      final nowMs = _clock().toUtc().millisecondsSinceEpoch;
      final safeMsg = _sanitizeError(error.message, extraSecret: token);
      _authInvalidByTracker[BangumiTrackerProvider.trackerKey] = true;
      _authMessageByTracker[BangumiTrackerProvider.trackerKey] = safeMsg;
      _configStore.writeAuthState(
        authInvalid: true,
        authError: safeMsg,
        updatedAtMs: nowMs,
      );
      _statusMessage = safeMsg;
      _safeNotify();
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        authInvalid: true,
        pushedEpisodes: pushed,
        pulledEpisodes: pulled,
        errorMessage: safeMsg,
      );
    } on BangumiApiException catch (error) {
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        pushedEpisodes: pushed,
        pulledEpisodes: pulled,
        errorMessage: _sanitizeError(error.message, extraSecret: token),
      );
    } catch (error) {
      return BangumiWorkSyncResult(
        workId: work.id,
        workTitle: work.title,
        subjectId: subjectId,
        pushedEpisodes: pushed,
        pulledEpisodes: pulled,
        errorMessage: _sanitizeError(error.toString(), extraSecret: token),
      );
    }
  }

  Future<BangumiLibrarySyncReport> _syncAllInternal({
    bool checkEveryEpisode = false,
    bool ignoreManualGuard = false,
    Map<WorkId, int>? selected,
  }) async {
    _progress = BangumiSyncProgress(selectedOnly: selected != null);
    _lastReport = null;
    Timer? progressTimer;
    _setBusy(true);
    final startedAt = _clock();
    try {
      _config = _configStore.readConfig();
      if (!ignoreManualGuard && !_config.enabled) {
        final report = BangumiLibrarySyncReport(
          startedAt: startedAt,
          finishedAt: _clock(),
          errorMessages: const <String>['Bangumi 追番同步已关闭'],
        );
        _lastReport = report;
        _statusMessage = 'Bangumi 追番同步已关闭';
        return report;
      }

      if (authInvalid) {
        final msg = authErrorMessage ?? 'Bangumi PAT 已失效，请重新绑定后再试';
        final report = BangumiLibrarySyncReport(
          startedAt: startedAt,
          finishedAt: _clock(),
          authInvalid: true,
          errorMessages: <String>[msg],
        );
        _lastReport = report;
        _statusMessage = msg;
        return report;
      }

      final cancellations = _pendingUnwatchedBySubject();
      if (selected == null) {
        await _flushDueQueueInternal(
          trackerId: BangumiTrackerProvider.trackerKey,
          includeBackoffScheduled: true,
          nowOverride: startedAt,
        );
      }
      if (authInvalid) {
        final msg = authErrorMessage ?? 'Bangumi PAT 已失效，请重新绑定后再试';
        final report = BangumiLibrarySyncReport(
          startedAt: startedAt,
          finishedAt: _clock(),
          authInvalid: true,
          errorMessages: <String>[msg],
        );
        _lastReport = report;
        _statusMessage = msg;
        return report;
      }

      final visible = _databases.library.works.listVisible();
      final works = selected == null
          ? visible
          : visible.where((w) => selected.containsKey(w.id)).toList();
      final failedSubjects = <WorkId, int>{};
      final skipCounts = <String, int>{};
      void skip(String reason, [int count = 1]) {
        skipCounts[reason] = (skipCounts[reason] ?? 0) + count;
      }

      if (selected != null && selected.length > works.length) {
        skip('作品已移除', selected.length - works.length);
      }
      var syncedWorks = 0;
      var noProgressCount = 0;
      var skippedWorks = (selected?.length ?? works.length) - works.length;
      var pushedEpisodes = 0;
      var pulledEpisodes = 0;
      var updatedCollections = 0;
      var failedWorks = 0;
      var hitAuthInvalid = false;
      final errors = <String>[];

      // 同一远端条目的读写串行，彼此独立的作品共用四个工作槽。
      final groups = <int, List<WorkRecord>>{};
      for (final work in works) {
        final id = work.bangumiId;
        if (id == null || id <= 0) {
          skip('未绑定 Bangumi ID');
          skippedWorks++;
          continue;
        }
        if (selected != null && selected[work.id] != id) {
          skippedWorks++;
          skip('作品绑定已变更');
          continue;
        }
        (groups[id] ??= []).add(work);
      }
      // 未补推成功的条目必须继续逐集核对，不能仅根据收藏清单判定。
      final pendingSubjects = {
        for (final item in pendingBangumiItems)
          int.tryParse(item.externalSubjectId),
      };
      final jobs = groups.values.iterator;
      final active = <WorkId, String>{};
      final username = _config.verifiedProfile?.username;
      var indexLabel = '读取 Bangumi 动画收藏';
      final indexWatch = Stopwatch();
      var collectionPages = 0;
      var unresolvedSubjects = 0;
      var readingIndex =
          groups.length >= 20 && username != null && username.isNotEmpty;
      void publish() {
        if (_disposed) return;
        _progress = BangumiSyncProgress(
          total: selected?.length ?? works.length,
          selectedOnly: selected != null,
          synced: syncedWorks,
          noProgressCount: noProgressCount,
          skipped: skippedWorks,
          failed: failedWorks,
          pushed: pushedEpisodes,
          pulled: pulledEpisodes,
          active: readingIndex
              ? [indexLabel]
              : List.unmodifiable(active.values),
        );
        _safeNotify();
      }

      // 同一批次复用本机凭据，网页会话仍通过凭据仓按需续期。
      late final pat = _configStore.readToken();
      Future<String?> readToken() =>
          _configStore.oauthSession == null ? pat : _configStore.readToken();
      Future<Map<int, BangumiCollectionType?>> loadIndex() async {
        if (!readingIndex || username == null) return {};
        try {
          final token = await readToken();
          if (token == null || token.isEmpty) return {};
          indexWatch.start();
          final result = await _client.fetchCollectionIndex(
            token: token,
            username: username,
            subjects: groups.keys.toSet(),
            onProgress: (loaded, total) {
              collectionPages++;
              indexLabel = '读取动画收藏 $loaded / $total 条';
            },
          );
          unresolvedSubjects = groups.length - result.length;
          return result;
        } finally {
          indexWatch.stop();
          readingIndex = false;
        }
      }

      late final index = loadIndex();
      Future<void> worker() async {
        while (!hitAuthInvalid &&
            !authInvalid &&
            !_disposed &&
            jobs.moveNext()) {
          final group = jobs.current;
          for (final work in group) {
            if (hitAuthInvalid || authInvalid || _disposed) return;
            active[work.id] = work.title;
            final res = await _syncWorkInternal(
              work.id,
              expectedSubject: work.bangumiId,
              pendingUnwatched:
                  cancellations[work.bangumiId.toString()] ?? const [],
              allowEmptyMatch:
                  selected == null &&
                  !checkEveryEpisode &&
                  !pendingSubjects.contains(work.bangumiId),
              batchToken: readToken,
              batchCollections: () => index,
            );
            active.remove(work.id);
            // 收藏更新可能晚于单集写入失败，报告保留已实际完成的数量。
            pushedEpisodes += res.pushedEpisodes;
            pulledEpisodes += res.pulledEpisodes;
            if (res.authInvalid || res.hasError) {
              failedWorks++;
              if (!res.authInvalid) failedSubjects[work.id] = work.bangumiId!;
              hitAuthInvalid = hitAuthInvalid || res.authInvalid;
              errors.add('${res.workTitle}：${res.errorMessage ?? "登录已失效"}');
            } else if (res.skippedReason != null) {
              skip(res.skippedReason!);
              skippedWorks++;
            } else {
              syncedWorks++;
              if (res.noProgress) noProgressCount++;

              if (res.collectionUpdated) updatedCollections++;
            }
          }
        }
      }

      final workers = [
        for (var i = 0; i < math.min(4, groups.length); i++) worker(),
      ];
      publish();
      progressTimer = Timer.periodic(
        const Duration(milliseconds: 300),
        (_) => publish(),
      );
      await Future.wait(workers);
      progressTimer.cancel();
      publish();
      if (authInvalid) hitAuthInvalid = true;

      final finishedAt = _clock();
      if (selected == null &&
          !hitAuthInvalid &&
          !_disposed &&
          (failedWorks == 0 || syncedWorks > 0)) {
        _config = _config.copyWith(
          lastFullSyncAtMs: finishedAt.toUtc().millisecondsSinceEpoch,
        );
        await _configStore.saveConfig(_config);
      }

      final report = BangumiLibrarySyncReport(
        startedAt: startedAt,
        finishedAt: finishedAt,
        syncedWorks: syncedWorks,
        noProgressCount: noProgressCount,
        skippedWorks: skippedWorks,
        pushedEpisodes: pushedEpisodes,
        pulledEpisodes: pulledEpisodes,
        updatedCollections: updatedCollections,
        failedWorks: failedWorks,
        authInvalid: hitAuthInvalid,
        errorMessages: errors,
        collectionDuration: indexWatch.elapsedTicks > 0
            ? indexWatch.elapsed
            : null,
        collectionPages: collectionPages,
        unresolvedSubjects: unresolvedSubjects,
        failedSubjects: Map.unmodifiable(failedSubjects),
        skipCounts: Map.unmodifiable(skipCounts),
        selectedOnly: selected != null,
      );
      _lastReport = report;
      _statusMessage = hitAuthInvalid
          ? (errors.isNotEmpty ? errors.first : 'Bangumi PAT 已失效，请重新绑定')
          : '同步结束，成功 $syncedWorks 部，跳过 $skippedWorks 部，失败 $failedWorks 部，推送 $pushedEpisodes 集，回写 $pulledEpisodes 集';
      return report;
    } finally {
      progressTimer?.cancel();
      _progress = null;
      _setBusy(false);
    }
  }

  static Map<EpisodeId, (int, int?, int?)> _mainEpisodeNumbers(
    List<EpisodeRecord> episodes,
  ) => {
    for (final ep in episodes)
      if (!ep.isDeleted &&
          ep.seasonNumber > 0 &&
          ep.category == EpisodeCategory.main)
        ep.id: (ep.seasonNumber, ep.episodeNumber, ep.episodeNumberEnd),
  };

  int _applyPulledEpisodeCompletions({
    required Set<EpisodeId> inferred,
    required WorkRecord work,
    required List<EpisodeRecord> episodes,
    required List<EpisodeId> pulledEpisodeIds,
  }) {
    final variants = _databases.library.mediaVariants.listByWork(work.id);
    final firstByEpisode = <EpisodeId, VariantId>{};
    for (final variant in variants) {
      final id = variant.episodeId;
      if (id != null &&
          !variant.isDeleted &&
          variant.assetKind == AssetKind.video) {
        firstByEpisode[id] ??= variant.id;
      }
    }
    final epById = <EpisodeId, EpisodeRecord>{
      for (final ep in episodes) ep.id: ep,
    };
    final nowMs = _clock().toUtc().millisecondsSinceEpoch;

    // 网络请求期间可能又有进度写入，在回写事务内读取当前断点并统一通知。
    final records = _databases.userState.playbackRecords;
    var written = 0;
    _databases.userState.engine.runTransaction((tx) {
      final latest = records.findLatestByEpisodes(
        pulledEpisodeIds,
        workId: work.id,
      );
      for (final epId in pulledEpisodeIds) {
        final ep = epById[epId];
        if (ep == null) {
          continue;
        }
        final existing = latest[epId];
        // 整部看过仅补空白记录。手动撤销或回到起点也可能留下零秒的未完播记录。
        if (existing != null &&
            (existing.isCompleted || inferred.contains(epId))) {
          continue;
        }
        written++;
        final variantId =
            existing?.variantId ??
            firstByEpisode[epId] ??
            VariantId.trusted('tracker_sync_${work.id.value}');

        // 从远端回写本地完成状态时直接更新播放记录表，避免再次触发出站推送循环。
        records.upsertInTx(
          tx,
          PlaybackRecordEntity(
            id:
                existing?.id ??
                records.availableRecordId(
                  'tracker_pull_${work.id.value}_${epId.value}',
                  workId: work.id,
                  episodeId: epId,
                ),
            canonicalKey: existing?.canonicalKey ?? ep.canonicalKey,
            workId: work.id,
            episodeId: epId,
            variantId: variantId,
            seasonNumber: ep.seasonNumber,
            episodeNumber: ep.episodeNumber,
            episodeTitle: ep.title ?? '',
            sourceKind: existing?.sourceKind ?? MediaSourceKind.local,
            playedAtMs: existing?.playedAtMs ?? nowMs,
            positionSeconds: existing?.positionSeconds ?? 0,
            durationSeconds: existing?.durationSeconds ?? 0,
            isCompleted: true,
            updatedAtMs: nowMs,
            sourceDeviceId: 'bangumi_tracker',
          ),
        );
      }
    });
    return written;
  }

  bool _hasQueuedBangumiItems() => _databases.userState.trackerSyncQueue
      .listDueForTracker(
        BangumiTrackerProvider.trackerKey,
        nowMs: nonRetryableNextRetryAtMs,
        limit: 1,
      )
      .isNotEmpty;

  int? _pendingQueueOwner() {
    if (!_hasQueuedBangumiItems()) return null;
    return _configStore.readQueueAccountId() ?? _config.verifiedProfile?.id;
  }

  void _rememberQueueAccount(int id) {
    _configStore.writeQueueAccountId(
      id,
      updatedAtMs: _clock().toUtc().millisecondsSinceEpoch,
    );
  }

  void _rearmPausedBangumiItems() {
    _databases.userState.trackerSyncQueue.rearmPaused(
      BangumiTrackerProvider.trackerKey,
      pausedAtMs: nonRetryableNextRetryAtMs,
    );
    _pendingBangumiItems = _databases.userState.trackerSyncQueue
        .listDueForTracker(
          BangumiTrackerProvider.trackerKey,
          nowMs: nonRetryableNextRetryAtMs,
          limit: -1,
        );
    _scheduleAutoFlush();
  }

  static bool _looksLikeAuthFailure(String msg) {
    return msg.contains('鉴权失效') ||
        msg.contains('401') ||
        msg.contains('403') ||
        msg.contains('PAT');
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
