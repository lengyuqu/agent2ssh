#requires -Version 7.3
<#
Run on the interactive Windows desktop with pwsh -STA -File review-b4-hosts.ps1
-Package <unpacked Release directory> -OutputDirectory <evidence directory>.
Starts two loopback-only Docker OpenSSH fixtures and one isolated daemon.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory,
    [switch]$B5Cross, [switch]$B6Cross, [switch]$B7Cross, [switch]$B8Cross,
    [switch]$B9Cross, [switch]$B10Cross, [switch]$B11Cross,
    [switch]$B12Files, [switch]$B12Sort, [switch]$B12Cross,
    [switch]$B13Ping, [switch]$B13References, [switch]$B13Cross, [switch]$B14Cross,
    [switch]$B15Tabs, [switch]$B15Cross, [switch]$B16Cross, [switch]$B16Catalog, [switch]$B18Trust, [switch]$B19Version)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class HostReviewWindow {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr window, int x, int y, int width, int height, bool repaint);
}
'@

$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$exe = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$versions = Get-Content -Raw -LiteralPath (Join-Path $packageRoot 'versions.json') | ConvertFrom-Json
foreach ($file in $exe, $cli) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$runId = [Guid]::NewGuid().ToString('N').Substring(0, 10)
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "hosts-review-$runId" }
$output = [IO.Path]::GetFullPath($OutputDirectory)
[void][IO.Directory]::CreateDirectory($output)
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-hosts-review-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$layoutFile = Join-Path $layout 'layout.json'
$docker = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
$image = 'agent2ssh-windows-sshd:local'
$fixtures = [Collections.Generic.List[object]]::new()
$checks = [Collections.Generic.List[string]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$daemonStarted = $false
$app = $window = $failure = $null

function Check($condition, [string]$message) {
    if (!$condition) { throw $message }
}
function Pass([string]$message) {
    $checks.Add($message)
    Write-Host "PASS $message"
}
function Wait-Until([scriptblock]$condition, [string]$message, [int]$seconds = 15) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } }
        catch [System.Windows.Automation.ElementNotAvailableException], [System.Net.Http.HttpRequestException], [System.Net.WebException] {}
        Start-Sleep -Milliseconds 120
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Get-Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($port))
    return $port
}
function Write-Json([string]$name, $value) {
    ConvertTo-Json -InputObject $value -Depth 15 |
        Set-Content -LiteralPath (Join-Path $output $name) -Encoding utf8
}
function Start-Isolated([string]$file, [string[]]$arguments, [switch]$redirect, [switch]$dockerClient) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = if ($file -eq $exe) { $packageRoot }
        elseif ($file -eq $cli) { Split-Path -Parent $cli }
        else { $temp }
    $start.CreateNoWindow = $redirect.IsPresent
    $start.RedirectStandardInput = $redirect.IsPresent
    $start.RedirectStandardOutput = $redirect.IsPresent
    $start.RedirectStandardError = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if (!$dockerClient) {
        $start.Environment['AGENT2SSH_CONFIG_DIR'] = $config
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $daemonAddr
        $start.Environment['HOME'] = $temp
        $start.Environment['USERPROFILE'] = $temp
    }
    [Diagnostics.Process]::Start($start)
}
function Start-Fixture([string]$side) {
    $port = Get-Port
    $container = "a2s-b4-hosts-$runId-$side"
    $key = Join-Path $config "ssh-$side"
    $process = Start-Isolated $docker @('run', '--rm', '-i', '--name', $container,
        '--publish', "127.0.0.1:$($port):$port", '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        $image, "$port", '/tmp/fixture-client', 'sftp', $side) -redirect -dockerClient
    $fixture = [ordered]@{ Container = $container; Process = $process; Port = $port; Key = $key; User = '' }
    $fixtures.Add($fixture)
    $ready = $process.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    if ($ready -notmatch '^READY (.+)$') { throw "OpenSSH fixture $side failed to start [$ready]" }
    $fixture.User = $Matches[1]
    & $docker cp "$($container):/tmp/fixture-client" $key
    Check ($LASTEXITCODE -eq 0) "Could not read fixture $side key"
    $fixture
}
function Get-LoginCount($fixture) {
    $value = (& $docker exec $fixture.Container bash /tmp/a2s-sftp-login-count | Out-String).Trim()
    Check ($LASTEXITCODE -eq 0 -and $value -match '^\d+$') "Invalid SSH authentication count [$value]"
    return [int]$value
}
function Invoke-Cli([string[]]$arguments) {
    $process = Start-Isolated $cli $arguments -redirect
    try {
        Check ($process.WaitForExit(25000)) "CLI timed out [$arguments]"
        if ($process.ExitCode -ne 0) { throw "CLI [$arguments] exited $($process.ExitCode): $($process.StandardError.ReadToEnd())" }
    } finally {
        if (!$process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}
function Api([string]$route, [string]$method = 'GET', $body = $null) {
    $request = @{ Uri = "$daemonUrl$route"; Headers = @{ Authorization = "Bearer $token" }
        Method = $method; NoProxy = $true; TimeoutSec = 8 }
    if ($null -ne $body) {
        $request.ContentType = 'application/json'
        $request.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $body -Depth 12 -Compress))
    }
    # Invoke-RestMethod emits JSON arrays as one object. The host assertions
    # and rename checks consume one profile per pipeline item.
    $result = Invoke-RestMethod @request
    foreach ($item in $result) { $item }
}

function Ui([string]$id, [switch]$popup) {
    if (!$window) { return $null }
    $property = [System.Windows.Automation.AutomationElement]::AutomationIdProperty
    $condition = [System.Windows.Automation.PropertyCondition]::new($property, $id)
    $node = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
    if ($node -or !$popup) { return $node }
    $sameApp = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)
    $condition = [System.Windows.Automation.AndCondition]::new($condition, $sameApp)
    [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}
function Visible([string]$id) {
    $node = Ui $id -popup
    return $node -and !$node.Current.IsOffscreen
}
function Label([string]$id) {
    $node = Ui $id -popup
    if ($node) { return $node.Current.Name }
    return ''
}
function Invoke-Ui([string]$id) {
    Wait-Until { ($node = Ui $id -popup) -and !$node.Current.IsOffscreen -and $node.Current.IsEnabled } "Unavailable control $id"
    $node = Ui $id -popup
    $pattern = $null
    if ($node.TryGetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) { $pattern.Invoke() }
    else { $node.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle() }
}
function Set-Value([string]$id, [string]$value) {
    # A directory refresh may temporarily remove an edit control from the UIA tree.
    $edit = @{}
    Wait-Until {
        $item = Ui $id
        if (!$item -or !$item.Current.IsEnabled) { return $false }
        $edit.pattern = $item.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
        return !$edit.pattern.Current.IsReadOnly
    } "Editable control $id did not become ready"
    $edit.pattern.SetValue($value)
}
function Get-Value([string]$id) {
    (Ui $id).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
}
function Foreground {
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    for ($attempt = 0; $attempt -lt 6; $attempt++) {
        if ([HostReviewWindow]::GetForegroundWindow() -eq $handle) { return }
        if ($app.HasExited -or $window.Current.ProcessId -ne $app.Id) { throw 'Lost candidate process' }
        if ($attempt -eq 1) { try { $window.SetFocus() } catch {} }
        if ($attempt -eq 2) {
            [void][HostReviewWindow]::ShowWindow($handle, 6)
            Start-Sleep -Milliseconds 180
            [void][HostReviewWindow]::ShowWindow($handle, 9)
        }
        [void][HostReviewWindow]::SetForegroundWindow($handle)
        Start-Sleep -Milliseconds 240
    }
    Check ([HostReviewWindow]::GetForegroundWindow() -eq $handle) 'Could not focus the candidate before sending keys'
}
function Keys([string]$keys) {
    Foreground
    [System.Windows.Forms.SendKeys]::SendWait($keys)
}
function Resize-App([int]$width) {
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    [void][HostReviewWindow]::ShowWindow($handle, 9)
    $scale = [HostReviewWindow]::GetDpiForWindow($handle) / 96.0
    $screen = [System.Windows.Forms.Screen]::FromHandle($handle).WorkingArea
    $pixels = [int]($width * $scale)
    Check ($screen.Width -ge $pixels) "Desktop working area cannot fit $width DIP for the layout check"
    Check ([HostReviewWindow]::MoveWindow($handle, $screen.X, $screen.Y, $pixels,
        [Math]::Min($screen.Height, [int](840 * $scale)), $true)) "Could not resize to $width DIP"
}
function Start-App {
    $script:app = Start-Isolated $exe @()
    Wait-Until {
        $app.Refresh()
        if ($app.HasExited) { throw "Candidate exited with code $($app.ExitCode)" }
        $app.MainWindowHandle -ne [IntPtr]::Zero
    } 'Candidate WinUI window did not open'
    $script:window = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    Wait-Until { (Label WorkspaceWelcomeTitle) } 'Candidate UI did not initialize'
    Resize-App 1200
}
function Ensure-Sidebar {
    if ((Ui HostsTab).Current.HelpText -ne '主机侧栏已展开' -or !(Visible Search)) { Invoke-Ui HostsTab }
    Wait-Until { (Ui HostsTab).Current.HelpText -eq '主机侧栏已展开' -and (Visible Search) } 'Host sidebar is not open'
}
function Set-Mode([string]$id, [string]$title) {
    Invoke-Ui LayoutButton
    Wait-Until { Visible $id } "Layout selector $id did not open"
    (Ui $id -popup).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Until { (Ui LayoutButton).Current.HelpText -like "*$title*" } "Could not switch to $title"
    Invoke-Ui LayoutDone
    Wait-Until { !(Visible $id) } 'Layout flyout stayed open'
    Ensure-Sidebar
}
function Host-Row([string]$alias) {
    $list = Ui HostList
    if (!$list) { return $null }
    $children = $list.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    foreach ($row in $children) {
        if ($row.Current.Name.StartsWith("$alias  ", [StringComparison]::Ordinal) -and !$row.Current.IsOffscreen) {
            $pattern = $null
            if ($row.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
                return $row
            }
        }
    }
    return $null
}
function Selected-Alias([string]$alias) {
    $list = Ui HostList
    if (!$list) { return $false }
    $selection = $list.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    return $selection.Count -eq 1 -and $selection[0].Current.Name.StartsWith("$alias  ", [StringComparison]::Ordinal)
}
function Select-Host([string]$alias, [switch]$add) {
    Wait-Until { Host-Row $alias } "Visible selectable host row missing: $alias"
    $selection = (Host-Row $alias).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
    if ($add) { $selection.AddToSelection() } else { $selection.Select() }
}
function Open-SelectedHostContext([string]$alias) {
    Foreground
    Wait-Until {
        $row = Host-Row $alias
        if (!$row -or !(Selected-Alias $alias)) { return $false }
        if (!$row.Current.HasKeyboardFocus) { $row.SetFocus() }
        $row.Current.HasKeyboardFocus -and (Selected-Alias $alias)
    } "Could not focus selected host $alias"
    Keys '+{F10}'
    Wait-Until { Visible SidebarContextEdit } "Context menu did not open for $alias"
    Check (Selected-Alias $alias) "Host selection changed while opening the menu for $alias"
}
function Toggle([string]$id) {
    Wait-Until { Visible $id } "Toggle $id missing"
    (Ui $id -popup).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
}
function Set-Facet([string]$field, [string]$choice) {
    if (!(Visible "HostFilter-$field")) { Invoke-Ui HostFilterButton }
    Wait-Until { Visible "HostFilter-$field" } "Filter field $field did not open"
    $expander = Ui "HostFilter-$field" -popup
    $pattern = $null
    $toggleHeader = $null
    $id = "HostFilter-$field-$choice"
    if ($expander.TryGetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$pattern)) {
        if ($pattern.Current.ExpandCollapseState -ne 'Expanded') { $pattern.Expand() }
    } else {
        foreach ($child in $expander.FindAll([System.Windows.Automation.TreeScope]::Descendants,
                [System.Windows.Automation.Condition]::TrueCondition)) {
            if ($child.TryGetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern, [ref]$toggleHeader)) {
                if ($toggleHeader.Current.ToggleState -eq 'Off') { $toggleHeader.Toggle() }
                break
            }
        }
    }
    Toggle $id
    # Keep other facets in view even on the narrowest supported sidebar.
    if ($pattern) { $pattern.Collapse() }
    elseif ($toggleHeader) { $toggleHeader.Toggle() }
}
function Expect-Matches([int]$count) {
    Wait-Until { (Label HostFilterCount) -like "*匹配 $count / 9 台*" } "Expected $count matching hosts, got $(Label HostFilterCount)"
}
function Locate([string]$alias) {
    Keys '^+p'
    Wait-Until { Visible PaletteInput } 'Command palette did not open'
    Set-Value PaletteInput "locate 主机 $alias"
    Wait-Until {
        $items = (Ui PaletteResults).GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        $items.Count -eq 1 -and $items[0].Current.AutomationId -ceq "PaletteEntry-host:$alias"
    } "Command palette did not select the exact alias $alias"
    (Ui PaletteInput).SetFocus()
    Keys '{ENTER}'
    Wait-Until { !(Visible PaletteInput) -and (Visible Search) -and (Host-Row $alias) -and (Selected-Alias $alias) } "Locate did not reveal and select $alias"
}
function Make-Host([string]$name, [string]$group, $fixture, [string]$environment, [string]$role,
                   [string]$owner, [string[]]$tags) {
    @{ name = $name; group = $group; host = '127.0.0.1'; user = $fixture.User; port = $fixture.Port
        key_path = $fixture.Key; env = $environment; role = $role; owner = $owner; tags = @($tags) }
}

