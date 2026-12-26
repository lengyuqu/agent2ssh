#requires -Version 7.0
<#
.SYNOPSIS
   Runs the approval policy WinUI acceptance against an isolated daemon from the unpacked package.
   Uses Python for the loopback fault relay. A synthetic directory host suffices for read-only preview.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PoliciesReviewWindow {
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr hwnd, uint msg, IntPtr wParam, IntPtr lParam);
}
'@

$root = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $root 'tools/agent2ssh.exe'
$exe = Join-Path $root 'Agent2SSHNative.exe'
foreach ($file in $cli, $exe) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
if (!$OutputDirectory) {
    $OutputDirectory = Join-Path (Split-Path -Parent $root) "policies-review-$([Guid]::NewGuid().ToString('N').Substring(0, 10))"
}
$output = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-policies-review-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$policy = Join-Path $config 'approval_policies.toml'
$checks = [Collections.Generic.List[string]]::new()
$usedPorts = [Collections.Generic.HashSet[int]]::new()
$app = $relay = $main = $window = $http = $failure = $null
$daemonStarted = $false
$editorRoute = 'approval/policies/editor'
$previewRoute = 'approval/policies/preview'

function Check($test, [string]$message) { if (!$test) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Wait-Until([scriptblock]$predicate, [string]$message, [int]$seconds = 20) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $predicate) { return } }
        catch [Windows.Automation.ElementNotAvailableException], [Net.Http.HttpRequestException] {}
        Start-Sleep -Milliseconds 150
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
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
function Write-Json([string]$name, $data) {
    ConvertTo-Json -InputObject $data -Depth 16 | Set-Content -LiteralPath (Join-Path $output $name) -Encoding utf8
}
function Start-Isolated([string]$file, [string[]]$arguments, [string]$address, [switch]$redirect) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.WorkingDirectory = Split-Path -Parent $file
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $redirect.IsPresent
    $start.RedirectStandardOutput = $redirect.IsPresent
    $start.RedirectStandardError = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $start.Environment['AGENT2SSH_CONFIG_DIR'] = $config
    $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
    $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $address
    $start.Environment['HOME'] = $temp
    $start.Environment['USERPROFILE'] = $temp
    [Diagnostics.Process]::Start($start)
}
function Daemon([string]$operation) {
    $process = Start-Isolated $cli @('daemon', $operation) $daemonAddress -redirect
    try {
        Check ($process.WaitForExit(25000)) "Fixture daemon $operation timed out"
        Check ($process.ExitCode -eq 0) "Fixture daemon $operation failed with exit $($process.ExitCode)"
    } finally {
        if (!$process.HasExited) { $process.Kill() }
        $process.Dispose()
    }
}
function Relay([string]$operation, [hashtable]$extra = @{}) {
    Invoke-RestMethod "$controlUrl/$operation" -Method Post -NoProxy -TimeoutSec 5 -ContentType 'application/json' -Body (
        (@{ op = $operation } + $extra) | ConvertTo-Json -Depth 12 -Compress)
}
function Fault([string]$route, [hashtable]$rule) {
    [void](Relay set @{ rules = @{ "/$route" = $rule } })
}
function Trace([string]$method, [string]$route) {
    (Relay stats).requests | Where-Object { $_.method -eq $method -and $_.path -ceq "/$route" }
}
function Writes { @(Trace PUT $editorRoute).Count }
function Api([string]$route) {
    ConvertFrom-Json -InputObject ($http.GetStringAsync($route).GetAwaiter().GetResult()) -Depth 25
}
function External-Edit([string]$version, $rows, [string]$instance) {
    $payload = @{ revision = $version; rules = @($rows) } | ConvertTo-Json -Depth 12 -Compress
    $request = [Net.Http.HttpRequestMessage]::new([Net.Http.HttpMethod]::Put, $editorRoute)
    $request.Headers.Add('x-agent2ssh-approval-instance', $instance)
    $request.Content = [Net.Http.StringContent]::new($payload, [Text.Encoding]::UTF8, 'application/json')
    try {
        $response = $http.SendAsync($request).GetAwaiter().GetResult()
        try { Check $response.IsSuccessStatusCode "Fixture external edit returned $($response.StatusCode)" }
        finally { $response.Dispose() }
    } finally { $request.Dispose() }
}
function Find($scope, [string]$id, [string]$name = '') {
    if (!$scope) { return }
    $condition = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    if ($name) {
        $byName = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, $name)
        $condition = [Windows.Automation.AndCondition]::new($condition, $byName)
    }
    $scope.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
}
function Policy-Window {
    $condition = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)
    foreach ($item in [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, $condition)) {
        if ($item.Current.Name -eq '审批策略 · Agent2SSH') { return $item }
    }
}
function Label([string]$id) { if ($control = Find $window $id) { $control.Current.Name } else { '' } }
function Enabled($scope, [string]$id) { ($control = Find $scope $id) -and $control.Current.IsEnabled }
function Invoke-Ui($scope, [string]$id, [string]$name = '') {
    Wait-Until {
        ($control = Find $scope $id $name) -and $control.Current.IsEnabled -and !$control.Current.IsOffscreen
    } "Unavailable UI control $id $name"
    (Find $scope $id $name).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Value-Ui([string]$id) {
    # A WinUI TextBox exposes its editable Value peer below the header on some SDK builds.
    $item = Find $window $id
    $edit = $null
    if (!$item.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$edit)) {
        $condition = [Windows.Automation.PropertyCondition]::new(
            [Windows.Automation.AutomationElement]::IsValuePatternAvailableProperty, $true)
        $edit = $item.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition).
            GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    }
    $edit
}
function Text-Value([string]$id) { (Value-Ui $id).Current.Value }
function Set-Text([string]$id, [string]$value) {
    Wait-Until { (Enabled $window $id) -and !(Value-Ui $id).Current.IsReadOnly } "Text control unavailable: $id"
    (Value-Ui $id).SetValue($value)
}
function Select-Row([int]$index) {
    $id = "ApprovalPoliciesRule$index"
    Wait-Until { Enabled $window $id } "Cannot select policy row $index"
    $selection = (Find $window $id).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern)
    $selection.Select()
    Wait-Until { $selection.Current.IsSelected } "Policy row $index did not become selected"
}
function Select-Host {
    $combo = Find $window 'ApprovalPoliciesPreviewHost'
    $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    $condition = [Windows.Automation.AndCondition]::new(
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, 'policies-fixture'),
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty, $true))
    Wait-Until {
        $null -ne $combo.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition) -or
            $null -ne $window.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
    } 'Missing configured fixture host in the preview host picker'
    $item = $combo.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition)
    if (!$item) { $item = $window.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition) }
    $item.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    try { $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Collapse() } catch {}
}
function Confirm-Save([switch]$cancel, [string]$expect = '') {
    Invoke-Ui $window ApprovalPoliciesSave
    Wait-Until { (Label ApprovalPoliciesSaveSummary) -like "*$expect*" -and (Label ApprovalPoliciesSaveSummary) } 'Missing save review'
    if ($cancel) { Invoke-Ui $window CloseButton '取消' }
    else { Invoke-Ui $window PrimaryButton '确认保存' }
    Wait-Until { !(Find $window ApprovalPoliciesSaveSummary) } 'Policy confirmation did not close'
}
function Discard-Draft {
    Invoke-Ui $window ApprovalPoliciesDiscard
    Invoke-Ui $window PrimaryButton '放弃并读取'
    Wait-Until { (Label ApprovalPoliciesStatus) -eq '已读取服务端审批策略。' -and
        !(Enabled $window ApprovalPoliciesDiscard) } 'Could not discard and load the current policy document'
}

