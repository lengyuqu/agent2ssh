#requires -Version 7.3
<#
Run in the interactive Windows desktop with pwsh -STA -File review-b5-overview.ps1
-Package <unpacked Release directory> -OutputDirectory <evidence directory>.
Needs Python and the existing agent2ssh-windows-sshd:local Docker fixture image.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class OverviewReviewWindow {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hwnd, int command);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr hwnd, int x, int y, int w, int h, bool repaint);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hwnd);
}
'@

$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$exe = Join-Path $packageRoot 'Agent2SSHNative.exe'
foreach ($file in $cli, $exe) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$docker = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$runId = [Guid]::NewGuid().ToString('N').Substring(0, 10)
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "overview-review-$runId" }
$output = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-overview-review-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$container = "a2s-b5-overview-$runId"
$image = 'agent2ssh-windows-sshd:local'
$alias = 'b5-overview'
$checks = [Collections.Generic.List[string]]::new()
$usedPorts = [Collections.Generic.HashSet[int]]::new()
$app = $window = $relay = $sshd = $http = $pendingResponse = $failure = $null
$daemonStarted = $false

function Check($test, [string]$message) { if (!$test) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Wait-Until([scriptblock]$condition, [string]$message, [int]$seconds = 20) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } }
        catch [Windows.Automation.ElementNotAvailableException], [Net.Http.HttpRequestException] {}
        Start-Sleep -Milliseconds 140
    } while ($timer.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Get-Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($usedPorts.Add($port))
    $port
}
function Write-Json([string]$name, $value) {
    ConvertTo-Json -InputObject $value -Depth 18 | Set-Content -LiteralPath (Join-Path $output $name) -Encoding utf8
}
function Start-Isolated([string]$file, [string[]]$arguments, [string]$address, [switch]$redirect, [switch]$dockerClient) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.WorkingDirectory = if ($file -in $cli, $exe) { Split-Path -Parent $file } else { $temp }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $redirect.IsPresent
    $start.RedirectStandardInput = $redirect.IsPresent
    $start.RedirectStandardOutput = $redirect.IsPresent
    $start.RedirectStandardError = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if (!$dockerClient) {
        $start.Environment['AGENT2SSH_CONFIG_DIR'] = $config
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $address
        $start.Environment['HOME'] = $temp
        $start.Environment['USERPROFILE'] = $temp
    }
    [Diagnostics.Process]::Start($start)
}
function Daemon([string]$operation) {
    $process = Start-Isolated $cli @('daemon', $operation) $daemonAddress -redirect
    try {
        Check ($process.WaitForExit(25000)) "CLI daemon $operation timed out"
        if ($process.ExitCode -ne 0) { throw "CLI daemon $operation failed: $($process.StandardError.ReadToEnd())" }
    } finally {
        if (!$process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}
function Relay([string]$operation, [hashtable]$extra = @{}) {
    Invoke-RestMethod "$controlUrl/$operation" -Method Post -NoProxy -TimeoutSec 6 -ContentType 'application/json' -Body (
        (@{ op = $operation } + $extra) | ConvertTo-Json -Depth 10 -Compress)
}
function OverviewReads {
    @((Relay stats).requests | Where-Object { $_.method -eq 'GET' -and $_.path -match '^/audit\?.*\blimit=5000(?:&|$)' })
}
function Api([string]$route) {
    $items = ConvertFrom-Json -InputObject ($http.GetStringAsync($route).GetAwaiter().GetResult()) -Depth 30
    foreach ($item in $items) { $item }
}
function Exec([string]$command) {
    $body = @{ host = $alias; command = $command; source = 'native'; timeout_secs = 100 } | ConvertTo-Json -Compress
    $http.PostAsync('exec', [Net.Http.StringContent]::new($body, [Text.Encoding]::UTF8, 'application/json'))
}
function Exec-Result($task) {
    $response = $task.WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    try {
        Check $response.IsSuccessStatusCode "Exec returned $($response.StatusCode): $($response.Content.ReadAsStringAsync().GetAwaiter().GetResult())"
        ConvertFrom-Json -InputObject ($response.Content.ReadAsStringAsync().GetAwaiter().GetResult()) -Depth 15
    } finally { $response.Dispose() }
}
function Send-FixtureTerminalInput {
    $socket = [Net.WebSockets.ClientWebSocket]::new()
    $cancel = [Threading.CancellationTokenSource]::new([TimeSpan]::FromSeconds(12))
    try {
        $socket.Options.SetRequestHeader('Authorization', "Bearer $token")
        [void]$socket.ConnectAsync([Uri]"ws://$daemonAddress/terminal?host=$alias", $cancel.Token).GetAwaiter().GetResult()
        $buffer = [ArraySegment[byte]]::new([byte[]]::new(8192))
        do {
            $message = $socket.ReceiveAsync($buffer, $cancel.Token).GetAwaiter().GetResult()
            Check ($message.MessageType -ne [Net.WebSockets.WebSocketMessageType]::Close) 'PTY closed before opening'
            $control = if ($message.MessageType -eq [Net.WebSockets.WebSocketMessageType]::Text) {
                [Text.Encoding]::UTF8.GetString($buffer.Array, 0, $message.Count) | ConvertFrom-Json
            }
            if ($control.type -eq 'error') { throw "Fixture PTY error: $($control.error)" }
        } until ($control.type -eq 'connected')
        $payload = [ArraySegment[byte]]::new([Text.Encoding]::UTF8.GetBytes("printf B5_OVERVIEW_PTY`r"))
        [void]$socket.SendAsync($payload, [Net.WebSockets.WebSocketMessageType]::Binary, $true, $cancel.Token).GetAwaiter().GetResult()
        Wait-Until { @(Api 'audit?limit=70' | Where-Object {
            $_.action -eq 'terminal_send' -and $_.command -like '*B5_OVERVIEW_PTY*'
        }).Count -eq 1 } 'No real PTY input audit record' 10
    } finally { $socket.Dispose(); $cancel.Dispose() }
}
function Get-FixtureState {
    $logins = (& $docker exec $container bash /tmp/a2s-sftp-login-count | Out-String).Trim()
    Check ($LASTEXITCODE -eq 0 -and $logins -match '^\d+$') 'Could not read SSH authentication count'
    [ordered]@{
        logins = [int]$logins
        sessions = @((Api 'sessions/usage').sessions | ForEach-Object id | Sort-Object)
        audit = @(Api 'audit?limit=100' | ForEach-Object id | Sort-Object)
        approvals = @(Api 'approvals' | ForEach-Object { "$($_.id) $($_.status)" } | Sort-Object)
    }
}
function Ui([string]$id) {
    $condition = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    $window.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
}
function Visible([string]$id) { ($node = Ui $id) -and !$node.Current.IsOffscreen }
function Label([string]$id) { if ($node = Ui $id) { $node.Current.Name } else { '' } }
function Focus-App {
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    [void][OverviewReviewWindow]::SetForegroundWindow($handle)
    Wait-Until { [OverviewReviewWindow]::GetForegroundWindow() -eq $handle } 'Could not foreground the WinUI candidate' 7
}
function Resize-App([int]$width, [int]$height) {
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    [void][OverviewReviewWindow]::ShowWindow($handle, 9)
    $scale = [OverviewReviewWindow]::GetDpiForWindow($handle) / 96.0
    Check ([OverviewReviewWindow]::MoveWindow($handle, 20, 20, [int]($width * $scale), [int]($height * $scale), $true)) 'Resize failed'
}
function Press-Ui([string]$id) {
    Wait-Until { (Visible $id) -and (Ui $id).Current.IsEnabled } "Unavailable control $id"
    $node = Ui $id
    $pattern = $null
    if ($node.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) {
        $pattern.Invoke()
    } else {
        Focus-App
        $node.SetFocus()
        [Windows.Forms.SendKeys]::SendWait(' ')
    }
}
function Overview {
    Press-Ui ActivityTab
    Press-Ui OverviewOpen
    Wait-Until { Visible OverviewRefresh } 'Overview did not open'
}
function Reveal-Card([string]$id) {
    Wait-Until { $null -ne (Ui $id) } "Missing element $id"
    if (Visible $id) { return }
    $scroll = (Ui OverviewScroll).GetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern)
    foreach ($percent in 0, 20, 40, 60, 80, 100) {
        $scroll.SetScrollPercent([Windows.Automation.ScrollPattern]::NoScroll, $percent)
        Start-Sleep -Milliseconds 140
        if (Visible $id) { return }
    }
    throw "Overview scroll could not reveal $id"
}
function Audit-Filter {
    (Ui AuditSearch).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
}

$sshPort = Get-Port
$daemonAddress = "127.0.0.1:$(Get-Port)"
$proxyPort = Get-Port
$proxyAddress = "127.0.0.1:$proxyPort"
$controlPort = Get-Port
$controlUrl = "http://127.0.0.1:$controlPort"
$deadAddress = "127.0.0.1:$(Get-Port)"

try {
    $sshd = Start-Isolated $docker @('run', '--rm', '-i', '--name', $container,
        '--publish', "127.0.0.1:$($sshPort):$sshPort", '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        $image, "$sshPort", '/tmp/fixture-client', 'sftp', 'a') $daemonAddress -redirect -dockerClient
    $ready = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    Check ($ready -match '^READY (.+)$') "OpenSSH did not become ready [$ready]"
    $sshUser = $Matches[1]
    $key = Join-Path $config 'client-key'
    & $docker cp "${container}:/tmp/fixture-client" $key
    Check ($LASTEXITCODE -eq 0) 'Could not read disposable OpenSSH key'
    @{ schema_version = 1; hosts = @(@{ name = $alias; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = $key }) } |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
    @"
[[policies]]
name = "B5 overview fixture approval"
hosts = ["$alias"]
command_pattern = "*B5_OVERVIEW_APPROVAL*"
requires_approval = true
ttl_secs = 100
"@ | Set-Content -LiteralPath (Join-Path $config 'approval_policies.toml') -Encoding utf8

    $daemonStarted = $true
    Daemon start
    $health = Invoke-RestMethod "http://$daemonAddress/health" -NoProxy -TimeoutSec 6
    Check $health.ok 'Isolated daemon is unhealthy'
    $token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $http = [Net.Http.HttpClient]::new($handler)
    $http.BaseAddress = [Uri]"http://$daemonAddress/"
    $http.Timeout = [TimeSpan]::FromSeconds(110)
    $http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token)

    $success = Exec-Result (Exec 'printf B5_OVERVIEW_OK')
    $failed = Exec-Result (Exec 'false')
    Check ($success.stdout -ceq 'B5_OVERVIEW_OK' -and $success.exit_code -eq 0 -and $failed.exit_code -ne 0) 'SSH outcomes did not match fixture'
    Send-FixtureTerminalInput
    Wait-Until { @((Api 'sessions/usage').sessions).Count -eq 0 } 'Fixture PTY did not close'
    $pending = Exec 'printf B5_OVERVIEW_APPROVAL'
    Wait-Until { @(Api approvals | Where-Object { $_.status -eq 'pending' -and $_.command -like '*B5_OVERVIEW_APPROVAL*' }).Count -eq 1 } 'Expected pending fixture approval'
    $approval = Api approvals | Where-Object { $_.status -eq 'pending' -and $_.command -like '*B5_OVERVIEW_APPROVAL*' }
    Write-Json 'real-audit.json' @(Api 'audit?limit=100')

    $relay = Start-Isolated $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$proxyPort",
        '--upstream', $daemonAddress, '--control', "$controlPort", '--semantic-trace') $daemonAddress -redirect
    Wait-Until {
        try { (Invoke-RestMethod "http://$proxyAddress/health" -NoProxy -TimeoutSec 2).ok } catch { $false }
    } 'HTTP fixture relay did not become ready'
    $app = Start-Isolated $exe @() $proxyAddress
    Wait-Until {
        $app.Refresh()
        if ($app.HasExited) { throw "WinUI exited with $($app.ExitCode)" }
        $app.MainWindowHandle -ne [IntPtr]::Zero
    } 'Candidate did not open WinUI'
    $window = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    Wait-Until { (Label PreviewStatus) -like '*回读成功*' } 'Candidate did not initialize'
    Resize-App 1200 790
    Press-Ui ActivityTab
    Wait-Until { Visible ActivityFilter } 'Original event list is not visible by default'
    Check (@(OverviewReads).Count -eq 0) 'Overview fetched before opening'

    $before = Get-FixtureState
    Press-Ui OverviewOpen
    Wait-Until { (Label OverviewHostsValue) -eq '1 台主机' -and (Label OverviewApprovalsValue) -eq '1 条待审批' } 'Overview did not read inventory and approvals'
    Wait-Until { (Label OverviewExecutionsDetail) -eq '执行成功 1 · 执行失败 1' } 'Overview misclassified real SSH outcomes or counted PTY input as an execution'
    Wait-Until { (Label OverviewDaemonDetail) -like "*PID $($health.pid)*事件流在线*" -and
        (Label OverviewCredentialsDetail) -like '*自动加密*' -and (Label OverviewAnomaliesDetail) -like '*连接异常 0 条*' } 'Overview did not render credential, anomaly and daemon status'
    $reading = @(OverviewReads)[0]
    $query = [Uri]"http://127.0.0.1$($reading.path)"
    $bounds = @{}
    foreach ($part in $query.Query.TrimStart('?').Split('&')) {
        $name, $value = $part.Split('=', 2)
        $bounds[$name] = [Uri]::UnescapeDataString($value)
    }
    Check ($bounds.Count -eq 3 -and $bounds.limit -eq '5000' -and
        ([DateTimeOffset]::Parse($bounds.until) - [DateTimeOffset]::Parse($bounds.since)).TotalHours -eq 24) 'Wrong independent overview audit query'
    $cardText = [ordered]@{}
    foreach ($card in 'Hosts', 'Approvals', 'Anomalies', 'Executions', 'Credentials', 'Daemon') {
        Reveal-Card "Overview${card}Value"
        $cardText[$card] = [ordered]@{ value = Label "Overview${card}Value"; detail = Label "Overview${card}Detail"
            scope = Label "Overview${card}Scope"; state = Label "Overview${card}State" }
        Check (![string]::IsNullOrWhiteSpace($cardText[$card].value)) "Missing $card card value"
    }
    Write-Json 'cards.json' $cardText
    Pass 'Six cards, one real SSH success and one failure, separate PTY audit, isolated 24h/5000 query'

    foreach ($destination in @(
        @{ button = 'OverviewHostsOpen'; target = 'Search' },
        @{ button = 'OverviewApprovalsOpen'; target = 'CloseReviewSidebar' },
        @{ button = 'OverviewExecutionsOpen'; target = 'AuditSearch' },
        @{ button = 'OverviewAnomaliesOpen'; target = 'AuditSearch' },
        @{ button = 'OverviewCredentialsOpen'; target = 'VaultStatus' },
        @{ button = 'OverviewDaemonOpen'; target = 'DiagnosticsVersion' }
    )) {
        Reveal-Card $destination.button
        Press-Ui $destination.button
        Wait-Until { Visible $destination.target } "Missing real destination $($destination.target)"
        if ($destination.button -eq 'OverviewApprovalsOpen') {
            Check ((Api approvals | Where-Object id -eq $approval.id).status -eq 'pending') 'Overview decided the request'
            Press-Ui CloseReviewSidebar
        }
        if ($destination.button -eq 'OverviewExecutionsOpen') { (Audit-Filter).SetValue('B5 preserve audit filter') }
        if ($destination.button -eq 'OverviewAnomaliesOpen') {
            Check ((Audit-Filter).Current.Value -ceq 'B5 preserve audit filter') 'Overview changed the real audit filters'
        }
        Overview
    }
    $after = Get-FixtureState
    $navigation = @((Relay stats).requests)
    Write-Json 'navigation.json' @{ before = $before; after = $after; requests = $navigation }
    Check (($before | ConvertTo-Json -Compress) -ceq ($after | ConvertTo-Json -Compress)) 'Overview navigation changed fixture state'
    Check (@($navigation | Where-Object { $_.method -notin 'GET', 'HEAD' -or $_.semantic -eq 'websocket' }).Count -eq 0) 'Overview navigation issued writes or opened a terminal'
    Pass 'Six real destinations, audit filter preserved, zero writes, approvals, terminals or additional SSH logins'

    $pendingResponse = $http.PostAsync("approvals/$($approval.id)/reject", [Net.Http.ByteArrayContent]::new([byte[]]::new(0))).GetAwaiter().GetResult()
    Check $pendingResponse.IsSuccessStatusCode 'Could not close pending fixture approval'
    $response = $pending.GetAwaiter().GetResult()
    $response.Dispose()
    Wait-Until { (Label OverviewApprovalsValue) -eq '0 条待审批' } 'Approval card did not refresh from shared state'

    Wait-Until { (Label OverviewStatus) -eq '本地 daemon 在线' } 'Overview was still refreshing before the delayed read'
    $null = Relay reset
    $null = Relay set @{ rules = @{ '/audit' = @{ mode = 'delay'; method = 'GET'; exact = $true; seconds = 5; times = 1 } } }
    Press-Ui OverviewRefresh
    Wait-Until { @(OverviewReads).Count -eq 1 } 'Manual refresh did not issue the overview query'
    Press-Ui OverviewRefresh
    Check (@(OverviewReads).Count -eq 1) 'Concurrent manual refresh was not coalesced'
    Press-Ui OverviewEvents
    Wait-Until { !(Visible OverviewRefresh) -and (Visible ActivityFilter) } 'Event view did not replace overview'
    $next = Exec-Result (Exec 'printf B5_OVERVIEW_NEW')
    Check ($next.stdout -ceq 'B5_OVERVIEW_NEW') 'Fixture follow-up did not run'
    $rows = @(Api 'audit?limit=70' | Select-Object id,ts,action,outcome,decision,exit_code)
    Write-Json 'refresh-audit.json' $rows
    Check (@($rows | Where-Object decision -EQ 'rejected').Count -eq 1) 'Missing rejected request in audit'
    Press-Ui OverviewOpen
    Wait-Until { (Label OverviewExecutionsDetail) -eq '执行成功 2 · 执行失败 1 · 其他执行结果 1' } 'Returning to overview misclassified the rejected request or missed the new execution'
    Start-Sleep -Seconds 5
    Check ((Label OverviewExecutionsDetail) -like '执行成功 2 · 执行失败 1*') 'Late reply replaced the new overview sample'
    Check (@(OverviewReads).Count -eq 2) 'Unexpected duplicate overview query around page switch'
    Write-Json 'delayed-reads.json' @(OverviewReads)
    Pass 'Manual refresh coalesced, leaving canceled the read, and returning discarded its delayed result'

    $null = Relay set @{ rules = @{ '/audit' = @{ mode = 'respond'; method = 'GET'; exact = $true; status = 500; times = 1 } } }
    Press-Ui OverviewRefresh
    Wait-Until { (Label OverviewExecutionsValue) -eq '读取失败' -and (Label OverviewStatus) -like '*在线*' } 'Audit failure was not shown independently of daemon health'
    Press-Ui OverviewRefresh
    Wait-Until { (Label OverviewExecutionsDetail) -like '执行成功 2 · 执行失败 1*' } 'Manual refresh did not recover the audit sample'

    $null = Relay set @{ rules = @{ '/approvals' = @{ mode = 'respond'; method = 'GET'; exact = $true; status = 503 } } }
    Wait-Until { (Label OverviewApprovalsValue) -eq '读取失败' } 'Approvals 503 did not mark its card as failed' 15
    Check ((Label OverviewStatus) -like '*在线*' -and (Label OverviewDaemonValue) -like '运行中*' -and
        (Label OverviewExecutionsDetail) -like '执行成功 2 · 执行失败 1*') 'A healthy daemon was marked offline after only approvals failed'
    Write-Json 'partial-error.json' @{ status = Label OverviewStatus; approvals = Label OverviewApprovalsValue; daemon = Label OverviewDaemonValue }
    $null = Relay clear
    Wait-Until { (Label OverviewApprovalsValue) -eq '0 条待审批' } 'Approvals did not recover' 15

    $null = Relay upstream @{ upstream = $deadAddress }
    Wait-Until { (Label OverviewStatus) -like '*离线*最后快照*' -and (Label OverviewExecutionsState) -eq '离线快照' } 'Overview did not keep an offline snapshot' 20
    Check ((Label OverviewSnapshotTime) -like '快照时间 *') 'Offline snapshot timestamp missing'
    Write-Json 'offline.json' @{ status = Label OverviewStatus; timestamp = Label OverviewSnapshotTime; audit = Label OverviewExecutionsDetail }
    $null = Relay upstream @{ upstream = $daemonAddress }
    Wait-Until { (Label OverviewStatus) -like '*在线*' -and (Label OverviewExecutionsDetail) -like '执行成功 2 · 执行失败 1*' } 'Same-instance recovery did not restore the overview' 25
    Pass 'Independent audit and approvals failures, timestamped offline snapshot, and reachable-daemon recovery'

    Resize-App 730 510
    Reveal-Card OverviewDaemonOpen
    Focus-App
    (Ui OverviewDaemonOpen).SetFocus()
    [Windows.Forms.SendKeys]::SendWait(' ')
    Wait-Until { Visible DiagnosticsVersion } 'Keyboard activation from narrow overview did not open diagnostics'
    Resize-App 1200 790
    $beforeOpening = @(OverviewReads).Count
    Overview
    Wait-Until { @(OverviewReads).Count -gt $beforeOpening -and (Label OverviewStatus) -eq '本地 daemon 在线' } 'Overview did not complete its entry refresh'
    $initialReads = @(OverviewReads).Count
    Wait-Until { @(OverviewReads).Count -gt $initialReads } 'Visible overview did not automatically refresh' 72
    Write-Json 'refresh-reads.json' @(OverviewReads)
    Pass 'Narrow-window scrolling, keyboard navigation, and one automatic refresh while visible'
} catch {
    $failure = $_
    Write-Host "FAIL $($_.Exception.Message)"
    if ($window -and !$app.HasExited) {
        Write-Host "Overview: $(Label OverviewStatus) | $(Label OverviewExecutionsValue) | $(Label OverviewExecutionsDetail) | $(Label OverviewApprovalsValue)"
    }
} finally {
    if ($relay -and !$relay.HasExited) {
        try { Write-Json 'request-trace.json' @((Relay stats).requests) } catch { Write-Host "Request trace unavailable: $($_.Exception.Message)" }
    }
    Write-Json 'result.json' @{ package = $packageRoot; results = @($checks.ToArray()); failure = if ($failure) { $failure.Exception.Message } else { $null } }
    if ($pendingResponse) { $pendingResponse.Dispose() }
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    if ($relay -and !$relay.HasExited) { $relay.Kill(); [void]$relay.WaitForExit(5000) }
    if ($http) { $http.Dispose() }
    if ($daemonStarted) { try { Daemon stop } catch { Write-Host "Fixture daemon cleanup: $($_.Exception.Message)" } }
    if ($sshd) {
        & $docker rm -f $container *> $null
        if (!$sshd.HasExited) { $sshd.Kill(); [void]$sshd.WaitForExit(5000) }
    }
    $resolved = [IO.Path]::GetFullPath($temp)
    $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved).StartsWith('a2s-overview-review-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
if ($failure) { throw $failure }
