#requires -Version 7.3
# Dot sourced by review-b4-hosts.ps1 -B12Sort after Start-App and Ensure-Sidebar.
# The parent owns the two loopback sshd fixtures, isolated daemon, layout and cleanup.
$sortOne = 'b12-sort-1'
$sortTwo = 'b12-sort-2'
$sortTen = 'b12-sort-10'
$sortTwenty = 'b12-sort-20'
$sortAlpha = @($sortOne, $sortTwo, $sortTen)
$sortAll = $sortAlpha + $sortTwenty

function Set-HostSort([string]$option, [string]$title) {
    Invoke-Ui HostSortButton
    Invoke-Ui "HostSort-$option"
    Wait-Until {
        !(Visible "HostSort-$option") -and (Ui HostSortButton).Current.HelpText -like "*$title*"
    } "Host sidebar did not switch to $title"
}

function Get-HostSortOrder([string[]]$aliases) {
    $positions = foreach ($alias in $aliases) {
        $row = Host-Row $alias
        if ($row) { [pscustomobject]@{ alias = $alias; y = $row.Current.BoundingRectangle.Top } }
    }
    @($positions | Sort-Object y | ForEach-Object alias)
}

function Assert-HostSortOrder([string[]]$expected) {
    $joined = $expected -join ','
    Wait-Until { ((Get-HostSortOrder $expected) -join ',') -ceq $joined } "Expected host row order [$joined]"
}

