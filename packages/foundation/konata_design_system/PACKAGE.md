# konata_design_system

## 职责边界
- Konata v3 三端同源唯一视觉设计系统底座（Windows 桌面、Android 平板、Android 手机）。
- **严格 0 Riverpod、0 业务依赖、0 桌面原生插件依赖**（仅依赖 `flutter`、`material_ui`、`cupertino_ui`、`konata_contracts`），确保业务 Feature 隔离具体 UI 框架且 Android Release 零桌面残留。

## 唯一公开出口
- `package:konata_design_system/konata_design_system.dart`

## 核心导出子模块
- **视觉与几何令牌（`tokens`）**：`KonataLayoutSpace`、`KonataUiPlatform`、`KonataPalette`、`KonataBadgeColors`、`KonataPaletteContext`、`KonataAdaptiveTokens`、`KonataTheme`、`KonataPlaybackTokens`、`KonataOverlayStyle`。
- **标准控件库（`widgets`）**：`KonataMinTileWidthGridDelegate`、`AdaptiveActionHeader`、`AdaptiveCardGrid`、`AdaptiveResponsiveRow`、`AdaptiveSettingsCategory`、`AdaptiveSettingsContainer`、`BangumiScoreWordmarkBadge`、`EllipsisTextWithTooltip`、`KonataAdaptiveBackdropBlur`、`KonataWindowResizeScope`、`KonataAmbientShellBackdrop`、`KonataAuroraFieldCanvas`、`KonataCapsuleIconButton`、`KonataAudioLoopButton`、`KonataCdDiscPlaceholder`、`KonataDraggableDialog`、`KonataDraggableScrollbar`、`KonataDropdown`、`KonataDropdownOption`、`KonataGlassCapsule`、`KonataGlassDialog`、`showKonataGlassDialog`、`KonataGlassMenuItem`、`showKonataGlassMenu`、`KonataGlassSideSheet`、`showKonataGlassSideSheet`、`KonataKeepAliveTabSwitcher`、`KonataManagedImage`、`KonataManagedImageProvider`、`KonataManagedImageFailure`（空地址、空字节与解码阶段，记录真实内存缓存命中，加载器异常原样传递）、`KonataThumbnailByteLru`、`KonataSmartCoverAlignmentCache`、`KonataSmartCoverFraming`、`KonataCoverAlignmentBuilder`、`quantizeKonataImageWidth`、`KonataOsdStrokedText`、`KonataPageHeader`、`KonataPageEmptyState`、`KonataPillButton`、`KonataPopoverOptionTile`、`KonataSegmentedCapsule`、`KonataSegmentOption`、`KonataSoftTextField`、`KonataSpecBadge`、`EpisodeCategoryBadge`、`KonataSurfaceCard`、`KonataListTile`、`KonataSectionHeader`、`KonataSwitch`、`KonataToastController`、`KonataToastData`、`KonataToastScope`、`KonataToastViewport`、`showKonataToast`、`KonataVolumeControl`。
- **三端自适应外壳（`shell`）**：`KonataBottomClearanceScope`、`KonataModalLayerRegistry`、`KonataModalLayerScope`、`KonataModalRouteScope`、`KonataRootRouteObserver`、`FloatingMiniPlayerKind`、`FloatingMiniVisualState`、`FloatingMiniEdgeSide`、`AdaptiveCapsuleLayout`、`KonataNavItem`、`KonataNavigationGlyph`、`CapsuleNavigation`、`KonataTopNavBar`、`KonataAdaptiveShell`、`AndroidScrollCaptureBridge`。

- `KonataNavigationGlyph` 三端共享横向卷片、实体盒错峰摇摆、时钟与角色动作，选中定格、失选复位；专用角色资源清理外围星点，原始图像保留。

- `KonataGlassPanel` 统一弹窗、下拉、菜单、抽屉及业务浮层的裁剪、独立采样与光学材质；允许保留既有色面、圆角、描边和采样强度，不拥有路由、焦点或交互状态。

- 次级按钮、输入框、下拉触发器与分段胶囊统一使用低强度 `controlSheenGradient`，不叠加背景采样；深色滑块使用对比度稳定的烟灰填色，主操作与危险按钮保留语义配色，减弱动效设置覆盖输入与按钮。

