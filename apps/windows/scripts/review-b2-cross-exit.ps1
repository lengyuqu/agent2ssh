#requires -Version 7.3
<#
  Three-way cross-scenario exit verification (committed only on win-b2/integration):
    Scenario: two-host cross copy in flight (Agent A F29) + multiple SSH split panes across 2 hosts
    + command history search overlay open (Agent B F21) + unsaved Playbook draft (WA02)
    + running foreground ExecutionWindow task and daemon-managed background task.
    Phase A: cancel exit -> zero state loss (PTY, splits, overlay still open, draft, tasks, queue),
             search overlay focus preserved; then closing overlay restores terminal focus.
    Phase B: confirm exit -> unified summary -> Playbook own draft prompt -> abort via 继续编辑 once
             (still nothing released), then confirm again -> 放弃修改 -> main exits code 0 while
             shared daemon PID is unchanged and daemon background task finishes exactly once.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [string]$FixtureScriptsRoot = 'D:\vibercodeing\agent2ssh-b2-integration\apps\windows\scripts'
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (Test-Path 'D:\workbuddy\tools\docker-cli\docker\docker.exe') {
    $env:PATH = 'D:\workbuddy\tools\docker-cli\docker;' + $env:PATH
    if (!$env:DOCKER_HOST) { $env:DOCKER_HOST = 'tcp://127.0.0.1:23751' }
}
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class B2CrossWin {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr pid);
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint attach, uint attachTo, bool flag);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr SetFocus(IntPtr h);
}
'@
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()

