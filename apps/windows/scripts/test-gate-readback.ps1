# Run from test-pty.ps1 -Container -ReviewFaultsOnly with AGENT2SSH_TEST_GATE_READBACK=1.
# Uses Test-ReviewFaults helpers and its isolated daemon, real SSH fixture and WinUI window.
$probeErrors = @()
# Additional Gate checks use real, approved UI actions on this fixture only.
foreach ($mode in @('normal','history','transient','unavailable','normal','normal')) {
    Wait-Review { (Get-Label GateLabel) -like '允许执行*' -and (Get-Control GateAction).Current.IsEnabled } "ready before $mode" 15
    $previous = Control-Relay 'readback'
    $oldPause = [int]$previous.posts.'/gate/pause'
    $oldClient = [int]$previous.client_posts.'/gate/pause'
    $oldResume = [int]$previous.posts.'/gate/resume'
    $oldClientResume = [int]$previous.client_posts.'/gate/resume'
    Open-GatePrompt
    [void](Control-Relay "arm?$mode")
    Invoke-Button PrimaryButton
    Wait-Review { (Get-Label GateNotice) -like '结果未确认*' -and !(Get-Control GatePromptExplanation) } "pause result after dropped reply for $mode" 18
    $notice = Get-Label GateNotice
    $label = Get-Label GateLabel
    $gate = Review-Get 'gate'
    Wait-Ui 300
    $proof = Control-Relay 'readback'
    $failedReads = @($proof.reads | Where-Object injected).Count
    $post = [int]$proof.posts.'/gate/pause' - $oldPause
    $arrived = [int]$proof.client_posts.'/gate/pause' - $oldClient
    $confirmed = $notice -like '*已重新读取执行状态，当前为已暂停*' -and $label -like '执行已暂停*'
    $expected = if ($mode -eq 'unavailable') { $notice -like '*未能重新读取执行状态*' -and $label -eq '执行状态未知' -and !(Get-Control GateAction).Current.IsEnabled } else { $confirmed }
    $record = [ordered]@{ test=$mode; gate=$gate.mode; label=$label; notice=$notice; reads=$proof.reads; injected=$failedReads; forwarded=$post; arrived=$arrived; correct=$expected }
    Write-Host ('GATE_PROBE ' + ($record | ConvertTo-Json -Depth 6 -Compress))
    if ($post -ne 1 -or $arrived -ne 1 -or $gate.mode -ne 'paused' -or $notice -notlike '*不会自动重发*') { throw "Gate write/count mismatch $mode" }
    if ($mode -ne 'normal' -and !$failedReads) { throw "Read failure was not injected $mode" }
    if (!$expected) { $probeErrors += $mode }
    [void](Control-Relay 'unblock')
    Invoke-Button ActivityTab
    Invoke-Button ReviewRefresh
    Invoke-Button ApprovalsTab
    Wait-Review { (Get-Label GateLabel) -like '执行已暂停*' -and (Get-Control GateAction).Current.IsEnabled } 'confirmed paused after recovery'
    Open-GatePrompt
    Invoke-Button PrimaryButton
    Wait-Review { (Get-Label GateLabel) -like '允许执行*' -and (Get-Label GateNotice) -like '*已重新读取*' -and
        (Get-Control GateAction).Current.IsEnabled -and !(Get-Control GatePromptExplanation) } 'resume verified' 18
    $after = Control-Relay 'readback'
    if ([int]$after.posts.'/gate/resume' -ne ($oldResume+1) -or [int]$after.client_posts.'/gate/resume' -ne ($oldClientResume+1) -or
        [int]$after.posts.'/gate/pause' -ne ($oldPause+1) -or [int]$after.client_posts.'/gate/pause' -ne ($oldClient+1)) { throw 'Repeated Gate write' }
    Write-Host "GATE_CYCLE $mode pause=1 resume=1 final=active"
}
if ($probeErrors.Count) { throw "Gate status read-back errors: $probeErrors" }
Write-Host 'PASS six Gate read-back cycles including history failure, transient outage, sustained outage and recovery'
