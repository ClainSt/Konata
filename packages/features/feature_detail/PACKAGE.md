# feature_detail

Konata v3 番剧详情页、正片 / 特典 / CD 编排、正片自动补图与正片、特典手动抽帧、实时元数据重刮与裁切精修纵向自治特性包。

## 职责边界

- 抽屉和完整列表按当前详情数据包延迟建立专辑索引。选中专辑后仅搜索该专辑内的曲目，保留原始顺序，数据更换后重新验证选项。

- 仅由播放历史触发刷新时，若同一媒体库在读取前后均未变化，可复用上次发布的只读分集、版本、来源与共享资源。当前作品、系列、候选、共享特典原属进度、续播与扩展每次重新读取或计算。手动刷新、目录变更及相关领域事件优先完整加载。自动刷新遇到写事务延后重读，失败或事务内读取不参与后续复用。

- **依赖隔离**：仅导入 `package:flutter/widgets.dart`、`konata_design_system`、`konata_contracts`、`konata_storage`、`engine_sources`、`engine_scraping`、`engine_playback`（UI 层额外允许 `flutter_riverpod`）。严禁直接导入 `material.dart`、`cupertino.dart`、`material_ui/*`、`cupertino_ui/*` 或横向互引 `feature_scan_viewer`、`feature_library`、`feature_sources`。
- **0 Riverpod 状态与数据层**：`lib/src/data/` 与 `lib/src/state/` 严格保持纯 Dart 构造函数注入，仅 `lib/src/providers.dart`、`lib/src/manifest.dart` 与 `lib/src/ui/` 使用 Riverpod。
- **跨包扩展挂载**：外部详情标签页（例如扫图画廊）通过注入的 `List<DetailTabContribution> detailTabs`（调用 `isVisibleForWork` 与 `viewBuilder(ViewSlotContext)`）动态挂载；外部动作按钮与菜单项通过 `List<DetailActionContribution> detailActions` 动态聚合；跨页播放与系列切换通过 `AppNavigator` 执行。
- **艺术图与只读媒体源边界**：严格遵循远程艺术图保存 `RemoteArtworkRef`、本机自定义/裁切保存 `LocalCustomArtworkRef`（写入 `PhotosStorage` 分目录），绝不向媒体源写回任何文件。
- 海报、背景、徽标与缩略图经薄适配统一使用 `KonataManagedImage`。候选图终态使用 `ArtworkFetchFailure` 与 `KonataManagedImageFailure` 的实际类别，缓存原因只采用已知证据；同一候选预览失败可回退原图，明确取消不自动回退，显式重试只刷新当前候选。媒体库经宿主复用本包的手动匹配、源文件复核与合并弹窗。

## 核心模块与公开出口

- **清单与依赖注入（`lib/src/manifest.dart`、`lib/src/providers.dart`）**：
  - `featureDetailManifest`（将详情展示选项挂载到「显示与存储」分区）；
  - `FeatureDetailDependencies`（完整承接 `databases`、`storageRoot`、`diagnosticLog`、`scopedPrefs`、`domainEventBus`、`navigator`、`filePicker`、`urlOpener`、`httpClient`、`gatewayFactory`、`streamBridge`、`warmupService`、`photosStorage`、`artworkCache`、`platform`、`detailTabs`、`detailActions`）与 `featureDetailDependenciesProvider`。
- **领域辅助与抽帧服务（`lib/src/data/`）**：
  - `DetailTitleTypographyResolver`、`ClearLogoLegibility`、`MediaDisplayFormatter`、`ArtworkCropMath`、`LocalArtworkCropper`；
  - `SeriesMemberLabelResolver` / `SeriesWorkMediaFilter`（同系列形态识别、简洁胶囊摘要、20+ 长系列多形态筛选与搜索）与 `ArtworkDominantColor`（竖版原画底部吸色适配深/浅主题溶底）；
  - `DetailDisplayPreferences` / `DetailDisplayPreferencesStore`（与设置中心共享 `feature_detail.display` 全部 10 个便携键与未知扩展字段透传）；
  - `MainEpisodeFrameExtractor`（全局单并发串行、全彩图片在后台比较无损 WebP 与 PNG 的体积并择小保存、`LibMpvClient` + `LocalStreamBridgePort` + `VideoFrameSelector`）与 `MainEpisodeFrameBackfillService`（自动任务仅处理正片。正片和特典可在卡片右键或长按菜单中选帧、换批并确认保存。完整列表按当前筛选直接勾选或全选缺图视频，确认后串行抽帧，只写原属作品的缺失缩略图，关闭停止后续任务）；
  - `WorkArtworkOptionsService`、`DetailWorkActionsService`（支持封面/横版背景/`portraitBackdrop` 竖版原画锁定与重置，并同步发布 `LibraryWorkChangedEvent`）。
- **状态管理（`lib/src/state/`）**：
  - `WorkDetailController`（监听三库变更总线、`DomainEventBus` 与偏好切片；驱动静默预热、正片补图、人工锁定、系列编组与拆合操作）；
  - `WorkRescrapeState` 密封状态机（`WorkRescrapeIdle` / `WorkRescrapeRunning` / `WorkRescrapeSucceeded` / `WorkRescrapeFailed`）。