$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
if (!$OutputDirectory) { $OutputDirectory = Join-Path $env:TEMP ("b2-cross-exit-" + [guid]::NewGuid().ToString('N').Substring(0, 8)) }
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
New-Item -ItemType Directory -Force -Path $outDir | Out-Null
$logWriter = [IO.StreamWriter]::new((Join-Path $outDir 'cross-exit.log'), $false, [Text.UTF8Encoding]::new($false))
function Log-Line([string]$line) { Write-Host $line; $logWriter.WriteLine($line); $logWriter.Flush() }
function Get-FreePort {
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $l.Start(); try { return [int]$l.LocalEndpoint.Port } finally { $l.Stop() }
}
function Assert-True($cond, [string]$what) { if (!$cond) { throw "ASSERT FAILED: $what" } }
function Find-Ctl($window, [string]$id) {
    if ($null -eq $window) { return $null }
    $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    try { return $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond) } catch { return $null }
}
function Get-AppWindows([int]$procId) {
    $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $procId)
    try { return @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $cond)) } catch { return @() }
}
function Get-MainWindow($app) {
    if ($app.HasExited) { throw "app exited early code=$($app.ExitCode)" }
    $app.Refresh()
    if ($app.MainWindowHandle -ne [IntPtr]::Zero) {
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        if ($null -ne (Find-Ctl $el 'TerminalTab') -and $null -ne (Find-Ctl $el 'ApprovalsTab')) { return $el }
    }
    foreach ($w in (Get-AppWindows $app.Id)) {
        if ($null -ne (Find-Ctl $w 'TerminalTab') -and $null -ne (Find-Ctl $w 'ApprovalsTab')) { return $w }
    }
    throw 'main window not found'
}
function Find-InApp([int]$procId, [string]$id) {
    foreach ($w in (Get-AppWindows $procId)) { $c = Find-Ctl $w $id; if ($c) { return @{ Window = $w; Control = $c } } }
    return $null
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
        Start-Sleep -Milliseconds 120; $ctl = $null
    }
    if (!$ctl) { throw "control not enabled/missing: $id" }
    $ctl.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 300
}
function Invoke-NamedButton($window, [string]$name, [int]$seconds = 12) {
    $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $seconds) {
        $btn = @($window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond) | Where-Object { $_.Current.Name -eq $name }) | Select-Object -First 1
        if ($btn) { $btn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); Start-Sleep -Milliseconds 350; return }
        Start-Sleep -Milliseconds 150
    }
    throw "button named '$name' not found"
}
function Set-UiText($window, [string]$id, [string]$value) {
    $deadline = (Get-Date).AddSeconds(12)
    while ((Get-Date) -lt $deadline) {
        try {
            $c = Find-Ctl $window $id
            if ($c) { $c.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($value); Start-Sleep -Milliseconds 200; return }
        } catch [System.Windows.Automation.ElementNotAvailableException] { }
        Start-Sleep -Milliseconds 120
    }
    throw "textbox missing: $id"
}
function Get-UiText($window, [string]$id) {
    $c = Find-Ctl $window $id
    if (!$c) { return '' }
    try { return [string]$c.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value } catch { }
    return [string]$c.Current.Name
}
function Wait-Cond([scriptblock]$cond, [string]$what, [int]$seconds = 20) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $seconds) {
        try { if (& $cond) { return } } catch { }
        Start-Sleep -Milliseconds 150
    }
    throw "timeout waiting for: $what"
}
function Select-ComboItem($window, [string]$id, [string]$label) {
    $combo = Find-Ctl $window $id
    Assert-True ($null -ne $combo) "combo missing: $id"
    $expand = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    Start-Sleep -Milliseconds 400
    $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)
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
function Find-FileEntry($list, [string]$entryName) {
    if (!$list) { return $null }
    foreach ($e in $list.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)) {
        if ($e.Current.Name -notlike "*$entryName*") { continue }
        $item = $e
        for ($i = 0; $item -and $i -lt 4; $i++) {
            $sel = $null
            if ($item.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$sel)) { return $item }
            $item = [System.Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($item)
        }
    }
    return $null
}
function Ensure-HostSidebar($app) {
    Invoke-Ui (Get-MainWindow $app) 'TerminalTab'
    $w = Get-MainWindow $app
    if ((Find-Ctl $w 'HostsTab').Current.HelpText -ne '主机侧栏已展开') { Invoke-Ui $w 'HostsTab' }
    Start-Sleep -Milliseconds 300
}
function Open-HostByName($app, [string]$alias) {
    Ensure-HostSidebar $app
    $w = Get-MainWindow $app
    $row = $null
    for ($i = 0; $i -lt 80 -and !$row; $i++) {
        $list = Find-Ctl $w 'HostList'
        if ($list) { $row = @($list.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -like "$alias*" }) | Select-Object -First 1 }
        if (!$row) { Start-Sleep -Milliseconds 150 }
    }
    Assert-True ($null -ne $row) "host row $alias missing"
    $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 250
    Invoke-Ui (Get-MainWindow $app) 'OpenHost'
    Wait-Cond { (Get-UiText (Get-MainWindow $app) 'Bytes') -eq '已收到远端输出' } "PTY output for $alias" 30
}
function Invoke-SplitRight($app) {
    $w = Get-MainWindow $app
    Invoke-Ui $w 'SplitTerminal'
    Start-Sleep -Milliseconds 350
    $miCond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::MenuItem)
    $idCond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'SplitRight')
    $and = [System.Windows.Automation.AndCondition]::new($miCond, $idCond)
    $item = $null
    for ($i = 0; $i -lt 30 -and !$item; $i++) {
        foreach ($top in (Get-AppWindows $app.Id)) { $found = $top.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $and); if ($found) { $item = $found; break } }
        if (!$item) { $item = [System.Windows.Automation.AutomationElement]::RootElement.FindFirst([System.Windows.Automation.TreeScope]::Children, $and) }
        if (!$item) { Start-Sleep -Milliseconds 120 }
    }
    if ($item) { $item.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
    else {
        # Fallback: keyboard accelerator Ctrl+Shift+D
        $main = Get-MainWindow $app
        [void][B2CrossWin]::SetForegroundWindow([IntPtr]$main.Current.NativeWindowHandle)
        Start-Sleep -Milliseconds 300
        [System.Windows.Forms.SendKeys]::SendWait('^+d')
    }
    Start-Sleep -Milliseconds 1200
}
function Force-MainForeground($app) {
    $main = Get-MainWindow $app
    $hw = [IntPtr]$main.Current.NativeWindowHandle
    $cur = [B2CrossWin]::GetCurrentThreadId()
    $fg = [B2CrossWin]::GetForegroundWindow()
    $fgTid = [B2CrossWin]::GetWindowThreadProcessId($fg, [IntPtr]::Zero)
    [void][B2CrossWin]::AttachThreadInput($cur, $fgTid, $true)
    try {
        [void][B2CrossWin]::BringWindowToTop($hw)
        [void][B2CrossWin]::SetForegroundWindow($hw)
        [void][B2CrossWin]::SetFocus($hw)
    } finally {
        [void][B2CrossWin]::AttachThreadInput($cur, $fgTid, $false)
    }
    Start-Sleep -Milliseconds 150
}
function Send-PtyLine($app, [string]$text) {
    Force-MainForeground $app
    (Find-Ctl (Get-MainWindow $app) 'Input').SetFocus()
    Wait-Cond {
        if ((Get-UiText (Get-MainWindow $app) 'FocusLabel') -eq '终端已聚焦') { return $true }
        Force-MainForeground $app
        try { (Find-Ctl (Get-MainWindow $app) 'Input').SetFocus() } catch {}
        Start-Sleep -Milliseconds 120
        return $false
    } "terminal focus for PTY input fg=$([B2CrossWin]::GetForegroundWindow()) focus=$(Get-UiText (Get-MainWindow $app) 'FocusLabel')" 12
    (Find-Ctl (Get-MainWindow $app) 'Input').GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($text)
    Start-Sleep -Milliseconds 150
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
    Start-Sleep -Milliseconds 800
}
function Find-ButtonByName($window, [string[]]$names) {
    $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
    foreach ($b in $window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
        foreach ($n in $names) { if ($b.Current.Name -eq $n) { return $b } }
    }
    return $null
}

