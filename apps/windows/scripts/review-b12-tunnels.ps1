#requires -Version 7.3
<#
pwsh -STA -File review-b12-tunnels.ps1 -Package <unpacked-directory> -OutputDirectory <evidence>
Uses the local agent2ssh-windows-sshd:local image in management mode, an isolated
daemon and isolated ports. Run the WinUI case from the integration package.
-FixtureOnly checks the real SSH and forwarding fixture without opening WinUI.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$FixtureOnly)

$ErrorActionPreference = 'Stop'
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Run the WinUI checks with pwsh -STA.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$daemonPath = Join-Path $packageRoot 'tools/agent2ssh-daemon.exe'
foreach ($file in $appPath, $cli, $daemonPath) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$docker = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$image = 'agent2ssh-windows-sshd:local'
$run = [Guid]::NewGuid().ToString('N').Substring(0, 10)
$container = "a2s-b12-tunnels-$run"
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b12-tunnels-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b12-tunnels-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$stages = [Collections.Generic.List[string]]::new()
$allocatedPorts = [Collections.Generic.HashSet[int]]::new()
$startedDaemon = $startedContainer = $false
$failure = $health = $relay = $app = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 25) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } }
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException', 'HttpResponseException',
                'HttpRequestException', 'WebException', 'TaskCanceledException') { throw }
        }
        Start-Sleep -Milliseconds 125
    } while ($clock.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Save-Evidence([string]$name, $data) {
    ConvertTo-Json -InputObject $data -Depth 18 |
        Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8
}
function Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($allocatedPorts.Add($port))
    $port
}
function Spawn([string]$file, [string[]]$arguments, [string]$endpoint, [switch]$redirect) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -ne $appPath
    $start.WorkingDirectory = if ($file -in $appPath, $cli) { Split-Path $file } else { $temp }
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $redirect.IsPresent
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
    Check ($process.WaitForExit(18000) -and $process.ExitCode -eq 0) "Fixture daemon $action failed."
}
function Api([string]$path, [string]$method = 'GET', $body, [string]$binding, [string]$endpoint = $address) {
    $request = @{ Uri = "http://$endpoint$path"; Headers = @{ Authorization = "Bearer $token" }
        NoProxy = $true; TimeoutSec = 24; Method = $method }
    if ($binding) { $request.Headers["x-agent2ssh-workflow-instance"] = $binding }
    if ($null -ne $body) {
        $request.ContentType = 'application/json; charset=utf-8'
        $request.Body = ConvertTo-Json -InputObject $body -Depth 14 -Compress
    }
    Invoke-RestMethod @request
}
function Relay([string]$operation, [hashtable]$extra = @{}) {
    $request = @{ Uri = "http://127.0.0.1:$control/$operation"; Method = 'POST'; NoProxy = $true; TimeoutSec = 5
        ContentType = 'application/json'; Body = ((@{ op = $operation } + $extra) | ConvertTo-Json -Depth 10 -Compress) }
    Invoke-RestMethod @request
}
function Requests { @((Relay stats).requests) }
function Rules { @(Api '/forwards') | ForEach-Object { $_ } }
function Stats { @(Api '/forwards/stats') | ForEach-Object { $_ } }

