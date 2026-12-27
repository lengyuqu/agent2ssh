#requires -Version 7.0
<#
.SYNOPSIS
  Exercises the local environment editor and Docker command capture in the unpacked WinUI package.
  Run on an interactive desktop with Python and the existing agent2ssh-windows-sshd:local Docker image.
  The test honors DOCKER_HOST and creates its own profile, daemon, loopback relay and containers.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class LocalReviewWindow {
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
}
'@

$root = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $root 'tools/agent2ssh.exe'
$exe = Join-Path $root 'Agent2SSHNative.exe'
foreach ($file in $cli, $exe) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$docker = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$image = 'agent2ssh-windows-sshd:local'
$runId = [Guid]::NewGuid().ToString('N')
$containerName = "a2s-b7-local-$($runId.Substring(0, 12))"
$fixtureLabel = 'io.agent2ssh.b7-local-test'
$fixtureIds = [Collections.Generic.List[string]]::new()
$results = [Collections.Generic.List[string]]::new()
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $root) "local-review-$($runId.Substring(0, 12))" }
$output = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b7-local-review-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$work = [IO.Directory]::CreateDirectory((Join-Path $temp 'work with spaces')).FullName
$environmentFile = Join-Path $config 'environments.toml'
$app = $main = $exec = $editor = $relay = $failure = $null
$started = $false
$usedPorts = [Collections.Generic.HashSet[int]]::new()

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $results.Add($message); Write-Host "PASS $message" }
function Until([scriptblock]$predicate, [string]$message, [int]$seconds = 25) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $predicate) { return } }
        catch [Windows.Automation.ElementNotAvailableException], [Net.Http.HttpRequestException] {}
        Start-Sleep -Milliseconds 140
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Free-Port {
    do {
        $socket = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $socket.Start()
        try { $port = $socket.LocalEndpoint.Port } finally { $socket.Stop() }
    } until ($usedPorts.Add($port))
    $port
}
function Report([string]$name, $data) {
    ConvertTo-Json -InputObject $data -Depth 16 | Set-Content -LiteralPath (Join-Path $output $name) -Encoding utf8
}
function Start-Isolated([string]$file, [string[]]$arguments, [string]$address, [switch]$hidden) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.WorkingDirectory = Split-Path -Parent $file
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $hidden.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $start.Environment['AGENT2SSH_CONFIG_DIR'] = $config
    $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
    $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $address
    [Diagnostics.Process]::Start($start)
}
function Daemon([string]$operation) {
    $process = Start-Isolated $cli @('daemon', $operation) $daemonAddress -hidden
    try {
        Check ($process.WaitForExit(25000)) "Fixture daemon $operation timed out"
        Check ($process.ExitCode -eq 0) "Fixture daemon $operation failed ($($process.ExitCode))"
    } finally {
        if (!$process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}
function Api([string]$path, $body = $null) {
    $args = @{ Uri = "http://$daemonAddress/$path"; NoProxy = $true; TimeoutSec = 8 }
    if ($path -ne 'health') {
        $token = [IO.File]::ReadAllText((Join-Path $config 'daemon.token')).Trim()
        $args.Headers = @{ Authorization = "Bearer $token" }
    }
    if ($null -ne $body) {
        $args.Method = 'Post'
        $args.ContentType = 'application/json'
        $args.Body = ConvertTo-Json -InputObject $body -Depth 12 -Compress
    }
    Invoke-RestMethod @args
}
function Relay([string]$operation, [hashtable]$extra = @{}) {
    Invoke-RestMethod "$controlUrl/$operation" -Method Post -NoProxy -TimeoutSec 5 -ContentType 'application/json' -Body (
        (@{ op = $operation } + $extra) | ConvertTo-Json -Depth 12 -Compress)
}
function Exec-Requests { @((Relay stats).requests | Where-Object { $_.method -eq 'POST' -and $_.path -ceq '/local-exec' }) }
function Docker-Checked([string[]]$arguments) {
    $text = & $docker @arguments
    Check ($LASTEXITCODE -eq 0) "Docker $($arguments[0]) failed ($LASTEXITCODE)"
    ($text -join "`n").Trim()
}
function New-Fixture {
    $id = Docker-Checked @('run', '--pull=never', '-d', '--name', $containerName, '--label', "$fixtureLabel=$runId",
        '--entrypoint', '/bin/sleep', $image, '3600')
    Check ($id -cmatch '^[a-f0-9]{64}$') 'Docker did not return a full fixture container ID'
    $fixtureIds.Add($id)
    $id
}
function Confirm-Fixture([string]$id) {
    Check ($fixtureIds.Contains($id) -and $id -cmatch '^[a-f0-9]{64}$') 'Refusing a Docker target outside this run'
    $label = Docker-Checked @('inspect', '--format', ('{{index .Config.Labels "' + $fixtureLabel + '"}}'), $id)
    Check ($label -ceq $runId) 'Docker target does not have this run label'
}
function Fixture-DiscoveryId([string]$dockerId) {
    $discovered = @((Api 'containers?includeStopped=true&runtime=docker').containers |
        Where-Object { $_.container_name -ceq $containerName })
    Check ($discovered.Count -eq 1 -and $discovered[0].container_id -cmatch '^[a-f0-9]{12,64}$' -and
        $dockerId.StartsWith($discovered[0].container_id, [StringComparison]::Ordinal)) 'Daemon did not discover the dedicated container ID'
    $discovered[0].container_id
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
    $ready = @{}
    Until {
        $comboNode = Find $scope $id
        $expand = $null
        if (!$comboNode -or !$comboNode.Current.IsEnabled -or $comboNode.Current.IsOffscreen -or
            !$comboNode.TryGetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern, [ref]$expand)) { return $false }
        $ready.node = $comboNode
        $ready.pattern = $expand
        return $true
    } "Missing combo $id"
    $combo = $ready.node
    $expanded = $ready.pattern
    $expanded.Expand()
    Until { (Selection-Item $combo $pattern) -or (Selection-Item $scope $pattern) } "Missing combo item $pattern in $id"
    $item = Selection-Item $combo $pattern
    if (!$item) { $item = Selection-Item $scope $pattern }
    $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    try { $expanded.Collapse() } catch [InvalidOperationException] {}
}
function Close-Window($scope) {
    [void][LocalReviewWindow]::PostMessage([IntPtr]$scope.Current.NativeWindowHandle, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
}
function Start-Desktop {
    $script:app = Start-Isolated $exe @() $proxyAddress
    Until { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start'
    $script:main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
}
function Open-Editor {
    Until {
        if (Window '执行 · Agent2SSH') { $true }
        elseif (($button = Find $main ExecuteButton) -and $button.Current.IsEnabled) {
            $button.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
            $false
        } else { $false }
    } 'Execution workbench did not open'
    $script:exec = Window '执行 · Agent2SSH'
    Click $exec LocalEnvironmentsManage
    Until { $null -ne (Window '本机执行环境 · Agent2SSH') } 'Local environment editor did not open'
    $script:editor = Window '本机执行环境 · Agent2SSH'
    Until { (Enabled $editor LocalEnvironmentEditorAdd) -and (Label $editor LocalEnvironmentEditorStatus) -like '已读取本机环境*' } 'Editor did not load the isolated profile'
}
function Save-Draft([switch]$cancel) {
    Click $editor LocalEnvironmentEditorSave
    Until { $null -ne (Find $editor LocalEnvironmentEditorSummary) } 'Save preview did not open'
    if ($cancel) { Click $editor CloseButton '取消' } else { Click $editor PrimaryButton '确认保存' }
    Until { !(Find $editor LocalEnvironmentEditorSummary) } 'Save preview did not close'
}
function Select-Local {
    # The catalog refresh runs asynchronously, and includes Windows shell
    # discovery. Do not open the drop-down against its old ItemsSource.
    Until { !(Window '本机执行环境 · Agent2SSH') -and
        (Label $exec LocalEnvironmentNote) -like '*1 个自定义*' } 'Environment catalog did not refresh after save'
    $toggle = (Find $exec ExecutionLocalMode).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
    if ($toggle.Current.ToggleState -ne [Windows.Automation.ToggleState]::On) { $toggle.Toggle() }
    Select-Combo $exec LocalTarget '*b7fixture*'
    Until {
        $picker = Find $exec LocalTarget
        if (!$picker) { return $false }
        $items = $picker.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        $items.Count -eq 1 -and $items[0].Current.Name -like '*local:b7fixture*'
    } 'The custom environment was not selected'
}
function Choose-Container {
    Click $exec ExecContainerTargets
    Select-Combo $exec ExecContainerRuntime 'docker'
    Select-Combo $exec ExecContainerList "*$containerName*"
    Click $exec PrimaryButton '选择容器'
    Until { (Label $exec ExecContainerNotice) -like "*$containerName*" } 'Container target not selected'
}
function Run-Container([string]$command, [string]$id, [switch]$cancel) {
    Set-Text $exec ExecutionCommand $command
    Click $exec RunSingle
    Until { (Label $exec ExecContainerConfirmSummary) -like "*$id*" } 'Confirmation omitted the stable container ID'
    if ($cancel) { Click $exec CloseButton '取消' } else { Click $exec PrimaryButton '确认运行' }
}

$daemonAddress = "127.0.0.1:$(Free-Port)"
$proxyPort = Free-Port
$proxyAddress = "127.0.0.1:$proxyPort"
$controlUrl = "http://127.0.0.1:$(Free-Port)"

try {
    Docker-Checked @('image', 'inspect', $image) | Out-Null
    $firstId = New-Fixture
    @'
mode = "ask"

[[policies]]
name = "B7 capture approval"
command_pattern = "*A2S_B7_NEEDS_APPROVAL*"
requires_approval = true
'@ | Set-Content -LiteralPath (Join-Path $config 'approval_policies.toml') -Encoding utf8
    $started = $true
    Daemon start
    $initialHealth = Api health
    Check ($initialHealth.ok -and $initialHealth.capabilities -contains 'local-environments.list' -and
        $initialHealth.capabilities -contains 'containers.capture-target') 'Fixture daemon lacks B7 capabilities'
    $firstTargetId = Fixture-DiscoveryId $firstId
    $relay = Start-Isolated $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$proxyPort",
        '--upstream', $daemonAddress, '--control', ([uri]$controlUrl).Port.ToString()) $daemonAddress -hidden
    Until {
        try { (Invoke-RestMethod "http://$proxyAddress/health" -NoProxy -TimeoutSec 2).ok } catch { $false }
    } 'Fixture request relay did not start'
    Start-Desktop
    Open-Editor

    Click $editor LocalEnvironmentEditorAdd
    Set-Text $editor LocalEnvironmentEditorId 'INVALID ID'
    Until { (Label $editor LocalEnvironmentEditorValidation) -like '*环境 ID*' -and !(Enabled $editor LocalEnvironmentEditorSave) } 'Invalid ID did not block save'
    Set-Text $editor LocalEnvironmentEditorId 'b7fixture'
    Select-Combo $editor LocalEnvironmentEditorBase 'cmd'
    Set-Text $editor LocalEnvironmentEditorWorkingDir $work
    Set-Text $editor LocalEnvironmentEditorPrelude 'set "A2S_B7_PRE=from-prelude"'
    Click $editor LocalEnvironmentEditorAddVariable
    Set-Text $editor LocalEnvironmentEditorVariableName0 'A2S_B7_VALUE'
    Set-Text $editor LocalEnvironmentEditorVariableValue0 'from-variable'
    Save-Draft -cancel
    Check (!(Test-Path -LiteralPath $environmentFile)) 'Cancelling save wrote a file'
    Until { Enabled $editor LocalEnvironmentEditorSave } 'Save cancellation did not release the editor'
    Start-Sleep -Milliseconds 350
    Close-Window $editor
    Click $editor CloseButton '继续编辑'
    Until { Enabled $editor LocalEnvironmentEditorSave } 'Closing cancellation discarded the environment draft'
    Save-Draft
    Until { (Label $editor LocalEnvironmentEditorStatus) -like '已保存环境*b7fixture*' } 'Environment save did not return a receipt'
    Check (@(Exec-Requests).Count -eq 0) 'Editor operations invoked local execution'
    Click $editor LocalEnvironmentEditorClose
    Select-Local
    Set-Text $exec ExecutionCommand 'cd & echo %A2S_B7_VALUE% & set A2S_B7_PRE'
    Click $exec RunSingle
    Until { ($text = (Value-Pattern $exec OutputBox).Current.Value) -like "*$work*from-variable*A2S_B7_PRE=from-prelude*" -and
        (Label $exec ResultStatus) -like '*成功*' } 'Saved environment did not affect a real local execution'
    Pass 'Validation, save and close cancellation, catalog refresh, working directory, environment variables and prelude'

    Open-Editor
    Click $editor LocalEnvironmentEditorRow-b7fixture
    Set-Text $editor LocalEnvironmentEditorDescription 'keep this conflicted draft'
    $toml = [IO.File]::ReadAllText($environmentFile)
    Check ($toml.Contains('[[environment]]')) 'Saved environment table is missing'
    [IO.File]::WriteAllText($environmentFile, $toml.Replace('[[environment]]', "[[environment]]`nfixture_metadata = `"preserve-this`""))
    $externalHash = (Get-FileHash -LiteralPath $environmentFile).Hash
    Save-Draft
    Until { (Label $editor LocalEnvironmentEditorStatus) -like '*外部修改*' } 'External edit did not cause a conflict'
    Check ((Value-Pattern $editor LocalEnvironmentEditorDescription).Current.Value -ceq 'keep this conflicted draft' -and
        $externalHash -eq (Get-FileHash -LiteralPath $environmentFile).Hash) 'Conflict clobbered draft or outside file'
    Click $editor LocalEnvironmentEditorReload
    Click $editor PrimaryButton '放弃并读取'
    Until { (Label $editor LocalEnvironmentEditorStatus) -like '已读取本机环境*' -and (Enabled $editor LocalEnvironmentEditorAdd) } 'Failed to reload external edit'
    Set-Text $editor LocalEnvironmentEditorDescription 'persisted after restart'
    Save-Draft
    Until { (Label $editor LocalEnvironmentEditorStatus) -like '已保存环境*' } 'Editing a known field did not save'
    Check ([IO.File]::ReadAllText($environmentFile).Contains('preserve-this')) 'Known-field update lost metadata from the file'
    Set-Text $editor LocalEnvironmentEditorDescription 'discard only on main exit'
    Close-Window $main
    Until { (Label $main ExitSummaryText) -like '*本机环境未保存草稿*' } 'Main exit did not list the local environment draft'
    Click $main PrimaryButton '退出'
    Check ($app.WaitForExit(20000)) 'Confirmed exit did not close environment and execution windows'
    $app.Dispose()
    $app = $null
    Daemon stop
    Daemon start
    Check ((Api health).instance_id -ne $initialHealth.instance_id) 'Fixture daemon did not restart'
    Start-Desktop
    Open-Editor
    Click $editor LocalEnvironmentEditorRow-b7fixture
    Until { (Value-Pattern $editor LocalEnvironmentEditorDescription).Current.Value -ceq 'persisted after restart' } 'Persisted environment did not read back after restart'
    Click $editor LocalEnvironmentEditorDelete
    Click $editor PrimaryButton '确认删除'
    Until { (Label $editor LocalEnvironmentEditorStatus) -like '已删除环境*b7fixture*' -and !(Find $editor LocalEnvironmentEditorRow-b7fixture) } 'Deletion did not persist'
    Check (![IO.File]::ReadAllText($environmentFile).Contains('b7fixture')) 'Deleted definition is still present'
    Until { @((Api 'local-environments').environments | Where-Object id -eq 'local:b7fixture').Count -eq 0 } 'Daemon catalog retained deleted environment'
    Click $editor LocalEnvironmentEditorClose
    Pass 'External change conflict preserved the draft, known-field edits kept unknown data, main exit protected the draft, restart read back the save, and deletion persisted'

    # The main containers page offers capture without changing the existing copy action.
    Click $main ActivityTab
    Until { $null -ne (Selection-Item $main '容器') } 'Containers activity tab not present'
    (Selection-Item $main '容器').GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Set-Text $main ContainerSearch $containerName
    Until { ($list = Find $main ContainerList) -and (Selection-Item $list "*$containerName*") } 'Dedicated container missing in Activity'
    (Selection-Item (Find $main ContainerList) "*$containerName*").GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Check (Enabled $main ContainerCopyExec) 'Existing PowerShell copy action is unavailable'
    $before = @(Exec-Requests).Count
    Click $main ContainerCapture
    Until { (Label $exec ExecContainerNotice) -like "*$firstTargetId*" } 'Activity did not prefill the stable container target'
    Check (@(Exec-Requests).Count -eq $before) 'Selecting a container submitted a command'
    Run-Container 'echo A2S_B7_CANCELLED' $firstTargetId -cancel
    Until { (Label $exec ResultStatus) -like '*已取消容器运行*' } 'Container run cancellation not shown'
    Check (@(Exec-Requests).Count -eq $before) 'Cancelled confirmation submitted a command'
    Run-Container 'echo A2S_B7_STDOUT; echo A2S_B7_STDERR >&2; exit 7' $firstTargetId
    Until { (Label $exec ResultStatus) -like '*退出码 7*' } 'Container failure exit code did not reach the workbench'
    Check ((Value-Pattern $exec OutputBox).Current.Value -like '*A2S_B7_STDOUT*' -and
        (Value-Pattern $exec ErrorBox).Current.Value -like '*A2S_B7_STDERR*' -and @(Exec-Requests).Count -eq ($before + 1)) 'Container output or request count differs'
    Pass 'Activity prefill and cancellation sent no command; one confirmed run captured stdout, stderr and exit code'

    [void](Api 'gate/pause' @{ reason = 'B7 fixture gate' })
    Run-Container 'echo A2S_B7_PAUSED' $firstTargetId
    Until { (Label $exec ResultStatus) -match 'paused|B7 fixture gate|已暂停|423' } 'Paused gate did not refuse local container dispatch'
    [void](Api 'gate/resume' @{})
    Run-Container 'echo A2S_B7_NEEDS_APPROVAL' $firstTargetId
    Until { @(Api approvals | Where-Object { $_.status -eq 'pending' -and $_.command -eq 'echo A2S_B7_NEEDS_APPROVAL' }).Count -eq 1 } 'Container command did not enter the approval flow'
    $approval = Api approvals | Where-Object { $_.status -eq 'pending' -and $_.command -eq 'echo A2S_B7_NEEDS_APPROVAL' }
    Check ($approval.host -ceq "local:docker:$firstTargetId") 'Approval did not bind the discovered container ID'
    [void](Api "approvals/$($approval.id)/reject" @{})
    Until { (Enabled $exec RunSingle) -and (Label $exec ResultStatus) -match 'reject|denied|拒绝|403' } 'Rejected approval did not reach workbench'
    Pass 'The real daemon paused and rejected the bound capture through its normal Gate and approval flow'

    Confirm-Fixture $firstId
    Docker-Checked @('stop', '--time', '1', $firstId) | Out-Null
    $before = @(Exec-Requests).Count
    Run-Container 'echo A2S_B7_STOPPED' $firstTargetId
    Until { (Label $exec ResultStatus) -like '*容器未运行*未执行命令*' } 'Stopped fixture was not refused'
    Check (@(Exec-Requests).Count -eq $before) 'Stopped target was submitted'
    Docker-Checked @('start', $firstId) | Out-Null
    Choose-Container
    Confirm-Fixture $firstId
    Docker-Checked @('rm', '-f', $firstId) | Out-Null
    $fixtureIds.Remove($firstId) | Out-Null
    $replacement = New-Fixture
    $replacementTargetId = Fixture-DiscoveryId $replacement
    Check ($replacementTargetId -cne $firstTargetId) 'Fixture replacement reused the ID'
    Run-Container 'echo A2S_B7_REPLACED' $firstTargetId
    Until { (Label $exec ResultStatus) -like '*同名容器已更换*未执行命令*' } 'Same-name replacement was not refused'
    Check (@(Exec-Requests).Count -eq $before) 'Same-name replacement was submitted'

    Choose-Container
    Confirm-Fixture $replacement
    Docker-Checked @('rm', '-f', $replacement) | Out-Null
    $fixtureIds.Remove($replacement) | Out-Null
    Run-Container 'echo A2S_B7_REMOVED' $replacementTargetId
    Until { (Label $exec ResultStatus) -like '*容器已移除*未执行命令*' } 'Removed fixture was not refused'
    Check (@(Exec-Requests).Count -eq $before) 'Removed target was submitted'
    Pass 'Workbench selection reverified stopped, removed, and same-name replacement targets before submitting'

    $replacement = New-Fixture
    $replacementTargetId = Fixture-DiscoveryId $replacement
    Choose-Container
    [void](Relay set @{ rules = @{ '/local-exec' = @{ method = 'POST'; mode = 'drop'; times = 1; exact = $true } } })
    Run-Container "echo A2S_B7_DROP >> /tmp/a2s-b7-$runId" $replacementTargetId
    Until { (Label $exec ResultStatus) -like '*容器运行结果未确认*' } 'Lost response incorrectly reported a known outcome'
    Confirm-Fixture $replacement
    $effect = Docker-Checked @('exec', $replacement, 'cat', "/tmp/a2s-b7-$runId")
    Check ($effect -ceq 'A2S_B7_DROP' -and @(Exec-Requests).Count -eq ($before + 1)) 'Lost outcome replayed or missed the real capture already performed'
    Pass 'Dropping the real execution response left one request and one in-container effect'
} catch {
    $failure = $_
    Write-Host "FAIL $($_.Exception.Message)"
    if ($app -and !$app.HasExited) {
        try { Write-Host "Editor status: $(Label $editor LocalEnvironmentEditorStatus) / Execution status: $(Label $exec ResultStatus)" } catch {}
    }
} finally {
    if ($relay -and !$relay.HasExited) {
        try { Report 'request-trace.json' @((Relay stats).requests) } catch { Write-Host 'Fixture request trace unavailable' }
    }
    Report 'result.json' @{
        package = $root
        executable_sha256 = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
        results = $results.ToArray()
        failure = if ($failure) { $failure.Exception.Message } else { $null }
    }
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    if ($relay -and !$relay.HasExited) { $relay.Kill(); [void]$relay.WaitForExit(5000) }
    if ($started) { try { Daemon stop } catch { Write-Host "Fixture daemon cleanup: $($_.Exception.Message)" } }
    foreach ($id in $fixtureIds) {
        try { Confirm-Fixture $id; Docker-Checked @('rm', '-f', $id) | Out-Null }
        catch { Write-Host "Fixture container cleanup: $($_.Exception.Message)" }
    }
    $resolved = (Resolve-Path -LiteralPath $temp).Path
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved).StartsWith('a2s-b7-local-review-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
if ($failure) { throw $failure }
