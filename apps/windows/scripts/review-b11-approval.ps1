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
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
    Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class B11ApprovalInput {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr handle);
}
'@
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = (Resolve-Path -LiteralPath (Join-Path $packageRoot 'Agent2SSHNative.exe')).Path
$cli = (Resolve-Path -LiteralPath (Join-Path $packageRoot 'tools/agent2ssh.exe')).Path
$dockerPath = (Get-Command $Docker -CommandType Application | Select-Object -First 1).Source
$pythonPath = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [guid]::NewGuid().ToString('N').Substring(0, 12)
$container = "a2s-b11-approval-$run"
$label = 'io.agent2ssh.b11-approval'
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) $container }
$out = [IO.Path]::GetFullPath($OutputDirectory)
if (Test-Path -LiteralPath $out) { throw "Use a new evidence directory: $out" }
$null = [IO.Directory]::CreateDirectory($out)
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b11-approval-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$wire = Join-Path $out 'approval-wire.jsonl'
$receipt = [Collections.Generic.List[object]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$hostA = 'b11-approval-a'
$hostB = 'b11-approval-b'
$app = $admin = $clipboardSnapshot = $token = $failure = $null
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
    $body = @{ host = $target; command = $command; timeout_secs = 10; change_id = "B11-$run" } | ConvertTo-Json -Compress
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
function Send-Decision([string]$id, [string]$action, [string]$replacement = '', [string]$expected = $instance, $http = $admin) {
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
    Check ($row.instance -ceq $instance) 'Decision POST omitted the frozen approval-instance UUID.'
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
function Set-Rewrite([string]$value) {
    $null = Await { !(Control $main ApprovalRewriteCommand).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.IsReadOnly } 'Rewrite did not release the draft.'
    Set-Value $main ApprovalRewriteCommand $value
}
function Close-Editor([string]$button = '取消') {
    Click-Dialog ApprovalRewriteEditor CloseButton $button
    $null = Await { !(Dialog-Visible ApprovalRewriteEditor) } 'Rewrite editor did not close.'
}

function Api-Post([string]$path, $body, [string]$endpoint = $address) {
    $headers = @{ Authorization = "Bearer $token" }
    Invoke-RestMethod -Uri "http://$endpoint$path" -NoProxy -TimeoutSec 8 -Method Post -ContentType application/json -Headers $headers -Body ($body | ConvertTo-Json -Compress)
}
function Open-ClipboardSnapshot {
    $snapshot = [Windows.Forms.DataObject]::new()
    $data = [Windows.Forms.Clipboard]::GetDataObject()
    if ($data) {
        foreach ($format in $data.GetFormats($false)) {
            $value = $data.GetData($format, $false)
            if ($null -eq $value) { throw "Cannot preserve existing clipboard format: $format" }
            $snapshot.SetData($format, $false, $value)
        }
    }
    $snapshot
}
function Read-Clipboard { [Windows.Forms.Clipboard]::GetText([Windows.Forms.TextDataFormat]::UnicodeText) }
function Check-Clipboard([string]$expected) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ((Read-Clipboard) -ceq $expected) {
            # Let the desktop IME finish synchronizing this copy before the next
            # command samples the clipboard sequence number.
            Start-Sleep -Milliseconds 1400
            return
        }
        Start-Sleep -Milliseconds 16
    } while ($clock.Elapsed.TotalSeconds -lt 5)
    throw 'Clipboard did not contain the expected redacted command.'
}
function Focus-Main([string]$id) {
    [void][B11ApprovalInput]::SetForegroundWindow([IntPtr]$main.Current.NativeWindowHandle)
    $element = Control $main $id
    $element.SetFocus()
    $null = Await { $element.Current.HasKeyboardFocus } "$id did not receive keyboard focus."
}
function Keys([string]$keys) { [Windows.Forms.SendKeys]::SendWait($keys) }
function No-Change($rows, [string[]]$paths) {
    Check (@(Trace).Count -eq 0) 'A copy, prefill, canceled or staged choice dispatched a run or decision.'
    foreach ($row in $rows) {
        Check ((Approval $row.id).status -eq 'pending') "Copy or review changed approval $($row.id)."
    }
    foreach ($path in $paths) { Check (!(File-Exists $path)) "Unexpected remote side effect $path." }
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
name = "B11 expiring fixture"
hosts = ["b11-approval-a", "b11-approval-b"]
command_pattern = "*B11_ASK_expires*"
requires_approval = true
ttl_secs = 15

[[policies]]
name = "B11 approval fixture"
hosts = ["b11-approval-a", "b11-approval-b"]
command_pattern = "*B11_ASK_*"
requires_approval = true
ttl_secs = 120
'@ | Set-Content -LiteralPath (Join-Path $config 'approval_policies.toml')
    @'
default_source_max_sessions = 12
default_source_per_minute = 100
default_host_per_minute = 100
default_tag_per_minute = 100
'@ | Set-Content -LiteralPath (Join-Path $config 'execution_limits.toml')

    $redactRule = 'B11_(ORIGINAL|DRAFT)_SECRET'
    $replacement = '[REDACTED]'
    ConvertTo-Json -InputObject @(@{ pattern = $redactRule; replacement = $replacement }) |
        Set-Content -LiteralPath (Join-Path $config 'copy_redact_rules.json') -Encoding utf8
    $daemonStarted = $true
    Daemon start
    $token = (Get-Content -LiteralPath (Join-Path $config 'daemon.token') -Raw).Trim()
    $health = Await { Api '/health' } 'Isolated daemon health did not appear.'
    $instance = [string]$health.instance_id
    Check ($health.ok -and $instance -and $health.capabilities -contains 'approval.notification_instance' -and $health.capabilities -contains 'redact.clipboard') 'Daemon lacks instance-bound approval capability.'
    $admin = New-ApiClient $address
    $null = Spawn $pythonPath @('-B', '-u', $traceScript, (Join-Path $PSScriptRoot 'fixture-proxy.py'), $wire,
        '--listen', "$relayPort", '--upstream', $address, '--control', "$controlPort") -redirect
    $null = Await { Invoke-RestMethod -NoProxy -TimeoutSec 2 "http://$relayAddress/health" } 'Approval relay did not start.'
    $relayStarted = $true

    if (!$FixtureOnly) {
        $app = Spawn $appPath @() $relayAddress
        $main = Await { App-Window ApprovalsTab } 'The WinUI approval rail did not start.'
        Click $main ApprovalsTab
    }


    $originalMarker = 'B11_ASK_a_B11_ORIGINAL_SECRET'
    $pathA = "/tmp/a2s-$run-a"
    $pathB = "/tmp/a2s-$run-b"
    $originalA = "printf '%s\n' $originalMarker >> $pathA"
    $originalB = "printf '%s\n' B11_ASK_b_B11_ORIGINAL_SECRET >> $pathB"
    $draftA = "printf '%s\n' B11_DRAFT_SECRET >> $pathA"
    $redactedOriginal = $originalA.Replace('B11_ORIGINAL_SECRET', $replacement)
    $redactedDraft = $draftA.Replace('B11_DRAFT_SECRET', $replacement)
    $requestA = Begin-Exec $hostA $originalA
    $rowA = Pending $originalA
    $requestB = Begin-Exec $hostB $originalB
    $rowB = Pending $originalB
    Check ($rowA.context.rewritable -eq $true -and $rowB.context.rewritable -eq $true) 'Single SSH requests lack rewrite support.'

    if ($FixtureOnly) {
        $redacted = Api-Post '/redact/clipboard' @{ text = $draftA } $relayAddress
        Check ($redacted.redacted -ceq $redactedDraft) 'Custom rule did not redact the live daemon response.'
        Stage 'headless-redaction-fixture' @{ approval = $rowA.id; redacted = $redacted.redacted }
        $relayClient = New-ApiClient $relayAddress
        try {
            Check ((Send-Decision $rowA.id approve '' ([guid]::NewGuid().ToString('D')) $admin) -eq 409) 'Wrong instance was accepted.'
            No-Change @($rowA, $rowB) @($pathA, $pathB)
            $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Post, "approvals/$($rowA.id)/approve")
            $request.Headers.Add('x-agent2ssh-approval-instance', $instance)
            $request.Content = [Net.Http.StringContent]::new('{}', [Text.Encoding]::UTF8, 'application/json')
            try {
                $reply = $relayClient.Send($request)
                try { Check ($reply.IsSuccessStatusCode) 'Bound legacy JSON approval failed.' } finally { $reply.Dispose() }
            } finally { $request.Dispose() }
        } finally { $relayClient.Dispose() }
    }
    else {
        $clipboardSnapshot = Open-ClipboardSnapshot
        # Each fixture command already contains a unique run ID.
        Click $main "CopyApproval-$($rowA.id)"
        Check-Clipboard $redactedOriginal
        No-Change @($rowA, $rowB) @($pathA, $pathB)
        Stage 'card-copies-redacted-original' @{ approval = $rowA.id }

        $cardB = $originalB.Replace('B11_ORIGINAL_SECRET', $replacement)
        Click $main "CopyPrefillApproval-$($rowB.id)"
        Check-Clipboard $cardB
        $exec = Await { App-Window ExecutionCommand } 'Card did not open the execution workbench.'
        $null = Await { (Value $exec ExecutionCommand) -ceq $originalB } 'Workbench did not receive the original command.'
        (Control $exec ExecInputOptions).GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
        Set-Value $exec ExecutionCommand 'old workbench command'
        Set-Value $exec ExecStdinManual 'old target input'

        Editor $rowA
        Set-Rewrite ($draftA + 'X')
        Focus-Main ApprovalRewriteCommand
        # End alone stops on the first visual line of a wrapped command.
        Keys '^{END}'
        Keys '{BACKSPACE}'
        $null = Await { (Value $main ApprovalRewriteCommand) -ceq $draftA } 'Backspace did not edit the rewrite draft.'
        $null = Await { (Text $main ApprovalRewriteDiff) -like '*+ *B11_DRAFT_SECRET*' } 'Diff omitted the draft.'
        Click $main ApprovalRewriteCopy
        Check-Clipboard $redactedDraft
        Click $main ApprovalRewritePrefill
        $null = Control $main ApprovalRewritePrefillSummary
        Click $main ApprovalRewritePrefillCancel
        $null = Await { (Text $main ApprovalRewriteActionStatus) -like '已取消预填*' } 'Canceled prefill did not report the choice.'
        Check ((Value $exec ExecutionCommand) -ceq 'old workbench command' -and
            (Value $exec ExecStdinManual) -ceq 'old target input' -and (Value $main ApprovalRewriteCommand) -ceq $draftA) 'Cancel replaced a draft or input.'
        Stage 'editor-difference-cancel-preserves-drafts' @{ approval = $rowA.id }

        Set-Rewrite "   "
        Click $main ApprovalRewriteCopy
        Check-Clipboard $redactedOriginal
        Set-Rewrite $draftA
        Click $main ApprovalRewriteCopyPrefill
        Check-Clipboard $redactedDraft
        Click $main ApprovalRewritePrefillConfirm
        $null = Await { (Value $exec ExecutionCommand) -ceq $draftA } 'Prefill did not use the unredacted editable draft.'
        Check ((Value $exec ExecStdinManual) -ceq '') 'Cross-target prefill carried standard input.'
        No-Change @($rowA, $rowB) @($pathA, $pathB)
        Stage 'blank-fallback-and-combined-draft-prefill' @{ approval = $rowA.id; no_dispatch = $true }

        Close-Editor
        $null = Await { (Find $main "CopyApproval-$($rowA.id)").Current.IsEnabled } 'Rewrite did not release the approval.'
        Relay-Control @{ op = 'set'; rules = @{ '/redact/clipboard' = @{ exact = $true; method = 'POST'; mode = 'respond'; status = 503; body = '{"error":"fixture redact unavailable"}' } } } | Out-Null
        $clipboardBeforeFailure = Read-Clipboard
        Click $main "CopyApproval-$($rowA.id)"
        $null = Await { (Text $main ApprovalLocateStatus) -like '复制失败*' } 'Redaction failure did not appear.'
        Check ((Read-Clipboard) -ceq $clipboardBeforeFailure) 'Failed redaction changed the existing clipboard.'
        Relay-Control @{ op = 'clear' } | Out-Null
        Stage 'copy-failure-preserves-clipboard' @{ approval = $rowA.id }

        Set-Value $main ApprovalFilter 'B11_ASK_aX'
        Focus-Main ApprovalFilter
        Keys '{END}{BACKSPACE}'
        $null = Await { (Value $main ApprovalFilter) -ceq 'B11_ASK_a' } 'Backspace did not edit the filter.'
        Check (!(Dialog-Visible ApprovalKeyboardDecision)) 'The filter backspace opened a decision.'
        Set-Value $main ApprovalFilter ''
        Focus-Main ApprovalKeyboardList
        Keys '{UP}'
        $null = Await { (Text $main ApprovalKeyboardSelected) -like "*$hostA*" } 'Up did not select the first visible request.'
        Keys '{DOWN}'
        $null = Await { (Text $main ApprovalKeyboardSelected) -like "*$hostB*" } 'Down did not select the next request.'
        Keys '{ENTER}'
        $review = Control $main ApprovalKeyboardReview
        Check ($review.Current.Name -like "*$($rowB.id)*") 'Review showed the wrong request.'
        Click-Dialog ApprovalKeyboardReview CloseButton '关闭'
        $null = Await { !(Dialog-Visible ApprovalKeyboardReview) } 'Review did not close.'
        $null = Await { (Find $main "Reject-$($rowB.id)").Current.IsEnabled } 'Review did not release the selected request.'
        Focus-Main ApprovalKeyboardList
        Keys '{BACKSPACE}'
        $review = Control $main ApprovalKeyboardDecision
        Check ($review.Current.Name -like "*$($rowB.id)*") 'Reject preview showed the wrong request.'
        Click-Dialog ApprovalKeyboardDecision CloseButton '取消'
        $null = Await { !(Dialog-Visible ApprovalKeyboardDecision) } 'Reject confirmation did not close.'
        $null = Await { (Find $main "Reject-$($rowB.id)").Current.IsEnabled } 'Reject did not release the selected request.'
        No-Change @($rowA, $rowB) @($pathA, $pathB)
        Stage 'keyboard-focus-review-and-reject-cancel' @{ review = $rowB.id; no_dispatch = $true }

        $expiredPath = "/tmp/a2s-$run-expires"
        $expiredCommand = "printf '%s\n' B11_ASK_expires >> $expiredPath"
        $expiredRequest = Begin-Exec $hostA $expiredCommand
        $expired = Pending $expiredCommand
        Set-Value $main ApprovalFilter 'B11_ASK_expires'
        $null = Control $main "Approve-$($expired.id)"
        Focus-Main ApprovalKeyboardList
        Keys '^{ENTER}'
        $null = Control $main ApprovalKeyboardDecision
        $null = Await { (Approval $expired.id).status -ne 'pending' } 'Request did not expire.' 23
        Click-Dialog ApprovalKeyboardDecision PrimaryButton '确认批准'
        $null = Await { (Text $main ManagementDialogMessage) -like '*已变化*' } 'Expired confirmation did not report a stale binding.'
        Click-Dialog ApprovalKeyboardDecision CloseButton '取消'
        $null = Await { !(Dialog-Visible ApprovalKeyboardDecision) } 'Stale confirmation did not close.'
        Check (@(Writes $expired.id).Count -eq 0 -and !(File-Exists $expiredPath)) 'Expired confirmation dispatched a write.'
        $null = Result $expiredRequest $false
        Stage 'expired-keyboard-confirmation-zero-dispatch' @{ approval = $expired.id }

        Set-Value $main ApprovalFilter 'B11_ASK_a'
        $null = Await { (Find $main "Approve-$($rowA.id)").Current.IsEnabled } 'Approve did not become ready.'
        Focus-Main ApprovalKeyboardList
        Keys '^{ENTER}'
        $review = Control $main ApprovalKeyboardDecision
        Check ($review.Current.Name -like "*$($rowA.id)*") 'Approve preview showed the wrong request.'
        No-Change @($rowA, $rowB) @($pathA, $pathB)
        Click-Dialog ApprovalKeyboardDecision PrimaryButton '确认批准'
    }
    $null = Result $requestA $true
    $record = Prove-Write $rowA.id approve '' 200
    $bytes = Proof-Line $pathA $originalMarker
    Check (!(File-Exists $pathB)) 'The unapproved request ran.'
    if ($FixtureOnly) {
        Check ((Send-Decision $rowB.id reject) -eq 200) 'Fixture cleanup failed to reject the other request.'
    }
    else {
        $null = Await { !(Dialog-Visible ApprovalKeyboardDecision) } 'Approval confirmation did not close.'
        Set-Value $main ApprovalFilter 'B11_ASK_b'
        $null = Await { (Find $main "Reject-$($rowB.id)").Current.IsEnabled } 'Reject did not become ready.'
        Focus-Main ApprovalKeyboardList
        $null = Await { (Text $main ApprovalKeyboardSelected) -like "*$hostB*" } 'B not selected for rejection.'
        Keys '{BACKSPACE}'
        $review = Control $main ApprovalKeyboardDecision
        Check ($review.Current.Name -like "*$($rowB.id)*" -and @(Writes $rowB.id).Count -eq 0) 'Reject did not wait for confirmation of the right request.'
        Click-Dialog ApprovalKeyboardDecision PrimaryButton '确认拒绝'
        $null = Prove-Write $rowB.id reject '' 200
        $null = Await { !(Dialog-Visible ApprovalKeyboardDecision) } 'Rejection confirmation did not close.'
        Stage 'keyboard-reject-confirmed-once' @{ approval = $rowB.id }
    }
    $null = Result $requestB $false
    Check (!(File-Exists $pathB)) 'Reject unexpectedly ran a command.'
    $audit = @((Api "/audit?host=$hostA&limit=100") | Where-Object change_id -CEQ "B11-$run")
    $audit | ConvertTo-Json -Depth 14 | Set-Content -LiteralPath (Join-Path $out 'audit.json') -Encoding utf8
    Check (@($audit | Where-Object { $_.command -ceq $originalA -and $_.exit_code -eq 0 }).Count -eq 1) 'Audit did not record exactly one original execution.'
    @(Api '/approvals') | ConvertTo-Json -Depth 14 | Set-Content -LiteralPath (Join-Path $out 'approvals.json') -Encoding utf8
    Stage 'one-original-execution-with-bound-confirmation' @{ request = $rowA.id; wire = $record; remote = $bytes; fixture_only = $FixtureOnly.IsPresent }

    $nonRewritePath = "/tmp/a2s-$run-non-rewrite"
    $nonRewriteCommand = "printf '%s\n' B11_ASK_nonrewrite_B11_ORIGINAL_SECRET >> $nonRewritePath"
    $batchBody = @{ hosts = @($hostA); command = $nonRewriteCommand; timeout_secs = 10 } | ConvertTo-Json -Compress
    $batchWork = $admin.PostAsync('exec-multi', [Net.Http.StringContent]::new($batchBody, [Text.Encoding]::UTF8, 'application/json'))
    $nonRewrite = Pending $nonRewriteCommand
    Check ($nonRewrite.context.rewritable -ne $true) 'A batch approval unexpectedly supports rewriting.'
    if (!$FixtureOnly) {
        Set-Value $main ApprovalFilter 'B11_ASK_nonrewrite'
        $null = Await { (Find $main "CopyApproval-$($nonRewrite.id)").Current.IsEnabled } 'Non-rewritable request did not become ready.'
        Click $main "CopyApproval-$($nonRewrite.id)"
        Check-Clipboard ($nonRewriteCommand.Replace('B11_ORIGINAL_SECRET', $replacement))
        $null = Await { (Find $main "CopyApproval-$($nonRewrite.id)").Current.IsEnabled } 'Non-rewritable copy did not finish.'
        $canPrefill = (Control $main "PrefillApproval-$($nonRewrite.id)").Current.IsEnabled
        Check ($canPrefill -eq ($nonRewrite.context.host_address -ceq '127.0.0.1')) 'Non-rewritable request prefill did not follow the verifiable SSH target.'
        Check (@(Writes $nonRewrite.id).Count -eq 0) 'Copy of a non-rewritable request decided it.'
    }
    Check ((Send-Decision $nonRewrite.id reject) -eq 200) 'Could not cleanly release the non-rewritable request.'
    $batchWork.WaitAsync([TimeSpan]::FromSeconds(22)).GetAwaiter().GetResult().Dispose()
    Check (!(File-Exists $nonRewritePath)) 'Non-rewritable request wrote a marker.'
    Stage 'non-rewritable-approval-fixture' @{ approval = $nonRewrite.id; host_address = $nonRewrite.context.host_address; clipboard_checked = !$FixtureOnly }
}

