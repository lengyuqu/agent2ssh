#requires -Version 7.3
<#
pwsh -STA -File review-b13-topology.ps1 -Package <unpacked package> -OutputDirectory <evidence>
Use -FixtureOnly for real daemon and Docker OpenSSH checks without opening WinUI.
Pass -DockerPath when the Docker CLI is not on PATH. DOCKER_HOST is inherited.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$FixtureOnly,
    [string]$DockerPath = 'docker.exe'
)

$ErrorActionPreference = 'Stop'
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA for the WinUI cases.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class B13TopologyWindow {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
}
'@
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$daemon = Join-Path $packageRoot 'tools/agent2ssh-daemon.exe'
foreach ($file in $appPath, $cli, $daemon) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$docker = (Get-Command $DockerPath -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [Guid]::NewGuid().ToString('N').Substring(0, 10)
$image = 'agent2ssh-windows-sshd:local'
$container = "a2s-b13-topology-$run"
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b13-topology-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$hostFile = Join-Path $config 'hosts.json'
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b13-topology-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$ports = [Collections.Generic.HashSet[int]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$stages = [Collections.Generic.List[string]]::new()
$containerStarted = $daemonStarted = $false
$app = $main = $topology = $health = $baseline = $failure = $null
$alpha = 'b13-topology-alpha'
$beta = 'b13-topology-beta'

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 25) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } }
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException', 'HttpResponseException',
                'HttpRequestException', 'WebException', 'TaskCanceledException') { throw }
        }
        Start-Sleep -Milliseconds 100
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Save-Evidence([string]$name, $data) {
    ConvertTo-Json -InputObject $data -Depth 16 |
        Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8
}
function Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($port))
    $port
}
function Spawn([string]$file, [string[]]$arguments, [string]$endpoint, [switch]$redirect) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -ne $appPath
    $start.WorkingDirectory = if ($file -in $cli, $appPath) { Split-Path -Parent $file } else { $temp }
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $start.Environment['AGENT2SSH_CONFIG_DIR'] = $config
    $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $config 'layout'
    $start.Environment['APPDATA'] = $config
    $start.Environment['LOCALAPPDATA'] = $config
    if ($endpoint) { $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $endpoint }
    $process = [Diagnostics.Process]::Start($start)
    $children.Add($process)
    $process
}
function Daemon([string]$action) {
    $process = Spawn $cli @('daemon', $action) $address
    Check ($process.WaitForExit(18000) -and $process.ExitCode -eq 0) "Fixture daemon $action failed."
}
function Api([string]$path, [string]$method = 'GET', $body, [string]$instance) {
    $request = @{ Uri = "http://$address$path"; Headers = @{ Authorization = "Bearer $token" }
        NoProxy = $true; TimeoutSec = 25; Method = $method }
    if ($instance) { $request.Headers['x-agent2ssh-workflow-instance'] = $instance }
    if ($null -ne $body) {
        $request.ContentType = 'application/json; charset=utf-8'
        $request.Body = ConvertTo-Json -InputObject $body -Depth 12 -Compress
    }
    Invoke-RestMethod @request
}
function Relay([string]$operation, [hashtable]$extra = @{}) {
    $request = @{ Uri = "http://127.0.0.1:$control/$operation"; NoProxy = $true; TimeoutSec = 5; Method = 'POST'
        ContentType = 'application/json'; Body = ((@{ op = $operation } + $extra) | ConvertTo-Json -Depth 10 -Compress) }
    Invoke-RestMethod @request
}
function Seed-Rule([string]$hostAlias, [string]$name, [int]$bind, [int]$port) {
    Api '/forwards' POST @{
        host = $hostAlias; name = $name; direction = 'local'; bind_port = $bind
        target_host = '127.0.0.1'; target_port = $port
    } $health.instance_id
}
function Login-Count {
    $lines = @(& $docker logs $container 2>&1)
    Check ($LASTEXITCODE -eq 0) 'Could not read the isolated sshd login log.'
    @($lines | Where-Object { "$_" -match 'Accepted publickey' }).Count
}
function Fixture-State {
    $listeners = [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
    $stats = @(Api '/forwards/stats') | ForEach-Object { $_ }
    [ordered]@{
        logins = (Login-Count)
        pty = @((Api '/sessions/usage').sessions).Count
        rules = @((Api '/forwards') | ForEach-Object { $_ } | Sort-Object id)
        statuses = @($stats | Sort-Object id | Select-Object id, state, listening, effective_port, active_connections)
        listeners = @($listeners | Where-Object { $_.Port -in $binds } | ForEach-Object Port | Sort-Object -Unique)
        hosts_sha256 = (Get-FileHash -LiteralPath $hostFile).Hash
    }
}
function Assert-State([string]$name, $before, [hashtable]$details = @{}) {
    $requests = @((Relay stats).requests)
    $details['request_counts'] = @($requests | Group-Object method, path | Select-Object Name, Count)
    $details['requests'] = $requests
    $details['before'] = $before
    $after = Fixture-State
    $details['after'] = $after
    Save-Evidence $name $details
    $writes = @($requests | Where-Object { $_.method -notin 'GET', 'HEAD' })
    $interactive = @($requests | Where-Object { $_.path -match '^/(terminal(?:[/?]|$)|exec|local-exec|forwards/control)' })
    Check ($writes.Count -eq 0 -and $interactive.Count -eq 0) "$name sent a mutation, execution or terminal request."
    foreach ($path in $details['required_reads']) {
        Check (@($requests | Where-Object { $_.method -eq 'GET' -and $_.path -ceq $path }).Count -gt 0) "$name did not re-read $path."
    }
    $unchanged = ($before | ConvertTo-Json -Depth 12 -Compress) -ceq ($after | ConvertTo-Json -Depth 12 -Compress)
    Check $unchanged "$name changed rules, listeners, SSH logins, sessions or host configuration."
    $stages.Add($name)
    Write-Host "PASS $name"
}

function App-Windows {
    $ae = [Windows.Automation.AutomationElement]
    $condition = [Windows.Automation.PropertyCondition]::new($ae::ProcessIdProperty, $app.Id)
    $ae::RootElement.FindAll([Windows.Automation.TreeScope]::Children, $condition)
}
function Ui($window, [string]$id) {
    if (!$window) { return $null }
    $ae = [Windows.Automation.AutomationElement]
    $condition = [Windows.Automation.PropertyCondition]::new($ae::AutomationIdProperty, $id)
    $window.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
}
function Shown($window, [string]$id) {
    $node = Ui $window $id
    if ($node -and !$node.Current.IsOffscreen) { $node }
}
function Ready($window, [string]$id) {
    $node = Shown $window $id
    if ($node -and $node.Current.IsEnabled) { $node }
}
function Wait-Pattern([scriptblock]$lookup, $pattern, [string]$message) {
    # WinUI can rebuild the popup between two UIA lookups. Retain the ready
    # pattern, then perform the single action outside the polling loop.
    $result = @{}
    Await {
        $element = & $lookup
        $value = $null
        if ($element -and $element.TryGetCurrentPattern($pattern, [ref]$value)) {
            $result.pattern = $value
            return $true
        }
        return $false
    } $message
    return $result.pattern
}
function Click($window, [string]$id) {
    $invoke = Wait-Pattern { Ready $window $id } ([Windows.Automation.InvokePattern]::Pattern) "Control $id did not become ready."
    $invoke.Invoke()
}
function Popup([string]$id) {
    App-Windows | ForEach-Object { Ready $_ $id } | Select-Object -First 1
}
function Menu([string]$button, [string]$id) {
    Click $main $button
    $invoke = Wait-Pattern { Popup $id } ([Windows.Automation.InvokePattern]::Pattern) "Menu item $id did not appear."
    $invoke.Invoke()
    Await { !(Popup $id) } "Menu item $id did not close."
}
function Text($window, [string]$id) {
    $node = Ui $window $id
    if (!$node) { return '' }
    if ($node.Current.HelpText) { return $node.Current.HelpText }
    $node.Current.Name
}
function Selected($window, [string]$id) {
    $node = Ui $window $id
    if ($node) { $node.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection() }
}
function Select-Filter([string]$alias) {
    $drop = (Ready $main TunnelHostFilter).GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $drop.Expand()
    $choice = Wait-Pattern { Popup "TunnelHostFilter:$alias" } ([Windows.Automation.SelectionItemPattern]::Pattern) "Missing host filter $alias."
    $choice.Select()
    if ($drop.Current.ExpandCollapseState -eq 'Expanded') { $drop.Collapse() }
}
function Open-Topology {
    [void][B13TopologyWindow]::SetForegroundWindow([IntPtr]$main.Current.NativeWindowHandle)
    if ((Ui $main HostsTab).Current.HelpText -ne '主机侧栏已展开') { Click $main HostsTab }
    Click $main HostTopology
    Await {
        $script:topology = App-Windows | Where-Object { $_.Current.Name -eq '连接拓扑 · Agent2SSH' } | Select-Object -First 1
        (Text $topology TopologyStatus) -like '实时快照*'
    } 'The isolated topology did not load.'
}
function Select-Node([string]$kind, [string]$id) {
    [void][B13TopologyWindow]::SetForegroundWindow([IntPtr]$topology.Current.NativeWindowHandle)
    (Ui $topology TopologySearch).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($id)
    $row = "TopologyRow-$($kind):$id"
    $choice = Wait-Pattern { Ready $topology $row } ([Windows.Automation.SelectionItemPattern]::Pattern) "Topology row $row was absent."
    $choice.Select()
    Await { (Text $topology TopologyDetails).Contains("ID $id") } "Topology row $row did not become active."
}
function Count-Is([int]$visible, [int]$total) { (Text $main TunnelFilterCount) -ceq "可见 $visible / 共 $total 条" }
function Scope-Is([int]$count) {
    (Shown $main TunnelTopologyScope) -and (Text $main TunnelTopologyScope) -ceq "目标端点 $endpoint · 匹配 $count 条规则"
}
function Check-TunnelRows([string[]]$shownIds, [string[]]$hiddenIds) {
    foreach ($id in $shownIds) { Await { Shown $main "TunnelRule-$id" } "Expected tunnel rule $id." }
    foreach ($id in $hiddenIds) { Check (!(Shown $main "TunnelRule-$id")) "Unrelated tunnel rule $id was visible." }
}

$sshPort = Port
$targetOtherPort = Port
$binds = @((Port), (Port), (Port), (Port))
$address = "127.0.0.1:$(Port)"
$relayPort = Port
$control = Port
$endpoint = "127.0.0.1:$sshPort"
$key = Join-Path $temp 'ssh-client'

try {
    & $docker image inspect $image *> $null
    Check ($LASTEXITCODE -eq 0) "Required local image $image is absent."
    # The management fixture supports forwarding. Turn on sshd login logging in this container only.
    $entry = 'exec bash <(sed "s/LogLevel=ERROR/LogLevel=VERBOSE/g" /fixture-sshd.sh) "$@"'
    $sshd = Spawn $docker @('run', '--pull=never', '--rm', '-i', '--name', $container,
        '--label', "io.agent2ssh.b13-topology=$run", '--publish', "127.0.0.1:$($sshPort):$sshPort",
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0', '--entrypoint', 'bash', $image,
        '-c', $entry, 'fixture', "$sshPort", '/tmp/fixture-client', 'management') '' -redirect
    $containerStarted = $true
    $hello = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    Check ($hello -match '^READY (.+)$') 'OpenSSH fixture did not become ready.'
    $sshUser = $hello.Substring(6)
    & $docker cp "$($container):/tmp/fixture-client" $key
    Check ($LASTEXITCODE -eq 0) 'Could not copy the isolated fixture key.'
    $profiles = foreach ($alias in $alpha, $beta) {
        @{ name = $alias; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = $key }
    }
    @{ schema_version = 1; hosts = @($profiles) } | ConvertTo-Json -Depth 7 |
        Set-Content -LiteralPath $hostFile -Encoding utf8
    $daemonStarted = $true
    Daemon start
    $token = (Get-Content -LiteralPath (Join-Path $config 'daemon.token') -Raw).Trim()
    $health = Api '/health'
    Check ($health.ok -and $health.instance_id -and 'remote.workflow' -in $health.capabilities -and
        'forwards.stats' -in $health.capabilities) 'The daemon lacks read-only tunnel status or instance binding.'
    $seedProxyPort = Port
    $chosenProxyPort = Port
    $unselected = Api '/proxies' POST @{ id = 'b13-topology-proxy-a'; name = 'b13 duplicate'; protocol = 'http'
        host = '127.0.0.1'; port = $seedProxyPort }
    $proxy = Api '/proxies' POST @{ id = 'b13-topology-proxy-b'; name = 'b13 duplicate'; protocol = 'http'
        host = '127.0.0.1'; port = $chosenProxyPort }
    Check ($unselected.id -cne $proxy.id -and $unselected.name -ceq $proxy.name) 'The duplicate-name proxy fixture was not seeded.'
    $first = Seed-Rule $alpha 'topology-match-alpha-one' $binds[0] $sshPort
    $second = Seed-Rule $alpha 'topology-match-alpha-two' $binds[1] $sshPort
    $cross = Seed-Rule $beta 'topology-match-beta' $binds[2] $sshPort
    $other = Seed-Rule $alpha 'topology-unrelated-alpha' $binds[3] $targetOtherPort
    $baseline = Fixture-State
    Check ($baseline.rules.Count -eq 4 -and $baseline.listeners.Count -eq 4 -and $baseline.logins -gt 0 -and
        $baseline.pty -eq 0) 'Precondition failed: expected four listening rules, observed fixture SSH auth, and zero PTY.'
    Save-Evidence '01-fixture-seed' @{ state = $baseline; endpoint = $endpoint; other_endpoint_port = $targetOtherPort
        proxy_ids = @($unselected.id, $proxy.id); related = @($first.id, $second.id, $cross.id); unrelated = $other.id }
    $null = Spawn $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$relayPort",
        '--upstream', $address, '--control', "$control") '' -redirect
    Await { $null -ne (Relay stats) } 'Fixture counter relay did not start.'

    if ($FixtureOnly) {
        $bound = @(Api '/forwards' GET $null $health.instance_id) | ForEach-Object { $_ }
        $status = $null
        try { $null = Api '/forwards' GET $null ([Guid]::NewGuid().ToString('D')) }
        catch [Microsoft.PowerShell.Commands.HttpResponseException] { $status = $_.Exception.Response.StatusCode }
        Check ($bound.Count -eq 4 -and $status -eq [Net.HttpStatusCode]::Conflict) 'The bound read did not reject a stale instance.'
        Assert-State '02-fixture-only-bound-read' $baseline @{ stale_instance_status = [int]$status }
        return
    }

    $app = Spawn $appPath @() "127.0.0.1:$relayPort"
    Await {
        $script:main = App-Windows | Where-Object { Ui $_ TopMenuTools } | Select-Object -First 1
        $main -and @((Relay stats).requests | Where-Object path -eq '/hosts').Count -gt 0
    } 'WinUI did not load isolated local inventory.'
    Menu TopMenuTools MenuTunnels
    Await { Count-Is 4 4 } 'WinUI did not show the four seeded rules.'
    Select-Filter $alpha
    Await { Count-Is 3 4 } 'The original alpha host filter did not apply.'
    Open-Topology
    $null = Relay reset

    Select-Node Daemon daemon
    Click $topology TopologyOpenActivity
    Await {
        (Shown $main OverviewEvents) -and (Text $topology TopologyActionStatus) -like '*已打开活动页*'
    } 'The service node did not open the local activity page.'
    Assert-State '02-service-to-activity' $baseline @{ required_reads = @('/health') }
    $null = Relay reset

    Select-Node Proxy $proxy.id
    Click $topology TopologyOpenProxyManagement
    Await {
        $selected = @(Selected $main ProxyList)
        $selected.Count -eq 1 -and $selected[0].Current.Name -like "*127.0.0.1:$chosenProxyPort*" -and
            (Text $topology TopologyActionStatus) -like "*ID $($proxy.id)*"
    } 'The duplicate-name proxy navigation did not select the requested ID.'
    Assert-State '03-proxy-id-selection' $baseline @{ selected_proxy = $proxy.id; required_reads = @('/health', '/proxies') }
    $null = Relay reset

    Select-Node Endpoint $endpoint
    Click $topology TopologyOpenRelatedTunnels
    Await { (Scope-Is 3) -and (Count-Is 3 4) } 'The endpoint did not open the three exact rules.'
    Check-TunnelRows @($first.id, $second.id, $cross.id) @($other.id)
    Check (@(Selected $main TunnelList).Count -eq 0) 'Read-only navigation unexpectedly selected mutable rules.'
    Menu TunnelBatch TunnelSelectAll
    $observed = @{}
    Await {
        $observed.ids = @((Selected $main TunnelList) | ForEach-Object { $_.Current.AutomationId })
        if ($observed.ids.Count -ne 3) { return $false }
        foreach ($rule in $first, $second, $cross) {
            $id = "TunnelRule-$($rule.id)"
            $row = Shown $main $id
            if ($id -cnotin $observed.ids -or !$row -or
                !$row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected) {
                return $false
            }
        }
        return $true
    } 'Select all did not select exactly the three visible rules.'
    $selectedIds = $observed.ids
    foreach ($rule in $first, $second, $cross) {
        Check ("TunnelRule-$($rule.id)" -cin $selectedIds) "Visible rule $($rule.id) was absent from selection."
    }
    Check ("TunnelRule-$($other.id)" -cnotin $selectedIds) 'The hidden same-host rule entered selection.'
    Menu TopMenuNav MenuActivity
    Await { (Shown $main OverviewEvents) -and !(Popup MenuActivity) } 'The activity page menu did not settle.'
    Menu TopMenuTools MenuTunnels
    Await { Scope-Is 3 } 'Returning to the tunnel page lost the endpoint scope.'
    Click $main TunnelClearTopologyScope
    Await { !(Shown $main TunnelTopologyScope) -and (Count-Is 3 4) } 'Clear did not restore the original host filter.'
    Check-TunnelRows @($first.id, $second.id, $other.id) @($cross.id)
    $restoredHost = @(Selected $main TunnelHostFilter)
    Check ($restoredHost.Count -eq 1 -and $restoredHost[0].Current.AutomationId -ceq "TunnelHostFilter:$alpha") 'Clear did not restore the exact original host option.'
    Assert-State '04-endpoint-scope-visible-selection-return-clear' $baseline @{
        selected_rule_ids = $selectedIds; required_reads = @('/health', '/forwards')
    }
    $null = Relay reset

    Select-Node Endpoint $endpoint
    # Fixture mutation via the direct daemon URL. Application requests are observed separately through the relay.
    $null = Api "/forwards/$($cross.id)" DELETE $null $health.instance_id
    $afterRemove = Fixture-State
    if ($oldAction = Ready $topology TopologyOpenRelatedTunnels) {
        $oldAction.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    }
    Await { (Text $topology TopologyActionStatus) -like '*已变化*' } 'The stale endpoint selection was not refused.'
    Check (!(Shown $main TunnelTopologyScope)) 'The stale endpoint reopened the tunnel filter.'
    Assert-State '05-stale-endpoint-refused' $afterRemove @{ fixture_removed_rule = $cross.id }
    $null = Relay reset

    Click $topology TopologyRefresh
    # A completed refresh deliberately drops selection after the rule set changes.
    # Wait for that invalidation before selecting the surviving endpoint again.
    Await {
        !(Text $topology TopologyDetails).Contains("ID $endpoint") -and
            (Text $topology TopologyStatus) -like '实时快照*' -and
            @((Relay stats).requests | Where-Object path -ceq '/forwards').Count -gt 0
    } 'Refresh did not invalidate the stale endpoint selection.'
    Select-Node Endpoint $endpoint
    Click $topology TopologyOpenRelatedTunnels
    Await { (Scope-Is 2) -and (Count-Is 2 3) } 'Refreshing and reselecting did not open the surviving rules.'
    Check-TunnelRows @($first.id, $second.id) @($other.id, $cross.id)
    $null = Api "/forwards/$($second.id)" DELETE $null $health.instance_id
    $afterSecondRemove = Fixture-State
    Click $main ReviewRefresh
    Await {
        (Text $main TunnelTopologyScope) -like '*已失效*' -and (Count-Is 0 2)
    } 'A visible endpoint scope remained actionable after its definitions changed.'
    Check (@(Selected $main TunnelList).Count -eq 0 -and !(Ready $main TunnelBatch)) 'The stale endpoint kept mutable selection.'
    Click $main TunnelClearTopologyScope
    Await { !(Shown $main TunnelTopologyScope) -and (Count-Is 2 2) } 'Clear did not restore the updated normal list.'
    Assert-State '06-active-scope-invalidated-on-refresh' $afterSecondRemove @{ fixture_removed_rule = $second.id }
    $null = Relay reset

    Select-Node Proxy $proxy.id
    $null = Relay set @{ rules = @{ '/proxies' = @{ mode = 'delay'; method = 'GET'; exact = $true; seconds = 3 } } }
    Click $topology TopologyOpenProxyManagement
    Await {
        (Text $topology TopologyActionStatus) -like '正在核对*' -and
            @((Relay stats).requests | Where-Object { $_.path -ceq '/proxies' -and $_.mode -eq 'delay' }).Count -gt 0
    } 'The proxy action did not have a delayed read in flight.'
    Select-Node Daemon daemon
    Click $topology TopologyOpenActivity
    Await { Shown $main OverviewEvents } 'A new node selection could not navigate while the old read was waiting.'
    Start-Sleep -Milliseconds 3400
    Check ((Shown $main OverviewEvents) -and !(Shown $main ProxyList) -and
        (Text $topology TopologyActionStatus) -like '*已打开活动页*') 'A delayed proxy reply overrode the newer service action.'
    Assert-State '07-delayed-reply-cancelled-on-selection-change' $afterSecondRemove @{ required_reads = @('/health', '/proxies') }
}
catch {
    $failure = $_.Exception.Message
    if ($observed) { Write-Host "Selection at failure: $($observed.ids -join ',')" }
    Write-Host $_.ScriptStackTrace
    throw
}
finally {
    Save-Evidence 'summary' @{
        package = $packageRoot; app_sha256 = (Get-FileHash -LiteralPath $appPath).Hash
        fixture_only = $FixtureOnly.IsPresent; stages = $stages.ToArray(); error = $failure
        daemon_pid = $health.pid; daemon_instance = $health.instance_id
    }
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    if ($daemonStarted) { try { Daemon stop } catch { Write-Warning $_ } }
    if ($containerStarted) { & $docker rm -f $container *> $null }
    foreach ($process in $children) {
        if (!$process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
        $process.Dispose()
    }
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $isolated = (Resolve-Path -LiteralPath $temp).Path
    if ((Split-Path -Parent $isolated).TrimEnd('\') -eq $tempRoot.TrimEnd('\') -and
        (Split-Path -Leaf $isolated) -like 'a2s-b13-topology-*') {
        Remove-Item -LiteralPath $isolated -Recurse -Force -ErrorAction SilentlyContinue
    }
}
