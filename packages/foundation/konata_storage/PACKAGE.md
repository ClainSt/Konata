# konata_storage

## 职责边界

- `AutomaticLibraryBackup.ensure` 在后台读取双库一致性快照，校验通过后发布到 `auto-backups`。常规调用在 24 小时内复用健康副本，`force` 用于高风险操作前的独立备份，包含尚未扫描的来源配置，安全存储中的密码不进入备份。
- Konata v3 受保护存储底座，**严格 0 Flutter、0 Riverpod、0 `build_runner` 依赖**，仅依赖 `konata_contracts`、`sqlite3` 与 `path`。
- 提供自研极薄纯 `sqlite3` 响应式引擎（`KonataSqliteEngine`）、三库物理分治（`library.db` / `user_state.db` / 惰性 `cache.db`）、强类型配置切片（`ScopedPrefsStore`）、结构化脱敏诊断日志存储（`DiagnosticLogStore`）及跨端便携路径服务（`PortableStorageRootService`）。

## 唯一公开出口
- `package:konata_storage/konata_storage.dart`

文件库的 `KonataDatabaseBundle.runInBackground` 使用独立连接执行低频任务。传入的函数不能捕获宿主连接，只返回必要的结果。只读任务不占用宿主写入标记。写入任务在持久提交后转发变更表，出现需要恢复的中断时同时停用宿主两库。关闭数据库会等待运行中的任务结束。

## 核心导出符号
- `CompactWebpEncoder.encodeLossless` 对全彩帧进行可逆预测编码，`encodePreview` 为扫图缩略图提供保留透明度的近色压缩。视频帧按真实格式写入 WebP 或 PNG，扫图预览按全彩版本和来源身份隔离。
- **响应式 SQLite 引擎**：`KonataSqliteEngine`、`SqliteTransaction`、`SqliteMigration`、`TableChangeBus`、`KonataDatabaseBundle`。
- `readSnapshotToken` 用于核对同一连接两次读取之间的数据与结构变更。仅读取前后均为相同的非空值时方可复用该库的只读结果，事务中或后台写入中禁止复用。此值不覆盖其他数据库或业务扩展的状态。
- `selectInBackground` 用独立只读连接执行少量结果的聚合查询。内存库和当前事务仍读原连接，关闭文件库前等待在途只读任务结束。
- **媒体资产库（`library.db`）**：`LibraryDatabase`、`MediaSourceDao`、`SeriesGroupDao`、`WorkDao`、`EpisodeDao`、`MediaVariantDao`、`IgnoredFolderDao`、`StorageLibraryReadAdapter` 及全部独立 `*_schema.dart` 列常量与记录模型。
- `MediaVariantDao.listByWork` 可按资产分类读取，保留默认版本顺序和未知类型的视频回退。批量扫图查询只取有效共享资源，`includeExclusiveFor` 可同时纳入指定成员的独享资源。存在性、来源路径与完整记录使用相同的过滤条件。
- `MediaVariantDao.hasVisibleScansForWork` 直接判断有效作品是否有扫图。当季命中即返回，未命中时只纳入同系列其他有效成员的共享扫图，排除编号非空且编号、类型和季号均相同的重复作品。
- 作品、分集、版本、最近断点、快照校验、媒体源列表、系列编组和图片负缓存、刮削候选等固定查询按连接复用最多 16 条预编译语句，只绑定主键和枚举值。每次读取当前事务数据，关闭连接时释放语句。批量版本解码按实际结果列名定位，不依赖建表顺序。
- 分集、物理版本和播放历史可通过 `upsertBatchInTx` 逐行写入同一事务，使用与单条写入相同的字段与冲突规则。批次内只编译一次语句，按输入顺序生效，提交和回滚由调用方的事务统一处理。
- **用户态库（`user_state.db`）**：`UserStateDatabase`、`PlaybackRecordDao`、`ScopedPrefsDao`、`LyricUserOverrideDao`、`SyncMetaDao`、`TrackerSyncQueueDao`、`StoragePlaybackReadAdapter`。
- **历史窗口**按主键批量读取作品、剧集和物理版本，正片总数按作品独立统计。批量断点与完播查询按剧集查最新有效记录，跨作品迁移仍沿用原断点。同步与备份继续读取含墓碑的完整历史。
- **惰性缓存库（`cache.db`）**：`CacheDatabase`（支持冷启动惰性打开与一键删库重建）、`ScrapeCandidateDao`、`LyricCacheDao`、`ArtworkNegativeCacheDao`、`CloudDriveEntryDao`（仅非敏感云盘目录快照，按媒体源隔离）。
- **配置、日志与路径服务**：`ScopedPrefsStore`、`TypedPrefsSlice`、`DiagnosticLogStore`、`PortableStorageRootService`、`InMemorySecureStorage`。普通配置读取保留损坏时的默认值回退；安全敏感配置可通过 `ScopedPrefsStore.readStrict` 区分未写入与已存在记录损坏，保留解析异常并由调用方脱敏处理，不修改原记录。设备本地整行配置可通过 `readDeviceLocalSnapshot` 获取严格读取的原始行与解析值，再由 `writeDeviceLocalIfUnchanged` 在同一 SQLite 写事务中比较完整行并发布；若其他连接已变更则返回 false，不写入、不广播。仅支持 `deviceLocal` 非逐字段合并切片，禁止用于便携配置。

