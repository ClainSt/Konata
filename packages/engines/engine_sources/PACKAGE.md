# engine_sources

Konata v3 纯 Dart 媒体源访问、统一网络传输与本地回环流网桥引擎。

## 职责边界

- `SourceHealthBaseline` 按已知视频路径核对目录清单并支持首尾抽检。手动全量核对按目录串行读取，异常目录复读一次，返回路径和大小差异。扫描器用 `VideoCopies` 折叠同目录同大小的复制后缀文件，`ignoredCopies` 供缺项复核使用。断点与两代健康快照分开保存。

- **严格 0 Flutter、0 Riverpod、0 `build_runner` 依赖**，仅依赖 `konata_contracts` 与 `konata_storage`。
- 唯一公开出口：`package:engine_sources/engine_sources.dart`。
- 核心能力：
  - `SourcePathRules` 供扫描、刮削与播放共用目录识别规则，保留扫描和附属资源归类各自的分词边界。
  - 统一 `KonataHttpClient`（官方优先 + 备用自动容灾、DoH/SNI、系统/自定义代理、域名冷却、`PriorityHttpScheduler`；显式请求取消保留脱敏后的原类型，不触发瞬态重试、备用链路及域名阻断冷却）；
  - Local / WebDAV（Digest 认证与连接池）/ SMB（`smb_connect`）只读媒体源网关、凭据存储（基于 `SecureStoragePort`）、路径校验与 7 类错误归类；
  - 目录遍历扫描器 `DirectoryScanner`、断点快照与频控节流策略、外挂字幕匹配器 `SubtitleMatcher` 与单次扫描的批量字幕匹配器 `SubtitleBatchMatcher`。可注入完整集号、附属目录与显式 TMDB 编号规则；
  - `LocalStreamBridge` 本地 `127.0.0.1` 按需 HTTP 206 流网桥、滑动窗口预读器、虚拟 `.cue`/`.m3u8` 专辑目录；
  - `WorkDetailWarmupService` 详情页静默连接池与字幕目录预热服务。
- 媒体源严格只读，绝不向用户本地或远端媒体目录写入或删除任何物理文件。

- 云盘网关扩展按虚拟地址协议注入；扫描与快照透传字符串远端文件标识，缺失值保持未知。

- 媒体源密码仅在本机安全存储中绑定源标识、协议、地址与用户名。宿主核验当前连接身份后读取或迁移旧槽；编辑发布串行化，旧网关保留原会话凭据，新建旧身份网关拒绝访问。明确草稿密码与已存密码分离。