function Get-HostSortSelection {
    $items = (Ui HostList).GetCurrentPattern(
        [System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    @($items | ForEach-Object { ($_.Current.Name -split '  ', 2)[0] } | Sort-Object -CaseSensitive)
}

function Invoke-RetainForSort([string]$alias, [bool]$retain) {
    Select-Host $alias
    Open-SelectedHostContext $alias
    $label = if ($retain) { '保持连接' } else { '解除保持' }
    Wait-Until {
        (Label SidebarContextRetain) -ceq $label -and (Ui SidebarContextRetain -popup).Current.IsEnabled
    } "Retained connection action unavailable for $alias"
    Invoke-Ui SidebarContextRetain
    Wait-Until {
        $state = Api '/connections' | Where-Object host -CEQ $alias
        $state -and [bool]($state.connected -or $state.reconnecting) -eq $retain
    } "Daemon retained state did not reach $retain for $alias" 24
}

$sortHosts = @(
    (Make-Host $sortOne    'alpha' $right 'B12Hidden' 'sort' '' @())
    (Make-Host $sortTwo    'alpha' $left  'B12Shown'  'sort' '' @())
    (Make-Host $sortTen    'alpha' $left  'B12Shown'  'sort' '' @())
    (Make-Host $sortTwenty 'beta'  $right 'B12Hidden' 'sort' '' @())
)
foreach ($fixtureHost in $sortHosts) {
    $null = Api '/hosts' PUT @{ intent = 'create'; host = $fixtureHost }
}
$sortConfig = Join-Path $config 'hosts.json'
$sortConfigHash = (Get-FileHash -LiteralPath $sortConfig).Hash
$sortLoginsBefore = @(Get-LoginCount $left; Get-LoginCount $right)
Check ($sortLoginsBefore[0] -eq 0 -and $sortLoginsBefore[1] -eq 0) 'Sort fixtures already have SSH logins'

Invoke-Ui Discover
Set-Value Search 'b12-sort-'
Wait-Until { (Label HostFilterCount) -like '*匹配 4 / 13 台*' } 'Sort fixture inventory did not finish refreshing'
Assert-HostSortOrder @($sortOne, $sortTen, $sortTwo, $sortTwenty)

Select-Host $sortTwo
Set-HostSort AliasAscending '别名升序'
Assert-HostSortOrder $sortAll
Wait-Until { Selected-Alias $sortTwo } 'Alias ascending did not preserve selection'
Set-HostSort AliasDescending '别名降序'
Assert-HostSortOrder @($sortTen, $sortTwo, $sortOne, $sortTwenty)
Wait-Until { Selected-Alias $sortTwo } 'Alias descending did not preserve selection'

$alphaAddressAscending = if ($left.User -ceq $right.User) { $left.Port -lt $right.Port }
    else { [StringComparer]::CurrentCultureIgnoreCase.Compare($left.User, $right.User) -lt 0 }
$leftFirst = @($sortTwo, $sortTen, $sortOne, $sortTwenty)
$rightFirst = @($sortOne, $sortTwo, $sortTen, $sortTwenty)
Set-HostSort AddressAscending '地址升序'
Assert-HostSortOrder $(if ($alphaAddressAscending) { $leftFirst } else { $rightFirst })
Set-HostSort AddressDescending '地址降序'
Assert-HostSortOrder $(if ($alphaAddressAscending) { $rightFirst } else { $leftFirst })
Wait-Until { Selected-Alias $sortTwo } 'Address sorting did not preserve selection'
Pass 'Alias and address sort preserve group order, compare numbers naturally, and keep ascending aliases for tied addresses'

Toggle HostMultiSelect
Select-Host $sortOne -add
Select-Host $sortTen -add
Set-Facet Env Value-B12Shown
Keys '{ESC}'
Ensure-Sidebar
Wait-Until {
    ((Get-HostSortSelection) -join ',') -ceq $sortTen -and (Label HostBatchCount) -eq '已选 2 台' -and
        (Visible HostBatchHidden)
} 'Facet filter did not preserve the hidden batch selection by alias'
Set-HostSort AliasAscending '别名升序'
Assert-HostSortOrder @($sortTwo, $sortTen)
Wait-Until { ((Get-HostSortSelection) -join ',') -ceq $sortTen } 'Sort retargeted filtered multi-selection'
Invoke-Ui HostFilterReset
Set-Value Search 'b12-sort-'
Wait-Until {
    ((Get-HostSortSelection) -join ',') -ceq "$sortOne,$sortTen"
} 'Clearing the filter did not restore the two original batch aliases'
Invoke-Ui Discover
Wait-Until {
    (Label HostFilterCount) -like '*匹配 4 / 13 台*' -and
        ((Get-HostSortSelection) -join ',') -ceq "$sortOne,$sortTen"
} 'Refreshing inventory did not restore the two original batch aliases'
Toggle HostMultiSelect

Invoke-Ui HostFilterReset
Invoke-Ui HostGroup-alpha
Wait-Until { !(Host-Row $sortOne) -and (Label HostGroup-alpha) -like '展开分组*' } 'Alpha did not fold'
Set-HostSort AddressDescending '地址降序'
Check (!(Host-Row $sortOne) -and (Label HostGroup-alpha) -like '展开分组*') 'Sorting expanded a collapsed group'
Set-Value Search 'b12-sort-'
Assert-HostSortOrder $(if ($alphaAddressAscending) { $rightFirst } else { $leftFirst })
Invoke-Ui HostFilterReset
Wait-Until { (Label HostGroup-alpha) -like '展开分组*' } 'Clearing search did not restore the group fold'
Invoke-Ui HostGroup-alpha
Pass 'Attribute filtering, search, group folding, refresh and clearing preserve batch aliases and saved folding'

Resize-App 830
Ensure-Sidebar
Set-Value Search 'b12-sort-'
Set-HostSort StatusDescending '保持连接状态降序'
Assert-HostSortOrder $sortAll
Check (@((Api '/sessions/usage').sessions).Count -eq 0 -and
    (Get-LoginCount $left) -eq 0 -and (Get-LoginCount $right) -eq 0) 'Sorting or filtering started SSH or a PTY'
Invoke-RetainForSort $sortTwo $true
Assert-HostSortOrder @($sortTwo, $sortOne, $sortTen, $sortTwenty)
Wait-Until {
    (Selected-Alias $sortTwo) -and (Host-Row $sortTwo).Current.Name -like '*已保留连接*'
} 'Status sort did not retain selection or show the retained connection'

# A different client also changes the snapshot without a sidebar refresh.
$null = Api "/connections/$sortOne/connect" POST
Assert-HostSortOrder $sortAll
Wait-Until {
    (Host-Row $sortOne).Current.Name -like '*已保留连接*' -and (Selected-Alias $sortTwo)
} 'An external hold did not refresh the sidebar or changed the selected alias'
Set-HostSort StatusAscending '保持连接状态升序'
Assert-HostSortOrder @($sortTen, $sortOne, $sortTwo, $sortTwenty)
$sortRetained = @(Api '/connections' | Where-Object { $_.host -cin $sortAll -and $_.connected })
Check ((($sortRetained.host | Sort-Object) -join ',') -ceq "$sortOne,$sortTwo") 'Wrong aliases held on the daemon'
$sortHeldLogins = @(Get-LoginCount $left; Get-LoginCount $right)
Check ($sortHeldLogins[0] -eq 1 -and $sortHeldLogins[1] -eq 1) 'Expected exactly one explicit SSH login on each fixture'

Invoke-RetainForSort $sortTwo $false
Assert-HostSortOrder @($sortTwo, $sortTen, $sortOne, $sortTwenty)
$null = Api "/connections/$sortOne/disconnect" POST
Assert-HostSortOrder $sortAll
Wait-Until {
    (Host-Row $sortOne).Current.Name -like '*未保持连接*' -and (Selected-Alias $sortTwo)
} 'External release did not update the sorted sidebar or changed its selection'
Pass 'Narrow sidebar applies both status directions to the daemon read-back; UI and external hold/release reorder the same aliases'

Set-HostSort AliasDescending '别名降序'
$sortStored = Get-Content -Raw -LiteralPath $layoutFile | ConvertFrom-Json
Check ($sortStored.HostSidebarSortOrder -ceq 'AliasDescending') 'Selected sort was not persisted in the isolated layout'
Check ($app.CloseMainWindow()) 'Could not close the sort candidate for restart'
Check ($app.WaitForExit(12000)) 'Candidate did not exit cleanly before sort restart'
Start-App
Ensure-Sidebar
Set-Value Search 'b12-sort-'
Assert-HostSortOrder @($sortTen, $sortTwo, $sortOne, $sortTwenty)
Check ((Ui HostSortButton).Current.HelpText -like '*别名降序*') 'Sort did not survive restart'
Set-HostSort Default '默认顺序'
Assert-HostSortOrder @($sortOne, $sortTen, $sortTwo, $sortTwenty)
$sortReset = Get-Content -Raw -LiteralPath $layoutFile | ConvertFrom-Json
Check ($sortReset.HostSidebarSortOrder -ceq 'Default') 'Reset was not persisted in the isolated layout'
Pass 'Restart restores the selected sort and Default restores the original Windows sidebar order'

$sortFinalHash = (Get-FileHash -LiteralPath $sortConfig).Hash
$sortFinalSessions = @((Api '/sessions/usage').sessions)
$sortFinalLogins = @(Get-LoginCount $left; Get-LoginCount $right)
$sortFinalRetained = @(Api '/connections' | Where-Object { $_.host -cin $sortAll -and ($_.connected -or $_.reconnecting) })
Check ($sortFinalHash -ceq $sortConfigHash -and $sortFinalSessions.Count -eq 0 -and $sortFinalRetained.Count -eq 0 -and
    $sortFinalLogins[0] -eq 1 -and $sortFinalLogins[1] -eq 1) 'Sort or restart changed host data or created an extra SSH/PTY session'
Write-Json 'b12-sort-effects.json' ([ordered]@{
    hosts_sha256_before = $sortConfigHash; hosts_sha256_after = $sortFinalHash
    retained_hosts = @($sortRetained.host); final_retained = $sortFinalRetained
    ssh_logins_before = $sortLoginsBefore; ssh_logins_held = $sortHeldLogins; ssh_logins_final = $sortFinalLogins
    final_pty = $sortFinalSessions; persisted_sort = $sortStored.HostSidebarSortOrder; reset_sort = $sortReset.HostSidebarSortOrder
})
Pass 'Host configuration SHA-256 is identical; each OpenSSH fixture has one explicit login and no PTY was opened'
