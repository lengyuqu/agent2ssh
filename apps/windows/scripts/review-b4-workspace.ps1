#requires -Version 7.3
<#
.SYNOPSIS
    Drive the fourth-batch WinUI workspace with an isolated daemon and two slow OpenSSH servers.
.EXAMPLE
    pwsh -NoProfile -STA -File scripts/review-b4-workspace.ps1 -Package D:\packages\Agent2SSH -OutputDirectory D:\evidence\workspace
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw 'Run with pwsh -STA in an unlocked Windows desktop session.'
}

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class B4WorkspaceInput
{
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr hwnd, int x, int y, int w, int h, bool redraw);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint action, int x, int y, uint data, UIntPtr extra);
}
"@

$pkg = (Resolve-Path -LiteralPath $Package).Path
$exe = (Resolve-Path -LiteralPath (Join-Path $pkg 'Agent2SSHNative.exe')).Path
$cli = (Resolve-Path -LiteralPath (Join-Path $pkg 'tools/agent2ssh.exe')).Path
$daemonExe = (Resolve-Path -LiteralPath (Join-Path $pkg 'tools/agent2ssh-daemon.exe')).Path
$docker = (Get-Command docker.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source
$tag = [Guid]::NewGuid().ToString('N').Substring(0, 10)
if (!$OutputDirectory) { $OutputDirectory = Join-Path ([IO.Path]::GetTempPath()) "b4-workspace-results-$tag" }
$out = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
if (Test-Path -LiteralPath (Join-Path $out 'ui-result.json')) { throw "Evidence already exists in $out" }
$tempDir = [IO.Directory]::CreateTempSubdirectory('agent2ssh-b4-workspace-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $tempDir 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $tempDir 'layout')).FullName
$data = [IO.Directory]::CreateDirectory((Join-Path $tempDir 'data')).FullName
$layoutFile = Join-Path $layout 'layout.json'
$containerA = "a2s-b4-workspace-$tag-a"
$containerB = "a2s-b4-workspace-$tag-b"
$containers = [Collections.Generic.List[string]]::new()
$checks = [Collections.Generic.List[object]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$scope = [Windows.Automation.TreeScope]::Descendants
$script:app = $script:window = $null
$proxy = $null
$daemonStarted = $false
$failure = $null
$dpiBefore = [B4WorkspaceInput]::SetThreadDpiAwarenessContext([IntPtr](-4))

function Assert-Workspace($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
function Pass([string]$Case, $Evidence) {
    $checks.Add([ordered]@{ case = $Case; evidence = $Evidence })
    Write-Host "PASS $Case"
}
function Wait-For([scriptblock]$Condition, [string]$Message, [int]$Seconds = 20) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $Condition) { return } }
        catch [Windows.Automation.ElementNotAvailableException] {}
        Start-Sleep -Milliseconds 100
    } while ($watch.Elapsed.TotalSeconds -lt $Seconds)
    throw "Timeout: $Message (terminal=$(Label Bytes), files=$(Label FileStatus))"
}
function New-Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($port))
    $port
}
function Start-Isolated([string]$File, [string[]]$Arguments, [hashtable]$Settings, [switch]$ShowWindow) {
    $info = [Diagnostics.ProcessStartInfo]::new($File)
    $info.WorkingDirectory = $pkg
    $info.UseShellExecute = $false
    $info.CreateNoWindow = !$ShowWindow
    foreach ($arg in $Arguments) { [void]$info.ArgumentList.Add($arg) }
    foreach ($key in $Settings.Keys) { $info.Environment[$key] = [string]$Settings[$key] }
    [Diagnostics.Process]::Start($info)
}
function Invoke-Docker([string[]]$Arguments) {
    $result = & $docker @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Docker $($Arguments[0]) failed: $result" }
    $result
}
function Start-Sshd([string]$Container, [int]$Port, [string]$Side, [string]$ClientKey) {
    Invoke-Docker @('run','--rm','-di','--name',$Container,'-p',('127.0.0.1:{0}:{0}' -f $Port),
        '-e','A2S_FIXTURE_LISTEN=0.0.0.0','agent2ssh-windows-sshd:local',"$Port",'/tmp/fixture-client','sftp',$Side) | Out-Null
    $containers.Add($Container)
    Wait-For { ((Invoke-Docker @('logs',$Container)) -join '') -match 'READY .+' } "$Container OpenSSH readiness" 30
    Invoke-Docker @('cp', ('{0}:/tmp/fixture-client' -f $Container), $ClientKey) | Out-Null
    (Invoke-Docker @('logs',$Container) | Where-Object { $_ -match '^READY ' } | Select-Object -First 1) -replace '^READY ', ''
}
function Daemon([string]$Action) {
    $process = Start-Isolated $cli @('daemon',$Action) $daemonEnvironment
    try {
        if (!$process.WaitForExit(30000)) { $process.Kill(); throw "Daemon $Action timed out" }
        Assert-Workspace ($process.ExitCode -eq 0) "Daemon $Action exited $($process.ExitCode)"
    } finally { $process.Dispose() }
}
function Api([string]$Path, [string]$Method = 'Get', $Body = $null) {
    $request = @{ Uri = "http://$daemonAddress/$Path"; NoProxy = $true; TimeoutSec = 5; Method = $Method }
    if ($Path -ne 'health') { $request.Headers = @{ Authorization = "Bearer $token" } }
    if ($null -ne $Body) {
        $request.ContentType = 'application/json'
        $request.Body = $Body | ConvertTo-Json -Depth 10 -Compress
    }
    $response = Invoke-RestMethod @request
    foreach ($row in $response) { $row }
}
function Rule-Hosts([string]$Mode, [int]$Status = 200, [int]$Seconds = 0) {
    $body = @{ op = 'set'; rules = @{ '/hosts' = @{
        mode = $Mode; method = 'GET'; exact = $true; status = $Status; seconds = $Seconds
        times = 1; body = '{"error":"isolated host-list read failure"}'
    } } } | ConvertTo-Json -Depth 8 -Compress
    Invoke-RestMethod "http://127.0.0.1:$controlPort/control" -NoProxy -TimeoutSec 5 -Method Post -ContentType 'application/json' -Body $body | Out-Null
}
function Proxy-Trace {
    (Invoke-RestMethod "http://127.0.0.1:$controlPort/stats" -NoProxy -TimeoutSec 5).requests
}
function Property([string]$Field, $Value) {
    $property = switch ($Field) {
        id { [Windows.Automation.AutomationElement]::AutomationIdProperty }
        name { [Windows.Automation.AutomationElement]::NameProperty }
        pid { [Windows.Automation.AutomationElement]::ProcessIdProperty }
        type { [Windows.Automation.AutomationElement]::ControlTypeProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $Value)
}
function Find-Node($Condition) {
    if (!$script:window) { return $null }
    $node = $script:window.FindFirst($scope, $Condition)
    if ($node) { return $node }
    $owned = [Windows.Automation.AndCondition]::new($Condition, (Property pid $script:app.Id))
    [Windows.Automation.AutomationElement]::RootElement.FindFirst($scope, $owned)
}
function UI([string]$Id) { Find-Node (Property id $Id) }
function Visible([string]$Id) { ($el = UI $Id) -and !$el.Current.IsOffscreen }
function Label([string]$Id) {
    if ($el = UI $Id) { return [string]$el.Current.Name }
    return ''
}
function Activate-Button($Node) {
    $Node.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 180
}
function Click([string]$Id) {
    Wait-For { (Visible $Id) -and (UI $Id).Current.IsEnabled } "visible control $Id"
    Activate-Button (UI $Id)
}
function Dialog([string]$Name) {
    $query = [Windows.Automation.AndCondition]::new((Property name $Name),
        (Property type ([Windows.Automation.ControlType]::Button)))
    Wait-For { ($el = Find-Node $query) -and !$el.Current.IsOffscreen -and $el.Current.IsEnabled } "dialog action $Name"
    Activate-Button (Find-Node $query)
}
function Set-Value([string]$Id, [string]$Value) {
    (UI $Id).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($Value)
}
function Foreground {
    [void][B4WorkspaceInput]::SetForegroundWindow($script:hwnd)
    Wait-For { [B4WorkspaceInput]::GetForegroundWindow() -eq $script:hwnd } 'candidate foreground' 4
}
function Keys([string]$Combo) {
    Foreground
    [Windows.Forms.SendKeys]::SendWait($Combo)
    Start-Sleep -Milliseconds 200
}
function Pointer-At($Rect, [double]$X, [double]$Y, [switch]$Right) {
    Foreground
    [void][B4WorkspaceInput]::SetCursorPos([int]($Rect.X + $Rect.Width * $X), [int]($Rect.Y + $Rect.Height * $Y))
    Start-Sleep -Milliseconds 70
    $down, $up = if ($Right) { 8, 16 } else { 2, 4 }
    [B4WorkspaceInput]::mouse_event($down,0,0,0,[UIntPtr]::Zero)
    [B4WorkspaceInput]::mouse_event($up,0,0,0,[UIntPtr]::Zero)
    Start-Sleep -Milliseconds 200
}
function Open-WorkspaceQueue {
    Wait-For { Visible WorkspaceTransfersButton } 'queue entry outside the file panel'
    $bounds = (UI WorkspaceTransfersButton).Current.BoundingRectangle
    if (Visible AttentionBar) {
        Assert-Workspace (!$bounds.IntersectsWith((UI AttentionBar).Current.BoundingRectangle)) 'Attention strip obscures the transfer button'
    }
    # InvokePattern would succeed even if another control were painted over the button.
    Pointer-At $bounds .5 .5
    Wait-For { Visible WorkspaceDaemonJobs } 'queue flyout after real mouse click'
}
function Resize-Window([int]$Width) {
    $scale = [B4WorkspaceInput]::GetDpiForWindow($script:hwnd) / 96.0
    Assert-Workspace ([B4WorkspaceInput]::MoveWindow($script:hwnd,30,30,
        [int]($Width * $scale),[int](710 * $scale),$true)) "Resize to $Width DIP"
    Start-Sleep -Milliseconds 600
}
function Open-App {
    $script:app = Start-Isolated $exe @() $appEnvironment -ShowWindow
    Wait-For {
        $script:app.Refresh()
        $script:hwnd = $script:app.MainWindowHandle
        $script:hwnd -ne [IntPtr]::Zero
    } 'WinUI window'
    $script:window = [Windows.Automation.AutomationElement]::FromHandle($script:hwnd)
    Resize-Window 1100
}
function Close-App([switch]$PermitKill) {
    if (!$script:app) { return }
    try {
        if (!$script:app.HasExited) {
            [void]$script:app.CloseMainWindow()
            Start-Sleep -Milliseconds 450
            if (Visible PrimaryButton) { Click PrimaryButton }
            if (!$script:app.WaitForExit(6000)) {
                if (!$PermitKill) { throw 'App did not close normally' }
                $script:app.Kill()
                [void]$script:app.WaitForExit(5000)
            }
        }
        if (!$PermitKill) { Assert-Workspace ($script:app.ExitCode -eq 0) 'Nonzero app exit' }
    } finally {
        if ($script:app.HasExited) {
            $script:app.Dispose()
            $script:app = $script:window = $null
        }
    }
}
function Mode([string]$Key, [string]$Expected) {
    Keys "^+$Key"
    Wait-For { (Get-Content -Raw -LiteralPath $layoutFile | ConvertFrom-Json).LastMode -eq $Expected } "saved $Expected layout mode"
}
function Host-Row([string]$Alias) {
    $list = UI HostList
    if ($list) {
        $list.FindAll($scope, [Windows.Automation.Condition]::TrueCondition) |
            Where-Object {
                !$_.Current.IsOffscreen -and $_.Current.Name -like "$Alias *" -and
                $_.Current.ControlType -eq [Windows.Automation.ControlType]::ListItem
            } | Select-Object -First 1
    }
}
function Show-Hosts {
    if (!(Visible Search)) { Click HostsTab }
    Wait-For { Visible Search } 'host search visible'
}
function Send-Pty([string]$Text) {
    Foreground
    (UI Input).SetFocus()
    Wait-For { (Label FocusLabel) -eq '终端已聚焦' } 'PTY owns focus'
    Set-Value Input $Text
    (UI Input).SetFocus()
    Keys '{ENTER}'
}
function Pty-Id([string]$Alias) {
    Click ActivityTab
    Wait-For { (Label SessionInfo) -like "$Alias*已收到远端输出*PTY  *" } "$Alias real PTY output" 30
    Assert-Workspace ((Label SessionInfo) -match 'PTY  ([a-f0-9-]{36})') "Missing PTY ID for $Alias"
    $id = $Matches[1]
    Click TerminalTab
    $id
}
function Check-Stty([string]$Container, [string]$Marker) {
    Wait-For { (Label CanvasInfo) -match '\d+ × \d+' } 'visible VT dimensions'
    [void]((Label CanvasInfo) -match '(\d+) × (\d+)')
    $expected = "$($Matches[2]) $($Matches[1])"
    $file = "/tmp/$tag-$Marker"
    Send-Pty "stty size > $file"
    Wait-For { (& $docker exec $Container cat $file 2>$null | Out-String).Trim() -eq $expected } "remote stty size $expected"
    $expected
}
function Ensure-Files {
    if (!(Visible FileRemotePath)) { Click FilesToggle }
    Wait-For { (Visible FileRemotePath) -and (UI FileRemotePath).Current.IsEnabled } 'attached file pane'
}
function Navigate([string]$Side, [string]$Path) {
    Set-Value "File$($Side)Path" $Path
    Click "File$($Side)Go"
    Wait-For { (UI "File$($Side)New").Current.IsEnabled } "$Side listing ready"
}
function File-Entry([string]$Name) {
    (UI FileLocalList).FindAll($scope, (Property id 'FileRowName')) |
        Where-Object { $_.Current.Name -ceq $Name -and !$_.Current.IsOffscreen } | Select-Object -First 1
}
function Select-File([string]$Name) {
    Wait-For { $null -ne (File-Entry $Name) } "local file $Name"
    $entry = File-Entry $Name
    $walker = [Windows.Automation.TreeWalker]::RawViewWalker
    for ($i = 0; $entry -and $i -lt 8; $i++) {
        $pattern = $null
        if ($entry.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
            $pattern.Select()
            Wait-For { (UI FileUpload).Current.IsEnabled } "upload selection $Name"
            return
        }
        $entry = $walker.GetParent($entry)
    }
    throw "No selection pattern for $Name"
}
function By-Prefix($Root, [string]$Prefix) {
    # A Grid in a flyout need not have its own control-view peer. Search the
    # candidate's popup and main window for the actual information text instead.
    $roots = if ($Root) { @($Root) } else {
        [Windows.Automation.AutomationElement]::RootElement.FindAll(
            [Windows.Automation.TreeScope]::Children, (Property pid $script:app.Id))
    }
    foreach ($node in $roots) {
        $found = $node.FindAll($scope, [Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.AutomationId -like "$Prefix*" } | Select-Object -First 1
        if ($found) { return $found }
    }
}
function Show-QueueAction([string]$Id) {
    if (Visible $Id) { return }
    $scroll = (UI WorkspaceQueueScroll).GetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern)
    if ($scroll.Current.VerticallyScrollable) {
        $scroll.SetScrollPercent([Windows.Automation.ScrollPattern]::NoScroll, 100)
    }
    Wait-For { Visible $Id } "visible queue action $Id"
}
function Sha([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
function Remote-Sha([string]$Container, [string]$Path) {
    $value = (& $docker exec $Container sha256sum $Path 2>$null | Out-String).Trim()
    if ($value -match '^([a-f0-9]{64})') { return $Matches[1] }
}
function Verify-Copy([string]$Name, [string]$Expected) {
    $file = "/tmp/$Name"
    Assert-Workspace ((Remote-Sha $containerA $file) -eq $Expected) "Wrong SHA-256 on alpha for $file"
    & $docker exec $containerB test ! -e $file
    Assert-Workspace ($LASTEXITCODE -eq 0) "Unexpected file on beta: $file"
}


try {
    Invoke-Docker @('image','inspect','agent2ssh-windows-sshd:local') | Out-Null
    $portA, $portB, $daemonPort, $proxyPort, $controlPort = 1..5 | ForEach-Object { New-Port }
    $daemonAddress = "127.0.0.1:$daemonPort"
    $proxyAddress = "127.0.0.1:$proxyPort"
    $daemonEnvironment = @{
        AGENT2SSH_CONFIG_DIR = $config; AGENT2SSH_LAYOUT_DIR = $layout
        AGENT2SSH_DAEMON_ADDR = $daemonAddress; HOME = $data; USERPROFILE = $data
    }
    $appEnvironment = $daemonEnvironment.Clone()
    $appEnvironment.AGENT2SSH_DAEMON_ADDR = $proxyAddress
    '{"schema_version":1,"hosts":[]}' | Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
    '{"Version":1,"Standard":{"SidebarWidth":250,"FileHeight":0.60,"EdgePeek":false}}' |
        Set-Content -LiteralPath $layoutFile -Encoding utf8
    @"
[[policies]]
name = "B4 workspace isolated approval"
hosts = ["b4-alpha","b4-beta"]
command_pattern = "*B4APPROVAL*"
requires_approval = true
ttl_secs = 45
"@ | Set-Content -LiteralPath (Join-Path $config 'approval_policies.toml') -Encoding utf8

    Daemon start
    $daemonStarted = $true
    Wait-For { try { (Api health).pid -gt 0 } catch { $false } } 'isolated daemon'
    $token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
    $proxy = Start-Isolated $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),
        '--listen',"$proxyPort",'--upstream',$daemonAddress,'--control',"$controlPort",'--semantic-trace') @{}
    Wait-For { try { $null -ne (Invoke-RestMethod "http://$proxyAddress/health" -NoProxy -TimeoutSec 2) } catch { $false } } 'fixture proxy'

    Rule-Hosts respond 503
    Open-App
    Wait-For { (Label WorkspaceWelcomeTitle) -eq '无法读取主机' } 'host-list failure'
    Assert-Workspace (!(Visible WorkspaceAddHost)) 'Host-list failure exposed first-use actions'
    Rule-Hosts delay -Seconds 3
    Click WorkspaceRetry
    Wait-For { (Label WorkspaceWelcomeTitle) -eq '正在读取主机…' } 'loading presentation'
    Assert-Workspace (!(Visible WorkspaceAddHost)) 'Loading exposed first-use actions'
    Wait-For { (Visible WorkspaceAddHost) -and (Visible WorkspaceImport) } 'confirmed empty inventory'
    $hostsBefore = Sha (Join-Path $config 'hosts.json')
    Click WorkspaceAddHost
    Wait-For { Visible HostAliasInput } 'real host form'
    Set-Value HostAliasInput 'cancelled-b4-host'
    Dialog '取消'
    Click ManagementDialogDiscardDraft
    Click WorkspaceImport
    Wait-For { (Visible WorkspaceImportOpenSsh) -and (Visible WorkspaceImportNetcatty) } 'both first-use import routes'
    Click WorkspaceImportOpenSsh
    Wait-For { Visible HostImportPath } 'real OpenSSH import form'
    Dialog '取消'
    Click WorkspaceImport
    Click WorkspaceImportNetcatty
    Wait-For { Visible NetcattyPath } 'real Netcatty import form'
    Dialog '取消'
    Assert-Workspace (@(Api hosts).Count -eq 0 -and (Sha (Join-Path $config 'hosts.json')) -eq $hostsBefore) 'Cancelled onboarding changed hosts'
    Assert-Workspace (@(Proxy-Trace | Where-Object {
        ($_.path -eq '/hosts' -and $_.method -in 'POST','PUT','DELETE') -or $_.path -in '/hosts/import','/hosts/import-netcatty'
    }).Count -eq 0) 'Cancelled onboarding sent a host mutation'
    Pass 'Host-list failure, loading, empty onboarding and cancellation' @{ hosts_sha256 = $hostsBefore }

    $keyA = Join-Path $config 'client-a'
    $keyB = Join-Path $config 'client-b'
    $userA = Start-Sshd $containerA $portA a $keyA
    $userB = Start-Sshd $containerB $portB b $keyB
    $profiles = @(
        @{ name = 'b4-alpha'; host = '127.0.0.1'; port = $portA; user = $userA; key_path = $keyA; group = 'default' },
        @{ name = 'b4-beta'; host = '127.0.0.1'; port = $portB; user = $userB; key_path = $keyB; group = 'default' }
    )
    foreach ($hostEntry in $profiles) { Api hosts Put @{ intent = 'create'; host = $hostEntry } | Out-Null }
    Wait-For { (Visible WorkspaceRetry) -or (Visible WorkspaceAddHost) } 'workspace is available'
    Close-App
    Open-App
    Show-Hosts
    Wait-For { (Host-Row 'b4-alpha') -and (Host-Row 'b4-beta') } 'fixture hosts appeared'

    $preOverlay = Sha $layoutFile
    Resize-Window 830
    Wait-For { Visible Search } 'first narrow host overlay from the docked panel'
    Pointer-At $script:window.Current.BoundingRectangle .65 .5
    Wait-For { !(Visible Search) } 'host backdrop dismissal'
    Click HostsTab
    Wait-For { Visible Search } 'single click host reopening'
    Keys '{ESC}'
    Wait-For { !(Visible Search) } 'Esc closes host overlay'
    Click HostsTab
    Click ApprovalsTab
    Wait-For { (Visible CloseReviewSidebar) -and !(Visible Search) } 'approval replaces host overlay'
    Click HostsTab
    Wait-For { (Visible Search) -and !(Visible CloseReviewSidebar) } 'host replaces approval overlay'
    Keys '{ESC}'
    $postOverlay = Sha $layoutFile
    Assert-Workspace ($postOverlay -eq $preOverlay) 'Temporary overlays wrote preferences'
    Resize-Window 1100
    Wait-For { Visible Search } 'wide host panel restored'
    Mode 2 Compact
    Assert-Workspace (!(Visible Search)) 'Compact default sidebar'
    Mode 3 Focus
    Assert-Workspace (!(Visible Search)) 'Focus default sidebar'
    Copy-Item -LiteralPath $layoutFile -Destination (Join-Path $out 'layout-focus.json')
    Close-App
    Open-App
    Wait-For { (Label ModeName) -eq '专注' } 'persisted focus after restart'
    Click ExitFocus
    Wait-For { (Label ModeName) -eq '紧凑' } 'focus returns to compact'
    Mode 1 Standard
    Wait-For { Visible Search } 'standard dock restored'
    Pass 'Narrow backdrop, Esc, one-click reopening, mutual exclusion and three-mode restart' @{
        before_sha256 = $preOverlay; after_sha256 = $postOverlay; last_mode = 'Focus'; focus_source = 'Compact'
    }

    Set-Value Search 'does-not-match-either-host'
    Wait-For { !(Host-Row 'b4-alpha') -and !(Host-Row 'b4-beta') } 'search-empty state'
    Assert-Workspace (!(Visible WorkspaceAddHost)) 'Filtered inventory exposed first-use actions'
    Set-Value Search ''
    Wait-For { Host-Row 'b4-alpha' } 'alpha row after clearing search'
    (Host-Row 'b4-alpha').GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Click OpenHost
    $ptyA = Pty-Id 'b4-alpha'
    Show-Hosts
    Pointer-At (Host-Row 'b4-beta').Current.BoundingRectangle .45 .5 -Right
    Click SidebarContextRight
    $ptyB = Pty-Id 'b4-beta'
    Assert-Workspace ($ptyA -ne $ptyB -and !(UI TerminalSessionTab2)) 'Expected two PTYs in one split tab'
    $wideB = Check-Stty $containerB 'wide-b'
    Resize-Window 830
    Keys '{ESC}'
    $before = (UI TerminalPaneView2).Current.BoundingRectangle
    Click HostsTab
    Assert-Workspace (Host-Row 'b4-beta') 'The narrow overlay clipped host rows'
    $during = (UI TerminalPaneView2).Current.BoundingRectangle
    Assert-Workspace ([Math]::Abs($before.Width - $during.Width) -le 1 -and
        [Math]::Abs($before.Height - $during.Height) -le 1) 'Overlay resized the live pane'
    Keys '{ESC}'
    $narrowB = Check-Stty $containerB 'narrow-b'
    $approval = Api tasks Post @{ host = 'b4-beta'; command = "echo B4APPROVAL > /tmp/$tag-approved"; timeout_secs = 20 }
    Wait-For { (Label ApprovalsTab) -like '审批 (1)*' } 'real pending approval'
    Assert-Workspace (!(Visible CloseReviewSidebar) -and (Label FocusLabel) -eq '终端已聚焦') 'Approval stole narrow PTY focus'
    $pending = @(Api approvals | Where-Object { $_.status -eq 'pending' -and $_.command -like '*B4APPROVAL*' })
    Assert-Workspace ($pending.Count -eq 1) 'Expected exactly one approval'
    Api "approvals/$($pending[0].id)/reject" Post | Out-Null
    & $docker exec $containerB test ! -e "/tmp/$tag-approved"
    Assert-Workspace ($LASTEXITCODE -eq 0) 'Denied approval created a remote file'
    Resize-Window 1100
    Click TerminalPaneSelect1
    Assert-Workspace ((Pty-Id 'b4-alpha') -eq $ptyA) 'Resize replaced the original PTY'
    $wideA = Check-Stty $containerA 'wide-a'
    Pass 'Two live split panes, filtered inventory, approval focus and remote PTY dimensions' @{
        pty_a = $ptyA; pty_b = $ptyB; stty_a = $wideA; stty_wide_b = $wideB; stty_narrow_b = $narrowB
        approval_id = $pending[0].id; approval_task = $approval.id
    }

    $serialFile = "$tag-serial.bin"
    $managedFile = "$tag-managed.bin"
    # At 192 KiB/s this takes longer than the metadata timeout. Verify both transfer
    # channels can read the staged file back after resuming under the same throttle.
    foreach ($name in $serialFile,$managedFile) {
        $payload = [byte[]]::new(4MB)
        [Random]::new(2026).NextBytes($payload)
        [IO.File]::WriteAllBytes((Join-Path $data $name), $payload)
    }
    Ensure-Files
    Navigate Local $data
    Navigate Remote '/tmp'
    Select-File $serialFile
    Click FileUpload
    Click FilesToggle
    Click TerminalPaneSelect2
    Assert-Workspace (!(Visible FileRemotePath)) 'Pane switch reopened hidden files'
    Open-WorkspaceQueue
    Wait-For { By-Prefix (UI WorkspaceTransferQueue) 'WorkspaceSerialDetail_' } 'hidden serial transfer'
    $serialCard = By-Prefix (UI WorkspaceTransferQueue) 'WorkspaceSerialDetail_'
    $serialBatch = $serialCard.Current.AutomationId -replace '^WorkspaceSerialDetail_', ''
    $serialDetail = "WorkspaceSerialDetail_$serialBatch"
    Wait-For { (Label $serialDetail) -like '*daemon 已接收*' } 'confirmed serial acceptance'
    Assert-Workspace ((Label $serialDetail) -like "*$ptyA*" -and (Label $serialDetail) -like "*$serialFile*") 'Serial queue changed origin or target'
    Assert-Workspace ((Label $serialDetail) -match '传输 ID ([a-f0-9-]{36})') 'Serial transfer ID missing'
    $serialId = $Matches[1]
    Wait-For {
        try { (Api "sftp/terminal/$ptyA/transfers/$serialId").bytes -gt 131072 } catch { $false }
    } 'serial byte progress before cancel'
    Click "WorkspaceSerialCancel_$serialBatch"
    Wait-For { (Visible "WorkspaceSerialContinue_$serialBatch") -and (UI "WorkspaceSerialContinue_$serialBatch").Current.IsEnabled } 'serial resumable after cancellation'
    Click "WorkspaceSerialContinue_$serialBatch"
    Wait-For { (Label $serialDetail) -like '*续传偏移*' } 'visible serial resume offset' 35
    Assert-Workspace ((Label $serialDetail) -like "*$serialId*") 'Serial continued under a different transfer ID'
    Click "WorkspaceSerialLocate_$serialBatch"
    Assert-Workspace ((Pty-Id 'b4-alpha') -eq $ptyA) 'Locate selected a different serial pane'
    $serialSha = Sha (Join-Path $data $serialFile)
    Wait-For { (Remote-Sha $containerA "/tmp/$serialFile") -eq $serialSha } 'serial completion' 90
    Verify-Copy $serialFile $serialSha
    Pass 'Hidden serial transfer, original ID after pause and continuation, exact locate and SHA-256' @{
        pane = $ptyA; batch_id = $serialBatch; transfer_id = $serialId; sha256 = $serialSha
    }

    Ensure-Files
    Select-File $managedFile
    $toggle = (UI FileParallelMode).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
    if ($toggle.Current.ToggleState -ne [Windows.Automation.ToggleState]::On) { $toggle.Toggle() }
    Click FileUpload
    Wait-For { Visible ManagedBatchSummary } 'managed batch preview'
    Dialog '开始批次'
    Click FilesToggle
    Click TerminalPaneSelect2
    Open-WorkspaceQueue
    Wait-For { By-Prefix (UI WorkspaceTransferQueue) 'WorkspaceManagedDetail_' } 'hidden managed batch'
    $managedCard = By-Prefix (UI WorkspaceTransferQueue) 'WorkspaceManagedDetail_'
    $managedBatch = $managedCard.Current.AutomationId -replace '^WorkspaceManagedDetail_', ''
    Assert-Workspace ($managedCard.Current.Name -like "*$ptyA*" -and $managedCard.Current.Name -like '*b4-alpha*') 'Managed detail lost origin or target'
    Show-QueueAction "WorkspaceManagedLocate_$managedBatch"
    Click "WorkspaceManagedLocate_$managedBatch"
    Wait-For { Visible "BatchSummary_$managedBatch" } 'exact managed detail'
    $row = $script:window.FindAll($scope,[Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.AutomationId -match '^BatchRow_[a-f0-9-]{36}$' -and
            $_.Current.HelpText -like "*|batch_id=$managedBatch|*" } | Select-Object -First 1
    Assert-Workspace ($null -ne $row) 'No managed file row belonging to the selected batch'
    $managedId = $row.Current.AutomationId -replace '^BatchRow_', ''
    Wait-For { try { (Api "transfers/$managedId").bytes -gt 131072 } catch { $false } } 'managed receipt and progress'
    Click "BatchPause_$managedBatch"
    Wait-For { (Api "transfers/$managedId").status -eq 'paused' } 'managed paused' 35
    Click "BatchContinue_$managedBatch"
    Wait-For {
        $receipt = Api "transfers/$managedId"
        if ($receipt.status -eq 'failed') { throw "Managed transfer failed at $($receipt.bytes) bytes: $($receipt.error)" }
        $receipt.status -eq 'succeeded'
    } 'managed original transfer succeeded' 90
    $managedStatus = Api "transfers/$managedId"
    $managedSha = Sha (Join-Path $data $managedFile)
    Verify-Copy $managedFile $managedSha
    Assert-Workspace ($managedStatus.transfer_id -eq $managedId -and $managedStatus.resumed_from -gt 0) 'Managed completion lacks original ID or resume offset'
    Click TerminalTab
    Click TerminalPaneSelect1
    Click TerminalPaneClose1
    Click PrimaryButton
    Wait-For { !(Visible TerminalPaneView1) -and (Visible TerminalPaneView2) } 'closed only original pane'
    Open-WorkspaceQueue
    Wait-For { (Label $serialDetail) -like '*原窗格或会话已关闭*' } 'closed original pane visible in queue'
    Assert-Workspace (!(UI "WorkspaceSerialLocate_$serialBatch").Current.IsEnabled) 'Closed target can still be redirected'
    Pass 'Hidden managed batch, exact details, pause and continue original ID, SHA-256 and closed origin' @{
        pane = $ptyA; batch_id = $managedBatch; transfer_id = $managedId
        sha256 = $managedSha; resumed_from = $managedStatus.resumed_from
    }
    Keys '{ESC}'
    Copy-Item -LiteralPath $layoutFile -Destination (Join-Path $out 'layout-final.json')
    Close-App
}
catch {
    $failure = $_.Exception.Message + [Environment]::NewLine + $_.ScriptStackTrace
    Write-Host "FAIL $failure"
}
finally {
    try { Close-App -PermitKill } catch { Write-Host "App cleanup: $_" }
    if ($proxy -and !$proxy.HasExited) {
        try { @(Proxy-Trace) | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $out 'proxy-requests.json') -Encoding utf8 }
        catch { Write-Host "Relay trace unavailable: $_" }
        $proxy.Kill()
        [void]$proxy.WaitForExit(5000)
        $proxy.Dispose()
    }
    if ($daemonStarted) { try { Daemon stop } catch { Write-Host "Daemon cleanup: $_" } }
    foreach ($container in $containers) { & $docker rm -f $container *> $null }
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $resolved = (Resolve-Path -LiteralPath $tempDir).Path
    if ($resolved.StartsWith($tempRoot,[StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved) -like 'agent2ssh-b4-workspace-*') {
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($dpiBefore -ne [IntPtr]::Zero) { [void][B4WorkspaceInput]::SetThreadDpiAwarenessContext($dpiBefore) }
}
[ordered]@{
    package = $pkg
    app_sha256 = Sha $exe
    cli_sha256 = Sha $cli
    daemon_sha256 = Sha $daemonExe
    passed = $checks.ToArray()
    finished_at = (Get-Date).ToString('o')
    failure = $failure
} | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $out 'ui-result.json') -Encoding utf8
if ($failure) { exit 1 }
