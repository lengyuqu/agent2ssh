#requires -Version 7.3
<# pwsh -STA -File review-b17-auto.ps1 -Package <integrated-folder> -OutputDirectory <evidence>
   -FixtureOnly checks the real daemon and backup objects without opening WinUI.
   AutoBackupTests.Verify() checks the ten-minute interval with a controllable clock. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$FixtureOnly)

$ErrorActionPreference = 'Stop'
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appExe = Join-Path $packageRoot 'Agent2SSHNative.exe'
$appAssembly = Join-Path $packageRoot 'Agent2SSHNative.dll'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$daemon = Join-Path $packageRoot 'tools/agent2ssh-daemon.exe'
foreach ($file in $appExe, $appAssembly, $cli, $daemon) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package file $file" }
}
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Run the WinUI probe with pwsh -STA.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
}
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$root = [IO.Directory]::CreateTempSubdirectory('a2s-b17-auto-webdav-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $root 'profile')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $root 'layout')).FullName
$appData = [IO.Directory]::CreateDirectory((Join-Path $root 'appdata')).FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) (Split-Path -Leaf $root) }
$outputDir = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$children = [Collections.Generic.List[Diagnostics.Process]]::new()
$stages = [Collections.Generic.List[string]]::new()
$reservations = [Collections.Generic.List[Net.Sockets.TcpListener]]::new()
$token = ''
$daemonStarted = $false
$failure = $null
$firstPath = 'b17-auto/backup-a.json'
$secondPath = 'b17-auto/backup-b.json'
$draftPath = 'b17-auto/unsaved-draft.json'
$preferencePath = Join-Path $config 'windows-webdav-auto-backup.v1.json'
$httpPassword = 'b17-auto-test-webdav-password'
$syncPassword = 'b17-auto-test-sync-password'
$originalHosts = Join-Path $config 'hosts.json'

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$name) { $stages.Add($name); Write-Host "PASS $name" }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 20) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $condition) { return } }
        catch [System.Net.Http.HttpRequestException], [System.Net.WebException] {}
        catch {
            if ($_.Exception.GetType().FullName -ne 'System.Windows.Automation.ElementNotAvailableException') { throw }
        }
        Start-Sleep -Milliseconds 120
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Reserve-Port {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $reservations.Add($listener)
    $listener.LocalEndpoint.Port
}
function Start-Fixture([string]$file, [string[]]$arguments, [string]$address = '') {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $file -ne $appExe
    $start.WorkingDirectory = $root
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    if ($address) {
        $start.Environment['AGENT2SSH_CONFIG_DIR'] = $config
        $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $address
        $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
        $start.Environment['APPDATA'] = $appData
        $start.Environment['LOCALAPPDATA'] = $appData
        $start.Environment['CODEBUDDY_CONFIG_DIR'] = Join-Path $root 'codebuddy'
        foreach ($name in 'AGENT2SSH_DAEMON_URL', 'AGENT2SSH_DAEMON_TOKEN') { $null = $start.Environment.Remove($name) }
    }
    $process = [Diagnostics.Process]::Start($start)
    $children.Add($process)
    $process
}
function Api([string]$path, [string]$method = 'GET', $body = $null, [string]$instance = '',
    [switch]$Relay, [switch]$AllowError) {
    $address = if ($Relay) { $relayAddress } else { $daemonAddress }
    $headers = @{}
    if ($token) { $headers.Authorization = "Bearer $token" }
    if ($instance) { $headers['x-agent2ssh-workflow-instance'] = $instance }
    $request = @{ Uri = "http://$address$path"; Method = $method; NoProxy = $true; TimeoutSec = 15; Headers = $headers }
    if ($null -ne $body) { $request.ContentType = 'application/json'; $request.Body = ConvertTo-Json $body -Depth 10 -Compress }
    if ($AllowError) { $request.SkipHttpErrorCheck = $true; return Invoke-WebRequest @request }
    Invoke-RestMethod @request
}
function Save-Target([string]$path, [bool]$enabled = $true, [switch]$SetSecrets) {
    $body = @{ enabled = $enabled; url = $davUrl; username = 'davuser'; remote_path = $path }
    if ($SetSecrets) { $body.password = $httpPassword; $body.sync_password = $syncPassword }
    Api '/webdav/config' 'PUT' $body
}
function Push-Body([string]$path) {
    @{ expected_target = @{ enabled = $true; url = $davUrl; username = 'davuser'; remote_path = $path } }
}
function Dav-State { Invoke-RestMethod "$davUrl/__ctl/state" -NoProxy -TimeoutSec 5 }
function Relay([string]$operation, [hashtable]$body = @{}) {
    $json = ConvertTo-Json (@{ op = $operation } + $body) -Depth 12 -Compress
    Invoke-RestMethod "http://127.0.0.1:$controlPort/$operation" -Method POST -NoProxy -TimeoutSec 5 -ContentType 'application/json' -Body $json
}
function Uploads { @((Dav-State).requests | Where-Object { $_[0] -ceq 'PUT' }) }
function Pushes { @((Relay stats).requests | Where-Object { $_.method -ceq 'POST' -and $_.path -ceq '/webdav/push' }) }
function Export-Backup([string]$path, [string]$file) {
    $backup = Join-Path $outputDir $file
    $query = [uri]::EscapeDataString("/$path")
    Invoke-WebRequest "$davUrl/__ctl/dump?path=$query" -NoProxy -TimeoutSec 5 -OutFile $backup
    $bytes = [IO.File]::ReadAllBytes($backup)
    $magic = 'AGENT2SSH_ENCRYPTED_BACKUP_V1'
    $encrypted = $bytes.Length -gt $magic.Length -and [Text.Encoding]::ASCII.GetString($bytes, 0, $magic.Length) -ceq $magic
    Check $encrypted "The actual object at $path was not a desktop encrypted backup."
    Check (![Text.Encoding]::UTF8.GetString($bytes).Contains('b17-auto-webdav-fixture-host')) 'The object included the plaintext marker.'
}
function Test-BoundProtocol {
    $null = Save-Target $firstPath -SetSecrets
    $badInstance = Api '/webdav/push' 'POST' (Push-Body $firstPath) ([guid]::NewGuid()) -AllowError
    Check ($badInstance.StatusCode -eq 409 -and @((Dav-State).requests).Count -eq 0) 'The daemon accepted a stale instance.'
    $null = Save-Target $secondPath
    $stale = Api '/webdav/push' 'POST' (Push-Body $firstPath) $health.instance_id -AllowError
    Check ($stale.StatusCode -eq 412 -and @((Dav-State).requests).Count -eq 0) 'A stale saved target reached WebDAV.'
    $null = Save-Target $firstPath
    $result = Api '/webdav/push' 'POST' (Push-Body $firstPath) $health.instance_id -Relay
    Check ($result.last_success -and $result.last_remote_path -ceq $firstPath -and @(Uploads).Count -eq 1) 'Bound upload did not write exactly once.'
    Export-Backup $firstPath 'confirmed.backup'
    Pass 'bound-instance-and-target'

    $null = Relay reset
    $null = Relay set @{ rules = @{ '/webdav/push' = @{ mode = 'drop'; method = 'POST'; times = 1; exact = $true } } }
    $lost = $false
    try { $null = Api '/webdav/push' 'POST' (Push-Body $firstPath) $health.instance_id -Relay }
    catch [System.Net.Http.HttpRequestException] { $lost = $true }
    Check $lost 'The relay did not drop the successful response.'
    $readBack = Api '/webdav/config' GET $null $health.instance_id -Relay
    Check ($readBack.status.last_success -and $readBack.status.last_remote_path -ceq $firstPath -and
        @(Pushes).Count -eq 1 -and @(Uploads).Count -eq 2) 'Expected one extra PUT and a read-only status.'
    Export-Backup $firstPath 'reply-lost.backup'
    Pass 'real-put-with-lost-reply-and-readback'
}

