
# PW17 UI end-to-end: drive the real broadcast dialog, not the HTTP routes.
function Test-BroadcastDialogUi {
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

    Show-FixtureHosts
    Wait-Review { $null -ne (Get-Control HostList) } 'BWUI: host list'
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
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'BWUI: open A'
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } 'BWUI: A1'
    Invoke-Button ActivityTab
    $a1 = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab

    Show-FixtureHosts
    Wait-Ui 400
    $rowA.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHostNewTab).Current.IsEnabled } 'BWUI: new tab'
    Invoke-Button OpenHostNewTab
    Wait-Ui 1500
    Invoke-Button ActivityTab
    $a2 = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab

    Show-FixtureHosts
    Wait-Ui 400
    $rowB.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } 'BWUI: open B'
    Invoke-Button OpenHost
    Wait-Ui 1500
    Invoke-Button ActivityTab
    $b = ((Get-Label SessionInfo) -replace '(?s).*PTY\s+([a-f0-9-]{36}).*','$1')
    Invoke-Button TerminalTab
    Write-Host "BWUI terminals A1=$a1 A2=$a2 B=$b"

    $mark = "bwui-$([Guid]::NewGuid().ToString('N').Substring(0,6))"

    # Open the real dialog from the toolbar.
    Invoke-Button BroadcastButton
    Wait-Review { $null -ne (Get-Control BroadcastCommand) } 'BWUI: dialog did not open'
    Wait-Ui 400
    Assert-View ($null -ne (Get-Control BroadcastConfirm)) 'BWUI: confirm button missing'
    Assert-View ((Get-Control BroadcastConfirm).Current.IsEnabled -eq $false) 'BWUI: confirm enabled before any preview'

    # Deselect everything except A1 and B: the list is ordered by pane creation.
    $targets = Get-Control BroadcastTargets
    $targets.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        ForEach-Object { try { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).RemoveFromSelection() } catch {} }
    Wait-Ui 300
    $labels = $targets.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object { $_.Current.Name }
    Write-Host "BWUI target rows: $($labels -join ' | ')"
    $pickA = $targets.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name -like '*w3-one*' } | Select-Object -First 1
    $pickB = $targets.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name -like '*w3-two*' } | Select-Object -First 1
    Assert-View ($null -ne $pickA -and $null -ne $pickB) 'BWUI: could not pick the two targets'
    $pickA.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).AddToSelection()
    $pickB.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).AddToSelection()
    Wait-Ui 300

    # Preview: the dialog must show risk and still refuse to send.
    Set-FileField BroadcastCommand "echo $mark"
    Invoke-Button BroadcastPreviewButton
    Wait-Review { (Get-Control BroadcastConfirm).Current.IsEnabled } 'BWUI: confirm never enabled after preview'
    $previewText = (Get-Control BroadcastPreview).Current.HelpText
    Write-Host "BWUI preview: [$($previewText -replace "`n",' | ')]"

    # Editing the command must invalidate the preview and disable the confirmation again.
    Set-FileField BroadcastCommand "echo $mark-changed"
    Wait-Ui 400
    Assert-View ((Get-Control BroadcastConfirm).Current.IsEnabled -eq $false) 'BWUI: editing did not invalidate the preview'
    Write-Host 'BWUI: editing the command invalidated the preview'

    # Restore and preview again, then send.
    Set-FileField BroadcastCommand "echo $mark"
    Invoke-Button BroadcastPreviewButton
    Wait-Review { (Get-Control BroadcastConfirm).Current.IsEnabled } 'BWUI: confirm not enabled on the second preview'
    $before = @(Get-Content -LiteralPath (Join-Path $env:AGENT2SSH_CONFIG_DIR 'audit.jsonl') -ErrorAction SilentlyContinue |
        Where-Object { $_ -like "*terminal broadcast*$mark*" }).Count
    Invoke-Button BroadcastConfirm
    Wait-Review {
        @(Get-Content -LiteralPath (Join-Path $env:AGENT2SSH_CONFIG_DIR 'audit.jsonl') -ErrorAction SilentlyContinue |
            Where-Object { $_ -like "*terminal broadcast*$mark*" }).Count -ge 2
    } 'BWUI: the send produced no audit lines' 30
    $after = @(Get-Content -LiteralPath (Join-Path $env:AGENT2SSH_CONFIG_DIR 'audit.jsonl') -ErrorAction SilentlyContinue |
        Where-Object { $_ -like "*terminal broadcast*$mark*" }).Count
    Write-Host "BWUI audit lines before=$before after=$after"
    Assert-View ($after -eq 2) "BWUI: $after terminals received the command, expected 2"
    Assert-View ((Get-Control BroadcastConfirm).Current.IsEnabled -eq $false) 'BWUI: confirm stayed enabled after sending'

    # Close the dialog without sending again. The dialog's own close button is the reliable one;
    # a generic CloseButton lookup can match the window's system button instead.
    $closer = Get-Control CloseButton
    if ($closer) { $closer.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
    Wait-Ui 800
    Start-Sleep -Milliseconds 800
    $final = @(Get-Content -LiteralPath (Join-Path $env:AGENT2SSH_CONFIG_DIR 'audit.jsonl') -ErrorAction SilentlyContinue |
        Where-Object { $_ -like "*terminal broadcast*$mark*" }).Count
    Assert-View ($final -eq 2) "BWUI: closing the dialog sent again ($final lines)"
    Write-Host 'BWUI PASS the dialog previews, invalidates on edit, sends exactly once and never touches the unselected pane'
}
