#requires -Version 7.3
<#
Run with pwsh -STA on an interactive desktop with the unpacked package, Python, Docker
and the existing agent2ssh-windows-sshd:local image.
-TransportOnly checks the same two daemons and Docker fixture without WinUI.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$TransportOnly)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (!$TransportOnly) { Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes }
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$exe = Join-Path $packageRoot 'Agent2SSHNative.exe'
foreach ($file in $cli, $exe) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$docker = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$image = 'agent2ssh-windows-sshd:local'
$runId = [Guid]::NewGuid().ToString('N').Substring(0,16)
$containerName = "a2s-b8-containers-$runId"
$fixtureLabel = 'io.agent2ssh.b8-containers-test'
$alias = 'b8-container-peer'
$effectPath = "/tmp/a2s-b8-$runId"
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b8-containers-$runId" }
$output = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b8-containers-review-').FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$checks = [Collections.Generic.List[string]]::new()
$fixtures = [Collections.Generic.List[object]]::new()
$containerIds = [Collections.Generic.List[string]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$app = $main = $exec = $local = $peer = $failure = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Until([scriptblock]$predicate, [string]$message, [int]$seconds = 30) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $predicate) { return } }
        catch {
            if ($_.Exception -isnot [Net.Http.HttpRequestException] -and
                $_.Exception.GetType().FullName -ne 'System.Windows.Automation.ElementNotAvailableException') { throw }
        }
        Start-Sleep -Milliseconds 140
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Free-Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($port))
    $port
}
function Report([string]$name, $data) {
    ConvertTo-Json -InputObject $data -Depth 18 | Set-Content -LiteralPath (Join-Path $output $name) -Encoding utf8
}
function Spawn([string]$file, [string[]]$arguments, $fixture, [switch]$viaRelay, [switch]$capture) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.WorkingDirectory = $packageRoot
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -ne $exe
    $start.RedirectStandardOutput = $capture.IsPresent
    $start.RedirectStandardError = $capture.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if ($fixture) {
        $start.Environment['AGENT2SSH_CONFIG_DIR'] = $fixture.config
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = if ($viaRelay) { $fixture.relay } else { $fixture.address }
        $start.Environment['AGENT2SSH_CONTAINER_RUNTIME'] = 'docker'
        $start.Environment['HOME'] = $temp
        $start.Environment['USERPROFILE'] = $temp
        $start.Environment['PATH'] = "$(Split-Path -Parent $docker);$($start.Environment['PATH'])"
        [void]$start.Environment.Remove('COMPLETE')
        if ($fixture.dockerHost) {
            $start.Environment['DOCKER_HOST'] = $fixture.dockerHost
            [void]$start.Environment.Remove('DOCKER_CONTEXT')
            [void]$start.Environment.Remove('DOCKER_TLS_VERIFY')
            [void]$start.Environment.Remove('DOCKER_CERT_PATH')
        }
    }
    [Diagnostics.Process]::Start($start)
}
function Invoke-FixtureCli($fixture, [string[]]$arguments) {
    $process = Spawn $cli $arguments $fixture -capture
    try {
        $response = $process.StandardOutput.ReadToEndAsync()
        $errors = $process.StandardError.ReadToEndAsync()
        Check ($process.WaitForExit(25000)) "Fixture CLI timed out ($($arguments -join ' '))"
        [void]$errors.GetAwaiter().GetResult()
        Check ($process.ExitCode -eq 0) "Fixture CLI failed ($($arguments -join ' '))"
        $response.GetAwaiter().GetResult()
    } finally {
        if (!$process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}
function Daemon($fixture, [string]$operation) {
    if ($operation -eq 'start') { $fixture.started = $true }
    $process = Spawn $cli @('daemon', $operation) $fixture
    try {
        Check ($process.WaitForExit(25000) -and $process.ExitCode -eq 0) "Fixture daemon $operation failed"
        if ($operation -eq 'stop') { $fixture.started = $false }
    } finally {
        if (!$process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}
function Api($fixture, [string]$path, $body = $null, [string]$workflowInstance = '', [switch]$viaRelay) {
    $headers = @{ Authorization = "Bearer $($fixture.token)" }
    if ($workflowInstance) { $headers['x-agent2ssh-workflow-instance'] = $workflowInstance }
    $address = if ($viaRelay) { $fixture.relay } else { $fixture.address }
    $arguments = @{ Uri = "http://$address/$path"; Headers = $headers; NoProxy = $true; TimeoutSec = 25 }
    if ($null -ne $body) {
        $arguments.Method = 'Post'
        $arguments.ContentType = 'application/json'
        $arguments.Body = ConvertTo-Json -InputObject $body -Depth 14 -Compress
    }
    Invoke-RestMethod @arguments
}
function Relay($fixture, [string]$op, [hashtable]$extra = @{}) {
    Invoke-RestMethod "http://$($fixture.control)/$op" -Method Post -NoProxy -TimeoutSec 5 -ContentType 'application/json' -Body (
        (@{ op = $op } + $extra) | ConvertTo-Json -Depth 12 -Compress)
}
function Fixture([string]$side, [string]$dockerHost = '') {
    $listen = Free-Port
    $control = Free-Port
    $fixture = @{
        config = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName
        address = "127.0.0.1:$(Free-Port)"
        relay = "127.0.0.1:$listen"
        control = "127.0.0.1:$control"
        dockerHost = $dockerHost
        token = [Convert]::ToHexString([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).ToLowerInvariant()
    }
    $fixtures.Add($fixture)
    [IO.File]::WriteAllText((Join-Path $fixture.config 'daemon.token'), $fixture.token)
    if ($side -eq 'peer') {
        @'
mode = "ask"

[[policies]]
name = "B8 container approval fixture"
command_pattern = "*B8_APPROVAL*"
requires_approval = true
'@ | Set-Content -LiteralPath (Join-Path $fixture.config 'approval_policies.toml') -Encoding utf8
    }
    Daemon $fixture start
    Until { (Api $fixture health).ok } "Fixture $side daemon did not start"
    $fixture.proxy = Spawn $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$listen",
        '--control', "$control", '--upstream', $fixture.address) $null
    Until {
        try { $null = Relay $fixture stats; $true } catch { $false }
    } "Fixture $side relay did not start"
    $fixture
}
function Register-Peer([switch]$altered) {
    $registration = @"
[[remotes]]
alias = "$alias"
url = "http://$($peer.relay)"
token = "$($peer.token)"
"@
    if ($altered) {
        $registration += @"

[[remotes]]
alias = "b8-extra"
url = "http://$($peer.relay)"
token = "$($peer.token)"
"@
    }
    Set-Content -LiteralPath (Join-Path $local.config 'remotes.toml') -Value $registration -Encoding utf8
    ((Invoke-FixtureCli $local @('daemon', 'registry', 'list')) | ConvertFrom-Json).snapshot.revision
}
function Docker-Checked([string[]]$arguments) {
    $result = & $docker @arguments
    Check ($LASTEXITCODE -eq 0) "Docker $($arguments[0]) failed ($LASTEXITCODE)"
    ($result -join [Environment]::NewLine).Trim()
}
function New-Container {
    $id = Docker-Checked @('run', '--pull=never', '-d', '--name', $containerName, '--label', "$fixtureLabel=$runId",
        '--entrypoint', '/bin/sleep', $image, '3600')
    Check ($id -cmatch '^[a-f0-9]{64}$') 'Docker did not return a full fixture ID'
    $containerIds.Add($id)
    $id
}
function Assert-Container([string]$id) {
    Check ($containerIds.Contains($id)) 'Refusing to operate on a Docker target outside this run'
    $label = Docker-Checked @('inspect', '--format', ('{{index .Config.Labels "' + $fixtureLabel + '"}}'), $id)
    Check ($label -ceq $runId) 'Docker fixture label changed'
}
function Remove-Container([string]$id) {
    Assert-Container $id
    [void](Docker-Checked @('rm', '-f', $id))
    [void]$containerIds.Remove($id)
}
function Target([string]$id) {
    $rows = @((Api $peer 'containers?includeStopped=true&runtime=docker').containers |
        Where-Object { $_.container_name -ceq $containerName })
    Check ($rows.Count -eq 1 -and $rows[0].container_id -cmatch '^[a-f0-9]{12,64}$' -and
        $id.StartsWith($rows[0].container_id, [StringComparison]::Ordinal)) 'Peer did not discover the dedicated fixture'
    $rows[0]
}
function Exec-Posts($fixture) {
    @((Relay $fixture stats).requests | Where-Object { $_.method -eq 'POST' -and $_.path -match '/local-exec$' })
}
function Verify-Count([int]$expected) {
    $broker = @(Exec-Posts $local)
    $device = @(Exec-Posts $peer)
    Check ($broker.Count -eq $expected -and $device.Count -eq $expected -and
        @($broker | Where-Object { $_.path -notmatch "^/remote-workflow/$alias/[0-9a-f]{64}/[0-9a-f-]{36}/local-exec$" }).Count -eq 0 -and
        @($device | Where-Object { $_.path -cne '/local-exec' }).Count -eq 0) "Expected $expected bound POSTs at each hop; broker=$($broker.Count), peer=$($device.Count)"
}
function Audit-For($fixture, [string]$marker) {
    @((Api $fixture 'audit?limit=100') | Where-Object { $_.command -like "*$marker*" })
}
function Check-Audit($target, [string]$marker, [int]$code) {
    $rows = @(Audit-For $peer $marker)
    Check ($rows.Count -eq 1 -and $rows[0].exit_code -eq $code -and $rows[0].host -ceq "local:docker:$($target.container_id)" -and
        @(Audit-For $local $marker).Count -eq 0) "Selected service did not have the unique audit result for $marker"
}
function Find($scope, [string]$id, [string]$name = '') {
    if (!$scope) { return }
    $property = [Windows.Automation.AutomationElement]::AutomationIdProperty
    $condition = [Windows.Automation.PropertyCondition]::new($property, $id)
    if ($name) {
        $byName = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $name)
        $condition = [Windows.Automation.AndCondition]::new($condition, $byName)
    }
    $scope.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
}
function Window([string]$title) {
    $byProcess = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)
    foreach ($item in [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, $byProcess)) {
        if ($item.Current.Name -eq $title) { return $item }
    }
}
function Enabled($scope, [string]$id) { ($item = Find $scope $id) -and $item.Current.IsEnabled }
function Label($scope, [string]$id) { if ($item = Find $scope $id) { $item.Current.Name } else { '' } }
function Click($scope, [string]$id, [string]$name = '') {
    $ready = @{ action = $null }
    Until {
        $item = Find $scope $id $name
        if (!$item -or !$item.Current.IsEnabled) { return $false }
        $ready.action = $item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern)
        $null -ne $ready.action
    } "Missing enabled control $id $name"
    $ready.action.Invoke()
}
function Value-Pattern($scope, [string]$id) {
    $item = Find $scope $id
    if (!$item) { return }
    $pattern = $null
    if ($item.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) { return $pattern }
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::IsValuePatternAvailableProperty, $true)
    $child = $item.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
    if ($child) { $child.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern) }
}
function Set-Text($scope, [string]$id, [string]$value) {
    Until { (Enabled $scope $id) -and ($pattern = Value-Pattern $scope $id) -and !$pattern.Current.IsReadOnly } "Missing editable text box $id"
    (Value-Pattern $scope $id).SetValue($value)
}
function Selection-Item($scope, [string]$pattern) {
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty, $true)
    foreach ($item in $scope.FindAll([Windows.Automation.TreeScope]::Descendants, $condition)) {
        if ($item.Current.IsEnabled -and $item.Current.Name -like $pattern) { return $item }
        $labels = $item.FindAll([Windows.Automation.TreeScope]::Children, [Windows.Automation.Condition]::TrueCondition)
        if ($item.Current.IsEnabled -and @($labels | Where-Object { $_.Current.Name -like $pattern }).Count) { return $item }
    }
}
function Select-Combo($scope, [string]$id, [string]$pattern) {
    Write-Host "Selecting $id · $pattern"
    Until { Enabled $scope $id } "Missing combo $id"
    $combo = Find $scope $id
    $expanded = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expanded.Expand()
    Until { (Selection-Item $combo $pattern) -or (Selection-Item $scope $pattern) } "Missing combo item $pattern in $id"
    $item = Selection-Item $combo $pattern
    if (!$item) { $item = Selection-Item $scope $pattern }
    $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    try { $expanded.Collapse() } catch [InvalidOperationException] {}
}

