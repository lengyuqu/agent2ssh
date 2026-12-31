#requires -Version 7.3
# Native Windows package, store, and UI Automation checks with synthetic loopback data.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{40}$')][string]$CandidateCommit,
    [ValidateSet('en', 'zh')][string]$Language = (Get-UICulture).TwoLetterISOLanguageName,
    [switch]$PackageOnly
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
if (!$IsWindows -or [Runtime.InteropServices.RuntimeInformation]::OSArchitecture -ne 'X64') {
    throw 'HM-17 requires Windows x64'
}
if (!$PackageOnly -and (![Environment]::UserInteractive -or
    [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA')) {
    throw 'Run with pwsh -STA in an unlocked interactive Windows desktop'
}

$pkg = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $pkg 'Agent2SSHNative.exe'
$daemonPath = Join-Path $pkg 'tools/agent2ssh-daemon.exe'
$manifest = Get-Content -LiteralPath (Join-Path $pkg 'versions.json') -Raw | ConvertFrom-Json
if ($manifest.baseCommit -cne $CandidateCommit -or $manifest.workingTreeModified -ne $false -or
    $manifest.architecture -cne 'win-x64' -or $manifest.informationalVersion -cne "$($manifest.appVersion)+$CandidateCommit") {
    throw 'Candidate manifest does not match the clean Windows commit'
}
foreach ($file in 'Agent2SSHNative.exe', 'Agent2SSHNative.dll') {
    if ([Diagnostics.FileVersionInfo]::GetVersionInfo((Join-Path $pkg $file)).ProductVersion -cne $manifest.informationalVersion) {
        throw "$file does not match candidate manifest"
    }
}
& "$PSScriptRoot/verify-conpty-package.ps1" -Package $pkg
foreach ($file in 'Agent2SSHNative.exe', 'Agent2SSHNative.dll', 'tools/agent2ssh-daemon.exe', 'tools/agent2ssh.exe', 'tools/agent2ssh-mcp.exe', 'versions.json') {
    $hash = Get-FileHash -LiteralPath (Join-Path $pkg $file)
    "SHA256 $($hash.Hash) $file"
}
"Windows $([Environment]::OSVersion.Version) architecture=$([Runtime.InteropServices.RuntimeInformation]::OSArchitecture) uiCulture=$(Get-UICulture) candidate=$CandidateCommit"

Push-Location (Split-Path $PSScriptRoot)
try {
    dotnet run --project Tests/VtTests.csproj -- --host-context-contract
    dotnet run --project Tests/VtTests.csproj --no-build -- --host-context-windows $daemonPath
} finally { Pop-Location }
if ($PackageOnly) {
    'PENDING native WinUI interaction, UI language, IME and DPI'
    return
}

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class Hm17Desktop {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
}
'@
$fixture = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-HM17-').FullName
$alias = 'hm17-ui-synthetic'
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$listener.Start()
try { $address = "127.0.0.1:$($listener.LocalEndpoint.Port)" } finally { $listener.Stop() }
$daemon = $null
$app = $null
$token = [Guid]::NewGuid().ToString('N')

function Start-FixtureProcess([string]$Executable) {
    $info = [Diagnostics.ProcessStartInfo]::new($Executable)
    $info.WorkingDirectory = $fixture
    $info.UseShellExecute = $false
    foreach ($name in @($info.Environment.Keys)) {
        if ($name -like 'AGENT2SSH_*') { $null = $info.Environment.Remove($name) }
    }
    foreach ($name in 'HOME', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'AGENT2SSH_CONFIG_DIR', 'AGENT2SSH_LAYOUT_DIR') {
        $info.Environment[$name] = $fixture
    }
    $info.Environment['AGENT2SSH_DAEMON_ADDR'] = $address
    $info.Environment['AGENT2SSH_AUTO_UNLOCK'] = '0'
    $info.Environment['AGENT2SSH_ALLOW_UNBOUND_HTTP_SHUTDOWN'] = '1'
    [Diagnostics.Process]::Start($info)
}
function Api([string]$Route, $Body) {
    $request = @{
        Uri = "http://$address/$Route"; Method = 'Post'; NoProxy = $true; TimeoutSec = 3
        Headers = @{ Authorization = "Bearer $token"; 'X-Agent2SSH-Workflow-Instance' = $health.instance_id }
        ContentType = 'application/json; charset=utf-8'
        Body = ($Body | ConvertTo-Json -Depth 9 -Compress)
    }
    Invoke-RestMethod @request
}
function Wait-Probe([scriptblock]$Probe, [string]$Reason) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        $value = & $Probe
        if ($value) { return $value }
        Start-Sleep -Milliseconds 120
    } while ($watch.Elapsed.TotalSeconds -lt 12)
    throw $Reason
}
function Find-Control([string]$Id) {
    $condition = [Windows.Automation.PropertyCondition]::new($ae::AutomationIdProperty, $Id)
    foreach ($child in $desktop.FindAll($children, $processCondition)) {
        $node = $child.FindFirst($descendants, $condition)
        if ($node) { return $node }
    }
}
function Show-Control([string]$Id) {
    $control = Wait-Probe { Find-Control $Id } "Missing fixture control: $Id"
    if ($control.Current.IsOffscreen) {
        $pattern = $null
        if ($control.TryGetCurrentPattern([Windows.Automation.ScrollItemPattern]::Pattern, [ref]$pattern)) {
            $pattern.ScrollIntoView()
        } else {
            $walker = [Windows.Automation.TreeWalker]::RawViewWalker
            for ($parent = $walker.GetParent($control); $parent -and $parent.Current.ProcessId -eq $app.Id;
                $parent = $walker.GetParent($parent)) {
                $pattern = $null
                if (!$parent.TryGetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern, [ref]$pattern) -or
                    !$pattern.Current.VerticallyScrollable) { continue }
                $target = $control.Current.BoundingRectangle
                $viewport = $parent.Current.BoundingRectangle
                $direction = if (!$target.IsEmpty -and $target.Bottom -lt $viewport.Top) { 'SmallDecrement' } else { 'SmallIncrement' }
                for ($i = 0; $i -lt 30 -and $control.Current.IsOffscreen; $i++) {
                    $pattern.Scroll('NoAmount', $direction)
                    Start-Sleep -Milliseconds 70
                    $control = Find-Control $Id
                }
                break
            }
        }
    }
    Wait-Probe {
        $node = Find-Control $Id
        if ($node -and !$node.Current.IsOffscreen -and $node.Current.IsEnabled) { $node }
    } "Fixture control is not ready: $Id"
}
function Invoke-Button([string]$Id, [string]$ExpectedName) {
    $button = Show-Control $Id
    if ($button.Current.Name -cne $ExpectedName) { throw "Unexpected localized control for $Language at $Id" }
    $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}

