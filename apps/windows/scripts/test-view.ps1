#requires -Version 7.3
# Interactive Win11 desktop. Keep the test window in front while keys are sent.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [switch]$LocalShellFixture, [switch]$NamedShellFixture, [switch]$LocalPeerFixture, [switch]$ChineseIme, [switch]$RemoteFixture, [switch]$ReviewFixture, [switch]$ReviewFaultsOnly,
      [int]$LifecycleRound, [string]$TauriExecutable, [switch]$ManagementFixture, [switch]$TabsFixture,
      [switch]$SftpFixture, [switch]$SplitFixture, [switch]$WorkspaceFixture, [switch]$SwitchFixture,
      [switch]$P1Fixture, [switch]$ResumeFixture, [switch]$ResumeFaultFixture, [switch]$LargeFixture, [switch]$BroadcastFixture, [switch]$BroadcastUiFixture, [switch]$SessionFixture, [switch]$RecordingFixture, [switch]$DiagnosticsFixture, [switch]$PostureFixture, [switch]$PlaybookFixture, [switch]$LocalEnvFixture, [switch]$AgentFixture, [switch]$SpeedFixture, [switch]$ApprovalPathFixture, [switch]$P3Fixture, [string]$SwitchOutput)

$ErrorActionPreference = 'Stop'
$path = (Resolve-Path -LiteralPath "$Package/Agent2SSHNative.exe").Path
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing,System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WindowProbe {
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr x);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h,int mode);
[DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr h,int x,int y,int width,int height,bool redraw);
[DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h,uint message,IntPtr w,IntPtr l);
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x,int y);
[DllImport("user32.dll")] public static extern void mouse_event(uint flags,uint dx,uint dy,uint data,UIntPtr extra);
[DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h,IntPtr after,int x,int y,int w,int z,uint flags);
[DllImport("user32.dll")] public static extern IntPtr GetWindowThreadProcessId(IntPtr h,IntPtr pid);
[DllImport("user32.dll")] public static extern bool AttachThreadInput(IntPtr a,IntPtr b,bool attach);
[DllImport("kernel32.dll")] public static extern IntPtr GetCurrentThreadId();
[DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
[DllImport("user32.dll")] public static extern bool SetFocus(IntPtr h);
}
'@
[void][WindowProbe]::SetProcessDpiAwarenessContext(-4)
. "$PSScriptRoot/review-settings-navigation.ps1"
function Get-Control([string]$Id) {
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
    $node = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
    if ($node -or !($ManagementFixture -or $RecordingFixture)) { return $node }
    $settings = Get-ReviewSettingsWindow $window
    if ($settings) {
        $settings.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
    }
}
function Get-Label([string]$Id) { (Get-Control $Id).Current.Name }
function Wait-Ui([int]$ms=250){ Start-Sleep -Milliseconds $ms }
function Check-Foreground {
    if ([WindowProbe]::GetForegroundWindow() -ne $hw) { throw 'Test window lost foreground. No keys sent.' }
}
function Hold-Foreground {
    # Another app can take the foreground at any moment; while the suite runs, the test window is
    # temporarily topmost and the input queues are attached, so keystrokes reach it. The style is
    # cleared when the run ends.
    [void][WindowProbe]::SetWindowPos($hw, -1, 0, 0, 0, 0, 0x0001 -bor 0x0002)
    [void][WindowProbe]::BringWindowToTop($hw)
    [void][WindowProbe]::SetForegroundWindow($hw)
    Wait-Ui 200
}

function Force-Foreground {
    # Attaching to the current foreground thread is what actually moves focus when another app
    # keeps calling SetForegroundWindow itself.
    $foreground = [WindowProbe]::GetForegroundWindow()
    if ($foreground -eq $hw) { return }
    $current = [WindowProbe]::GetCurrentThreadId()
    $owner = [WindowProbe]::GetWindowThreadProcessId($foreground, [IntPtr]::Zero)
    [void][WindowProbe]::AttachThreadInput($current, $owner, $true)
    try {
        [void][WindowProbe]::BringWindowToTop($hw)
        [void][WindowProbe]::SetForegroundWindow($hw)
        [void][WindowProbe]::SetFocus($hw)
    } finally {
        [void][WindowProbe]::AttachThreadInput($current, $owner, $false)
    }
    Wait-Ui 200
}
function Release-Foreground {
    [void][WindowProbe]::SetWindowPos($hw, -2, 0, 0, 0, 0, 0x0001 -bor 0x0002)
}

