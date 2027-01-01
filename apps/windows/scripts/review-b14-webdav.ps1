#requires -Version 7.3
<# pwsh -STA -File review-b14-webdav.ps1 -Package <folder> -OutputDirectory <evidence>
   Use -MemoryCheck to review paging separately.
   -V2Check drives the V2 preview, lost-reply readback and backup flow. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$MemoryCheck, [switch]$V2Check)

$ErrorActionPreference = 'Stop'
$FixtureOnly = $false
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appExe = Join-Path $packageRoot 'Agent2SSHNative.exe'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
if (!(Test-Path -LiteralPath $appExe -PathType Leaf) -or !(Test-Path -LiteralPath $cli -PathType Leaf)) {
    throw 'The package must contain Agent2SSHNative.exe and tools/agent2ssh.exe.'
}
if (!$FixtureOnly) {
    . "$PSScriptRoot/review-settings-navigation.ps1"
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Run the WinUI probe with pwsh -STA.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms, System.Drawing.Common
    Add-Type -Name Win32 -Namespace B14WebDav -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
[DllImport("user32.dll")] public static extern bool PrintWindow(IntPtr window, IntPtr dc, uint flags);
'@
}
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$root = [IO.Directory]::CreateTempSubdirectory('a2s-b14-webdav-').FullName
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
$firstPath = 'b14/backup-a.json'
$secondPath = 'b14/backup-b.json'
$draftPath = 'b14/unsaved-draft.json'
$httpPassword = 'b14-test-webdav-password'
$syncPassword = 'b14-test-sync-password'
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
    if ($window) { Write-Host "Last fixture notice: $(Sync-Notice)" }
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
        $start.Environment['AGENT2SSH_AUTO_UNLOCK'] = '0'
        $start.Environment['AGENT2SSH_SECRETS_BACKEND'] = 'encrypted'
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
function Dav-State { Invoke-RestMethod "$davUrl/__ctl/state" -NoProxy -TimeoutSec 5 }
function Relay([string]$operation, [hashtable]$body = @{}) {
    $json = ConvertTo-Json (@{ op = $operation } + $body) -Depth 12 -Compress
    Invoke-RestMethod "http://127.0.0.1:$controlPort/$operation" -Method POST -NoProxy -TimeoutSec 5 -ContentType 'application/json' -Body $json
}
function Uploads { @((Dav-State).requests | Where-Object { $_[0] -ceq 'PUT' }) }
function Property([string]$field, $value) {
    $property = switch ($field) {
        id { [Windows.Automation.AutomationElement]::AutomationIdProperty }
        pid { [Windows.Automation.AutomationElement]::ProcessIdProperty }
    }
    [Windows.Automation.PropertyCondition]::new($property, $value)
}
function Ui([string]$id, [switch]$Popup) {
    if (!$Popup) {
        $settings = Get-ReviewSettingsWindow $window
        if ($settings) {
            $element = $settings.FindFirst([Windows.Automation.TreeScope]::Descendants, (Property id $id))
            if ($element) { return $element }
        }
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
function Open-SyncSettings {
    Click SettingsTab
    Await { $null -ne (Get-ReviewSettingsWindow $window) } 'Settings window'
    $nav = Ui SettingsNav_configSync
    $nav.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Click SettingsWebDavTab
    Await { (Ui WebDavV2Open).Current.IsEnabled } "WebDAV settings unavailable."
}
function Test-ContextPages {
    $alias = 'b14-webdav-fixture-host'
    $info = Api '/host-context/get' POST @{host=$alias}
    $fields = @{host=$alias;scope='connection';binding=$info.binding;action='create'}
    foreach ($i in 1..11) {
        $entry = Api '/host-context/memory/write' POST ($fields + @{title="UI $i";body="item $i";request_id="create-$i"})
    }
    $fields.action = 'replace'
    foreach ($i in 1..10) {
        $entry = Api '/host-context/memory/write' POST ($fields + @{title='UI 11';body="revision $i";request_id="edit-$i";
            entry_id=$entry.entry_id;expected_revision=$entry.revision})
    }
    Open-SyncSettings
    Click WebDavAutoBackupToggle
    Await { (Label ManagementDialogBody) -like '*合并*' } 'Missing automatic merge confirmation'
    Click PrimaryButton
    Await { (Label WebDavAutoBackupStatus) -like '*已上传*' } 'Initial upload missing'
    Close-ReviewSettings $window
    $row = (Ui HostList).FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition) |
        Where-Object {$_.Current.Name -like "$alias*"} | Select-Object -First 1
    $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Click SelectedHostMemory
    function Expire-Once($route,$button) {
        Await { (Ui $button).Current.IsEnabled } "No continuation: $route"
        $null = Relay reset
        $null = Relay set @{rules=@{$route=@{mode='respond';method='POST';times=1;exact=$true;status=400;
            body='{"error":{"code":"invalid_request"}}'}}}
        Click $button
        Await { (Label HostContextStatus) -like '*第一页*' } "No cursor recovery: $route"
        $reads = @((Relay stats).requests | Where-Object {$_.path -ceq $route})
        Check ($reads.Count -eq 2 -and $reads[0].mode -eq 'respond') "Expected one restart for $route"
        Pass "cursor restart $route"
    }
    Expire-Once '/host-context/memory/search' HostMemoryMore
    $choice=(Ui HostMemoryResults).FindAll([Windows.Automation.TreeScope]::Children,[Windows.Automation.Condition]::TrueCondition) |
        Where-Object {$_.Current.Name -like '*UI 11*'} | Select-Object -First 1
    $choice.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Click HostMemoryOpen
    Click HostMemoryHistory
    Expire-Once '/host-context/memory/history' HostMemoryEarlier
    (Field HostMemoryBody).SetValue('saved revision')
    Click HostMemorySave
    Await { (Label HostContextStatus) -like '*已保存*' } 'Memory save failed'
    (Field HostMemoryBody).SetValue('unpublished draft')
    Await { (Label HostContextStatus) -like '*草稿已保留*' } 'Open editor not refreshed after auto sync'
    Check ((Field HostMemoryBody).Current.Value -ceq 'unpublished draft') 'Sync overwrote draft'
    Check (@(Uploads).Count -eq 2) 'Unexpected upload count'
    Click CloseButton
    Click HostContextDiscardAndClose
    Pass 'automatic sync refreshed open memory and preserved draft'
}
function Test-V2Ui {
    $v2Head = 'dataset-v2/b14/head.a2ssh-v2'
    Check ('webdav.dataset.v2' -in $health.capabilities) 'The package does not advertise WebDAV V2.'
    $null = Api '/webdav/v2/config' PUT @{ enabled=$true; url=$davUrl; username='davuser'; remote_path=$v2Head;
        password=$httpPassword; sync_password=$syncPassword } $health.instance_id
    Open-SyncSettings
    function Text-V2([string]$id) { if ($element = Ui $id -Popup) { $element.Current.Name } }
    function V2-Writes { @((Dav-State).requests | Where-Object { $_[0] -ceq 'PUT' -and $_[1] -ceq "/$v2Head" }) }
    Click WebDavV2Open
    Await { (Text-V2 WebDavV2Target) -like "*$v2Head*" } 'The V2 dialog did not show the saved target.'
    $targetText = Text-V2 WebDavV2Target
    Check (!$targetText.Contains($httpPassword) -and !$targetText.Contains($syncPassword)) 'V2 target displayed a password.'
    Click WebDavV2Plan -Popup
    Await { (Text-V2 WebDavV2Preview) -like '*发布*拟删除*' } 'The V2 diff preview was missing.'
    Check (@(V2-Writes).Count -eq 0) 'A preview wrote a WebDAV head.'
    Click CloseButton -Popup
    Await { !(Ui WebDavV2Dialog -Popup) } 'The preview did not close.'
    Check (@(V2-Writes).Count -eq 0) 'Cancel submitted a V2 operation.'
    Pass 'v2-preview-and-cancel'

    Click WebDavV2Open
    Click WebDavV2Plan -Popup
    $null = Relay set @{ rules = @{ '/webdav/v2/apply' = @{ mode='drop'; method='POST'; times=1; exact=$true } } }
    Click WebDavV2Apply -Popup
    Await { (Text-V2 WebDavV2Pending) -like '*操作*回查*' } 'Missing operation ID after dropping the V2 apply reply.'
    Await { @(V2-Writes).Count -eq 1 } 'V2 join did not publish a single head.'
    $section = Ui WebDavV2Operations -Popup
    $section.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    Click WebDavV2Lookup -Popup
    Await { (Text-V2 WebDavV2Status) -like '*已完成*已验证同步头*' } 'The V2 operation receipt did not resolve.'
    Check (@((Relay stats).requests | Where-Object { $_.method -ceq 'POST' -and $_.path -ceq '/webdav/v2/apply' }).Count -eq 1 -and
        @(V2-Writes).Count -eq 1) 'Readback resubmitted V2 apply.'
    Pass 'v2-lost-apply-reply-resolved-by-id'

    $selector = Ui WebDavV2Action -Popup
    $selector.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    $option = Ui WebDavV2Option-create_backup -Popup
    $option.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Click WebDavV2Plan -Popup
    Click WebDavV2Apply -Popup
    Await { (Text-V2 WebDavV2Status) -like '*已验证备份*备份 ID*' } 'The V2 backup was not confirmed.'
    $backup = @( (Api '/webdav/v2/backups' GET $null $health.instance_id).backups ) | Select-Object -First 1
    Check ($backup.backup_id) 'No backup was returned by the history API.'
    $history = Ui WebDavV2History -Popup
    $history.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    Click WebDavV2LoadBackups -Popup
    Await { (Text-V2 WebDavV2Status) -like '*已读取*1*备份*' } 'Backup history did not show the new item.'
    $source = Ui WebDavV2SourceId -Popup
    $source.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($backup.backup_id)
    Click WebDavV2Download -Popup
    Await { (Text-V2 WebDavV2DownloadState) -like '*已验证下载*' } 'The selected V2 backup was not verified.'
    Click WebDavV2Plan -Popup
    Await { (Text-V2 WebDavV2Preview) -like '*下载 ID*' } 'Restore did not use the specified download.'
    Click WebDavV2Apply -Popup
    Await { (Text-V2 WebDavV2Status) -like '*已完成*云端：无需写入*' } 'Scoped V2 restore was not confirmed.'
    Check (@(V2-Writes).Count -eq 1) 'Backup or restore replaced the V2 head.'
    Pass 'v2-backup-history-and-specific-download-restore'
    Click CloseButton -Popup
}
function Test-Ui {
    $app = Start-Fixture $appExe @() $relayAddress
    $loaded = @{}
    Await {
        $app.Refresh()
        if ($app.HasExited) { throw "WinUI exited with code $($app.ExitCode)." }
        if ($app.MainWindowHandle -eq [IntPtr]::Zero) { return $false }
        $loaded.window = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
        @((Relay stats).requests | Where-Object { $_.method -ceq 'GET' -and $_.path -ceq '/hosts' }).Count -gt 0
    } 'The WinUI window did not connect to the isolated daemon.' 30
    $window = $loaded.window
    [void][B14WebDav.Win32]::SetForegroundWindow($app.MainWindowHandle)
    $null = Relay reset
    if ($MemoryCheck) { Test-ContextPages } else { Test-V2Ui }
}

try {
    $davPort, $daemonPort, $relayPort, $controlPort = @(1..4 | ForEach-Object { Reserve-Port })
    foreach ($listener in $reservations) { $listener.Stop() }
    $davUrl = "http://127.0.0.1:$davPort"
    $daemonAddress = "127.0.0.1:$daemonPort"
    $relayAddress = "127.0.0.1:$relayPort"
    $davArgs = @('-u', (Join-Path $PSScriptRoot 'fixture-webdav.py'), '--port', "$davPort",
        '--user', 'davuser', '--password', $httpPassword)
    $davArgs += '--v2'
    $null = Start-Fixture $python $davArgs
    Await { $null -ne (Dav-State).objects } 'Loopback WebDAV did not start.'
    @{ schema_version = 1; hosts = @(@{ name = 'b14-webdav-fixture-host'; host = '127.0.0.2'; port = 22; user = 'fixture' }) } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $originalHosts -Encoding utf8NoBOM
    $daemonStarted = $true
    $starter = Start-Fixture $cli @('daemon', 'start') $daemonAddress
    Check ($starter.WaitForExit(20000) -and $starter.ExitCode -eq 0) 'Isolated daemon failed to start.'
    Await { (Api '/health').ok } 'Isolated daemon did not become healthy.'
    $health = Api '/health'
    Check ($health.instance_id -and 'webdav.dataset.v2' -in $health.capabilities) 'The fixture daemon lacks WebDAV binding support.'
    Check (($health.config_dir -replace '^[\\]{2}\?[\\]', '') -eq $config) 'Daemon used an unexpected configuration directory.'
    $token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
    $hostHash = (Get-FileHash -LiteralPath $originalHosts).Hash
    $null = Api '/secrets/unlock' POST @{intent='initialize';password=[guid]::NewGuid().ToString('N')}
    $null = Start-Fixture $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$relayPort",
        '--upstream', $daemonAddress, '--control', "$controlPort")
    Await { $null -ne (Relay stats).requests } 'The fault relay did not start.'
    Test-Ui

}
catch {
    $failure = "$($_.Exception.Message) $($_.ScriptStackTrace)"
}
finally {
    $requests = @(); $actualDav = $null
    try { if ($controlPort) { $requests = @((Relay stats).requests | Where-Object { $_.path -like '/webdav/*' }) } } catch {}
    try { if ($davUrl) { $actualDav = Dav-State } } catch {}
    @{ fixture_only = $false; v2_check = $V2Check.IsPresent; stages = $stages; error = $failure; daemon_requests = $requests; dav = $actualDav } |
        ConvertTo-Json -Depth 13 | Set-Content -LiteralPath (Join-Path $outputDir 'b14-webdav.json') -Encoding utf8NoBOM
    if ($daemonStarted) {
        try {
            $stop = Start-Fixture $cli @('daemon', 'stop') $daemonAddress
            $null = $stop.WaitForExit(10000)
        } catch {}
    }
    foreach ($child in $children) {
        try { if (!$child.HasExited) { $child.Kill($true); $null = $child.WaitForExit(3000) } } catch {}
        $child.Dispose()
    }
    foreach ($listener in $reservations) { $listener.Stop() }
    $verifiedRoot = [IO.Path]::GetFullPath($root)
    if ([IO.Path]::GetDirectoryName($verifiedRoot) -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetTempPath()) -and
        [IO.Path]::GetFileName($verifiedRoot).StartsWith('a2s-b14-webdav-')) {
        Remove-Item -LiteralPath $verifiedRoot -Recurse -Force -ErrorAction SilentlyContinue
    }
}
if ($failure) { throw $failure }
Write-Host "WebDAV evidence: $outputDir"
