#requires -Version 7.3
<#
pwsh -STA -File review-b14-connections.ps1 -Package <unpacked package> -OutputDirectory <evidence>
Use -FixtureOnly for dual-daemon and real Docker OpenSSH checks without WinUI.
Pass -DockerPath when Docker is outside PATH. DOCKER_HOST is inherited.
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
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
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
$label = 'io.agent2ssh.b14-connections'
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b14-connections-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b14-connections-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$ports = [Collections.Generic.HashSet[int]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$stages = [Collections.Generic.List[string]]::new()
$peerAlias = 'b14-connection-peer'
$limitedAlias = 'b14-connection-scoped'
$hostAlias = 'b14-connection-same'
$otherAlias = 'b14-other'
$app = $editor = $local = $peer = $failure = $http = $null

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
function Write-Inventory($service, $target) {
    @{ schema_version = 1; hosts = @($target, $service.other) } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $service.config 'hosts.json') -Encoding utf8NoBOM
}
function Fixture([string]$side, [string]$letter) {
    $service = @{
        config = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName
        address = "127.0.0.1:$(Port)"; relay = "127.0.0.1:$(Port)"; control = "127.0.0.1:$(Port)"
        sshPort = (Port); container = "a2s-b14-connections-$run-$side"
    }
    $services.Add($service)
    $sshd = Spawn $docker @('run','--pull=never','--rm','-i','--name',$service.container,
        '--label',"$label=$run",'--publish',"127.0.0.1:$($service.sshPort):$($service.sshPort)",
        '-e','A2S_FIXTURE_LISTEN=0.0.0.0',$image,"$($service.sshPort)",'/tmp/fixture-client','sftp',$letter) $null -redirect
    $hello = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(40)).GetAwaiter().GetResult()
    Check ($hello -match '^READY (.+)$') "OpenSSH $side is not ready."
    $user = $hello.Substring(6)
    Assert-Container $service
    $key = Join-Path $service.config 'fixture-key'
    $null = Docker-Command @('cp', "$($service.container):/tmp/fixture-client", $key)
    $service.profile = @{ name = $hostAlias; host = '127.0.0.1'; port = $service.sshPort; user = $user; key_path = $key }
    $service.other = @{ name = $otherAlias; host = '127.0.0.1'; port = (Port); user = $user; key_path = $key }
    Write-Inventory $service $service.profile
    $service.startAttempted = $true
    Invoke-FixtureCli $service @('daemon','start') -daemonLifecycle
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    $service.health = Await {
        $health = Api $service '/health'
        if ($health.ok) { $health }
    } "Daemon $side is not ready."
    $actual = $service.health.config_dir -replace '^[\\]{2}\?[\\]', ''
    Check ($actual -eq $service.config -and 'remote.workflow.connection_control' -in $service.health.capabilities) "Daemon $side does not match the fixture or lacks connection control."
    $null = Spawn $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),'--listen',$service.relay.Split(':')[1],
        '--upstream',$service.address,'--control',$service.control.Split(':')[1]) $null -redirect
    $null = Await { Relay $service stats } "Relay $side is not ready."
    $service
}
function Register-Peer([switch]$altered) {
    $contents = @"
[[remotes]]
alias = "$peerAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"

[[remotes]]
alias = "$limitedAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"
[remotes.scope]
allowed_hosts = ["$hostAlias"]
"@
    if ($altered) {
        $contents += @"

[[remotes]]
alias = "b14-connection-extra"
url = "http://$($peer.relay)"
token = "$($peer.token)"
"@
    }
    $contents | Set-Content -LiteralPath (Join-Path $local.config 'remotes.toml') -Encoding utf8NoBOM
    (Invoke-FixtureCli $local @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision
}
function Bind([string]$alias, [string]$revision) {
    Api $local '/remote-workflow/bind' POST @{ alias = $alias; registry = $revision } -relay
}
function Login-Count($service) {
    Assert-Container $service
    [int](Docker-Command @('exec',$service.container,'bash','/tmp/a2s-sftp-login-count'))
}
function Snapshot($service) {
    $status = @((Api $service '/connections') | Where-Object host -CEQ $hostAlias)
    Check ($status.Count -eq 1) 'Dedicated host must have one status row.'
    @{ status = $status[0]; logins = Login-Count $service; pty = @((Api $service '/sessions/usage').sessions).Count }
}
function Reset-Trace { foreach ($service in $local, $peer) { $null = Relay $service reset } }
function Requests($service) { @((Relay $service stats).requests) }
function Connection-Posts($requests) {
    @($requests | Where-Object { $_.method -ceq 'POST' -and $_.path -match '/connections/[^/]+/(connect|disconnect|reconnect)$' })
}
function Trace([string]$name, [int]$brokerPosts, [int]$peerPosts, [int]$logins, [bool]$retained) {
    $localRequests = @(Requests $local); $peerRequests = @(Requests $peer)
    $brokerActions = @(Connection-Posts $localRequests); $peerActions = @(Connection-Posts $peerRequests)
    $l = Snapshot $local; $p = Snapshot $peer
    Save-Evidence $name @{ local_requests = $localRequests; peer_requests = $peerRequests; local = $l; peer = $p }
    Check ($brokerPosts -eq $brokerActions.Count -and $peerPosts -eq $peerActions.Count) "$name wrong submission counts (broker=$($brokerActions.Count) peer=$($peerActions.Count))."
    Check (@($brokerActions | Where-Object { $_.path -notmatch "^/remote-workflow/$peerAlias/[0-9a-f]{64}/[0-9a-f-]{36}/connections/$hostAlias/" }).Count -eq 0) "$name used an unbound broker write."
    Check (@($peerActions | Where-Object { $_.path -notmatch "^/connections/$hostAlias/" }).Count -eq 0) "$name targeted another peer host."
    Check ($l.logins -eq 0 -and !$l.status.connected -and $l.pty -eq 0 -and $p.pty -eq 0) "$name made a local SSH login or a PTY."
    Check (@(($localRequests + $peerRequests) | Where-Object { $_.path -match '/terminal(?:[/?]|$)' }).Count -eq 0) "$name requested a terminal."
    Check ($p.logins -eq $logins -and $p.status.connected -eq $retained -and (!$retained -or $p.status.healthy)) "$name unexpected real OpenSSH login or retention state."
    $stages.Add($name)
    Write-Host "PASS $name"
}
function Fault($service, [string]$path, [string]$mode, [int]$seconds = 0) {
    $null = Relay $service set @{ rules = @{ $path = @{ mode = $mode; method = 'POST'
        exact = $true; times = 1; seconds = $seconds } } }
}
function Begin-Action([string]$path, $body) {
    $json = ConvertTo-Json $body -Depth 15 -Compress
    $http.PostAsync($path, [Net.Http.StringContent]::new($json, [Text.Encoding]::UTF8, 'application/json'))
}
function Receipt($task) {
    $response = $task.WaitAsync([TimeSpan]::FromSeconds(45)).GetAwaiter().GetResult()
    try {
        $text = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        @{ status = [int]$response.StatusCode; body = $text | ConvertFrom-Json }
    } finally { $response.Dispose() }
}
function Property([string]$type, $value) {
    $ae = [Windows.Automation.AutomationElement]
    $id = switch ($type) {
        id { $ae::AutomationIdProperty }
        name { $ae::NameProperty }
        pid { $ae::ProcessIdProperty }
        selectable { $ae::IsSelectionItemPatternAvailableProperty }
    }
    [Windows.Automation.PropertyCondition]::new($id, $value)
}
function Find($scope, $condition) {
    if ($scope) { $scope.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition) }
}
function App-Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, (Property pid $app.Id))
}
function Control([string]$id) { Find $editor (Property id "RegisteredConnections$id") }
function Enabled([string]$id) { ($node = Control $id) -and $node.Current.IsEnabled -and !$node.Current.IsOffscreen }
function Text([string]$id) {
    if ($node = Control $id) {
        if ($node.Current.HelpText) { $node.Current.HelpText } else { $node.Current.Name }
    }
}
function Invoke-Node($node) { $node.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Click([string]$id) { Invoke-Node (Await { if (Enabled $id) { Control $id } } "Unavailable $id.") }
function Choice($scope, [string]$name, [switch]$exact) {
    if (!$scope) { return }
    foreach ($item in $scope.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true))) {
        if (!$item.Current.IsEnabled) { continue }
        $labels = @($item.Current.Name) + @($item.FindAll([Windows.Automation.TreeScope]::Descendants,
            [Windows.Automation.Condition]::TrueCondition) | ForEach-Object { $_.Current.Name })
        if (($exact -and $name -cin $labels) -or (!$exact -and ($labels -like "$name*"))) { return $item }
    }
}
function Select-Choice($item) {
    $selection = $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern)
    if (!$selection.Current.IsSelected) { $selection.Select() }
}
function Select-Combo([string]$id, [string]$name) {
    $combo = Await { if (Enabled $id) { Control $id } } "Unavailable $id."
    $expand = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    try {
        $item = Await {
            $node = Choice $combo $name -exact
            if (!$node) { $node = App-Windows | ForEach-Object { Choice $_ $name -exact } | Select-Object -First 1 }
            $node
        } "Missing $name in $id."
        # Selection immediately disables this ComboBox while the peer is read.
        # Its UIA item can vanish before Select returns. Never repeat the gesture.
        try { Select-Choice $item }
        catch [System.Management.Automation.MethodInvocationException] {
            if ($id -ne 'Service') { throw }
        }
    }
    finally { try { $expand.Collapse() } catch [InvalidOperationException], [Windows.Automation.ElementNotAvailableException] {} }
    $null = Await {
        $current = Control $id
        if (!$current -or !$current.Current.IsEnabled) { return $false }
        $selected = $current.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        $selected.Count -eq 1 -and $selected[0].Current.Name -ceq $name
    } "Selection did not settle on $name in $id."
}
function Select-Host([string]$name = $hostAlias) {
    $item = Await { Choice (Control HostList) $name } "Missing SSH host $name."
    Select-Choice $item
    $null = Await { (Text Detail) -like "$name*" } "Could not select $name."
}
function Show-Confirmation([string]$control, [string]$action, [string]$impact = '') {
    Click $control
    $null = Await { (Text ConfirmTarget) -like "*$peerAlias*" } 'Confirmation did not name the service.'
    $text = Text ConfirmTarget
    Check ($text -like "*$hostAlias*" -and $text -like "*:$($peer.sshPort)*" -and $text -like "*$action*") 'Confirmation did not identify the peer route and action.'
    if ($impact) { Check ($text.Contains($impact)) 'Confirmation omitted impact on active channels.' }
}
function Dialog([string]$action) {
    $id = if ($action -ceq '取消') { 'CloseButton' } else { 'PrimaryButton' }
    $dialogAction = [Windows.Automation.AndCondition]::new((Property id $id), (Property name $action))
    Invoke-Node (Await { Find $editor $dialogAction } "Missing confirmation $action.")
    $null = Await { !(Control ConfirmTarget) -or (Control ConfirmTarget).Current.IsOffscreen } 'Confirmation did not close.'
}
function Run-Action([string]$control, [string]$action, [string]$impact = '') {
    if ($FixtureOnly) { return Begin-Action "$prefix/connections/$hostAlias/$($control.ToLowerInvariant())" $body }
    Show-Confirmation $control $action $impact
    Dialog $action
}
function Refreshed {
    $null = Await { (Enabled Refresh) -and (Text Status) -like "*$peerAlias*可读主机*" } 'Connection state did not refresh.'
}
function Open-Desktop {
    $script:app = Spawn $appPath @() $local -relay
    $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
    $script:main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    $null = Await { (Find $main (Property name "daemon $($local.health.pid)")) -or
        @((Requests $local) | Where-Object { $_.method -ceq 'GET' -and $_.path -ceq '/connections' }).Count -gt 0 } 'Main WinUI did not connect to the isolated daemon.'
    Invoke-Node (Await { Find $main (Property id 'TopMenuTools') } 'Main menu unavailable.')
    Expand-ReviewRegisteredMenu $main
    Invoke-Node (Await {
        App-Windows | ForEach-Object { Find $_ (Property id 'MenuRegisteredConnections') } | Select-Object -First 1
    } 'Registered connection menu item unavailable.')
    $script:editor = Await {
        App-Windows | Where-Object { Find $_ (Property id 'RegisteredConnectionsService') } | Select-Object -First 1
    } 'Registered connection window did not open.'
    Select-Combo Service $limitedAlias
    $null = Await { (Text Status) -like '*缺少管理权限*' } 'Scoped connection view did not report the permission limitation.'
    Select-Host
    Check ((Text Detail) -like '*状态不可用*' -and !(Enabled Connect)) 'Scoped connection view enables a write.'
    Select-Combo Service $peerAlias
    Refreshed
    Select-Host
    Check ((Text Detail) -like "*:$($peer.sshPort)*未保持*") 'Peer window displayed a local or unknown host.'
}