function Open-ContainerPane {
    Click $main ActivityTab
    Until { $null -ne (Selection-Item $main '容器') } 'Containers activity pane is missing'
    (Selection-Item $main '容器').GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Until { Enabled $main ContainerServiceTarget } 'Container service selector did not load'
}
function Container-Row {
    $list = Find $main ContainerList
    if ($list -and $list.Current.IsEnabled) { Selection-Item $list "*$containerName*" }
}
function Prefill($target) {
    Until { $null -ne (Container-Row) } 'Peer container missing in Activity'
    (Container-Row).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Click $main ContainerCapture
    Until { ($script:exec = Window '执行 · Agent2SSH') -and
        (Label $exec ExecContainerNotice) -like "*$alias*$($target.container_id)*" } 'Execution window did not show the bound service and target'
    Check (!(Enabled $exec ExecContainerTargets)) 'The workbench can switch the registered target through the local picker'
}
function Run-Container([string]$command, $target, [switch]$cancel) {
    Set-Text $exec ExecutionCommand $command
    Click $exec RunSingle
    Until { $null -ne (Find $exec ExecContainerConfirmSummary) } 'Container confirmation did not appear'
    $summary = Label $exec ExecContainerConfirmSummary
    foreach ($expected in @($alias, $target.container_name, $target.container_id, $target.platform, $target.context, $command)) {
        Check ($summary.Contains([string]$expected)) "Confirmation omitted $expected"
    }
    if ($cancel) { Click $exec CloseButton '取消' } else { Click $exec PrimaryButton '确认运行' }
}
function Refresh-Peer($target) {
    Click $main ContainerRefresh
    Prefill $target
}

