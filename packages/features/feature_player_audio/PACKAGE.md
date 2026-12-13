# feature_player_audio

Konata v3 全屏流光音乐舞台、专辑队列、发烧音频安全链与悬浮小窗纵向自治业务包。

## 职责边界

- 进度条、迷你唱片与胶囊轮廓按毫秒位置直接重绘，时间文字只在显示秒数变化时更新。手动定位期间优先展示预览，取消手势或切换曲目时丢弃旧预览。时长晚到时横屏双时钟按实际显示位数重新排版。
- 缓冲、解码位宽、声道数和内部播放顺序游标写入完整快照。编码、采样率或已核实的源位深变化时，仅更新播控、标题与菜单内的规格，不重建封面和歌词。迷你栏独立监听曲目、封面和窗口布局，播放开关与进度各自更新。

- 音频建队按本次输入复用排序键和目录专辑名。历史恢复和桌面接力读取配对 CUE 后，在首轮队列中展开同源匹配项，保留孤立清单、分轨身份、起止时间和原有顺序。
- 控制器发布的队列和分轨展开路径只读，长队列补标签时仅复制相应分段和分段表，按曲目更新可见行。分轨按媒体源、物理版本和清单路径连续分组，同名清单可按点击行独立展开或折叠。完整快照保留动态码率，舞台、音量控件和桌面小窗布局各自监听所需状态。
- 桌面接力按原队列首个位置编号，CUE 按同号首项逐轨核对物理路径。切换同一母轨的分轨时按控制器与物理播放代数复用音频头，换源、换版本、重开会话、清缓存和停止播放时失效。

- **严格零横向导入**：仅依赖 `flutter/widgets.dart`、`konata_design_system`、`konata_contracts`、`konata_storage`、`engine_sources`、`engine_playback`，绝不导入 `feature_lyrics` 或直引 `material.dart`/`cupertino.dart`/`material_ui`/`cupertino_ui`。
- **Salt 级恒定深邃流光舞台与三端定版布局**：
  - 四象限高饱和丝绒流光取色（`ArtworkPaletteCache` / `clusterAuroraPaletteArgb`）与恒定深邃 `#0E0B12` 暗光域（`AudioAuroraBackdrop`，严禁随浅色系统主题漂白，全舞台统一纯白发光排版）；
  - 桌面与平板宽屏双栏（`DesktopAudioDualStage`）：左侧大占比无硬白边封面配模糊渐变水面倒影，右侧歌词与一键队列原位动画切换，队列渐隐、当前曲目自动定位且不抢占手动滚动，顶栏静默隐形悬停亮显并保留宿主窗口控制，底部超轻烟熏玻璃顶边发光胶囊（`AudioPlaybackCapsule`）；
  - 按真实安全视口选择横屏双栏或竖屏单栏（`PortraitPhoneAudioStage`），不覆盖系统旋转设置；竖屏极简留白顶栏及歌词态中央淡入迷你封面返回胶囊、移除作品详情入口、无损输出链路与动态 `extraSidePanels` 收口于右上角统一暗色玻璃菜单。横屏保留胶囊顶边进度，曲名、双时间、操作键和格式同一控制行，触屏热区为48dp，Windows 音量紧随队列/歌词切换键，Android 无应用内音量入口；大字按可用宽度调整胶囊和时钟排列。竖屏曲名与格式在进度轨道正上方共用宽度，曲名单行省略，悬停或长按在上方显示全名；不显示目录副标题，保留元数据。平板宽单栏播控按键热区增大，进度及播放实例不变。
- 音频舞台的歌词与无损信息菜单三端复用 `KonataGlassPanel`，保留暗光域、原有布局、边缘留白和采样强度。
- **封面回退**：内嵌图、专辑目录图优先；无专属封面时以原比例低分辨率滑窗和防切头惩罚生成内存方形海报，完整舞台、小窗及系统媒体通知共用，原海报保持不变。辅助资源在途请求区分物理封面身份、歌词探测选项与逻辑曲目及 CUE 曲名；不同分轨不共享含歌词的结果，同轨重复请求仍去重，物理封面缓存继续共用。轨道和目录项缓存统一使用存储底座版本化媒体源身份，地址、账号或物理映射变化后不命中旧键；不删除历史缓存。
- **小窗形态**：应用内和桌面置顶共用圆盘、展开胶囊及收起耳片。桌面窗口按形态缩放，保持单一播放控制器、外轮廓进度和律动条；标题进入完整舞台，桌面按钮返回应用内小窗。
- **可插拔歌词协同**：所有歌词交互通过 `konata_contracts` 中的可选 `LyricDisplayPort`（仅在切歌、列表更新或停播时低频触发）、`AudioLyricsViewportBuilder` 与 `PlayerSidePanelContribution(supportedModes: {PlayerMediaMode.audio})` 装配；当歌词端口与视口均未注入时自动退化为独立纯音频舞台且零报错运行。
- **零框架污染状态内核**：`lib/src/data/` 与 `lib/src/state/` 严格 0 Riverpod；播放位置/总时长/播放态直连叶子 `ValueNotifier<Duration>` / `ValueNotifier<bool>`，迷你唱片拖拽坐标直连 `ValueNotifier<Offset>` 并被 `RepaintBoundary` 隔离，暂停或隐藏时立刻注销属性监听与动画计时器。
- **发烧安全输出链路**：全量托管 `UnifiedPlaybackEngine` 四维代数隔离与 `AudiophileSafetyCoordinator`，默认开启 `-12 dBFS` 防爆耳安全上限，支持 150ms S 型微淡入、`.cue` 分轨动态展开/无感切换、`ScopedPrefsStore(playback_audio)` 偏好持久化和桌面端 `PlaybackHostWindowPort` 置顶便携小窗切换。

## 公开出口

- 数据模型与队列：`AudioPlaybackPreferences`、`AudioPlaybackPrefsData`、`AudioReplayGainMode`、`AudioPlaybackQueueBuilder`、`AudioQueueItem`、`AudioPlaybackAssets`、`ArtworkPaletteCache`、`SmartCoverAlignmentCache`
- 控制器：`AudioPlaybackController`（含 `positionListenable`、`durationListenable`、`playingListenable`、`activeListenable`、`snapshotListenable`、`stageListenable`、`stageContentListenable`、`miniBarListenable`、`volumeListenable`、`desktopMiniLayoutListenable`）
- 界面组件：`ImmersiveAudioPage`、`MiniAudioBar`、`SettingsAudioPanel`、`AudioLyricsViewportContext`、`AudioLyricsViewportBuilder`、`showAudiophileSafetyDialog`
- 装配契约与清单：`FeaturePlayerAudioDependencies`、`featurePlayerAudioDependenciesProvider`、`audioPlaybackControllerProvider`、`audioPlaybackPrefsRepoProvider`、`featurePlayerAudioManifest`

- 音频历史物理版本伴随 CUE 时先展开清单后定位轨号，以轨内时间计算物理起播位置；匹配失败不套用旧断点，异步加载检查会话代数。

- 播放菜单分别标注源编码、解码样本和输出模式；紧凑格式徽标的提示提供同一组格式说明。队列仅对截断曲名提供全文提示，外部组显示序号，组内分轨缩进显示。

- 原生 MPV 音频断点使用 +秒数时间字符串，与视频装载格式一致；设置失败时尝试数值兼容路径，两者失败则进入原有加载错误处理。

旧音频偏好迁移由本包按类型化切片认领，独立转换音量、重采样精度及保音高偏好；仅校验旧设备、独占、直通及外部控制端口字段，不重新授予本机权限。
