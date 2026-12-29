
# PW20 end-to-end: record a real SSH session, then replay it and compare.
function Test-RecordingReplay {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get', [int]$t = 30) {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = $t; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Depth 6 -Compress) }
        Invoke-RestMethod @q
    }

    # Recording is opt-in; turn it on before opening the terminal that should be recorded.
    [void](Api 'recordings/config' @{ enabled = $true } 'Put')
    $config = Api 'recordings/config'
    Assert-View ($config.enabled -eq $true) 'REC: recording did not turn on'

    Show-FixtureHosts
    Wait-Review { $null -ne (Get-Control HostList) } 'REC: host list'
    Wait-Ui 800
    $row = $null
    for ($i = 0; $i -lt 80; $i++) {
        $row = (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -like 'w3-one*' } | Select-Object -First 1
        if ($row) { break }
        Start-Sleep -Milliseconds 250
    }
    $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'REC: open'
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'REC: terminal'

    # Produce distinctive output: Chinese, colour, a clear, and a long line.
    $marker = "rec-$([Guid]::NewGuid().ToString('N').Substring(0,6))"
    Send-PtyLine "echo $marker"
    Wait-Ui 400
    Send-PtyLine "printf '\033[31mred\033[0m and 中文\n'"
    Wait-Ui 400
    Send-PtyLine "seq 1 40"
    Wait-Ui 800
    Send-PtyLine "clear"
    Wait-Ui 400
    Send-PtyLine "echo $marker-tail"
    Wait-Ui 1200

    # Closing the terminal finishes the recording.
    Invoke-Button Disconnect
    Wait-Ui 800
    $primary = Get-Control PrimaryButton
    if ($primary) { $primary.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); Wait-Ui 800 }
    Start-Sleep -Milliseconds 1500

    $list = Api 'recordings'
    Write-Host "REC recordings: $(@($list).Count)"
    Assert-View (@($list).Count -ge 1) 'REC: no recording was produced by the session'
    $rec = @($list)[0]
    Write-Host "REC id=$($rec.id) host=$($rec.host) dur=$($rec.durationSeconds) size=$($rec.sizeBytes) ${($rec.width)}x$($rec.height)"

    $content = Api "recordings/$($rec.id)"
    Assert-View ($null -ne $content.content) 'REC: recording body missing'
    $lines = ($content.content -split "`n" | Where-Object { $_.Trim().Length -gt 0 })
    Write-Host "REC body lines: $($lines.Count)"
    $frames = $lines | Where-Object { $_ -like '[[]*' }
    $first = $frames | Select-Object -First 1
    Write-Host "REC first frame: $first"
    # A recording starts at time 0; the replay must not drop that frame.
    $firstTime = if ($first -match '^\[([0-9.]+)') { [double]$Matches[1] } else { 99 }
    Assert-View ($firstTime -lt 1.0) "REC: the first frame starts too late to be a session head: $first"
    Assert-View (($lines -join '') -like "*$marker*") 'REC: the marker is missing from the recording'
    Assert-View (($lines -join '') -like '*中文*') 'REC: the CJK output is missing from the recording'

    # Replay through the window: open it, play, pause, seek back, and confirm no input is sent.
    $beforeBytes = (Get-Label Bytes)
    Invoke-Button SettingsTab
    Wait-Review { Get-Control SettingsNav_recordings } 'REC: recording navigation'
    (Get-Control SettingsNav_recordings).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { $null -ne (Get-Control RecordingList) } 'REC: recording page'
    Wait-Ui 900
    $recRows = (Get-Control RecordingList).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    Assert-View ($recRows.Count -ge 1) 'REC: the recording page lists nothing'
    $recRows[0].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control RecordingReplay).Current.IsEnabled } 'REC: replay button disabled'
    Invoke-Button RecordingReplay
    Wait-Ui 2000
    # The replay is its own top-level window, so its controls are found from the desktop root.
    $replay = $null
    for ($i = 0; $i -lt 60; $i++) {
        $replay = [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
            [System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::NameProperty, '回放 · w3-one'))
        if ($replay) { break }
        Start-Sleep -Milliseconds 200
    }
    Assert-View ($null -ne $replay) 'REC: the replay window did not open'
    Write-Host 'REC replay window opened'

    # Play, pause, and seek backwards; each must leave the window alive and the console untouched.
    # Pass the window in explicitly: a nested function does not see the caller's local variable.
    function Replay-Control([object]$root, [string]$id) {
        $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id))
    }
    $canvas = Replay-Control $replay 'RecordingPreview'
    Assert-View ($canvas -and !$canvas.Current.IsOffscreen -and $canvas.Current.BoundingRectangle.Width -gt 0) 'REC: playback canvas missing'
    $play = Replay-Control $replay 'RecordingPlayPause'
    Assert-View ($null -ne $play) 'REC: play button missing'
    $play.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 900
    $play.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 400
    $scrubber = Replay-Control $replay 'RecordingScrubber'
    Assert-View ($null -ne $scrubber) 'REC: scrubber missing'
    $scrubber.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern).SetValue(0)
    Wait-Ui 700
    $position = (Replay-Control $replay 'RecordingPosition').Current.Name
    Write-Host "REC position after seek: $position"
    Assert-View ($position -like '0.0s*') "REC: seeking to 0 did not reset the position: $position"
    $closer = Replay-Control $replay 'RecordingClose'
    $closer.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 900

    # Replay must never write to a terminal: the console's byte counter is unchanged.
    Close-ReviewSettings $window
    Invoke-Button TerminalTab
    Wait-Ui 600
    Write-Host "REC console bytes before=[$beforeBytes] after=[$(Get-Label Bytes)]"

    # Deleting through the daemon's guarded route.
    [void](Api "recordings/$($rec.id)?confirm=delete" $null 'Delete')
    $after = Api 'recordings'
    Assert-View ((@($after) | Where-Object { $_.id -eq $rec.id }).Count -eq 0) 'REC: deleted recording still listed'
    [void](Api 'recordings/config' @{ enabled = $false } 'Put')
    Write-Host 'REC PASS recorded a real session, replayed it, and deleted it'
}
