#requires -Version 7.3
<#
.SYNOPSIS
Review the registered overview and topology with isolated daemons and real Docker OpenSSH.
.DESCRIPTION
Use -FixtureOnly to run the broker contract without opening WinUI. Otherwise use pwsh -STA.
The supplied package must contain the integrated batch 19 desktop and its daemon tools.
The relay records product reads and websocket upgrades independently of fixture writes.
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
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA for WinUI checks.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
foreach ($file in $appPath, $cli, (Join-Path $packageRoot 'tools/agent2ssh-daemon.exe')) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$docker = (Get-Command $DockerPath -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [Guid]::NewGuid().ToString('N').Substring(0,12)
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b19-topology-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b19-topology-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$ports = [Collections.Generic.HashSet[int]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$containers = [Collections.Generic.List[hashtable]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$checks = [Collections.Generic.List[string]]::new()
$label = 'io.agent2ssh.b19-topology'
$image = 'agent2ssh-windows-sshd:local'
$hostAlias = 'b19-same-host'
$hiddenAlias = 'b19-private-host'
$fullAlias = 'b19-peer'
$limitedAlias = 'b19-limited'
$app = $main = $activity = $failure = $null

. "$PSScriptRoot/registered-selection.ps1"
function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 24) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if ($value = & $condition) { return $value } }
        catch [System.Net.Http.HttpRequestException], [System.Management.Automation.MethodInvocationException] {
            if ($_.Exception.InnerException -and $_.Exception.InnerException.GetType().Name -notin
                'ElementNotAvailableException', 'HttpRequestException', 'InvalidOperationException', 'TaskCanceledException') { throw }
        }
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException', 'HttpResponseException',
                'WebException', 'TaskCanceledException') { throw }
        }
        Start-Sleep -Milliseconds 130
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $number = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($number))
    $number
}
function Evidence([string]$name, $value) {
    ConvertTo-Json -InputObject $value -Depth 18 |
        Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8NoBOM
}
function Run-Process([string]$file, [string[]]$arguments, $service = $null, [switch]$pipe) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -cne $appPath
    $start.WorkingDirectory = if ($file -in $appPath, $cli) { Split-Path -Parent $file } else { $temp }
    $start.RedirectStandardOutput = $start.RedirectStandardError = $pipe.IsPresent
    $start.RedirectStandardInput = $file -ceq $docker
    if ($service) {
        foreach ($key in 'AGENT2SSH_CONFIG_DIR','APPDATA','LOCALAPPDATA','HOME','USERPROFILE') {
            $start.Environment[$key] = $service.config
        }
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $service.config 'layout'
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $service.address
        foreach ($key in 'AGENT2SSH_DAEMON_TOKEN','AGENT2SSH_DAEMON_URL','COMPLETE') {
            [void]$start.Environment.Remove($key)
        }
    }
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    $children.Add($process)
    $process
}
function Fixture-Cli($service, [string[]]$arguments, [switch]$lifecycle) {
    $process = Run-Process $cli $arguments $service -pipe:(!$lifecycle)
    if (!$lifecycle) { $stdOut = $process.StandardOutput.ReadToEndAsync(); $stdErr = $process.StandardError.ReadToEndAsync() }
    Check ($process.WaitForExit(20000) -and $process.ExitCode -eq 0) "Fixture CLI $($arguments -join ' ') failed."
    if (!$lifecycle) {
        Check ($stdOut.Wait(4000) -and $stdErr.Wait(4000)) 'Fixture CLI output did not close.'
        $stdOut.GetAwaiter().GetResult()
    }
}
function Docker([string[]]$arguments) {
    $output = & $docker @arguments
    Check ($LASTEXITCODE -eq 0) "Fixture Docker $($arguments[0]) failed."
    ($output -join "`n").Trim()
}
function Assert-Container($fixture) {
    $actual = Docker @('inspect','--format', ('{{index .Config.Labels "' + $label + '"}}'),$fixture.name)
    Check ($actual -ceq $run) 'The SSH container is not owned by this fixture.'
}
function Start-SSH([string]$side) {
    $fixture = @{ name = "a2s-b19-topology-$run-$side"; port = (Port); key = (Join-Path $temp "ssh-$side") }
    $containers.Add($fixture)
    $process = Run-Process $docker @('run','--pull=never','--rm','-i','--name',$fixture.name,
        '--label',"$label=$run",'--publish',"127.0.0.1:$($fixture.port):$($fixture.port)",
        '-e','A2S_FIXTURE_LISTEN=0.0.0.0',$image,"$($fixture.port)",'/tmp/fixture-client','sftp',$side) -pipe
    $ready = $process.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(40)).GetAwaiter().GetResult()
    Check ($ready -match '^READY (.+)$') "OpenSSH $side did not start."
    $fixture.user = $ready.Substring(6)
    Assert-Container $fixture
    $null = Docker @('cp',"$($fixture.name):/tmp/fixture-client",$fixture.key)
    $fixture
}
function Api($service, [string]$path, [string]$method = 'GET', $data = $null, [switch]$raw) {
    $request = @{ Uri = "http://$($service.address)$path"; Method = $method; NoProxy = $true; TimeoutSec = 15
        Headers = @{ Authorization = "Bearer $($service.token)" } }
    if ($service.health) { $request.Headers['x-agent2ssh-workflow-instance'] = $service.health.instance_id }
    if ($null -ne $data) { $request.ContentType = 'application/json'; $request.Body = ConvertTo-Json $data -Depth 12 -Compress }
    if ($raw) { return Invoke-WebRequest @request -SkipHttpErrorCheck }
    Invoke-RestMethod @request
}
function Trace($service) {
    if ($service.control) { (Invoke-RestMethod "http://$($service.control)/stats" -NoProxy -TimeoutSec 3).requests }
}
function Start-ServiceFixture([string]$side, $ssh, [switch]$relay) {
    $service = @{
        config = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName
        address = "127.0.0.1:$(Port)"; ssh = $ssh
    }
    $services.Add($service)
    $service.target = [ordered]@{ name = $hostAlias; host = '127.0.0.1'; port = $ssh.port; user = $ssh.user; key_path = $ssh.key }
    $hidden = [ordered]@{ name = $hiddenAlias; host = '127.0.0.1'; port = $ssh.port; user = $ssh.user; key_path = $ssh.key }
    @{ schema_version = 1; hosts = @($service.target, $hidden) } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $service.config 'hosts.json') -Encoding utf8NoBOM
    $service.started = $true
    Fixture-Cli $service @('daemon','start') -lifecycle
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    $service.health = Await { $health = Api $service '/health'; if ($health.ok) { $health } } "Daemon $side not ready."
    Check (($service.health.config_dir -replace '^[\\]{2}\?[\\]', '') -ieq $service.config) "Daemon $side has the wrong configuration folder."
    if ($relay) {
        $service.relay = "127.0.0.1:$(Port)"
        $service.control = "127.0.0.1:$(Port)"
        $null = Run-Process $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),
            '--listen',$service.relay.Split(':')[1],'--upstream',$service.address,
            '--control',$service.control.Split(':')[1],'--semantic-trace') -pipe
        $null = Await { Invoke-RestMethod "http://$($service.control)/stats" -NoProxy -TimeoutSec 2 } "Peer relay not ready."
    }
    $service
}
function Register([switch]$Changed) {
    $registration = @"
[[remotes]]
alias = "$fullAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"

[[remotes]]
alias = "$limitedAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"
[remotes.scope]
allowed_hosts = ["$hostAlias"]

"@
    if ($Changed) {
        $registration = $registration.Replace('allowed_hosts = ["' + $hostAlias + '"]',
            'allowed_hosts = ["' + $hostAlias + '", "' + $hiddenAlias + '"]')
    }
    $registration | Set-Content -LiteralPath (Join-Path $broker.config 'remotes.toml') -Encoding utf8NoBOM
    (Fixture-Cli $broker @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision
}
function Prefix([string]$alias, [string]$revision, $service) { "/remote-workflow/$alias/$revision/$($service.health.instance_id)" }
function Read-Binding([string]$alias, [string]$revision) {
    Api $broker '/remote-workflow/bind' POST @{ alias = $alias; registry = $revision }
}
function Login-Count($ssh) {
    Assert-Container $ssh
    [int](Docker @('exec',$ssh.name,'bash','/tmp/a2s-sftp-login-count'))
}
function Property([string]$kind, $value) {
    $element = [Windows.Automation.AutomationElement]
    $property = switch ($kind) {
        id { $element::AutomationIdProperty }
        name { $element::NameProperty }
        pid { $element::ProcessIdProperty }
        selectable { $element::IsSelectionItemPatternAvailableProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $value)
}
function Find($window, [string]$id) {
    if ($window) { $window.FindFirst([Windows.Automation.TreeScope]::Descendants, (Property id $id)) }
}
function Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, (Property pid $app.Id))
}
function Activity([string]$id) { Find $activity "RegisteredActivity$id" }
function Read-Label([string]$id) {
    $control = Activity $id
    if ($control) { $control.Current.Name }
}
function Activate-Control($control) { $control.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Click([string]$id) {
    Activate-Control (Await { $item = Activity $id; if ($item -and $item.Current.IsEnabled) { $item } } "Activity control $id unavailable.")
}
function Select-Choice([string]$id, [string]$name) {
    $box = Await { $item = Activity $id; if ($item -and $item.Current.IsEnabled) { $item } } "Picker $id unavailable."
    $expand = $box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    try {
        $item = Await {
            foreach ($window in @($box) + @(Windows)) {
                foreach ($row in $window.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true))) {
                    if ($row.Current.Name -ceq $name) { return $row }
                }
            }
        } "Choice $name unavailable in $id."
        if ($id -eq 'Service') { Select-RegisteredRow $box $item $expand $name }
        else { $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select() }
    } finally {
        if ($expand.Current.ExpandCollapseState -eq 'Expanded') { $expand.Collapse() }
    }
}
function Select-Service([string]$alias) { Select-Choice Service $alias }
function Test-HubTunnels {
    Activate-Control (Await { Find $main 'ServicesTab' } 'Service hub unavailable.')
    Activate-Control (Await { Find $main 'RegisteredHubTunnels' } 'Hub tunnel action unavailable.')
    $box = Await {
        $picker = Product-Control RegisteredTunnelsSourcePicker
        if ($picker -and $picker.Current.IsEnabled) { $picker }
    } 'The direct tunnel workspace did not load the registry.'
    Check (!(Product-Control RegisteredTunnelsRefresh).Current.IsEnabled -and
        !(Product-Control RegisteredTunnelsControl).Current.IsEnabled) 'Unexpected implicit service or rule selection.'
    $expand = $box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    $item = Await { $box.FindFirst([Windows.Automation.TreeScope]::Descendants, (Property name $fullAlias)) } 'Missing test service.'
    Select-RegisteredRow $box $item $expand $fullAlias
    $rule = Await { Product-Control "RegisteredTunnelsRule-$($first.id)" } 'Hub did not load the bound tunnel.'
    $rule.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    $null = Await { (Product-Control RegisteredTunnelsControl).Current.IsEnabled } 'Rule action unavailable after selection.'
    Activate-Control (Product-Control RegisteredTunnelsRefresh)
    $null = Await {
        $row = Product-Control "RegisteredTunnelsRule-$($first.id)"
        (Product-Control RegisteredTunnelsRefresh).Current.IsEnabled -and
            (Product-Control RegisteredTunnelsService).Current.Name.Contains($fullAlias) -and
            $row -and $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected
    } 'Refresh did not retain the verified service and rule.'
    Close-Target RegisteredTunnelsList
    Activate-Control (Find $main 'TerminalTab')
    Pass 'Hub tunnel selection, exact peer rule identity and refresh without mutation.'
}