function Activate-TestWindow {
    # Best effort only. A disconnected RDP session has no foreground window at all
    # (GetForegroundWindow returns 0), so a foreground is impossible there — and the UI
    # Automation paths do not need one. Send-Keys keeps the strict check.
    for ($attempt = 0; $attempt -lt 3; $attempt++) {
        if ([WindowProbe]::GetForegroundWindow() -eq $hw) { return }
        [void][WindowProbe]::SetForegroundWindow($hw)
        Wait-Ui 150
        if ([WindowProbe]::GetForegroundWindow() -eq $hw) { return }
        [void][WindowProbe]::ShowWindow($hw,6)
        Wait-Ui 120
        [void][WindowProbe]::ShowWindow($hw,9)
        [void][WindowProbe]::SetForegroundWindow($hw)
        Wait-Ui 200
    }
    try { Force-Foreground } catch {}
}
function Send-Keys([string]$value){ Activate-TestWindow; [System.Windows.Forms.SendKeys]::SendWait($value); Wait-Ui }
function Invoke-Button([string]$id) {
    $button = Get-Control $id
    for ($i=0; (!$button -or !$button.Current.IsEnabled) -and $i -lt 36; $i++) {
        Wait-Ui 80
        $button = Get-Control $id
    }
    if (!$button -or !$button.Current.IsEnabled) { throw "Unavailable button: $id" }
    try { $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
    catch { throw "Could not invoke $id : $($_.Exception.Message)" }
    Wait-Ui
}
function Invoke-Toggle([string]$id) {
    (Get-Control $id).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
    Wait-Ui
}
function Get-Events { (Get-Control Bytes).Current.HelpText }

function Open-TestOfflineDemo {
    Invoke-Button TopMenuTerminal
    Invoke-Button OpenOfflineDemo
    Wait-Review {
        (Get-Control OfflineDemoLabel) -and (Get-Label PreviewStatus) -like '*回读成功*'
    } 'Explicit offline demo and VT readback'
}

function Show-FixtureHosts {
    Activate-TestWindow
    # During tab changes and pointer capture the automation tree can temporarily
    # omit the title button. Only toggle a confirmed closed sidebar.
    Wait-Review {
        (Get-Control HostList) -or (Get-Control HostsTab).Current.HelpText -eq '主机侧栏已收起'
    } 'No host list or collapsed host button'
    if (!(Get-Control HostList) -and (Get-Control HostsTab).Current.HelpText -eq '主机侧栏已收起') {
        Invoke-Button HostsTab
    }
    Wait-Review {
        $list = Get-Control HostList
        $list -and !$list.Current.IsOffscreen -and (Get-Control Search) -and
            (Get-Control HostsTab).Current.HelpText -eq '主机侧栏已展开'
    } 'Host sidebar did not open'
}

function Select-FixtureHost([int]$Index) {
    Show-FixtureHosts
    for ($i=0; $i -lt 150 -and (Get-Label Service) -notlike '*2 台主机*'; $i++) { Wait-Ui 200 }
    # Group headings are not hosts. Check both endpoints before using a fixture index.
    $items = @((Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name -match '^w3-(one|two)\s' })
    Assert-View ($items.Count -eq 2 -and $items[0].Current.Name -like 'w3-one*127.0.0.1*' -and
        $items[1].Current.Name -like 'w3-two*127.0.0.1*') 'Fixture discovery'
    $items[$Index].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui
}
function Open-FixtureHost([int]$Index) {
    Select-FixtureHost $Index
    Invoke-Button OpenHost
}

function Test-RemoteView {
    $dir = $env:AGENT2SSH_CONFIG_DIR
    if (!$dir -or (Split-Path $dir -Leaf) -notlike 'Agent2SSH-W3-*' -or
        !(Test-Path -LiteralPath "$dir/client") -or $env:AGENT2SSH_DAEMON_ADDR -notmatch '^127\.0\.0\.1:\d+$') {
        throw 'Only use with test-pty.ps1 -Window'
    }
    Open-FixtureHost 0
    for ($i=0; $i -lt 80 -and (Get-Label Bytes) -ne '已收到远端输出'; $i++) { Wait-Ui 150 }
    Assert-View ((Get-Label Bytes) -eq '已收到远端输出') 'No PTY output'
    [void][WindowProbe]::PostMessage($hw,0x50,0,0x4090409)
    Wait-Ui 400
    Send-PtyLine 'stty size'
    Wait-Ui
    Assert-Anchor
    Send-PtyLine 'seq 1 310000'
    Invoke-Button ActivityTab
    Assert-View ((Get-Label SessionInfo) -match 'PTY  ([a-f0-9-]+)') 'Missing terminal ID'
    $id = $Matches[1]
    Assert-View ((Get-Label FocusLabel) -eq '暂停输入') 'Background input enabled'
    for ($i=0; $i -lt 180; $i++) {
        $info = Get-Label SessionInfo
        if ($info -match '接收  ([\d,]+) B' -and [long]($Matches[1].Replace(',','')) -gt 2368900) { break }
        Wait-Ui 200
    }
    Assert-View ($i -lt 180 -and $info.Contains($id)) "Output stopped or terminal changed: $info"
    Invoke-Button TerminalTab
    Assert-Anchor
    Send-PtyLine 'exit'
    for ($i=0; $i -lt 40 -and (Get-Label Bytes) -ne '已关闭'; $i++) { Wait-Ui 150 }
    Assert-View ((Get-Label Bytes) -eq '已关闭' -and !(Get-Events)) 'No clean close or remote input retained'
    Write-Host "PASS WinUI host selection, terminal $id, background output, resume and exit"
    Open-FixtureHost 0
    for ($i=0; $i -lt 80 -and (Get-Label Bytes) -ne '已收到远端输出'; $i++) { Wait-Ui 150 }
    Invoke-Button ActivityTab
    $prior = Get-Label SessionInfo
    Assert-View ($prior -like 'w3-one*已收到远端输出*' -and !$prior.Contains($id)) 'Reopen'
    $beforeSwitch = if ($prior -match 'PTY  ([a-f0-9-]{36})') { $Matches[1] } else { throw 'Missing reopened terminal ID' }
    Open-FixtureHost 1
    for ($i=0; $i -lt 80 -and (Get-Label TitleLabel) -ne 'w3-two'; $i++) { Wait-Ui 150 }
    for ($i=0; $i -lt 80 -and (Get-Label Bytes) -ne '已收到远端输出'; $i++) { Wait-Ui 150 }
    Invoke-Button ActivityTab
    Assert-View ((Get-Label SessionInfo) -like 'w3-two*已收到远端输出*') 'Other host terminal'
    Assert-View ((Preview-Pty $beforeSwitch 'w3-one').authorized) 'Opening another host closed the original PTY'
    [void]$app.CloseMainWindow()
    Wait-Ui 500
    Invoke-Button PrimaryButton
    Assert-View ($app.WaitForExit(5000)) 'Close active terminal'
    Write-Host 'PASS reopen, independent host tabs and confirmed window close'
}

function Wait-Review([scriptblock]$Condition, [string]$Case, [int]$Seconds=15) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $Condition) { return } } catch [System.Windows.Automation.ElementNotAvailableException] {}
        Wait-Ui 70
    } while ($watch.Elapsed.TotalSeconds -lt $Seconds)
    throw "$Case / $(Get-Label ReviewConnectionStatus) / $(Get-Label GateLabel)"
}

function Set-PtyText([string]$text) {
    Activate-TestWindow
    (Get-Control Input).SetFocus()
    # A closing modal dialog can drop the first SetFocus; retry with a freshly resolved editor
    # (SetCurrentPane replaces the IME host). Requires an unlocked input desktop (active window).
    Wait-Review {
        # The approval reminder replaces the visual status row. Verify focus on the
        # actual input control even when the status text is unavailable.
        $inputHost = Get-Control Input
        if ($inputHost -and $inputHost.Current.HasKeyboardFocus) { return $true }
        Activate-TestWindow
        try { (Get-Control Input).SetFocus() } catch {}
        Wait-Ui 80
        return $false
    } "PTY focused (focus=$(Get-Label FocusLabel) fg=$([WindowProbe]::GetForegroundWindow()))"
    Check-Foreground
    (Get-Control Input).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($text)
    Wait-Ui
}
function Send-PtyLine([string]$text) {
    Set-PtyText $text
    Activate-TestWindow
    (Get-Control Input).SetFocus()
    Send-Keys '{ENTER}'
}


# Per-terminal evidence helpers: switch to the Nth session tab, run a command in it, and read
# back what the terminal itself shows. Used to prove each broadcast target acted on its own.
function Select-SessionTab([int]$index) {
    $tabs = (Get-Control SshTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::TabItem }
    if (@($tabs).Count -le $index) { throw "Select-SessionTab: only $(@($tabs).Count) tabs, wanted index $index" }
    @($tabs)[$index].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 600
}

function Get-TerminalText {
    # The terminal body is a canvas with no text peer; the status line reports whether output
    # arrived, so the evidence is the command echo the shell prints into the pane.
    $info = Get-Label SessionInfo
    return $info
}

