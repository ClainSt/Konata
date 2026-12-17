# feature_player_video

全屏纯横屏视频播放舞台、单层通透毛玻璃播控胶囊、16:9 可拖拽悬浮小窗与音画设置业务包。应用内浮窗与 Windows 置顶窗口通过互斥 VideoMiniMode 复用同一解码会话，置顶窗口不弹出路由。

## 职责边界

- **依赖范围**：仅依赖 `konata_contracts`、`konata_storage`、`konata_design_system`、`engine_sources`、`engine_playback`、`flutter`、`flutter_riverpod` 与 `path`；严格隔离兄弟业务包与平台原生插件。
- **界面约束**：界面层仅使用 `package:flutter/widgets.dart`、`services.dart`、`foundation.dart` 与 `package:konata_design_system/konata_design_system.dart` 导出原语。
- **三端横屏与交互规范**：
  - Windows / Android 平板 / Android 手机统一锁定纯横屏全屏视频舞台（Android 进入自动锁定 `landscapeLeft` / `landscapeRight`，退出或销毁自动恢复原方向）；
  - 顶部单层高通透毛玻璃长胶囊（挂载 `KonataDesktopWindowChromeScope` 无框窗口三键与拖拽区、规格标签、小窗/PiP、纯音频、详细信息、桌面外部接力与画面设置）；
  - 底部居中 `52px` 单层毛玻璃胶囊：顶边紧贴 `26px` 圆角切点连贯进度条（常态 `3.0px` / 悬停 `4.5px`）、圆心严格居中对齐轨道中心线的播放头圆点、顶边平齐（`y = 0`）内指圆角倒三角（`10×7.5px`）章节点与磁吸缩略图预览浮泡；
  - 缓冲和已播进度由画笔直接监听，章节标记在同一可见区间内复用。复用播放控制器时由舞台传入集数与版本标识，切换片源、时长归零或系统取消拖动时撤销未提交的进度；
  - 播放时仅控制栏可见、小窗布局或有片头片尾跳过窗口时持续观察原生位置。隐藏后横滑、暂停和统计面板按需读取有效时钟，观看计时与断点保存独立运行；
  - 底栏呼出自动按真实占高与约 `16dp` 呼吸空隙经 `VideoPlaybackController.updateHudSubtitleLift` 同步抬升 `libmpv` `sub-pos`，OSD 隐藏瞬间立即复原 `0.0` 且不干扰 ASS `\pos()`；
  - 触屏左侧防误触锁钮与右侧五类页签侧滑面板；手机横屏使用全部安全区高度，平板与桌面保留底部播控避让，内容独立滚动。画面比例和倍速复用 `KonataDropdown`，保留五种比例及九档预设倍速（含会话当前非预设值），调用原控制器；比例保持会话状态，默认倍速按原有偏好持久化。
- **状态分层**：`lib/src/data/` 与 `lib/src/state/` 保持零状态管理框架耦合，仅通过 `lib/src/providers.dart` 提供依赖装配与控制器生命周期管理；高频播放进度与悬浮小窗拖拽偏移直连叶子 `ValueNotifier`。主舞台与小窗共用 VideoHardwareSurface，由真实物理视口驱动 Windows 底层渲染和 Android SurfaceView；视口所有者隔离旧路由卸载与新路由显示。

- **会话退出契约**：原生解码会话与活跃引用立即释放；已关闭控制器的通知器由仍挂载的关联路由持有，最后一条路由退出后销毁，旧路由退场不影响新会话。

## 公开出口

- 清单与依赖：`featurePlayerVideoManifest`（`id: 'feature_player_video'`）、`FeaturePlayerVideoDependencies`、`featurePlayerVideoDependenciesProvider`、`videoPlaybackControllerProvider`、`activeVideoSessionManagerProvider`、`ActiveVideoSessionManager`。
- 自治配置与服务：`VideoPlaybackPreferences`（`playback_video` 命名空间切片）、`VideoPlaybackPreferencesStore`、`PipRecoveryStore`、`ShaderDiscoveryService`、`MpvThumbnailService`、`VideoBundleLoader`、`VideoWorkBundle`、`VideoLaunchRequest`。
- 控制器与页面组件：`VideoPlaybackController`、`EmbeddedVideoPage`、`EmbeddedVideoOverlays`、`VideoPlaybackCapsule`、`VideoTouchGestureLayer`、`VideoSideSheet`、`VideoProbeOverlay`、`VideoFloatingMiniPlayer`、`SettingsPlayersPanel`、`SettingsExternalToolsPanel`。

## 验证门禁

```powershell
dart run tool/verify.dart guard
dart run tool/verify.dart analyze packages/features/feature_player_video
dart run tool/verify.dart test packages/features/feature_player_video
pwsh -NoProfile -File scripts/check_comments.ps1
```

新配置默认启用字幕子集化，仅预授权内置 HTTPS 来源。用户主动请求时仍同时核对播放偏好和本机授权，保留已保存的关闭和撤权状态。

旧视频及画质偏好迁移由本包按类型化切片认领，严格校验旧值及字幕服务地址，不迁入外设授权或着色器本机路径；旧云端字幕开关不会重新授予上传权限。

- 字幕和音轨使用同一紧凑虚拟化选择器；超过六轨启用语言、轨道原名、格式本地检索和常用语言快捷筛选，维持播放器轨道 ID、外挂候选身份、原始顺序及当前选中状态。收起长清单即可直接访问既有播放设置，不改变自动选轨、字幕增强、输出或解码策略。
