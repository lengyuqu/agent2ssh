#requires -Version 7.3
# Run review-b4-hosts.ps1 -B8Cross to supply isolated OpenSSH peers and a fresh daemon.
if (!$B8Cross -or !$app -or !$window -or !$left -or !$right) {
    throw 'Use review-b4-hosts.ps1 -Package <directory> -B8Cross'
}
. "$PSScriptRoot/review-navigation-helpers.ps1"
. "$PSScriptRoot/review-window-helpers.ps1"

$baseline = Read-Effects
$environmentPath = Join-Path $config 'environments.toml'
function Assert-Unchanged {
    Check-Effects $baseline
    Check (@(Api '/forwards').Count -eq 0) 'Navigation created a tunnel'
    Check (!(Test-Path -LiteralPath $environmentPath)) 'Navigation created an environment file'
}
Assert-Unchanged
Assert-Target 0
Choose-Navigation '批量新建隧道' 'nav-tunnel-batch'
Wait-Until { Visible TunnelBatchHost } 'Batch tunnel editor did not open'
Wait-Until { Visible TunnelBatchRow1BindPort } 'The first rule did not render'
Close-Tool TunnelBatchHost
Assert-Unchanged
Assert-Target 0
Pass 'Opening and closing the batch editor did not create a rule or start SSH'

Choose-Navigation '远程环境' 'nav-environments'
Wait-Until {
    (Visible LocalEnvironmentEditorSource) -and (Ui LocalEnvironmentEditorAdd -popup).Current.IsEnabled -and
        (Label LocalEnvironmentEditorStatus) -like '已读取本机环境*'
} 'Environment service selector unavailable'
Close-Tool LocalEnvironmentEditorSource
Assert-Unchanged
Assert-Target 0
Pass 'Environment editor exposed the service selector without saving a file'

Choose-Navigation '返回终端页' 'nav-terminal'
Ensure-Sidebar
Select-Host stage-worker
Invoke-Ui OpenHost
Wait-Until { (Label Bytes) -eq '已收到远端输出' -and (Label TitleLabel) -eq 'stage-worker' } 'Control terminal did not connect' 30
$session = Assert-Target 1
Choose-Navigation '登记服务 容器' 'nav-containers'
Wait-Until { (Visible ContainerServiceTarget) -and (Visible ContainerRefresh) } 'Container service selector unavailable'
Choose-Navigation '返回终端页' 'nav-terminal'
Wait-Until { (Label TitleLabel) -eq 'stage-worker' } 'Terminal selection was lost'
Assert-Unchanged
Check ((Assert-Target 1) -ceq $session) 'Navigation replaced the active SSH connection'
Write-Json 'b8-cross.json' @{ session=$session; leftLogins=(Get-LoginCount $left); rightLogins=(Get-LoginCount $right)
    forwards=@(Api '/forwards').Count; environmentFile=(Test-Path -LiteralPath $environmentPath) }
Pass 'Container navigation preserved the original SSH session with no execution or approval changes'
