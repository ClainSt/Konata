# apps/konata

## 职责边界
- Konata v3 双端极薄应用壳（Composition Root），负责 Windows 桌面与 Android（手机/平板）原生宿主承载、显式 `FeatureManifest` 注册、跨端存储/安全存储桥接及应用启动引导。
- 不承载业务规则、数据访问细节或独立通用组件。

## 关键入口与组装模块
- `lib/main.dart`：Windows 桌面端与默认开发入口，仅委托 `bootstrap/windows_app.dart`。
- `lib/main_android.dart`：Android 专用裁剪入口，仅委托 `bootstrap/android_app.dart`，物理隔绝一切桌面插件依赖。
- `lib/bootstrap/app_bootstrap.dart`：双端根组件、外壳布局和界面生命周期；统一导出宿主上下文与导航接口。
- `lib/bootstrap/host_runtime_context.dart`：双端共享底座上下文初始化（三库分治 + 惰性 `cache.db`、`ScopedPrefsStore`、`DiagnosticLogStore`、`DomainEventBus`）、资源生命周期与顶层 Riverpod Provider 覆写。
- `lib/bootstrap/host_app_navigator.dart`：宿主强类型导航适配器，负责功能可用性、页面入栈、设置深链及播放器舞台切换。
- `lib/bootstrap/feature_registry.dart`：按字母序显式维护全仓 `FeatureManifest` 清单与 7 大扩展点平台过滤聚合器。
- `lib/bootstrap/host_storage_adapters.dart`：Windows 绿色便携根目录 / Android `ApplicationSupportDirectory` 桥接，以及 `flutter_secure_storage` 对 `SecureStoragePort` 的实现。
- `lib/bootstrap/windows_app.dart` / `lib/bootstrap/android_app.dart`：双端差异化宿主装配入口。
- Android `MainActivity` 负责原生宿主生命周期、画中画、音频及视频表面装配；`AndroidPlaybackWindowHost` 管理播放窗口，`AndroidScrollCaptureHost` 管理长截屏，`AndroidGrantedFolderHost` 管理授权目录只读访问，各自绑定并解除对应原生通道。

- 宿主共享 GuangYaSessionRegistry，通过现有 SecureStoragePort 管理本机云盘授权，使用独立只读网络传输并注册统一媒体源网关；启动不主动连接，退出统一关闭会话。

- 宿主并发退出共用同一释放过程；单个资源失败仍按既有依赖顺序释放其余资源，记录脱敏异常类型并在结束时保留首个异常。退出先关闭本地流桥，再释放共享 WebDAV 连接池、光鸭会话及 API 连接池；不新增常驻后台服务。
- 宿主初始化从调用起接管可释放的注入资源，分配成功即登记所有权；部分初始化失败与正常退出共用唯一释放顺序，回收已取得资源并保留原启动异常及堆栈，释放失败单独脱敏记录。