- **作品可见性契约**：library.db v4 原位移除废弃隐藏字段；未删除作品按匹配状态进入媒体库或复核队列，保留原 ID、系列和媒体关联。作品软删除在同一事务内收敛仍归属该作品的有效剧集和文件索引墓碑；同步可在关系写入后复用收敛方法。

- **受管图片精准清理**：PhotosStorage.deleteManagedArtworkFile 校验作品、槽位和真实路径；禁止以数据库任意路径直接删除外部文件。
- 图片目录首次定位按作品预计算兼容标签，保留原始枚举顺序、旧标签兼容和逐目录路径安全检查。`CdArtworkCacheKeys` 提供音轨、专辑和目录缓存的版本化共享身份：基于源 ID、协议、地址、用户名与相应文件或目录索引元数据计算摘要，显示名称变化不影响键。旧来源及未记录来源身份的旧版衍生缓存不自动命中，不删除原文件；不读取媒体内容或密码，不保证同地址、同索引元数据的原地内容变化检测。

- 单库事务提交失败后恢复父事务状态，嵌套保存点独立记录变更表；仅成功释放的保存点向父事务合并通知，最外层提交成功才广播。
- **双库低频同步事务**：`KonataDatabaseBundle.runRecoverableWrite` 仅接受同步业务 DML；媒体库 v5 保存未决提交，用户状态库 v2 保存单行应用标记。保留 WAL，关键提交使用 FULL 同步，常规读写恢复原策略。Session 仅定位用户库净变更主键，严格参数化行镜像重放校验原值与目标值；支持播放记录、歌词覆盖、便携配置、同步元信息，不允许设备本地配置或追番队列写入，不允许回调自管事务或执行外部副作用。
- 每次双库提交或重启恢复均独立校验表结构，在本次写锁内按需复用各表的主键查询和增删改语句。每行都重新读取、校验写前和写后内容，完成或失败均释放语句。
- 仅对当前 SQLite 会话直接生成的变化集按字节提取净变更主键，校验表名、列数、主键位置、字段类型和长度边界。遇到无法识别的记录即回滚。重启恢复仍读取持久决策中的完整行镜像。
- 宿主必须通过 `KonataDatabaseBundle.openFromStorageRoot` 打开组合；任何迁移前先恢复未决提交。冲突、结构不匹配或未能恢复时拒绝开放业务数据库，保留决策记录，禁止静默覆盖；双库完成后才广播表事件。记录仅用于本地持久恢复，不进入备份、同步或诊断日志。缓存库保持惰性。
