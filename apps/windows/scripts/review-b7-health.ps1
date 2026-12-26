#requires -Version 7.3
<#
Run with pwsh -STA -File review-b7-health.ps1 -Package <unpacked Release>
-OutputDirectory <evidence>. Requires an interactive desktop, Python, Docker and
the existing agent2ssh-windows-sshd:local fixture image.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$exe = Join-Path $packageRoot 'Agent2SSHNative.exe'
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$docker = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
$run = [Guid]::NewGuid().ToString('N').Substring(0, 12)
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "health-review-$run" }
$output = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b7-health-').FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$checks = [Collections.Generic.List[string]]::new()
$processes = [Collections.Generic.List[Diagnostics.Process]]::new()
$fixtures = [Collections.Generic.List[object]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$app = $monitor = $main = $failure = $savedClipboard = $oldClipboard = $null
$peerAlias = 'b7-registered-peer'

function Check($test, [string]$message) { if (!$test) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Wait-Until([scriptblock]$test, [string]$message, [int]$seconds = 20) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $test) { return } }
        catch [Windows.Automation.ElementNotAvailableException], [Net.Http.HttpRequestException],
            [Runtime.InteropServices.ExternalException] {}
        Start-Sleep -Milliseconds 140
    } while ($timer.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Get-Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($port))
    $port
}
function Evidence([string]$name, $value) {
    ConvertTo-Json -InputObject $value -Depth 16 | Set-Content -LiteralPath (Join-Path $output $name) -Encoding utf8
}
function Spawn([string]$file, [string[]]$arguments, $fixture, [switch]$redirect, [switch]$viaRelay) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = if ($fixture) { $packageRoot } else { $temp }
    $start.CreateNoWindow = $redirect.IsPresent
    $start.RedirectStandardInput = $redirect.IsPresent
    $start.RedirectStandardOutput = $redirect.IsPresent
    $start.RedirectStandardError = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if ($fixture) {
        $start.Environment['AGENT2SSH_CONFIG_DIR'] = $fixture.directory
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = if ($viaRelay) { $fixture.relay } else { $fixture.address }
        $start.Environment['HOME'] = $temp
        $start.Environment['USERPROFILE'] = $temp
        $start.Environment['AGENT2SSH_QUIET'] = '1'
        [void]$start.Environment.Remove('COMPLETE')
    }
    $process = [Diagnostics.Process]::Start($start)
    $processes.Add($process)
    $process
}
function Daemon($fixture, [string]$action) {
    $process = Spawn $cli @('daemon', $action) $fixture -redirect
    Check ($process.WaitForExit(25000) -and $process.ExitCode -eq 0) "Isolated daemon $action failed"
}
function Relay($fixture, [string]$op, [hashtable]$argsForRelay = @{}) {
    $json = (@{ op = $op } + $argsForRelay) | ConvertTo-Json -Depth 10 -Compress
    Invoke-RestMethod "http://$($fixture.control)/$op" -Method Post -NoProxy -TimeoutSec 6 -ContentType 'application/json' -Body $json
}
function Read-Api($fixture, [string]$path) {
    $fixture.http.GetStringAsync($path).GetAwaiter().GetResult() | ConvertFrom-Json -Depth 28
}
function New-Fixture([string]$side) {
    $sshPort = Get-Port
    $relayPort = Get-Port
    $controlPort = Get-Port
    $fixture = @{
        directory = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName
        hostAlias = 'b7-shared-host'
        container = "a2s-b7-health-$run-$side"
        address = "127.0.0.1:$(Get-Port)"
        control = "127.0.0.1:$controlPort"
        relay = "127.0.0.1:$relayPort"
        token = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
    }
    $fixtures.Add($fixture)
    $argsSsh = @('run', '--rm', '-i', '--name', $fixture.container, '--publish', "127.0.0.1:${sshPort}:$sshPort",
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0', 'agent2ssh-windows-sshd:local', "$sshPort", '/tmp/fixture-client', 'sftp', $side)
    $sshd = Spawn $docker $argsSsh $null -redirect
    $line = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    Check ($line -eq 'READY fixture') 'Disposable OpenSSH failed to start'
    $key = Join-Path $fixture.directory 'client-key'
    & $docker cp "$($fixture.container):/tmp/fixture-client" $key *> $null
    Check ($LASTEXITCODE -eq 0) 'Cannot access disposable OpenSSH key'
    @{ schema_version = 1; hosts = @(@{ name = $fixture.hostAlias; host = '127.0.0.1'; port = $sshPort;
            user = 'fixture'; key_path = $key }) } | ConvertTo-Json -Depth 5 |
        Set-Content -LiteralPath (Join-Path $fixture.directory 'hosts.json') -Encoding utf8
    Set-Content -LiteralPath (Join-Path $fixture.directory 'daemon.token') -Value $fixture.token -Encoding utf8
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $fixture.http = [Net.Http.HttpClient]::new($handler)
    $fixture.http.BaseAddress = [Uri]"http://$($fixture.address)/"
    $fixture.http.Timeout = [TimeSpan]::FromSeconds(24)
    $fixture.http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $fixture.token)
    $fixture.started = $true
    Daemon $fixture start
    Wait-Until { (Read-Api $fixture 'health').ok } 'Daemon fixture did not report health'
    $argsProxy = @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$relayPort",
        '--upstream', $fixture.address, '--control', "$controlPort", '--semantic-trace')
    $null = Spawn $python $argsProxy $null -redirect
    Wait-Until {
        try { $null = Relay $fixture stats; $true } catch { $false }
    } 'Loopback fixture relay did not start'
    $fixture
}
function Registry-Revision($fixture) {
    $process = Spawn $cli @('daemon', 'registry', 'list') $fixture -redirect
    $json = $process.StandardOutput.ReadToEndAsync()
    Check ($process.WaitForExit(10000) -and $process.ExitCode -eq 0) 'Packaged registry list failed'
    ($json.GetAwaiter().GetResult() | ConvertFrom-Json).snapshot.revision
}
function Ui($root, [string]$id) {
    $root.FindFirst([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::AutomationIdProperty, $id))
}
function Label([string]$id) {
    if ($node = Ui $monitor $id) { $node.Current.Name } else { '' }
}
function Invoke-Ui($root, [string]$id) {
    $ready = @{ peer = $null }
    Wait-Until {
        $node = Ui $root $id
        if (!$node -or !$node.Current.IsEnabled) { return $false }
        $ready.peer = $node.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern)
        $null -ne $ready.peer
    } "Unavailable control $id"
    $ready.peer.Invoke()
}
function Toggle([string]$id) {
    Wait-Until { ($node = Ui $monitor $id) -and $node.Current.IsEnabled } "Unavailable toggle $id"
    (Ui $monitor $id).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
}
function Choose([string]$id, [string]$name) {
    $picker = @{ element = $null; expand = $null }
    Wait-Until {
        $node = Ui $monitor $id
        $pattern = $null
        if (!$node -or !$node.Current.IsEnabled -or $node.Current.IsOffscreen -or
            !$node.TryGetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$pattern)) { return $false }
        $picker.element = $node
        $picker.expand = $pattern
        return $true
    } "Unavailable selector $id"
    $combo = $picker.element
    $expand = $picker.expand
    $expand.Expand()
    $prop = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $name)
    $choice = @{ item = $null }
    Wait-Until {
        $choice.item = $combo.FindFirst([Windows.Automation.TreeScope]::Descendants, $prop)
        if (!$choice.item) { $choice.item = $monitor.FindFirst([Windows.Automation.TreeScope]::Descendants, $prop) }
        $null -ne $choice.item
    } "Unavailable combo option $name"
    $choice.item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    if ($expand.Current.ExpandCollapseState -eq [Windows.Automation.ExpandCollapseState]::Expanded) { $expand.Collapse() }
}
function Top-Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,
        [Windows.Automation.Condition]::TrueCondition)
}
function Set-Value([string]$id, [string]$value) {
    Wait-Until {
        $node = Ui $monitor $id
        $edit = $null
        if (!$node -or !$node.Current.IsEnabled -or
            !$node.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$edit) -or
            $edit.Current.IsReadOnly) { return $false }
        if ($edit.Current.Value -cne $value) { $edit.SetValue($value) }
        $edit.Current.Value -ceq $value
    } "Unable to enter $id after service switch"
}
function Collection-Posts($fixture) {
    @((Relay $fixture stats).requests | Where-Object { $_.method -eq 'POST' -and $_.path -match '/health-snapshot$' })
}
function Snapshot-Gets($fixture) {
    @((Relay $fixture stats).requests | Where-Object { $_.method -eq 'GET' -and $_.path -match '/health-snapshot$' })
}
function Logins($fixture) {
    $logins = (& $docker exec $fixture.container bash /tmp/a2s-sftp-login-count | Out-String).Trim()
    Check ($LASTEXITCODE -eq 0 -and $logins -match '^\d+$') 'Cannot read OpenSSH fixture login count'
    [int]$logins
}
function Select-Targets([string]$query) {
    if ((Ui $monitor HealthCollectionClear).Current.IsEnabled) { Invoke-Ui $monitor HealthCollectionClear }
    Set-Value HealthCollectionSearch $query
    Invoke-Ui $monitor HealthCollectionSelectAll
}
function Preview-Collection {
    Invoke-Ui $monitor HealthCollectionPreview
    Wait-Until { (Label HealthCollectionConfirmation) -like '*确认通过*' } 'The reviewed SSH targets were missing'
}
function Write-Hosts($fixture, $value) {
    $value | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $fixture.directory 'hosts.json') -Encoding utf8
}

