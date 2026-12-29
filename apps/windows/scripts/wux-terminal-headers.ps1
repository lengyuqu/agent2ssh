# WUX-04 coverage within the isolated -Splits fixture.
function Get-VisibleTerminalTitle([string]$id) {
    $element = Get-Control $id
    if ($element -and !$element.Current.IsOffscreen -and $element.Current.BoundingRectangle.Height -gt 0) {
        return $element.Current.BoundingRectangle
    }
}

function Set-WuxTerminalHeaders([string]$modeId, [bool]$visible) {
    Invoke-Button LayoutButton
    (Get-Control $modeId).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 350
    $toggle = (Get-Control RegionHeaders).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if (($toggle.Current.ToggleState -eq [System.Windows.Automation.ToggleState]::On) -ne $visible) {
        $toggle.Toggle()
        Wait-Ui 350
    }
    Invoke-Button LayoutDone
}

function Test-WuxSingleTerminalHeader([string]$ptyId) {
    $shell = $null
    $compactCanvas = $null
    $compactRows = 0
    foreach ($modeId in @('LayoutStandard', 'LayoutCompact', 'LayoutFocus')) {
        $shown = $modeId -ne 'LayoutFocus'
        Set-WuxTerminalHeaders $modeId $shown
        $canvas = Pane-Rectangle 1
        $title = Get-VisibleTerminalTitle SinglePaneTitle
        if ($shown -and (!$title -or $title.Bottom -gt $canvas.Top)) {
            throw "$modeId single title overlaps the terminal or is missing: $title / $canvas"
        }
        if (!$shown -and $title) { throw "$modeId unexpectedly shows the terminal title" }
        if ((Read-PtyId 'w3-one') -ne $ptyId) { throw "$modeId replaced the original PTY" }
        # Read-PtyId opens Activity. Restore the terminal through the title menu if the rail is collapsed.
        if (Get-Control TerminalTab) { Invoke-Button TerminalTab }
        else { Invoke-Button TopMenuNav; Invoke-Button MenuTerminal }

        $marker = "wux-size-$modeId"
        if ($modeId -eq 'LayoutStandard') { Check-PaneSize 'w3-one' $marker }
        else { Send-PtyLine "stty size > $marker" }
        Send-PtyLine ('echo $$ > wux-pid-' + $modeId)
        $pidProbe = Fixture-Request 'exec' @{ host = 'w3-one'; command = "cat wux-pid-$modeId" }
        $shellPid = $pidProbe.stdout.Trim()
        if ($pidProbe.exit_code -ne 0 -or $shellPid -notmatch '^\d+$' -or ($shell -and $shellPid -ne $shell)) {
            throw "$modeId did not preserve the original shell"
        }
        $shell = $shellPid
        $sizeProbe = Fixture-Request 'exec' @{ host = 'w3-one'; command = "cat $marker" }
        if ($sizeProbe.exit_code -ne 0 -or $sizeProbe.stdout.Trim() -notmatch '^(\d+)\s+\d+$') {
            throw "$modeId did not report remote stty size"
        }
        $rows = [int]$Matches[1]
        if ($modeId -eq 'LayoutCompact') {
            $compactCanvas = $canvas
            $compactRows = $rows
        }
        if ($modeId -eq 'LayoutFocus' -and ($canvas.Height -le $compactCanvas.Height -or $rows -le $compactRows)) {
            throw "Focus did not grow the canvas and remote PTY: $compactCanvas / $canvas, rows $compactRows / $rows"
        }
    }

    Set-WuxTerminalHeaders LayoutStandard $true
    $withHeader = Pane-Rectangle 1
    Set-WuxTerminalHeaders LayoutStandard $false
    $withoutHeader = Pane-Rectangle 1
    if ((Get-VisibleTerminalTitle SinglePaneTitle) -or $withoutHeader.Top -ge $withHeader.Top -or
        $withoutHeader.Height -le $withHeader.Height) {
        throw "Hiding the single title did not return space: $withHeader / $withoutHeader"
    }
    Check-PaneSize 'w3-one' 'wux-size-header-off'
    Set-WuxTerminalHeaders LayoutStandard $true
    Write-Host 'PASS WUX-04/WUX-16 single title bounds, unchanged PTY and shell, focus adds actual remote rows'
}

function Assert-WuxSplitTerminalHeaders([int[]]$panes) {
    if (Get-VisibleTerminalTitle SinglePaneTitle) { throw 'A single-pane title still occupies space after splitting' }
    foreach ($pane in $panes) {
        $canvas = Pane-Rectangle $pane
        $title = Get-VisibleTerminalTitle "TerminalPaneSelect$pane"
        if (!$title -or $title.Bottom -gt $canvas.Top) {
            throw "Pane $pane title overlaps the terminal or is missing: $title / $canvas"
        }
    }
    Write-Host "PASS WUX-04 independent split title bounds: $($panes -join ', ')"
}