- **三端同源 UI 与弹窗（`lib/src/ui/`）**：
  - `WorkDetailPage`、`DetailWideOverlayStageLayout`、`DetailPortraitStageLayout`（按父约束扣除尚未消费的安全区与底部避让，再结合文字倍率选择宽窄舞台；宽屏共用 16:9 原画舞台，窄屏优先 `portraitBackdropRef` 吸色溶底；竖屏原画与海报回退共用头图尺寸，有效图保持构图，关闭、缺失或全部候选失败时仅保留顶部操作区安全避让，头图与信息区同步收缩；作品、候选图及展示偏好切换隔离过期图片通知；信息区与抽屉分别避让左右不对称安全区，底部取系统安全区和外壳避让的较大值；跨舞台保留抽屉状态，完整保留桌面窗口控制栏；统一所有外部扩展动作进入唯一 `⚙`）；
  - `DetailHeroInfo`（统一保留 `[开始/继续播放]` + `[系列胶囊]` 双胶囊主操作行）、`DetailStylizedTitleBlock`、`SeriesSwitcherDropdown` + `showSeriesSelectorModal`（手机底部全宽抽屉 / 桌面平板居中宽弹窗，支持 `全部 / TV / 剧场版 / OVA` 筛选与实时搜索）；
  - 系列入口、集数选择、重新抓取进度与返回按钮复用 `KonataGlassPanel`，保留业务状态色、背景对比度和原有几何布局；分集映射选择器通过根层 `OverlayPortal` 保留触发位置的文字、主题、输入上下文，并随锚点卸载自动回收；
  - `DetailMediaListContent`（抽屉和完整列表共用的作品快照、展示偏好与操作回调）、`DetailSecondaryFilterBar`、`DetailBottomDrawer`（三端统一单条毛玻璃分类胶囊、展开态右端弹性伸出 `⊞`、彻底移除 `⌄`、三端保留横向大剧照选集卡轨道）、`EpisodeDrawerCard`、`CdDrawerCard`、`DetailGearMenu`（九项内置管理动作按固定顺序展示，移除作品需二次确认）、`DetailFullListDialog`；
  - `SeriesManageDialog`（系列成员名称完整换行，按成员卡净宽与文字倍率在同排及分层操作区之间切换，成员身份与编辑标签随排序保持，保存事务不变）；
  - `WorkArtworkPickerDialog`（含 `WorkArtworkKind.portraitBackdrop` 竖版无字原画挑选、本地裁切与重置；按实际可用高度与文字倍率决定输入表单是否随候选区滚动，标题和底部应用入口保持；候选网格按角标实测尺寸与画幅选择列数，缓存首帧尺寸通知在帧后按候选身份校验）、`ArtworkCropDialog`、`VideoFrameCandidateTile`、`WorkManualEditDialog`、`ManualMatchDialog`、`VariantPickerDialog`、`EpisodeMediaInfoDialog`、`FileMappingPanel`、`EpisodeSlotPickerButton`、`SupplementaryScopePanel`、`SourceFilesReviewDialog`、`WorkMergeTargetDialog`。

## 验证说明

- 通过 `dart run tool/verify.dart guard` 边界检查、`dart run tool/verify.dart analyze packages/features/feature_detail` 零告警静态分析、`dart run tool/verify.dart test packages/features/feature_detail` 单元测试与多视口 Widget 测试，以及 `pwsh -NoProfile -File scripts/check_comments.ps1` 纯简体中文注释校验。
- 系列共享特典与 CD 路由采用聚合包中逻辑分集或物理版本的原始归属作品 ID，避免播放器按当前季度查询时丢失目标资源；自身分集多版本及默认播放归属保持不变。CD 卡片封面请求及本地直读缓存按实际媒体映射身份隔离，条目 ID 不变但作品归属或路径变化时重载，旧请求迟到不得覆盖当前封面，单纯显示名变化不触发重载。详情可见 CD 投影统一排除 CUE 分轨清单（含大小写变体），分类计数、抽屉及完整列表共用；原始索引、文件管理和分轨解析保留。专辑服务在缓存读取、网关请求和结果返回前核对现存物理记录与媒体源快照；共享轨道键优先于版本化专辑键，旧来源键不再命中，不删除历史文件。
- 编辑特典、CD 和扫图的共享范围时，一批变更在同一个媒体库事务内提交。同一逻辑分集的多个视频版本迁入同一作品时复用目标分集，迁移保留物理版本 ID 和路径。
- 详情页批量读取同系列其他季的附属项，独享项保留在编辑清单。仅对可见共享特典按原作品与分集批量补充最新视频进度，排除音频和错误归属的历史，当前作品最近记录与续播推荐保持独立。
- 独立拆包复用资料库同步关系事务，保留剩余资产和源墓碑规则；在线精确绑定与用户历史迁移分离，`WorkSplitOutcome` 明确已提交的目标与未完成后置步骤，界面禁止重复拆包。

- 旧版六项详情展示偏好由本模块声明迁移贡献，复用类型化切片缺省值，保留未涉及字段及标题模式互斥语义。
