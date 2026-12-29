#requires -Version 7.3
# Runs with the isolated config, daemon and two disposable SSH targets of review-b4-hosts.
if (!$B12Cross -or !$app -or !$window -or !$left -or !$right) {
    throw 'Run review-b4-hosts.ps1 -Package <directory> -B12Cross'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"
. "$PSScriptRoot/review-window-helpers.ps1"

function Choose-HostAction([string]$alias, [string]$id) {
    Open-SelectedHostContext $alias
    Invoke-Ui $id
    Wait-Until { !(Visible $id) } 'Host actions menu did not close.'
}
function Active-TunnelHost([string]$name) {
    $combo = Ui TunnelHostFilter
    if (!$combo) { return $false }
    $chosen = $combo.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    return $chosen.Count -eq 1 -and $chosen[0].Current.AutomationId -ceq "TunnelHostFilter:$name" -and
        (Label TunnelFilterCount) -eq '可见 0 / 共 0 条'
}
function Add-FixtureMarker($endpoint, [string]$marker) {
    $py = 'from pathlib import Path; import sys; p=Path(sys.argv[2]); p.mkdir(); (p / sys.argv[1]).write_text(sys.argv[1])'
    & $docker exec -u $endpoint.User $endpoint.Container python3 -c $py $marker $markerDir
    Check ($LASTEXITCODE -eq 0) 'Unable to prepare independent SSH directory marker'
}
function Check-FileEndpoint($endpoint, [string]$marker, [string]$other) {
    Wait-Until {
        (Label IndependentFilesRightAddress) -like "*:$($endpoint.Port)*" -and
        (Ui IndependentFilesRightGo -popup).Current.IsEnabled -and
        (Label IndependentFilesRightStatus) -match '^目录为空|^共 \d+ 项'
    } 'File endpoint is not ready.'
    Set-Field IndependentFilesRightPath $markerDir
    Invoke-Ui IndependentFilesRightGo
    Wait-Until {
        (Label IndependentFilesLeftAddress) -like '*本机*' -and
        (Label IndependentFilesRightAddress) -like "*:$($endpoint.Port)*" -and
        (Ui "IndependentFilesRightEntry:$marker" -popup) -and !(Ui "IndependentFilesRightEntry:$other" -popup)
    } "Wrong SSH file target or marker $marker" 25
    (Tool-Window IndependentFilesRightEndpoint).Current.NativeWindowHandle
}

$before = Read-Effects
$hostFile = Join-Path $config 'hosts.json'
$initial = (Get-FileHash -LiteralPath $hostFile).Hash
$one = "a-$runId.txt"
$two = "b-$runId.txt"
$markerDir = "/tmp/b12-target-$runId"
Add-FixtureMarker $left $one
Add-FixtureMarker $right $two
Assert-Target 0
Select-Host prod-api
Invoke-Ui HostSortButton
Invoke-Ui HostSort-AliasDescending
Wait-Until { (Selected-Alias 'prod-api') -and !(Visible HostSort-AliasDescending) } 'Sort changed the selected host'
Choose-HostAction prod-api SidebarContextTunnels
Wait-Until { Active-TunnelHost prod-api } 'Host menu lost the selected alias when there were no rules'
Choose-Navigation '查看隧道 stage-worker' 'host-tunnels:stage-worker'
Wait-Until { Active-TunnelHost stage-worker } 'Palette did not replace the exact tunnel target'
Assert-Target 0
Pass 'Sorted host menu and palette kept the exact empty tunnel filter without authentication'
Choose-Navigation '返回终端页' 'nav-terminal'
Ensure-Sidebar
Select-Host prod-api
Choose-HostAction prod-api SidebarContextFiles
$handle = Check-FileEndpoint $left $one $two
Check ($handle -and (Get-LoginCount $left) -gt 0 -and (Get-LoginCount $right) -eq 0) 'The first file action contacted the wrong server'
Pass 'Host menu opened the selected SSH marker without authenticating to the other server'
Foreground
Choose-Navigation '查看文件 stage-worker' 'host-files:stage-worker'
$afterHandle = Check-FileEndpoint $right $two $one
Check ($afterHandle -eq $handle -and (Get-LoginCount $right) -gt 0) 'Navigation did not reuse the file window for the second host'
Close-Tool IndependentFilesRightEndpoint
Pass 'File palette switched the same independent window to the second server'
Check-SftpNavigation $before @('prod-api','stage-worker') @('.', $markerDir)
Check ((Get-FileHash -LiteralPath $hostFile).Hash -ceq $initial) 'Navigation modified host definitions'
Check (@((Api '/sessions/usage').sessions).Count -eq 0) 'Navigation created an unexpected PTY'
Check (@((Api '/transfers').transfers).Count -eq 0) 'Navigation queued transfers'
Check (@(Api '/forwards').Count -eq 0) 'Navigation created a tunnel'
Write-Json 'b12-cross.json' @{ leftLogins=(Get-LoginCount $left); rightLogins=(Get-LoginCount $right)
    sameWindow=$true; configUnchanged=$true; sessions=0; transfers=0; rules=0 }
Pass 'Configuration, Gate and approvals unchanged, no PTY, transfers or tunnels'
