# Check the real decoy approval from the isolated -ApprovalPath fixture.
function Assert-WuxApprovalReminder {
    Wait-Review {
        $banner = Get-Control AttentionBar
        $banner -and !$banner.Current.IsOffscreen
    } 'WUX-08 approval reminder did not appear'
    foreach ($id in @('FocusLabel', 'CanvasInfo', 'PreviewStatus')) {
        $status = Get-Control $id
        Assert-View (!$status -or $status.Current.IsOffscreen) "WUX-08 hides $id while the reminder is visible"
    }
    $bannerRect = (Get-Control AttentionBar).Current.BoundingRectangle
    foreach ($id in @('AttentionOpen', 'AttentionDismiss')) {
        $button = Get-Control $id
        Assert-View ($button -and $button.Current.IsEnabled -and !$button.Current.IsOffscreen -and
            $button.Current.BoundingRectangle.Right -le $bannerRect.Right) "WUX-08 $id stays within the reminder"
    }
    $transfer = Get-Control WorkspaceTransfersButton
    Assert-View ($transfer -and !$transfer.Current.IsOffscreen -and $transfer.Current.BoundingRectangle.Left -ge $bannerRect.Right) `
        'WUX-08 transfer queue remains visible beside the reminder'
    Assert-View ((Get-Control Input).Current.HasKeyboardFocus) 'WUX-08 the reminder did not take terminal focus'

    Invoke-Button AttentionDismiss
    Wait-Review {
        $banner = Get-Control AttentionBar
        $status = Get-Control CanvasInfo
        (!$banner -or $banner.Current.IsOffscreen) -and $status -and !$status.Current.IsOffscreen
    } 'WUX-08 dismissal did not restore the terminal status'
}
