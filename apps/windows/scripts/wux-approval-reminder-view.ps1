# Check the real decoy approval from the isolated -ApprovalPath fixture.
function Assert-WuxApprovalReminder {
    Wait-Review {
        $banner = Get-Control AttentionBar
        $pending = Get-Control ResidentPending
        ($banner -and !$banner.Current.IsOffscreen) -or ($pending -and !$pending.Current.IsOffscreen)
    } 'WUX-08 approval reminder did not appear'
    foreach ($id in @('FocusLabel', 'CanvasInfo', 'PreviewStatus')) {
        $status = Get-Control $id
        Assert-View (!$status -or $status.Current.IsOffscreen) "WUX-08 hides $id while the reminder is visible"
    }
    Assert-View ((Get-Control Input).Current.HasKeyboardFocus) 'WUX-08 the reminder did not take terminal focus'

    $banner = Get-Control AttentionBar
    if ($banner -and !$banner.Current.IsOffscreen) {
        $bannerRect = $banner.Current.BoundingRectangle
        foreach ($id in @('AttentionOpen', 'AttentionDismiss')) {
            $button = Get-Control $id
            Assert-View ($button -and $button.Current.IsEnabled -and !$button.Current.IsOffscreen -and
                $button.Current.BoundingRectangle.Right -le $bannerRect.Right) "WUX-08 $id stays within the reminder"
        }
        $dismiss = 'AttentionDismiss'
        $transfer = Get-Control WorkspaceTransfersButton
        if (!$transfer -or $transfer.Current.IsOffscreen) { $transfer = Get-Control ResidentTransfer }
        Assert-View ($transfer -and !$transfer.Current.IsOffscreen -and
            !$transfer.Current.BoundingRectangle.IntersectsWith($bannerRect)) 'WUX-08 approval and transfer controls do not overlap'
    }
    else {
        $pending = Get-Control ResidentPending
        $dismiss = 'ResidentDismiss'
        $dismissButton = Get-Control $dismiss
        Assert-View ($pending.Current.IsEnabled -and $pending.Current.Name -match '待审批 [1-9]' -and
            $dismissButton -and !$dismissButton.Current.IsOffscreen) 'WUX-16 title exposes the pending count and dismiss action'
        $transfer = Get-Control ResidentTransfer
        if (!$transfer -or $transfer.Current.IsOffscreen) { $transfer = Get-Control WorkspaceTransfersButton }
        Assert-View ($transfer -and !$transfer.Current.IsOffscreen -and
            !$transfer.Current.BoundingRectangle.IntersectsWith($pending.Current.BoundingRectangle)) 'WUX-16 title keeps the queue accessible'
    }

    Invoke-Button $dismiss
    Wait-Review {
        $button = Get-Control $dismiss
        if ($dismiss -eq 'ResidentDismiss') { return (!$button -or $button.Current.IsOffscreen) }
        $status = Get-Control CanvasInfo
        (!$button -or $button.Current.IsOffscreen) -and $status -and !$status.Current.IsOffscreen
    } 'WUX-08 dismissal did not clear the reminder'
}