function Open-Activity {
    $script:app = Run-Process $appPath @() $broker
    $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
    $script:main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    $null = Await { Find $main 'TopMenuTools' } 'WinUI navigation did not load.'
    Test-HubTunnels
    Activate-Control (Await { Find $main 'TopMenuTools' } 'Main navigation menu unavailable.')
    Expand-ReviewRegisteredMenu $main
    Activate-Control (Await { Windows | ForEach-Object { Find $_ 'MenuRegisteredActivity' } | Select-Object -First 1 } 'Registered activity menu unavailable.')
    $script:activity = Await { Windows | Where-Object { Find $_ 'RegisteredActivityService' } | Select-Object -First 1 } 'Registered activity window did not open.'
    $null = Await { (Read-Label Status) -like '*请选择登记服务*' } 'The activity window auto-selected a registration.'
}
function Visit-Tab([string]$name) {
    $tab = Await { Activity "${name}Tab" } "Activity tab $name unavailable."
    $pattern = $tab.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
    if ($pattern.Current.ToggleState -ne [Windows.Automation.ToggleState]::On) { $pattern.Toggle() }
}
function Select-Node([string]$kind, [string]$key) {
    $id = if ($kind -ceq 'Host') { "TopologyHost-$key" } else { "TopologyNode-${kind}:$key" }
    $node = Await { Activity $id } "Topology row $kind $key unavailable."
    $node.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
}
function Set-Search([string]$query) {
    (Await { Activity TopologySearch } 'Topology search was not rendered.').
        GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($query)
}
function Product-Control([string]$id) {
    Windows | ForEach-Object { Find $_ $id } | Select-Object -First 1
}
function Target-Window([string]$id) {
    Windows | Where-Object { Find $_ $id } | Select-Object -First 1
}
function Close-Target([string]$id) {
    if ($window = Target-Window $id) {
        $window.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
        $null = Await {
            if (!(Target-Window $id)) { return $true }
            $discard = $window.FindFirst([Windows.Automation.TreeScope]::Descendants, (Property name '舍弃草稿'))
            if ($discard -and $discard.Current.IsEnabled) { Activate-Control $discard }
            $false
        } "Window $id did not close."
    }
}
function Saved-Rule([string]$owner, [string]$name, [int]$target) {
    $rule = Api $peer '/forwards' POST @{ host = $owner; name = $name; direction = 'local'
        bind_port = 0; target_host = '127.0.0.1'; target_port = $target }
    Check ($rule.id) "Fixture rule $name missing an identity."
    $rule
}
function Trace-WebSockets {
    @(Trace $peer | Where-Object { $_.semantic -ceq 'websocket' }).Count
}
function Read-Effects {
    [ordered]@{
        broker_logins = Login-Count $left
        peer_logins = Login-Count $right
        websocket_upgrades = Trace-WebSockets
        peer_writes = @(Trace $peer | Where-Object method -CNE 'GET')
        peer_rules = @((Api $peer '/forwards') | Sort-Object id)
        broker_rules = @((Api $broker '/forwards') | Sort-Object id)
    }
}
function Check-ReadOnly($before, $after, [string]$phase) {
    Check ($before.broker_logins -eq $after.broker_logins -and $before.peer_logins -eq $after.peer_logins -and
        $before.websocket_upgrades -eq $after.websocket_upgrades -and $before.peer_writes.Count -eq $after.peer_writes.Count -and
        (ConvertTo-Json -InputObject $before.peer_rules -Compress) -ceq (ConvertTo-Json -InputObject $after.peer_rules -Compress) -and
        (ConvertTo-Json -InputObject $before.broker_rules -Compress) -ceq (ConvertTo-Json -InputObject $after.broker_rules -Compress)) "$phase caused a login, terminal, peer write, or tunnel rule mutation."
}

