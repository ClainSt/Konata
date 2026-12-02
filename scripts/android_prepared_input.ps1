# 准备包只绑定已暂存的完整源码树、明确构建目标及所用工具链版本。
function Get-KonataPreparedInput {
    param(
        [Parameter(Mandatory)][string]$RepoRoot,
        [Parameter(Mandatory)]$Toolchain,
        [Parameter(Mandatory)][string]$Target,
        [Parameter(Mandatory)][string[]]$Defines
    )
    & git -C $RepoRoot diff --quiet --
    if ($LASTEXITCODE -ne 0) { throw '准备包要求所有跟踪改动已暂存' }
    $untracked = @(& git -C $RepoRoot ls-files --others --exclude-standard)
    if ($LASTEXITCODE -ne 0 -or $untracked.Count -ne 0) { throw '准备包要求未跟踪源码已暂存' }
    $tree = (& git -C $RepoRoot write-tree | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $tree -notmatch '^[0-9a-f]{40,64}$') { throw '无法确定准备包源码树' }

    $flutterRoot = Split-Path (Split-Path $Toolchain.Flutter -Parent) -Parent
    $versions = [ordered]@{}
    foreach ($marker in @(
        (Join-Path $flutterRoot 'bin/cache/flutter.version.json'),
        (Join-Path $flutterRoot 'bin/cache/dart-sdk/version'),
        (Join-Path $Toolchain.JavaHome 'release'),
        (Join-Path $Toolchain.BuildTools 'source.properties')
    )) {
        $item = Get-Item -LiteralPath $marker
        if ($item.PSIsContainer) { throw '工具链版本标记无效' }
        $versions[$item.FullName] = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash
    }

    return ([ordered]@{
        tree = $tree
        target = $Target
        defines = $Defines
        flutter = $Toolchain.Flutter
        dart = $Toolchain.Dart
        androidSdk = $Toolchain.AndroidSdk
        javaHome = $Toolchain.JavaHome
        buildTools = $Toolchain.BuildTools
        versions = $versions
        scraperPackage = ($env:KONATA_SCRAPER_PACKAGE -eq '1')
        releaseValidation = ($env:KONATA_RELEASE_VALIDATION -eq '1')
    } | ConvertTo-Json -Depth 5 -Compress)
}
