#requires -Version 7.3
<#
Run on the WinUI desktop with pwsh -STA -File review-b15-directory.ps1 -Package <unpacked package> -OutputDirectory <evidence>.
Use -FixtureOnly for the real daemon/OpenSSH contract checks without launching WinUI.
DockerPath selects the CLI and DOCKER_HOST selects the daemon. This script creates three isolated fixtures.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$FixtureOnly,
    [string]$DockerPath = 'docker.exe'
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA for the WinUI checks.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
    Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class RegisteredDirectoryReviewWindow {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
"@
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$daemonPath = Join-Path $packageRoot 'tools/agent2ssh-daemon.exe'
foreach ($file in $appPath, $cli, $daemonPath) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$docker = (Get-Command $DockerPath -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [Guid]::NewGuid().ToString('N').Substring(0,12)
$image = 'agent2ssh-windows-sshd:local'
$label = 'io.agent2ssh.b15-directory'
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b15-directory-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b15-directory-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$ports = [Collections.Generic.HashSet[int]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$stages = [Collections.Generic.List[string]]::new()
$eastAlias = 'b15-east'
$westAlias = 'b15-west'
$scopedAlias = 'b15-scoped'
$hostAlias = 'stage-worker'
$keyName = 'b15-directory-key'
$app = $editor = $local = $east = $west = $failure = $null

. "$PSScriptRoot/registered-selection.ps1"
function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 25) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if ($value = & $condition) { return $value } }
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException', 'HttpResponseException',
                'HttpRequestException', 'WebException', 'TaskCanceledException') { throw }
        }
        Start-Sleep -Milliseconds 120
    } while ($clock.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Port {
    do {
        $socket = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $socket.Start()
        try { $port = $socket.LocalEndpoint.Port } finally { $socket.Stop() }
    } until ($ports.Add($port))
    $port
}
function Save-Evidence([string]$name, $data) {
    ConvertTo-Json -InputObject $data -Depth 20 |
        Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8
}
function Spawn([string]$file, [string[]]$arguments, $service, [switch]$relay, [switch]$redirect) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.WorkingDirectory = if ($file -in $appPath, $cli, $daemonPath) { Split-Path -Parent $file } else { $temp }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -ne $appPath
    $start.RedirectStandardOutput = $start.RedirectStandardError = $redirect.IsPresent
    $start.RedirectStandardInput = $file -eq $docker
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if ($service) {
        foreach ($variable in 'AGENT2SSH_CONFIG_DIR', 'APPDATA', 'LOCALAPPDATA') {
            $start.Environment[$variable] = $service.config
        }
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $service.config 'layout'
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = if ($relay) { $service.relay } else { $service.address }
        foreach ($variable in 'AGENT2SSH_DAEMON_URL', 'AGENT2SSH_DAEMON_TOKEN', 'COMPLETE') {
            [void]$start.Environment.Remove($variable)
        }
    }
    $process = [Diagnostics.Process]::Start($start)
    $children.Add($process)
    $process
}
function Invoke-FixtureCli($service, [string[]]$arguments, [switch]$daemonLifecycle) {
    $process = Spawn $cli $arguments $service -redirect:(!$daemonLifecycle)
    if (!$daemonLifecycle) { $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.ReadToEndAsync() }
    Check ($process.WaitForExit(20000) -and $process.ExitCode -eq 0) "Fixture CLI $($arguments -join ' ') failed."
    if (!$daemonLifecycle) {
        Check ($stdout.Wait(4000) -and $stderr.Wait(4000)) 'Fixture CLI output did not close.'
        $stdout.GetAwaiter().GetResult()
    }
}
function Api($service, [string]$path, [string]$method = 'GET', $data = $null, [switch]$relay, [switch]$raw) {
    $address = if ($relay) { $service.relay } else { $service.address }
    $params = @{ Uri = "http://$address$path"; Method = $method; NoProxy = $true; TimeoutSec = 45
        Headers = @{ Authorization = "Bearer $($service.token)" } }
    if ($relay -and $service.health) { $params.Headers['x-agent2ssh-workflow-instance'] = $service.health.instance_id }
    if ($null -ne $data) { $params.ContentType = 'application/json'; $params.Body = ConvertTo-Json $data -Depth 15 -Compress }
    if ($raw) { return Invoke-WebRequest @params -SkipHttpErrorCheck }
    Invoke-RestMethod @params
}
function Relay($service, [string]$operation, [hashtable]$extra = @{}) {
    Invoke-RestMethod "http://$($service.control)/$operation" -NoProxy -TimeoutSec 5 -Method Post -ContentType 'application/json' -Body (
        (@{ op = $operation } + $extra) | ConvertTo-Json -Depth 12 -Compress)
}
function Docker-Command([string[]]$arguments) {
    $lines = & $docker @arguments
    Check ($LASTEXITCODE -eq 0) "Isolated Docker command $($arguments[0]) failed."
    ($lines -join "`n").Trim()
}
function Assert-Container($service) {
    $actual = Docker-Command @('inspect', '--format', ('{{index .Config.Labels "' + $label + '"}}'), $service.container)
    Check ($actual -ceq $run) 'Dedicated SSH container label mismatched.'
}
function Host-Profile($service, [string]$name, [string]$group, [string]$environment,
    [string]$role, [string]$owner, [string[]]$tags) {
    @{ name = $name; group = $group; env = $environment; role = $role; owner = $owner; tags = $tags
        host = '127.0.0.1'; user = $service.user; port = $service.sshPort; key_path = $service.key }
}
function Fixture([string]$side, [string]$letter) {
    $service = @{
        config = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName
        address = "127.0.0.1:$(Port)"; relay = "127.0.0.1:$(Port)"; control = "127.0.0.1:$(Port)"
        sshPort = (Port); container = "a2s-b15-directory-$run-$side"
    }
    $services.Add($service)
    $sshd = Spawn $docker @('run','--pull=never','--rm','-i','--name',$service.container,
        '--label',"$label=$run",'--publish',"127.0.0.1:$($service.sshPort):$($service.sshPort)",
        '-e','A2S_FIXTURE_LISTEN=0.0.0.0',$image,"$($service.sshPort)",'/tmp/fixture-client','sftp',$letter) $null -redirect
    $hello = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(40)).GetAwaiter().GetResult()
    Check ($hello -match '^READY (.+)$') "OpenSSH $side is not ready."
    $service.user = $hello.Substring(6)
    Assert-Container $service
    $keys = [IO.Directory]::CreateDirectory((Join-Path $service.config 'keys')).FullName
    $service.key = Join-Path $keys $keyName
    $null = Docker-Command @('cp', "$($service.container):/tmp/fixture-client", $service.key)
    $hosts = @(Host-Profile $service $hostAlias 'beta' 'Stage' 'worker' 'Alice' @('Blue', 'queue'))
    if ($side -ceq 'East') {
        $hosts += Host-Profile $service 'stage-check' 'beta' 'Stage' 'api' ' ' @('Blue')
        $hosts += Host-Profile $service 'prod-api' 'alpha' 'prod' 'api' 'Bob' @('Blue')
        $hosts += Host-Profile $service 'legacy-blank' 'default' ' ' ' ' ' ' @(' ')
    }
    $groups = @(
        @{ id = 'beta'; name = "$side Staging"; sort_order = 1 }
        @{ id = 'alpha'; name = "$side Production"; sort_order = 2 }
    )
    @{ schema_version = 1; hosts = $hosts; groups = $groups } | ConvertTo-Json -Depth 10 |
        Set-Content -LiteralPath (Join-Path $service.config 'hosts.json') -Encoding utf8NoBOM
    $service.startAttempted = $true
    Invoke-FixtureCli $service @('daemon','start') -daemonLifecycle
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    $service.health = Await {
        $health = Api $service '/health'
        if ($health.ok) { $health }
    } "Daemon $side is not ready."
    $actual = $service.health.config_dir -replace '^[\\]{2}\?[\\]', ''
    Check ($actual -eq $service.config -and 'remote.workflow.connection_control' -in $service.health.capabilities) "Daemon $side does not match the fixture."
    $null = Spawn $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),'--listen',$service.relay.Split(':')[1],
        '--upstream',$service.address,'--control',$service.control.Split(':')[1]) $null -redirect
    $null = Await { Relay $service stats } "Relay $side is not ready."
    $service
}
function Register-Fixtures {
    @"
[[remotes]]
alias = "$eastAlias"
url = "http://$($east.relay)"
token = "$($east.token)"

[[remotes]]
alias = "$westAlias"
url = "http://$($west.relay)"
token = "$($west.token)"

[[remotes]]
alias = "$scopedAlias"
url = "http://$($east.relay)"
token = "$($east.token)"
[remotes.scope]
allowed_hosts = ["$hostAlias"]
"@ | Set-Content -LiteralPath (Join-Path $local.config 'remotes.toml') -Encoding utf8NoBOM
    (Invoke-FixtureCli $local @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision
}
function Bind([string]$alias) {
    Api $local '/remote-workflow/bind' POST @{ alias = $alias; registry = $revision } -relay
}
function Snapshot($service) {
    Assert-Container $service
    $rows = @((Api $service '/connections') | Where-Object host -CEQ $hostAlias)
    Check ($rows.Count -eq 1) 'Expected one status for the shared alias.'
    @{
        instance = $service.health.instance_id
        ssh_port = $service.sshPort
        logins = [int](Docker-Command @('exec',$service.container,'bash','/tmp/a2s-sftp-login-count'))
        retained = $rows[0].connected
        pty = @((Api $service '/sessions/usage').sessions).Count
        hosts_hash = (Get-FileHash -LiteralPath (Join-Path $service.config 'hosts.json')).Hash
    }
}
function Reset-Trace { foreach ($service in $local, $east, $west) { $null = Relay $service reset } }
function Assert-Effects([string]$name, [int]$connects) {
    $requests = [ordered]@{}
    $snapshots = [ordered]@{}
    foreach ($item in @{ broker = $local; east = $east; west = $west }.GetEnumerator()) {
        $requests[$item.Key] = @((Relay $item.Value stats).requests)
        $snapshots[$item.Key] = Snapshot $item.Value
    }
    $registryHash = (Get-FileHash -LiteralPath (Join-Path $local.config 'remotes.toml')).Hash
    Save-Evidence $name @{ requests = $requests; services = $snapshots; registry_sha256 = $registryHash }
    Check ($registryHash -ceq $baseline.registry) "$name changed the registration."
    foreach ($side in 'broker','east','west') {
        $request = @($requests[$side] | Where-Object { $_.method -ceq 'POST' -and $_.path -match '/connections/' })
        $expected = if ($side -ceq 'west') { 0 } else { $connects }
        Check ($request.Count -eq $expected) "$name made an unexpected connection request on $side."
        if ($expected) {
            $path = if ($side -ceq 'broker') { "$eastPrefix/connections/$hostAlias/connect" } else { "/connections/$hostAlias/connect" }
            Check ($request[0].path -ceq $path) "$name sent a request to a different target."
        }
        $dangerous = @($requests[$side] | Where-Object {
            $_.path -match '/terminal(?:[/?]|$)' -or
                ($_.method -in 'DELETE','PUT','PATCH','POST' -and $_.path -match '/host-groups(?:[/?]|$)')
        })
        $current = $snapshots[$side]
        $logins = if ($side -ceq 'east') { $connects } else { 0 }
        Check ($dangerous.Count -eq 0 -and $current.hosts_hash -ceq $baseline[$side].hosts_hash -and
            $current.logins -eq $logins -and $current.retained -eq ($logins -gt 0) -and $current.pty -eq 0) "Unexpected remote effects on $side."
    }
    $stages.Add($name)
    Write-Host "PASS $name"
}

function Property([string]$kind, $value) {
    $element = [Windows.Automation.AutomationElement]
    $property = switch ($kind) {
        id { $element::AutomationIdProperty }
        pid { $element::ProcessIdProperty }
        name { $element::NameProperty }
        selectable { $element::IsSelectionItemPatternAvailableProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $value)
}
function Find($scope, $condition) {
    if ($scope) { $scope.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition) }
}
function App-Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, (Property pid $app.Id))
}
function Window-With([string]$id) {
    App-Windows | Where-Object { Find $_ (Property id $id) } | Select-Object -First 1
}
function Ui([string]$id, [switch]$popup) {
    $node = Find $editor (Property id $id)
    if ($node) { return $node }
    if ($popup) {
        App-Windows | ForEach-Object { Find $_ (Property id $id) } | Select-Object -First 1
    }
}
function Control([string]$suffix) { Ui "RegisteredConnections$suffix" }
function Visible($node) { $node -and !$node.Current.IsOffscreen }
function Enabled([string]$suffix) {
    ($node = Control $suffix) -and !$node.Current.IsOffscreen -and $node.Current.IsEnabled
}
function Text([string]$suffix) {
    if ($node = Control $suffix) {
        if ($node.Current.HelpText) { $node.Current.HelpText } else { $node.Current.Name }
    }
}
function Invoke-Node($node) { $node.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Click([string]$id) {
    Invoke-Node (Await { if (Enabled $id) { Control $id } } "Unavailable $id.")
}
function Choice($scope, [string]$name, [switch]$prefix) {
    if (!$scope) { return }
    foreach ($item in $scope.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true))) {
        if (!$item.Current.IsEnabled) { continue }
        $labels = @($item.Current.Name) + @($item.FindAll([Windows.Automation.TreeScope]::Descendants,
            [Windows.Automation.Condition]::TrueCondition) | ForEach-Object { $_.Current.Name })
        if ($name -cin $labels -or ($prefix -and $item.Current.Name.StartsWith($name, [StringComparison]::Ordinal))) { return $item }
    }
}
function Select-Combo($scope, [string]$id, [string]$name) {
    $combo = Await { $node = Find $scope (Property id $id); if ($node -and $node.Current.IsEnabled) { $node } } "Unavailable $id."
    $expand = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    try {
        $item = Await {
            $node = Choice $combo $name
            if (!$node) { $node = App-Windows | ForEach-Object { Choice $_ $name } | Select-Object -First 1 }
            $node
        } "Missing $name in $id."
        try { $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select() }
        catch [System.Management.Automation.MethodInvocationException] {
            if ($id -notlike '*Service') { throw }
        }
    }
    finally { try { $expand.Collapse() } catch [InvalidOperationException], [Windows.Automation.ElementNotAvailableException] {} }
    $null = Await {
        $current = Find $scope (Property id $id)
        if (!$current -or !$current.Current.IsEnabled) { return $false }
        $selected = $current.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        $selected.Count -eq 1 -and $selected[0].Current.Name -ceq $name
    } "Selection did not settle on $name in $id."
}
function Set-Search([string]$query) {
    (Control Search).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($query)
}
function Read-Search { (Control Search).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value }
function Matches([int]$count, [int]$total = 4) {
    $null = Await { (Text MatchCount) -like "匹配 $count / $total 台*" } "Expected $count of $total matches, got $(Text MatchCount)."
}
function Select-Host([string]$name = $hostAlias) {
    $node = Await { Control "Host-$name" } "Missing host row $name."
    $node.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    $null = Await { (Text Detail) -like "$name · *" } "Could not select $name."
}
function Exact-Target($service) {
    $selection = (Control HostList).GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    $selection.Count -eq 1 -and $selection[0].Current.AutomationId -ceq "RegisteredConnectionsHost-$hostAlias" -and
        (Text Detail) -like "$hostAlias*:$($service.sshPort)*"
}
function Open-Menu([string]$id, [string]$windowControl) {
    Focus-Window $main
    Invoke-Node (Await { Find $main (Property id 'TopMenuTools') } 'Main menu unavailable.')
    Expand-ReviewRegisteredMenu $main
    Invoke-Node (Await {
        App-Windows | ForEach-Object { Find $_ (Property id $id) } | Select-Object -First 1
    } "Missing $id.")
    Await { Window-With $windowControl } "Window for $id did not open."
}
function Focus-Window($scope) {
    $handle = [IntPtr]$scope.Current.NativeWindowHandle
    $null = Await {
        Check (!$app.HasExited -and $scope.Current.ProcessId -eq $app.Id) 'The candidate window has closed.'
        if ([RegisteredDirectoryReviewWindow]::GetForegroundWindow() -eq $handle) { return $true }
        [void][RegisteredDirectoryReviewWindow]::SetForegroundWindow($handle)
        try { $scope.SetFocus() } catch {}
        [RegisteredDirectoryReviewWindow]::GetForegroundWindow() -eq $handle
    } 'Could not focus the isolated candidate.'
}
function Start-Desktop {
    $prior = @((Relay $local stats).requests | Where-Object { $_.method -ceq 'GET' -and $_.path -ceq '/connections' }).Count
    $script:app = Spawn $appPath @() $local -relay
    $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
    $script:main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    $null = Await { (Find $main (Property name "daemon $($local.health.pid)")) -or
        @((Relay $local stats).requests | Where-Object { $_.method -ceq 'GET' -and $_.path -ceq '/connections' }).Count -gt $prior
    } 'WinUI did not connect to the test broker.'
    $script:editor = Open-Menu MenuRegisteredConnections RegisteredConnectionsService
}
function Service([string]$alias) {
    Select-Combo $editor RegisteredConnectionsService $alias
    $null = Await { (Text Status) -like "*$alias*可读主机*" -and (Enabled Search) } 'Registered inventory did not load.'
}
function Set-Facet([string]$field, [string[]]$choices) {
    $id = "RegisteredConnectionsFilter-$field"
    if (!(Visible (Ui $id -popup))) { Click Filter }
    $expander = Await { $node = Ui $id -popup; if (Visible $node) { $node } } "Missing filter $field."
    $expand = $null
    $toggleHeader = $null
    if ($expander.TryGetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$expand)) {
        if ($expand.Current.ExpandCollapseState -ne 'Expanded') { $expand.Expand() }
    } else {
        foreach ($child in $expander.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition)) {
            if ($child.TryGetCurrentPattern([Windows.Automation.TogglePattern]::Pattern, [ref]$toggleHeader)) {
                if ($toggleHeader.Current.ToggleState -eq 'Off') { $toggleHeader.Toggle() }
                break
            }
        }
    }
    foreach ($choice in $choices) {
        $node = Await { $candidate = Ui "$id-$choice" -popup; if (Visible $candidate) { $candidate } } "Missing option $choice."
        $node.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    }
    if ($expand) { $expand.Collapse() }
    elseif ($toggleHeader) { $toggleHeader.Toggle() }
}
function Reveal-FromKey {
    $keys = Open-Menu MenuRegisteredKeys RegisteredKeysService
    Select-Combo $keys RegisteredKeysService $eastAlias
    $list = Find $keys (Property id RegisteredKeysList)
    $row = Await { Choice $list $keyName -prefix } 'Managed fixture key missing.'
    $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    $reference = "RegisteredKeysReferenceHost-$hostAlias"
    if (!(Visible (Find $keys (Property id $reference)))) {
        Invoke-Node (Await { Find $keys (Property id RegisteredKeysReferenceToggle) } 'Missing key references.')
    }
    Invoke-Node (Await { $button = Find $keys (Property id $reference); if (Visible $button) { $button } } 'Target reference not visible.')
    $null = Await { (Exact-Target $east) -and (Text Result) -like "*已定位主机*$hostAlias*" } 'The key did not select the exact East host.'
}
function Toggle-DisplayOwner {
    Click Display
    $option = Await { Ui RegisteredConnectionsDisplay-owner -popup } 'Owner display option missing.'
    $option.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    $null = Await { (Text Display) -like '*（1）*' } 'Owner display preference did not apply.'
}
function Close-Filters {
    Focus-Window $editor
    [Windows.Forms.SendKeys]::SendWait('{ESC}')
    $null = Await { !(Visible (Ui RegisteredConnectionsFilter-env -popup)) } 'Filter popup did not close.'
}
function Desktop-Directory {
    Start-Desktop
    Service $scopedAlias
    Matches 1 1
    Check ((Text Status) -match '缺少分组读取权限' -and (Text Group-beta) -like '*beta*' -and
        !(Control 'Host-prod-api')) 'Scoped directory leaked unavailable group or host metadata.'
    Select-Host
    Check (!(Enabled Connect) -and (Text Detail) -like '*状态不可用*') 'Scoped host enabled connection control.'

    Service $eastAlias
    Matches 4
    Select-Host
    Check (Exact-Target $east) 'Initial selection resolved to the wrong East address.'
    foreach ($order in '别名升序','别名降序','地址升序','地址降序','保持连接状态升序','保持连接状态降序','默认顺序') {
        Select-Combo $editor RegisteredConnectionsSort $order
        $null = Await { (Exact-Target $east) -and (Enabled Connect) } "Lost selected East host for $order"
    }
    Write-Host 'PASS B18 seven registered directory orders preserve the selected endpoint.'
    Click Group-beta
    $null = Await { !(Enabled Connect) -and !(Control "Host-$hostAlias") -and (Text Detail) -like '*已隐藏*' } 'Fold did not suspend the selected host.'
    Set-Search 'Staging stage-worker'
    Matches 1
    $null = Await { (Exact-Target $east) -and (Text Group-beta) -like '筛选期间已展开*' } 'Search did not temporarily restore the folded selection.'
    Click ClearFilters
    Matches 4
    Check (!(Enabled Connect) -and (Text Group-beta) -like '展开分组*') 'Clearing search did not restore the fold.'

    Select-Combo $editor RegisteredConnectionsSort '保持连接状态升序'
    Toggle-DisplayOwner
    Set-Facet env @('value-Stage', 'value-prod')
    Matches 3
    Set-Facet role @('value-api')
    Matches 2
    Set-Facet owner @('unset')
    Matches 1
    Set-Facet tags @('value-Blue')
    Matches 1
    Close-Filters
    Set-Search 'Staging stage-worker'
    Matches 0
    Check (!(Enabled Connect) -and !(Enabled Disconnect) -and !(Enabled Reconnect)) 'Hidden selection can dispatch a connection operation.'
    Reveal-FromKey
    Matches 0
    Check ((Read-Search) -ceq 'Staging stage-worker' -and (Text Filter) -like '*（4）*' -and
        (Text MatchCount) -like "*已临时显示*$hostAlias*" -and (Text Display) -like '*（1）*') 'Locate lost a search, facet, or display preference.'
    $null = Await {
        @((Relay $local stats).requests | Where-Object { $_.method -ceq 'GET' -and $_.path -ceq "$eastPrefix/host-groups" }).Count -gt 0
    } 'WinUI did not read groups through the bound East endpoint.'
    Assert-Effects '02-ui-directory-filter-and-key-locate' 0

    Reset-Trace
    Click Connect
    $null = Await {
        $caption = Text ConfirmTarget
        $caption -like "*$eastAlias*" -and $caption -like "*$hostAlias*" -and $caption -like "*:$($east.sshPort)*"
    } 'Connection confirmation targeted the wrong service or route.'
    $primary = [Windows.Automation.AndCondition]::new((Property id 'PrimaryButton'), (Property name '保持连接'))
    Invoke-Node (Await { Find $editor $primary } 'Missing confirmation button.')
    $null = Await { (Enabled Refresh) -and (Text Result) -like '*服务已确认：保持连接*' -and
        (Text Detail) -like '*已保持*健康*' } 'No successful East connection receipt.'
    Assert-Effects '03-ui-east-connection-only' 1

    Reset-Trace
    Service $westAlias
    Matches 1 1
    Select-Host
    Check ((Exact-Target $west) -and (Read-Search) -ceq '' -and (Text Display) -ceq '显示字段' -and
        (Text Detail) -like '*未保持*' -and (Text Group-beta) -like '收起分组*West Staging*') 'West inherited East filtering, display, folding or route.'
    Service $eastAlias
    Matches 0
    Check ((Exact-Target $east) -and (Read-Search) -ceq 'Staging stage-worker' -and (Text Filter) -like '*（4）*') 'East did not recover its own directory state.'
    Check ((Enabled RestoreDirectory) -and !(Enabled ReturnOrigin) -and
        (Text MatchCount) -like "*已临时显示*$hostAlias*") 'East lost its reveal or retained an obsolete cross-window action.'
    Click ClearFilters
    Matches 4
    Check (!(Enabled Reconnect) -and (Text Group-beta) -like '展开分组*East Staging*') 'Clear did not restore East group folding.'

    $app.Kill()
    Check ($app.WaitForExit(5000)) 'Candidate did not exit for restart.'
    Start-Desktop
    Service $eastAlias
    Matches 4
    $sort = (Control Sort).GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    Check ($sort.Count -eq 1 -and $sort[0].Current.Name -ceq '保持连接状态升序' -and (Text Display) -like '*（1）*' -and
        (Text Group-beta) -like '展开分组*East Staging*' -and !(Control "Host-$hostAlias") -and
        (Read-Search) -ceq '' -and (Text Filter) -ceq '筛选') 'East did not restore only its durable preferences.'
    Service $westAlias
    $sort = (Control Sort).GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    Check ($sort.Count -eq 1 -and $sort[0].Current.Name -ceq '默认顺序' -and (Text Display) -ceq '显示字段' -and
        (Text Group-beta) -like '收起分组*West Staging*') 'West preferences changed after process restart.'
    # Compare the final read-only phase against the existing East retention.
    $writes = @((Relay $local stats).requests | Where-Object { $_.method -ceq 'POST' -and $_.path -match '/connections/' })
    Check ($writes.Count -eq 0 -and (Snapshot $east).logins -eq 1 -and (Snapshot $west).logins -eq 0) 'Switch or restart initiated another SSH connection.'
    foreach ($pair in @{ broker = $local; east = $east; west = $west }.GetEnumerator()) {
        $actual = Snapshot $pair.Value
        Check ($actual.hosts_hash -ceq $baseline[$pair.Key].hosts_hash -and $actual.pty -eq 0) 'Switch or restart changed configuration or PTY state.'
    }
    $stages.Add('04-ui-switch-and-restart-preferences')
    Write-Host 'PASS 04-ui-switch-and-restart-preferences'
}

