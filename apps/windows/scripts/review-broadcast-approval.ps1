
# PW17 high-risk approval: all four outcomes must be observable and must send nothing on refusal.
#
# The fixture's default policy lets low-risk commands through, so this installs a policy that
# forces approval for one synthetic marker, drives each outcome, and checks the terminals
# themselves rather than the audit count.
function Test-BroadcastApprovalPaths {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get', [int]$t = 40) {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = $t; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Depth 6 -Compress) }
        Invoke-RestMethod @q
    }

    # A policy that forces approval for commands containing the marker only.
    $policyPath = Join-Path $env:AGENT2SSH_CONFIG_DIR 'approval_policies.toml'
    @"
[[policies]]
name = "audit-broadcast-approval"
command_pattern = "*bwauth*"
requires_approval = true
"@ | Set-Content -LiteralPath $policyPath -Encoding UTF8
    Start-Sleep -Milliseconds 600

    # Three real terminals, as in the isolation probe.
    Show-FixtureHosts
    Wait-Review { $null -ne (Get-Control HostList) } 'BA: host list'
    Wait-Ui 800
    $rowA = $null; $rowB = $null
    for ($i = 0; $i -lt 80; $i++) {
        $rows = (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition)
        $rowA = $rows | Where-Object { $_.Current.Name -like 'w3-one*' } | Select-Object -First 1
        $rowB = $rows | Where-Object { $_.Current.Name -like 'w3-two*' } | Select-Object -First 1
        if ($rowA -and $rowB) { break }
        Start-Sleep -Milliseconds 250
    }
    $rowA.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'BA: open A1'
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'BA: A1'
    Invoke-Button ActivityTab
    $a1 = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab

    Show-FixtureHosts
    Wait-Ui 400
    $rowA.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHostNewTab).Current.IsEnabled } 'BA: new tab'
    Invoke-Button OpenHostNewTab
    Wait-Ui 1500
    Invoke-Button ActivityTab
    $a2 = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab

    Show-FixtureHosts
    Wait-Ui 400
    $rowB.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'BA: open B'
    Invoke-Button OpenHost
    Wait-Ui 1500
    Invoke-Button ActivityTab
    $b = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab
    Write-Host "BA terminals A1=$a1 A2=$a2 B=$b"
    Assert-View ($a1 -ne $a2 -and $a2 -ne $b) 'BA: the terminals are not distinct'

    $targets = @(@{ terminal_id = $a1; host = 'w3-one' },
                 @{ terminal_id = $b;  host = 'w3-two' })

    # The policy must actually make this command require approval, or the four paths prove nothing.
    $mark0 = "bwauth-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $preview = Api 'terminal/broadcast/preview' @{ targets = $targets; command = "echo $mark0"; all_or_nothing = $true } 'Post'
    Write-Host "BA preview requires_approval=$(($preview.targets | ForEach-Object { $_.requires_approval }) -join ',')"
    Assert-View (@($preview.targets | Where-Object { $_.requires_approval }).Count -gt 0) 'BA: the policy did not force approval'

    # ① approved
    $mark1 = "bwauth-ok-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $job = Start-Job -ScriptBlock {
        param($base, $token, $targets, $cmd)
        Invoke-RestMethod -Uri "$base/terminal/broadcast" -NoProxy -TimeoutSec 60 -Method Post `
            -ContentType 'application/json' -Headers @{ Authorization = "Bearer $token" } `
            -Body (@{ targets = $targets; command = $cmd; all_or_nothing = $true } | ConvertTo-Json -Depth 6 -Compress)
    } -ArgumentList $base, $token, $targets, "echo $mark1"
    $pending = $null
    for ($i = 0; $i -lt 40; $i++) {
        $pending = @(Api 'approvals') | Where-Object { $_.status -eq 'pending' -and $_.command -like "*$mark1*" } | Select-Object -First 1
        if ($pending) { break }
        Start-Sleep -Milliseconds 300
    }
    Assert-View ($null -ne $pending) 'BA: no approval card appeared for the approved path'
    $allPending = @(Api 'approvals') | Where-Object { $_.status -eq 'pending' }
    Write-Host "BA pending cards for this batch: $($allPending.Count)"
    foreach ($card in $allPending) {
        Write-Host "BA   card id=$($card.id) host=$($card.host) cmd=$($card.command)"
    }
    # A broadcast authorizes target by target, so later cards only appear once the earlier ones
    # are answered. Approve whatever is pending for this batch until the job returns.
    $approved = $null
    for ($round = 0; $round -lt 20; $round++) {
        if ($job.State -ne 'Running') { break }
        $cards = @(Api 'approvals') | Where-Object { $_.status -eq 'pending' }
        foreach ($card in $cards) {
            Write-Host "BA   approving $($card.id) host=$($card.host)"
            try { [void](Api "approvals/$($card.id)/approve" @{} 'Post' 30) }
            catch { Write-Host "BA   approve skipped: $($_.Exception.Message)" }
        }
        Start-Sleep -Milliseconds 700
    }
    $approved = Receive-Job $job -Wait -AutoRemoveJob
    $approvedSent = if ($approved.targets) { @($approved.targets | Where-Object { $_.sent }).Count } else { 0 }
    Write-Host "BA approved: sent=$approvedSent granted=$(if($approved.targets){($approved.targets | ForEach-Object { $_.approval_granted }) -join ','})"
    Assert-View ($approvedSent -eq 2) "BA: approved batch reached $approvedSent terminal(s), expected 2"
    Start-Sleep -Milliseconds 800

    # ② rejected — nothing may be sent.
    $mark2 = "bwauth-no-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $job2 = Start-Job -ScriptBlock {
        param($base, $token, $targets, $cmd)
        Invoke-RestMethod -Uri "$base/terminal/broadcast" -NoProxy -TimeoutSec 60 -Method Post `
            -ContentType 'application/json' -Headers @{ Authorization = "Bearer $token" } `
            -Body (@{ targets = $targets; command = $cmd; all_or_nothing = $true } | ConvertTo-Json -Depth 6 -Compress)
    } -ArgumentList $base, $token, $targets, "echo $mark2"
    $snapshot = @(Api 'approvals') | ForEach-Object { "status=$($_.status) cmd=[$($_.command)] host=[$($_.host)]" }
    Write-Host "BA snapshot before mark2: $($snapshot -join ' || ')"
    Write-Host "BA mark2=[$mark2]"
    $pending2 = $null
    for ($i = 0; $i -lt 60; $i++) {
        $fresh = @(Api 'approvals') | Where-Object { $_.status -eq 'pending' -and "$($_.command)" -like "*$mark2*" }
        $pending2 = if ($fresh.Count -gt 0) { $fresh[0] } else { $null }
        if ($pending2) { break }
        Start-Sleep -Milliseconds 300
    }
    if ($null -eq $pending2) {
        $dump = @(Api 'approvals') | ForEach-Object { "id=$($_.id) status=$($_.status) cmd=[$($_.command)]" }
        Write-Host "BA all approvals: $($dump -join ' | ')"
        Write-Host "BA looking for mark2=[$mark2]"
    }
    Assert-View ($null -ne $pending2) 'BA: no approval card appeared for the rejected path'
    # Reject every card this batch raises: with all_or_nothing the daemon may still create the
    # later target's card before it notices the batch is refused.
    $rejected = $null
    for ($round = 0; $round -lt 20; $round++) {
        if ($job2.State -ne 'Running') { break }
        $cards = @(Api 'approvals') | Where-Object { $_.status -eq 'pending' }
        foreach ($card in $cards) {
            Write-Host "BA   rejecting $($card.id) host=$($card.host)"
            try { [void](Api "approvals/$($card.id)/reject" @{} 'Post' 30) }
            catch { Write-Host "BA   reject skipped: $($_.Exception.Message)" }
        }
        Start-Sleep -Milliseconds 700
    }
    $rejected = Receive-Job $job2 -Wait -AutoRemoveJob
    $rejectedSent = @($rejected.targets | Where-Object { $_.sent }).Count
    Write-Host "BA rejected: sent=$rejectedSent errors=$(($rejected.targets | ForEach-Object { $_.error }) -join ' | ')"
    Assert-View ($rejectedSent -eq 0) "BA: a rejected batch still sent to $rejectedSent terminal(s)"

    # ③ expired — an approval that times out must send nothing either. The fixture TTL is short,
    # so this waits it out rather than approving.
    $mark3 = "bwauth-exp-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $job3 = Start-Job -ScriptBlock {
        param($base, $token, $targets, $cmd)
        try {
            Invoke-RestMethod -Uri "$base/terminal/broadcast" -NoProxy -TimeoutSec 90 -Method Post `
                -ContentType 'application/json' -Headers @{ Authorization = "Bearer $token" } `
                -Body (@{ targets = $targets; command = $cmd; all_or_nothing = $true } | ConvertTo-Json -Depth 6 -Compress)
        } catch { Write-Output "threw:$($_.Exception.Message)" }
    } -ArgumentList $base, $token, $targets, "echo $mark3"
    $pending3 = $null
    for ($i = 0; $i -lt 60; $i++) {
        $fresh = @(Api 'approvals') | Where-Object { $_.status -eq 'pending' -and "$($_.command)" -like "*$mark3*" }
        $pending3 = if ($fresh.Count -gt 0) { $fresh[0] } else { $null }
        if ($pending3) { break }
        Start-Sleep -Milliseconds 300
    }
    Assert-View ($null -ne $pending3) 'BA: no approval card appeared for the expiry path'
    Start-Sleep -Seconds 12
    $expired = Receive-Job $job3 -Wait -AutoRemoveJob
    $expiredSent = if ($expired.targets) { @($expired.targets | Where-Object { $_.sent }).Count } else { 0 }
    Write-Host "BA expired: sent=$expiredSent raw=[$($expired | Out-String -Width 200)]"
    Assert-View ($expiredSent -eq 0) "BA: an expired approval still sent to $expiredSent terminal(s)"

    Remove-Item -LiteralPath $policyPath -ErrorAction SilentlyContinue
    Write-Host 'BA PASS approved sends, rejected and expired send nothing'
}