$daemonAddress = "127.0.0.1:$(Get-Port)"
$proxyPort = Get-Port
$proxyAddress = "127.0.0.1:$proxyPort"
$controlPort = Get-Port
$controlUrl = "http://127.0.0.1:$controlPort"

try {
    @{ schema_version = 1; hosts = @(@{ name = 'policies-fixture'; host = '127.0.0.1'; port = Get-Port;
            user = 'fixture'; tags = @('lab') }) } |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
    @'
mode = "ask"
fixture_metadata = "preserved-root"

[[policies]]
name = "lab review"
hosts = ["policies-fixture"]
tags = ["lab"]
min_risk = "low"
command_pattern = "*A2S_B6_MATCH*"
requires_approval = true
ttl_secs = 41
fixture_metadata = "preserved-rule"

[[policies]]
name = "lab allow"
hosts = ["policies-fixture"]
command_pattern = "*A2S_B6_MATCH*"
requires_approval = false

[[policies]]
name = "fixture obsolete"
command_pattern = "*A2S_B6_OBSOLETE*"
'@ | Set-Content -LiteralPath $policy -Encoding utf8

    $daemonStarted = $true
    Daemon start
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $http = [Net.Http.HttpClient]::new($handler)
    $http.BaseAddress = [Uri]"http://$daemonAddress/"
    $http.Timeout = [TimeSpan]::FromSeconds(8)
    $http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new(
        'Bearer', [IO.File]::ReadAllText((Join-Path $config 'daemon.token')).Trim())
    $health = Api health
    Check ($health.ok -and $health.instance_id -and $health.capabilities -contains 'approval.policy_editor') 'Fixture lacks the approval policy editor contract'
    $initial = Api $editorRoute
    Check ($initial.rules.Count -eq 3) 'Unexpected initial fixture document'
    $metrics = Api metrics
    $approvalCount = @((Api approvals) | Where-Object { $_ }).Count
    $auditCount = @((Api 'audit?limit=100') | Where-Object { $_ }).Count

    $relay = Start-Isolated $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$proxyPort",
        '--upstream', $daemonAddress, '--control', "$controlPort") $daemonAddress -redirect
    Wait-Until {
        try { (Invoke-RestMethod "http://$proxyAddress/health" -NoProxy -TimeoutSec 2).ok } catch { $false }
    } 'Loopback relay did not become ready'
    $app = Start-Isolated $exe @() $proxyAddress
    Wait-Until {
        $app.Refresh()
        if ($app.HasExited) { throw "WinUI exited with $($app.ExitCode)" }
        $app.MainWindowHandle -ne [IntPtr]::Zero
    } 'Candidate main window did not open'
    $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    Invoke-Ui $main ApprovalsTab
    Invoke-Ui $main ApprovalPoliciesButton
    Wait-Until { $null -ne (Policy-Window) } 'Approval policy window did not open'
    $window = Policy-Window
    Wait-Until { (Label ApprovalPoliciesRule0) -like '*lab review*' -and (Enabled $window ApprovalPoliciesAdd) } 'Initial policies did not load'
    Pass 'Approved entry loads current rule order from the real daemon'

    Invoke-Ui $window ApprovalPoliciesAdd
    Set-Text ApprovalPoliciesName 'cancelled draft'
    Confirm-Save -cancel -expect '新增'
    Wait-Until { Enabled $window ApprovalPoliciesSave } 'Save dialog did not release the editor'
    Check ((Writes) -eq 0 -and (Api $editorRoute).revision -eq $initial.revision) 'Cancelled review wrote to the daemon'
    [void][PoliciesReviewWindow]::PostMessage([IntPtr]$window.Current.NativeWindowHandle, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
    Invoke-Ui $window CloseButton '继续编辑'
    Wait-Until { Enabled $window ApprovalPoliciesDelete } 'Close dialog did not release the editor'
    Check ((Text-Value ApprovalPoliciesName) -eq 'cancelled draft') 'Cancelling close discarded the draft'
    Invoke-Ui $window ApprovalPoliciesDelete
    Check (!(Enabled $window ApprovalPoliciesSave) -and (Writes) -eq 0) 'Deleting a new draft failed to restore clean state'
    Pass 'Save cancellation, close cancellation, and add/remove all leave the service revision unchanged'

    Invoke-Ui $window ApprovalPoliciesPreviewTab
    Select-Host
    Set-Text ApprovalPoliciesPreviewCommand 'printf A2S_B6_MATCH'
    Invoke-Ui $window ApprovalPoliciesPreviewRun
    Wait-Until {
        (Label ApprovalPoliciesPreviewResult) -like '*第 1 条 · lab review*需要审批*41 秒*' -and
        (Label ApprovalPoliciesPreviewTags) -like '*lab*'
    } 'Preview did not show real host tags, first matching rule or TTL'
    Invoke-Ui $window ApprovalPoliciesEditorTab
    Select-Row 0
    (Find $window ApprovalPoliciesEnabled).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    Set-Text ApprovalPoliciesName 'lab review renamed'
    Invoke-Ui $window ApprovalPoliciesPreviewTab
    Invoke-Ui $window ApprovalPoliciesPreviewRun
    Wait-Until {
        (Label ApprovalPoliciesPreviewResult) -like '*第 2 条 · lab allow*无需审批*'
    } 'Preview did not evaluate the disabled draft rule'
    Check ((Api $editorRoute).revision -eq $initial.revision) 'Draft preview changed the policy revision'

    Fault $previewRoute @{ mode = 'delay'; method = 'POST'; seconds = 3; times = 1; exact = $true }
    Invoke-Ui $window ApprovalPoliciesPreviewRun
    Wait-Until { @(Trace POST $previewRoute | Where-Object mode -eq 'delay').Count -eq 1 } 'Delayed preview was not forwarded'
    Set-Text ApprovalPoliciesPreviewCommand 'printf no_match'
    Invoke-Ui $window ApprovalPoliciesPreviewRun
    Wait-Until { (Label ApprovalPoliciesPreviewResult) -like '*匹配策略：无*' } 'New preview did not replace the pending preview'
    Start-Sleep -Milliseconds 3300
    Check ((Label ApprovalPoliciesPreviewResult) -like '*匹配策略：无*') 'Delayed preview replaced the new result'
    [void](Relay clear)
    $now = Api metrics
    Check ($now.exec_total -eq $metrics.exec_total -and $now.approvals_total -eq $metrics.approvals_total -and
        @((Api approvals) | Where-Object { $_ }).Count -eq $approvalCount -and
        @((Api 'audit?limit=100') | Where-Object { $_ }).Count -eq $auditCount) 'Preview produced execution, approval or audit changes'
    Check (@((Relay stats).requests | Where-Object { $_.path -match '^/(exec|local-exec|terminal|resident-sessions)(/|\?|$)' }).Count -eq 0) 'Preview contacted execution endpoints'
    Pass 'Draft preview uses the real host labels and first active rule; delayed responses cannot overwrite newer results; zero execution or approval'

    Invoke-Ui $window ApprovalPoliciesEditorTab
    Select-Row 1
    Invoke-Ui $window ApprovalPoliciesMoveUp
    Select-Row 2
    Invoke-Ui $window ApprovalPoliciesDelete
    Invoke-Ui $window ApprovalPoliciesAdd
    Set-Text ApprovalPoliciesName 'fixture new'
    Set-Text ApprovalPoliciesHost 'policies-fixture'
    Set-Text ApprovalPoliciesTags 'lab'
    Set-Text ApprovalPoliciesCommand '*A2S_B6_NEW*'
    Set-Text ApprovalPoliciesTimeout '54'
    Confirm-Save -expect '移动'
    Wait-Until { (Label ApprovalPoliciesStatus) -like '策略已保存*' } 'Save did not read the verified result back'
    $saved = Api $editorRoute
    Check ((Writes) -eq 1 -and $saved.revision -ne $initial.revision -and $saved.rules[0].policy.name -eq 'lab allow' -and
        !$saved.rules[1].enabled -and $saved.rules[1].policy.name -eq 'lab review renamed' -and
        $saved.rules.Count -eq 3 -and $saved.rules[2].policy.name -eq 'fixture new' -and
        $saved.rules[2].policy.hosts[0] -eq 'policies-fixture' -and $saved.rules[2].policy.tags[0] -eq 'lab' -and
        $saved.rules[2].policy.command_pattern -eq '*A2S_B6_NEW*' -and $saved.rules[2].policy.ttl_secs -eq 54) 'Policy edit fields, order, deletion or disabled state did not persist'
    $text = [IO.File]::ReadAllText($policy)
    Check ($text.Contains('preserved-root') -and $text.Contains('preserved-rule') -and $text -match 'mode\s*=\s*"ask"') 'Unknown fields or mode were lost'
    Pass 'One confirmed write persists additions, fields, deletion, order and state while preserving unknown fields and mode'

    Select-Row 1
    (Find $window ApprovalPoliciesEnabled).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle()
    Confirm-Save -expect '启用'
    # A modal can disappear before the save continuation replaces the previous success label.
    Wait-Until { (Writes) -eq 2 -and (Enabled $window ApprovalPoliciesAdd) -and
        (Label ApprovalPoliciesStatus) -like '策略已保存*' } 'Enabling a disabled rule did not save'
    $enabled = Api $editorRoute
    Check ($enabled.rules[1].enabled -and (Writes) -eq 2) 'Enabled state did not persist'

    Set-Text ApprovalPoliciesName 'conflict local draft'
    $enabled.rules[0].policy.name = 'external writer'
    External-Edit $enabled.revision $enabled.rules $health.instance_id
    Confirm-Save -expect 'conflict local draft'
    Wait-Until { (Label ApprovalPoliciesStatus) -like '*服务端策略已变化*' } 'Conflict was not surfaced'
    Check ((Writes) -eq 2 -and !(Enabled $window ApprovalPoliciesSave) -and
        (Text-Value ApprovalPoliciesName) -eq 'conflict local draft' -and
        (Label ApprovalPoliciesExternal) -like '*external writer*') 'Conflict overwrote the draft, hid the server rule, or sent a PUT'
    Discard-Draft
    Pass 'Outside write is detected during preflight and keeps the draft and the current server rules visible'

    Set-Text ApprovalPoliciesName 'dropped reply committed'
    Fault $editorRoute @{ mode = 'drop'; method = 'PUT'; times = 1; exact = $true }
    $beforeRead = @(Trace GET $editorRoute).Count
    Confirm-Save -expect 'dropped reply committed'
    Wait-Until { (Label ApprovalPoliciesStatus) -like '*当前内容与提交的草稿一致*' } 'Lost save response was not reconciled read-only'
    $afterDrop = Api $editorRoute
    Check ((Writes) -eq 3 -and @(Trace GET $editorRoute).Count -ge ($beforeRead + 2) -and
        $afterDrop.rules[0].policy.name -eq 'dropped reply committed') 'Lost reply caused replay or failed to confirm the actual write'
    [void](Relay clear)
    Pass 'Dropping the real PUT response caused only read-only reconciliation and exactly one write'

    Set-Text ApprovalPoliciesName 'keep through restart'
    Fault $editorRoute @{ mode = 'respond'; method = 'GET'; status = 503; body = '{"error":"fixture offline"}'; exact = $true }
    Invoke-Ui $window ApprovalPoliciesRefresh
    Wait-Until { (Label ApprovalPoliciesStatus) -like '策略暂不可用*' } 'Read failure was not surfaced'
    Check (!(Enabled $window ApprovalPoliciesSave) -and (Text-Value ApprovalPoliciesName) -eq 'keep through restart') 'Read failure lost draft or left writes armed'
    [void](Relay clear)

    $oldHealth = Api health
    $oldHealth.capabilities = @($oldHealth.capabilities | Where-Object { $_ -ne 'approval.policy_editor' })
    Fault 'health' @{ mode = 'respond'; method = 'GET'; body = ($oldHealth | ConvertTo-Json -Depth 9 -Compress); exact = $true }
    $beforeLegacyRead = @(Trace GET $editorRoute).Count
    Invoke-Ui $window ApprovalPoliciesRefresh
    Wait-Until { (Label ApprovalPoliciesStatus) -like '*缺少审批策略编辑能力*' } 'Missing capability was not surfaced'
    Check (!(Enabled $window ApprovalPoliciesSave) -and (Writes) -eq 3 -and @(Trace GET $editorRoute).Count -eq $beforeLegacyRead) 'Legacy service was accessed through the policy editor'
    [void](Relay clear)
    Pass 'Offline and legacy responses keep the draft without allowing policy writes'

    Daemon stop
    Daemon start
    $newHealth = Api health
    Check ($newHealth.instance_id -ne $health.instance_id) 'Real service did not restart'
    Invoke-Ui $window ApprovalPoliciesRefresh
    Wait-Until { (Label ApprovalPoliciesStatus) -like '*服务实例已变化*' } 'Restart did not protect the original draft'
    Check (!(Enabled $window ApprovalPoliciesSave) -and (Text-Value ApprovalPoliciesName) -eq 'keep through restart') 'Restart discarded or retargeted the draft'
    Discard-Draft
    $persisted = Api $editorRoute
    Check ((Writes) -eq 3 -and $persisted.revision -eq $afterDrop.revision -and
        $persisted.rules[0].policy.name -eq 'dropped reply committed' -and $persisted.rules[1].enabled) 'Restart did not persist the last saved revision'
    Write-Json 'persisted-fixture-policies.json' $persisted
    Pass 'Real daemon restart preserves policy data and cannot adopt an unsaved old-instance draft'

    Set-Text ApprovalPoliciesName 'keep until exit confirmation'
    [void][PoliciesReviewWindow]::PostMessage([IntPtr]$main.Current.NativeWindowHandle, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
    Wait-Until { ($summary = Find $main ExitSummaryText) -and $summary.Current.Name -like '*审批策略未保存草稿*' } 'Main exit omitted the policy draft'
    Invoke-Ui $main CloseButton '取消'
    Wait-Until { !(Find $main ExitSummaryText) } 'Could not cancel main-window close'
    # WinUI hides the content peer before ShowAsync finishes the close animation.
    # Let the pending close return before sending a second independent WM_CLOSE.
    Start-Sleep -Milliseconds 550
    Wait-Until { Enabled $window ApprovalPoliciesSave } 'Editor stayed disabled after cancelling main exit'
    Check ((Text-Value ApprovalPoliciesName) -eq 'keep until exit confirmation' -and (Writes) -eq 3) 'Main exit cancellation lost or saved the draft'
    [void][PoliciesReviewWindow]::PostMessage([IntPtr]$main.Current.NativeWindowHandle, 0x10, [IntPtr]::Zero, [IntPtr]::Zero)
    Wait-Until { (Find $main ExitSummaryText).Current.Name -like '*审批策略未保存草稿*' } 'Second close did not preserve the policy draft'
    Invoke-Ui $main PrimaryButton '退出'
    Check ($app.WaitForExit(20000)) 'Confirmed main exit left the policy window process running'
    Pass 'Main exit summarizes the policy draft, keeps it on cancellation, and closes the child on confirmation'
} catch {
    $failure = $_
    Write-Host "FAIL $($_.Exception.Message)"
    if ($window -and !$app.HasExited) {
        try { Write-Host "Policy UI status: $(Label ApprovalPoliciesStatus)" } catch {}
    }
} finally {
    if ($relay -and !$relay.HasExited) {
        try { Write-Json 'request-trace.json' @((Relay stats).requests) } catch { Write-Host 'Fixture request trace unavailable' }
    }
    Write-Json 'result.json' @{
        package = $root
        executable_sha256 = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash
        results = $checks.ToArray()
        failure = if ($failure) { $failure.Exception.Message } else { $null }
    }
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    if ($relay -and !$relay.HasExited) { $relay.Kill(); [void]$relay.WaitForExit(5000) }
    if ($http) { $http.Dispose() }
    if ($daemonStarted) { try { Daemon stop } catch { Write-Host "Fixture cleanup: $($_.Exception.Message)" } }
    $resolved = (Resolve-Path -LiteralPath $temp).Path
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved).StartsWith('a2s-policies-review-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
if ($failure) { throw $failure }
