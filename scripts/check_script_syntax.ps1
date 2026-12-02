param(
    [Parameter(Mandatory, ValueFromRemainingArguments)]
    [string[]]$Paths
)
$ErrorActionPreference = 'Stop'
$root = [System.IO.Path]::GetFullPath((Split-Path $PSScriptRoot -Parent))
$prefix = $root.TrimEnd([System.IO.Path]::DirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
$failed = $false
foreach ($path in $Paths) {
    $full = [System.IO.Path]::GetFullPath((Join-Path $root $path))
    if ([System.IO.Path]::IsPathRooted($path) -or
        !$full.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase) -or
        [System.IO.Path]::GetExtension($full) -ne '.ps1' -or
        !(Test-Path -LiteralPath $full -PathType Leaf)) {
        Write-Error "无效脚本检查路径：$path" -ErrorAction Continue
        $failed = $true
        continue
    }
    $item = Get-Item -LiteralPath $full -Force
    while ($null -ne $item -and $item.FullName -ne $root) {
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { throw "脚本路径包含链接：$path" }
        $item = if ($item.PSIsContainer) { $item.Parent } else { $item.Directory }
    }
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($full, [ref]$tokens, [ref]$errors)
    if ($errors.Count -gt 0) {
        foreach ($issue in $errors) {
            Write-Error ("{0}:{1}:{2} {3}" -f $path, $issue.Extent.StartLineNumber, $issue.Extent.StartColumnNumber, $issue.Message) -ErrorAction Continue
        }
        $failed = $true
    } else {
        Write-Output "脚本语法通过：$path"
    }
}
if ($failed) { exit 1 }
exit 0
