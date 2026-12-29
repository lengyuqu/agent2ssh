#requires -Version 7.3
<#
.SYNOPSIS
    Verifies the WinUI read-only file preview on an interactive desktop with isolated OpenSSH.
.EXAMPLE
    pwsh -STA -File .\scripts\review-b6-preview.ps1 -Package C:\packages\Agent2SSH -OutputDirectory C:\evidence\b6-preview
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Run with pwsh -STA.' }
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
[Console]::OutputEncoding = [Text.UTF8Encoding]::new()
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class B6PreviewInput
{
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] private static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    public static void Key(byte vk, bool down) => keybd_event(vk, 0, down ? 0u : 2u, UIntPtr.Zero);
}
'@
$pkg = (Resolve-Path -LiteralPath $Package).Path
$exe = Join-Path $pkg 'Agent2SSHNative.exe'
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
$daemon = Join-Path $pkg 'tools\agent2ssh-daemon.exe'
foreach ($binary in @($exe, $cli, $daemon)) {
    if (!(Test-Path -LiteralPath $binary -PathType Leaf)) { throw "Missing package binary: $binary" }
}
$docker = (Get-Command docker.exe).Source
$python = (Get-Command python).Source
& $docker image inspect agent2ssh-windows-sshd:local *> $null
if ($LASTEXITCODE -ne 0) { throw 'Missing local Docker image agent2ssh-windows-sshd:local' }
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $pkg) "b6-preview-$(Get-Date -Format 'yyyyMMdd-HHmmss')" }
$outDir = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$testRoot = [IO.Directory]::CreateTempSubdirectory('a2s-b6-preview-').FullName
$cfg = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'layout')).FullName
$localRoot = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'local')).FullName
$hostHome = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'home')).FullName
$tables = [System.Windows.Automation.TreeScope]::Descendants
$checks = [Collections.Generic.List[object]]::new()
$window = $script:app = $proxy = $failure = $clipboardBefore = $null
$script:hwnd = [IntPtr]::Zero
$clipboardSaved = $daemonStarted = $false
$mainName = 'same.py'
$remoteFolder = '/tmp/b6-preview'

