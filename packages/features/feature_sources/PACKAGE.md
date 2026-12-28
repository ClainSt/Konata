# feature_sources

Konata v3 媒体源管理与扫库触发纵向全栈自治业务包。

## 职责边界

- 已保存的媒体源支持快速抽检和可取消的全量视频核对。核对只读，按目录显示进度，关闭面板时释放连接。批量追更每个远端源只预检一次，预检未通过时暂停该源。扫描前核对双库备份，移除媒体源前强制备份。

- 仅依赖 `flutter/widgets.dart`、`konata_design_system`、`konata_contracts`、`konata_storage`、`engine_sources`、`engine_scraping`，严禁直接导入 `material.dart`/`material_ui` 或横向依赖其他 Feature。
- `lib/src/state/` 保持 0 Riverpod 纯 Dart 构造函数注入，Riverpod 仅留在 `providers.dart`、`manifest.dart` 与 `ui/`。
- 核心能力：Local / WebDAV / SMB 媒体源差异化卡片与状态指示、增删改与测试连通（密码仅入 `SecureStoragePort`）、目录与文件浏览器及多选作用域管理、忽略目录管理、扫库与元数据刮削实时进度状态机与分标签详情监控；移除媒体源仅写入本地数据库软删除墓碑并清理安全凭据，绝不触碰或删除物理媒体文件。

## 公开契约

- 统一出口：`package:feature_sources/feature_sources.dart`
- 扩展清单：`featureSourcesManifest`（注册 `id: 'sources'` 顶层导航分区，`order: 20`）
- 注入容器：`FeatureSourcesDependencies` 与 `featureSourcesDependenciesProvider`
- 响应式数据流：`mediaSourcesStreamProvider`、`sourceStatsStreamProvider`、`ignoredFoldersStreamProvider`
- 零 Riverpod 状态控制器：`SourcesController`、`SourceScrapeController`、统计摘要 `SourceLibraryStats` 与密封阶段状态机 `ScrapeTaskPhase`
- 视图与毛玻璃弹窗：`SourcesPage`、`ScrapeProgressBanner`、`TmdbScrapeGuardBanner`、`ScanProgressStatChip`、`ScanVisitedFoldersPane`、`ScanPendingReviewTab`、`SourceBrowserEntryRow`、`SourceBrowserFormatters`、`SourceSelectedScopePanel`、`showSourceBrowserHelpDialog`、`showSourceEditorDialog`、`showSourceFolderPickerDialog`、`showScanProgressDialog`、`showDeleteSourceDialog`

- 云盘媒体源由宿主注入无凭据账号地址及 CloudAccountSignInPort；新增源须连通，既有绑定不可改写。授权与连通性检测状态分离，未配置客户端时不开放短信入口。

- 扫描终态横幅按实际可用空间排列名称、状态与操作、统计；常规手机状态与查看详情、关闭同行，极窄和大字体允许操作组自然换行，不改变扫描状态机及统计来源。
- 扫描进度弹窗按控制器和当前媒体源复用待复核订阅。进度更新与标签切换不重新查询，作品或文件提交后更新摘要。排队通知仅在主库和缓存库快照稳定且相同时复用不可变列表，大批量入库时先合并通知再查询，扫描终态补读。换源立即清除旧结果，无来源或弹窗关闭时退订。
- 媒体源首页按来源分别去重作品、待复核作品、视频路径和全部文件路径，忽略作品与文件墓碑。同一订阅仅在资料库快照稳定且未变化时跳过查询，事务中逐次查询。查询后若来源和四项计数均相同，沿用只读结果，常规编辑保留每次通知，扫描期间首笔立即读取，后续每五秒合并查询并在结束时补读。文件库通过独立只读连接在后台执行统计。标签休眠时释放统计订阅，重新显示的首帧沿用同一控制器的上次结果，随后展示最新计数。
- 同一来源的扫描进度由横幅单独监听，来源列表和滚动区域在本次页面构建内复用。换源、结束扫描、来源信息或入库统计变化时刷新卡片。休眠时停止监听进度，恢复时直接读取当前任务状态。
- 卡片共享忽略目录的变更通知和最近扫描时间配置。目录按来源惰性读取，保留数据库排序和历史重复记录。仅在本来源的目录或时间变化时刷新对应卡片，标签休眠时释放两项订阅，恢复首帧同步读取当前值。

- 云盘目录选择弹窗持有独立浏览网关，复用已读取目录的有界内存 LRU（32 个目录、12000 个显示条目），显式刷新重新打开网关；关闭弹窗释放缓存，不用于正式扫库。