try {
    Check ((Test-Path -LiteralPath $exe) -and (Test-Path -LiteralPath $cli)) 'Incomplete Windows release package'
    $local = New-Fixture a
    $peer = New-Fixture b
    $registration = @"
[[remotes]]
alias = "$peerAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"
"@
    $registryFile = Join-Path $local.directory 'remotes.toml'
    Set-Content -LiteralPath $registryFile -Value $registration -Encoding utf8
    $registry = Registry-Revision $local
    $instance = (Read-Api $peer 'health').instance_id
    $route = "remote-workflow/$peerAlias/$registry/$instance"

    # This socket holds the handshake open to test a deadline without adding a third sshd.
    $silentPort = Get-Port
    $silentCode = @'
import socketserver, sys, time
class Silent(socketserver.BaseRequestHandler):
    def handle(self):
        time.sleep(20)
with socketserver.ThreadingTCPServer(('127.0.0.1', int(sys.argv[1])), Silent) as server:
    print('READY', flush=True)
    server.serve_forever()
'@
    $silent = Spawn $python @('-u', '-c', $silentCode, "$silentPort") $null -redirect
    Check ($silent.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(10)).GetAwaiter().GetResult() -eq 'READY') 'No silent SSH fixture'
    $hostsFile = Join-Path $local.directory 'hosts.json'
    $localConfig = Get-Content -LiteralPath $hostsFile -Raw | ConvertFrom-Json -AsHashtable
    $primary = $localConfig.hosts[0]
    $localConfig.hosts = @($primary, ($primary + @{ tags = @('unused') }))
    $localConfig.hosts[1].name = 'b7-bad-login'
    $localConfig.hosts[1].user = 'b7-user-does-not-exist'
    $localConfig.hosts += @(@{ name = 'b7-silent-host'; host = '127.0.0.1'; port = $silentPort;
        user = $primary.user; key_path = $primary.key_path })
    Write-Hosts $local $localConfig

    $initialLocal = Logins $local
    $initialPeer = Logins $peer
    $app = Spawn $exe @() $local -viaRelay
    Wait-Until {
        $app.Refresh()
        if ($app.HasExited) { throw 'Candidate process exited before showing WinUI' }
        $app.MainWindowHandle -ne [IntPtr]::Zero
    } 'Candidate did not open WinUI'
    $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    Invoke-Ui $main ManagementTab
    Wait-Until { $null -ne (Ui $main ManagementTabs) } 'Missing management tabs'
    $diagnostics = (Ui $main ManagementTabs).FindAll([Windows.Automation.TreeScope]::Children,
        [Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -like '*诊断*' } | Select-Object -First 1
    Check ($null -ne $diagnostics) 'Missing existing diagnostics entry'
    $diagnostics.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Invoke-Ui $main DiagnosticsServiceMonitor
    $found = @{ window = $null }
    Wait-Until {
        $found.window = Top-Windows | Where-Object {
            $_.Current.ProcessId -eq $app.Id -and $_.Current.Name -eq '服务监控 — Agent2SSH'
        } | Select-Object -First 1
        $null -ne $found.window
    } 'Diagnostics did not open the service monitor'
    $monitor = $found.window
    Toggle ServiceMonitorAutoRefresh
    Choose ServiceMonitorSection '健康快照'
    Wait-Until { (Label HealthSnapshotResults) -eq '暂无已保存的健康快照' -and @(Snapshot-Gets $local).Count -gt 0 } 'Snapshot GET did not show an empty response'
    Check (!(Ui $monitor HealthCollectionPreview).Current.IsEnabled) 'Empty selection allowed preview'
    Select-Targets 'shared-host'
    Set-Value HealthCollectionTimeout '121'
    # TextChanged runs after the UI Automation value provider returns.
    Wait-Until {
        $field = Ui $monitor HealthCollectionTimeout
        $previewButton = Ui $monitor HealthCollectionPreview
        $field -and $previewButton -and !$previewButton.Current.IsEnabled -and
            $field.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value -ceq '121'
    } 'Out of range timeout allowed preview'
    Set-Value HealthCollectionTimeout '10'
    Preview-Collection
    Invoke-Ui $monitor HealthCollectionCancel
    Invoke-Ui $monitor HealthSnapshotRefresh
    Choose ServiceMonitorSection '诊断'
    Check ((Label HealthDoctorStatus) -like '*使用随包 CLI*' -and !(Label HealthDoctorResults)) 'Doctor ran automatically'
    Choose ServiceMonitorSection '指标趋势'
    Invoke-Ui $monitor ServiceMonitorRefresh
    Choose ServiceMonitorSection '健康快照'
    Toggle ServiceMonitorAutoRefresh
    $readCount = @(Snapshot-Gets $local).Count
    Wait-Until { @(Snapshot-Gets $local).Count -gt $readCount } 'Automatic readback did not refresh the saved snapshot' 24
    Toggle ServiceMonitorAutoRefresh
    Check (@(Collection-Posts $local).Count -eq 0 -and @(Collection-Posts $peer).Count -eq 0 -and
        (Logins $local) -eq $initialLocal -and (Logins $peer) -eq $initialPeer) 'Opening, refreshing, previewing or cancelling caused SSH activity'
    Pass 'Empty selection, timeout bounds, preview and cancel, page switches and automatic refresh made zero collection POSTs and zero SSH logins'

    Select-Targets 'shared-host'
    Preview-Collection
    Check ((Label HealthCollectionConfirmation) -like '*本机 daemon*1 台*' -and (Label HealthCollectionConfirmation) -notlike '*b7-bad-login*') 'Confirm did not freeze just the selected host'
    Invoke-Ui $monitor HealthCollectionConfirm
    Wait-Until { (Label HealthCollectionResults) -like '*本次采集*可达 1*' } 'Local result did not render'
    $saved = Read-Api $local 'health-snapshot'
    Check (@(Collection-Posts $local).Count -eq 1 -and @(Collection-Posts $peer).Count -eq 0 -and
        (Logins $local) -eq ($initialLocal + 1) -and (Logins $peer) -eq $initialPeer -and
        @($saved.hosts).Count -eq 1 -and $saved.hosts[0].host -eq 'b7-shared-host' -and $saved.hosts[0].reachable) 'Local collection touched the wrong targets'
    Pass 'Single confirmed local POST collected exactly one SSH target and did not log in to the identically named peer'

    # The plan preview must be refused if the route changes before confirmation.
    Preview-Collection
    $originalPort = $primary.port
    $primary.port = $silentPort
    Write-Hosts $local $localConfig
    Invoke-Ui $monitor HealthCollectionConfirm
    Wait-Until { (Label HealthCollectionStatus) -like '采集未派发*SSH 路由已变化*' } 'Changed route was not refused at confirmation'
    Check (@(Collection-Posts $local).Count -eq 1 -and (Logins $local) -eq ($initialLocal + 1)) 'Changed plan was dispatched'
    $primary.port = $originalPort
    Write-Hosts $local $localConfig
    Invoke-Ui $monitor HealthCollectionReloadBinding
    Set-Value HealthCollectionTimeout '1'
    Select-Targets 'b7-'
    Preview-Collection
    Check ((Label HealthCollectionConfirmation) -like '*3 台*') 'Select all did not include all three visible targets'
    Invoke-Ui $monitor HealthCollectionConfirm
    Wait-Until { (Label HealthCollectionResults) -like '*本次采集*可达 1*不可达 1*超时 1*' } 'Partial failure or timeout was not distinguished' 26
    $saved = Read-Api $local 'health-snapshot'
    Check (@($saved.hosts).Count -eq 3 -and @($saved.hosts | Where-Object reachable).Count -eq 1) 'Real saved results lost success or failures'
    $saved.collected_at = [DateTimeOffset]::UtcNow.AddMinutes(-30).ToString('o')
    Evidence 'local-result.json' @{ route_count = @($saved.hosts).Count; passed_count = @($saved.hosts | Where-Object reachable).Count;
        timeout_count = 1; post_count = @(Collection-Posts $local).Count }
    $saved | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $local.directory 'health_snapshot.json') -Encoding utf8
    Invoke-Ui $monitor HealthSnapshotRefresh
    Wait-Until { (Label HealthSnapshotResults) -like '*已保存快照*过期快照*' } 'Older saved snapshot was not marked stale'
    Pass 'Route change refused before POST, partial failure and timeout came from real probes, and an aged saved snapshot was marked stale'

    # Forward the peer POST, then delay only its reply to the UI.
    $delayPath = "/$route/health-snapshot"
    $null = Relay $local set @{ rules = @{ $delayPath = @{ mode = 'delay'; method = 'POST'; exact = $true; seconds = 5; times = 1 } } }
    Choose HealthCollectionService $peerAlias
    Select-Targets 'shared-host'
    Set-Value HealthCollectionTimeout '10'
    Preview-Collection
    Invoke-Ui $monitor HealthCollectionConfirm
    Wait-Until { @((Collection-Posts $local) | Where-Object mode -eq 'delay').Count -eq 1 } 'Bound peer collection never started'
    Choose HealthCollectionService '本机 daemon'
    Wait-Until { (Label HealthSnapshotResults) -like '*已保存快照*过期快照*' -and (Logins $peer) -eq ($initialPeer + 1) } 'Switch did not read local data or peer did not connect'
    Start-Sleep -Seconds 6
    Check (!(Label HealthCollectionResults) -and (Label HealthSnapshotResults) -like '*过期快照*') 'Delayed peer collection overwrote the local view'
    Choose HealthCollectionService $peerAlias
    Wait-Until { (Label HealthSnapshotResults) -like '*已保存快照*可达 1*' } 'Peer readback did not load its saved result'
    Check (@(Collection-Posts $peer).Count -eq 1 -and (Logins $local) -eq ($initialLocal + 2)) 'Peer selection issued duplicate or local SSH probes'
    Pass 'Bound remote selection reached the correct second OpenSSH server and its delayed reply could not overwrite the local view'

    Choose ServiceMonitorSection '诊断'
    $oldClipboard = [Windows.Forms.Clipboard]::GetDataObject()
    Set-Content -LiteralPath $hostsFile -Value 'invalid json for isolated doctor fixture' -Encoding utf8
    try {
        Invoke-Ui $monitor HealthDoctorRun
        Wait-Until { (Label HealthDoctorStatus) -like '*失败 1*' -and (Label HealthDoctorResults) -like '*hosts.json*invalid JSON*' } 'Doctor failed to show its real invalid config reason'
        Invoke-Ui $monitor HealthDoctorCopy
        Wait-Until { (Label HealthDoctorStatus) -eq '已复制脱敏诊断摘要' } 'Doctor did not copy its summary'
        $savedClipboard = [Windows.Forms.Clipboard]::GetText()
        foreach ($private in $local.token, $peer.token, $local.address, $peer.address, $local.relay, $peer.relay,
            $peerAlias, $local.hostAlias, $temp, $registry, $instance, 'invalid JSON') {
            Check (!$savedClipboard.Contains($private, [StringComparison]::OrdinalIgnoreCase)) 'Copied doctor summary contains fixture details'
        }
        $summary = $savedClipboard | ConvertFrom-Json
        Check (@($summary.checks | Where-Object { $_.id -eq 'hosts_config' -and $_.status -eq 'fail' }).Count -eq 1) 'Summary lacks the failed doctor check'
        Evidence 'doctor-summary.json' $summary
    } finally { Write-Hosts $local $localConfig }
    Pass 'Explicit packaged doctor shows real check failure reasons and copies only redacted check IDs and statuses'

    $null = Relay $local set @{ rules = @{ $delayPath = @{ mode = 'drop'; method = 'POST'; exact = $true; times = 1 } } }
    Choose ServiceMonitorSection '健康快照'
    Select-Targets 'shared-host'
    Preview-Collection
    Invoke-Ui $monitor HealthCollectionConfirm
    Wait-Until { (Label HealthCollectionStatus) -like '无法确认采集结果*' } 'Lost reply did not show unknown outcome'
    $beforeReadback = @(Snapshot-Gets $peer).Count
    Invoke-Ui $monitor HealthSnapshotRefresh
    Wait-Until { @(Snapshot-Gets $peer).Count -gt $beforeReadback -and (Label HealthSnapshotResults) -like '*可达 1*' } 'Unknown result could not be read back'
    Check (!(Ui $monitor HealthCollectionPreview).Current.IsEnabled -and @(Collection-Posts $local).Count -eq 4 -and
        @(Collection-Posts $peer).Count -eq 2 -and (Logins $peer) -eq ($initialPeer + 2) -and (Logins $local) -eq ($initialLocal + 2)) 'Unknown result was replayed or sent to a second target'
    Evidence 'readback.json' @{ local_posts = @(Collection-Posts $local).Count; peer_posts = @(Collection-Posts $peer).Count;
        local_logins = (Logins $local) - $initialLocal; peer_logins = (Logins $peer) - $initialPeer;
        local_snapshot_reads = @(Snapshot-Gets $local).Count; peer_snapshot_reads = @(Snapshot-Gets $peer).Count;
        delayed_peer_reply = 1; dropped_peer_reply = 1 }
    Pass 'Dropped POST reply left an unknown outcome and only GET readback followed it'
} catch {
    $failure = $_
    Write-Host "FAIL $($_.Exception.Message)"
    if ($monitor -and !$app.HasExited) {
        try { Write-Host "Last collection state: $(Label HealthCollectionStatus)" } catch {}
        try {
            $report = Read-Api $local 'health-snapshot'
            $report.hosts | Select-Object host, reachable, error | Format-Table | Out-String | Write-Host
            Write-Host "Rendered summary: $(((Label HealthCollectionResults) -split '\n')[0..1] -join ' ')"
        } catch {}
    }
} finally {
    try {
        if ($savedClipboard -and [Windows.Forms.Clipboard]::GetText() -ceq $savedClipboard) {
            if ($oldClipboard) { [Windows.Forms.Clipboard]::SetDataObject($oldClipboard, $true) }
            else { [Windows.Forms.Clipboard]::Clear() }
        }
    } catch { Write-Host 'Clipboard restore unavailable' }
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    foreach ($fixture in $fixtures) {
        if ($fixture.started) { try { Daemon $fixture stop } catch { Write-Host 'Isolated daemon cleanup failed' } }
        if ($fixture.http) { $fixture.http.Dispose() }
        & $docker rm -f $fixture.container *> $null
    }
    foreach ($process in $processes) {
        if (!$process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
        $process.Dispose()
    }
    $resolved = [IO.Path]::GetFullPath($temp)
    if ($resolved.StartsWith([IO.Path]::GetFullPath([IO.Path]::GetTempPath()), [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved).StartsWith('a2s-b7-health-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    Evidence 'result.json' @{ results = @($checks.ToArray()); failure = if ($failure) { $failure.Exception.Message } else { $null } }
}
if ($failure) { throw $failure }