function Visits([string]$prefix, [string]$method = 'GET') {
    @(Requests | Where-Object { $_.path -like "$prefix*" -and $_.method -eq $method })
}
function Writes {
    @(Requests | Where-Object { $_.path -like '/forwards*' -and $_.method -in 'POST', 'PUT', 'DELETE' })
}
function Seed([string]$alias, [int]$bind) {
    Api '/forwards' POST @{ host = $alias; direction = 'local'; bind_port = $bind
        target_host = '127.0.0.1'; target_port = $sshPort } $health.instance_id
}
function Set-Hosts {
    $aliases = [ordered]@{ $groupA = $sshPort; $groupB = $sshPort; $probeAlias = $hiddenPort }
    $profiles = foreach ($alias in $aliases.Keys) {
        @{ name = $alias; host = '127.0.0.1'; port = $aliases[$alias]; user = $sshUser; key_path = $key }
    }
    @{ schema_version = 1; hosts = @($profiles) } | ConvertTo-Json -Depth 7 |
        Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
}
function Listener([int]$port) {
    $connection = [Net.Sockets.TcpClient]::new()
    try {
        [void]$connection.ConnectAsync('127.0.0.1', $port).WaitAsync([TimeSpan]::FromSeconds(2)).GetAwaiter().GetResult()
        $true
    } catch { $false }
    finally { $connection.Dispose() }
}
function Hidden-Roundtrip([string]$step) {
    $nonce = "B12_${step}_$run"
    $reply = Api '/exec' POST @{ host = $probeAlias; command = "printf %s $nonce" }
    Check ($reply.exit_code -eq 0 -and $reply.stdout -ceq $nonce) 'The hidden listener did not carry an SSH request and response.'
    $reply.stdout
}
function Snapshot([string]$name, [int]$writes, [hashtable]$extra = @{}) {
    $changes = @(Writes)
    $state = @(Stats)
    Save-Evidence $name (@{ requests = @(Requests); writes = $changes; stats = $state; rules = @(Rules)
        ports = @{ first = (Listener $firstPort); second = (Listener $secondPort); hidden = (Listener $hiddenPort) } } + $extra)
    Check ($changes.Count -eq $writes) "$name expected $writes tunnel mutations, saw $($changes.Count)."
    Check (@(Visits '/terminal').Count -eq 0) "$name opened a PTY."
    $stages.Add($name)
    Write-Host "PASS $name"
}
function Check-Control([string]$action, [string[]]$ids) {
    $calls = @(Visits '/forwards/control' POST)
    Check ($calls.Count -eq 1) "Expected one $action request, saw $($calls.Count)."
    $orderings = [Collections.Generic.List[string[]]]::new()
    $orderings.Add($ids)
    if ($ids.Count -eq 2) { $orderings.Add(@($ids[1], $ids[0])) }
    $digests = foreach ($order in $orderings) {
        $json = [ordered]@{ action = $action; ids = $order } | ConvertTo-Json -Depth 5 -Compress
        [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($json))).Substring(0, 16).ToLowerInvariant()
    }
    Check ($calls[0].sha256 -cin $digests) "The $action request did not carry exactly the selected rule IDs."
}
function Check-Stopped([string[]]$ids) {
    $state = @(Stats)
    foreach ($id in $ids) {
        $row = @($state | Where-Object id -ceq $id)
        Check ($row.Count -eq 1 -and $row[0].state -eq 'stopped' -and !$row[0].listening) "Rule $id did not stop."
    }
    $kept = @($state | Where-Object id -ceq $hidden.id)
    Check ($kept.Count -eq 1 -and $kept[0].state -eq 'active' -and $kept[0].listening) 'The hidden forward was affected.'
    Check (!(Listener $firstPort) -and !(Listener $secondPort) -and (Listener $hiddenPort)) 'Listener state did not match rule state.'
}

