param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('new', 'status', 'sync-env', 'cleanup', 'lock-verify')]
    [string]$Action,
    [string]$Name = '',
    [string]$Allow = '',
    [string]$Branch = '',
    [string]$Base = 'main',
    [switch]$Force,
    [string]$EvidenceArchive = '',
    [ValidateSet('Baseline', 'Module', 'Full', 'Playback', 'WorkloadWindows', 'AndroidRuntime', 'AndroidProfileWorkload', 'AndroidSafInstrumented', 'WindowsSettingsRuntime', 'AndroidDetailEntryInstrumented', 'AndroidSettingsImeInstrumented', 'WindowsDetailManagementRuntime', 'AndroidScanBannerInstrumented', 'WindowsScanBannerRuntime', 'WindowsBangumiCoverRuntime', 'AndroidHistoryInstrumented', 'WindowsHistoryRuntime', 'AndroidLibraryInstrumented', 'WindowsLibraryRuntime', 'WindowsAudioTitleRuntime', 'AndroidAudioTitleInstrumented', 'WindowsLocalCueResumeRuntime', 'AndroidPictureInstrumented')]
    [string]$Mode = 'Module',
    [string]$StageTag = 'work',
    [int]$LockTimeoutSeconds = 3600
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# Git 输出的路径按 UTF-8 单独解码，避免重定向时沿用系统代码页或改动终端设置。
function Read-LaneGitLines([string]$WorktreeRoot, [string[]]$GitArguments) {
    $start = [System.Diagnostics.ProcessStartInfo]::new()
    $start.FileName = 'git'
    $start.WorkingDirectory = $WorktreeRoot
    $start.UseShellExecute = $false
    $start.RedirectStandardOutput = $true
    $start.StandardOutputEncoding = [System.Text.UTF8Encoding]::new($false, $true)
    foreach ($argument in $GitArguments) { $start.ArgumentList.Add($argument) }
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        $output = $process.StandardOutput.ReadToEnd()
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) {
            throw "读取 Git 信息失败，退出码 $($process.ExitCode)：$WorktreeRoot"
        }
        if ($output.Length -gt 0) { $output.TrimEnd("`r", "`n") -split '\r?\n' }
    } finally {
        $process.Dispose()
    }
}

# 解析当前工作树路径与主仓库根目录，支持在任意工作树内调用。
$currentWorktreeRoot = (Resolve-Path -LiteralPath (Split-Path $PSScriptRoot -Parent)).Path
$worktreeListLines = @(Read-LaneGitLines $currentWorktreeRoot @('worktree', 'list', '--porcelain'))
if ($worktreeListLines.Count -eq 0) {
    throw '无法读取 `git worktree` 列表，请确认当前处于有效 Git 仓库内'
}
$firstWorktreeLine = @($worktreeListLines | Where-Object { $_.StartsWith('worktree ') }) | Select-Object -First 1
if (-not $firstWorktreeLine) {
    throw '无法解析主仓库根目录'
}
$mainRepoRoot = (Resolve-Path -LiteralPath $firstWorktreeLine.Substring(9).Trim()).Path
$projectsRoot = Split-Path $mainRepoRoot -Parent
$lanesRoot = Join-Path $projectsRoot 'Konata-lanes'
$hardwareLockPath = Join-Path $projectsRoot '.konata-hardware-gate.lock'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# 定位可用于子进程的 PowerShell 7 执行器。
function Resolve-PowerShellHost {
    $pwshCmd = Get-Command 'pwsh' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($pwshCmd) { return $pwshCmd.Source }
    throw '需要 PowerShell 7 执行验证门禁'
}

