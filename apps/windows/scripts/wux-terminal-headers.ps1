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
        # Read-PtyId opens Activity. Restore the real terminal before typing into its IME host.
        Invoke-Button TerminalTab
        Check-PaneSize 'w3-one' "wux-size-$modeId"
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
    Write-Host 'PASS WUX-04 single title bounds, three modes, header collapse, unchanged PTY and stty size'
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
