#requires -Version 7.3
# The Windows dialog stops before reading user data. Exercise the daemon preview
# separately against a disposable Linux home containing only known fixtures.
if (!$B18Trust -or !$app -or !$window) { throw 'Run review-b4-hosts.ps1 -B18Trust' }
$before = Read-Effects
$original = (Get-FileHash -LiteralPath (Join-Path $config 'hosts.json')).Hash
foreach ($pair in @(@('prod-api',$left.Port),@('stage-worker',$right.Port))) {
    Open-HostFilesContext $pair[0] -menuOnly
    Invoke-Ui SidebarContextSystemTrust
    Wait-Until { (Visible TrustForgetHost) -and (Visible TrustForgetPort) } 'Missing prefilled trust preview'
    Check ((Get-Value TrustForgetHost) -ceq '127.0.0.1' -and (Get-Value TrustForgetPort) -ceq [string]$pair[1]) 'Trust preview used another endpoint'
    Check ((Label PrimaryButton) -eq '预览') 'First action must be preview'
    Set-Value TrustForgetHost 'cancel-draft.invalid'
    Invoke-Ui CloseButton
    Wait-Until { !(Visible TrustForgetHost) } 'Cancellation failed'
}
Assert-Target 0
Check-Effects $before
Check ((Get-FileHash -LiteralPath (Join-Path $config 'hosts.json')).Hash -ceq $original) 'Host list changed'
Pass 'Native host menu supplies two exact endpoints, including distinct ports; drafts canceled without any login'

. "$PSScriptRoot/b17-linux-fixture.ps1"
$isolated = Start-LinuxFixture -Port (Get-Port)
try {
    $initial = Read-LinuxFixture $isolated
    $target = "$($isolated.home)/.ssh/known_hosts"
    $body = @{host_name='trust-only.invalid';port=2233;expected_path=$target}
    $reply = Invoke-RestMethod -Method Post -Uri "http://$($isolated.address)/known-hosts/system/forget" -NoProxy -TimeoutSec 10 `
        -Headers @{Authorization="Bearer $($isolated.token)"} -ContentType 'application/json' -Body ($body|ConvertTo-Json)
    Check ($reply.matching -eq 1 -and $reply.removed -eq 0 -and $reply.path -ceq $target -and $reply.revision) 'Incorrect scoped trust preview'
    $after = Read-LinuxFixture $isolated
    Check ($initial.trust_unchanged -and $after.trust_unchanged -and !$after.backup) 'Preview rewrote personal trust state'
    Write-Json 'b18-trust.json' @{ prefillPorts=@($left.Port,$right.Port);matching=$reply.matching;removed=$reply.removed
        isolated=$true;unchanged=$after.trust_unchanged;backup=$after.backup }
    Pass 'Isolated native daemon matches one exact non-default port and leaves known_hosts and backups unchanged'
} finally { Stop-LinuxFixture $isolated }
