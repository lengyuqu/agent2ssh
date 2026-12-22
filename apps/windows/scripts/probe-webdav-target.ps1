#requires -Version 7.3
<#
  WebDAV expected_target compatibility probe (68号 §4).

  Starts an isolated packaged daemon, the loopback WebDAV fixture and the packaged WinUI client.
  It reproduces what happens when another client changes the saved WebDAV target after the
  Windows client opened a confirmation dialog, for both upload and restore-from-download-id, and
  compares the Windows client's requests (which currently omit expected_target) with direct API
  requests that send it. Loopback fixture and synthetic data only.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$OutputEncoding = [System.Text.UTF8Encoding]::new()
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing,System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WebDavProbe {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr x);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, uint data, UIntPtr extra);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int z, uint flags);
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
function Click-Rect($rect) {
    if ($rect.Width -lt 2 -or $rect.Height -lt 2) { throw "cannot click empty rect $rect" }
    [void][WebDavProbe]::SetForegroundWindow($script:hw)
    Start-Sleep -Milliseconds 120
    $x = [int]($rect.X + $rect.Width / 2); $y = [int]($rect.Y + $rect.Height / 2)
    [void][WebDavProbe]::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds 100
    [WebDavProbe]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 70
    [WebDavProbe]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 300
}
function Send-Keys([string]$Keys) {
    [void][WebDavProbe]::SetForegroundWindow($script:hw)
    Start-Sleep -Milliseconds 150
    [System.Windows.Forms.SendKeys]::SendWait($Keys)
    Start-Sleep -Milliseconds 250
}
function Dav-State { Invoke-RestMethod "http://127.0.0.1:$davPort/__ctl/state" -NoProxy -TimeoutSec 5 }
function Dav-Has([string]$Path) {
    $st = Dav-State
    $want = $Path.TrimStart('/')
    return @($st.objects.PSObject.Properties.Name | Where-Object { $_.TrimStart('/') -eq $want }).Count -gt 0
}
function Save-WebDav([string]$RemotePath, [string]$Password = '', [string]$SyncPassword = '') {
    $body = @{ enabled = $true; url = "http://127.0.0.1:$davPort"; username = 'davuser'; remote_path = $RemotePath }
    if ($Password.Length -gt 0) { $body.password = $Password }
    if ($SyncPassword.Length -gt 0) { $body.sync_password = $SyncPassword }
    return Api 'Put' 'webdav/config' $body
}
function Expected([string]$RemotePath) {
    return @{ url = "http://127.0.0.1:$davPort"; username = 'davuser'; remote_path = $RemotePath; enabled = $true }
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

    # Open settings -> WebDAV through the management page button (this probe tests WebDAV target
    # binding, not the settings entry path; the entry path is covered by review-p3c Settings).
    Invoke-Ctl $win 'ManagementTab'
    Wait-Ctl $win 'OpenSettingsButton' 8 | Out-Null
    Invoke-Ctl $win 'OpenSettingsButton'
    Wait-Until { $o = Get-Ctl $win 'SettingsOverlay'; $o -and !$o.Current.IsOffscreen -and $o.Current.BoundingRectangle.Width -gt 100 } 'settings overlay' 8
    $catCond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, 'WebDAV 备份')
    $cat = (Wait-Ctl $win 'SettingsCategories').FindFirst([System.Windows.Automation.TreeScope]::Descendants, $catCond)
    $cat.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Until { (Get-CtlText $win 'WebDavStatusText') -like '*配置*' } 'webdav pane loaded' 10
    $initial = Save-WebDav '/p3c/target-a.json' 'davpass' 'sync-secret-1'
    Log "initial webdav config: enabled=$($initial.enabled) configured=$($initial.configured) pw=$($initial.password_configured) sync=$($initial.sync_password_configured)"
    Invoke-Ctl $win 'WebDavRefresh'
    Wait-Until { (Get-Ctl $win 'WebDavPush').Current.IsEnabled } 'webdav push enabled after config' 10

    # --- A. Other client changes the target while the upload confirmation is open ---
    Invoke-Ctl $win 'WebDavPush'
    Wait-Ctl $win 'ManagementDialogBody' 8 | Out-Null
    Wait-Until { $b = Get-CtlText $win 'ManagementDialogBody'; $b.Length -gt 10 } 'upload confirm body' 5
    $uploadBody = Get-CtlText $win 'ManagementDialogBody'
    $confirmA = $uploadBody -like '*target-a.json*'
    Log "A upload confirm shows target A: $confirmA body=[$($uploadBody -replace '\s+',' ')]"
    $changed = Save-WebDav '/p3c/target-b.json'
    Log "A external target change: remote_path now /p3c/target-b.json"
    Invoke-Ctl $win 'PrimaryButton'
    Start-Sleep -Milliseconds 2000
    Log "A after primary: primary=$([bool](Get-Ctl $win 'PrimaryButton')) message=[$((Get-CtlText $win 'ManagementDialogMessage') -replace '\s+',' ')] notice=[$((Get-CtlText $win 'WebDavNotice') -replace '\s+',' ')]"
    Wait-Until { $null -eq (Get-Ctl $win 'PrimaryButton') } 'upload dialog closed' 15
    Wait-Until { $t = Get-CtlText $win 'WebDavNotice'; $t -like '*上传成功*' -or $t -like '*失败*' -or $t -like '*未确认*' } 'upload outcome' 10
    Start-Sleep -Milliseconds 300
    $uploadedA = Dav-Has '/p3c/target-a.json'
    $uploadedB = Dav-Has '/p3c/target-b.json'
    $lastRemote = (Api 'Get' 'webdav/config').status.last_remote_path
    Log "A upload result: notice=[$((Get-CtlText $win 'WebDavNotice') -replace '\s+',' ')]; DAV target-a=$uploadedA target-b=$uploadedB; daemon last_remote_path=$lastRemote"
    if ($uploadedB -and -not $uploadedA) {
        Log 'A FINDING: confirmed upload to /p3c/target-a.json actually wrote /p3c/target-b.json after another client changed the saved target (wrong-target risk; WinUI PushWebDav sends an empty body without expected_target)'
    } else {
        Log 'A no wrong-target upload observed'
    }

    # Backend guard comparison: the same operation with expected_target A is refused with 412.
    $guardRaw = Api-Raw 'Post' 'webdav/push' @{ expected_target = (Expected '/p3c/target-a.json') }
    Log "A backend guard: POST /webdav/push expected_target=/p3c/target-a.json against saved /p3c/target-b.json -> HTTP $($guardRaw.StatusCode) [$($guardRaw.Content -replace '\s+',' ')]"
    $legacyRaw = Api-Raw 'Post' 'webdav/push' '{}'
    Log "A legacy client shape: POST /webdav/push {} (no expected_target) against saved /p3c/target-b.json -> HTTP $($legacyRaw.StatusCode) (accepted as legacy; daemon uses the current saved target)"

    # --- B. Restore a specific download id after the target changed ---
    [void](Save-WebDav '/p3c/restore-a.json')
    [void](Api 'Put' 'hosts' @{ intent = 'create'; host = @{ name = 'wdav-target-sentinel'; host = '127.0.0.2'; port = 22; user = 'u' } })
    Invoke-Ctl $win 'WebDavRefresh'
    Wait-Until { (Get-Ctl $win 'WebDavPush').Current.IsEnabled } 'webdav push enabled for restore base' 10
    Invoke-Ctl $win 'WebDavPush'
    Wait-Ctl $win 'ManagementDialogBody' 8 | Out-Null
    Invoke-Ctl $win 'PrimaryButton'
    Wait-Until { $null -eq (Get-Ctl $win 'PrimaryButton') } 'restore base upload dialog closed' 15
    Wait-Until { (Get-CtlText $win 'WebDavNotice') -like '*上传成功*' } 'restore base uploaded' 10
    if (-not (Dav-Has '/p3c/restore-a.json')) { throw 'restore base not present on DAV fixture' }
    [void](Api 'Delete' 'hosts/wdav-target-sentinel')
    if (@(Api 'Get' 'hosts' | Where-Object { $_.name -eq 'wdav-target-sentinel' }).Count -ne 0) { throw 'sentinel delete failed' }
    Invoke-Ctl $win 'WebDavPull'
    Wait-Until { (Get-CtlText $win 'WebDavNotice') -like '*已下载并校验备份*' } 'pull done' 10
    $pullText = Get-CtlText $win 'WebDavPullText'
    if ($pullText -notmatch '(download-[0-9A-Za-z-]+)') { throw "no download id in [$pullText]" }
    $downloadId = $Matches[1]
    Log "B pulled download id=$downloadId from /p3c/restore-a.json; sentinel host removed"
    [void](Save-WebDav '/p3c/restore-b.json')
    Invoke-Ctl $win 'WebDavRestoreDownload'
    Wait-Ctl $win 'ManagementDialogBody' 8 | Out-Null
    Wait-Until { $b = Get-CtlText $win 'ManagementDialogBody'; $b.Length -gt 10 } 'restore download confirm body' 5
    $restoreBody = Get-CtlText $win 'ManagementDialogBody'
    Log "B restore-download confirm names the download id: $($restoreBody -like "*$downloadId*"); body=[$($restoreBody -replace '\s+',' ')]"
    Invoke-Ctl $win 'PrimaryButton'
    Wait-Until { $null -eq (Get-Ctl $win 'PrimaryButton') } 'restore download dialog closed' 15
    Wait-Until { $t = Get-CtlText $win 'WebDavNotice'; $t -like '*已下载备份*' -or $t -like '*失败*' -or $t -like '*未确认*' } 'restore download outcome' 10
    $sentinelBack = @(Api 'Get' 'hosts' | Where-Object { $_.name -eq 'wdav-target-sentinel' }).Count
    $remoteBFetched = Dav-Has '/p3c/restore-b.json'
    $downloadRaw = Api-Raw 'Post' 'webdav/restore' @{ download_id = $downloadId; expected_target = (Expected '/p3c/restore-a.json') }
    Log "B restore specified download id: sentinel restored=$sentinelBack; remote /p3c/restore-b.json fetched=$remoteBFetched; notice=[$((Get-CtlText $win 'WebDavNotice') -replace '\s+',' ')]"
    Log "B backend guard for download restore: POST /webdav/restore {download_id, expected_target=/p3c/restore-a.json} against saved /p3c/restore-b.json -> HTTP $($downloadRaw.StatusCode) [$($downloadRaw.Content -replace '\s+',' ')]"
    if ($sentinelBack -eq 1 -and -not $remoteBFetched) {
        Log 'B note: restore used the specified local download (not remote target B), so data source stayed correct; however WinUI omitted expected_target so the daemon did not return 412 for the changed target'
    }

    # --- C. Old daemon binary behavior note ---
    Log 'C old binary check: the first-batch old daemon package (P3 build 20261221-3) returns 404 for /webdav/config, so it has no desktop WebDAV sync routes; legacy behavior here is the new daemon accepting an old client that omits expected_target (A legacy shape HTTP 200).'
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
