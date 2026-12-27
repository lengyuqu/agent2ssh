#requires -Version 7.3
<#
  pwsh -STA -File review-b8-environments.ps1 -Package <folder> -OutputDirectory <evidence>
  -FixtureOnly checks the daemon contract without opening WinUI.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$FixtureOnly)

$ErrorActionPreference = 'Stop'
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$exe = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA.' }
    Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class EnvironmentReviewWindow {
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint m, IntPtr w, IntPtr l);
}
"@
}
foreach ($file in $exe, $cli) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b8-environments-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) ('b8-environments-' + [Guid]::NewGuid().ToString('N')) }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$stages = [Collections.Generic.List[string]]::new()
$aliasName = 'b8-environment-peer'
$definitionId = 'same-id'
$originalValue = 'fixture-hidden-value'
$originalPrelude = 'set "A2S_B8_PRE=fixture-hidden-prelude"'
$editorRoute = '/local-environments/editor'
$envId = 'LocalEnvironmentEditor'
$failure = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 28) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } }
        catch [System.Windows.Automation.ElementNotAvailableException], [System.Net.Http.HttpRequestException],
            [Microsoft.PowerShell.Commands.HttpResponseException] {}
        Start-Sleep -Milliseconds 125
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Save-Evidence([string]$name, $data) {
    ConvertTo-Json -InputObject $data -Depth 18 | Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8
}
function Port {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
function Spawn([string]$file, [string[]]$arguments, $service, [switch]$relay, [switch]$redirect) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -ne $exe
    $start.WorkingDirectory = if ($file -eq $exe -or $file -eq $cli) { Split-Path $file } else { $temp }
    $start.RedirectStandardOutput = $start.RedirectStandardError = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if ($service) {
        $start.Environment['AGENT2SSH_CONFIG_DIR'] = $service.config
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $service.config 'layout'
        $start.Environment['APPDATA'] = $service.config
        $start.Environment['LOCALAPPDATA'] = $service.config
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = if ($relay) { $service.relay } else { $service.address }
    }
    $process = [Diagnostics.Process]::Start($start)
    $children.Add($process)
    $process
}
function Invoke-FixtureCli($service, [string[]]$arguments) {
    $process = Spawn $cli $arguments $service -redirect
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    Check ($process.WaitForExit(20000) -and $process.ExitCode -eq 0) "Fixture CLI $($arguments -join ' ') failed."
    # The detached daemon can keep inherited pipes open on Windows.
    if ($arguments[0] -eq 'daemon' -and $arguments[1] -in 'start', 'stop') { return }
    Check ($stdout.Wait(5000) -and $stderr.Wait(5000)) 'Fixture CLI output did not close.'
    $stdout.GetAwaiter().GetResult()
}
function Api($service, [string]$path, [string]$method = 'GET', $data = $null, [string]$instance = '', [switch]$allowError) {
    $params = @{ Uri = "http://$($service.address)$path"; Method = $method; NoProxy = $true; TimeoutSec = 25
        Headers = @{ Authorization = "Bearer $($service.token)" } }
    if ($instance) { $params.Headers['x-agent2ssh-workflow-instance'] = $instance }
    if ($null -ne $data) { $params.ContentType = 'application/json'; $params.Body = ConvertTo-Json $data -Depth 15 -Compress }
    if ($allowError) { $params.SkipHttpErrorCheck = $true; return (Invoke-WebRequest @params) }
    Invoke-RestMethod @params
}
function Relay($service, [string]$operation, [hashtable]$extra = @{}) {
    $body = (@{ op = $operation } + $extra) | ConvertTo-Json -Depth 10 -Compress
    Invoke-RestMethod -Uri "http://$($service.control)/$operation" -Method Post -NoProxy -TimeoutSec 5 -ContentType 'application/json' -Body $body
}
function Fixture([string]$side) {
    $service = @{ config = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName
        address = "127.0.0.1:$(Port)"; relay = "127.0.0.1:$(Port)"; control = "127.0.0.1:$(Port)" }
    $service.file = Join-Path $service.config 'environments.toml'
    @"
[[environment]]
id = "$definitionId"
description = "$side baseline"
base = "cmd"
prelude = '$originalPrelude'
[environment.env]
A2S_B8_VALUE = "$originalValue-$side"
"@ | Set-Content -LiteralPath $service.file -Encoding utf8
    $services.Add($service)
    $null = Invoke-FixtureCli $service @('daemon', 'start')
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    Await { (Api $service '/health').ok } "Daemon fixture $side did not become healthy."
    $service.health = Api $service '/health'
    Check ('remote.workflow.service_management' -in $service.health.capabilities) "Fixture $side lacks service management."
    $null = Spawn $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'),
        '--listen', $service.relay.Split(':')[1], '--upstream', $service.address,
        '--control', $service.control.Split(':')[1]) $null -redirect
    Await { $null -ne (Relay $service stats) } "Could not open fixture proxy for $side."
    $service
}
function Route {
    $registry = (Invoke-FixtureCli $local @('daemon', 'registry', 'list') | ConvertFrom-Json).snapshot.revision
    $binding = Api $local '/remote-workflow/bind' POST @{ alias = $aliasName; registry = $registry } $local.health.instance_id
    Check ($binding.service_management -and $binding.trusted_service_management -and
        $binding.health.instance_id -ceq $peer.health.instance_id) 'Fixture did not bind to the registered peer.'
    "/remote-workflow/$aliasName/$registry/$($binding.health.instance_id)$editorRoute"
}
function Bound([string]$path, [string]$method = 'GET', $body = $null, [switch]$allowError) {
    Api $local $path $method $body $local.health.instance_id -allowError:$allowError
}
function Hash($service) { (Get-FileHash -LiteralPath $service.file).Hash }
function Peer-File { Get-Content -LiteralPath $peer.file -Raw }
function Record([string]$name, [int]$previews, [int]$writes) {
    $peerRequests = @((Relay $peer stats).requests | Where-Object path -like "$editorRoute*")
    $localRequests = @((Relay $local stats).requests | Where-Object path -like "*$editorRoute*")
    Check (@($peerRequests | Where-Object { $_.method -eq 'POST' -and $_.path -ceq "$editorRoute/preview" }).Count -eq $previews) "$name peer preview count"
    Check (@($peerRequests | Where-Object { $_.method -eq 'PUT' -and $_.path -ceq $editorRoute }).Count -eq $writes) "$name peer write count"
    Check (!($localRequests | Where-Object { $_.method -eq 'PUT' -and $_.path -ceq $editorRoute }) -and
        (Hash $local) -ceq $localHash) "$name changed the local file or used an unbound write."
    Save-Evidence $name @{ peer_requests = $peerRequests; local_requests = $localRequests; peer_file_sha256 = Hash $peer
        local_file_sha256 = Hash $local }
    $stages.Add($name)
    Write-Host "PASS $name"
}
function Reset-Trace {
    $null = Relay $local reset
    $null = Relay $peer reset
}

