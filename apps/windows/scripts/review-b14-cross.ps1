#requires -Version 7.3
# Run by review-b4-hosts.ps1 with a throwaway local broker, UI and two test SSH endpoints.
if (!($B14Cross -or $B15Cross -or $B16Cross -or $B16Catalog) -or !$app -or !$window -or !$left -or !$right) {
    throw 'Run review-b4-hosts.ps1 -Package <directory> -B14Cross'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"
. "$PSScriptRoot/review-window-helpers.ps1"

. "$PSScriptRoot/registered-selection.ps1"
function Peer-Daemon([string]$action) {
    $start = [Diagnostics.ProcessStartInfo]::new($cli)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.WorkingDirectory = Split-Path $cli -Parent
    $start.Environment['AGENT2SSH_CONFIG_DIR'] = $peerConfig
    $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $peerAddress
    $start.Environment['HOME'] = $temp
    $start.Environment['USERPROFILE'] = $temp
    $start.ArgumentList.Add('daemon')
    $start.ArgumentList.Add($action)
    $process = [Diagnostics.Process]::Start($start)
    try {
        if (!$process.WaitForExit(20000) -or $process.ExitCode -ne 0) { throw "Peer $action failed" }
    } finally { $process.Dispose() }
}
function Peer-Request([string]$route, [string]$method = 'GET', $body = $null) {
    $argsMap = @{ Uri = "http://$peerAddress$route"; NoProxy = $true; TimeoutSec = 10
        Headers = @{ Authorization = "Bearer $peerToken" }; Method = $method }
    if ($null -ne $body) {
        $argsMap.ContentType = 'application/json'
        $argsMap.Body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $body -Depth 10 -Compress))
    }
    foreach ($item in (Invoke-RestMethod @argsMap)) { $item }
}
function Read-RegisteredEffects {
    [ordered]@{
        brokerConfig = (Get-FileHash -LiteralPath (Join-Path $config 'hosts.json')).Hash
        peerConfig = (Get-FileHash -LiteralPath (Join-Path $peerConfig 'hosts.json')).Hash
        registry = (Get-FileHash -LiteralPath $registryFile).Hash
        localHeld = @((Api '/connections') | Where-Object { $_.connected -or $_.reconnecting } | ForEach-Object host)
        peerHeld = @((Peer-Request '/connections') | Where-Object { $_.connected -or $_.reconnecting } | ForEach-Object host)
        peerSessions = @((Peer-Request '/sessions/usage').sessions).Count
        peerDecisions = @(Peer-Request '/approvals' | ForEach-Object id)
        peerGate = (Peer-Request '/gate').mode
        peerWrites = @(Peer-Request '/audit?limit=100' | Where-Object { $_.action -in 'connect','disconnect','reconnect','terminal_open','exec' } | ForEach-Object id)
        sshLogins = @(Get-LoginCount $left; Get-LoginCount $right)
    }
}
function Choose-Item([string]$id, [string]$text, [switch]$drop) {
    Wait-Until { (Ui $id -popup).Current.IsEnabled } "Missing enabled $id"
    $list = Ui $id -popup
    if ($drop) {
        $expand = $list.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
        $expand.Expand()
    }
    $selectable = [Windows.Automation.PropertyCondition]::new(
        [Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty, $true)
    $choice = @{}
    Wait-Until {
        foreach ($row in $list.FindAll([Windows.Automation.TreeScope]::Descendants, $selectable)) {
            if ($row.Current.Name -ceq $text -or $row.Current.Name.StartsWith("$text · ")) {
                $choice.row = $row
                return $true
            }
        }
        return $false
    } "No $text in $id"
    $choice.row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    if ($drop -and $expand.Current.ExpandCollapseState -eq 'Expanded') { $expand.Collapse() }
}
function B16-Pick([string]$id, [string]$text) {
    # WinUI may disable a ComboBox as soon as the selection starts an asynchronous load.
    # Its peer can report a stale Select call even though the requested row was selected.
    try { Choose-Item $id $text -drop }
    catch {
        $errorRecord = $_
        $picker = Ui $id -popup
        if (!$picker) { throw $errorRecord }
        $selection = $picker.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        if ($selection.Count -ne 1 -or $selection[0].Current.Name -cne $text) { throw $errorRecord }
    }
}
function Is-PeerTarget {
    $list = Ui RegisteredConnectionsHostList -popup
    if (!$list) { return $false }
    $selection = $list.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    if ($selection.Count -ne 1) { return $false }
    $text = $selection[0].Current.Name + ' ' + (Label RegisteredConnectionsDetail)
    return $text.Contains('stage-worker') -and $text.Contains(":$($left.Port)") -and !$text.Contains(":$($right.Port)")
}
function Tool-Menu([string]$id) {
    Foreground
    Invoke-Ui TopMenuTools
    if ($id -like 'MenuRegistered*') { Expand-ReviewRegisteredMenu $window }
    Invoke-Ui $id
    Wait-Until { !(Visible $id) } "Menu $id did not close"
}

$peerAlias = 'b14-peer'
$keyName = 'b14-link'
$peerAddress = "127.0.0.1:$(Get-Port)"
$peerConfig = [IO.Directory]::CreateDirectory((Join-Path $temp 'peer-config')).FullName
$registryFile = Join-Path $config 'remotes.toml'
$peerStarted = $false
try {
    Peer-Daemon start
    $peerStarted = $true
    Wait-Until { (Invoke-RestMethod "http://$peerAddress/health" -NoProxy -TimeoutSec 3).ok } 'Peer not ready'
    $peerToken = (Get-Content -LiteralPath "$peerConfig/daemon.token" -Raw).Trim()
    $key = Peer-Request '/keys/generate' POST @{name=$keyName}
    $profile = Make-Host 'stage-worker' 'default' $left 'Stage' 'worker' 'Alice' @()
    $profile.key_path = $key.private_path
    $null = Peer-Request '/hosts' PUT @{ intent='create'; host=$profile }
    @"
[[remotes]]
alias = "$peerAlias"
url = "http://$peerAddress"
token = "$peerToken"
"@ | Set-Content -LiteralPath $registryFile -Encoding utf8NoBOM
    $localHost = Api '/hosts' | Where-Object name -ceq 'stage-worker'
    Check ($localHost.port -eq $right.Port -and $right.Port -ne $left.Port) 'Aliases did not differ by actual endpoint'
    $before = Read-RegisteredEffects
    $effects = Read-Effects
    Assert-Target 0
    if ($B16Catalog) {
        & "$PSScriptRoot/review-b16-catalog.ps1"
        return
    }
    Select-Host stage-worker
    Choose-Navigation '登记服务密钥' 'nav-registered-keys'
    Wait-Until { Visible RegisteredKeysService } 'No registered key window'
    $keysHandle = (Tool-Window RegisteredKeysService).Current.NativeWindowHandle
    Choose-Item RegisteredKeysService $peerAlias -drop
    Choose-Item RegisteredKeysList $keyName
    Wait-Until { Visible RegisteredKeysReferenceToggle } 'No key reference for the peer host'
    if (!(Visible RegisteredKeysReferenceHost-stage-worker)) { Invoke-Ui RegisteredKeysReferenceToggle }
    Invoke-Ui RegisteredKeysReferenceHost-stage-worker
    Wait-Until { Is-PeerTarget } 'Key navigation did not locate the exact peer host' 22
    $connectionsHandle = (Tool-Window RegisteredConnectionsService).Current.NativeWindowHandle
    Check ($connectionsHandle -and $keysHandle -and $connectionsHandle -ne $keysHandle) 'Tool windows not opened separately'
    Pass 'Key reference opened the remote alias at the peer port with the matching local alias still present'
    Tool-Menu MenuRegisteredConnections
    Wait-Until { (Tool-Window RegisteredConnectionsService).Current.NativeWindowHandle -eq $connectionsHandle -and (Is-PeerTarget) } 'Connection menu lost the peer or opened a duplicate window'
    Tool-Menu MenuRegisteredKeys
    Wait-Until { (Tool-Window RegisteredKeysService).Current.NativeWindowHandle -eq $keysHandle -and (Visible RegisteredKeysReferenceHost-stage-worker) } 'Keys menu lost the existing selection'
    Invoke-Ui RegisteredKeysReferenceHost-stage-worker
    Wait-Until { (Is-PeerTarget) -and (Tool-Window RegisteredConnectionsService).Current.NativeWindowHandle -eq $connectionsHandle } 'Repeated navigation did not reuse the peer connection window'
    Foreground
    Choose-Navigation '登记服务连接' 'nav-registered-connections'
    Wait-Until { (Is-PeerTarget) -and (Tool-Window RegisteredConnectionsService).Current.NativeWindowHandle -eq $connectionsHandle } 'Palette navigation reset the selected peer'
    Pass 'Menu, command palette and repeated reference navigation reused the two registered windows'
    if ($B16Cross) {
        & "$PSScriptRoot/review-b16-cross.ps1"
    }
    if ($B15Cross) {
        & "$PSScriptRoot/review-b15-cross.ps1"
    }
    Check (Selected-Alias stage-worker) 'The local sidebar selection changed'
    Invoke-Ui RegisteredConnectionsConnect
    Wait-Until {
        $text = Label RegisteredConnectionsConfirmTarget
        $text.Contains($peerAlias) -and $text.Contains('stage-worker') -and $text.Contains(":$($left.Port)")
    } 'Confirmation did not identify the service, alias and peer address'
    $window.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
    Wait-Until {
        (Ui PreviewStatus).Current.HelpText -like '*登记服务连接窗口*' -and
            (Visible RegisteredConnectionsConfirmTarget)
    } 'Main exit lost the active connection confirmation'
    $peerWindow = Tool-Window RegisteredConnectionsConfirmTarget
    $cancel = $peerWindow.FindFirst([Windows.Automation.TreeScope]::Descendants,
        [Windows.Automation.AndCondition]::new(
            [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty, '取消'),
            [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,
                [Windows.Automation.ControlType]::Button)))
    Check ($null -ne $cancel) 'No cancel action in the peer window'
    $cancel.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Until {
        !(Visible RegisteredConnectionsConfirmTarget) -and (Is-PeerTarget) -and
            (Ui RegisteredConnectionsConnect -popup).Current.IsEnabled
    } 'Cancelling lost the selected peer or did not release the operation'
    Pass 'Main exit protected the pending peer action and cancellation kept the original selection'
    $webBefore = Api '/webdav/config'
    Check (!$webBefore.configured) 'Unexpected local WebDAV configuration'
    Tool-Menu MenuWebDavQuickSync
    Wait-Until { (Visible WebDavUrl) -and (Visible WebDavNotice) -and (Label WebDavNotice) -like '*尚未配置*' } 'Local shortcut did not direct the user to the unconfigured WebDAV page'
    Check (!(Ui WebDavPush).Current.IsEnabled -and !(Visible ManagementDialogBody)) 'Unconfigured quick sync offered to submit'
    Invoke-Ui SettingsClose
    Wait-Until { !(Visible WebDavUrl) -and !(Visible SettingsClose) -and (Is-PeerTarget) } 'Closing local settings changed the peer selection'
    $webAfter = Api '/webdav/config'
    Check (($webBefore|ConvertTo-Json -Compress -Depth 9) -ceq ($webAfter|ConvertTo-Json -Compress -Depth 9)) 'Local WebDAV navigation wrote settings'
    Pass 'Local WebDAV shortcut preserved the open registered selection and did not submit or save'
    Check-Effects $effects
    Assert-Target 0
    $after = Read-RegisteredEffects
    Check (($before|ConvertTo-Json -Depth 8 -Compress) -ceq ($after|ConvertTo-Json -Depth 8 -Compress)) 'Navigation changed a service or connection'
    Check (!$after.peerSessions -and !$after.localHeld.Count -and !$after.peerHeld.Count -and !$after.peerWrites.Count) 'The test peer unexpectedly had work'
    Write-Json 'b14-cross.json' @{ localPort=$right.Port; peerPort=$left.Port; selected='stage-worker'
        service=$peerAlias; sameWindows=$true; localWebDavUnchanged=$true; exitBlocked=$true; cancelled=$true; before=$before; after=$after }
    Pass 'Both daemon configurations and the registry were unchanged, with no SSH logins, PTYs, commands or connection writes'
    Close-Tool RegisteredKeysService
    Close-Tool RegisteredConnectionsService
} finally {
    if ($peerStarted) { Peer-Daemon stop }
}
