# Uses test-view.ps1's process-bound UIA helpers and isolated test-local-shell.ps1 lock.
function Find-EnvironmentRow([string]$target) {
    $list = Get-Control TerminalEnvironmentList
    $scroll = $null
    $canScroll = $list.TryGetCurrentPattern([Windows.Automation.ScrollPattern]::Pattern, [ref]$scroll) -and
        $scroll.Current.VerticallyScrollable
    foreach ($percent in 0,25,50,75,100) {
        if ($canScroll) {
            $scroll.SetScrollPercent([Windows.Automation.ScrollPattern]::NoScroll, $percent)
            Wait-Ui 120
        }
        $node = Get-Control "TerminalEnvironment-$target"
        if ($node) { return $node }
        if (!$canScroll) { break }
    }
    throw "Missing environment $target / $(Get-Label TerminalEnvironmentNotice)"
}

function Open-NamedEnvironment([string]$target, [int]$number) {
    Show-FixtureHosts
    Invoke-Button LocalShellEnvironmentButton
    Wait-Review { (Get-Control RefreshTerminalEnvironments).Current.IsEnabled -and
        (Get-Label TerminalEnvironmentNotice) -like '*命令在本机运行*' } 'Environment catalog did not load'
    if ($target -eq 'local:alpha') {
        Assert-View (!(Find-EnvironmentRow 'local:broken').Current.IsEnabled) 'Invalid working directory selectable'
    }
    $row = Find-EnvironmentRow $target
    Assert-View $row.Current.IsEnabled "Disabled $target"
    $row.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Invoke-Button PrimaryButton
    Wait-Review { (Get-Label "TerminalSessionTab$number") -like "*$target*" -and
        (Get-Label Bytes) -like '*命令在本机运行*' } "Named terminal $target was not ready" 30
    Write-Host "PASS UI named terminal $target / $(Get-Label "TerminalSessionTab$number")"
}

function Test-NamedEnvironments {
    Assert-View ($identity.capabilities -contains 'terminal.local.environments') 'Missing named local terminal capability'
    $cwd = Join-Path $env:AGENT2SSH_CONFIG_DIR '工作 目录'
    Open-NamedEnvironment 'local:alpha' 2
    Send-PtyLine 'echo %A2S_SLOT% > first.txt'
    Wait-Review { (Test-Path "$cwd/first.txt") -and (Get-Content "$cwd/first.txt" -Raw).Trim() -ceq 'first' } 'First environment'
    Open-NamedEnvironment 'local:beta' 3
    Send-PtyLine 'echo %A2S_SLOT% > second.txt'
    Wait-Review { (Test-Path "$cwd/second.txt") -and (Get-Content "$cwd/second.txt" -Raw).Trim() -ceq 'second' } 'Second environment'
    (Get-Control TerminalSessionTab2).GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui
    Send-PtyLine 'set A2S_SLOT=modified'
    Send-Keys '^+d'
    Wait-Review { (Get-Label TerminalSessionTab2) -like '*local:alpha*2 格*' -and
        (Get-Label Bytes) -like '*命令在本机运行*' } 'Split did not keep the environment' 25
    Wait-Review { (Get-Control Input).Current.IsEnabled -and
        (Get-Control TerminalPaneSelect4) -and @(Get-Content "$cwd/count").Count -eq 2 } 'Split input host did not mount' 20
    Send-PtyLine 'echo %A2S_SLOT% > split.txt'
    Wait-Review { (Test-Path "$cwd/split.txt") -and (Get-Content "$cwd/split.txt" -Raw).Trim() -ceq 'first' } 'New split did not have a fresh environment'
    Assert-View (@(Get-Content "$cwd/count").Count -eq 2) 'Initialization must run once per process'
    Invoke-Button TerminalPaneSelect2
    Wait-Review { (Get-Control Input).Current.IsEnabled } 'Original input host did not return'
    Send-PtyLine 'echo %A2S_SLOT% > preserved.txt'
    Wait-Review { (Test-Path "$cwd/preserved.txt") -and (Get-Content "$cwd/preserved.txt" -Raw).Trim() -ceq 'modified' } 'Original pane state changed'
    Write-Host 'PASS duplicate diagnostic, disabled row, two cmd environments, Unicode cwd and fresh split with original state preserved'
}
