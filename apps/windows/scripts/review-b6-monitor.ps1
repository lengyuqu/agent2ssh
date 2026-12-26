#requires -Version 7.3
<#
Run with pwsh -STA -File review-b6-monitor.ps1 -Package <unpacked Release>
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
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "monitor-review-$run" }
$output = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b6-monitor-').FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$checks = [Collections.Generic.List[string]]::new()
$processes = [Collections.Generic.List[Diagnostics.Process]]::new()
$fixtures = [Collections.Generic.List[object]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$app = $monitor = $main = $failure = $savedClipboard = $oldClipboard = $null
$peerAlias = 'b6-registered-peer'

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
function Seed($fixture, [string]$command, [int]$expected) {
    $json = @{ host = $fixture.hostAlias; command = $command; source = 'native'; timeout_secs = 20 } | ConvertTo-Json -Compress
    $content = [Net.Http.StringContent]::new($json, [Text.Encoding]::UTF8, 'application/json')
    try {
        $response = $fixture.http.PostAsync('exec', $content).GetAwaiter().GetResult()
        try {
            Check $response.IsSuccessStatusCode 'Real SSH fixture exec could not reach its target'
            $result = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() | ConvertFrom-Json
            Check ($result.exit_code -eq $expected -and ($expected -ne 0 -or $result.stdout -like 'B6_MONITOR_*')) 'Wrong real SSH outcome'
        } finally { $response.Dispose() }
    } finally { $content.Dispose() }
}
function New-Fixture([string]$side) {
    $sshPort = Get-Port
    $relayPort = Get-Port
    $controlPort = Get-Port
    $fixture = @{
        directory = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName
        hostAlias = "b6-host-$side"
        container = "a2s-b6-monitor-$run-$side"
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
    Wait-Until { ($node = Ui $root $id) -and $node.Current.IsEnabled } "Unavailable control $id"
    (Ui $root $id).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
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
# A native file picker hosted by WinUI can expose the filename as a Pane
# instead of an Edit peer. Only operate on the monitor's matching Save As.
Add-Type -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
using System.Text.RegularExpressions;
public static class B6MonitorPicker {
    [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr h, uint flags);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] static extern IntPtr GetDlgItem(IntPtr h, int id);
    [DllImport("user32.dll")] static extern bool IsWindowEnabled(IntPtr h);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet=CharSet.Unicode, EntryPoint="SendMessageTimeoutW")]
    static extern IntPtr Send(IntPtr h, uint m, IntPtr w, StringBuilder l, uint f, uint timeout, out IntPtr result);
    [DllImport("user32.dll", CharSet=CharSet.Unicode, EntryPoint="SendMessageTimeoutW")]
    static extern IntPtr SendText(IntPtr h, uint m, IntPtr w, string l, uint f, uint timeout, out IntPtr result);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
    static string Class(IntPtr h) {
        var s=new StringBuilder(128); GetClassName(h,s,s.Capacity); return s.ToString();
    }
    static string Read(IntPtr h) {
        var s=new StringBuilder(1024);
        return Send(h,0xD,(IntPtr)s.Capacity,s,2,1500,out _) == IntPtr.Zero ? "" : s.ToString();
    }
    public static bool Submit(IntPtr field, uint owner, string path) {
        var dialog=GetAncestor(field,2);
        GetWindowThreadProcessId(dialog,out uint pid);
        var button=GetDlgItem(dialog,1);
        if(pid!=owner || Class(field)!="Edit" || Class(dialog)!="#32770" || Class(button)!="Button" ||
           !IsWindowEnabled(dialog) || !IsWindowEnabled(field) ||
           !Regex.IsMatch(Read(field),@"^agent2ssh-monitor-\d{8}-\d{6}(\.json)?$"))return false;
        if(SendText(field,0xC,IntPtr.Zero,path,2,1500,out _) == IntPtr.Zero || Read(field)!=path)
            throw new InvalidOperationException("Could not verify the fixture save destination");
        if(!IsWindowEnabled(button) || !PostMessage(button,0xF5,IntPtr.Zero,IntPtr.Zero))
            throw new InvalidOperationException("Could not invoke Save");
        return true;
    }
}
'@
function Save-Summary([string]$destination) {
    $result = @{ field = $null; dialog = $null }
    $edit = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,
        [Windows.Automation.ControlType]::Edit)
    Wait-Until {
        # The last directory may belong to a completed disposable test. Only
        # dismiss a location warning nested in this monitor's own dialog.
        foreach ($name in '位置不可用','Location is not available') {
            $warning = $monitor.FindFirst([Windows.Automation.TreeScope]::Descendants,
                [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $name))
            if ($warning -and $warning.Current.ClassName -eq '#32770' -and $warning.Current.IsEnabled) {
                $warning.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
                Write-Host 'Dismissed location warning owned by test monitor'
                return $false
            }
        }
        $fileId = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty, '1001')
        foreach ($control in $monitor.FindAll([Windows.Automation.TreeScope]::Descendants, $fileId)) {
            if ($control.Current.ClassName -eq 'Edit' -and $control.Current.IsEnabled -and
                [B6MonitorPicker]::Submit([IntPtr]$control.Current.NativeWindowHandle, $app.Id, $destination)) {
                $result.submitted = $true
                return $true
            }
        }
        foreach ($candidate in @($monitor, $main) + @(Top-Windows | Where-Object {
            $_.Current.ClassName -eq '#32770' -or $_.Current.ProcessId -eq $app.Id -or $_.Current.Name -in 'Save As', '另存为', '保存文件'
        })) {
            foreach ($field in $candidate.FindAll([Windows.Automation.TreeScope]::Descendants, $edit)) {
                $value = $null
                if (!$field.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$value) -or
                    $value.Current.IsReadOnly -or !$field.Current.IsEnabled) { continue }
                if ($value.Current.Value -notmatch '^agent2ssh-monitor-\d{8}-\d{6}(\.json)?$') { continue }
                $parent = $field
                while ($parent -and $parent.Current.ClassName -ne '#32770') {
                    $parent = [Windows.Automation.TreeWalker]::RawViewWalker.GetParent($parent)
                }
                if (!$parent) { continue }
                $value.SetValue($destination)
                $result.field = $field
                $result.dialog = $parent
                return $true
            }
        }
        $false
    } 'Monitor Save As dialog did not expose the expected JSON filename'
    if ($result.submitted) { return }
    $save = $result.dialog.FindFirst([Windows.Automation.TreeScope]::Descendants,
        [Windows.Automation.AndCondition]::new(
            [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty, [Windows.Automation.ControlType]::Button),
            [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty, '1')))
    if ($save) { $save.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
    else { $result.field.SetFocus(); [Windows.Forms.SendKeys]::SendWait('{ENTER}') }
}
function Monitor-Reads {
    @((Relay $local stats).requests | Where-Object { $_.method -eq 'GET' -and $_.path -match '/metrics(?:/trend\?|$)' })
}
function State($fixture) {
    $logins = (& $docker exec $fixture.container bash /tmp/a2s-sftp-login-count | Out-String).Trim()
    Check ($LASTEXITCODE -eq 0 -and $logins -match '^\d+$') 'Cannot read fixture SSH login count'
    @{
        logins = [int]$logins
        audit = @(Read-Api $fixture 'audit?limit=100' | ForEach-Object id | Sort-Object)
        approvals = @(Read-Api $fixture 'approvals' | ForEach-Object { "$($_.id) $($_.status)" } | Sort-Object)
        sessions = @((Read-Api $fixture 'sessions/usage').sessions | ForEach-Object id | Sort-Object)
        instance = (Read-Api $fixture 'health').instance_id
    }
}
function Verify-Redacted([string]$body) {
    foreach ($private in $local.token, $peer.token, $local.address, $peer.address, $local.relay, $peer.relay,
        $peerAlias, $local.hostAlias, $peer.hostAlias, $temp, $registry, $instance) {
        Check (!$body.Contains($private, [StringComparison]::OrdinalIgnoreCase)) 'Summary contains fixture identity or credential'
    }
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
    Seed $local 'printf B6_MONITOR_A' 0
    Seed $local 'false' 1
    $localHealth = Read-Api $local 'health'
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
    Wait-Until {
        (Label ServiceMonitorProcessLocal) -like "*PID $($localHealth.pid) ·*" -and (Label ServiceMonitorCountersLocal) -like '*执行 2 ·*'
    } 'Local counters did not match the real OpenSSH fixture'
    Toggle ServiceMonitorAutoRefresh
    Toggle ServiceMonitorSelectRemote0
    Wait-Until { (Label ServiceMonitorCountersRemote0) -like '*执行 0 ·*' } 'Empty peer returned local or fabricated counters'
    Choose ServiceMonitorSection '指标趋势'
    Wait-Until { (Label ServiceMonitorTrendRemote0) -eq '此时间窗口没有执行样本' } 'Empty peer trend state was missing'
    Pass 'Diagnostics entry, local process and SSH counters, remote comparison, and real empty trend'

    Seed $peer 'printf B6_MONITOR_B1' 0
    Seed $peer 'printf B6_MONITOR_B2' 0
    Seed $peer 'false' 1
    $before = @{ local = State $local; peer = State $peer }
    $bound = Read-Api $local "$route/metrics"
    $metricsLocal = Read-Api $local 'metrics'
    $metricsPeer = Read-Api $peer 'metrics'
    Check ($bound.exec_total -eq $metricsPeer.exec_total -and $metricsPeer.exec_total -ne $metricsLocal.exec_total) 'Bound metrics differ from real peer'
    Choose ServiceMonitorPeriod '过去 7 天'
    Choose ServiceMonitorGranularity '按天（UTC）'
    $trendLocal = Read-Api $local 'metrics/trend?period=7d'
    $trendPeer = Read-Api $peer 'metrics/trend?period=7d'
    Wait-Until {
        (Label ServiceMonitorTrendLocal) -like "执行 $($trendLocal.total_executions) · 成功 $($trendLocal.success_count) · 失败 $($trendLocal.failure_count)*" -and
        (Label ServiceMonitorTrendRemote0) -like "执行 $($trendPeer.total_executions) · 成功 $($trendPeer.success_count) · 失败 $($trendPeer.failure_count)*"
    } 'The two trend summaries did not match the real trend endpoints'
    Check ($null -ne (Ui $monitor ServiceMonitorDetailsLocal)) 'Local bucket detail missing'
    Check ((Label ServiceMonitorAxisLocal) -like '*每格 24 小时*') 'Chart did not use daily buckets'

    $oldClipboard = [Windows.Forms.Clipboard]::GetDataObject()
    $file = Join-Path $temp 'redacted-summary.json'
    Invoke-Ui $monitor ServiceMonitorCopy
    Wait-Until { (Label ServiceMonitorOperation) -eq '已复制脱敏摘要' } 'Monitor did not copy summary'
    $savedClipboard = [Windows.Forms.Clipboard]::GetText()
    Verify-Redacted $savedClipboard
    Invoke-Ui $monitor ServiceMonitorExport
    Save-Summary $file
    Wait-Until { (Label ServiceMonitorOperation) -eq '已导出脱敏摘要' -and (Test-Path -LiteralPath $file) } 'Monitor did not persist summary'
    $body = Get-Content -LiteralPath $file -Raw
    Verify-Redacted $body
    $summary = $body | ConvertFrom-Json
    $copied = $savedClipboard | ConvertFrom-Json
    Check ($summary.period -eq '7d' -and $summary.granularity -eq 'daily' -and $summary.services.Count -eq 2 -and
        $summary.services[0].local -and !$summary.services[1].local) 'Export did not preserve displayed window and service identities'
    foreach ($pair in @(@{ sample = $summary.services[0]; current = $metricsLocal; trend = $trendLocal },
            @{ sample = $summary.services[1]; current = $metricsPeer; trend = $trendPeer })) {
        Check ($pair.sample.counters.exec_total -eq $pair.current.exec_total -and
            $pair.sample.counters.approvals_total -eq $pair.current.approvals_total -and
            $pair.sample.counters.ssh_auto_reuse.established -eq $pair.current.ssh_auto_reuse.established -and
            $pair.sample.trend.total_executions -eq $pair.trend.total_executions -and
            ($pair.sample.trend.timeline | Measure-Object -Property count -Sum).Sum -eq $pair.trend.total_executions -and
            ($pair.sample.trend.timeline | Measure-Object -Property failures -Sum).Sum -eq $pair.trend.failure_count) 'Export counters or UTC rollup differ from real API'
    }
    Check (($copied.services | ConvertTo-Json -Depth 16 -Compress) -ceq
        ($summary.services | ConvertTo-Json -Depth 16 -Compress)) 'Clipboard and file contain different monitor samples'
    Evidence 'redacted-summary.json' $summary
    Pass 'Real local and bound remote trends, chart and daily detail, numeric clipboard and file exports'

    $null = Relay $peer set @{ rules = @{ '/metrics/trend' = @{ mode = 'respond'; method = 'GET'; status = 404 } } }
    Invoke-Ui $monitor ServiceMonitorRefresh
    Wait-Until {
        (Label ServiceMonitorTrendRemote0) -eq '当前版本不支持此读取' -and (Label ServiceMonitorTrendLocal) -like '执行 *'
    } 'Unavailable trend route was not shown separately'
    $null = Relay $peer clear
    $null = Relay $peer upstream @{ upstream = "127.0.0.1:$(Get-Port)" }
    Invoke-Ui $monitor ServiceMonitorRefresh
    Wait-Until {
        (Label ServiceMonitorStatusRemote0) -like '*离线*过期快照*' -and (Label ServiceMonitorStatusLocal) -like '进程在线*'
    } 'Unavailable remote did not retain a separately labelled stale sample'
    $null = Relay $peer upstream @{ upstream = $peer.address }
    Invoke-Ui $monitor ServiceMonitorRefresh
    Wait-Until {
        (Label ServiceMonitorStatusRemote0) -like '进程在线*' -and (Label ServiceMonitorTrendRemote0) -like "执行 $($trendPeer.total_executions) ·*"
    } 'Returning peer with the same instance did not recover'
    Pass 'Independent old route, peer outage, stale state and same-instance recovery'

    $after = @{ local = State $local; peer = State $peer }
    foreach ($side in 'local', 'peer') {
        foreach ($key in 'logins', 'audit', 'approvals', 'sessions', 'instance') {
            Check (($before[$side][$key] | ConvertTo-Json -Compress) -ceq ($after[$side][$key] | ConvertTo-Json -Compress)) "Monitor changed $side fixture $key"
        }
    }
    $trace = @((Relay $local stats).requests)
    Check (@($trace | Where-Object {
        ($_.method -notin 'GET', 'HEAD' -and !($_.method -eq 'POST' -and $_.path -eq '/remote-workflow/bind')) -or
        $_.semantic -eq 'websocket'
    }).Count -eq 0) 'Monitor issued a write or opened a terminal'
    Evidence 'read-only.json' @{ local_logins = $after.local.logins; remote_logins = $after.peer.logins;
        local_audit_count = $after.local.audit.Count; remote_audit_count = $after.peer.audit.Count;
        read_count = @(Monitor-Reads).Count; bind_count = @($trace | Where-Object path -eq '/remote-workflow/bind').Count }
    Pass 'No execution, approval, terminal, new SSH login or mutating API request during monitoring'

    $delayPath = "/$route/metrics/trend"
    $null = Relay $local set @{ rules = @{ $delayPath = @{ mode = 'delay'; method = 'GET'; exact = $true; seconds = 5; times = 1 } } }
    Choose ServiceMonitorPeriod '过去 24 小时'
    Wait-Until { @(Monitor-Reads | Where-Object { $_.mode -eq 'delay' -and $_.path -like '*period=24h' }).Count -eq 1 } 'Delayed trend read never started'
    Toggle ServiceMonitorSelectRemote0
    Choose ServiceMonitorPeriod '过去 30 天'
    Start-Sleep -Seconds 6
    Check ((Label ServiceMonitorTrendRemote0) -eq '' -and (Label ServiceMonitorTrendLocal) -like '执行 *') 'Delayed reply repopulated an old selection or period'
    Toggle ServiceMonitorSelectRemote0
    Wait-Until { (Label ServiceMonitorTrendRemote0) -like '执行 *' } 'Reopened peer did not load a fresh sample'
    Toggle ServiceMonitorAutoRefresh
    $reads = @(Monitor-Reads).Count
    Wait-Until { @(Monitor-Reads).Count -gt $reads } 'Visible auto-refresh did not run' 22
    $win = $monitor.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern)
    $win.SetWindowVisualState([Windows.Automation.WindowVisualState]::Minimized)
    Start-Sleep -Seconds 2
    $reads = @(Monitor-Reads).Count
    Start-Sleep -Seconds 17
    Check (@(Monitor-Reads).Count -eq $reads) 'Minimized monitor continued reading'
    $win.SetWindowVisualState([Windows.Automation.WindowVisualState]::Normal)
    Wait-Until { @(Monitor-Reads).Count -gt $reads } 'Restored monitor did not resume reading'
    Toggle ServiceMonitorAutoRefresh
    Pass 'Delayed reply discarded after selection change, visible refresh, and minimize/restore lifecycle'

    Daemon $peer stop
    Daemon $peer start
    Check ((Read-Api $peer 'health').instance_id -ne $instance) 'Fixture did not restart the peer'
    Invoke-Ui $monitor ServiceMonitorRefresh
    Wait-Until { (Label ServiceMonitorStatusRemote0) -like '服务实例或登记已变化*过期快照*' } 'Restart silently substituted a different instance'
    Toggle ServiceMonitorSelectRemote0
    Toggle ServiceMonitorSelectRemote0
    Wait-Until { (Label ServiceMonitorStatusRemote0) -like '进程在线*检测到计数重置*' } 'Explicit reselection did not identify the counter reset'
    Set-Content -LiteralPath $registryFile -Value ($registration + [Environment]::NewLine + '# new registry revision') -Encoding utf8
    Invoke-Ui $monitor ServiceMonitorReloadServices
    Wait-Until { (Label ServiceMonitorRegistryStatus) -like '登记已变化*' -and
        (Label ServiceMonitorStatusRemote0) -like '服务实例或登记已变化*' } 'Changed registry still looked like an active selection'
    $win.Close()
    Start-Sleep -Seconds 2
    Check ((Read-Api $local 'health').instance_id -eq $before.local.instance) 'Closing the monitor stopped the shared daemon'
    $reads = @(Monitor-Reads).Count
    Start-Sleep -Seconds 17
    Check (@(Monitor-Reads).Count -eq $reads) 'Closed monitor continued reading'
    Pass 'Remote instance restart and counter reset, registry revision invalidation, and closing leaves daemon running'
} catch {
    $failure = $_
    Write-Host "FAIL $($_.Exception.Message)"
    if ($monitor -and !$app.HasExited) {
        try { Write-Host "Last operation: $(Label ServiceMonitorOperation)" } catch {}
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
        [IO.Path]::GetFileName($resolved).StartsWith('a2s-b6-monitor-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    Evidence 'result.json' @{ results = @($checks.ToArray()); failure = if ($failure) { $failure.Exception.Message } else { $null } }
}
if ($failure) { throw $failure }
