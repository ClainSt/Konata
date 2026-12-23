# 双端交付成功后，仅回收上次发布记录中可确认身份的安装包。
param([string] $FanartRelayBase = '', [switch] $VerifyPublished)
$ErrorActionPreference = 'Stop'

function Assert-ReleasePath([string] $Path) {
    $item = Get-Item -LiteralPath $Path -Force
    while ($null -ne $item) {
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "拒绝链接路径 $Path" }
        $item = if ($item.PSIsContainer) { $item.Parent } else { $item.Directory }
    }
}

function Get-ReleaseHash([string] $Path) {
    (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Get-ReleaseNames([string] $Version) {
    if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw '缺少有效的正式版本号。' }
    @{
        Windows = "Konata-v$Version-windows-x64-portable.zip"
        Android = "Konata-v$Version-android-arm64-v8a.apk"
    }
}

function Remove-VerifiedCopies($Record, [string] $Destination, [string] $Build) {
    $names = Get-ReleaseNames $Record.version
    $check = Join-Path $Destination "acceptance-v$($Record.version)"
    $copies = @{
        "$check/public-$($names.Windows)" = $Record.windowsSha256
        "$check/public-$($names.Android)" = $Record.androidSha256
        "$Build/app/outputs/apk/release/app-arm64-v8a-release.apk" = $Record.androidSha256
        "$Build/app/outputs/flutter-apk/app-arm64-v8a-release.apk" = $Record.androidSha256
    }
    foreach ($path in $copies.Keys) {
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        Assert-ReleasePath $path
        if ((Get-ReleaseHash $path) -eq $copies[$path]) {
            Remove-Item -LiteralPath $path
        }
    }
}

function Test-PublishedRelease {
    $root = Split-Path -Parent $PSScriptRoot
    $record = Get-Content -LiteralPath "$root/release/latest-build.json" -Raw | ConvertFrom-Json
    $names = Get-ReleaseNames $record.version
    $destination = Join-Path (Split-Path -Parent $root) 'Konata-builds'
    $client = [Net.Http.HttpClient]::new()
    try {
        foreach ($platform in 'Windows','Android') {
            $name = $names[$platform]
            $expected = $record."${platform}Sha256"
            $local = if ($platform -eq 'Windows') { $record.windowsZip } else { $record.androidApk }
            Assert-ReleasePath $local
            if ((Split-Path $local -Leaf) -ne $name -or (Get-ReleaseHash $local) -ne $expected) {
                throw "本地正式包校验失败 $name"
            }
            $url = "https://github.com/ClainSt/Konata/releases/download/v$($record.version)/$name"
            $stream = $client.GetStreamAsync($url).GetAwaiter().GetResult()
            try { $actual = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash }
            finally { $stream.Dispose() }
            if ($actual -ne $expected) { throw "公开下载校验失败 $name" }
            Write-Host "公开下载校验通过 $name $actual"
        }
    } finally { $client.Dispose() }
    Remove-VerifiedCopies $record $destination "$root/apps/konata/build"
}

function Remove-PreviousPackages($Previous, [string] $Destination) {
    if (!$Previous) { return }
    $folder = Split-Path -Parent $Previous.windowsZip
    if (!(Test-Path -LiteralPath $folder)) { return }
    $folder = (Get-Item -LiteralPath $folder).FullName
    Assert-ReleasePath $folder
    if ($Previous.commit -notmatch '^[0-9a-f]{40}$' -or $Previous.version -notmatch '^\d+\.\d+\.\d+$') {
        throw '上一版记录无效，保留原文件。'
    }
    $id = $Previous.commit.Substring(0, 7)
    $names = Get-ReleaseNames $Previous.version
    $zip = Join-Path $folder $names.Windows
    $apk = Join-Path $folder $names.Android
    # 兼容首个公开版本之前包含提交号和构建号的整对内部包名。
    if ($zip -ne $Previous.windowsZip) {
        $prefix = "Konata-$($Previous.version)"
        $zip = Join-Path $folder "$prefix-windows-x64-$id.zip"
        $apk = Join-Path $folder "$prefix-$([int]$Previous.androidVersionCode)-android-arm64-$id.apk"
    }
    if ((Split-Path $folder -Parent) -ne $Destination -or
        (Split-Path $folder -Leaf) -notmatch "^Konata_V3_双端正式版_R\d+_$id$" -or
        $zip -ne $Previous.windowsZip -or $apk -ne $Previous.androidApk) {
        throw '旧包目录或名称不符，保留原文件。'
    }

    $packages = @{ $zip = $Previous.windowsSha256; $apk = $Previous.androidSha256 }
    foreach ($file in $packages.Keys) {
        if (!(Test-Path -LiteralPath $file -PathType Leaf)) { continue }
        Assert-ReleasePath $file
        if ((Get-ReleaseHash $file) -ne $packages[$file]) { throw "旧包内容已变更，保留原文件 $file" }
    }
    foreach ($file in $packages.Keys) {
        if (Test-Path -LiteralPath $file -PathType Leaf) { Remove-Item -LiteralPath $file }
    }

    # 仅在目录里只剩标准符号和清单时归档，目录内的其他资料保持原位。
    $symbols = Join-Path $folder '符号'
    if (!(Test-Path -LiteralPath $symbols -PathType Container)) { return }
    Assert-ReleasePath $symbols
    $names = @('app.windows-x64.symbols', 'app.android-arm64.symbols', 'native-debug-symbols.zip')
    $entries = @(Get-ChildItem -LiteralPath $folder -Force)
    $files = @(Get-ChildItem -LiteralPath $symbols -Force)
    if ($entries.Count -ne 2 -or $entries.Name -notcontains 'SHA256SUMS.txt' -or
        $files.Count -ne 3 -or ($files | Where-Object { $_.PSIsContainer -or $_.Name -notin $names })) { return }
    $manifest = Join-Path $folder 'SHA256SUMS.txt'
    Assert-ReleasePath $manifest
    $lines = Get-Content -LiteralPath $manifest
    foreach ($file in $files) {
        Assert-ReleasePath $file.FullName
        if ($lines -notcontains "$(Get-ReleaseHash $file.FullName)  符号/$($file.Name)") { return }
    }
    $history = Join-Path $Destination '历史版本符号'
    if (!(Test-Path -LiteralPath $history)) { $null = New-Item -ItemType Directory -Path $history }
    Assert-ReleasePath $history
    $archive = Join-Path $history $id
    if (Test-Path -LiteralPath $archive) { $archive = Join-Path $history (Split-Path $folder -Leaf) }
    if (Test-Path -LiteralPath $archive) { return }
    Move-Item -LiteralPath $symbols -Destination $archive
    Move-Item -LiteralPath $manifest -Destination $archive
    [IO.Directory]::Delete($folder, $false)
}

function New-WindowsArchive([string] $Source, [string] $Zip) {
    $expected = @{}
    $out = [IO.Compression.ZipFile]::Open($Zip, 'Create')
    try {
        foreach ($file in Get-ChildItem -LiteralPath $Source -Recurse -File -Force) {
            $name = [IO.Path]::GetRelativePath($Source, $file.FullName).Replace('\', '/')
            # 调试运行生成的本机路径清单不属于发布目录。
            if ($name -eq 'native_assets.json') { continue }
            if ($name -notmatch '^(Konata\.exe|[\w-]+\.dll|data/.+|licenses/.+)$' -or
                $name -match '\.(pdb|key|jks|p12|db|sqlite|log)$') { throw "非交付文件 $name" }
            Assert-ReleasePath $file.FullName
            # 只在归档内添加便携目录，解压更新时与现有 Konata 文件夹合并。
            $entryName = "Konata/$name"
            $expected[$entryName] = Get-ReleaseHash $file.FullName
            $null = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($out, $file.FullName, $entryName)
        }
    } finally { $out.Dispose() }
    foreach ($name in 'Konata.exe','libmpv-2.dll','data/app.so','flutter_windows.dll','cnativeapi.dll','sqlite3.dll','licenses/LICENSE') {
        if (!$expected.ContainsKey("Konata/$name")) { throw "缺少 Windows 发布文件 $name" }
    }
    $archive = [IO.Compression.ZipFile]::OpenRead($Zip)
    try {
        foreach ($entry in $archive.Entries) {
            $stream = $entry.Open()
            try { $digest = (Get-FileHash -InputStream $stream -Algorithm SHA256).Hash }
            finally { $stream.Dispose() }
            if ($digest -ne $expected[$entry.FullName]) { throw "压缩包校验失败 $($entry.FullName)" }
            $expected.Remove($entry.FullName)
        }
        if ($expected.Count) { throw '压缩包内容不完整。' }
    } finally { $archive.Dispose() }
}

function Invoke-DualRelease {
    $root = Split-Path -Parent $PSScriptRoot
    $destination = Join-Path (Split-Path -Parent $root) 'Konata-builds'
    $receipt = Join-Path $root 'release/latest-build.json'
    $build = Join-Path $root 'apps/konata/build'
    $previous = if (Test-Path -LiteralPath $receipt) { Get-Content -LiteralPath $receipt -Raw | ConvertFrom-Json }
    $round = 1
    if ($previous -and (Split-Path (Split-Path $previous.windowsZip) -Leaf) -match '^Konata_V3_双端正式版_R(\d+)_') {
        $round = 1 + [int]$Matches[1]
    }
    $commit = git -C $root rev-parse HEAD
    if ($LASTEXITCODE) { throw '无法读取提交号。' }
    $id = $commit.Substring(0, 7)
    $version = (Select-String -LiteralPath "$root/apps/konata/pubspec.yaml" -Pattern '^version:\s+(\d+\.\d+\.\d+)\+').Matches.Groups[1].Value
    $folder = Join-Path $destination "Konata_V3_双端正式版_R$($round)_$id"
    if (Test-Path -LiteralPath $folder) { throw "目标目录已存在 $folder" }
    $null = New-Item -ItemType Directory -Path $destination -Force
    Assert-ReleasePath $destination
    . "$root/scripts/toolchain.ps1"
    $tools = Initialize-KonataToolchain -RepoRoot $root -Flutter -Android -Java -BuildTools

    & "$PSScriptRoot/build_windows_release.ps1" -FanartRelayBase $FanartRelayBase
    & "$PSScriptRoot/build_signed_android.ps1" -BuildName $version -FanartRelayBase $FanartRelayBase
    if ((git -C $root rev-parse HEAD) -ne $commit) { throw '构建期间提交已变更。' }
    $source = "$build/app/outputs/flutter-apk/app-arm64-v8a-release.apk"
    $signature = & $tools.ApkSigner verify --print-certs $source
    $signers = @($signature -match '^Signer #\d+ certificate SHA-256 digest:')
    if ($LASTEXITCODE -or $signers.Count -ne 1 -or $signers[0] -notmatch 'digest: ([0-9a-f]{64})$') {
        throw '无法确认唯一的正式签名。'
    }
    $certificate = $Matches[1]
    if ($previous -and $previous.androidCertificateSha256 -ne $certificate) { throw '正式签名证书已改变。' }
    $badging = & $tools.Aapt dump badging $source
    if ($LASTEXITCODE -or $badging -notcontains "native-code: 'arm64-v8a'" -or
        $badging[0] -notmatch "^package: name='com\.anime\.konata' versionCode='(\d+)' versionName='([^']+)'") {
        throw '无法确认包名、架构和版本号。'
    }
    $code = [int]$Matches[1]
    if ($Matches[2] -ne $version -or $code -le [int]$previous.androidVersionCode) { throw '版本号不符或未递增。' }
    $contents = & $tools.Aapt list $source
    if ($LASTEXITCODE) { throw '无法读取安装包。' }
    foreach ($lib in 'mpv','mediakitandroidhelper','app','flutter','cnativeapi','sqlite3') {
        if ($contents -notcontains "lib/arm64-v8a/lib$lib.so") { throw "安卓缺少原生库 $lib" }
    }

    $stage = Join-Path $destination ('.staging-' + [guid]::NewGuid())
    $null = New-Item -ItemType Directory -Path "$stage/符号"
    $win = "$build/windows/x64/runner/Release"
    $names = Get-ReleaseNames $version
    $zip = $names.Windows
    $apk = $names.Android
    New-WindowsArchive $win "$stage/$zip"
    Copy-Item -LiteralPath $source -Destination "$stage/$apk"
    $copies = [ordered]@{
        '符号/app.windows-x64.symbols' = "$root/build/symbols/windows/app.windows-x64.symbols"
        '符号/app.android-arm64.symbols' = "$root/build/symbols/android/app.android-arm64.symbols"
        '符号/native-debug-symbols.zip' = "$build/app/outputs/native-debug-symbols/release/native-debug-symbols.zip"
    }
    foreach ($name in $copies.Keys) { Copy-Item -LiteralPath $copies[$name] -Destination "$stage/$name" }
    $hashes = [ordered]@{ $zip = Get-ReleaseHash "$stage/$zip"; $apk = Get-ReleaseHash $source }
    foreach ($name in $copies.Keys) { $hashes[$name] = Get-ReleaseHash $copies[$name] }
    $hashes.Keys | ForEach-Object { "$($hashes[$_])  $_" } | Set-Content "$stage/SHA256SUMS.txt" -Encoding utf8NoBOM
    Assert-ReleasePath $stage
    Rename-Item -LiteralPath $stage -NewName (Split-Path -Leaf $folder)
    foreach ($name in $hashes.Keys) {
        if ((Get-ReleaseHash "$folder/$name") -ne $hashes[$name]) { throw "发布校验失败 $name" }
    }
    $record = [ordered]@{
        commit = $commit
        version = $version
        androidPackage = 'com.anime.konata'
        androidVersionCode = $code
        androidCertificateSha256 = $certificate
        androidApk = Join-Path $folder $apk
        androidSha256 = $hashes[$apk]
        windowsZip = Join-Path $folder $zip
        windowsSha256 = $hashes[$zip]
        windowsAuthenticode = (Get-AuthenticodeSignature -LiteralPath "$win/Konata.exe").Status.ToString()
        verifiedAt = Get-Date -Format o
    }
    $null = New-Item -ItemType Directory -Path (Split-Path $receipt) -Force
    $temp = "$receipt.$([guid]::NewGuid()).tmp"
    $record | ConvertTo-Json | Set-Content -LiteralPath $temp -Encoding utf8NoBOM
    [IO.File]::Move($temp, $receipt, $true)
    Write-Host "双端正式版已校验 $folder"
    Remove-PreviousPackages $previous $destination
    if ($previous) { Remove-VerifiedCopies $previous $destination $build }
    Remove-VerifiedCopies $record $destination $build
}

if ($MyInvocation.InvocationName -ne '.') {
    if ($VerifyPublished) { Test-PublishedRelease } else { Invoke-DualRelease }
}
