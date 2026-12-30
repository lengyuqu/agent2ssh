#requires -Version 7.3
<#
.SYNOPSIS
Verify bound registered notifications with isolated Windows daemons and, optionally, WinUI.
.DESCRIPTION
Use -FixtureOnly to run the real broker and SSE contract without opening any windows.
Use pwsh -STA for UI Automation. -SystemDelivery opts the isolated app profile into
native delivery while preserving Windows notification permissions. UIA opens the same
locator from the in-app center. Native toast invocation and lock-screen interaction
are separate manual observations.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$FixtureOnly,
    [switch]$SystemDelivery
)

$ErrorActionPreference = 'Stop'
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA for the WinUI check.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
    . (Join-Path $PSScriptRoot 'registered-selection.ps1')
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
foreach ($path in $appPath, $cli, (Join-Path $packageRoot 'tools/agent2ssh-daemon.exe')) {
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw 'Incomplete WinUI release package.' }
}
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [guid]::NewGuid().ToString('N').Substring(0,12)
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b18-notifications-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b18-notifications-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$ports = [Collections.Generic.HashSet[int]]::new()
$processes = [Collections.Generic.List[Diagnostics.Process]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$resources = [Collections.Generic.List[IDisposable]]::new()
$checks = [Collections.Generic.List[string]]::new()
$sharedEvent = [guid]::NewGuid().ToString('D')
$secretMarker = 'B18_APPROVAL_PRIVATE'
$peerName = 'notice-peer-a'
$otherName = 'notice-peer-b'
$nativeDelivery = 'not checked'
$inApp = 'not checked'
$activation = 'not checked'
$explicitDecisions = 0
$failure = $null
$app = $activity = $center = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 25) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if ($value = & $condition) { return $value } }
        catch [Net.Http.HttpRequestException], [Microsoft.PowerShell.Commands.HttpResponseException], [Net.WebException] { }
        catch {
            if ($_.Exception.GetType().Name -ne 'ElementNotAvailableException' -and
                (!$_.Exception.InnerException -or $_.Exception.InnerException.GetType().Name -ne 'ElementNotAvailableException')) { throw }
        }
        Start-Sleep -Milliseconds 125
    } while ($timer.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function New-Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $number = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($number))
    $number
}
function Spawn([string]$file, [string[]]$arguments, $service = $null, [switch]$redirect) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -cne $appPath
    $start.WorkingDirectory = Split-Path -Parent $file
    $start.RedirectStandardOutput = $start.RedirectStandardError = $redirect.IsPresent
    if ($service) {
        foreach ($key in 'AGENT2SSH_CONFIG_DIR','APPDATA','LOCALAPPDATA','HOME','USERPROFILE') { $start.Environment[$key] = $service.config }
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $service.config 'layout'
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $service.address
        foreach ($key in 'AGENT2SSH_DAEMON_TOKEN','AGENT2SSH_DAEMON_URL','COMPLETE') { [void]$start.Environment.Remove($key) }
    }
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $process = [Diagnostics.Process]::Start($start)
    $processes.Add($process)
    $process
}
function Fixture-Cli($service, [string[]]$arguments, [switch]$lifecycle) {
    $process = Spawn $cli $arguments $service -redirect:(!$lifecycle)
    if (!$lifecycle) { $stdout = $process.StandardOutput.ReadToEndAsync(); $stderr = $process.StandardError.ReadToEndAsync() }
    Check ($process.WaitForExit(20000) -and $process.ExitCode -eq 0) 'Isolated fixture CLI operation failed.'
    if (!$lifecycle) {
        Check ($stdout.Wait(4000) -and $stderr.Wait(4000)) 'Fixture CLI streams did not close.'
        $stdout.GetAwaiter().GetResult()
    }
}
function Api($service, [string]$path, [string]$method = 'GET', $data = $null, [switch]$raw) {
    $request = @{ Uri = "http://$($service.address)$path"; Method = $method; NoProxy = $true; TimeoutSec = 10
        Headers = @{ Authorization = "Bearer $($service.token)" } }
    if ($service.health) { $request.Headers['x-agent2ssh-workflow-instance'] = $service.health.instance_id }
    if ($null -ne $data) { $request.ContentType = 'application/json'; $request.Body = ConvertTo-Json $data -Depth 8 -Compress }
    if ($raw) { return Invoke-WebRequest @request -SkipHttpErrorCheck }
    Invoke-RestMethod @request
}
function Service([string]$name, [switch]$relay) {
    $service = @{ config = [IO.Directory]::CreateDirectory((Join-Path $temp $name)).FullName; address = "127.0.0.1:$(New-Port)" }
    $services.Add($service)
    @'
[[policies]]
name = "Notification expiry fixture"
hosts = ["local:cmd"]
command_pattern = "*B18_APPROVAL_PRIVATE_EXPIRES*"
requires_approval = true
ttl_secs = 8

[[policies]]
name = "Notification review fixture"
hosts = ["local:cmd"]
command_pattern = "*B18_APPROVAL_PRIVATE*"
requires_approval = true
ttl_secs = 100
'@ | Set-Content -LiteralPath (Join-Path $service.config 'approval_policies.toml') -Encoding utf8NoBOM
    $service.started = $true
    Fixture-Cli $service @('daemon','start') -lifecycle
    $service.token = (Get-Content -LiteralPath (Join-Path $service.config 'daemon.token') -Raw).Trim()
    $service.health = Await { $health = Api $service '/health'; if ($health.ok) { $health } } 'Isolated daemon did not start.'
    Check (($service.health.config_dir -replace '^[\\]{2}\?[\\]', '') -ieq $service.config) 'Daemon did not use its isolated profile.'
    if ($relay) {
        $service.relay = New-Port
        $service.control = New-Port
        $null = Spawn $python @('-B','-u',$relayScript,(Join-Path $PSScriptRoot 'fixture-proxy.py'),$sharedEvent,
            '--listen',"$($service.relay)",'--upstream',$service.address,'--control',"$($service.control)",'--semantic-trace') -redirect
        $null = Await { Invoke-RestMethod "http://127.0.0.1:$($service.control)/stats" -NoProxy -TimeoutSec 2 } 'Peer relay failed to start.'
    }
    $service
}
function Register([switch]$limited) {
    $value = @"
[[remotes]]
alias = "$peerName"
url = "http://127.0.0.1:$($peer.relay)"
token = "$($peer.token)"

[[remotes]]
alias = "$otherName"
url = "http://127.0.0.1:$($other.relay)"
token = "$($other.token)"
"@
    if ($limited) { $value += "`n[remotes.scope]`nallowed_hosts = [`"local:cmd`"]`n" }
    $value | Set-Content -LiteralPath (Join-Path $broker.config 'remotes.toml') -Encoding utf8NoBOM
    (Fixture-Cli $broker @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision
}
function Broker-Path([string]$alias, $service, [string]$revision) { "/remote-workflow/$alias/$revision/$($service.health.instance_id)" }
function Client($service) {
    $settings = [Net.Http.HttpClientHandler]::new()
    $settings.UseProxy = $false
    $http = [Net.Http.HttpClient]::new($settings)
    $http.BaseAddress = [uri]"http://$($service.address)/"
    $http.Timeout = [TimeSpan]::FromSeconds(115)
    $http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$service.token)
    $http.DefaultRequestHeaders.Add('x-agent2ssh-workflow-instance',[string]$service.health.instance_id)
    $resources.Add($http)
    $http
}
function Stream($http, [string]$prefix) {
    $response = $http.GetAsync("$prefix/events/stream", [Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    $resources.Add($response)
    Check ($response.IsSuccessStatusCode -and $response.Content.Headers.ContentType.MediaType -ceq 'text/event-stream') 'Broker did not open a live SSE response.'
    $reader = [IO.StreamReader]::new($response.Content.ReadAsStream())
    $resources.Add($reader)
    $reader
}
function Read-Frame($reader, [string]$type) {
    $deadline = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(12))
    try {
        while ($null -ne ($line = $reader.ReadLineAsync($deadline.Token).GetAwaiter().GetResult())) {
            if ($line.StartsWith('data: ')) {
                $event = $line.Substring(6) | ConvertFrom-Json
                if ($event.event_type -ceq $type) { return $event }
            }
        }
    } finally { $deadline.Dispose() }
    throw 'Expected live SSE event was missing.'
}
function Gate($service, [string]$marker) { $null = Api $service '/gate/resume' POST @{ reason = $marker } }
function Ask($service, [string]$kind) {
    $http = Client $service
    $command = "echo ${secretMarker}_${kind}_$run"
    $body = [Net.Http.StringContent]::new((@{ host = 'local:cmd'; command = $command; source = 'b18-fixture' } | ConvertTo-Json -Compress),
        [Text.Encoding]::UTF8,'application/json')
    $resources.Add($body)
    $task = $http.PostAsync('local-exec', $body)
    $row = Await { (Api $service '/approvals') | Where-Object { $_.command -ceq $command -and $_.status -ceq 'pending' } } 'Isolated daemon did not create the expected pending approval.'
    @{ id = $row.id; task = $task }
}
function Approval-State($service, [string]$id) { ((Api $service '/approvals') | Where-Object id -CEQ $id).status }
function Trace($service) { (Invoke-RestMethod "http://127.0.0.1:$($service.control)/stats" -NoProxy -TimeoutSec 3).requests }
function Decision-Posts { @( (Trace $peer) + (Trace $other) ) | Where-Object { $_.method -ceq 'POST' -and $_.path -match '^/approvals/' } }

$relayScript = Join-Path $temp 'notification-relay.py'
@'
import http.client
import importlib.util
import json
import sys
from pathlib import Path

fixture = Path(sys.argv[1]).resolve()
spec = importlib.util.spec_from_file_location("fixture_proxy", fixture)
proxy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proxy)

shared_id = sys.argv[2]

class NotificationRelay(proxy.Handler):
    def _tunnel_stream(self):
        host, port = proxy.STATE.upstream
        upstream = http.client.HTTPConnection(host, port, timeout=50)
        try:
            headers = {key: value for key, value in self.headers.items() if key.lower() != "host"}
            upstream.request("GET", self.path, headers=headers)
            reply = upstream.getresponse()
            self.send_response(reply.status)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            self.close_connection = True
            frame = []
            while line := reply.readline():
                frame.append(line)
                if line.strip():
                    continue
                repeats = 1
                for index, part in enumerate(frame):
                    if not part.startswith(b"data: "):
                        continue
                    event = json.loads(part[6:])
                    kind = event.get("event_type")
                    if kind == "gate_changed":
                        # Fixture-only overlap across peers. The event and payload
                        # still came from that peer's real gate and event bus.
                        event["id"] = shared_id
                        frame[index] = b"data: " + json.dumps(event).encode() + b"\n"
                    if kind in ("gate_changed", "approval_requested"):
                        repeats = 2
                payload = b"".join(frame)
                chunk = f"{len(payload):x}\r\n".encode() + payload + b"\r\n"
                for _ in range(repeats):
                    self.connection.sendall(chunk)
                frame.clear()
        finally:
            upstream.close()

proxy.Handler = NotificationRelay
sys.argv = [sys.argv[0], *sys.argv[3:]]
proxy.main()
'@ | Set-Content -LiteralPath $relayScript -Encoding utf8NoBOM

function Property($property, $value) { [Windows.Automation.PropertyCondition]::new($property, $value) }
function Find($window, [string]$id) {
    if ($window) {
        $window.FindFirst([Windows.Automation.TreeScope]::Descendants,
            (Property ([Windows.Automation.AutomationElement]::AutomationIdProperty) $id))
    }
}
function Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,
        (Property ([Windows.Automation.AutomationElement]::ProcessIdProperty) $app.Id))
}
function Invoke-Control($window, [string]$id) {
    $control = Await { $item = Find $window $id; if ($item -and $item.Current.IsEnabled) { $item } } 'Expected WinUI action is unavailable.'
    $control.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Read-Control($window, [string]$id) {
    $control = Find $window $id
    if ($control) { $control.Current.Name }
}
function Invoke-Named([string]$name) {
    $control = Await {
        foreach ($window in Windows) {
            foreach ($item in $window.FindAll([Windows.Automation.TreeScope]::Descendants,
                (Property ([Windows.Automation.AutomationElement]::NameProperty) $name))) {
                if ($item.Current.IsEnabled -and !$item.Current.IsOffscreen -and
                    $item.GetCurrentPropertyValue([Windows.Automation.AutomationElement]::IsInvokePatternAvailableProperty)) { return $item }
            }
        }
    } 'The expected in-app confirmation control did not appear.'
    $control.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Select-Service([string]$alias) {
    $box = Await { $item = Find $activity RegisteredActivityService; if ($item -and $item.Current.IsEnabled) { $item } } 'Service picker unavailable.'
    $expand = $box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    $item = Await {
        foreach ($window in @($box) + @(Windows)) {
            foreach ($row in $window.FindAll([Windows.Automation.TreeScope]::Descendants,
                (Property ([Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty) $true))) {
                if ($row.Current.Name -ceq $alias) { return $row }
            }
        }
    } 'Expected service entry was unavailable.'
    Select-RegisteredRow $box $item $expand $alias
    $null = Await { (Read-Control $activity RegisteredActivityEventStatus) -like '*事件流在线*' } 'Selected registered SSE did not come online.'
}
function Notice-Rows([string]$alias, [string]$label) {
    $list = Find $center RegisteredNotificationsList
    if ($list) {
        $list.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.AutomationId -like 'RegisteredNotificationItem-*' -and $_.Current.Name -like "*$alias*$label*" }
    }
}
function Select-Notice([string]$id) {
    $item = Await { Find $center $id } 'Notification row disappeared.'
    $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
}
function Click-Notice([string]$id, [string]$expected) {
    Select-Notice $id
    Invoke-Control $center RegisteredNotificationsLocate
    $null = Await { (Read-Control $center RegisteredNotificationsStatus) -like "*$expected*" } 'Notification did not report the expected locator result.'
}
function Open-Activity($main) {
    Invoke-Control $main TopMenuTools
    $entry = Await {
        if ($item = Windows | ForEach-Object { Find $_ MenuRegisteredActivity } | Select-Object -First 1) { $item }
        else { Windows | ForEach-Object { Find $_ MenuRegisteredActions } | Select-Object -First 1 }
    } 'Registered service menu unavailable.'
    if ($entry.Current.AutomationId -eq 'MenuRegisteredActions') { Expand-RegisteredActions $entry }
    $menu = Await { Windows | ForEach-Object { Find $_ MenuRegisteredActivity } | Select-Object -First 1 } 'Registered activity menu is unavailable.'
    $menu.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    $script:activity = Await { Windows | Where-Object { Find $_ RegisteredActivityService } | Select-Object -First 1 } 'Registered activity window did not appear.'
    $null = Await { (Read-Control $activity RegisteredActivityStatus) -like '*请选择登记服务*' } 'Activity restored a service without a selection.'
}

try {
    $broker = Service broker
    $peer = Service peer -relay
    $other = Service other -relay
    $revision = Register
    $a = Broker-Path $peerName $peer $revision
    $b = Broker-Path $otherName $other $revision
    Check ((Api $broker "$a/access").non_file -and (Api $broker "$b/access").non_file) 'Both registrations must allow event observation.'

    if ($FixtureOnly) {
        $http = Client $broker
        $streamA = Stream $http $a
        $streamB = Stream $http $b
        $null = Read-Frame $streamA stream_connected
        $null = Read-Frame $streamB stream_connected
        Gate $broker "local-$run"
        Gate $peer "peer-$run"
        Gate $other "other-$run"
        $first = Read-Frame $streamA gate_changed
        $repeat = Read-Frame $streamA gate_changed
        $second = Read-Frame $streamB gate_changed
        Check ($first.id -ceq $sharedEvent -and $repeat.id -ceq $sharedEvent -and $second.id -ceq $sharedEvent -and
            $first.data.reason -ceq "peer-$run" -and $second.data.reason -ceq "other-$run") 'SSE origins were crossed or duplicate injection failed.'
        Pass 'Two live peer SSE streams preserved origin across replay and fixture-injected equal event IDs.'

        $request = Ask $peer EXPIRES
        $arrival = Read-Frame $streamA approval_requested
        $repeatedArrival = Read-Frame $streamA approval_requested
        Check ($arrival.id -cne $request.id -and $arrival.data.id -ceq $request.id -and $repeatedArrival.id -ceq $arrival.id) 'SSE approval event ID and request ID were confused.'
        Check (@((Api $broker "$a/approvals") | Where-Object id -CEQ $request.id).Count -eq 1 -and
            @((Api $broker "$b/approvals") | Where-Object id -CEQ $request.id).Count -eq 0) 'Approval leaked to another registration.'
        $null = Await { (Approval-State $peer $request.id) -ceq 'timed_out' } 'Approval did not expire in the original daemon.' 18
        Pass 'Live approval arrival, duplicate request event, exact peer approval read and natural expiry verified.'
    } else {
        $layout = [IO.Directory]::CreateDirectory((Join-Path $broker.config 'layout')).FullName
        if ($SystemDelivery) { 'enabled' | Set-Content -LiteralPath (Join-Path $layout 'approval-notifications.txt') -Encoding utf8NoBOM }
        $app = Spawn $appPath @() $broker
        $main = Await { Windows | Where-Object { Find $_ TopMenuTools } | Select-Object -First 1 } 'WinUI main window did not appear.'
        $null = Await {
            (Get-Content -LiteralPath (Join-Path $broker.config 'app.log') -Tail 100 -ErrorAction SilentlyContinue) -match 'event stream client connected'
        } 'WinUI did not connect to the isolated broker.'
        Open-Activity $main
        Select-Service $peerName
        Invoke-Control $activity RegisteredActivityNotifications
        $center = Await { Windows | Where-Object { Find $_ RegisteredNotificationsList } | Select-Object -First 1 } 'WinUI notification center did not appear.'
        Gate $broker "local-$run"
        Gate $other "inactive-$run"
        Gate $peer "peer-$run"
        $first = Await { Notice-Rows $peerName '需要关注' } 'Active peer event did not reach the notification center.'
        Check (@($first).Count -eq 1 -and @(Notice-Rows $otherName '需要关注').Count -eq 0) 'Replay, inactive service or local traffic leaked into the notification center.'
        Click-Notice $first.Current.AutomationId '已定位通知对应的实时事件'
        $eventList = Find $activity RegisteredActivityEvents
        $selected = $eventList.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        Check ($selected.Count -eq 1 -and $selected[0].Current.Name -like "*peer-$run*") 'Activity location selected the wrong real SSE row.'
        Pass 'WinUI recorded one notification for duplicate live activity frames and located the exact activity row.'

        $pending = Ask $peer CURRENT
        $notice = Await { Notice-Rows $peerName '新的审批请求' } 'Current pending request did not reach the notification center.'
        Check (@($notice).Count -eq 1 -and $notice.Current.Name -notlike "*$secretMarker*") 'Approval notice is duplicated or contains private details.'
        $approvalId = $notice.Current.AutomationId
        Click-Notice $approvalId '已定位待审批请求'
        $deliveryText = Read-Control $center RegisteredNotificationsDelivery
        if ($SystemDelivery) { Check (![string]::IsNullOrWhiteSpace($deliveryText)) 'Missing Windows notification status.' }
        $nativeDelivery = if ($deliveryText -like '*Windows 已接收*') { 'Windows App SDK accepted the notification; visual delivery and native invocation unverified' }
            elseif ($SystemDelivery) { 'native delivery unavailable under existing Windows settings or session' } else { 'isolated app preference disabled' }
        Check ((Approval-State $peer $pending.id) -ceq 'pending' -and @(Decision-Posts).Count -eq 0) 'Locating approval caused a decision.'
        Pass 'WinUI located the matching pending approval through read-only peer requests.'

        $toDecide = Ask $peer CONFIRM
        $confirmationNotice = Await { Notice-Rows $peerName '新的审批请求' | Where-Object { $_.Current.AutomationId -cne $approvalId } } 'Reviewable approval was not observed.'
        $confirmationId = $confirmationNotice.Current.AutomationId
        Click-Notice $confirmationId '已定位待审批请求'
        Invoke-Control $center RegisteredNotificationsReview
        Invoke-Named '继续拒绝'
        Check ((Approval-State $peer $toDecide.id) -ceq 'pending' -and @(Decision-Posts).Count -eq 0) 'The review dialog sent a decision before confirmation.'
        Invoke-Named '取消'
        Check ((Approval-State $peer $toDecide.id) -ceq 'pending' -and @(Decision-Posts).Count -eq 0) 'Canceling confirmation sent a decision.'
        Invoke-Control $center RegisteredNotificationsReview
        Invoke-Named '继续拒绝'
        Invoke-Named '确认拒绝'
        $null = Await { (Approval-State $peer $toDecide.id) -ceq 'rejected' } 'Explicitly confirmed rejection did not reach its peer.'
        # A peer state change may precede the proxy recording the completed HTTP response.
        $null = Await { @(Decision-Posts).Count -ge 1 } 'Missing approval request in the completed relay trace.' 5
        $called = @(Decision-Posts)
        Check ($called.Count -eq 1 -and $called[0].path -ceq "/approvals/$($toDecide.id)/reject") 'Expected exactly one explicit decision on the bound approval.'
        $explicitDecisions = 1
        Click-Notice $confirmationId '审批已有决定'
        Pass 'WinUI review and canceled confirmation issued no write. Only explicit confirmation sent one exact rejection.'

        $expired = Ask $peer EXPIRES
        $expiryNotice = Await { Notice-Rows $peerName '新的审批请求' | Where-Object { $_.Current.AutomationId -notin $approvalId,$confirmationId } } 'Expiring approval was not observed.'
        $null = Await { (Approval-State $peer $expired.id) -ceq 'timed_out' } 'Expiring approval did not time out.' 18
        Click-Notice $expiryNotice.Current.AutomationId '审批已过期'
        Select-Service $otherName
        Gate $other "other-$run"
        $otherNotice = Await { Notice-Rows $otherName '需要关注' } 'Same event ID on the second service was suppressed.'
        Click-Notice $otherNotice.Current.AutomationId '已定位通知对应的实时事件'
        Click-Notice $approvalId '登记服务、选择或实例已变化'
        Check ((Approval-State $peer $pending.id) -ceq 'pending' -and @(Decision-Posts).Count -eq $explicitDecisions) 'Stale or expired notification sent an approval decision.'
        Check ((Read-Control $activity RegisteredActivityStatus) -like "*$otherName*") 'An old notification switched the active registration.'
        $inApp = 'verified'
        $activation = 'same locator invoked through UI Automation; native toast activation unverified'
        Pass 'WinUI refused expired and switched approvals, kept the active service, and isolated equal event IDs.'
    }

    $changed = Register -limited
    Check ($changed -cne $revision -and [int](Api $broker "$b/approvals" -raw).StatusCode -eq 409) 'Old registration revision still resolves notifications.'
    $limitedPath = Broker-Path $otherName $other $changed
    Check (!(Api $broker "$limitedPath/access").non_file -and [int](Api $broker "$limitedPath/events/stream" -raw).StatusCode -eq 403) 'Restricted registration could still subscribe to private events.'
    Check (@(Decision-Posts).Count -eq $explicitDecisions) 'Fixture observed an unexpected approval decision POST.'
    Pass 'Changed registration and reduced permissions were refused, with zero implicit approval decision POSTs.'
} catch {
    $failure = $_
    Write-Host $_.ScriptStackTrace
    throw
} finally {
    @{ passed = $null -eq $failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks;
       system_delivery = $nativeDelivery; app_notifications = $inApp; activation = $activation
       delivery_status = $deliveryText;
       lock_screen = 'not changed by fixture'; explicit_decision_posts = $explicitDecisions;
       implicit_decision_posts = if (!$failure) { @(Decision-Posts).Count - $explicitDecisions } else { $null } } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $evidence 'summary.json') -Encoding utf8NoBOM
    foreach ($resource in $resources) { $resource.Dispose() }
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    foreach ($service in $services) {
        if ($service.started) { try { Fixture-Cli $service @('daemon','stop') -lifecycle } catch { Write-Warning 'An isolated daemon did not stop through the fixture CLI.' } }
    }
    foreach ($process in $processes) {
        if (!$process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
        $process.Dispose()
    }
    $resolved = (Resolve-Path -LiteralPath $temp).Path
    if ((Split-Path -Leaf $resolved) -like 'a2s-b18-notifications-*' -and
        (Split-Path -Parent $resolved).TrimEnd('\') -ieq [IO.Path]::GetTempPath().TrimEnd('\')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    Write-Host "Evidence at $evidence"
}
