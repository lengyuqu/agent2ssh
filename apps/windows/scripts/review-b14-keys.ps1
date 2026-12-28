#requires -Version 7.3
<#
Run with pwsh -STA -File review-b14-keys.ps1 -Package <directory> -OutputDirectory <directory>.
-FixtureOnly verifies the bound API on two disposable daemon and OpenSSH pairs without launching WinUI.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [string]$DockerPath,
    [switch]$FixtureOnly
)

$ErrorActionPreference = 'Stop'
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appExe = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
foreach ($file in $appExe, $cli) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA for WinUI.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
}
$docker = if ($DockerPath) { (Resolve-Path -LiteralPath $DockerPath).Path }
    else { (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source }
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [Guid]::NewGuid().ToString('N').Substring(0, 10)
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b14-keys-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b14-keys-').FullName
$services = [Collections.Generic.List[hashtable]]::new()
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$containers = [Collections.Generic.List[string]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$checks = [Collections.Generic.List[string]]::new()
$peerAlias = 'b14-key-inventory'
$limitedAlias = 'b14-key-limited'
$shared = 'b14-shared'
$variant = 'b14-variant'
$localVariant = 'b14-local-path-alias'
$outside = 'b14-external-same-name'
$keyName = 'id-b14-shared'
$unusedName = 'id-b14-unused'
$app = $main = $editor = $failure = $null

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 30) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } }
        catch [Net.Http.HttpRequestException], [Microsoft.PowerShell.Commands.HttpResponseException] {}
        catch {
            if ($_.Exception.GetType().FullName -ne 'System.Windows.Automation.ElementNotAvailableException') { throw }
        }
        Start-Sleep -Milliseconds 120
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Save([string]$name, $data) {
    ConvertTo-Json -InputObject $data -Depth 14 |
        Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8
}
function Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $port = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($port))
    $port
}
function Spawn([string]$file, [string[]]$arguments, $side, [switch]$ThroughRelay, [switch]$Redirect) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -ne $appExe
    $start.WorkingDirectory = if ($file -eq $appExe -or $file -eq $cli) { Split-Path -Parent $file } else { $temp }
    $start.RedirectStandardOutput = $start.RedirectStandardError = $Redirect.IsPresent
    $start.RedirectStandardInput = $file -eq $docker
    foreach ($arg in $arguments) { $start.ArgumentList.Add($arg) }
    if ($side) {
        foreach ($name in 'AGENT2SSH_CONFIG_DIR', 'APPDATA', 'LOCALAPPDATA', 'HOME', 'USERPROFILE') {
            $start.Environment[$name] = $side.config
        }
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $side.config 'layout'
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = if ($ThroughRelay) { $side.relay } else { $side.address }
        foreach ($name in 'AGENT2SSH_DAEMON_URL', 'AGENT2SSH_DAEMON_TOKEN') { $null = $start.Environment.Remove($name) }
    }
    $process = [Diagnostics.Process]::Start($start)
    $children.Add($process)
    $process
}
function Invoke-FixtureCli($side, [string[]]$arguments) {
    $process = Spawn $cli $arguments $side -Redirect
    $stdout = $process.StandardOutput.ReadToEndAsync()
    $stderr = $process.StandardError.ReadToEndAsync()
    Check ($process.WaitForExit(20000) -and $process.ExitCode -eq 0) "Fixture CLI did not complete $($arguments[0]) $($arguments[1])."
    if ($arguments[1] -in 'start', 'stop') { return }
    $stdout.WaitAsync([TimeSpan]::FromSeconds(5)).GetAwaiter().GetResult()
}
function Api($side, [string]$path, [string]$method = 'GET', $body = $null, [switch]$ThroughRelay, [switch]$AllowError) {
    $address = if ($ThroughRelay) { $side.relay } else { $side.address }
    $request = @{ Uri = "http://$address$path"; NoProxy = $true; Method = $method; TimeoutSec = 25
        Headers = @{ Authorization = "Bearer $($side.token)" } }
    if ($ThroughRelay) { $request.Headers['x-agent2ssh-workflow-instance'] = $side.health.instance_id }
    if ($null -ne $body) { $request.ContentType = 'application/json'; $request.Body = ConvertTo-Json $body -Depth 12 -Compress }
    if ($AllowError) { return Invoke-WebRequest @request -SkipHttpErrorCheck }
    Invoke-RestMethod @request
}
function Relay($side, [string]$op, [hashtable]$extra = @{}) {
    $body = (@{ op = $op } + $extra) | ConvertTo-Json -Depth 14 -Compress
    Invoke-RestMethod -Uri "http://$($side.control)/$op" -Method Post -NoProxy -TimeoutSec 5 -ContentType 'application/json' -Body $body
}
function New-Backend([string]$name, [string]$sshdSide) {
    $side = @{
        config = [IO.Directory]::CreateDirectory((Join-Path $temp $name)).FullName
        address = "127.0.0.1:$(Port)"; relay = "127.0.0.1:$(Port)"; control = "127.0.0.1:$(Port)"
        container = "a2s-b14-keys-$run-$name"; sshPort = Port; sshUser = ''
    }
    $services.Add($side)
    $containers.Add($side.container)
    $sshd = Spawn $docker @('run', '--rm', '-i', '--name', $side.container,
        '-p', "127.0.0.1:$($side.sshPort):$($side.sshPort)", '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        'agent2ssh-windows-sshd:local', "$($side.sshPort)", '/tmp/fixture-client', 'sftp', $sshdSide) $null -Redirect
    $null = $sshd.StandardError.ReadToEndAsync()
    $ready = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    if ($ready -notmatch '^READY (.+)$') { throw "OpenSSH fixture $name did not start." }
    $side.sshUser = $Matches[1]

    $null = Invoke-FixtureCli $side @('daemon', 'start')
    $side.token = (Get-Content -Raw -LiteralPath (Join-Path $side.config 'daemon.token')).Trim()
    Await { (Api $side '/health').ok } "Daemon fixture $name did not start."
    $side.health = Api $side '/health'
    $actualConfig = $side.health.config_dir -replace '^[\\]{2}\?[\\]', ''
    Check ($actualConfig -eq $side.config) "Daemon fixture $name used another configuration."
    Check ('remote.workflow.private_management' -cin $side.health.capabilities) "Fixture $name lacks bound key inventory."
    $null = Spawn $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'),
        '--listen', $side.relay.Split(':')[1], '--upstream', $side.address,
        '--control', $side.control.Split(':')[1], '--semantic-trace') $null -Redirect
    Await { $null -ne (Relay $side stats) } "Daemon fixture $name relay did not start."
    $side
}
function New-Host($side, [string]$name, [string]$path) {
    $entry = @{ name = $name; host = '127.0.0.1'; user = $side.sshUser; port = $side.sshPort; key_path = $path }
    $null = Api $side '/hosts' PUT @{ intent = 'create'; host = $entry }
}
function Bind([string]$alias) {
    $registry = (Invoke-FixtureCli $local @('daemon', 'registry', 'list') | ConvertFrom-Json).snapshot.revision
    Check ($registry -match '^[a-f0-9]{64}$') 'Unexpected fixture registry revision.'
    $reply = Api $local '/remote-workflow/bind' POST @{ alias = $alias; registry = $registry } -ThroughRelay
    Check ($reply.health.instance_id -ceq $peer.health.instance_id) "Bound wrong peer for $alias."
    [pscustomobject]@{ reply = $reply; prefix = "/remote-workflow/$alias/$registry/$($reply.health.instance_id)" }
}
function Append-RegistryEntry([string]$alias) {
    $extra = @"

[[remotes]]
alias = "$alias"
url = "http://$($peer.relay)"
token = "$($peer.token)"
"@
    Add-Content -LiteralPath $registryFile -Value $extra -Encoding utf8
}
function Snapshot-Effects {
    $values = [ordered]@{}
    foreach ($side in $local, $peer) {
        $command = 'source /tmp/a2s-sftp-login-count >/dev/null; grep -c "^Connection from " "$log" || :'
        $attempts = (& $docker exec $side.container bash -c $command | Out-String).Trim()
        Check ($LASTEXITCODE -eq 0 -and $attempts -match '^\d+$') 'Could not count OpenSSH connections.'
        $logins = (& $docker exec $side.container bash /tmp/a2s-sftp-login-count | Out-String).Trim()
        Check ($LASTEXITCODE -eq 0 -and $logins -match '^\d+$') 'Could not count OpenSSH logins.'
        $hostFile = Join-Path $side.config 'hosts.json'
        $keyFiles = @(Get-ChildItem -LiteralPath (Join-Path $side.config 'keys') -File |
            Sort-Object Name | ForEach-Object { @{ name = $_.Name; hash = (Get-FileHash -LiteralPath $_.FullName).Hash } })
        $values[$side.container] = @{ attempts = [int]$attempts; logins = [int]$logins
            hosts = (Get-FileHash -LiteralPath $hostFile).Hash; keys = $keyFiles
            retained = @((Api $side '/connections') | Where-Object connected).Count
            sessions = @((Api $side '/sessions/usage').sessions | Where-Object { $_ }).Count }
    }
    $values
}
function Assert-Effects($before, $after, [string]$label) {
    Check (($before | ConvertTo-Json -Depth 8 -Compress) -ceq ($after | ConvertTo-Json -Depth 8 -Compress)) "$label changed hosts, keys, or connection state."
    foreach ($value in $after.Values) {
        Check ($value.attempts -eq 0 -and $value.logins -eq 0 -and $value.retained -eq 0 -and $value.sessions -eq 0) "$label opened an SSH connection."
    }
    $brokerRequests = @((Relay $local stats).requests)
    $peerRequests = @((Relay $peer stats).requests)
    Check (@($brokerRequests | Where-Object { $_.method -notin 'GET', 'HEAD' -and $_.path -cne '/remote-workflow/bind' }).Count -eq 0) "$label submitted a broker write."
    Check (@($peerRequests | Where-Object { $_.method -notin 'GET', 'HEAD' }).Count -eq 0) "$label submitted a peer write."
    Check (@(($brokerRequests + $peerRequests) | Where-Object { $_.semantic -eq 'websocket' }).Count -eq 0) "$label opened a terminal websocket."
    Save $label @{ effects = $after; broker = $brokerRequests; peer = $peerRequests }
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
    $match = @{}
    Await { $match.node = Ui $scope $id; $match.node -and $match.node.Current.IsEnabled -and !$match.node.Current.IsOffscreen } "Unavailable control $id."
    $match.node
}
function Click($scope, [string]$id) {
    (Ready $scope $id).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Label($scope, [string]$id) {
    $node = Ui $scope $id
    if ($node) { if ($node.Current.HelpText) { $node.Current.HelpText } else { $node.Current.Name } }
}
function Find-Choice($scope, [string]$label, [switch]$Prefix) {
    if (!$scope) { return }
    foreach ($item in $scope.FindAll([Windows.Automation.TreeScope]::Descendants, (Property selectable $true))) {
        $matches = if ($Prefix) { $item.Current.Name.StartsWith($label, [StringComparison]::Ordinal) }
            else { $item.Current.Name -ceq $label -or $null -ne (Find $item (Property name $label)) }
        if ($matches -and $item.Current.IsEnabled -and !$item.Current.IsOffscreen) { return $item }
    }
}
function Choose-Combo($scope, [string]$id, [string]$label) {
    $combo = Ready $scope $id
    $expand = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    $match = @{}
    Await {
        $match.node = Find-Choice $combo $label
        if (!$match.node) { $match.node = Find-Choice $scope $label }
        $null -ne $match.node
    } "Could not select $label in $id."
    $match.node.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    try { $expand.Collapse() } catch [InvalidOperationException], [Windows.Automation.ElementNotAvailableException] {}
}
function Select-Service([string]$alias) { Choose-Combo $editor RegisteredKeysService $alias }
function Select-Key([string]$name, $scope = $editor, [string]$id = 'RegisteredKeysList') {
    $list = Ready $scope $id
    $match = @{}
    Await { $match.node = Find-Choice $list "$name · " -Prefix; $null -ne $match.node } "Missing managed key $name."
    $match.node.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
}
function App-Window([string]$id) {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,
        (Property pid $app.Id)) | Where-Object { Ui $_ $id } | Select-Object -First 1
}
. "$PSScriptRoot/review-settings-navigation.ps1"
function Open-Desktop {
    $script:app = Spawn $appExe @() $local -ThroughRelay
    Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
    $script:main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    Await { Test-ReviewSettingsFixtureReady $main } 'WinUI did not finish loading the fixture daemon.'
    Open-ReviewSettingsPage $main "诊断" Page_diagnostics
    Await { (Label $main DiagnosticsVersion) -like "*PID $($local.health.pid)" } 'WinUI did not attach to the fixture daemon.'
    Open-ReviewSettingsPage $main "SSH 密钥" Page_keys
    Select-Key $keyName $main KeyList
    Await { (Label $main KeyReferenceStatus) -ceq '引用主机 · 2 台' } 'Local authoritative reference count is wrong.'
    Click $main KeyReferenceToggle
    Click $main "KeyReferenceHost-$localVariant"
    Await {
        !(Get-ReviewSettingsControl $main SettingsSearch) -and
            (Label $main HostSelectionAlias) -ceq $localVariant -and
            (Label $main HostFilterCount) -like "*已定位 $localVariant*"
    } 'The local path alias was not located.'
    Pass 'WinUI local managed keys use the authoritative canonical reference'
    $pageMenu = Find $main (Property name '页面与工具菜单')
    Check ($null -ne $pageMenu) 'Main menu not found.'
    $pageMenu.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Click $main MenuRegisteredKeys
    Await { $script:editor = App-Window RegisteredKeysService; $null -ne $editor } 'Registered service key window did not open.'
    Await { (Label $editor RegisteredKeysStatus) -ceq '请选择登记服务。' } 'The window selected a service implicitly.'
}
function Assert-References([int]$count) {
    $caption = if ($count -eq 0) { '暂无主机引用' } else { "引用主机 · $count 台" }
    Await { (Label $editor RegisteredKeysReferenceStatus) -ceq $caption } "Expected $caption."
}