$testRoot = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-B2X-').FullName
$cfg = Join-Path $testRoot 'cfg'
$layoutDir = Join-Path $testRoot 'layout'
$appData = Join-Path $testRoot 'appdata'
New-Item -ItemType Directory -Force -Path $cfg, $layoutDir, $appData | Out-Null
$runId = [guid]::NewGuid().ToString('N').Substring(0, 10)
$cA = "a2sb2x-$runId-a"
$cB = "a2sb2x-$runId-b"
$portA = Get-FreePort; $portB = Get-FreePort
do { $daemonPort = Get-FreePort } while ($daemonPort -in @($portA, $portB))
$daemonBase = "http://127.0.0.1:$daemonPort"
$procs = New-Object System.Collections.Generic.List[Diagnostics.Process]
$sshProcs = @()

function Start-IsolatedDaemonCli([string[]]$cliArgs) {
    $tag = [guid]::NewGuid().ToString('N').Substring(0, 8)
    $p = Start-Process -FilePath $cli -ArgumentList $cliArgs -WorkingDirectory (Split-Path $cli) `
        -RedirectStandardOutput (Join-Path $testRoot "cli-$tag.out") -RedirectStandardError (Join-Path $testRoot "cli-$tag.err") -PassThru -WindowStyle Hidden
    if (!$p.WaitForExit(25000)) { try { $p.Kill() } catch {}; throw "daemon CLI timeout: $($cliArgs -join ' ')" }
    return [int]$p.ExitCode
}
function Test-DaemonHealth {
    try { $h = Invoke-RestMethod "$daemonBase/health" -NoProxy -TimeoutSec 2; if ($h.ok) { return $h } } catch { }
    return $null
}
function Start-FixtureContainer([string]$name, [int]$port, [string]$letter) {
    $outF = Join-Path $testRoot "sshd-$letter.out"; $errF = Join-Path $testRoot "sshd-$letter.err"
    $p = Start-Process -FilePath 'docker.exe' -ArgumentList @('run','--rm','-i','--name',$name,'--publish',"127.0.0.1:${port}:${port}",'-e','A2S_FIXTURE_LISTEN=0.0.0.0','agent2ssh-windows-sshd:local',"$port",'/tmp/fixture-client','sftp',$letter) `
        -RedirectStandardOutput $outF -RedirectStandardError $errF -PassThru -WindowStyle Hidden
    $script:sshProcs += $p
    $user = $null
    for ($i = 0; $i -lt 300 -and !$user; $i++) {
        Start-Sleep -Milliseconds 200
        if (Test-Path $outF) { $first = Get-Content $outF -TotalCount 1 -ErrorAction SilentlyContinue; if ($first -match '^READY (.+)$') { $user = $Matches[1] } }
    }
    if (!$user) { throw "SSH fixture $name failed to start" }
    $keyOut = Join-Path $cfg ("client-" + $letter)
    & docker.exe cp "${name}:/tmp/fixture-client" $keyOut 2>&1 | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "docker cp client key failed for $letter"
    return @{ user = $user; port = $port; key = $keyOut }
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

$exitCode = 1
try {
    Log-Line "=== B2 three-way cross-scenario exit test starting $(Get-Date -Format o) ==="
    & docker.exe image inspect agent2ssh-windows-sshd:local *> $null
    if ($LASTEXITCODE -ne 0) { & docker.exe build -f "$FixtureScriptsRoot/fixture-sshd.Dockerfile" -t agent2ssh-windows-sshd:local $FixtureScriptsRoot | Out-Null }

    $fxA = Start-FixtureContainer $cA $portA 'a'
    $fxB = Start-FixtureContainer $cB $portB 'b'
    @{ schema_version = 1; hosts = @(
        @{ name = 'b2-one'; host = '127.0.0.1'; port = $fxA.port; user = $fxA.user; key_path = $fxA.key; tags = @('cross') },
        @{ name = 'b2-two'; host = '127.0.0.1'; port = $fxB.port; user = $fxB.user; key_path = $fxB.key; tags = @('cross') }
    ) } | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8 (Join-Path $cfg 'hosts.json')
    & docker.exe exec $cB bash -c 'mkdir -p /tmp/b2x-dst' | Out-Null
    & docker.exe exec $cA bash -c 'mkdir -p /tmp/b2x-src; for i in 0 1 2 3 4 5; do dd if=/dev/urandom of=/tmp/b2x-src/f$i.bin bs=1M count=64 status=none; done; ls -la /tmp/b2x-src' | Out-Null
    Log-Line 'seeded 6 x 64MB source files on b2-one and /tmp/b2x-dst on b2-two'

    $env:AGENT2SSH_CONFIG_DIR = $cfg
    $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$daemonPort"
    $env:HOME = $testRoot
    $env:USERPROFILE = $testRoot
    Assert-True ((Start-IsolatedDaemonCli @('daemon','start')) -eq 0) 'isolated daemon start failed'
    for ($i = 0; $i -lt 40 -and !(Test-DaemonHealth); $i++) { Start-Sleep -Milliseconds 250 }
    $daemonPid = [int](Test-DaemonHealth).pid
    $token = (Get-Content (Join-Path $cfg 'daemon.token') -Raw).Trim()
    $headers = @{ Authorization = "Bearer $token" }
    Log-Line "isolated daemon healthy pid=$daemonPid"

    $app = Start-NativeClient
    $main = $null
    for ($i = 0; $i -lt 100 -and !$main; $i++) { Start-Sleep -Milliseconds 200; try { $m = Get-MainWindow $app; if ((Get-UiText $m 'PreviewStatus') -like '*回读成功*') { $main = $m } } catch {} }
    Assert-True ($null -ne $main) 'WinUI main window did not become ready'

    # 1) Multiple SSH splits across two hosts (3 panes on b2-one, 1 pane on b2-two = 4 live PTYs).
    Open-HostByName $app 'b2-one'
    Invoke-SplitRight $app
    Invoke-SplitRight $app
    Open-HostByName $app 'b2-two'
    Open-HostByName $app 'b2-one'
    Send-PtyLine $app 'echo B2X-HIST-ALPHA'
    Send-PtyLine $app 'echo B2X-HIST-BETA'
    Start-Sleep -Seconds 1
    Log-Line 'opened 2 splits on b2-one + separate b2-two tab (expected 4 live PTYs); seeded PTY history'

    # 2) Daemon-managed background task (daemon-owned, survives client exit).
    $reqId = 'b2x-bg-' + [guid]::NewGuid().ToString('N')
    $taskResp = Invoke-RestMethod "$daemonBase/tasks" -Method Post -NoProxy -TimeoutSec 15 -Headers $headers -ContentType 'application/json' `
        -Body (@{ host = 'b2-one'; command = 'sleep 40'; source = 'native'; reason = 'B2 cross exit'; request_id = $reqId } | ConvertTo-Json -Compress)
    $taskId = [string]$taskResp.task_id
    if (!$taskId) { $taskId = [string]$taskResp.id }
    Assert-True ($taskId.Length -gt 0) "no background task id: $($taskResp | ConvertTo-Json -Compress)"
    Log-Line "background task started taskId=$taskId"

    # 3) Foreground single task in ExecutionWindow running sleep 35 on b2-two.
    Invoke-Ui (Get-MainWindow $app) 'ExecuteButton'
    $execHit = Wait-Child $app.Id 'RunSingle' 15
    Select-ComboItem $execHit.Window 'SingleTarget' 'b2-two'
    Set-UiText $execHit.Window 'CommandInput' 'sleep 35'
    Invoke-Ui $execHit.Window 'RunSingle'
    Start-Sleep -Seconds 2
    Log-Line 'foreground ExecutionWindow task (sleep 35 on b2-two) started'

    # 4) Unsaved Playbook draft in open PlaybooksWindow.
    Invoke-Ui (Get-MainWindow $app) 'PlaybooksButton'
    Start-Sleep -Seconds 2
    $pbDraftHit = $null
    for ($i = 0; $i -lt 30 -and !$pbDraftHit; $i++) { $pbDraftHit = Find-InApp $app.Id 'PlaybookDescription'; if (!$pbDraftHit) { Start-Sleep -Milliseconds 200 } }
    Set-UiText $pbDraftHit.Window 'PlaybookDescription' 'b2x-draft-must-survive-cancel'
    Start-Sleep -Milliseconds 600
    Assert-True ((Get-UiText (Find-InApp $app.Id 'PlaybookDescription').Window 'PlaybookDescription') -eq 'b2x-draft-must-survive-cancel') 'initial Playbook draft not set'
    Log-Line 'unsaved Playbook draft set in open PlaybooksWindow'

    # 5) Cross-host copy in flight from b2-one to b2-two (A F29) -> A queue ExitItems populated.
    $main = Get-MainWindow $app
    # Make main window active pane on b2-one and open file panel (UIA works without focus; bring main forward for menu).
    Invoke-Ui $main 'TerminalTab'
    if (!$main -or !(Find-Ctl $main 'FileRemotePath') -or (Find-Ctl $main 'FileRemotePath').Current.IsOffscreen) {
        Invoke-Ui (Get-MainWindow $app) 'FilesToggle'
    }
    Wait-Cond { $p = Find-Ctl (Get-MainWindow $app) 'FileRemotePath'; $p -and !$p.Current.IsOffscreen -and $p.Current.IsEnabled } 'file panel visible' 20
    Set-UiText (Get-MainWindow $app) 'FileRemotePath' '/tmp/b2x-src'
    Invoke-Ui (Get-MainWindow $app) 'FileRemoteGo'
    Wait-Cond { $p = Find-Ctl (Get-MainWindow $app) 'FileRemotePath'; $p -and $p.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -eq '/tmp/b2x-src' } 'remote dir /tmp/b2x-src loaded' 25
    for ($f = 0; $f -lt 6; $f++) {
        Wait-Cond { $null -ne (Find-FileEntry (Find-Ctl (Get-MainWindow $app) 'FileRemoteList') ("f$f.bin")) } "file row f$f.bin present" 20
        $row = Find-FileEntry (Find-Ctl (Get-MainWindow $app) 'FileRemoteList') ("f$f.bin")
        $sel = $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        if ($f -eq 0) { $sel.Select() } else { $sel.AddToSelection() }
    }
    Wait-Cond { (Find-Ctl (Get-MainWindow $app) 'FileCrossHostCopy').Current.IsEnabled } 'FileCrossHostCopy enabled' 15
    Invoke-Ui (Get-MainWindow $app) 'FileCrossHostCopy'
    Wait-Cond { $null -ne (Find-Ctl (Get-MainWindow $app) 'CrossHostHost') } 'cross-host chooser open' 15
    Select-ComboItem (Get-MainWindow $app) 'CrossHostHost' 'b2-two'
    Set-UiText (Get-MainWindow $app) 'CrossHostPath' '/tmp/b2x-dst'
    Invoke-Ui (Get-MainWindow $app) 'CrossHostGo'
    Wait-Cond { $s = Get-UiText (Get-MainWindow $app) 'CrossHostStatus'; $s -like '*/tmp/b2x-dst*项*' } 'cross-host dest loaded' 25
    Invoke-NamedButton (Get-MainWindow $app) '预览' 10
    Wait-Cond { (Get-UiText (Get-MainWindow $app) 'ManagedBatchSummary') -like '*跨主机复制*' } 'cross-host preview ready' 20
    $startBtn = Find-ButtonByName (Get-MainWindow $app) @('开始批次', '确认覆盖并开始')
    Assert-True ($null -ne $startBtn) 'cross-host start button missing after preview'
    $startBtn.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 700
    Log-Line 'cross-host copy batch started from b2-one -> b2-two'

    # 6) Open command history search overlay on main window (Agent B F21).
    # In History mode CommandPanelSearch toolbar is intentionally Collapsed; panel visibility is
    # asserted via CommandPanelClose and CommandPanelTitle (same convention as B's test-commands.ps1).
    function Test-HistoryOverlayOpen {
        $m = Get-MainWindow $app
        $close = Find-Ctl $m 'CommandPanelClose'
        $title = Get-UiText $m 'CommandPanelTitle'
        return ($null -ne $close -and !$close.Current.IsOffscreen -and $title -eq '当前会话历史搜索')
    }
    $main = Get-MainWindow $app
    Invoke-Ui $main 'HistorySearchButton'
    try {
        Wait-Cond { Test-HistoryOverlayOpen } 'history search overlay visible' 8
    } catch {
        $tabs = Find-Ctl (Get-MainWindow $app) 'SshTabs'
        if ($tabs) { $ti = @($tabs.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) | Select-Object -First 1; if ($ti) { try { $ti.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select() } catch {} } }
        Send-PtyLine $app 'echo B2X-HIST-RETRY'
        Start-Sleep -Seconds 1
        Invoke-Ui (Get-MainWindow $app) 'HistorySearchButton'
        Wait-Cond { Test-HistoryOverlayOpen } 'history search overlay visible after retry' 10
    }
    Log-Line 'history search overlay open (CommandPanelClose visible, title=当前会话历史搜索)'

    function Get-ExitSummaryText {
        $c = Find-Ctl (Get-MainWindow $app) 'ExitSummaryText'
        if (!$c) { return '' }
        if (![string]::IsNullOrWhiteSpace($c.Current.HelpText)) { return [string]$c.Current.HelpText }
        if (![string]::IsNullOrWhiteSpace($c.Current.Name)) { return [string]$c.Current.Name }
        return (Get-UiText (Get-MainWindow $app) 'ExitSummaryText')
    }
    # ---- CANCEL EXIT ----
    Force-MainForeground $app
    [void](Get-MainWindow $app).GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Wait-Cond { (Get-ExitSummaryText).Length -gt 20 } 'unified exit summary populated on cancel attempt' 15
    $summary1 = Get-ExitSummaryText
    Log-Line "CROSS EXIT SUMMARY (initial):`n$summary1"
    Assert-True ($summary1 -like '*活跃 SSH 终端会话*') 'summary missing active PTY'
    Assert-True ($summary1 -match '活跃 SSH 终端会话 × ([1-9]\d*)' -and [int]$Matches[1] -ge 3) "summary PTY count < 3 (expected splits): $summary1"
    Assert-True ($summary1 -like '*Playbook 未保存草稿*') 'summary missing Playbook draft'
    Assert-True ($summary1 -like '*并行托管传输*') 'summary missing Agent A managed parallel transfer items from real queue'
    # FormatSummary groups per impact section: local queue section (Queued) and daemon-managed
    # section (Accepted) each render their own 并行托管传输 line. Sum across sections must not
    # exceed the 6 selected files — proving WA04's sharedTransfers cache did not duplicate A's rows.
    $transferLines = [regex]::Matches($summary1, '· 并行托管传输 × (\d+)')
    Assert-True ($transferLines.Count -ge 1) 'parallel transfer line missing'
    $reportedTransfers = 0
    foreach ($tl in $transferLines) { $reportedTransfers += [int]$tl.Groups[1].Value }
    Log-Line "summary parallel transfer total across local+daemon sections = $reportedTransfers (selected 6 files)"
    Assert-True ($reportedTransfers -le 6) "parallel transfer total $reportedTransfers > 6 (double-counting across bridge and sharedTransfers?)"
    Assert-True ($summary1 -like '*共享 daemon 将继续运行*' -and $summary1 -like '*必然终止*') 'summary missing daemon/no-remote-termination note'

    Invoke-Ui (Get-MainWindow $app) 'CloseButton'
    Start-Sleep -Milliseconds 900
    Assert-True (!$app.HasExited) 'app exited after cancelling exit'
    $main = Get-MainWindow $app
    Assert-True ((Get-UiText $main 'Bytes') -eq '已收到远端输出') 'PTY lost after cancelling exit'
    Assert-True (Test-HistoryOverlayOpen) 'history search overlay closed on cancel exit'
    Wait-Cond { (Get-UiText (Get-MainWindow $app) 'FocusLabel') -eq '终端已聚焦' } "terminal focus not restored after cancel with overlay open (actual=$(Get-UiText (Get-MainWindow $app) 'FocusLabel'))" 12
    $pbNow = Find-InApp $app.Id 'PlaybookDescription'
    Assert-True ($null -ne $pbNow -and (Get-UiText $pbNow.Window 'PlaybookDescription') -eq 'b2x-draft-must-survive-cancel') 'Playbook draft lost after cancel exit'
    Assert-True ([int](Test-DaemonHealth).pid -eq $daemonPid) 'daemon changed after cancel exit'
    Log-Line 'PASS cross cancel exit: summary covers PTY splits/queue/draft/daemon note, zero state loss, search overlay kept and terminal focus restored'

    # Agent B: closing history overlay via its own close control restores terminal focus.
    Invoke-Ui (Get-MainWindow $app) 'CommandPanelClose'
    Wait-Cond { !(Test-HistoryOverlayOpen) } 'overlay closed via CommandPanelClose' 10
    Wait-Cond { (Get-UiText (Get-MainWindow $app) 'FocusLabel') -eq '终端已聚焦' } "terminal focus restored after overlay close (actual=$(Get-UiText (Get-MainWindow $app) 'FocusLabel'))" 12
    Log-Line 'PASS closing history overlay via CommandPanelClose restores terminal focus (FocusLabel=终端已聚焦)'

    # Also verify cancel with overlay CLOSED restores original terminal focus.
    Force-MainForeground $app
    [void](Get-MainWindow $app).GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Wait-Cond { $null -ne (Find-Ctl (Get-MainWindow $app) 'ExitSummaryText') } 'second exit summary' 15
    Invoke-Ui (Get-MainWindow $app) 'CloseButton'
    Wait-Cond { (Get-UiText (Get-MainWindow $app) 'FocusLabel') -eq '终端已聚焦' } "terminal focus after cancel with overlay closed (actual=$(Get-UiText (Get-MainWindow $app) 'FocusLabel'))" 12
    Log-Line 'PASS cancel exit with no overlay restores original terminal focus'

    # ---- CONFIRM EXIT (with one Playbook 继续编辑 abort in between) ----
    Force-MainForeground $app
    [void](Get-MainWindow $app).GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Wait-Cond { $null -ne (Find-Ctl (Get-MainWindow $app) 'ExitSummaryText') } 'third exit summary' 15
    Invoke-Ui (Get-MainWindow $app) 'PrimaryButton'
    $pbPromptWin = $null
    for ($i = 0; $i -lt 50 -and !$pbPromptWin; $i++) {
        $hit = Find-InApp $app.Id 'PlaybookDescription'
        if ($hit) {
            $btnCond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
            if (@($hit.Window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $btnCond) | Where-Object { $_.Current.Name -eq '放弃修改' }).Count -gt 0) { $pbPromptWin = $hit.Window }
        }
        if (!$pbPromptWin) { Start-Sleep -Milliseconds 150 }
    }
    Assert-True ($null -ne $pbPromptWin) 'Playbook draft prompt missing after unified confirm'
    Invoke-NamedButton $pbPromptWin '继续编辑' 5
    Start-Sleep -Milliseconds 900
    Assert-True (!$app.HasExited) 'app exited after Playbook 继续编辑'
    Assert-True ((Get-UiText (Get-MainWindow $app) 'Bytes') -eq '已收到远端输出') 'PTY released after Playbook 继续编辑'
    Assert-True ((Get-UiText (Find-InApp $app.Id 'PlaybookDescription').Window 'PlaybookDescription') -eq 'b2x-draft-must-survive-cancel') 'draft lost after Playbook 继续编辑'
    Log-Line 'PASS confirm -> Playbook 继续编辑 aborts exit cleanly, PTY and draft retained'

    Force-MainForeground $app
    [void](Get-MainWindow $app).GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Wait-Cond { $null -ne (Find-Ctl (Get-MainWindow $app) 'ExitSummaryText') } 'fourth exit summary' 15
    Invoke-Ui (Get-MainWindow $app) 'PrimaryButton'
    $pbPromptWin2 = $null
    for ($i = 0; $i -lt 50 -and !$pbPromptWin2; $i++) {
        $hit = Find-InApp $app.Id 'PlaybookDescription'
        if ($hit) {
            $btnCond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
            if (@($hit.Window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $btnCond) | Where-Object { $_.Current.Name -eq '放弃修改' }).Count -gt 0) { $pbPromptWin2 = $hit.Window }
        }
        if (!$pbPromptWin2) { Start-Sleep -Milliseconds 150 }
    }
    Assert-True ($null -ne $pbPromptWin2) 'second Playbook draft prompt missing'
    Invoke-NamedButton $pbPromptWin2 '放弃修改' 5
    Assert-True ($app.WaitForExit(20000)) 'main app did not exit after confirmed cross exit'
    Assert-True ($app.ExitCode -eq 0) "main app exited with non-zero code $($app.ExitCode)"
    $healthAfter = Test-DaemonHealth
    Assert-True ($null -ne $healthAfter -and [int]$healthAfter.pid -eq $daemonPid) 'shared daemon stopped or restarted on client exit'
    Log-Line "PASS confirmed cross exit: main exited code 0, shared daemon alive pid=$daemonPid, PTYs released"

    # Background daemon task continues and finishes once.
    $deadline = (Get-Date).AddSeconds(70)
    $done = $false
    while ((Get-Date) -lt $deadline -and !$done) {
        $t = Invoke-RestMethod "$daemonBase/tasks/$taskId" -NoProxy -TimeoutSec 5 -Headers $headers
        $done = [bool]$t.finished
        if (!$done) { Start-Sleep -Milliseconds 800 }
    }
    Assert-True $done 'background daemon task did not finish after client exit'
    $listResp = Invoke-RestMethod "$daemonBase/tasks" -NoProxy -TimeoutSec 10 -Headers $headers
    $allTasks = if ($listResp.tasks) { @($listResp.tasks) } else { @($listResp) }
    $sameReq = @($allTasks | Where-Object { $_.request_id -eq $reqId })
    Assert-True ($sameReq.Count -eq 1) "background task was dispatched more than once ($($sameReq.Count))"
    Log-Line "PASS daemon background task $taskId finished once after client exit (request_id count=1)"

    Log-Line 'ALL THREE-WAY CROSS-SCENARIO EXIT CHECKS PASSED'
    $exitCode = 0
} catch {
    Log-Line ("FAIL cross-exit: " + $_.Exception.Message)
    Log-Line $_.ScriptStackTrace
    $exitCode = 1
} finally {
    foreach ($p in $procs) {
        try { if (!$p.HasExited) { [void]$p.CloseMainWindow(); if (!$p.WaitForExit(3000)) { $p.Kill(); $p.WaitForExit(5000) } } } catch {}
    }
    try { if ($cfg -and (Test-Path (Join-Path $cfg 'daemon.pid'))) { $null = Start-IsolatedDaemonCli @('daemon','stop') } } catch {}
    foreach ($cn in @($cA, $cB)) { try { & docker.exe rm -f $cn 2>&1 | Out-Null } catch {} }
    foreach ($sp in $sshProcs) { try { if (!$sp.HasExited) { $sp.Kill() } } catch {} }
    try { $logWriter.Dispose() } catch {}
}
exit $exitCode
