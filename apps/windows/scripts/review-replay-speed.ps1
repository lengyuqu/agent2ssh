
# PW20 speed: drive the real replay window and confirm the rate changes the position advance.
function Test-ReplaySpeed {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get') {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = 30; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Depth 6 -Compress) }
        Invoke-RestMethod @q
    }

    [void](Api 'recordings/config' @{ enabled = $true } 'Put')
    Show-FixtureHosts
    Wait-Review { $null -ne (Get-Control HostList) } 'SP: host list'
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
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'SP: open'
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'SP: terminal'
    Send-PtyLine "seq 1 200"
    Wait-Ui 4000
    Send-PtyLine "seq 200 600"
    Wait-Ui 5000
    Send-PtyLine "seq 600 1000"
    Wait-Ui 5000
    Invoke-Button Disconnect
    Wait-Ui 800
    $primary = Get-Control PrimaryButton
    if ($primary) { $primary.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); Wait-Ui 800 }
    Start-Sleep -Milliseconds 1500

    $list = @(Api 'recordings')
    Assert-View (@($list).Count -ge 1) 'SP: no recording produced'
    $rec = @($list)[0]
    Write-Host "SP recording: dur=$($rec.durationSeconds)s"
    # At 4x the 2s window consumes 8s of recording, so anything shorter clamps at the end.
    Assert-View ($rec.durationSeconds -ge 10) "SP: the recording is too short to measure 4x without clamping ($($rec.durationSeconds)s)"

    Invoke-Button ManagementTab
    Wait-Ui 600
    $items = (Get-Control ManagementTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    ($items | Where-Object { $_.Current.Name -like '*录制*' } | Select-Object -First 1).
        GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { $null -ne (Get-Control RecordingList) } 'SP: recording page'
    Wait-Ui 900
    $rows = (Get-Control RecordingList).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    $rows[0].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control RecordingReplay).Current.IsEnabled } 'SP: replay disabled'
    Invoke-Button RecordingReplay
    Wait-Ui 2500

    $replay = $null
    for ($i = 0; $i -lt 60; $i++) {
        $replay = [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
            [System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::NameProperty, '回放 · w3-one'))
        if ($replay) { break }
        Start-Sleep -Milliseconds 200
    }
    Assert-View ($null -ne $replay) 'SP: the replay window did not open'

    function Sp-Control([object]$root, [string]$id) {
        $root.FindFirst([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id))
    }
    function Sp-Position {
        $scrubber = Sp-Control $replay 'RecordingScrubber'
        if ($scrubber) {
            return $scrubber.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern).Current.Value
        }
        $label = Sp-Control $replay 'RecordingPosition'
        $text = $label.Current.HelpText + $label.Current.Name
        if ($text -match '([0-9.]+)s') { return [double]$Matches[1] }
        return -1
    }
    function Sp-PickSpeed([string]$label) {
        $picker = Sp-Control $replay 'RecordingSpeed'
        $expand = $picker.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
        $expand.Expand()
        Start-Sleep -Milliseconds 400
        $options = $picker.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::ListItem }
        $names = ($options | ForEach-Object { $_.Current.Name }) -join ' | '
        $chosen = $options | Where-Object { $_.Current.Name -eq $label } | Select-Object -First 1
        if (-not $chosen) { throw "SP: speed option '$label' not found among [$names]" }
        $chosen.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Start-Sleep -Milliseconds 300
        try { $expand.Collapse() } catch {}
        # Read back what the picker now shows, so a silent selection failure is caught here.
        $shown = ($options | Where-Object {
            $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected
        } | Select-Object -First 1)
        $status = Sp-Control $replay 'RecordingStatus'
        Write-Host "SP picker now: [$($shown.Current.Name)] status=[$($status.Current.Name)]"
        return $names
    }

    $speedOptions = Sp-PickSpeed '1x'
    Write-Host "SP speed options: [$speedOptions]"
    Assert-View ($speedOptions -like '*0.5x*' -and $speedOptions -like '*4x*') "SP: speed options missing: [$speedOptions]"

    # Measure every rate against the same wall-clock window. The recording must be long enough
    # that even 4x does not reach the end, or the delta would be clamped and prove nothing.
    $windowMs = 2000
    $results = @{}
    foreach ($label in '0.5x','1x','1.5x','2x','4x') {
        [void](Sp-PickSpeed $label)
        $play = Sp-Control $replay 'RecordingPlayPause'
        $scrubber = Sp-Control $replay 'RecordingScrubber'
        $scrubber.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern).SetValue(0)
        Start-Sleep -Milliseconds 500
        $before = Sp-Position
        $play.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Start-Sleep -Milliseconds $windowMs
        $play.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Start-Sleep -Milliseconds 300
        $after = Sp-Position
        $results[$label] = $after - $before
        Write-Host "SP $label : delta=$([Math]::Round($after - $before, 2))s over $($windowMs)ms"
    }

    $expected = @{ '0.5x' = 0.5; '1x' = 1.0; '1.5x' = 1.5; '2x' = 2.0; '4x' = 4.0 }
    $wall = $windowMs / 1000.0
    foreach ($label in '0.5x','1x','1.5x','2x','4x') {
        $actual = $results[$label]
        $target = $expected[$label] * $wall
        # The window includes UI scheduling jitter, so require the measured span to land within
        # 40% of the ideal — enough to catch a wrong multiplier, loose enough to survive jitter.
        $low = $target * 0.6
        $high = $target * 1.4
        Write-Host "SP $label : measured=$([Math]::Round($actual,2))s target=$([Math]::Round($target,2))s window=[$([Math]::Round($low,2)), $([Math]::Round($high,2))]"
        Assert-View ($actual -ge $low -and $actual -le $high) "SP: $label advanced $([Math]::Round($actual,2))s, outside [$([Math]::Round($low,2)), $([Math]::Round($high,2))]"
    }
    # Rates must be strictly ordered, which a clamped or stuck playback would break.
    Assert-View ($results['0.5x'] -lt $results['1x']) 'SP: 0.5x did not run slower than 1x'
    Assert-View ($results['1x'] -lt $results['1.5x']) 'SP: 1x did not run slower than 1.5x'
    Assert-View ($results['1.5x'] -lt $results['2x']) 'SP: 1.5x did not run slower than 2x'
    Assert-View ($results['2x'] -lt $results['4x']) 'SP: 2x did not run slower than 4x'

    # Pausing must not advance the timeline.
    [void](Sp-PickSpeed '1x')
    $play = Sp-Control $replay 'RecordingPlayPause'
    $scrubber = Sp-Control $replay 'RecordingScrubber'
    $scrubber.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern).SetValue(0)
    Start-Sleep -Milliseconds 400
    $play.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 800
    $play.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 300
    $atPause = Sp-Position
    Start-Sleep -Milliseconds 1200
    $afterPause = Sp-Position
    Write-Host "SP paused: $([Math]::Round($atPause,2))s -> $([Math]::Round($afterPause,2))s"
    Assert-View ([Math]::Abs($afterPause - $atPause) -lt 0.15) 'SP: the position advanced while paused'

    $closer = Sp-Control $replay 'RecordingClose'
    $closer.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 800
    [void](Api 'recordings/config' @{ enabled = $false } 'Put')
    Write-Host 'SP PASS the replay window offers five speeds and the position advances faster at 4x'
}
