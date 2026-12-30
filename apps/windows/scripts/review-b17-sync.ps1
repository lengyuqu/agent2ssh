#requires -Version 7.3
<#
.SYNOPSIS
Review registered SSH sync and Doctor with a Windows broker and a disposable WSL peer.
.DESCRIPTION
Set AGENT2SSH_TEST_WSL_DAEMON to the absolute Linux path of the matching daemon.
Run the UI case with pwsh -STA on a test desktop. It uses only UI Automation.
FixtureOnly checks the daemon boundary without opening WinUI.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [string]$FixtureRoot = $PSScriptRoot,
    [switch]$FixtureOnly
)

$ErrorActionPreference = 'Stop'
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$daemonPath = Join-Path $packageRoot 'tools/agent2ssh-daemon.exe'
$cliPath = Join-Path $packageRoot 'tools/agent2ssh.exe'
foreach ($needed in $daemonPath, $cliPath) {
    if (!(Test-Path -LiteralPath $needed -PathType Leaf)) { throw "Package file missing: $needed" }
}
if (!$FixtureOnly) {
    if (!(Test-Path -LiteralPath $appPath -PathType Leaf)) { throw "Package file missing: $appPath" }
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Run with pwsh -STA.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
}
. (Join-Path $FixtureRoot 'b17-linux-fixture.ps1')
. (Join-Path $PSScriptRoot 'registered-selection.ps1')
$pythonPath = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [Guid]::NewGuid().ToString('N').Substring(0,12)
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b17-sync-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b17-sync-').FullName
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$checks = [Collections.Generic.List[string]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$linux = $failure = $window = $app = $null
$peerAlias = 'b17 Linux peer'
$limitedAlias = 'b17 limited'
$hostAlias = 'b17-linux-only'
$localAlias = 'b17-windows-broker-only'

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 26) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if ($value = & $condition) { return $value } }
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException', 'HttpResponseException',
                'HttpRequestException', 'WebException', 'TaskCanceledException', 'MethodInvocationException') { throw }
        }
        Start-Sleep -Milliseconds 110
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
function Evidence([string]$name, $data) {
    $data | ConvertTo-Json -Depth 16 | Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8NoBOM
}
function Launch([string]$file, [string[]]$arguments, $service = $null, [switch]$pipe) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -cne $appPath
    $start.WorkingDirectory = $temp
    $start.RedirectStandardOutput = $start.RedirectStandardError = $pipe.IsPresent
    if ($service) {
        foreach ($key in 'AGENT2SSH_CONFIG_DIR','APPDATA','LOCALAPPDATA') { $start.Environment[$key] = $service.config }
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $service.config 'layout'
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $service.address
        foreach ($key in 'AGENT2SSH_DAEMON_TOKEN','AGENT2SSH_DAEMON_URL','COMPLETE') {
            [void]$start.Environment.Remove($key)
        }
    }
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $child = [Diagnostics.Process]::Start($start)
    $children.Add($child)
    $child
}
function Api($service, [string]$path, [string]$method = 'GET', $body = $null, [switch]$Raw) {
    $headers = @{ Authorization = "Bearer $($service.token)" }
    if ($service.health) { $headers['x-agent2ssh-workflow-instance'] = $service.health.instance_id }
    $request = @{ Uri = "http://$($service.address)$path"; Method = $method; NoProxy = $true; TimeoutSec = 30; Headers = $headers }
    if ($null -ne $body) { $request.ContentType = 'application/json'; $request.Body = ConvertTo-Json $body -Depth 12 -Compress }
    if ($Raw) { return Invoke-WebRequest @request -SkipHttpErrorCheck }
    Invoke-RestMethod @request
}
function Relay([string]$operation, [hashtable]$body = @{}) {
    Invoke-RestMethod "http://127.0.0.1:$control/$operation" -Method POST -NoProxy -TimeoutSec 6 -ContentType 'application/json' `
        -Body (ConvertTo-Json (@{ op = $operation } + $body) -Compress -Depth 12)
}
function Respond([string]$path, [int]$code, $body, [string]$method = 'GET') {
    $null = Relay set @{ rules = @{ $path = @{ mode = 'respond'; method = $method; status = $code;
        body = (ConvertTo-Json $body -Depth 12 -Compress); exact = $true } } }
}
function Writes { @((Relay stats).requests | Where-Object { $_.path -ceq '/ssh-sync/export' -and $_.method -ceq 'POST' }) }
function Assert-Files([string]$expectedSsh, [switch]$Exported) {
    $state = Read-LinuxFixture $linux
    Check ($state.path -ceq "$($linux.home)/.ssh/config.d/agent2ssh.conf" -and $state.ssh_config -ceq $expectedSsh) `
        'The disposable SSH config or Include destination changed unexpectedly.'
    Check ($state.exists -eq $Exported.IsPresent) 'Include file existence mismatch.'
    if ($Exported) {
        Check ($state.content -match '(?m)^Host b17-linux-only$' -and $state.content -notmatch $localAlias -and
            ([regex]::Matches($state.content, '(?m)^Host ')).Count -eq $state.host_count) 'Include contents used an unexpected host inventory.'
    }
    $state
}