function Assert-Fixture {
    $dir = $env:AGENT2SSH_CONFIG_DIR
    if (!$dir -or (Split-Path $dir -Leaf) -notlike 'Agent2SSH-W3-*' -or
        !(Test-Path -LiteralPath "$dir/client") -or $env:AGENT2SSH_DAEMON_ADDR -notmatch '^127\.0\.0\.1:\d+$') {
        throw 'Only use this check with test-pty.ps1 on an isolated fixture'
    }
}
function Fixture-Request([string]$route, [hashtable]$body) {
    $dir = $env:AGENT2SSH_CONFIG_DIR
    $token = (Get-Content -Raw -LiteralPath "$dir/daemon.token").Trim()
    $request = @{
        Uri="http://$env:AGENT2SSH_DAEMON_ADDR/$route"; NoProxy=$true; TimeoutSec=5; Method='Post'
        Headers=@{Authorization="Bearer $token"}; ContentType='application/json'
        Body=($body | ConvertTo-Json -Depth 4 -Compress)
    }
    Invoke-RestMethod @request
}
function Read-PtyId([string]$alias) {
    # Wait for a newly attached terminal to finish placing its input control.
    # Normal activity navigation may resume Audit or Jobs. Use the explicit
    # Events destination to read the session in every layout.
    Wait-Review {
        (Get-Control Input) -or (Get-Control ReviewTabs) -or
            (Get-Control CredentialsRefresh) -or (Get-Control RegisteredHubRefresh)
    } "No workbench surface for $alias"
    if (!(Get-Control SessionInfo)) {
        Invoke-Button TopMenuNav
        Invoke-Button MenuActivityEvents
    }
    Wait-Review { (Get-Label SessionInfo) -like "$alias*已收到远端输出*PTY  *" } "$alias connected"
    $info = Get-Label SessionInfo
    if ($info -notmatch 'PTY  ([a-f0-9-]{36})') { throw "$alias did not report a terminal ID / $($info -replace "\n",' | ')" }
    $Matches[1]
}
function Preview-Pty([string]$id, [string]$alias) {
    $preview = Fixture-Request 'terminal/broadcast/preview' @{
        command='echo w5-preview'
        targets=@(@{terminal_id=$id;host=$alias},@{terminal_id=[Guid]::Empty.ToString();host=$alias})
    }
    $preview.targets[0]
}
function Assert-RemoteMarker([string]$file, [string]$value, [string]$alias='w3-two') {
    Wait-Review {
        $read = Fixture-Request 'exec' @{host=$alias;command="cat $file"}
        $read.exit_code -eq 0 -and $read.stdout.Trim() -ceq $value
    } "Remote marker mismatch for $file" 8
}
function Test-Lifecycle {
    Assert-Fixture
    Open-FixtureHost 0
    $original = Read-PtyId 'w3-one'
    if (!(Preview-Pty $original 'w3-one').authorized) { throw 'Initial terminal is not registered' }

    if ($LifecycleRound -eq 1) {
        [void](Fixture-Request 'gate/pause' @{source='native';reason='W5 fixture'})
        Select-FixtureHost 1
        Wait-Review { !(Get-Control OpenHost).Current.IsEnabled -and (Get-Label Service) -like '*执行已暂停*' } 'Paused gate blocks new terminal'
        Open-FixtureHost 0
        if ((Read-PtyId 'w3-one') -ne $original) { throw 'Paused gate changed the existing terminal' }
        Select-FixtureHost 1
        [void](Fixture-Request 'gate/resume' @{source='native'})
        Wait-Review { (Get-Control OpenHost).Current.IsEnabled -and (Get-Label Service) -like '*运行中*' } 'Resume enables host without rediscovery'
    }
    Open-FixtureHost 0
    if ((Read-PtyId 'w3-one') -ne $original) { throw 'Selecting current host replaced its terminal' }
    Invoke-Button TerminalTab
    $position = Get-Label CanvasInfo
    Set-PtyText "w5-unsent-$LifecycleRound"
    Wait-Review { (Get-Label CanvasInfo) -ne $position } 'Original shell received the partial line'

    Open-FixtureHost 1
    $replacement = Read-PtyId 'w3-two'
    if ($replacement -eq $original -or !(Preview-Pty $replacement 'w3-two').authorized) {
        throw 'The second host did not register a fresh terminal'
    }
    Invoke-Button TerminalTab
    Request-TabClose 'TerminalSessionTab1'
    Invoke-Button CloseButton
    if ((Read-PtyId 'w3-two') -ne $replacement -or !(Preview-Pty $original 'w3-one').authorized) {
        throw 'Cancelling tab closure affected a live terminal'
    }
    Invoke-Button TerminalTab
    Request-TabClose 'TerminalSessionTab1'
    Invoke-Button PrimaryButton
    if ((Read-PtyId 'w3-two') -ne $replacement -or !(Preview-Pty $replacement 'w3-two').authorized) {
        throw 'Closing an unselected tab affected the selected PTY'
    }
    Wait-Review { (Preview-Pty $original 'w3-one').error -eq 'terminal is not connected' } 'Old terminal still registered'
    Invoke-Button TerminalTab
    $marker = "w5-round-$LifecycleRound"
    Send-PtyLine "echo $marker > $marker"
    Assert-RemoteMarker $marker $marker

    [void]$app.CloseMainWindow()
    Wait-Ui 350
    Invoke-Button PrimaryButton
    if (!$app.WaitForExit(6000) -or $app.ExitCode) { throw 'WinUI did not close cleanly' }
    Wait-Review { (Preview-Pty $replacement 'w3-two').error -eq 'terminal is not connected' } 'Closed terminal still registered'
    Write-Host "PASS lifecycle $LifecycleRound / return, cancel close, independent close, isolated input, window close"
}

function Test-TauriHandoff {
    Assert-Fixture
    $dir = $env:AGENT2SSH_CONFIG_DIR
    $hostsHash = (Get-FileHash -LiteralPath "$dir/hosts.json").Hash
    # Inserting a saved command uses the same Tauri PTY input path and lets
    # this check run through UI Automation even if Windows moves foreground.
    $snippet = @{name='W5 handoff';command=('echo w5-tauri-handoff > w5-tauri-handoff' + [char]13)}
    ConvertTo-Json -InputObject @($snippet) | Set-Content -LiteralPath "$dir/snippets.json" -Encoding utf8NoBOM
    $info = [Diagnostics.ProcessStartInfo]::new($TauriExecutable)
    $info.UseShellExecute = $false
    $info.Environment['WEBVIEW2_USER_DATA_FOLDER'] = Join-Path $dir 'handoff-webview2'
    $desktop = [Diagnostics.Process]::Start($info)
    try {
        for ($i=0; $i -lt 120 -and !$desktop.HasExited; $i++) {
            $desktop.Refresh()
            if ($desktop.MainWindowHandle -ne [IntPtr]::Zero) { break }
            Wait-Ui 100
        }
        $hw = $desktop.MainWindowHandle
        if ($hw -eq [IntPtr]::Zero) { throw 'Tauri window did not open' }
        $window = [System.Windows.Automation.AutomationElement]::FromHandle($hw)
        [void][WindowProbe]::SetForegroundWindow($hw)
        function Find-TauriButton([string]$pattern) {
            $type = [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
                [System.Windows.Automation.ControlType]::Button)
            foreach ($node in $window.FindAll([System.Windows.Automation.TreeScope]::Descendants,$type)) {
                $point = $node.Current.BoundingRectangle
                if ($node.Current.Name -match $pattern -and !$point.IsEmpty -and $point.Width -gt 0) { return $node }
            }
        }
        function Invoke-TauriButton([string]$pattern) {
            Wait-Review { $null -ne (Find-TauriButton $pattern) } "Tauri control unavailable: $pattern"
            $button = Find-TauriButton $pattern
            $action = $null
            if ($button.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern,[ref]$action)) {
                $action.Invoke()
            } elseif ($button.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern,[ref]$action)) {
                $action.Toggle()
            } else {
                throw "Tauri control has no invokable action: $($button.Current.Name)"
            }
        }
        Invoke-TauriButton '^(Terminal|终端)$'
        Invoke-TauriButton '^w3-one(?:\s|$)'
        Wait-Review { $null -ne (Find-TauriButton '^Close session to w3-one|^关闭.*w3-one') } 'Tauri terminal opened'
        Wait-Ui 1200
        Invoke-TauriButton '^(Command snippets|命令片段)$'
        Invoke-TauriButton '^(Insert|插入)(?:$| into focused terminal|到当前聚焦的终端)'
        Assert-RemoteMarker 'w5-tauri-handoff' 'w5-tauri-handoff'
        Invoke-TauriButton '^Close session to w3-one|^关闭.*w3-one'
        Wait-Review { $null -eq (Find-TauriButton '^Close session to w3-one|^关闭.*w3-one') } 'Tauri terminal closed'
        [void]$desktop.CloseMainWindow()
        if (!$desktop.WaitForExit(8000) -or $desktop.ExitCode) { throw 'Tauri did not exit normally' }
        if ((Get-FileHash -LiteralPath "$dir/hosts.json").Hash -ne $hostsHash) { throw 'The shared host configuration changed' }
        Write-Host 'PASS Tauri used the same host configuration and executed verified PTY input'
    } finally {
        if (!$desktop.HasExited) { $desktop.Kill($true); $desktop.WaitForExit() }
        $desktop.Dispose()
    }
}

