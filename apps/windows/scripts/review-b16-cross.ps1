#requires -Version 7.3
# Run under review-b4-hosts -B16Cross with the original B14 collision fixture.
if (!$B16Cross -or !$connectionsHandle -or !$keysHandle) { throw 'Expected B16Cross linked fixture' }

function B16-Value([string]$id) {
    $control = Ui $id -popup
    if ($control) { $control.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value }
}
function B16-Selected([string]$id) {
    $control = Ui $id -popup
    if (!$control) { return '' }
    $picked = $control.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    if ($picked.Count -eq 1) { return $picked[0].Current.Name }
    return ''
}
function B16-Click([string]$suffix) {
    $id = "RegisteredManagement$suffix"
    $child = Tool-Window RegisteredManagementService
    Check ($null -ne $child) 'Management window closed unexpectedly'
    [void][HostReviewWindow]::SetForegroundWindow([IntPtr]$child.Current.NativeWindowHandle)
    Wait-Until { (Ui $id -popup).Current.IsEnabled } "Management action not enabled: $suffix" 20
    Invoke-Ui $id
}
function B16-CheckSelection {
    Check ((B16-Selected RegisteredManagementService) -like "$peerAlias*") 'Management forgot the original peer'
    Check ((Tool-Window RegisteredManagementService).Current.NativeWindowHandle -eq $managementHandle) 'Duplicate management window'
    Check-Effects $effects
    Assert-Target 0
}
Foreground
Choose-Navigation '登记服务管理' 'nav-registered-management'
Wait-Until { Visible RegisteredManagementService } 'No registered management service picker'
$managementHandle = (Tool-Window RegisteredManagementService).Current.NativeWindowHandle
B16-Pick RegisteredManagementService $peerAlias
B16-Pick RegisteredManagementHosts stage-worker
& "$PSScriptRoot/review-b17-links.ps1"
B16-Click Snapshots
Wait-Until {
    (Label RegisteredSettingsSource) -like "*$peerAlias*" -and (Label RegisteredSettingsStatus) -like '*配置快照*'
} 'Management did not locate peer snapshots' 25
$settingsHandle = (Tool-Window RegisteredSettingsService).Current.NativeWindowHandle
Set-Field RegisteredSettingsSnapshotLabel 'B16 draft'
B16-Click Recordings
Wait-Until { (Label RegisteredManagementStatus) -like '*草稿*' } 'Uncommitted snapshot label was not protected'
Check ((B16-Value RegisteredSettingsSnapshotLabel) -ceq 'B16 draft') 'The draft was replaced'
Set-Field RegisteredSettingsSnapshotLabel ''
B16-Click Recordings
Wait-Until {
    (Label RegisteredSettingsSource) -like "*$peerAlias*" -and (Label RegisteredSettingsStatus) -like '*录制*' -and
        (Tool-Window RegisteredSettingsService).Current.NativeWindowHandle -eq $settingsHandle
} 'Recording section changed the original peer or opened another window' 25
B16-CheckSelection
Close-Tool RegisteredSettingsService
Pass 'Management locates the exact peer snapshot and recording sections and preserves a pending label'

B16-Click Keys
Wait-Until {
    (Tool-Window RegisteredKeysService).Current.NativeWindowHandle -eq $keysHandle -and
        (Label RegisteredKeysSource) -like "*$peerAlias*" -and (Label RegisteredKeysStatus) -like '*受管密钥*'
} 'Management did not reuse the original peer keys' 25
B16-Click Activity
Wait-Until { (Label RegisteredActivityStatus) -like "*$peerAlias*" -and (Label RegisteredActivityEventStatus) -like '*事件流在线*' } 'Management did not subscribe to peer events' 25
B16-CheckSelection
& "$PSScriptRoot/review-b18-links.ps1"
Close-Tool RegisteredActivityService
Pass 'Bound activity reads and keys remain on the chosen service'

$query = 'B16-hidden-' + $runId
Set-Field RegisteredConnectionsSearch $query
Wait-Until { !(Is-PeerTarget) } 'Test host still selected'
B16-Click Connections
Wait-Until { (Is-PeerTarget) -and (B16-Value RegisteredConnectionsSearch) -ceq $query } 'Management failed to reveal the hidden peer' 25
$query += '-again'
Set-Field RegisteredConnectionsSearch $query
Wait-Until { !(Is-PeerTarget) } 'Test host still selected before palette'
$command = '>ssh_connection_status stage-worker'
Set-Field RegisteredManagementPaletteQuery $command
B16-Click Palette
Wait-Until {
    (B16-Value RegisteredPaletteQuery) -ceq $command -and (B16-Selected RegisteredPaletteService) -like "$peerAlias*" -and
        (Ui RegisteredPaletteOpen -popup).Current.IsEnabled
} 'Bound palette query was not restored' 25
Check (!(Is-PeerTarget)) 'The palette executed a prepared query automatically'
$paletteHandle = (Tool-Window RegisteredPaletteService).Current.NativeWindowHandle
Tool-Menu MenuRegisteredPalette
Check ((Tool-Window RegisteredPaletteService).Current.NativeWindowHandle -eq $paletteHandle -and
    (B16-Value RegisteredPaletteQuery) -ceq $command) 'Opening palette again lost its query'
Invoke-Ui RegisteredPaletteOpen
Wait-Until {
    (Is-PeerTarget) -and (B16-Value RegisteredConnectionsSearch) -ceq $query -and
        (Tool-Window RegisteredConnectionsService).Current.NativeWindowHandle -eq $connectionsHandle
} 'Palette did not locate the correct same-name host at its peer port' 25
B16-CheckSelection
Close-Tool RegisteredPaletteService
Pass 'Palette prepares then locates only the peer host, preserving the directory query and reusing the original windows'

B16-Click Files
Wait-Until {
    (B16-Selected RegisteredFilesService) -like "$peerAlias*" -and (B16-Selected RegisteredFilesHost) -like 'stage-worker*'
} 'Management failed to prefill the peer file target' 25
$filesHandle = (Tool-Window RegisteredFilesService).Current.NativeWindowHandle
Tool-Menu MenuRegisteredFiles
Check ((Tool-Window RegisteredFilesService).Current.NativeWindowHandle -eq $filesHandle) 'Duplicate file window'
Close-Tool RegisteredFilesService
B16-CheckSelection
Foreground
Choose-Navigation '登记服务 WebDAV 立即同步' 'open-registered-webdav'
Wait-Until { Visible RegisteredManagementWebDavPush } 'Quick sync did not open the managed WebDAV section'
B16-CheckSelection
Close-Tool RegisteredManagementService
$linked = Read-RegisteredEffects
Check (($before | ConvertTo-Json -Depth 8 -Compress) -ceq ($linked | ConvertTo-Json -Depth 8 -Compress)) 'Read-only navigation changed the service'
Write-Json 'b16-cross.json' @{ before=$before; after=$linked; alias=$peerAlias; peerPort=$left.Port; localPort=$right.Port
    protectedSnapshotDraft=$true; paletteQuery=$command; filesPrefilled=$true; originalSearch=$query }
Pass 'Registered file prefill and WebDAV navigation left all logins, PTYs, approvals, hosts and connection writes unchanged'
