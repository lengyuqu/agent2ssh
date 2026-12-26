#requires -Version 7.3
<#
  WA04 specialized live WinUI verification (isolated fixture only):
    - C5 daemon lifecycle: cold start, reuse on rediscover, rediscover does NOT start a stopped daemon,
      manual start, idle close never stops the shared daemon.
    - C1/C2 main-window exit: active PTY + draft + GateReason input summary, non-stacked repeated close,
      cancel preserves PTY / input / draft, unified confirm followed by Playbook's own draft prompt
      aborts via 继续编辑 without releasing PTY; confirmed exit releases PTY while shared daemon and
      daemon-managed background task continue; reopened client finds original task ID in 任务 list.
    - C3 ExecutionWindow real SSH run and singleton reopen without overwriting state; C6 config import
      runtime refresh updates the host list while keeping the Playbook draft intact.

  Every resource (AGENT2SSH_CONFIG_DIR, HOME, USERPROFILE, APPDATA, layout, daemon port, SSH container)
  is throwaway and isolated. Never touches the operator's real config, daemon or approvals.jsonl.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type -AssemblyName System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class Wa04Win {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
}
'@
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()

$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
if (!(Test-Path -LiteralPath $cli)) { throw "package CLI missing: $cli" }
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $pkg) ("wa04-lifecycle-" + (Get-Date -Format 'yyyyMMdd-HHmmss')) }
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
[void](New-Item -ItemType Directory -Force -Path $outDir)
$logPath = Join-Path $outDir 'wa04-lifecycle.log'
$script:logWriter = [IO.StreamWriter]::new($logPath, $false, [Text.UTF8Encoding]::new($false))
function Log-Line([string]$line) {
    Write-Host $line
    $script:logWriter.WriteLine($line)
    $script:logWriter.Flush()
}
function Get-FreePort {
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $l.Start(); try { return [int]$l.LocalEndpoint.Port } finally { $l.Stop() }
}
function Assert-True($cond, [string]$what) { if (!$cond) { throw "ASSERT FAILED: $what" } }

function Find-Ctl($window, [string]$id) {
    if ($null -eq $window) { return $null }
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    return $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
}
function Get-MainWindow($app) {
    if ($app.HasExited) { throw "app exited early (code $($app.ExitCode))" }
    $app.Refresh()
    $fallback = $null
    if ($app.MainWindowHandle -ne [IntPtr]::Zero) {
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        if ($null -ne (Find-Ctl $el 'TerminalTab') -and $null -ne (Find-Ctl $el 'ApprovalsTab')) { return $el }
        $fallback = $el
    }
    # Process.MainWindowHandle can point at a newly opened child window once several top-level
    # windows exist; identify the real main window by its NavRail buttons instead.
    foreach ($w in (Get-AppWindows $app.Id)) {
        if ($null -ne (Find-Ctl $w 'TerminalTab') -and $null -ne (Find-Ctl $w 'ApprovalsTab')) { return $w }
    }
    return $fallback
}
function Get-AppWindows([int]$procId) {
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $procId)
    return @([System.Windows.Automation.AutomationElement]::RootElement.FindAll(
        [System.Windows.Automation.TreeScope]::Children, $cond))
}
function Find-InApp([int]$procId, [string]$id) {
    foreach ($w in (Get-AppWindows $procId)) {
        $ctl = Find-Ctl $w $id
        if ($ctl) { return @{ Window = $w; Control = $ctl } }
    }
    return $null
}
function Wait-Win($app, [string]$id, [int]$seconds = 20) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $seconds) {
        $win = Get-MainWindow $app
        $ctl = Find-Ctl $win $id
        if ($ctl) { return $win }
        Start-Sleep -Milliseconds 150
    }
    throw "main window control not found: $id"
}
function Wait-Child([int]$procId, [string]$id, [int]$seconds = 20) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $seconds) {
        $hit = Find-InApp $procId $id
        if ($hit) { return $hit }
        Start-Sleep -Milliseconds 150
    }
    throw "child window control not found in process ${procId}: $id"
}
function Invoke-Ui($window, [string]$id, [int]$seconds = 12) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $ctl = $null
    while ($sw.Elapsed.TotalSeconds -lt $seconds) {
        $ctl = Find-Ctl $window $id
        if ($ctl -and $ctl.Current.IsEnabled) { break }
        Start-Sleep -Milliseconds 100
        $ctl = $null
    }
    if (!$ctl) { throw "control not enabled or missing: $id" }
    $ctl.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 300
}
function Invoke-NamedButton($window, [string]$name, [int]$seconds = 10) {
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $seconds) {
        $btn = @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond) |
            Where-Object { $_.Current.Name -eq $name }) | Select-Object -First 1
        if ($btn) {
            $btn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            Start-Sleep -Milliseconds 350
            return
        }
        Start-Sleep -Milliseconds 150
    }
    throw "button named '$name' not found"
}
function Set-UiText($window, [string]$id, [string]$value) {
    $ctl = Find-Ctl $window $id
    if (!$ctl) { throw "textbox missing: $id" }
    $ctl.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($value)
    Start-Sleep -Milliseconds 250
}
function Get-UiText($window, [string]$id) {
    $ctl = Find-Ctl $window $id
    if (!$ctl) { return '' }
    try { return [string]$ctl.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value } catch { }
    return [string]$ctl.Current.Name
}
function Wait-Cond([scriptblock]$cond, [string]$what, [int]$seconds = 20) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $seconds) {
        try { if (& $cond) { return } } catch { }
        Start-Sleep -Milliseconds 150
    }
    throw "timeout waiting for: $what"
}
function Select-PivotTab($window, [string]$pivotId, [string]$name) {
    $pivot = Find-Ctl $window $pivotId
    if (!$pivot) { throw "pivot missing: $pivotId" }
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::TabItem)
    for ($i = 0; $i -lt 50; $i++) {
        foreach ($tab in $pivot.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
            try {
                if ($tab.Current.Name -like "*$name*") {
                    $tab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
                    Start-Sleep -Milliseconds 350
                    return
                }
            } catch { }
        }
        Start-Sleep -Milliseconds 150
    }
    throw "pivot tab '$name' not found in $pivotId"
}
function Select-ComboItem($window, [string]$id, [string]$label) {
    $combo = Find-Ctl $window $id
    if (!$combo) { throw "combo missing: $id" }
    try { [void][Wa04Win]::SetForegroundWindow([IntPtr]$window.Current.NativeWindowHandle) } catch { }
    $expand = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    Start-Sleep -Milliseconds 400
    # Only search descendants of the ComboBox itself; searching RootElement also matches HostList
    # ListItems in the main window behind the dialog.
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::ListItem)
    for ($i = 0; $i -lt 40; $i++) {
        foreach ($item in $combo.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
            try {
                if ($item.Current.Name -like "*$label*") {
                    $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
                    Start-Sleep -Milliseconds 250
                    try { $expand.Collapse() } catch { }
                    return
                }
            } catch { }
        }
        Start-Sleep -Milliseconds 100
    }
    try { $expand.Collapse() } catch { }
    throw "combo item '$label' not found under $id"
}