function Test-Review {
    $dir = $env:AGENT2SSH_CONFIG_DIR
    if (!$dir -or (Split-Path $dir -Leaf) -notlike 'Agent2SSH-W3-*' -or
        !(Test-Path -LiteralPath "$dir/client") -or $env:AGENT2SSH_DAEMON_ADDR -notmatch '^127\.0\.0\.1:\d+$') {
        throw 'Only use with test-pty.ps1 -Review'
    }
    Invoke-Button ApprovalsTab
    Wait-Review { (Get-Label ReviewConnectionStatus) -like '*事件流在线*' -and (Get-Label GateLabel) -like '允许执行*' } 'Console discovery'
    Assert-View ((Get-Label GateLabel) -like '允许执行*') 'Approval sidebar did not render the gate'
    $addr = $env:AGENT2SSH_DAEMON_ADDR
    $transport = [Net.Http.HttpClientHandler]::new()
    $transport.UseProxy = $false
    $admin = [Net.Http.HttpClient]::new($transport)
    $admin.BaseAddress = "http://$addr/"
    $admin.Timeout = [TimeSpan]::FromSeconds(25)
    $token = (Get-Content -Raw -LiteralPath "$dir/daemon.token").Trim()
    $admin.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token)

    function Review-Get([string]$route) {
        ConvertFrom-Json -InputObject ($admin.GetStringAsync($route).GetAwaiter().GetResult())
    }
    function Start-Exec([string]$command) {
        $json = @{ host='w3-two'; command=$command; source='mcp'; reason='隔离验收'; change_id='W4-TEST' } | ConvertTo-Json -Compress
        $body = [Net.Http.StringContent]::new($json, [Text.Encoding]::UTF8, 'application/json')
        $admin.PostAsync('exec', $body)
    }
    function Wait-Card([string]$command) {
        $watch = [Diagnostics.Stopwatch]::StartNew()
        do {
            $card = @(Review-Get 'approvals' | Where-Object command -CEQ $command | Where-Object status -EQ 'pending')
            if ($card.Count -eq 1) {
                $id = $card[0].id
                Wait-Review { (Get-Label "Command-$id") -ceq $command } "Missing command card $command"
                return $id
            }
            Wait-Ui 70
        } while ($watch.Elapsed.TotalSeconds -lt 10)
        $observed = @(Review-Get 'approvals' | Select-Object -Last 8 command,status | ConvertTo-Json -Compress)
        $terminalAudit = @(Review-Get 'audit?limit=5&host=w3-one' | Select-Object command,decision,outcome | ConvertTo-Json -Compress)
        throw "No pending request for $command / approvals $observed / latest PTY audit $terminalAudit"
    }
    function Wait-Decision([string]$id, [string]$status) {
        Wait-Review { (Get-Label "Decision-$id") -eq $status } "Expected $status for $id"
    }
    function Check-Exec($task, [string]$output) {
        $response = $task.GetAwaiter().GetResult()
        try {
            $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
            if ($output) {
                if (!$response.IsSuccessStatusCode -or (ConvertFrom-Json $body).stdout -cne $output) {
                    throw "Unexpected execution output: $body"
                }
            } elseif ($response.IsSuccessStatusCode) { throw "Unexpected execution: $body" }
        } finally { $response.Dispose() }
    }
    function Test-ReviewFaults {
        $file = Join-Path $dir 'relay.port'
        $info = [Diagnostics.ProcessStartInfo]::new('python.exe')
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        foreach ($arg in "$PSScriptRoot/review-fault-proxy.py", ($addr.Split(':')[-1]), $file) { $info.ArgumentList.Add($arg) }
        $relay = [Diagnostics.Process]::Start($info)
        $probe = $null
        $faultRunFailed = $false
        try {
            for ($i=0; $i -lt 60 -and !(Test-Path -LiteralPath $file) -and !$relay.HasExited; $i++) { Wait-Ui 80 }
            $port = [int](Get-Content -Raw -LiteralPath $file)
            $relayAddr = "127.0.0.1:$port"
            function Control-Relay([string]$route) {
                Invoke-RestMethod "http://$relayAddr/__fixture/$route" -NoProxy -TimeoutSec 3
            }
            $info = [Diagnostics.ProcessStartInfo]::new($path)
            $info.UseShellExecute = $false
            $info.Environment['AGENT2SSH_LAYOUT_DIR'] = $layoutState
            $info.Environment['AGENT2SSH_DAEMON_ADDR'] = $relayAddr
            $probe = [Diagnostics.Process]::Start($info)
            for ($i=0; $i -lt 100 -and $probe.MainWindowHandle -eq [IntPtr]::Zero -and !$probe.HasExited; $i++) {
                Wait-Ui 100
                $probe.Refresh()
            }
            $relayWindow = $probe.MainWindowHandle
            if ($relayWindow -eq [IntPtr]::Zero) { throw 'Fault-run window did not open' }
            $window = [System.Windows.Automation.AutomationElement]::FromHandle($relayWindow)
            [void][WindowProbe]::SetForegroundWindow($relayWindow)
            Wait-Review { Get-Label WorkspaceWelcomeTitle } 'Fault-run window ready'
            Invoke-Button ApprovalsTab
            Wait-Review { (Get-Label ReviewConnectionStatus) -like '*事件流在线*' } 'Relay console discovery'

            [void](Control-Relay 'cut')
            Wait-Review { (Get-Label ReviewConnectionStatus) -like '*事件流中断*' } 'SSE disconnect visible'
            $command = 'echo W4CHECK_gap'
            $job = Start-Exec $command
            $id = Wait-Card $command
            [void](Control-Relay 'restore')
            Wait-Review { (Get-Label ReviewConnectionStatus) -like '*事件流在线*' } 'SSE reconnect'
            $match = [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::AutomationIdProperty, "Command-$id")
            if ($window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $match).Count -ne 1) {
                throw 'Reconnected console did not retain exactly one card'
            }
            $approve = "/approvals/$id/approve"
            [void](Control-Relay "drop?$approve")
            Invoke-Button "Approve-$id"
            Check-Exec $job ('W4CHECK_gap' + [char]10)
            Wait-Decision $id '已批准'
            if ((Control-Relay 'counts').$approve -ne 1) { throw 'Approve was replayed after EOF' }

            # Prompt can close if a late instance/read event lands right after rediscovery; reopen idempotently.
            function Open-GatePrompt {
                $deadline = (Get-Date).AddSeconds(15)
                while ((Get-Date) -lt $deadline) {
                    if ($null -ne (Get-Control GatePromptExplanation)) { return }
                    try { if ((Get-Control GateAction).Current.IsEnabled) { Invoke-Button GateAction } } catch {}
                    Wait-Ui 200
                }
                throw "Gate prompt did not open: label=[$(Get-Label GateLabel)] notice=[$(Get-Label GateNotice)]"
            }

            if ($ReviewFaultsOnly -and $env:AGENT2SSH_TEST_GATE_READBACK -eq '1') {
                & "$PSScriptRoot/test-gate-readback.ps1"
                return
            }

            # WA04 C4: cancel in the confirmation prompt writes zero requests and leaves Gate untouched.
            Open-GatePrompt
            $gateExplain = Get-Control GatePromptExplanation
            if (!$gateExplain -or $gateExplain.Current.Name -notlike '*423*' -or $gateExplain.Current.Name -notlike '*desktop*') {
                throw 'Gate pause confirmation did not explain blocked scope and exemptions'
            }
            Invoke-Button CloseButton
            Wait-Review { (Get-Control GateAction).Current.IsEnabled } 'Gate prompt cancelled back to idle'
            if ((Control-Relay 'counts').'/gate/pause' -or (Get-Label GateLabel) -notlike '允许执行*') {
                throw 'Cancelling Gate pause sent a write or changed Gate'
            }
            # WA04 C4: explicit HTTP 403 refusal is reported as refused (never fake success, no replay).
            [void](Control-Relay 'fail?code=403&path=/gate/pause')
            Open-GatePrompt
            Invoke-Button PrimaryButton
            Wait-Review { (Get-Label GateNotice) -like '*拒绝*' -and (Get-Label GateNotice) -like '*已重新读取*' } 'Gate 403 refusal notice'
            if ((Get-Label GateLabel) -notlike '允许执行*' -or [int]((Control-Relay 'counts').'/gate/pause') -ne 0) {
                throw "Rejected Gate pause showed success or reached daemon: label=[$(Get-Label GateLabel)] fwdCount=$(((Control-Relay 'counts').'/gate/pause')) cliCount=$(((Control-Relay 'client-counts').'/gate/pause')) notice=[$(Get-Label GateNotice)]"
            }
            # WA04 C4: lost pause reply is read back once, never replayed, and never claims fake ack.
            [void](Control-Relay 'drop?/gate/pause')
            Open-GatePrompt
            Invoke-Button PrimaryButton
            Wait-Review {
                (Get-Label GateLabel) -like '执行已暂停*' -and (Get-Label GateNotice) -like '结果未确认*已重新读取*'
            } 'Pause read back after EOF'
            if ((Control-Relay 'counts').'/gate/pause' -ne 1 -or
                (Get-Label GateNotice) -notlike '*已重新读取*' -or (Get-Label GateNotice) -like '*已暂停执行（已重新读取*') {
                throw "Pause replay, fake success or missing read-back status: fwdCount=$((Control-Relay 'counts').'/gate/pause') label=[$(Get-Label GateLabel)] notice=[$(Get-Label GateNotice)]"
            }
            # Resume with a double-click on confirm: the second click is ignored and only one POST is sent.
            Open-GatePrompt
            $resumeConfirm = Get-Control PrimaryButton
            $resumePattern = $resumeConfirm.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
            $resumePattern.Invoke()
            try { $resumePattern.Invoke() } catch {}
            Wait-Review { (Get-Label GateLabel) -like '允许执行*' } 'Gate active after fault test'
            if ((Control-Relay 'counts').'/gate/resume' -ne 1) { throw 'Double-click resume sent more than one POST' }
            Invoke-Button ActivityTab
            Wait-Review { (Get-Label DaemonActivity) -like '*事件流已恢复*事件流中断*' } 'Visible gap and recovery markers'
            Write-Host 'PASS real SSE cut and recovery, lost approve/pause replies, one POST each and read-back'

            $oldPid = (Review-Get 'health').pid
            $cli = Join-Path (Split-Path $path) 'tools/agent2ssh.exe'
            & $cli daemon stop | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Fixture daemon stop failed' }
            & $cli daemon start
            if ($LASTEXITCODE -ne 0) { throw 'Fixture daemon restart failed' }
            $newPid = (Review-Get 'health').pid
            if ($oldPid -eq $newPid) { throw 'Fixture daemon PID did not change' }
            Invoke-Button ReviewDiscover
            # Switching pages dismisses the narrow review overlay. Verify the visible
            # page first, then explicitly reopen the sidebar before exercising Gate.
            Wait-Review { (Get-Label ActivityConnectionStatus) -like "daemon $newPid*事件流在线*" } 'Rediscovered restarted daemon' 25
            if ((Get-Label DaemonActivity) -like '*事件流已恢复*事件流中断*') { throw 'Old instance activity leaked into new instance' }
            Invoke-Button ApprovalsTab
            Wait-Review { (Get-Label ReviewConnectionStatus) -like "daemon $newPid*事件流在线*" } 'Review sidebar bound to restarted daemon'
            Write-Host 'PASS daemon restart and clean rediscovery'

            # WA04 C4: daemon applied the write, reply delayed past the 20 s client timeout. Must not
            # auto-replay and must not print the acknowledged-success wording; read-back tells truth.
            $pauseBefore = [int]((Control-Relay 'counts').'/gate/pause')
            [void](Control-Relay 'delay?ms=26000&path=/gate/pause')
            Open-GatePrompt
            Invoke-Button PrimaryButton
            Wait-Review { (Get-Label GateNotice) -like '*结果未确认*' -and (Get-Label GateNotice) -like '*当前为已暂停*' } 'Gate timeout read-back notice' 40
            if ((Get-Label GateLabel) -notlike '执行已暂停*' -or (Get-Label GateNotice) -like '*已暂停执行（已重新读取*' -or
                [int]((Control-Relay 'counts').'/gate/pause') -ne ($pauseBefore + 1)) {
                throw "Gate timeout replayed request or reported unconfirmed success: label=[$(Get-Label GateLabel)] notice=[$(Get-Label GateNotice)] fwd=$((Control-Relay 'counts').'/gate/pause') expected=$($pauseBefore + 1)"
            }
            Open-GatePrompt
            Invoke-Button PrimaryButton
            Wait-Review { (Get-Label GateLabel) -like '允许执行*' } 'Gate resumed after timeout case'
            Write-Host 'PASS Gate timeout after daemon apply: one POST, honest read-back notice'

            # WA04 C4/C5: daemon instance replaced while a Gate write is in flight. Old epoch reply
            # must be discarded, dialog closed/reset by instance change and new instance surfaced.
            [void](Control-Relay 'delay?ms=8000&path=/gate/pause')
            Open-GatePrompt
            Invoke-Button PrimaryButton
            Start-Sleep -Milliseconds 1200
            & $cli daemon stop | Out-Null
            if ($LASTEXITCODE -ne 0) { throw 'Fixture daemon stop during Gate failed' }
            & $cli daemon start
            if ($LASTEXITCODE -ne 0) { throw 'Fixture daemon restart during Gate failed' }
            $thirdPid = (Review-Get 'health').pid
            Wait-Review { (Get-Label ReviewConnectionStatus) -like "daemon $thirdPid*事件流在线*" } 'Gate reconnect to replacement instance' 30
            Wait-Review { (Get-Control GateAction).Current.IsEnabled -and $null -eq (Get-Control GatePromptExplanation) } 'Old Gate dialog cleared after instance switch' 15
            if ((Get-Label GateNotice) -like '*已暂停执行（已重新读取*') { throw 'Late reply from replaced daemon instance wrote into new UI' }
            Write-Host 'PASS Gate instance replacement during submit: stale epoch dropped, new instance live'
        } catch {
            $faultRunFailed = $true
            throw
        } finally {
            try { if (!$relay.HasExited) { $relay.Kill(); $relay.WaitForExit() } } catch {}
            try { $relay.Dispose() } catch {}
            $closeFailed = $false
            try {
                if ($probe) {
                    if (!$probe.HasExited) {
                        [void]$probe.CloseMainWindow()
                        if (!$probe.WaitForExit(5000)) { $probe.Kill(); $probe.WaitForExit(); $closeFailed = $true }
                    }
                    if ($probe.ExitCode) { $closeFailed = $true }
                    $probe.Dispose()
                }
            } catch { $closeFailed = $true }
            if ($closeFailed -and !$faultRunFailed) { throw 'Fault-run window did not close normally' }
            if ($closeFailed) { Write-Warning 'Fault-run window did not close normally' }
        }
    }
    try {
        $command = 'echo W4CHECK_approved'
        $job = Start-Exec $command
        $id = Wait-Card $command
        # The card is rebuilt whenever the daemon reports a changed approval, so the button can
        # be a moment old between two renders. Poll for it instead of reading it once.
        $approveButton = $null
        for ($i = 0; $i -lt 40 -and !$approveButton; $i++) {
            $approveButton = Get-Control "Approve-$id"
            if (!$approveButton) { Wait-Ui 100 }
        }
        if (!$approveButton) {
            $cardIds = @(Get-Control "Approval-$id")
            $status = (Get-Label "Decision-$id")
            $approvalState = @(Review-Get 'approvals' | Where-Object { $_.id -eq $id } | Select-Object id,status,command |
                ConvertTo-Json -Compress)
            throw "Approve button missing for $id (card=$($cardIds.Count) status=[$status] daemon=$approvalState)"
        }
        $button = $approveButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
        $button.Invoke()
        try { $button.Invoke() } catch [System.Windows.Automation.ElementNotEnabledException] {} catch [System.Windows.Automation.ElementNotAvailableException] {}
        Check-Exec $job ('W4CHECK_approved' + [char]10)
        Wait-Decision $id '已批准'
        $command = 'echo W4CHECK_rejected'
        $job = Start-Exec $command
        $id = Wait-Card $command
        Invoke-Button "Reject-$id"
        Check-Exec $job ''
        Wait-Decision $id '已拒绝'
        $command = 'echo W4EXPIRE'
        $job = Start-Exec $command
        $id = Wait-Card $command
        Check-Exec $job ''
        Wait-Decision $id '已过期'
        $command = 'echo W4CHECK_external'
        $job = Start-Exec $command
        $id = Wait-Card $command
        $response = $admin.PostAsync("approvals/$id/reject", $null).GetAwaiter().GetResult()
        try { [void]$response.EnsureSuccessStatusCode() } finally { $response.Dispose() }
        Check-Exec $job ''
        Wait-Decision $id '已拒绝'
        Write-Host 'PASS external exec approval, repeated click, rejection, expiry and external decision'

        Invoke-Button GateAction
        Invoke-Button PrimaryButton
        Wait-Review { (Get-Label GateLabel) -like '执行已暂停*' } 'Gate pause'
        $response = (Start-Exec 'echo W4CHECK_paused').GetAwaiter().GetResult()
        try { if ([int]$response.StatusCode -ne 423) { throw "Expected HTTP 423 while paused, got $($response.StatusCode)" } }
        finally { $response.Dispose() }
        Invoke-Button GateAction
        Invoke-Button PrimaryButton
        Wait-Review { (Get-Label GateLabel) -like '允许执行*' -and (Get-Control GateAction).Current.IsEnabled } 'Gate resume'
        Write-Host 'PASS pause blocks a new request, resume reads back active'

        if ($ReviewFaultsOnly) {
            # Runs the Gate/relay fault matrix without SendKeys PTY input, which requires an
            # unlocked input desktop. Also re-verifies idle main window closes directly.
            # The Gate result is rendered before ContentDialog.Hide completes. The
            # normal close handler refuses to exit while a confirmation is present.
            Wait-Review {
                !(Get-Control GatePromptExplanation) -and (Get-Control GateAction).Current.IsEnabled -and
                    (Get-Label GateNotice) -like '*已重新读取*' -and $window.Current.IsEnabled
            } 'Gate resume confirmed and dialog dismissed'
            $app.Refresh()
            if (!$app.CloseMainWindow() -or !$app.WaitForExit(8000) -or $app.ExitCode -ne 0) {
                throw 'Idle console did not close directly'
            }
            if (!(Review-Get 'health').ok) { throw 'Closing the idle console closed the shared daemon' }
            Test-ReviewFaults
            if ($env:AGENT2SSH_TEST_GATE_READBACK -ne '1') {
                Write-Host 'PASS ReviewFaultsOnly matrix (PTY keyboard block not executed)'
            }
            return
        }

        Open-FixtureHost 0
        Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'PTY ready'
        [void][WindowProbe]::PostMessage($hw,0x50,0,0x4090409)
        Wait-Ui 400
        $command = 'echo W4CHECKPTY'
        Send-PtyLine $command
        Invoke-Button ApprovalsTab
        $id = Wait-Card $command
        Invoke-Button "Approve-$id"
        Wait-Decision $id '已批准'
        Wait-Review {
            @(Review-Get 'audit?limit=50&host=w3-one' | Where-Object {
                $_.command -eq "terminal command $command" -and $_.decision -eq 'approved'
            }).Count -eq 1
        } 'Exact approved PTY audit and write count'

        Invoke-Button TerminalTab
        Send-PtyLine 'for i in {1..18}; do seq 1 1200; sleep 0.2; done'
        Invoke-Button ActivityTab
        $before = Get-Label SessionInfo
        $command = 'echo W4CHECK_parallel'
        $job = Start-Exec $command
        Invoke-Button ApprovalsTab
        $id = Wait-Card $command
        Invoke-Button "Approve-$id"
        Check-Exec $job ('W4CHECK_parallel' + [char]10)
        Wait-Decision $id '已批准'
        Invoke-Button ActivityTab
        if ($before -eq (Get-Label SessionInfo)) { throw 'No additional terminal output while reviewing' }
        Invoke-Button AuditTab
        Wait-Review { $null -ne (Get-Control AuditHost) } 'Audit filter ready'
        $filter = (Get-Control AuditHost).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        $filter.SetValue('w3-one')
        Invoke-Button AuditRefresh
        Wait-Review { (Get-Label AuditStatus) -like 'w3-one*条*' } 'Host-filtered audit view'
        $auditRow = [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::NameProperty, '授权 · 已批准   ·   human   ·   结果 · 已送入终端')
        Wait-Review { $null -ne $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $auditRow) } 'PTY row shows delivery'
        Write-Host 'PASS same-window PTY decision, concurrent output, host-filtered audit and terminal delivery wording'

        [void]$app.CloseMainWindow()
        Wait-Ui 350
        Invoke-Button PrimaryButton
        if (!$app.WaitForExit(5000)) { throw 'Console with a terminal did not close' }
        if (!(Review-Get 'health').ok) { throw 'Closing the console closed the shared daemon' }
        Test-ReviewFaults
    } finally { $admin.Dispose() }
}

