#requires -Version 7.3
<#
.SYNOPSIS
Review the registered activity window with isolated daemons and real Docker OpenSSH.
.DESCRIPTION
Use -FixtureOnly to run the broker contract without opening WinUI. Otherwise use pwsh -STA.
The packaged application must include the batch 15 activity menu and topology callback.
The script sends session and Gate fixture requests directly to isolated daemons. The peer
relay traces product reads independently of those fixture writes.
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
    Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class ActivityReviewWindow {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
"@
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
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b15-activity-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b15-activity-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$ports = [Collections.Generic.HashSet[int]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$containers = [Collections.Generic.List[hashtable]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$streams = [Collections.Generic.List[IDisposable]]::new()
$checks = [Collections.Generic.List[string]]::new()
$label = 'io.agent2ssh.b15-activity'
$image = 'agent2ssh-windows-sshd:local'
$hostAlias = 'b15-same-host'
$hiddenAlias = 'b15-private-host'
$fullAlias = 'b15-peer'
$limitedAlias = 'b15-limited'
$otherAlias = 'b15-other'
$app = $main = $activity = $client = $failure = $null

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
    $fixture = @{ name = "a2s-b15-activity-$run-$side"; port = (Port); key = (Join-Path $temp "ssh-$side") }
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
    $hidden = [ordered]@{ name = $hiddenAlias; host = '127.0.0.1'; port = (Port); user = $ssh.user; key_path = $ssh.key }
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

[[remotes]]
alias = "$otherAlias"
url = "http://$($other.relay)"
token = "$($other.token)"
"@
    if ($Changed) { $registration += "`n[remotes.scope]`nallowed_hosts = [`"$hostAlias`"]`n" }
    $registration | Set-Content -LiteralPath (Join-Path $broker.config 'remotes.toml') -Encoding utf8NoBOM
    (Fixture-Cli $broker @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision
}
function Prefix([string]$alias, [string]$revision, $service) { "/remote-workflow/$alias/$revision/$($service.health.instance_id)" }
function Read-Binding([string]$alias, [string]$revision) {
    Api $broker '/remote-workflow/bind' POST @{ alias = $alias; registry = $revision }
}
function Gate-Marker($service, [string]$marker) { $null = Api $service '/gate/resume' POST @{ reason = $marker } }
function Start-Stream([string]$prefix) {
    $response = $client.GetAsync("$prefix/events/stream", [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    $streams.Add($response)
    Check ([int]$response.StatusCode -eq 200 -and $response.Content.Headers.ContentType.MediaType -ceq 'text/event-stream') 'Expected a live SSE body.'
    $streamReader = [IO.StreamReader]::new($response.Content.ReadAsStream())
    $streams.Add($streamReader)
    @{ response = $response; reader = $streamReader }
}
function Read-Event($stream) {
    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(20))
    try {
        while ($null -ne ($line = $stream.reader.ReadLineAsync($deadline.Token).GetAwaiter().GetResult())) {
            if ($line.StartsWith('data: ')) { return $line.Substring(6) | ConvertFrom-Json }
        }
    } finally { $deadline.Dispose() }
}
function Login-Count($ssh) {
    Assert-Container $ssh
    [int](Docker @('exec',$ssh.name,'bash','/tmp/a2s-sftp-login-count'))
}
function Effects {
    [ordered]@{
        broker_logins = Login-Count $left
        peer_logins = Login-Count $right
        broker_sessions = @((Api $broker '/sessions/usage').sessions | ForEach-Object id)
        peer_sessions = @((Api $peer '/sessions/usage').sessions | ForEach-Object id)
        other_sessions = @((Api $other '/sessions/usage').sessions | ForEach-Object id)
        peer_security_writes = @((Trace $peer) | Where-Object method -CNE 'GET')
        other_security_writes = @((Trace $other) | Where-Object method -CNE 'GET')
    }
}
function Property([string]$kind, $value) {
    $element = [Windows.Automation.AutomationElement]
    $property = switch ($kind) {
        id { $element::AutomationIdProperty }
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
function Select-Service([string]$alias) {
    $box = Await { $item = Activity Service; if ($item -and $item.Current.IsEnabled) { $item } } 'Service picker unavailable.'
    $expand = $box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    try {
        $item = Await {
            foreach ($window in @($box) + @(Windows)) {
                foreach ($row in $window.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true))) {
                    if ($row.Current.Name -ceq $alias) { return $row }
                }
            }
        } "Service choice $alias unavailable."
        $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    } finally {
        if ($expand.Current.ExpandCollapseState -eq 'Expanded') { $expand.Collapse() }
    }
}
function Event-Visible([string]$text) {
    $list = Activity Events
    $list -and @($list.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name.Contains($text) }).Count -gt 0
}
function Open-Activity([switch]$reuse) {
    if (!$reuse) {
        $script:app = Run-Process $appPath @() $broker
        $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
        $script:main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        $null = Await {
            $info = Get-Content -LiteralPath (Join-Path $broker.config 'app.log') -Tail 100 -ErrorAction SilentlyContinue
            $info -match 'event stream client connected'
        } 'WinUI did not connect to the isolated broker.'
    } else {
        # Process.MainWindowHandle can now point to the connections window.
        $handle = [IntPtr]$main.Current.NativeWindowHandle
        [void][ActivityReviewWindow]::SetForegroundWindow($handle)
        $null = Await { [ActivityReviewWindow]::GetForegroundWindow() -eq $handle } 'Cannot activate the original console.'
    }
    Activate-Control (Await { Find $main 'TopMenuTools' } 'Main navigation menu unavailable.')
    Expand-ReviewRegisteredMenu $main
    Activate-Control (Await { Windows | ForEach-Object { Find $_ 'MenuRegisteredActivity' } | Select-Object -First 1 } 'Registered activity menu unavailable.')
    $script:activity = Await { Windows | Where-Object { Find $_ 'RegisteredActivityService' } | Select-Object -First 1 } 'Registered activity window did not open.'
    $null = Await { (Read-Label Status) -like '*请选择登记服务*' } 'The activity window auto-selected a registration.'
}
function Select-TopologyHost {
    $hostRow = Await { Activity "TopologyHost-$hostAlias" } 'Topology SSH host unavailable.'
    $hostRow.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
}

try {
    $null = Docker @('image','inspect','--format','{{.Id}}',$image)
    $left = Start-SSH 'a'
    $right = Start-SSH 'b'
    $broker = Start-ServiceFixture 'broker' $left
    $peer = Start-ServiceFixture 'peer' $right -relay
    $other = Start-ServiceFixture 'other' $left -relay
    Check (@($services | ForEach-Object { $_.health.instance_id } | Sort-Object -Unique).Count -eq 3) 'Fixture daemon instances must differ.'
    $revision = Register
    $primaryPath = Prefix $fullAlias $revision $peer
    $limitedPath = Prefix $limitedAlias $revision $peer
    $otherPath = Prefix $otherAlias $revision $other
    $first = Read-Binding $fullAlias $revision
    $limited = Read-Binding $limitedAlias $revision
    Check ($first.non_file -and $first.management -and $first.health.instance_id -ceq $peer.health.instance_id -and
        ($first.hosts | Where-Object name -CEQ $hostAlias).port -eq $right.port -and
        !$limited.non_file -and !$limited.management -and @($limited.hosts).Count -eq 1 -and $limited.hosts[0].name -ceq $hostAlias) 'Broker inventory or registration scope mismatch.'
    foreach ($route in 'events/stream','sessions/usage','connections') {
        Check ((Api $broker "$limitedPath/$route" -raw).StatusCode -eq 403) "Restricted registration exposed $route."
    }
    Pass 'Same alias is bound to the peer SSH endpoint and restricted reads are refused.'

    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $client = [Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(15)
    $client.BaseAddress = "http://$($broker.address)/"
    $client.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$broker.token)
    $client.DefaultRequestHeaders.Add('x-agent2ssh-workflow-instance',$broker.health.instance_id)
    $client.DefaultRequestHeaders.Accept.ParseAdd('text/event-stream')

    if (!$FixtureOnly) {
        Open-Activity
        Select-Service $fullAlias
        $null = Await { (Read-Label EventStatus) -like '*事件流在线*' } 'Peer event stream not online in WinUI.'
        $stream = $null
    } else {
        $stream = Start-Stream $primaryPath
        Check ((Read-Event $stream).event_type -ceq 'stream_connected') 'Broker stream handshake missing.'
    }

    Gate-Marker $broker "local-$run"
    Gate-Marker $peer "peer-$run"
    $confirmedRoute = $first.routes | Where-Object { $_.profiles[0].name -ceq $hostAlias } | Select-Object -First 1
    $held = Api $peer "/connections/$hostAlias/connect" POST @{ expected_route = $confirmedRoute }
    Check ($held.connected -or $held.ok) 'Fixture did not retain a real SSH connection.'
    $session = Api $peer '/sessions' POST @{ host = $hostAlias; source = 'b15-fixture'; expected_route = $confirmedRoute }
    Check ($session.id) 'Fixture did not open a real SSH session.'
    if ($FixtureOnly) {
        $event = Read-Event $stream
        Check ($event.event_type -ceq 'gate_changed' -and $event.data.reason -ceq "peer-$run") 'Broker leaked a local event.'
    } else {
        $null = Await { Event-Visible "peer-$run" } 'Peer Gate event did not appear.'
        Check (!(Event-Visible "local-$run")) 'The window displayed a local-only event.'
        $null = Await { (Read-Label Usage) -like '*会话占用 1*' -and (Read-Label Summary) -like '*已保持 1*' } 'The window did not read real peer occupancy and retained state.'
        $field = Activity Filter
        $field.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('gate_changed peer-')
        $null = Await { (Event-Visible "peer-$run") -and !(Event-Visible 'session_opened') } 'The event filter did not set the visible range.'
        $field.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue('')
    }
    $usage = Api $broker "$primaryPath/sessions/usage"
    Check (@($usage.sessions).Count -eq 1 -and $usage.sessions[0].id -ceq $session.id -and
        @((Api $broker '/sessions/usage').sessions | Where-Object { $_ }).Count -eq 0 -and
        @((Api $broker "$primaryPath/connections") | Where-Object { $_.host -ceq $hostAlias -and $_.connected }).Count -eq 1) 'Broker occupancy or retention is misattributed.'
    $before = Effects
    Check ($before.broker_logins -eq 0 -and $before.peer_logins -ge 1) 'Fixture SSH logins are not isolated.'
    Pass 'Fixture-created peer activity, held state and PTY appear only in peer reads.'

    if (!$FixtureOnly) {
        Select-TopologyHost
        $null = Await { (Read-Label TopologyDetail) -like "*:$($right.port)*" } 'Topology did not show the peer endpoint.'
        Click Locate
        $null = Await {
            $detail = Windows | ForEach-Object { Find $_ 'RegisteredConnectionsDetail' } | Select-Object -First 1
            $detail -and ($detail.Current.Name + $detail.Current.HelpText) -like "*$hostAlias*:$($right.port)*"
        } 'Topology did not locate the correct registered connection.'
        Select-Service $limitedAlias
        $null = Await {
            (Read-Label Usage) -like '*会话占用不可用*拒绝读取*' -and
            (Read-Label EventStatus) -like '*事件流不可用*拒绝读取*'
        } 'Limited activity did not degrade explicitly.'
        Check (!(Event-Visible "peer-$run") -and !(Activity "TopologyHost-$hiddenAlias")) 'Switching to a limited registration displayed old or hidden data.'
        Select-Service $otherAlias
        $null = Await { (Read-Label EventStatus) -like '*事件流在线*' -and (Read-Label Status) -like "*$otherAlias*" } 'Second peer stream not online.'
        Gate-Marker $peer "old-$run"
        Gate-Marker $other "other-$run"
        $null = Await { Event-Visible "other-$run" } 'Second peer event not displayed.'
        Check (!(Event-Visible "old-$run")) 'A late event from the old peer appeared after switching.'
        Select-TopologyHost
        $null = Await { (Read-Label TopologyDetail) -like "*:$($left.port)*" } 'Second peer topology retained the original endpoint.'
    } else {
        $second = Start-Stream $otherPath
        Check ((Read-Event $second).event_type -ceq 'stream_connected') 'Second peer could not subscribe.'
        Gate-Marker $other "other-$run"
        Check ((Read-Event $second).data.reason -ceq "other-$run") 'Second peer event mismatch.'
        $second.reader.Dispose()
        $second.response.Dispose()
    }
    Pass 'Second registration has its own bound topology and live events.'

    $expired = Register -Changed
    Check ($expired -cne $revision) 'Fixture registration revision did not change.'
    Gate-Marker $peer "expired-$run"
    Gate-Marker $other "expired-$run"
    if ($FixtureOnly) {
        do { $remaining = Read-Event $stream } while ($remaining -and $remaining.data.reason -cne "expired-$run")
        Check (!$remaining) 'An existing broker SSE stream forwarded a retired registration event.'
    } else {
        $null = Await { (Read-Label Status) -like '*登记已变化*' -and !(Activity "TopologyHost-$hostAlias") } 'The expired selection was not invalidated.'
        Check (!(Event-Visible "expired-$run")) 'The expired stream displayed a new event.'
    }
    Check ((Api $broker "$primaryPath/access" -raw).StatusCode -eq 409) 'Old registry accepted a topology read.'
    Pass 'A live stream ended on registration change and the old binding refused topology reads.'

    if (!$FixtureOnly) {
        Click RefreshServices
        Select-Service $fullAlias
        $null = Await { (Read-Label EventStatus) -like '*事件流在线*' } 'Refreshed stream did not open.'
        # Verify live cancellation separately from peer shutdown. Match the exact
        # broker socket that sent the SSE request to this fixture's relay.
        $streamCall = Trace $peer | Where-Object path -CEQ '/events/stream' | Select-Object -Last 1
        $streamPort = $streamCall.semantic.client_port
        function Stream-Connected {
            [Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpConnections() |
                Where-Object { $_.State -eq 'Established' -and $_.LocalEndPoint.Port -eq $streamPort -and
                    $_.RemoteEndPoint.ToString() -ceq $peer.relay }
        }
        Check ($streamPort -and (Stream-Connected)) 'No live broker subscription found.'
        Click Close
        $null = Await { !(Windows | Where-Object { Find $_ 'RegisteredActivityService' }) } 'Activity window still open.'
        $null = Await { !(Stream-Connected) } 'The broker subscription outlived its window.'
        Check ((Api $peer '/health').ok -and !$app.HasExited) 'Peer or desktop stopped during subscription cleanup.'
        Pass 'Closing the activity window released its live SSE socket while the peer and app stayed online.'
        Open-Activity -reuse
        Select-Service $fullAlias
        $null = Await { (Read-Label EventStatus) -like '*事件流在线*' } 'New activity window did not subscribe.'
        Fixture-Cli $peer @('daemon','stop') -lifecycle
        $peer.started = $false
        $null = Await { (Read-Label EventStatus) -like '*事件流已断开*' -or (Read-Label Status) -like '*离线*' } 'Stopped peer did not produce a visible stream or service interruption.'
        Click Close
        $null = Await { !(Windows | Where-Object { Find $_ 'RegisteredActivityService' }) } 'The activity window did not close.'
    } else {
        $live = Start-Stream (Prefix $fullAlias $expired $peer)
        Check ((Read-Event $live).event_type -ceq 'stream_connected') 'Failed to reopen peer stream.'
        Fixture-Cli $peer @('daemon','stop') -lifecycle
        $peer.started = $false
        Check (!(Read-Event $live)) 'The peer stream survived peer shutdown.'
    }
    $after = [ordered]@{
        broker_logins = Login-Count $left
        peer_logins = Login-Count $right
        broker_sessions = @((Api $broker '/sessions/usage').sessions | ForEach-Object id)
        other_sessions = @((Api $other '/sessions/usage').sessions | ForEach-Object id)
    }
    $peerReads = @(Trace $peer)
    $otherReads = @(Trace $other)
    Check ($before.broker_logins -eq $after.broker_logins -and $before.peer_logins -eq $after.peer_logins -and
        $after.broker_sessions.Count -eq 0 -and $after.other_sessions.Count -eq 0 -and
        @(($peerReads + $otherReads) | Where-Object method -CNE 'GET').Count -eq 0) 'The read-only activity created a login, session, or peer write.'
    Evidence 'isolation' @{ before = $before; after = $after; peer_reads = $peerReads; other_reads = $otherReads }
    Pass 'Peer shutdown interrupted the stream. All relayed activity and navigation remained read-only.'
} catch {
    $failure = $_
    Write-Host $_.ScriptStackTrace
    if ($activity) { Write-Host "Activity state $(Read-Label Status) / $(Read-Label EventStatus) / $(Read-Label Result)" }
    throw
} finally {
    Evidence 'summary' @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks
        failure = if ($failure) { $failure.Exception.Message } else { $null } }
    foreach ($stream in $streams) { $stream.Dispose() }
    if ($client) { $client.Dispose() }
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
    if ((Split-Path -Leaf $resolved) -like 'a2s-b15-activity-*' -and
        (Split-Path -Parent $resolved).TrimEnd('\') -ieq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    Write-Host "Evidence at $evidence"
}