function Condition([string]$field, $value) {
    $property = switch ($field) {
        id { [Windows.Automation.AutomationElement]::AutomationIdProperty }
        pid { [Windows.Automation.AutomationElement]::ProcessIdProperty }
        name { [Windows.Automation.AutomationElement]::NameProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $value)
}
function Windows-ForApp {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,
        (Condition pid $app.Id))
}
function Ui([string]$id, $scope) {
    if ($scope) { $scope.FindFirst([Windows.Automation.TreeScope]::Descendants, (Condition id $id)) }
}
function Ready([string]$id, $scope) {
    $found = @{}
    $test = { $found.node = Ui $id $scope; $found.node -and $found.node.Current.IsEnabled -and !$found.node.Current.IsOffscreen }
    Await $test "Control $id did not become ready."
    $found.node
}
function Click([string]$id, $scope) {
    (Ready $id $scope).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Text([string]$id, $scope) {
    $node = Ui $id $scope
    if (!$node) { return '' }
    if ($node.Current.HelpText) { return $node.Current.HelpText }
    $node.Current.Name
}

function Popup([string]$id) {
    Windows-ForApp | ForEach-Object { Ui $id $_ } |
        Where-Object { $_.Current.IsEnabled -and !$_.Current.IsOffscreen } | Select-Object -First 1
}
function Menu([string]$button, [string]$id) {
    Click $button $main
    Await { $null -ne (Popup $id) } "Menu item $id did not appear."
    (Popup $id).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Select-Filter([string]$alias) {
    $choice = Ready TunnelHostFilter $main
    $drop = $choice.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $drop.Expand()
    Await { $null -ne (Popup "TunnelHostFilter:$alias") } "Host option $alias was missing."
    (Popup "TunnelHostFilter:$alias").GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    if ($drop.Current.ExpandCollapseState -eq 'Expanded') { $drop.Collapse() }
}
function Count-Is([int]$visible, [int]$total) {
    (Text TunnelFilterCount $main) -ceq "可见 $visible / 共 $total 条"
}
function Current-Selection([string]$list) {
    $node = Ui $list $main
    if ($node) { $node.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection() }
}
function Rule-Row([string]$name) {
    $list = Ui TunnelList $main
    if (!$list) { return }
    $rows = $list.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition)
    foreach ($row in $rows) {
        $pattern = $null
        if (!$row.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) { continue }
        $label = $row.FindFirst([Windows.Automation.TreeScope]::Descendants, (Condition name $name))
        if ($label -or $row.Current.Name -ceq $name) { return $row }
    }
}
function Select-Rule([string]$name) {
    Await { $null -ne (Rule-Row $name) } "Missing rule row $name."
    (Rule-Row $name).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
}
function Select-Visible {
    Menu TunnelBatch TunnelSelectAll
    Await { @(Current-Selection TunnelList).Count -eq 2 } 'Select-all did not select exactly the two visible rules.'
}
function Confirm-Stop {
    Menu TunnelBatch TunnelBatchStop
    Await { (Text ManagementDialogBody $main) -like '*所选 2 条可见规则*' } 'Batch confirmation did not name the two visible rules.'
}
function Ready-TunnelPage {
    Menu TopMenuTools MenuTunnels
    Await { Count-Is 3 3 } 'The tunnel list did not load three rules.'
}

$sshPort = Port
$firstPort = Port
$secondPort = Port
$hiddenPort = Port
$address = "127.0.0.1:$(Port)"
$proxyPort = Port
$proxyAddress = "127.0.0.1:$proxyPort"
$control = Port
$groupA = 'b12-alpha'
$groupB = 'b12-alpha-extra'
$probeAlias = 'b12-hidden-roundtrip'
$key = Join-Path $temp 'ssh-client'

try {
    & $docker image inspect $image *> $null
    Check ($LASTEXITCODE -eq 0) "Required local image $image is absent."
    $sshd = Spawn $docker @('run', '--pull=never', '--rm', '-i', '--name', $container,
        '--label', "io.agent2ssh.b12-tunnels=$run", '--publish', "127.0.0.1:$($sshPort):$sshPort",
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0', $image, "$sshPort", '/tmp/fixture-client', 'management') '' -redirect
    $startedContainer = $true
    $hello = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    Check ($hello -match '^READY (.+)$') 'OpenSSH fixture did not become ready.'
    $sshUser = $hello.Substring(6)
    & $docker cp "$($container):/tmp/fixture-client" $key
    Check ($LASTEXITCODE -eq 0) 'Could not copy the isolated fixture key.'
    Set-Hosts
    $startedDaemon = $true
    Daemon start
    $token = (Get-Content -LiteralPath (Join-Path $config 'daemon.token') -Raw).Trim()
    $health = Api '/health'
    $capable = $health.ok -and 'forwards.stats' -in $health.capabilities -and 'remote.workflow' -in $health.capabilities
    Check $capable 'The fixture daemon lacks tunnel state or instance binding.'
    $relay = Spawn $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$proxyPort",
        '--upstream', $address, '--control', "$control") '' -redirect
    Await { $null -ne (Relay stats) } 'Fixture request relay did not start.'


    $first = Seed $groupA $firstPort
    $second = Seed $groupA $secondPort
    $hidden = Seed $groupB $hiddenPort
    $ids = @($first.id, $second.id)
    Await { (Listener $firstPort) -and (Listener $secondPort) -and (Listener $hiddenPort) } 'The three fixture rules did not listen.'
    Snapshot 'seed-three-live-forwards' 0 @{ selected_ids = $ids; hidden_id = $hidden.id
        hidden_roundtrip = (Hidden-Roundtrip 'seed') }

    if ($FixtureOnly) {
        $rejected = $null
        $request = [ordered]@{ action = 'stop'; ids = $ids }
        try { $null = Api '/forwards/control' POST $request ([Guid]::NewGuid().ToString('D')) }
        catch [Microsoft.PowerShell.Commands.HttpResponseException] { $rejected = $_.Exception.Response.StatusCode }
        Check ($rejected -eq [Net.HttpStatusCode]::Conflict -and (Listener $firstPort) -and (Listener $secondPort)) 'A stale instance did not fail before applying.'
        $report = Api '/forwards/control' POST $request $health.instance_id $proxyAddress
        Check-Control 'stop' $ids
        Check (@($report.results | Where-Object { $_.result.ok -and $_.id -cin $ids }).Count -eq 2) 'The fixture did not stop both requested rows.'
        Check-Stopped $ids
        Snapshot 'fixture-only-scoped-stop' 1 @{ selected_ids = $ids; hidden_id = $hidden.id; report = $report
            stale_instance_status = $rejected; hidden_roundtrip = (Hidden-Roundtrip 'fixture_stop') }
    } else {
        $app = Spawn $appPath @() $proxyAddress
        $mainRef = @{}
        Await {
            $mainRef.window = Windows-ForApp | Where-Object { Ui TopMenuTools $_ } | Select-Object -First 1
            $null -ne $mainRef.window -and @(Visits '/hosts').Count -gt 0
        } 'WinUI did not load local inventory.'
        $main = $mainRef.window
        Ready-TunnelPage

        $null = Relay reset
        Select-Rule "$groupB · $hiddenPort"
        Select-Filter $groupA
        Await { (Count-Is 2 3) -and @(Current-Selection TunnelList).Count -eq 0 } 'Filtering did not drop the hidden selection.'
        Select-Visible
        $before = @(Visits '/forwards').Count
        Click ReviewRefresh $main
        Await { @(Visits '/forwards').Count -gt $before -and (Count-Is 2 3) -and @(Current-Selection TunnelList).Count -eq 2 } 'Refresh did not preserve the visible selection.'
        Select-Rule "$groupA · $firstPort"
        Click TunnelLocateHost $main
        Await {
            $selection = @(Current-Selection HostList)
            $selection.Count -eq 1 -and $selection[0].Current.Name.StartsWith("$groupA  ", [StringComparison]::Ordinal) -and
                (Text TunnelNotice $main) -like '*已在侧栏定位*'
        } 'Locate did not reach the exact, locally configured host.'
        Check (Count-Is 2 3) 'Locate changed the tunnel filter.'
        Menu TopMenuNav MenuActivity
        # Wait for WinUI to detach the previous flyout and switch the Pivot before reopening it.
        Await {
            $filter = Ui TunnelHostFilter $main
            $null -eq (Popup MenuActivity) -and (!$filter -or $filter.Current.IsOffscreen)
        } 'Activity navigation did not leave the tunnel page.'
        Menu TopMenuTools MenuTunnels
        Await { Count-Is 2 3 } 'Returning to tunnels lost the filter.'
        Click TunnelClearHostFilter $main
        Await { (Count-Is 3 3) -and @(Current-Selection TunnelList).Count -eq 1 } 'Clearing the filter restored hidden selection or lost the visible row.'
        Snapshot 'filter-locate-return-clear-refresh' 0 @{ selected_rule = $first.id; hidden_id = $hidden.id }

        Select-Filter $groupA
        Select-Visible
        $null = Relay reset
        Confirm-Stop
        Click CloseButton $main
        Await { $null -eq (Ui ManagementDialogBody $main) } 'Cancel did not dismiss the confirmation.'
        Snapshot 'cancel-sends-no-controls' 0 @{ selected_ids = $ids }

        $null = Relay reset
        Confirm-Stop
        Click PrimaryButton $main
        Await { (Text TunnelBatchNotice $main) -like '*批量停止：2 条*已收到逐条结果*' } 'The batch did not report both rule results.' 40
        Check-Control 'stop' $ids
        Check-Stopped $ids
        Snapshot 'scoped-stop-two-hidden-live' 1 @{ selected_ids = $ids; hidden_id = $hidden.id
            hidden_roundtrip = (Hidden-Roundtrip 'winui_stop') }

        $null = Api "/forwards/$($first.id)/start" POST $null $health.instance_id
        $null = Api "/forwards/$($second.id)/start" POST $null $health.instance_id
        Await { (Listener $firstPort) -and (Listener $secondPort) } 'The two fixture rules did not restart.'
        $null = Relay reset
        Confirm-Stop
        $null = Api "/forwards/$($second.id)" DELETE $null $health.instance_id
        Click PrimaryButton $main
        Await { (Text ManagementDialogMessage $main) -like '*可见规则或本机服务已变化*' } 'The stale confirmation did not explain why it stopped.'
        Click CloseButton $main
        Await { (Count-Is 1 2) -and @(Current-Selection TunnelList).Count -eq 1 } 'The stale operation did not refresh and keep the one remaining selection.'
        Check (Listener $firstPort) 'A stale confirmation stopped a surviving rule.'
        Snapshot 'stale-confirmation-sends-no-controls' 0 @{ vanished_rule = $second.id; kept_rule = $first.id
            hidden_roundtrip = (Hidden-Roundtrip 'stale') }

        $replacement = Seed $groupA $secondPort
        Click ReviewRefresh $main
        Await { Count-Is 2 3 } 'The replacement rule did not appear.'
        Select-Visible
        $null = Relay reset
        $null = Relay set @{ rules = @{ '/forwards/control' = @{ mode = 'drop'; method = 'POST'; exact = $true; times = 1 } } }
        Confirm-Stop
        Click PrimaryButton $main
        Await { (Text ManagementDialogMessage $main) -like '*结果*确认*' } 'A lost reply was not reported as needing confirmation.' 40
        Click CloseButton $main
        Await { $null -eq (Ui ManagementDialogBody $main) } 'The result dialog stayed open.'
        $retryIds = @($first.id, $replacement.id)
        Check-Control 'stop' $retryIds
        Check-Stopped $retryIds
        Snapshot 'lost-reply-single-attempt' 1 @{ selected_ids = $retryIds; hidden_id = $hidden.id
            hidden_roundtrip = (Hidden-Roundtrip 'lost_reply') }
    }
}
catch {
    $failure = $_.Exception.Message
    Write-Warning $failure
    if ($startedDaemon -and $token) {
        try { Save-Evidence 'failure-state' @{ requests = @(Requests); rules = @(Rules); stats = @(Stats) } } catch {}
    }
}
finally {
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    if ($startedDaemon) {
        try { Daemon stop } catch { Write-Warning "Fixture daemon cleanup failed. $($_.Exception.Message)" }
    }
    if ($startedContainer) {
        $label = & $docker inspect --format '{{index .Config.Labels "io.agent2ssh.b12-tunnels"}}' $container 2>$null
        if ($LASTEXITCODE -eq 0 -and $label -ceq $run) { & $docker rm -f $container *> $null }
    }
    foreach ($child in $children) {
        if (!$child.HasExited) { $child.Kill(); [void]$child.WaitForExit(5000) }
        $child.Dispose()
    }
    $resolved = [IO.Path]::GetFullPath($temp)
    $systemTemp = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
    if ([IO.Path]::GetDirectoryName($resolved).Equals($systemTemp, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved).StartsWith('a2s-b12-tunnels-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
    Save-Evidence 'summary' @{ ok = !$failure; error = $failure; fixture_only = $FixtureOnly.IsPresent
        candidate_sha256 = (Get-FileHash -LiteralPath $appPath).Hash; daemon_sha256 = (Get-FileHash -LiteralPath $daemonPath).Hash
        instance = $health.instance_id; stages = $stages.ToArray() }
}
Write-Host "Evidence $evidence"
if ($failure) { exit 1 }