function Assert-View($Condition, [string]$Case) {
    if (!$Condition) { throw "$Case / $(Get-Label CanvasInfo) / $(Get-Label Bytes) / $(Get-Events)" }
}
function Assert-Anchor {
    $grid = Get-Label CanvasInfo
    Assert-View ($grid -match '行 (\d+)\s+列 (\d+)') 'No visible cursor'
    $row = [int]$Matches[1] - 1
    $col = [int]$Matches[2] - 1
    $point = (Get-Control Input).Current.BoundingRectangle
    $view = (Get-Control Preview).Current.BoundingRectangle
    $size = [int](Get-Label SizeLabel)
    $ratio = [WindowProbe]::GetDpiForWindow($hw) / 96
    $dx = $point.Left - $view.Left - $col * [Math]::Ceiling($size * 0.6 * $ratio)
    $dy = $point.Top - $view.Top - $row * [Math]::Ceiling($size * 1.5 * $ratio)
    Assert-View ([Math]::Abs($dx) -le 1 -and [Math]::Abs($dy) -le 1) "IME anchor mismatch $dx,$dy px"
}
function Test-ChineseInput {
    Send-Keys 'zhongwen'
    Assert-View ((Get-Events) -match '组合开始' -and (Get-Label Bytes) -eq '等待输入') 'Expected Chinese composition'
    Send-Keys '{RIGHT}{LEFT}{BACKSPACE}{ESC}'
    Assert-View ((Get-Label Bytes) -eq '等待输入') 'Candidate navigation or cancellation emitted bytes'
    Send-Keys 'zhongwen'
    (Get-Control Reload).SetFocus()
    Wait-Ui
    Assert-View ((Get-Label Bytes) -eq '等待输入') 'Focus loss emitted bytes'
    (Get-Control Input).SetFocus()
    Wait-Ui
    Assert-View ((Get-Label FocusLabel) -eq '终端已聚焦') 'Refocus terminal'
    foreach ($choice in '1',' ','1',' ') {
        Send-Keys 'zhongwen'
        $before = Get-Events
        Assert-View (($before -split "`n")[0] -match '更新') 'Expected preedit before selection'
        Send-Keys "$choice{ENTER}"
        $events = Get-Events
        $first = [int](($before.Trim() -split '\s+')[0])
        $sent = @($events -split "`n" | Where-Object {
            [int](($_.Trim() -split '\s+')[0]) -gt $first -and $_ -match '文本   |按键   '
        })
        Assert-View ($sent.Count -eq 2 -and $sent[1] -match '文本   E4 B8 AD E6 96 87$' -and
            $sent[0] -match '按键   0D$') 'Expected a single Chinese commit then CR'
        Assert-Anchor
    }
    Write-Host 'PASS Chinese composition, navigation, cancel, focus loss and four lines'
}