# 共享缓存以当前车道双端清单的哈希为身份；只复制通过清单校验的输入。
function Set-SharedNativeRoot([string]$TargetWorktreeRoot) {
    $target = Join-Path $TargetWorktreeRoot 'native/konata-native'
    $seed = Join-Path $mainRepoRoot 'native/konata-native'
    $names = @('windows-manifest.json', 'android-manifest.json')
    $manifests = @($names | ForEach-Object { Join-Path $target $_ })
    $keys = @($manifests | ForEach-Object { (Get-FileHash -LiteralPath $_ -Algorithm SHA256).Hash.ToLowerInvariant() })
    $algorithm = [System.Security.Cryptography.SHA256]::Create()
    try {
        $key = [Convert]::ToHexString($algorithm.ComputeHash($utf8NoBom.GetBytes(($keys -join ':')))).ToLowerInvariant()
    } finally {
        $algorithm.Dispose()
    }
    $cache = Join-Path $projectsRoot 'Konata-native-cache'
    $null = [IO.Directory]::CreateDirectory($cache)
    $cacheItem = Get-Item -LiteralPath $cache -Force
    while ($null -ne $cacheItem) {
        if ($cacheItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw '共享缓存路径不得包含链接' }
        $cacheItem = $cacheItem.Parent
    }
    $shared = Join-Path $cache $key
    $pointer = Join-Path $target '.shared-root'
    $entries = [ordered]@{}
    for ($index = 0; $index -lt $names.Count; $index++) {
        $platform = if ($index -eq 0) { 'windows' } else { 'android' }
        $manifest = [IO.File]::ReadAllText($manifests[$index], $utf8NoBom) | ConvertFrom-Json
        $expectedPlatform = if ($index -eq 0) { 'windows-x64' } else { 'android-arm64' }
        if ($manifest.platform -ne $expectedPlatform -or !$manifest.mpv -or !$manifest.ffmpeg -or !$manifest.files) {
            throw "原生清单不完整：$($names[$index])"
        }
        foreach ($entry in $manifest.files.PSObject.Properties) {
            $rel = $entry.Name
            if ($rel -notmatch "^$platform/[A-Za-z0-9._+/-]+$" -or $rel.Split('/') -contains '..' -or
                $rel.Split('/') -contains '.' -or $rel.Split('/') -contains '' -or
                $entry.Value.sha256 -notmatch '^[a-fA-F0-9]{64}$' -or $entry.Value.bytes -le 0) {
                throw "原生清单条目无效：$rel"
            }
            $entries.Add($rel, $entry.Value)
        }
    }

    function Assert-NativeInputs([string]$Root) {
        foreach ($entry in $entries.GetEnumerator()) {
            $file = Join-Path $Root $entry.Key
            $item = Get-Item -LiteralPath $file -Force
            if ($item.PSIsContainer -or $item.Length -ne $entry.Value.bytes -or
                (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $entry.Value.sha256) {
                throw "原生输入缺失或校验失败：$file"
            }
            while ($null -ne $item) {
                if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) {
                    throw "原生输入路径不得包含链接：$($item.FullName)"
                }
                $item = if ($item -is [IO.DirectoryInfo]) { $item.Parent } else { $item.Directory }
            }
        }
        $android = Join-Path $Root 'android'
        $actual = @(Get-ChildItem -LiteralPath $android -Recurse -File -Filter '*.so' |
            ForEach-Object { $_.FullName.Substring($Root.Length + 1).Replace('\', '/') })
        $expected = @($entries.Keys | Where-Object { $_.StartsWith('android/') })
        if (@(Compare-Object $expected $actual).Count -ne 0) { throw 'Android 原生库集合与清单不一致' }
    }

    if (!(Test-Path -LiteralPath $shared)) {
        Assert-NativeInputs $seed
        $staging = Join-Path $cache ('.prepare-' + [Guid]::NewGuid().ToString('N'))
        $null = [IO.Directory]::CreateDirectory($staging)
        foreach ($entry in $entries.GetEnumerator()) {
            $file = Join-Path $staging $entry.Key
            $null = [IO.Directory]::CreateDirectory((Split-Path $file -Parent))
            Copy-Item -LiteralPath (Join-Path $seed $entry.Key) -Destination $file
        }
        Assert-NativeInputs $staging
        [IO.File]::WriteAllText((Join-Path $staging '.konata-shared'), $key, $utf8NoBom)
        try {
            [IO.Directory]::Move($staging, $shared)
        } catch {
            # 并发准备时已有目录必须通过下方完整校验；保留独立暂存供审查。
            if (!(Test-Path -LiteralPath $shared -PathType Container)) { throw }
            Write-Warning "其他进程已建立缓存，保留独立暂存供审查：$staging"
        }
    }
    $marker = Join-Path $shared '.konata-shared'
    if (!(Test-Path -LiteralPath $marker -PathType Leaf) -or
        [IO.File]::ReadAllText($marker, $utf8NoBom) -ne $key) {
        throw "共享缓存身份不匹配：$shared"
    }
    Assert-NativeInputs $shared
    if (Test-Path -LiteralPath $pointer) {
        $pointerItem = Get-Item -LiteralPath $pointer -Force
        if ($pointerItem.PSIsContainer -or ($pointerItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw '原生共享指针类型异常' }
        if ([IO.File]::ReadAllText($pointer, $utf8NoBom).Trim() -ne $shared.Replace('\', '/')) {
            throw '现有原生共享指针与当前清单不一致，禁止覆盖'
        }
    } else {
        [IO.File]::WriteAllText($pointer, $shared.Replace('\', '/'), $utf8NoBom)
    }
    Write-Output "已校验共享原生输入：$shared"
}

# 将主仓未受版本控制的本地构建前置文件同步到目标车道工作树。
function Copy-UntrackedPrerequisites([string]$TargetWorktreeRoot) {
    $singleFiles = @(
        'apps/konata/android/local.properties',
        'dart_defines.dev.json'
    )
    foreach ($rel in $singleFiles) {
        $src = Join-Path $mainRepoRoot $rel
        $dst = Join-Path $TargetWorktreeRoot $rel
        if (Test-Path -LiteralPath $src) {
            $parent = Split-Path $dst -Parent
            [System.IO.Directory]::CreateDirectory($parent) | Out-Null
            if (Test-Path -LiteralPath $dst) {
                if ((Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash) {
                    throw "目标车道已存在不同的本机构建配置，禁止覆盖：$rel"
                }
            } else {
                Copy-Item -LiteralPath $src -Destination $dst
            }
        }
    }

    Set-SharedNativeRoot -TargetWorktreeRoot $TargetWorktreeRoot
}

# 写入车道私有的写权限白名单文件（位于工作树独立 gitdir 内，永不入 Git）。
function Write-LaneWhitelist([string]$LanePath, [string]$LaneName, [string]$BranchName, [string]$BaseRef, [string[]]$AllowedPrefixes) {
    $rawGitDir = Read-LaneGitLines $LanePath @('rev-parse', '--git-dir')
    if ([string]::IsNullOrWhiteSpace($rawGitDir)) {
        throw "无法解析车道私有 gitdir：$LanePath"
    }
    $gitDirPath = if ([System.IO.Path]::IsPathRooted($rawGitDir)) {
        $rawGitDir
    } else {
        Join-Path $LanePath $rawGitDir
    }
    $manifest = [ordered]@{
        lane      = $LaneName
        branch    = $BranchName
        base      = $BaseRef
        allow     = @($AllowedPrefixes)
        createdAt = (Get-Date -Format 'o')
    }
    $json = $manifest | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText((Join-Path $gitDirPath 'konata-lane.json'), $json, $utf8NoBom)
}

# 创建一条短生命周期并行车道，自动配置分支、白名单、原生前置文件与依赖。
function Invoke-LaneNew {
    if ($Name -notmatch '^[a-z][a-z0-9_-]{0,31}$') {
        throw '参数 `-Name` 必须以小写字母开头，仅含小写字母、数字、连字符或下划线（最长 32 位）'
    }
    $allowedPrefixes = @($Allow -split ',' | ForEach-Object { $_.Trim().Replace('\', '/') } | Where-Object { $_.Length -gt 0 })
    if ($allowedPrefixes.Count -eq 0) {
        throw '创建车道必须通过 `-Allow` 指定至少一个授权修改路径前缀（如 `packages/engines/engine_scraping/`）'
    }

    $worktreeCount = @($worktreeListLines | Where-Object { $_.StartsWith('worktree ') }).Count
    if ($worktreeCount -ge 6) { Write-Warning "已有 $worktreeCount 个工作树；优先复用或回收已完成车道，并在接力记录解释新增必要性。" }
    $drive = [System.IO.DriveInfo]::new([System.IO.Path]::GetPathRoot($projectsRoot))
    if ($drive.AvailableFreeSpace -lt 50GB) { Write-Warning '项目磁盘剩余不足 50 GiB，应先审计可回收产物。' }
    $branchName = if ([string]::IsNullOrWhiteSpace($Branch)) { "lane/$Name" } else { $Branch.Trim() }
    [System.IO.Directory]::CreateDirectory($lanesRoot) | Out-Null
    $lanePath = Join-Path $lanesRoot $Name
    if (Test-Path -LiteralPath $lanePath) {
        throw "车道目录已存在，请更换名称或先执行 cleanup：$lanePath"
    }

    & git -C $mainRepoRoot show-ref --verify --quiet "refs/heads/$branchName"
    if ($LASTEXITCODE -eq 0) {
        & git -C $mainRepoRoot worktree add $lanePath $branchName
    } else {
        & git -C $mainRepoRoot worktree add -b $branchName $lanePath $Base
    }
    if ($LASTEXITCODE -ne 0) {
        throw "创建 Git Worktree 失败：$lanePath"
    }

    Write-LaneWhitelist -LanePath $lanePath -LaneName $Name -BranchName $branchName -BaseRef $Base -AllowedPrefixes $allowedPrefixes
    Copy-UntrackedPrerequisites -TargetWorktreeRoot $lanePath

    . (Join-Path $PSScriptRoot 'toolchain.ps1')
    $toolchain = Initialize-KonataToolchain -RepoRoot $lanePath -Flutter
    Push-Location -LiteralPath $lanePath
    try {
        & $toolchain.Flutter pub get
        if ($LASTEXITCODE -ne 0) {
            throw "车道依赖解析失败：$lanePath"
        }
    } finally {
        Pop-Location
    }
    Write-Output "车道 [$Name] 创建完成：$lanePath（分支 $branchName，白名单：$($allowedPrefixes -join ', ')）"
}

# 列出主仓与所有活跃车道的分支、未提交文件数与白名单摘要。
function Invoke-LaneStatus {
    Write-Output '=== Konata v3 多工作树车道状态 ==='
    $paths = @($worktreeListLines | Where-Object { $_.StartsWith('worktree ') } | ForEach-Object { $_.Substring(9).Trim() })
    foreach ($wt in $paths) {
        $branchName = Read-LaneGitLines $wt @('branch', '--show-current')
        if ([string]::IsNullOrWhiteSpace($branchName)) { $branchName = '(游离 HEAD)' }
        $dirtyCount = @(& git -C $wt status --porcelain).Count
        $lastCommit = (& git -C $wt log -1 --pretty=format:'%h %s' 2>$null)
        if (-not $lastCommit) { $lastCommit = '(尚无提交)' }
        $rawGitDir = Read-LaneGitLines $wt @('rev-parse', '--git-dir')
        $gitDirPath = if ([System.IO.Path]::IsPathRooted($rawGitDir)) { $rawGitDir } else { Join-Path $wt $rawGitDir }
        $laneFile = Join-Path $gitDirPath 'konata-lane.json'
        $allowSummary = '全仓授权'
        if (Test-Path -LiteralPath $laneFile) {
            $meta = Get-Content -Raw -Encoding UTF8 -LiteralPath $laneFile | ConvertFrom-Json
            $allowSummary = ($meta.allow -join ', ')
        }
        Write-Output "$branchName | 未提交: $dirtyCount | 白名单: $allowSummary | $lastCommit | $wt"
    }
}

# 仅向指定活跃车道同步未受版本控制的本机前置文件。
function Invoke-LaneSyncEnv {
    if ($Name -notmatch '^[a-z][a-z0-9_-]{0,31}$') {
        throw 'sync-env 必须通过 -Name 指定单个活跃车道，禁止批量同步历史车道。'
    }
    $targets = @(Join-Path $lanesRoot $Name)
    if (-not (Test-Path -LiteralPath (Join-Path $targets[0] '.git'))) {
        throw '指定车道不存在或不是有效工作树。'
    }
    $count = 0
    foreach ($dir in $targets) {
        if (Test-Path -LiteralPath (Join-Path $dir '.git')) {
            Copy-UntrackedPrerequisites -TargetWorktreeRoot $dir
            Write-Output "已同步本地构建前置文件：$dir"
            $count++
        }
    }
    Write-Output "共完成 $count 条车道环境同步。"
}

# 逐项验证已归档的文件；遇到目录联接、缺失或内容不一致时停止。
function Assert-RetirementCopy([string]$Source, [string]$Backup) {
    $item = Get-Item -LiteralPath $Source -Force
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "回收前必须独立审查链接：$Source"
    }
    if (-not (Test-Path -LiteralPath $Backup)) {
        throw "归档缺少对应文件或目录：$Source"
    }
    $copy = Get-Item -LiteralPath $Backup -Force
    if ($copy.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw "归档不得使用链接代替文件：$Backup"
    }
    if ($item.PSIsContainer -ne $copy.PSIsContainer) {
        throw "归档类型不一致：$Source"
    }
    if ($item.PSIsContainer) {
        foreach ($child in Get-ChildItem -LiteralPath $Source -Force) {
            Assert-RetirementCopy -Source $child.FullName -Backup (Join-Path $Backup $child.Name)
        }
    } elseif ((Get-FileHash -LiteralPath $Source -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $Backup -Algorithm SHA256).Hash) {
        throw "归档内容不一致：$Source"
    }
}

# 生成物必须先经过人工或 Agent 的证据与用户数据检查，再单独清理。
function Assert-RetirementArtifacts([string]$LanePath, [string]$ArchiveRoot) {
    $ignored = @(Read-LaneGitLines $LanePath @('-c', 'core.quotePath=false', 'ls-files', '--others', '--ignored', '--exclude-standard', '--directory'))
    foreach ($entry in $ignored) {
        $rel = $entry.TrimEnd('/')
        if ($rel.StartsWith('"') -or [System.IO.Path]::IsPathRooted($rel) -or $rel.Split('/') -contains '..') {
            throw '无法安全解析被忽略的路径，禁止回收。'
        }
        $source = Join-Path $LanePath $rel
        if ($rel -match '(^|/)(build|\.dart_tool|\.gradle|\.kotlin|ephemeral)$') {
            throw "仍存在生成目录：$rel。先归档验收证据、核对业务数据并清理可重建产物。"
        }
        if ($rel -in @('apps/konata/android/local.properties', 'dart_defines.dev.json', 'native/konata-native/android', 'native/konata-native/windows')) {
            Assert-RetirementCopy -Source $source -Backup (Join-Path $mainRepoRoot $rel)
        } elseif ($rel -in @('apps/konata/.flutter-plugins-dependencies', 'apps/konata/android/app/src/main/java/io/flutter/plugins/GeneratedPluginRegistrant.java')) {
            $item = Get-Item -LiteralPath $source -Force
            if ($item.PSIsContainer -or ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                throw "生成文件类型异常：$rel"
            }
        } else {
            Assert-RetirementCopy -Source $source -Backup (Join-Path $ArchiveRoot $rel)
        }
    }
}

# 仅回收已合入且干净的短命车道；先保留提交引用与归档记录。
function Invoke-LaneCleanup {
    if ($Force) { throw '禁止强制回收。历史脏车道或未合入分支必须先专项审查。' }
    if ($Name -notmatch '^[a-z][a-z0-9_-]{0,31}$') {
        throw 'cleanup 必须通过 -Name 指定有效车道名称。'
    }
    $lanePath = (Resolve-Path -LiteralPath (Join-Path $lanesRoot $Name)).Path
    if ($lanePath -eq $currentWorktreeRoot -or $lanePath -eq $mainRepoRoot) {
        throw '禁止回收当前工作树或主仓。请从其他工作树执行。'
    }
    $laneItem = Get-Item -LiteralPath $lanePath -Force
    if ($laneItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        throw '禁止回收目录联接形式的车道。'
    }
    $registered = @($worktreeListLines | Where-Object { $_.StartsWith('worktree ') } | ForEach-Object { [System.IO.Path]::GetFullPath($_.Substring(9)) })
    if ($registered -notcontains $lanePath) { throw '目标不是已登记的工作树。' }
    $branchName = (& git -C $lanePath branch --show-current).Trim()
    if ($LASTEXITCODE -ne 0 -or $branchName -ne "lane/$Name") {
        throw '目标分支与车道不匹配，禁止回收。'
    }
    $status = @(& git -C $lanePath status --porcelain --untracked-files=all)
    if ($LASTEXITCODE -ne 0 -or $status.Count -ne 0) { throw '目标工作树不干净或状态不可读，禁止回收。' }
    $head = (& git -C $lanePath rev-parse HEAD).Trim()
    if ($LASTEXITCODE -ne 0) { throw '无法读取目标提交。' }
    & git -C $mainRepoRoot merge-base --is-ancestor $head main
    if ($LASTEXITCODE -ne 0) { throw '目标提交不是 main 的祖先，必须先专项审查并保留独有修改。' }

    if ([string]::IsNullOrWhiteSpace($EvidenceArchive) -or -not (Test-Path -LiteralPath $EvidenceArchive -PathType Container)) {
        throw '必须通过 -EvidenceArchive 指定已存在的仓外证据归档目录。'
    }
    $archiveRoot = (Resolve-Path -LiteralPath $EvidenceArchive).Path
    foreach ($worktree in $registered) {
        if ($archiveRoot -eq $worktree -or $archiveRoot.StartsWith($worktree.TrimEnd('\') + '\', [System.StringComparison]::OrdinalIgnoreCase)) {
            throw '证据归档必须独立于所有工作树。'
        }
    }
    $archiveItem = Get-Item -LiteralPath $archiveRoot -Force
    while ($null -ne $archiveItem) {
        if ($archiveItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw '证据归档路径不得经过目录联接。' }
        $archiveItem = $archiveItem.Parent
    }
    if (@(Get-ChildItem -LiteralPath $archiveRoot -Force).Count -eq 0) { throw '证据归档为空，必须先保存真实验收记录。' }

    Assert-RetirementArtifacts -LanePath $lanePath -ArchiveRoot $archiveRoot
    $gitDir = Read-LaneGitLines $lanePath @('rev-parse', '--absolute-git-dir')
    if ([string]::IsNullOrWhiteSpace($gitDir)) { throw '无法读取车道元数据目录。' }
    foreach ($pending in @('MERGE_HEAD', 'CHERRY_PICK_HEAD', 'REVERT_HEAD', 'rebase-merge', 'rebase-apply', 'sequencer', 'index.lock')) {
        if (Test-Path -LiteralPath (Join-Path $gitDir $pending)) { throw '车道存在进行中的 Git 操作。' }
    }
    $meta = Join-Path $gitDir 'konata-lane.json'
    if (Test-Path -LiteralPath $meta -PathType Leaf) {
        $metaBackup = Join-Path $archiveRoot "konata-lane-$Name.json"
        if (-not (Test-Path -LiteralPath $metaBackup)) { Copy-Item -LiteralPath $meta -Destination $metaBackup }
        Assert-RetirementCopy -Source $meta -Backup $metaBackup
    }
    $archiveRef = "refs/konata-retired/managed/$Name/$head"
    & git -C $mainRepoRoot update-ref $archiveRef $head
    if ($LASTEXITCODE -ne 0 -or (& git -C $mainRepoRoot rev-parse $archiveRef).Trim() -ne $head) {
        throw '提交归档引用创建或复核失败。'
    }
    $recordPath = Join-Path $archiveRoot ("retirement-$Name-" + (Get-Date -Format 'yyyyMMddHHmmssfff') + '.json')
    $record = [ordered]@{ lane = $Name; branch = $branchName; head = $head; worktree = $lanePath; archiveRef = $archiveRef; retired = $false; createdAt = (Get-Date -Format 'o') }
    [System.IO.File]::WriteAllText($recordPath, ($record | ConvertTo-Json), $utf8NoBom)
    $currentStatus = @(& git -C $lanePath status --porcelain --untracked-files=all)
    if ($LASTEXITCODE -ne 0 -or $currentStatus.Count -ne 0 -or (& git -C $lanePath rev-parse HEAD).Trim() -ne $head) {
        throw '目标工作树在归档期间发生变化，禁止回收。'
    }
    Assert-RetirementArtifacts -LanePath $lanePath -ArchiveRoot $archiveRoot
    & git -C $mainRepoRoot worktree remove $lanePath
    if ($LASTEXITCODE -ne 0) { throw '移除工作树失败，保留归档引用；不得改用强制删除。' }
    $record.retired = $true
    & git -C $mainRepoRoot branch -d $branchName
    $record.branchRemoved = ($LASTEXITCODE -eq 0)
    [System.IO.File]::WriteAllText($recordPath, ($record | ConvertTo-Json), $utf8NoBom)
    if (-not $record.branchRemoved) { Write-Warning '分支名称仍保留；提交已归档，不得强制删除。' }
    Write-Output "车道 [$Name] 回收完成，归档：$recordPath"
}

# 经跨进程独占文件锁串行执行真机门禁，防止多车道并发争抢设备。
function Invoke-LockedVerify {
    $psHost = Resolve-PowerShellHost
    $verifyScript = Join-Path $currentWorktreeRoot 'scripts/verify_gate.ps1'
    if (-not (Test-Path -LiteralPath $verifyScript)) {
        throw "当前工作树缺少门禁入口：$verifyScript"
    }

    $deadline = [DateTime]::UtcNow.AddSeconds($LockTimeoutSeconds)
    $lockStream = $null
    $announcedWait = $false
    while ($null -eq $lockStream) {
        try {
            $lockStream = [System.IO.FileStream]::new(
                $hardwareLockPath,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
        } catch [System.IO.IOException] {
            if ([DateTime]::UtcNow -ge $deadline) {
                throw "等待真机硬件互斥锁超时（${LockTimeoutSeconds} 秒）：$hardwareLockPath"
            }
            if (-not $announcedWait) {
                Write-Output "检测到其他车道占用真机设备，排队等待锁释放：$hardwareLockPath"
                $announcedWait = $true
            }
            Start-Sleep -Seconds 2
        }
    }

    try {
        $lockStream.SetLength(0)
        $lockInfo = "pid=$PID`nworktree=$currentWorktreeRoot`nmode=$Mode`nstage=$StageTag`nacquired_at=$(Get-Date -Format 'o')`n"
        $bytes = $utf8NoBom.GetBytes($lockInfo)
        $lockStream.Write($bytes, 0, $bytes.Length)
        $lockStream.Flush()

        & $psHost -NoProfile -ExecutionPolicy Bypass -File $verifyScript -Mode $Mode -StageTag $StageTag
        if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    } finally {
        if ($null -ne $lockStream) { $lockStream.Dispose() }
    }
}

switch ($Action) {
    'new' { Invoke-LaneNew }
    'status' { Invoke-LaneStatus }
    'sync-env' { Invoke-LaneSyncEnv }
    'cleanup' { Invoke-LaneCleanup }
    'lock-verify' { Invoke-LockedVerify }
}
