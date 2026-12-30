#requires -Version 7.3
<#
pwsh -STA -File review-b8-tunnels.ps1 -Package <unpacked-directory> -OutputDirectory <evidence>
Uses the local agent2ssh-windows-sshd:local image, an isolated daemon, and isolated ports.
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
$container = "a2s-b8-tunnels-$run"
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b8-tunnels-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b8-tunnels-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$stages = [Collections.Generic.List[string]]::new()
$allocatedPorts = [Collections.Generic.HashSet[int]]::new()
$startedDaemon = $startedContainer = $false
$failure = $health = $relay = $app = $occupied = $null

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
function Api([string]$path, [string]$method = 'GET', $body, [string]$binding) {
    $request = @{ Uri = "http://$address$path"; Headers = @{ Authorization = "Bearer $token" }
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
function Snapshot([string]$name, [int]$writes, [int]$total, $extra = @{}) {
    $requests = @(Requests)
    $actual = @(Rules)
    Save-Evidence $name (@{ requests = $requests; rules = $actual; stats = @(Stats) } + $extra)
    $posts = @($requests | Where-Object { $_.method -eq 'POST' -and $_.path -match '^/forwards(?:\?|$)' })
    Check ($posts.Count -eq $writes) "$name had an unexpected number of create requests."
    Check ($actual.Count -eq $total) "$name had an unexpected rule count."
    $stages.Add($name)
    Write-Host "PASS $name"
}
function Add-Seed([int]$bind, [string]$binding = $health.instance_id) {
    $payload = @{ host = $fixtureAlias; direction = 'local'; bind_port = $bind
        target_host = '127.0.0.1'; target_port = $sshPort }
    Api '/forwards' POST $payload $binding
}
function Set-Hosts([int]$port) {
    $first = @{ name = $fixtureAlias; host = '127.0.0.1'; port = $port; user = $sshUser; key_path = $key }
    $second = $first.Clone(); $second.name = $probeAlias; $second.port = $goodPort
    $path = Join-Path $config 'hosts.json'
    @{ schema_version = 1; hosts = @($first, $second) } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath "$path.pending" -Encoding utf8
    [IO.File]::Move("$path.pending", $path, $true)
}
function Through-Tunnel {
    $row = @(Rules | Where-Object bind_port -eq $goodPort)
    Check ($row.Count -eq 1 -and $row[0].host -ceq $fixtureAlias) 'The expected fixed-port rule is missing.'
    $nonce = "B8_ROUNDTRIP_$run"
    $result = Api '/exec' POST @{ host = $probeAlias; command = "printf %s $nonce" }
    Check ($result.exit_code -eq 0 -and $result.stdout -ceq $nonce) 'SSH request and response did not cross the actual listener.'
    $result.stdout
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
function Set-Field([string]$id, [string]$value, $scope) {
    (Ready $id $scope).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}
function Editor {
    Windows-ForApp | Where-Object { Ui TunnelBatchStatus $_ } | Select-Object -First 1
}
function Open-Batch {
    Click TunnelCreateBatch $main
    $candidate = @{}
    Await { $candidate.window = Editor; $candidate.window } 'Batch editor did not open.'
    $choice = Ready TunnelBatchHost $candidate.window
    $selection = $choice.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    if (!$selection -or $selection[0].Current.Name -cne $fixtureAlias) {
        $expand = $choice.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
        $expand.Expand()
        Await {
            $options = Windows-ForApp | ForEach-Object {
                $_.FindAll([Windows.Automation.TreeScope]::Descendants, (Condition name $fixtureAlias))
            }
            foreach ($option in $options) {
                $pattern = $null
                if ($option.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
                    $pattern.Select()
                    return $true
                }
            }
            $false
        } "Could not select the isolated fixture host."
        if ($expand.Current.ExpandCollapseState -eq "Expanded") { $expand.Collapse() }
    }
    $candidate.window
}
function Fill($window, [int]$row, [string]$port) {
    Set-Field "TunnelBatchRow${row}BindPort" $port $window
    Set-Field "TunnelBatchRow${row}TargetPort" "$sshPort" $window
}
function Preview($window) {
    Click TunnelBatchPreview $window
    $null = Ready TunnelBatchConfirm $window
}
function Confirm($window, [switch]$twice) {
    $action = (Ready TunnelBatchConfirm $window).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern)
    $action.Invoke()
    if ($twice) {
        try { $action.Invoke() }
        catch [Windows.Automation.ElementNotAvailableException], [Windows.Automation.ElementNotEnabledException],
            [System.InvalidOperationException] {}
    }
}
function Close-Editor($window) {
    Click TunnelBatchDone $window
    Await { $null -eq (Editor) } 'Batch editor did not close.'
}
function Open-TunnelPage {
    Click TopMenuTools $main
    $menu = @{}
    Await {
        $menu.item = Windows-ForApp | ForEach-Object { Ui MenuTunnels $_ } | Select-Object -First 1
        $menu.item -and $menu.item.Current.IsEnabled
    } 'Tunnel menu item did not appear.'
    $menu.item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    $null = Ready TunnelCreateBatch $main
}

$sshPort = Port
$goodPort = Port
$partialPort = Port
$cancelPort = Port
$cancelUnsent = Port
$conflictPort = Port
$conflictOther = Port
$stalePort = Port
$address = "127.0.0.1:$(Port)"
$proxyPort = Port
$proxyAddress = "127.0.0.1:$proxyPort"
$control = Port
$fixtureAlias = 'b8-a-container'
$probeAlias = 'b8-z-through-tunnel'
$key = Join-Path $temp 'ssh-client'

try {
    & $docker image inspect $image *> $null
    Check ($LASTEXITCODE -eq 0) "Required local image $image is absent."
    $sshd = Spawn $docker @('run', '--pull=never', '--rm', '-i', '--name', $container,
        '--label', "io.agent2ssh.b8-tunnels=$run", '--publish', "127.0.0.1:$($sshPort):$sshPort",
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0', $image, "$sshPort", '/tmp/fixture-client', 'management') '' -redirect
    $startedContainer = $true
    $hello = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    Check ($hello -match '^READY (.+)$') 'OpenSSH fixture did not become ready.'
    $sshUser = $hello.Substring(6)
    & $docker cp "$($container):/tmp/fixture-client" $key
    Check ($LASTEXITCODE -eq 0) 'Could not copy the isolated fixture key.'
    Set-Hosts $sshPort
    @"
mode = "ask"

[[policies]]
name = "B8 tunnel approval held at cancel"
hosts = ["$fixtureAlias"]
command_pattern = "*$($cancelPort):127.0.0.1*"
requires_approval = true
ttl_secs = 100
"@ | Set-Content -LiteralPath (Join-Path $config 'approval_policies.toml') -Encoding utf8

    $startedDaemon = $true
    Daemon start
    $token = (Get-Content -LiteralPath (Join-Path $config 'daemon.token') -Raw).Trim()
    $health = Api '/health'
    $capable = $health.ok -and 'forwards.stats' -in $health.capabilities -and 'remote.workflow' -in $health.capabilities
    Check $capable 'The fixture daemon lacks tunnel state or instance binding.'
    $relay = Spawn $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$proxyPort",
        '--upstream', $address, '--control', "$control") '' -redirect
    Await { $null -ne (Relay stats) } 'Fixture request relay did not start.'

    if ($FixtureOnly) {
        $refusal = $null
        try { $null = Add-Seed $goodPort ([Guid]::NewGuid().ToString("D")) }
        catch [Microsoft.PowerShell.Commands.HttpResponseException] { $refusal = $_.Exception.Response.StatusCode }
        Check ($refusal -eq [Net.HttpStatusCode]::Conflict -and @(Rules).Count -eq 0) "Unexpected instance did not reject the write."
        $seed = Add-Seed $goodPort
        $nonce = Through-Tunnel
        Snapshot 'fixture-real-openssh-roundtrip' 0 1 @{ id = $seed.id; output = $nonce }
    }
    else {
        $app = Spawn $appPath @() $proxyAddress
        $mainRef = @{}
        Await {
            $mainRef.window = Windows-ForApp | Where-Object { Ui TopMenuTools $_ } | Select-Object -First 1
            $null -ne $mainRef.window
        } 'WinUI did not start.'
        $main = $mainRef.window
        # The initial view can finish navigation after the menu has become visible.
        Await {
            $paths = @((Requests).path)
            $paths -contains '/hosts' -and $paths -contains '/approval/mode' -and $paths -contains '/gate'
        } 'Initial daemon and inventory reads did not finish.'
        Open-TunnelPage

        $null = Relay reset
        $window = Open-Batch
        Fill $window 1 "$goodPort"
        Fill $window 2 "$goodPort"
        Click TunnelBatchAddRow $window
        Click TunnelBatchRow3Remove $window
        Click TunnelBatchPreview $window
        Await { (Text TunnelBatchStatus $window) -like '*重复使用绑定端口*' } 'Duplicate fixed binds were not refused.'
        Fill $window 2 "$partialPort"
        Preview $window
        Check ((Text TunnelBatchSummary2 $window) -like "*绑定 $partialPort*") 'Preview omitted the selected bind port.'
        Click TunnelBatchBack $window
        Await { !(Ui TunnelBatchConfirm $window) -or (Ui TunnelBatchConfirm $window).Current.IsOffscreen } 'Old confirmation remains.'
        Fill $window 2 ''
        Preview $window
        Check ((Text TunnelBatchSummary2 $window) -like '*自动分配*') 'Editing did not invalidate the old preview.'
        Close-Editor $window
        Snapshot 'preview-back-close-no-write' 0 0

        $null = Relay reset
        $occupied = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, $partialPort)
        $occupied.ExclusiveAddressUse = $true
        $occupied.Start()
        $window = Open-Batch
        Fill $window 1 "$goodPort"
        Fill $window 2 "$partialPort"
        Click TunnelBatchAddRow $window
        Fill $window 3 '0'
        Preview $window
        Confirm $window -twice
        Await { (Text TunnelBatchReceipt1 $window) -like '已创建*' -and (Text TunnelBatchReceipt2 $window) -like '明确失败*' -and
            (Text TunnelBatchReceipt3 $window) -like '已创建*' } 'The partial batch did not report success, refusal and auto success.'
        $nonce = Through-Tunnel
        $autoRule = @(Rules | Where-Object bind_port -eq 0)[0]
        $auto = @(Stats | Where-Object id -eq $autoRule.id)[0]
        Check ($auto.listening -and $auto.effective_port -gt 0) 'Auto port was not reported listening by the daemon.'
        Await { (Text TunnelBatchReceipt3 $window) -like "*监听端口 $($auto.effective_port)*" } 'Auto port was missing from the row receipt.'
        Snapshot 'partial-failure-confirm-once-and-openssh-roundtrip' 3 2 @{ roundtrip = $nonce; automatic_port = $auto.effective_port }
        $occupied.Stop()
        $occupied = $null

        Click TunnelBatchRetry $window
        $retry = Ready TunnelBatchConfirm $window
        $oneRow = $retry.Current.Name -like '* 1 条*' -and (Text TunnelBatchSummary2 $window) -like "*绑定 $partialPort*"
        Check $oneRow 'Retry preview included an unexpected row.'
        Confirm $window
        Await { (Text TunnelBatchReceipt2 $window) -like '已创建*' } 'Manual retry did not create the rejected rule.'
        Close-Editor $window
        Snapshot 'manual-retry-only-explicit-failure' 4 3

        $null = Relay reset
        $window = Open-Batch
        Fill $window 1 "$cancelPort"
        Fill $window 2 "$cancelUnsent"
        Preview $window
        Confirm $window
        $approval = @{}
        Await {
            $approval.item = @(Api '/approvals') | ForEach-Object { $_ } |
                Where-Object { $_.status -eq 'pending' -and $_.command -like "*$($cancelPort):127.0.0.1*" } | Select-Object -First 1
            $null -ne $approval.item
        } 'The first real forward did not enter the approval queue.'
        Click TunnelBatchCancel $window
        Await { (Text TunnelBatchStatus $window) -like '*正在等待当前规则回执*' } 'Cancellation did not wait for approval and receipt.'
        $pending = @(@(Api '/approvals') | ForEach-Object { $_ } |
            Where-Object { $_.status -eq 'pending' -and $_.command -like 'forward *' })
        Check ($pending.Count -eq 1 -and $pending[0].id -eq $approval.item.id -and @(Rules).Count -eq 3) 'Cancel advanced past the pending approval.'
        Click TunnelBatchApprovals $window
        Set-Field ApprovalLocateId "$($approval.item.id)" $main
        Click ApprovalLocate $main
        Await { (Text ApprovalLocateStatus $main) -like "已定位*$($approval.item.id)*" } 'Current tunnel approval was not located.'
        Click "Approve-$($approval.item.id)" $main
        Await { (Text TunnelBatchReceipt1 $window) -like '已创建*' -and (Text TunnelBatchReceipt2 $window) -like '未发送*' } 'Cancel lost the first row or sent the remainder.'
        Close-Editor $window
        Snapshot 'cancel-waits-for-current-approval' 1 4 @{ approval = $approval.item.id }

        $null = Relay reset
        $window = Open-Batch
        Fill $window 1 "$conflictPort"
        Fill $window 2 "$conflictOther"
        Preview $window
        $seed = Add-Seed $conflictPort
        Confirm $window
        Await { (Text TunnelBatchReceipt1 $window) -like '*明确失败*被现有隧道使用*' -and
            (Text TunnelBatchReceipt2 $window) -like '已创建*' } 'The late conflict was not caught before sending the row.'
        Close-Editor $window
        Snapshot 'late-conflict-prevents-that-post' 1 6 @{ external_rule = $seed.id }

        $null = Relay reset
        $window = Open-Batch
        Fill $window 1 "$stalePort"
        Fill $window 2 "$cancelUnsent"
        Preview $window
        Set-Hosts (Port)
        Confirm $window
        Await { (Text TunnelBatchStatus $window) -like '*主机、跳板或代理配置已变化*' } 'Changed host route was not blocked.'
        Close-Editor $window
        Set-Hosts $sshPort
        Snapshot 'route-change-no-dispatch' 0 6

        $null = Relay reset
        $before = @(Rules | ForEach-Object id)
        $window = Open-Batch
        Fill $window 1 '0'
        Fill $window 2 "$cancelUnsent"
        Preview $window
        $null = Relay set @{ rules = @{ '/forwards' = @{ mode = 'drop'; method = 'POST'; exact = $true; times = 1 } } }
        Confirm $window -twice
        Await { (Text TunnelBatchReceipt1 $window) -like '*结果待确认*无法确认归属*' -and
            (Text TunnelBatchReceipt2 $window) -like '未发送*' } 'The lost response did not surface as an unknown receipt.'
        $unknown = Text TunnelBatchReceipt1 $window
        $newRules = @(Rules | Where-Object id -notin $before)
        $newCandidate = $newRules.Count -eq 1 -and $unknown.Contains($newRules[0].id) -and !$unknown.Contains($autoRule.id)
        Check $newCandidate 'Read-only recovery misidentified the new candidate or presented an old similar rule.'
        $retryButton = Ui TunnelBatchRetry $window
        Check (!$retryButton -or !$retryButton.Current.IsEnabled -or $retryButton.Current.IsOffscreen) 'An unknown row exposed a retry action.'
        Close-Editor $window
        Open-TunnelPage
        Snapshot 'lost-reply-readback-no-replay' 1 7 @{ readback = $unknown; possible_rule = $newRules[0].id }
    }
}
catch {
    $failure = $_.Exception.Message
    Write-Warning $failure
    if ($relay -and !$relay.HasExited) {
        try { Save-Evidence 'failure-state' @{ requests = @(Requests); rules = @(Rules); stats = @(Stats) } } catch {}
    }
}
finally {
    if ($occupied) { $occupied.Stop() }
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    if ($startedDaemon) {
        try { Daemon stop } catch { Write-Warning "Fixture daemon cleanup failed. $($_.Exception.Message)" }
    }
    if ($startedContainer) {
        $label = & $docker inspect --format '{{index .Config.Labels "io.agent2ssh.b8-tunnels"}}' $container 2>$null
        if ($LASTEXITCODE -eq 0 -and $label -ceq $run) { & $docker rm -f $container *> $null }
    }
    foreach ($child in $children) {
        if (!$child.HasExited) { $child.Kill(); [void]$child.WaitForExit(5000) }
        $child.Dispose()
    }
    $resolved = [IO.Path]::GetFullPath($temp)
    $systemTemp = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
    if ([IO.Path]::GetDirectoryName($resolved).Equals($systemTemp, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved).StartsWith('a2s-b8-tunnels-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
    Save-Evidence 'summary' @{ ok = !$failure; error = $failure; fixture_only = $FixtureOnly.IsPresent
        candidate_sha256 = (Get-FileHash -LiteralPath $appPath).Hash; daemon_sha256 = (Get-FileHash -LiteralPath $daemonPath).Hash
        instance = $health.instance_id; stages = $stages.ToArray() }
}
Write-Host "Evidence $evidence"
if ($failure) { exit 1 }
