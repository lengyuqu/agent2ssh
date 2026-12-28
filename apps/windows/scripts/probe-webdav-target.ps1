#requires -Version 7.3
<#
  Exercise the packaged WinUI client against an isolated daemon and loopback WebDAV fixture.
  Change the saved target after confirmation opens. A stale upload or either restore must be
  refused without any DAV access or local changes. Run an unchanged-target control as well.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$OutputEncoding = [System.Text.UTF8Encoding]::new()
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WebDavProbe {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr x);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
}
'@
[void][WebDavProbe]::SetProcessDpiAwarenessContext(-4)

$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
if (!$OutputDirectory) { $OutputDirectory = Join-Path $pkg "..\WebDavTarget probe-$ts" }
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
[void](New-Item -ItemType Directory -Force -Path $outDir)
$lines = [System.Collections.Generic.List[string]]::new()
function Log([string]$m) { $script:lines.Add($m); Write-Host $m }

function Get-FreePort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start(); try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
$root = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-WebDavTarget-').FullName
$cfg = Join-Path $root 'cfg'; $layout = Join-Path $root 'layout'; $appdata = Join-Path $root 'appdata'; $codebuddy = Join-Path $root 'codebuddy'
New-Item -ItemType Directory -Force -Path $cfg, $layout, $appdata, $codebuddy | Out-Null
$script:app = $null; $script:hw = [IntPtr]::Zero
$script:dav = $null; $daemonStarted = $false; $token = ''; $base = ''
$result = 1

function Api-Raw([string]$Method, [string]$Route, $Body = $null) {
    $p = @{ Uri = "$base/$Route"; Method = $Method; NoProxy = $true; TimeoutSec = 30; SkipHttpErrorCheck = $true
            Headers = @{ Authorization = "Bearer $token" } }
    if ($null -ne $Body) {
        $p.ContentType = 'application/json; charset=utf-8'
        $p.Body = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 10 -Compress }
    }
    Invoke-WebRequest @p
}
function Api([string]$Method, [string]$Route, $Body = $null) {
    $r = Api-Raw $Method $Route $Body
    if ($r.StatusCode -ge 400) { throw "HTTP $($r.StatusCode) $Route : $($r.Content)" }
    if ($r.Content.Length -gt 0) { $r.Content | ConvertFrom-Json } else { $null }
}
function Get-Ctl($window, [string]$Id) {
    if (!$window) { return $null }
    $c = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
    $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $c)
}
function Get-CtlText($window, [string]$Id) {
    $e = Get-Ctl $window $Id
    if (!$e) { return '' }
    "$($e.Current.Name) $($e.Current.HelpText)".Trim()
}
function Wait-Until([scriptblock]$Cond, [string]$Case, [int]$Seconds = 15) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $Cond) { return } } catch [System.Windows.Automation.ElementNotAvailableException] { }
        Start-Sleep -Milliseconds 100
    } while ($sw.Elapsed.TotalSeconds -lt $Seconds)
    throw "TIMEOUT: $Case"
}
function Wait-Ctl($window, [string]$Id, [int]$Seconds = 12) {
    Wait-Until { $null -ne (Get-Ctl $window $Id) } "control $Id" $Seconds
    return Get-Ctl $window $Id
}
function Invoke-Ctl($window, [string]$Id, [int]$Seconds = 12) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    do {
        $e = Get-Ctl $window $Id
        if ($e -and $e.Current.IsEnabled) {
            $e.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            Start-Sleep -Milliseconds 250
            return
        }
        Start-Sleep -Milliseconds 100
    } while ($sw.Elapsed.TotalSeconds -lt $Seconds)
    throw "TIMEOUT: control unavailable $Id"
}
function Dav-State { Invoke-RestMethod "http://127.0.0.1:$davPort/__ctl/state" -NoProxy -TimeoutSec 5 }
function Save-WebDav([string]$RemotePath, [string]$Password = '', [string]$SyncPassword = '') {
    $body = @{ enabled = $true; url = "http://127.0.0.1:$davPort"; username = 'davuser'; remote_path = $RemotePath }
    if ($Password.Length -gt 0) { $body.password = $Password }
    if ($SyncPassword.Length -gt 0) { $body.sync_password = $SyncPassword }
    return Api 'Put' 'webdav/config' $body
}
function Refresh-Target {
    Invoke-Ctl $win 'WebDavRefresh'
    Wait-Until { (Get-Ctl $win 'WebDavPush').Current.IsEnabled } 'refresh saved target'
}
function Open-Confirmation([string]$Button) {
    Invoke-Ctl $win $Button
    Wait-Until { (Get-CtlText $win 'ManagementDialogBody') -like '*target-a.json*' } "$Button must show A"
    if ($Button -eq 'WebDavRestoreDownload' -and (Get-CtlText $win 'ManagementDialogBody') -notlike "*$downloadId*") {
        throw 'download confirmation lost the selected id'
    }
}
function Finish-Confirmation([string]$Button = 'PrimaryButton') {
    Invoke-Ctl $win $Button
    Wait-Until { $null -eq (Get-Ctl $win 'PrimaryButton') } 'confirmation closed'
    Wait-Until { (Get-Ctl $win 'WebDavRefresh').Current.IsEnabled } 'write completed'
}
function Snapshot-Ids {
    return (@(Api 'Get' 'config/snapshots' | ForEach-Object { $_.id }) | Sort-Object) -join ','
}
function Assert-NoChange([string]$Button, [switch]$Cancel) {
    $before = (Dav-State).requests.Count
    $snapshots = Snapshot-Ids
    $hash = (Get-FileHash -LiteralPath (Join-Path $cfg 'hosts.json')).Hash
    Open-Confirmation $Button
    if ($Cancel) {
        Finish-Confirmation 'CloseButton'
    } else {
        [void](Save-WebDav '/p3c/target-b.json')
        Finish-Confirmation
    }
    $after = Dav-State
    if ($after.requests.Count -ne $before) {
        throw "$Button unexpectedly contacted DAV: $($after.requests | ConvertTo-Json -Compress)"
    }
    if ((Snapshot-Ids) -ne $snapshots -or (Get-FileHash -LiteralPath (Join-Path $cfg 'hosts.json')).Hash -ne $hash) {
        throw "$Button changed local hosts or snapshots"
    }
    if (!$Cancel) {
        $notice = Get-CtlText $win 'WebDavNotice'
        if ($notice -notlike '*目标已变更*412*刷新*' -or $notice -like '*结果未知*') {
            throw "$Button missing definite target conflict: $notice"
        }
        foreach ($id in 'WebDavPush','WebDavRestoreDownload','WebDavRestoreLatest') {
            if ((Get-Ctl $win $id).Current.IsEnabled) { throw "$id still enabled before refresh" }
        }
        [void](Save-WebDav '/p3c/target-a.json')
        Refresh-Target
    }
    Log "PASS $Button cancel=$($Cancel.IsPresent): no DAV request, no host change, no new snapshot"
}