try {
    $null = Docker-Command @('image','inspect','--format','{{.Id}}',$image)
    $local = Fixture 'local' 'a'
    $peer = Fixture 'peer' 'b'
    Check ($local.health.instance_id -cne $peer.health.instance_id) 'Fixture daemon identities must differ.'
    $revision = Register-Peer
    $binding = Bind $peerAlias $revision
    $limited = Bind $limitedAlias $revision
    $route = @($binding.routes | Where-Object { $_.profiles[0].name -ceq $hostAlias })
    Check ($binding.management -and !$limited.management -and $limited.hosts.Count -eq 1 -and
        $binding.health.instance_id -eq $peer.health.instance_id -and $route.Count -eq 1 -and
        $route[0].profiles[0].port -eq $peer.sshPort -and $route[0].profiles[0].port -ne $local.sshPort) 'Peer inventory or scope is not isolated.'
    $prefix = "/remote-workflow/$peerAlias/$revision/$($peer.health.instance_id)"
    $body = @{ expected_route = $route[0] }
    $scopedPath = "/remote-workflow/$limitedAlias/$revision/$($peer.health.instance_id)/connections"
    $scoped = Api $local $scopedPath -relay -raw
    Check ($scoped.StatusCode -eq 403) 'Scoped registration unexpectedly read management status.'
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $http = [Net.Http.HttpClient]::new($handler)
    $http.BaseAddress = "http://$($local.relay)/"
    $http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $local.token)
    $http.DefaultRequestHeaders.Add('x-agent2ssh-workflow-instance', $local.health.instance_id)
    $http.DefaultRequestHeaders.ExpectContinue = $false

    Reset-Trace
    if (!$FixtureOnly) {
        Open-Desktop
        Select-Combo Sort '保持连接状态升序'
        $search = Control Search
        $search.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($hostAlias)
        $null = Await { (Choice (Control HostList) $hostAlias) -and !(Choice (Control HostList) $otherAlias) } 'Host search was not applied.'
        Select-Host
        Show-Confirmation Connect '保持连接'
        Dialog '取消'
        $null = Await { (Text Result) -like '*已取消*' } 'Cancel was not shown.'
    }
    Trace '01-inventory-scope-and-zero-writes' 0 0 0 $false

    Reset-Trace
    $task = Run-Action Connect '保持连接'
    if ($FixtureOnly) { Check ((Receipt $task).body.ok) 'Connect receipt missing.' }
    else { Refreshed; $null = Await { (Text Result) -like '*服务已确认：保持连接*' -and (Text Detail) -like '*已保持*健康*' } 'Keep connection receipt missing.' }
    Trace '02-connect' 1 1 1 $true

    Reset-Trace
    Fault $local "$prefix/connections/$hostAlias/reconnect" delay 4
    $task = Run-Action Reconnect '重连保持连接' '活动通道'
    if ($FixtureOnly) { Check ((Receipt $task).body.ok) 'Reconnect receipt missing.' }
    else {
        $null = Await { (Text Status) -like '*等待登记服务回执*' } 'Reconnect wait was not shown.'
        Check (!(Enabled Reconnect) -and !(Enabled Disconnect) -and !(Enabled Service) -and !(Enabled Close)) 'An in-flight change did not protect repeat, selection and close.'
        Refreshed
        $null = Await { (Text Result) -like '*服务已确认：重连保持连接*' } 'Reconnect receipt missing.'
    }
    Trace '03-reconnect' 1 1 2 $true

    Reset-Trace
    Fault $peer "/connections/$hostAlias/disconnect" drop
    $task = Run-Action Disconnect '断开保持连接' '活动通道'
    if ($FixtureOnly) {
        $lost = Receipt $task
        Check ($lost.status -eq 502 -and $lost.body.code -ceq 'remote_connection_result_unknown') 'Broker did not distinguish peer reply loss.'
        $null = Api $local "$prefix/connections" -relay
    } else {
        $null = Await { (Text Result) -like '*结果待确认*当前观察：未保持*未自动重发*' -and (Enabled Review) } 'Lost reply did not trigger same-target read-only recovery.'
        Check (!(Enabled Connect) -and !(Enabled Service)) 'Uncertain result allowed another write or another service.'
        $main.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
        $null = Await {
            $summary = Find $main (Property id 'ExitSummaryText')
            $summary -and $summary.Current.HelpText -like '*登记服务连接*' -and
                $summary.Current.HelpText -like '*已发送但结果未知*'
        } 'Main exit did not include the pending registered connection.'
        Invoke-Node (Await { Find $main (Property id 'CloseButton') } 'Cannot cancel exit.')
        $null = Await { !(Find $main (Property id 'ExitSummaryText')) -and (Enabled Review) } 'Exit cancellation lost read-back state.'
        Check (!(Enabled Connect) -and !(Enabled Service)) 'Exit cancellation unlocked unconfirmed writes.'
        Write-Host 'PASS exit retains the unconfirmed peer result'
        Click Review
        Dialog '确认已核对'
        $null = Await { Enabled Connect } 'Connection actions did not resume after review.'
    }
    $dispatched = @(Connection-Posts (Requests $peer))
    Check ($dispatched.Count -eq 1 -and $dispatched[0].mode -ceq 'drop' -and
        @((Requests $peer) | Where-Object { $_.path -ceq '/connections' -and $_.method -ceq 'GET' -and $_.at -gt $dispatched[0].at }).Count -gt 0) 'Lost reply was duplicated or lacked a later peer read.'
    Trace '04-lost-disconnect-readback' 1 1 2 $false

    Reset-Trace
    $null = Api $peer '/gate/pause' POST @{ reason = 'B14 fixture peer gate' }
    $task = Run-Action Connect '保持连接'
    if ($FixtureOnly) { Check ((Receipt $task).status -eq 423) 'Peer Gate did not refuse connect.' }
    else { $null = Await { (Text Result) -match '未完成.*paused|未完成.*423|未完成.*B14 fixture peer gate' } 'Peer Gate refusal was not shown.' }
    Trace '05-peer-gate' 1 1 2 $false
    $null = Api $peer '/gate/resume' POST @{}
    if (!$FixtureOnly) { Click Refresh; Refreshed; Select-Host }

    Reset-Trace
    $policy = Join-Path $peer.config 'approval_policies.toml'
    @'