- `KonataFilterPill` 统一筛选胶囊的玻璃反光、描边、状态、长文本和触控热区，默认直接透光，原画上按需启用实时采样；`KonataSecondaryFilterBar` 复用该控件并提供横向滚动与滚轮交互；`KonataDraggableScrollbar` 按滑块最大宽度保留稳定独立轨道，不覆盖正文。

- 全局 Toast 支持位于 Navigator Overlay 外部；关闭按钮保留语义标签与触控交互，仅在可用 Overlay 内启用 Tooltip。

- 全站显式悬停提示统一使用 KonataTooltip：存在 Overlay 时保留原生样式与交互，否则仅保留语义与子控件，不创建 RawTooltip。

- `KonataUnderlayViewport`：底层视频视口透明挖空，按绘制实际位置和 DPI 帧末同步，卸载通知隐藏。禁止将其置于独立离屏绘制层。
- 受管图片解码初始化失败时，仅按对象身份驱逐对应热点编码字节，避免损坏缓存阻断重试或迟到异常清除新图。智能封面取景以结构化身份区分作品、图像版本、回退策略和画幅分桶，异步请求捕获原加载器、画幅与缓存所有者；切换版本或缓存时使旧显示请求失效，保留原显著度算法及防切头锚点。

- 实时背景滤镜统一经过 `KonataAdaptiveBackdropBlur`；重叠浮层明确关闭分组采样以保留各自底层内容，窗口实时缩放时原位暂停滤镜，恢复时保留前景子树状态。纯色画布与硬件视频避让仍由表面控件决定是否启用采样。主导航共享同一玻璃反光、填充及描边。手机覆盖动态页面时实时采样；平板保留的环境光场区域及桌面原生材质顶栏直接透出已柔化背景，避免重复离屏模糊；桌面导航直接融入原生顶栏，仅选中项保留共享高亮，不占用原生拖拽和窗口控制区域；硬件视频避让的保底策略不变。`KonataGlassCapsule` 可指定已有滤镜令牌与独立采样，保持不同浮层原有采样强度及统一表面。

- 响应式内容布局通过父约束和未消费保留空间决定净宽高；各组件声明自身最小内容尺寸，设置分栏与媒体网格不按设备名称决定。预览网格按最小合理卡宽、间距和 Sliver 横轴净宽计算列数，保留不足一列时的单列布局。
- 四个一级页面通过 `KonataPageHeader` 共享标题语义、净宽边距与最小行高，徽章和操作可自然换行，搜索展开保留原控制器；`KonataPageEmptyState` 按可见空间定位统一提示锚点，保留底部避让和短视口滚动，已有外层滚动时不嵌套。

- 公共侧栏以父约束与尚未被父布局消费的键盘占高计算可用区域；无键盘时优先保留播控避让。玻璃菜单取系统安全区与键盘遮挡的并集，在视口变化时裁剪原锚点上下可用空间，保留滚动选择与既有文字测量缓存。设置一级列表只展示入口名称，补充信息用于无障碍提示；分类栏按净宽与字体缩放预留详情空间，入口使用标题层级、整行键盘激活与选中语义。`KonataListTile` 默认字号和行数限制不变，可显式调整标题字号、开启键盘激活或取消必要授权说明的副标题行数限制。

- 根 Navigator 使用 KonataModalLayerRegistry.observer 登记标准模态路由，公共模态作用域覆盖声明式弹窗。KonataModalOverlayGate 在模态进退场期间暂停外层浮层绘制、焦点与动画，保留其组件身份，不负责停止播放或修改会话。

- KonataSystemBars：Android 按页面实际安全区表面亮度分别选择状态栏和导航栏前景，顶部支持纯色底面、连续背景及原画渐隐保护层；均不改变内容约束与底部避让。宿主可只提供兜底标注。Windows 直接保留原子树，播放器沉浸模式仍由原生宿主负责。
- 公共侧栏可显式启用 prioritizeBodyOnKeyboard：极矮键盘视口临时让出头部，保持主体组件身份与焦点，键盘收起恢复头部，默认不影响其他侧栏。
- 侧栏可通过 `fillSafeHeight` 贴齐顶部与底部安全区，同时避让父级尚未消费的键盘高度；其余调用沿用悬浮边距。
