#requires -Version 7.3
<#
.SYNOPSIS
    Tests native file sorting, real mouse drag transfers and read-only highlighting from a directory package.
.DESCRIPTION
    Uses the interactive Windows desktop, two disposable Docker OpenSSH servers, a loopback daemon and
    the shared fixture proxy. Run in STA with the candidate window unobstructed. Evidence is written
    to OutputDirectory. The app, daemon and fixtures are stopped when the test exits.
.EXAMPLE
    pwsh -STA -File .\scripts\review-b3-files.ps1 -Package C:\packages\Agent2SSH
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw 'Run this interactive clipboard and UI Automation test with pwsh -STA.'
}
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
[Console]::OutputEncoding = [Text.UTF8Encoding]::new()
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class B3FileInput
{
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int index);
    public static void Move(int x, int y) {
        // SetCursorPos alone can skip all PointerMoved events between press and release.
        int dx = (int)Math.Round((x - GetSystemMetrics(76) + 0.5) * 65536 / GetSystemMetrics(78));
        int dy = (int)Math.Round((y - GetSystemMetrics(77) + 0.5) * 65536 / GetSystemMetrics(79));
        mouse_event(0xC001u, dx, dy, 0, UIntPtr.Zero);
    }
    [DllImport("user32.dll")] private static extern void mouse_event(uint flags, int x, int y, uint data, UIntPtr extra);
    [DllImport("user32.dll")] private static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    public static void Left(bool down) => mouse_event(down ? 2u : 4u, 0, 0, 0, UIntPtr.Zero);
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
if (!$OutputDirectory) {
    $OutputDirectory = Join-Path (Split-Path -Parent $pkg) "b3-files-ui-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
}
$outDir = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$checks = [Collections.Generic.List[object]]::new()
$window = $null
$script:app = $null
$script:hwnd = [IntPtr]::Zero
$script:resultCode = 1
$script:failure = $null
$daemonProcessId = $null
$proxy = $null
$clipboardSaved = $false
$clipboardBefore = $null
$dpiBefore = [B3FileInput]::SetThreadDpiAwarenessContext([IntPtr](-4))
$testRoot = [IO.Directory]::CreateTempSubdirectory('a2s-b3-files-').FullName
$cfg = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'cfg')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'layout')).FullName
$localRoot = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'local')).FullName
$tables = [System.Windows.Automation.TreeScope]::Descendants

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
function Get-DialogButton([string]$Name) {
    $condition = [System.Windows.Automation.AndCondition]::new(
        [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button),
        [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::NameProperty, $Name))
    $found = $window.FindFirst($tables, $condition)
    if ($found -or !$script:app) { return $found }
    $owned = [System.Windows.Automation.AndCondition]::new($condition,
        [System.Windows.Automation.PropertyCondition]::new(
            [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $script:app.Id))
    [System.Windows.Automation.AutomationElement]::RootElement.FindFirst($tables, $owned)
}
function Dialog-Action([string]$Name) {
    Wait-For { ($n = Get-DialogButton $Name) -and $n.Current.IsEnabled } "Unavailable dialog button '$Name'"
    (Get-DialogButton $Name).GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 340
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
        ($n = Get-ById "File$($Side)New") -and $n.Current.IsEnabled -and
            (Get-ById "File$($Side)Path").GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value -ceq $Path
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
    [void][B3FileInput]::SetForegroundWindow($script:hwnd)
    Start-Sleep -Milliseconds 200
    if ([B3FileInput]::GetForegroundWindow() -ne $script:hwnd) {
        try { $window.SetFocus() } catch {}
    }
    Wait-For { [B3FileInput]::GetForegroundWindow() -eq $script:hwnd } 'Candidate window is not foreground' 5
}
function Move-Mouse([double]$X, [double]$Y) {
    [B3FileInput]::Move([int]$X, [int]$Y)
    Start-Sleep -Milliseconds 90
}
function Drag-File([string]$From, [string]$Name, [string]$To, [scriptblock]$WhileHeld) {
    Show-Foreground
    Wait-For { $null -ne (Get-FileLabel $From $Name) } "Drag row '$Name' is offscreen in $From"
    $rect = (Get-FileLabel $From $Name).Current.BoundingRectangle
    $fromX = $rect.X + [Math]::Min(18, $rect.Width / 2)
    $fromY = $rect.Y + $rect.Height / 2
    Move-Mouse $fromX $fromY
    [B3FileInput]::Left($true)
    try {
        Move-Mouse ($fromX + 12) $fromY
        Move-Mouse ($fromX + 30) $fromY
        Start-Sleep -Milliseconds 270
        if ($WhileHeld) { & $WhileHeld }
        $target = (Get-ById $To).Current.BoundingRectangle
        Assert-View (!$target.IsEmpty -and $target.Height -ge 12) "Drop column $To is offscreen"
        $toX = $target.X + $target.Width * .5
        $toY = $target.Y + $target.Height * .45
        foreach ($step in 1..6) { Move-Mouse ($fromX + ($toX - $fromX) * $step / 6) ($fromY + ($toY - $fromY) * $step / 6) }
        Start-Sleep -Milliseconds 220
    }
    finally { [B3FileInput]::Left($false) }
    Start-Sleep -Milliseconds 420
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
function Preview-File([string]$Side, [string]$Name) {
    Select-Files "File$($Side)List" @($Name)
    Invoke-Control PreviewRemoteFile
    Wait-For { (Get-ById FilePreviewTitle).Current.Name -ceq $Name } "Wrong preview for $Side / $Name"
}
function Read-Color($Text, [string]$Fragment) {
    if (!$Text) { return $null }
    $range = $Text.DocumentRange.FindText($Fragment, $false, $false)
    if (!$range) { return $null }
    $value = $range.GetAttributeValue([System.Windows.Automation.TextPattern]::ForegroundColorAttribute)
    if ($value -is [int]) { return $value }
    return $null
}
function Copy-Hotkey {
    [B3FileInput]::Key(0x11, $true)
    try {
        [B3FileInput]::Key(0x43, $true)
        [B3FileInput]::Key(0x43, $false)
    }
    finally { [B3FileInput]::Key(0x11, $false) }
}
function Copy-AndAssert($Range, [string]$Expected) {
    [Windows.Forms.Clipboard]::SetText('clipboard sentinel')
    # Wait for desktop clipboard synchronization of the sentinel before the actual hotkey.
    Start-Sleep -Milliseconds 1400
    Assert-View ([Windows.Forms.Clipboard]::GetText() -ceq 'clipboard sentinel') 'Clipboard precondition changed'
    (Get-ById FilePreviewText).SetFocus()
    $Range.Select()
    Start-Sleep -Milliseconds 150
    Copy-Hotkey
    Start-Sleep -Milliseconds 90
    Wait-For {
        try { [string]::Equals([Windows.Forms.Clipboard]::GetText(), $Expected, [StringComparison]::Ordinal) }
        catch [System.Runtime.InteropServices.ExternalException] { $false }
    } 'Clipboard differed from original preview selection' 6
}
function Shot([string]$Name) {
    $r = $window.Current.BoundingRectangle
    $bitmap = [Drawing.Bitmap]::new([int]$r.Width, [int]$r.Height)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CopyFromScreen([int]$r.X, [int]$r.Y, 0, 0, $bitmap.Size)
        $bitmap.Save((Join-Path $outDir "$Name.png"), [Drawing.Imaging.ImageFormat]::Png)
    }
    finally { $graphics.Dispose(); $bitmap.Dispose() }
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
function Write-Files([string]$Path, [hashtable]$Entries) {
    [void][IO.Directory]::CreateDirectory($Path)
    foreach ($key in $Entries.Keys) {
        $dest = Join-Path $Path $key
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        [IO.File]::WriteAllText($dest, [string]$Entries[$key], [Text.UTF8Encoding]::new($false))
    }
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
function Remote-Exists([string]$Container, [string]$Path) {
    & $docker exec -u fixture $Container test -e $Path *> $null
    return $LASTEXITCODE -eq 0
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

$runId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$containerA = "a2s-b3-files-$runId-a"
$containerB = "a2s-b3-files-$runId-b"
$portA, $portB, $daemonPort, $proxyPort, $proxyCtrlPort = 1..5 | ForEach-Object { Get-FreePort }
$realAddr = "127.0.0.1:$daemonPort"
$proxyAddr = "127.0.0.1:$proxyPort"
$envForDaemon = @{
    AGENT2SSH_CONFIG_DIR = $cfg
    AGENT2SSH_DAEMON_ADDR = $realAddr
    AGENT2SSH_LAYOUT_DIR = $layout
    HOME = $localRoot
    USERPROFILE = $localRoot
}

try {
    & $docker image inspect agent2ssh-windows-sshd:local *> $null
    if ($LASTEXITCODE -ne 0) {
        Docker-Checked @('build', '-f', (Join-Path $PSScriptRoot 'fixture-sshd.Dockerfile'),
            '-t', 'agent2ssh-windows-sshd:local', $PSScriptRoot) | Out-Null
    }
    $keyA = Join-Path $cfg 'client-a'
    $keyB = Join-Path $cfg 'client-b'
    $userA = Start-Sshd $containerA $portA a $keyA
    $userB = Start-Sshd $containerB $portB b $keyB
    @{ schema_version = 1; hosts = @(
        @{ name = 'b3-files-a'; host = '127.0.0.1'; port = $portA; user = $userA; key_path = $keyA; group = 'default' }
        @{ name = 'b3-files-b'; host = '127.0.0.1'; port = $portB; user = $userB; key_path = $keyB; group = 'default' }
    ) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8
    @'
enabled = true
window_secs = 60
default_source_per_minute = 1000
default_host_per_minute = 1000
default_tag_per_minute = 1000
default_source_max_sessions = 16
default_host_max_sessions = 16
default_tag_max_sessions = 16
'@ | Set-Content -LiteralPath (Join-Path $cfg 'execution_limits.toml') -Encoding utf8
    '{"Version":1,"Standard":{"FileHeight":0.60}}' | Set-Content -LiteralPath (Join-Path $layout 'layout.json') -Encoding utf8

    $sort = Join-Path $localRoot 'sort'
    $upload = Join-Path $localRoot 'upload'
    $download = Join-Path $localRoot 'download'
    $preview = Join-Path $localRoot 'preview'
    $invalid = Join-Path $localRoot 'invalid'
    $remoteUpload = '/tmp/b3-upload'
    $remoteDownload = '/tmp/b3-download'
    $remotePreview = '/tmp/b3-preview'
    $remoteInvalid = '/tmp/b3-invalid'
    $primaryName = '中文 数据.txt'
    $skipName = 'keep original.txt'
    $childName = '嵌套 文件.txt'
    $jsonText = '{"键": "甲🔧",' + [char]13 + [char]10 + '  "n": 42}' + [char]10
    $pythonText = 'def main():' + [char]10 + '    return "原文"' + [char]10
    Write-Files $sort @{ 'file2.txt' = ('2' * 20); 'file10.txt' = '10'; 'dir\leaf.txt' = 'a' }
    [IO.File]::SetLastWriteTimeUtc((Join-Path $sort 'file2.txt'), [DateTime]::new(2026, 1, 2, 0, 0, 0, [DateTimeKind]::Utc))
    [IO.File]::SetLastWriteTimeUtc((Join-Path $sort 'file10.txt'), [DateTime]::new(2026, 1, 1, 0, 0, 0, [DateTimeKind]::Utc))
    Write-Files $upload @{ $primaryName = 'copied local Chinese content'; $skipName = 'replacement candidate'; "tree\$childName" = 'nested upload' }
    Write-Files $download @{}
    Write-Files $preview @{ 'preview.json' = $jsonText; 'generic.conf' = $jsonText }
    Write-Files $invalid @{ 'stale-marker.txt' = 'only in local fixture' }
    Seed-Remote $containerA $remoteUpload @{ $primaryName = 'original remote Chinese content'; $skipName = 'keep this remote content' }
    Seed-Remote $containerA $remoteDownload @{ $primaryName = 'remote download Chinese content'; 'solo.txt' = 'unselected row'; "tree/$childName" = 'nested download' }
    Seed-Remote $containerA $remotePreview @{ 'code.py' = $pythonText }
    Seed-Remote $containerA $remoteInvalid @{}
    Seed-Remote $containerB $remoteInvalid @{}

    $launcher = Start-IsolatedProcess $cli @('daemon', 'start') (Split-Path -Parent $cli) $envForDaemon $true
    Assert-View ($launcher.WaitForExit(20000) -and $launcher.ExitCode -eq 0) 'Isolated daemon start failed'
    Wait-For { $null -ne (Health $realAddr) } 'Isolated daemon health unavailable'
    $daemonProcessId = (Health $realAddr).pid
    $proxy = Start-Process -FilePath $python -ArgumentList @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'),
        '--listen', "$proxyPort", '--upstream', $realAddr, '--control', "$proxyCtrlPort") -PassThru -WindowStyle Hidden
    Wait-For { $null -ne (Health $proxyAddr) } 'Fixture proxy unavailable'
    $envForApp = $envForDaemon.Clone()
    $envForApp.AGENT2SSH_DAEMON_ADDR = $proxyAddr
    $script:app = Start-IsolatedProcess $exe @() $pkg $envForApp $false
    Wait-For {
        $script:app.Refresh()
        if ($script:app.HasExited) { throw "App exited early: $($script:app.ExitCode)" }
        $script:hwnd = $script:app.MainWindowHandle
        $script:hwnd -ne [IntPtr]::Zero
    } 'No candidate window'
    $window = [System.Windows.Automation.AutomationElement]::FromHandle($script:hwnd)
    Wait-For { (Label PreviewStatus) -like '*回读成功*' } 'WinUI startup did not bind to isolated daemon'
    $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Maximized)
    Show-Foreground
    Open-Host b3-files-a
    Navigate-Files Local $sort
    Navigate-Files Remote $remoteDownload

    Wait-For { ((Get-FileLabels FileLocalList).Current.Name -join ',') -ceq 'dir,file2.txt,file10.txt' } 'Natural order or directory precedence differs'
    Select-Files FileLocalList @('file2.txt', 'file10.txt')
    Invoke-Control FileLocalSortSize
    Wait-For { ((Get-FileLabels FileLocalList).Current.Name -join ',') -ceq 'dir,file10.txt,file2.txt' } 'Size ascending did not reorder'
    Assert-View ((Get-FileSelection FileLocalList 'file2.txt').Current.IsSelected -and
        (Get-FileSelection FileLocalList 'file10.txt').Current.IsSelected) 'Sort lost selected file identities'
    Invoke-Control FileLocalSortSize
    Wait-For { ((Get-FileLabels FileLocalList).Current.Name -join ',') -ceq 'dir,file2.txt,file10.txt' } 'Size descending did not reorder'
    Invoke-Control FileLocalSortModified
    Wait-For { ((Get-FileLabels FileLocalList).Current.Name -join ',') -ceq 'dir,file10.txt,file2.txt' } 'Modified ascending did not reorder'
    Invoke-Control FileLocalSortModified
    Wait-For { ((Get-FileLabels FileLocalList).Current.Name -join ',') -ceq 'dir,file2.txt,file10.txt' } 'Modified descending did not reorder'
    Set-Field FileFilter 'file2'
    Wait-For { $null -eq (Get-FileLabel FileLocalList 'file10.txt') } 'Filter did not hide second file'
    Set-Field FileFilter ''
    Navigate-Files Local $sort
    Assert-View ((Get-FileSelection FileLocalList 'file2.txt').Current.IsSelected -and
        (Get-FileSelection FileLocalList 'file10.txt').Current.IsSelected) 'Filter/refresh lost selected file identities'
    Assert-View ((Get-ById FileRemoteSortName).Current.Name -like '*↑*') 'Local sort changed the remote sort'
    Invoke-Control FileRemoteSortName
    Assert-View ((Get-ById FileRemoteSortName).Current.Name -like '*↓*' -and
        (Get-ById FileLocalSortModified).Current.Name -like '*↓*') 'Sort controls were not independent'
    Pass 'natural, size and timestamp order with stable local selection and independent remote sort'

    Navigate-Files Local $upload
    Navigate-Files Remote $remoteUpload
    Toggle FileParallelMode Off
    $originalHash = Remote-Hash $containerA "$remoteUpload/$primaryName"
    $skippedHash = Remote-Hash $containerA "$remoteUpload/$skipName"
    Assert-View ($originalHash -and $skippedHash) 'Remote replacement fixtures were not seeded'
    Select-Files FileLocalList @($primaryName, $skipName, 'tree')
    Drag-File FileLocalList $primaryName FileRemoteList
    Wait-For { (Label FileSerialTransferSummary) -like "*$primaryName*" -and
        (Label FileSerialTransferSummary) -like "*$skipName*" } 'Selected-row drag did not carry the selection'
    Dialog-Action '取消'
    Assert-View ((Remote-Hash $containerA "$remoteUpload/$primaryName") -eq $originalHash -and
        (Remote-Hash $containerA "$remoteUpload/$skipName") -eq $skippedHash -and
        !(Remote-Exists $containerA "$remoteUpload/tree")) 'Cancellation had a remote side effect'
    Pass 'serial group drag cancellation leaves original remote files and directories intact'
    Select-Files FileLocalList @($primaryName, $skipName, 'tree')
    Drag-File FileLocalList $primaryName FileRemoteList
    Wait-For { $null -ne (Get-ById FileSerialTransferSummary) } 'Serial upload preview did not open'
    $replaceSkip = foreach ($i in 0..1) {
        $node = Get-ById "FileSerialReplace_$i"
        if ($node -and $node.Current.Name -ceq $skipName) { "FileSerialReplace_$i" }
    }
    Assert-View ($null -ne $replaceSkip) 'Missing per-file overwrite choice'
    Toggle $replaceSkip Off
    Dialog-Action '开始传输'
    $mainHash = Local-Hash (Join-Path $upload $primaryName)
    $nestedHash = Local-Hash (Join-Path $upload "tree\$childName")
    Wait-For {
        (Remote-Hash $containerA "$remoteUpload/$primaryName") -eq $mainHash -and
        (Remote-Hash $containerA "$remoteUpload/tree/$childName") -eq $nestedHash
    } 'Serial upload did not produce exact Chinese-name and nested content' 35
    Assert-View ((Remote-Hash $containerA "$remoteUpload/$skipName") -eq $skippedHash) 'Skipped file was overwritten'
    Pass 'serial drag upload, per-file skip and nested directory SHA-256' @{ uploaded = $mainHash; nested = $nestedHash; skipped = $skippedHash }

    Navigate-Files Local $download
    Navigate-Files Remote $remoteDownload
    Toggle FileParallelMode On
    Select-Files FileRemoteList @($primaryName, 'tree')
    Drag-File FileRemoteList solo.txt FileLocalList
    Wait-For { (Label ManagedBatchSummary) -like '*1 个文件，0 个目录*' } 'Dragging an unselected row did not isolate the single file'
    Dialog-Action '开始批次'
    $soloHash = Remote-Hash $containerA "$remoteDownload/solo.txt"
    Wait-For { (Local-Hash (Join-Path $download 'solo.txt')) -eq $soloHash -and $soloHash } 'Single unselected download missing' 35
    Assert-View (!(Test-Path -LiteralPath (Join-Path $download $primaryName)) -and
        !(Test-Path -LiteralPath (Join-Path $download 'tree'))) 'Unselected row drag copied previous selection'
    Pass 'dragging an unselected row downloads only that file' @{ solo = $soloHash }
    Select-Files FileRemoteList @($primaryName, 'tree')
    Drag-File FileRemoteList $primaryName FileLocalList
    Wait-For { (Label ManagedBatchSummary) -like '*2 个文件，1 个目录*' } 'Parallel download did not carry the selected entries'
    Dialog-Action '开始批次'
    $downloadHash = Remote-Hash $containerA "$remoteDownload/$primaryName"
    $downloadNestedHash = Remote-Hash $containerA "$remoteDownload/tree/$childName"
    Wait-For { (Local-Hash (Join-Path $download $primaryName)) -eq $downloadHash -and
        (Local-Hash (Join-Path $download "tree\$childName")) -eq $downloadNestedHash } 'Parallel download hashes differ' 35
    Assert-View ($downloadHash -and $downloadNestedHash) 'Invalid download hash evidence'
    Pass 'parallel multi-select drag downloads exact files and nested directory' @{ downloaded = $downloadHash; nested = $downloadNestedHash }

    Toggle FileParallelMode Off
    Navigate-Files Local $invalid
    Navigate-Files Remote $remoteInvalid
    Open-Host b3-files-b
    Navigate-Files Local $invalid
    Navigate-Files Remote $remoteInvalid
    Set-TerminalTab TerminalSessionTab1 b3-files-a
    Drag-File FileLocalList stale-marker.txt FileLocalList
    Assert-View (!(Get-ById FileSerialTransferSummary) -and !(Get-ById ManagedBatchSummary)) 'Same-side drop opened a transfer'
    Drag-File FileLocalList stale-marker.txt FileRemoteList { Set-TerminalTab TerminalSessionTab2 b3-files-b }
    Assert-View ((Label FileTarget) -like '*b3-files-b*' -and !(Get-ById FileSerialTransferSummary) -and
        !(Get-ById ManagedBatchSummary)) 'Switched-pane drop was accepted'
    Assert-View (!(Remote-Exists $containerA "$remoteInvalid/stale-marker.txt") -and
        !(Remote-Exists $containerB "$remoteInvalid/stale-marker.txt")) 'Invalid drop wrote a remote file'
    Pass 'same-side and switched-pane drag produce no preview or remote write'

    Set-TerminalTab TerminalSessionTab1 b3-files-a
    Navigate-Files Local $preview
    Navigate-Files Remote $remotePreview
    $clipboardBefore = [Windows.Forms.Clipboard]::GetDataObject()
    $clipboardSaved = $true
    Preview-File Local 'preview.json'
    Wait-For { (Label FilePreviewMeta) -like '*UTF-8*JSON*' -and
        $null -ne (Read-Color (Text-Pattern FilePreviewText) '"键"') -and
        (Read-Color (Text-Pattern FilePreviewText) '"键"') -ne (Read-Color (Text-Pattern FilePreviewText) '"甲🔧"') } 'JSON token colors are missing or identical'
    $text = Text-Pattern FilePreviewText
    $keyColor = Read-Color $text '"键"'
    $stringColor = Read-Color $text '"甲🔧"'
    Assert-View ($null -ne $stringColor -and $keyColor -ne $stringColor) 'JSON string color missing'
    Shot '01-local-json-preview'
    Show-Foreground
    Copy-AndAssert $text.DocumentRange $jsonText
    Copy-AndAssert ($text.DocumentRange.FindText('"甲🔧"', $false, $false)) '"甲🔧"'
    Invoke-Control FilePreviewClose
    Preview-File Local 'generic.conf'
    Wait-For { (Label FilePreviewMeta) -like '*纯文本*' -and (Text-Pattern FilePreviewText) } 'Unknown extension did not remain plain text'
    $plain = Text-Pattern FilePreviewText
    Assert-View ((Read-Color $plain '"键"') -eq (Read-Color $plain '"甲🔧"')) 'Unknown extension was highlighted'
    Invoke-Control FilePreviewClose
    Pass 'local JSON token colors, unknown fallback and exact full/partial clipboard text' @{ key = $keyColor; string = $stringColor }

    Preview-File Remote 'code.py'
    Wait-For { (Label FilePreviewMeta) -like '*Python*' -and
        $null -ne (Read-Color (Text-Pattern FilePreviewText) 'def') -and
        (Read-Color (Text-Pattern FilePreviewText) 'def') -ne (Read-Color (Text-Pattern FilePreviewText) '"原文"') } 'Remote Python token colors missing'
    $text = Text-Pattern FilePreviewText
    $keywordColor = Read-Color $text 'def'
    $remoteStringColor = Read-Color $text '"原文"'
    Assert-View ($null -ne $remoteStringColor -and $keywordColor -ne $remoteStringColor) 'Remote string color missing'
    Shot '02-remote-python-preview'
    Show-Foreground
    Copy-AndAssert $text.DocumentRange $pythonText
    Invoke-Control FilePreviewClose
    Pass 'remote Python token colors and exact original copied text' @{ keyword = $keywordColor; string = $remoteStringColor }

    Proxy-Control @{ op = 'reset'; rules = $true } | Out-Null
    Proxy-Control @{ op = 'set'; rules = @{ '/sftp/terminal/' = @{ mode = 'delay'; seconds = 5; times = 1; method = 'POST' } } } | Out-Null
    Preview-File Remote 'code.py'
    Wait-For {
        @((Proxy-Control @{ op = 'stats' }).requests | Where-Object { $_.path -like '/sftp/terminal/*' -and $_.mode -eq 'delay' }).Count -eq 1
    } 'No delayed remote preview request reached the fixture proxy' 5
    Assert-View ((Label FilePreviewMeta) -like '*正在读取*') 'Delayed preview did not remain in loading state'
    Invoke-Control FilePreviewClose
    Preview-File Local 'preview.json'
    Wait-For { (Label FilePreviewMeta) -like '*JSON*' } 'New local preview did not replace the delayed one'
    Start-Sleep -Seconds 5
    Assert-View ((Get-ById FilePreviewTitle).Current.Name -ceq 'preview.json' -and
        (Label FilePreviewMeta) -like '*JSON*') 'Late remote response replaced the newer file'
    (Proxy-Control @{ op = 'stats' }).requests | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $outDir 'late-preview-requests.json') -Encoding utf8
    Invoke-Control FilePreviewClose
    Pass 'delayed real SFTP read cannot replace a newer file preview'
    $script:resultCode = 0
}
catch {
    $script:failure = $_.Exception.Message
    if ($window -and $script:app -and !$script:app.HasExited) {
        try { Write-Host "Preview $(Label FilePreviewMeta) / $(Label FilePreviewNote) / $(Label FileStatus)" } catch {}
    }
    Write-Host "FAIL $($script:failure)"
    Write-Host $_.ScriptStackTrace
}
finally {
    if ($clipboardSaved) {
        try {
            if ($clipboardBefore) { [Windows.Forms.Clipboard]::SetDataObject($clipboardBefore, $true) }
            else { [Windows.Forms.Clipboard]::Clear() }
        } catch { Write-Host 'Clipboard restoration was unavailable' }
    }
    try {
        if ($script:app -and !$script:app.HasExited) {
            if ($script:app.CloseMainWindow()) {
                Start-Sleep -Milliseconds 500
                $exitButton = Get-DialogButton '退出'
                if ($exitButton) { $exitButton.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
            }
            if (!$script:app.WaitForExit(6000)) { $script:app.Kill(); [void]$script:app.WaitForExit(5000) }
        }
    } catch { if ($script:app -and !$script:app.HasExited) { $script:app.Kill() } }
    if ($proxy -and !$proxy.HasExited) { $proxy.Kill() }
    try {
        if ($daemonProcessId) {
            $stop = Start-IsolatedProcess $cli @('daemon', 'stop') (Split-Path -Parent $cli) $envForDaemon $true
            if (!$stop.WaitForExit(10000)) { $stop.Kill() }
        }
    } catch { Write-Host 'Isolated daemon stop could not be confirmed' }
    foreach ($container in @($containerA, $containerB)) {
        & $docker rm -f $container *> $null
    }
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($temp, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved) -like 'a2s-b3-files-*') {
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
    if ($dpiBefore -ne [IntPtr]::Zero) { [void][B3FileInput]::SetThreadDpiAwarenessContext($dpiBefore) }
}
[ordered]@{
    package = $pkg
    app_sha256 = (Get-FileHash -LiteralPath $exe).Hash
    cli_sha256 = (Get-FileHash -LiteralPath $cli).Hash
    daemon_sha256 = (Get-FileHash -LiteralPath $daemon).Hash
    finished_at = (Get-Date).ToString('o')
    passed = $checks.ToArray()
    exit = $script:resultCode
    failure = $script:failure
} | ConvertTo-Json -Depth 7 | Set-Content -LiteralPath (Join-Path $outDir 'ui-result.json') -Encoding utf8
exit $script:resultCode