try {
    $local = New-Backend local 'a'
    $peer = New-Backend peer 'b'
    $localKey = Api $local '/keys/generate' POST @{ name = $keyName; algorithm = 'ed25519' }
    $peerKey = Api $peer '/keys/generate' POST @{ name = $keyName; algorithm = 'ed25519' }
    $null = Api $peer '/keys/generate' POST @{ name = $unusedName; algorithm = 'ed25519' }
    foreach ($item in @(@{ side = $local; key = $localKey }, @{ side = $peer; key = $peerKey })) {
        $root = (Join-Path $item.side.config keys) + [IO.Path]::DirectorySeparatorChar
        Check ($item.key.private_path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) 'A key is outside the isolated fixture.'
    }
    $externalDir = [IO.Directory]::CreateDirectory((Join-Path $temp 'external')).FullName
    $externalKey = Join-Path $externalDir $keyName
    Copy-Item -LiteralPath $peerKey.private_path -Destination $externalKey
    New-Host $local $shared $localKey.private_path
    $keyAlias = Join-Path $local.config 'key-path-alias'
    $null = New-Item -ItemType Junction -Path $keyAlias -Target (Join-Path $local.config keys)
    $localVariantPath = Join-Path $keyAlias $keyName
    New-Host $local $localVariant $localVariantPath
    $localReferences = ((Api $local '/keys') | Where-Object name -CEQ $keyName).host_references
    Check (($localReferences | Where-Object alias -CEQ $localVariant).key_path -ceq $localVariantPath) 'The daemon missed the local key directory alias.'
    Check ((Api $local "/keys/by-name/$keyName" DELETE -AllowError).StatusCode -eq 409) 'The daemon allowed deletion of a referenced key.'
    New-Host $peer $shared $peerKey.private_path
    $variantPath = $peerKey.private_path.Replace('\', '/')
    New-Host $peer $variant $variantPath
    New-Host $peer $outside $externalKey

    $registryFile = Join-Path $local.config 'remotes.toml'
    $registry = @"
[[remotes]]
alias = "$peerAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"

[[remotes]]
alias = "$limitedAlias"
url = "http://$($peer.relay)"
token = "$($peer.token)"
[remotes.scope]
allowed_hosts = ["$shared"]
"@
    Set-Content -LiteralPath $registryFile -Value $registry -Encoding utf8
    $before = Snapshot-Effects
    $bound = Bind $peerAlias
    $limited = Bind $limitedAlias
    Check ($bound.reply.private_management -and !$limited.reply.private_management) 'Fixture permission mismatch.'
    $rows = @((Api $local ($bound.prefix + '/keys') -ThroughRelay) | Where-Object name)
    $row = $rows | Where-Object name -CEQ $keyName
    $empty = $rows | Where-Object name -CEQ $unusedName
    Check ($rows.Count -eq 2 -and $row.private_path -ceq $peerKey.private_path -and
        $row.private_path -cne $localKey.private_path) 'The bound API returned another inventory.'
    Check ((($row.host_references.alias | Sort-Object -CaseSensitive) -join ',') -ceq "$shared,$variant" -and
        ($row.host_references | Where-Object alias -CEQ $variant).key_path -ceq $variantPath) 'The daemon did not report the expected aliases and path spelling.'
    Check ($null -ne $empty.host_references -and $empty.host_references.Count -eq 0) 'Missing explicit empty result.'
    Check (($bound.reply.hosts | Where-Object name -CEQ $shared).port -eq $peer.sshPort -and
        ($limited.reply.hosts | Where-Object name -CNE $shared).Count -eq 0) 'The bind response leaked hosts or returned the wrong destination.'
    Check ((Api $local ($limited.prefix + '/keys') -ThroughRelay -AllowError).StatusCode -eq 403) 'Scoped key inventory was not refused.'
    Append-RegistryEntry 'b14-registration-changed'
    Check ((Api $local ($bound.prefix + '/keys') -ThroughRelay -AllowError).StatusCode -eq 409) 'Stale registry was not refused.'
    Set-Content -LiteralPath $registryFile -Value $registry -Encoding utf8
    Assert-Effects $before (Snapshot-Effects) 'bound-key-protocol'
    Pass 'Bound inventory, canonical path variation, visible hosts, explicit empty, restricted access and stale registry'

    if (!$FixtureOnly) {
        $null = Relay $local reset
        $null = Relay $peer reset
        Open-Desktop
        Select-Service $peerAlias
        Select-Key $unusedName
        Assert-References 0
        Check (!(Ui $editor RegisteredKeysReferenceToggle) -or (Ui $editor RegisteredKeysReferenceToggle).Current.IsOffscreen) 'Unused key has an expand control.'
        Select-Key $keyName
        Assert-References 2
        Check ((Label $editor RegisteredKeysMetadata).Contains($peerKey.private_path)) 'Wrong key metadata path.'
        foreach ($node in $editor.FindAll([Windows.Automation.TreeScope]::Descendants, [Windows.Automation.Condition]::TrueCondition)) {
            Check (!$node.Current.Name.Contains($peerKey.public_key) -and !$node.Current.HelpText.Contains($peerKey.public_key)) 'Registered inventory displayed key material.'
        }
        Click $editor RegisteredKeysReferenceToggle
        $null = Ready $editor "RegisteredKeysReferenceHost-$variant"
        Check (!(Ui $editor "RegisteredKeysReferenceHost-$outside")) 'Same external basename was treated as a reference.'
        Click $editor RegisteredKeysReferenceToggle
        Await { !(Ui $editor "RegisteredKeysReferenceHost-$variant") } 'References did not collapse.'
        Click $editor RegisteredKeysReferenceToggle
        Click $editor "RegisteredKeysReferenceHost-$shared"
        Await {
            $script:connections = App-Window RegisteredConnectionsService
            $connections -and (Label $connections RegisteredConnectionsDetail) -like "*127.0.0.1:$($peer.sshPort)*" -and
                (Label $editor RegisteredKeysResult) -like "*定位主机「$shared」*"
        } 'The shared alias did not locate the peer host.'
        Pass 'WinUI key metadata, empty result, expanded references and cross-window peer location'

        $legacy = @($rows | ForEach-Object {
            $copy = $_.PSObject.Copy()
            $copy.PSObject.Properties.Remove('host_references')
            $copy
        })
        $null = Relay $peer set @{ rules = @{ '/keys' = @{ mode = 'respond'; exact = $true; method = 'GET'
            body = ConvertTo-Json -InputObject $legacy -Depth 8 -Compress } } }
        Click $editor RegisteredKeysRefresh
        Select-Key $keyName
        Assert-References 1
        Await { (Label $editor RegisteredKeysCompatibility) -like '*路径完全一致*' } 'Legacy path limitation was missing.'
        Click $editor RegisteredKeysReferenceToggle
        $null = Ready $editor "RegisteredKeysReferenceHost-$shared"
        Check (!(Ui $editor "RegisteredKeysReferenceHost-$variant")) 'Legacy peer path was interpreted locally.'
        $legacyRow = $legacy | Where-Object name -CEQ $keyName
        Add-Member -InputObject $legacyRow -NotePropertyName host_references -NotePropertyValue @()
        $null = Relay $peer set @{ rules = @{ '/keys' = @{ mode = 'respond'; exact = $true; method = 'GET'
            body = ConvertTo-Json -InputObject $legacy -Depth 8 -Compress } } }
        Click $editor RegisteredKeysRefresh
        Select-Key $keyName
        Assert-References 0
        $null = Relay $peer clear
        Pass 'WinUI legacy exact-path result and authoritative empty override'

        $null = Relay $peer set @{ rules = @{ '/keys' = @{ mode = 'respond'; exact = $true; method = 'GET'
            status = 502; body = '{"error":"fixture unavailable"}' } } }
        Click $editor RegisteredKeysRefresh
        Await { (Label $editor RegisteredKeysStatus) -like '*离线或未响应*' } 'Unavailable service did not clear the inventory.'
        Check (!(Find-Choice (Ui $editor RegisteredKeysList) "$keyName · " -Prefix)) 'Unavailable service left stale key data.'
        $null = Relay $peer clear

        $null = Relay $peer set @{ rules = @{ '/keys' = @{ mode = 'delay'; exact = $true; method = 'GET'; seconds = 3 } } }
        Click $editor RegisteredKeysRefresh
        Await { @((Relay $peer stats).requests | Where-Object { $_.path -ceq '/keys' -and $_.mode -eq 'delay' }).Count -gt 0 } 'The delayed key read did not start.'
        Select-Service $limitedAlias
        Await { (Label $editor RegisteredKeysStatus) -like '*管理员权限*' } 'Restricted service did not show the refusal.'
        $null = Relay $peer clear
        Start-Sleep -Milliseconds 3200
        Check ((Label $editor RegisteredKeysStatus) -like '*管理员权限*' -and
            !(Find-Choice (Ui $editor RegisteredKeysList) "$keyName · " -Prefix)) 'Canceled response repainted another service.'
        Select-Service $peerAlias
        Select-Key $keyName
        Assert-References 2
        Click $editor RegisteredKeysReferenceToggle
        Append-RegistryEntry 'b14-ui-changed'
        Click $editor "RegisteredKeysReferenceHost-$shared"
        Await { (Label $editor RegisteredKeysResult) -like '*已变化*' } 'Stale UI registration was not rejected.'
        Check (!(Ui $editor "RegisteredKeysReferenceHost-$shared")) 'Stale registration left a navigable reference.'
        Pass 'WinUI scoped selection, canceled read and stale registration rejection'

        Click $editor RegisteredKeysRefresh
        Select-Key $keyName
        Assert-References 2
        Click $editor RegisteredKeysReferenceToggle
        $current = (Api $peer '/hosts') | Where-Object name -CEQ $shared
        $draft = $current.PSObject.Copy()
        $draft.key_path = $externalKey
        $null = Api $peer '/hosts' PUT @{ intent = 'update'; original_name = $shared; expected = $current; host = $draft }
        $afterEdit = Snapshot-Effects
        Click $editor "RegisteredKeysReferenceHost-$shared"
        Await { (Label $editor RegisteredKeysResult) -like '*已变化*' } 'Changed host reference was not rejected.'
        Assert-Effects $afterEdit (Snapshot-Effects) 'winui-key-location'
        Pass 'WinUI rejected a changed reference and generated zero SSH sessions or writes'
        Click $editor RegisteredKeysClose
    }
}
catch {
    $failure = $_
    if (!$FixtureOnly -and $editor) {
        try { Save 'winui-on-failure' @{ status = Label $editor RegisteredKeysStatus; result = Label $editor RegisteredKeysResult } } catch {}
    }
}
finally {
    if ($app -and !$app.HasExited) {
        try { $null = $app.CloseMainWindow(); $null = $app.WaitForExit(3000) } catch {}
    }
    foreach ($side in $services) { try { $null = Invoke-FixtureCli $side @('daemon', 'stop') } catch {} }
    foreach ($container in $containers) { & $docker rm -f $container *> $null }
    foreach ($child in $children) {
        try { if (!$child.HasExited) { $child.Kill($true); $null = $child.WaitForExit(5000) } } catch {}
        $child.Dispose()
    }
    Save summary @{ ok = $null -eq $failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks.ToArray()
        failure = if ($failure) { $failure.Exception.Message } else { $null } }
    if (Test-Path -LiteralPath $temp) {
        $resolved = (Resolve-Path -LiteralPath $temp).Path
        $root = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd([IO.Path]::DirectorySeparatorChar)
        if ((Split-Path -Parent $resolved) -eq $root -and (Split-Path -Leaf $resolved) -like 'a2s-b14-keys-*') {
            Remove-Item -LiteralPath $resolved -Recurse -Force
        }
    }
}
if ($failure) { throw $failure }
Write-Host "Evidence: $evidence"
