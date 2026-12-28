#requires -Version 7.3
<#
  Run with pwsh -STA -File review-b4-snippets.ps1 -Package <folder> -OutputDirectory <evidence>.
  Use an exclusive desktop. This starts its own config, daemon, relay and Docker OpenSSH.
  -FixtureOnly checks the direct daemon and SSH fixture without opening the app.

  review-shared-core.ps1 -Ui covers the task output view, session occupancy, tunnel controls
  and presence of the snippet run entry. Its LiveCheck exercises real task deduplication,
  output/stop, session usage, tunnel forward/save, SFTP batches, managed transfers, incremental
  import plan and selection, plus snippet API success/conflict. This script drives the snippet
  UI and verifies editing, approval, insertion and lost results with a real remote marker.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$FixtureOnly)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA for the WinUI probe.' }
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class B4SnippetReviewWindow {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
"@
}

$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$exe = Join-Path $packageRoot 'Agent2SSHNative.exe'
foreach ($item in $cli, $exe) {
    if (!(Test-Path -LiteralPath $item -PathType Leaf)) { throw "Missing package file $item" }
}
$docker = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$runId = [Guid]::NewGuid().ToString('N').Substring(0, 10)
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "snippets-review-$runId" }
$output = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b4-snippets-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$appData = [IO.Directory]::CreateDirectory((Join-Path $temp 'appdata')).FullName
$container = "a2s-b4-snippets-$runId"
$image = 'agent2ssh-windows-sshd:local'
$hostA = 'snippet-a'
$hostB = 'snippet-b'
$marker = "/tmp/a2s-b4-markers-$runId"
$insert = "printf '%s\n' B4_INSERT >> $marker"
$template = "printf '%s\n' '{{输入}}' >> $marker"
$snippetName = 'B4 参数片段'
$oldName = 'a-legacy-insert'
$spareName = 'z-spare'
$main = $app = $relay = $sshd = $launcher = $daemonHealth = $null
$failure = $null
$checks = [Collections.Generic.List[string]]::new()
$stages = [Collections.Generic.List[object]]::new()

function Check($condition, [string]$message) {
    if (!$condition) { throw $message }
}
function Pass([string]$message) {
    $checks.Add($message)
    Write-Host "PASS $message"
}
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 20) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } }
        catch [System.Windows.Automation.ElementNotAvailableException], [System.Net.Http.HttpRequestException], [System.Net.WebException], [Microsoft.PowerShell.Commands.HttpResponseException] {}
        Start-Sleep -Milliseconds 115
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Port {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
function Start-Isolated([string]$file, [string[]]$arguments, [hashtable]$environment, [string]$directory = $temp,
    [switch]$redirect, [switch]$dockerProcess) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = $directory
    $start.CreateNoWindow = $file -ne $exe
    $start.RedirectStandardInput = $redirect.IsPresent
    $start.RedirectStandardOutput = $redirect.IsPresent
    $start.RedirectStandardError = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if (!$dockerProcess) {
        $start.Environment['AGENT2SSH_CONFIG_DIR'] = $config
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
        $start.Environment['HOME'] = $temp
        $start.Environment['USERPROFILE'] = $temp
        $start.Environment['APPDATA'] = $appData
        $start.Environment['LOCALAPPDATA'] = $appData
    }
    foreach ($key in $environment.Keys) { $start.Environment[$key] = $environment[$key] }
    [Diagnostics.Process]::Start($start)
}
function Save-Evidence([string]$name, $object) {
    ConvertTo-Json -InputObject $object -Depth 24 |
        Set-Content -LiteralPath (Join-Path $output $name) -Encoding utf8
}
function Api([string]$path, [string]$method = 'GET', $payload) {
    $call = @{ Uri = "$daemonUrl$path"; Headers = @{ Authorization = "Bearer $token" }; NoProxy = $true
        TimeoutSec = 15; Method = $method }
    if ($null -ne $payload) {
        $call.ContentType = 'application/json; charset=utf-8'
        $call.Body = ConvertTo-Json -InputObject $payload -Depth 18 -Compress
    }
    $response = Invoke-RestMethod @call
    foreach ($row in $response) { $row }
}
function Relay([string]$operation, [hashtable]$extra = @{}) {
    $data = @{ op = $operation } + $extra
    $call = @{ Uri = "$relayControl/$operation"; NoProxy = $true; TimeoutSec = 5; Method = 'POST'
        ContentType = 'application/json'; Body = ($data | ConvertTo-Json -Depth 10 -Compress) }
    Invoke-RestMethod @call
}
function Get-Snippet([string]$name) {
    @(Api '/snippets' | ForEach-Object { $_ }) | Where-Object name -ceq $name | Select-Object -First 1
}
function Markers {
    $text = @(& $docker exec $container sh -c "if test -f '$marker'; then cat '$marker'; fi")
    Check ($LASTEXITCODE -eq 0) 'Could not read markers from the isolated sshd container'
    $text
}
function Verify-Stage([string]$stage, [int]$previews, [int]$executes, [string[]]$expectedMarkers, [int]$saves = 0) {
    $trace = @((Relay stats).requests)
    $actual = @($trace | Where-Object path -eq '/snippets/run')
    $markers = @(Markers)
    Save-Evidence "$stage-requests.json" $trace
    Save-Evidence "$stage-markers.json" $markers
    Check (@($actual | Where-Object semantic -eq 'snippet-preview').Count -eq $previews -and
        @($actual | Where-Object semantic -eq 'snippet-execute').Count -eq $executes -and
        $actual.Count -eq ($previews + $executes)) "$stage had unexpected snippet requests"
    Check (@($trace | Where-Object { $_.method -eq 'POST' -and $_.path -eq '/snippets' }).Count -eq $saves) "$stage had unexpected saves"
    Check (($markers -join '|') -ceq ($expectedMarkers -join '|')) "$stage markers [$($markers -join ', ')]"
    $stages.Add(@{ stage=$stage; previews=$previews; executes=$executes; saves=$saves; markers=$markers })
}

