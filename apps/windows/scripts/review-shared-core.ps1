#requires -Version 7.3
<#
  Isolated shared-core live verification for the Windows native client.

  Starts a throwaway OpenSSH container and an isolated daemon from the package, seeds hosts /
  a runtime-variable playbook / a Netcatty backup, then runs the LiveCheck harness built from
  the same Daemon/*.cs client code the WinUI app uses. No real user config or service is touched.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$Ui,
    [int]$ExternalSshPort,
    [string]$ExternalSshKey,
    [string]$ExternalSshUser
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
if (!(Test-Path -LiteralPath $cli)) { throw "package CLI missing: $cli" }
$root = Split-Path -Parent $PSScriptRoot
$repo = Split-Path -Parent (Split-Path -Parent $root)
$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $pkg) "shared-core-live-$ts" }
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
[void](New-Item -ItemType Directory -Force -Path $outDir)

function Get-FreePort {
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $l.Start(); try { return $l.LocalEndpoint.Port } finally { $l.Stop() }
}


function Find-Ctl($window, [string]$id) {
    if (!$window) { return $null }
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}
function Wait-Ctl($app, [string]$id, [int]$seconds = 20) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $seconds) {
        $app.Refresh()
        if ($app.HasExited) { throw "app exited early ($($app.ExitCode))" }
        if ($app.MainWindowHandle -ne [IntPtr]::Zero) {
            $window = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
            $ctl = Find-Ctl $window $id
            if ($ctl) { return @{ Window = $window; Control = $ctl } }
        }
        Start-Sleep -Milliseconds 120
    }
    throw "UI control not found: $id"
}
function Invoke-Ctl($window, [string]$id) {
    $ctl = Find-Ctl $window $id
    if (!$ctl) {
        for ($i = 0; $i -lt 40 -and !$ctl; $i++) { Start-Sleep -Milliseconds 100; $ctl = Find-Ctl $window $id }
    }
    if (!$ctl -or !$ctl.Current.IsEnabled) { throw "UI control unavailable: $id" }
    $ctl.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 350
}
function Select-ActivityTab($window, [string]$name) {
    $pivot = Find-Ctl $window 'ReviewTabs'
    if (!$pivot) { throw 'ReviewTabs missing' }
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::TabItem)
    for ($i = 0; $i -lt 50; $i++) {
        foreach ($tab in $pivot.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
            try {
                if ($tab.Current.Name -like "*$name*") {
                    $tab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
                    Start-Sleep -Milliseconds 350
                    return
                }
            } catch [System.Windows.Automation.ElementNotAvailableException] { }
        }
        Start-Sleep -Milliseconds 120
    }
    throw "activity tab not found: $name"
}
function Select-ComboItem($window, [string]$id, [string]$label) {
    $combo = Find-Ctl $window $id
    if (!$combo) { throw "combo missing: $id" }
    $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    Start-Sleep -Milliseconds 250
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::ListItem)
    $scope = [System.Windows.Automation.AutomationElement]::RootElement
    for ($i = 0; $i -lt 40; $i++) {
        foreach ($item in $scope.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
            try {
                if ($item.Current.ProcessId -eq $combo.Current.ProcessId -and $item.Current.Name -like "*$label*") {
                    $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
                    Start-Sleep -Milliseconds 350
                    return
                }
            } catch { }
        }
        Start-Sleep -Milliseconds 100
    }
    try { $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Collapse() } catch { }
    throw "combo item not found: $label"
}
function Get-UiValue($window, [string]$id) {
    $ctl = Find-Ctl $window $id
    if (!$ctl) { return '' }
    try { return $ctl.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value } catch { }
    try { return [string]$ctl.Current.HelpText + [string]$ctl.Current.Name } catch { return '' }
}

$testRoot = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-SHARED-').FullName
$cfg = Join-Path $testRoot 'cfg'
New-Item -ItemType Directory -Force -Path $cfg | Out-Null
$container = "a2s-shared-$([Guid]::NewGuid().ToString('N').Substring(0,10))"
$sshPort = if ($ExternalSshPort) { $ExternalSshPort } else { Get-FreePort }
$daemonPort = Get-FreePort
$daemonBase = "http://127.0.0.1:$daemonPort"
$script:exit = 1
try {
    if ($ExternalSshPort) {
        if (!$ExternalSshKey -or !$ExternalSshUser) { throw 'External SSH requires an explicit key and user' }
        Copy-Item -LiteralPath $ExternalSshKey -Destination "$cfg/client"
        $sshUser = $ExternalSshUser
    } else {
    $sshOut = Join-Path $testRoot 'sshd.out'
    $sshErr = Join-Path $testRoot 'sshd.err'
    $sshProc = Start-Process -FilePath 'docker.exe' -ArgumentList @(
        'run', '--rm', '-i', '--name', $container,
        '--publish', "127.0.0.1:${sshPort}:${sshPort}",
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        'agent2ssh-windows-sshd:local', "$sshPort", '/tmp/fixture-client', 'sftp', 'a'
    ) -RedirectStandardOutput $sshOut -RedirectStandardError $sshErr -PassThru -WindowStyle Hidden
    $sshUser = $null
    for ($i = 0; $i -lt 300 -and !$sshUser; $i++) {
        Start-Sleep -Milliseconds 200
        if (Test-Path $sshOut) {
            $first = Get-Content -LiteralPath $sshOut -TotalCount 1 -ErrorAction SilentlyContinue
            if ($first -match '^READY (.+)$') { $sshUser = $Matches[1] }
        }
    }
    if (!$sshUser) { throw "SSH fixture did not start: [out=$(Get-Content -Raw $sshOut -ErrorAction SilentlyContinue)] [err=$(Get-Content -Raw $sshErr -ErrorAction SilentlyContinue)]" }
    & docker.exe cp "$($container):/tmp/fixture-client" "$cfg\client" 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not copy fixture client key' }
    }
    Write-Host "fixture ssh port=$sshPort user=$sshUser daemon port=$daemonPort"

    $seedHosts = @(
        @{ name = 'live-a'; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = "$cfg\client"; tags = @('live'); group = 'default' },
        @{ name = 'live-b'; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = "$cfg\client"; tags = @('live'); group = 'default' }
    )
    @{ schema_version = 1; hosts = $seedHosts } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8

    @'
[[playbooks]]
name = "live-runtime"
description = "shared core live runtime variable"
steps = []
tags = ["live"]

[[playbooks.advanced_steps]]
command = "printf capture-me"
description = "capture stdout"
capture_stdout_as = "first"

[[playbooks.advanced_steps]]
command = "printf 'got=%s' {{first}}"
description = "use previous stdout"
'@ | Set-Content -LiteralPath (Join-Path $cfg 'playbooks.toml') -Encoding utf8

    $backup = Join-Path $cfg 'netcatty-backup.json'
    @{
        hosts = @(
            @{ id = 'live-1'; label = 'live-a'; hostname = '127.0.0.1'; port = $sshPort; username = 'alice'; protocol = 'ssh'; group = 'ops'; tags = @('imported') },
            @{ id = 'live-2'; label = 'live-new-1'; hostname = '127.0.0.1'; port = $sshPort; username = 'bob'; protocol = 'ssh' },
            @{ id = 'live-3'; label = 'live-new-2'; hostname = '127.0.0.1'; port = $sshPort; username = 'carol'; protocol = 'ssh' }
        )
        keys = @()
        snippets = @(@{ label = 'nc-live'; command = 'echo live' })
        customGroups = @()
        portForwardingRules = @()
    } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $backup -Encoding utf8

    $env:AGENT2SSH_CONFIG_DIR = $cfg
    $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$daemonPort"
    $env:HOME = $testRoot
    $env:USERPROFILE = $testRoot
    $startOut = Join-Path $testRoot 'daemon-start.out'
    $startErr = Join-Path $testRoot 'daemon-start.err'
    $start = Start-Process -FilePath $cli -ArgumentList @('daemon', 'start') -WorkingDirectory (Split-Path $cli) `
        -RedirectStandardOutput $startOut -RedirectStandardError $startErr -PassThru -WindowStyle Hidden
    if (!$start.WaitForExit(20000)) { try { $start.Kill() } catch { } ; throw 'daemon start timed out' }
    if ($start.ExitCode -ne 0) { throw "daemon start failed ($($start.ExitCode)): $(Get-Content -Raw $startErr -ErrorAction SilentlyContinue)" }
    $health = $null
    for ($i = 0; $i -lt 100 -and !$health; $i++) {
        Start-Sleep -Milliseconds 150
        try { $health = Invoke-RestMethod "$daemonBase/health" -NoProxy -TimeoutSec 2 } catch { }
    }
    if (!$health -or !$health.ok) { throw 'isolated daemon did not become healthy' }
    Write-Host "daemon ready pid=$($health.pid) version=$($health.version) capabilities=$(@($health.capabilities).Count)"
    $token = (Get-Content -Raw -LiteralPath (Join-Path $cfg 'daemon.token')).Trim()
    if ($health.config_dir.Replace('\\?\','') -ine $cfg) { throw 'Wrong fixture configuration' }
    $headers = @{ Authorization = "Bearer $token" }
    $applied = Invoke-RestMethod "$daemonBase/config/templates/apply" -Method Post -NoProxy -TimeoutSec 10 -Headers $headers `
        -ContentType 'application/json' -Body (@{ templateId = 'development' } | ConvertTo-Json)
    if ($applied.template_id -ne 'development') { throw "could not apply development limits template: $($applied | ConvertTo-Json -Compress)" }

    $project = Join-Path $root 'scripts\shared-core-live\LiveCheck.csproj'
    $liveLog = Join-Path $outDir 'shared-core-live.log'
    $env:A2S_PACKAGE = $pkg
    $env:LIVE_HOST_A = 'live-a'
    $env:LIVE_HOST_B = 'live-b'
    $env:LIVE_NETCATTY_BACKUP = $backup
    $runOut = Join-Path $testRoot 'live.out'
    $runErr = Join-Path $testRoot 'live.err'
    $env:DOTNET_CLI_TELEMETRY_OPTOUT = '1'
    $dotnet = (Get-Command dotnet -ErrorAction Stop).Source
    $live = Start-Process -FilePath $dotnet -ArgumentList @('run', '--project', $project, '-c', 'Release', '--', $pkg) `
        -WorkingDirectory $repo -RedirectStandardOutput $runOut -RedirectStandardError $runErr -PassThru -WindowStyle Hidden
    if (!$live.WaitForExit(240000)) { try { $live.Kill() } catch { } ; throw 'shared-core live harness timed out' }
    $text = (Get-Content -Raw $runOut -ErrorAction SilentlyContinue) + (Get-Content -Raw $runErr -ErrorAction SilentlyContinue)
    $text | Set-Content -LiteralPath $liveLog -Encoding utf8
    Write-Host $text
    $script:exit = if ($live.ExitCode -eq 0) { 0 } else { 1 }
    Write-Host "LIVE_EXIT=$($live.ExitCode) log=$liveLog"

    if ($Ui -and $script:exit -eq 0) {
        $env:AGENT2SSH_LAYOUT_DIR = Join-Path $testRoot 'layout'
        $env:APPDATA = Join-Path $testRoot 'appdata'
        New-Item -ItemType Directory -Force -Path $env:AGENT2SSH_LAYOUT_DIR, $env:APPDATA | Out-Null
        $sample = @{name='WUI shared sample';command='echo sample';params=@()} | ConvertTo-Json
        $null = Invoke-RestMethod "$daemonBase/snippets" -Method Post -Headers $headers -NoProxy -MaximumRedirection 0 -TimeoutSec 10 -ContentType 'application/json' -Body $sample
        $appInfo = [Diagnostics.ProcessStartInfo]::new((Join-Path $pkg 'Agent2SSHNative.exe'))
        $appInfo.WorkingDirectory = $pkg
        $appInfo.UseShellExecute = $false
        $appProc = [Diagnostics.Process]::Start($appInfo)
        try {
            $ready = Wait-Ctl $appProc 'WorkspaceWelcomeTitle'
            $win = $ready.Window
            Invoke-Ctl $win 'ActivityTab'
            $null = Wait-Ctl $appProc 'ReviewTabs'
            Select-ActivityTab $win '任务'
            $jobs = Wait-Ctl $appProc 'JobsStatus'
            Write-Host "PASS UI Activity -> 任务 opened ($($jobs.Control.Current.Name))"
            $taskList = (Wait-Ctl $appProc 'SharedTaskList').Control
            if (!$taskList) { throw 'UI SharedTaskList missing' }
            $listCond = [System.Windows.Automation.PropertyCondition]::new(
                [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
                [System.Windows.Automation.ControlType]::ListItem)
            $selectedOutput = ''
            for ($attempt = 0; $attempt -lt 60 -and $selectedOutput -notlike '*LIVE*'; $attempt++) {
                foreach ($item in $taskList.FindAll([System.Windows.Automation.TreeScope]::Descendants, $listCond)) {
                    try {
                        if ($item.Current.Name -like '*LIVE*' -or $item.Current.Name -like '*live*') {
                            $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
                            Start-Sleep -Milliseconds 900
                        }
                    } catch { }
                    $selectedOutput = Get-UiValue $win 'SharedTaskOutput'
                    if ($selectedOutput -like '*LIVE*') { break }
                }
                if ($selectedOutput -notlike '*LIVE*') { Start-Sleep -Milliseconds 300 }
            }
            if ($selectedOutput -notlike '*LIVE*') { throw "UI task detail did not show live task output: [$selectedOutput]" }
            Write-Host 'PASS UI 任务 detail shows daemon task output'
            Select-ActivityTab $win '会话'
            $null = Wait-Ctl $appProc 'SessionStatus'
            $sessionWin = [System.Windows.Automation.AutomationElement]::FromHandle($appProc.MainWindowHandle)
            $occupancy = Find-Ctl $sessionWin 'SessionModeOccupancy'
            if (!$occupancy) { throw 'UI SessionModeOccupancy radio missing' }
            $occupancy.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
            $limits = Wait-Ctl $appProc 'SessionOccupancyLimits' 10
            $limitsWin = $limits.Window
            $text = Get-UiValue $limitsWin 'SessionOccupancyLimits'
            if ($text -notlike '*当前占用*') { throw "occupancy panel text missing: [$text]" }
            if ($text -notlike '*来源:*' -and $text -notlike '*暂无会话占用记录*') { throw "occupancy limits not rendered: [$text]" }
            $occupancyShown = $true
            Write-Host "PASS UI 会话占用 selected and rendered ($text)"
            $null = Select-ActivityTab $win '隧道'
            $null = Wait-Ctl $appProc 'TunnelBatch'
            $tunnelWin = [System.Windows.Automation.AutomationElement]::FromHandle($appProc.MainWindowHandle)
            $tunnelSave = $null
            for ($i = 0; $i -lt 60 -and !$tunnelSave; $i++) { $tunnelSave = Find-Ctl $tunnelWin 'TunnelSaveCurrent'; if (!$tunnelSave) { Start-Sleep -Milliseconds 200 } }
            if (!$tunnelSave) {
                foreach ($dbgId in 'TunnelStatus','TunnelBatch','TunnelSaveCurrent','TunnelSaveAutoStart','TunnelStats','TunnelBatchNotice') {
                    $dbgCtl = Find-Ctl $tunnelWin $dbgId
                    Write-Host "DEBUG UI $dbgId = $(if ($dbgCtl) { "present off=$($dbgCtl.Current.IsOffscreen) enabled=$($dbgCtl.Current.IsEnabled)" } else { 'missing' })"
                }
                throw 'UI tunnel save_current control missing'
            }
            Write-Host 'PASS UI 隧道 batch/save_current controls rendered'
            . "$PSScriptRoot/review-settings-navigation.ps1"
            Open-ReviewSettingsPage $win '命令片段' Page_snippets
            $list = Wait-ReviewSettingsControl $win 'SnippetList'
            $type = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ControlTypeProperty,
                [Windows.Automation.ControlType]::ListItem)
            $first = $null
            for ($i = 0; $i -lt 60 -and !$first; $i++) {
                $first = $list.FindFirst([Windows.Automation.TreeScope]::Children, $type)
                if (!$first) { Start-Sleep -Milliseconds 150 }
            }
            if (!$first) { throw 'No fixture snippet to select' }
            $first.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
            $null = Wait-ReviewSettingsControl $win 'SnippetRunSelected'
            Write-Host 'PASS UI 命令片段 page exposes 参数执行 after selection'
            Close-ReviewSettings $win
            $closedOk = $appProc.CloseMainWindow() -and $appProc.WaitForExit(10000) -and $appProc.ExitCode -eq 0
            if (!$closedOk) { throw "UI app did not close cleanly (exited=$($appProc.HasExited) code=$(try { $appProc.ExitCode } catch { '?' }))" }
            Write-Host "PASS UI native client UI probe closed cleanly$(if ($occupancyShown) { '; session occupancy verified' } else { '; occupancy selector note logged' })"
        }
        finally { if (!$appProc.HasExited) { try { $appProc.Kill() } catch { } } }
    }
}
finally {
    if ($start -and $env:AGENT2SSH_CONFIG_DIR -eq $cfg) {
    try {
        $stopOut = Join-Path $testRoot 'daemon-stop.out'
        $stopErr = Join-Path $testRoot 'daemon-stop.err'
        $stop = Start-Process -FilePath $cli -ArgumentList @('daemon', 'stop') -WorkingDirectory (Split-Path $cli) `
            -RedirectStandardOutput $stopOut -RedirectStandardError $stopErr -PassThru -WindowStyle Hidden
        if (!$stop.WaitForExit(10000)) { try { $stop.Kill() } catch { } }
    } catch { }
    }
    if (!$ExternalSshPort) { try { & docker.exe rm -f $container *> $null } catch { } }
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved) -like 'Agent2SSH-SHARED-*') {
        try { Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
}
exit $script:exit