function Property([string]$field, $value) {
    $property = switch ($field) {
        id { [Windows.Automation.AutomationElement]::AutomationIdProperty }
        name { [Windows.Automation.AutomationElement]::NameProperty }
        pid { [Windows.Automation.AutomationElement]::ProcessIdProperty }
        selectable { [Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $value)
}
function Find($scope, $condition) {
    if ($scope) { $scope.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition) }
}
function Ui($scope, [string]$id) { Find $scope (Property id $id) }
function Ready($scope, [string]$id) {
    $found = @{}
    Await { $found.node = Ui $scope $id; $found.node -and $found.node.Current.IsEnabled } "Unavailable control $id"
    $found.node
}
function Invoke-Element($node) { $node.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Click($scope, [string]$id) { Invoke-Element (Ready $scope $id) }
function Dialog([string]$label, $scope = $editor) {
    $found = @{}
    $id = if ($label -in '取消', '继续编辑') { 'CloseButton' } else { 'PrimaryButton' }
    $dialogButton = [Windows.Automation.AndCondition]::new((Property name $label), (Property id $id))
    Await { $found.node = Find $scope $dialogButton; $found.node -and $found.node.Current.IsEnabled } "Missing dialog action $label"
    Invoke-Element $found.node
}
function Field([string]$id) {
    $item = Ready $editor ($envId + $id)
    $pattern = $null
    if ($item.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) { return $pattern }
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::IsValuePatternAvailableProperty, $true)
    (Find $item $condition).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
}
function Set-Field([string]$id, [string]$value) { (Field $id).SetValue($value) }
function Status { if ($node = Ui $editor ($envId + 'Status')) { $node.Current.Name } }
function Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, (Property pid $app.Id))
}
function Find-Editor { Windows | Where-Object { Ui $_ ($envId + 'Source') } | Select-Object -First 1 }
function Open-Desktop {
    $script:app = Spawn $exe @() $local -relay
    Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
    $script:main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    $found = @{}
    # WinUI can render the button before initial daemon discovery supplies an inventory.
    # Re-open only this navigation entry, never a preview or write.
    Await {
        $found.execution = Windows | Where-Object { $_.Current.Name -eq '执行 · Agent2SSH' } | Select-Object -First 1
        if ($found.execution) { return $true }
        $button = Ui $main ExecuteButton
        if ($button -and $button.Current.IsEnabled) { Invoke-Element $button }
        return $false
    } 'Execution workbench did not open.'
    Click $found.execution LocalEnvironmentsManage
    Await { $script:editor = Find-Editor; $null -ne $editor } 'Environment editor did not open.'
    Await { (Status) -like '已读取本机环境*' } 'Editor did not default to the local environment.'
}
function Select-Combo([string]$id, [string]$label) {
    $combo = Ready $editor ($envId + $id)
    $expand = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    Await {
        $condition = Property selectable $true
        $items = @($combo.FindAll([Windows.Automation.TreeScope]::Descendants, $condition)) +
            @($editor.FindAll([Windows.Automation.TreeScope]::Descendants, $condition))
        foreach ($item in $items) {
            if ($item.Current.IsEnabled -and ($item.Current.Name -ceq $label -or (Find $item (Property name $label)))) {
                $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
                return $true
            }
        }
        $false
    } "No item $label in $id"
    try { $expand.Collapse() } catch [InvalidOperationException], [Windows.Automation.ElementNotAvailableException] {}
}
function Open-Peer {
    Select-Combo Source "登记服务 · $aliasName"
    Await { (Status) -like '已读取登记服务*' } 'Environment editor did not open the peer.'
}
function Preview([string]$action = 'Save') {
    Click $editor ($envId + $action)
    Await { $null -ne (Ui $editor ($envId + 'Summary')) } 'The remote preview did not open.'
    $summary = (Ui $editor ($envId + 'Summary')).Current.Name
    Check ($summary -like "*$aliasName*" -and $summary -notlike "*$originalValue*" -and
        $summary -notlike '*fixture-hidden-prelude*') 'The preview leaked hidden fields or omitted the source.'
}
function Close-Desktop {
    [void][EnvironmentReviewWindow]::PostMessage([IntPtr]$main.Current.NativeWindowHandle, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
    Await { $app.Refresh(); $app.HasExited } 'Main window did not exit.'
}

try {
    $local = Fixture local
    $peer = Fixture peer
    $localHash = Hash $local
    $registryPath = Join-Path $local.config 'remotes.toml'
    @"
[[remotes]]
alias = "$aliasName"
url = "http://$($peer.relay)"
token = "$($peer.token)"
"@ | Set-Content -LiteralPath $registryPath -Encoding utf8

    if ($FixtureOnly) {
        $route = Route
        $snapshot = Bound $route
        $before = Hash $peer
        $row = $snapshot.definitions[0]
        Check ($row.id -ceq $definitionId -and $row.description -ceq 'peer baseline' -and
            $row.env_names -contains 'A2S_B8_VALUE' -and $row.has_prelude -and !$row.env.A2S_B8_VALUE -and !$row.prelude) 'Peer snapshot did not redact stored values.'
        $edit = @{ request = @{ action = 'save'; expected_revision = $snapshot.revision; original_id = $definitionId
            definition = @{ id = $definitionId; description = 'fixture changed'; base = 'cmd'; env = @{} } }
            retain_env = @('A2S_B8_VALUE'); retain_prelude = $true }
        $predicted = Bound "$route/preview" POST $edit
        Check ($predicted.definitions[0].description -ceq 'fixture changed' -and (Hash $peer) -ceq $before) 'API preview wrote the peer file.'
        Record api-preview 1 0

        Reset-Trace
        $saved = Bound $route PUT $edit
        Check ($saved.revision -cne $snapshot.revision -and (Peer-File) -like "*$originalValue-peer*" -and
            (Peer-File) -like '*fixture-hidden-prelude*') 'API save did not preserve hidden values.'
        Record api-save 0 1

        Reset-Trace
        $conflict = Bound $route PUT $edit -allowError
        Check ($conflict.StatusCode -eq 409) 'API accepted a stale environment revision.'
        Record api-conflict 0 1

        Reset-Trace
        $dispose = @{ request = @{ action = 'delete'; expected_revision = $saved.revision; id = $definitionId } }
        $null = Bound "$route/preview" POST $dispose
        $null = Relay $peer set @{ rules = @{ $editorRoute = @{ mode = 'exact'; method = 'PUT'; times = 1 } } }
        $lost = Bound $route PUT $dispose -allowError
        $recovered = Bound $route
        Save-Evidence api-lost-readback @{ http_status = $lost.StatusCode; error_code = ($lost.Content | ConvertFrom-Json).code
            visible_ids = @($recovered.definitions | ForEach-Object id); file_contains_id = [string](Peer-File) -like "*$definitionId*"
            requests = (Relay $peer stats).requests }
        Check ($lost.StatusCode -eq 502 -and !($recovered.definitions | Where-Object id -ceq $definitionId) -and
            [string](Peer-File) -notlike "*$definitionId*") 'API lost receipt could not be checked by reading the peer.'
        Record api-lost-delete 1 1

        Reset-Trace
        Add-Content -LiteralPath $registryPath -Value '# registration changed' -Encoding utf8
        $stale = Bound $route -allowError
        Check ($stale.StatusCode -eq 409) 'Old API registration remained usable.'
        Record api-registration-change 0 0
    }
    else {
        Open-Desktop
        Click $editor ($envId + "Row-$definitionId")
        Check ((Field Description).Current.Value -ceq 'local baseline') 'Same-name local definition missing.'
        Open-Peer
        Click $editor ($envId + "Row-$definitionId")
        Check ((Field Description).Current.Value -ceq 'peer baseline') 'Wrong same-name environment selected.'
        $before = Hash $peer
        Reset-Trace
        Set-Field Description 'persisted peer change'
        Preview
        Dialog '取消'
        Await { !(Ui $editor ($envId + 'Summary')) } 'Preview did not close.'
        Check ((Hash $peer) -ceq $before -and (Field Description).Current.Value -ceq 'persisted peer change') 'Cancelled preview wrote or dropped the draft.'
        Record ui-cancel 1 0

        Reset-Trace
        Select-Combo Source 本机
        Dialog '继续编辑'
        Check ((Field Description).Current.Value -ceq 'persisted peer change') 'Cancelling a source switch discarded the draft.'
        Click $editor ($envId + 'Close')
        Dialog '继续编辑'
        Check ((Field Description).Current.Value -ceq 'persisted peer change') 'Cancelling close discarded the draft.'
        [void][EnvironmentReviewWindow]::PostMessage([IntPtr]$main.Current.NativeWindowHandle, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
        Await { (Ui $main ExitSummaryText).Current.Name -like "*登记服务*$aliasName*执行环境*" } 'Exit summary did not identify the service owning the draft.'
        Dialog '取消' $main
        Await { !(Ui $main ExitSummaryText) -and (Ui $editor ($envId + 'Save')).Current.IsEnabled } 'Cancelling exit did not restore environment editing.'
        Check ((Field Description).Current.Value -ceq 'persisted peer change') 'Cancelling main-window exit discarded the remote draft.'
        Preview
        Dialog '确认保存'
        Await { (Status) -like '已保存环境*' } 'Peer save receipt missing.'
        Check ((Peer-File) -like '*persisted peer change*' -and (Peer-File) -like "*$originalValue-peer*" -and
            (Peer-File) -like '*fixture-hidden-prelude*') 'Peer save did not preserve hidden values.'
        Record ui-save 1 1

        Reset-Trace
        Click $editor ($envId + 'Add')
        Set-Field Id 'peer-created'
        Set-Field Description 'new peer environment'
        Select-Combo Base cmd
        Set-Field WorkingDir $peer.config
        Preview
        Dialog '确认保存'
        Await { (Status) -like '已保存环境*peer-created*' } 'Peer create receipt missing.'
        Check ((Peer-File) -like '*peer-created*') 'Peer create did not persist.'
        Record ui-create 1 1

        Close-Desktop
        Open-Desktop
        Open-Peer
        Click $editor ($envId + "Row-$definitionId")
        Check ((Field Description).Current.Value -ceq 'persisted peer change') 'Peer change missing after desktop restart.'
        Check (Ui $editor ($envId + 'Row-peer-created')) 'Peer create missing after restart.'

        Reset-Trace
        Set-Field Description 'draft survives conflict'
        Preview
        Add-Content -LiteralPath $peer.file -Value '# external revision change' -Encoding utf8
        Dialog '确认保存'
        Await { (Status) -like '*外部修改*' } 'Peer conflict was not reported.'
        Check ((Field Description).Current.Value -ceq 'draft survives conflict' -and (Peer-File) -notlike '*draft survives conflict*') 'Conflict lost the draft or wrote it.'
        Record ui-conflict 1 0

        Click $editor ($envId + 'Reload')
        Dialog '放弃并读取'
        Await { (Status) -like '已读取登记服务*' } 'Cannot reload peer conflict.'
        Reset-Trace
        Set-Field Description 'applied with dropped response'
        Preview
        $null = Relay $peer set @{ rules = @{ $editorRoute = @{ mode = 'exact'; method = 'PUT'; times = 1 } } }
        Dialog '确认保存'
        Await { (Status) -like '*写入结果待确认*' } 'Peer receipt loss was not reported.'
        Click $editor ($envId + 'Refresh')
        Await { (Status) -like '*已只读核对*' } 'Peer result was not checked by reading.'
        Check ((Peer-File) -like '*applied with dropped response*' -and
            !(Ui $editor ($envId + 'Save')).Current.IsEnabled) 'Peer result replayed or was offered for immediate replay.'
        Record ui-lost-receipt 1 1

        Click $editor ($envId + 'Reload')
        Dialog '放弃并读取'
        Await { (Status) -like '已读取登记服务*' } 'Cannot reopen after checking the receipt.'
        Reset-Trace
        Set-Field Description 'stale registration draft'
        Preview
        Add-Content -LiteralPath $registryPath -Value '# registration changed' -Encoding utf8
        Dialog '确认保存'
        Await { (Status) -like '*登记或 daemon 实例已变化*' } 'Stale registration was not reported.'
        Check ((Field Description).Current.Value -ceq 'stale registration draft') 'Registration conflict discarded the draft.'
        Record ui-registration-change 1 0

        Click $editor ($envId + 'Reload')
        Dialog '放弃并读取'
        Await { (Status) -like '已读取登记服务*' } 'Cannot bind the updated registration.'
        Reset-Trace
        Preview Delete
        Dialog '确认删除'
        Await { (Status) -like '已删除环境*' } 'Peer delete receipt missing.'
        Check ((Peer-File) -notlike ('*id = "{0}"*' -f $definitionId) -and (Peer-File) -like '*peer-created*') 'Peer delete changed the wrong row.'
        Record ui-delete 1 1
        Close-Desktop
    }
}
catch {
    $failure = $_
    if (!$FixtureOnly -and $editor) { try { Write-Host "Editor status: $(Status)" } catch {} }
}
finally {
    foreach ($service in $services) { try { $null = Invoke-FixtureCli $service @('daemon', 'stop') } catch {} }
    foreach ($child in $children) {
        try { if (!$child.HasExited) { $child.Kill($true); $null = $child.WaitForExit(5000) } } catch {}
        $child.Dispose()
    }
    Save-Evidence summary @{ ok = $null -eq $failure; fixture_only = $FixtureOnly.IsPresent; stages = $stages.ToArray()
        failure = if ($failure) { $failure.Exception.GetType().Name + ': ' + $failure.Exception.Message } else { $null } }
    if ([IO.Directory]::Exists($temp)) {
        $checkedTemp = (Resolve-Path -LiteralPath $temp).Path
        $tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)
        if ((Split-Path -Parent $checkedTemp) -eq $tempParent -and (Split-Path -Leaf $checkedTemp) -like 'a2s-b8-environments-*') {
            Remove-Item -LiteralPath $checkedTemp -Recurse -Force
        }
    }
}
if ($failure) { throw $failure }
Write-Host "Evidence: $evidence"