try {
    [void](Docker-Checked @('image', 'inspect', $image))
    $id = New-Container
    # The broker sees a separate, unreachable runtime endpoint. The dedicated
    # container can be found and changed only through the selected peer.
    $local = Fixture 'local' "tcp://127.0.0.1:$(Free-Port)"
    $peer = Fixture 'peer'
    $target = Target $id
    $revision = Register-Peer
    $localInstance = (Api $local health).instance_id
    $remoteInstance = (Api $peer health).instance_id
    $route = "remote-workflow/$alias/$revision/$remoteInstance"
    Check ($localInstance -cne $remoteInstance) 'Fixture daemon instances must differ'
    $localContainers = $null
    try { $localContainers = Api $local 'containers?includeStopped=true&runtime=docker' }
    catch {
        if ([int]$_.Exception.Response.StatusCode -ne 400 -or $_.ErrorDetails.Message -notlike '*Docker list failed*') { throw }
    }
    Check (@($localContainers.containers |
        Where-Object { $_.container_name -ceq $containerName }).Count -eq 0) 'The local daemon unexpectedly sees the peer fixture'

    if ($TransportOnly) {
        $binding = Api $local 'remote-workflow/bind' @{ alias = $alias; registry = $revision } $localInstance
        Check ($binding.health.instance_id -ceq $remoteInstance -and $binding.service_management -and $binding.advanced) 'Bound peer access does not match'
        $discovered = Api $local "$route/containers?includeStopped=true&runtime=docker" $null $localInstance
        Check (@($discovered.containers | Where-Object { $_.id -ceq $target.id }).Count -eq 1) 'Bound discovery missed the fixture'
        $body = @{
            host = "local:docker:$($target.container_id)"
            command = "printf B8_DIRECT_OUT; printf B8_DIRECT_ERR >&2; echo B8_DIRECT >> $effectPath; exit 7"
            force = $false
            container_target = @{
                platform = $target.platform; context = $target.context; target_id = $target.id
                container_id = $target.container_id; namespace = $target.namespace; instance_id = $target.instance_id
                exec_binary = $target.exec_binary; exec_args = $target.exec_args
            }
        }
        $reply = Api $local "$route/local-exec" $body $localInstance -viaRelay
        Check ($reply.exit_code -eq 7 -and $reply.stdout -ceq 'B8_DIRECT_OUT' -and $reply.stderr -ceq 'B8_DIRECT_ERR') 'Unexpected bound execution receipt'
        Verify-Count 1
        Check-Audit $target 'B8_DIRECT' 7
        Assert-Container $id
        Check ((Docker-Checked @('exec', $id, 'cat', $effectPath)) -ceq 'B8_DIRECT') 'Bound execution did not leave exactly one effect'
        Pass 'Real bound discovery, execution, receipt, selected-service audit and in-container effect'
        return
    }

    $app = Spawn $exe @() $local -viaRelay
    Until { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start'
    $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    # Initial host discovery can reset the selected activity pane. Wait for both
    # the inventory and the first review reads before selecting Containers.
    Until {
        $paths = @((Relay $local stats).requests.path)
        $paths -contains '/hosts' -and $paths -contains '/approval/mode' -and
            $paths -contains '/gate' -and $paths -contains '/connections'
    } 'Initial host inventory and service reads did not finish'
    Open-ContainerPane
    Until { Enabled $main ContainerSearch } 'Local container discovery did not finish'
    Set-Text $main ContainerSearch $containerName
    Check (!(Container-Row)) 'The default local service exposed the peer container'
    Click $main ContainerServiceRefresh
    Until { Enabled $main ContainerServiceRefresh } 'Service registry refresh did not finish'
    Select-Combo $main ContainerServiceTarget $alias
    Until { (Enabled $main ContainerRefresh) -and (Container-Row) } 'Peer container discovery did not finish'
    Select-Combo $main ContainerRuntimeFilter 'docker'
    Until {
        @((Relay $local stats).requests | Where-Object {
            $_.method -eq 'GET' -and $_.path -like "/remote-workflow/$alias/*/containers?*runtime=docker*"
        }).Count -gt 0
    } 'The runtime filter did not reach the selected service'
    Prefill $target
    Check (!(Enabled $main ContainerCopyExec) -and !(Enabled $main ContainerStartService)) 'Local-only actions remained enabled for peer'
    Verify-Count 0
    Run-Container 'echo B8_CANCELLED' $target -cancel
    Until { (Label $exec ResultStatus) -like '*已取消容器运行*' } 'Cancellation was not shown'
    Verify-Count 0
    Run-Container "printf B8_STDOUT; printf B8_STDERR >&2; echo B8_SUCCESS >> $effectPath; exit 7" $target
    Until { (Label $exec ResultStatus) -like "*$alias*退出码 7*" } 'Exit code or selected service missing from the execution receipt'
    Check ((Value-Pattern $exec OutputBox).Current.Value -ceq 'B8_STDOUT' -and
        (Value-Pattern $exec ErrorBox).Current.Value -ceq 'B8_STDERR') 'Execution stdout or stderr differs'
    Verify-Count 1
    Check-Audit $target 'B8_SUCCESS' 7
    Assert-Container $id
    Check ((Docker-Checked @('exec', $id, 'cat', $effectPath)) -ceq 'B8_SUCCESS') 'Confirmed run did not leave one effect'
    Pass 'Local default, peer-only discovery, prefill, cancellation and one confirmed captured execution'

    [void](Api $peer 'gate/pause' @{ reason = 'B8 peer fixture gate' })
    Run-Container "echo B8_PAUSED >> $effectPath" $target
    Until { (Enabled $exec RunSingle) -and (Label $exec ResultStatus) -match 'paused|B8 peer fixture gate|423' } 'Selected service Gate did not refuse the command'
    Verify-Count 2
    [void](Api $peer 'gate/resume' @{})
    $approvalCommand = "echo B8_APPROVAL >> $effectPath"
    Run-Container $approvalCommand $target
    Until {
        @(Api $peer approvals | Where-Object { $_.status -eq 'pending' -and $_.command -ceq $approvalCommand }).Count -eq 1
    } 'Selected service did not raise the approval'
    $approval = Api $peer approvals | Where-Object { $_.status -eq 'pending' -and $_.command -ceq $approvalCommand }
    Check ($approval.host -ceq "local:docker:$($target.container_id)" -and
        @(Api $local approvals | Where-Object { $_.command -ceq $approvalCommand }).Count -eq 0) 'Approval target or daemon is wrong'
    [void](Api $peer "approvals/$($approval.id)/reject" @{})
    Until { (Enabled $exec RunSingle) -and (Label $exec ResultStatus) -match 'reject|denied|拒绝|403' } 'Approval rejection did not reach the workbench'
    Verify-Count 3
    Check ((Docker-Checked @('exec', $id, 'cat', $effectPath)) -ceq 'B8_SUCCESS') 'Gate or approval rejection changed the container'
    Pass 'Peer Gate and approval restricted the bound target with zero additional container effects'

    Assert-Container $id
    [void](Docker-Checked @('stop', '--time', '1', $id))
    Run-Container 'echo B8_STOPPED' $target
    Until { (Label $exec ResultStatus) -like '*容器未运行*未执行命令*' } 'Stopped target was not rejected'
    Verify-Count 3
    Click $main ContainerRefresh
    Until { (Enabled $main ContainerRefresh) -and !(Container-Row) } 'Stopped target remained in running-only discovery'
    $choice = Find $main ContainerIncludeStopped
    $choice.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    Until { $null -ne (Container-Row) } 'Include stopped did not discover the stopped fixture'
    (Container-Row).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Check (!(Enabled $main ContainerCapture)) 'Stopped discovery row can be executed'
    Assert-Container $id
    [void](Docker-Checked @('start', $id))
    Refresh-Peer $target

    Remove-Container $id
    $id = New-Container
    $replacement = Target $id
    Check ($replacement.container_id -cne $target.container_id) 'Replacement reused the fixture identity'
    Run-Container 'echo B8_REPLACED' $target
    Until { (Label $exec ResultStatus) -like '*同名容器已更换*未执行命令*' } 'Same-name replacement was not rejected'
    Verify-Count 3
    Refresh-Peer $replacement
    Remove-Container $id
    Run-Container 'echo B8_REMOVED' $replacement
    Until { (Label $exec ResultStatus) -like '*容器已移除*未执行命令*' } 'Deleted target was not rejected'
    Verify-Count 3
    Pass 'Stopped, removed and same-name replacement did not submit a POST'

    $id = New-Container
    $target = Target $id
    Refresh-Peer $target
    $newRevision = Register-Peer -altered
    Check ($newRevision -cne $revision) 'Fixture registry revision did not change'
    Run-Container 'echo B8_REGISTRY_CHANGED' $target
    Until { (Label $exec ResultStatus) -like '*登记已变化*未执行命令*' } 'Changed service registry did not prevent dispatch'
    Verify-Count 3
    Click $main ContainerServiceRefresh
    Prefill $target

    Daemon $peer stop
    Run-Container 'echo B8_OFFLINE' $target
    Until { (Label $exec ResultStatus) -like '*离线*未执行命令*' } 'Offline service did not refuse dispatch'
    Verify-Count 3
    Daemon $peer start
    Refresh-Peer $target
    $instanceBefore = (Api $peer health).instance_id
    Daemon $peer stop
    Daemon $peer start
    Check ((Api $peer health).instance_id -cne $instanceBefore) 'Peer fixture did not change instance'
    Run-Container 'echo B8_INSTANCE_CHANGED' $target
    Until { (Label $exec ResultStatus) -match '实例(或登记)?已变化.*未执行命令' } 'Peer instance change did not prevent dispatch'
    Verify-Count 3
    Pass 'Registration change, offline peer and daemon restart failed preflight before dispatch'

    Refresh-Peer $target
    [void](Relay $peer set @{ rules = @{ '/local-exec' = @{ method = 'POST'; mode = 'drop'; times = 1; exact = $true } } })
    Run-Container "echo B8_DROP >> $effectPath" $target
    Until { (Label $exec ResultStatus) -like '*执行结果未知*' } 'Dropped execution receipt was not marked unknown'
    Check (!(Enabled $exec RunSingle)) 'Unconfirmed target remained armed for execution'
    Verify-Count 4
    Check-Audit $target 'B8_DROP' 0
    Assert-Container $id
    Check ((Docker-Checked @('exec', $id, 'cat', $effectPath)) -ceq 'B8_DROP') 'Lost reply did not leave exactly one container effect'
    Pass 'Lost peer response yielded one broker request, one peer execution and an unknown outcome with no replay'

    $remoteInstance = (Api $peer health).instance_id
    $readPath = "/remote-workflow/$alias/$newRevision/$remoteInstance/containers"
    # Match only the listing. A prefix also matches the earlier /containers/runtimes read.
    [void](Relay $local set @{ rules = @{ $readPath = @{ method = 'GET'; mode = 'delay'; seconds = 3; times = 1; exact = $true } } })
    Click $main ContainerRefresh
    Until {
        @((Relay $local stats).requests | Where-Object { $_.path.StartsWith($readPath + '?') -and $_.mode -eq 'delay' }).Count -eq 1
    } 'Delayed peer discovery did not reach the relay'
    Select-Combo $main ContainerServiceTarget '本机'
    Until { (Enabled $main ContainerRefresh) -and !(Container-Row) } 'Local view reused the peer list'
    Start-Sleep -Milliseconds 3200
    Check (!(Container-Row) -and !(Enabled $main ContainerCapture)) 'A late peer result overwrote local discovery'
    Verify-Count 4
    Pass 'Changing services discarded an outstanding peer discovery response'
} catch {
    $failure = $_
    Write-Host "FAIL $($_.Exception.Message)"
    if ($exec) {
        try { Write-Host "Execution status: $(Label $exec ResultStatus)" } catch {}
    }
} finally {
    if ($app -and !$app.HasExited) {
        $app.Kill()
        [void]$app.WaitForExit(5000)
    }
    foreach ($fixture in $fixtures) {
        if ($fixture.proxy -and !$fixture.proxy.HasExited) {
            $side = Split-Path -Leaf $fixture.config
            try { Report "$side-request-trace.json" @((Relay $fixture stats).requests) }
            catch { Write-Host "Fixture $side trace unavailable" }
            $fixture.proxy.Kill()
            [void]$fixture.proxy.WaitForExit(5000)
        }
        if ($fixture.started) {
            try { Daemon $fixture stop }
            catch { if (!$failure) { $failure = $_ }; Write-Host 'Fixture daemon cleanup failed' }
        }
    }
    foreach ($containerId in $containerIds.ToArray()) {
        try { Remove-Container $containerId }
        catch { if (!$failure) { $failure = $_ }; Write-Host "Fixture Docker cleanup failed: $($_.Exception.Message)" }
    }
    Report 'result.json' @{
        package = $packageRoot
        executable_sha256 = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
        transport_only = $TransportOnly.IsPresent
        checks = $checks.ToArray()
        failure = if ($failure) { $failure.Exception.Message } else { $null }
    }
    $resolved = (Resolve-Path -LiteralPath $temp).Path
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved).StartsWith('a2s-b8-containers-review-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    if ($TransportOnly -and $failure) { throw $failure }
}
if ($failure) { throw $failure }