catch { $failure = $_; Write-Host "Failure at line $($_.InvocationInfo.ScriptLineNumber) $($_.ScriptStackTrace)" }
finally {
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    if ($clipboardSnapshot) {
        try {
            if ($clipboardSnapshot.GetFormats($false).Length -eq 0) { [Windows.Forms.Clipboard]::Clear() }
            else { [Windows.Forms.Clipboard]::SetDataObject($clipboardSnapshot, $true, 10, 70) }
            if ($clipboardSnapshot.GetDataPresent('UnicodeText', $false)) {
                Check ((Read-Clipboard) -ceq $clipboardSnapshot.GetData('UnicodeText', $false)) 'Clipboard restore changed the original Unicode text.'
            }
            Stage 'clipboard-restored' @{ formats = @($clipboardSnapshot.GetFormats($false)) }
        } catch { if (!$failure) { $failure = $_ } }
    }
    if ($relayStarted) {
        try { @(Trace) | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $out 'write-counts.json') -Encoding utf8 }
        catch { if (!$failure) { $failure = $_ } }
    }
    if ($daemonStarted) { try { Daemon stop } catch { if (!$failure) { $failure = $_ } } }
    if ($admin) { $admin.Dispose() }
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
    if ((Split-Path -Parent $fullTemp) -eq $tempParent -and (Split-Path -Leaf $fullTemp) -like 'a2s-b11-approval-*') {
        Remove-Item -LiteralPath $fullTemp -Recurse -Force
    }
    @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; stages = $receipt.ToArray()
        failure = if ($failure) { "$failure" } else { $null } } | ConvertTo-Json -Depth 16 |
        Set-Content -LiteralPath (Join-Path $out 'summary.json') -Encoding utf8
}
if ($failure) { throw $failure }
Write-Host "Approval interaction acceptance evidence: $out"
