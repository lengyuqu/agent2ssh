
# PW23 lifecycle: the client must leave the shared daemon running after it exits.
function Test-DiagnosticsLifecycle {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r) {
        Invoke-RestMethod -Uri "$base/$r" -NoProxy -TimeoutSec 20 -Headers @{ Authorization = "Bearer $token" }
    }
    $healthBefore = Api 'health'
    Write-Host "DG before: pid=$($healthBefore.pid) version=$($healthBefore.version) caps=$($healthBefore.capabilities.Count)"

    # The diagnostics page must show the daemon's own numbers, not a copy.
    Invoke-Button ManagementTab
    Wait-Review { $null -ne (Get-Control ManagementTabs) } 'DG: management'
    $items = (Get-Control ManagementTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    ($items | Where-Object { $_.Current.Name -like '*诊断*' } | Select-Object -First 1).
        GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 1600
    $pane = Get-Control DiagnosticsPane
    Assert-View ($null -ne $pane) 'DG: diagnostics pane missing'
    $text = ($pane.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition) |
        ForEach-Object { "$($_.Current.Name)$($_.Current.HelpText)" }) -join ' '
    Write-Host "DG pane text: $($text.Substring(0, [Math]::Min(260, $text.Length)))"
    Assert-View ($text -like "*$($healthBefore.pid)*") "DG: the page does not show daemon pid $($healthBefore.pid)"
    Assert-View ($text -like '*服务健康*' -or $text -like '*健康*') 'DG: health state not shown'
    # The page must offer start and rediscover, never a stop for a shared daemon.
    Assert-View ($null -ne (Get-Control StartDaemon)) 'DG: start control missing'
    Assert-View ($null -eq (Get-Control StopDaemon)) 'DG: a stop control exists for the shared daemon'

    # A log tail is read from the real file.
    $logPath = (Get-Control DiagnosticsLogPath).Current.Name
    Write-Host "DG log path: $logPath"
    Assert-View ($logPath.Length -gt 0) 'DG: log path not shown'
    $logText = (Get-Control DiagnosticsLog).Current.HelpText + (Get-Control DiagnosticsLog).Current.Name
    Assert-View ($logText.Length -gt 0) 'DG: log tail is empty'

    # The help page carries the checklist and the ownership statement.
    $items = (Get-Control ManagementTabs).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    ($items | Where-Object { $_.Current.Name -like '*帮助*' } | Select-Object -First 1).
        GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 900
    $helpPane = Get-Control HelpPane
    $helpText = ($helpPane.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition) |
        ForEach-Object { "$($_.Current.Name)$($_.Current.HelpText)" }) -join ' '
    Write-Host "DG help: $($helpText.Substring(0, [Math]::Min(240, $helpText.Length)))"
    Assert-View ($helpText -like '*共享*' -or $helpText -like '*不会停止*') 'DG: the ownership statement is missing'

    # Closing the window must not stop the daemon.
    $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close()
    Start-Sleep -Milliseconds 2500
    $healthAfter = Api 'health'
    Write-Host "DG after: pid=$($healthAfter.pid)"
    Assert-View ($healthAfter.pid -eq $healthBefore.pid) "DG: the daemon pid changed after the client exited ($($healthBefore.pid) -> $($healthAfter.pid))"
    Assert-View ($healthAfter.ok -eq $true) 'DG: the daemon is no longer healthy after the client exited'
    Write-Host 'DG PASS the client shows real daemon state and leaves the shared daemon running'
}