$testRoot = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-WA04-').FullName
$cfg = Join-Path $testRoot 'cfg'
$layoutDir = Join-Path $testRoot 'layout'
$appData = Join-Path $testRoot 'appdata'
New-Item -ItemType Directory -Force -Path $cfg, $layoutDir, $appData | Out-Null

$container = "a2s-wa04-$([Guid]::NewGuid().ToString('N').Substring(0,10))"
$sshPort = Get-FreePort
$daemonPort = Get-FreePort
$daemonBase = "http://127.0.0.1:$daemonPort"

$procs = New-Object System.Collections.Generic.List[Diagnostics.Process]
function Start-IsolatedDaemonCli([string[]]$cliArgs) {
    $tag = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $outFile = Join-Path $testRoot "cli-$tag.out"
    $errFile = Join-Path $testRoot "cli-$tag.err"
    $p = Start-Process -FilePath $cli -ArgumentList $cliArgs -WorkingDirectory (Split-Path $cli) `
        -RedirectStandardOutput $outFile -RedirectStandardError $errFile -PassThru -WindowStyle Hidden
    if (!$p.WaitForExit(25000)) { try { $p.Kill() } catch { } ; throw "daemon CLI timed out: $($cliArgs -join ' ')" }
    return [int]$p.ExitCode
}
function Test-DaemonHealth {
    try { $h = Invoke-RestMethod "$daemonBase/health" -NoProxy -TimeoutSec 2; if ($h.ok) { return $h } } catch { }
    return $null
}
function Start-NativeClient {
    $psi = [Diagnostics.ProcessStartInfo]::new((Join-Path $pkg 'Agent2SSHNative.exe'))
    $psi.WorkingDirectory = $pkg
    $psi.UseShellExecute = $false
    $psi.Environment['AGENT2SSH_CONFIG_DIR'] = $cfg
    $psi.Environment['AGENT2SSH_DAEMON_ADDR'] = "127.0.0.1:$daemonPort"
    $psi.Environment['AGENT2SSH_LAYOUT_DIR'] = $layoutDir
    $psi.Environment['APPDATA'] = $appData
    $psi.Environment['HOME'] = $testRoot
    $psi.Environment['USERPROFILE'] = $testRoot
    $p = [Diagnostics.Process]::Start($psi)
    $procs.Add($p)
    return $p
}
function Stop-NativeClient($proc, [string]$label) {
    if ($null -eq $proc) { return }
    try {
        if (!$proc.HasExited) {
            [void]$proc.CloseMainWindow()
            if (!$proc.WaitForExit(3000)) { $proc.Kill(); $proc.WaitForExit(5000) }
        }
        Log-Line "client cleanup ($label): exited=$($proc.HasExited)"
    } catch { }
}
function Select-ListRowByName($window, [string]$listId, [string]$namePart) {
    $list = Find-Ctl $window $listId
    Assert-True ($null -ne $list) "list missing: $listId"
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)
    $items = @($list.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond))
    Assert-True ($items.Count -ge 1) "no ListItem rows in $listId"
    $chosen = $items | Where-Object { $_.Current.Name -like "*$namePart*" } | Select-Object -First 1
    if ($null -eq $chosen) { $chosen = $items[0] }
    $chosen.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 300
}
function Ensure-HostSidebar($app) {
    Invoke-Ui (Get-MainWindow $app) 'TerminalTab'
    Start-Sleep -Milliseconds 300
    $w = Get-MainWindow $app
    $btn = Find-Ctl $w 'HostsTab'
    Assert-True ($null -ne $btn) 'HostsTab button missing'
    if ($btn.Current.HelpText -ne '主机侧栏已展开') {
        Invoke-Ui $w 'HostsTab'
        Start-Sleep -Milliseconds 300
    }
}
function Select-ListCategory($window, [string]$listId, [string]$labelPart) {
    $list = Find-Ctl $window $listId
    Assert-True ($null -ne $list) "category list missing: $listId"
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)
    foreach ($item in $list.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
        if ($item.Current.Name -like "*$labelPart*") {
            $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
            Start-Sleep -Milliseconds 300
            return
        }
    }
    throw "category '$labelPart' not found in $listId"
}
function Set-PlaybookDraftStable([int]$procId, [string]$value) {
    # Wait for initial Load() to complete (it does not ClearFields, but avoid racing Paint()).
    Start-Sleep -Seconds 2
    $hit = Find-InApp $procId 'PlaybookDescription'
    Assert-True ($null -ne $hit) 'PlaybookDescription missing'
    Set-UiText $hit.Window 'PlaybookDescription' $value
    for ($i = 0; $i -lt 12; $i++) {
        Start-Sleep -Milliseconds 350
        $again = Find-InApp $procId 'PlaybookDescription'
        if ($null -ne $again -and (Get-UiText $again.Window 'PlaybookDescription') -eq $value) {
            Start-Sleep -Milliseconds 600
            $final = Find-InApp $procId 'PlaybookDescription'
            Assert-True ($null -ne $final -and (Get-UiText $final.Window 'PlaybookDescription') -eq $value) "draft not stable: $value"
            return $final.Window
        }
        if ($null -ne $again) { Set-UiText $again.Window 'PlaybookDescription' $value }
    }
    throw "failed to keep Playbook draft text: $value"
}

$daemonStartedByUs = $false
$exitCode = 1
try {
    $env:AGENT2SSH_CONFIG_DIR = $cfg
    $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$daemonPort"
    $env:HOME = $testRoot
    $env:USERPROFILE = $testRoot

    & docker.exe image inspect agent2ssh-windows-sshd:local *> $null
    if ($LASTEXITCODE -ne 0) {
        & docker.exe build -f "$PSScriptRoot/fixture-sshd.Dockerfile" -t agent2ssh-windows-sshd:local $PSScriptRoot | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'failed to build fixture sshd image' }
    }
    $sshOut = Join-Path $testRoot 'sshd.out'
    $sshErr = Join-Path $testRoot 'sshd.err'
    $sshProc = Start-Process -FilePath 'docker.exe' -ArgumentList @(
        'run', '--rm', '-i', '--name', $container,
        '--publish', "127.0.0.1:${sshPort}:${sshPort}",
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        'agent2ssh-windows-sshd:local', "$sshPort", '/tmp/fixture-client', 'sftp', 'a'
    ) -RedirectStandardOutput $sshOut -RedirectStandardError $sshErr -PassThru -WindowStyle Hidden
    $sshUser = $null
    for ($i = 0; $i -lt 300 -and !$sshUser; $i++) {
        Start-Sleep -Milliseconds 200
        if (Test-Path $sshOut) {
            $first = Get-Content -LiteralPath $sshOut -TotalCount 1 -ErrorAction SilentlyContinue
            if ($first -match '^READY (.+)$') { $sshUser = $Matches[1] }
        }
    }
    if (!$sshUser) { throw "SSH fixture failed to start: $(Get-Content -Raw $sshErr -ErrorAction SilentlyContinue)" }
    & docker.exe cp "$($container):/tmp/fixture-client" "$cfg\client" 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'docker cp fixture key failed' }

    $seedHosts = @(
        @{ name = 'wa04-a'; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = "$cfg\client"; tags = @('wa04'); group = 'batch2' },
        @{ name = 'wa04-b'; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = "$cfg\client"; tags = @('wa04'); group = 'batch2' }
    )
    @{ schema_version = 1; hosts = $seedHosts } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8
    Log-Line "fixture ready sshPort=$sshPort daemonPort=$daemonPort"

    # =========================================================================
    # Phase 1: C5 daemon discovery / start / reuse and idle direct close.
    # =========================================================================
    Log-Line '--- Phase 1: C5 daemon cold start, rediscover, manual start, idle exit ---'
    $app1 = Start-NativeClient
    $win1 = Wait-Win $app1 'PreviewStatus' 25
    $health = $null
    for ($i = 0; $i -lt 40 -and !$health; $i++) { Start-Sleep -Milliseconds 200; $health = Test-DaemonHealth }
    if (!$health) {
        Invoke-Ui $win1 'Discover'
        Wait-Cond { $null -ne (Test-DaemonHealth) } 'manual Discover started cold daemon' 30
        $health = Test-DaemonHealth
    }
    $daemonStartedByUs = $true
    $pid1 = [int]$health.pid
    Log-Line "cold daemon healthy pid=$pid1"
    $token = (Get-Content -Raw -LiteralPath (Join-Path $cfg 'daemon.token')).Trim()
    $headers = @{ Authorization = "Bearer $token" }

    $win1 = Wait-Win $app1 'ActivityTab' 15
    Invoke-Ui $win1 'ActivityTab'
    Invoke-Ui $win1 'ReviewDiscover'
    Start-Sleep -Milliseconds 2500
    $healthAfterRediscover = Test-DaemonHealth
    Assert-True ($null -ne $healthAfterRediscover -and [int]$healthAfterRediscover.pid -eq $pid1) 'rediscovery replaced or duplicated a healthy daemon instance'
    Log-Line 'PASS C5 healthy daemon reused on rediscover (same PID, no second instance)'

    $stopCode = Start-IsolatedDaemonCli @('daemon', 'stop')
    Assert-True ($stopCode -eq 0) "fixture daemon stop exit code $stopCode"
    Wait-Cond { $null -eq (Test-DaemonHealth) } 'fixture daemon stopped' 15
    Invoke-Ui $win1 'ReviewDiscover'
    Start-Sleep -Milliseconds 4500
    Assert-True ($null -eq (Test-DaemonHealth)) 'ReviewDiscover unexpectedly started a stopped daemon'
    Assert-True (!$app1.HasExited) 'app exited after failed rediscovery'
    Log-Line 'PASS C5 rediscovery on stopped daemon never starts daemon (still down after 4.5s)'

    $win1 = Get-MainWindow $app1
    Invoke-Ui $win1 'TerminalTab'
    Start-Sleep -Milliseconds 300
    # Discover button reads 取消 while any discovery (incl. ReviewDiscover / auto-rediscover) is in
    # flight: clicking it then only cancels the in-flight probe. Click only in idle (刷新) state.
    $manualStarted = $false
    $manualDeadline = (Get-Date).AddSeconds(60)
    while ((Get-Date) -lt $manualDeadline -and !$manualStarted) {
        $wNow = Get-MainWindow $app1
        $discBtn = Find-Ctl $wNow 'Discover'
        if ($discBtn -and $discBtn.Current.Name -eq '刷新') {
            Invoke-Ui $wNow 'Discover'
            for ($k = 0; $k -lt 30 -and !$manualStarted; $k++) {
                if ($null -ne (Test-DaemonHealth)) { $manualStarted = $true; break }
                Start-Sleep -Milliseconds 200
            }
        } else {
            Start-Sleep -Milliseconds 200
        }
    }
    Assert-True $manualStarted 'manual Discover failed to restart daemon within 60s'
    $pid2 = [int](Test-DaemonHealth).pid
    Assert-True ($pid2 -ne $pid1) 'restarted daemon kept old PID'
    Start-Sleep -Seconds 2
    Assert-True ($app1.CloseMainWindow()) 'app1 CloseMainWindow returned false'
    Assert-True ($app1.WaitForExit(10000)) 'app1 idle window did not exit directly without confirmation'
    Assert-True ($app1.ExitCode -eq 0) "app1 idle exit code $($app1.ExitCode)"
    Assert-True ($null -ne (Test-DaemonHealth) -and [int](Test-DaemonHealth).pid -eq $pid2) 'closing client stopped shared daemon'
    Log-Line 'PASS C5 manual start after failed rediscovery + idle direct exit leaves shared daemon alive'

    # =========================================================================
    # Phase 2: C1/C2 combined exit confirmation + C3 daemon task continuity.
    # =========================================================================
    Log-Line '--- Phase 2: C1/C2 combined exit confirmation, cancel safety, daemon task continuation ---'
    $reqId = 'wa04-bg-' + [Guid]::NewGuid().ToString('N')
    $taskResp = Invoke-RestMethod "$daemonBase/tasks" -Method Post -NoProxy -TimeoutSec 15 -Headers $headers `
        -ContentType 'application/json' -Body (@{ host = 'wa04-a'; command = 'sleep 45'; source = 'native'; reason = 'WA04 lifecycle live'; request_id = $reqId } | ConvertTo-Json -Compress)
    $taskId = [string]$taskResp.task_id
    if ([string]::IsNullOrWhiteSpace($taskId)) { $taskId = [string]$taskResp.id }
    Assert-True ($taskId.Length -gt 0) "task start returned no task id: $($taskResp | ConvertTo-Json -Compress)"
    Log-Line "background daemon task started taskId=$taskId"

    $app2 = Start-NativeClient
    $win2 = Wait-Win $app2 'PreviewStatus' 25
    Ensure-HostSidebar $app2
    Wait-Cond {
        $w = Get-MainWindow $app2
        $list = Find-Ctl $w 'HostList'
        $lc = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)
        return ($list -and $list.FindAll([System.Windows.Automation.TreeScope]::Descendants, $lc).Count -ge 2 -and (Get-UiText $w 'Service') -like '*2 台主机*')
    } '2 hosts loaded on sidebar' 25
    $win2 = Get-MainWindow $app2
    Select-ListRowByName $win2 'HostList' 'wa04-a'
    Invoke-Ui (Get-MainWindow $app2) 'OpenHost'
    Wait-Cond { (Get-UiText (Get-MainWindow $app2) 'Bytes') -eq '已收到远端输出' } 'PTY output received on wa04-a' 25
    Log-Line 'real SSH PTY connected on wa04-a'

    $win2 = Get-MainWindow $app2
    Invoke-Ui $win2 'PlaybooksButton'
    $pbHit = Wait-Child $app2.Id 'PlaybookDescription' 20
    $pbWin = Set-PlaybookDraftStable $app2.Id 'wa04-draft-keep'

    $win2 = Get-MainWindow $app2
    Invoke-Ui $win2 'ApprovalsTab'
    $win2 = Wait-Win $app2 'GateReason' 10
    Set-UiText $win2 'GateReason' 'wa04-reason-keep'

    [void]$app2.CloseMainWindow()
    Start-Sleep -Milliseconds 250
    [void]$app2.CloseMainWindow()
    $win2 = Wait-Win $app2 'ExitSummaryText' 10
    $summaryCtl = Find-Ctl $win2 'ExitSummaryText'
    $summary1 = Get-UiText $win2 'ExitSummaryText'
    if ($summaryCtl -and $summaryCtl.Current.Name -like '*关闭*') { $summary1 = $summaryCtl.Current.Name }
    Log-Line ("exit summary text: " + ($summary1 -replace "`n", ' | '))
    Assert-True ($summary1 -like '*活跃 SSH 终端会话*') "summary missing active PTY: $summary1"
    Assert-True ($summary1 -like '*共享 daemon 将继续运行*') "summary missing daemon note: $summary1"
    Assert-True ($summary1 -like '*必然终止*') "summary missing explicit non-necessary-termination wording: $summary1"
    Assert-True ($summary1 -like '*Playbook*') "summary missing Playbook draft: $summary1"
    Assert-True ($summary1 -like '*daemon 已接收*') "summary missing daemon-managed background task section: $summary1"
    $allSummaries = $win2.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'ExitSummaryText'))
    Assert-True ($allSummaries.Count -eq 1) "multiple stacked exit dialogs found: $($allSummaries.Count)"
    Log-Line 'PASS unified exit summary types/impacts/daemon notes and non-stacked repeated close'

    Invoke-Ui $win2 'CloseButton'
    Start-Sleep -Milliseconds 800
    Assert-True (!$app2.HasExited) 'cancelled exit closed the app'
    Assert-True ((Get-UiText (Get-MainWindow $app2) 'Bytes') -eq '已收到远端输出') 'cancelled exit lost PTY output state'
    Assert-True ((Get-UiText (Get-MainWindow $app2) 'GateReason') -eq 'wa04-reason-keep') 'cancelled exit lost GateReason input text'
    $pbDesc = Find-InApp $app2.Id 'PlaybookDescription'
    Assert-True ($null -ne $pbDesc -and (Get-UiText $pbDesc.Window 'PlaybookDescription') -eq 'wa04-draft-keep') 'cancelled exit lost Playbook draft'
    Log-Line 'PASS cancel exit: zero loss (PTY, GateReason text, Playbook draft)'

    [void]$app2.CloseMainWindow()
    $win2 = Wait-Win $app2 'ExitSummaryText' 10
    Invoke-Ui $win2 'PrimaryButton'
    $pbPromptWin = $null
    for ($i = 0; $i -lt 50 -and !$pbPromptWin; $i++) {
        $hit = Find-InApp $app2.Id 'PlaybookDescription'
        if ($hit) {
            $btnCond = [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
            $named = @($hit.Window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $btnCond) |
                Where-Object { $_.Current.Name -eq '继续编辑' }) | Select-Object -First 1
            if ($named) { $pbPromptWin = $hit.Window }
        }
        if (!$pbPromptWin) { Start-Sleep -Milliseconds 150 }
    }
    Assert-True ($null -ne $pbPromptWin) 'Playbook draft confirmation did not appear after unified exit confirm'
    Invoke-NamedButton $pbPromptWin '继续编辑' 5
    Start-Sleep -Milliseconds 900
    Assert-True (!$app2.HasExited) 'choosing 继续编辑 in Playbook still closed main window'
    Assert-True ((Get-UiText (Get-MainWindow $app2) 'Bytes') -eq '已收到远端输出') 'aborted Playbook confirmation already released PTY'
    $pbDesc2 = Find-InApp $app2.Id 'PlaybookDescription'
    Assert-True ($null -ne $pbDesc2 -and (Get-UiText $pbDesc2.Window 'PlaybookDescription') -eq 'wa04-draft-keep') 'aborted Playbook confirmation lost draft'
    Log-Line 'PASS Playbook 继续编辑 aborts exit before releasing PTY or losing draft'

    $pbHit2 = Find-InApp $app2.Id 'PlaybookName'
    $pbWindowEl = $pbHit2.Window
    $pbWindowEl.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Invoke-NamedButton $pbWindowEl '放弃修改' 10
    Start-Sleep -Milliseconds 800

    [void]$app2.CloseMainWindow()
    $win2 = Wait-Win $app2 'ExitSummaryText' 10
    Invoke-Ui $win2 'PrimaryButton'
    Assert-True ($app2.WaitForExit(12000)) 'confirmed exit did not close main window within 12s'
    Assert-True ($app2.ExitCode -eq 0) "app2 exit code $($app2.ExitCode)"
    $hAfterExit = Test-DaemonHealth
    Assert-True ($null -ne $hAfterExit -and [int]$hAfterExit.pid -eq $pid2) 'shared daemon stopped after confirmed client exit'
    Log-Line 'PASS confirmed exit released PTY, exited cleanly (code 0) and left shared daemon alive'

    $finished = $false
    for ($i = 0; $i -lt 120 -and !$finished; $i++) {
        $row = Invoke-RestMethod "$daemonBase/tasks/$taskId" -NoProxy -TimeoutSec 5 -Headers $headers
        $finished = [bool]$row.finished
        if (!$finished) { Start-Sleep -Milliseconds 500 }
    }
    Assert-True $finished 'daemon background task did not continue/finish after client exit'
    $taskListObj = Invoke-RestMethod "$daemonBase/tasks" -NoProxy -TimeoutSec 5 -Headers $headers
    $rows = @($taskListObj.tasks)
    $sameReq = @($rows | Where-Object { $_.request_id -eq $reqId })
    Assert-True ($sameReq.Count -eq 1 -and [string]$sameReq[0].task_id -eq $taskId) "background task deduplication broken (matches=$($sameReq.Count))"
    Log-Line 'PASS daemon-managed background task finished once after client exit (no re-dispatch)'

    $app3 = Start-NativeClient
    $win3 = Wait-Win $app3 'PreviewStatus' 25
    Invoke-Ui $win3 'ActivityTab'
    Select-PivotTab (Get-MainWindow $app3) 'ReviewTabs' '任务'
    $win3 = Wait-Win $app3 'SharedTaskList' 15
    Wait-Cond {
        $w = Get-MainWindow $app3
        $list = Find-Ctl $w 'SharedTaskList'
        if (!$list) { return $false }
        $cond = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)
        return ($list.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond).Count -ge 1)
    } 'reopened client task list populated' 25
    $win3 = Get-MainWindow $app3
    $listNow = Find-Ctl $win3 'SharedTaskList'
    $itemC = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)
    $itemsNow = @($listNow.FindAll([System.Windows.Automation.TreeScope]::Descendants, $itemC))
    $selected = $false
    foreach ($it in $itemsNow) {
        if ($it.Current.Name -like '*sleep 45*') {
            $it.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
            $selected = $true
            break
        }
    }
    if (!$selected -and $itemsNow.Count -gt 0) {
        $itemsNow[0].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    }
    Start-Sleep -Milliseconds 600
    Wait-Cond { (Get-UiText (Get-MainWindow $app3) 'SharedTaskMeta') -like "*$taskId*" -or (Find-Ctl (Get-MainWindow $app3) 'SharedTaskMeta').Current.Name -like "*$taskId*" } 'reopened client task detail shows original task ID' 15
    Log-Line 'PASS reopened client queries original task ID in 任务 view'

    # =========================================================================
    # Phase 3: C3 ExecutionWindow real exec/singleton + C6 config import refresh.
    # =========================================================================
    Log-Line '--- Phase 3: C3 ExecutionWindow + C6 config import runtime refresh with draft intact ---'
    $win3 = Get-MainWindow $app3
    Invoke-Ui $win3 'TerminalTab'
    $win3 = Get-MainWindow $app3
    Invoke-Ui $win3 'ExecuteButton'
    $execHit = Wait-Child $app3.Id 'CommandInput' 20
    $execWin = $execHit.Window
    $execHwnd = $execWin.Current.NativeWindowHandle
    Select-ComboItem $execWin 'SingleTarget' 'wa04-a'
    Set-UiText $execWin 'CommandInput' 'echo WA04-C3-EXEC-OK'
    Start-Sleep -Seconds 1
    try {
        $singleEl = Find-Ctl $execWin 'SingleTarget'
        $selNames = @($singleEl.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection() | ForEach-Object { $_.Current.Name })
        $localToggle = (Find-Ctl $execWin 'LocalMode').GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState
        $modeSel = @((Find-Ctl $execWin 'ModeTabs').GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection() | ForEach-Object { $_.Current.Name }) -join ','
        $prevBtn = Find-Ctl $execWin 'PreviewRisk'
        $resEl = Find-Ctl $execWin 'ResultStatus'
        Log-Line ("exec state: selected=[$($selNames -join ',')] localMode=$localToggle modeTabs=[$modeSel] cmd=[$(Get-UiText $execWin 'CommandInput')] previewEnabled=$(if($prevBtn){$prevBtn.Current.IsEnabled}else{'?'}) result=[$(if($resEl){$resEl.Current.Name}else{'?'})]")
    } catch { Log-Line "exec diag note: $($_.Exception.Message)" }
    Invoke-Ui $execWin 'RunSingle' 20
    Wait-Cond { (Get-UiText $execWin 'OutputBox') -like '*WA04-C3-EXEC-OK*' } 'ExecutionWindow real SSH output' 30
    $cmdAfterRun = Get-UiText $execWin 'CommandInput'
    Log-Line 'PASS ExecutionWindow foreground single run over real SSH produced expected output'

    $win3 = Get-MainWindow $app3
    Invoke-Ui $win3 'ExecuteButton'
    Start-Sleep -Milliseconds 800
    $execHit2 = Find-InApp $app3.Id 'CommandInput'
    Assert-True ($null -ne $execHit2 -and $execHit2.Window.Current.NativeWindowHandle -eq $execHwnd) 'reopen replaced ExecutionWindow handle instead of reusing singleton'
    Assert-True ((Get-UiText $execHit2.Window 'CommandInput') -eq $cmdAfterRun) 'reopen overwrote ExecutionWindow command state'
    Log-Line 'PASS ExecutionWindow reopen keeps singleton and does not overwrite state'

    $execHit2.Window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Start-Sleep -Milliseconds 600

    # Open Playbooks again with a fresh unsaved draft to prove C6 import refresh keeps it.
    $win3 = Get-MainWindow $app3
    Invoke-Ui $win3 'PlaybooksButton'
    $pbC6 = Wait-Child $app3.Id 'PlaybookDescription' 20
    $pbSurviveWin = Set-PlaybookDraftStable $app3.Id 'wa04-c6-draft-must-survive'

    $win3 = Get-MainWindow $app3
    Invoke-Ui $win3 'ManagementTab'
    $win3 = Get-MainWindow $app3
    Invoke-Ui $win3 'OpenSettingsButton'
    Start-Sleep -Milliseconds 800
    $win3 = Get-MainWindow $app3
    if (!(Find-Ctl $win3 'ConfigImportPath')) {
        Select-ListCategory $win3 'SettingsCategories' '配置与同步'
    }
    $win3 = Wait-Win $app3 'ConfigImportPath' 10
    $exportPath = Join-Path $testRoot 'team-export.json'
    $importPath = Join-Path $testRoot 'team-import.json'
    Set-UiText $win3 'ConfigExportPath' $exportPath
    Invoke-Ui $win3 'ConfigExport'
    Wait-Cond { Test-Path -LiteralPath $exportPath } 'team config exported to file' 20
    $bundle = Get-Content -Raw -LiteralPath $exportPath | ConvertFrom-Json
    Assert-True (@($bundle.hosts).Count -ge 2) 'exported bundle missing seeded hosts'
    $clone = $bundle.hosts[0] | ConvertTo-Json -Depth 12 -Compress | ConvertFrom-Json
    $renamed = $false
    foreach ($p in @($clone.PSObject.Properties)) {
        if ([string]$p.Value -eq 'wa04-a') { $p.Value = 'wa04-imported'; $renamed = $true }
    }
    Assert-True $renamed "could not rename cloned exported host: $($clone | ConvertTo-Json -Compress)"
    $bundle.hosts = @($bundle.hosts) + $clone
    [IO.File]::WriteAllText($importPath, ($bundle | ConvertTo-Json -Depth 12), [Text.UTF8Encoding]::new($false))

    $win3 = Get-MainWindow $app3
    Set-UiText $win3 'ConfigImportPath' $importPath
    Invoke-Ui $win3 'ConfigImportPick'
    Wait-Cond { $c = Find-Ctl (Get-MainWindow $app3) 'ConfigImportApply'; return ($c -and $c.Current.IsEnabled) } 'ConfigImportApply enabled after preview' 25
    Invoke-Ui (Get-MainWindow $app3) 'ConfigImportApply'
    $win3 = Wait-Win $app3 'PrimaryButton' 10
    Invoke-Ui $win3 'PrimaryButton'
    Wait-Cond {
        $txt = Get-UiText (Get-MainWindow $app3) 'ConfigStatus'
        return ($txt -like 'daemon 响应：*')
    } 'config import completed with daemon read-back notice' 30
    $cfgStatusText = Get-UiText (Get-MainWindow $app3) 'ConfigStatus'
    Log-Line "import notice: $cfgStatusText"
    Assert-True ($cfgStatusText -notlike '*导入未完整成功*') "config import reported failure: $cfgStatusText"
    Invoke-Ui (Get-MainWindow $app3) 'SettingsClose'
    Ensure-HostSidebar $app3
    Wait-Cond { (Get-UiText (Get-MainWindow $app3) 'Service') -like '*3 台主机*' } 'main window host inventory refreshed to 3 hosts after import' 30
    $pbSurvive = Find-InApp $app3.Id 'PlaybookDescription'
    Assert-True ($null -ne $pbSurvive -and (Get-UiText $pbSurvive.Window 'PlaybookDescription') -eq 'wa04-c6-draft-must-survive') 'C6 config import overwrote Playbook draft'
    Log-Line 'PASS C6 import refreshed host inventory to 3 hosts without overwriting Playbook draft'

    # Clean close of app3 after explicitly discarding its own draft inside PlaybooksWindow.
    $pbDiscard = $pbSurvive.Window
    $pbDiscard.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Invoke-NamedButton $pbDiscard '放弃修改' 10
    Start-Sleep -Milliseconds 800
    [void]$app3.CloseMainWindow()
    Assert-True ($app3.WaitForExit(10000)) 'app3 did not close after discarding draft'
    Assert-True ($app3.ExitCode -eq 0) "app3 exit code $($app3.ExitCode)"
    Assert-True ($null -ne (Test-DaemonHealth)) 'shared daemon stopped after app3 exit'
    Log-Line 'ALL WA04 SPECIALIZED LIVE TESTS PASSED'
    $exitCode = 0
} catch {
    Log-Line ("FAILED: " + $_.Exception.Message)
    Log-Line ($_.ScriptStackTrace)
    $exitCode = 1
} finally {
    foreach ($p in $procs) { Stop-NativeClient $p "pid=$($p.Id)" }
    try {
        if ($daemonStartedByUs -or $null -ne (Test-DaemonHealth)) {
            $null = Start-IsolatedDaemonCli @('daemon', 'stop')
        }
    } catch { Log-Line "daemon stop cleanup note: $($_.Exception.Message)" }
    try { & docker.exe rm -f $container *> $null } catch { }
    $script:logWriter.Dispose()
    Write-Host "WA04_EXIT=$exitCode evidence=$outDir"
    exit $exitCode
}
