param(
    [Parameter(Mandatory=$true)][ValidatePattern('^[a-zA-Z0-9_-]+$')][string]$StageTag
)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$root = Split-Path $PSScriptRoot -Parent
$serial = $env:KONATA_ANDROID_AUDIT_DEVICE
if ($serial -notmatch '^[a-zA-Z0-9_-]+$') { throw '需要明确的 USB 真机序列号' }
. (Join-Path $PSScriptRoot 'toolchain.ps1')
$toolchain = Initialize-KonataToolchain -RepoRoot $root -Flutter -Android -Java -BuildTools
$adb = $toolchain.Adb
$aapt = $toolchain.Aapt
$package = 'com.anime.konata.android_audit.profile'
$output = Join-Path $root ".agent-work/benchmarks/$StageTag-$serial.json"
if (Test-Path $output) { throw '性能证据已经存在，禁止覆盖' }
function Get-InstalledPackages {
    $lines = @(& $adb -s $serial shell pm list packages com.anime.konata)
    if ($LASTEXITCODE -ne 0) { throw '设备包名探测失败' }
    return $lines
}
$abi = (& $adb -s $serial shell getprop ro.product.cpu.abi | Out-String).Trim()
if ($LASTEXITCODE -ne 0 -or $abi -ne 'arm64-v8a') { throw '此轮真机性能采样仅支持已确认的 arm64-v8a 设备' }
$before = @(Get-InstalledPackages)
if ($before -contains "package:$package" -or $before -contains 'package:com.anime.konata.profile') {
    throw '目标隔离或默认 profile 包已存在，禁止覆盖'
}
$previousOutput = $env:KONATA_BENCHMARK_OUTPUT
$env:KONATA_BENCHMARK_OUTPUT = $output
Push-Location (Join-Path $root 'apps/konata')
try {
    # 先独立构建并核对真实 APK 包名，之后仅安装已确认的二进制。
    & $toolchain.Flutter build apk --profile --target-platform=android-arm64 --target=integration_test/runtime_workload_android_test.dart --dart-define=KONATA_LANE=android_audit
    if ($LASTEXITCODE -ne 0) { throw '独立 profile APK 构建失败' }
    $apk = (Resolve-Path 'build/app/outputs/flutter-apk/app-profile.apk').Path
    $badging = @(& $aapt dump badging $apk)
    if ($LASTEXITCODE -ne 0 -or @($badging | Where-Object { $_ -match "^package: name='$([regex]::Escape($package))'" }).Count -ne 1) {
        throw 'APK 包名不符合隔离规则，拒绝安装'
    }
    & $toolchain.Flutter drive --profile --no-pub --keep-app-running --use-application-binary=$apk --driver=test_driver/runtime_workload.dart --target=integration_test/runtime_workload_android_test.dart --dart-define=KONATA_LANE=android_audit -d $serial
    if ($LASTEXITCODE -ne 0) { throw '设备 profile 负载测试失败' }
    if (!(Test-Path $output)) { throw '设备未回传实测证据' }
    $result = Get-Content -Raw -Encoding UTF8 $output | ConvertFrom-Json
    if ($result.build_mode -ne 'profile' -or $result.samples.Count -ne 5) { throw '未取得 profile 五轮证据' }
    foreach ($sample in $result.samples) {
        if ($sample.frame_count -le 0 -or $sample.build_us.Count -ne $sample.frame_count -or $sample.raster_us.Count -ne $sample.frame_count -or $sample.total_span_us.Count -ne $sample.frame_count -or $sample.refresh_hz -le 0 -or $sample.cpu_us -le 0) {
            throw '帧时间或处理器数据不完整'
        }
    }
    Write-Output "已取得五轮真实 profile 帧时间：$output"
} finally {
    Pop-Location
    $env:KONATA_BENCHMARK_OUTPUT = $previousOutput
    $current = @(Get-InstalledPackages)
    if ($current -contains "package:$package") {
        & $adb -s $serial uninstall $package
        if ($LASTEXITCODE -ne 0) { throw '隔离 profile 测试包清理失败' }
    }
    $after = @(Get-InstalledPackages)
    if ((($before | Sort-Object) -join "`n") -ne (($after | Sort-Object) -join "`n")) { throw '测试前后 Konata 包清单发生非预期变化' }
}
