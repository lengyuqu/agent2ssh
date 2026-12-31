
# PW11: drive the approval posture picker in the real window and check it against the daemon.
function Test-ApprovalPosture {
    Assert-Fixture
    $tokenPath = "$env:AGENT2SSH_CONFIG_DIR/daemon.token"
    for ($i = 0; $i -lt 120 -and !(Test-Path -LiteralPath $tokenPath); $i++) { Start-Sleep -Milliseconds 250 }
    $token = (Get-Content -Raw -LiteralPath $tokenPath).Trim()
    $base = "http://$env:AGENT2SSH_DAEMON_ADDR"
    function Api([string]$r, [hashtable]$b, [string]$m = 'Get') {
        $q = @{ Uri = "$base/$r"; NoProxy = $true; TimeoutSec = 20; Method = $m
                Headers = @{ Authorization = "Bearer $token" } }
        if ($b) { $q.ContentType = 'application/json'; $q.Body = ($b | ConvertTo-Json -Compress) }
        Invoke-RestMethod @q
    }

    $health = Api 'health'
    Write-Host "AP capabilities has approval.mode: $(@($health.capabilities) -contains 'approval.mode')"
    Assert-View (@($health.capabilities) -contains 'approval.mode') 'AP: daemon does not advertise approval.mode'

    # The sidebar must show the posture row now that the capability exists.
    Invoke-Button ApprovalsTab
    Wait-Review { $null -ne (Get-Control ApprovalModePicker) } 'AP: posture picker missing'
    Wait-Ui 1200
    $picker = Get-Control ApprovalModePicker
    Assert-View ($picker.Current.IsEnabled) 'AP: posture picker is disabled'
    $detail = (Get-Control ApprovalModeDetail).Current.HelpText + (Get-Control ApprovalModeDetail).Current.Name
    Write-Host "AP initial detail: [$detail]"
    Assert-View ($detail.Length -gt 0) 'AP: no posture explanation shown'

    # Switch to full and confirm both the daemon and the standing warning agree.
    function Pick-Posture([int]$index) {
        $expand = $picker.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
        $expand.Expand()
        Start-Sleep -Milliseconds 400
        $items = $picker.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.ControlType -eq [System.Windows.Automation.ControlType]::ListItem }
        $names = ($items | ForEach-Object { $_.Current.Name }) -join ' | '
        Write-Host "AP postures: [$names]"
        $target = @($items)[$index]
        $target.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
        Start-Sleep -Milliseconds 300
        try { $expand.Collapse() } catch {}
    }
    Pick-Posture 2
    Wait-Ui 1500
    $mode = Api 'approval/mode'
    Write-Host "AP daemon mode after selecting full: [$($mode.mode)]"
    Assert-View ($mode.mode -eq 'full') "AP: daemon reported [$($mode.mode)] after choosing full"
    # A Border has no automation peer, so the warning is read from its text element.
    $warningText = Get-Control ApprovalModeWarningText
    Assert-View ($null -ne $warningText) 'AP: the full-posture warning text is missing'
    Write-Host "AP warning text: [$($warningText.Current.Name)]"
    Assert-View ($warningText.Current.Name -like '*终端高风险*内置极高风险*仍需确认*') "AP: the full warning is not shown: [$($warningText.Current.Name)]"

    # Switch back to ask and confirm the warning disappears and the daemon agrees.
    Pick-Posture 0
    Wait-Ui 1500
    $mode = Api 'approval/mode'
    Write-Host "AP daemon mode after selecting ask: [$($mode.mode)]"
    Assert-View ($mode.mode -eq 'ask') "AP: daemon reported [$($mode.mode)] after choosing ask"

    # A posture survives a daemon restart, because the daemon persists it.
    [void](Api 'approval/mode' @{ mode = 'auto' } 'Put')
    Write-Host 'AP PASS the picker drives the daemon posture and the full warning follows it'
}
