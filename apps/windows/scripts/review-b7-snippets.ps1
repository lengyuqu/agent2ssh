#requires -Version 7.3
<#
  pwsh -STA -File review-b7-snippets.ps1 -Package <folder> -OutputDirectory <evidence>
  Run on an exclusive desktop. Two disposable daemons and OpenSSH containers are used.
  -FixtureOnly exercises the bound API against both SSH containers without starting WinUI.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$FixtureOnly)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA.' }
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
foreach ($file in $appPath, $cli) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
$docker = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$image = 'agent2ssh-windows-sshd:local'
$runId = [Guid]::NewGuid().ToString('N').Substring(0, 10)
$hostA = 'b7-alpha'
$hostB = 'b7-beta'
$peerAlias = 'b7-registered'
$snippet = 'B7 片段'
$marker = "/tmp/a2s-b7-marks-$runId"
$flag = "/tmp/a2s-b7-fail-$runId"
$definition = @{
    name = $snippet; params = @(@{ name = 'mark'; required = $true })
    command = "printf '%s\n' '{{mark}}' >> '$marker'; if test -f '$flag'; then printf 'fixture failure' >&2; exit 7; fi; printf 'fixture success'"
}
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b7-snippets-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b7-snippets-$runId" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$containers = [Collections.Generic.List[string]]::new()
$stages = [Collections.Generic.List[string]]::new()
$failure = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 25) {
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
    ConvertTo-Json -InputObject $data -Depth 20 |
        Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8
}
function Port {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
function Spawn([string]$file, [string[]]$arguments, $service, [switch]$relay, [switch]$redirect) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -ne $appPath
    $start.WorkingDirectory = if ($file -eq $appPath -or $file -eq $cli) { Split-Path $file } else { $temp }
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $redirect.IsPresent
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
function Daemon($service, [string]$action) {
    $process = Spawn $cli @('daemon', $action) $service -redirect
    Check ($process.WaitForExit(20000) -and $process.ExitCode -eq 0) "Fixture daemon $action failed."
}
function Api($service, [string]$path, [string]$method = 'GET', $payload) {
    $argsApi = @{ Uri = "http://$($service.address)$path"; Headers = @{ Authorization = "Bearer $($service.token)" }
        NoProxy = $true; TimeoutSec = 20; Method = $method }
    if ($null -ne $payload) {
        $argsApi.ContentType = 'application/json; charset=utf-8'
        $argsApi.Body = ConvertTo-Json -InputObject $payload -Depth 18 -Compress
    }
    Invoke-RestMethod @argsApi
}
function Relay($service, [string]$operation, [hashtable]$extra = @{}) {
    $request = @{ Uri = "http://$($service.control)/$operation"; Method = 'POST'; NoProxy = $true; TimeoutSec = 5
        ContentType = 'application/json'; Body = ((@{ op = $operation } + $extra) | ConvertTo-Json -Depth 10 -Compress) }
    Invoke-RestMethod @request
}
function New-Ssh([string]$side, [string]$alias, [string]$tag) {
    $container = "a2s-b7-snippets-$runId-$side"
    $containers.Add($container)
    $port = Port
    $sshd = Spawn $docker @('run', '--rm', '-i', '--name', $container, '--publish', "127.0.0.1:$($port):$port",
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0', $image, "$port", '/tmp/fixture-client', 'sftp', $side) $null -redirect
    $hello = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    Check ($hello -match '^READY (.+)$') "SSH fixture $side did not become ready."
    $key = Join-Path $temp "client-$side"
    & $docker cp "$($container):/tmp/fixture-client" $key
    Check ($LASTEXITCODE -eq 0) "SSH fixture key $side could not be copied."
    @{ container = $container; profile = @{ name = $alias; host = '127.0.0.1'; port = $port
            user = $hello.Substring(6); key_path = $key; tags = @($tag); group = $tag } }
}
function Set-Hosts($service, [hashtable[]]$profiles) {
    $pending = Join-Path $service.config 'acceptance-hosts.tmp'
    $config = @{ schema_version = 1; hosts = $profiles; groups = @(
        @{ id = 'first'; name = 'Fixture Alpha' }, @{ id = 'second'; name = 'Fixture Beta' }) }
    ConvertTo-Json -InputObject $config -Depth 9 | Set-Content -LiteralPath $pending -Encoding utf8
    [IO.File]::Move($pending, (Join-Path $service.config 'hosts.json'), $true)
}
function New-FixtureService([string]$side, [hashtable[]]$profiles) {
    $relayPort = Port
    $controlPort = Port
    $service = @{ config = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName
        address = "127.0.0.1:$(Port)"; relay = "127.0.0.1:$relayPort"; control = "127.0.0.1:$controlPort" }
    Set-Hosts $service $profiles
    $services.Add($service)
    Daemon $service start
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    Await { (Api $service '/health').ok } "Daemon fixture $side did not become healthy."
    $service.health = Api $service '/health'
    Check ('exec.bound_routes' -in $service.health.capabilities -and 'snippets.params' -in $service.health.capabilities) 'Package lacks bound snippets.'
    $null = Api $service '/snippets' POST $definition
    $null = Spawn $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$relayPort", '--upstream',
        $service.address, '--control', "$controlPort", '--semantic-trace') $null -redirect
    Await { $null -ne (Relay $service stats) } "Could not open request log for fixture $side."
    $service
}
function Markers($ssh) {
    $lines = @(& $docker exec $ssh.container sh -c "if test -f '$marker'; then cat '$marker'; fi")
    Check ($LASTEXITCODE -eq 0) 'Cannot read the disposable SSH marker.'
    $lines
}
function Stage([string]$name, $service, [int]$previews, [int]$executions, [string[]]$markersA, [string[]]$markersB) {
    $requests = @((Relay $service stats).requests)
    $actualA = @(Markers $sshA)
    $actualB = @(Markers $sshB)
    Save-Evidence $name @{ requests = $requests; alpha = $actualA; beta = $actualB }
    Check (@($requests | Where-Object semantic -eq 'snippet-preview').Count -eq $previews) "$name had unexpected preview count."
    Check (@($requests | Where-Object semantic -eq 'snippet-execute').Count -eq $executions) "$name had unexpected dispatch count."
    Check (($markersA -join '|') -ceq ($actualA -join '|') -and ($markersB -join '|') -ceq ($actualB -join '|')) "$name changed an unexpected SSH target."
    $stages.Add($name)
    Write-Host "PASS $name"
}

function Property([string]$field, $value) {
    $property = switch ($field) {
        id { [Windows.Automation.AutomationElement]::AutomationIdProperty }
        name { [Windows.Automation.AutomationElement]::NameProperty }
        pid { [Windows.Automation.AutomationElement]::ProcessIdProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $value)
}
function Find($scope, $condition) {
    if ($scope) { $scope.FindFirst([Windows.Automation.TreeScope]::Descendants, $condition) }
}
function Ui([string]$id, $scope = $main) { Find $scope (Property id $id) }
function Ready([string]$id, $scope = $main) {
    $found = @{}
    Await { $found.node = Ui $id $scope; $found.node -and $found.node.Current.IsEnabled } "Unavailable control $id"
    $found.node
}
function Invoke-Element($node) { $node.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Click([string]$id, $scope = $main) { Invoke-Element (Ready $id $scope) }
function Dialog([string]$label, $scope = $main) {
    $found = @{}
    Await { $found.node = Find $scope (Property name $label); $found.node -and $found.node.Current.IsEnabled } "Missing dialog action $label"
    Invoke-Element $found.node
}
function Text([string]$id, $scope = $main) {
    $node = Ui $id $scope
    if (!$node) { return '' }
    $pattern = $null
    if ($node.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) { return $pattern.Current.Value }
    if ($node.Current.HelpText) { return $node.Current.HelpText }
    $node.Current.Name
}
function Set-Field([string]$id, [string]$value, $scope) {
    (Ready $id $scope).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}
function Toggle([string]$id, [bool]$state, $scope) {
    $pattern = (Ready $id $scope).GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern)
    if (($pattern.Current.ToggleState -eq 'On') -ne $state) { $pattern.Toggle() }
}
function App-Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, (Property pid $app.Id))
}
function Run-Window { App-Windows | Where-Object { Ui SnippetRunStatus $_ } | Select-Object -First 1 }
function Select-Row([string]$id, [string]$label, $scope = $main, [switch]$combo) {
    $list = Ready $id $scope
    if ($combo) {
        $expand = $list.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
        $expand.Expand()
    }
    Await {
        $nodes = $list.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition)
        if ($combo) { $nodes = @($nodes) + @(App-Windows | ForEach-Object { Find $_ (Property name $label) }) }
        foreach ($cell in $nodes) {
            if (!$cell -or ($cell.Current.Name -cne $label -and $cell.Current.Name -cnotlike "$label *")) { continue }
            $node = $cell
            for ($depth = 0; $node -and $depth -lt 4; $depth++) {
                $pattern = $null
                if ($node.TryGetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
                    if (!$pattern.Current.IsSelected) { $pattern.Select() }
                    return $true
                }
                $node = [Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($node)
            }
        }
        $false
    } "No row $label in $id"
    if ($combo) { try { $expand.Collapse() } catch [Windows.Automation.ElementNotAvailableException] {} }
}
. "$PSScriptRoot/review-settings-navigation.ps1"
function Open-Snippets {
    Open-ReviewSettingsPage $main "命令片段" Page_snippets
    $null = Wait-ReviewSettingsControl $main 'SnippetCreate'
}
function Open-Run([switch]$single, [switch]$remote) {
    Open-Snippets
    $settings = Get-ReviewSettingsWindow $main
    if (!$settings) { throw 'Missing snippet settings window' }
    if ($remote) {
        Click SnippetRunRegistered $settings
        Select-Row SnippetRunService $peerAlias $settings -combo
        Dialog '继续' $settings
        Select-Row SnippetRunRegisteredSnippet $snippet $settings -combo
        Dialog '继续' $settings
    } else {
        Select-Row SnippetList $snippet $settings
        Click SnippetRunSelected $settings
    }
    $found = @{}
    Await { $found.window = Run-Window; $found.window } 'Snippet window did not open.'
    Check (!(Ui SnippetRunPreview $found.window) -and !(Ui SnippetRunResult $found.window)) 'Empty preview or result panel visible before preview.'
    $null = Ready SnippetRunScope $found.window
    if ($single) { Select-Row SnippetRunHost $hostA $found.window -combo }
    elseif (!$remote) { Toggle SnippetRunMulti $true $found.window }
    $found.window
}
function Preview($window, [string]$mark) {
    if ($mark) { Set-Field SnippetRunParam-mark $mark $window }
    Click SnippetRunPreviewButton $window
    $null = Ready SnippetRunExecute $window
    Check ((Text SnippetRunPreview $window).Contains('printf')) 'Resolved preview is missing the command.'
}
function Confirm($window, [switch]$duplicate) {
    Click SnippetRunExecute $window
    $button = Ready SnippetRunConfirm $window
    Invoke-Element $button
    if ($duplicate) {
        try { Invoke-Element $button }
        catch [Windows.Automation.ElementNotAvailableException], [InvalidOperationException] {}
    }
}
function Close-Run($window, [string]$action = '') {
    Click SnippetRunClose $window
    if ($action) { Dialog $action $window }
    Await { !(Run-Window) } 'Snippet window remained open.'
}

