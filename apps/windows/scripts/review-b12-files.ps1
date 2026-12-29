#requires -Version 7.3
# Run through review-b4-hosts.ps1 -Package <Release package> -B12Files on the interactive desktop.
if (!($B12Files -or $B18Trust) -or !$app -or !$window -or !$left -or !$right) {
    throw 'Run review-b4-hosts.ps1 -Package <directory> -B12Files'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"
. "$PSScriptRoot/review-window-helpers.ps1"

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class HostFilesMouse {
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
}
'@

function Open-HostFilesContext([string]$alias, [switch]$menuOnly) {
    Ensure-Sidebar
    Wait-Until { Host-Row $alias } "Host row $alias was unavailable"
    Foreground
    # Confirm layout has settled, and use the row's keyboard context menu
    # if the item cannot expose a clickable point on this desktop.
    $bounds = (Host-Row $alias).Current.BoundingRectangle
    $point = [Windows.Point]::new($bounds.Left + $bounds.Width / 2, $bounds.Top + $bounds.Height / 2)
    Check ([HostFilesMouse]::SetCursorPos([int]$point.X, [int]$point.Y)) "Could not point to host $alias"
    Start-Sleep -Milliseconds 150
    $hit = [Windows.Automation.AutomationElement]::FromPoint($point)
    while ($hit -and $hit.Current.ProcessId -eq $app.Id -and !$hit.Current.Name.StartsWith("$alias  ")) {
        $hit = [Windows.Automation.TreeWalker]::RawViewWalker.GetParent($hit)
    }
    if ($hit -and $hit.Current.ProcessId -eq $app.Id -and $hit.Current.Name.StartsWith("$alias  ")) {
        [HostFilesMouse]::mouse_event(0x0008, 0, 0, 0, [UIntPtr]::Zero)
        [HostFilesMouse]::mouse_event(0x0010, 0, 0, 0, [UIntPtr]::Zero)
    } else {
        Select-Host $alias
        # Selection can rebuild the list. Resolve the live row on each attempt.
        Wait-Until {
            $row = Host-Row $alias
            if (!$row -or !(Selected-Alias $alias)) { return $false }
            if (!$row.Current.HasKeyboardFocus) { $row.SetFocus() }
            $row.Current.HasKeyboardFocus -and (Selected-Alias $alias)
        } 'No host row focus'
        Keys '+{F10}'
    }
    Wait-Until { (Visible SidebarContextFiles) -and (Label SidebarContextFiles) -ceq '查看文件' } 'Host file context item not shown'
    if (!$menuOnly) { Invoke-Ui SidebarContextFiles }
}
if ($B18Trust) {
    & "$PSScriptRoot/review-b18-trust.ps1"
    return
}
function Open-HostFilesMenu([string]$alias) {
    Ensure-Sidebar
    Select-Host $alias
    Open-SelectedHostContext $alias
    Invoke-Ui SidebarContextFiles
}
function Read-FileField([string]$id) {
    $control = Ui $id -popup
    if ($control) { $control.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value }
}
function Wait-FilesPane([string]$pane, [string]$address, [string]$path) {
    Wait-Until {
        (Label "${pane}Address") -like $address -and (Ui "${pane}Entries" -popup).Current.IsEnabled -and
            (Label "${pane}Status") -match '^目录为空$|^共 \d+ 项$|^文本预览已读取 · same\.txt$' -and
            (!$path -or (Read-FileField "${pane}Path") -ceq $path)
    } "Wrong endpoint or unsettled directory in $pane (expected $address $path)" 25
}
function Go-FilesPane([string]$pane, [string]$address, [string]$path) {
    Set-Field "${pane}Path" $path
    Invoke-Ui "${pane}Go"
    Wait-FilesPane $pane $address $path
}
function Choose-FilesEndpoint([string]$pane, [string]$endpointName) {
    $combo = Ui "${pane}Endpoint" -popup
    $expand = $combo.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    $a = [Windows.Automation.AutomationElement]
    $match = [Windows.Automation.AndCondition]::new(
        [Windows.Automation.PropertyCondition]::new($a::ProcessIdProperty, $app.Id),
        [Windows.Automation.PropertyCondition]::new($a::NameProperty, $endpointName),
        [Windows.Automation.PropertyCondition]::new($a::ControlTypeProperty, [Windows.Automation.ControlType]::ListItem))
    $find = { $a::RootElement.FindAll([Windows.Automation.TreeScope]::Descendants, $match) |
        Where-Object { !$_.Current.IsOffscreen } | Select-Object -First 1 }
    Wait-Until { & $find } "Did not find endpoint option $endpointName"
    (& $find).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    if ($expand.Current.ExpandCollapseState -eq 'Expanded') { $expand.Collapse() }
}
function Select-FilesEntry([string]$pane, [string]$name) {
    $id = "${pane}Entry:$name"
    Wait-Until { (Visible $id) -and (Ui $id -popup).Current.IsEnabled } "Missing row $id"
    (Ui $id -popup).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
}
function Preview-FilesText([string]$pane, [string]$text) {
    Select-FilesEntry $pane 'same.txt'
    Invoke-Ui "${pane}Preview"
    Wait-Until { (Read-FileField "${pane}PreviewText") -ceq $text } "Wrong file contents in $pane"
    Invoke-Ui "${pane}ClosePreview"
    Wait-Until { !(Visible "${pane}PreviewText") } 'Text preview did not close'
}
function File-Audit {
    @(Api '/audit?limit=100' | Where-Object {
        $_.action -like 'sftp_*' -or $_.command -like 'sftp *'
    } | Select-Object id, host, action, command, outcome)
}
function Assert-FileAuditUnchanged($beforeAudit) {
    $afterAudit = File-Audit
    Check ((ConvertTo-Json -InputObject $afterAudit -Compress) -ceq
        (ConvertTo-Json -InputObject $beforeAudit -Compress)) 'Unexpected SFTP request reached the operation audit'
}
function Seed-HostFiles($fixture, [string]$marker, [string]$folderName) {
    $seed = 'import pathlib,sys; p=pathlib.Path(sys.argv[1]); p.mkdir(); (p/"nested").mkdir(); (p/"same.txt").write_text(sys.argv[2]); (p/"nested"/"same.txt").write_text(sys.argv[2])'
    & $docker exec -u $fixture.User $fixture.Container python3 -c $seed $folderName $marker
    Check ($LASTEXITCODE -eq 0) "Could not seed $($fixture.Container)"
}

$leftPane = 'IndependentFilesLeft'
$rightPane = 'IndependentFilesRight'
$aPort = "*:$($left.Port)*"
$bPort = "*:$($right.Port)*"
$folder = "/tmp/a2s-b12-files-$runId"
$nested = "$folder/nested"
$aText = "prod content $runId"
$bText = "stage content $runId"
$draft = "stage unsaved draft $runId"
$local = [IO.Directory]::CreateDirectory((Join-Path $temp 'b12-local')).FullName
$hostsFile = Join-Path $config 'hosts.json'
$baselineHosts = (Get-FileHash -LiteralPath $hostsFile).Hash
$baselineEffects = Read-Effects
$baselineLogins = @(Get-LoginCount $left; Get-LoginCount $right)
Seed-HostFiles $left $aText $folder
Seed-HostFiles $right $bText $folder

Open-HostFilesContext 'prod-api'
Wait-FilesPane $leftPane '本机*' ''
Wait-FilesPane $rightPane $aPort ''
Check ((Get-LoginCount $right) -eq $baselineLogins[1]) 'Opening prod-api contacted the second host'
Go-FilesPane $leftPane '本机*' $local
Go-FilesPane $rightPane $aPort $folder
Preview-FilesText $rightPane $aText
$beforeRepeat = File-Audit
Open-HostFilesMenu 'prod-api'
Wait-Until { (Label IndependentFilesStatus) -like '*已聚焦右栏*prod-api' -and
    (Ui IndependentFilesRightPath -popup).Current.HasKeyboardFocus } 'Reopening prod-api did not focus its existing pane'
Wait-FilesPane $leftPane '本机*' $local
Wait-FilesPane $rightPane $aPort $folder
Assert-FileAuditUnchanged $beforeRepeat
Pass 'Context opened prod-api with a local left pane. Host menu focused its original directory without a second SFTP read'

Choose-FilesEndpoint $leftPane 'prod-api'
Wait-FilesPane $leftPane $aPort ''
Go-FilesPane $leftPane $aPort $nested
Choose-Navigation '查看文件 stage-worker' 'host-files:stage-worker'
Wait-Until { (Label IndependentFilesStatus) -like '*已切换右栏*stage-worker' } 'Palette did not redirect the right pane'
Wait-FilesPane $leftPane $aPort $nested
Wait-FilesPane $rightPane $bPort ''
Go-FilesPane $rightPane $bPort $folder
Preview-FilesText $rightPane $bText
$beforeNavigation = File-Audit
Open-HostFilesContext 'prod-api'
Wait-Until { (Label IndependentFilesStatus) -like '*已聚焦左栏*prod-api' -and
    (Ui IndependentFilesLeftPath -popup).Current.HasKeyboardFocus } 'Existing prod-api in the left pane did not receive focus'
Choose-Navigation '双栏 拖放' 'nav-independent-files'
Wait-FilesPane $leftPane $aPort $nested
Wait-FilesPane $rightPane $bPort $folder
Assert-FileAuditUnchanged $beforeNavigation
Pass 'Palette switched only the right pane to stage-worker. Left focus and the generic entry preserved both exact directories'

Choose-FilesEndpoint $leftPane '本机'
Wait-FilesPane $leftPane '本机*' ''
Go-FilesPane $leftPane '本机*' $local
Select-FilesEntry $rightPane 'same.txt'
Invoke-Ui IndependentFilesRightEdit
Wait-Until { (Read-FileField IndependentEditorText) -ceq $bText } 'Remote editor opened the wrong same.txt'
Set-Field IndependentEditorText $draft
Wait-Until { (Read-FileField IndependentEditorText) -ceq $draft -and (Ui IndependentEditorSave -popup).Current.IsEnabled } 'Remote editor did not retain the draft'
$beforeDraft = File-Audit
Open-HostFilesMenu 'prod-api'
Wait-Until { (Label IndependentFilesStatus) -like '*未保存*草稿*' } 'A dirty editor did not block redirect'
Wait-FilesPane $leftPane '本机*' $local
Wait-FilesPane $rightPane $bPort $folder
Check ((Read-FileField IndependentEditorText) -ceq $draft) 'Redirect lost the unsaved draft'
Assert-FileAuditUnchanged $beforeDraft
Invoke-Ui IndependentEditorClose
$ae = [Windows.Automation.AutomationElement]
$discard = [Windows.Automation.AndCondition]::new(
    [Windows.Automation.PropertyCondition]::new($ae::ProcessIdProperty, $app.Id),
    [Windows.Automation.PropertyCondition]::new($ae::NameProperty, '放弃草稿并关闭'),
    [Windows.Automation.PropertyCondition]::new($ae::ControlTypeProperty, [Windows.Automation.ControlType]::Button))
$findDiscard = { $ae::RootElement.FindAll([Windows.Automation.TreeScope]::Descendants, $discard) |
    Where-Object { !$_.Current.IsOffscreen -and $_.Current.IsEnabled } | Select-Object -First 1 }
Wait-Until { & $findDiscard } 'Missing explicit editor discard choice'
(& $findDiscard).GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke()
Wait-Until { !(Tool-Window IndependentEditorText) } 'Editor did not close after discard'
Pass 'Dirty editor blocked redirection with intact original endpoint, directory, draft, and zero extra file operations'

Check ((Get-FileHash -LiteralPath $hostsFile).Hash -ceq $baselineHosts) 'File navigation changed hosts.json'
$original = Api '/hosts' | Where-Object name -CEQ 'prod-api'
Open-HostFilesContext 'prod-api' -menuOnly
$edited = $original | Select-Object *
$edited.port = $right.Port
$beforeStale = File-Audit
$null = Api '/hosts' PUT @{ intent = 'update'; original_name = 'prod-api'; expected = $original; host = $edited }
try {
    Invoke-Ui SidebarContextFiles
    Wait-Until { (Label IndependentFilesStatus) -like '*SSH 路由*已变化*' } 'An open context menu did not reject a changed host route'
    Wait-FilesPane $leftPane '本机*' $local
    Wait-FilesPane $rightPane $bPort $folder
    Assert-FileAuditUnchanged $beforeStale
} finally {
    $changed = Api '/hosts' | Where-Object name -CEQ 'prod-api'
    $null = Api '/hosts' PUT @{ intent = 'update'; original_name = 'prod-api'; expected = $changed; host = $original }
}
Pass 'An already open context menu refused a repointed alias without dispatching a file operation'

$aBytes = (& $docker exec -u $left.User $left.Container cat "$folder/same.txt") -join "`n"
Check ($LASTEXITCODE -eq 0 -and $aBytes -ceq $aText) 'Prod on-disk file content changed'
$bBytes = (& $docker exec -u $right.User $right.Container cat "$folder/same.txt") -join "`n"
Check ($LASTEXITCODE -eq 0 -and $bBytes -ceq $bText) 'Stage on-disk file content changed'
$sessions = @((Api '/sessions/usage').sessions)
$transfers = @((Api '/transfers').transfers)
$fileAudit = File-Audit
Check ($sessions.Count -eq 0 -and $transfers.Count -eq 0) 'File navigation started a PTY or transfer'
Check (@($fileAudit | Where-Object { $_.host -ceq 'prod-api' -and $_.command -like "*$folder*" }).Count -gt 0 -and
    @($fileAudit | Where-Object { $_.host -ceq 'stage-worker' -and $_.command -like "*$folder*" }).Count -gt 0) 'Both exact aliases must appear in the file audit'
Check (@($fileAudit | Where-Object { $_.action -match 'write|mkdir|rename|remove|delete|upload|download' }).Count -eq 0) 'File navigation wrote or transferred data'
Check-SftpNavigation $baselineEffects @('prod-api','stage-worker') @('.', $folder, $nested)
Write-Json 'b12-files.json' @{
    directory = $folder; files = @(
        @{ alias = 'prod-api'; port = $left.Port; text = $aBytes; logins = (Get-LoginCount $left) }
        @{ alias = 'stage-worker'; port = $right.Port; text = $bBytes; logins = (Get-LoginCount $right) })
    sessions = $sessions.Count; transfers = $transfers.Count; fileAudit = $fileAudit
    draftPreserved = $true; staleRouteBlocked = $true
}
Pass 'Both originals remained byte-exact with zero PTYs, transfers or audited file writes'