try {
    $null = Docker-Command @('image','inspect','--format','{{.Id}}',$image)
    $local = Fixture 'Broker' 'a'
    $east = Fixture 'East' 'b'
    $west = Fixture 'West' 'a'
    $revision = Register-Fixtures
    $eastPrefix = "/remote-workflow/$eastAlias/$revision/$($east.health.instance_id)"
    $westPrefix = "/remote-workflow/$westAlias/$revision/$($west.health.instance_id)"
    $scopedPrefix = "/remote-workflow/$scopedAlias/$revision/$($east.health.instance_id)"
    $baseline = @{ broker = Snapshot $local; east = Snapshot $east; west = Snapshot $west
        registry = (Get-FileHash -LiteralPath (Join-Path $local.config 'remotes.toml')).Hash }
    Reset-Trace
    $eastBind = Bind $eastAlias
    $westBind = Bind $westAlias
    $scoped = Bind $scopedAlias
    $eastGroups = Api $local "$eastPrefix/host-groups" -relay
    $westGroups = Api $local "$westPrefix/host-groups" -relay
    $scopedGroups = Api $local "$scopedPrefix/host-groups" -relay -raw
    Check ($eastBind.health.instance_id -cne $westBind.health.instance_id -and
        ($eastBind.hosts | Where-Object name -CEQ $hostAlias).port -eq $east.sshPort -and
        ($westBind.hosts | Where-Object name -CEQ $hostAlias).port -eq $west.sshPort -and
        ($eastGroups | Where-Object id -CEQ 'beta').name -ceq 'East Staging' -and
        ($westGroups | Where-Object id -CEQ 'beta').name -ceq 'West Staging') 'Bound services did not isolate the same host alias and group ID.'
    Check (!$scoped.management -and $scopedGroups.StatusCode -eq 403 -and $scoped.hosts.Count -eq 1 -and
        $scoped.hosts[0].name -ceq $hostAlias) 'Scoped registration leaked hosts or group metadata.'
    $links = ((Api $local "$eastPrefix/keys" -relay) | Where-Object name -CEQ $keyName).host_references
    Check (@($links | Where-Object alias -CEQ $hostAlias).Count -eq 1) 'Fixture key lacks the intended host reference.'
    Assert-Effects '01-bound-inventory-and-scope' 0

    Reset-Trace
    if ($FixtureOnly) {
        $route = @($eastBind.routes | Where-Object { $_.profiles[0].name -ceq $hostAlias })
        Check ($route.Count -eq 1) 'No bound route for the real OpenSSH fixture.'
        $receipt = Api $local "$eastPrefix/connections/$hostAlias/connect" POST @{ expected_route = $route[0] } -relay
        Check ($receipt.ok) 'The broker did not confirm the East connection.'
        Assert-Effects '02-fixture-east-connection-only' 1
    } else { Desktop-Directory }
}
catch {
    $failure = $_
    Write-Host $_.ScriptStackTrace
    if ($editor -and $app -and !$app.HasExited) {
        try { Write-Host "State: $(Text Status) / $(Text Detail) / $(Text Result)" } catch {}
    }
    throw
}
finally {
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    foreach ($service in $services) {
        if ($service.startAttempted) {
            try { Invoke-FixtureCli $service @('daemon','stop') -daemonLifecycle }
            catch { Write-Warning 'Fixture daemon stop failed.' }
        }
        $actualLabel = & $docker inspect --format ('{{index .Config.Labels "' + $label + '"}}') $service.container 2>$null
        if ($LASTEXITCODE -eq 0 -and $actualLabel -ceq $run) { & $docker rm -f $service.container 2>$null | Out-Null }
    }
    foreach ($process in $children) {
        if (!$process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
        $process.Dispose()
    }
    $cleanPath = (Resolve-Path -LiteralPath $temp).Path
    if ((Split-Path -Leaf $cleanPath) -like 'a2s-b15-directory-*' -and
        (Split-Path -Parent $cleanPath).TrimEnd('\') -ieq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $cleanPath -Recurse -Force
    }
    Save-Evidence 'summary' @{
        passed = !$failure; fixture_only = $FixtureOnly.IsPresent; stages = $stages
        binary_sha256 = @{ winui = (Get-FileHash -LiteralPath $appPath).Hash
            cli = (Get-FileHash -LiteralPath $cli).Hash; daemon = (Get-FileHash -LiteralPath $daemonPath).Hash }
        error = if ($failure) { $failure.Exception.Message } else { $null }
    }
    Write-Host "Evidence at $evidence"
}
