# 仅解析当前任务需要的本机工具；显式配置无效时拒绝偷偷切换 SDK。
function Initialize-KonataToolchain {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [switch]$Flutter,
        [switch]$Android,
        [switch]$Java,
        [switch]$BuildTools
    )
    $local = @{}
    $localFile = Join-Path $RepoRoot 'apps/konata/android/local.properties'
    if (($Flutter -or $Android -or $BuildTools) -and (Test-Path -LiteralPath $localFile -PathType Leaf)) {
        foreach ($line in [IO.File]::ReadAllLines($localFile)) {
            if ($line -match '^\s*(flutter\.sdk|sdk\.dir)\s*=\s*(.*)$') {
                if (($Matches[1] -eq 'flutter.sdk' -and !$Flutter) -or ($Matches[1] -eq 'sdk.dir' -and !$Android -and !$BuildTools)) { continue }
                if ($local.ContainsKey($Matches[1])) { throw "重复 SDK 配置：$($Matches[1])" }
                if (!$Matches[2].Trim()) { throw "空 SDK 配置：$($Matches[1])" }
                $local[$Matches[1]] = $Matches[2].Trim().Replace('\\', '\').Replace('\:', ':').Replace('\ ', ' ')
            }
        }
    }

    function Resolve-Root([string]$Label, [string]$Configured, [string]$Command, [string]$LocalDefault, [string[]]$Markers) {
        function Test-Root([string]$Candidate) {
            if (!$Candidate -or ![IO.Path]::IsPathFullyQualified($Candidate)) { return }
            $root = [IO.Path]::GetFullPath($Candidate)
            if (@($Markers | Where-Object { !(Test-Path -LiteralPath (Join-Path $root $_) -PathType Leaf) }).Count -eq 0) { return $root }
        }
        if ($Configured) {
            $root = Test-Root $Configured
        } else {
            $root = Test-Root $LocalDefault
            if (!$root) {
                $discovered = Get-Command $Command -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($discovered) { $root = Test-Root (Split-Path (Split-Path $discovered.Source -Parent) -Parent) }
            }
        }
        if ($root) { return $root }
        throw "未找到完整的 $Label 工具链；显式配置：$Configured"
    }

    function Prepend-Bin([string]$Bin) {
        $rest = @($env:PATH -split ';' | Where-Object { $_ -and $_.Trim('"').Replace('/','\').TrimEnd('\') -ne $Bin.Replace('/','\').TrimEnd('\') })
        $env:PATH = (@($Bin) + $rest) -join ';'
    }

    $result = [ordered]@{ Flutter = $null; Dart = $null; AndroidSdk = $null; Adb = $null; JavaHome = $null; Keytool = $null; BuildTools = $null; Aapt = $null; ApkSigner = $null }
    if ($Flutter) {
        $configured = if ($local['flutter.sdk']) { $local['flutter.sdk'] } else { $env:FLUTTER_ROOT }
        $sdk = Resolve-Root 'Flutter/Dart' $configured 'flutter' 'D:/FlutterSDK' @('bin/flutter.bat','bin/dart.bat')
        $result.Flutter = Join-Path $sdk 'bin/flutter.bat'
        $result.Dart = Join-Path $sdk 'bin/dart.bat'
    }
    if ($Android -or $BuildTools) {
        $configured = if ($local['sdk.dir']) { $local['sdk.dir'] } elseif ($env:ANDROID_HOME) { $env:ANDROID_HOME } else { $env:ANDROID_SDK_ROOT }
        $sdk = Resolve-Root 'Android SDK' $configured 'adb' 'D:/AndroidSDK' @('platform-tools/adb.exe')
        $result.AndroidSdk = $sdk
        $result.Adb = Join-Path $sdk 'platform-tools/adb.exe'
        if ($BuildTools) {
            $tools = Get-ChildItem -LiteralPath (Join-Path $sdk 'build-tools') -Directory |
                Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' -and
                    (Test-Path -LiteralPath (Join-Path $_.FullName 'aapt.exe') -PathType Leaf) -and
                    (Test-Path -LiteralPath (Join-Path $_.FullName 'apksigner.bat') -PathType Leaf) } |
                Sort-Object { [version]$_.Name } -Descending | Select-Object -First 1
            if (!$tools) { throw '缺少完整的 Android Build Tools' }
            $result.BuildTools = $tools.FullName
            $result.Aapt = Join-Path $tools.FullName 'aapt.exe'
            $result.ApkSigner = Join-Path $tools.FullName 'apksigner.bat'
        }
    }
    if ($Java) {
        $jdk = Resolve-Root 'JDK' $env:JAVA_HOME 'java' 'D:/JDK' @('bin/java.exe','bin/javac.exe','bin/keytool.exe')
        $result.JavaHome = $jdk
        $result.Keytool = Join-Path $jdk 'bin/keytool.exe'
    }
    # 所需工具全部校验通过后再设置进程环境，失败不会留下半套配置。
    if ($result.Flutter) {
        $bin = Split-Path $result.Flutter -Parent
        $env:FLUTTER_ROOT = Split-Path $bin -Parent
        Prepend-Bin $bin
    }
    if ($result.AndroidSdk) {
        $env:ANDROID_HOME = $result.AndroidSdk
        $env:ANDROID_SDK_ROOT = $result.AndroidSdk
    }
    if ($result.JavaHome) {
        $env:JAVA_HOME = $result.JavaHome
        Prepend-Bin (Join-Path $result.JavaHome 'bin')
    }
    return [pscustomobject]$result
}