function Property([string]$kind, $value) {
    $field = switch ($kind) {
        id { [System.Windows.Automation.AutomationElement]::AutomationIdProperty }
        name { [System.Windows.Automation.AutomationElement]::NameProperty }
        type { [System.Windows.Automation.AutomationElement]::ControlTypeProperty }
        pid { [System.Windows.Automation.AutomationElement]::ProcessIdProperty }
    }
    [System.Windows.Automation.PropertyCondition]::new($field, $value)
}
function Descendant($scope, $condition) {
    if ($scope) { $scope.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition) }
}
function Ui([string]$id, $scope = $main) { Descendant $scope (Property id $id) }
function Ui-Text([string]$id, $scope = $main) {
    $node = Ui $id $scope
    if (!$node) { return '' }
    $pattern = $null
    if ($node.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
        return [string]$pattern.Current.Value
    }
    if ($node.Current.HelpText) { return [string]$node.Current.HelpText }
    [string]$node.Current.Name
}
function Enabled([string]$id, $scope = $main) {
    $node = Ui $id $scope
    $node -and $node.Current.IsEnabled
}
function Ready-Element($scope, $elementFilter, [string]$label) {
    $found = @{}
    Await {
        $found.Node = Descendant $scope $elementFilter
        $found.Node -and $found.Node.Current.IsEnabled
    } "Unavailable control $label"
    $found.Node
}
function Click([string]$id, $scope = $main) {
    $node = Ready-Element $scope (Property id $id) $id
    $node.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Dialog-Click([string]$label, $scope = $main) {
    $query = [System.Windows.Automation.AndCondition]::new(
        (Property type ([System.Windows.Automation.ControlType]::Button)), (Property name $label))
    $node = Ready-Element $scope $query $label
    $node.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Set-Field([string]$id, [string]$value, $scope = $main) {
    $node = Ready-Element $scope (Property id $id) $id
    $node.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}
function Toggle-State([string]$id) {
    (Ui $id).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState
}
function Set-Toggle([string]$id, [bool]$checked) {
    $pattern = (Ready-Element $main (Property id $id) $id).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if (($pattern.Current.ToggleState -eq 'On') -ne $checked) { $pattern.Toggle() }
}
function App-Windows {
    $desktop = [System.Windows.Automation.AutomationElement]::RootElement
    $desktop.FindAll([System.Windows.Automation.TreeScope]::Children, (Property pid $app.Id))
}
function Run-Window {
    App-Windows | Where-Object { Ui 'SnippetRunHost' $_ } | Select-Object -First 1
}
function Select-Combo([string]$id, [string]$name, $scope = $main) {
    $combo = Ready-Element $scope (Property id $id) $id
    $expander = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expander.Expand()
    $query = [System.Windows.Automation.AndCondition]::new(
        (Property type ([System.Windows.Automation.ControlType]::ListItem)), (Property name $name))
    Await {
        $choice = Descendant $combo $query
        if (!$choice) {
            $choice = App-Windows | ForEach-Object { Descendant $_ $query } | Select-Object -First 1
        }
        if (!$choice) { return $false }
        $choice.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
        return $true
    } "Selector $id did not expose $name"
    try { $expander.Collapse() } catch [System.Windows.Automation.ElementNotAvailableException] {}
}
function Select-ListRow([string]$id, [string]$name) {
    Await {
        $list = Ui $id
        if (!$list) { return $false }
        $cells = $list.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($cell in $cells) {
            if ($cell.Current.Name -cne $name -and $cell.Current.Name -cnotlike "$name *") { continue }
            $node = $cell
            for ($depth = 0; $node -and $depth -lt 4; $depth++) {
                $selection = $null
                if ($node.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) {
                    if (!$selection.Current.IsSelected) { $selection.Select() }
                    return $true
                }
                $node = [System.Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($node)
            }
        }
        return $false
    } "No row $name in $id"
}
. "$PSScriptRoot/review-settings-navigation.ps1"
function Open-Snippets {
    Open-ReviewSettingsPage $main "命令片段" Page_snippets
    Await { Enabled SnippetCreate } 'Snippet management not ready'
}
function Open-Run {
    Open-Snippets
    Select-ListRow SnippetList $snippetName
    Click SnippetRunSelected
    $found = @{}
    Await { $found.Window = Run-Window; $found.Window } 'Parameter run window did not open'
    $run = $found.Window
    Select-Combo SnippetRunHost $hostA $run
    $run
}
function Preview-Run($run, [string]$value) {
    Set-Field 'SnippetRunParam-输入' $value $run
    Click SnippetRunPreviewButton $run
    Await { (Enabled SnippetRunExecute $run) -and (Ui-Text SnippetRunPreview $run).Contains($value) } 'Preview did not bind the typed value'
}
function Close-Run($run, [string]$confirm = '') {
    Click SnippetRunClose $run
    if ($confirm) { Dialog-Click $confirm $run }
    Await { !(Run-Window) } 'Parameter run window remained open'
}
function Stop-ProcessIfRunning($process) {
    if ($process -and !$process.HasExited) { $process.Kill(); [void]$process.WaitForExit(5000) }
}

try {
    $sshPort = Port
    $daemonAddr = "127.0.0.1:$(Port)"
    $daemonUrl = "http://$daemonAddr"
    & $docker image inspect $image *> $null
    Check ($LASTEXITCODE -eq 0) "Fixture image is missing ($image)"
    $sshd = Start-Isolated $docker @('run', '--rm', '-i', '--name', $container,
        '--publish', "127.0.0.1:$($sshPort):$sshPort", '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        $image, "$sshPort", '/tmp/fixture-client', 'sftp', 'a') @{} -redirect -dockerProcess
    $greeting = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(32)).GetAwaiter().GetResult()
    Check ($greeting -match '^READY (.+)$') "OpenSSH fixture did not signal readiness [$greeting]"
    $sshUser = $greeting.Substring(6)
    $key = Join-Path $config 'ssh-fixture-key'
    & $docker cp "$($container):/tmp/fixture-client" $key
    Check ($LASTEXITCODE -eq 0) 'Could not copy the disposable SSH key'
    $hosts = @($hostA, $hostB | ForEach-Object {
        @{ name=$_; host='127.0.0.1'; port=$sshPort; user=$sshUser; key_path=$key }
    })
    @{ schema_version = 1; hosts = $hosts } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
    @"
[[policies]]
name = "B4 snippet rejection"
hosts = ["$hostA"]
command_pattern = "*B4_DENY*"
requires_approval = true
ttl_secs = 90
"@ | Set-Content -LiteralPath (Join-Path $config 'approval_policies.toml') -Encoding utf8
    $launcher = Start-Isolated $cli @('daemon', 'start') @{ AGENT2SSH_DAEMON_ADDR = $daemonAddr } (Split-Path $cli) -redirect
    Check ($launcher.WaitForExit(25000)) 'Daemon start timed out'
    if ($launcher.ExitCode -ne 0) { throw "Daemon start failed: $($launcher.StandardError.ReadToEnd())" }
    Await { (Invoke-RestMethod "$daemonUrl/health" -NoProxy -TimeoutSec 2).ok } 'Disposable daemon did not become healthy'
    $daemonHealth = Invoke-RestMethod "$daemonUrl/health" -NoProxy -TimeoutSec 3
    Check ('snippets.params' -in $daemonHealth.capabilities) 'Packaged daemon does not expose snippets.params'
    $token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
    $null = Api '/snippets' POST @{ name=$oldName; command=$insert; description='Legacy shape' }
    $null = Api '/snippets' POST @{ name=$spareName; command='printf spare'; params=@(@{ name='old'; default='v' }) }
    Check ($null -eq (Get-Snippet $oldName).params) 'Could not seed a legacy snippet with no parameter list'
    $fixtureProbe = Api '/exec' POST @{ host=$hostA; command='printf B4_FIXTURE_READY'; source='native' }
    Check ($fixtureProbe.stdout -eq 'B4_FIXTURE_READY') 'Daemon to disposable OpenSSH probe failed'
    Pass 'Real isolated daemon and SSH fixture are ready'

    if (!$FixtureOnly) {
        $listening = Port
        $relayAddr = "127.0.0.1:$listening"
        $relayControlPort = Port
        $relayControl = "http://127.0.0.1:$relayControlPort"
        $relay = Start-Isolated $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$listening",
            '--upstream', $daemonAddr, '--control', "$relayControlPort", '--semantic-trace') @{} -redirect
        Await { (Invoke-RestMethod "http://$relayAddr/health" -NoProxy -TimeoutSec 2).ok } 'Fixture relay did not start'
        $app = Start-Isolated $exe @() @{ AGENT2SSH_DAEMON_ADDR = $relayAddr } $packageRoot
        Await {
            $app.Refresh()
            if ($app.HasExited) { throw "WinUI exited with $($app.ExitCode)" }
            $app.MainWindowHandle -ne [IntPtr]::Zero
        } 'Candidate WinUI window did not open'
        $main = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        Await { (Ui-Text WorkspaceWelcomeTitle) } 'Candidate WinUI did not initialize'
        Await { (Ui-Text Service) -match "\b$($daemonHealth.pid)\b" } 'Candidate did not discover the fixture daemon' 30
        Open-Snippets

        $null = Relay reset
        Click SnippetCreate
        Set-Field SnippetName $snippetName
        Set-Field SnippetCommand $template
        Set-Field SnippetDescription '中文 | UI 片段'
        Set-Toggle SnippetFavorite $true
        Click SnippetParamAdd
        Await { (Ui-Text SnippetParamError-0) -like '*不能为空*' } 'An empty name needs a row-level message'
        Set-Field SnippetParamName-0 '输入'
        Set-Toggle SnippetParamRequired-0 $true
        $inputNotes = "  给命令的输入 | 中文'说明"
        Set-Field SnippetParamDescription-0 $inputNotes
        Click SnippetParamAdd
        Set-Field SnippetParamName-1 '输入'
        Await { (Ui-Text SnippetParamError-0) -like '*重复*' -and (Ui-Text SnippetParamError-1) -like '*重复*' } 'Both duplicate rows need a message'
        Dialog-Click '保存'
        Await { (Ui-Text ManagementDialogMessage) -like '*重复*' } 'Invalid parameter was not refused'
        Verify-Stage invalid-parameters 0 0 @()
        Check ($null -eq (Get-Snippet $snippetName)) 'Invalid form wrote a definition'

        Set-Field SnippetParamName-1 '默认|值'
        Set-Toggle SnippetParamHasDefault-1 $true
        $specialDefault = "  中文 | 值\引号'$([char]10)第二 行  "
        $specialDescription = "  列一 | 列二 $([char]10)第二行  "
        Set-Field SnippetParamDefault-1 $specialDefault
        Set-Field SnippetParamDescription-1 $specialDescription
        Click SnippetParamAdd
        Set-Field SnippetParamName-2 '空 默认'
        Set-Toggle SnippetParamRequired-2 $true
        Set-Toggle SnippetParamHasDefault-2 $true
        Click SnippetParamUp-2
        Await { (Ui-Text SnippetParamName-1) -eq '空 默认' } 'Row did not move up'
        Click SnippetParamAdd
        Set-Field SnippetParamName-3 '删除我'
        Click SnippetParamRemove-3
        Await { !(Ui SnippetParamName-3) } 'Temporary row was not removed'
        Dialog-Click '保存'
        Await { !(Ui SnippetName) } 'The valid form did not close after saving'
        $saved = Get-Snippet $snippetName
        Save-Evidence 'snippet-readback.json' $saved
        Check ($saved.favorite -eq $true -and $saved.command -ceq $template -and $saved.description -ceq '中文 | UI 片段') 'Favorite, command or description changed'
        Check ($saved.params.Count -eq 3 -and ($saved.params.name -join ';') -ceq '输入;空 默认;默认|值') 'Saved parameter order is wrong'
        Check ($saved.params[0].required -and $null -eq $saved.params[0].default -and $saved.params[0].description -ceq $inputNotes) 'Required, absent default or description changed'
        Check ($saved.params[1].required -and $null -ne $saved.params[1].default -and $saved.params[1].default -ceq '') 'An empty default must differ from an absent default'
        Check ($saved.params[2].default -ceq $specialDefault -and $saved.params[2].description -ceq $specialDescription) 'Multiline text, delimiters or spaces changed'
        Verify-Stage structured-save 0 0 @() 1
        $items = (Ui SnippetList).FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
        Check ($items.Count -gt 0 -and $items[0].Current.Name -like "$snippetName*") 'Favorite was not first in the list'
        Pass 'Structured WinUI editor refused invalid rows and preserved exact fields and order in daemon read-back'

        $null = Relay reset
        Select-ListRow SnippetList $snippetName
        Click SnippetEdit
        Await { (Ui-Text SnippetParamName-2) -ceq '默认|值' } 'Editing did not restore ordered definitions'
        Check ((Toggle-State SnippetFavorite) -eq 'On' -and (Toggle-State SnippetParamHasDefault-0) -eq 'Off' -and
            (Toggle-State SnippetParamHasDefault-1) -eq 'On') 'Edit did not show favorite and both default cases'
        Check (((Ui-Text SnippetParamDefault-2) -replace '\r\n?', [char]10) -ceq $specialDefault) 'Editor did not show saved multiline value'
        Set-Field SnippetParamDefault-2 'discarded draft'
        Set-Toggle SnippetFavorite $false
        Dialog-Click '取消'
        Await { !(Ui SnippetName) } 'Cancellation did not close the editor'
        Check ((Get-Snippet $snippetName | ConvertTo-Json -Depth 10 -Compress) -ceq ($saved | ConvertTo-Json -Depth 10 -Compress)) 'Cancel changed the daemon definition'
        Verify-Stage cancelled-edit 0 0 @()
        Pass 'Editor cancel sent zero writes'

        $null = Relay reset
        $run = Open-Run
        Preview-Run $run 'B4_CANCEL'
        Select-Combo SnippetRunHost $hostB $run
        Await { !(Enabled SnippetRunExecute $run) -and !(Ui-Text SnippetRunPreview $run) } 'Target change did not consume the preview'
        Close-Run $run '放弃草稿'
        Verify-Stage cancelled-run 1 0 @()
        Pass 'Target change invalidated preview and closing the draft dispatched nothing'

        $null = Relay reset
        $run = Open-Run
        Preview-Run $run 'B4_STALE'
        $external = ($saved | ConvertTo-Json -Depth 10 | ConvertFrom-Json -AsHashtable)
        $external.command = "printf '%s\n' B4_STALE_CHANGED >> $marker"
        $null = Api '/snippets' POST $external
        Click SnippetRunExecute $run
        Await { (Ui-Text SnippetRunStatus $run) -like '*预览已失效*' } 'Daemon definition change did not invalidate the frozen preview'
        Check (!(Enabled SnippetRunExecute $run)) 'Stale preview remained executable'
        Close-Run $run '放弃草稿'
        Verify-Stage stale-definition 1 0 @()
        $null = Api '/snippets' POST $saved
        Click SettingsRefresh
        Pass 'Definition read-back invalidated the stale preview before dispatch'

        $null = Relay reset
        $run = Open-Run
        Preview-Run $run 'B4_DENY'
        Click SnippetRunExecute $run
        Await { @(Api '/approvals' | Where-Object { $_.status -eq 'pending' -and $_.command -like '*B4_DENY*' }).Count -eq 1 } 'Expected a pending approval for the isolated snippet'
        $approval = Api '/approvals' | Where-Object { $_.status -eq 'pending' -and $_.command -like '*B4_DENY*' }
        Click SnippetRunClose $run
        Await { (Ui-Text SnippetRunStatus $run) -like '*仍在途*' } 'In-flight result protection missing'
        Close-ReviewSettings $main
        Click ApprovalsTab
        Click "Reject-$($approval.id)"
        Await { (Api '/approvals' | Where-Object id -eq $approval.id).status -eq 'rejected' } 'The UI did not reject the intended approval'
        Await { (Enabled SnippetRunPreviewButton $run) -and !(Enabled SnippetRunExecute $run) } 'Rejection did not resolve the run window'
        Save-Evidence 'rejected-approval.json' (Api '/approvals' | Where-Object id -eq $approval.id)
        Close-Run $run
        Verify-Stage rejected-approval 1 1 @()
        Pass 'One request was rejected in the UI and made no remote change'

        $null = Relay reset
        $run = Open-Run
        Preview-Run $run 'B4_OK'
        Click SnippetRunExecute $run
        Await { (Ui-Text SnippetRunResult $run) -like '*退出码 0*' -and (Ui-Text SnippetRunStatus $run) -like '*运行 ID*' } 'Missing remote success or run ID'
        Check (!(Enabled SnippetRunExecute $run)) 'Execute remained active without a new preview'
        Save-Evidence 'successful-run.json' @{ result=(Ui-Text SnippetRunResult $run); status=(Ui-Text SnippetRunStatus $run) }
        Close-Run $run
        Verify-Stage explicit-execute 1 1 @('B4_OK')
        Pass 'Confirmed run submitted once and appended one remote marker'

        $null = Relay reset
        $run = Open-Run
        Preview-Run $run 'B4_LOST'
        $null = Relay set @{ rules = @{ '/snippets/run' = @{ mode='drop'; method='POST'; exact=$true; times=1 } } }
        Click SnippetRunExecute $run
        Await { (Ui-Text SnippetRunStatus $run) -like '*结果待确认*' } 'Response loss did not appear as unknown'
        Check (!(Enabled SnippetRunExecute $run) -and !(Enabled SnippetRunPreviewButton $run)) 'Unknown result left submission controls enabled'
        Close-Run $run '仍然关闭'
        Open-Snippets
        Select-ListRow SnippetList $snippetName
        Click SnippetRunSelected
        Await { Run-Window } 'Could not reopen the unknown result'
        $run = Run-Window
        Check ((Ui-Text SnippetRunStatus $run) -like '*结果待确认*' -and !(Enabled SnippetRunExecute $run)) 'Reopening lost the unknown result'
        Click SnippetRunAcknowledge $run
        Await { (Ui-Text SnippetRunStatus $run) -notlike '*结果待确认*' } 'Acknowledgment did not clear the notice'
        Close-Run $run
        Verify-Stage lost-response 1 1 @('B4_OK', 'B4_LOST')
        $null = Relay clear
        Pass 'Response dropped after execution; reopening preserved the notice and nothing replayed'

        $null = Relay reset
        Close-ReviewSettings $main
        if ((Ui-Text HostsTab) -ne '主机侧栏已展开') { Click HostsTab }
        Select-ListRow HostList $hostA
        Click OpenHost
        Await { (Ui-Text Bytes) -eq '已收到远端输出' } 'PTY did not receive real OpenSSH output' 30
        Open-Snippets
        Select-ListRow SnippetList $oldName
        Click SnippetInsertSelected
        Await { (Ui-Text PreviewStatus) -like '*未回车*' } 'Insertion did not report terminal delivery'
        Start-Sleep -Milliseconds 650
        Verify-Stage insert-without-enter 0 0 @('B4_OK', 'B4_LOST')
        $handle = [IntPtr]$main.Current.NativeWindowHandle
        [void][B4SnippetReviewWindow]::SetForegroundWindow($handle)
        Await { [B4SnippetReviewWindow]::GetForegroundWindow() -eq $handle } 'Could not focus the candidate terminal' 5
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        Await { @(Markers) -contains 'B4_INSERT' } 'Explicit Enter did not execute the inserted command'
        Verify-Stage insert-after-enter 0 0 @('B4_OK', 'B4_LOST', 'B4_INSERT')
        Check ($null -eq (Get-Snippet $oldName).params) 'Legacy definition changed during insertion'
        Pass 'Legacy snippet took effect only after explicit Enter in the real terminal'

        $null = Relay reset
        Open-Snippets
        Select-ListRow SnippetList $spareName
        Click SnippetEdit
        Click SnippetParamRemove-0
        Dialog-Click '保存'
        Await { !(Ui SnippetName) } 'Cleared parameter list did not save'
        $cleared = Get-Snippet $spareName
        Check ($null -ne $cleared.params -and $cleared.params.Count -eq 0) 'Clearing the last row did not persist []'
        Verify-Stage clear-parameters 0 0 @('B4_OK', 'B4_LOST', 'B4_INSERT') 1
        Pass 'Removing the last row cleared the daemon definition'
        Save-Evidence 'daemon-snippet-audit.json' (Api "/audit?search=$([Uri]::EscapeDataString($marker))&limit=40")
        Save-Evidence 'final-snippets.json' @(Api '/snippets' | ForEach-Object { $_ })
    }
}
catch {
    $failure = "$($_.Exception.Message) $($_.ScriptStackTrace)"
    Write-Host "FAIL $failure"
    if ($relay -and !$relay.HasExited) {
        try { Save-Evidence 'failed-stage-requests.json' @((Relay stats).requests) } catch {}
    }
    if ($sshd -and !$sshd.HasExited) {
        try { Save-Evidence 'failed-stage-markers.json' @(Markers) } catch {}
    }
}
finally {
    Stop-ProcessIfRunning $app
    Stop-ProcessIfRunning $relay
    if ($launcher) {
        Stop-ProcessIfRunning $launcher
        try {
            $stop = Start-Isolated $cli @('daemon', 'stop') @{ AGENT2SSH_DAEMON_ADDR = $daemonAddr } (Split-Path $cli) -redirect
            if (!$stop.WaitForExit(10000)) { Stop-ProcessIfRunning $stop }
        } catch { Write-Warning "Fixture daemon cleanup: $_" }
    }
    if ($sshd) {
        & $docker rm -f $container *> $null
        Stop-ProcessIfRunning $sshd
    }
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $cleanupPath = [IO.Path]::GetFullPath($temp)
    if ($cleanupPath.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $cleanupPath).StartsWith('a2s-b4-snippets-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $cleanupPath -Recurse -Force -ErrorAction SilentlyContinue
    }
    Save-Evidence 'summary.json' @{
        ok = $null -eq $failure; error = $failure; package = $packageRoot; fixture_only = $FixtureOnly.IsPresent
        candidate_sha256 = (Get-FileHash -LiteralPath $exe).Hash; daemon_pid = $daemonHealth.pid
        checks = $checks.ToArray(); stages = $stages.ToArray()
    }
}

Write-Host "Evidence $output"
if ($failure) { exit 1 }
