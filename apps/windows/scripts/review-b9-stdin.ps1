#requires -Version 7.3
<#
pwsh -STA -File review-b9-stdin.ps1 -Package <unpacked-package> -OutputDirectory <evidence>
Use the local agent2ssh-windows-sshd:local image. Set DOCKER_HOST for a separate Docker engine.
-FixtureOnly exercises the real daemon and OpenSSH without opening WinUI.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [string]$Docker = 'docker.exe',
    [string]$Image = 'agent2ssh-windows-sshd:local',
    [switch]$FixtureOnly
)

$ErrorActionPreference = 'Stop'
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Run with pwsh -STA.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
foreach ($file in $appPath, $cli, (Join-Path $packageRoot 'tools/agent2ssh-daemon.exe')) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$dockerPath = (Get-Command $Docker -CommandType Application | Select-Object -First 1).Source
$pythonPath = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [guid]::NewGuid().ToString('N').Substring(0, 12)
$container = "a2s-b9-stdin-$run"
$label = 'io.agent2ssh.b9-stdin'
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b9-stdin-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b9-stdin-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$tracePath = Join-Path $temp 'dispatch.jsonl'
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$stages = [Collections.Generic.List[string]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$primary = 'b9-stdin-main'
$other = 'b9-stdin-other'
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$dockerStarted = $daemonStarted = $false
$app = $failure = $token = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 25) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            $value = & $condition
            if ($value) { return $value }
        }
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException', 'HttpResponseException',
                'HttpRequestException', 'WebException', 'TaskCanceledException') { throw }
        }
        Start-Sleep -Milliseconds 125
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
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
function Spawn([string]$file, [string[]]$arguments, [string]$endpoint, [switch]$redirect) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -ne $appPath
    $start.WorkingDirectory = if ($file -in $appPath, $cli) { Split-Path -Parent $file } else { $temp }
    $start.RedirectStandardOutput = $start.RedirectStandardError = $redirect.IsPresent
    $start.RedirectStandardInput = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $start.Environment['AGENT2SSH_CONFIG_DIR'] = $config
    $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $config 'layout'
    $start.Environment['APPDATA'] = $config
    $start.Environment['LOCALAPPDATA'] = $config
    $start.Environment['AGENT2SSH_CONTAINER_RUNTIME'] = 'docker'
    $start.Environment['PATH'] = "$(Split-Path -Parent $dockerPath);$($start.Environment['PATH'])"
    if ($endpoint) { $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $endpoint }
    $process = [Diagnostics.Process]::Start($start)
    $children.Add($process)
    $process
}
function Daemon([string]$action) {
    $process = Spawn $cli @('daemon', $action) $address
    Check ($process.WaitForExit(18000) -and $process.ExitCode -eq 0) "Fixture daemon $action failed."
}
function Api([string]$path, [string]$method = 'GET', $body = $null, [switch]$viaRelay) {
    $endpoint = if ($viaRelay) { $proxyAddress } else { $address }
    $request = @{ Uri = "http://$endpoint$path"; NoProxy = $true; TimeoutSec = 24; Method = $method }
    if ($token) { $request.Headers = @{ Authorization = "Bearer $token" } }
    if ($null -ne $body) {
        $request.ContentType = 'application/json; charset=utf-8'
        $request.Body = ConvertTo-Json -InputObject $body -Depth 16 -Compress
    }
    Invoke-RestMethod @request
}
function Digest([byte[]]$bytes) {
    [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
}
function Rows([string]$eventName = 'request') {
    if (Test-Path -LiteralPath $tracePath) {
        Get-Content -LiteralPath $tracePath -Encoding utf8 | ForEach-Object {
            if ($_.EndsWith('}')) {
                $row = ConvertFrom-Json $_
                if ($row.event -eq $eventName) { $row }
            }
        }
    }
}
function Save-Evidence([string]$name, $data) {
    ConvertTo-Json -InputObject $data -Depth 12 | Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8
}
function Stage([string]$name, $result) {
    Save-Evidence $name $result
    $stages.Add($name)
    Write-Host "PASS $name"
}
function ZeroDispatch([string]$name, [int]$before) {
    Start-Sleep -Milliseconds 250
    $delta = @(Rows).Count - $before
    Check ($delta -eq 0) "$name sent $delta execution requests."
    Stage $name @{ dispatched = $delta }
}
function RequestSince([int]$before, [string]$route, [string]$hostName, [Nullable[int]]$stdinLength,
    [string]$stdinSha, [long]$maxBytes) {
    $null = Await { @(Rows).Count -gt $before } "No $route dispatch."
    $rows = @(Rows | Select-Object -Skip $before)
    Check ($rows.Count -eq 1) "Expected one dispatch, got $($rows.Count)."
    $row = $rows[0]
    Check ($row.path -ceq $route -and $row.host -ceq $hostName -and $row.bound_host -ceq $hostName) 'Request target binding differed.'
    Check ($row.max_output_bytes -eq $maxBytes) 'Request max_output_bytes differed.'
    Check ($row.has_stdin -eq ($null -ne $stdinLength) -and $row.stdin_bytes -eq $stdinLength) 'Request stdin presence or byte count differed.'
    if ($null -ne $stdinLength) { Check ($row.stdin_sha256 -ceq $stdinSha) 'Request stdin digest differed.' }
    $row
}
function TaskResult([string]$id, [string]$expectedDigest) {
    $receipt = Await {
        $current = Api "/tasks/$id/result"
        if ($current.error) { throw "Background task failed: $($current.error.message)" }
        if ($current.result) { $current }
    } "No finished result for task $id."
    Check ($receipt.result.exit_code -eq 0 -and $receipt.result.stdout -like "$expectedDigest*") 'Background SSH digest differed.'
    $receipt
}

function Find($scope, [string]$id, [string]$property = 'AutomationId') {
    $key = if ($property -eq 'Name') { [Windows.Automation.AutomationElement]::NameProperty }
           else { [Windows.Automation.AutomationElement]::AutomationIdProperty }
    $filter = [Windows.Automation.PropertyCondition]::new($key, $id)
    $scope.FindFirst([Windows.Automation.TreeScope]::Descendants, $filter)
}
function AppWindow([string]$child) {
    $filter = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)
    $windows = [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, $filter)
    foreach ($window in $windows) { if (Find $window $child) { return $window } }
}
function Control($scope, [string]$id, [string]$property = 'AutomationId') {
    Await { Find $scope $id $property } "UI control $id did not appear."
}
function Invoke-Control($scope, [string]$id, [string]$property = 'AutomationId') {
    $item = Await {
        $candidate = Find $scope $id $property
        if ($candidate -and $candidate.Current.IsEnabled) { $candidate }
    } "UI control $id did not enable."
    $item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Value($scope, [string]$id) {
    (Control $scope $id).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value
}
function Set-Value($scope, [string]$id, [string]$value) {
    (Control $scope $id).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}
function Text($scope, [string]$id) { (Find $scope $id)?.Current.Name }
function Select-Item($scope, [string]$id, [string]$value) {
    $combo = Control $scope $id
    $expand = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    try {
        $item = Control $combo $value Name
        $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    }
    finally {
        try { $expand.Collapse() } catch [Windows.Automation.ElementNotAvailableException], [InvalidOperationException] {}
    }
}
function Load-File($scope, [string]$path) {
    Set-Value $scope ExecStdinPath $path
    Invoke-Control $scope ExecStdinLoad
}
function Blocked($scope, [string]$noteId, [string]$notePattern) {
    $null = Await {
        (Text $scope $noteId) -like $notePattern -and
            !(Control $scope RunSingle).Current.IsEnabled -and !(Control $scope BackgroundSingle).Current.IsEnabled
    } "Input did not block foreground and background with the expected message ($notePattern)."
}

$address = "127.0.0.1:$(Port)"
$proxyPort = Port
$proxyAddress = "127.0.0.1:$proxyPort"
$sshPort = Port
$keyPath = Join-Path $temp 'ssh-client'
$eol = [string][char]13 + [char]10
$inputText = ([string][char]0xFEFF) + (('b9-fixture-marker-字😀' + $eol) * 256) + "b9-tail$eol"
$inputPath = Join-Path $temp 'fixture input.txt'
$emptyPath = Join-Path $temp 'empty.txt'
$badPath = Join-Path $temp 'invalid.txt'
$escapedPath = Join-Path $temp 'escaped.txt'
$fullBodyPath = Join-Path $temp 'full body.txt'
$inputBytes = $utf8.GetBytes($inputText)
$inputDigest = Digest $inputBytes
$emptyDigest = Digest ([byte[]]::new(0))
[IO.File]::WriteAllBytes($inputPath, $inputBytes)
[IO.File]::WriteAllBytes($emptyPath, [byte[]]::new(0))
[IO.File]::WriteAllBytes($badPath, [byte[]]@(0xC3, 0x28))
[IO.File]::WriteAllText($escapedPath, ([string][char]1) * 400000, $utf8)
[IO.File]::WriteAllText($fullBodyPath, 'a' * (2 * 1024 * 1024 - 32), $utf8)
$relayScript = Join-Path $temp 'trace_exec.py'
@"
import hashlib
import importlib.util
import json
from pathlib import Path
import sys
import threading

spec = importlib.util.spec_from_file_location("fixture_proxy", sys.argv[1])
proxy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(proxy)
executor_routes = {"/exec", "/local-exec", "/exec-multi", "/tasks", "/tasks/multi"}
trace_path = Path(sys.argv[4])
lock = threading.Lock()


def record(row):
    with lock, trace_path.open("a", encoding="utf-8") as trace:
        trace.write(json.dumps(row) + "\n")


class TraceHandler(proxy.Handler):
    def _upstream_call(self, method, body):
        path = self.path.split("?")[0]
        trace = method == "POST" and path in executor_routes
        if trace:
            row = json.loads(body)
            stdin = row.get("stdin")
            data = None if stdin is None else stdin.encode("utf-8")
            profiles = (row.get("expected_route") or {}).get("profiles") or [{}]
            record(dict(event="request", path=path, body_bytes=len(body), host=row.get("host"),
                        bound_host=(profiles[0] or {}).get("name"), has_stdin="stdin" in row,
                        stdin_bytes=None if data is None else len(data), request_id=row.get("request_id"),
                        stdin_sha256=None if data is None else hashlib.sha256(data).hexdigest(),
                        max_output_bytes=row.get("max_output_bytes")))
        status, reason, headers, payload = super()._upstream_call(method, body)
        if trace:
            row = json.loads(payload)
            record(dict(event="response", path=path, status=status, task_id=row.get("task_id"),
                        exit_code=row.get("exit_code"), truncated=row.get("truncated"), dropped_bytes=row.get("dropped_bytes")))
        return status, reason, headers, payload


proxy.STATE.set_upstream("127.0.0.1", int(sys.argv[3]))
with proxy.Server(("127.0.0.1", int(sys.argv[2])), TraceHandler) as server:
    server.serve_forever()
"@ | Set-Content -LiteralPath $relayScript -Encoding utf8

try {
    & $dockerPath image inspect $Image *> $null
    Check ($LASTEXITCODE -eq 0) "Required local image $Image is absent."
    $sshd = Spawn $dockerPath @('run', '--pull=never', '--rm', '-i', '--name', $container,
        '--label', "$label=$run", '--publish', "127.0.0.1:$($sshPort):$sshPort",
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0', $Image, "$sshPort", '/tmp/fixture-client', 'management') '' -redirect
    $dockerStarted = $true
    $hello = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    Check ($hello -match '^READY (.+)$') 'OpenSSH fixture did not become ready.'
    & $dockerPath cp "$($container):/tmp/fixture-client" $keyPath
    Check ($LASTEXITCODE -eq 0) 'Could not copy the isolated SSH client key.'
    $profile = @{ name = $primary; host = '127.0.0.1'; port = $sshPort; user = $hello.Substring(6); key_path = $keyPath }
    $second = $profile.Clone()
    $second.name = $other
    @{ schema_version = 1; hosts = @($profile, $second) } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8

    $daemonStarted = $true
    Daemon start
    $token = (Get-Content -LiteralPath (Join-Path $config 'daemon.token') -Raw).Trim()
    $health = Api '/health'
    Check ($health.ok -and 'exec.bound_routes' -in $health.capabilities -and 'exec.tasks.bound_routes' -in $health.capabilities) 'Daemon lacks bound exec capabilities.'
    $proxy = Spawn $pythonPath @('-B', '-u', $relayScript, (Join-Path $PSScriptRoot 'fixture-proxy.py'),
        "$proxyPort", $address.Split(':')[1], $tracePath) '' -redirect
    $null = Await { (Api '/health' -viaRelay).ok } 'Dispatch trace proxy did not start.'
    $digestCommand = 'sha256sum'

    if ($FixtureOnly) {
        $inventory = Api '/hosts'
        $actualHost = $inventory | Where-Object name -ceq $primary | Select-Object -First 1
        Check ($null -ne $actualHost) 'The fixture host was not read back from the daemon.'
        $request = @{ host = $primary; command = $digestCommand; stdin = $inputText; max_output_bytes = 4096
            expected_route = @{ profiles = @($actualHost); proxies = @() } }
        $result = Api '/exec' POST $request -viaRelay
        Check ($result.exit_code -eq 0 -and $result.stdout -like "$inputDigest*") 'Foreground SSH digest differs.'
        $wire = RequestSince 0 '/exec' $primary $inputBytes.Length $inputDigest 4096
        Stage 'fixture-foreground' @{ request = $wire; remote_sha256 = ($result.stdout -split '\s+')[0] }
        $request.request_id = [guid]::NewGuid().ToString('D')
        $receipt = Api '/tasks' POST $request -viaRelay
        $wire = RequestSince 1 '/tasks' $primary $inputBytes.Length $inputDigest 4096
        $result = TaskResult $receipt.task_id $inputDigest
        Stage 'fixture-background' @{ request = $wire; task_id = $receipt.task_id; remote_sha256 = ($result.result.stdout -split '\s+')[0] }
        $request.Remove('request_id')
        $request.stdin = ''
        $result = Api '/exec' POST $request -viaRelay
        Check ($result.exit_code -eq 0 -and $result.stdout -like "$emptyDigest*") 'Empty SSH stdin differs.'
        $wire = RequestSince 2 '/exec' $primary 0 $emptyDigest 4096
        Stage 'fixture-empty' @{ request = $wire; remote_sha256 = ($result.stdout -split '\s+')[0] }
        $request.Remove('stdin')
        $request.command = 'printf 01234567890123456789'
        $request.max_output_bytes = 7
        $result = Api '/exec' POST $request -viaRelay
        Check ($result.exit_code -eq 0 -and $result.truncated -and $result.dropped_bytes -eq 13) 'The exact capture cap differed.'
        $wire = RequestSince 3 '/exec' $primary $null '' 7
        Stage 'fixture-output-truncation' @{ request = $wire; response = @(Rows response | Select-Object -Last 1)[0] }
    }
    else {
        $app = Spawn $appPath @() $proxyAddress
        $main = Await { AppWindow TerminalTab } 'The main WinUI window did not start.'
        (Control $main TerminalTab).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
        # A visible main window may still be discovering its inventory. Only
        # repeat navigation to the singleton, never an execution action.
        $exec = Await {
            $window = AppWindow ExecutionCommand
            if ($window) { return $window }
            $button = Find $main ExecuteButton
            if ($button -and $button.Current.IsEnabled) {
                $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
            }
        } 'The execution window did not open.'
        Select-Item $exec SingleTarget $primary
        (Control $exec ExecInputOptions).GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
        Set-Value $exec ExecutionCommand $digestCommand
        Set-Value $exec ExecStdinManual 'manual-draft'
        Set-Value $exec ExecOutputLimit '4096'
        Invoke-Control $exec ExecStdinUseFile
        Load-File $exec $inputPath
        $null = Await { (Text $exec ExecStdinNotice) -like '*4096*' } 'A truncated file preview was not announced.'
        Invoke-Control $exec ExecStdinPreviewToggle
        $preview = Value $exec ExecStdinPreview
        Check ($preview -like '*b9-fixture-marker-*' -and $preview -notlike '*b9-tail*') 'File preview did not show the bounded prefix.'
        Invoke-Control $exec ExecStdinUseManual
        Check ((Value $exec ExecStdinManual) -ceq 'manual-draft') 'File preview replaced the manual draft.'
        Invoke-Control $exec ExecStdinUseFile
        Load-File $exec $inputPath
        $null = Await { (Text $exec ExecStdinNotice) -like '*4096*' } 'Stdin file was not reloaded.'
        Invoke-Control $exec RunSingle
        $null = Await { (Value $exec OutputBox) -like "$inputDigest*" } 'SSH stdout lacks the expected BOM/Unicode/CRLF digest.'
        $wire = RequestSince 0 '/exec' $primary $inputBytes.Length $inputDigest 4096
        Stage 'file-stdin' @{ request = $wire; remote_sha256 = ((Value $exec OutputBox) -split '\s+')[0]; preview_chars = $preview.Length }

        Invoke-Control $exec ExecStdinClear
        Check ((Value $exec ExecStdinManual) -ceq '') 'Clear did not remove both input sources.'
        Set-Value $exec ExecutionCommand 'printf B9_CLEARED'
        Invoke-Control $exec RunSingle
        $null = Await { (Value $exec OutputBox) -ceq 'B9_CLEARED' } 'Cleared request did not execute.'
        Stage 'clear-stdin' (RequestSince 1 '/exec' $primary $null '' 4096)

        Set-Value $exec ExecutionCommand $digestCommand
        Invoke-Control $exec ExecStdinUseFile
        Load-File $exec $emptyPath
        $null = Await { (Text $exec ExecStdinNotice) -like '0 *' } 'Empty file was not loaded.'
        Invoke-Control $exec RunSingle
        $null = Await { (Value $exec OutputBox) -like "$emptyDigest*" } 'Empty stdin failed over real SSH.'
        $wire = RequestSince 2 '/exec' $primary 0 $emptyDigest 4096
        Stage 'empty-file' @{ request = $wire; remote_sha256 = ((Value $exec OutputBox) -split '\s+')[0] }

        $before = @(Rows).Count
        Load-File $exec $badPath
        Blocked $exec ExecStdinNotice '*UTF-8*'
        ZeroDispatch 'invalid-utf8' $before
        Load-File $exec $temp
        Blocked $exec ExecStdinNotice '*普通文件*'
        ZeroDispatch 'directory-rejected' $before
        Load-File $exec $escapedPath
        Blocked $exec ExecStdinNotice '*JSON*2 MiB*'
        ZeroDispatch 'escaped-json-rejected' $before
        Load-File $exec $fullBodyPath
        $null = Await { (Text $exec ExecStdinNotice) -like '*4096*' } 'Near-limit file did not load for full-body validation.'
        Invoke-Control $exec RunSingle
        $null = Await { (Text $exec ResultStatus) -like '*JSON*2 MiB*' } 'Combined command, route and stdin did not trigger the body limit.'
        ZeroDispatch 'complete-json-body-rejected' $before

        Load-File $exec $inputPath
        $null = Await { (Text $exec ExecStdinNotice) -like '*4096*' } 'Stdin file did not load for the mutation case.'
        [IO.File]::WriteAllText($inputPath, 'changed after selection', $utf8)
        Invoke-Control $exec RunSingle
        Blocked $exec ExecStdinNotice '*已变化*'
        ZeroDispatch 'changed-file' $before
        [IO.File]::WriteAllBytes($inputPath, $inputBytes)
        Load-File $exec $inputPath
        $null = Await { (Text $exec ExecStdinNotice) -like '*4096*' } 'Stdin file did not load for the deletion case.'
        [IO.File]::Delete($inputPath)
        Invoke-Control $exec RunSingle
        Blocked $exec ExecStdinNotice '*不可读取*'
        ZeroDispatch 'deleted-file' $before

        [IO.File]::WriteAllBytes($inputPath, $inputBytes)
        Load-File $exec $inputPath
        $null = Await { (Text $exec ExecStdinNotice) -like '*4096*' } 'Stdin file did not load before changing target.'
        Select-Item $exec SingleTarget $other
        Blocked $exec ExecStdinNotice '*目标已变化*'
        ZeroDispatch 'retarget-clears-file' $before
        Select-Item $exec SingleTarget $primary
        Invoke-Control $exec ExecStdinClear

        Set-Value $exec ExecOutputLimit '0'
        Blocked $exec ExecOutputNotice '*整数字节*'
        ZeroDispatch 'invalid-output-limit' $before
        Set-Value $exec ExecOutputLimit '7'
        Select-Item $exec ExecOutputUnit MiB
        $null = Await { (Text $exec ExecOutputNotice) -like '*无法精确换算*' } 'Fractional unit conversion was not refused.'
        Set-Value $exec ExecutionCommand 'printf 01234567890123456789'
        Invoke-Control $exec RunSingle
        $null = Await { (Text $exec ResultStatus) -like '*输出已截断*' } 'The real 7-byte output limit did not truncate stdout.'
        $wire = RequestSince $before '/exec' $primary $null '' 7
        $response = @(Rows response | Select-Object -Last 1)[0]
        Check ($response.truncated -and $response.dropped_bytes -eq 13) 'The daemon did not report the exact dropped byte count.'
        Stage 'output-truncation' @{ request = $wire; response = $response }

        $before = @(Rows).Count
        Set-Value $exec ExecOutputLimit '1048576'
        Select-Item $exec ExecOutputUnit MiB
        $null = Await { (Value $exec ExecOutputLimit) -ceq '1' } 'Exact byte-to-MiB conversion lost the requested value.'
        Set-Value $exec ExecutionCommand $digestCommand
        Invoke-Control $exec ExecStdinUseFile
        Load-File $exec $inputPath
        $null = Await { (Text $exec ExecStdinNotice) -like '*4096*' } 'Stdin file not loaded for background.'
        Invoke-Control $exec BackgroundSingle
        $summary = (Control $exec ExecBackgroundSummary).Current.Name
        Check ($summary -like "*$($inputBytes.Length) 字节*" -and $summary -notlike '*b9-fixture-marker-*') 'Background confirmation failed to show length without the input body.'
        Invoke-Control $exec '取消' Name
        ZeroDispatch 'background-cancelled' $before
        Invoke-Control $exec BackgroundSingle
        $null = Control $exec ExecBackgroundSummary
        Invoke-Control $exec '启动后台任务' Name
        $wire = RequestSince $before '/tasks' $primary $inputBytes.Length $inputDigest 1048576
        Check ([guid]$wire.request_id -ne [guid]::Empty) 'Background request omitted its request ID.'
        $response = Await {
            Rows response | Where-Object { $_.path -ceq '/tasks' -and $_.task_id } | Select-Object -Last 1
        } 'No managed background task receipt.'
        $receipt = TaskResult $response.task_id $inputDigest
        Stage 'background-file-stdin' @{ request = $wire; task_id = $receipt.task_id; remote_sha256 = ($receipt.result.stdout -split '\s+')[0] }
    }
}
catch { $failure = $_ }
finally {
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    if ($daemonStarted) {
        try { Daemon stop } catch { if (!$failure) { $failure = $_ } }
    }
    foreach ($child in $children) {
        if (!$child.HasExited) { $child.Kill(); [void]$child.WaitForExit(5000) }
        $child.Dispose()
    }
    if ($dockerStarted) {
        $owner = & $dockerPath inspect --format ('{{index .Config.Labels "' + $label + '"}}') $container 2>$null
        if ($LASTEXITCODE -eq 0 -and $owner -ceq $run) {
            & $dockerPath rm -f $container *> $null
            if ($LASTEXITCODE -ne 0 -and !$failure) { $failure = 'Could not remove the isolated fixture container.' }
        }
    }
    if (Test-Path -LiteralPath $tracePath) { Copy-Item -LiteralPath $tracePath -Destination (Join-Path $evidence 'dispatch.jsonl') }
    Save-Evidence 'summary' @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent
        stages = $stages.ToArray(); failure = if ($failure) { "$failure" } else { $null } }
    $fullTemp = [IO.Path]::GetFullPath($temp)
    $tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)
    if ((Split-Path -Parent $fullTemp) -eq $tempParent -and (Split-Path -Leaf $fullTemp) -like 'a2s-b9-stdin-*') {
        Remove-Item -LiteralPath $fullTemp -Recurse -Force
    }
}
if ($failure) { throw $failure }
Write-Host "Execution input acceptance evidence: $evidence"