function Property([string]$kind, $value) {
    $property = switch ($kind) {
        pid { [Windows.Automation.AutomationElement]::ProcessIdProperty }
        id { [Windows.Automation.AutomationElement]::AutomationIdProperty }
        selectable { [Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $value)
}
function Find($parent, [string]$id) {
    if ($parent) { $parent.FindFirst([Windows.Automation.TreeScope]::Descendants, (Property id $id)) }
}
function Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, (Property pid $app.Id))
}
function Control([string]$id) { Find $window "RegisteredSync$id" }
function Label([string]$id) { (Control $id).Current.Name }
function Invoke-Control($entry) { $entry.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Enabled([string]$id) { (Control $id).Current.IsEnabled }
function Click([string]$id) {
    Invoke-Control (Await { $entry = Control $id; if ($entry -and $entry.Current.IsEnabled) { $entry } } "Sync control $id unavailable.")
}
function Select-Service([string]$name) {
    $box = Await { if (Enabled Service) { Control Service } } 'Service selection is not ready.'
    $expand = $box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    $entry = Await {
        foreach ($parent in @($box) + @(Windows)) {
            foreach ($row in $parent.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true))) {
                if ($row.Current.Name -ceq $name) { return $row }
            }
        }
    } "No registration row $name."
    Select-RegisteredRow $box $entry $expand $name
}
function Dialog([string]$id) {
    Await { Windows | ForEach-Object { Find $_ "RegisteredSync$id" } | Select-Object -First 1 } "Dialog $id did not appear."
}
function Confirm([string]$id, [switch]$Cancel) {
    $dialog = Dialog $id
    $button = if ($Cancel) { 'CloseButton' } else { 'PrimaryButton' }
    Invoke-Control (Await { Find $dialog $button } "Dialog action $button did not appear.")
}
function Open-Sync {
    $script:app = Launch $appPath @() $broker
    $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
    $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    $null = Await { (Get-Content -LiteralPath (Join-Path $broker.config 'app.log') -Tail 100 -ErrorAction SilentlyContinue) -match
        'event stream client connected' } 'WinUI did not connect to the isolated broker.'
    Invoke-Control (Await { Find $main 'TopMenuTools' } 'Main navigation menu unavailable.')
    Expand-ReviewRegisteredMenu $main
    Invoke-Control (Await { Windows | ForEach-Object { Find $_ 'MenuRegisteredSync' } |
        Select-Object -First 1 } 'Registered Sync menu unavailable.')
    $script:window = Await { Windows | Where-Object { Find $_ 'RegisteredSyncService' } |
        Select-Object -First 1 } 'Registered Sync window did not open.'
    $null = Await { (Label Status) -like '*请选择登记服务*' } 'A service was selected without operator input.'
}
function Read-Diff {
    Click Refresh
    $null = Await { (Label Status) -like '*已读取对端 SSH 差异*' -and (Enabled Export) } 'Reviewable difference was not loaded.'
}