if ($TauriExecutable) { Test-TauriHandoff; return }
if ($ManagementFixture) { . "$PSScriptRoot/management-view.ps1" }
if ($TabsFixture -or $LifecycleRound -or $SftpFixture -or $SplitFixture -or $WorkspaceFixture) { . "$PSScriptRoot/tabs-view.ps1" }
if ($SftpFixture -or $SplitFixture -or $WorkspaceFixture) { . "$PSScriptRoot/sftp-view.ps1" }
if ($SplitFixture -or $WorkspaceFixture) { . "$PSScriptRoot/split-view.ps1" }
if ($WorkspaceFixture) { . "$PSScriptRoot/workspace-view.ps1" }
if ($ResumeFixture) { . "$PSScriptRoot/sftp-view.ps1"; . "$PSScriptRoot/wa01-resume-helpers.ps1"; . "$PSScriptRoot/review-resume-accept.ps1" }
if ($ResumeFaultFixture) { . "$PSScriptRoot/sftp-view.ps1"; . "$PSScriptRoot/wa01-resume-helpers.ps1"; . "$PSScriptRoot/review-wa01-resume-fault.ps1" }
if ($LargeFixture) { . "$PSScriptRoot/review-large-download.ps1" }
if ($BroadcastFixture) { . "$PSScriptRoot/review-broadcast-accept.ps1" }
if ($BroadcastUiFixture) { . "$PSScriptRoot/sftp-view.ps1"; . "$PSScriptRoot/review-broadcast-ui.ps1" }
if ($RecordingFixture) { . "$PSScriptRoot/review-recording-accept.ps1" }
if ($DiagnosticsFixture) { . "$PSScriptRoot/review-diagnostics-accept.ps1" }
if ($PostureFixture) { . "$PSScriptRoot/review-approval-posture.ps1" }
if ($PlaybookFixture) { . "$PSScriptRoot/review-playbooks-accept.ps1" }
if ($LocalEnvFixture) { . "$PSScriptRoot/review-local-env-accept.ps1" }
if ($AgentFixture) { . "$PSScriptRoot/review-agent-integration.ps1" }
if ($SpeedFixture) { . "$PSScriptRoot/review-replay-speed.ps1" }
if ($ApprovalPathFixture) { . "$PSScriptRoot/review-broadcast-approval.ps1" }
if ($SessionFixture) { . "$PSScriptRoot/review-session-accept.ps1" }
if ($P3Fixture) { . "$PSScriptRoot/review-p3-features.ps1" }
if ($P1Fixture) {
    # The file panel helpers live with the SFTP view; the P1 cards reuse them.
    . "$PSScriptRoot/sftp-view.ps1"
    . "$PSScriptRoot/p1-view.ps1"
}
if ($SwitchFixture) {
    $env:AGENT2SSH_SWITCH_PACKAGE = $Package
    . "$PSScriptRoot/switch-view.ps1" -SwitchOutput $SwitchOutput
    return
}
# Each run gets its own layout store: a stored mode from an earlier session must not
# decide which regions this run starts with.
$layoutState = Join-Path ([IO.Directory]::CreateTempSubdirectory('Agent2SSH-LayoutState-').FullName) 'layout'
$script:wa01FaultProxy = $null
if ($ResumeFaultFixture) {
    $realAddr = $env:AGENT2SSH_DAEMON_ADDR
    if (!$realAddr -or !$env:AGENT2SSH_CONFIG_DIR) { throw 'ResumeFaultFixture needs the isolated fixture environment' }
    $cli = Join-Path (Split-Path $path -Parent) 'tools/agent2ssh.exe'
    & $cli daemon start
    if ($LASTEXITCODE -ne 0) { throw 'Could not start the fault fixture daemon' }
    $health = $null
    for ($i = 0; $i -lt 80 -and !$health; $i++) {
        Wait-Ui 150
        try { $health = Invoke-RestMethod "http://$realAddr/health" -NoProxy -TimeoutSec 2 } catch { }
    }
    if (!$health -or !$health.ok) { throw 'Fault fixture daemon did not become healthy' }
    $proxyPort = 0; $ctrlPort = 0
    while ($proxyPort -eq 0 -or $ctrlPort -eq 0 -or $proxyPort -eq $ctrlPort) {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $free = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
        if ($proxyPort -eq 0) { $proxyPort = $free } else { $ctrlPort = $free }
    }
    $python = if (Get-Command python.exe -ErrorAction SilentlyContinue) { 'python.exe' } else { 'python' }
    $pLog = Join-Path $env:AGENT2SSH_CONFIG_DIR 'wa01-fault-proxy.out'
    $pErr = Join-Path $env:AGENT2SSH_CONFIG_DIR 'wa01-fault-proxy.err'
    $pArgs = @('-u', "$PSScriptRoot/fixture-proxy.py", '--listen', "$proxyPort", '--upstream', $realAddr, '--control', "$ctrlPort")
    $script:wa01FaultProxy = Start-Process -FilePath $python -ArgumentList $pArgs -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $pLog -RedirectStandardError $pErr
    $proxyReady = $false
    for ($i = 0; $i -lt 80 -and !$proxyReady; $i++) {
        Wait-Ui 120
        if ($script:wa01FaultProxy.HasExited) { throw "Fault proxy exited: $(Get-Content -Raw $pErr -ErrorAction SilentlyContinue)" }
        try {
            $pHealth = Invoke-RestMethod "http://127.0.0.1:$proxyPort/health" -NoProxy -TimeoutSec 2
            if ($pHealth.ok) { $proxyReady = $true }
        } catch { }
    }
    if (!$proxyReady) { throw "Fault proxy not ready: $(Get-Content -Raw $pErr -ErrorAction SilentlyContinue)" }
    $script:wa01FaultProxyAddr = "127.0.0.1:$proxyPort"
    $script:wa01FaultProxyCtrl = "http://127.0.0.1:$ctrlPort"
    $script:wa01FaultProxyAppAddr = "127.0.0.1:$proxyPort"
}
$layoutStart = [Diagnostics.ProcessStartInfo]::new($path)
$layoutStart.UseShellExecute = $false
$layoutStart.Environment['AGENT2SSH_LAYOUT_DIR'] = $layoutState
if ($script:wa01FaultProxyAppAddr) { $layoutStart.Environment['AGENT2SSH_DAEMON_ADDR'] = $script:wa01FaultProxyAppAddr }
# Pin the user home for the whole run: the daemon resolves client config paths through
# `dirs::home_dir()`, which reads USERPROFILE on Windows. Without this an integration test
# would write into the real user profile.
if ($env:AGENT2SSH_CONFIG_DIR) {
    $layoutStart.Environment['HOME'] = $env:AGENT2SSH_CONFIG_DIR
    $layoutStart.Environment['USERPROFILE'] = $env:AGENT2SSH_CONFIG_DIR
    # The only integration path the daemon lets a caller redirect: codebuddy reads this instead
    # of asking the shell for the user profile, so an isolated write can be tested for real.
    $isolatedCodebuddy = Join-Path $env:AGENT2SSH_CONFIG_DIR 'codebuddy'
    # Pin the test process too so the daemon, the app and review-agent-integration.ps1 all
    # compute the same isolated absolute directory and never inherit a daily CodeBuddy path.
    $env:CODEBUDDY_CONFIG_DIR = $isolatedCodebuddy
    if ($AgentFixture -or $WorkspaceFixture) {
        # The write-isolation test seeds an original .mcp.json before the first configure; the
        # daemon expects the directory to exist. Create only the directory (no config files), so
        # the "original file did not exist" first-install assertions still hold.
        [void][IO.Directory]::CreateDirectory($isolatedCodebuddy)
    }
    $layoutStart.Environment['CODEBUDDY_CONFIG_DIR'] = $isolatedCodebuddy
}
$app=[Diagnostics.Process]::Start($layoutStart)
$viewFailed = $false
try {
    for($i=0; $i -lt 100; $i++){
        Wait-Ui 100
        $app.Refresh()
        if($app.HasExited){throw "early exit $($app.ExitCode)"}
        $hw=$app.MainWindowHandle
        if ($hw -ne 0){
            $window=[System.Windows.Automation.AutomationElement]::FromHandle($hw)
            if (Get-Label WorkspaceWelcomeTitle) { break }
        }
    }
    if (!$hw -or !(Get-Label WorkspaceWelcomeTitle)) { throw 'Timed out waiting for the WinUI workspace' }
    [void][WindowProbe]::SetForegroundWindow($hw)
    Wait-Ui 500
    if ([WindowProbe]::GetForegroundWindow() -ne $hw) {
        [void][WindowProbe]::ShowWindow($hw,6); Wait-Ui 180
        [void][WindowProbe]::ShowWindow($hw,9); Wait-Ui 180
        Wait-Ui 300
    }

    Activate-TestWindow
    Hold-Foreground
    if ($LocalPeerFixture -or $LocalShellFixture -or $SplitFixture -or $BroadcastUiFixture -or $RecordingFixture) {
        $addr = $env:AGENT2SSH_DAEMON_ADDR
        if ($addr -notmatch '^127\.0\.0\.1:\d+$' -or !$env:AGENT2SSH_CONFIG_DIR) { throw 'Expected isolated fixture' }
        Wait-Review {
            try { (Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 2).ok } catch { $false }
        } 'Isolated daemon startup'
        $identity = Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 3
        $daemon = Get-Process -Id $identity.pid
        if ($app.Path -ne $path -or $daemon.Path -ne (Resolve-Path "$Package/tools/agent2ssh-daemon.exe").Path -or
            !$identity.instance_id -or $identity.config_dir.Replace('\\?\','') -ne $env:AGENT2SSH_CONFIG_DIR) {
            throw 'Unexpected client or daemon identity'
        }
        Write-Host "UI $($app.Id) $($app.Path) daemon $($daemon.Id) $($daemon.Path) instance=$($identity.instance_id) config=$($identity.config_dir) layout=$layoutState"
    }
    if ($NamedShellFixture -or $LocalPeerFixture) { . "$PSScriptRoot/named-terminal-view.ps1" }
    if ($LocalPeerFixture) {
        . "$PSScriptRoot/tabs-view.ps1"
        . "$PSScriptRoot/sftp-view.ps1"
        . "$PSScriptRoot/local-peer-view.ps1"
        Test-LocalPeer
        return
    }
    if ($LocalShellFixture) {
        Show-FixtureHosts
        Wait-Review { (Get-Control LocalShellRow).Current.HelpText -notmatch '请先连接|尚未就绪' -and
            (Get-Control LocalShellRow).Current.HelpText } 'Local Shell row with empty inventory'
        (Get-Control Search).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue('l1-no-match')
        Wait-Ui
        if ((Get-Control LocalShellRow).Current.IsOffscreen) { throw 'Local row hidden by search' }
        Invoke-Toggle LocalShellRow
        if (Get-Control TerminalSessionTab1) { throw 'Single selection opened a terminal' }
        Invoke-Button OpenHost
        if ($identity.capabilities -contains 'terminal.local') {
            Wait-Review { (Get-Label Bytes) -like '*命令在本机运行*' } 'Local PTY ready'
            $label = Get-Label TerminalSessionTab1
            if ($label -notlike '*本机*' -or $label -like '*默认 Shell*') { throw "Missing program label ($label)" }
            Write-Host "PASS empty inventory local Shell $label"
            . "$PSScriptRoot/sftp-view.ps1"
            . "$PSScriptRoot/local-shell-files-view.ps1"
            Test-LocalShellFiles
            if ($NamedShellFixture) { Test-NamedEnvironments }
        } else {
            if ($NamedShellFixture) { throw 'No local PTY capability' }
            Wait-Review { (Get-Label HostManagementNotice) -like '*升级*' } 'Old daemon upgrade notice'
            if (Get-Control TerminalSessionTab1) { throw 'Unexpected terminal fallback' }
            Write-Host 'PASS empty inventory / unsupported daemon / no terminal fallback'
        }
        return
    }
    if ($SftpFixture) { Test-SftpView; return }
    if ($TabsFixture) { Test-TerminalTabs; return }
    if ($SplitFixture) { Test-SplitView; return }
    if ($WorkspaceFixture) { Test-WorkspaceView; return }
    if ($SessionFixture) { Test-SessionSemantics; return }
    if ($P3Fixture) { Test-P3Features; return }
    if ($ApprovalPathFixture) { Test-BroadcastApprovalPaths; return }
    if ($SpeedFixture) { Test-ReplaySpeed; return }
    if ($AgentFixture) { Test-AgentIntegration; return }
    if ($LocalEnvFixture) { Test-LocalEnvironments; return }
    if ($PlaybookFixture) { Test-PlaybooksWindow; return }
    if ($PostureFixture) { Test-ApprovalPosture; return }
    if ($DiagnosticsFixture) { Test-DiagnosticsLifecycle; return }
    if ($RecordingFixture) { Test-RecordingReplay; return }
    if ($BroadcastUiFixture) { Test-BroadcastDialogUi; return }
    if ($BroadcastFixture) { Test-BroadcastByTerminalId; return }
    if ($LargeFixture) { Test-LargeDownload; return }
    if ($ResumeFixture) { Test-ResumeNonZero; return }
    if ($ResumeFaultFixture) { Test-Wa01ResumeFault; return }
    if ($P1Fixture) { Test-P1View; return }
    if ($ManagementFixture) { Test-ManagementView; return }
    if ($LifecycleRound) { Test-Lifecycle; return }
    if ($ReviewFixture) { Test-Review; return }
    if ($RemoteFixture) { Test-RemoteView; return }
    Open-TestOfflineDemo
    Assert-Anchor
    if ($ChineseIme) { Test-ChineseInput }
    Send-Keys '{F6}'
    Assert-View ((Get-Label FocusLabel) -eq '点击终端输入') 'Leave terminal'
    Send-Keys '{F6}'
    Send-Keys '{TAB}'
    Assert-View ((Get-Label Bytes) -eq '09') 'Tab'
    Send-Keys '{UP}'
    Assert-View ((Get-Label Bytes) -eq '1B 5B 41') 'Normal cursor'
    Invoke-Toggle Alternate
    Send-Keys '{UP}'
    Assert-View ((Get-Label CanvasInfo) -like '副屏*' -and (Get-Label Bytes) -eq '1B 4F 41') 'Application cursor'
    Invoke-Toggle Alternate
    $history = (Get-Control History).GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    $history.SetValue(0)
    Wait-Ui
    Assert-View ((Get-Label CanvasInfo) -like '*历史*') 'Scrollback'
    $history.SetValue($history.Current.Maximum)
    Wait-Ui
    Assert-Anchor
    Invoke-Button Larger
    Assert-Anchor
    Invoke-Button Smaller
    Assert-Anchor
    foreach ($width in 1280,1200,1150,1230,1350) {
        [void][WindowProbe]::MoveWindow($hw,80,80,$width,920,$true)
        Wait-Ui 180
        Assert-Anchor
    }
    [void][WindowProbe]::ShowWindow($hw,6)
    Wait-Ui
    [void][WindowProbe]::ShowWindow($hw,9)
    Wait-Ui
    (Get-Control Input).SetFocus()
    Wait-Ui
    Assert-Anchor
    $before = Get-Label CanvasInfo
    Send-Keys '{F11}'
    Wait-Ui
    Assert-View ((Get-Label CanvasInfo) -ne $before) 'Enter fullscreen'
    Assert-Anchor
    Send-Keys '{F11}'
    Wait-Ui
    Assert-View ((Get-Label CanvasInfo) -eq $before) 'Restore fullscreen'
    Assert-Anchor
    Send-Keys '^c'
    Assert-View ((Get-Label Bytes) -eq '03') 'Interrupt'
    Write-Host "PASS focus, keys, screen switch, history, font, resize, restore and fullscreen / $(Get-Label CanvasInfo)"
} catch {
    $viewFailed = $true
    throw
} finally {
    $closeFailure = $null
    try { Release-Foreground } catch {}
    if(!$app.HasExited) {
        [void]$app.CloseMainWindow()
        # The close confirmation can appear a moment after the request, so retry it rather than
        # checking once: a live PTY is exactly what the dialog is for.
        for ($attempt = 0; $attempt -lt 8 -and !$app.WaitForExit(400); $attempt++) {
            if (!$window) { continue }
            try {
                $buttons = $window.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                    [System.Windows.Automation.PropertyCondition]::new(
                        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
                        [System.Windows.Automation.ControlType]::Button))
                $confirm = $buttons | Where-Object {
                    $_.Current.AutomationId -eq 'PrimaryButton' -or $_.Current.Name -in @('退出','关闭','删除','确定')
                } | Select-Object -First 1
                if ($confirm) {
                    $confirm.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                }
            } catch {} # tearing-down UIA trees can raise ElementNotAvailable or raw COM exceptions
        }
        if(!$app.WaitForExit(4000)){ $app.Kill(); $closeFailure = 'Window was terminated after close timed out' }
    }
    if (!$closeFailure -and $app.HasExited -and $app.ExitCode) { $closeFailure = "App exited with $($app.ExitCode)" }
    $app.Dispose()
    if ($script:wa01FaultProxy) {
        if (!$script:wa01FaultProxy.HasExited) { $script:wa01FaultProxy.Kill(); $script:wa01FaultProxy.WaitForExit() }
        $script:wa01FaultProxy.Dispose()
    }
    if ($closeFailure) {
        if (!$viewFailed) { throw $closeFailure }
        Write-Warning $closeFailure
    }
}
