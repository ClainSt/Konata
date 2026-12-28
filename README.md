<div align="center">

<img src="apps/konata/assets/brand/icons/android-round.png" alt="Konata 应用图标" width="104">

<h1>Konata</h1>

<p><strong>把收藏的动画，整理成自己的海报墙。</strong></p>

<p>Konata 是用 Flutter 开发的动画媒体库和播放器，支持 Windows 和 Android。<br>把本地、WebDAV 和 SMB 里的收藏放在一起，点开海报就能看正片、找特典、听 CD、翻画册。</p>

<p>
  <img src="https://img.shields.io/badge/Flutter-02569B?style=flat-square&logo=flutter&logoColor=white" alt="Flutter">
  <img src="https://img.shields.io/badge/Dart-0175C2?style=flat-square&logo=dart&logoColor=white" alt="Dart">
  <img src="https://img.shields.io/badge/License-GPL--3.0--or--later-blue?style=flat-square" alt="GPL-3.0-or-later">
</p>

<p>
  <a href="#功能">功能图览</a> ·
  <a href="#字幕字体子集化">字幕子集化</a> ·
  <a href="#字幕简繁转换">简繁转换</a> ·
  <a href="#平板与手机">平板与手机</a> ·
  <a href="#开始使用">开始使用</a> ·
  <a href="#从源码运行">从源码运行</a> ·
  <a href="#许可证与版权说明">许可证</a> ·
  <a href="CONTRIBUTING.md">参与贡献</a> ·
  <a href="https://github.com/ClainSt/Konata/issues">问题反馈</a>
</p>

</div>

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/library-light.webp">
  <img src="docs/screenshots/library-dark.webp" alt="Windows 媒体库，按海报浏览作品、年份、话数和多版本标记" width="100%">
</picture>

<p align="center">
  <a href="docs/screenshots/library-dark.webp">深色海报墙</a> ·
  <a href="docs/screenshots/library-light.webp">浅色海报墙</a>
</p>

## 开始使用

