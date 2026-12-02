param([Parameter(Mandatory=$true)][string]$Serial,
      [Parameter(Mandatory=$true)][string]$Output,
      [Parameter(Mandatory=$true)][int]$GatePid)
$ErrorActionPreference='Stop'
$PSNativeCommandUseErrorActionPreference=$false
. (Join-Path $PSScriptRoot 'toolchain.ps1')
$adb = (Initialize-KonataToolchain -RepoRoot (Split-Path $PSScriptRoot -Parent) -Android).Adb
$log=Join-Path $Output "$Serial-saf-picker.log"
$gateLog=Join-Path $Output 'gate.log'
$package='com.anime.konata.android_saf_audit.validation'
$pickerPattern='com\.(?:google\.)?android\.documentsui'
$remote="/data/local/tmp/konata_saf_instrumented_$GatePid.xml"
$model=(& $adb -s $Serial shell getprop ro.product.model | Out-String).Trim()
$marketNames=@(foreach($property in @('ro.product.marketname','ro.product.vendor.marketname')) {
  $value=(& $adb -s $Serial shell getprop $property | Out-String).Trim()
  if($LASTEXITCODE -eq 0 -and $value){$value}
})
$deadline=(Get-Date).AddMinutes(12)
$lastStatus=''
function Write-Status([string]$status) {
  if($script:lastStatus -ne $status) {
    Add-Content -LiteralPath $log "$(Get-Date -Format o) $status" -Encoding UTF8
    $script:lastStatus=$status
  }
}
Write-Status 'SAF_PICKER_WATCH_STARTED'
function Get-OwnedPicker {
  if(!(Get-Process -Id $GatePid -ErrorAction SilentlyContinue)){return $null}
  $focus=(& $adb -s $Serial shell dumpsys window | Select-String '^\s*mCurrentFocus=' | Select-Object -First 1 | Out-String).Trim()
  if($LASTEXITCODE -ne 0 -or $focus -notmatch "($pickerPattern)/[^\s}]+"){return $null}
  $pkg=$Matches[1]
  $activity=(& $adb -s $Serial shell dumpsys activity activities | Out-String)
  if($LASTEXITCODE -ne 0){return $null}
  $resumed=[regex]::Matches($activity,"(?m)^\s*(?:topResumedActivity|mResumedActivity)\s*[=:]\s*ActivityRecord\{([0-9a-f]+)[^\r\n]*$([regex]::Escape($pkg))/")
  $ids=@($resumed|ForEach-Object{$_.Groups[1].Value}|Sort-Object -Unique)
  if($ids.Count -ne 1){Write-Status 'PICKER_RESUMED_NOT_UNIQUE';return $null}
  $id=[regex]::Escape($ids[0])
  $block=[regex]::Matches($activity,"(?ms)^\s*\* Hist\s+#\d+: ActivityRecord\{$id\b[^\r\n]*\r?\n.*?(?=^\s*\* Hist\s+#\d+:|^\s*\* Task\{|\z)")
  if($block.Count -ne 1 -or $block[0].Value -notmatch "\blaunchedFromPackage=$([regex]::Escape($package))\b" -or $block[0].Value -notmatch 'act=android\.intent\.action\.OPEN_DOCUMENT_TREE'){Write-Status 'PICKER_ORIGIN_NOT_VERIFIED';return $null}
  return $pkg
}
function Read-OwnedXml {
  $pkg=Get-OwnedPicker
  if(!$pkg){return $null}
  try {
    & $adb -s $Serial shell uiautomator dump $remote 2>$null|Out-Null
    if($LASTEXITCODE -ne 0){return $null}
    $psi=[Diagnostics.ProcessStartInfo]::new($adb)
    $psi.UseShellExecute=$false
    $psi.RedirectStandardOutput=$true
    $psi.RedirectStandardError=$true
    foreach($arg in @('-s',$Serial,'exec-out','cat',$remote)){$psi.ArgumentList.Add($arg)}
    $proc=[Diagnostics.Process]::Start($psi)
    $bytes=[IO.MemoryStream]::new()
    $proc.StandardOutput.BaseStream.CopyTo($bytes)
    $discard=$proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    if($proc.ExitCode -ne 0){return $null}
    $bytes.Position=0
    $xml=[Xml.XmlDocument]::new()
    $xml.Load($bytes)
    return @{package=$pkg;nodes=@($xml.SelectNodes('//node')|Where-Object{$_.package -eq $pkg})}
  } catch {
    Write-Status 'PICKER_XML_UNAVAILABLE'
    return $null
  } finally {
    & $adb -s $Serial shell rm -f $remote 2>$null|Out-Null
  }
}
function Tap-Node($ui,$node,[string]$tag) {
  if(!$node -or $node.enabled -ne 'true' -or $node.bounds -notmatch '^\[(\d+),(\d+)\]\[(\d+),(\d+)\]$'){return $false}
  $x=[int](([int]$Matches[1]+[int]$Matches[3])/2)
  $y=[int](([int]$Matches[2]+[int]$Matches[4])/2)
  if((Get-OwnedPicker) -ne $ui.package){return $false}
  & $adb -s $Serial shell input tap $x $y|Out-Null
  if($LASTEXITCODE -ne 0){return $false}
  Add-Content -LiteralPath $log "$(Get-Date -Format o) $tag" -Encoding UTF8
  Start-Sleep -Milliseconds 700
  return $true
}
$confirmed=[System.Collections.Generic.HashSet[int]]::new()
$attempts=@{}
$navigation=@{}
while((Get-Date) -lt $deadline -and (Get-Process -Id $GatePid -ErrorAction SilentlyContinue)) {
  if(!(Test-Path $gateLog)){Start-Sleep -Milliseconds 300;continue}
  $lines=Get-Content $gateLog -Encoding UTF8
  $fixture=@($lines|Where-Object{$_ -match '^SAF_FIXTURE=KonataSAFAudit-[0-9a-f]{32}$'}|Select-Object -Last 1)
  if($fixture.Count -ne 1){Start-Sleep -Milliseconds 500;continue}
  $folder=$fixture[0].Split('=',2)[1]
  $marker=@($lines|Where-Object{$_ -match ('ANDROID_SAF_PICK_READY='+[regex]::Escape($folder)+'/[12]\s*$')}|Select-Object -Last 1)
  if($marker.Count -ne 1){Start-Sleep -Milliseconds 500;continue}
  $round=[int]$marker[0].Trim().Substring($marker[0].Trim().Length-1)
  if($confirmed.Contains($round)){Start-Sleep -Milliseconds 500;continue}
  Write-Status ('SAF_PICK_READY round='+$round)
  $ui=Read-OwnedXml
  if(!$ui){Start-Sleep -Milliseconds 300;continue}
  $nodes=$ui.nodes
  $allow=@($nodes|Where-Object{$_.'resource-id' -eq 'android:id/button1' -and $_.text -in @('允许','允許','Allow','ALLOW') -and $_.enabled -eq 'true'})
  $dialog=@($nodes|Where-Object{([string]$_.text).Contains($folder) -and ([string]$_.text).Contains('Konata (ANDROID_SAF_AUDIT)')})
  if($allow.Count -eq 1 -and $dialog.Count -ge 1) {
    if(Tap-Node $ui $allow[0] "SAF_EXACT_GRANT_CONFIRMED round=$round"){[void]$confirmed.Add($round)}
    continue
  }
  $pick=@($nodes|Where-Object{($_.text -in @('使用此文件夹','使用此資料夾','使用此目录','Use this folder','USE THIS FOLDER') -or $_.'content-desc' -in @('使用此文件夹','使用此資料夾','使用此目录','Use this folder')) -and $_.enabled -eq 'true'})
  $inside=@($nodes|Where-Object{$_.text -eq 'KonataSAFMarker.bin'})
  $title=@($nodes|Where-Object{$_.text -eq $folder})
  if($pick.Count -eq 1 -and $inside.Count -eq 1 -and $title.Count -ge 1) {
    [void](Tap-Node $ui $pick[0] "SAF_EXACT_FOLDER_SELECTED round=$round")
    continue
  }
  if($allow.Count -gt 0){Write-Status 'SAF_GRANT_DIALOG_NOT_VERIFIED';Start-Sleep -Milliseconds 600;continue}
  $directory=@($nodes|Where-Object{$_.text -eq $folder -and $_.'resource-id' -match '(?:android:id/title|:id/(?:title|name))$'})
  if($directory.Count -eq 1 -and $inside.Count -eq 0) {
    [void](Tap-Node $ui $directory[0] "SAF_FIXTURE_DIRECTORY_OPENED round=$round")
    continue
  }
  $docs=@($nodes|Where-Object{$_.text -in @('Documents','文档') -and $_.'resource-id' -match '(?:android:id/title|:id/(?:title|name))$' -and $_.enabled -eq 'true' -and $_.SelectSingleNode('ancestor::node[contains(@resource-id,"/dir_list")]')})
  # 仅进入共享存储的 Documents 文件夹；不选择任何其他文件或授权其父目录。
  $docs=@($docs|Where-Object{$_.text -in @('Documents','文档')})
  if($docs.Count -eq 1 -and $inside.Count -eq 0) {
    $key="$round-docs"
    if(!$attempts.ContainsKey($key)){$attempts[$key]=0}
    if($attempts[$key] -lt 3){$attempts[$key]++;if(Tap-Node $ui $docs[0] "SAF_DOCUMENTS_NAVIGATION round=$round"){$navigation[$round]='documents'};continue}
  }
  $root=@($nodes|Where-Object{$_.text -in (@($model,'内部存储','内部儲存空間','内部共享存储空间','Internal storage','Internal shared storage') + $marketNames) -and $_.'resource-id' -match '(?:android:id/title|:id/(?:title|name))$' -and $_.enabled -eq 'true' -and $_.SelectSingleNode('ancestor::node[contains(@resource-id,"/roots_list")]')})
  if($root.Count -eq 1 -and $inside.Count -eq 0) {
    $key="$round-root"
    if(!$attempts.ContainsKey($key)){$attempts[$key]=0}
    if($attempts[$key] -lt 3){$attempts[$key]++;if(Tap-Node $ui $root[0] "SAF_INTERNAL_STORAGE_NAVIGATION round=$round"){$navigation[$round]='root'};continue}
  }
  # 仅在已经核实的本机根目录或 Documents 内滚动查找，不授权任何父目录。
  $crumbs=@($nodes|Where-Object{$_.'resource-id' -match '/breadcrumb_text$'}|ForEach-Object{$_.text})
  $storageNames=@($model,'内部存储','内部儲存空間','内部共享存储空间','Internal storage','Internal shared storage')+$marketNames
  $drawerOpen=@($nodes|Where-Object{$_.'resource-id' -match '/roots_list$'}).Count -gt 0
  $toolbarNames=@($nodes|Where-Object{$_.'resource-id' -match '/toolbar$'}|ForEach-Object{$_.SelectNodes('.//node')}|Where-Object{$_.text -in ($storageNames + @('Documents','文档'))}|ForEach-Object{$_.text})
  $verifiedDirectory=($crumbs.Count -eq 1 -and $crumbs[0] -in $storageNames) -or
      ($crumbs.Count -eq 2 -and $crumbs[0] -in $storageNames -and $crumbs[1] -in @('Documents','文档')) -or
      ($crumbs.Count -eq 0 -and $toolbarNames.Count -eq 1 -and $toolbarNames[0] -in $storageNames)
  if($verifiedDirectory -and !$navigation.ContainsKey($round)) {
    $navigation[$round]=if($crumbs.Count -eq 2){'documents'}else{'root'}
  }
  # 工具栏折叠后保留本轮已核实的导航状态；滚动不进入任何其他目录。
  if(!$drawerOpen -and $navigation.ContainsKey($round) -and $navigation[$round] -in @('root','documents')) {
    $verifiedDirectory=$true
  }
  $directoryList=@($nodes|Where-Object{$_.'resource-id' -match '/dir_list$' -and $_.scrollable -eq 'true'})
  if(!$drawerOpen -and $verifiedDirectory -and !$inside.Count -and $directoryList.Count -eq 1) {
    $key="$round-scroll-$($navigation[$round])"
    if(!$attempts.ContainsKey($key)){$attempts[$key]=0}
    if($attempts[$key] -lt 20 -and $directoryList[0].bounds -match '^\[(\d+),(\d+)\]\[(\d+),(\d+)\]$') {
      $left=[int]$Matches[1]; $top=[int]$Matches[2]; $right=[int]$Matches[3]; $bottom=[int]$Matches[4]
      if($bottom-$top -gt 200 -and $right-$left -gt 100 -and (Get-OwnedPicker) -eq $ui.package) {
        $x=[int](($left+$right)/2)
        # 先向上找回列表开头，再逐段向下扫描，避免系统恢复旧滚动位置。
        $start=[int]($top+($bottom-$top)*0.8)
        $end=[int]($top+($bottom-$top)*0.4)
        if($attempts[$key] -lt 5){$swap=$start;$start=$end;$end=$swap}
        & $adb -s $Serial shell input swipe $x $start $x $end 400|Out-Null
        if($LASTEXITCODE -eq 0){$attempts[$key]++;Write-Status "SAF_VERIFIED_DIRECTORY_SCROLL round=$round";Start-Sleep -Milliseconds 700;continue}
      }
    }
  }
  $drawer=@($nodes|Where-Object{$_.'content-desc' -in @('显示根目录','显示根','顯示根目錄','Show roots','Open navigation drawer','打开导航抽屉') -and $_.enabled -eq 'true'})
  if($drawer.Count -eq 1 -and $inside.Count -eq 0 -and !$verifiedDirectory) {
    $key="$round-drawer"
    if(!$attempts.ContainsKey($key)){$attempts[$key]=0}
    if($attempts[$key] -lt 3){$attempts[$key]++;[void](Tap-Node $ui $drawer[0] "SAF_ROOT_DRAWER_OPENED round=$round");continue}
  }
  # 只留不含文件名、路径或其他应用内容的资源标识，未知状态不执行点击。
  $ids=@($nodes|Where-Object{$_.'resource-id'}|ForEach-Object{$_.'resource-id'}|Sort-Object -Unique)
  Write-Status ("SAF_WAITING_VERIFIED_TARGET round=$round ids="+($ids -join ','))
  Start-Sleep -Milliseconds 600
}
"SAF_CONFIRMED_ROUNDS=$($confirmed.Count)"|Add-Content -LiteralPath $log -Encoding UTF8
if($confirmed.Count -ne 2){exit 1}
exit 0