function Pass([string]$Name, $Evidence = $null) {
    $checks.Add([ordered]@{ case = $Name; evidence = $Evidence })
    Write-Host "PASS $Name"
}
function Assert-View($Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}
function Wait-For([scriptblock]$Condition, [string]$Message, [int]$Seconds = 20) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $Condition) { return } }
        catch [System.Windows.Automation.ElementNotAvailableException] {}
        Start-Sleep -Milliseconds 120
    } while ($timer.Elapsed.TotalSeconds -lt $Seconds)
    throw $Message
}
function Get-FreePort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
. "$PSScriptRoot/review-settings-navigation.ps1"
function Get-ById([string]$Id, $Root = $window) {
    if (!$Root) { return $null }
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
    $found = $Root.FindFirst($tables, $condition)
    if ($found -or ![Object]::ReferenceEquals($Root, $window) -or !$script:app) { return $found }
    $owned = [System.Windows.Automation.AndCondition]::new($condition,
        [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $script:app.Id))
    [System.Windows.Automation.AutomationElement]::RootElement.FindFirst($tables, $owned)
}
function Label([string]$Id) {
    $node = Get-ById $Id
    if ($node) {
        if ($node.Current.HelpText) { return [string]$node.Current.HelpText }
        return [string]$node.Current.Name
    }
    return ''
}
function Invoke-Control([string]$Id) {
    Wait-For { ($n = Get-ById $Id) -and $n.Current.IsEnabled } "Unavailable button $Id"
    (Get-ById $Id).GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 260
}
function Set-Field([string]$Id, [string]$Value) {
    $node = Get-ById $Id
    Assert-View ($null -ne $node) "Missing field $Id"
    $node.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($Value)
    Start-Sleep -Milliseconds 160
}
function Navigate-Files([string]$Side, [string]$Path) {
    Wait-For { ($n = Get-ById "File$($Side)Path") -and $n.Current.IsEnabled } "$Side path unavailable"
    Set-Field "File$($Side)Path" $Path
    Invoke-Control "File$($Side)Go"
    Wait-For {
        ($n = Get-ById "File$($Side)Path") -and $n.Current.HelpText -ceq "当前目录 · $Path" -and
            $n.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -ceq $Path
    } "$Side listing did not settle at $Path"
}
function Ensure-Files {
    if (!($n = Get-ById FileRemotePath) -or $n.Current.IsOffscreen) { Invoke-Control FilesToggle }
    Wait-For { ($n = Get-ById FileRemotePath) -and !$n.Current.IsOffscreen } 'File panel did not open'
}
function Get-FileLabels([string]$ListId) {
    $list = Get-ById $ListId
    if (!$list) { return }
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'FileRowName')
    $list.FindAll($tables, $condition) |
        Where-Object { !$_.Current.IsOffscreen -and !$_.Current.BoundingRectangle.IsEmpty } |
        Sort-Object { $_.Current.BoundingRectangle.Y }
}
function Get-FileLabel([string]$ListId, [string]$Name) {
    Get-FileLabels $ListId | Where-Object { $_.Current.Name -ceq $Name } | Select-Object -First 1
}
function Get-FileSelection([string]$ListId, [string]$Name) {
    $row = Get-FileLabel $ListId $Name
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
    for ($i = 0; $row -and $i -lt 8; $i++) {
        $pattern = $null
        if ($row.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
            return $pattern
        }
        $row = $walker.GetParent($row)
    }
    return $null
}
function Select-Files([string]$ListId, [string[]]$Names) {
    for ($i = 0; $i -lt $Names.Count; $i++) {
        Wait-For { $null -ne (Get-FileSelection $ListId $Names[$i]) } "Missing visible file $($Names[$i]) in $ListId"
        $pattern = Get-FileSelection $ListId $Names[$i]
        if ($i -eq 0) { $pattern.Select() } else { $pattern.AddToSelection() }
        Start-Sleep -Milliseconds 160
    }
}
function Show-Foreground {
    [void][B6PreviewInput]::SetForegroundWindow($script:hwnd)
    Start-Sleep -Milliseconds 200
    if ([B6PreviewInput]::GetForegroundWindow() -ne $script:hwnd) {
        try { $window.SetFocus() } catch {}
    }
    Wait-For { [B6PreviewInput]::GetForegroundWindow() -eq $script:hwnd } 'Candidate window is not foreground' 5
}
function Open-Host([string]$Alias) {
    if ((Label HostsTab) -ne '主机侧栏已展开') { Invoke-Control HostsTab }
    Wait-For {
        ($hostList = Get-ById HostList) -and $null -ne @($hostList.FindAll(
            [System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -like "$Alias*" })[0]
    } "Host $Alias did not appear"
    $row = (Get-ById HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name -like "$Alias*" } | Select-Object -First 1
    $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Invoke-Control OpenHost
    Wait-For { (Label Bytes) -eq '已收到远端输出' } "Terminal $Alias did not receive SSH output" 30
    Ensure-Files
    Wait-For { (Label FileTarget) -like "*$Alias*" -and (Get-ById FileRemotePath).Current.IsEnabled } "$Alias file panel not ready"
}
function Set-TerminalTab([string]$Id, [string]$Alias) {
    $tab = Get-ById $Id
    Assert-View ($null -ne $tab) "Missing terminal tab $Id"
    $tab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-For { (Label FileTarget) -like "*$Alias*" } "Did not switch to $Alias" 6
}
function Toggle([string]$Id, [System.Windows.Automation.ToggleState]$State) {
    Wait-For { ($n = Get-ById $Id) -and $n.Current.IsEnabled } "Toggle $Id unavailable"
    $toggle = (Get-ById $Id).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($toggle.Current.ToggleState -ne $State) { $toggle.Toggle(); Start-Sleep -Milliseconds 240 }
    Assert-View ($toggle.Current.ToggleState -eq $State) "Could not change $Id"
}
function Text-Pattern([string]$Id) {
    $node = Get-ById $Id
    if (!$node -or $node.Current.IsOffscreen) { return $null }
    $pattern = $null
    if ($node.TryGetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern, [ref]$pattern)) { return $pattern }
    return $null
}
function Read-Color($Text, [string]$Fragment) {
    if (!$Text) { return $null }
    $range = $Text.DocumentRange.FindText($Fragment, $false, $false)
    if (!$range) { return $null }
    $value = $range.GetAttributeValue([System.Windows.Automation.TextPattern]::ForegroundColorAttribute)
    if ($value -is [int]) { return $value }
    return $null
}
function Docker-Checked([string[]]$Arguments) {
    $output = & $docker @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Docker $($Arguments[0]) failed: $output" }
    return $output
}
function Start-Sshd([string]$Container, [int]$Port, [string]$Side, [string]$Key) {
    $log = Join-Path $testRoot "$Container.out"
    $stderr = Join-Path $testRoot "$Container.err"
    $args = @('run', '--rm', '-i', '--name', $Container, '--publish', ('127.0.0.1:{0}:{0}' -f $Port),
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0', 'agent2ssh-windows-sshd:local', "$Port", '/tmp/fixture-client', 'sftp', $Side)
    $proc = Start-Process -FilePath $docker -ArgumentList $args -PassThru -WindowStyle Hidden -RedirectStandardOutput $log -RedirectStandardError $stderr
    Wait-For { !$proc.HasExited -and (Test-Path -LiteralPath $log) -and (Get-Content -LiteralPath $log -TotalCount 1) -match '^READY .+' } "OpenSSH fixture $Container did not start" 40
    Docker-Checked @('cp', ('{0}:/tmp/fixture-client' -f $Container), $Key) | Out-Null
    return ((Get-Content -LiteralPath $log -TotalCount 1) -replace '^READY ', '')
}
function Seed-Remote([string]$Container, [string]$Path, [hashtable]$Entries) {
    # Create the test data as the SFTP user. Files copied by docker cp would belong to root.
    $payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($Entries | ConvertTo-Json -Compress)))
    $seed = @'
