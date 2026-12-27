#requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [string]$Docker = 'docker.exe',
    [string]$Image = 'agent2ssh-windows-sshd:local',
    [switch]$FixtureOnly
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Run with pwsh -STA.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = (Resolve-Path -LiteralPath (Join-Path $packageRoot 'Agent2SSHNative.exe')).Path
$cli = (Resolve-Path -LiteralPath (Join-Path $packageRoot 'tools/agent2ssh.exe')).Path
$dockerPath = (Get-Command $Docker -CommandType Application | Select-Object -First 1).Source
$pythonPath = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [guid]::NewGuid().ToString('N').Substring(0, 12)
$container = "a2s-b10-approval-$run"
$label = 'io.agent2ssh.b10-approval'
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) $container }
$out = [IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $out) { throw "Use a new evidence directory: $out" }
$null = [IO.Directory]::CreateDirectory($out)
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b10-approval-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$wire = Join-Path $out 'approval-wire.jsonl'
$receipt = [Collections.Generic.List[object]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$hostA = 'b10-approval-a'
$hostB = 'b10-approval-b'
$app = $admin = $proxied = $token = $failure = $null
$dockerStarted = $daemonStarted = $relayStarted = $false

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 25) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { $value = & $condition; if ($value) { return $value } }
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
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($port))
    $port
}
function Spawn([string]$file, [string[]]$arguments, [string]$endpoint = '', [switch]$redirect) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -ne $appPath
    $start.WorkingDirectory = if ($file -in $appPath, $cli) { Split-Path -Parent $file } else { $temp }
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $redirect.IsPresent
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
    Check ($process.WaitForExit(20000) -and $process.ExitCode -eq 0) "Isolated daemon $action failed."
}
function Api([string]$path) {
    $request = @{ Uri = "http://$address$path"; NoProxy = $true; TimeoutSec = 5 }
    if ($token) { $request.Headers = @{ Authorization = "Bearer $token" } }
    Invoke-RestMethod @request
}
function New-ApiClient([string]$endpoint) {
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $http = [Net.Http.HttpClient]::new($handler)
    $http.BaseAddress = "http://$endpoint/"
    $http.Timeout = [TimeSpan]::FromSeconds(85)
    $http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token)
    $http
}
function Begin-Exec([string]$target, [string]$command) {
    $body = @{ host = $target; command = $command; timeout_secs = 10; change_id = "B10-$run" } | ConvertTo-Json -Compress
    $admin.PostAsync('exec', [Net.Http.StringContent]::new($body, [Text.Encoding]::UTF8, 'application/json'))
}
function Result($task, [bool]$success) {
    $response = $task.WaitAsync([TimeSpan]::FromSeconds(22)).GetAwaiter().GetResult()
    try {
        $body = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
        Check ($response.IsSuccessStatusCode -eq $success -and (!$success -or $body.exit_code -eq 0)) "Unexpected execution receipt $($response.StatusCode): $($body | ConvertTo-Json -Compress)"
        $body
    } finally { $response.Dispose() }
}
function Approval([string]$id) { (Api '/approvals') | Where-Object id -CEQ $id | Select-Object -First 1 }
function Pending([string]$command) {
    Await { (Api '/approvals') | Where-Object { $_.command -ceq $command -and $_.status -ceq 'pending' } | Select-Object -First 1 } "No pending approval for $command"
}
function Send-Decision([string]$id, [string]$action, [string]$replacement = '', [string]$expected = $instance, $http = $proxied) {
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, "approvals/$id/$action")
    if ($expected) { $request.Headers.Add('x-agent2ssh-approval-instance', $expected) }
    $request.Content = if ($replacement) {
        [Net.Http.StringContent]::new((@{ command = $replacement } | ConvertTo-Json -Compress), [Text.Encoding]::UTF8, 'application/json')
    } else { [Net.Http.ByteArrayContent]::new([byte[]]::new(0)) }
    try {
        $response = $http.SendAsync($request).GetAwaiter().GetResult()
        try { [int]$response.StatusCode } finally { $response.Dispose() }
    } finally { $request.Dispose() }
}
function Relay-Control($body) {
    Invoke-RestMethod -NoProxy -TimeoutSec 5 -Method Post -ContentType 'application/json' -Body (
        ConvertTo-Json -InputObject $body -Depth 8 -Compress) "http://127.0.0.1:$controlPort"
}
function Trace {
    (Invoke-RestMethod -NoProxy -TimeoutSec 5 "http://127.0.0.1:$controlPort/stats").requests |
        Where-Object { $_.method -eq 'POST' -and $_.path -match '^/(approvals/[^/]+/(approve|reject)|approval/[^/]+/respond|exec(?:[-/]|$)|local-exec|tasks(?:/|$))' }
}
function Writes([string]$id) { @(Trace | Where-Object { $_.path -like "/approvals/$id/*" }) }
function Prove-Write([string]$id, [string]$action, [string]$command, [int]$status) {
    $row = Await {
        if (Test-Path -LiteralPath $wire) {
            Get-Content -LiteralPath $wire | ConvertFrom-Json | Where-Object path -CEQ "/approvals/$id/$action" | Select-Object -Last 1
        }
    } "No wire record for $id/$action"
    $null = Await { @(Writes $id).Count -ge 1 } "No relay counter for $id/$action"
    Check (@(Writes $id).Count -eq 1 -and $row.status -eq $status -and [string]$row.command -ceq $command) "Unexpected body, status, or request count for $id/$action."
    if ($command) { Check ($row.instance -ceq $instance) 'Rewrite POST omitted the frozen approval-instance UUID.' }
    $row
}
function Stage([string]$name, $data) {
    Write-Host "PASS $name"
    $receipt.Add([ordered]@{ name = $name; evidence = $data })
}
function File-Exists([string]$path) { & $dockerPath exec $container test -f $path; $LASTEXITCODE -eq 0 }
function Proof-Line([string]$path, [string]$expected) {
    $lines = @(& $dockerPath exec $container cat $path)
    Check ($LASTEXITCODE -eq 0 -and $lines.Count -eq 1 -and $lines[0] -ceq $expected) "Remote bytes differ at $path."
    $lines[0]
}
function Probe([string]$case) {
    $path = "/tmp/a2s-$run-$case"
    [pscustomobject]@{ Path = $path; Original = "printf '%s\n' B10_ASK_$case >> $path"
        Rewrite = "printf '%s\n' B10_REWRITTEN_$case >> $path"; Proof = "B10_REWRITTEN_$case" }
}
function Find($scope, [string]$value, [string]$property = 'Id') {
    $key = if ($property -eq 'Name') { [Windows.Automation.AutomationElement]::NameProperty }
        else { [Windows.Automation.AutomationElement]::AutomationIdProperty }
    $scope.FindFirst([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.PropertyCondition]::new($key, $value))
}
function App-Window([string]$controlId) {
    $filter = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)
    foreach ($window in [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, $filter)) {
        if (Find $window $controlId) { return $window }
    }
}
function Control($scope, [string]$id) { Await { Find $scope $id } "UI control $id did not appear." }
function Click($scope, [string]$id, [string]$property = 'Id') {
    $element = Await { $candidate = Find $scope $id $property; if ($candidate -and $candidate.Current.IsEnabled) { $candidate } } "UI control $id did not enable."
    $element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Dialog-Visible([string]$marker) {
    $element = Find $main $marker
    $element -and !$element.Current.IsOffscreen
}
function Dialog-Button([string]$marker, [string]$id, [string]$label) {
    if (!(Dialog-Visible $marker)) { return }
    $exactId = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    $exactName = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $label)
    $match = [Windows.Automation.AndCondition]::new($exactId, $exactName)
    $element = $main.FindFirst([Windows.Automation.TreeScope]::Descendants, $match)
    if ($element -and !$element.Current.IsOffscreen) { $element }
}
function Click-Dialog([string]$marker, [string]$id, [string]$label) {
    $button = Await {
        $candidate = Dialog-Button $marker $id $label
        if ($candidate -and $candidate.Current.IsEnabled) { $candidate }
    } "Dialog $marker button $id ($label) did not enable."
    $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Close-Prefill {
    Click-Dialog ManagementDialogBody CloseButton '取消'
    $null = Await { !(Dialog-Visible ManagementDialogBody) } 'Cancelled prefill dialog stayed open.'
}
function Rewrite-Primary {
    Await { Dialog-Button ApprovalRewriteCommand PrimaryButton '批准改写命令' } 'Rewrite dialog did not expose its primary button.'
}
function Value($scope, [string]$id) {
    (Control $scope $id).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value
}
function Set-Value($scope, [string]$id, [string]$value) {
    (Control $scope $id).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}
function Text($scope, [string]$id) { [string]((Find $scope $id)?.Current.Name) }
function Editor($row) {
    Click $main "RewriteApproval-$($row.id)"
    $null = Rewrite-Primary
    Check ((Text $main ApprovalRewriteOriginal) -ceq $row.command) 'Editor original text mismatch.'
}
function Set-Rewrite([string]$value) { Set-Value $main ApprovalRewriteCommand $value }
function Submit-Rewrite { Click-Dialog ApprovalRewriteCommand PrimaryButton '批准改写命令' }
function Close-Editor([string]$button = '取消') {
    Click-Dialog ApprovalRewriteCommand CloseButton $button
    $null = Await { !(Dialog-Visible ApprovalRewriteCommand) } 'Rewrite editor did not close.'
}

$address = "127.0.0.1:$(Port)"
$relayPort = Port
$controlPort = Port
$sshPort = Port
$relayAddress = "127.0.0.1:$relayPort"
$keyPath = Join-Path $temp 'client'
$traceScript = Join-Path $temp 'approval_trace.py'
@'
import importlib.util
import json
from pathlib import Path
import sys
import threading

spec = importlib.util.spec_from_file_location("fixture_proxy", sys.argv[1])
proxy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proxy)
wire = Path(sys.argv[2])
lock = threading.Lock()