try {
    & $docker image inspect $image *> $null
    Check ($LASTEXITCODE -eq 0) 'The disposable OpenSSH image is missing.'
    $sshA = New-Ssh a $hostA first
    $sshB = New-Ssh b $hostB second
    $localProfiles = @($sshA.profile, $sshB.profile)
    $peerA = $sshB.profile.Clone(); $peerA.name = $hostA
    $peerB = $sshA.profile.Clone(); $peerB.name = $hostB
    $local = New-FixtureService local $localProfiles
    $peer = New-FixtureService peer @($peerA, $peerB)
    @"
[[policies]]
name = "Isolated batch refusal"
hosts = ["$hostA"]
command_pattern = "*B7_DENY*"
requires_approval = true
ttl_secs = 90
"@ | Set-Content -LiteralPath (Join-Path $local.config 'approval_policies.toml') -Encoding utf8
    $registryFile = Join-Path $local.config 'remotes.toml'
    @"
[[remotes]]
alias = "$peerAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"
"@ | Set-Content -LiteralPath $registryFile -Encoding utf8

    if ($FixtureOnly) {
        $routes = @((Api $local '/remote-workflow/access').routes | Sort-Object host)
        $current = @(Api $local '/snippets') | ForEach-Object { $_ } | Where-Object name -ceq $snippet
        $body = @{ name = $snippet; hosts = @($hostA, $hostB); params = @{ mark = 'B7_DIRECT' }; preview = $true
            expected_snippet = $current; expected_routes = $routes }
        $resolved = Api $local '/snippets/run' POST $body
        Check ($resolved.command -like '*B7_DIRECT*' -and !(Markers $sshA) -and !(Markers $sshB)) 'Preview made a remote change.'
        $body.preview = $false
        $response = Api $local '/snippets/run' POST $body
        Check ($response.result.successful -eq 2 -and (Markers $sshA) -ceq 'B7_DIRECT' -and (Markers $sshB) -ceq 'B7_DIRECT') 'Bound API did not reach both fixtures.'
        $stages.Add('fixture-only-bound-api')
    } else {
        $app = Spawn $appPath @() $local -relay
        Await {
            $app.Refresh()
            if ($app.HasExited) { throw "Candidate exited with $($app.ExitCode)." }
            $app.MainWindowHandle -ne [IntPtr]::Zero
        } 'Candidate did not open WinUI.'
        $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        Await { (Text Service) -match "\b$($local.health.pid)\b" } 'Candidate did not bind the isolated daemon.'

        $null = Relay $local reset
        $window = Open-Run
        if ((Ui SnippetRunClearSelection $window).Current.IsEnabled) { Click SnippetRunClearSelection $window }
        Set-Field SnippetRunParam-mark 'B7_CANCEL' $window
        Check (!(Ui SnippetRunPreviewButton $window).Current.IsEnabled) 'Empty selection allowed preview.'
        Select-Row SnippetRunGroup 'Fixture Alpha' $window -combo
        Select-Row SnippetRunTag 'first' $window -combo
        Click SnippetRunSelectVisible $window
        Set-Field SnippetRunSearch 'no such host' $window
        Await { (Text SnippetRunSelectionSummary $window) -like '*隐藏已选 1*' } 'Hidden selection count did not follow the filter.'
        Preview $window
        Click SnippetRunExecute $window
        Click SnippetRunCancelConfirm $window
        Await { (Text SnippetRunStatus $window) -like '*已取消*' } 'Cancel did not invalidate the plan.'
        Close-Run $window '放弃草稿'
        Stage 'empty-hidden-and-cancelled' $local 1 0 @() @()

        $null = Relay $local reset
        $window = Open-Run
        Click SnippetRunSelectVisible $window
        Preview $window 'B7_ROUTE'
        $changed = $sshA.profile.Clone(); $changed.port = $sshB.profile.port
        Set-Hosts $local @($changed, $sshB.profile)
        Confirm $window
        Await { (Text SnippetRunStatus $window) -like '*预览已失效*' } 'Changed route remained executable.'
        Close-Run $window '放弃草稿'
        Set-Hosts $local $localProfiles
        Stage 'stale-route' $local 1 0 @() @()

        $null = Relay $local reset
        $window = Open-Run
        Click SnippetRunSelectVisible $window
        Preview $window 'B7_DEFINITION'
        $changed = $definition.Clone(); $changed.command = 'printf replaced'
        $null = Api $local '/snippets' POST $changed
        Confirm $window
        Await { (Text SnippetRunStatus $window) -like '*片段定义已变化*' } 'Changed definition remained executable.'
        Close-Run $window '放弃草稿'
        $null = Api $local '/snippets' POST $definition
        Stage 'stale-definition' $local 1 0 @() @()

        $null = Relay $local reset
        $window = Open-Run
        Click SnippetRunSelectVisible $window
        Preview $window 'B7_DENY'
        Confirm $window
        $approval = @{}
        Await {
            $approval.item = @(Api $local '/approvals') | ForEach-Object { $_ } |
                Where-Object { $_.status -eq 'pending' -and $_.command -like '*B7_DENY*' } | Select-Object -First 1
            $null -ne $approval.item
        } 'Daemon did not ask for the isolated approval.'
        $null = Api $local "/approvals/$($approval.item.id)/reject" POST @{}
        Await { (Text SnippetRunResult $window) -like '*拒绝*' } 'Denied batch did not show the refusal.'
        Close-Run $window
        Stage 'approval-refused' $local 1 1 @() @()

        $null = Relay $local reset
        & $docker exec $sshB.container touch $flag
        Check ($LASTEXITCODE -eq 0) 'Could not set failure marker in the disposable container.'
        $window = Open-Run
        Click SnippetRunSelectVisible $window
        Preview $window 'B7_PARTIAL'
        Confirm $window -duplicate
        Await { (Text SnippetRunResult $window) -like '*退出码 7*' -and (Text SnippetRunResult $window) -like '*退出码 0*' } 'Partial result did not show both exit codes.'
        Check (!(Ui "SnippetRunRetry-$hostA" $window)) 'A successful target offered retry.'
        Stage 'partial-and-confirm-once' $local 1 1 @('B7_PARTIAL') @('B7_PARTIAL')
        & $docker exec $sshB.container rm -- $flag
        Check ($LASTEXITCODE -eq 0) 'Could not release the disposable failure fixture.'
        Toggle "SnippetRunRetry-$hostB" $true $window
        Preview $window
        Check ((Text SnippetRunPreview $window) -notlike "*$hostA*") 'Retry preview included the successful host.'
        Confirm $window
        Await { (Text SnippetRunResult $window) -like '*退出码 0*' -and (Text SnippetRunResult $window) -notlike '*退出码 7*' } 'Explicit retry did not update the failed target.'
        Close-Run $window
        Stage 'manual-retry-failed-only' $local 2 2 @('B7_PARTIAL') @('B7_PARTIAL', 'B7_PARTIAL')

        $null = Relay $local reset
        $window = Open-Run -single
        Preview $window 'B7_SINGLE'
        Click SnippetRunExecute $window
        Await { (Text SnippetRunResult $window) -like '*退出码 0*' } 'Legacy single-host entry did not execute.'
        Close-Run $window
        Stage 'legacy-single-target' $local 1 1 @('B7_PARTIAL', 'B7_SINGLE') @('B7_PARTIAL', 'B7_PARTIAL')

        $null = Relay $local reset
        $window = Open-Run
        Click SnippetRunSelectVisible $window
        Preview $window 'B7_LOST'
        $null = Relay $local set @{ rules = @{ '/snippets/run' = @{ mode = 'drop'; method = 'POST'; exact = $true; times = 1 } } }
        Confirm $window
        Await { (Text SnippetRunStatus $window) -like '*结果待确认*' } 'Lost reply did not surface uncertainty.'
        Check (!(Ui SnippetRunExecute $window).Current.IsEnabled -and !(Ui "SnippetRunRetry-$hostA" $window) -and
            !(Ui "SnippetRunRetry-$hostB" $window)) 'Unknown results exposed replay controls.'
        $null = Relay $local clear
        Close-Run $window '仍然关闭'
        $beforeA = @('B7_PARTIAL', 'B7_SINGLE', 'B7_LOST')
        $beforeB = @('B7_PARTIAL', 'B7_PARTIAL', 'B7_LOST')
        Stage 'lost-reply-no-replay' $local 1 1 $beforeA $beforeB

        $null = Relay $local reset
        $null = Relay $peer reset
        $window = Open-Run -remote
        Toggle "SnippetRunTarget-$hostA" $true $window
        Preview $window 'B7_REGISTERED'
        Confirm $window
        Await { (Text SnippetRunResult $window) -like '*退出码 0*' } 'Registered snippet did not complete.'
        Close-Run $window
        Stage 'registered-same-alias-peer-route' $peer 1 1 $beforeA ($beforeB + 'B7_REGISTERED')
        Stage 'registered-no-local-fallback' $local 0 0 $beforeA ($beforeB + 'B7_REGISTERED')

        $null = Relay $peer reset
        $window = Open-Run -remote
        Toggle "SnippetRunTarget-$hostA" $true $window
        Preview $window 'B7_STALE_REGISTRY'
        Add-Content -LiteralPath $registryFile -Value '# changed while preview open' -Encoding utf8
        Confirm $window
        Await { (Text SnippetRunStatus $window) -like '*预览已失效*' } 'Changed registry accepted an old preview.'
        Close-Run $window '放弃草稿'
        Stage 'stale-registry-no-dispatch' $peer 1 0 $beforeA ($beforeB + 'B7_REGISTERED')
    }
}
catch {
    $failure = $_.Exception.Message
    Write-Warning $failure
    try { if ($local) { Save-Evidence 'failure-requests' @((Relay $local stats).requests) } } catch {}
}
finally {
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    foreach ($service in $services) {
        try { Daemon $service stop } catch { Write-Warning $_.Exception.Message }
    }
    foreach ($container in $containers) { & $docker rm -f $container *> $null }
    foreach ($child in $children) {
        if (!$child.HasExited) { $child.Kill(); [void]$child.WaitForExit(5000) }
        $child.Dispose()
    }
    $cleanup = [IO.Path]::GetFullPath($temp)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($cleanup.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $cleanup).StartsWith('a2s-b7-snippets-', [StringComparison]::Ordinal)) {
        Remove-Item -LiteralPath $cleanup -Recurse -Force -ErrorAction SilentlyContinue
    }
    Save-Evidence 'summary' @{ ok = !$failure; error = $failure; fixture_only = $FixtureOnly.IsPresent
        package = $packageRoot; candidate_sha256 = (Get-FileHash -LiteralPath $appPath).Hash
        local_instance = $local.health.instance_id; registered_instance = $peer.health.instance_id; stages = $stages.ToArray() }
}
Write-Host "Evidence $evidence"
if ($failure) { exit 1 }