import base64,json,pathlib,sys
root=pathlib.Path(sys.argv[1])
root.mkdir(parents=True,exist_ok=True)
for name,value in json.loads(base64.b64decode(sys.argv[2])).items():
    target=root/name
    target.parent.mkdir(parents=True,exist_ok=True)
    target.write_bytes(value.encode("utf-8"))
'@
    Docker-Checked @('exec', '-u', 'fixture', $Container, 'python3', '-c', $seed, $Path, $payload) | Out-Null
}
function Remote-Hash([string]$Container, [string]$Path) {
    $text = (& $docker exec -u fixture $Container sha256sum -- $Path 2>$null | Out-String).Trim()
    if ($text -match '^([a-f0-9]{64})') { return $Matches[1] }
    return $null
}
function Local-Hash([string]$Path) {
    if (Test-Path -LiteralPath $Path -PathType Leaf) {
        return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    return $null
}
function Proxy-Control($Body) {
    Invoke-RestMethod -Uri "http://127.0.0.1:$proxyCtrlPort/control" -NoProxy -Method Post -TimeoutSec 6 -ContentType 'application/json' -Body ($Body | ConvertTo-Json -Depth 8 -Compress)
}
function Start-IsolatedProcess([string]$File, [string[]]$Arguments, [string]$Working, [hashtable]$Environment, [bool]$Hidden) {
    $info = [Diagnostics.ProcessStartInfo]::new($File)
    $info.WorkingDirectory = $Working
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $Hidden
    foreach ($argument in $Arguments) { [void]$info.ArgumentList.Add($argument) }
    foreach ($key in $Environment.Keys) { $info.Environment[$key] = [string]$Environment[$key] }
    return [Diagnostics.Process]::Start($info)
}
function Health([string]$Address) {
    try { Invoke-RestMethod "http://$Address/health" -NoProxy -TimeoutSec 2 } catch { $null }
}

function Key([byte]$Code, [byte]$Modifier = 0) {
    Assert-View ([B6PreviewInput]::GetForegroundWindow() -eq $script:hwnd) 'Keyboard requires the candidate window in foreground'
    if ($Modifier) { [B6PreviewInput]::Key($Modifier, $true) }
    try {
        [B6PreviewInput]::Key($Code, $true)
        [B6PreviewInput]::Key($Code, $false)
    }
    finally { if ($Modifier) { [B6PreviewInput]::Key($Modifier, $false) } }
}
function Visible([string]$Id) { ($node = Get-ById $Id) -and !$node.Current.IsOffscreen }
function Preview([string]$Side, [string]$Name = $mainName) {
    $listId = "File$($Side)List"
    # Re-select to mark the active side even if both lists have an existing selection.
    if (($target = Get-FileSelection $listId $Name) -and $target.Current.IsSelected) { $target.RemoveFromSelection() }
    Select-Files $listId @($Name)
    Invoke-Control FileMore
    Invoke-Control PreviewRemoteFile
    Wait-For { (Label FilePreviewTitle) -ceq $Name } "Wrong preview for $Side / $Name"
}
function Close-Preview {
    Invoke-Control FilePreviewClose
    Wait-For { !(Visible FilePreviewClose) } 'Preview did not close'
}
function Fragment([string]$Text) {
    if ($view = Text-Pattern FilePreviewText) { $view.DocumentRange.FindText($Text, $false, $false) }
}
function Visible-Rect([string]$Text) {
    if ($part = Fragment $Text) {
        $bounds = (Get-ById FilePreviewText).Current.BoundingRectangle
        try {
            $part.GetBoundingRectangles() | Where-Object { $_.IntersectsWith($bounds) } | Select-Object -First 1
        } catch {
            $cause = $_.Exception.GetBaseException()
            if ($cause -isnot [System.Windows.Automation.ElementNotAvailableException] -and
                $cause.HResult -ne -2147418113) { throw }
            # WinUI RichEdit can report E_UNEXPECTED for an off-screen range.
            # A positive visibility check must still return a real rectangle.
            return $null
        }
    }
}
function Query([string]$Text, [string]$Count) {
    Set-Field FilePreviewFindField $Text
    Wait-For { (Label FilePreviewFindCount) -ceq $Count } 'Preview match count did not update'
}
function Copy-Selection($Range) {
    (Get-ById FilePreviewText).SetFocus()
    if ($Range) { $Range.Select() }
    Start-Sleep -Milliseconds 150
    # Establish the sentinel after the previous asynchronous copy settled. A
    # clipboard change after Ctrl+C must never be masked by writing it again.
    Wait-For { (Label FilePreviewNote) -notlike '正在按复制脱敏*' } 'Previous copy not finished'
    # Windows clipboard synchronization can change the sequence after SetText.
    # Hold the sentinel for a full synchronization interval before pressing Ctrl+C.
    Wait-For {
        [Windows.Forms.Clipboard]::SetText('b6-preview clipboard sentinel')
        Start-Sleep -Milliseconds 1550
        [Windows.Forms.Clipboard]::GetText() -ceq 'b6-preview clipboard sentinel'
    } 'Clipboard sentinel changed before copy' 8
    Key 0x43 0x11
}
function Expect-Clipboard([string]$Expected) {
    Wait-For {
        try { [Windows.Forms.Clipboard]::GetText() -ceq $Expected }
        catch [System.Runtime.InteropServices.ExternalException] { $false }
    } 'Clipboard text differed from expected fixture' 8
}
function Login-Count([string]$Container) {
    [int]((Docker-Checked @('exec', '-u', 'fixture', $Container, 'bash', '/tmp/a2s-sftp-login-count')) -join '').Trim()
}
function Trace { (Invoke-RestMethod "http://127.0.0.1:$proxyCtrlPort/stats" -NoProxy -TimeoutSec 6).requests }
function Read-Trace { Trace | Where-Object semantic -EQ read }
function Set-Fault([string]$Path, [hashtable]$Rule) {
    Proxy-Control @{ op='set'; rules=@{ $Path = $Rule } } | Out-Null
}

$runId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$containerA = "a2s-b6-preview-$runId-a"
$containerB = "a2s-b6-preview-$runId-b"
$portA, $portB, $daemonPort, $proxyPort, $proxyCtrlPort = 1..5 | ForEach-Object { Get-FreePort }
$realAddr = "127.0.0.1:$daemonPort"
$proxyAddr = "127.0.0.1:$proxyPort"
$daemonEnvironment = @{
    AGENT2SSH_CONFIG_DIR = $cfg; AGENT2SSH_DAEMON_ADDR = $realAddr; AGENT2SSH_LAYOUT_DIR = $layout
    HOME = $hostHome; USERPROFILE = $hostHome
}

try {
    $crlf = [string][char]13 + [char]10
    $lf = [string][char]10
    $combining = [char]0x301
    $localText = "def LOCAL_ONLY():$crlf    return '甲🔧 cafe$combining'$lf"
    # The first literal "def" must be the Python keyword, not part of the comment filler.
    $remoteA = '# WRAP_BEGIN ' + ('0123456789 ' * 88) + "WRAP_END$crlf" +
        "def start_find():  # [CAFÉ.*] TOP$crlf" + ("# middle$crlf" * 82) +
        "def end_find():  # [cafe$combining.*] BOTTOM$lf    return 'A2SPREVIEW-12345'$lf"
    $remoteB = "def REMOTE_B_ONLY():$crlf    return 'different pane'$crlf"
    [IO.File]::WriteAllText((Join-Path $localRoot $mainName), $localText)
    [IO.File]::WriteAllBytes((Join-Path $localRoot 'binary.dat'), [byte[]]@(121, 0, 7))
    [IO.File]::WriteAllBytes((Join-Path $localRoot 'large.txt'), [byte[]]::new(1048577))
    $localHash = Local-Hash (Join-Path $localRoot $mainName)
    $keyA, $keyB = (Join-Path $cfg 'client-a'), (Join-Path $cfg 'client-b')
    $userA = Start-Sshd $containerA $portA a $keyA
    $userB = Start-Sshd $containerB $portB b $keyB
    Seed-Remote $containerA $remoteFolder @{ $mainName = $remoteA }
    Seed-Remote $containerB $remoteFolder @{ $mainName = $remoteB }
    $remotePath = "$remoteFolder/$mainName"
    $hashA, $hashB = (Remote-Hash $containerA $remotePath), (Remote-Hash $containerB $remotePath)
    @{ schema_version = 1; hosts = @(
        @{ name='b6-preview-a'; host='127.0.0.1'; port=$portA; user=$userA; key_path=$keyA; group='default' },
        @{ name='b6-preview-b'; host='127.0.0.1'; port=$portB; user=$userB; key_path=$keyB; group='default' }
    ) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8
    '[{"pattern":"A2SPREVIEW-[0-9]+","replacement":"[REDACTED:preview]"}]' |
        Set-Content -LiteralPath (Join-Path $cfg 'copy_redact_rules.json') -Encoding utf8
    '{"Version":1,"Standard":{"FileHeight":0.60}}' |
        Set-Content -LiteralPath (Join-Path $layout 'layout.json') -Encoding utf8

    $launcher = Start-IsolatedProcess $cli @('daemon','start') (Split-Path -Parent $cli) $daemonEnvironment $true
    Assert-View ($launcher.WaitForExit(20000) -and $launcher.ExitCode -eq 0) 'Isolated daemon start failed'
    $daemonStarted = $true
    Wait-For { $null -ne (Health $realAddr) } 'Isolated daemon health unavailable'
    $health = Health $realAddr
    $reportedConfig = $health.config_dir -replace '^\\\\\?\\',''
    Assert-View ([IO.Path]::GetFullPath($reportedConfig) -eq $cfg -and $health.capabilities -contains 'redact.clipboard' -and
        $health.capabilities -contains 'sftp.terminal.read' -and $health.capabilities -contains 'sftp.terminal.advanced') 'Wrong daemon config or missing fixture capabilities'
    $proxy = Start-IsolatedProcess $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$proxyPort",
        '--upstream', $realAddr, '--control', "$proxyCtrlPort", '--semantic-trace') $testRoot @{} $true
    Wait-For { $null -ne (Health $proxyAddr) } 'Fixture proxy unavailable'
    $appEnvironment = $daemonEnvironment.Clone()
    $appEnvironment.AGENT2SSH_DAEMON_ADDR = $proxyAddr
    $script:app = Start-IsolatedProcess $exe @() $pkg $appEnvironment $false
    Wait-For {
        $script:app.Refresh()
        if ($script:app.HasExited) { throw "Candidate exited with $($script:app.ExitCode)" }
        $script:hwnd = $script:app.MainWindowHandle
        $script:hwnd -ne [IntPtr]::Zero
    } 'No candidate application window'
    $window = [System.Windows.Automation.AutomationElement]::FromHandle($script:hwnd)
    Wait-For { (Label WorkspaceWelcomeTitle) } 'WinUI did not initialize'
    $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Maximized)
    Show-Foreground
    Invoke-Control TopMenuTerminal
    Invoke-Control OpenOfflineDemo
    # Maximize completes asynchronously. Confirm the terminal is actually
    # focused before sending one Ctrl+F, without repeating the chord.
    Wait-For {
        $entry = Get-ById Input
        if (!$entry -or !$entry.Current.IsEnabled) { return $false }
        if (!$entry.Current.HasKeyboardFocus) { $entry.SetFocus(); return $false }
        return (Get-ById FocusLabel).Current.Name -eq '终端已聚焦'
    } 'Terminal did not receive keyboard focus after maximize'
    Key 0x46 0x11
    Wait-For { (Get-ById Bytes).Current.Name -eq '06' } 'Ctrl+F outside preview did not reach the terminal'
    Pass 'terminal keeps Ctrl+F outside preview'

    $clipboardBefore = [Windows.Forms.Clipboard]::GetDataObject()
    $clipboardSaved = $true
    Open-Host b6-preview-a
    Navigate-Files Local $localRoot
    Navigate-Files Remote $remoteFolder
    Preview Remote
    Wait-For { (Label FilePreviewMeta) -like '*Python*' -and (Fragment WRAP_BEGIN) } 'Remote preview did not display'
    $readCount = @(Read-Trace).Count
    $loginA = Login-Count $containerA
    Assert-View ($readCount -eq 1 -and $loginA -eq 1) 'Preview opened more than one read or SSH login'
    Wait-For {
        $view = Text-Pattern FilePreviewText
        $keyword = Read-Color $view 'def'
        $comment = Read-Color $view 'WRAP_BEGIN'
        $null -ne $keyword -and $null -ne $comment -and $keyword -ne $comment
    } 'Python syntax colors did not render'
    # RichEdit must preserve distinct token colors after it applies its theme defaults.
    Open-ReviewSettingsPage $window '主题' 'Page_appearance'
    $picker = Wait-ReviewSettingsControl $window SettingsTerminalPalette
    $expand = $picker.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $previousKeyword = $null
    foreach ($paletteName in '浅色', 'Dracula') {
        $expand.Expand()
        $matchName = [Windows.Automation.PropertyCondition]::new(
            [Windows.Automation.AutomationElement]::NameProperty, $paletteName)
        Wait-For { $picker.FindFirst($tables, $matchName) } "Missing palette $paletteName"
        $picker.FindFirst($tables, $matchName).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
        if ($expand.Current.ExpandCollapseState -eq 'Expanded') { $expand.Collapse() }
        Wait-For {
            $text = Text-Pattern FilePreviewText
            $ink = Read-Color $text 'def'
            $comment = Read-Color $text 'WRAP_BEGIN'
            $null -ne $ink -and $null -ne $comment -and $ink -ne $comment -and $ink -ne $previousKeyword
        } "Preview did not recolor in $paletteName"
        $previousKeyword = Read-Color (Text-Pattern FilePreviewText) 'def'
    }
    Close-ReviewSettings $window
    Show-Foreground
    Assert-View (@(Read-Trace).Count -eq $readCount) 'Theme change read the remote file again'
    Pass 'Preview preserved syntax colors across terminal palette changes without another SFTP read'
    Toggle FilePreviewWrap Off
    Wait-For { (Visible-Rect WRAP_BEGIN) -and !(Visible-Rect WRAP_END) } 'Long line starts already wrapped or horizontally scrolled'
    (Get-ById FilePreviewText).SetFocus()
    (Fragment WRAP_BEGIN).Select()
    Toggle FilePreviewWrap On
    Wait-For {
        ($begin = Visible-Rect WRAP_BEGIN) -and ($end = Visible-Rect WRAP_END) -and $end.Y -gt $begin.Y
    } 'Long logical line did not occupy distinct screen rows after wrap'
    $wrapDistance = [Math]::Round((Visible-Rect WRAP_END).Y - (Visible-Rect WRAP_BEGIN).Y, 1)
    $view = Text-Pattern FilePreviewText
    Assert-View ((Read-Color $view 'def') -ne (Read-Color $view 'WRAP_BEGIN')) 'Wrapping removed syntax colors'
    Toggle FilePreviewWrap Off
    Wait-For { (Visible-Rect WRAP_BEGIN) -and !(Visible-Rect WRAP_END) } 'Disabling wrap did not restore long-line layout'

    (Get-ById FilePreviewText).SetFocus()
    Key 0x46 0x11
    Wait-For { (Visible FilePreviewFindField) -and (Get-ById FilePreviewFindField).Current.HasKeyboardFocus } 'Ctrl+F did not focus preview search'
    Query '不存在' '无匹配项'
    Assert-View (!(Get-ById FilePreviewFindPrevious).Current.IsEnabled -and !(Get-ById FilePreviewFindNext).Current.IsEnabled) 'No-match navigation still enabled'
    $queryField = (Get-ById FilePreviewFindField).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
    $queryField.SetValue('middle')
    $queryField.SetValue(' [café.*] ')
    Wait-For { (Label FilePreviewFindCount) -ceq '第 1 项，共 2 项' -and (Visible-Rect start_find) } 'Rapid literal query did not reveal the first match'
    Key 0x0D
    Wait-For { (Label FilePreviewFindCount) -ceq '第 2 项，共 2 项' -and (Visible-Rect end_find) -and !(Visible-Rect start_find) } 'Enter did not scroll to the next match'
    Key 0x0D
    Wait-For { (Label FilePreviewFindCount) -ceq '第 1 项，共 2 项' -and (Visible-Rect start_find) } 'Next did not wrap to the first result'
    Key 0x0D 0x10
    Wait-For { (Label FilePreviewFindCount) -ceq '第 2 项，共 2 项' } 'Shift+Enter did not wrap to the last result'
    Invoke-Control FilePreviewFindNext
    Wait-For { (Label FilePreviewFindCount) -ceq '第 1 项，共 2 项' } 'Next button did not advance'
    Invoke-Control FilePreviewFindPrevious
    Wait-For { (Label FilePreviewFindCount) -ceq '第 2 项，共 2 项' } 'Previous button did not advance'
    (Get-ById FilePreviewFindField).SetFocus()
    Key 0x1B
    Wait-For { !(Visible FilePreviewFindField) -and (Visible FilePreviewText) } 'First Esc did not close search only'
    $selected = @((Text-Pattern FilePreviewText).GetSelection() | ForEach-Object { $_.GetText(-1) })
    Assert-View ($selected.Count -eq 1 -and $selected[0] -ceq 'WRAP_BEGIN') 'Find or wrapping replaced the user selection'
    Copy-Selection $null
    Expect-Clipboard 'WRAP_BEGIN'
    Copy-Selection (Text-Pattern FilePreviewText).DocumentRange
    Expect-Clipboard ($remoteA.Replace('A2SPREVIEW-12345', '[REDACTED:preview]'))
    Assert-View (@(Read-Trace).Count -eq $readCount -and (Login-Count $containerA) -eq $loginA) 'Find, wrapping or copy downloaded the file again or reconnected'
    Pass 'literal Unicode search, cyclic shortcuts, visible scrolling, real wrapping, selection and redacted CRLF copy' @{
        wrapped_row_delta = $wrapDistance; sftp_reads = $readCount; ssh_logins = $loginA
    }

    Set-Fault '/redact/clipboard' @{ mode='respond'; status=500; method='POST'; exact=$true; body='{"message":"fixture failure"}' }
    Copy-Selection (Fragment WRAP_BEGIN)
    Wait-For { (Label FilePreviewNote) -like '*脱敏失败*' } 'Redaction failure was not reported'
    Expect-Clipboard 'b6-preview clipboard sentinel'
    Set-Fault '/redact/clipboard' @{ mode='delay'; seconds=4; times=1; method='POST'; exact=$true }
    Copy-Selection (Fragment WRAP_BEGIN)
    Wait-For { @(Trace | Where-Object { $_.path -eq '/redact/clipboard' -and $_.mode -eq 'delay' }).Count -eq 1 } 'Delayed redaction was not reached'
    Key 0x1B
    Wait-For { !(Visible FilePreviewClose) } 'Second Esc did not close preview'
    $path = (Get-ById FileRemotePath).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
    Assert-View ((Get-FileSelection FileRemoteList $mainName).Current.IsSelected -and $path -ceq $remoteFolder) 'Closing preview lost its directory selection'
    Preview Local
    Wait-For { (Fragment LOCAL_ONLY) } 'Local same-name preview did not replace remote'
    Start-Sleep -Seconds 5
    Expect-Clipboard 'b6-preview clipboard sentinel'
    Invoke-Control FilePreviewFind
    Query 'café' '第 1 项，共 1 项'
    Invoke-Control FilePreviewFindClose
    Copy-Selection (Text-Pattern FilePreviewText).DocumentRange
    Expect-Clipboard $localText
    Close-Preview
    Pass 'local copy preserves Unicode and mixed source newlines; failed or delayed redaction leaves clipboard intact'

    foreach ($case in @(@{ name='binary.dat'; note='*二进制*' }, @{ name='large.txt'; note='*超过 1 MiB*' })) {
        Preview Local $case.name
        Wait-For { (Label FilePreviewNote) -like $case.note } "Metadata-only state failed for $($case.name)"
        Assert-View (!(Visible FilePreviewText) -and !(Get-ById FilePreviewFind).Current.IsEnabled -and
            !(Get-ById FilePreviewWrap).Current.IsEnabled) 'Metadata-only preview retained text controls'
        (Get-ById FilePreviewClose).SetFocus()
        Key 0x46 0x11
        Assert-View (!(Visible FilePreviewFindField)) 'Ctrl+F opened an empty metadata-only search'
        Close-Preview
    }
    Pass 'binary and oversized metadata keep text tools unavailable'

    Open-Host b6-preview-b
    Navigate-Files Remote $remoteFolder
    Set-TerminalTab TerminalSessionTab1 b6-preview-a
    Set-Fault '/sftp/terminal/' @{ mode='delay'; seconds=4; times=1; operation='read'; method='POST' }
    Preview Remote
    Wait-For { @(Read-Trace | Where-Object mode -EQ delay).Count -eq 1 } 'Delayed SFTP read did not reach the proxy'
    Assert-View ((Label FilePreviewMeta) -like '*正在读取*') 'Delayed SFTP preview did not remain in loading state'
    Set-TerminalTab TerminalSessionTab2 b6-preview-b
    Preview Remote
    Wait-For { (Fragment REMOTE_B_ONLY) } 'Second pane did not show its same-name file'
    Invoke-Control FilePreviewFind
    Query 'REMOTE_B_ONLY' '第 1 项，共 1 项'
    Start-Sleep -Seconds 5
    Assert-View ((Label FilePreviewTitle) -ceq $mainName -and (Label FilePreviewFindCount) -ceq '第 1 项，共 1 项' -and
        (Fragment REMOTE_B_ONLY) -and !(Fragment WRAP_BEGIN)) 'Delayed first-pane content or count leaked into the active preview'
    Close-Preview
    Set-TerminalTab TerminalSessionTab1 b6-preview-a
    Assert-View ((Get-FileSelection FileRemoteList $mainName).Current.IsSelected -and
        (Get-ById FileAdvancedMenu).Current.IsEnabled) 'Pane switch lost file selection or advanced SFTP'
    Invoke-Control FileAdvancedMenu
    Invoke-Control FileAdvancedStat
    Wait-For { (Label FileAdvancedStat-0) -like "*$mainName*" } 'Advanced SFTP stat did not recover after preview'
    Pass 'late real SFTP read is isolated from another pane and advanced stat remains available'

    $requests = @(Trace)
    $countA, $countB = (Login-Count $containerA), (Login-Count $containerB)
    $websockets = @($requests | Where-Object semantic -EQ websocket).Count
    $sftpReads = @(Read-Trace).Count
    Assert-View ($sftpReads -eq 3 -and $websockets -eq 2 -and $countA -eq 1 -and $countB -eq 1 -and
        @($requests | Where-Object { $_.semantic -in 'mutation','prepare_chmod','commit_chmod' }).Count -eq 0 -and
        (Remote-Hash $containerA $remotePath) -eq $hashA -and (Remote-Hash $containerB $remotePath) -eq $hashB -and
        (Local-Hash (Join-Path $localRoot $mainName)) -eq $localHash) 'Preview mutated files, sent a transfer request or changed transport counts'
    Pass 'three requested SFTP reads, two terminal connections and zero file mutations' @{
        reads = $sftpReads; terminal_websockets = $websockets; ssh_logins_a = $countA; ssh_logins_b = $countB
    }
}
catch {
    $failure = $_.Exception.Message + [char]10 + $_.ScriptStackTrace
    if ($window) { try { $failure += [char]10 + "Preview: $(Label FilePreviewMeta) / $(Label FilePreviewNote) / $(Label FilePreviewFindCount)" } catch {} }
    Write-Host "FAIL $failure"
}
finally {
    if ($proxy -and !$proxy.HasExited) {
        try { @(Trace) | ConvertTo-Json -Depth 9 | Set-Content -LiteralPath (Join-Path $outDir 'requests.json') -Encoding utf8 }
        catch { Write-Host 'Proxy trace unavailable' }
    }
    if ($script:app -and !$script:app.HasExited) {
        try {
            [void]$script:app.CloseMainWindow()
            if (!$script:app.WaitForExit(2500)) { $script:app.Kill(); [void]$script:app.WaitForExit(5000) }
        } catch { Write-Host 'Candidate process cleanup could not be confirmed' }
    }
    if ($clipboardSaved) {
        try {
            if ($clipboardBefore) { [Windows.Forms.Clipboard]::SetDataObject($clipboardBefore, $true) }
            else { [Windows.Forms.Clipboard]::Clear() }
        } catch { Write-Host 'Clipboard restoration was unavailable' }
    }
    if ($proxy -and !$proxy.HasExited) { $proxy.Kill() }
    if ($daemonStarted) {
        try {
            $stop = Start-IsolatedProcess $cli @('daemon','stop') (Split-Path -Parent $cli) $daemonEnvironment $true
            if (!$stop.WaitForExit(10000)) { $stop.Kill() }
        } catch { Write-Host 'Isolated daemon cleanup could not be confirmed' }
    }
    foreach ($container in @($containerA, $containerB)) { & $docker rm -f $container *> $null }
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $temp = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
    if ($resolved.StartsWith($temp + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved) -like 'a2s-b6-preview-*') {
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
}
$exitCode = [int][bool]$failure
[ordered]@{
    package = $pkg; app_sha256 = (Get-FileHash -LiteralPath $exe).Hash
    daemon_sha256 = (Get-FileHash -LiteralPath $daemon).Hash; cli_sha256 = (Get-FileHash -LiteralPath $cli).Hash
    passed = $checks.ToArray(); failure = $failure; finished_at = (Get-Date).ToString('o'); exit = $exitCode
} | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $outDir 'result.json') -Encoding utf8
exit $exitCode
