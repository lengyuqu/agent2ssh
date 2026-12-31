#requires -Version 7.3
<# pwsh -STA -File review-b14-webdav.ps1 -Package <folder> -OutputDirectory <evidence>
   -FixtureOnly checks the real daemon and backup objects without opening WinUI.
   -V2Check drives the V2 preview, lost-reply readback and backup flow. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$FixtureOnly, [switch]$SyncCheck, [switch]$MemoryCheck, [switch]$V2Check)

$ErrorActionPreference = 'Stop'
if ($V2Check -and ($FixtureOnly -or $SyncCheck -or $MemoryCheck)) { throw 'Run -V2Check separately.' }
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
    Check (![Text.Encoding]::UTF8.GetString($bytes).Contains('b14-webdav-fixture-host')) 'The object included the plaintext marker.'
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
function Menu-QuickSync {
    Click TopMenuTools
    Click MenuWebDavQuickSync -Popup
}
function Palette-QuickSync {
    Click TopPaletteButton
    Await {
        $field = Ui PaletteInput
        $edit = $null
        if (!$field -or $field.Current.IsOffscreen -or !$field.Current.IsEnabled -or
            !$field.TryGetCurrentPattern([Windows.Automation.ValuePattern]::Pattern, [ref]$edit) -or
            $edit.Current.IsReadOnly) { return $false }
        $field.SetFocus()
        if ($edit.Current.Value -cne 'WebDAV 立即同步') { $edit.SetValue('WebDAV 立即同步') }
        return $edit.Current.Value -ceq 'WebDAV 立即同步'
    } 'The palette did not open for editing.'
    Await {
        $field = Ui PaletteInput
        $list = Ui PaletteResults
        if (!$field -or !$list -or $field.Current.IsOffscreen) { return $false }
        $selection = $list.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        if ($selection.Count -ne 1 -or $selection[0].Current.AutomationId -cne 'PaletteEntry-open-webdav-sync') { return $false }
        return $true
    } 'The requested palette entry was not selected.'
    Click PaletteEntry-open-webdav-sync
    Await { !(Visible PaletteInput) } 'The palette stayed open.'
}
function Wait-Confirmation([string]$path) {
    Await { (Label ManagementDialogBody) -like "*$path*" -and (Visible PrimaryButton) } "No upload confirmation for $path."
    $summary = Label ManagementDialogBody
    Check ($summary.Contains($davUrl) -and $summary.Contains('davuser') -and $summary.Contains('合并') -and
        !$summary.Contains($httpPassword) -and !$summary.Contains($syncPassword)) 'Incorrect or secret-bearing confirmation content.'
}
function Close-Confirmation([string]$id, [string]$notice) {
    Click $id
    Await { !(Visible ManagementDialogBody) -and (Sync-Notice) -like "*$notice*" } "No expected completion notice: $notice."
}
function Sync-Notice { @((Label WebDavNotice),(Label WorkspaceHostNotice),(Label PreviewStatus)) -join ' ' }
function Assert-NoDav([string]$name) {
    Check (@((Dav-State).requests).Count -eq 0 -and @(Pushes).Count -eq 0) "$name made a DAV request or attempted upload."
    Check (!(Visible ManagementDialogBody)) "$name showed an unexpected confirmation."
}
function Open-SyncSettings {
    $null = Save-Target $firstPath -SetSecrets
    Click SettingsTab
    Await { $null -ne (Get-ReviewSettingsWindow $window) } 'Settings window'
    $nav = Ui SettingsNav_configSync
    $nav.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Click SettingsWebDavTab
    Await { (Ui WebDavSyncNow).Current.IsEnabled } 'Sync action not ready'
}
function Save-SyncSettings([string]$name) {
    Start-Sleep -Milliseconds 460
    $panel = Get-ReviewSettingsWindow $window
    Check ($panel -and $panel.Current.ProcessId -eq $app.Id) 'Wrong fixture window'
    Check (Visible WebDavState) 'Sync result not visible after the operation'
    $rect = $panel.Current.BoundingRectangle
    $image = [Drawing.Bitmap]::new([int]$rect.Width,[int]$rect.Height,[Drawing.Imaging.PixelFormat]::Format24bppRgb)
    $g = [Drawing.Graphics]::FromImage($image)
    try {
        $dc=$g.GetHdc()
        try { $ok=[B14WebDav.Win32]::PrintWindow($panel.Current.NativeWindowHandle,$dc,2) }
        finally { $g.ReleaseHdc($dc) }
        Check $ok 'Settings capture failed'
        $image.Save((Join-Path $outputDir "$name.png"),[Drawing.Imaging.ImageFormat]::Png)
    } finally { $g.Dispose(); $image.Dispose() }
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
function Test-ContextSync {
    Open-SyncSettings
    Click WebDavSyncNow
    Wait-Confirmation $firstPath
    Click CloseButton
    Await { (Label WebDavNotice) -like '*已取消*' } 'cancel'
    Assert-NoDav 'cancel'
    Click WebDavSyncNow
    Wait-Confirmation $firstPath
    Click PrimaryButton
    Await { (Label WebDavLast) -like '*已上传*成功*' } 'first sync'
    Check (@(Uploads).Count -eq 1) 'first sync PUT count'
    Click WebDavSyncNow
    Wait-Confirmation $firstPath
    Click PrimaryButton
    Await { (Label WebDavLast) -like '*无需上传*' } 'unchanged sync'
    Check (@(Uploads).Count -eq 1) 'no duplicate PUT'
    Save-SyncSettings 'synced'
    Pass 'sync-cancel-confirm-no-op'
    $info = Api '/host-context/get' POST @{host='b14-webdav-fixture-host'}
    $null = Api '/host-context/memory/write' POST @{host='b14-webdav-fixture-host';binding=$info.binding;
        scope='connection';action='create';title='本机记忆';body='fixture';request_id=[guid]::NewGuid().ToString('N')}
    Click WebDavCompare
    Await { (Label WebDavDiff) -like '*记忆条目 1 条*' } 'missing downloaded difference'
    Check (@(Uploads).Count -eq 1) 'comparison modified the remote'
    Pass 'download-and-compare'
    foreach ($code in 'credential_store_locked','webdav_sync_conflict') {
        $null = Relay set @{rules=@{'/webdav/restore'=@{mode='respond';method='POST';times=1;exact=$true;status=409;
            body=(@{code=$code;error='test refusal'}|ConvertTo-Json -Compress)}}}
        Click WebDavUseDownload
        Await { (Label ManagementDialogBody) -like '*download-*' } 'missing frozen download ID'
        Click PrimaryButton
        $expect = if ($code -eq 'credential_store_locked') {'*凭据库已锁定*'} else {'*同步冲突*'}
        Await { (Label WebDavNotice) -like $expect } "wrong 409 handling: $code"
        Check ((Label WebDavNotice) -notlike '*结果未知*') 'definite refusal shown as unknown'
    }
    Save-SyncSettings 'conflict'
    Click WebDavKeepLocal
    Await { (Label ManagementDialogBody) -like '*不合并*' } 'missing overwrite confirmation'
    Click CloseButton
    Await { (Label WebDavNotice) -like '*已取消上传*' } 'cancel overwrite'
    Check (@(Uploads).Count -eq 1) 'conflict or cancellation wrote to DAV'
    Pass '409-conflict-versus-locked-and-cancel-overwrite'
    $null = Relay reset
    $null = Relay set @{rules=@{'/webdav/push'=@{mode='drop';method='POST';times=1;exact=$true}}}
    Click WebDavSyncNow
    Wait-Confirmation $firstPath
    Click PrimaryButton
    Await { (Label WebDavNotice) -like '*结果未知*缺少可关联的回执*' } 'missing read-only reconciliation'
    Check (@(Pushes).Count -eq 1 -and @(Uploads).Count -eq 2) 'uncertain sync replayed'
    Pass 'lost-reply-readback-without-retry'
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
    if ($V2Check) { Test-V2Ui; return }
    if ($SyncCheck) { Test-ContextSync; return }
    if ($MemoryCheck) { Test-ContextPages; return }

    Palette-QuickSync
    Await { (Visible WebDavNotice) -and (Label WebDavNotice) -like '*尚未配置*' } 'Unconfigured action did not open WebDAV settings.'
    Assert-NoDav 'unconfigured'
    Pass 'palette-unconfigured'

    $null = Save-Target $firstPath $false -SetSecrets
    Close-ReviewSettings $window
    Menu-QuickSync
    Await { (Visible WebDavNotice) -and (Label WebDavNotice) -like '*尚未启用*' } 'Disabled action did not guide to settings.'
    Assert-NoDav 'disabled'
    Pass 'menu-disabled'

    $oldHealth = $health.PSObject.Copy()
    $oldHealth.capabilities = @($oldHealth.capabilities | Where-Object { $_ -cne 'webdav.expected_target' })
    $null = Relay set @{ rules = @{ '/health' = @{ mode = 'respond'; method = 'GET'; exact = $true
        body = (ConvertTo-Json $oldHealth -Depth 14 -Compress) } } }
    Palette-QuickSync
    Await { (Label WebDavNotice) -like '*绑定*升级*' } 'Missing capability did not give upgrade guidance.'
    $null = Relay clear
    Assert-NoDav 'missing capability'
    Pass 'missing-capability'

    $null = Save-Target $firstPath
    Click WebDavRefresh
    Await { (Field WebDavRemotePath).Current.Value -ceq $firstPath -and (Ui WebDavPush).Current.IsEnabled } 'The saved target was not loaded.'
    (Field WebDavRemotePath).SetValue($draftPath)
    Palette-QuickSync
    Await { (Label WebDavNotice) -like '*未保存*' } 'The unsaved edit did not block quick sync.'
    Check ((Field WebDavRemotePath).Current.Value -ceq $draftPath -and (Api '/webdav/config').remote_path -ceq $firstPath) 'The draft or saved target changed.'
    Assert-NoDav 'draft'
    Pass 'draft-kept-across-palette'

    Click WebDavRefresh
    Await { (Field WebDavRemotePath).Current.Value -ceq $firstPath -and (Ui WebDavPush).Current.IsEnabled } 'Discarding the draft did not restore the saved target.'
    Close-ReviewSettings $window
    Menu-QuickSync
    Wait-Confirmation $firstPath
    Close-Confirmation CloseButton '已取消 WebDAV 同步'
    Assert-NoDav 'cancel'
    Pass 'menu-cancel'

    Palette-QuickSync
    Wait-Confirmation $firstPath
    $null = Save-Target $secondPath
    Close-Confirmation PrimaryButton '目标或配置状态已变更'
    Assert-NoDav 'stale target'
    Pass 'stale-target-refused-before-submit'

    Close-ReviewSettings $window
    $null = Relay reset
    $null = Relay set @{ rules = @{ '/webdav/push' = @{ mode = 'delay'; method = 'POST'; seconds = 1.5; times = 1; exact = $true } } }
    Menu-QuickSync
    Wait-Confirmation $secondPath
    $confirm = (Ui PrimaryButton).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern)
    $confirm.Invoke()
    Await { (Visible ManagementDialogStopWait) -and !(Ui PrimaryButton).Current.IsEnabled } 'Repeated confirmation was not locked while submitting.'
    try { $confirm.Invoke() }
    catch [Windows.Automation.ElementNotEnabledException], [Windows.Automation.ElementNotAvailableException] {}
    Await { !(Visible ManagementDialogBody) -and (Sync-Notice) -like '*已上传加密备份*' } 'Upload did not finish.'
    Check (@(Pushes).Count -eq 1 -and @(Uploads).Count -eq 1) 'The confirmed action did not submit exactly once.'
    Export-Backup $secondPath 'confirmed.backup'
    Pass 'confirmed-once-with-duplicate-invocation'

    $null = Relay reset
    $null = Relay set @{ rules = @{ '/webdav/push' = @{ mode = 'drop'; method = 'POST'; times = 1; exact = $true } } }
    Palette-QuickSync
    Wait-Confirmation $secondPath
    Close-Confirmation PrimaryButton '同步结果未知'
    Await { (Sync-Notice) -like '*只读核对*缺少可关联的回执*' } 'The lost reply lacked conservative readback.'
    $writes = @(Pushes)
    $events = @((Relay stats).requests)
    Check ($writes.Count -eq 1 -and $writes[0].mode -ceq 'drop' -and @(Uploads).Count -eq 1) 'The lost reply must not cause an unchanged PUT.'
    $laterReads = @($events | Where-Object { $_.method -ceq 'GET' -and $_.path -ceq '/webdav/config' -and $_.at -gt $writes[0].at })
    Check ($laterReads.Count -gt 0) 'The client did not perform a later read-only lookup.'
    Export-Backup $secondPath 'reply-lost.backup'
    Pass 'lost-reply-read-only-and-no-retry'
    $window.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
    Await { (Label ExitSummaryText) -like '*WebDAV 立即同步*' -and
        (Label ExitSummaryText) -like '*已发送但结果未知*' } 'Main exit did not include the unknown WebDAV upload.'
    Click CloseButton
    Await { !(Visible ExitSummaryText) } 'Exit confirmation did not close.'
    Check (@(Pushes).Count -eq 1 -and @(Uploads).Count -eq 1) 'Exit cancellation retried an upload.'
    Pass 'exit-keeps-unconfirmed-upload'
}

