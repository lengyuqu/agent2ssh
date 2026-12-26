#requires -Version 7.3
param([Parameter(Mandatory)][string]$Package)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Windows.Forms
Add-Type @'
using System;
using System.Runtime.InteropServices;
public class B3Focus {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
'@
$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools/agent2ssh.exe'
$scratch = [IO.Directory]::CreateTempSubdirectory('B3-cross-').FullName
$cfg = Join-Path $scratch 'cfg'
[void][IO.Directory]::CreateDirectory($cfg)
$env:AGENT2SSH_CONFIG_DIR=$cfg
$env:AGENT2SSH_LAYOUT_DIR=Join-Path $scratch 'layout'
$env:HOME=$env:USERPROFILE=$scratch
$ssh=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$ssh.Start()
$listener=[Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
$listener.Start()
$addr="127.0.0.1:$($listener.LocalEndpoint.Port)"
$listener.Stop()
$env:AGENT2SSH_DAEMON_ADDR=$addr
$app=$null
$http=$null
$daemonStarted=$false
function Wait-Check([scriptblock]$condition,[string]$reason,[int]$seconds=18) {
    $until=[DateTime]::UtcNow.AddSeconds($seconds)
    do {
        try {if (& $condition){return}} catch [System.Windows.Automation.ElementNotAvailableException] {}
        Start-Sleep -Milliseconds 150
    } while ([DateTime]::UtcNow -lt $until)
    throw "Timed out: $reason"
}
function Find-B3Control([string]$id) {
    $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty,$id))
}
function Send-B3Keys([string]$keys) {
    if ([B3Focus]::GetForegroundWindow() -ne $app.MainWindowHandle) {
        [void][B3Focus]::SetForegroundWindow($app.MainWindowHandle)
        Start-Sleep -Milliseconds 150
    }
    if ([B3Focus]::GetForegroundWindow() -ne $app.MainWindowHandle) {throw 'Candidate lost foreground'}
    [System.Windows.Forms.SendKeys]::SendWait($keys)
    Start-Sleep -Milliseconds 260
}
function Get-B3Pending {
    $items=Invoke-RestMethod "http://$addr/approvals" -Headers $headers -NoProxy -TimeoutSec 4
    $items | Where-Object status -eq 'pending'
}
try {
    @{schema_version=1;hosts=@(@{name='b3-cross';host='127.0.0.1';user='fixture';port=$ssh.LocalEndpoint.Port;group='default'})} |
        ConvertTo-Json -Depth 6 | Set-Content (Join-Path $cfg 'hosts.json') -Encoding utf8
    @'
[[policies]]
name="B3 test approval"
hosts=["b3-cross"]
command_pattern="*B3CHECK*"
requires_approval=true
ttl_secs=120
'@ | Set-Content (Join-Path $cfg 'approval_policies.toml') -Encoding utf8
    $start=Start-Process $cli -ArgumentList 'daemon','start' -WorkingDirectory (Split-Path $cli) -WindowStyle Hidden -PassThru -RedirectStandardOutput "$scratch/stdout" -RedirectStandardError "$scratch/stderr"
    if (!$start.WaitForExit(20000) -or $start.ExitCode) {throw 'Could not start fixture daemon'}
    $daemonStarted=$true
    Wait-Check {try{(Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 2).ok}catch{$false}} 'daemon ready'
    $token=(Get-Content "$cfg/daemon.token" -Raw).Trim()
    $headers=@{Authorization="Bearer $token"}
    $handler=[Net.Http.HttpClientHandler]::new()
    $handler.UseProxy=$false
    $http=[Net.Http.HttpClient]::new($handler)
    $http.DefaultRequestHeaders.Authorization=[Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer',$token)
    $info=[Diagnostics.ProcessStartInfo]::new("$pkg/Agent2SSHNative.exe")
    $info.WorkingDirectory=$pkg
    $info.UseShellExecute=$false
    $app=[Diagnostics.Process]::Start($info)
    Wait-Check {$app.Refresh(); $app.MainWindowHandle -ne [IntPtr]::Zero} 'window'
    $window=[System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    Wait-Check {(Find-B3Control PreviewStatus).Current.Name -like '*回读成功*'} 'VT start'
    (Find-B3Control ApprovalsTab).GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Check {(Find-B3Control ReviewConnectionStatus).Current.Name -like '*事件流在线*'} 'SSE'
    $jobs=@{}
    foreach ($suffix in 'alpha','beta') {
        $body=@{host='b3-cross';command="echo B3CHECK_$suffix"}|ConvertTo-Json -Compress
        $jobs[$suffix]=$http.PostAsync("http://$addr/exec",[Net.Http.StringContent]::new($body,[Text.Encoding]::UTF8,'application/json'))
        Wait-Check {@(Get-B3Pending | Where-Object command -eq "echo B3CHECK_$suffix").Count -eq 1} "pending $suffix"
        Start-Sleep -Milliseconds 350
    }
    $pending=@(Get-B3Pending)
    if ($pending.Count -ne 2) {throw 'Expected exactly two requests'}
    foreach ($request in $pending) {Wait-Check {Find-B3Control "Command-$($request.id)"} 'approval card'}
    foreach ($suffix in 'beta','alpha') {
        $target=$pending | Where-Object command -eq "echo B3CHECK_$suffix"
        $other=$pending | Where-Object id -ne $target.id
        Send-B3Keys '^+p'
        Wait-Check {Find-B3Control PaletteInput} 'palette'
        (Find-B3Control PaletteInput).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue("B3CHECK_$suffix")
        Wait-Check {(Find-B3Control PaletteResults).Current.HelpText -like "*B3CHECK_$suffix*"} "palette exact $suffix"
        Send-B3Keys '{ENTER}'
        Wait-Check {
            $chosen=Find-B3Control "Command-$($target.id)"
            $second=Find-B3Control "Command-$($other.id)"
            !(Find-B3Control PaletteInput) -and $chosen -and !$chosen.Current.IsOffscreen -and $second -and
                ($chosen.Current.BoundingRectangle.Top -lt $second.Current.BoundingRectangle.Top -or $second.Current.IsOffscreen)
        } "selected $suffix first and visible"
        $now=@(Get-B3Pending)
        if ($now.Count -ne 2 -or (Compare-Object $pending.id $now.id) -or $ssh.Pending()) {throw 'navigation changed approvals or opened SSH'}
        Write-Host "PASS located $suffix by id $($target.id), same host, both pending, zero SSH connections"
    }
    foreach ($request in $pending) {
        Invoke-RestMethod -NoProxy -Method Post -Uri "http://$addr/approvals/$($request.id)/reject" -Headers $headers -TimeoutSec 5 | Out-Null
    }
    Wait-Check {@(Get-B3Pending).Count -eq 0 -and $jobs['alpha'].IsCompleted -and $jobs['beta'].IsCompleted} 'fixture rejection'
    if ($ssh.Pending()) {throw 'rejected command opened SSH'}
    Write-Host 'PASS explicit fixture cleanup rejected exactly two requests, zero SSH connections'
    [void]$app.CloseMainWindow()
    if (!$app.WaitForExit(15000) -or $app.ExitCode) {throw 'app exit'}
    if (!(Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 3).ok) {throw 'daemon stopped with app'}
    Write-Host 'PASS clean window exit, isolated daemon survived'
} finally {
    if ($app -and !$app.HasExited) {$app.Kill()}
    if ($http) {$http.Dispose()}
    if ($daemonStarted) {& $cli daemon stop | Out-Null}
    $ssh.Stop()
    $absolute=[IO.Path]::GetFullPath($scratch)
    if ([IO.Path]::GetDirectoryName($absolute) -eq [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath())) -and
        [IO.Path]::GetFileName($absolute) -like 'B3-cross-*') {
        Remove-Item -LiteralPath $absolute -Recurse -Force
    }
}
