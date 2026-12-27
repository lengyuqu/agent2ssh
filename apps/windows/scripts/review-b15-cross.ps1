#requires -Version 7.3
# B14Cross owns the isolated broker, peer, two same-alias SSH fixtures and cleanup.
if (!$B15Cross -or !$app -or !$window -or !$connectionsHandle -or !$keysHandle) {
    throw 'Run review-b4-hosts.ps1 -Package <directory> -B15Cross'
}

function Registered-Query {
    $field = Ui RegisteredConnectionsSearch -popup
    if ($field) {
        $field.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).Current.Value
    }
}
function Hide-PeerTarget([string]$query) {
    Set-Field RegisteredConnectionsSearch $query
    Wait-Until {
        (Registered-Query) -ceq $query -and !(Is-PeerTarget) -and
            !(Ui RegisteredConnectionsConnect -popup).Current.IsEnabled
    } 'The filtered host remained selected or actionable.'
}
function Expect-PeerReveal([string]$query) {
    Wait-Until {
        (Is-PeerTarget) -and (Registered-Query) -ceq $query -and
            (Tool-Window RegisteredConnectionsService).Current.NativeWindowHandle -eq $connectionsHandle
    } 'Revealing the hidden peer changed the query or selected another host.' 25
    Check (Selected-Alias stage-worker) 'Locating a registered alias changed the local sidebar.'
    Check-Effects $effects
    Assert-Target 0
}

$firstQuery = "not-visible-key-$runId"
Hide-PeerTarget $firstQuery
Invoke-Ui RegisteredKeysReferenceHost-stage-worker
Expect-PeerReveal $firstQuery
Pass 'Registered key reference temporarily revealed its filtered host and preserved the query'
$secondQuery = "not-visible-activity-$runId"
Hide-PeerTarget $secondQuery
Foreground
Choose-Navigation '登记服务活动' 'nav-registered-activity'
Wait-Until { Visible RegisteredActivityService } 'Registered activity window did not open.'
$activityHandle = (Tool-Window RegisteredActivityService).Current.NativeWindowHandle
Check ($activityHandle -and $activityHandle -notin $keysHandle,$connectionsHandle) 'Expected a separate activity window.'
Choose-Item RegisteredActivityService $peerAlias -drop
$targetId = 'RegisteredActivityTopologyHost-stage-worker'
Wait-Until { (Ui $targetId -popup).Current.IsEnabled } 'Topology did not display the peer host.' 25
$node = Ui $targetId -popup
$node.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
Wait-Until { (Ui RegisteredActivityLocate -popup).Current.IsEnabled } 'Peer host action did not enable.'
Invoke-Ui RegisteredActivityLocate
Expect-PeerReveal $secondQuery
Pass 'Topology located the same host on the peer port without touching the matching local alias'
Tool-Menu MenuRegisteredActivity
Wait-Until {
    (Tool-Window RegisteredActivityService).Current.NativeWindowHandle -eq $activityHandle -and
        (Ui $targetId -popup).Current.IsEnabled
} 'Menu reopened a new window or reset the selected peer.'
Check ((Registered-Query) -ceq $secondQuery -and (Is-PeerTarget)) 'Activity activation changed the connection selection.'
Close-Tool RegisteredActivityService
Wait-Until { (Is-PeerTarget) -and (Ui RegisteredConnectionsConnect -popup).Current.IsEnabled } 'Closing activity cleared the located host.'
$linked = Read-RegisteredEffects
Check (($before | ConvertTo-Json -Depth 8 -Compress) -ceq ($linked | ConvertTo-Json -Depth 8 -Compress)) 'Read-only registered navigation changed a service.'
Write-Json 'b15-cross.json' @{ alias='stage-worker'; service=$peerAlias; localPort=$right.Port; peerPort=$left.Port
    keyQueryRetained=$true; activityQueryRetained=$true; activityReused=$true; connectionsReused=$true
    logins=$linked.sshLogins; peerSessions=$linked.peerSessions; originalHostsUnchanged=$true }
Pass 'Menu and palette reused registered activity, with no changes to SSH, Gate, approvals, hosts or registry'
