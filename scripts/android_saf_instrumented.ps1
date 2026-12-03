param(
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9_-]+$')][string]$StageTag,
    [switch]$PrepareOnly,
    [switch]$DetailEntry,
    [switch]$AudioTitle,
    [switch]$Picture,
    [switch]$SettingsIme,
    [switch]$ScanBanner,
    [switch]$History,
    [switch]$Library
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$root = Split-Path $PSScriptRoot -Parent
$app = Join-Path $root 'apps/konata'
if (@($DetailEntry,$AudioTitle,$Picture,$SettingsIme,$ScanBanner,$History,$Library).Where({ $_.IsPresent }).Count -gt 1) { throw '原生验收模式不能同时启用' }
$nativeVisual = $DetailEntry -or $AudioTitle -or $Picture -or $ScanBanner -or $History -or $Library
$visualCapture = $nativeVisual -or $SettingsIme
$visualOrientation = if ($Picture) { 'landscape' } else { 'portrait' }
if ($ScanBanner -and $env:KONATA_SCAN_BANNER_ORIENTATION) {
    $visualOrientation = $env:KONATA_SCAN_BANNER_ORIENTATION
}
if ($History -and $env:KONATA_HISTORY_ORIENTATION) {
    $visualOrientation = $env:KONATA_HISTORY_ORIENTATION
}
if ($Library -and $env:KONATA_LIBRARY_ORIENTATION) {
    $visualOrientation = $env:KONATA_LIBRARY_ORIENTATION
}
if ($AudioTitle -and $env:KONATA_AUDIO_TITLE_ORIENTATION) {
    $visualOrientation = $env:KONATA_AUDIO_TITLE_ORIENTATION
}
if ($visualOrientation -cnotin @('portrait','landscape')) { throw '视觉验收方向必须是portrait或landscape' }
$visualPrefix = if ($Picture) { 'PICTURE' } elseif ($AudioTitle) { 'AUDIO_TITLE' } elseif ($SettingsIme) { 'SETTINGS_IME' } elseif ($Library) { 'LIBRARY' } elseif ($History) { 'HISTORY' } elseif ($ScanBanner) { 'SCAN_BANNER' } else { 'DETAIL_ENTRY' }
$visualAck = if ($Picture) { 'konata-picture' } elseif ($AudioTitle) { 'konata-audio' } elseif ($SettingsIme) { 'konata-settings' } elseif ($Library) { 'konata-library' } elseif ($History) { 'konata-history' } elseif ($ScanBanner) { 'konata-scan' } else { 'konata-detail' }
$expectedStages = if ($Picture) { @('aspect-menu','speed-menu','restored') } elseif ($AudioTitle) { @('stage','full-title','queue') } elseif ($SettingsIme) { @('dark-credential','dark-fanart','light-credential','light-fanart') } elseif ($Library) { @('dark','light','filter','returned') } elseif ($History) { @('dark','light','selection','completed') } elseif ($ScanBanner) { @('dark','light','detail-directory','detail-scope','source-card') } else { @('artwork','disabled','selector','picker-poster','picker-backdrop') }
$prepared = if ($Picture) { $env:KONATA_PICTURE_PREPARED } elseif ($AudioTitle) { $env:KONATA_AUDIO_TITLE_PREPARED } elseif ($Library) { $env:KONATA_LIBRARY_PREPARED } elseif ($History) { $env:KONATA_HISTORY_PREPARED } elseif ($ScanBanner) { $env:KONATA_SCAN_BANNER_PREPARED } elseif ($DetailEntry) { $env:KONATA_DETAIL_ENTRY_PREPARED } elseif ($SettingsIme) { $env:KONATA_SETTINGS_IME_PREPARED } else { $env:KONATA_SAF_PREPARED }
if ($prepared -and $PrepareOnly) { throw '重新准备与复用不能同时启用' }
$prefix = if ($Picture) { 'KonataPicture-' } elseif ($AudioTitle) { 'KonataAudioTitle-' } elseif ($Library) { 'KonataLibrary-' } elseif ($History) { 'KonataHistory-' } elseif ($ScanBanner) { 'KonataScanBanner-' } elseif ($DetailEntry) { 'KonataDetailEntry-' } elseif ($SettingsIme) { 'KonataSettingsIme-' } else { 'KonataSAFAudit-' }
$folder = $prefix + [guid]::NewGuid().ToString('N')
if ($prepared) {
    $folder = Split-Path $prepared -Leaf
    if ($folder -notmatch ('^' + [regex]::Escape($prefix) + '[0-9a-f]{32}$')) { throw '已准备的夹具标识无效' }
}
$attempt = if ($prepared) { [guid]::NewGuid().ToString('N') } else { $folder }
$output = Join-Path $root ".agent-work/benchmarks/$StageTag/$attempt"
$null = New-Item -ItemType Directory -Path $output
$lane = if ($Library) { 'android_library_audit' } elseif ($History) { 'android_history_audit' } elseif ($ScanBanner) { 'android_scan_audit' } elseif ($DetailEntry -or $AudioTitle -or $Picture) { 'android_detail_audit' } elseif ($SettingsIme) { 'android_settings_audit' } else { 'android_saf_audit' }
$package = "com.anime.konata.$lane.validation"
$run = $folder.Substring($prefix.Length)
$runnerPackage = "$package.test"
$serial = $env:KONATA_ANDROID_AUDIT_DEVICE
. (Join-Path $PSScriptRoot 'toolchain.ps1')
$toolchain = Initialize-KonataToolchain -RepoRoot $root -Flutter -Android -Java -BuildTools
$adb = $toolchain.Adb

function Invoke-Device([string[]]$Arguments) {
    $result = & $adb -s $serial @Arguments
    if ($LASTEXITCODE) { throw "设备命令失败：$($Arguments[0])，退出码 $LASTEXITCODE" }
    return $result
}

function Get-Inventory {
    @(Invoke-Device @('shell','pm','list','packages','-u','com.anime.konata')) |
        ForEach-Object { $_.Trim() } | Where-Object { $_ } | Sort-Object
}

