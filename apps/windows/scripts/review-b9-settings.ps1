#requires -Version 7.3
<# pwsh -STA -File review-b9-settings.ps1 -Package <folder> -OutputDirectory <evidence>
   -FixtureOnly runs the dual-daemon protocol and filesystem checks without opening WinUI. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$FixtureOnly)

$ErrorActionPreference = 'Stop'
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$exe = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
foreach ($file in $exe, $cli) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing fixture package file $file" }
}
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA.' }
}
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b9-settings-').FullName
$run = [Guid]::NewGuid().ToString('N').Substring(0, 10)
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b9-settings-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$fixtures = [Collections.Generic.List[hashtable]]::new()
$stages = [Collections.Generic.List[string]]::new()
$peerAlias = 'b9-settings-peer'
$limitedAlias = 'b9-settings-limited'
$recordingId = [Guid]::NewGuid().ToString('D')
$snapshotLabel = "b9-$run-baseline"
$snapshotRoute = '/config/snapshots'
$recordingRoute = '/recordings/config'
$failure = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 30) {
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
    ConvertTo-Json -InputObject $data -Depth 16 | Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8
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
    $start.WorkingDirectory = if ($file -in $exe, $cli) { Split-Path $file } else { $temp }
    $start.RedirectStandardOutput = $start.RedirectStandardError = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if ($service) {
        foreach ($name in 'AGENT2SSH_CONFIG_DIR', 'APPDATA', 'LOCALAPPDATA') { $start.Environment[$name] = $service.config }
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $service.config 'layout'
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = if ($relay) { $service.relay } else { $service.address }
        # Ensure inherited discovery and trace settings cannot escape the disposable profile.
        foreach ($name in 'AGENT2SSH_DAEMON_URL', 'AGENT2SSH_DAEMON_TOKEN') { $null = $start.Environment.Remove($name) }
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
    if ($arguments[0] -eq 'daemon' -and $arguments[1] -in 'start', 'stop') { return }
    Check ($stdout.Wait(5000) -and $stderr.Wait(5000)) 'Fixture CLI output did not close.'
    $stdout.GetAwaiter().GetResult()
}
function Api($service, [string]$path, [string]$method = 'GET', $data = $null, [switch]$relay, [switch]$allowError) {
    $address = if ($relay) { $service.relay } else { $service.address }
    $params = @{ Uri = "http://$address$path"; Method = $method; NoProxy = $true; TimeoutSec = 30
        Headers = @{ Authorization = "Bearer $($service.token)" } }
    if ($relay) { $params.Headers['x-agent2ssh-workflow-instance'] = $service.health.instance_id }
    if ($null -ne $data) { $params.ContentType = 'application/json'; $params.Body = ConvertTo-Json $data -Depth 10 -Compress }
    if ($allowError) { $params.SkipHttpErrorCheck = $true; return Invoke-WebRequest @params }
    Invoke-RestMethod @params
}
function Relay($service, [string]$operation, [hashtable]$extra = @{}) {
    $body = (@{ op = $operation } + $extra) | ConvertTo-Json -Depth 10 -Compress
    Invoke-RestMethod -Uri "http://$($service.control)/$operation" -Method Post -NoProxy -TimeoutSec 5 -ContentType 'application/json' -Body $body
}
function Write-Marker($service, [string]$value) {
    @{ fixture = $value } | ConvertTo-Json -Compress | Set-Content -LiteralPath $service.marker -Encoding utf8NoBOM
}
function Hash([string]$path) { (Get-FileHash -LiteralPath $path).Hash }
function Fixture([string]$side) {
    $service = @{ config = [IO.Directory]::CreateDirectory((Join-Path $temp $side)).FullName
        address = "127.0.0.1:$(Port)"; relay = "127.0.0.1:$(Port)"; control = "127.0.0.1:$(Port)"
        host = "b9-$side-recording" }
    $service.marker = Join-Path $service.config 'app_preferences.json'
    $service.recording = Join-Path $service.config "recordings/$recordingId.cast"
    $service.recordingConfig = Join-Path $service.config 'recording.json'
    $fixtures.Add($service)
    Write-Marker $service "$side-$run-original"
    $null = Invoke-FixtureCli $service @('daemon', 'start')
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    Await { (Api $service '/health').ok } "Daemon fixture $side did not become healthy."
    $service.health = Api $service '/health'
    Check ('remote.workflow.service_settings' -in $service.health.capabilities) "Fixture $side lacks settings support."
    $actualConfig = $service.health.config_dir -replace '^[\\]{2}\?[\\]', ''
    Check ($actualConfig -eq $service.config) "Fixture $side used another profile ($actualConfig; expected $($service.config))."
    $null = Api $service '/recordings'
    if (!(Test-Path -LiteralPath (Split-Path $service.recording))) {
        $null = [IO.Directory]::CreateDirectory((Split-Path $service.recording))
        $null = Api $service '/recordings'
    }
    $header = @{ version = 2; width = 80; height = 24; timestamp = 1800000000; host = $service.host } | ConvertTo-Json -Compress
    $frames = @((ConvertTo-Json -InputObject @(0.10, 'o', "$($service.host)-$run`r`n") -Compress),
        (ConvertTo-Json -InputObject @(0.30, 'o', "complete-$side`r`n") -Compress))
    (@($header) + $frames) | Set-Content -LiteralPath $service.recording -Encoding utf8NoBOM
    $cast = Api $service "/recordings/$recordingId"
    Check ($cast.info.host -ceq $service.host -and $cast.content -like "*$($service.host)-$run*") "Fixture $side has wrong recording bytes."
    $null = Api $service $recordingRoute PUT @{ enabled = $false }
    $null = Spawn $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', $service.relay.Split(':')[1],
        '--upstream', $service.address, '--control', $service.control.Split(':')[1]) $null -redirect
    Await { $null -ne (Relay $service stats) } "Proxy for $side did not start."
    $service
}
function Bind([string]$name) {
    $registry = (Invoke-FixtureCli $local @('daemon', 'registry', 'list') | ConvertFrom-Json).snapshot.revision
    $reply = Api $local '/remote-workflow/bind' POST @{ alias = $name; registry = $registry } -relay
    Check ($reply.health.instance_id -ceq $peer.health.instance_id) "Fixture $name bound an unexpected instance."
    @{ allowed = $reply.service_settings; trusted = $reply.trusted_service_management
        prefix = "/remote-workflow/$name/$registry/$($reply.health.instance_id)" }
}
function Reset-Trace { foreach ($side in $local, $peer) { $null = Relay $side reset } }
function Requests($service) { @((Relay $service stats).requests) }
function Trace([string]$name, [string]$method = '', [string]$path = '', [switch]$lost) {
    $peerRequests = @(Requests $peer)
    $localRequests = @(Requests $local)
    $peerWrites = @($peerRequests | Where-Object { $_.method -notin 'GET', 'HEAD' })
    $localWrites = @($localRequests | Where-Object { $_.method -notin 'GET', 'HEAD' -and $_.path -ne '/remote-workflow/bind' })
    if ($method) {
        Check ($peerWrites.Count -eq 1 -and $peerWrites[0].method -ceq $method -and $peerWrites[0].path -ceq $path) "$name peer write count/path differs."
        Check ($localWrites.Count -eq 1 -and $localWrites[0].method -ceq $method -and $localWrites[0].path -ceq ($prefix + $path)) "$name broker write count/path differs."
    }
    else { Check ($peerWrites.Count -eq 0 -and $localWrites.Count -eq 0) "$name unexpectedly wrote settings." }
    if ($lost) {
        Check ($peerWrites[0].mode -eq 'drop') "$name did not drop the peer reply."
        Check (@($peerRequests | Where-Object { $_.method -eq 'GET' -and $_.path -ceq $path -and $_.at -gt $peerWrites[0].at }).Count -gt 0) "$name lacks a later peer read."
    }
    Check ((Hash $local.marker) -ceq $localMarkerHash -and (Hash $local.recording) -ceq $localCastHash -and
        (Hash $local.recordingConfig) -ceq $localRecordingHash) "$name changed local fixture data."
    Check (@((Api $local $snapshotRoute) | Where-Object { $_.id }).Count -eq 0) "$name created a local snapshot."
    Save-Evidence $name @{ local_requests = $localRequests; peer_requests = $peerRequests
        local_marker_sha256 = Hash $local.marker; peer_marker_sha256 = Hash $peer.marker
        peer_recording = Test-Path -LiteralPath $peer.recording
        peer_recording_enabled = (Api $peer $recordingRoute).enabled
        peer_snapshots = @((Api $peer $snapshotRoute) | Where-Object { $_.id } | Select-Object id, label, files) }
    $stages.Add($name)
    Write-Host "PASS $name"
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
function Control([string]$id) { Ui $editor "RegisteredSettings$id" }
function Ready($scope, [string]$id) {
    $found = @{}
    Await { $found.node = Ui $scope $id; $found.node -and $found.node.Current.IsEnabled } "Unavailable control $id"
    $found.node
}
function Invoke-Element($node) {
    $pattern = $null
    if ($node.TryGetCurrentPattern([Windows.Automation.InvokePattern]::Pattern, [ref]$pattern)) { $pattern.Invoke() }
    else { $node.GetCurrentPattern([Windows.Automation.TogglePattern]::Pattern).Toggle() }
}
function Click([string]$id) { Invoke-Element (Ready $editor "RegisteredSettings$id") }
function Label([string]$id) {
    if ($node = Control $id) {
        if ($node.Current.HelpText) { $node.Current.HelpText } else { $node.Current.Name }
    }
}
function Dialog([string]$action) {
    $found = @{}
    $id = if ($action -ceq '取消') { 'CloseButton' } else { 'PrimaryButton' }
    $button = [Windows.Automation.AndCondition]::new((Property name $action), (Property id $id))
    Await { $found.node = Find $editor $button; $found.node -and $found.node.Current.IsEnabled } "Missing dialog action $action"
    Invoke-Element $found.node
    Await { !(Control ConfirmTarget) -or (Control ConfirmTarget).Current.IsOffscreen } 'Confirmation did not close.'
}
function Show-Confirmation([string]$control, [string]$object) {
    Click $control
    Await { (Label ConfirmTarget) -like "*$peerAlias*" } 'Confirmation did not identify a registered service.'
    $summary = Label ConfirmTarget
    Check ($summary -like "*$($peer.config)*" -and $summary -like "*$object*") 'Confirmation omitted the bound profile or object.'
}
function Find-Choice($scope, [string]$name, [switch]$exact) {
    if (!$scope) { return }
    $items = @($scope.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true)))
    foreach ($item in $items) {
        $matches = if ($exact) { $item.Current.Name -ceq $name } else { $item.Current.Name -like "*$name*" }
        if (!$matches) { $matches = $null -ne (Find $item (Property name $name)) }
        if ($matches -and $item.Current.IsEnabled) { return $item }
    }
}
function Select-Option([string]$name) {
    $combo = Ready $editor 'RegisteredSettingsService'
    $expand = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    $chosen = @{}
    Await { $chosen.node = Find-Choice $combo $name -exact; if (!$chosen.node) { $chosen.node = Find-Choice $editor $name -exact }; $null -ne $chosen.node } "Missing registered alias $name"
    $chosen.node.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    try { $expand.Collapse() } catch [InvalidOperationException], [Windows.Automation.ElementNotAvailableException] {}
}
function Select-Row([string]$list, [string]$name) {
    $scope = Ready $editor "RegisteredSettings$list"
    $chosen = @{}
    Await { $chosen.node = Find-Choice $scope $name; $null -ne $chosen.node } "Missing row $name in $list"
    $chosen.node.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
}
function Set-Label([string]$value) {
    $node = Ready $editor 'RegisteredSettingsSnapshotLabel'
    $pattern = $null
    if (!$node.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
        $property = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::IsValuePatternAvailableProperty, $true)
        $pattern = (Find $node $property).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    }
    $pattern.SetValue($value)
}
function App-Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children, (Property pid $app.Id))
}
function Open-Desktop {
    $script:app = Spawn $exe @() $local -relay
    Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
    $script:main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    Invoke-Element (Ready $main ManagementTab)
    # Initial discovery replaces the review connection and closes overlays. Wait for the
    # management page to report the fixture PID before opening its settings overlay.
    $managementReady = Property name "daemon $($local.health.pid)"
    Await { $null -ne (Find $main $managementReady) } 'Management did not finish loading the fixture daemon.'
    Await { $node = Ui $main OpenSettingsButton; $node -and !$node.Current.IsOffscreen } 'The settings entry is unavailable.'
    Invoke-Element (Ready $main OpenSettingsButton)
    Await {
        $overlay = Ui $main SettingsOverlay
        $overlay -and !$overlay.Current.IsOffscreen -and $overlay.Current.BoundingRectangle.Width -gt 100
    } 'The settings overlay did not become visible.'
    $settings = @{}
    Await {
        $overlay = Ui $main SettingsOverlay
        $settings.button = Ui $overlay OpenRegisteredSettingsButton
        if (!$settings.button) { $settings.button = Ui $main OpenRegisteredSettingsButton }
        $settings.button -and $settings.button.Current.IsEnabled -and !$settings.button.Current.IsOffscreen
    } 'The visible settings overlay does not contain the registered-settings entry.'
    Invoke-Element $settings.button
    Await { $script:editor = App-Windows | Where-Object { Ui $_ 'RegisteredSettingsService' } | Select-Object -First 1; $null -ne $editor } 'Registered settings did not open.'
    Select-Option $peerAlias
    # WinUI can render the child before the main window has connected its client.
    Await {
        if ((Label Status) -like '已连接*') { return $true }
        if ((Label Status) -like '*本机 daemon 未连接*' -and (Control Refresh).Current.IsEnabled) {
            Invoke-Element (Control Refresh)
        }
        $false
    } 'WinUI could not read registered snapshots.'
}

