param(
    [Parameter(Mandatory)][ValidatePattern('^[a-zA-Z0-9_-]+$')][string]$StageTag,
    [switch]$PrepareOnly,
    [switch]$DetailEntry
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$root = Split-Path $PSScriptRoot -Parent
$app = Join-Path $root 'apps/konata'
$prepared = if ($DetailEntry) { $env:KONATA_DETAIL_ENTRY_PREPARED } else { $env:KONATA_SAF_PREPARED }
$prefix = if ($DetailEntry) { 'KonataDetailEntry-' } else { 'KonataSAFAudit-' }
$folder = $prefix + [guid]::NewGuid().ToString('N')
if ($prepared -and !$PrepareOnly) {
    $folder = Split-Path $prepared -Leaf
    if ($folder -notmatch ('^' + [regex]::Escape($prefix) + '[0-9a-f]{32}$')) { throw '已准备的夹具标识无效' }
}
$attempt = if ($prepared -and !$PrepareOnly) { [guid]::NewGuid().ToString('N') } else { $folder }
$output = Join-Path $root ".agent-work/benchmarks/$StageTag/$attempt"
$null = New-Item -ItemType Directory -Path $output
$lane = if ($DetailEntry) { 'android_detail_audit' } else { 'android_saf_audit' }
$package = "com.anime.konata.$lane.validation"
$run = $folder.Substring($prefix.Length)
$runnerPackage = "$package.test"
$serial = $env:KONATA_ANDROID_AUDIT_DEVICE
$sdk = if ($env:ANDROID_HOME) { $env:ANDROID_HOME } else { 'D:/AndroidSDK' }
$adb = Join-Path $sdk 'platform-tools/adb.exe'
$tools = Get-ChildItem (Join-Path $sdk 'build-tools') -Directory |
    Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
    Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
if (!$tools) { throw '缺少 Android 构建工具' }
if (!$env:JAVA_HOME -and (Test-Path 'D:/JDK/bin/java.exe')) { $env:JAVA_HOME = 'D:/JDK' }
if ($env:JAVA_HOME) { $env:Path = (Join-Path $env:JAVA_HOME 'bin') + ';' + $env:Path }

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

if (!$PrepareOnly) { Assert-DeviceReady }
$env:KONATA_ISOLATED_VALIDATION = '1'
$env:KONATA_SAF_INSTRUMENTATION = '1'
$target = if ($DetailEntry) { 'integration_test/android_detail_runtime_test.dart' } else { 'integration_test/android_document_tree_runtime_test.dart' }
$defines = @("KONATA_LANE=$lane", $(if ($DetailEntry) { "KONATA_DETAIL_ENTRY_RUN=$run" } else { "KONATA_SAF_FIXTURE=$folder" }))
if (!$prepared -or $PrepareOnly) { Push-Location $app
try {
    & flutter build apk --debug --target-platform android-arm64 -t $target "--dart-define=$($defines[0])" "--dart-define=$($defines[1])" *> "$output/app-build.log"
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
    $badging = & (Join-Path $tools.FullName 'aapt.exe') dump badging $apk
    if ($LASTEXITCODE -or !($badging -match ("^package: name='" + [regex]::Escape($id) + "'"))) { throw "隔离包标识不符：$id" }
    $cert = & (Join-Path $tools.FullName 'apksigner.bat') verify --print-certs $apk
    $signer = @($cert | Select-String '^Signer #1 certificate SHA-256 digest: ([a-fA-F0-9]{64})$')
    if ($LASTEXITCODE -or $signer.Count -ne 1) { throw "签名核验失败：$id" }
    [pscustomobject]@{package=$id; sha256=(Get-FileHash $apk).Hash; signer=$signer[0].Matches[0].Groups[1].Value}
}
if ($proof[0].signer -ne $proof[1].signer) { throw '运行器与应用签名不一致' }
if ($prepared -and !$PrepareOnly) {
    $expected = Get-Content -LiteralPath (Join-Path $prepared 'packages.json') -Raw | ConvertFrom-Json
    foreach ($item in $proof) {
        $verified = @($expected | Where-Object { $_.package -eq $item.package -and $_.sha256 -eq $item.sha256 -and $_.signer -eq $item.signer })
        if ($verified.Count -ne 1) { throw '已准备证据与当前安装包不一致' }
    }
}
$manifest = & (Join-Path $tools.FullName 'aapt.exe') dump xmltree $runnerApk AndroidManifest.xml
if ($LASTEXITCODE -or !($manifest -match ('android:targetPackage\([^)]*\)="' + [regex]::Escape($package) + '"')) -or !($manifest -match '"androidx.test.runner.AndroidJUnitRunner"')) { throw '测试运行器目标不匹配' }
$proof | ConvertTo-Json | Set-Content -LiteralPath "$output/packages.json" -Encoding utf8NoBOM
Write-Output "隔离包核验完成：$output"
if ($PrepareOnly) { return }

Assert-DeviceReady
$launcher = (Invoke-Device @('shell','cmd','package','resolve-activity','--brief','-a','android.intent.action.MAIN','-c','android.intent.category.HOME') | Select-Object -Last 1).Trim().Split('/')[0]
if (!$launcher -or $launcher -notmatch '^[a-zA-Z0-9_.]+$') { throw '无法确认原桌面启动器' }
$before = @(Get-Inventory)
$rotationBefore = $null
if ($DetailEntry) {
    # 只接受可核验且可恢复的真实系统方向，不修改显示尺寸或密度。
    $mode = (Invoke-Device @('shell','wm','user-rotation') | Out-String).Trim()
    $userRotation = (Invoke-Device @('shell','settings','get','system','user_rotation') | Out-String).Trim()
    $accelerometer = (Invoke-Device @('shell','settings','get','system','accelerometer_rotation') | Out-String).Trim()
    $size = @(Invoke-Device @('shell','wm','size'))
    if ($mode -notmatch '^(free|lock [0-3])$' -or $userRotation -notmatch '^[0-3]$' -or $accelerometer -notmatch '^[01]$' -or $size.Count -ne 1 -or $size[0] -notmatch '^Physical size: (\d+)x(\d+)$') { throw '无法保全原始真实屏幕方向' }
    $physicalWidth = [int]$Matches[1]; $physicalHeight = [int]$Matches[2]
    if ($physicalWidth -eq $physicalHeight) { throw '不能确定物理屏幕竖屏方向' }
    $portraitRotation = if ($physicalWidth -lt $physicalHeight) { '0' } else { '1' }
    $rotationBefore = [pscustomobject]@{mode=$mode;user=$userRotation;auto=$accelerometer;physical=$size[0];portrait=$portraitRotation}
    $rotationBefore | ConvertTo-Json | Set-Content "$output/rotation-before.json" -Encoding utf8NoBOM
}
$installed = [Collections.Generic.List[string]]::new()
$remote = "/sdcard/Documents/$folder"
$marker = 'KonataSAFMarker.bin'
$created = $false
$instrument = $null
$watcher = $null
$gateLog = Join-Path $output 'gate.log'
"SAF_FIXTURE=$folder" | Set-Content $gateLog -Encoding utf8NoBOM
try {
    if ($null -ne $rotationBefore) {
        $null = Invoke-Device @('shell','wm','user-rotation','lock',$rotationBefore.portrait)
        $locked = (Invoke-Device @('shell','wm','user-rotation') | Out-String).Trim()
        if ($locked -ne "lock $($rotationBefore.portrait)") { throw '系统未接受真实竖屏请求' }
        Add-Content $gateLog "DETAIL_ENTRY_ROTATION=$locked" -Encoding utf8NoBOM
    }
    foreach ($pair in @(@($package,$appApk),@($runnerPackage,$runnerApk))) {
        $id,$apk = $pair
        if ((Get-FileHash $apk).Hash -ne ($proof | Where-Object package -eq $id).sha256) { throw '安装前包哈希发生变化' }
        Install-AuditPackage $id $apk
        $installed.Add($id)
    }
    if (!$DetailEntry) {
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
    if (!$DetailEntry) {
    $watcher = Start-Process pwsh -ArgumentList @('-NoProfile','-File',("`"$PSScriptRoot/android_saf_picker.ps1`""),'-Serial',$serial,'-Output',("`"$output`""),'-GatePid',$instrument.Id) -PassThru -WindowStyle Hidden
    }
    $seen = [Collections.Generic.HashSet[string]]::new()
    $deadline = (Get-Date).AddMinutes(8)
    $startedAt = Get-Date
    $foregroundLaunchAttempted = $false
    $pickerReady = $false
    $captures = [Collections.Generic.List[object]]::new()
    do {
        $lines = Invoke-Device @('logcat','-d','-v','epoch',"--uid=$uid",'-s','flutter:I')
        foreach ($line in $lines) {
            if ($line -notmatch '^\s*(\d+)\.\d+\s' -or [long]$Matches[1] -lt [long]$deviceStart) { continue }
            if ($DetailEntry) {
                if ($line -match ('DETAIL_ENTRY_READY=' + [regex]::Escape($run) + '$')) { $pickerReady = $true; continue }
                if ($line -match ('DETAIL_ENTRY_CAPTURE=' + [regex]::Escape($run) + '/(artwork|disabled)/(\d+)x(\d+)$')) {
                    $record = $Matches[0]; $stage = $Matches[1]; $width = [int]$Matches[2]; $height = [int]$Matches[3]
                    if ($seen.Contains($record)) { continue }
                    $expectedStages = @('artwork','disabled')
                    if ($captures.Count -ge 2 -or $expectedStages[$captures.Count] -ne $stage -or $width -le 0 -or $height -le $width) { throw '截图阶段或真实竖屏尺寸错误' }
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
                    $null = Invoke-Device @('shell','run-as',$package,'touch',"files/konata-detail-$run-$stage.ack")
                    $null = $seen.Add($record)
                    Add-Content $gateLog $record -Encoding utf8NoBOM
                } elseif ($line -match 'DETAIL_ENTRY_EVIDENCE=\{.*\}$') {
                    $record=$Matches[0]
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
    if ($DetailEntry) {
        $evidence = @(Get-Content $gateLog | Where-Object { $_.StartsWith('DETAIL_ENTRY_EVIDENCE=') })
        if ($instrument.ExitCode -ne 0 -or $report -notmatch 'OK \(1 test\)' -or $evidence.Count -ne 1 -or $captures.Count -ne 2) { throw '详情真实入口未取得完整通过证据' }
        $result = $evidence[0].Substring('DETAIL_ENTRY_EVIDENCE='.Length) | ConvertFrom-Json
        if ($result.run -ne $run -or $result.platform -ne 'androidTablet' -or $result.process_font_scale -ne 2 -or $result.enabled_hero_height -le $result.disabled_hero_height -or $result.enabled_play_top -le $result.disabled_play_top) { throw '详情几何证据不符' }
        foreach ($key in 'portrait','library_entry','zero_scroll','full_title','controls_reachable','artwork_decoded','disabled_artwork_absent','source_files_unchanged') {
            if ($result.$key -isnot [bool] -or !$result.$key) { throw "验收项目缺失：$key" }
        }
        $result | Add-Member -NotePropertyName captures -NotePropertyValue @($captures.ToArray())
        $result | ConvertTo-Json -Depth 5 | Set-Content "$output/detail-entry-evidence.json" -Encoding utf8NoBOM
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