try {
    $davPort = Get-FreePort
    do { $daemonPort = Get-FreePort } while ($daemonPort -eq $davPort)
    $base = "http://127.0.0.1:$daemonPort"
    $davOut = Join-Path $root 'dav.out'; $davErr = Join-Path $root 'dav.err'
    $script:dav = Start-Process -FilePath 'python' -ArgumentList @('-u', "`"$PSScriptRoot/fixture-webdav.py`"", '--port', "$davPort",
        '--user', 'davuser', '--password', 'davpass') -RedirectStandardOutput $davOut -RedirectStandardError $davErr -PassThru -WindowStyle Hidden
    $davReady = $false
    for ($i = 0; $i -lt 60 -and !$davReady; $i++) {
        Start-Sleep -Milliseconds 120
        try { $st = Invoke-RestMethod "http://127.0.0.1:$davPort/__ctl/state" -NoProxy -TimeoutSec 2; if ($null -ne $st.objects) { $davReady = $true } } catch { }
    }
    if (!$davReady) { throw "WebDAV fixture not ready: $(Get-Content -Raw $davErr -ErrorAction SilentlyContinue)" }

    @{ schema_version = 1; hosts = @(@{ name = 'wdav-seed'; host = '127.0.0.2'; port = 22; user = 'u'; tags = @('probe') }) } |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8
    $env:AGENT2SSH_CONFIG_DIR = $cfg
    $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$daemonPort"
    $env:HOME = $cfg; $env:USERPROFILE = $cfg; $env:APPDATA = $appdata
    $env:CODEBUDDY_CONFIG_DIR = $codebuddy; $env:AGENT2SSH_LAYOUT_DIR = $layout
    if (Test-Path Env:AGENT2SSH_DAEMON_TOKEN) { Remove-Item Env:AGENT2SSH_DAEMON_TOKEN -ErrorAction SilentlyContinue }
    $sp = Start-Process -FilePath $cli -ArgumentList @('daemon', 'start') -WindowStyle Hidden -PassThru
    if (-not $sp.WaitForExit(20000)) { try { $sp.Kill() } catch { } }
    $daemonStarted = $true
    $health = $null
    for ($i = 0; $i -lt 100 -and !$health; $i++) {
        Start-Sleep -Milliseconds 150
        try { $health = Invoke-RestMethod "$base/health" -NoProxy -TimeoutSec 2 } catch { }
    }
    if (!$health -or !$health.ok) { throw 'isolated daemon did not become healthy' }
    $token = (Get-Content -Raw -LiteralPath (Join-Path $cfg 'daemon.token')).Trim()
    Log "daemon pid=$($health.pid) version=$($health.version) caps_expected_target=$(@($health.capabilities) -contains 'webdav.expected_target')"

    $appExe = Join-Path $pkg 'Agent2SSHNative.exe'
    $appStart = [Diagnostics.ProcessStartInfo]::new($appExe)
    $appStart.UseShellExecute = $false
    $appProc = [Diagnostics.Process]::Start($appStart)
    $win = $null
    for ($i = 0; $i -lt 160; $i++) {
        Start-Sleep -Milliseconds 100
        $appProc.Refresh()
        if ($appProc.HasExited) { throw "WinUI exited early with $($appProc.ExitCode)" }
        if ($appProc.MainWindowHandle -ne [IntPtr]::Zero) {
            $script:hw = $appProc.MainWindowHandle
            $win = [System.Windows.Automation.AutomationElement]::FromHandle($script:hw)
            if (Get-Ctl $win 'PreviewStatus') { break }
        }
    }
    if (!$win -or !(Get-Ctl $win 'PreviewStatus')) { throw 'WinUI window not ready' }
    $script:app = $appProc
    [void][WebDavProbe]::SetForegroundWindow($script:hw)
    Wait-Until { (Get-CtlText $win 'FocusLabel') -like '*终端已聚焦*' } 'initial terminal focus' 12

    Invoke-Ctl $win 'SettingsTab'
    $navigation = Wait-Ctl $win 'SettingsCategories' 8
    $navId = 'SettingsNav_configSync'
    $scroll = $null
    if (!(Get-Ctl $win $navId) -and $navigation.TryGetCurrentPattern(
        [System.Windows.Automation.ScrollPattern]::Pattern, [ref]$scroll) -and $scroll.Current.VerticallyScrollable) {
        $scroll.SetScrollPercent(-1, 0)
        Start-Sleep -Milliseconds 250
        for ($step = 0; !(Get-Ctl $win $navId) -and $scroll.Current.VerticalScrollPercent -lt 100 -and $step -lt 12; $step++) {
            $scroll.Scroll([System.Windows.Automation.ScrollAmount]::NoAmount,
                [System.Windows.Automation.ScrollAmount]::LargeIncrement)
            Start-Sleep -Milliseconds 250
        }
    }
    (Wait-Ctl $win $navId 8).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Invoke-Ctl $win 'SettingsWebDavTab'
    Wait-Until { (Get-CtlText $win 'WebDavStatusText') -like '*配置*' } 'webdav pane loaded' 10
    if ($health.capabilities -notcontains 'webdav.expected_target') { throw 'packaged daemon lacks target checks' }
    [void](Save-WebDav '/p3c/target-a.json' 'davpass' 'sync-secret-1')
    Refresh-Target
    Assert-NoChange 'WebDavPush' -Cancel
    Assert-NoChange 'WebDavPush'

    # Upload version 1 and retain a specific local download. The next upload, to the same
    # destination, includes an extra host so the two restore sources are distinguishable.
    Open-Confirmation 'WebDavPush'
    Finish-Confirmation
    Wait-Until { (Get-CtlText $win 'WebDavNotice') -like '*上传成功*' } 'first upload'
    if ((Dav-State).objects.'/p3c/target-a.json' -le 0) { throw 'first upload missing' }
    Invoke-Ctl $win 'WebDavPull'
    Wait-Until { (Get-CtlText $win 'WebDavNotice') -like '*已下载并校验备份*' } 'pull done'
    if ((Get-CtlText $win 'WebDavPullText') -notmatch '(download-[0-9A-Za-z-]+)') { throw 'missing download id' }
    $downloadId = $Matches[1]
    [void](Api 'Put' 'hosts' @{ intent = 'create'; host = @{ name = 'wdav-version-two'; host = '127.0.0.2'; port = 22; user = 'u' } })
    Open-Confirmation 'WebDavPush'
    Finish-Confirmation
    Wait-Until { (Get-CtlText $win 'WebDavNotice') -like '*上传成功*' } 'second upload'
    $puts = @((Dav-State).requests | Where-Object { $_[0] -eq 'PUT' })
    if ($puts.Count -ne 2) { throw "expected two PUTs, got $($puts.Count)" }
    Log "PASS confirmed uploads: two PUTs, retained download $downloadId"

    foreach ($id in 'WebDavRestoreLatest','WebDavRestoreDownload') {
        Assert-NoChange $id -Cancel
        Assert-NoChange $id
    }

    $before = (Dav-State).requests.Count
    Open-Confirmation 'WebDavRestoreDownload'
    Finish-Confirmation
    Wait-Until { (Get-CtlText $win 'WebDavNotice') -like '*已从已下载备份*' } 'download restored'
    if ((Dav-State).requests.Count -ne $before) { throw 'download restore contacted DAV' }
    if (@(Api 'Get' 'hosts' | Where-Object { $_.name -eq 'wdav-version-two' }).Count -ne 0) { throw 'wrong downloaded content' }
    Log 'PASS specified download restored version 1 without a remote request'

    Open-Confirmation 'WebDavRestoreLatest'
    Finish-Confirmation
    Wait-Until { (Get-CtlText $win 'WebDavNotice') -like '*云端最新备份*' } 'latest restored'
    if (@(Api 'Get' 'hosts' | Where-Object { $_.name -eq 'wdav-version-two' }).Count -ne 1) { throw 'latest backup not restored' }
    Log 'PASS latest restore loaded version 2'
    $result = 0
}
catch {
    Log "FAILED: $($_.Exception.Message)"
    Log $_.ScriptStackTrace
    try {
        if ($base) {
            $st = Api 'Get' 'webdav/config'
            Log "debug status: [$($st.status | ConvertTo-Json -Compress -Depth 5)]"
        }
    } catch { Log "debug status failed: $($_.Exception.Message)" }
    try {
        if (Test-Path -LiteralPath (Join-Path $cfg 'app.log')) {
            $tail = Get-Content -LiteralPath (Join-Path $cfg 'app.log') -Tail 12
            Log ("debug app.log tail: " + ($tail -join ' || '))
        }
    } catch { }
    $result = 1
}
finally {
    try { if ($script:app -and !$script:app.HasExited) { $script:app.Kill(); $script:app.WaitForExit(3000) | Out-Null } } catch { }
    try {
        if ($script:dav -and !$script:dav.HasExited) {
            & taskkill.exe /PID $script:dav.Id /T /F 2>$null | Out-Null
            if (!$script:dav.HasExited) { $script:dav.Kill() }
            $script:dav.WaitForExit(2000) | Out-Null
        }
    } catch { }
    if ($daemonStarted) {
        try {
            $env:AGENT2SSH_CONFIG_DIR = $cfg
            $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$daemonPort"
            $sp = Start-Process -FilePath $cli -ArgumentList @('daemon', 'stop') -WindowStyle Hidden -PassThru
            if (-not $sp.WaitForExit(8000)) { try { $sp.Kill() } catch { } }
        } catch { }
        Start-Sleep -Milliseconds 400
    }
    $logPath = Join-Path $outDir 'webdav-target-probe.log'
    $lines | Set-Content -LiteralPath $logPath -Encoding utf8
    Write-Host "probe log: $logPath"
    foreach ($file in Get-ChildItem -LiteralPath $root -File -Recurse -ErrorAction SilentlyContinue) {
        try { if ($file.IsReadOnly) { $file.IsReadOnly = $false } } catch { }
    }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
exit $result