function Install-AuditPackage([string]$id, [string]$apk) {
    $label = if ($id -eq $package) { "Konata ($($lane.ToUpperInvariant()))" } else { 'Konata SAF 验收运行器' }
    $stdout = Join-Path $output "$id-install.log"
    $stderr = Join-Path $output "$id-install-errors.log"
    $process = Start-Process $adb -ArgumentList @('-s',$serial,'install','-t',("`"$apk`"")) -RedirectStandardOutput $stdout -RedirectStandardError $stderr -WindowStyle Hidden -PassThru
    $deadline = (Get-Date).AddMinutes(2)
    $installerPattern = '(?:com\.(?:miui\.(?:securitycenter|packageinstaller)|android\.packageinstaller|google\.android\.packageinstaller))'
    $lastFocus = ''
    try {
        while (!$process.HasExited -and (Get-Date) -lt $deadline) {
            $focus = (Invoke-Device @('shell','dumpsys','window') | Select-String 'mCurrentFocus=') -join ''
            if ($focus -match ("\s(" + $installerPattern + ")/([^\s}]+)")) {
                $installer = $Matches[1]
                if ($focus -ne $lastFocus) {
                    Add-Content "$output/install-ui.log" "检测到系统安装界面：$installer/$($Matches[2])"
                    $lastFocus = $focus
                }
                # 界面树必须按设备输出的 UTF-8 解码，不使用宿主控制台代码页。
                $info = [Diagnostics.ProcessStartInfo]::new($adb)
                $info.UseShellExecute = $false
                $info.CreateNoWindow = $true
                $info.RedirectStandardOutput = $true
                $info.RedirectStandardError = $true
                $info.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
                foreach ($arg in @('-s',$serial,'exec-out','uiautomator','dump','/dev/tty')) {
                    $info.ArgumentList.Add($arg)
                }
                $dump = [Diagnostics.Process]::Start($info)
                try {
                    $read = $dump.StandardOutput.ReadToEndAsync()
                    $discard = $dump.StandardError.ReadToEndAsync()
                    if (!$dump.WaitForExit(4000)) {
                        $dump.Kill()
                        $dump.WaitForExit()
                        continue
                    }
                    $raw = $read.GetAwaiter().GetResult()
                } finally { $dump.Dispose() }
                $match = [regex]::Match($raw,'(?s)<hierarchy\b.*?</hierarchy>')
                if ($match.Success) {
                    try { $tree = [xml]$match.Value }
                    catch [System.Xml.XmlException] {
                        Add-Content "$output/install-ui.log" '界面树解析失败，重新读取'
                        continue
                    }
                    catch [System.Management.Automation.RuntimeException] {
                        Add-Content "$output/install-ui.log" '界面树转换失败，重新读取'
                        continue
                    }
                    $nodes = @($tree.SelectNodes('//node') | Where-Object { $_.package -eq $installer })
                    $target = @($nodes | Where-Object { $_.text -ceq $label -or $_.text -ceq $id -or $_.'content-desc' -ceq $label })
                    $buttons = @($nodes | Where-Object { $_.enabled -eq 'true' -and ($_.text -match '^(继续安装|繼續安裝|Continue installation|Continue installing)(\s*[（(]?\d+[s秒]?[)）]?)?$' -or $_.'content-desc' -in @('继续安装','繼續安裝','Continue installation')) })
                    if ($target.Count -gt 0 -and $buttons.Count -eq 1 -and $buttons[0].bounds -match '^\[(\d+),(\d+)\]\[(\d+),(\d+)\]$') {
                        $x = [int](([int]$Matches[1]+[int]$Matches[3])/2)
                        $y = [int](([int]$Matches[2]+[int]$Matches[4])/2)
                        $current = (Invoke-Device @('shell','dumpsys','window') | Select-String 'mCurrentFocus=') -join ''
                        if (!$process.HasExited -and $current -eq $focus) {
                            $null = Invoke-Device @('shell','input','tap',"$x","$y")
                            Add-Content "$output/install-ui.log" "已点击继续安装：$id"
                        }
                    } else {
                        $actionLabels = @($nodes | Where-Object { $_.text -match '安装|安裝|Install|Konata' } | ForEach-Object { $_.text }) -join ' / '
                        Add-Content "$output/install-ui.log" "安装器所示标签：$actionLabels"
                    }
                }
            }
            Start-Sleep -Milliseconds 150
        }
        if (!$process.HasExited) { throw '等待系统安装确认超时' }
        $process.WaitForExit()
        if ($process.ExitCode -ne 0 -or !((Get-Content $stdout) -contains 'Success')) {
            throw "隔离包安装失败：$id，$(Get-Content $stderr -Raw)"
        }
    } finally {
        if (!$process.HasExited) { $process.Kill(); $process.WaitForExit() }
        $process.Dispose()
    }
}

function Assert-DeviceReady {
    if ($serial -notmatch '^[A-Za-z0-9_-]+$') { throw '请指定本次验收的 USB 设备序列号' }
    $focus = (Invoke-Device @('shell','dumpsys','window') | Select-String 'mCurrentFocus=') -join ''
    $power = (Invoke-Device @('shell','dumpsys','power') | Select-String 'mWakefulness=') -join ''
    $launcherPackage = (Invoke-Device @('shell','cmd','package','resolve-activity','--brief','-a','android.intent.action.MAIN','-c','android.intent.category.HOME') | Select-Object -Last 1).Trim().Split('/')[0]
    if ($power -notmatch 'mWakefulness=Awake' -or !$launcherPackage -or $focus -notmatch ("\s" + [regex]::Escape($launcherPackage) + '/')) { throw '设备需解锁并停在桌面' }
    $inventory = @(Get-Inventory)
    if ($inventory -contains "package:$package" -or $inventory -contains "package:$runnerPackage") { throw '已有同名隔离包，保留原安装' }
}

$env:KONATA_ISOLATED_VALIDATION = '1'
$env:KONATA_SAF_INSTRUMENTATION = '1'
$target = if ($Picture) { 'integration_test/android_picture_runtime_test.dart' } elseif ($AudioTitle) { 'integration_test/audio_title_runtime_test.dart' } elseif ($Library) { 'integration_test/library_runtime_test.dart' } elseif ($History) { 'integration_test/history_runtime_test.dart' } elseif ($ScanBanner) { 'integration_test/scan_banner_runtime_test.dart' } elseif ($DetailEntry) { 'integration_test/android_detail_runtime_test.dart' } elseif ($SettingsIme) { 'integration_test/android_settings_ime_runtime_test.dart' } else { 'integration_test/android_document_tree_runtime_test.dart' }
$defines = @("KONATA_LANE=$lane", $(if ($Picture) { "KONATA_PICTURE_RUN=$run" } elseif ($AudioTitle) { "KONATA_AUDIO_TITLE_RUN=$run" } elseif ($Library) { "KONATA_LIBRARY_RUN=$run" } elseif ($History) { "KONATA_HISTORY_RUN=$run" } elseif ($ScanBanner) { "KONATA_SCAN_BANNER_RUN=$run" } elseif ($DetailEntry) { "KONATA_DETAIL_ENTRY_RUN=$run" } elseif ($SettingsIme) { "KONATA_SETTINGS_IME_RUN=$run" } else { "KONATA_SAF_FIXTURE=$folder" }))
# 先校验源码、构建目标、工具链和原包证明；不让陈旧准备包进入设备预检。
$inputReceipt = $null
$expected = $null
if ($PrepareOnly -or $prepared) {
    . (Join-Path $PSScriptRoot 'android_prepared_input.ps1')
    $inputReceipt = Get-KonataPreparedInput -RepoRoot $root -Toolchain $toolchain -Target $target -Defines $defines
    if ($prepared) {
        $receiptFile = Join-Path $prepared 'prepared-inputs.json'
        $packagesFile = Join-Path $prepared 'packages.json'
        if (!(Test-Path -LiteralPath $receiptFile -PathType Leaf)) { throw '已准备包缺少输入凭证' }
        $receipt = Get-Content -LiteralPath $receiptFile -Raw -Encoding utf8 | ConvertFrom-Json
        if ($receipt.input -cne $inputReceipt) { throw '已准备包输入与当前验收不一致' }
        if (!(Test-Path -LiteralPath $packagesFile -PathType Leaf)) { throw '已准备包证明哈希不一致' }
        $packageBytes = [IO.File]::ReadAllBytes($packagesFile)
        $packageHash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($packageBytes))
        if ($receipt.packagesSha256 -ne $packageHash) { throw '已准备包证明哈希不一致' }
        $expected = [Text.Encoding]::UTF8.GetString($packageBytes) | ConvertFrom-Json
    }
}
if (!$PrepareOnly) { Assert-DeviceReady }
if (!$prepared) { Push-Location $app
try {
    & $toolchain.Flutter build apk --debug --target-platform android-arm64 -t $target "--dart-define=$($defines[0])" "--dart-define=$($defines[1])" *> "$output/app-build.log"
    if ($LASTEXITCODE) { throw "隔离包构建失败，见 $output/app-build.log" }
    $absoluteTarget = (Resolve-Path $target).Path
    $encoded = ($defines | ForEach-Object { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($_)) }) -join ','
    Set-Location android
    & ./gradlew.bat :app:assembleDebugAndroidTest '-Ptarget-platform=android-arm64' "-Ptarget=$absoluteTarget" "-Pdart-defines=$encoded" --console=plain *> "$output/runner-build.log"
    if ($LASTEXITCODE) { throw "运行器构建失败，见 $output/runner-build.log" }
} finally { Pop-Location } }

$appApk = Join-Path $app 'build/app/outputs/flutter-apk/app-debug.apk'
$runnerApk = Join-Path $app 'build/app/outputs/apk/androidTest/debug/app-debug-androidTest.apk'
$proof = foreach ($pair in @(@($package,$appApk),@($runnerPackage,$runnerApk))) {
    $id,$apk = $pair
    $badging = & $toolchain.Aapt dump badging $apk
    if ($LASTEXITCODE -or !($badging -match ("^package: name='" + [regex]::Escape($id) + "'"))) { throw "隔离包标识不符：$id" }
    $cert = & $toolchain.ApkSigner verify --print-certs $apk
    $signer = @($cert | Select-String '^Signer #1 certificate SHA-256 digest: ([a-fA-F0-9]{64})$')
    if ($LASTEXITCODE -or $signer.Count -ne 1) { throw "签名核验失败：$id" }
    [pscustomobject]@{package=$id; sha256=(Get-FileHash $apk).Hash; signer=$signer[0].Matches[0].Groups[1].Value}
}
if ($proof[0].signer -ne $proof[1].signer) { throw '运行器与应用签名不一致' }
if ($prepared) {
    foreach ($item in $proof) {
        $verified = @($expected | Where-Object { $_.package -eq $item.package -and $_.sha256 -eq $item.sha256 -and $_.signer -eq $item.signer })
        if ($verified.Count -ne 1) { throw '已准备证据与当前安装包不一致' }
    }
}
$manifest = & $toolchain.Aapt dump xmltree $runnerApk AndroidManifest.xml
if ($LASTEXITCODE -or !($manifest -match ('android:targetPackage\([^)]*\)="' + [regex]::Escape($package) + '"')) -or !($manifest -match '"androidx.test.runner.AndroidJUnitRunner"')) { throw '测试运行器目标不匹配' }
$proof | ConvertTo-Json | Set-Content -LiteralPath "$output/packages.json" -Encoding utf8NoBOM
if ($inputReceipt) {
    if ((Get-KonataPreparedInput -RepoRoot $root -Toolchain $toolchain -Target $target -Defines $defines) -cne $inputReceipt) {
        throw '准备或复用期间验收输入发生变化'
    }
    [ordered]@{input=$inputReceipt;packagesSha256=(Get-FileHash -LiteralPath "$output/packages.json").Hash} |
        ConvertTo-Json -Compress | Set-Content -LiteralPath "$output/prepared-inputs.json" -Encoding utf8NoBOM
}
Write-Output "隔离包核验完成：$output"
if ($PrepareOnly) { return }

Assert-DeviceReady
$launcher = (Invoke-Device @('shell','cmd','package','resolve-activity','--brief','-a','android.intent.action.MAIN','-c','android.intent.category.HOME') | Select-Object -Last 1).Trim().Split('/')[0]
if (!$launcher -or $launcher -notmatch '^[a-zA-Z0-9_.]+$') { throw '无法确认原桌面启动器' }
$before = @(Get-Inventory)
$systemFontScale = $null
if ($visualCapture) {
    $systemFontScale = [double]::Parse((Invoke-Device @('shell','settings','get','system','font_scale') | Out-String).Trim(), [Globalization.CultureInfo]::InvariantCulture)
    if (![double]::IsFinite($systemFontScale) -or $systemFontScale -le 0) { throw '系统字体倍率无效' }
    Set-Content -LiteralPath "$output/font-scale-before.txt" -Value $systemFontScale -Encoding utf8NoBOM
}
$rotationBefore = $null
if ($visualCapture) {
    # 只接受可核验且可恢复的真实系统方向，不修改显示尺寸或密度。
    $mode = (Invoke-Device @('shell','wm','user-rotation') | Out-String).Trim()
    $userRotation = (Invoke-Device @('shell','settings','get','system','user_rotation') | Out-String).Trim()
    $accelerometer = (Invoke-Device @('shell','settings','get','system','accelerometer_rotation') | Out-String).Trim()
    $size = @(Invoke-Device @('shell','wm','size'))
    if ($mode -notmatch '^(free|lock [0-3])$' -or $userRotation -notmatch '^[0-3]$' -or $accelerometer -notmatch '^[01]$' -or $size.Count -ne 1 -or $size[0] -notmatch '^Physical size: (\d+)x(\d+)$') { throw '无法保全原始真实屏幕方向' }
    $physicalWidth = [int]$Matches[1]; $physicalHeight = [int]$Matches[2]
    if ($physicalWidth -eq $physicalHeight) { throw '不能确定物理屏幕竖屏方向' }
    $portraitRotation = if ($physicalWidth -lt $physicalHeight) { '0' } else { '1' }
    $landscapeRotation = if ($physicalWidth -gt $physicalHeight) { '0' } else { '1' }
    $targetRotation = if ($visualOrientation -eq 'landscape') { $landscapeRotation } else { $portraitRotation }
    $rotationBefore = [pscustomobject]@{mode=$mode;user=$userRotation;auto=$accelerometer;physical=$size[0];orientation=$visualOrientation;target=$targetRotation}
    $rotationBefore | ConvertTo-Json | Set-Content "$output/rotation-before.json" -Encoding utf8NoBOM
}
$installed = [Collections.Generic.List[string]]::new()
$remote = "/sdcard/Documents/$folder"
$marker = 'KonataSAFMarker.bin'
$created = $false
$instrument = $null
$watcher = $null
# 只根据当前真实窗口、输入目标和系统可见状态发送普通按键。
# 输入法进程内部 mIsInputViewShown 可能在桌面仍为 true，不可独立用作可见证据。
function Get-SettingsImeSnapshot {
    $windows = @(Invoke-Device @('shell','dumpsys','window'))
    $methods = @(Invoke-Device @('shell','dumpsys','input_method'))
    $focused = @($windows | Select-String '^\s*mCurrentFocus=(Window\{[^}]+\})\s*$')
    $owned = $focused.Count -eq 1 -and $focused[0].Matches[0].Groups[1].Value -match ("\s" + [regex]::Escape($package) + '/')
    $focusWindow = if ($owned) { $focused[0].Matches[0].Groups[1].Value } else { '' }
    $targets = @($windows | Select-String '^\s*imeInputTarget in display#\s*0\s+(Window\{[^}]+\})\s*$')
    $targetMatches = $owned -and $targets.Count -eq 1 -and $targets[0].Matches[0].Groups[1].Value -eq $focusWindow
    $windowShowing = @($windows | Select-String '^\s*mIsImeShowing=(true|false)\s*$')
    $providerShowing = @($windows | Select-String '^\s*mImeShowing=(true|false)\b')
    $inputShown = @($methods | Select-String '^\s*mInputShown=(true|false)\s*$')
    $known = $windowShowing.Count -eq 1 -and $providerShowing.Count -eq 1 -and $inputShown.Count -eq 1
    $visible = $known -and $windowShowing[0].Matches[0].Groups[1].Value -eq 'true' -and $providerShowing[0].Matches[0].Groups[1].Value -eq 'true' -and $inputShown[0].Matches[0].Groups[1].Value -eq 'true'
    $hidden = $known -and $windowShowing[0].Matches[0].Groups[1].Value -eq 'false' -and $providerShowing[0].Matches[0].Groups[1].Value -eq 'false' -and $inputShown[0].Matches[0].Groups[1].Value -eq 'false'
    [pscustomobject]@{ owned = $owned; window = $focusWindow; target = $targetMatches; known = $known; visible = $visible; hidden = $hidden }
}
function Wait-SettingsImeState([string]$Stage, [bool]$Visible, [string]$ExpectedWindow = '') {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $stable = 0
    $last = ''
    do {
        if ($instrument.HasExited) { throw '输入法运行器提前退出' }
        $state = Get-SettingsImeSnapshot
        $record = [ordered]@{ stage = $Stage; elapsed_ms = $watch.ElapsedMilliseconds; owned = $state.owned; input_target = $state.target; known = $state.known; visible = $state.visible; hidden = $state.hidden }
        ($record | ConvertTo-Json -Compress) | Add-Content "$output/ime-window-state.jsonl" -Encoding utf8NoBOM
        if (!$state.owned -or ($ExpectedWindow -and $state.window -ne $ExpectedWindow)) { throw '系统输入或返回改变了独立应用窗口归属' }
        $ready = if ($Visible) { $state.known -and $state.target -and $state.visible } else { $state.known -and $state.hidden }
        if ($ready) {
            $stable = if ($last -eq $state.window) { $stable + 1 } else { 1 }
            $last = $state.window
            if ($stable -ge 2) { return $state }
        } else {
            $stable = 0
            $last = ''
        }
        Start-Sleep -Milliseconds 150
    } while ($watch.Elapsed.TotalSeconds -lt 6)
    throw "未确认输入法真实目标及稳定状态：$Stage"
}

$gateLog = Join-Path $output 'gate.log'
"SAF_FIXTURE=$folder" | Set-Content $gateLog -Encoding utf8NoBOM
try {
    if ($null -ne $rotationBefore) {
        $null = Invoke-Device @('shell','wm','user-rotation','lock',$rotationBefore.target)
        $locked = (Invoke-Device @('shell','wm','user-rotation') | Out-String).Trim()
        if ($locked -ne "lock $($rotationBefore.target)") { throw '系统未接受真实方向请求' }
        Add-Content $gateLog "${visualPrefix}_ROTATION=$locked/$visualOrientation" -Encoding utf8NoBOM
    }
    foreach ($pair in @(@($package,$appApk),@($runnerPackage,$runnerApk))) {
        $id,$apk = $pair
        if ((Get-FileHash $apk).Hash -ne ($proof | Where-Object package -eq $id).sha256) { throw '安装前包哈希发生变化' }
        Install-AuditPackage $id $apk
        $installed.Add($id)
    }
    if (!$nativeVisual -and !$SettingsIme) {
    $null = Invoke-Device @('shell','mkdir',$remote)
    $created = $true
    $bytes = [byte[]]::new(1300000)
    for ($i=0; $i -lt $bytes.Length; $i++) { $bytes[$i] = $i % 251 }
    $fixture = Join-Path $output $marker
    [IO.File]::WriteAllBytes($fixture,$bytes)
    $null = Invoke-Device @('push',$fixture,"$remote/$marker")
    }
    $uidRow = @(Invoke-Device @('shell','pm','list','packages','-U',$package) | Select-String ("^package:" + [regex]::Escape($package) + "\s+uid:(\d+)$"))
    if ($uidRow.Count -ne 1) { throw '不能确认验收包用户标识' }
    $uid = $uidRow[0].Matches[0].Groups[1].Value
    $deviceStart = (Invoke-Device @('shell','date','+%s') | Out-String).Trim()
    if ($deviceStart -notmatch '^\d+$') { throw '无法取得本轮设备日志起点' }
    $instrument = Start-Process $adb -ArgumentList @('-s',$serial,'shell','am','instrument','-w','-r',"$runnerPackage/androidx.test.runner.AndroidJUnitRunner") -RedirectStandardOutput "$output/instrument.log" -RedirectStandardError "$output/instrument-errors.log" -PassThru -WindowStyle Hidden
    if (!$nativeVisual -and !$SettingsIme) {
    $watcher = Start-Process pwsh -ArgumentList @('-NoProfile','-File',("`"$PSScriptRoot/android_saf_picker.ps1`""),'-Serial',$serial,'-Output',("`"$output`""),'-GatePid',$instrument.Id) -PassThru -WindowStyle Hidden
    }
    $seen = [Collections.Generic.HashSet[string]]::new()
    $deadline = (Get-Date).AddMinutes(8)
    $startedAt = Get-Date
    $foregroundLaunchAttempted = $false
    $pickerReady = $false
    $captures = [Collections.Generic.List[object]]::new()
    $imeStages = @('input','delete','back','second-input','second-back')
    $imeStageIndex = 0
    do {
        $lines = Invoke-Device @('logcat','-d','-v','epoch',"--uid=$uid",'-s','flutter:I')
        foreach ($line in $lines) {
            if ($line -notmatch '^\s*(\d+)\.\d+\s' -or [long]$Matches[1] -lt [long]$deviceStart) { continue }
            if ($visualCapture) {
                if ($line -match ($visualPrefix + '_READY=' + [regex]::Escape($run) + '$')) { $pickerReady = $true; continue }
                if ($line -match ($visualPrefix + '_CAPTURE=' + [regex]::Escape($run) + '/(' + ($expectedStages -join '|') + ')/(\d+)x(\d+)$')) {
                    $record = $Matches[0]; $stage = $Matches[1]; $width = [int]$Matches[2]; $height = [int]$Matches[3]
                    if ($seen.Contains($record)) { continue }
                    $orientationMatches = if ($visualOrientation -eq 'landscape') { $width -gt $height } else { $height -gt $width }
                    if ($captures.Count -ge $expectedStages.Count -or $expectedStages[$captures.Count] -ne $stage -or $width -le 0 -or $height -le 0 -or !$orientationMatches) { throw '截图阶段或真实屏幕方向尺寸错误' }
                    $focus = (Invoke-Device @('shell','dumpsys','window') | Select-String 'mCurrentFocus=') -join ''
                    if ($instrument.HasExited -or $focus -notmatch ("\su0\s+" + [regex]::Escape($package) + '/')) { throw '非独立验收窗口，拒绝截图' }
                    $png = Join-Path $output "$stage.png"
                    if (Test-Path $png) { throw '拒绝覆盖截图' }
                    $capture = Start-Process $adb -ArgumentList @('-s',$serial,'exec-out','screencap','-p') -RedirectStandardOutput $png -RedirectStandardError "$output/$stage-capture-errors.log" -PassThru -WindowStyle Hidden
                    try {
                        if (!$capture.WaitForExit(10000)) { $capture.Kill(); $capture.WaitForExit(); throw '截图超时' }
                        if ($capture.ExitCode -ne 0) { throw '截图失败' }
                    } finally { $capture.Dispose() }
                    $again = (Invoke-Device @('shell','dumpsys','window') | Select-String 'mCurrentFocus=') -join ''
                    if ($again -ne $focus -or $instrument.HasExited) { throw '截图期间独立窗口归属变化' }
                    $bytes = [IO.File]::ReadAllBytes($png)
                    if ($bytes.Length -lt 33 -or [Convert]::ToHexString($bytes[0..7]) -ne '89504E470D0A1A0A' -or [Text.Encoding]::ASCII.GetString($bytes,12,4) -ne 'IHDR') { throw '截图不是有效PNG' }
                    $w = [int]([long]$bytes[16]*16777216+[long]$bytes[17]*65536+[long]$bytes[18]*256+$bytes[19])
                    $h = [int]([long]$bytes[20]*16777216+[long]$bytes[21]*65536+[long]$bytes[22]*256+$bytes[23])
                    if ($w -ne $width -or $h -ne $height) { throw '物理屏幕截图与Flutter真实视口不一致' }
                    $captures.Add([pscustomobject]@{stage=$stage;width=$w;height=$h;sha256=(Get-FileHash $png).Hash})
                    $null = Invoke-Device @('shell','run-as',$package,'touch',"files/$visualAck-$run-$stage.ack")
                    $null = $seen.Add($record)
                    Add-Content $gateLog $record -Encoding utf8NoBOM
                    $pickerReady = $true
                } elseif (($ScanBanner -or $History -or $Library) -and $line -match ($visualPrefix + '_REPORT_READY=' + [regex]::Escape($run) + '$')) {
                    $record = $Matches[0]
                    if ($seen.Contains($record)) { continue }
                    if ($instrument.HasExited -or $captures.Count -ne $expectedStages.Count) { throw '扫描报告到达顺序不符' }
                    # 私有目录内本轮报告使用ASCII传输，避免日志截断与系统编码损坏。
                    $reportPath = "files/$visualAck-$run-report.b64"
                    $encoded = @(Invoke-Device @('shell','run-as',$package,'cat',$reportPath))
                    if ($encoded.Count -ne 1 -or $encoded[0].Length -gt 32768 -or $encoded[0] -notmatch '^[A-Za-z0-9+/]+={0,2}$') { throw '完整报告编码无效' }
                    $json = [Text.UTF8Encoding]::new($false,$true).GetString([Convert]::FromBase64String($encoded[0]))
                    $parsed = $json | ConvertFrom-Json -ErrorAction Stop
                    if ($parsed.run -ne $run -or $instrument.HasExited) { throw '扫描报告不属于当前运行器' }
                    $raw = Join-Path $output ($(if ($Library) { 'library-report.json' } elseif ($History) { 'history-report.json' } else { 'scan-banner-report.json' }))
                    if (Test-Path -LiteralPath $raw) { throw '拒绝覆盖原始报告' }
                    [IO.File]::WriteAllText($raw,$json,[Text.UTF8Encoding]::new($false))
                    Add-Content $gateLog "${visualPrefix}_EVIDENCE=$json" -Encoding utf8NoBOM
                    $null = Invoke-Device @('shell','run-as',$package,'touch',"files/$visualAck-$run-report.ack")
                    $null = $seen.Add($record)
                } elseif (!$ScanBanner -and !$History -and !$Library -and !$SettingsIme -and $line -match ($visualPrefix + '_EVIDENCE=\{.*\}$')) {
                    $record=$Matches[0]
                    if ($seen.Add($record)) { Add-Content $gateLog $record -Encoding utf8NoBOM }
                }
                if ($nativeVisual) { continue }
            }
            if ($SettingsIme) {
                if ($line -match ('SETTINGS_IME_READY=' + [regex]::Escape($run) + '/(input|delete|back|second-input|second-back)$')) {
                    $record = $Matches[0]
                    $stage = $Matches[1]
                    $pickerReady = $true
                    if ($seen.Contains($record)) { continue }
                    if ($imeStageIndex -ge $imeStages.Count -or $stage -ne $imeStages[$imeStageIndex]) { throw '输入法验收阶段顺序不符' }
                    if ($instrument.HasExited) { throw '输入法运行器提前退出' }
                    $beforeInput = Wait-SettingsImeState -Stage "$stage/pre" -Visible $true
                    # 唯一运行标识及应用用户日志绑定本轮独立包；只发送合成字符与普通按键。
                    $command = switch ($stage) {
                        'input' { @('shell','input','text','konataaudit') }
                        'second-input' { @('shell','input','text','konatasecond') }
                        'delete' { @('shell','input','keyevent','KEYCODE_DEL') }
                        default { @('shell','input','keyevent','KEYCODE_BACK') }
                    }
                    if ($stage -in @('back','second-back') -and $env:KONATA_SETTINGS_IME_BACK_GESTURE -eq '1') {
                        # 仅在真实系统手势导航下从当前活动显示器边缘注入触摸；不修改导航配置。
                        $navMode = (Invoke-Device @('shell','settings','get','secure','navigation_mode')) -join ''
                        if ($navMode.Trim() -ne '2') { throw '当前设备未启用手势导航，不能验证边缘返回' }
                        $frames = @(Invoke-Device @('shell','dumpsys','input') | ForEach-Object {
                            if ($_ -match 'Viewport INTERNAL: displayId=0,.*?logicalFrame=\[0, 0, (\d+), (\d+)\].*?isActive=\[1\]') {
                                "$($Matches[1])x$($Matches[2])"
                            }
                        } | Sort-Object -Unique)
                        if ($frames.Count -ne 1 -or $frames[0] -notmatch '^(\d+)x(\d+)$') { throw '活动显示器坐标无法唯一确认' }
                        $width = [int]$Matches[1]
                        $height = [int]$Matches[2]
                        if ($width -lt 320 -or $height -lt 320) { throw '活动显示器尺寸不合法' }
                        $edgeY = [int]($height * 0.35)
                        $endX = [int]($width * 0.22)
                        $command = @('shell','input','touchscreen','swipe','1',"$edgeY","$endX","$edgeY",'350')
                        ([ordered]@{ stage=$stage; route='system-edge-touch-injection'; display=$frames[0]; start_x=1; y=$edgeY; end_x=$endX; duration_ms=350 } | ConvertTo-Json -Compress) | Add-Content "$output/ime-gesture.jsonl" -Encoding utf8NoBOM
                    }
                    $focusAgain = Get-SettingsImeSnapshot
                    if (!$focusAgain.owned -or $focusAgain.window -ne $beforeInput.window -or !$focusAgain.visible -or !$focusAgain.target -or $instrument.HasExited) { throw '输入前窗口或真实输入法目标发生变化' }
                    $null = Invoke-Device $command
                    if ($stage -in @('back','second-back')) {
                        $null = Wait-SettingsImeState -Stage "$stage/post" -Visible $false -ExpectedWindow $beforeInput.window
                    }
                    $null = $seen.Add($record)
                    Add-Content $gateLog $record -Encoding utf8NoBOM
                    $imeStageIndex++
                } elseif ($line -match ('SETTINGS_IME_SWITCH_SAMPLE=' + [regex]::Escape($run) + '/\{.*\}$')) {
                    $record = $Matches[0]
                    if ($seen.Add($record)) { Add-Content $gateLog $record -Encoding utf8NoBOM }
                } elseif ($line -match 'SETTINGS_IME_EVIDENCE=\{.*\}$') {
                    $record = $Matches[0]
                    if ($seen.Add($record)) { Add-Content $gateLog $record -Encoding utf8NoBOM }
                }
                continue
            }
            if ($line -match ('ANDROID_SAF_PICK_READY=' + [regex]::Escape($folder) + '/[12]$|ANDROID_DOCUMENT_TREE_EVIDENCE=\{.*\}$')) {
                $record = $Matches[0]
                if ($seen.Add($record)) { Add-Content $gateLog $record -Encoding utf8NoBOM }
                if ($record.StartsWith('ANDROID_SAF_PICK_READY=')) { $pickerReady = $true }
            }
        }
        if ($instrument.HasExited) { break }
        # 原生运行器启动请求被系统中止时，仅在桌面且隔离测试进程已启动的条件下，
        # 通过普通启动器入口打开本轮应用一次；不更改后台启动限制或其他系统设置。
        if (!$pickerReady -and !$foregroundLaunchAttempted -and ((Get-Date) - $startedAt).TotalSeconds -ge 6) {
            $focus = (Invoke-Device @('shell','dumpsys','window') | Select-String 'mCurrentFocus=') -join ''
            if ($focus -match ("\s" + [regex]::Escape($launcher) + '/')) {
                $runningId = (& $adb -s $serial shell pidof $package | Out-String).Trim()
                if ($LASTEXITCODE -eq 0 -and $runningId -match '^\d+$' -and !$instrument.HasExited) {
                    $foregroundLaunchAttempted = $true
                    $launch = Invoke-Device @('shell','am','start','-a','android.intent.action.MAIN','-c','android.intent.category.LAUNCHER','-n',"$package/com.anime.konata.MainActivity")
                    $launch | Add-Content "$output/foreground-launch.log" -Encoding utf8NoBOM
                }
            }
        }
        if (!$pickerReady -and ((Get-Date) - $startedAt).TotalSeconds -gt 100) {
            throw '隔离运行器未启动指定验收流程，保留启动证据'
        }
        if ((Get-Date) -gt $deadline) { throw '原生验收超时' }
        Start-Sleep -Milliseconds 700
    } while ($true)
    $instrument.WaitForExit()
    $report = Get-Content "$output/instrument.log" -Raw
    if ($History -or $Library) {
        $marker = "${visualPrefix}_EVIDENCE="
        $evidence = @(Get-Content $gateLog | Where-Object { $_.StartsWith($marker) })
        if ($instrument.ExitCode -ne 0 -or $report -notmatch 'OK \(1 test\)' -or $evidence.Count -ne 1 -or $captures.Count -ne $expectedStages.Count) { throw '真实宿主视觉证据不完整' }
        $result = $evidence[0].Substring($marker.Length) | ConvertFrom-Json
        if ($result.run -ne $run -or $result.platform -notin @('androidPhone','androidTablet') -or $result.cases.Count -ne 2) { throw '真实宿主报告不一致' }
        if ($History -and $result.persisted_count -ne 4) { throw '播放记录持久化数量错误' }
        if ($Library -and $result.fixture_count -ne 6) { throw '媒体库夹具数量错误' }
        if ($result.font_scale_is_local_override -isnot [bool] -or $result.font_scale_is_local_override -or [Math]::Abs($result.system_font_scale - $systemFontScale) -gt 0.001) { throw '常规验收不得覆盖系统字体倍率' }
        $requiredFlags = if ($Library) { @('full_titles','badges_contained','filter_roundtrip','detail_roundtrip') } else { @('full_titles','expanded_state_preserved','selection_completed') }
        foreach ($key in $requiredFlags) {
            if ($result.$key -isnot [bool] -or !$result.$key) { throw "真实宿主验收项目缺失：$key" }
        }
        for ($i=0; $i -lt $result.cases.Count; $i++) {
            $case = $result.cases[$i]
            $capture = $captures[$i]
            if ($case.stage -ne $expectedStages[$i] -or ($History -and $case.expanded_count -ne 1) -or ($Library -and ($case.columns -lt 1 -or $case.cover.w -le 0 -or $case.cover.h -le 0)) -or [Math]::Abs($case.font_scale - $systemFontScale) -gt .001 -or $case.page_title_font_size -le $case.work_title_font_size -or $case.work_title_font_size -le 0 -or $case.physical_width -ne $capture.width -or $case.physical_height -ne $capture.height -or $case.device_pixel_ratio -le 0 -or [Math]::Abs($case.physical_width / $case.device_pixel_ratio - $case.logical_width) -gt .01 -or [Math]::Abs($case.physical_height / $case.device_pixel_ratio - $case.logical_height) -gt .01) { throw '真实宿主截图与视口证据不一致' }
            $expectedPlatform = if ([Math]::Min([double]$case.logical_width,[double]$case.logical_height) -ge 600) { 'androidTablet' } else { 'androidPhone' }
            if ($result.platform -ne $expectedPlatform) { throw '真实设备分类不符' }
        }
        foreach ($capture in $captures) {
            if ($capture.width -ne $captures[0].width -or $capture.height -ne $captures[0].height) { throw '验收期间屏幕尺寸变化' }
        }
        $fontScaleAfter = [double]::Parse((Invoke-Device @('shell','settings','get','system','font_scale') | Out-String).Trim(), [Globalization.CultureInfo]::InvariantCulture)
        if ($fontScaleAfter -ne $systemFontScale) { throw '验收期间系统字体设置变化' }
        Set-Content -LiteralPath "$output/font-scale-after.txt" -Value $fontScaleAfter -Encoding utf8NoBOM
        $result | Add-Member -NotePropertyName orientation -NotePropertyValue $visualOrientation
        $result | Add-Member -NotePropertyName captures -NotePropertyValue @($captures.ToArray())
        $reportName = if ($Library) { 'library-evidence.json' } else { 'history-evidence.json' }
        $result | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath (Join-Path $output $reportName) -Encoding utf8NoBOM
        return
    }
    if ($ScanBanner) {
        $evidence = @(Get-Content $gateLog | Where-Object { $_.StartsWith('SCAN_BANNER_EVIDENCE=') })
        if ($instrument.ExitCode -ne 0 -or $report -notmatch 'OK \(1 test\)' -or $evidence.Count -ne 1 -or $captures.Count -ne $expectedStages.Count) { throw '扫描卡片未取得完整真实宿主证据' }
        $result = $evidence[0].Substring('SCAN_BANNER_EVIDENCE='.Length) | ConvertFrom-Json
        if ($result.run -ne $run -or $result.platform -notin @('androidPhone','androidTablet') -or $result.cases.Count -ne 2 -or $result.scanned_directories -le 0 -or $result.found_files -le 0 -or $result.total_works -ne 1 -or $result.processed_works -ne $result.total_works -or ($result.matched_works + $result.review_works + $result.unmatched_works) -ne $result.total_works -or $result.metadata_requests -le 0) { throw '真实扫描证据不一致' }
        if ($result.font_scale_is_local_override -isnot [bool] -or $result.font_scale_is_local_override -or [Math]::Abs($result.system_font_scale - $systemFontScale) -gt 0.001) { throw '常规验收不得覆盖系统字体倍率' }
        for ($i=0; $i -lt $result.cases.Count; $i++) {
            $case = $result.cases[$i]
            $capture = $captures[$i]
            $scale = $systemFontScale
            if ($case.stage -ne $expectedStages[$i] -or [Math]::Abs($case.font_scale - $scale) -gt 0.001 -or $case.effective_body_14 -le 0 -or $case.effective_title_26 -le $case.effective_body_14 -or $case.page_title_font_size -le 0 -or $case.physical_width -ne $capture.width -or $case.physical_height -ne $capture.height -or $case.device_pixel_ratio -le 0 -or [Math]::Abs($case.physical_width / $case.device_pixel_ratio - $case.logical_width) -gt 0.01 -or [Math]::Abs($case.physical_height / $case.device_pixel_ratio - $case.logical_height) -gt 0.01) { throw '扫描卡片截图与视口证据不一致' }
            $expectedPlatform = if ([Math]::Min([double]$case.logical_width,[double]$case.logical_height) -ge 600) { 'androidTablet' } else { 'androidPhone' }
            if ($result.platform -ne $expectedPlatform -or ($case.logical_width -ge 375 -and $case.inline -ne $true)) { throw '设备分类或常规宽度同行布局证据不符' }
        }
        for ($i=$result.cases.Count; $i -lt $captures.Count; $i++) {
            if ($captures[$i].width -ne $captures[0].width -or $captures[$i].height -ne $captures[0].height) { throw '详情截图与宿主视口不一致' }
        }
        $fontScaleAfter = [double]::Parse((Invoke-Device @('shell','settings','get','system','font_scale') | Out-String).Trim(), [Globalization.CultureInfo]::InvariantCulture)
        if ($fontScaleAfter -ne $systemFontScale) { throw '验收期间系统字体设置变化' }
        Set-Content -LiteralPath "$output/font-scale-after.txt" -Value $fontScaleAfter -Encoding utf8NoBOM
        foreach ($key in 'detail_open_return','detail_directory_reachable','detail_scope_reachable','source_card_name_full','terminal_dismissed','no_repeat_on_reentry','source_unchanged') {
            if ($result.$key -isnot [bool] -or !$result.$key) { throw "验收项目缺失：$key" }
        }
        $result | Add-Member -NotePropertyName orientation -NotePropertyValue $visualOrientation
        $result | Add-Member -NotePropertyName captures -NotePropertyValue @($captures.ToArray())
        $result | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath "$output/scan-banner-evidence.json" -Encoding utf8NoBOM
        return
    }
    if ($Picture) {
        $evidence = @(Get-Content $gateLog | Where-Object { $_.StartsWith('PICTURE_EVIDENCE=') })
        if ($instrument.ExitCode -ne 0 -or $report -notmatch 'OK \(1 test\)' -or $evidence.Count -ne 1 -or $captures.Count -ne $expectedStages.Count) { throw '画面与倍速真实宿主证据不完整' }
        $result = $evidence[0].Substring('PICTURE_EVIDENCE='.Length) | ConvertFrom-Json
        if ($result.run -ne $run -or $result.platform -ne 'androidTablet' -or $result.width -le $result.height -or $result.height -lt 600 -or $result.aspect_count -ne 5 -or $result.speed_count -ne 9 -or $result.file_reloads -ne 0 -or $result.clock_after -le $result.clock_before) { throw '画面真实会话证据不符' }
        if ($result.font_scale_is_local_override -isnot [bool] -or $result.font_scale_is_local_override -or [Math]::Abs($result.font_scale - $systemFontScale) -gt .001) { throw '画面验收不得覆盖系统字号' }
        foreach ($key in 'aspect_restored','speed_restored','source_unchanged','native_properties','session_retained') {
            if ($result.$key -isnot [bool] -or !$result.$key) { throw "画面验收项目缺失：$key" }
        }
        foreach ($capture in $captures) {
            $dpr = $capture.width / $result.width
            if ($dpr -le 0 -or [Math]::Abs($capture.height / $dpr - $result.height) -gt .1) { throw '画面截图与逻辑视口不符' }
        }
        $fontScaleAfter = [double]::Parse((Invoke-Device @('shell','settings','get','system','font_scale') | Out-String).Trim(), [Globalization.CultureInfo]::InvariantCulture)
        if ($fontScaleAfter -ne $systemFontScale) { throw '验收期间系统字号设置变化' }
        Set-Content -LiteralPath "$output/font-scale-after.txt" -Value $fontScaleAfter -Encoding utf8NoBOM
        $result | Add-Member -NotePropertyName captures -NotePropertyValue @($captures.ToArray())
        $result | ConvertTo-Json -Depth 5 | Set-Content "$output/picture-evidence.json" -Encoding utf8NoBOM
        return
    }
    if ($AudioTitle) {
        $evidence = @(Get-Content $gateLog | Where-Object { $_.StartsWith('AUDIO_TITLE_EVIDENCE=') })
        if ($instrument.ExitCode -ne 0 -or $report -notmatch 'OK \(1 test\)' -or $evidence.Count -ne 1 -or $captures.Count -ne $expectedStages.Count) { throw '音频长曲名真实宿主证据不完整' }
        $result = $evidence[0].Substring('AUDIO_TITLE_EVIDENCE='.Length) | ConvertFrom-Json
        if ($result.run -ne $run -or $result.platform -ne 'androidTablet' -or $result.cases.Count -ne 1 -or $result.font_scale_is_local_override -isnot [bool] -or $result.font_scale_is_local_override -or [Math]::Abs($result.system_font_scale - $systemFontScale) -gt .001) { throw '音频验收运行标识或真实字体不符' }
        foreach ($key in 'title_complete','format_complete','controls_reachable','session_retained','source_files_unchanged') {
            if ($result.$key -isnot [bool] -or !$result.$key) { throw "音频验收缺失：$key" }
        }
        $case = $result.cases[0]
        if ($case.width -le 0 -or $case.height -le 0 -or [Math]::Min($case.width,$case.height) -lt 600 -or $case.wide -isnot [bool] -or $case.wide -ne ($visualOrientation -eq 'landscape') -or [Math]::Abs($case.font_scale - $systemFontScale) -gt .001) { throw '音频实际布局与真实方向不符' }
        foreach ($capture in $captures) {
            $dpr = $capture.width / $case.width
            if ($dpr -le 0 -or [Math]::Abs($capture.height / $dpr - $case.height) -gt .1) { throw '音频截图与逻辑视口不符' }
        }
        $fontScaleAfter = [double]::Parse((Invoke-Device @('shell','settings','get','system','font_scale') | Out-String).Trim(), [Globalization.CultureInfo]::InvariantCulture)
        if ($fontScaleAfter -ne $systemFontScale) { throw '验收期间系统字体设置变化' }
        Set-Content -LiteralPath "$output/font-scale-after.txt" -Value $fontScaleAfter -Encoding utf8NoBOM
        $result | Add-Member -NotePropertyName captures -NotePropertyValue @($captures.ToArray())
        $result | ConvertTo-Json -Depth 5 | Set-Content "$output/audio-title-evidence.json" -Encoding utf8NoBOM
        return
    }
    if ($DetailEntry) {
        $evidence = @(Get-Content $gateLog | Where-Object { $_.StartsWith('DETAIL_ENTRY_EVIDENCE=') })
        if ($instrument.ExitCode -ne 0 -or $report -notmatch 'OK \(1 test\)' -or $evidence.Count -ne 1 -or $captures.Count -ne $expectedStages.Count) { throw '详情真实入口未取得完整通过证据' }
        $result = $evidence[0].Substring('DETAIL_ENTRY_EVIDENCE='.Length) | ConvertFrom-Json
        if ($result.run -ne $run -or $result.platform -ne 'androidTablet' -or $result.enabled_hero_height -le $result.disabled_hero_height -or $result.enabled_play_top -le $result.disabled_play_top) { throw '详情几何证据不符' }
        if ($result.font_scale_is_local_override -isnot [bool] -or $result.font_scale_is_local_override -or [Math]::Abs($result.system_font_scale - $systemFontScale) -gt 0.001) { throw '详情验收不得覆盖系统字体倍率' }
        $fontScaleAfter = [double]::Parse((Invoke-Device @('shell','settings','get','system','font_scale') | Out-String).Trim(), [Globalization.CultureInfo]::InvariantCulture)
        if ($fontScaleAfter -ne $systemFontScale) { throw '验收期间系统字体设置变化' }
        Set-Content -LiteralPath "$output/font-scale-after.txt" -Value $fontScaleAfter -Encoding utf8NoBOM
        foreach ($key in 'portrait','library_entry','zero_scroll','full_title','controls_reachable','artwork_decoded','disabled_artwork_absent','source_files_unchanged','selector_title_complete','selector_switched_work','selector_labels_unique','local_artwork_roundtrip') {
            if ($result.$key -isnot [bool] -or !$result.$key) { throw "验收项目缺失：$key" }
        }
        $result | Add-Member -NotePropertyName captures -NotePropertyValue @($captures.ToArray())
        $result | ConvertTo-Json -Depth 5 | Set-Content "$output/detail-entry-evidence.json" -Encoding utf8NoBOM
        return
    }
    if ($SettingsIme) {
        $evidence = @(Get-Content $gateLog | Where-Object { $_.StartsWith('SETTINGS_IME_EVIDENCE=') })
        if ($instrument.ExitCode -ne 0 -or $report -notmatch 'OK \(1 test\)' -or $imeStageIndex -ne $imeStages.Count -or $evidence.Count -ne 1) { throw '设置输入法真机测试未取得完整通过证据' }
        $result = $evidence[0].Substring('SETTINGS_IME_EVIDENCE='.Length) | ConvertFrom-Json
        if ($result.run -ne $run -or $result.initial_inset -le 0 -or $result.reopened_inset -le 0 -or $result.platform -notin @('androidPhone','androidTablet')) { throw '设备证据与本轮输入法验收不符' }
        # 核对非零物理视口、逻辑尺寸与平台分类，避免原生运行器首帧前的默认值误判。
        if ($result.physical_width -le 0 -or $result.physical_height -le 0 -or $result.device_pixel_ratio -le 0 -or $result.logical_width -le 0 -or $result.logical_height -le 0) { throw '缺少有效真实视口证据' }
        if ([Math]::Abs($result.physical_width / $result.device_pixel_ratio - $result.logical_width) -gt 0.01 -or [Math]::Abs($result.physical_height / $result.device_pixel_ratio - $result.logical_height) -gt 0.01) { throw '逻辑视口与物理视口换算不符' }
        $expectedPlatform = if ([Math]::Min([double]$result.logical_width,[double]$result.logical_height) -ge 600) { 'androidTablet' } else { 'androidPhone' }
        if ($result.platform -ne $expectedPlatform) { throw '实际视口与平台分类不符' }
        if ($env:KONATA_SETTINGS_IME_BACK_GESTURE -eq '1') {
            $gestures = @(Get-Content "$output/ime-gesture.jsonl" | ForEach-Object { $_ | ConvertFrom-Json })
            $expectedDisplay = "$([int]$result.physical_width)x$([int]$result.physical_height)"
            if ($gestures.Count -ne 2 -or $gestures[0].stage -ne 'back' -or $gestures[1].stage -ne 'second-back' -or @($gestures | Where-Object { $_.route -ne 'system-edge-touch-injection' -or $_.display -ne $expectedDisplay }).Count) { throw '系统边缘触摸与真实视口证据不一致' }
            $result | Add-Member -NotePropertyName return_route -NotePropertyValue 'system-edge-touch-injection'
        } else {
            $result | Add-Member -NotePropertyName return_route -NotePropertyValue 'adb-keyevent'
        }
        $samplePrefix = "SETTINGS_IME_SWITCH_SAMPLE=$run/"
        $samples = @(Get-Content $gateLog | Where-Object { $_.StartsWith($samplePrefix) } | ForEach-Object { $_.Substring($samplePrefix.Length) | ConvertFrom-Json })
        if ($result.switch_ime_stable_inset -le 0 -or $samples.Count -lt 11 -or $samples.Count -ne $result.switch_ime_sample_count) { throw '缺少输入框切换后连续稳定遮挡证据' }
        for ($i = 0; $i -lt $samples.Count; $i++) {
            if ($samples[$i].index -ne $i -or $samples[$i].focus_retained -ne $true -or ($i -gt 0 -and $samples[$i].elapsed_ms -lt $samples[$i-1].elapsed_ms)) { throw '切换采样顺序或焦点证据不一致' }
        }
        if (@($samples | Where-Object { $_.inset_dp -le 0 }).Count -ne $result.switch_ime_zero_samples) { throw '切换遮挡零值证据不一致' }
        $lastSamples = @($samples | Select-Object -Last 11)
        if (@($lastSamples | Where-Object { $_.inset_dp -ne $result.switch_ime_stable_inset -or $_.focus_retained -ne $true }).Count) { throw '第二编辑器稳定证据不一致' }
        foreach ($key in 'system_input','system_delete','system_back','same_editor_after_ime','switch_editor','second_system_input','first_back_page_retained','second_back_page_retained') {
            if ($result.$key -isnot [bool] -or !$result.$key) { throw "验收项目缺失：$key" }
        }
        if ($captures.Count -ne $expectedStages.Count -or $result.network_cards_complete -ne $true -or $result.font_scale_is_local_override -isnot [bool] -or $result.font_scale_is_local_override -or [Math]::Abs($result.system_font_scale - $systemFontScale) -gt .001) { throw '设置网络卡头或真实字体证据不完整' }
        foreach ($capture in $captures) {
            if ($capture.width -ne $result.physical_width -or $capture.height -ne $result.physical_height) { throw '设置截图与真实视口不一致' }
        }
        $fontScaleAfter = [double]::Parse((Invoke-Device @('shell','settings','get','system','font_scale') | Out-String).Trim(), [Globalization.CultureInfo]::InvariantCulture)
        if ($fontScaleAfter -ne $systemFontScale) { throw '验收期间系统字体设置变化' }
        Set-Content -LiteralPath "$output/font-scale-after.txt" -Value $fontScaleAfter -Encoding utf8NoBOM
        $result | Add-Member -NotePropertyName captures -NotePropertyValue @($captures.ToArray())
        $result | Add-Member -NotePropertyName switch_ime_samples -NotePropertyValue $samples
        $result | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$output/settings-evidence.json" -Encoding utf8NoBOM
        return
    }
    $evidence = @(Get-Content $gateLog | Where-Object { $_.StartsWith('ANDROID_DOCUMENT_TREE_EVIDENCE=') })
    if ($instrument.ExitCode -ne 0 -or $report -notmatch 'OK \(1 test\)' -or $evidence.Count -ne 1) { throw '真机测试未取得完整通过证据' }
    $result = $evidence[0].Substring('ANDROID_DOCUMENT_TREE_EVIDENCE='.Length) | ConvertFrom-Json
    if ($result.fixture -ne $folder) { throw '设备证据与本轮夹具不符' }
    foreach ($key in 'realPersistedGrant','crossChunkRead','activeFileRevocation','oldSessionDenied','newSessionDenied','permissionMessage','regrantedRead','finalRelease') {
        if ($result.$key -isnot [bool] -or !$result.$key) { throw "验收项目缺失：$key" }
    }
} finally {
    foreach ($proc in @($watcher,$instrument)) { if ($proc -and !$proc.HasExited) { $proc.Kill(); $proc.WaitForExit() } }
    $cleanupErrors = @()
    if ($created) {
        foreach ($argsList in @(@('shell','rm','-f',"$remote/$marker"),@('shell','rmdir',$remote))) {
            try { $null = Invoke-Device $argsList } catch { $cleanupErrors += $_.Exception.Message }
        }
    }
    for ($i=$installed.Count-1; $i -ge 0; $i--) {
        try { $null = Invoke-Device @('uninstall',$installed[$i]) } catch { $cleanupErrors += $_.Exception.Message }
    }
    if ($null -ne $rotationBefore) {
        try {
            $current = (Invoke-Device @('shell','wm','user-rotation') | Out-String).Trim()
            if ($current -ne $rotationBefore.mode) {
                if ($rotationBefore.mode -eq 'free') { $null = Invoke-Device @('shell','wm','user-rotation','free') }
                else { $null = Invoke-Device @('shell','wm','user-rotation','lock',$rotationBefore.mode.Substring(5)) }
            }
            $user = (Invoke-Device @('shell','settings','get','system','user_rotation') | Out-String).Trim()
            if ($user -ne $rotationBefore.user) { $null = Invoke-Device @('shell','settings','put','system','user_rotation',$rotationBefore.user) }
            $restored = [pscustomobject]@{
                mode=(Invoke-Device @('shell','wm','user-rotation') | Out-String).Trim()
                user=(Invoke-Device @('shell','settings','get','system','user_rotation') | Out-String).Trim()
                auto=(Invoke-Device @('shell','settings','get','system','accelerometer_rotation') | Out-String).Trim()
            }
            $restored | ConvertTo-Json | Set-Content "$output/rotation-restored.json" -Encoding utf8NoBOM
            if ($restored.mode -ne $rotationBefore.mode -or $restored.user -ne $rotationBefore.user -or $restored.auto -ne $rotationBefore.auto) { throw '系统方向设置未恢复原值' }
        } catch { $cleanupErrors += $_.Exception.Message }
    }
    if ((@(Get-Inventory) -join '|') -ne ($before -join '|')) { $cleanupErrors += '设备包库存未恢复' }
    if ($cleanupErrors) { throw ($cleanupErrors -join '，') }
}