class ApprovalTrace(proxy.Handler):
    def _upstream_call(self, method, body):
        status, reason, headers, payload = super()._upstream_call(method, body)
        path = self.path.split("?", 1)[0]
        if method == "POST" and path.startswith("/approvals/"):
            command = json.loads(body).get("command") if body else None
            with lock, wire.open("a", encoding="utf-8") as output:
                output.write(json.dumps(dict(path=path, command=command, status=status,
                    instance=self.headers.get("x-agent2ssh-approval-instance"))) + "\n")
            with proxy.STATE.lock:
                rule = proxy.STATE.rules.get(path) or {}
                if rule.get("mode") == "drop" and status == 200:
                    proxy.STATE.rules["/approvals"] = proxy.State._normalize(dict(
                        method="GET", exact=True, mode="respond", status=503,
                        body='{"error":"isolated approval receipt read fault"}'))
        return status, reason, headers, payload


proxy.Handler = ApprovalTrace
sys.argv = [sys.argv[0], *sys.argv[3:]]
proxy.main()
'@ | Set-Content -LiteralPath $traceScript -Encoding utf8

try {
    & $dockerPath image inspect $Image *> $null
    Check ($LASTEXITCODE -eq 0) "Required local OpenSSH image $Image is absent."
    $sshd = Spawn $dockerPath @('run', '--pull=never', '--rm', '-i', '--name', $container,
        '--label', "$label=$run", '--publish', "127.0.0.1:$($sshPort):$sshPort", '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        $Image, "$sshPort", '/tmp/fixture-client') -redirect
    $dockerStarted = $true
    $hello = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    Check ($hello -match '^READY (.+)$') "Isolated OpenSSH did not become ready ($hello)."
    & $dockerPath cp "$($container):/tmp/fixture-client" $keyPath
    Check ($LASTEXITCODE -eq 0) 'Could not copy the isolated SSH client key.'
    $hosts = @($hostA, $hostB) | ForEach-Object {
        @{ name = $_; host = '127.0.0.1'; port = $sshPort; user = $hello.Substring(6); key_path = $keyPath }
    }
    @{ schema_version = 1; hosts = $hosts } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
    @'
[[policies]]
name = "B10 expiring fixture"
hosts = ["b10-approval-a", "b10-approval-b"]
command_pattern = "*B10_ASK_expires*"
requires_approval = true
ttl_secs = 12

[[policies]]
name = "B10 approval fixture"
hosts = ["b10-approval-a", "b10-approval-b"]
command_pattern = "*B10_ASK_*"
requires_approval = true
ttl_secs = 75
'@ | Set-Content -LiteralPath (Join-Path $config 'approval_policies.toml')
    @'
[blocked]
patterns = ["echo B10_SERVICE_REFUSAL*"]
'@ | Set-Content -LiteralPath (Join-Path $config 'risk_rules.toml')
    @'
default_source_max_sessions = 12
default_source_per_minute = 100
default_host_per_minute = 100
default_tag_per_minute = 100
'@ | Set-Content -LiteralPath (Join-Path $config 'execution_limits.toml')

    $daemonStarted = $true
    Daemon start
    $token = (Get-Content -LiteralPath (Join-Path $config 'daemon.token') -Raw).Trim()
    $health = Await { Api '/health' } 'Isolated daemon health did not appear.'
    $instance = [string]$health.instance_id
    Check ($health.ok -and $instance -and $health.capabilities -contains 'approval.notification_instance') 'Daemon lacks instance-bound approval capability.'
    $admin = New-ApiClient $address
    $proxied = New-ApiClient $relayAddress
    $null = Spawn $pythonPath @('-B', '-u', $traceScript, (Join-Path $PSScriptRoot 'fixture-proxy.py'), $wire,
        '--listen', "$relayPort", '--upstream', $address, '--control', "$controlPort") -redirect
    $null = Await { Invoke-RestMethod -NoProxy -TimeoutSec 2 "http://$relayAddress/health" } 'Approval relay did not start.'
    $relayStarted = $true

    if (!$FixtureOnly) {
        $app = Spawn $appPath @() $relayAddress
        $main = Await { App-Window ApprovalsTab } 'The WinUI approval rail did not start.'
        Click $main ApprovalsTab
    }

    $good = Probe 'good'
    $job = Begin-Exec $hostA $good.Original
    $goodRow = Pending $good.Original
    Check ($goodRow.context.rewritable -eq $true -and $goodRow.host -ceq $hostA) 'Requested command is not marked rewritable.'
    Check ((Send-Decision $goodRow.id approve $good.Rewrite ([guid]::NewGuid().ToString('D')) $admin) -eq 409 -and
        (Approval $goodRow.id).status -eq 'pending' -and !(File-Exists $good.Path)) 'Wrong daemon instance did not fail closed.'
    Stage 'wrong-instance-no-write' @{ approval = $goodRow.id; status = 409 }

    if (!$FixtureOnly) {
        $before = @(Trace).Count
        Click $main "PrefillApproval-$($goodRow.id)"
        $exec = Await { App-Window ExecutionCommand } 'Approval prefill did not open execution.'
        Check ((Value $exec ExecutionCommand) -ceq $good.Original) 'Wrong original command in prefill.'
        (Control $exec ExecInputOptions).GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
        Set-Value $exec ExecutionCommand 'draft before prefill'
        Set-Value $exec ExecStdinManual 'stdin before prefill'
        $other = Probe 'other'
        $otherJob = Begin-Exec $hostB $other.Original
        $otherRow = Pending $other.Original
        $prefillId = "PrefillApproval-$($otherRow.id)"
        Click $main $prefillId
        $null = Await { Dialog-Button ManagementDialogBody PrimaryButton '替换草稿' } 'Prefill replacement confirmation did not appear.'
        Check (!((Find $main $prefillId)?.Current.IsEnabled) -and
            !((Find $main "Approve-$($otherRow.id)")?.Current.IsEnabled)) 'Approval actions remained available during prefill confirmation.'
        Close-Prefill
        Check ((Value $exec ExecutionCommand) -ceq 'draft before prefill' -and
            (Value $exec ExecStdinManual) -ceq 'stdin before prefill') 'Cancelling replaced the draft or stdin.'
        $null = Await { $candidate = Find $main $prefillId; $candidate -and $candidate.Current.IsEnabled } 'Prefill did not become ready again after cancellation.'
        Click $main $prefillId
        Click-Dialog ManagementDialogBody PrimaryButton '替换草稿'
        $null = Await { (Value $exec ExecutionCommand) -ceq $other.Original } 'Confirmed prefill did not replace the draft.'
        $null = Await { !(Dialog-Visible ManagementDialogBody) } 'Confirmed prefill dialog stayed open.'
        $selected = (Control $exec SingleTarget).GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        Check ($selected[0].Current.Name -ceq $hostB -and (Value $exec ExecStdinManual) -ceq '' -and
            @(Trace).Count -eq $before -and (Approval $goodRow.id).status -eq 'pending' -and
            (Approval $otherRow.id).status -eq 'pending' -and !(File-Exists $good.Path) -and !(File-Exists $other.Path)) 'Prefill dispatched a write, targeted the wrong host, or carried stdin across targets.'
        Stage 'prefill-zero-dispatch-and-draft-protection' @{ writes = @(Trace).Count - $before; target = $selected[0].Current.Name }
        Check ((Send-Decision $otherRow.id reject '' $instance $admin) -eq 200) 'Cleanup rejection failed.'
        $null = Result $otherJob $false

        $stale = Probe 'stale'
        $staleJob = Begin-Exec $hostA $stale.Original
        $staleRow = Pending $stale.Original
        Set-Value $exec ExecStdinManual 'retain stdin after stale approval'
        Click $main "PrefillApproval-$($staleRow.id)"
        $null = Await { Dialog-Button ManagementDialogBody PrimaryButton '替换草稿' } 'Stale-approval prefill confirmation did not appear.'
        Check ((Send-Decision $staleRow.id reject '' $instance $admin) -eq 200) 'External rejection of stale fixture approval failed.'
        $null = Result $staleJob $false
        Click-Dialog ManagementDialogBody PrimaryButton '替换草稿'
        $null = Await { (Text $main ManagementDialogMessage) -like '*审批*变化*' } 'Stale prefill did not surface the changed approval.'
        Close-Prefill
        Check ((Value $exec ExecutionCommand) -ceq $other.Original -and
            (Value $exec ExecStdinManual) -ceq 'retain stdin after stale approval' -and @(Trace).Count -eq $before -and
            !(File-Exists $stale.Path)) 'A decided approval replaced the draft or dispatched a write.'
        Stage 'stale-approval-preserves-execution-draft' @{ approval = $staleRow.id; writes = @(Trace).Count - $before }

        Editor $goodRow
        $primary = Rewrite-Primary
        Check ($primary -and !$primary.Current.IsEnabled) 'Identical original was submittable.'
        Set-Rewrite ' '
        Check (!(Rewrite-Primary).Current.IsEnabled) 'Blank rewrite was submittable.'
        Set-Rewrite $good.Rewrite
        $null = Await { (Text $main ApprovalRewriteDiff) -like '*B10_REWRITTEN_good*' } 'Diff missed replacement.'
        Close-Editor
        Check (@(Writes $goodRow.id).Count -eq 0 -and (Approval $goodRow.id).status -eq 'pending') 'Cancelled edit submitted a decision.'
        Stage 'cancelled-edit-zero-writes' @{ approval = $goodRow.id; writes = 0 }
        Editor $goodRow
        Set-Rewrite $good.Rewrite
        Submit-Rewrite
        $null = Await { !(Dialog-Visible ApprovalRewriteCommand) } 'Acknowledged rewrite did not close.'
    } else { Check ((Send-Decision $goodRow.id approve $good.Rewrite) -eq 200) 'Fixture rewrite approval failed.' }
    $result = Result $job $true
    $goodWrite = Prove-Write $goodRow.id approve $good.Rewrite 200
    Check ((Approval $goodRow.id).rewritten_command -ceq $good.Rewrite) 'Daemon did not retain the replacement command.'
    Stage 'rewrite-applied-exactly-once' @{ approval = $goodRow.id; wire = $goodWrite
        remote_line = (Proof-Line $good.Path $good.Proof); result = $result }

    $denied = Probe 'denied'
    $job = Begin-Exec $hostA $denied.Original
    $row = Pending $denied.Original
    $blocked = 'echo B10_SERVICE_REFUSAL'
    if (!$FixtureOnly) {
        Editor $row
        Set-Rewrite $blocked
        Submit-Rewrite
        $null = Await { (Text $main ApprovalRewriteStatus) -like '*blocked by risk policy*' } 'Daemon refusal was not displayed.'
        Check ((Value $main ApprovalRewriteCommand) -ceq $blocked -and !(Rewrite-Primary).Current.IsEnabled) 'Refused rewrite was lost or remained immediately submittable.'
        Close-Editor
    } else { Check ((Send-Decision $row.id approve $blocked) -eq 400) 'Daemon did not reject the isolated blocked rewrite.' }
    $deniedWrite = Prove-Write $row.id approve $blocked 400
    Check ((Approval $row.id).status -eq 'pending' -and !(File-Exists $denied.Path)) 'Rewrite refusal fell back to the original.'
    Stage 'daemon-refusal-preserves-request' @{ approval = $row.id; wire = $deniedWrite; pending = $true }
    if (!$FixtureOnly) { Click $main "Reject-$($row.id)" }
    else { Check ((Send-Decision $row.id reject '') -eq 200) 'Ordinary rejection failed.' }
    $null = Result $job $false
    Check (@(Writes $row.id | Where-Object { $_.path -like '*/reject' }).Count -eq 1 -and
        (Approval $row.id).status -eq 'rejected' -and !(File-Exists $denied.Path)) 'Ordinary rejection executed or missed the request.'
    Stage 'ordinary-reject' @{ approval = $row.id; rejected = $true }

    $expired = Probe 'expires'
    $job = Begin-Exec $hostA $expired.Original
    $row = Pending $expired.Original
    if (!$FixtureOnly) { Editor $row; Set-Rewrite $expired.Rewrite }
    $null = Await { (Approval $row.id).status -ceq 'timed_out' } 'Fixture approval never timed out.'
    if (!$FixtureOnly) {
        Check (!(Rewrite-Primary).Current.IsEnabled) 'Expired approval was still submittable.'
        Close-Editor
    }
    $null = Result $job $false
    Check (@(Writes $row.id).Count -eq 0 -and !(File-Exists $expired.Path)) 'Expired approval dispatched or executed.'
    Stage 'expiry-zero-writes' @{ approval = $row.id; writes = 0 }

    $lost = Probe 'lost'
    $job = Begin-Exec $hostA $lost.Original
    $row = Pending $lost.Original
    if (!$FixtureOnly) { Editor $row; Set-Rewrite $lost.Rewrite }
    $rule = @{}; $rule["/approvals/$($row.id)/approve"] = @{ mode = 'drop'; exact = $true; times = 1; method = 'POST' }
    $null = Relay-Control @{ op = 'set'; rules = $rule }
    if (!$FixtureOnly) {
        Submit-Rewrite
        $null = Await { (Text $main ApprovalRewriteStatus) -like '改写结果待确认*' } 'Lost reply did not display uncertainty.'
        Check (!(Rewrite-Primary).Current.IsEnabled) 'Unknown result could be resubmitted.'
    } else {
        $lostError = $null
        try { $null = Send-Decision $row.id approve $lost.Rewrite }
        catch { $lostError = $_.Exception.GetBaseException() }
        Check ($lostError -is [Net.Http.HttpRequestException] -or $lostError -is [IO.IOException] -or
            $lostError -is [Net.Sockets.SocketException]) 'Fixture did not drop the approval response.'
    }
    $result = Result $job $true
    $lostWrite = Prove-Write $row.id approve $lost.Rewrite 200
    $null = Relay-Control @{ op = 'clear' }
    if (!$FixtureOnly) {
        Click $main ApprovalRewriteRecheck
        $null = Await { (Text $main ApprovalRewriteStatus) -like '*核对到改写审批回执*' } 'Read-only receipt lookup did not reconcile.'
        Close-Editor '关闭'
    }
    Check (@(Writes $row.id).Count -eq 1 -and (Approval $row.id).rewritten_command -ceq $lost.Rewrite) 'Lost rewrite was replayed or receipt is absent.'
    Stage 'lost-reply-read-only-reconciliation' @{ approval = $row.id; wire = $lostWrite
        remote_line = (Proof-Line $lost.Path $lost.Proof); result = $result }

    $plain = Probe 'plain'
    $job = Begin-Exec $hostA $plain.Original
    $row = Pending $plain.Original
    if (!$FixtureOnly) { Click $main "Approve-$($row.id)" }
    else { Check ((Send-Decision $row.id approve '' '') -eq 200) 'Bodyless legacy approval failed.' }
    $result = Result $job $true
    $plainWrite = Prove-Write $row.id approve '' 200
    Check ($null -eq (Approval $row.id).rewritten_command) 'Ordinary approval acquired replacement text.'
    Stage 'ordinary-approval' @{ approval = $row.id; wire = $plainWrite; remote_line = (Proof-Line $plain.Path 'B10_ASK_plain'); result = $result }

    $audit = @((Api "/audit?host=$hostA&limit=100") | Where-Object change_id -CEQ "B10-$run")
    $rewritten = @($audit | Where-Object { $_.decision -ceq 'approved_rewritten' -and
        $_.original_command -ceq $good.Original -and $_.command -ceq $good.Rewrite -and $_.exit_code -eq 0 })
    Check ($rewritten.Count -eq 1) 'Audit did not distinguish the exact requested and executed commands.'
    if (!$FixtureOnly) {
        Click $main CloseReviewSidebar
        Click $main ActivityTab
        $auditName = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, '审计')
        $auditTab = Await {
            foreach ($candidate in $main.FindAll([Windows.Automation.TreeScope]::Descendants, $auditName)) {
                $selection = $null
                if ($candidate.Current.IsEnabled -and !$candidate.Current.IsOffscreen -and
                    $candidate.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) {
                    return $selection
                }
            }
        } 'Audit pivot header did not expose SelectionItemPattern.'
        $auditTab.Select()
        Set-Value $main AuditHost $hostA
        Set-Value $main AuditSearch 'B10_REWRITTEN_good'
        $null = Await {
            (Text $main "AuditOriginalCommand-$($rewritten[0].id)") -like "*$($good.Original)*" -and
            (Text $main "AuditExecutedCommand-$($rewritten[0].id)") -like "*$($good.Rewrite)*"
        } 'WinUI audit did not label requested and actual command text.'
    }
    $audit | ConvertTo-Json -Depth 14 | Set-Content -LiteralPath (Join-Path $out 'audit.json') -Encoding utf8
    @(Api '/approvals') | ConvertTo-Json -Depth 14 | Set-Content -LiteralPath (Join-Path $out 'approvals.json') -Encoding utf8
    Stage 'approval-audit-provenance' @{ audit_id = $rewritten[0].id; approval = $goodRow.id; original = $good.Original; executed = $good.Rewrite }
}
catch { $failure = $_ }
finally {
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    if ($relayStarted) {
        try { @(Trace) | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $out 'write-counts.json') -Encoding utf8 }
        catch { if (!$failure) { $failure = $_ } }
    }
    if ($daemonStarted) { try { Daemon stop } catch { if (!$failure) { $failure = $_ } } }
    if ($admin) { $admin.Dispose() }
    if ($proxied) { $proxied.Dispose() }
    foreach ($child in $children) {
        if (!$child.HasExited) { $child.Kill(); [void]$child.WaitForExit(5000) }
        $child.Dispose()
    }
    if ($dockerStarted) {
        $owner = & $dockerPath inspect --format ('{{index .Config.Labels "' + $label + '"}}') $container 2>$null
        if ($LASTEXITCODE -eq 0 -and $owner -ceq $run) {
            & $dockerPath rm -f $container *> $null
            if ($LASTEXITCODE -ne 0 -and !$failure) { $failure = 'Could not remove the isolated OpenSSH container.' }
        }
    }
    $fullTemp = [IO.Path]::GetFullPath($temp)
    $tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)
    if ((Split-Path -Parent $fullTemp) -eq $tempParent -and (Split-Path -Leaf $fullTemp) -like 'a2s-b10-approval-*') {
        Remove-Item -LiteralPath $fullTemp -Recurse -Force
    }
    @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; stages = $receipt.ToArray()
        failure = if ($failure) { "$failure" } else { $null } } | ConvertTo-Json -Depth 16 |
        Set-Content -LiteralPath (Join-Path $out 'summary.json') -Encoding utf8
}
if ($failure) { throw $failure }
Write-Host "Approval rewrite acceptance evidence: $out"