从 [GitHub Releases](https://github.com/ClainSt/Konata/releases/latest) 下载正式版。

- **Android ARM64** 下载 Android 版 APK。更新时直接覆盖安装，保留应用数据。
- **Windows x64** 解压 Windows 版 ZIP，运行 `Konata` 文件夹里的 `Konata.exe`。更新前完全退出程序，将压缩包解压到原 `Konata` 文件夹的上一级目录，合并文件夹并覆盖同名文件。若旧版放在其他目录，将压缩包内 `Konata` 的内容复制到原 `Konata.exe` 所在目录，保留原有数据文件夹。

1. 在「媒体源」添加本地文件夹、WebDAV 或 SMB 共享（如 `smb://主机/共享名`），在目录树中勾选要扫描的文件夹。
2. 扫描完成后，到「媒体库」按片名搜索或按年份筛选。遇到同名作品或多季合集，在「待复核」中确认作品和季度。
3. 打开海报，选择正片、特典、CD 或 Scan。下次可以从「播放记录」接着看。

Konata **只读访问媒体源**。在库内移除或合并作品不会删除源目录里的文件。

## 功能

### 正片、特典、CD 和扫图

打开一部 BDRip，既能按剧照选集，也能找到无字幕 OP、随碟原声和设定集。详情页按实际收录的文件显示各类资源的数量。

| 正片 · 《葬送的芙莉莲》 | 特典 · 《药屋少女的呢喃》 |
| :--- | :--- |
| ![展开正片列表，按剧照和集名选集](docs/screenshots/episodes.webp) | ![按类别浏览无字幕片头片尾、预告和花絮](docs/screenshots/extras.webp) |
| **CD · 《孤独摇滚！》** | **Scan · 《86-不存在的战区-》** |
| ![按专辑封面挑选随碟 CD](docs/screenshots/cd.webp) | ![按卷浏览封套、插画和设定资料](docs/screenshots/scans.webp) |

### 字幕字体子集化

外挂 ASS 指定的字体如果没有安装，播放器可能会用系统字体代替。Konata 可以通过 **FontInAss** 把字幕用到的字形嵌入一条新字幕轨，原始文件保持不变。

下图是《葬送的芙莉莲》第 1 话同一帧的中日双语字幕。上方两行使用系统回退字体，下方两行使用子集化后嵌入的字体。

![同一帧字幕对照，中文和日文从系统回退字体恢复到字幕指定的字形](docs/screenshots/subset-comparison.webp)

1. 在播放器的「字幕」面板选中外挂 ASS，点击「云端字库子集化」。
2. 处理成功后，播放器自动选中新轨。点击原来的字幕轨即可切回。

**新配置默认开启并授权内置服务 `https://font.anibt.net`。** 正常播放不会自动上传字幕。发起子集化时，Konata 会按需将字幕正文发送给所选服务。可在「设置 → 播放与解码」关闭功能或撤销授权。更换服务来源后，请确认地址并点击「本机授权」。也可以直接加载 `Fonts/`、`Fonts.zip` 或 ASS 自带的字体。

| 选中外挂 ASS | 自动选中子集化轨 |
| :--- | :--- |
| ![简日双语原轨与云端字库子集化按钮](docs/screenshots/subtitles.webp) | ![子集化轨和原轨同时保留，可切换对照](docs/screenshots/subset-track.webp) |

### 字幕简繁转换

在播放器的「字幕」面板选中外挂文本字幕，找到 **内存字幕增强（OpenCC）**，即可在「原文」「转简体」「转繁体」之间切换。转换在本机内存中完成，随时可以切回原文，原字幕文件保持不变。

看《葬送的芙莉莲》第 1 话 **01:03** 的同一帧。选「转繁体」后，「为、泪」变成「爲、淚」，仍然使用这句字幕指定的字体。再选「转简体」，就能看到「为、泪」。这句日文含有假名，三种模式下都保留原文。

![同一帧的子集化字幕，按原文、转繁体、转简体排列，下方是保持不变的日文行](docs/screenshots/opencc-comparison.webp)

**已选中云端子集轨时，也可以直接切换简繁。** Konata 从原始外挂字幕重新转换，按转换后的正文查找本次运行的缓存。没有匹配的缓存时，会把转换后的字幕正文发给已授权的原服务，重新提取所需字形。

有些字幕为简繁体分别配了同款字体。例如《孤独摇滚！》第 1 话 **22:17** 的片尾，简体手写字体里没有「腳、獨」。当 ASS 中的 CHS 和 CHT 样式排版相同、字体名简繁对应时，Konata 会选用字幕组指定的另一套字体，再提取所需字形。这样换成繁体后，中文仍是手写体，日文行也保留原样。

切换前，Konata 会按对白样式和行内字体指令检查内嵌字库。检测到缺字或子集化失败时，会保留当前字幕并提示原因。自带内嵌字体的 ASS 在本机处理。

<details>
<summary>哪些字幕能转换？</summary>

OpenCC 处理外挂文本字幕，保留 ASS 样式标签和绘图指令。含日文假名的片段会跳过，纯汉字片段可能随中文一起转换。PGS 等图形字幕不支持转换。检测到字形编码被混淆的子集字幕时，Konata 会跳过转换，避免破坏显示。

</details>

### 媒体源与合集整理

本地硬盘、WebDAV 和 SMB 共享可以放在同一个库里。按文件名或路径查找目录，勾选要导入的内容，忽略不需要的目录，后续通过增量扫描更新。

在媒体源卡片上点「健康检测」，可以快速核对代表性目录。支持分段读取时还会抽检一条视频的开头和结尾。点「核对全部视频」可逐目录比对已入库视频的路径和大小，随时可以取消。若媒体源未提供大小，只核对路径。检测会列出未返回的路径、同目录出现的新视频、大小变化或不可用的目录，全程不改库、不改观看进度。

如果扫描发现大量已知目录或视频突然消失，Konata 会暂停扫描，保留库记录和最近的健康快照。少量缺项单独复核，不会自动清库。

| 管理不同来源 | 一次勾选多个目录 |
| :--- | :--- |
| ![媒体源管理，列出 WebDAV、SMB 和本地收藏示例](docs/screenshots/sources.webp) | ![在远程目录树内选择多个文件夹进行扫描](docs/screenshots/folders.webp) |

Konata 会识别合集、跨集文件（如 `01-02`）和同集多版本。同一集可以选播不同版本，播放器会记住音轨和字幕偏好。多季作品可从详情页切换季或剧场版。遇到匹配偏差，可以手动绑定条目、拆分或合并文件归属，再锁定结果。

更换压制组时，尽量保留作品目录及季集编号。同目录的正片能逐集对应、复查确认新文件稳定且旧文件已不在时，会沿用原分集和播放进度。单部追更遇到换版和新增特典时，会在同一次刷新中处理。作品目录包含匹配的 TMDB 编号时，也支持同季同名正片换版并追加新集。遇到锁定的映射、跨集文件或多个候选时，保留原绑定。

同一目录内，若视频文件仅多了 ` (1)`、` - 副本` 或 ` - Copy` 等复制后缀且字节数相同，扫描会优先显示原名文件。副本不计为多版本，源文件保持原样。只有带后缀的文件时仍会收录。旧库已收录副本时，保留原件或只留下同集、同大小的已知副本都可以继续追更。健康检测会标明由副本核对通过的集数。手动锁定的记录仍会单独核对。

若播放在首帧前因原路径失效而中断，播放器会核对同目录下已绑定到同一集的副本。大小和已有文件标识相符时，最多尝试切换一次，并沿用原断点与播放或暂停状态。认证失败、权限不足或超时不会触发自动切换。

<details>
<summary>查看系列切换、手动匹配和艺术图选择</summary>

作品资料来自 TMDB、Bangumi 和 Fanart.tv。可以切换评分来源，逐项修改并锁定资料，分别选择海报、无字背景和透明标题徽标。

挑选海报、横版背景和视频抽帧时，缩略图会按原始比例显示整张图片。在「编辑封面海报」里选中一张，点击「查看完整海报」就能放大检查细节，关闭预览后可以继续挑选。

如果特别篇与正季共用一张自动匹配的横图，宽屏详情页会优先展示特别篇自己的正片剧照，加载失败时再用已保存的横图。手动选图并点击「应用选中图片」即可锁定背景。

| 切换系列成员 | 手动匹配作品与季度 |
| :--- | :--- |
| ![在系列列表中切换《葬送的芙莉莲》的季度](docs/screenshots/series.webp) | ![确认作品条目与季号](docs/screenshots/match.webp) |
| **选择无字横图** | **选择标题徽标** |
| ![对照多张背景图的构图和分辨率](docs/screenshots/backdrops.webp) | ![选择不同语言的透明标题徽标](docs/screenshots/logos.webp) |

</details>

### 视频播放与续播

内置 `libmpv` 播放器支持选集、章节跳转、音轨切换和字幕延迟调整。播放器会自动加载同目录的同名外挂字幕。收起播放器后，可以拖动悬浮小窗，边看边浏览媒体库。

![内置播放器，顶部显示集名和片源信息，底部为进度条和播放控制](docs/screenshots/player.webp)

| 跳过片头或片尾 | 从播放记录续看 |
| :--- | :--- |
| ![片头章节出现跳过 OP 按钮](docs/screenshots/skip-opening.webp) | ![按日期查看播放记录，展开作品选择续播位置](docs/screenshots/history.webp) |

开启自动跳过后，只有明确标明 OP、ED 的章节会自动跳过。根据时长推测的片段只显示手动跳过按钮，避免错过片尾之后的剧情。

Windows 用户还可以在「设置 → 外部调用」配置 **MPV 或 PotPlayer**，从内置播放器顶栏将当前播放进度交给外部播放器。接力期间，内置播放器保持暂停，播放记录以外部播放器回传的进度为准。可以切集或退出内置播放页。外部播放器退出后，点击内置播放键可从最后收到的进度继续。

### 听原声与翻画册

| CD 播放与同步歌词 | Scan 画册与缩略图导航 |
| :--- | :--- |
| ![播放 YOASOBI 的勇者，显示专辑封面与逐字歌词](docs/screenshots/music.webp) | ![在画册中查看角色设定图，底部胶片栏用于切换页面](docs/screenshots/scan-viewer.webp) |

- **音乐**支持整轨音频配合 `.cue` 分轨、无缝播放、内嵌或同目录封面、同步歌词和逐字歌词。Windows 可调用 foobar2000，配合 `foo_beefweb` 实现 WebDAV 分轨播放与进度回写。
- **画册**可按卷挑选图片、放大查看细节。浏览远程扫图时只缓存缩略图，按需读取原图。Windows 还可用系统看图工具打开本地原图。

### 平板与手机

Android 平板使用左侧导航，手机将导航放在底部。以《葬送的芙莉莲》为例，平板详情页展示横图，手机竖屏展示海报，两端都能进入同一部作品选集。

| 平板 · 海报墙 | 平板 · 作品详情 |
| :--- | :--- |
| ![Android 平板横屏海报墙和左侧导航](docs/screenshots/tablet-library.webp) | ![平板横屏的葬送的芙莉莲详情页](docs/screenshots/tablet-detail.webp) |

| 手机 · 海报墙 | 手机 · 作品详情 | 手机 · 选集 |
| :---: | :---: | :---: |
| ![手机竖屏海报墙和底部导航](docs/screenshots/phone-library.webp) | ![手机竖屏的葬送的芙莉莲详情页](docs/screenshots/phone-detail.webp) | ![展开手机正片列表选集](docs/screenshots/phone-episodes.webp) |

### 同步与备份

| WebDAV 按项同步 | Bangumi 追番进度 |
| :--- | :--- |
| ![WebDAV 可分别同步偏好设置、媒体库与整理元数据、观看进度与播放历史、歌词覆盖与时间轴偏移](docs/screenshots/sync.webp) | ![Bangumi 令牌绑定、追番进度同步策略与待重试队列](docs/screenshots/bangumi.webp) |

- **WebDAV** 按设备和数据类别同步，只传输变化的部分。凭据与本机绝对路径不参与同步。若服务器没有强 ETag，但能阻止同名文件被重复创建，新目录会自动逐版保存清单。请先升级所有同步设备，并保留目录中的历史清单。已有旧版清单缺少强 ETag 时，请保留原目录，在各设备上填写同一个新目录。
  如果服务器会把 HTTP 跳转到 HTTPS，请直接填写以 `https://` 开头的服务器地址。「测试连接」不会保存配置或执行同步，测试通过后请点「保存配置」。
- **Bangumi** 使用个人访问令牌（PAT）绑定账号，单集看完后排队上报进度。网络异常时会重试，令牌失效后可重新绑定。
- **自动备份** 启动、扫描和后台追更时会检查本机双库备份。最近 24 小时内有校验通过的副本就复用，移除媒体源、确认移除缺失条目或从备份恢复前会额外备份。保留最近三份通过校验的副本。Windows 版存放在 `userdata/auto-backups/`，包含同一批次的 `library.db` 和 `user_state.db`，请妥善保管。
  手动回滚前先退出 Konata，另存整个 `userdata`，核对所选目录的 `konata-backup.json` 校验值。在空的 `userdata/db` 目录内同时放入这一对数据库，避免混用旧的 WAL、SHM 文件。跨设备迁移请使用下方的 `.konata` 导出。
- **本地备份** 可将选定的数据导出为带 SHA-256 校验的 `.konata` 文件。在 Android 上恢复时，可直接从下载目录选择原文件，无需改名。应用会校验内容，确认恢复前可预览新增、更新和删除数量。恢复时发生 SQL 错误会回滚。两个数据库分别提交，提交期间若断电或进程中断，可能只写入一部分数据。
  大库的校验、合并和写入在后台进行，完成前请保持应用开启。备份会保留在线图片地址，本机自定义图片和缓存文件不会复制到其他设备。恢复后，如果主封面缺失或加载失败，媒体库会尝试同一作品的备用图，并保留原来的选图设置。
- **找回误合并的特典** 如果旧版恢复后少了同名同号的特典，选择仍保留这些特典的原始备份，勾选媒体库并使用「智能合并」。核对预览后确认恢复，无需清空现有媒体库。手动锁定的文件映射会保留。

> 配图使用 Konata 的界面组件和示例媒体库，海报与作品美术取自实际刮削结果。Android 截图来自平板和手机布局测试。简繁对照使用 Konata 的 OpenCC 转换结果，按各版正文从原配字体包在本机提取字形，再由 libass 渲染同一帧。字幕面板、媒体源地址和同步歌词均用于演示。

## 平台

- **Windows x64** 支持便携运行，Windows 11 可使用亚克力或云母材质。主题可选深色、浅色或跟随系统。
- **Android ARM64** 使用应用专属存储和 SAF 目录授权，支持系统画中画（PiP）。

<details>
<summary>查看播放内核、音频输出和媒体库的技术细节</summary>

- **应用入口**分别为 Windows 的 `apps/konata/lib/main.dart` 和 Android 的 `apps/konata/lib/main_android.dart`。
- **播放**支持 Windows D3D11 10-bit / HDR、`vo=gpu-next`、Android `SurfaceView`、`mpv.conf`、`input.conf` 与 GLSL 着色器。WebDAV 支持 Basic 和 Digest 认证。远程媒体可通过本地 `LocalStreamBridge` 流式读取，支持 HTTP Range 请求。
- **音频**支持 WASAPI 共享或独占模式。Android 14 及以上可向兼容的 USB DAC 请求逐位直通，实际输出取决于设备和系统。
- **进度**通过 `WatchedTracker` 合并实际观看的时间区间，减少拖动进度条或反复播放同一段对完播判断的影响。
- **刮削**结合 15 级集号提取、`MultiWorkSplitter` 合集拆分、`WorkMatcher` 多信号匹配和离线 Bangumi ↔ TMDB / TVDB 映射。支持代理、DoH、备用镜像和 Fanart 中继。
- **缓存**将作品图片分目录保存在 `photos/<作品名> [<workId>]/` 下。Scan 使用 360px WebP 缩略图，读取并发上限为本地 4、SMB 2、WebDAV 1。

</details>

## 从源码运行

Windows 采用纯绿色便携存储：全部业务数据落在程序同级目录（调试时为仓库根目录，均已在 `.gitignore` 中忽略），绝不写入 C 盘 `%APPDATA%`、`%LOCALAPPDATA%` 或系统 `%TEMP%`。

- `userdata/`：三库分治的 SQLite 数据库（`db/library.db` 媒体资产库、`db/user_state.db` 用户态库、按需惰性打开的 `db/cache.db` 缓存库）、DPAPI 加密凭据、配置与诊断日志；
- `photos/`：作品图片缓存（海报、背景、徽标、缩略图与扫图微缩图）；
- `cache/`：可随时清理的缓存，含 `tmp/` 临时文件与字幕暂存、`font_pool/` 字体池、`mpv_shader_cache/` 着色器缓存等。

Android 使用应用专属存储。

### 仓库结构

Konata v3 采用 Dart 原生 Pub Workspaces 多包结构，依赖严格单向，全仓不使用 `build_runner` 代码生成：

```text
apps/konata                 应用壳：Windows / Android 宿主装配与功能模块注册
packages/features/*         11 个功能模块（媒体库、详情、音视频播放、歌词、扫图、同步等）
packages/engines/*          4 个无界面纯 Dart 引擎（媒体源、刮削、播放、云盘）
packages/foundation/*       3 个底座包（契约、存储、设计系统）
packages/native_plugins/*   为绿色便携等需求修补的原生插件
```

开发规范见 [`AGENTS.md`](AGENTS.md)，各包职责与公开接口见各自目录下的 `PACKAGE.md`。

### 前置环境

- Flutter SDK（Dart `^3.12.2`）
- Windows：Visual Studio C++ 桌面开发组件与 CMake
- Android：Android SDK 与 JDK 17 环境
- 固化原生运行时（`mpv 0.42.0` + `FFmpeg 9.0.2`）：预编译二进制与完整交叉编译配方独立托管于 [ClainSt/Konata-Native](https://github.com/ClainSt/Konata-Native)，主仓仅保留经 SHA-256 锁定的 [`native/konata-native/*-manifest.json`](native/konata-native/)。首次克隆后运行 `dart run tool/fetch_native.dart` 即可自动拉取并完成全文件哈希校验（构建期也会二次校验，校验不符会自动中止）。

```sh
flutter pub get
dart run tool/fetch_native.dart
cd apps/konata
flutter run -d windows
```

如需 Fanart.tv 艺术图，可将根目录 `dart_defines.example.json` 复制为 `dart_defines.dev.json` 并填入密钥（已在 `.gitignore` 中忽略），运行时附加 `--dart-define-from-file=../../dart_defines.dev.json`；`verify.dart build` 会自动注入该文件。

构建与校验：

```sh
# 日常迭代：仅对改动及受影响的包执行 guard + analyze + test
dart run tool/verify.dart changed

# 阶段合入：串行执行 guard -> analyze -> test -> Windows Debug 构建
dart run tool/verify.dart all

# 在仓库根目录发布双端正式版，由密钥持有人在本机窗口输入签名密码
pwsh -NoProfile -File tool/build_dual_release.ps1

# 发布到 GitHub 后，流式核对双端公开下载，不保留下载副本
pwsh -NoProfile -File tool/build_dual_release.ps1 -VerifyPublished
```

双端正式版输出到仓库同级的 `Konata-builds`。脚本校验 Windows 压缩包、Android 签名和版本、两端调试符号后更新本机 `release/latest-build.json`，再按路径和 SHA-256 自动回收上一版安装包、两版验收目录中的下载副本及重复的 Android 正式构建包。历史符号单独归档。构建或本地校验失败时保留上一版。

单端构建可运行 `tool/build_windows_release.ps1` 或 `tool/build_signed_android.ps1`，均不清理双端交付目录。

## 许可证与版权说明

- 本项目原创源代码遵循 **GNU General Public License v3.0 or later（GPL-3.0-or-later）** 开源，协议全文见 [`LICENSE`](LICENSE)。
- **角色头像与品牌图标版权排除声明**：仓库内基于《幸运星》泉此方创作的二次创作头像与各平台应用图标（位于 `apps/konata/assets/brand/icons/`、`apps/konata/assets/icons/konata_icon.png`、`apps/konata/windows/runner/resources/app_icon.ico` 及 `apps/konata/android/app/src/main/res/mipmap-*`）**明确排除在 GPL-3.0-or-later 授权范围之外**，原角色著作权及相关权利归原权利方所有；任何衍生分发或分支项目均须自行移除或替换相关角色美术资产。
- **界面截图**中的动画画面、海报、标题徽标、唱片封面和歌词等素材归各自权利人所有，项目源码许可证不涵盖这些素材。
- 第三方源码、原生运行时（mpv / FFmpeg）、内置字体（Inter Variable / Noto Sans CJK SC）与开源数据集的完整授权及对应源码说明见 [`THIRD_PARTY_NOTICES`](THIRD_PARTY_NOTICES)。

## 致谢

- **界面与开发**：[Flutter](https://github.com/flutter/flutter) 与 Dart 跨平台生态。
- **音视频内核**：[mpv](https://github.com/mpv-player/mpv)、[FFmpeg](https://ffmpeg.org/)、[libplacebo](https://code.videolan.org/videolan/libplacebo) 与 [Media Kit](https://github.com/media-kit/media-kit)。
- **元数据与图集**：[Bangumi 番组计划](https://bgm.tv/)、[The Movie Database (TMDB)](https://www.themoviedb.org/)、[Fanart.tv](https://fanart.tv/) 与 [Wikidata](https://www.wikidata.org/)。
- **离线映射与名录**：[open-ani/bangumi-tmdb](https://github.com/open-ani/bangumi-tmdb)（CC BY 4.0）与 [filebot/data](https://github.com/filebot/data)（CC0 1.0）。
- **字幕简繁转换**的设计参考了 **waecy** 在 Anime 字幕论坛分享的 [ZSubTC 转换器](https://bbs.acgrip.com/thread-12882-1-1.html)。感谢作者分享字幕处理思路，也感谢 [OpenCC](https://github.com/BYVoid/OpenCC) 项目提供简繁字词映射表。
- **字幕与歌词生态**：[FontInAss](https://github.com/fontinass/fontinass)（云端字体子集化）、[LRCLIB](https://lrclib.net/) 与 [AMLL](https://github.com/Steve-xmh/amll-ttml-db) 歌词库。