$daemonAddr = "127.0.0.1:$(Get-Port)"
$daemonUrl = "http://$daemonAddr"
try {
    & $docker image inspect $image *> $null
    if ($LASTEXITCODE -ne 0) {
        & $docker build -f (Join-Path $PSScriptRoot 'fixture-sshd.Dockerfile') -t $image $PSScriptRoot
        Check ($LASTEXITCODE -eq 0) 'Could not build the isolated OpenSSH fixture'
    }
    $left = Start-Fixture a
    $right = Start-Fixture b
    $fixtureHosts = @(
        (Make-Host 'prod-api'      'alpha' $left  'Prod'       'api'    '团队'  @('ssh', 'blue'))
        (Make-Host 'prod-console'  'alpha' $left  'Production' 'ops'    '团队'  @('green'))
        (Make-Host '生产日志'       'alpha' $left  'Prod'       'ops'    ''      @('观察', 'blue'))
        (Make-Host 'stage-api'     'beta'  $right 'Stage'      'api'    'Bob'   @())
        (Make-Host 'stage-worker'  'beta'  $right 'stage'      'worker' 'Alice' @('blue', '队列'))
        (Make-Host 'qa-api'        'beta'  $right 'qa'         'api'    ''      @('BLUE'))
        (Make-Host 'legacy-a'      'old'   $left  ' '          ''       ''      @(' '))
        (Make-Host 'legacy-b'      'old'   $right ''           'ops'    ' '     @())
        (Make-Host 'archive'       'old'   $right 'archive'    ''       ''      @('未设置'))
    )
    $groups = @(
        @{ id = 'alpha'; name = '应用分组'; sort_order = 1 }
        @{ id = 'beta';  name = '预发分组'; sort_order = 2 }
        @{ id = 'old';   name = '历史分组'; sort_order = 3 }
    )
    $fixtureInventory = @{ schema_version = 1; hosts = $fixtureHosts; groups = $groups }
    if ($B13Cross) {
        $fixtureInventory.proxies = @(
            @{ id = 'b13-other'; name = '联动代理'; protocol = 'http'; host = '127.0.0.1'; port = Get-Port }
            @{ id = 'b13-shared'; name = '联动代理'; protocol = 'http'; host = '127.0.0.1'; port = Get-Port }
        )
        ($fixtureHosts | Where-Object name -CEQ 'legacy-b').proxy_id = 'b13-shared'
        ($fixtureHosts | Where-Object name -CEQ 'legacy-a').proxy_id = 'b13-other'
    }
    $fixtureInventory | ConvertTo-Json -Depth 9 |
        Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
    if ($B10Cross -or $B12Files -or $B12Sort -or $B12Cross -or $B13Ping -or $B13References -or $B13Cross -or $B15Tabs -or $B15Cross -or $B16Cross -or $B16Catalog) {
        @'
enabled = true
window_secs = 60
default_source_per_minute = 1000
default_host_per_minute = 1000
default_tag_per_minute = 1000
'@ | Set-Content -LiteralPath (Join-Path $config 'execution_limits.toml') -Encoding utf8
    }
    if ($B11Cross) {
        @'
[[policies]]
name = "Windows B11 review test"
hosts = ["stage-worker"]
command_pattern = "echo B11_LINK_*"
requires_approval = true
ttl_secs = 60
'@ | Set-Content -LiteralPath (Join-Path $config 'approval_policies.toml') -Encoding utf8NoBOM
    }
    $daemonStarted = $true
    Invoke-Cli @('daemon', 'start')
    Wait-Until { (Invoke-RestMethod "$daemonUrl/health" -NoProxy -TimeoutSec 2).ok } 'Isolated daemon did not become healthy'
    $token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
    Check (@(Api '/hosts').Count -eq 9) 'Fixture inventory did not contain nine hosts'
    Start-App
    Ensure-Sidebar
    Wait-Until { (Host-Row 'prod-api') -and (Visible 'HostGroup-alpha') } 'Initial fixture inventory did not render'
    if ($B19Version) {
        & "$PSScriptRoot/review-b19-version.ps1"
        return
    }
    if ($B18Trust) {
        & "$PSScriptRoot/review-b12-files.ps1"
        return
    }
    if ($B15Tabs) {
        & "$PSScriptRoot/review-b15-tabs.ps1"
        return
    }
    if ($B14Cross -or $B15Cross -or $B16Cross -or $B16Catalog) {
        & "$PSScriptRoot/review-b14-cross.ps1"
        return
    }
    if ($B13Ping) {
        & "$PSScriptRoot/review-b13-ping.ps1"
        return
    }
    if ($B13References) {
        & "$PSScriptRoot/review-b13-references.ps1"
        return
    }
    if ($B13Cross) {
        & "$PSScriptRoot/review-b13-cross.ps1"
        return
    }
    if ($B12Files) {
        & "$PSScriptRoot/review-b12-files.ps1"
        return
    }
    if ($B12Sort) {
        . "$PSScriptRoot/review-b12-sort.ps1"
        return
    }
    if ($B12Cross) {
        & "$PSScriptRoot/review-b12-cross.ps1"
        return
    }
    if ($B11Cross) {
        & "$PSScriptRoot/review-b11-cross.ps1"
        return
    }
    if ($B10Cross) {
        & "$PSScriptRoot/review-b10-cross.ps1"
        return
    }
    if ($B9Cross) {
        & "$PSScriptRoot/review-b9-cross.ps1"
        return
    }
    if ($B8Cross) {
        & "$PSScriptRoot/review-b8-cross.ps1"
        return
    }
    if ($B7Cross) {
        & "$PSScriptRoot/review-b7-cross.ps1"
        return
    }
    if ($B6Cross) {
        & "$PSScriptRoot/review-b6-cross.ps1"
        return
    }
    if ($B5Cross) {
        & "$PSScriptRoot/review-b5-cross.ps1"
        return
    }
    Set-Value Search '预发分组 stage-'
    Expect-Matches 2
    Wait-Until { (Host-Row 'stage-api') -and (Host-Row 'stage-worker') } 'Multiword search did not match both stage aliases'
    Invoke-Ui HostFilterReset
    Wait-Until { (Get-Value Search) -eq '' -and !(Visible HostFilterCount) } 'Reset did not clear text and counts'
    Pass 'Nine profiles, stable group IDs, same-address aliases, and mixed Chinese multiword search'

    Set-Facet Env Value-Prod
    Expect-Matches 3
    Set-Facet Env Value-Stage
    Expect-Matches 5
    Set-Facet Tags Value-blue
    Expect-Matches 3
    Set-Facet Owner Unset
    Expect-Matches 1
    Keys '{ESC}'
    Wait-Until { Host-Row '生产日志' } 'Owner unset did not isolate the Chinese alias'
    Check (!(Host-Row 'prod-api') -and !(Host-Row 'stage-worker')) 'Cross-field AND left mismatched rows visible'
    Set-Value Search 'no-such-b4-host'
    Expect-Matches 0
    Wait-Until { (Label HostEmpty) -eq '没有匹配的主机' } 'Zero matches did not show the matching empty state'
    Invoke-Ui HostFilterReset
    Wait-Until { !(Visible HostFilterCount) -and (Host-Row 'prod-api') } 'Facet and query reset did not restore the list'
    Pass 'Env OR, tag AND, owner unset, count, zero matches, and combined search reset'

    Invoke-Ui HostFieldsButton
    Invoke-Ui HostField-Env
    Wait-Until { (Host-Row 'prod-api').Current.Name -like '*环境：Prod*' } 'Selected display field did not appear'
    Invoke-Ui HostFieldsButton
    Invoke-Ui HostField-Tags
    Wait-Until { (Host-Row 'prod-api').Current.Name -like '*标签：ssh、blue*' } 'Multiple display fields did not appear'

    Invoke-Ui 'HostGroup-alpha'
    Wait-Until { (Label 'HostGroup-alpha') -like '展开分组*' -and !(Host-Row 'prod-api') } 'Alpha did not fold'
    Invoke-Ui 'HostGroup-beta'
    Invoke-Ui 'HostGroup-old'
    Wait-Until { (Label HostEmpty) -like '所有分组均已折叠*' } 'All folded was not distinguished from zero matches'
    Set-Value Search 'prod-'
    Expect-Matches 2
    Wait-Until { (Host-Row 'prod-api') -and (Label 'HostGroup-alpha') -like '筛选期间已展开*' } 'Search did not temporarily expand folded alpha'
    Invoke-Ui HostFilterReset
    Wait-Until { !(Host-Row 'prod-api') -and (Label 'HostGroup-alpha') -like '展开分组*' } 'Clearing search did not restore alpha fold'

    Set-Mode LayoutCompact '紧凑'
    Wait-Until { Host-Row 'prod-api' } 'Compact inherited Standard folding'
    Invoke-Ui 'HostGroup-beta'
    Set-Mode LayoutFocus '专注'
    Wait-Until { (Label 'HostGroup-beta') -like '收起分组*' } 'Focus inherited Compact folding'
    Invoke-Ui 'HostGroup-alpha'
    Set-Mode LayoutStandard '标准'
    Wait-Until { (Label HostEmpty) -like '所有分组均已折叠*' } 'Standard folds were not restored'
    $stored = Get-Content -Raw -LiteralPath $layoutFile | ConvertFrom-Json
    Check ($stored.Standard.CollapsedGroups.alpha -and $stored.Standard.CollapsedGroups.beta -and
        $stored.Compact.CollapsedGroups.beta -and !$stored.Compact.CollapsedGroups.alpha -and
        $stored.Focus.CollapsedGroups.alpha -and !$stored.Focus.CollapsedGroups.beta -and
        'Env' -in $stored.HostDisplayFields -and 'Tags' -in $stored.HostDisplayFields) 'Persisted mode data disagreed with rendered state'
    Write-Json 'layout-before-restart.json' $stored
    Check ($app.CloseMainWindow()) 'Could not close candidate for restart'
    Check ($app.WaitForExit(12000)) 'Candidate did not exit cleanly before restart'
    Start-App
    Ensure-Sidebar
    Wait-Until { (Label HostEmpty) -like '所有分组均已折叠*' } 'Folds did not survive restart'
    Pass 'Stable folds in all three modes, temporary expansion, field persistence, and restart'

    $null = Api '/host-groups' POST @{ id = 'alpha'; name = '应用分组已重命名'; sort_order = 1 }
    Invoke-Ui Discover
    Wait-Until { (Label 'HostGroup-alpha') -like '展开分组*应用分组已重命名*' } 'Group rename lost its saved fold'
    Set-Value Search 'prod-'
    Expect-Matches 2
    Toggle HostMultiSelect
    Wait-Until { (Ui HostMultiSelect).Current.HelpText -eq '多选已开启' } 'Batch selection did not turn on'
    Select-Host 'prod-api' -add
    Select-Host 'prod-console' -add
    Wait-Until { (Label HostBatchCount) -eq '已选 2 台' } 'Same-address aliases were not selected independently'
    Set-Value Search 'prod-api'
    Expect-Matches 1
    Wait-Until { (Label HostBatchHidden) -like '*1 台*' -and (Label HostBatchCount) -eq '已选 2 台' } 'Batch did not retain and report hidden selections'
    Invoke-Ui HostBatchHidden
    Wait-Until { (Label HostBatchHiddenNames) -eq 'prod-console' } 'Hidden batch detail did not identify the exact alias'
    Keys '{ESC}'
    $prior = @(Api '/hosts' | Where-Object name -CEQ 'prod-api')[0]
    $rename = $prior.PSObject.Copy()
    $rename.name = 'prod-api-renamed'
    $null = Api '/hosts' PUT @{ intent = 'update'; original_name = 'prod-api'; expected = $prior; host = $rename }
    Invoke-Ui Discover
    Wait-Until { (Host-Row 'prod-api-renamed') -and (Label HostBatchCount) -eq '已选 1 台' } 'Host rename retargeted or lost the wrong batch selection'
    Check (!(Host-Row 'prod-api') -and (Label HostBatchHidden) -like '*1 台*' -and
        !(Ui HostBatchDelete).Current.IsEnabled) 'A renamed or hidden host became a deletion target'
    Invoke-Ui HostBatchClear
    Wait-Until { !(Visible HostBatchHidden) -and (Label HostBatchCount) -eq '勾选主机' } 'Batch clear left hidden aliases selected'
    Toggle HostMultiSelect
    Pass 'Group rename keeps its fold, host rename never retargets a batch, and hidden aliases can be reviewed and cleared'

    Wait-Until { (Host-Row 'prod-api-renamed').Current.Name -like '*环境：Prod*标签：ssh、blue*' } 'Display fields did not survive restart'
    Set-Value Search 'prod-'
    Expect-Matches 2
    (Ui Search).SetFocus()
    Keys '{DOWN}'
    Wait-Until { Selected-Alias 'prod-api-renamed' } 'Down did not reach the first real host'
    Keys '{DOWN}'
    Wait-Until { Selected-Alias 'prod-console' } 'Down did not reach the next host'
    Keys '{UP}'
    Wait-Until { Selected-Alias 'prod-api-renamed' } 'Up did not return to the preceding host'
    Set-Value Search 'prod-console'
    Expect-Matches 1
    Check (!(Selected-Alias 'prod-console') -and !(Ui OpenHost).Current.IsEnabled) 'Narrowing silently selected a different host'
    Keys '{ENTER}'
    Check (@((Api '/sessions/usage').sessions).Count -eq 0) 'Enter opened an unselected host'

    Resize-App 830
    Ensure-Sidebar
    Set-Facet Env Value-Prod
    Keys '{ESC}'
    Locate 'stage-worker'
    Check ((Get-Value Search) -eq 'prod-console') 'Locate rewrote the search'
    Check ((Label HostFilterCount) -like '*匹配 1 / 9 台*已定位 stage-worker*') 'Locate changed the filter match count or did not identify the revealed alias'
    $idleSessions = @((Api '/sessions/usage').sessions)
    $idleCounts = @(Get-LoginCount $left; Get-LoginCount $right)
    Check ($idleSessions.Count -eq 0 -and $idleCounts[0] -eq 0 -and $idleCounts[1] -eq 0) 'Browsing or locating started an SSH connection'
    Pass 'Arrow keys go to real host rows; filter narrowing and narrow-overlay locate cause zero SSH connections'

    Invoke-Ui OpenHost
    Wait-Until { (Label Bytes) -eq '已收到远端输出' -and (Label TitleLabel) -eq 'stage-worker' } 'Explicitly selected SSH target did not produce terminal output' 30
    Wait-Until {
        $active = @((Api '/sessions/usage').sessions)
        $active.Count -eq 1 -and $active[0].host -ceq 'stage-worker' -and !$active[0].pending
    } 'Real daemon session did not belong to the explicitly selected alias'
    $active = @((Api '/sessions/usage').sessions)
    $sessionId = $active[0].id
    $connectedCounts = @(Get-LoginCount $left; Get-LoginCount $right)
    Check ($connectedCounts[0] -eq 0 -and $connectedCounts[1] -eq 1) 'The wrong OpenSSH server accepted a connection or the selected server accepted more than one'
    Locate 'prod-api-renamed'
    $after = @((Api '/sessions/usage').sessions)
    $finalCounts = @(Get-LoginCount $left; Get-LoginCount $right)
    Check ($after.Count -eq 1 -and $after[0].id -ceq $sessionId -and $after[0].host -ceq 'stage-worker' -and
        (Label TitleLabel) -eq 'stage-worker' -and $finalCounts[0] -eq 0 -and $finalCounts[1] -eq 1) 'Locate switched the active terminal or opened another connection'
    Write-Json 'ssh-target.json' @{ initialLogins = $idleCounts; explicitLogins = $connectedCounts; finalLogins = $finalCounts
        before = $idleSessions; selected = $active; afterLocate = $after }
    Write-Json 'layout-after-locate.json' (Get-Content -Raw -LiteralPath $layoutFile | ConvertFrom-Json)
    Pass 'One real SSH login only on the selected fixture and alias; locating another alias preserves the active PTY'
}
catch {
    $failure = "$($_.Exception.Message) $($_.ScriptStackTrace)"
    Write-Host "FAIL $failure"
}
finally {
    if ($app -and !$app.HasExited) {
        $app.Kill()
        [void]$app.WaitForExit(5000)
    }
    if ($daemonStarted) {
        try { Invoke-Cli @('daemon', 'stop') } catch { Write-Host "Fixture daemon cleanup: $($_.Exception.Message)" }
    }
    foreach ($fixture in $fixtures) {
        & $docker rm -f $fixture.Container *> $null
        if (!$fixture.Process.WaitForExit(5000)) { $fixture.Process.Kill() }
        $fixture.Process.Dispose()
    }
    $target = [IO.Path]::GetFullPath($temp)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($target.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($target) -like 'a2s-hosts-review-*') {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Json 'result.json' ([ordered]@{
        package = $packageRoot; commit = $versions.baseCommit; exe_sha256 = (Get-FileHash -LiteralPath $exe).Hash
        checks = $checks.ToArray(); failure = $failure
    })
}
if ($failure) { throw $failure }
