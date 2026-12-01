# `feature_tracker_sync`

Konata 第三方追番平台进度同步业务包，提供可热插拔的多平台追番同步框架与官方直连版 Bangumi 番组计划适配器。

## 公开出口

统一从 `package:feature_tracker_sync/feature_tracker_sync.dart` 导入，禁止跨包引用 `src/` 内部路径：

- 依赖与清单：`FeatureTrackerSyncDependencies`、`featureTrackerSyncDependenciesProvider`、`featureTrackerSyncManifest`
- 数据与客户端：`BangumiSyncClient`、`BangumiSyncConfigStore`、`BangumiTrackerProvider`、`BangumiEpisodeAligner` 与相关强类型模型；BangumiOAuthClient、BangumiAuthorizationRequest、BangumiOAuthTokens、BangumiOAuthException 提供官方授权协议
- 状态协调：`TrackerSyncCoordinator`、`trackerSyncCoordinatorProvider`
- 界面组件：`SettingsBangumiSyncCard`

## 架构与安全约束

- **状态与数据零 Riverpod**：`lib/src/data/` 与 `lib/src/state/` 不引入 `flutter_riverpod`，仅通过 `lib/src/providers.dart` 完成薄依赖注入。
- **Bangumi 官方直连**：`BangumiSyncClient` 固定请求 `https://api.bgm.tv`，绝不将鉴权凭据发送至任何第三方中转或镜像节点。
- **凭据安全隔离**：PAT 仅保存于 `SecureStoragePort`，日志、SQLite 队列错误信息与异常输出前均强制脱敏。
- **离线排队与鉴权熔断**：监听 `DomainEventBus` 的 `EpisodeCompletionChangedEvent` 自动入队，网络异常按指数退避重试，遇到 401/403 立即标记不可重试并提示重新绑定 PAT。本机 PAT 或网页授权会话不可读、续期凭据不可访问时独立报告安全存储故障，保留完播队列与重试次数，不持久化服务端鉴权失效标记，不回退至旧 PAT；凭据重新可读后允许继续补推。
- **网页授权协议**：官方授权码交换与刷新使用固定 HTTPS 端点，校验本机回调地址和单次随机状态，不跟随授权端点重定向。账号资料读取允许有限退避重试，令牌交换不自动重放。调用方在运行时提供应用凭据，不内置密钥。
- **网页授权会话**：BangumiOAuthSessionStore 将已验证会话与待验证授权保存在单一本机安全凭据键中，验证成功后方可生效；不同账号不自动覆盖，刷新与退出串行化，旧 PAT 与同步队列保持独立。应用密钥由调用方在运行时提供。
- **授权迁移与同步通路**：宿主显式注入网页授权依赖后，已验证网页会话优先供同步消费者使用；待验证会话不参与推送，暂时性续期失败进入原队列退避，鉴权失效沿用暂停机制，不回退至旧PAT。绑定、确认和退出经同步协调器串行调度，同账号验证后才恢复旧队列。
- **系统浏览器回调**：BangumiBrowserAuthorization 仅监听 IPv4 回环地址，校验回调地址和随机状态，限制单次授权，取消、超时或失败均释放端口；不记录回调内容。正式登录入口及宿主授权配置由上层接入。
- **授权界面**：宿主配置网页授权能力后优先展示登录、重新登录、退出及待验证授权重试入口；浏览器等待不占用同步队列串行锁，授权交换成功后再进入安全会话确认。未配置网页授权能力时保留旧版手动绑定界面。
- **退出与账号隔离**：存在待同步记录时保留本机队列归属账号编号，拒绝不同账号接管旧记录；原账号恢复后可继续补推，清空积压后方可切换账号。旧绑定退出时归属不明的积压禁止直接接管；网页授权迁移时无旧凭据且归属不明也拒绝接管。未有旧绑定标记的首次手动 PAT 绑定保留原有补推行为，不自动删除记录。
- **开发验收配置**：仅宿主显式提供公开应用编号时启用本机应用配置入口，独立安全存储键按应用编号隔离；界面默认遮挡、不回显旧值，应用凭据不进入偏好、队列或同步载荷。正式发布仍需独立的安全授权方案。
- **交互账号验证预算**：网页授权后的账号读取设置10秒整体预算，单次最多8秒，快速瞬态失败才允许有限重试；限流不在前台重放。待验证授权仍保留，界面区分待验证与未登录并展示脱敏状态码。不改变追番队列的退避策略。