try {
    $linux = Start-LinuxFixture -Port (Port)
    $before = Read-LinuxFixture $linux
    Check ($before.original -and $before.ssh_config -and !$before.exists -and $linux.home -clike '/tmp/a2s-isolated-*') 'Invalid Linux fixture state.'
    $broker = @{ config = [IO.Directory]::CreateDirectory((Join-Path $temp 'broker')).FullName; address = "127.0.0.1:$(Port)";
        token = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)) }
    [IO.File]::WriteAllText((Join-Path $broker.config 'daemon.token'), $broker.token)
    @{ schema_version = 1; hosts = @(@{ name = $localAlias; host = '192.0.2.43' }) } | ConvertTo-Json -Depth 6 |
        Set-Content -LiteralPath (Join-Path $broker.config 'hosts.json') -Encoding utf8NoBOM
    $relayPort = Port
    $control = Port
    $null = Launch $pythonPath @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),'--listen',"$relayPort",
        '--upstream',$linux.address,'--control',"$control") -pipe
    $null = Await { Relay stats } 'Peer relay did not start.'
    @"
[[remotes]]
alias = "$peerAlias"
url = "http://127.0.0.1:$relayPort"
token = "$($linux.token)"

[[remotes]]
alias = "$limitedAlias"
url = "http://127.0.0.1:$relayPort"
token = "$($linux.token)"
[remotes.scope]
allowed_hosts = ["$hostAlias"]
"@ | Set-Content -LiteralPath (Join-Path $broker.config 'remotes.toml') -Encoding utf8NoBOM
    $null = Launch $daemonPath @() $broker
    $broker.health = Await { $health = Api $broker '/health'; if ($health.ok) { $health } } 'Windows broker did not start.'
    Check ($broker.health.instance_id -cne $linux.instance -and
        ($broker.health.config_dir -replace '^[\\]{2}\?[\\]', '') -ieq $broker.config) 'Broker identity mismatch.'
    $registry = Launch $cliPath @('daemon','registry','list') $broker -pipe
    $registryOutput = $registry.StandardOutput.ReadToEndAsync()
    Check ($registry.WaitForExit(12000) -and $registry.ExitCode -eq 0 -and $registryOutput.Wait(3000)) 'Could not read isolated registry.'
    $revision = ($registryOutput.GetAwaiter().GetResult() | ConvertFrom-Json).snapshot.revision
    $path = "/remote-workflow/$([uri]::EscapeDataString($peerAlias))/$revision/$($linux.instance)"
    $restricted = "/remote-workflow/$([uri]::EscapeDataString($limitedAlias))/$revision/$($linux.instance)"
    $invalid = "/remote-workflow/$([uri]::EscapeDataString($peerAlias))/$revision/$($broker.health.instance_id)"
    Check ((Api $broker "$restricted/ssh-sync/diff" -Raw).StatusCode -eq 403 -and
        (Api $broker "$restricted/doctor" -Raw).StatusCode -eq 403 -and
        (Api $broker "$invalid/ssh-sync/diff" -Raw).StatusCode -ge 400 -and @(Writes).Count -eq 0) `
        'Scope or peer-instance mismatch did not fail before export.'
    Pass 'Broker rejects restricted settings and a route bound to the wrong instance.'

    if (!$FixtureOnly) {
        $null = Relay reset
        Open-Sync
        Select-Service $limitedAlias
        $null = Await { (Label Status) -like '*缺少完整管理权限*' -and (Label Source) -like "*$limitedAlias*" } 'Restricted selection did not show the authorizing boundary.'
        Check (!(Enabled Export) -and !(Enabled Refresh)) 'Restricted action enabled.'
        Select-Service $peerAlias
        $null = Await { (Label Source) -like "*$($linux.instance)*$($broker.health.instance_id)*" -and (Enabled Refresh) } 'The UI was not bound to both fixture identities.'
        Check (@((Relay stats).requests | Where-Object path -in '/ssh-sync/diff', '/doctor').Count -eq 0) 'Selecting a registration read SSH config or ran Doctor.'
        Check ((Label Include) -like '*~/.ssh/config.d/agent2ssh.conf*' -and (Label Include) -like '*对端服务账户*') `
            'The account-relative Include path did not identify the peer.'
        Read-Diff
        $difference = Label Diff
        Check ($difference -like "*$hostAlias*" -and $difference -like '*192.0.2.41*192.0.2.42*' -and
            $difference -like '*local-untouched*' -and $difference -notlike "*$localAlias*") 'Peer differences or conflicts were missing.'
        Evidence 'difference' @{ source = (Label Source); include = (Label Include); rows = $difference }
        Pass 'Explicit WinUI read shows the peer account difference, conflict, and Include path.'

        $null = Relay reset
        Click Doctor
        $report = Await { $text = Label DoctorReport; if ($text -like '*已运行*内置密钥生成*') { $text } } 'Doctor did not render its read-only checks.'
        Check ($report.Contains($linux.health.version) -and $report -like '*配置目录*主机配置*内置 SSH 传输*' -and
            !(Enabled Export)) 'Doctor output or action visibility was not scoped to the read-only page.'
        $doctorTrace = @((Relay stats).requests)
        Check (@($doctorTrace | Where-Object path -ceq '/doctor').Count -eq 1 -and
            @($doctorTrace | Where-Object { $_.method -cne 'GET' -or $_.path -cnotin '/health','/hosts','/remote-workflow/access','/doctor' }).Count -eq 0) `
            'Doctor used a route other than its peer report and binding reads.'
        Evidence 'doctor' @{ report = $report; trace = $doctorTrace }
        Pass 'WinUI renders peer version, uptime, config and dependencies via one GET /doctor without a host probe.'

        $null = Relay reset
        Respond '/doctor' 404 @{ error = 'fixture old Doctor route' }
        Click Refresh
        $null = Await { (Label Status) -like '*所选服务版本不支持*' } 'An older Doctor route did not explain the unavailable report.'
        $null = Relay reset
        Click Sync
        Read-Diff
        Click Export
        Confirm ExportConfirm -Cancel
        $null = Await { (Label Status) -like '*已取消导出*' } 'Cancel did not complete.'
        Check (@(Writes).Count -eq 0) 'Cancel or opening the dialog sent an export.'
        $null = Assert-Files $before.ssh_config
        Pass 'Explicit cancellation sends zero export requests and creates no Include file.'

        Click Export
        $null = Dialog ExportConfirm
        $changedSsh = (Read-LinuxFixture $linux -Change).ssh_config
        Confirm ExportConfirm
        $null = Await { (Label Status) -like '*已变化*重新确认*' -and (Label Diff) -like '*b17-ssh-change*' } `
            'Changed peer difference did not invalidate confirmation and render the new preview.'
        Check (@(Writes).Count -eq 0) 'Changed peer preview triggered a write.'
        $null = Assert-Files $changedSsh
        Pass 'A change while confirmation is open requires a new review before export.'

        # A fabricated receipt for the primary config cannot count as success. The relay does not forward it.
        $null = Relay reset
        Respond '/ssh-sync/export' 200 @{ path = "$($linux.home)/.ssh/config"; hosts_exported = $before.host_count } POST
        Click Export
        Confirm ExportConfirm
        $null = Await { (Label Status) -like '*待核对*' -and (Label Result) -like '*缺少可关联的回执*' } 'Invalid receipt was accepted as success.'
        Check (@(Writes).Count -eq 1 -and !(Enabled Export)) 'Invalid receipt did not lock export.'
        $null = Assert-Files $changedSsh
        Click Acknowledge
        Confirm AcknowledgeConfirm
        $null = Await { (Label Status) -like '*已标记人工核对*' } 'Acknowledge did not complete.'
        Pass 'A reply naming the primary config is held for manual verification.'

        $null = Relay reset
        Read-Diff
        Click Export
        Confirm ExportConfirm
        $null = Await { (Label Result) -like "*已导出*$($before.path)*" } 'WinUI did not confirm the peer Include receipt.'
    } else {
        $difference = Api $broker "$path/ssh-sync/diff"
        $report = Api $broker "$path/doctor"
        Check ($difference.conflicts.name -ccontains $hostAlias -and $report.version -ceq $linux.health.version -and
            $report.checks.id -ccontains 'hosts_config') 'Broker did not return the real peer difference and report.'
        Evidence 'difference' $difference
        Evidence 'doctor' $report
        $changedSsh = $before.ssh_config
        $null = Relay reset
        $receipt = Api $broker "$path/ssh-sync/export" POST @{}
        Check ($receipt.path -ceq $before.path -and $receipt.hosts_exported -eq $before.host_count) 'Incorrect peer receipt.'
    }
    $written = Assert-Files $changedSsh -Exported
    Check (@(Writes).Count -eq 1 -and (Writes)[0].bytes -eq 2) 'Export did not produce exactly one fixed-path request.'
    Evidence 'export' @{ path = $written.path; hosts = $written.host_count; content = $written.content; trace = (Relay stats).requests }
    Pass 'Confirmed export writes the isolated peer Include and preserves the peer main configuration bytes.'

    $null = Relay reset
    $null = Relay set @{ rules = @{ '/ssh-sync/export' = @{ mode = 'drop'; method = 'POST'; times = 1; exact = $true } } }
    if (!$FixtureOnly) {
        Read-Diff
        Click Export
        Confirm ExportConfirm
        $null = Await { (Label Status) -like '*待核对*' -and (Label Result) -like '*只读回查原服务*' } 'Lost reply did not stay pending.'
        Check (!(Enabled Export) -and !(Enabled Service)) 'Lost reply allows replay or changing its service.'
        Click Readback
        $null = Await { (Label Result) -like '*缺少可关联的回执*' -and (Enabled Readback) } 'Readback incorrectly confirmed lost export.'
    } else {
        $lost = Api $broker "$path/ssh-sync/export" POST @{} -Raw
        Check ($lost.StatusCode -eq 502 -and ($lost.Content | ConvertFrom-Json).code -ceq 'remote_service_receipt_unknown') `
            'Broker did not preserve an unknown receipt.'
        $null = Api $broker "$path/ssh-sync/diff"
    }
    $trace = @((Relay stats).requests)
    $posts = @(Writes)
    Check ($posts.Count -eq 1 -and $posts[0].mode -ceq 'drop' -and
        @($trace | Where-Object { $_.method -ceq 'GET' -and $_.path -ceq '/ssh-sync/diff' -and $_.at -gt $posts[0].at }).Count -ge 1) `
        'Lost reply caused replay or skipped the read-only same-peer check.'
    $null = Assert-Files $changedSsh -Exported
    Evidence 'unknown-receipt' $trace
    Pass 'The lost receipt produces one forwarded POST and read-only same-peer reconciliation.'

    if (!$FixtureOnly) {
        Click Acknowledge
        Confirm AcknowledgeConfirm
        $null = Await { (Label Status) -like '*已标记人工核对*' -and (Enabled RefreshServices) } 'Lost receipt could not be acknowledged.'
        $null = Relay reset
        $oldHealth = $linux.health | ConvertTo-Json -Depth 12 | ConvertFrom-Json -AsHashtable
        $oldHealth.capabilities = @($oldHealth.capabilities | Where-Object { $_ -cne 'remote.workflow.extended_settings' })
        Respond '/health' 200 $oldHealth
        Click RefreshServices
        Select-Service $peerAlias
        $null = Await { (Label Status) -like '*所选服务版本不支持*' } 'Old peer capability did not get an explicit notice.'
        Check (!(Enabled Export) -and !(Enabled Refresh)) 'Old peer can use the feature.'
        $null = Relay reset
        Respond '/health' 502 @{ error = 'fixture unavailable' }
        Click RefreshServices
        Select-Service $peerAlias
        $null = Await { (Label Status) -like '*登记服务失联*' } 'Lost peer did not get an offline notice.'
        Check (!(Enabled Export) -and @(Writes).Count -eq 0) 'Unavailable capability or route caused an export.'
        Pass 'Older peer and unavailable peer show distinct, actionable status with export disabled.'
    }
} catch {
    $failure = $_
} finally {
    for ($i = $children.Count - 1; $i -ge 0; $i--) {
        $child = $children[$i]
        if (!$child.HasExited) { $child.Kill(); $null = $child.WaitForExit(5000) }
        $child.Dispose()
    }
    try { Stop-LinuxFixture $linux } catch { if (!$failure) { $failure = $_ } }
    $checkedTemp = [IO.Path]::GetFullPath($temp)
    if ([IO.Path]::GetDirectoryName($checkedTemp) -ieq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($checkedTemp).StartsWith('a2s-b17-sync-')) {
        Remove-Item -LiteralPath $checkedTemp -Recurse -Force
    }
    Evidence 'summary' @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks;
        error = if ($failure) { $failure.ToString() } }
}
if ($failure) { throw $failure }
Write-Host "Evidence $evidence"