try {
    $null = Docker @('image','inspect','--format','{{.Id}}',$image)
    $left = Start-SSH 'a'
    $right = Start-SSH 'b'
    $broker = Start-ServiceFixture 'broker' $left
    $peer = Start-ServiceFixture 'peer' $right -relay
    Check ($broker.health.instance_id -cne $peer.health.instance_id) 'The two fixture daemon instances must differ.'
    $revision = Register
    $primaryPath = Prefix $fullAlias $revision $peer
    $limitedPath = Prefix $limitedAlias $revision $peer
    $bound = Read-Binding $fullAlias $revision
    $limited = Read-Binding $limitedAlias $revision
    $peerRoute = $bound.routes | Where-Object { $_.profiles[0].name -ceq $hostAlias }
    Check ($bound.non_file -and $bound.management -and $bound.terminal_bound_route -and
        $bound.health.instance_id -ceq $peer.health.instance_id -and $peerRoute.profiles[0].port -eq $right.port -and
        !$limited.non_file -and !$limited.management -and @($limited.hosts).Count -eq 1) 'Peer identity or restricted access is wrong.'
    foreach ($path in 'approvals','gate','audit','proxies','forwards') {
        Check ((Api $broker "$limitedPath/$path" -raw).StatusCode -eq 403) "Restricted registration disclosed $path."
    }
    Pass 'Both daemon instances and registration permissions are distinct.'

    # Seed a real success and a real failure. These direct requests bypass the product trace.
    $brokerProbe = Api $broker '/exec' POST @{ host = $hostAlias; command = "printf broker-$run"; source = 'b19-fixture' }
    $peerProbe = Api $peer '/exec' POST @{ host = $hostAlias; command = "printf peer-$run"; source = 'b19-fixture' }
    $peerFailure = Api $peer '/exec' POST @{ host = $hostAlias; command = 'false'; source = 'b19-fixture' }
    Check ($brokerProbe.stdout -ceq "broker-$run" -and $peerProbe.stdout -ceq "peer-$run" -and
        $brokerProbe.exit_code -eq 0 -and $peerProbe.exit_code -eq 0 -and
        $peerFailure.exit_code -ne 0) 'The two real same-alias SSH round trips or the peer failure fixture did not complete.'
    $firstProxy = Api $peer '/proxies' POST @{ id = 'b19-proxy-a'; name = 'b19 duplicate'; protocol = 'http'
        host = '127.0.0.1'; port = (Port) }
    $selectedProxy = Api $peer '/proxies' POST @{ id = 'b19-proxy-b'; name = 'b19 duplicate'; protocol = 'http'
        host = '127.0.0.1'; port = (Port) }
    Check ($firstProxy.id -cne $selectedProxy.id -and $firstProxy.name -ceq $selectedProxy.name) 'Proxy fixture did not create duplicate display names.'
    $first = Saved-Rule $hostAlias "b19-match-main-$run" $right.port
    $second = Saved-Rule $hiddenAlias "b19-match-other-$run" $right.port
    $outside = Saved-Rule $hostAlias "b19-unrelated-$run" (Port)
    $endpoint = "127.0.0.1:$($right.port)"
    $null = Await { @((Api $peer '/forwards/stats') | Where-Object listening).Count -eq 3 } 'Peer rules did not listen.'
    $before = Read-Effects
    Check ($before.broker_logins -ge 1 -and $before.peer_logins -ge 1 -and $before.websocket_upgrades -eq 0 -and
        $before.peer_rules.Count -eq 3 -and $before.broker_rules.Count -eq 0) 'Fixture isolation conditions not met.'
    $records = @(Api $broker "$primaryPath/audit?limit=100")
    Check (@($records | Where-Object { $_.command -like "*peer-$run*" }).Count -eq 1 -and
        @($records | Where-Object { $_.command -like "*broker-$run*" }).Count -eq 0 -and
        @($records | Where-Object { $_.command -ceq 'false' -and $_.exit_code -ne 0 }).Count -eq 1) 'The registered audit sample did not distinguish the two real SSH targets.'
    Evidence 'fixture' @{ broker = $broker.health.instance_id; peer = $peer.health.instance_id; seed = $before
        endpoint = $endpoint; endpoint_rules = @($first.id, $second.id); other_rule = $outside.id; proxy = $selectedProxy.id }
    Pass 'The peer snapshot contains real SSH results, duplicate proxy names and the complete two-rule endpoint group.'

    if (!$FixtureOnly) {
        Open-Activity
        Select-Service $fullAlias
        $null = Await { (Read-Label EventStatus) -like '*事件流在线*' } 'Registered peer stream did not connect.'
        Visit-Tab Overview
        $null = Await {
            (Read-Label 'OverviewValue-hosts') -like '2 台*' -and
            (Read-Label 'OverviewValue-approvals') -like '0 条待审批*' -and
            (Read-Label 'OverviewDetail-audit') -match '执行成功 [1-9].*失败 [1-9]' -and
            (Read-Label 'OverviewValue-tunnels') -like '3 条*' -and
            (Read-Label 'OverviewDetail-tunnels') -like '*正在监听 3*'
        } 'Overview did not present the verified peer values.'
        Click OverviewRefresh
        $null = Await { (Read-Label Result) -like '*已刷新*' } 'Overview refresh did not complete.'

        Click 'OverviewAction-hosts'
        $null = Await { Product-Control 'RegisteredConnectionsService' } 'Hosts card did not open registered connections.'
        Close-Target 'RegisteredConnectionsService'
        foreach ($card in 'approvals','anomalies','audit') {
            Click "OverviewAction-$card"
            $operation = Await { Product-Control 'RegisteredPaletteTarget' } "Overview $card did not open a registered operation."
            Check ($operation.Current.Name -like "*$fullAlias*") "Overview $card used a different daemon."
            Close-Target 'RegisteredPaletteTarget'
        }
        Click 'OverviewAction-tunnels'
        $null = Await { Product-Control 'RegisteredTunnelsList' } 'Tunnel card did not open its registered list.'
        Close-Target 'RegisteredTunnelsList'
        if ((Activity 'OverviewAction-credentials').Current.IsEnabled) {
            Click 'OverviewAction-credentials'
            $null = Await { Product-Control 'RegisteredCredentialsService' } 'Credential card did not open registered credentials.'
            Close-Target 'RegisteredCredentialsService'
        } else {
            Check ((Read-Label 'OverviewValue-credentials') -ceq '未知') 'Unreadable credentials were displayed as a known value.'
        }
        Click 'OverviewAction-topology'
        $null = Await { Activity TopologyGraph } 'Topology card did not render a graph.'
        $graphHost = Await { Activity "TopologyGraphNode-Host:$hostAlias" } 'Focusable host graph node missing.'
        $graphHost.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
        $null = Await { (Read-Label TopologyDetail) -like "*:$($right.port)*" } 'Graph selection did not show the peer route.'
        Set-Search 'no-such-topology-node'
        $null = Await { !(Activity "TopologyHost-$hostAlias") -and (Read-Label TopologyStatus) -like '0 /*' } 'Graph filter did not hide unrelated nodes.'
        Set-Search ''
        Select-Choice TopologyKind '代理'
        $null = Await { (Activity "TopologyNode-Proxy:$($selectedProxy.id)") -and
            !(Activity "TopologyHost-$hostAlias") } 'Node kind did not filter the graph.'
        Select-Choice TopologyKind '全部类型'
        Select-Choice TopologyState '监听中'
        $null = Await { (Activity "TopologyNode-Tunnel:$($first.id)") -and
            !(Activity "TopologyHost-$hostAlias") } 'Runtime state did not filter the graph.'
        Select-Choice TopologyState '全部状态'
        Select-Node Host $hostAlias
        Click Locate
        $null = Await {
            $detail = Product-Control 'RegisteredConnectionsDetail'
            $detail -and ($detail.Current.Name + $detail.Current.HelpText) -like "*$hostAlias*:$($right.port)*"
        } 'Host action did not locate the exact peer endpoint.'
        Close-Target 'RegisteredConnectionsService'
        Click TopologyExecute
        $null = Await {
            $target = Product-Control 'RegisteredPaletteTarget'
            $hostField = Product-Control 'RegisteredPaletteHost'
            $target -and $hostField -and $target.Current.Name -like "*$fullAlias*" -and $target.Current.Name -like '*ssh_exec*'
        } 'Execution workbench did not prefill the registered target.'
        $hostField = Product-Control 'RegisteredPaletteHost'
        $selectedHost = @($hostField.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection())
        Check ($selectedHost.Count -eq 1 -and $selectedHost[0].Current.Name -ceq $hostAlias) 'Execution picked a different SSH alias.'
        Close-Target 'RegisteredPaletteTarget'

        Select-Node Proxy $selectedProxy.id
        Click TopologyProxy
        $proxyList = Await { Product-Control 'RegisteredManagementProxyList' } 'Registered proxy management did not open.'
        $selected = Await {
            @($proxyList.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()) |
                Where-Object { $_.Current.Name -like "*$($selectedProxy.name)*127.0.0.1:$($selectedProxy.port)*" } | Select-Object -First 1
        } 'Proxy navigation picked the wrong record for duplicate display names.'
        Evidence 'proxy-selection' @{ automation_id = $selected.Current.AutomationId; label = $selected.Current.Name }
        Close-Target 'RegisteredManagementProxyList'

        Select-Node Endpoint $endpoint
        Click TopologyTunnels
        $null = Await {
            (Product-Control "RegisteredTunnelsRule-$($first.id)") -and (Product-Control "RegisteredTunnelsRule-$($second.id)") -and
            !(Product-Control "RegisteredTunnelsRule-$($outside.id)")
        } 'Related tunnels did not display the exact complete endpoint rule set.'
        Close-Target 'RegisteredTunnelsList'
        Select-Node Tunnel $second.id
        Click TopologyTunnels
        $null = Await {
            $row = Product-Control "RegisteredTunnelsRule-$($second.id)"
            $row -and $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected
        } 'Single-tunnel action did not select the exact rule ID.'
        Activate-Control (Product-Control 'RegisteredTunnelsLocateHost')
        $null = Await {
            $detail = Product-Control 'RegisteredConnectionsDetail'
            $detail -and ($detail.Current.Name + $detail.Current.HelpText) -like "*$hiddenAlias*:$($right.port)*" -and
                (Product-Control 'RegisteredConnectionsReturnOrigin').Current.IsEnabled
        } 'Tunnel did not locate the exact owner or preserve the return action.'
        Activate-Control (Product-Control 'RegisteredConnectionsReturnOrigin')
        $null = Await {
            $row = Product-Control "RegisteredTunnelsRule-$($second.id)"
            (Product-Control 'RegisteredConnectionsResult').Current.Name -like '*已返回来源*' -and
                $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected
        } 'Returning from host location did not preserve the original tunnel selection.'
        Close-Target 'RegisteredConnectionsService'
        Activate-Control (Product-Control 'RegisteredTunnelsControl')
        $null = Await {
            $choice = Product-Control 'RegisteredPaletteForward'
            $choice -and (Product-Control 'RegisteredPaletteTarget').Current.Name -like '*ssh_forward_control*' -and
                $choice.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()[0].Current.Name -ceq $second.id
        } 'Rule control did not prefill the exact rule UUID.'
        Close-Target 'RegisteredPaletteTarget'
        Close-Target 'RegisteredTunnelsList'
        Pass 'Tunnel ownership, return selection and rule control prefill preserve the exact target.'

        Select-Node Daemon daemon
        Click TopologyActivity
        $null = Await { (Read-Label EventStatus) -like '*事件流在线*' } 'Service node did not return to the existing event subscription.'
        $readOnly = Read-Effects
        Check-ReadOnly $before $readOnly 'Overview and topology navigation without terminal confirmation'
        Evidence 'read-only-navigation' @{ before = $before; after = $readOnly }
        Pass 'Overview cards and topology route to the selected registration without execution, login, or tunnel mutation.'

        Visit-Tab Topology
        Select-Node Host $hostAlias
        Click TopologyTerminal
        $null = Await { (Product-Control TitleLabel).Current.Name -ceq "$fullAlias / $hostAlias" -and
            (Product-Control Bytes).Current.Name -ceq '已收到远端输出' -and (Trace-WebSockets) -eq 1 } 'Explicit action did not open a real bound PTY.'
        $opened = Read-Effects
        Check ($opened.broker_logins -eq $before.broker_logins -and
            $opened.peer_writes.Count -eq $before.peer_writes.Count) 'Opening the peer terminal reached the broker SSH endpoint or issued a nonterminal write.'
        $null = Await { (Activity TopologyTerminal).Current.Name -ceq '聚焦原终端' } 'Existing registered terminal was not offered for focus.'
        Click TopologyTerminal
        $null = Await { (Read-Label Result) -like '*已打开*' } 'Existing terminal focus did not complete.'
        $focused = Read-Effects
        Check-ReadOnly $opened $focused 'Focusing the existing terminal'
        Pass 'Explicit terminal opens one real peer PTY and subsequent navigation reuses it.'

        Select-Node Host $hostAlias
        $freshProfile = (Api $peer '/hosts') | Where-Object name -CEQ $hostAlias
        $changedProfile = $freshProfile.PSObject.Copy()
        $changedProfile.port = Port
        $null = Api $peer '/hosts' PUT @{ intent = 'update'; original_name = $hostAlias
            expected = $freshProfile; host = $changedProfile }
        if ((Activity TopologyExecute).Current.IsEnabled) { Click TopologyExecute }
        $null = Await { (Read-Label Result) -like '*已变化*' -or !(Activity TopologyExecute) -or
            !(Activity TopologyExecute).Current.IsEnabled } 'A stale SSH route was not rejected.'
        Check (!(Target-Window 'RegisteredPaletteTarget')) 'A replaced same-alias SSH target opened an execution form.'
        $null = Api $peer '/hosts' PUT @{ intent = 'update'; original_name = $hostAlias
            expected = $changedProfile; host = $freshProfile }

        Select-Node Endpoint $endpoint
        $null = Api $peer "/forwards/$($second.id)" DELETE
        if ((Activity TopologyTunnels).Current.IsEnabled) { Click TopologyTunnels }
        $null = Await { (Read-Label Result) -like '*已变化*' -or !(Activity TopologyTunnels) -or
            !(Activity TopologyTunnels).Current.IsEnabled } 'A stale endpoint set was not rejected.'
        Check (!(Target-Window 'RegisteredTunnelsList')) 'A stale endpoint set opened a tunnel window.'

        Select-Service $limitedAlias
        Visit-Tab Overview
        $null = Await { (Read-Label OverviewStatus) -like "*$limitedAlias*" -and
            (Read-Label 'OverviewValue-approvals') -ceq '未知' -and
            (Read-Label 'OverviewValue-audit') -ceq '未知' -and
            (Read-Label 'OverviewValue-tunnels') -ceq '未知' } 'Restricted overview did not clear unavailable values.'
        Check (!(Activity 'OverviewAction-approvals').Current.IsEnabled -and
            !(Activity 'OverviewAction-tunnels').Current.IsEnabled) 'Restricted overview left unavailable navigation enabled.'
        Visit-Tab Topology
        $null = Await { (Activity "TopologyHost-$hostAlias") -and !(Activity "TopologyHost-$hiddenAlias") -and
            !(Activity "TopologyNode-Proxy:$($selectedProxy.id)") } 'Restricted topology retained hidden peer configuration.'
        Evidence 'terminal-and-scope' @{ opened = $opened; focused = $focused; peer_trace = @(Trace $peer) }
        Pass 'Endpoint changes reject prior navigation and permission downgrade clears stale values and hidden nodes.'
    } else {
        $after = Read-Effects
        Check-ReadOnly $before $after 'Read-only broker fixture checks'
        Pass 'Fixture-only broker reads performed no connection, terminal, or tunnel mutation.'
    }

    $changed = Register -Changed
    Check ($changed -cne $revision -and
        (Api $broker "$primaryPath/access" -raw).StatusCode -eq 409) 'The broker accepted a topology read from an expired registration.'
    if (!$FixtureOnly) {
        $null = Await { (Read-Label Status) -like '*登记已变化*' -and !(Activity "TopologyHost-$hostAlias") } 'The activity window did not retire the expired registry scope.'
    }
    Pass 'Registry changes invalidate the selected peer snapshot.'
} catch {
    $failure = $_
    Write-Host $_.ScriptStackTrace
    if ($activity) { Write-Host "Activity state $(Read-Label Status) / $(Read-Label EventStatus) / $(Read-Label Result)" }
    throw
} finally {
    Evidence 'summary' @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks
        failure = if ($failure) { $failure.Exception.Message } else { $null } }
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    foreach ($service in $services) {
        if ($service.started) {
            try { Fixture-Cli $service @('daemon','stop') -lifecycle } catch { Write-Warning 'Fixture daemon stop failed.' }
        }
    }
    foreach ($fixture in $containers) {
        $actual = & $docker inspect --format ('{{index .Config.Labels "' + $label + '"}}') $fixture.name 2>$null
        if ($LASTEXITCODE -eq 0 -and $actual -ceq $run) { & $docker rm -f $fixture.name 2>$null | Out-Null }
    }
    foreach ($process in $children) {
        if (!$process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
        $process.Dispose()
    }
    $resolved = (Resolve-Path -LiteralPath $temp).Path
    if ((Split-Path -Leaf $resolved) -like 'a2s-b19-topology-*' -and
        (Split-Path -Parent $resolved).TrimEnd('\') -ieq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    Write-Host "Evidence at $evidence"
}