function Property([string]$field, $value) {
    $property = switch ($field) {
        id { [Windows.Automation.AutomationElement]::AutomationIdProperty }
        pid { [Windows.Automation.AutomationElement]::ProcessIdProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $value)
}
function Ui([string]$id, [switch]$Popup) {
    if (!$Popup) {
        return $window.FindFirst([Windows.Automation.TreeScope]::Descendants, (Property id $id))
    }
    $rootElement = [Windows.Automation.AutomationElement]::RootElement
    $criterion = [Windows.Automation.AndCondition]::new((Property pid $app.Id), (Property id $id))
    $rootElement.FindFirst([Windows.Automation.TreeScope]::Descendants, $criterion)
}
function Visible([string]$id) { $element = Ui $id; $element -and !$element.Current.IsOffscreen }
function Label([string]$id) {
    if ($element = Ui $id) {
        if ($element.Current.HelpText) { $element.Current.HelpText } else { $element.Current.Name }
    }
}
function Click([string]$id, [switch]$Popup) {
    $found = @{}
    Await { $found.element = Ui $id -Popup:$Popup; $found.element -and $found.element.Current.IsEnabled } "$id was unavailable."
    $found.element.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Field([string]$id) {
    (Ui $id).GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
}
function State { Label WebDavAutoBackupStatus }
function Wait-NoWrite([int]$puts, [int]$posts, [string]$stage) {
    Start-Sleep -Milliseconds 2700
    Check (@(Uploads).Count -eq $puts -and @(Pushes).Count -eq $posts) "$stage submitted an unexpected upload."
}
function Start-App {
    # Relay history survives an application / daemon restart. Wait for a new
    # inventory read and workspace initialization from this process.
    $previousReads = @((Relay stats).requests | Where-Object { $_.path -eq '/hosts' }).Count
    $script:app = Start-Fixture $appExe @() $relayAddress
    Await {
        $app.Refresh()
        if ($app.HasExited) { throw "WinUI exited with code $($app.ExitCode)." }
        if ($app.MainWindowHandle -eq [IntPtr]::Zero) { return $false }
        $script:window = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        (Ui PageMenu) -and (Ui WorkspaceWelcomeTitle).Current.Name -and
            @((Relay stats).requests | Where-Object { $_.path -eq '/hosts' }).Count -gt $previousReads
    } 'WinUI did not connect to the isolated daemon.' 35
}
function Open-WebDav {
    if (!(Visible SettingsOverlay)) {
        Click PageMenu
        Click MenuSettings -Popup
        Await { Visible SettingsOverlay } 'Settings did not open.'
    }
    $condition = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::NameProperty, 'WebDAV 备份')
    $categoryFilter = $condition
    $selection = @{}
    Await {
        $categories = Ui SettingsCategories
        if (!$categories) { return $false }
        $item = $categories.FindFirst([Windows.Automation.TreeScope]::Descendants, $categoryFilter)
        if (!$item -or !$item.Current.IsEnabled) { return $false }
        $selection.row = $item
        return $true
    } 'The WebDAV settings category was not ready.'
    $selection.row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Await { Visible WebDavAutoBackupStatus } 'The integrated package did not expose the local automatic backup panel.'
}
function New-LocalHost([string]$alias) {
    if (Visible SettingsOverlay) {
        Click SettingsClose
        Await { !(Visible SettingsOverlay) } 'Settings did not close.'
    }
    if (Visible WorkspaceAddHost) { Click WorkspaceAddHost }
    else {
        if ((Label HostsTab) -cne '主机侧栏已展开') { Click HostsTab }
        Await { (Label HostsTab) -ceq '主机侧栏已展开' } 'The local host sidebar did not open.'
        Click HostCreate
    }
    Await { Visible HostAliasInput } 'Local host editor did not open.'
    (Field HostAliasInput).SetValue($alias)
    (Field HostAddressInput).SetValue('127.0.0.2')
    (Field HostUserInput).SetValue('b17-fixture')
    Click PrimaryButton
    Await {
        !(Visible HostAliasInput) -and @((Api '/hosts') | Where-Object { $_.name -ceq $alias }).Count -eq 1
    } "The local host write for $alias was not confirmed."
}
function Consent([string]$path, [switch]$Cancel) {
    Click WebDavAutoBackupToggle
    Await { (Label ManagementDialogBody) -like "*$path*" -and (Visible PrimaryButton) } 'No target-specific auto backup confirmation.'
    $summary = Label ManagementDialogBody
    Check ($summary.Contains($davUrl) -and $summary.Contains('davuser') -and $summary.Contains('覆盖') -and
        !$summary.Contains($httpPassword) -and !$summary.Contains($syncPassword)) 'Confirmation omitted the target or exposed credentials.'
    if ($Cancel) { Click CloseButton } else { Click PrimaryButton }
    Await { !(Visible ManagementDialogBody) } 'The consent dialog did not close.'
    if (!$Cancel) {
        Await { (State) -like '*已启用*' -and (Test-Path -LiteralPath $preferencePath) } 'Consent did not persist.'
        $saved = Get-Content -LiteralPath $preferencePath -Raw
        foreach ($secretOrTarget in @($httpPassword, $syncPassword, $davUrl, 'davuser', $path)) {
            Check (!$saved.Contains($secretOrTarget)) 'Consent persisted more than the target fingerprint and state.'
        }
    }
}
function Await-Upload([int]$expected, [string]$path) {
    Await { @(Uploads).Count -ge $expected -and @(Pushes).Count -ge $expected } "Missing expected upload $expected."
    $writes = @(Uploads)
    Check ($writes.Count -eq $expected -and @(Pushes).Count -eq $expected -and
        $writes[-1][1] -ceq "/$path") "Wrong destination or duplicate upload for $path."
}
function Test-Ui {
    $null = Save-Target $firstPath -SetSecrets
    Start-App
    Open-WebDav
    Await { (State) -like '*已关闭*' -and (Ui WebDavAutoBackupToggle).Current.IsEnabled } 'First boot did not default to off.'
    New-LocalHost 'b17-before-consent'
    Wait-NoWrite 0 0 'default off'
    Open-WebDav
    Consent $firstPath -Cancel
    Check (!(Test-Path -LiteralPath $preferencePath)) 'Cancel persisted consent.'
    Consent $firstPath
    Wait-NoWrite 0 0 'consent alone'
    Pass 'default-off-consent-target-cancel-and-no-immediate-write'

    (Field WebDavRemotePath).SetValue($draftPath)
    New-LocalHost 'b17-merge-one'
    New-LocalHost 'b17-merge-two'
    Wait-NoWrite 0 0 'unsaved draft'
    Open-WebDav
    Check ((Field WebDavRemotePath).Current.Value -ceq $draftPath) 'Switching panels replaced the unsaved draft.'
    Click WebDavRefresh
    Await-Upload 1 $firstPath
    Wait-NoWrite 1 1 'coalesced changes'
    Export-Backup $firstPath 'automatic-encrypted.backup'
    Pass 'merge-two-confirmed-local-mutations-after-draft-discard'

    $null = Relay set @{ rules = @{ '/webdav/push' = @{ mode = 'delay'; method = 'POST'; seconds = 10; times = 1; exact = $true } } }
    New-LocalHost 'b17-automatic-busy'
    Await-Upload 2 $firstPath
    Open-WebDav
    Await { (State) -like '*正在上传自动*' } 'The automatic upload did not hold the WebDAV operation slot.'
    Check (!(Ui WebDavPush).Current.IsEnabled -and !(Ui WebDavRestoreLatest).Current.IsEnabled -and
        !(Ui WebDavAutoBackupToggle).Current.IsEnabled) 'Manual upload, restore or toggle was available during an automatic write.'
    Await { (State) -like '*已自动上传*' -and (Ui WebDavPush).Current.IsEnabled } 'Manual controls did not recover after the receipt.'
    Wait-NoWrite 2 2 'in-flight auto and manual exclusion'
    Pass 'manual-controls-locked-during-automatic-write'

    $oldHealth = $health.PSObject.Copy()
    $oldHealth.capabilities = @($oldHealth.capabilities | Where-Object { $_ -cne 'webdav.expected_target' })
    $null = Relay set @{ rules = @{ '/health' = @{ mode = 'respond'; method = 'GET'; exact = $true
        body = (ConvertTo-Json $oldHealth -Depth 14 -Compress) } } }
    New-LocalHost 'b17-old-daemon'
    Wait-NoWrite 2 2 'legacy daemon'
    $null = Relay clear
    Pass 'legacy-capability-blocks-auto-write'

    $null = Relay set @{ rules = @{ '/webdav/config' = @{ mode = 'respond'; method = 'GET'; exact = $true
        status = 503; body = '{"error":"fixture disconnected"}' } } }
    New-LocalHost 'b17-disconnected-config'
    Wait-NoWrite 2 2 'unreadable bound WebDAV config'
    $null = Relay clear
    Pass 'unreadable-bound-config-blocks-auto-write'

    $changedHealth = $health.PSObject.Copy()
    $changedHealth.instance_id = [Guid]::NewGuid().ToString()
    $null = Relay set @{ rules = @{ '/health' = @{ mode = 'respond'; method = 'GET'; exact = $true
        body = (ConvertTo-Json $changedHealth -Depth 14 -Compress) } } }
    New-LocalHost 'b17-stale-instance'
    Wait-NoWrite 2 2 'stale daemon instance before bound config read'
    $null = Relay clear
    Pass 'real-daemon-refuses-the-stale-instance-header'

    $null = Save-Target $secondPath
    New-LocalHost 'b17-replaced-target'
    Wait-NoWrite 2 2 'replacement target'
    Open-WebDav
    Click WebDavRefresh
    Await { (State) -like '*目标已变更*' -and (Field WebDavRemotePath).Current.Value -ceq $secondPath } 'Changed destination did not pause consent.'
    Consent $secondPath
    New-LocalHost 'b17-accepted-new-target'
    Await-Upload 3 $secondPath
    Open-WebDav
    Await { (State) -like '*已自动上传*' -and (Ui WebDavAutoBackupToggle).Current.IsEnabled } 'Target rebind did not restore automatic scheduling.'
    Click WebDavAutoBackupToggle
    Await { (State) -like '*已关闭*' } 'Explicit disable did not stop the scheduler.'
    New-LocalHost 'b17-after-disable'
    Wait-NoWrite 3 3 'explicit disable'
    Pass 'target-change-pauses-reconfirmation-binds-new-target-and-disable-stops'

    Open-WebDav
    Consent $secondPath
    $null = Relay set @{ rules = @{ '/webdav/push' = @{ mode = 'drop'; method = 'POST'; times = 1; exact = $true } } }
    New-LocalHost 'b17-lost-reply'
    Await-Upload 4 $secondPath
    Open-WebDav
    Await { (State) -like '*结果未知*' -and (Visible WebDavAutoBackupReview) } 'The automatic lost response did not offer read-only review.'
    Wait-NoWrite 4 4 'lost reply'
    Export-Backup $secondPath 'reply-lost-encrypted.backup'
    Pass 'real-put-with-lost-response-pauses-with-no-retry'

    $app.Kill()
    $null = $app.WaitForExit(10000)
    $stopper = Start-Fixture $cli @('daemon', 'stop') $daemonAddress
    Check ($stopper.WaitForExit(15000) -and $stopper.ExitCode -eq 0) 'Could not stop the original fixture daemon.'
    $starter = Start-Fixture $cli @('daemon', 'start') $daemonAddress
    Check ($starter.WaitForExit(20000) -and $starter.ExitCode -eq 0) 'Could not start a fresh fixture daemon.'
    Await { (Api '/health').instance_id -ne $health.instance_id } 'The fixture daemon did not get a new instance.'
    $script:token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
    Start-App
    Open-WebDav
    Await { (State) -like '*结果未知*' } 'Unknown result did not survive app restart.'
    New-LocalHost 'b17-while-paused'
    Wait-NoWrite 4 4 'unknown result after process restart'
    Open-WebDav
    Click WebDavAutoBackupReview
    Await { (State) -like '*只读回查完成*缺少可关联的回执*' } 'Read-only review did not distinguish status from a receipt.'
    Check (@(Uploads).Count -eq 4 -and @(Pushes).Count -eq 4) 'Readback wrote or replayed the backup.'
    Consent $secondPath
    New-LocalHost 'b17-after-human-review'
    Await-Upload 5 $secondPath
    Wait-NoWrite 5 5 'manual recovery'
    Pass 'persisted-unknown-after-app-and-daemon-restart-read-only-review-and-explicit-resume'
}

try {
    $davPort, $daemonPort, $relayPort, $controlPort = @(1..4 | ForEach-Object { Reserve-Port })
    foreach ($listener in $reservations) { $listener.Stop() }
    $davUrl = "http://127.0.0.1:$davPort"
    $daemonAddress = "127.0.0.1:$daemonPort"
    $relayAddress = "127.0.0.1:$relayPort"
    $null = Start-Fixture $python @('-u', (Join-Path $PSScriptRoot 'fixture-webdav.py'), '--port', "$davPort",
        '--user', 'davuser', '--password', $httpPassword)
    Await { $null -ne (Dav-State).objects } 'Loopback WebDAV did not start.'
    @{ schema_version = 1; hosts = @(@{ name = 'b17-auto-webdav-fixture-host'; host = '127.0.0.2'; port = 22; user = 'fixture' }) } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $originalHosts -Encoding utf8NoBOM
    $hostHash = (Get-FileHash -LiteralPath $originalHosts).Hash
    $daemonStarted = $true
    $starter = Start-Fixture $cli @('daemon', 'start') $daemonAddress
    Check ($starter.WaitForExit(20000) -and $starter.ExitCode -eq 0) 'Isolated daemon failed to start.'
    Await { (Api '/health').ok } 'Isolated daemon did not become healthy.'
    $health = Api '/health'
    Check ($health.instance_id -and 'webdav.expected_target' -in $health.capabilities -and
        'remote.workflow' -in $health.capabilities) 'The fixture daemon lacks target and instance binding.'
    Check (($health.config_dir -replace '^[\\]{2}\?[\\]', '') -eq $config) 'Daemon used an unexpected configuration directory.'
    $token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
    $null = Start-Fixture $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$relayPort",
        '--upstream', $daemonAddress, '--control', "$controlPort")
    Await { $null -ne (Relay stats).requests } 'The fault relay did not start.'
    if ($FixtureOnly) {
        Test-BoundProtocol
        Check ((Get-FileHash -LiteralPath $originalHosts).Hash -ceq $hostHash) 'The bound uploads changed the local fixture.'
    } else {
        Test-Ui
    }
    $trace = @((Relay stats).requests)
    Check (@($trace | Where-Object { $_.path -like '/webdav/*' -and $_.method -ne 'GET' -and $_.path -ne '/webdav/push' }).Count -eq 0) 'The app relay trace included an unexpected WebDAV mutation.'
}
catch {
    $failure = "$($_.Exception.Message) $($_.ScriptStackTrace)"
}
finally {
    $requests = @(); $actualDav = $null
    try { if ($controlPort) { $requests = @((Relay stats).requests | Where-Object { $_.path -like '/webdav/*' }) } } catch {}
    try { if ($davUrl) { $actualDav = Dav-State } } catch {}
    @{
        fixture_only = $FixtureOnly.IsPresent
        app_assembly_sha256 = (Get-FileHash -LiteralPath $appAssembly).Hash
        daemon_sha256 = (Get-FileHash -LiteralPath $daemon).Hash
        stages = $stages
        error = $failure
        daemon_requests = $requests
        dav = $actualDav
    } | ConvertTo-Json -Depth 13 | Set-Content -LiteralPath (Join-Path $outputDir 'b17-auto.json') -Encoding utf8NoBOM
    if ($daemonStarted) {
        try {
            $stop = Start-Fixture $cli @('daemon', 'stop') $daemonAddress
            $null = $stop.WaitForExit(10000)
        } catch {}
    }
    foreach ($child in $children) {
        try { if (!$child.HasExited) { $child.Kill($true); $null = $child.WaitForExit(5000) } } catch {}
        $child.Dispose()
    }
    foreach ($listener in $reservations) { $listener.Stop() }
    $resolvedTemp = [IO.Path]::GetFullPath($root)
    $tempBase = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
    if ($resolvedTemp.StartsWith($tempBase, [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path -Leaf $resolvedTemp) -like 'a2s-b17-auto-webdav-*') {
        Remove-Item -LiteralPath $resolvedTemp -Force -Recurse -ErrorAction SilentlyContinue
    }
}
if ($failure) { throw $failure }
Write-Host "B17 auto WebDAV evidence: $outputDir"