try {
    $davPort, $daemonPort, $relayPort, $controlPort = @(1..4 | ForEach-Object { Reserve-Port })
    foreach ($listener in $reservations) { $listener.Stop() }
    $davUrl = "http://127.0.0.1:$davPort"
    $daemonAddress = "127.0.0.1:$daemonPort"
    $relayAddress = "127.0.0.1:$relayPort"
    $davArgs = @('-u', (Join-Path $PSScriptRoot 'fixture-webdav.py'), '--port', "$davPort",
        '--user', 'davuser', '--password', $httpPassword)
    if ($V2Check) { $davArgs += '--v2' }
    $null = Start-Fixture $python $davArgs
    Await { $null -ne (Dav-State).objects } 'Loopback WebDAV did not start.'
    @{ schema_version = 1; hosts = @(@{ name = 'b14-webdav-fixture-host'; host = '127.0.0.2'; port = 22; user = 'fixture' }) } |
        ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $originalHosts -Encoding utf8NoBOM
    $daemonStarted = $true
    $starter = Start-Fixture $cli @('daemon', 'start') $daemonAddress
    Check ($starter.WaitForExit(20000) -and $starter.ExitCode -eq 0) 'Isolated daemon failed to start.'
    Await { (Api '/health').ok } 'Isolated daemon did not become healthy.'
    $health = Api '/health'
    Check ($health.instance_id -and 'webdav.expected_target' -in $health.capabilities) 'The fixture daemon lacks WebDAV binding support.'
    Check (($health.config_dir -replace '^[\\]{2}\?[\\]', '') -eq $config) 'Daemon used an unexpected configuration directory.'
    $token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
    $hostHash = (Get-FileHash -LiteralPath $originalHosts).Hash
    $null = Api '/secrets/unlock' POST @{intent='initialize';password=[guid]::NewGuid().ToString('N')}
    $null = Start-Fixture $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$relayPort",
        '--upstream', $daemonAddress, '--control', "$controlPort")
    Await { $null -ne (Relay stats).requests } 'The fault relay did not start.'
    if ($FixtureOnly) { Test-BoundProtocol } else { Test-Ui }

    $trace = @((Relay stats).requests)
    if (!$SyncCheck -and !$V2Check) {
        Check (@($trace | Where-Object { $_.path -like '/webdav/*' -and $_.method -ne 'GET' -and $_.path -ne '/webdav/push' }).Count -eq 0) 'The quick flow saved settings, downloaded or restored through the app relay.'
    }
    if (!$V2Check) { Check ((Get-FileHash -LiteralPath $originalHosts).Hash -ceq $hostHash) 'The fixture hosts changed.' }
}
catch {
    $failure = "$($_.Exception.Message) $($_.ScriptStackTrace)"
}
finally {
    $requests = @(); $actualDav = $null
    try { if ($controlPort) { $requests = @((Relay stats).requests | Where-Object { $_.path -like '/webdav/*' }) } } catch {}
    try { if ($davUrl) { $actualDav = Dav-State } } catch {}
    @{ fixture_only = $FixtureOnly.IsPresent; v2_check = $V2Check.IsPresent; stages = $stages; error = $failure; daemon_requests = $requests; dav = $actualDav } |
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
