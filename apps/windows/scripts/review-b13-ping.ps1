#requires -Version 7.3
# Invoked by review-b4-hosts.ps1 -B13Ping on the interactive desktop.
if (!$B13Ping -or !$app -or !$window -or !$left -or !$right) {
    throw 'Run review-b4-hosts.ps1 -Package <directory> -B13Ping'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"
. "$PSScriptRoot/review-window-helpers.ps1"

function Select-PingItem([string]$listId, [string]$alias, [switch]$add) {
    $ae = [System.Windows.Automation.AutomationElement]
    $list = Ui $listId -popup
    $byName = $listId -eq 'PingTargets'
    $condition = if ($byName) {
        [System.Windows.Automation.PropertyCondition]::new($ae::NameProperty, $alias)
    } else {
        [System.Windows.Automation.PropertyCondition]::new($ae::AutomationIdProperty, "PingResult:$alias")
    }
    $item = $list.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
    $scroll = $null
    if (!$item -and $list.TryGetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern, [ref]$scroll)) {
        foreach ($position in 0, 50, 100) {
            if (!$scroll.Current.VerticallyScrollable) { break }
            $scroll.SetScrollPercent(-1, $position)
            Start-Sleep -Milliseconds 120
            $item = $list.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
            if ($item) { break }
        }
    }
    Check ($null -ne $item) "Cannot find $alias in $listId"
    $selection = $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
    if ($add) { $selection.AddToSelection() } else { $selection.Select() }
}
function Ping-SelectedTargets {
    $items = (Ui PingTargets -popup).GetCurrentPattern(
        [System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    @($items | ForEach-Object { $_.Current.Name } | Sort-Object -CaseSensitive)
}
function Replace-PingHostPort([string]$alias, [int]$port, $newFixture = $null) {
    $original = @(Api '/hosts' | Where-Object name -CEQ $alias)[0]
    $changed = $original.PSObject.Copy()
    $changed.port = $port
    if ($newFixture) {
        $changed.user = $newFixture.User
        $changed.key_path = $newFixture.Key
    }
    $null = Api '/hosts' PUT @{ intent = 'update'; original_name = $alias; expected = $original; host = $changed }
    Check ((Api '/hosts' | Where-Object name -CEQ $alias).port -eq $port) "Fixture port update did not commit for $alias"
}
function Ping-Logins {
    @(Get-LoginCount $left; Get-LoginCount $right)
}
function Assert-NoPingPty {
    Check (@((Api '/sessions/usage').sessions).Count -eq 0) 'Connectivity check or locate opened a PTY'
}

$before = Read-Effects
$hostFile = Join-Path $config 'hosts.json'
$baselineHash = (Get-FileHash -LiteralPath $hostFile).Hash
Check (((Ping-Logins) -join ',') -eq '0,0') 'Isolated SSH fixtures already have activity'
Assert-NoPingPty

# The fixture accepts TCP but stays silent, so Probe must report an SSH handshake timeout.
$timeoutSocket = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, (Get-Port))
try {
    $timeoutSocket.Start()
    Replace-PingHostPort 'qa-api' $timeoutSocket.LocalEndpoint.Port
    $preparedHash = (Get-FileHash -LiteralPath $hostFile).Hash
    Check ($preparedHash -cne $baselineHash) 'Timeout fixture preparation did not update the configuration'
    Invoke-Ui Discover
    Wait-Until { (Host-Row 'qa-api').Current.Name -like "*:$($timeoutSocket.LocalEndpoint.Port)*" } 'Timeout fixture was not loaded in the UI'

    Invoke-Ui ExecuteButton
    Wait-Until { Tool-Window ExecutionCommand } 'Execution workbench did not open'
    $execution = Tool-Window ExecutionCommand
    $handle = $execution.Current.NativeWindowHandle
    $draft = "echo B13_PING_DRAFT_$runId"
    Set-Field ExecutionCommand $draft

    Choose-Navigation '检查连通性 stage-worker' 'host-ping:stage-worker'
    Wait-Until { (Visible PingTargets) -and ((Ping-SelectedTargets) -join ',') -ceq 'stage-worker' } 'Host palette did not select only stage-worker'
    Select-Host 'prod-api'
    Open-SelectedHostContext prod-api
    Invoke-Ui SidebarContextPing
    Wait-Until { (Visible PingTargets) -and ((Ping-SelectedTargets) -join ',') -ceq 'prod-api' } 'Host menu did not replace the exact Ping target'
    Choose-Navigation '连通性检测' 'open-execution-ping'
    Wait-Until {
        (Visible RunPing) -and (Tool-Window PingStatus).Current.NativeWindowHandle -eq $handle -and
        ((Ping-SelectedTargets) -join ',') -ceq 'prod-api'
    } 'Global palette did not preserve the existing workbench and Ping selection'
    Check (((Ui ExecutionCommand -popup).GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern).Current.Value) -ceq $draft) 'Ping navigation rewrote the draft'
    Assert-NoPingPty

    Select-PingItem PingTargets 'prod-api'
    Select-PingItem PingTargets 'stage-worker' -add
    Select-PingItem PingTargets 'qa-api' -add
    Invoke-Ui RunPing
    Wait-Until {
        (Label 'PingResult:prod-api') -match '可达 · \d+ ms' -and
        (Label 'PingResult:stage-worker') -match '可达 · \d+ ms' -and
        (Label 'PingResult:qa-api') -match '不可达.*(timed out|did not finish within|超时)'
    } 'Two SSH results and the timeout reason did not render' 30
    $initialRows = @(Label 'PingResult:prod-api'; Label 'PingResult:stage-worker'; Label 'PingResult:qa-api')
    $afterProbe = Ping-Logins
    Check (($afterProbe -join ',') -eq '1,1') "Initial Ping contacted the wrong SSH targets [$afterProbe]"
    Assert-NoPingPty
    Check ((Get-FileHash -LiteralPath $hostFile).Hash -ceq $preparedHash) 'Probe changed host definitions'
    Pass 'Three selectable results render with latency or the real SSH timeout, and probes open zero PTYs'

    Invoke-Ui PingProblemsOnly
    Wait-Until {
        (Visible 'PingResult:qa-api') -and !(Visible 'PingResult:prod-api') -and !(Visible 'PingResult:stage-worker')
    } 'Problems-only filter did not update completed rows'
    Select-PingItem PingResults 'qa-api'
    Invoke-Ui RecheckPing
    Invoke-Ui CancelPing
    Wait-Until { (Label PingStatus) -like '*已取消*' -and (Label 'PingResult:qa-api') -ceq $initialRows[2] } 'Cancelling a recheck discarded the previous result'
    Invoke-Ui PingProblemsOnly
    Wait-Until { (Visible 'PingResult:prod-api') -and (Visible 'PingResult:stage-worker') } 'Clearing the filter did not restore reachable results'
    Select-PingItem PingResults 'stage-worker'
    Invoke-Ui RecheckPing
    Wait-Until { (Label PingStatus) -like '*可达 2*' -and (Ui RecheckPing -popup).Current.IsEnabled } 'Single-host recheck did not settle'
    $afterRecheck = Ping-Logins
    Check (($afterRecheck -join ',') -eq '1,2') "Recheck contacted an unselected SSH target [$afterRecheck]"
    Check ((Label 'PingResult:prod-api') -ceq $initialRows[0] -and
        (Label 'PingResult:qa-api') -ceq $initialRows[2]) 'Recheck changed an unrelated result'
    Assert-NoPingPty
    Pass 'Problems-only toggles live, cancelled row rechecks retain their previous result, and only the selected SSH host is rechecked'

    Set-Value Search 'prod-api'
    Wait-Until { !(Host-Row 'stage-worker') } 'Host filter did not hide stage-worker'
    Invoke-Ui LocatePingHost
    Wait-Until { (Label PingStatus) -like '*已在侧栏定位 stage-worker*' -and (Selected-Alias 'stage-worker') } 'Locate did not select the exact alias in the sidebar'
    $afterLocate = Ping-Logins
    Check (($afterLocate -join ',') -ceq ($afterRecheck -join ',')) 'Locate logged in to an SSH host'
    Assert-NoPingPty
    Check ((Get-FileHash -LiteralPath $hostFile).Hash -ceq $preparedHash) 'Locate changed host definitions'
    Check-Effects $before
    Pass 'Locate resolves the inspected alias in the sidebar with zero new SSH logins and zero PTYs'

    # Only this explicit fixture mutation changes prod-api from the left server to the right.
    Select-PingItem PingResults 'prod-api'
    Replace-PingHostPort 'prod-api' $right.Port $right
    $retargetedHash = (Get-FileHash -LiteralPath $hostFile).Hash
    Check ($retargetedHash -cne $preparedHash) 'Retarget fixture update did not change the configuration'
    $staleOpen = Ui OpenPingTerminal -popup
    if ($staleOpen.Current.IsEnabled) {
        try { $staleOpen.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
        catch [System.Windows.Automation.ElementNotEnabledException] {}
    }
    Wait-Until { (Label 'PingResult:prod-api') -like '*检查目标已变化*' -and !(Ui OpenPingTerminal -popup).Current.IsEnabled } 'Stale Ping row was not invalidated after the host edit'
    Check (((Ping-Logins) -join ',') -ceq ($afterLocate -join ',')) 'Stale result logged in after its SSH target changed'
    Assert-NoPingPty
    Pass 'A changed SSH port invalidates the old result and its terminal action before any login'

    Select-PingItem PingResults 'stage-worker'
    Invoke-Ui OpenPingTerminal
    Wait-Until {
        $sessions = @((Api '/sessions/usage').sessions)
        $sessions.Count -eq 1 -and $sessions[0].host -ceq 'stage-worker' -and !$sessions[0].pending
    } 'Explicit terminal did not open a ready PTY on stage-worker' 30
    $opened = @((Api '/sessions/usage').sessions)[0]
    $afterOpen = Ping-Logins
    Check (($afterOpen -join ',') -eq '1,3') "Bound terminal contacted an unexpected server [$afterOpen]"
    Wait-Until { (Ui OpenPingTerminal -popup).Current.IsEnabled } 'Open terminal action did not settle'
    Invoke-Ui OpenPingTerminal
    Wait-Until { (Label PingStatus) -like '*已切换到 stage-worker 的现有终端*' } 'Explicit action did not reuse the bound terminal'
    $reused = @((Api '/sessions/usage').sessions)
    Check ($reused.Count -eq 1 -and $reused[0].id -ceq $opened.id -and
        ((Ping-Logins) -join ',') -ceq ($afterOpen -join ',')) 'Reuse created a second SSH connection or PTY'
    Check (((Ui ExecutionCommand -popup).GetCurrentPattern(
        [System.Windows.Automation.ValuePattern]::Pattern).Current.Value) -ceq $draft) 'Ping or terminal action altered the draft'
    Check ((Get-FileHash -LiteralPath $hostFile).Hash -ceq $retargetedHash) 'Explicit open or reuse changed the host definition'
    Check-Effects $before
    Pass 'Only an explicit open creates a PTY, on the right host, and repeating the action reuses it without executing the draft'

    Write-Json 'b13-ping.json' ([ordered]@{
        result = 'passed'
        aliases = @{ reachable = @('prod-api','stage-worker'); handshakeTimeout = 'qa-api'; invalidated = 'prod-api'; terminal = $opened.host }
        fixturePorts = @{ left = $left.Port; right = $right.Port; handshakeTimeout = $timeoutSocket.LocalEndpoint.Port }
        initialRows = $initialRows
        logins = @{ afterProbe = $afterProbe; afterRecheck = $afterRecheck; afterLocate = $afterLocate; afterOpenAndReuse = $afterOpen }
        probePtys = 0
        locatePtys = 0
        stalePtys = 0
        explicitPtys = 1
        reusedSessionId = $opened.id
        fixtureMutation = @{ baseline = $baselineHash; timeoutPrepared = $preparedHash; retargeted = $retargetedHash }
        draftUnchanged = $true
        executionAndGateUnchanged = $true
    })
} finally {
    $timeoutSocket.Stop()
}