try {
    @{ schema_version = 1; hosts = @(@{ name = $alias; host = '127.0.0.2'; port = 22; user = 'synthetic' }) } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $fixture 'hosts.json') -Encoding utf8NoBOM
    [IO.File]::WriteAllText((Join-Path $fixture 'daemon.token'), $token)
    $daemon = Start-FixtureProcess $daemonPath
    $health = Wait-Probe {
        if ($daemon.HasExited) { throw "Fixture daemon exited $($daemon.ExitCode)" }
        try { Invoke-RestMethod "http://$address/health" -NoProxy -TimeoutSec 1 } catch { $null }
    } 'Fixture daemon did not become ready'
    if ($health.pid -ne $daemon.Id -or $health.config_dir.Replace('\\?\', '') -ne $fixture -or !$health.instance_id -or
        $daemon.MainModule.FileName -ne $daemonPath) { throw 'Unexpected daemon identity' }
    $info = Api 'host-context/get' @{ host = $alias }

    $app = Start-FixtureProcess $appPath
    $ae = [Windows.Automation.AutomationElement]
    $desktop = $ae::RootElement
    $children = [Windows.Automation.TreeScope]::Children
    $descendants = [Windows.Automation.TreeScope]::Descendants
    $processCondition = [Windows.Automation.PropertyCondition]::new($ae::ProcessIdProperty, $app.Id)
    $row = Wait-Probe {
        if ($app.HasExited) { throw "Fixture WinUI exited $($app.ExitCode)" }
        foreach ($top in $desktop.FindAll($children, $processCondition)) {
            foreach ($node in $top.FindAll($descendants, [Windows.Automation.Condition]::TrueCondition)) {
                if ($node.Current.ControlType -eq [Windows.Automation.ControlType]::ListItem -and
                    $node.Current.Name -like "$alias*" -and !$node.Current.IsOffscreen) { return $node }
            }
        }
    } 'Synthetic sidebar host not found in the candidate window'
    if ($app.MainModule.FileName -ne $appPath) { throw 'Unexpected WinUI executable' }
    $app.Refresh()
    $hwnd = [IntPtr]$app.MainWindowHandle
    $null = [Hm17Desktop]::SetForegroundWindow($hwnd)
    $row.SetFocus()
    if ($hwnd -eq [IntPtr]::Zero -or [Hm17Desktop]::GetForegroundWindow() -ne $hwnd -or
        $ae::FocusedElement.Current.ProcessId -ne $app.Id) { throw 'Fixture window did not receive keyboard focus' }
    [Windows.Forms.SendKeys]::SendWait('+{F10}')
    $menu = Show-Control 'SidebarHostContext'
    $labels = if ($Language -eq 'zh') {
        @{ Menu = '连接档案与共享记忆…'; Add = '新增记忆'; Title = '标题'; Save = '保存记忆' }
    } else {
        @{ Menu = 'Connection profile and shared memory…'; Add = 'New memory'; Title = 'Title'; Save = 'Save memory' }
    }
    if ($menu.Current.Name -cne $labels.Menu) { throw "Unexpected localized menu for $Language" }
    $menu.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    $null = Show-Control 'HostContextStatus'
    Invoke-Button 'HostMemoryAdd' $labels.Add
    $title = Show-Control 'HostMemoryTitle'
    $title.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('HM-17 synthetic WinUI')
    $body = Show-Control 'HostMemoryBody'
    $markdown = '中文 Markdown HM-17' + [char]10 + [char]10 + ('long text ' * 1024)
    $body.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($markdown)
    Invoke-Button 'HostMemorySave' $labels.Save
    $entry = Wait-Probe {
        $page = Api 'host-context/memory/search' @{
            host = $alias; binding = $info.binding; scope = 'connection'; query = 'HM-17 synthetic WinUI'; limit = 10
        }
        if (@($page.entries).Count -eq 1) { $page.entries[0] }
    } 'Independent daemon read did not find the WinUI write'
    $saved = Api 'host-context/memory/read' @{
        host = $alias; binding = $info.binding; scope = 'connection'; entry_id = $entry.entry_id
    }
    if (($saved.body -replace '\r\n?', [string][char]10) -cne $markdown) { throw 'Saved Unicode Markdown differed from the WinUI values' }
    "PASS native WinUI keyboard menu and accessible Unicode save; app PID $($app.Id), daemon PID $($daemon.Id), instance $($health.instance_id), config $fixture, DPI $([Hm17Desktop]::GetDpiForWindow($hwnd)), language $Language"
    'PENDING physical IME composition, alternate desktop scale, and remaining H02/H04/H06-H12 cases'
} finally {
    if ($app -and !$app.HasExited) {
        $null = $app.CloseMainWindow()
        if (!$app.WaitForExit(5000)) { $app.Kill(); $app.WaitForExit() }
    }
    if ($daemon -and !$daemon.HasExited) {
        try { $null = Api shutdown @{ expect_pid = $daemon.Id } } catch { Write-Warning 'Fixture graceful shutdown failed' }
        if (!$daemon.WaitForExit(5000)) { $daemon.Kill(); $daemon.WaitForExit() }
    }
    [IO.Directory]::Delete($fixture, $true)
}
