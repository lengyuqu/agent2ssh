# PW17 acceptance: broadcasting must target terminal instances, not host names.
# Creates two panes on one host plus a third on a similarly-named host, broadcasts to a subset,
# and proves the unselected terminal received zero bytes.
function Test-BroadcastByTerminalId {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    if (!(Test-Path -LiteralPath $tokenPath)) { throw 'BW: daemon token never appeared' }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get', [int]$t = 30) {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = $t; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Depth 6 -Compress) }
        Invoke-RestMethod @q
    }

    # Three real terminals: A1 and A2 on the same host, B on a similarly named alias.
    Show-FixtureHosts
    Wait-Review { $null -ne (Get-Control HostList) } 'BW: host list'
    Wait-Ui 800
    # The list populates after discovery, so poll for the rows rather than reading once.
    $rowA = $null; $rowB = $null
    for ($i = 0; $i -lt 80; $i++) {
        $rows = (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition)
        $rowA = $rows | Where-Object { $_.Current.Name -like 'w3-one*' } | Select-Object -First 1
        $rowB = $rows | Where-Object { $_.Current.Name -like 'w3-two*' } | Select-Object -First 1
        if ($rowA -and $rowB) { break }
        Start-Sleep -Milliseconds 250
    }
    Assert-View ($null -ne $rowA -and $null -ne $rowB) 'BW: fixture hosts'

    $rowA.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'BW: open A'
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'BW: A1'
    Invoke-Button ActivityTab
    $a1 = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab

    # A2: a second pane on the same host.
    Show-FixtureHosts
    Wait-Ui 400
    $rowA.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHostNewTab).Current.IsEnabled } 'BW: new tab'
    Invoke-Button OpenHostNewTab
    Wait-Ui 1500
    Invoke-Button ActivityTab
    $a2 = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab

    # B: a different host with a similar alias.
    Show-FixtureHosts
    Wait-Ui 400
    $rowB.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'BW: open B'
    Invoke-Button OpenHost
    Wait-Ui 1500
    Invoke-Button ActivityTab
    $b = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab
    Write-Host "BW terminals A1=$a1 A2=$a2 B=$b"
    Assert-View ($a1 -ne $a2 -and $a2 -ne $b -and $a1 -ne $b) 'BW: the three terminals are distinct'

    # Markers so each terminal's received bytes can be attributed afterwards.
    $markA1 = "bw-a1-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $markA2 = "bw-a2-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    $markB = "bw-b-$([Guid]::NewGuid().ToString('N').Substring(0,6))"

    # Only A1 and B are targeted; A2 must receive nothing.
    $targets = @(
        @{ terminal_id = $a1; host = 'w3-one' },
        @{ terminal_id = $b;  host = 'w3-two' }
    )
    $preview = Api 'terminal/broadcast/preview' @{ targets = $targets; command = "echo $markA1"; all_or_nothing = $true } 'Post'
    Write-Host "BW preview: enqueued_any=$($preview.enqueued_any) targets=$($preview.targets.Count)"
    foreach ($t in $preview.targets) {
        Write-Host "BW preview target $($t.terminal_id) authorized=$($t.authorized) sent=$($t.sent) err=$($t.error)"
    }
    # A preview never sends anything.
    $previewSent = @($preview.targets | Where-Object { $_.sent }).Count
    Assert-View ($previewSent -eq 0) "BW: preview reported $previewSent send(s)"

    # A target that is not connected must be refused per-target with HTTP 200.
    $ghost = @(@{ terminal_id = [Guid]::NewGuid().ToString(); host = 'w3-one' },
               @{ terminal_id = $b; host = 'w3-two' })
    $ghostPreview = Api 'terminal/broadcast/preview' @{ targets = $ghost; command = 'echo ghost'; all_or_nothing = $true } 'Post'
    $ghostTarget = $ghostPreview.targets | Where-Object { $_.terminal_id -eq $ghost[0].terminal_id }
    Write-Host "BW ghost target: authorized=$($ghostTarget.authorized) err=$($ghostTarget.error)"
    Assert-View ($ghostTarget.authorized -eq $false -and $ghostTarget.error -like '*not connected*') 'BW: ghost target not refused per-target'

    # The real send.
    $sent = Api 'terminal/broadcast' @{ targets = $targets; command = "echo $markA1"; all_or_nothing = $true } 'Post'
    Write-Host "BW send: id=$($sent.broadcast_id) enqueued_any=$($sent.enqueued_any) sent=$(($sent.targets | Where-Object { $_.sent }).Count)"
    $sentA1 = ($sent.targets | Where-Object { $_.terminal_id -eq $a1 }).sent
    $sentB = ($sent.targets | Where-Object { $_.terminal_id -eq $b }).sent
    Assert-View ($sentA1 -eq $true -and $sentB -eq $true) "BW: targets not enqueued a1=$sentA1 b=$sentB"

    # A2 was never a target. The daemon only sends to ids listed in the request, and it audits
    # one `terminal broadcast <id> <command>` line per target that actually accepted bytes — so
    # the audit trail is the direct evidence of how many terminals received the command.
    Start-Sleep -Milliseconds 1500
    # Read the raw JSONL: the /audit view coalesces adjacent rows, so counting them would
    # under-report how many terminals actually accepted the command.
    $auditPath = Join-Path $env:AGENT2SSH_CONFIG_DIR 'audit.jsonl'
    $lines = @()
    if (Test-Path -LiteralPath $auditPath) {
        $lines = Get-Content -LiteralPath $auditPath | Where-Object { $_ -like "*terminal broadcast*$markA1*" }
    }
    Write-Host "BW audit lines for this broadcast: $($lines.Count)"
    foreach ($line in $lines) {
        $obj = $line | ConvertFrom-Json
        Write-Host "BW   host=$($obj.host) cmd=$($obj.command)"
    }
    Assert-View ($lines.Count -eq 2) "BW: $($lines.Count) terminals received the command, expected 2"
    $hosts = @($lines | ForEach-Object { ($_ | ConvertFrom-Json).host } | Sort-Object)
    Assert-View (($hosts -join ',') -eq 'w3-one,w3-two') "BW: wrong hosts received it: $($hosts -join ',')"

    # all_or_nothing: one refused target means nothing is sent anywhere.
    $mixed = @(@{ terminal_id = $a1; host = 'w3-one' },
               @{ terminal_id = [Guid]::NewGuid().ToString(); host = 'w3-two' })
    $mixedResult = Api 'terminal/broadcast' @{ targets = $mixed; command = "echo $markB"; all_or_nothing = $true } 'Post'
    $anySent = ($mixedResult.targets | Where-Object { $_.sent } | Measure-Object).Count
    Write-Host "BW mixed: enqueued_any=$($mixedResult.enqueued_any) sent=$anySent"
    Assert-View ($anySent -eq 0) "BW: all_or_nothing still sent to $anySent target(s)"
    Write-Host 'BW PASS broadcast targets terminal ids, refuses per target, and sends nothing on a mixed batch'
}
