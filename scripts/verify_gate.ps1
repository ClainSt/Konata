param(
    [ValidateSet('Baseline', 'Module', 'Full', 'Playback', 'WorkloadWindows', 'AndroidRuntime', 'AndroidProfileWorkload', 'AndroidSafInstrumented', 'WindowsSettingsRuntime', 'AndroidDetailEntryInstrumented', 'AndroidSettingsImeInstrumented', 'WindowsDetailManagementRuntime', 'AndroidScanBannerInstrumented', 'WindowsScanBannerRuntime', 'WindowsBangumiCoverRuntime', 'AndroidHistoryInstrumented', 'WindowsHistoryRuntime', 'AndroidLibraryInstrumented', 'WindowsLibraryRuntime', 'WindowsAudioTitleRuntime', 'AndroidAudioTitleInstrumented', 'WindowsLocalCueResumeRuntime', 'AndroidPictureInstrumented')][string]$Mode = 'Module',
    [string]$StageTag = 'work',
    [switch]$RunWorkload
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$root = Split-Path $PSScriptRoot -Parent
Set-Location $root
$utf8 = New-Object System.Text.UTF8Encoding($false)
$evidence = Join-Path $root '.agent-work/benchmarks'
[System.IO.Directory]::CreateDirectory($evidence) | Out-Null
if ($StageTag -notmatch '^[a-zA-Z0-9_-]+$') { throw '阶段标记包含非法字符' }

# 所有外部命令均显式检查退出码，任一步骤失败即阻断。
function Invoke-Checked([string]$Program, [string[]]$Arguments) {
    & $Program @Arguments
    if ($LASTEXITCODE -ne 0) { throw "验证失败：$Program $($Arguments -join ' ')，退出码 $LASTEXITCODE" }
}

# 只匹配完整包名，允许原有其他隔离验收包继续保留。
function Assert-AndroidAuditPackageInventory([string[]]$Packages, [string]$TestPackage) {
    foreach ($protected in @($TestPackage, 'com.anime.konata', 'com.anime.konata.debug')) {
        if ($Packages -contains "package:$protected") {
            throw "设备存在不可覆盖的包：$protected，禁止运行自动安装工具"
        }
    }
}

try {
    . (Join-Path $PSScriptRoot 'toolchain.ps1')
    $toolchain = Initialize-KonataToolchain -RepoRoot $root -Flutter
    # 普通模块迭代只运行实际改动的自动检查；独立专项及完整验收另行执行。
    if ($Mode -eq 'Module' -and !$RunWorkload) {
        Invoke-Checked $toolchain.Dart @('run', 'tool/verify.dart', 'changed')
        Invoke-Checked 'pwsh' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'scripts/check_comments.ps1')
        Write-Output '模块增量自动检查结束；不能替代计划列出的必需专项或完整验收。'
        exit 0
    }
    # 完整自动化门禁只检查源码与构建，真实负载必须通过显式模式启动。
    if ($Mode -eq 'Full' -and !$RunWorkload) {
        Invoke-Checked $toolchain.Dart @('run', 'tool/verify.dart', 'all')
        Invoke-Checked 'pwsh' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'scripts/check_comments.ps1')
        exit 0
    }
    Invoke-Checked $toolchain.Dart @('run', 'tool/verify.dart', 'guard')
    Invoke-Checked $toolchain.Dart @('run', 'tool/verify.dart', 'analyze')
    Invoke-Checked 'pwsh' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'scripts/check_comments.ps1')
    if ($Mode -eq 'WindowsLocalCueResumeRuntime') {
        $capture = Join-Path $evidence $StageTag
        if (Test-Path -LiteralPath $capture) { throw '本地分轨验收目录已存在' }
        $fixture = Join-Path $capture 'fixture'
        $cd = Join-Path $fixture 'CD'
        $null = New-Item -ItemType Directory -Path $cd -Force
        # 38秒静音PCM与三个CUE索引仅用于真实时钟与磁盘续播；不代表听感。
        $wave = [byte[]]::new(3648044)
        $header = [Convert]::FromHexString('5249464624AA370057415645666D7420100000000100010080BB000000770100020010006461746100AA3700')
        [Array]::Copy($header,$wave,$header.Length)
        [IO.File]::WriteAllBytes((Join-Path $cd '05.wav'),$wave)
        $cue = @(
            'FILE "05.wav" WAVE',
            '  TRACK 01 AUDIO',
            '    TITLE "Track 1"',
            '    INDEX 01 00:00:00',
            '  TRACK 02 AUDIO',
            '    TITLE "Track 2"',
            '    INDEX 01 00:05:00',
            '  TRACK 03 AUDIO',
            '    TITLE "Track 3"',
            '    INDEX 01 00:25:00'
        ) -join [char]10
        [IO.File]::WriteAllText((Join-Path $cd '05.cue'),$cue + [char]10,$utf8)
        $before = @(Get-ChildItem -LiteralPath $fixture -Recurse -File | Sort-Object FullName | ForEach-Object {
            [pscustomobject]@{path=$_.FullName.Substring($fixture.Length+1);bytes=$_.Length;sha256=(Get-FileHash -LiteralPath $_.FullName).Hash}
        })
        $before | ConvertTo-Json -Depth 3 | Set-Content "$capture/source-before.json" -Encoding utf8NoBOM
        $oldPhase = $env:KONATA_COLD_PHASE
        Push-Location (Join-Path $root 'apps/konata')
        try {
            foreach ($phase in 'writer','reader') {
                $env:KONATA_COLD_PHASE = $phase
                & $toolchain.Flutter @('test','integration_test/windows_local_cue_resume_test.dart','-d','windows',"--dart-define=KONATA_LOCAL_CUE_RESUME_FIXTURE=$fixture")
                $phaseExit = $LASTEXITCODE
                Set-Content "$capture/$phase.exit" $phaseExit -Encoding utf8NoBOM
                if ($phaseExit -ne 0) { throw "本地分轨 $phase 进程验收失败：$phaseExit" }
                if (!(Test-Path -LiteralPath "$capture/$phase.json" -PathType Leaf)) { throw "缺少 $phase 真实进程证据" }
                $after = @(Get-ChildItem -LiteralPath $fixture -Recurse -File | Sort-Object FullName | ForEach-Object {
                    [pscustomobject]@{path=$_.FullName.Substring($fixture.Length+1);bytes=$_.Length;sha256=(Get-FileHash -LiteralPath $_.FullName).Hash}
                })
                if (($before | ConvertTo-Json -Compress) -cne ($after | ConvertTo-Json -Compress)) { throw '本地音源文件发生变化' }
            }
        } finally {
            $env:KONATA_COLD_PHASE = $oldPhase
            Pop-Location
        }
        $writer = Get-Content "$capture/writer.json" -Raw | ConvertFrom-Json
        $reader = Get-Content "$capture/reader.json" -Raw | ConvertFrom-Json
        if ($writer.pid -eq $reader.pid -or $writer.id -ne $reader.id -or $writer.track -ne 2 -or $reader.track -ne 2 -or $writer.variant -ne $reader.variant -or $writer.relativeSeconds -ne $reader.relativeSeconds -or $reader.queueTracks -ne 3 -or $reader.nativeLater -le $reader.nativeStart) { throw '跨进程证据不一致' }
        $after | ConvertTo-Json -Depth 3 | Set-Content "$capture/source-after.json" -Encoding utf8NoBOM
        Write-Output "本地CUE跨进程恢复证据：$capture"
        exit 0
    }
    if ($Mode -eq 'WindowsSettingsRuntime') {
        $capture = Join-Path $evidence $StageTag
        if (Test-Path -LiteralPath $capture) { throw '原生设置验收证据目录已存在' }
        $null = New-Item -ItemType Directory -Path $capture
        Push-Location (Join-Path $root 'apps/konata')
        try {
            Invoke-Checked $toolchain.Flutter @('test', 'integration_test/windows_settings_runtime_test.dart', '-d', 'windows', "--dart-define=KONATA_SETTINGS_NATIVE_CAPTURE=$capture")
        } finally {
            Pop-Location
        }
        if (!(Test-Path -LiteralPath "$capture/settings-evidence.json")) { throw '缺少原生设置窗口验收证据' }
        exit 0
    }
    if ($Mode -eq 'WindowsDetailManagementRuntime') {
        $capture = Join-Path $evidence $StageTag
        if (Test-Path -LiteralPath $capture) { throw '原生详情管理验收证据目录已存在' }
        $null = New-Item -ItemType Directory -Path $capture
        Push-Location (Join-Path $root 'apps/konata')
        try {
            Invoke-Checked $toolchain.Flutter @('test', 'integration_test/windows_detail_management_runtime_test.dart', '-d', 'windows', "--dart-define=KONATA_DETAIL_MANAGEMENT_CAPTURE=$capture")
        } finally {
            Pop-Location
        }
        if (!(Test-Path -LiteralPath "$capture/detail-management-evidence.json")) { throw '缺少原生详情管理验收证据' }
        exit 0
    }
    if ($Mode -eq 'WindowsBangumiCoverRuntime') {
        $capture = Join-Path $evidence $StageTag
        if (Test-Path -LiteralPath $capture) { throw '公网封面验收证据目录已存在' }
        $null = New-Item -ItemType Directory -Path $capture
        Push-Location (Join-Path $root 'apps/konata')
        try {
            Invoke-Checked $toolchain.Flutter @('test', 'integration_test/windows_bangumi_cover_runtime_test.dart', '-d', 'windows', '--dart-define=KONATA_LIVE_BANGUMI_COVER=true', "--dart-define=KONATA_BANGUMI_COVER_CAPTURE=$capture")
        } finally { Pop-Location }
        $report = Get-Content -LiteralPath (Join-Path $capture 'bangumi-cover.json') -Raw -Encoding utf8 | ConvertFrom-Json
        if ($report.result -ne 'passed' -or $report.reference_api_status -ne 200 -or -not (Test-Path -LiteralPath (Join-Path $capture 'bangumi-cover.png') -PathType Leaf)) {
            throw '缺少成功的匿名条目、应用内解码或截图证据'
        }
        # 独立核对官方图与候选地址的完整图像字节；不写入原图，不让公开镜像冒充官方直连。
        $official = [uri]$report.reference_cover
        $chosen = [uri]$report.candidate_url
        if ($report.controller_subject -ne 1606 -or $official.Host -notin @('lain.bgm.tv','lain.bangumi.tv','lain.chii.in') -or
            $chosen.Host -notin @($official.Host,'lain.bgm.lat') -or $chosen.AbsolutePath -cne $official.AbsolutePath -or
            $official.AbsolutePath -cnotmatch '^/pic/cover/[A-Za-z0-9_./-]+$') { throw '公开候选与官方条目不一致' }
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $false
        $handler.UseCookies = $false
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.MaxResponseContentBufferSize = 4194304
        $client.Timeout = [TimeSpan]::FromSeconds(18)
        $client.DefaultRequestHeaders.UserAgent.ParseAdd('ClainSt/Konata (+https://github.com/ClainSt/Konata)')
        $proof = [ordered]@{ passed = $false; addresses = [ordered]@{} }
        try {
            foreach ($uri in @($official,$chosen)) {
                if ($uri.Scheme -ne 'https' -or !$uri.IsDefaultPort -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) { throw '验收仅接受无凭据的公开 HTTPS 地址' }
                if ($proof.addresses.Contains($uri.AbsoluteUri)) { continue }
                $row = [ordered]@{}
                $proof.addresses[$uri.AbsoluteUri] = $row
                $response = $client.GetAsync($uri).GetAwaiter().GetResult()
                try {
                    $row.status = [int]$response.StatusCode
                    $row.type = $response.Content.Headers.ContentType.MediaType
                    if ($row.status -ne 200 -or $row.type -notlike 'image/*') { throw '公网图源未返回有效图片响应' }
                    $bytes = $response.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
                    if ($bytes.Length -le 0) { throw '公网图像响应为空' }
                    $row.bytes = $bytes.Length
                    $row.sha256 = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes))
                } finally { $response.Dispose() }
            }
            $proof.passed = $proof.addresses[$official.AbsoluteUri].sha256 -ceq $proof.addresses[$chosen.AbsoluteUri].sha256
            if (!$proof.passed) { throw '公开候选与官方图像内容哈希不一致' }
        } finally {
            $client.Dispose()
            $proof | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $capture 'bangumi-cover-content.json') -Encoding utf8NoBOM
        }
        exit 0
    }
    $visualWindows = @{
        WindowsScanBannerRuntime = @('scan_banner_runtime_test.dart','KONATA_SCAN_BANNER_CAPTURE','scan-banner')
        WindowsHistoryRuntime = @('history_runtime_test.dart','KONATA_HISTORY_CAPTURE','history')
        WindowsLibraryRuntime = @('library_runtime_test.dart','KONATA_LIBRARY_CAPTURE','library')
        WindowsAudioTitleRuntime = @('audio_title_runtime_test.dart','KONATA_AUDIO_TITLE_CAPTURE','audio-title')
    }
    if ($visualWindows.ContainsKey($Mode)) {
        $target,$define,$prefix = $visualWindows[$Mode]
        $capture = Join-Path $evidence $StageTag
        if (Test-Path -LiteralPath $capture) { throw '真实窗口验收证据目录已存在' }
        $null = New-Item -ItemType Directory -Path $capture
        Push-Location (Join-Path $root 'apps/konata')
        try {
            Invoke-Checked $toolchain.Flutter @('test', "integration_test/$target", '-d', 'windows', "--dart-define=$define=$capture")
        } finally { Pop-Location }
        if (!(Test-Path -LiteralPath "$capture/$prefix-evidence.json")) { throw '缺少真实窗口验收证据' }
        exit 0
    }
    if ($Mode -eq 'WorkloadWindows') {
        Invoke-Checked 'pwsh' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'scripts/workload_hook.ps1', '-StageTag', $StageTag, '-WindowsOnly')
        exit 0
    }
    if ($Mode -eq 'AndroidProfileWorkload') {
        Invoke-Checked 'pwsh' @('-NoProfile', '-File', 'scripts/android_profile_workload.ps1', '-StageTag', $StageTag)
        exit 0
    }
    $instrumentedModes = @{
        AndroidDetailEntryInstrumented = @('-DetailEntry')
        AndroidSettingsImeInstrumented = @('-SettingsIme')
        AndroidScanBannerInstrumented = @('-ScanBanner')
        AndroidHistoryInstrumented = @('-History')
        AndroidLibraryInstrumented = @('-Library')
        AndroidAudioTitleInstrumented = @('-AudioTitle')
        AndroidPictureInstrumented = @('-Picture')
        AndroidSafInstrumented = @()
    }
    if ($instrumentedModes.ContainsKey($Mode)) {
        $arguments = @('-NoProfile', '-File', 'scripts/android_saf_instrumented.ps1') + $instrumentedModes[$Mode] + @('-StageTag', $StageTag)
        Invoke-Checked 'pwsh' $arguments
        exit 0
    }
    if ($Mode -eq 'AndroidRuntime') {
        $serial = $env:KONATA_ANDROID_AUDIT_DEVICE
        if ([string]::IsNullOrWhiteSpace($serial)) { throw '缺少独立真机验收设备序列号' }
        $androidTools = Initialize-KonataToolchain -RepoRoot $root -Android -Java
        $adb = $androidTools.Adb
        $package = 'com.anime.konata.android_audit.validation'
        # Flutter 测试工具的自动清理可能指向基础包名或默认调试包，而不是实际隔离包。
        # 包管理器的已知包清单包含其他用户可能保留的安装，无法确认隔离时一律拒绝运行。
        $before = @(& $adb -s $serial shell pm list packages -u com.anime.konata)
        if ($LASTEXITCODE -ne 0) { throw 'Android 设备探测失败' }
        Assert-AndroidAuditPackageInventory -Packages $before -TestPackage $package
        $credentialProcessAudit = $env:KONATA_CREDENTIAL_PROCESS_AUDIT -eq 'true'
        $dualWalCrashAudit = $env:KONATA_DUAL_WAL_CRASH_AUDIT -eq 'true'
        if ($dualWalCrashAudit -and $credentialProcessAudit) { throw '独立进程验收模式互斥' }
        $storageAudit = $env:KONATA_STORAGE_AUDIT -eq 'true' -or $credentialProcessAudit -or $dualWalCrashAudit
        $notificationArtworkAudit = $env:KONATA_NOTIFICATION_ARTWORK_AUDIT -eq 'true'
        $detailAudit = $env:KONATA_DETAIL_AUDIT -eq 'true'
        $scanContrastAudit = $env:KONATA_SCAN_CONTRAST_AUDIT -eq 'true'
        $coldFilmstripAudit = $env:KONATA_COLD_FILMSTRIP_AUDIT -eq 'true'
        if (($scanContrastAudit -or $coldFilmstripAudit) -and !$detailAudit) { throw '扫图对比度验收必须启用详情验收' }
        if ($scanContrastAudit -and $coldFilmstripAudit) { throw '扫图定向验收模式互斥' }
        $multitrackAudit = $env:KONATA_MULTITRACK_AUDIT -eq 'true'
        $pipDismissAudit = $env:KONATA_PIP_DISMISS_AUDIT -eq 'true'
        $realAudioAudit = $env:KONATA_REAL_WEBDAV_AUDIO_LIFECYCLE -eq 'true'
        $realVideoAudit = $env:KONATA_REAL_WEBDAV_LIFECYCLE -eq 'true'
        $realResilience = $env:KONATA_REAL_WEBDAV_RESILIENCE -eq 'true'
        if ($realResilience -and !$realVideoAudit) { throw '真实传输韧性验收必须使用视频生命周期模式' }
        if ($realAudioAudit -and $realVideoAudit) { throw '真实远程音频与视频生命周期模式互斥' }
        $realLifecycleAudit = $realVideoAudit -or $realAudioAudit
        $realWebdavAudit = $env:KONATA_REAL_WEBDAV_FUNCTION -eq 'true' -or $realLifecycleAudit
        if ($realLifecycleAudit -and $env:KONATA_REAL_WEBDAV_FUNCTION -eq 'true') { throw '真实远程功能与生命周期模式互斥' }
        if (@($storageAudit, $detailAudit, $multitrackAudit, $notificationArtworkAudit, $pipDismissAudit, $realWebdavAudit).Where({ $_ }).Count -gt 1) {
            throw '存储、详情和多轨验收不可同时启用'
        }
        $notificationVisualAudit = $env:KONATA_NOTIFICATION_VISUAL_AUDIT -eq 'true'
        if ($notificationVisualAudit -and !$notificationArtworkAudit) { throw '通知视觉验收必须启用通知封面验收' }
        $needReverse = !$realWebdavAudit -and !$storageAudit -and (!$notificationArtworkAudit -or $notificationVisualAudit)
        $realDavUri = $null
        $realDavPort = 48764
        $davMapped = $false
        $davMappingsBefore = @()
        if ($realWebdavAudit) {
            if (![Uri]::TryCreate($env:KONATA_REAL_WEBDAV, [UriKind]::Absolute, [ref]$realDavUri) -or $realDavUri.Scheme -ne 'http' -or $realDavUri.Host -ne '127.0.0.1' -or $realDavUri.UserInfo -or $realDavUri.Query -or $realDavUri.Fragment -or [string]::IsNullOrWhiteSpace($env:KONATA_REAL_WEBDAV_SCAN_ROOT)) {
                throw '真实远程验收仅接受宿主回环地址及明确作品目录'
            }
            $davMappingsBefore = @(& $adb -s $serial reverse --list | Where-Object { $_.Trim() })
            if ($LASTEXITCODE -ne 0 -or ($davMappingsBefore -match "tcp:$realDavPort(?:\s|$)")) { throw '真实远程隔离端口不可用' }
        }
        $nightBefore = $null
        $nightSettingsBefore = @{}
        if ($notificationVisualAudit) {
            # 仅接受能够准确恢复的自动、浅色和深色模式；自定义计划不进入验收。
            $modeText = (& $adb -s $serial shell cmd uimode night | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or $modeText -notmatch '^Night mode: (auto|no|yes)$') { throw '无法保全原始系统主题模式' }
            $nightBefore = $Matches[1]
            foreach ($key in @('ui_night_mode','ui_night_mode_custom_type','dark_theme_custom_start_time','dark_theme_custom_end_time')) {
                $value = (& $adb -s $serial shell settings get secure $key | Out-String).Trim()
                if ($LASTEXITCODE -ne 0 -or $value -notmatch '^(null|-?[0-9]+)$') { throw '无法保全主题持久设置' }
                $nightSettingsBefore[$key] = $value
            }
        }
        if ($needReverse) {
            $mappings = @(& $adb -s $serial reverse --list)
            if ($LASTEXITCODE -ne 0 -or ($mappings -match 'tcp:48763')) { throw '隔离回环端口不可用' }
        }
        $rotationBefore = $null
        if ($scanContrastAudit -or $coldFilmstripAudit -or $pipDismissAudit) {
            $rotationMode = (& $adb -s $serial shell wm user-rotation | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or $rotationMode -notmatch '^(free|lock [0-3])$') { throw '无法确定原始旋转模式' }
            $userRotation = (& $adb -s $serial shell settings get system user_rotation | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or $userRotation -notmatch '^[0-3]$') { throw '无法确定原始用户旋转值' }
            $accelerometer = (& $adb -s $serial shell settings get system accelerometer_rotation | Out-String).Trim()
            if ($LASTEXITCODE -ne 0 -or $accelerometer -notmatch '^[01]$') { throw '无法确定原始自动旋转值' }
            $rotationBefore = @($rotationMode, $userRotation, $accelerometer)
        }
        $previousIsolated = $env:KONATA_ISOLATED_VALIDATION
        $mapped = $false
        $pushed = $false
        $primaryFailure = $null
        $cleanupFailures = [System.Collections.Generic.List[string]]::new()
        try {
            if ($needReverse) {
                Invoke-Checked $adb @('-s', $serial, 'reverse', 'tcp:48763', 'tcp:48763')
                $mapped = $true
            }
            if ($realWebdavAudit) {
                Invoke-Checked $adb @('-s', $serial, 'reverse', '--no-rebind', "tcp:$realDavPort", "tcp:$($realDavUri.Port)")
                $davMapped = $true
            }
            $env:KONATA_ISOLATED_VALIDATION = '1'
            Push-Location (Join-Path $root 'apps/konata')
            $pushed = $true
            $androidTest = if ($realLifecycleAudit) {
                'integration_test/windows_real_local_lifecycle_test.dart'
            } elseif ($realWebdavAudit) {
                'integration_test/playback_real_source_benchmark_test.dart'
            } elseif ($credentialProcessAudit) {
                'integration_test/android_credential_process_test.dart'
            } elseif ($dualWalCrashAudit) {
                'integration_test/android_dual_wal_crash_test.dart'
            } elseif ($storageAudit) {
                'integration_test/android_storage_runtime_test.dart'
            } elseif ($detailAudit) {
                'integration_test/android_detail_runtime_test.dart'
            } elseif ($notificationArtworkAudit) {
                'integration_test/android_notification_artwork_test.dart'
            } elseif ($multitrackAudit) {
                'integration_test/android_multitrack_runtime_test.dart'
            } else {
                'integration_test/android_playback_runtime_test.dart'
            }
            $arguments = @('test',$androidTest,'-d',$serial,'--dart-define=KONATA_LANE=android_audit')
            if ($credentialProcessAudit) {
                $libraryUri = ([Uri]::new((Resolve-Path $androidTest).Path)).AbsoluteUri
                $arguments += "--dart-define=KONATA_CREDENTIAL_PROCESS_LIBRARY=$libraryUri"
            }
            if ($dualWalCrashAudit) {
                $libraryUri = ([Uri]::new((Resolve-Path $androidTest).Path)).AbsoluteUri
                $arguments += "--dart-define=KONATA_DUAL_WAL_CRASH_LIBRARY=$libraryUri"
            }
            if ($scanContrastAudit) { $arguments += '--dart-define=KONATA_SCAN_CONTRAST_AUDIT=true' }
            if ($coldFilmstripAudit) { $arguments += '--dart-define=KONATA_COLD_FILMSTRIP_AUDIT=true' }
            if ($needReverse) { $arguments += '--dart-define=KONATA_ANDROID_AUDIT_URL=http://127.0.0.1:48763' }
            if ($notificationVisualAudit) { $arguments += '--dart-define=KONATA_NOTIFICATION_VISUAL_AUDIT=true' }
            if ($pipDismissAudit) { $arguments += '--dart-define=KONATA_PIP_DISMISS_AUDIT=true' }
            if ($realWebdavAudit) {
                $deviceDav = [UriBuilder]::new($realDavUri)
                $deviceDav.Port = $realDavPort
                $arguments += @("--dart-define=KONATA_REAL_WEBDAV=$($deviceDav.Uri.AbsoluteUri)", "--dart-define=KONATA_REAL_WEBDAV_SCAN_ROOT=$env:KONATA_REAL_WEBDAV_SCAN_ROOT")
                if ($realAudioAudit) {
                    $arguments += '--dart-define=KONATA_REAL_WEBDAV_AUDIO_LIFECYCLE=true'
                } elseif ($realVideoAudit) {
                    $arguments += '--dart-define=KONATA_REAL_WEBDAV_LIFECYCLE=true'
                    if ($realResilience) { $arguments += '--dart-define=KONATA_REAL_WEBDAV_RESILIENCE=true' }
                } else {
                    $arguments += @('--dart-define=KONATA_REAL_WEBDAV_FUNCTION=true', '--dart-define=KONATA_REAL_ROUNDS=1', '--dart-define=KONATA_REAL_ASSETS=true')
                }
            }
            Invoke-Checked $toolchain.Flutter $arguments
        } catch {
            $primaryFailure = $_
        } finally {
            if ($pushed) { Pop-Location }
            $env:KONATA_ISOLATED_VALIDATION = $previousIsolated
            if ($mapped) {
                & $adb -s $serial reverse --remove tcp:48763
                if ($LASTEXITCODE -ne 0) { $cleanupFailures.Add('隔离回环端口清理失败') }
            }
            if ($davMapped) {
                $currentDavMappings = @(& $adb -s $serial reverse --list | Where-Object { $_.Trim() })
                if ($LASTEXITCODE -ne 0) {
                    $cleanupFailures.Add('无法核验真实远程隔离映射')
                } else {
                    $own = @($currentDavMappings | Where-Object { $_ -match "\btcp:$realDavPort\s+tcp:$($realDavUri.Port)\s*$" })
                    if ($own.Count -ne 1) {
                        $cleanupFailures.Add('真实远程隔离映射归属发生变化')
                    } else {
                        & $adb -s $serial reverse --remove "tcp:$realDavPort"
                        if ($LASTEXITCODE -ne 0) { $cleanupFailures.Add('真实远程隔离映射清理失败') }
                    }
                    $davMappingsAfter = @(& $adb -s $serial reverse --list | Where-Object { $_.Trim() })
                    if ($LASTEXITCODE -ne 0 -or (($davMappingsBefore | Sort-Object) -join '|') -ne (($davMappingsAfter | Sort-Object) -join '|')) {
                        $cleanupFailures.Add('真实远程验收原始映射未恢复')
                    } else {
                        Write-Output '真实远程验收原始端口映射已恢复'
                    }
                }
            }
            $installed = @(& $adb -s $serial shell pm list packages $package)
            if ($LASTEXITCODE -ne 0) {
                $cleanupFailures.Add('无法核验隔离测试包安装状态')
            } elseif ($installed -contains "package:$package") {
                & $adb -s $serial uninstall $package
                if ($LASTEXITCODE -ne 0) { $cleanupFailures.Add('隔离测试包清理失败') }
            }
            if ($null -ne $rotationBefore) {
                try {
                    $rotationNow = (& $adb -s $serial shell wm user-rotation | Out-String).Trim()
                    if ($LASTEXITCODE -ne 0) { throw '无法读取当前旋转模式' }
                    if ($rotationNow -ne $rotationBefore[0]) {
                        if ($rotationBefore[0] -eq 'free') {
                            Invoke-Checked $adb @('-s', $serial, 'shell', 'wm', 'user-rotation', 'free')
                        } else {
                            Invoke-Checked $adb @('-s', $serial, 'shell', 'wm', 'user-rotation', 'lock', $rotationBefore[0].Substring(5))
                        }
                    }
                    $userNow = (& $adb -s $serial shell settings get system user_rotation | Out-String).Trim()
                    if ($LASTEXITCODE -ne 0) { throw '无法读取当前用户旋转值' }
                    if ($userNow -ne $rotationBefore[1]) {
                        Invoke-Checked $adb @('-s', $serial, 'shell', 'settings', 'put', 'system', 'user_rotation', $rotationBefore[1])
                    }
                    $restoredMode = (& $adb -s $serial shell wm user-rotation | Out-String).Trim()
                    if ($LASTEXITCODE -ne 0) { throw '无法复核旋转模式' }
                    $user = (& $adb -s $serial shell settings get system user_rotation | Out-String).Trim()
                    if ($LASTEXITCODE -ne 0) { throw '无法复核用户旋转值' }
                    $auto = (& $adb -s $serial shell settings get system accelerometer_rotation | Out-String).Trim()
                    if ($LASTEXITCODE -ne 0 -or $restoredMode -ne $rotationBefore[0] -or $user -ne $rotationBefore[1] -or $auto -ne $rotationBefore[2]) {
                        throw '旋转设置未恢复原值'
                    }
                    Write-Output '扫图对比度验收：原始旋转设置已恢复'
                } catch {
                    $cleanupFailures.Add("旋转设置清理失败：$($_.Exception.Message)")
                }
            }
            if ($null -ne $nightBefore) {
                try {
                    Invoke-Checked $adb @('-s', $serial, 'shell', 'cmd', 'uimode', 'night', $nightBefore)
                    foreach ($key in $nightSettingsBefore.Keys) {
                        $value = (& $adb -s $serial shell settings get secure $key | Out-String).Trim()
                        if ($LASTEXITCODE -ne 0) { throw '无法复核主题持久设置' }
                        if ($value -ne $nightSettingsBefore[$key]) {
                            if ($nightSettingsBefore[$key] -eq 'null') {
                                Invoke-Checked $adb @('-s', $serial, 'shell', 'settings', 'delete', 'secure', $key)
                            } else {
                                Invoke-Checked $adb @('-s', $serial, 'shell', 'settings', 'put', 'secure', $key, $nightSettingsBefore[$key])
                            }
                        }
                    }
                    $restoredNight = (& $adb -s $serial shell cmd uimode night | Out-String).Trim()
                    if ($LASTEXITCODE -ne 0 -or $restoredNight -ne "Night mode: $nightBefore") { throw '系统主题模式未恢复' }
                    foreach ($key in $nightSettingsBefore.Keys) {
                        $value = (& $adb -s $serial shell settings get secure $key | Out-String).Trim()
                        if ($LASTEXITCODE -ne 0 -or $value -ne $nightSettingsBefore[$key]) { throw '主题持久设置未恢复' }
                    }
                    Write-Output '通知视觉验收：原系统主题模式及持久设置已恢复'
                } catch {
                    $cleanupFailures.Add("主题恢复失败：$($_.Exception.Message)")
                }
            }
            $after = @(& $adb -s $serial shell pm list packages -u com.anime.konata)
            if ($LASTEXITCODE -ne 0 -or (($before | Sort-Object) -join '|') -ne (($after | Sort-Object) -join '|')) {
                $cleanupFailures.Add('设备原有包清单发生变化或无法核验')
            }
        }
        if ($cleanupFailures.Count -gt 0) {
            if ($null -ne $primaryFailure) { [Console]::Error.WriteLine($primaryFailure) }
            throw ($cleanupFailures -join '；')
        }
        if ($null -ne $primaryFailure) { throw $primaryFailure }
        exit 0
    }
    if ($Mode -eq 'Playback') {
        $realAudioAudit = $env:KONATA_REAL_WEBDAV_AUDIO_LIFECYCLE -eq 'true'
        $realVideoAudit = $env:KONATA_REAL_WEBDAV_LIFECYCLE -eq 'true'
        $realResilience = $env:KONATA_REAL_WEBDAV_RESILIENCE -eq 'true'
        if ($realResilience -and !$realVideoAudit) { throw '真实传输韧性验收必须使用视频生命周期模式' }
        if ($realAudioAudit -and $realVideoAudit) { throw '真实远程音频与视频生命周期模式互斥' }
        if ($realAudioAudit -or $realVideoAudit) {
            if ($env:KONATA_REAL_WEBDAV_FUNCTION -eq 'true' -or $env:KONATA_DETAIL_AUDIT -eq 'true' -or $env:KONATA_MULTITRACK_AUDIT -eq 'true' -or ![string]::IsNullOrWhiteSpace($env:KONATA_LOCAL_LIFECYCLE_ROOT)) { throw '真实远程生命周期与其他播放模式互斥' }
            $uri = $null
            if (![Uri]::TryCreate($env:KONATA_REAL_WEBDAV, [UriKind]::Absolute, [ref]$uri) -or $uri.Scheme -ne 'http' -or $uri.Host -ne '127.0.0.1' -or $uri.UserInfo -or $uri.Query -or $uri.Fragment -or [string]::IsNullOrWhiteSpace($env:KONATA_REAL_WEBDAV_SCAN_ROOT)) { throw '真实远程生命周期缺少回环媒体源或作品目录' }
            Push-Location (Join-Path $root 'apps/konata')
            try {
                $lifecycleDefine = if ($realAudioAudit) { '--dart-define=KONATA_REAL_WEBDAV_AUDIO_LIFECYCLE=true' } else { '--dart-define=KONATA_REAL_WEBDAV_LIFECYCLE=true' }
                $lifecycleArgs = @('test', 'integration_test/windows_real_local_lifecycle_test.dart', '-d', 'windows', $lifecycleDefine, "--dart-define=KONATA_REAL_WEBDAV=$env:KONATA_REAL_WEBDAV", "--dart-define=KONATA_REAL_WEBDAV_SCAN_ROOT=$env:KONATA_REAL_WEBDAV_SCAN_ROOT")
                if ($realResilience) { $lifecycleArgs += '--dart-define=KONATA_REAL_WEBDAV_RESILIENCE=true' }
                Invoke-Checked $toolchain.Flutter $lifecycleArgs
            } finally {
                Pop-Location
            }
            exit 0
        }
        if ($env:KONATA_REAL_WEBDAV_FUNCTION -eq 'true') {
            if ([string]::IsNullOrWhiteSpace($env:KONATA_REAL_WEBDAV) -or [string]::IsNullOrWhiteSpace($env:KONATA_REAL_WEBDAV_SCAN_ROOT)) {
                throw '真实远程功能验收缺少只读媒体源或作品目录'
            }
            if ($env:KONATA_DETAIL_AUDIT -eq 'true' -or $env:KONATA_MULTITRACK_AUDIT -eq 'true' -or ![string]::IsNullOrWhiteSpace($env:KONATA_LOCAL_LIFECYCLE_ROOT)) {
                throw '真实远程功能验收与其他播放模式互斥'
            }
            Push-Location (Join-Path $root 'apps/konata')
            try {
                Invoke-Checked $toolchain.Flutter @('test', 'integration_test/playback_real_source_benchmark_test.dart', '-d', 'windows', '--dart-define=KONATA_REAL_WEBDAV_FUNCTION=true', '--dart-define=KONATA_REAL_ROUNDS=1', '--dart-define=KONATA_REAL_ASSETS=true', "--dart-define=KONATA_REAL_WEBDAV=$env:KONATA_REAL_WEBDAV", "--dart-define=KONATA_REAL_WEBDAV_SCAN_ROOT=$env:KONATA_REAL_WEBDAV_SCAN_ROOT")
            } finally {
                Pop-Location
            }
            exit 0
        }
        $realLocalRoot = $env:KONATA_LOCAL_LIFECYCLE_ROOT
        if (![string]::IsNullOrWhiteSpace($realLocalRoot)) {
            if (!(Test-Path -LiteralPath $realLocalRoot -PathType Container)) {
                throw '真实本地媒体验收目录不可访问'
            }
            if ($env:KONATA_DETAIL_AUDIT -eq 'true' -or $env:KONATA_MULTITRACK_AUDIT -eq 'true') {
                throw '真实本地生命周期验收与其他播放模式互斥'
            }
            Push-Location (Join-Path $root 'apps/konata')
            try {
                Invoke-Checked $toolchain.Flutter @('test', 'integration_test/windows_real_local_lifecycle_test.dart', '-d', 'windows', "--dart-define=KONATA_LOCAL_LIFECYCLE_ROOT=$realLocalRoot")
            } finally {
                Pop-Location
            }
            exit 0
        }
        $fixture = $env:KONATA_PLAYBACK_FIXTURE
        if ([string]::IsNullOrWhiteSpace($fixture) -or !(Test-Path -LiteralPath $fixture -PathType Container)) {
            throw '需要通过 KONATA_PLAYBACK_FIXTURE 指定独立合成媒体目录'
        }
        Push-Location (Join-Path $root 'apps/konata')
        try {
            $pipeline = if ([string]::IsNullOrWhiteSpace($env:KONATA_PLAYBACK_PIPELINE)) { 'texture_fallback' } else { $env:KONATA_PLAYBACK_PIPELINE }
            if ($pipeline -notin @('texture_fallback','comp_10bit','comp_fp16','gpu_next')) { throw '未知测试渲染后端' }
            if ($env:KONATA_DETAIL_AUDIT -eq 'true' -and $env:KONATA_MULTITRACK_AUDIT -eq 'true') {
                throw '详情和多轨验收不可同时启用'
            }
            $integrationTest = if ($env:KONATA_DETAIL_AUDIT -eq 'true') {
                'integration_test/detail_runtime_test.dart'
            } elseif ($env:KONATA_MULTITRACK_AUDIT -eq 'true') {
                'integration_test/multitrack_runtime_test.dart'
            } else {
                'integration_test/playback_runtime_test.dart'
            }
            Invoke-Checked $toolchain.Flutter @('test', $integrationTest, '-d', 'windows', "--dart-define=KONATA_PLAYBACK_FIXTURE=$fixture", "--dart-define=KONATA_PLAYBACK_PIPELINE=$pipeline", "--dart-define=KONATA_PLAYBACK_EXPECT_HDR=$(([string]($env:KONATA_PLAYBACK_EXPECT_HDR -eq 'true')).ToLowerInvariant())", "--dart-define=KONATA_PLAYBACK_CAPTURE_SCRIPT=$env:KONATA_PLAYBACK_CAPTURE_SCRIPT", "--dart-define=KONATA_PLAYBACK_DOCK_SCRIPT=$env:KONATA_PLAYBACK_DOCK_SCRIPT", "--dart-define=KONATA_PLAYBACK_WEBDAV=$(([string]($env:KONATA_PLAYBACK_WEBDAV -eq 'true')).ToLowerInvariant())")
        } finally {
            Pop-Location
        }
        exit 0
    }
    Invoke-Checked $toolchain.Dart @('run', 'tool/verify.dart', 'test')
    Invoke-Checked $toolchain.Dart @('run', 'tool/verify.dart', 'build')

    if ($RunWorkload -or $Mode -eq 'Baseline') {
        Invoke-Checked 'pwsh' @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', 'scripts/workload_hook.ps1', '-StageTag', $StageTag, '-WindowsOnly')
        $latest = Join-Path $evidence 'latest.log'
        if (!(Test-Path -LiteralPath $latest)) { throw '缺少实机采样结果' }
        if ($Mode -eq 'Baseline') {
            $baseline = Join-Path $evidence 'baseline.md'
            if (Test-Path -LiteralPath $baseline) { throw '初始基线已存在，禁止覆盖' }
            [System.IO.File]::WriteAllText($baseline, [System.IO.File]::ReadAllText($latest), $utf8)
        }
    }
} catch {
    [Console]::Error.WriteLine($_)
    exit 1
}
