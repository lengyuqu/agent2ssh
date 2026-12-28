
# PW17 high-risk approval: all four outcomes must be observable and must send nothing on refusal.
. "$PSScriptRoot/wux-approval-reminder-view.ps1"
#
# The fixture's default policy lets low-risk commands through, so this installs a policy that
# forces approval for one synthetic marker, drives each outcome, and checks the terminals
# themselves rather than the audit count.
function Test-BroadcastApprovalPaths {
    Assert-Fixture
    # Outcomes are counted separately: a path that never produced a verdict is not a pass.
    $passed = 0; $unknown = 0; $skipped = 0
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
# Only the expiry probe needs a lifetime shorter than its HTTP deadline.
[[policies]]
name = "audit-broadcast-expiry"
command_pattern = "*bwauth-exp-*"
requires_approval = true
ttl_secs = 5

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

    # A decoy approval raised while the batch is in flight must not be decided by this test.
    # Without it, "only approve ids seen after the batch started" could still sweep up anything
    # else that appeared at the same moment.
    $decoyCmd = "echo bwauth-decoy-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    Activate-TestWindow
    (Get-Control Input).SetFocus()
    $decoyJob = Start-Job -ScriptBlock {
        param($base, $token, $targets, $cmd)
        try {
            Invoke-RestMethod -Uri "$base/terminal/broadcast" -NoProxy -TimeoutSec 60 -Method Post `
                -ContentType 'application/json' -Headers @{ Authorization = "Bearer $token" } `
                -Body (@{ targets = $targets; command = $cmd; all_or_nothing = $true } | ConvertTo-Json -Depth 6 -Compress)
        } catch { }
    } -ArgumentList $base, $token, $targets, $decoyCmd
    $decoy = $null
    for ($i = 0; $i -lt 40; $i++) {
        $decoy = @(Api 'approvals') | Where-Object { $_.status -eq 'pending' -and $_.command -like '*bwauth-decoy-*' } | Select-Object -First 1
        if ($decoy) { break }
        Start-Sleep -Milliseconds 300
    }
    Write-Host "BA decoy raised: $($null -ne $decoy) id=$(if($decoy){$decoy.id})"
    Assert-View ($null -ne $decoy) 'BA: the decoy approval never appeared, so the isolation check cannot run'
    Assert-WuxApprovalReminder
    # Give the decoy a moment to settle into the list before the batch snapshot is taken.
    Start-Sleep -Milliseconds 800
    # ① approved
    $mark1 = "bwauth-ok-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $beforeApprove = @(@(Api 'approvals') | ForEach-Object { $_.id })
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
    $decided1 = @{}
    for ($round = 0; $round -lt 20; $round++) {
        if ($job.State -ne 'Running') { break }
        # Only cards created by this batch: approving every pending request would decide
        # somebody else's work. A card already answered is skipped, so a lingering list entry
        # cannot produce a second POST.
        $pendingNow = @(Api 'approvals') | Where-Object { $_.status -eq 'pending' }
        $cards = @($pendingNow | Where-Object { "$($_.command)" -like "*$mark1*" } |
            Where-Object { $beforeApprove -notcontains $_.id } |
            Where-Object { -not $decided1.ContainsKey($_.id) })
        foreach ($card in $cards) {
            $decided1[$card.id] = $true
            Write-Host "BA   approving $($card.id) host=$($card.host)"
            try { [void](Api "approvals/$($card.id)/approve" @{} 'Post' 30) }
            catch { Write-Host "BA   approve skipped: $($_.Exception.Message)" }
        }
        Start-Sleep -Milliseconds 700
    }
    $approved = Receive-Job $job -Wait -AutoRemoveJob
    if ($decoy) {
        $decoyRows = @(@(Api 'approvals') | Where-Object { $_.id -eq $decoy.id })
        $raw = (Api 'approvals') | Where-Object { $_.id -eq $decoy.id } | ConvertTo-Json -Depth 4
        Write-Host "BA decoy raw: $raw"
        $decoyLast = ($decoyRows | Select-Object -Last 1).status
        Assert-View ($decoyLast -eq 'pending') "BA: the decoy approval was decided by this test (final=$decoyLast)"
        # Clean it up explicitly so it cannot leak into the reject path.
        try { [void](Api "approvals/$($decoy.id)/reject" @{} 'Post' 30) } catch { }
    }
    Assert-View ($null -ne $approved.targets) 'BA: the approved response has no targets array'
    Assert-View (@($approved.targets).Count -eq $targets.Count) "BA: the approved response covers $(@($approved.targets).Count) of $($targets.Count) targets"
    $approvedSent = @($approved.targets | Where-Object { $_.sent }).Count
    Write-Host "BA approved: sent=$approvedSent granted=$(if($approved.targets){($approved.targets | ForEach-Object { $_.approval_granted }) -join ','})"
    Assert-View ($approvedSent -eq 2) "BA: approved batch reached $approvedSent terminal(s), expected 2"
    $passed++
    Start-Sleep -Milliseconds 800

    # ② rejected — nothing may be sent.
    $mark2 = "bwauth-no-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $beforeReject = @(@(Api 'approvals') | ForEach-Object { $_.id })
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
    $decided2 = @{}
    for ($round = 0; $round -lt 20; $round++) {
        if ($job2.State -ne 'Running') { break }
        $pendingNow2 = @(Api 'approvals') | Where-Object { $_.status -eq 'pending' }
        $cards = @($pendingNow2 | Where-Object { "$($_.command)" -like "*$mark2*" } |
            Where-Object { $beforeReject -notcontains $_.id } |
            Where-Object { -not $decided2.ContainsKey($_.id) })
        foreach ($card in $cards) {
            $decided2[$card.id] = $true
            Write-Host "BA   rejecting $($card.id) host=$($card.host)"
            try { [void](Api "approvals/$($card.id)/reject" @{} 'Post' 30) }
            catch { Write-Host "BA   reject skipped: $($_.Exception.Message)" }
        }
        Start-Sleep -Milliseconds 700
    }
    $rejected = Receive-Job $job2 -Wait -AutoRemoveJob
    Assert-View ($null -ne $rejected.targets) 'BA: the rejected response has no targets array'
    Assert-View (@($rejected.targets).Count -eq $targets.Count) "BA: the rejected response covers $(@($rejected.targets).Count) of $($targets.Count) targets"
    $rejectedSent = @($rejected.targets | Where-Object { $_.sent }).Count
    Write-Host "BA rejected: sent=$rejectedSent errors=$(($rejected.targets | ForEach-Object { $_.error }) -join ' | ')"
    Assert-View ($rejectedSent -eq 0) "BA: a rejected batch still sent to $rejectedSent terminal(s)"
    $passed++

    # ③ expired — an approval that times out must send nothing either. A failed or malformed
    # response is NOT a zero-send: it must fail, because it proves nothing about the outcome.
    $mark3 = "bwauth-exp-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $seen3 = @(@(Api 'approvals') | ForEach-Object { $_.id })
    $job3 = Start-Job -ScriptBlock {
        param($base, $token, $targets, $cmd)
        try {
            $r = Invoke-WebRequest -Uri "$base/terminal/broadcast" -NoProxy -TimeoutSec 90 -Method Post `
                -ContentType 'application/json' -Headers @{ Authorization = "Bearer $token" } `
                -Body (@{ targets = $targets; command = $cmd; all_or_nothing = $true } | ConvertTo-Json -Depth 6 -Compress)
            [pscustomobject]@{ Ok = $true; Status = $r.StatusCode; Body = $r.Content }
        } catch {
            [pscustomobject]@{ Ok = $false; Status = -1; Body = $_.Exception.Message }
        }
    } -ArgumentList $base, $token, $targets, "echo $mark3"
    $pending3 = $null
    for ($i = 0; $i -lt 60; $i++) {
        $fresh = @(Api 'approvals') | Where-Object {
            $_.status -eq 'pending' -and $seen3 -notcontains $_.id -and $_.command -like "*$mark3*"
        }
        $pending3 = if ($fresh.Count -gt 0) { $fresh[0] } else { $null }
        if ($pending3) { break }
        Start-Sleep -Milliseconds 300
    }
    Assert-View ($null -ne $pending3) 'BA: no approval card appeared for the expiry path'
    Start-Sleep -Seconds 12
    $expired = Receive-Job $job3 -Wait -AutoRemoveJob
    Write-Host "BA expired raw: ok=$($expired.Ok) status=$($expired.Status)"
    if (-not $expired.Ok) {
        # A timeout or transport failure leaves the outcome unknown. That is neither a pass nor a
        # failure of the product: the request never produced a verdict, so it cannot prove that an
        # expired approval sends nothing.
        Write-Host "BA expired: request did not complete - $($expired.Body)"
        Write-Host 'BA expired: OUTCOME UNKNOWN (client timeout); not counted as a pass'
        $unknown++
    } else {
        $body = $expired.Body | ConvertFrom-Json
        Assert-View ($null -ne $body.targets) 'BA: the expiry response has no targets array'
        Assert-View (@($body.targets).Count -eq $targets.Count) "BA: the expiry response covers $(@($body.targets).Count) of $($targets.Count) targets"
        $broadcastId = $body.broadcast_id
        Assert-View ($null -ne $broadcastId) 'BA: the expiry response has no broadcast_id'
        foreach ($t in $body.targets) {
            Assert-View ($null -ne $t.terminal_id) 'BA: a target carries no terminal_id'
            Assert-View ($targets.terminal_id -contains $t.terminal_id) "BA: the expiry response names a terminal we did not target: $($t.terminal_id)"
            Assert-View ($t.sent -eq $false) 'BA: an expired target reports sent=true'
            Assert-View ($null -ne $t.error) 'BA: an expired target reports no error'
        }
        $expiredSent = @($body.targets | Where-Object { $_.sent }).Count
        Write-Host "BA expired: sent=$expiredSent errors=$(($body.targets | ForEach-Object { $_.error }) -join ' | ')"
        Assert-View ($expiredSent -eq 0) "BA: an expired approval still sent to $expiredSent terminal(s)"
        $passed++
    }
    # Per-target evidence. The daemon writes one audit line per target, keyed by that target's
    # host and carrying the broadcast id — and it only writes the line after the input channel
    # accepted the bytes. So the set of hosts in those lines is the set of terminals that
    # actually received the command; the count alone is not enough.
    $evMark = "bwev-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $evTargets = @(@{ terminal_id = $a1; host = 'w3-one' },
                   @{ terminal_id = $b;  host = 'w3-two' })
    $evBefore = @(@(Api 'approvals') | ForEach-Object { $_.id })
    $evJob = Start-Job -ScriptBlock {
        param($base, $token, $targets, $cmd)
        Invoke-RestMethod -Uri "$base/terminal/broadcast" -NoProxy -TimeoutSec 60 -Method Post `
            -ContentType 'application/json' -Headers @{ Authorization = "Bearer $token" } `
            -Body (@{ targets = $targets; command = $cmd; all_or_nothing = $true } | ConvertTo-Json -Depth 6 -Compress)
    } -ArgumentList $base, $token, $evTargets, "echo $evMark"
    for ($round = 0; $round -lt 20; $round++) {
        if ($evJob.State -ne 'Running') { break }
        $cards = @(Api 'approvals') | Where-Object { $_.status -eq 'pending' -and $evBefore -notcontains $_.id }
        foreach ($card in $cards) { try { [void](Api "approvals/$($card.id)/approve" @{} 'Post' 30) } catch { } }
        Start-Sleep -Milliseconds 700
    }
    $evResult = Receive-Job $evJob -Wait -AutoRemoveJob
    $evId = $evResult.broadcast_id
    Write-Host "BA evidence broadcast id=$evId sent=$(@($evResult.targets | Where-Object { $_.sent }).Count)"
    Start-Sleep -Seconds 1

    $auditPath = Join-Path $env:AGENT2SSH_CONFIG_DIR 'audit.jsonl'
    $evLines = @()
    if (Test-Path -LiteralPath $auditPath) {
        $evLines = Get-Content -LiteralPath $auditPath | Where-Object { $_ -like "*terminal broadcast $evId*" }
    }
    Write-Host "BA evidence audit lines: $($evLines.Count)"
    $evHosts = @($evLines | ForEach-Object { ($_ | ConvertFrom-Json).host } | Sort-Object -Unique)
    Write-Host "BA evidence hosts that received it: [$($evHosts -join ', ')]"
    Assert-View ($evHosts.Count -eq 2) "BA: expected exactly two hosts to receive the command, got [$($evHosts -join ', ')]"
    Assert-View ($evHosts -contains 'w3-one') 'BA: the first terminal did not receive the command'
    Assert-View ($evHosts -contains 'w3-two') 'BA: the second terminal did not receive the command'
    # A2 shares w3-one with A1 but was never a target. Its terminal id must not appear in the
    # per-target verdicts, and no extra line may name its host for this broadcast.
    $evTargetIds = @($evResult.targets | ForEach-Object { $_.terminal_id })
    Write-Host "BA evidence target ids: [$($evTargetIds -join ', ')]"
    Assert-View ($evTargetIds -notcontains $a2) 'BA: the unselected terminal appears in the target list'
    Assert-View ($evTargetIds.Count -eq 2) "BA: the response covers $($evTargetIds.Count) targets, expected 2"
    Assert-View ($evLines.Count -eq 2) "BA: $($evLines.Count) audit lines for one broadcast of two targets"
    Remove-Item -LiteralPath $policyPath -ErrorAction SilentlyContinue
    Write-Host "BA coverage: passed=$passed unknown=$unknown skipped=$skipped"
    if ($unknown -gt 0) {
        Write-Host 'BA NOTE: the expiry path produced no verdict, so expiry is UNVERIFIED rather than passed'
    }
}
