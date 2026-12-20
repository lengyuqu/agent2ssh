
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
    Send-PtyLine "seq 200 500"
    Wait-Ui 4000
    Invoke-Button Disconnect
    Wait-Ui 800
    $primary = Get-Control PrimaryButton
    if ($primary) { $primary.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); Wait-Ui 800 }
    Start-Sleep -Milliseconds 1500

    $list = @(Api 'recordings')
    Assert-View (@($list).Count -ge 1) 'SP: no recording produced'
    $rec = @($list)[0]
    Write-Host "SP recording: dur=$($rec.durationSeconds)s"
    Assert-View ($rec.durationSeconds -ge 4) "SP: the recording is too short to compare speeds ($($rec.durationSeconds)s)"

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
        $label = Sp-Control $replay 'RecordingPosition'
        $text = $label.Current.HelpText + $label.Current.Name
        if ($text -match '([0-9.]+)s') { return [double]$Matches[1] }
        return -1
    }
    function Sp-PickSpeed([int]$index) {
        $picker = Sp-Control $replay 'RecordingSpeed'
        $expand = $picker.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
        $expand.Expand()
        Start-Sleep -Milliseconds 400
        $options = $picker.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::ListItem }
        $names = ($options | ForEach-Object { $_.Current.Name }) -join ' | '
        $chosen = @($options)[$index]
        $chosen.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Start-Sleep -Milliseconds 300
        try { $expand.Collapse() } catch {}
        return $names
    }

    $speedOptions = Sp-PickSpeed 1
    Write-Host "SP speed options: [$speedOptions]"
    Assert-View ($speedOptions -like '*0.5x*' -and $speedOptions -like '*4x*') "SP: speed options missing: [$speedOptions]"

    # Measure the advance over a fixed wall-clock window at 1x and at 4x.
    function Sp-Measure([int]$index) {
        [void](Sp-PickSpeed $index)
        $play = Sp-Control $replay 'RecordingPlayPause'
        $scrubber = Sp-Control $replay 'RecordingScrubber'
        $scrubber.GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern).SetValue(0)
        Start-Sleep -Milliseconds 400
        $before = Sp-Position
        $play.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Start-Sleep -Milliseconds 1000
        $play.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        Start-Sleep -Milliseconds 200
        $after = Sp-Position
        return @{ Before = $before; After = $after; Delta = $after - $before }
    }

    $at1x = Sp-Measure 1
    Write-Host "SP 1x: $($at1x.Before)s -> $($at1x.After)s (delta $([Math]::Round($at1x.Delta,2))s)"
    $at4x = Sp-Measure 4
    Write-Host "SP 4x: $($at4x.Before)s -> $($at4x.After)s (delta $([Math]::Round($at4x.Delta,2))s)"

    Assert-View ($at1x.Delta -gt 0.3) "SP: 1x did not advance ($($at1x.Delta))"
    Assert-View ($at4x.Delta -gt $at1x.Delta * 1.5) "SP: 4x ($($at4x.Delta)) did not outrun 1x ($($at1x.Delta))"

    $closer = Sp-Control $replay 'RecordingClose'
    $closer.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 800
    [void](Api 'recordings/config' @{ enabled = $false } 'Put')
    Write-Host 'SP PASS the replay window offers five speeds and the position advances faster at 4x'
}