mode = "ask"

[[policies]]
name = "B14 fixture connection approval"
command_pattern = "connect"
requires_approval = true
'@ | Set-Content -LiteralPath $policy -Encoding utf8NoBOM
    $task = Run-Action Connect '保持连接'
    $approval = Await { (Api $peer '/approvals') | Where-Object {
        $_.status -ceq 'pending' -and $_.host -ceq $hostAlias -and $_.command -ceq 'connect'
    } | Select-Object -First 1 } 'Peer did not create a bound connection approval.'
    Check (@((Api $local '/approvals') | Where-Object { $_.host -ceq $hostAlias }).Count -eq 0) 'Approval was created on the local daemon.'
    $null = Api $peer "/approvals/$($approval.id)/reject" POST @{}
    if ($FixtureOnly) { Check ((Receipt $task).status -in 403, 400) 'Peer approval rejection did not return.' }
    else { $null = Await { (Text Result) -match '未完成.*reject|未完成.*denied|未完成.*拒绝|未完成.*403' } 'Approval rejection was not shown.' }
    Trace '06-peer-approval-rejection' 1 1 2 $false
    Remove-Item -LiteralPath $policy
    if (!$FixtureOnly) { Click Refresh; Refreshed; Select-Host }

    Reset-Trace
    if (!$FixtureOnly) { Show-Confirmation Connect '保持连接' }
    $changed = $peer.profile.Clone()
    $changed.port = Port
    Write-Inventory $peer $changed
    if ($FixtureOnly) {
        $stale = Api $local "$prefix/connections/$hostAlias/connect" POST $body -relay -raw
        Check ($stale.StatusCode -eq 409 -and ($stale.Content | ConvertFrom-Json).code -ceq 'route_changed') 'Peer accepted an expired SSH route.'
        Trace '07-route-expired' 1 1 2 $false
    } else {
        Dialog '保持连接'
        $null = Await { (Text Result) -like '*未完成*已变化*' } 'Client did not catch the expired route.'
        Trace '07-route-expired' 0 0 2 $false
    }
    Write-Inventory $peer $peer.profile
    if (!$FixtureOnly) { Click Refresh; Refreshed; Select-Host }

    Reset-Trace
    if (!$FixtureOnly) { Show-Confirmation Connect '保持连接' }
    $newRevision = Register-Peer -altered
    Check ($newRevision -cne $revision) 'Registration revision did not change.'
    if ($FixtureOnly) {
        $stale = Api $local "$prefix/connections/$hostAlias/connect" POST $body -relay -raw
        Check ($stale.StatusCode -eq 409 -and ($stale.Content | ConvertFrom-Json).code -ceq 'remote_registry_changed') 'Broker accepted an expired registration.'
        Trace '08-registry-expired' 1 0 2 $false
    } else {
        Dialog '保持连接'
        $null = Await { (Text Result) -like '*未完成*已变化*' } 'Client accepted the expired registration.'
        Trace '08-registry-expired' 0 0 2 $false
    }

    $peerAudit = @((Api $peer '/audit?limit=100') | Where-Object { $_.host -ceq $hostAlias -and $_.command -in 'connect','disconnect' })
    $localAudit = @((Api $local '/audit?limit=100') | Where-Object { $_.host -ceq $hostAlias -and $_.command -in 'connect','disconnect' })
    Check ($localAudit.Count -eq 0 -and @($peerAudit | Where-Object { $_.exit_code -eq 0 }).Count -eq 3) 'Real operations lacked three successful peer-only audit records.'
    Save-Evidence '09-peer-audit' @{ local = $localAudit; peer = $peerAudit }
}
catch {
    $failure = $_
    Write-Host $_.ScriptStackTrace
    if ($editor) { Write-Host "State: $(Text Status) / $(Text Detail) / $(Text Result)" }
    throw
}
finally {
    Save-Evidence 'summary' @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; stages = $stages
        error = if ($failure) { $failure.Exception.Message } else { $null } }
    if ($http) { $http.Dispose() }
    if ($app -and !$app.HasExited) {
        $app.Kill()
        [void]$app.WaitForExit(5000)
    }
    foreach ($service in $services) {
        if ($service.startAttempted) {
            try { Invoke-FixtureCli $service @('daemon','stop') -daemonLifecycle } catch { Write-Warning 'Fixture daemon stop failed.' }
        }
        $actualLabel = & $docker inspect --format ('{{index .Config.Labels "' + $label + '"}}') $service.container 2>$null
        if ($LASTEXITCODE -eq 0 -and $actualLabel -ceq $run) { & $docker rm -f $service.container 2>$null | Out-Null }
    }
    foreach ($process in $children) {
        if (!$process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
        $process.Dispose()
    }
    $cleanPath = (Resolve-Path -LiteralPath $temp).Path
    if ((Split-Path -Leaf $cleanPath) -like 'a2s-b14-connections-*' -and
        (Split-Path -Parent $cleanPath).TrimEnd('\') -ieq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $cleanPath -Recurse -Force
    }
    Write-Host "Evidence at $evidence"
}