function Current-Snapshot([string]$label) {
    $rows = @((Api $peer $snapshotRoute) | Where-Object { $_.label -ceq $label })
    Check ($rows.Count -eq 1) "Expected one fixture snapshot labelled $label."
    Check ($rows[0].id -match '^sync-\d{8}T\d{6}Z-[0-9a-f]{8}$') 'Unexpected fixture snapshot ID.'
    $rows[0]
}
function Backup-File($row) { Join-Path $peer.config "backups/$($row.id)/app_preferences.json" }
function Recording-Enabled($service) {
    (Get-Content -Raw -LiteralPath $service.recordingConfig | ConvertFrom-Json).enabled
}

try {
    $local = Fixture local
    $peer = Fixture peer
    $localMarkerHash = Hash $local.marker
    $localCastHash = Hash $local.recording
    $localRecordingHash = Hash $local.recordingConfig
    $originalPeerHash = Hash $peer.marker
    $originalPeerCastHash = Hash $peer.recording
    $registryPath = Join-Path $local.config 'remotes.toml'
    @"
[[remotes]]
alias = "$peerAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"

[[remotes]]
alias = "$limitedAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"
[remotes.scope]
allowed_hosts = ["b9-restricted-fixture"]
"@ | Set-Content -LiteralPath $registryPath -Encoding utf8
    $peerBinding = Bind $peerAlias
    $limited = Bind $limitedAlias
    Check ($peerBinding.allowed -and $peerBinding.trusted -and !$limited.allowed) 'Fixture scope is incorrect.'
    $prefix = $peerBinding.prefix

    if (!$FixtureOnly) {
        Open-Desktop
        Reset-Trace
        Set-Label $snapshotLabel
        Show-Confirmation SnapshotCreate $snapshotLabel
        Dialog '取消'
        Check (@((Api $peer $snapshotRoute) | Where-Object { $_.id }).Count -eq 0) 'Cancel unexpectedly created a peer snapshot.'
        Trace ui-cancel-create
    }
    else {
        Reset-Trace
        $denied = Api $local ($limited.prefix + $snapshotRoute) -relay -allowError
        Check ($denied.StatusCode -eq 403) 'Scoped registration unexpectedly read settings.'
        Trace api-scoped
    }

    Reset-Trace
    if ($FixtureOnly) { $null = Api $local ($prefix + $snapshotRoute) POST @{ label = $snapshotLabel } -relay }
    else {
        Show-Confirmation SnapshotCreate $snapshotLabel
        Dialog '创建快照'
        Await { (Label Result) -like '*已创建快照*' -and (Control SnapshotCreate).Current.IsEnabled } 'Snapshot create did not return a receipt.'
    }
    $created = Current-Snapshot $snapshotLabel
    Check ((Hash (Backup-File $created)) -ceq $originalPeerHash) 'Snapshot bytes did not come from the peer.'
    Trace snapshot-create POST $snapshotRoute

    if (!$FixtureOnly) {
        Reset-Trace
        $null = Relay $local set @{ rules = @{ ($prefix + $snapshotRoute) = @{ mode = 'delay'; method = 'GET'; seconds = 5; times = 1 } } }
        Click Refresh
        Await { (Requests $local) | Where-Object { $_.mode -ceq 'delay' } } 'Bound snapshot read was not delayed.'
        Select-Option $limitedAlias
        Await { (Label Status) -like '*只读*' -and (Label Source) -like "*$limitedAlias*" } 'Restricted source did not show its state.'
        Start-Sleep -Seconds 6
        Check ((Label Source) -like "*$limitedAlias*" -and (Label Status) -like '*只读*' -and
            !(Find-Choice (Ui $editor 'RegisteredSettingsSnapshotList') $snapshotLabel) -and !(Control SnapshotCreate).Current.IsEnabled) 'A late reply repopulated the restricted source.'
        Trace ui-switch-late-read
        Select-Option $peerAlias
        Await { (Label Status) -like '已连接*' -and (Control SnapshotCreate).Current.IsEnabled } 'Cannot return to the peer.'
    }

    Write-Marker $peer "peer-$run-live"
    $modifiedPeerHash = Hash $peer.marker
    $restorePath = "$snapshotRoute/$($created.id)/restore"
    if (!$FixtureOnly) {
        Reset-Trace
        Select-Row SnapshotList $snapshotLabel
        Show-Confirmation SnapshotRestore $created.id
        Dialog '取消'
        Check ((Hash $peer.marker) -ceq $modifiedPeerHash) 'Cancel restored peer configuration.'
        Trace ui-cancel-restore
    }
    Reset-Trace
    if ($FixtureOnly) {
        $restored = Api $local ($prefix + $restorePath) POST @{} -relay
        Check ($restored.restored.id -ceq $created.id) 'Restore receipt identified the wrong snapshot.'
    }
    else {
        Show-Confirmation SnapshotRestore $created.id
        Dialog '恢复快照'
        Await { (Label Result) -like '*已恢复快照*回滚快照*' -and (Control SnapshotCreate).Current.IsEnabled } 'Restore did not show its rollback snapshot.'
    }
    $rollback = Current-Snapshot 'pre-restore'
    Check ((Hash $peer.marker) -ceq $originalPeerHash -and (Hash (Backup-File $rollback)) -ceq $modifiedPeerHash) 'Restore or rollback bytes differ.'
    if ($FixtureOnly) { Check ($restored.rollback_snapshot_id -ceq $rollback.id) 'Restore receipt omitted rollback ID.' }
    else { Check ((Label Result) -like "*$($rollback.id)*") 'UI reported the wrong rollback snapshot.' }
    Trace snapshot-restore POST $restorePath

    Reset-Trace
    $deletePath = "$snapshotRoute/$($created.id)"
    if ($FixtureOnly) { Check ((Api $local ($prefix + $deletePath) DELETE @{} -relay).deleted) 'Snapshot deletion receipt is missing.' }
    else {
        Select-Row SnapshotList $snapshotLabel
        Show-Confirmation SnapshotDelete $created.id
        Dialog '删除快照'
        Await { (Label Result) -like '*已删除快照*' -and (Control SnapshotCreate).Current.IsEnabled } 'Snapshot deletion receipt is missing.'
    }
    Check (!(Test-Path -LiteralPath (Backup-File $created)) -and (Test-Path -LiteralPath (Backup-File $rollback))) 'Snapshot deletion affected the wrong backup.'
    Trace snapshot-delete DELETE $deletePath

    Reset-Trace
    $staleLabel = "b9-$run-stale"
    if (!$FixtureOnly) {
        Set-Label $staleLabel
        Show-Confirmation SnapshotCreate $staleLabel
    }
    Add-Content -LiteralPath $registryPath -Value "# fixture revision $run"
    if ($FixtureOnly) {
        $stale = Api $local ($prefix + $snapshotRoute) -relay -allowError
        Check ($stale.StatusCode -eq 409 -and ($stale.Content | ConvertFrom-Json).code -eq 'remote_registry_changed') 'Stale bound route remained available.'
    }
    else {
        Dialog '创建快照'
        Await { (Label Result) -like '*登记服务*已变化*' } 'Refresh of confirmation did not catch the new registry revision.'
    }
    Check (@((Api $peer $snapshotRoute) | Where-Object label -ceq $staleLabel).Count -eq 0) 'Stale confirmation wrote to the peer.'
    Trace registry-changed
    $prefix = (Bind $peerAlias).prefix

    Reset-Trace
    if ($FixtureOnly) { Check ((Api $local ($prefix + $recordingRoute) PUT @{ enabled = $true } -relay).enabled) 'Peer did not acknowledge recording enable.' }
    else {
        Click Recordings
        Await { (Label RecordingState) -ceq '录制已关闭。' } 'Recording section did not load the peer toggle.'
        Show-Confirmation RecordingToggle '新终端会话将录制输出'
        Dialog '开启录制'
        Await { (Label RecordingState) -like '录制已开启*' -and (Control RecordingToggle).Current.IsEnabled } 'Recording toggle did not enable.'
    }
    Check ((Recording-Enabled $peer) -and !(Recording-Enabled $local)) 'Recording config changed in the wrong profile.'
    Trace recording-enable PUT $recordingRoute

    Reset-Trace
    if ($FixtureOnly) {
        $cast = Api $local "$prefix/recordings/$recordingId" -relay
        Check ($cast.info.host -ceq $peer.host -and $cast.content -like "*$($peer.host)-$run*" -and
            $cast.content -notlike "*$($local.host)*") 'Bound replay returned the wrong transcript.'
    }
    else {
        Select-Row RecordingList $peer.host
        Click RecordingReplay
        $player = @{}
        Await { $player.window = App-Windows | Where-Object { $_.Current.Name -like "回放*$peerAlias*$($peer.host)" } |
              Select-Object -First 1; $null -ne $player.window } 'Bound replay did not open the registered transcript.'
        Check ((Ui $player.window RecordingLabel).Current.Name -like "*$peerAlias*$($peer.host)*") 'Player did not label the recording origin.'
        Invoke-Element (Ready $player.window RecordingPlayPause)
        Await { (Ui $player.window RecordingStatus).Current.Name -ceq '回放结束' } 'Replay did not play to the end.'
        Invoke-Element (Ready $player.window RecordingClose)
    }
    Check (@((Requests $peer) | Where-Object { $_.method -eq 'GET' -and $_.path -ceq "/recordings/$recordingId" }).Count -eq 1) 'Replay did not read exactly one peer transcript.'
    Trace recording-replay

    $recordingDelete = "/recordings/$($recordingId)?confirm=delete"
    if (!$FixtureOnly) {
        Reset-Trace
        Show-Confirmation RecordingDelete $recordingId
        Dialog '取消'
        Check ((Hash $peer.recording) -ceq $originalPeerCastHash) 'Cancelling deletion changed the recording.'
        Trace ui-cancel-recording-delete
    }
    Reset-Trace
    if ($FixtureOnly) { Check ((Api $local ($prefix + $recordingDelete) DELETE @{} -relay).id -ceq $recordingId) 'Recording deletion receipt has the wrong ID.' }
    else {
        Show-Confirmation RecordingDelete $recordingId
        Dialog '删除录制'
        Await { (Label Result) -like "*已删除录制*$recordingId*" -and (Control RecordingToggle).Current.IsEnabled } 'The recording deletion receipt is missing.'
    }
    Check (!(Test-Path -LiteralPath $peer.recording) -and (Test-Path -LiteralPath $local.recording)) 'Recording deletion affected the wrong capture.'
    Trace recording-delete DELETE $recordingDelete

    Reset-Trace
    $null = Relay $peer set @{ rules = @{ $recordingRoute = @{ mode = 'drop'; method = 'PUT'; times = 1 } } }
    if ($FixtureOnly) {
        $lost = Api $local ($prefix + $recordingRoute) PUT @{ enabled = $false } -relay -allowError
        Check ($lost.StatusCode -eq 502 -and ($lost.Content | ConvertFrom-Json).code -eq 'remote_service_receipt_unknown') 'Broker did not report ambiguous peer receipt.'
        Check (!(Api $local ($prefix + $recordingRoute) -relay).enabled) 'Read-only recovery did not see the applied peer state.'
    }
    else {
        Show-Confirmation RecordingToggle '新终端会话将停止录制'
        Dialog '关闭录制'
        Await { (Label Result) -like '*结果待确认*已关闭录制*' -and (Control Review).Current.IsEnabled } 'Dropped reply did not lead to read-only reconciliation.'
        Check (!(Control RecordingToggle).Current.IsEnabled -and !(Control Service).Current.IsEnabled) 'Pending result did not guard the original binding.'
        Click Refresh
        Await { (Label Result) -like '*结果待确认*' -and (Control Review).Current.IsEnabled } 'A repeated read lost the unknown result.'
    }
    Check (!(Recording-Enabled $peer) -and !(Recording-Enabled $local)) 'Dropped reply left the wrong toggle state.'
    Trace recording-lost-reply PUT $recordingRoute -lost
    if (!$FixtureOnly) {
        Reset-Trace
        Click Review
        Dialog '确认已核对'
        Await { (Label Result) -like '*已核对当前服务状态*' -and (Control RecordingToggle).Current.IsEnabled } 'Acknowledging the read did not reopen editing.'
        Trace ui-acknowledge-no-replay
        Click Close
    }
}
catch {
    $failure = $_
    if (!$FixtureOnly -and $main) {
        try {
            $controls = @(foreach ($element in $main.FindAll([Windows.Automation.TreeScope]::Descendants,
                [Windows.Automation.Condition]::TrueCondition)) {
                $state = $element.Current
                if ($state.AutomationId -like '*Settings*' -or $state.Name -like '*设置*' -or $state.Name -like '*daemon*') {
                    @{ id = $state.AutomationId; name = $state.Name; enabled = $state.IsEnabled; offscreen = $state.IsOffscreen }
                }
            })
            Save-Evidence ui-controls-on-failure $controls
        } catch {}
    }
    if (!$FixtureOnly -and $editor) {
        try { Write-Host "Registered settings status: $(Label Status) · $(Label Result)" } catch {}
    }
}
finally {
    if ($app -and !$app.HasExited) {
        try { $null = $app.CloseMainWindow(); $null = $app.WaitForExit(3000) } catch {}
    }
    foreach ($service in $fixtures) { try { $null = Invoke-FixtureCli $service @('daemon', 'stop') } catch {} }
    foreach ($child in $children) {
        try { if (!$child.HasExited) { $child.Kill($true); $null = $child.WaitForExit(5000) } } catch {}
        $child.Dispose()
    }
    Save-Evidence summary @{ ok = $null -eq $failure; fixture_only = $FixtureOnly.IsPresent; stages = $stages.ToArray()
        failure = if ($failure) { $failure.Exception.GetType().Name + ': ' + $failure.Exception.Message } else { $null } }
    if ([IO.Directory]::Exists($temp)) {
        $checkedTemp = (Resolve-Path -LiteralPath $temp).Path
        $tempParent = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)
        if ((Split-Path -Parent $checkedTemp) -eq $tempParent -and (Split-Path -Leaf $checkedTemp) -like 'a2s-b9-settings-*') {
            Remove-Item -LiteralPath $checkedTemp -Recurse -Force
        }
    }
}
if ($failure) { throw $failure }
Write-Host "Evidence: $evidence"
