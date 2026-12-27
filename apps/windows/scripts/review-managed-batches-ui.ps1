#requires -Version 7.3
<#
  Real WinUI UI acceptance for Windows F25 parallel transfer + F29 cross-host copy.
  Launches the candidate package against two independent isolated OpenSSH fixtures and an
  isolated daemon (behind the shared fault proxy for the old-capability check), drives the
  actual file panel/dialogs/detail list with UI Automation and verifies server-side hashes.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$SameHostOnly
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WindowProbe {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
}
'@

$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
$root = Split-Path -Parent $PSScriptRoot
$repo = Split-Path -Parent (Split-Path -Parent $root)
$python = (Get-Command python -ErrorAction Stop).Source
$proxyScript = Join-Path $PSScriptRoot 'fixture-proxy.py'
$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $pkg) "managed-batches-ui-$ts" }
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
[void](New-Item -ItemType Directory -Force -Path $outDir)

function Get-FreePort {
    $l = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $l.Start(); try { return $l.LocalEndpoint.Port } finally { $l.Stop() }
}
function Wait-Url([string]$url, [int]$seconds = 20) {
    $deadline = (Get-Date).AddSeconds($seconds)
    while ((Get-Date) -lt $deadline) {
        try { return Invoke-RestMethod $url -NoProxy -TimeoutSec 2 } catch { Start-Sleep -Milliseconds 150 }
    }
    return $null
}

$window = $null
$script:fail = $null
function Get-Control([string]$Id) {
    if (!$window) { return $null }
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
    $found = $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
    if ($found) { return $found }
    return [System.Windows.Automation.AutomationElement]::RootElement.FindFirst(
        [System.Windows.Automation.TreeScope]::Descendants, $condition)
}
function Get-Label([string]$Id) {
    $ctl = Get-Control $Id
    if (!$ctl) { return '' }
    try { return [string]$ctl.Current.Name } catch { return '' }
}
function Wait-Ui([int]$ms = 250) { Start-Sleep -Milliseconds $ms }
function Assert-View($Condition, [string]$Case) { if (!$Condition) { throw $Case } }
function Wait-Review([scriptblock]$Predicate, [string]$Case, [int]$Seconds = 20) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $Predicate) { return } } catch [System.Windows.Automation.ElementNotAvailableException] {}
        Wait-Ui 90
    } while ($watch.Elapsed.TotalSeconds -lt $Seconds)
    $status = try { Get-Label FileStatus } catch { '<no status>' }
    $chooser = try { Get-Label CrossHostStatus } catch { '' }
    throw "$Case / status=[$status] / chooser=[$chooser]"
}
function Invoke-Button([string]$id) {
    $button = Get-Control $id
    for ($i = 0; !$button -or !$button.Current.IsEnabled; $i++) {
        if ($i -ge 120) { throw "Unavailable button: $id" }
        Wait-Ui 90
        $button = Get-Control $id
    }
    $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 220
}
function Find-ButtonNamed([string]$name, [int]$Seconds = 12) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    $cond = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ControlTypeProperty,
        [System.Windows.Automation.ControlType]::Button)
    while ((Get-Date) -lt $deadline) {
        foreach ($scope in @($window, [System.Windows.Automation.AutomationElement]::RootElement)) {
            if (!$scope) { continue }
            foreach ($item in $scope.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
                try {
                    if ($item.Current.Name -eq $name -and $item.Current.IsEnabled) { return $item }
                } catch {}
            }
        }
        Wait-Ui 100
    }
    throw "Button named '$name' not found"
}
function Invoke-ButtonNamed([string]$name, [int]$Seconds = 12) {
    $button = Find-ButtonNamed $name $Seconds
    $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 300
}
$script:batchPanel = $null
function Find-ByPrefix([string]$prefix) {
    $scope = if ($script:batchPanel) { $script:batchPanel } else { $window }
    if (!$scope) { return $null }
    $all = $scope.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
    foreach ($item in $all) {
        try {
            if ($item.Current.AutomationId -like "$prefix*") { return $item }
        } catch {}
    }
    return $null
}
function Find-AllByPrefix([string]$prefix) {
    $list = @()
    $scope = if ($script:batchPanel) { $script:batchPanel } else { $window }
    if (!$scope) { return $list }
    $all = $scope.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
    foreach ($item in $all) {
        try {
            if ($item.Current.AutomationId -like "$prefix*") { $list += $item }
        } catch {}
    }
    return $list
}
function Invoke-ByPrefix([string]$prefix, [int]$Seconds = 15) {
    $deadline = (Get-Date).AddSeconds($Seconds)
    $last = ''
    while ((Get-Date) -lt $deadline) {
        $button = Find-ByPrefix $prefix
        if ($button -and $button.Current.IsEnabled) {
            try {
                $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                Wait-Ui 220
                return
            } catch {
                $last = $_.Exception.Message
            }
        }
        Wait-Ui 120
    }
    throw "Could not invoke prefix '$prefix' ($last)"
}
function Set-FileField([string]$id, [string]$text) {
    $node = Get-Control $id
    if (!$node) { throw "Missing control $id" }
    $node.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($text)
    Wait-Ui 150
}
function FilePathValue([string]$id) {
    (Get-Control $id).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
}
function Select-ComboOption([string]$id, [string]$name) {
    $box = Get-Control $id
    if (!$box) { throw "Missing combo box $id" }
    $expand = $box.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    if ($expand.Current.ExpandCollapseState -eq [System.Windows.Automation.ExpandCollapseState]::Collapsed) {
        $expand.Expand()
    }
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::NameProperty, $name)
    $tree = [System.Windows.Automation.AutomationElement]::RootElement
    $script:chosenComboOption = $null
    Wait-Review {
        foreach ($node in $tree.FindAll([System.Windows.Automation.TreeScope]::Descendants, $condition)) {
            if ($node.Current.ProcessId -ne $app.Id) { continue }
            $item = $null
            if ($node.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$item)) {
                $script:chosenComboOption = $item
                return $true
            }
        }
        return $false
    } "Missing option $name in $id"
    $script:chosenComboOption.Select()
    $script:chosenComboOption = $null
    if ($expand.Current.ExpandCollapseState -eq [System.Windows.Automation.ExpandCollapseState]::Expanded) {
        $expand.Collapse()
    }
}
function Open-CopyPreview([string]$alias, [string]$path) {
    Invoke-Button FileCrossHostCopy
    Wait-Review { $null -ne (Get-Control CrossHostHost) } 'SSH copy chooser did not open'
    Select-ComboOption CrossHostHost $alias
    Set-FileField CrossHostPath $path
    Invoke-Button CrossHostGo
    Wait-Review { (Get-Label CrossHostStatus) -like "$path*项*" } "target directory did not load: $alias $path"
    Invoke-ButtonNamed '预览'
}
function Count-CopyWrites {
    $requests = (Invoke-RestMethod "http://127.0.0.1:$proxyCtrlPort/stats" -NoProxy).requests
    @($requests | Where-Object { $_.method -eq 'POST' -and $_.path -in @('/sftp/mkdir', '/transfers') }).Count
}
function Find-FileEntry([string]$listId, [string]$entryName) {
    $list = Get-Control $listId
    if (!$list) { return $null }
    $scroll = $null
    $scrollable = $list.TryGetCurrentPattern([System.Windows.Automation.ScrollPattern]::Pattern, [ref]$scroll) -and
        $scroll.Current.VerticallyScrollable
    foreach ($percent in 0, 25, 50, 75, 100) {
        if ($scrollable) {
            try { $scroll.SetScrollPercent([System.Windows.Automation.ScrollPattern]::NoScroll, $percent) } catch {}
            Wait-Ui 120
        }
        $entries = $list.FindAll([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.Condition]::TrueCondition)
        $walker = [System.Windows.Automation.TreeWalker]::ControlViewWalker
        foreach ($entry in $entries) {
            if ($entry.Current.Name -notlike "*$entryName*") { continue }
            $item = $entry
            for ($i = 0; $item -and $i -lt 4; $i++) {
                $selection = $null
                if ($item.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$selection)) {
                    return $item
                }
                $item = $walker.GetParent($item)
            }
        }
        if (!$scrollable) { break }
    }
    return $null
}
function Select-FileRows([string]$listId, [string[]]$names) {
    for ($index = 0; $index -lt $names.Count; $index++) {
        Wait-Review { $null -ne (Find-FileEntry $listId $names[$index]) } "Missing entry $($names[$index]) in $listId"
        $row = Find-FileEntry $listId $names[$index]
        $pattern = $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        if ($index -eq 0) { $pattern.Select() } else { $pattern.AddToSelection() }
        Wait-Ui 140
    }
}
function Clear-FileRows([string]$listId) {
    $list = Get-Control $listId
    if (!$list) { return }
    $list.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object {
        try { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).RemoveFromSelection() } catch {}
    }
    Wait-Ui 150
}
function Ensure-FilePanel {
    $control = Get-Control FileRemotePath
    if (!$control -or $control.Current.IsOffscreen) { Invoke-Button FilesToggle; Wait-Ui 700 }
    Wait-Review {
        $visible = Get-Control FileRemotePath
        $visible -and !$visible.Current.IsOffscreen
    } 'File panel did not open' 15
}
function Wait-FileRemoteDirectory([string]$path) {
    Wait-Review { (Get-Control FileRemotePath).Current.IsEnabled } "Remote path disabled before $path" 20
    Set-FileField FileRemotePath $path
    Invoke-Button FileRemoteGo
    Wait-Review {
        (FilePathValue FileRemotePath) -eq $path -and (Get-Control FileRemoteNew).Current.IsEnabled
    } "Remote directory did not settle: $path" 25
}
function Wait-FileLocalDirectory([string]$path) {
    Set-FileField FileLocalPath $path
    Invoke-Button FileLocalGo
    Wait-Review {
        (FilePathValue FileLocalPath) -eq $path -and (Get-Control FileLocalNew).Current.IsEnabled
    } "Local directory did not settle: $path" 20
}
function Get-BatchField([string]$help, [string]$key) {
    if ($help -match ('(?:^|\|)' + [Regex]::Escape($key) + '=([^|]*)')) { return $Matches[1] }
    return $null
}
function Open-NativeHost([string]$alias) {
    if ((Get-Control HostsTab).Current.HelpText -ne '主机侧栏已展开') { Invoke-Button HostsTab }
    Wait-Review { (Get-Control HostsTab).Current.HelpText -eq '主机侧栏已展开' -and (Get-Control Search) } 'Host sidebar'
    $row = $null
    for ($i = 0; $i -lt 100; $i++) {
        $row = (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
            [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.Name -like "$alias*" } | Select-Object -First 1
        if ($row) { break }
        Wait-Ui 150
    }
    Assert-View ($null -ne $row) "Host row $alias"
    $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Review { (Get-Control OpenHost).Current.IsEnabled } "Open host $alias"
    Invoke-Button OpenHost
    Wait-Review { (Get-Label Bytes) -eq '已收到远端输出' } "Terminal output $alias" 30
    Invoke-Button ActivityTab
    Wait-Review { (Get-Label SessionInfo) -like "$alias*已收到远端输出*PTY  *" } "Terminal connected $alias" 30
    Invoke-Button TerminalTab
}

$testRoot = [IO.Directory]::CreateTempSubdirectory('a2sui-').FullName
$cfg = Join-Path $testRoot 'cfg'
$work = Join-Path $testRoot 'work'
$layout = Join-Path $testRoot 'layout'
$srcDir = Join-Path $testRoot 'src'
foreach ($dir in $cfg, $work, $layout, $srcDir) { [void](New-Item -ItemType Directory -Force -Path $dir) }
$runId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$containerA = "a2sui-$runId-a"
$containerB = "a2sui-$runId-b"
$portA = Get-FreePort
$portB = Get-FreePort
$daemonPort = Get-FreePort
$proxyPort = Get-FreePort
$proxyCtrlPort = Get-FreePort
$realAddr = "127.0.0.1:$daemonPort"
$proxyAddr = "127.0.0.1:$proxyPort"
$proxy = $null
$app = $null
$hw = [IntPtr]::Zero
$script:exit = 1
$sshA = $null; $sshB = $null

function Start-FixtureSshd([string]$container, [int]$port, [string]$letter, [string]$keyOut) {
    $out = Join-Path $testRoot "$container.out"
    $err = Join-Path $testRoot "$container.err"
    $proc = Start-Process -FilePath 'docker.exe' -ArgumentList @(
        'run', '--rm', '-i', '--name', $container,
        '--publish', "127.0.0.1:${port}:${port}",
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        'agent2ssh-windows-sshd:local', "$port", '/tmp/fixture-client', 'sftp', $letter
    ) -RedirectStandardOutput $out -RedirectStandardError $err -PassThru -WindowStyle Hidden
    $user = $null
    for ($i = 0; $i -lt 300 -and !$user; $i++) {
        Start-Sleep -Milliseconds 150
        if (Test-Path $out) {
            $first = Get-Content -LiteralPath $out -TotalCount 1 -ErrorAction SilentlyContinue
            if ($first -match '^READY (.+)$') { $user = $Matches[1] }
        }
    }
    if (!$user) { throw "SSH fixture $container did not start" }
    & docker.exe cp "${container}:/tmp/fixture-client" $keyOut 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) { throw "could not copy fixture key for $container" }
    return @{ Proc = $proc; User = $user }
}

function Api([string]$route, $body, [string]$method = 'Post') {
    $token = (Get-Content -Raw -LiteralPath (Join-Path $cfg 'daemon.token')).Trim()
    $request = @{ Uri = "http://$realAddr/$route"; NoProxy = $true; TimeoutSec = 60; Method = $method
                  Headers = @{ Authorization = "Bearer $token" } }
    if ($body) { $request.ContentType = 'application/json'; $request.Body = ($body | ConvertTo-Json -Depth 8 -Compress) }
    Invoke-RestMethod @request
}
function Proxy-Call([string]$op, $body) {
    $payload = @{ op = $op }
    if ($body) { foreach ($key in $body.Keys) { $payload[$key] = $body[$key] } }
    Invoke-RestMethod -Uri "http://127.0.0.1:$proxyCtrlPort/$op" -Method Post -NoProxy -TimeoutSec 5 `
        -ContentType 'application/json' -Body ($payload | ConvertTo-Json -Depth 8 -Compress)
}
function DockerSha([string]$container, [string]$path) {
    $value = (& docker.exe exec -u fixture $container sha256sum $path 2>$null | Out-String).Trim()
    if ($value -match '^([0-9a-f]{64})') { return $Matches[1] }
    throw "docker sha256sum failed: $container $path -> [$value]"
}
function RemoteSha([string]$alias, [string]$path) {
    $resp = Api 'sftp/batch' @{ host = $alias; source = 'native'
        items = @(@{ operation = 'file'; host = $alias; path = $path; action = 'checksum'; id = '0' }) }
    $row = @($resp.results) | Where-Object { $_.ok -and $_.result } | Select-Object -First 1
    if (!$row -or !$row.result.sha256) { throw "checksum failed ${alias}:${path} -> $($resp | ConvertTo-Json -Depth 6 -Compress)" }
    return ([string]$row.result.sha256).ToLowerInvariant()
}
function LocalHash([string]$path) { (Get-FileHash -LiteralPath $path).Hash.ToLowerInvariant() }
function Assert-BatchRowState([string]$state, [int]$seconds = 30) {
    Wait-Review {
        $rows = @(Find-AllByPrefix 'BatchRow_')
        $rows.Count -gt 0 -and @($rows | Where-Object { (Get-BatchField $_.Current.HelpText 'state') -eq $state }).Count -gt 0
    } "No batch row reached $state" $seconds
}
function Get-RunId {
    $title = Find-ByPrefix 'BatchTitle_'
    if ($title) { return ($title.Current.AutomationId -replace '^BatchTitle_', '') }
    return $null
}

try {
    $infoA = Start-FixtureSshd $containerA $portA 'a' (Join-Path $cfg 'clientA')
    $infoB = Start-FixtureSshd $containerB $portB 'b' (Join-Path $cfg 'clientB')
    Write-Host "UI fixture: live-a port=$portA user=$($infoA.User); live-b port=$portB user=$($infoB.User)"

    $hosts = @(
        @{ name = 'live-a'; host = '127.0.0.1'; port = $portA; user = $infoA.User; key_path = (Join-Path $cfg 'clientA'); tags = @('live'); group = 'default' },
        @{ name = 'live-b'; host = '127.0.0.1'; port = $portB; user = $infoB.User; key_path = (Join-Path $cfg 'clientB'); tags = @('live'); group = 'default' }
    )
    @{ schema_version = 1; hosts = $hosts } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8
    @'
enabled = true
window_secs = 60
default_source_per_minute = 1000
default_host_per_minute = 1000
default_tag_per_minute = 1000
default_source_max_sessions = 16
default_host_max_sessions = 16
default_tag_max_sessions = 16
'@ | Set-Content -LiteralPath (Join-Path $cfg 'execution_limits.toml') -Encoding utf8

    if ($SameHostOnly) {
        & docker.exe exec -u fixture $containerA sh -c 'mkdir -p /tmp/ui-same/source/tree/empty /tmp/ui-same/target/tree && printf source > /tmp/ui-same/source/copy.txt && printf child > /tmp/ui-same/source/tree/child.txt && printf original > /tmp/ui-same/target/copy.txt'
        if ($LASTEXITCODE -ne 0) { throw 'could not seed same-host fixture' }
        & docker.exe exec -u fixture $containerB mkdir -p /tmp/ui-same/other
        if ($LASTEXITCODE -ne 0) { throw 'could not seed cross-host destination' }
        $originalSameHash = DockerSha $containerA '/tmp/ui-same/target/copy.txt'
    }
    # Local source tree: Chinese, spaces, nested file. 1.5 MiB fits under the fixture's SFTP
    # request timeout during resume verify while still being large enough to pause mid-copy.
    $size = 1536 * 1024
    $bytes = [byte[]]::new($size); [Random]::new(11).NextBytes($bytes)
    [IO.File]::WriteAllBytes((Join-Path $srcDir '中文 数据.bin'), $bytes)
    $bytes2 = [byte[]]::new($size); [Random]::new(12).NextBytes($bytes2)
    [IO.File]::WriteAllBytes((Join-Path $srcDir 'space name.bin'), $bytes2)
    [void](New-Item -ItemType Directory -Force -Path (Join-Path $srcDir 'tree'))
    $bytes3 = [byte[]]::new($size); [Random]::new(13).NextBytes($bytes3)
    [IO.File]::WriteAllBytes((Join-Path $srcDir 'tree\嵌套 文件.bin'), $bytes3)
    $hash1 = LocalHash (Join-Path $srcDir '中文 数据.bin')
    $hash2 = LocalHash (Join-Path $srcDir 'space name.bin')
    $hash3 = LocalHash (Join-Path $srcDir 'tree\嵌套 文件.bin')

    $env:AGENT2SSH_CONFIG_DIR = $cfg
    $env:AGENT2SSH_DAEMON_ADDR = $realAddr
    $env:HOME = $work
    $env:USERPROFILE = $work
    $daemonStart = Start-Process -FilePath $cli -ArgumentList @('daemon', 'start') -WorkingDirectory (Split-Path $cli) `
        -RedirectStandardOutput (Join-Path $testRoot 'daemon-start.out') `
        -RedirectStandardError (Join-Path $testRoot 'daemon-start.err') -PassThru -WindowStyle Hidden
    if (!$daemonStart.WaitForExit(20000)) { throw 'daemon start timed out' }
    $health = Wait-Url "http://$realAddr/health" 20
    if (!$health -or !$health.ok) { throw 'isolated daemon unhealthy' }
    Write-Host "UI daemon pid=$($health.pid) real=$realAddr proxy=$proxyAddr"

    $proxy = Start-Process -FilePath $python -ArgumentList @('-u', $proxyScript,
        '--listen', "$proxyPort", '--upstream', $realAddr, '--control', "$proxyCtrlPort") `
        -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $testRoot 'proxy.out') `
        -RedirectStandardError (Join-Path $testRoot 'proxy.err')
    if (!$(Wait-Url "http://$proxyAddr/health" 15)) { throw 'fault proxy not ready' }

    # Pre-seed destination on host B for the cross-host conflict/overwrite test.
    & docker.exe exec -u fixture $containerB sh -c "mkdir -p '/tmp/ui-target'; printf 'original-B-content' > '/tmp/ui-target/中文 数据.bin'" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'could not seed host B destination' }
    $originalBHash = RemoteSha 'live-b' '/tmp/ui-target/中文 数据.bin'
    & docker.exe exec -u fixture $containerB sh -c "printf 'keep-this-file' > '/tmp/ui-target/space name.bin'"
    if ($LASTEXITCODE -ne 0) { throw 'could not seed skipped destination' }
    $skippedHash = RemoteSha 'live-b' '/tmp/ui-target/space name.bin'
    & docker.exe exec -u fixture $containerA sh -c 'mkdir /tmp/ui-case /tmp/ui-choices && touch /tmp/ui-case/One.txt /tmp/ui-case/one.txt && for n in $(seq 10 20); do touch /tmp/ui-choices/item$n; done'
    if ($LASTEXITCODE -ne 0) { throw 'could not seed case and choice fixtures' }
    $choiceRoot = Join-Path $work 'choices'
    [void][IO.Directory]::CreateDirectory($choiceRoot)
    $choiceNames = @(10..20 | ForEach-Object { "item$_" })
    foreach ($name in $choiceNames) { [IO.File]::WriteAllText((Join-Path $choiceRoot $name), 'new') }

    $appInfo = [Diagnostics.ProcessStartInfo]::new((Join-Path $pkg 'Agent2SSHNative.exe'))
    $appInfo.WorkingDirectory = $pkg
    $appInfo.UseShellExecute = $false
    $appInfo.Environment['AGENT2SSH_CONFIG_DIR'] = $cfg
    $appInfo.Environment['AGENT2SSH_DAEMON_ADDR'] = $proxyAddr
    $appInfo.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
    $appInfo.Environment['HOME'] = $work
    $appInfo.Environment['USERPROFILE'] = $work
    $app = [Diagnostics.Process]::Start($appInfo)
    for ($i = 0; $i -lt 200; $i++) {
        Wait-Ui 100
        $app.Refresh()
        if ($app.HasExited) { throw "App exited early $($app.ExitCode)" }
        $hw = $app.MainWindowHandle
        if ($hw -ne [IntPtr]::Zero) {
            $window = [System.Windows.Automation.AutomationElement]::FromHandle($hw)
            if (Get-Label PreviewStatus) { break }
        }
    }
    if ($hw -eq [IntPtr]::Zero -or !$window) { throw 'No WinUI window' }
    Wait-Review { (Get-Label PreviewStatus) -like '*回读成功*' } 'WinUI startup' 25
    Write-Host "PASS UI app launched pid=$($app.Id)"

    # ── Open host live-a terminal ───────────────────────────────────────────────
    Open-NativeHost 'live-a'
    Ensure-FilePanel
    Wait-Ui 400
    Wait-FileRemoteDirectory '/tmp'
    if ($SameHostOnly) {
        Wait-FileRemoteDirectory '/tmp/ui-same/source'
        Select-FileRows FileRemoteList @('copy.txt', 'tree')
        $beforeCopy = Count-CopyWrites
        Open-CopyPreview 'live-a' '/tmp/ui-same/source'
        Wait-Review { (Get-Label FileStatus) -like '*同一个目录*' } 'same-directory copy was not refused'
        Open-CopyPreview 'live-a' '/tmp/ui-same/source/tree/empty'
        Wait-Review { (Get-Label FileStatus) -like '*自身或其子目录*' } 'descendant copy was not refused'
        Open-CopyPreview 'live-a' '/tmp/ui-same/target'
        Wait-Review { (Get-Label ManagedBatchSummary) -like '*同主机复制*' } 'same-host preview did not open'
        Assert-View ((Get-Control ManagedConflict_0).Current.Name -eq 'copy.txt') 'missing same-host conflict row'
        Invoke-ButtonNamed '取消'
        Wait-Review { $null -eq (Get-Control ManagedBatchSummary) } 'same-host preview did not cancel'
        Assert-View ((Count-CopyWrites) -eq $beforeCopy) 'preview or cancellation submitted a write'
        Assert-View ((DockerSha $containerA '/tmp/ui-same/target/copy.txt') -eq $originalSameHash) 'cancelled copy changed the original'

        Open-CopyPreview 'live-a' '/tmp/ui-same/target'
        Wait-Review { (Get-Label ManagedBatchSummary) -like '*同主机复制*' } 'second same-host preview missing'
        Select-ComboOption ManagedConflict_0 '保留两份'
        Invoke-ButtonNamed '开始批次'
        Wait-Review {
            @((Api 'transfers' $null 'Get').transfers | Where-Object {
                $_.operation.destination_path -like '/tmp/ui-same/target/*' -and $_.status -eq 'succeeded'
            }).Count -eq 2
        } 'two same-host receipts did not succeed' 60
        Assert-View ((Count-CopyWrites) -eq ($beforeCopy + 3)) 'expected two transfer POSTs and one exclusive mkdir'
        Assert-View ((DockerSha $containerA '/tmp/ui-same/target/copy.txt') -eq $originalSameHash) 'keep both replaced original'
        Assert-View ((DockerSha $containerA '/tmp/ui-same/target/copy (1).txt') -eq
            (DockerSha $containerA '/tmp/ui-same/source/copy.txt')) 'alternate target digest differs'
        Assert-View ((DockerSha $containerA '/tmp/ui-same/target/tree/child.txt') -eq
            (DockerSha $containerA '/tmp/ui-same/source/tree/child.txt')) 'nested target digest differs'
        & docker.exe exec -u fixture $containerA test -d '/tmp/ui-same/target/tree/empty'
        Assert-View ($LASTEXITCODE -eq 0) 'nested empty directory was omitted'
        Write-Host 'PASS UI same-host copy: self and subtree refusals, cancellation, keep both, empty directory and request counts'

        Wait-FileRemoteDirectory '/tmp/ui-same/source'
        Select-FileRows FileRemoteList @('copy.txt')
        Open-CopyPreview 'live-b' '/tmp/ui-same/other'
        Wait-Review { (Get-Label ManagedBatchSummary) -like '*跨主机复制*live-b*' } 'cross-host preview missing'
        Invoke-ButtonNamed '开始批次'
        Wait-Review {
            @((Api 'transfers' $null 'Get').transfers | Where-Object {
                $_.operation.destination_path -eq '/tmp/ui-same/other/copy.txt' -and $_.status -eq 'succeeded'
            }).Count -eq 1
        } 'cross-host receipt did not succeed' 60
        Assert-View ((DockerSha $containerB '/tmp/ui-same/other/copy.txt') -eq
            (DockerSha $containerA '/tmp/ui-same/source/copy.txt')) 'cross-host copy digest differs'
        Write-Host 'PASS UI cross-host copy receipt and target SHA-256'
    } else {
    Wait-FileLocalDirectory $srcDir
    Clear-FileRows FileLocalList
    Clear-FileRows FileRemoteList
    Select-FileRows FileLocalList @('中文 数据.bin', 'space name.bin', 'tree')
    Wait-Review { (Get-Control FileUpload).Current.IsEnabled } 'Upload enabled after selection' 15
    Assert-View ((Get-Control FileParallelMode).Current.IsEnabled) 'parallel toggle should be enabled on the capable daemon'
    $toggle = (Get-Control FileParallelMode).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    if ($toggle.Current.ToggleState -ne [System.Windows.Automation.ToggleState]::On) { $toggle.Toggle(); Wait-Ui 250 }
    Assert-View ((Get-Control FileParallelism).Current.IsEnabled) 'concurrency picker enabled after parallel toggle'
    Write-Host 'PASS UI selected files, enabled parallel mode'

    # ── Confirm and start parallel upload ───────────────────────────────────────
    Invoke-Button FileUpload
    Wait-Review { $null -ne (Get-Control ManagedBatchSummary) } 'parallel preview dialog missing' 15
    $summary = Get-Label ManagedBatchSummary
    Assert-View ($summary -like '*并行传输*' -and $summary -like '*上传*' -and $summary -like '*3 个文件，1 个目录*') "preview summary: [$summary]"
    Assert-View ((Get-Control ManagedBatchConcurrency).Current.Name -match '3|并发数') 'concurrency picker present in preview'
    Write-Host "PASS UI parallel preview: $($summary -replace "`r?`n", ' / ')"
    Invoke-ButtonNamed '开始批次' 10
    Wait-Review { !(Get-Control ManagedBatchSummary) } 'preview dialog did not close after confirm' 15
    Wait-Review {
        $strip = Get-Control FileBatchProgress
        $strip -and !$strip.Current.IsOffscreen -and $strip.Current.Name -like '*并行传输*'
    } 'file panel batch strip missing after start' 20
    Write-Host "PASS UI confirmed parallel batch; strip=[$(Get-Label FileBatchProgress)]"

    # ── Open unified transfer detail ────────────────────────────────────────────
    Invoke-Button FileBatchDetail
    Wait-Review { $null -ne (Get-Control 'ManagedBatchList') } 'managed batch list missing in transfer detail' 15
    $script:batchPanel = Get-Control 'ManagedBatchList'
    Wait-Review { $null -ne (Find-ByPrefix 'BatchCard_') } 'managed batch card missing in transfer detail' 15
    Wait-Review { @(Find-AllByPrefix 'BatchRow_').Count -eq 3 } 'batch rows missing in transfer detail' 15
    Write-Host "PASS UI opened unified transfer detail (3 rows, card=$(Find-ByPrefix 'BatchCard_').Current.AutomationId)"

    # ── Pause one file, batch pause, continue unfinished ───────────────────────
    $runId = Get-RunId
    Assert-View ($runId -match '^[0-9a-f-]{36}$') "batch run id: [$runId]"
    Wait-Review {
        @(Find-AllByPrefix 'BatchRow_') | Where-Object {
            (Get-BatchField $_.Current.HelpText 'state') -eq 'Running'
        }
    } 'no running row with progress to pause' 25
    $runningRow = @(Find-AllByPrefix 'BatchRow_') | Where-Object {
        (Get-BatchField $_.Current.HelpText 'state') -eq 'Running'
    } | Select-Object -First 1
    $runningId = $runningRow.Current.AutomationId -replace '^BatchRow_', ''
    $pauseBtn = Find-ByPrefix "BatchRowPause_$runningId"
    Assert-View ($pauseBtn -and $pauseBtn.Current.IsEnabled) 'per-file pause button missing for a running file'
    $rowIdsBefore = @(@(Find-AllByPrefix 'BatchRow_') | ForEach-Object { $_.Current.AutomationId -replace '^BatchRow_', '' })
    Write-Host "PASS UI per-file pause offered for running row $runningId"

    Invoke-ByPrefix "BatchPause_$runId" 10
    Wait-Review {
        $card = Find-ByPrefix "BatchSummary_$runId"
        $card -and (Get-BatchField $card.Current.HelpText 'running') -eq 'False'
    } 'batch pause did not leave the run idle' 25
    $continue = Find-ByPrefix "BatchContinue_$runId"
    Assert-View ($continue -and $continue.Current.IsEnabled) 'continue-unfinished button missing after batch pause'
    Write-Host 'PASS UI batch pause settled; continue-unfinished offered'
    Invoke-ByPrefix "BatchContinue_$runId" 10
    # ── Close the observation view while the continued batch runs ──────────────
    $batchIds = @((Api 'transfers' $null 'Get').transfers | ForEach-Object { $_.transfer_id })
    $sawRunning = $false
    $snapText = ''
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt 15) {
        $snap = @((Api 'transfers' $null 'Get').transfers | Where-Object { $batchIds -contains $_.transfer_id })
        $snapText = ($snap | ForEach-Object { "$($_.transfer_id.Substring(0,8)):$($_.status)/$($_.bytes)/$($_.error)" }) -join '; '
        if (@($snap | Where-Object { $_.status -eq 'running' }).Count -ge 1) { $sawRunning = $true; break }
        if ($snap.Count -gt 0 -and @($snap | Where-Object { $_.status -in @('succeeded', 'failed') }).Count -eq $snap.Count) { break }
        Start-Sleep -Milliseconds 120
    }
    Assert-View $sawRunning "continued transfers did not resume running: $snapText"
    $script:batchPanel = $null
    Invoke-Button TerminalTab
    Wait-Review { $null -ne (Get-Control FileRemotePath) } 'terminal page missing' 10
    Invoke-Button FilesToggle
    Wait-Ui 300
    $before = @((Api 'transfers' $null 'Get').transfers | Where-Object { $batchIds -contains $_.transfer_id })
    Start-Sleep -Milliseconds 1200
    $after = @((Api 'transfers' $null 'Get').transfers | Where-Object { $batchIds -contains $_.transfer_id })
    $grew = $false
    $detail = @()
    $stillRunning = 0
    foreach ($row in $after) { if ($row.status -eq 'running') { $stillRunning++ } }
    foreach ($row in $before) {
        $matching = $after | Where-Object { $_.transfer_id -eq $row.transfer_id } | Select-Object -First 1
        $detail += "$($row.transfer_id.Substring(0,8)):$($row.status)/$($row.bytes)->$($matching.status)/$($matching.bytes)/$($matching.error)"
        if ($matching -and $row.status -eq 'running' -and [long]$matching.bytes -gt [long]$row.bytes) { $grew = $true }
    }
    Assert-View ($grew -or $stillRunning -gt 0) ("queue did not keep running after closing the observation view: " + ($detail -join '; '))
    Write-Host 'PASS UI closed file panel/observation view while continued transfers kept progressing'
    Ensure-FilePanel
    Wait-Review { (Get-Control FileBatchProgress).Current.Name -like '*并行传输*' } 'batch strip lost after reopening file panel' 10
    Invoke-Button FileBatchDetail
    Wait-Review { $null -ne (Get-Control 'ManagedBatchList') } 'batch list missing after reopen' 15
    $script:batchPanel = Get-Control 'ManagedBatchList'
    try {
        Wait-Review {
            $rows = @(Find-AllByPrefix 'BatchRow_') | Where-Object { (Get-BatchField $_.Current.HelpText 'batch_id') -eq $runId }
            $rows.Count -eq 3 -and @($rows | Where-Object { (Get-BatchField $_.Current.HelpText 'state') -ne 'Succeeded' }).Count -eq 0
        } 'batch did not finish after continue' 120
    } catch {
        foreach ($r in @(Find-AllByPrefix 'BatchRow_')) { Write-Host "DEBUG row name=[$($r.Current.Name)] help=[$($r.Current.HelpText)]" }
        Write-Host "DEBUG status=[$(Get-Label FileStatus)] strip=[$(Get-Label FileBatchProgress)]"
        throw
    }
    foreach ($rid in $rowIdsBefore) {
        $same = Find-ByPrefix "BatchRow_$rid"
        Assert-View ($same -and $same.Current.HelpText -like "*transfer_id=$rid*") "row $rid lost its original transfer id"
    }
    $resumedOk = @(@(Find-AllByPrefix 'BatchRow_') | Where-Object {
        (Get-BatchField $_.Current.HelpText 'batch_id') -eq $runId -and
        (Get-BatchField $_.Current.HelpText 'resumed_from') -notin @($null, '', '0')
    }).Count -ge 1
    Assert-View $resumedOk 'no resumed upload row reported a resume offset > 0'
    Write-Host "PASS UI continued unfinished batch; all 3 rows succeeded with original ids"

    # Server-side content for the parallel upload.
    $script:batchPanel = $null
    Invoke-Button TerminalTab
    Ensure-FilePanel
    Wait-Review {
        $strip = Get-Label FileBatchProgress
        $strip -like '*已完成*'
    } 'file panel strip did not show completion' 20
    Assert-View ((RemoteSha 'live-a' '/tmp/中文 数据.bin') -eq $hash1) 'remote Chinese file hash mismatch'
    Assert-View ((RemoteSha 'live-a' '/tmp/space name.bin') -eq $hash2) 'remote space file hash mismatch'
    Assert-View ((RemoteSha 'live-a' '/tmp/tree/嵌套 文件.bin') -eq $hash3) 'remote nested file hash mismatch'
    Write-Host 'PASS UI parallel upload finished; daemon-side SHA-256 matches all 3 files'

    Invoke-Button TerminalTab
    Ensure-FilePanel
    Wait-Review { $null -ne (Find-FileEntry FileRemoteList '中文 数据.bin') } 'completed batch did not refresh the remote pane still at /tmp' 20
    Write-Host 'PASS UI remote pane at destination refreshed after completion'

    Clear-FileRows FileRemoteList
    Select-FileRows FileRemoteList @('ui-case')
    Invoke-Button FileDownload
    Wait-Review { (Get-Label FileStatus) -like '*目标路径冲突*' } 'case-only aliases not rejected'
    Assert-View (!(Test-Path (Join-Path $srcDir 'ui-case'))) 'collision created a partial directory'
    Write-Host 'PASS UI refused nested Windows path collision before creating a directory'

    # ── Cross-host copy: choose host B, browse /tmp/ui-target, cancel overwrite ─
    Clear-FileRows FileRemoteList
    Wait-Review { (Find-FileEntry FileRemoteList '中文 数据.bin') } 'remote file row missing for cross-host copy'
    Select-FileRows FileRemoteList @('中文 数据.bin', 'tree')
    Wait-Review { (Get-Control FileCrossHostCopy).Current.IsEnabled } 'cross-host copy button disabled' 10
    Invoke-Button FileCrossHostCopy
    Wait-Review { $null -ne (Get-Control CrossHostHost) } 'cross-host chooser dialog missing' 15
    Assert-View ((Get-Control CrossHostHost).Current.IsEnabled) 'destination host picker disabled'
    Select-ComboOption CrossHostHost 'live-b'
    Set-FileField CrossHostPath '/tmp/ui-target'
    Invoke-Button CrossHostGo
    Wait-Review {
        $status = Get-Label CrossHostStatus
        $status -like '*/tmp/ui-target*' -and $status -like '*项*'
    } 'destination directory did not load in chooser' 25
    Write-Host "PASS UI cross-host chooser loaded target: [$(Get-Label CrossHostStatus)]"
    Invoke-ButtonNamed '预览' 10
    Wait-Review { $null -ne (Get-Control ManagedBatchSummary) } 'cross-host preview missing' 20
    $xSummary = Get-Label ManagedBatchSummary
    Assert-View ($xSummary -like '*跨主机复制*' -and $xSummary -like '*live-b*') "cross-host preview summary: [$xSummary]"
    $replacements = Get-Label ManagedConflictSummary
    Assert-View ($replacements -like '*同名*' -or $replacements -like '*中文 数据.bin*') "cross-host replacements: [$replacements]"
    Assert-View ((Find-ButtonNamed '开始批次' 5) -ne $null) 'overwrite confirmation button missing'
    Write-Host "PASS UI cross-host preview: $($xSummary -replace "`r?`n", ' / ') | replacements=[$($replacements -replace "`r?`n", ', ')]"
    Invoke-ButtonNamed '取消' 8
    Wait-Review { $null -eq (Get-Control ManagedBatchSummary) } 'preview dialog did not close on cancel' 15
    Wait-Ui 400
    Assert-View ((RemoteSha 'live-b' '/tmp/ui-target/中文 数据.bin') -eq $originalBHash) 'cancelled overwrite changed the destination'
    Write-Host 'PASS UI cancelled cross-host overwrite; destination content unchanged'

    # ── Cross-host copy: explicit overwrite + directory tree ───────────────────
    Clear-FileRows FileRemoteList
    Select-FileRows FileRemoteList @('中文 数据.bin', 'tree', 'space name.bin')
    Wait-Review { (Get-Control FileCrossHostCopy).Current.IsEnabled } 'cross-host copy unavailable for second attempt' 10
    Invoke-Button FileCrossHostCopy
    Wait-Review { $null -ne (Get-Control CrossHostHost) } 'cross-host chooser missing (second)' 15
    Select-ComboOption CrossHostHost 'live-b'
    Set-FileField CrossHostPath '/tmp/ui-target'
    Invoke-Button CrossHostGo
    Wait-Review { (Get-Label CrossHostStatus) -like '*/tmp/ui-target*' -and (Get-Label CrossHostStatus) -like '*项*' } 'dest dir did not reload' 25
    Invoke-ButtonNamed '预览' 10
    Wait-Review { (Get-Label ManagedBatchSummary) -like '*跨主机复制*' } 'cross-host preview missing (second)' 20
    $replace = @((Get-Control ManagedConflict_0), (Get-Control ManagedConflict_1)) |
        Where-Object { $_.Current.Name -eq '中文 数据.bin' } | Select-Object -First 1
    Assert-View ($null -ne $replace) 'missing per-file overwrite option'
    Select-ComboOption $replace.Current.AutomationId '覆盖'
    Invoke-ButtonNamed '开始批次' 10
    Wait-Review { $null -eq (Get-Control ManagedBatchSummary) } 'cross-host preview dialog did not close after confirm' 15
    Wait-Review {
        $strip = Get-Control FileBatchProgress
        $strip -and !$strip.Current.IsOffscreen -and $strip.Current.Name -like '*跨主机复制*'
    } 'cross-host batch strip missing after start' 20
    Invoke-Button FileBatchDetail
    $script:batchPanel = $null
    Wait-Review { $null -ne (Get-Control 'ManagedBatchList') } 'cross-host batch panel missing' 20
    $script:batchPanel = Get-Control 'ManagedBatchList'
    Wait-Review {
        @(Find-AllByPrefix 'BatchTitle_') | Where-Object { $_.Current.Name -like '*跨主机复制*' }
    } 'cross-host batch card title missing' 20
    $exTitle = @(Find-AllByPrefix 'BatchTitle_') | Where-Object { $_.Current.Name -like '*跨主机复制*' } | Select-Object -First 1
    $exRunId = $exTitle.Current.AutomationId -replace '^BatchTitle_', ''
    Wait-Review {
        $rows = @(Find-AllByPrefix 'BatchRow_') | Where-Object { (Get-BatchField $_.Current.HelpText 'batch_id') -eq $exRunId }
        $rows.Count -ge 2 -and @($rows | Where-Object { (Get-BatchField $_.Current.HelpText 'state') -ne 'Succeeded' }).Count -eq 0
    } 'cross-host rows did not succeed' 150
    $exchangeRow = @(Find-AllByPrefix 'BatchRow_') | Where-Object { (Get-BatchField $_.Current.HelpText 'batch_id') -eq $exRunId } | Select-Object -First 1
    Write-Host "PASS UI cross-host batch rows: $(($exchangeRow.Current.HelpText))"
    Assert-View ((RemoteSha 'live-b' '/tmp/ui-target/中文 数据.bin') -eq $hash1) 'cross-host overwritten target hash != source'
    Assert-View ((RemoteSha 'live-b' '/tmp/ui-target/tree/嵌套 文件.bin') -eq $hash3) 'cross-host nested tree file missing/mismatch'
    Assert-View ((RemoteSha 'live-b' '/tmp/ui-target/中文 数据.bin') -ne $originalBHash) 'cross-host target was not actually overwritten'
    Write-Host 'PASS UI cross-host copy overwrote conflicting file and copied recursive directory'
    Assert-View ((RemoteSha 'live-b' '/tmp/ui-target/space name.bin') -eq $skippedHash) 'skipped file changed'
    Assert-View (@((Api 'transfers' $null 'Get').transfers | Where-Object {
        $_.operation.destination_path -eq '/tmp/ui-target/space name.bin'
    }).Count -eq 0) 'skipped file was submitted'
    Write-Host 'PASS UI skipped file retained original SHA-256 with no transfer record'

    Invoke-Button TerminalTab
    Ensure-FilePanel
    Wait-FileRemoteDirectory '/tmp/ui-choices'
    Wait-FileLocalDirectory $choiceRoot
    Select-FileRows FileLocalList $choiceNames
    Invoke-Button FileUpload
    Wait-Review { (Get-Label ManagedConflictSummary) -like '*同名项目*' } 'missing conflict pages'
    Invoke-Button ManagedConflictNext
    Select-ComboOption ManagedConflict_10 '覆盖'
    Invoke-Button ManagedConflictPrevious
    Invoke-Button ManagedConflictNext
    $last = Get-Control ManagedConflict_10
    $selected = $last.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).GetCurrentSelection()
    Assert-View ($selected.Count -eq 1 -and $selected[0].Current.Name -eq '覆盖') 'last row lost its explicit decision after paging'
    Invoke-ButtonNamed '取消' 8
    Wait-Review { $null -eq (Get-Control ManagedBatchSummary) } 'paged preview did not cancel'
    Wait-FileRemoteDirectory '/tmp'
    Wait-FileLocalDirectory $srcDir
    Write-Host 'PASS UI paged choices retained across navigation'

    # ── Old daemon capability: entries disabled with a reason ──────────────────
    $healthNow = Api 'health' $null 'Get'
    $stripped = @($healthNow.capabilities | Where-Object { $_ -notin @('sftp.managed_transfers', 'sftp.managed_exchange', 'sftp.mkdir_exclusive') })
    $copy = @{}
    foreach ($prop in $healthNow.PSObject.Properties) { $copy[$prop.Name] = $prop.Value }
    $copy.capabilities = $stripped
    Proxy-Call 'set' @{ rules = @{ '/health' = @{ mode = 'respond'; status = 200; content_type = 'application/json';
        body = ($copy | ConvertTo-Json -Depth 6 -Compress) } } } | Out-Null
    Ensure-FilePanel
    Invoke-Button FileRemoteGo
    Wait-Review { !(Get-Control FileParallelMode).Current.IsEnabled } 'parallel toggle still enabled on old capability' 20
    Clear-FileRows FileRemoteList
    Select-FileRows FileRemoteList @('中文 数据.bin')
    Wait-Review { !(Get-Control FileCrossHostCopy).Current.IsEnabled } 'cross-host button still enabled on old capability' 10
    Assert-View (!(Get-Control FileParallelMode).Current.IsEnabled) 'parallel toggle should be disabled on old capability'
    Assert-View ((Get-Control FileParallelMode).Current.HelpText -like '*sftp.managed_transfers*') "parallel toggle reason missing: [$((Get-Control FileParallelMode).Current.HelpText)]"
    Assert-View ((Get-Control FileCrossHostCopy).Current.HelpText -like '*sftp.managed_exchange*') "cross-host reason missing: [$((Get-Control FileCrossHostCopy).Current.HelpText)]"
    Write-Host 'PASS UI old capability disabled parallel/cross-host entries with reasons'
    Proxy-Call 'reset' @{ rules = $true } | Out-Null

    }
    # ── Clean exit ──────────────────────────────────────────────────────────────
    $app.Refresh()
    [void]$app.CloseMainWindow()
    $confirm = $null
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt 8 -and !$confirm -and !$app.HasExited) {
        try { $confirm = Find-ButtonNamed '退出' 1 } catch { $confirm = $null }
        if (!$confirm -and !$app.HasExited) { Start-Sleep -Milliseconds 200; $app.Refresh() }
    }
    if ($confirm) { $confirm.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() }
    $closed = $app.WaitForExit(15000) -and $app.ExitCode -eq 0
    Assert-View $closed "app did not close cleanly (exited=$($app.HasExited) code=$(try { $app.ExitCode } catch { '?' }))"
    Write-Host 'PASS UI candidate app closed cleanly'
    $script:exit = 0
}
catch {
    $script:fail = $_.Exception.Message
    Write-Host "FAIL UI: $($_.Exception.Message)"
    Write-Host $_.ScriptStackTrace
}
finally {
    try {
        if ($app -and !$app.HasExited) { $app.Kill() }
    } catch {}
    try {
        if ($proxy -and !$proxy.HasExited) { $proxy.Kill() }
    } catch {}
    try {
        $env:AGENT2SSH_CONFIG_DIR = $cfg
        $env:AGENT2SSH_DAEMON_ADDR = $realAddr
        $stop = Start-Process -FilePath $cli -ArgumentList @('daemon', 'stop') -WorkingDirectory (Split-Path $cli) -PassThru -WindowStyle Hidden
        if (!$stop.WaitForExit(10000)) { try { $stop.Kill() } catch {} }
    } catch {}
    foreach ($container in @($containerA, $containerB)) { try { & docker.exe rm -f $container *> $null } catch {} }
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved) -like 'a2sui-*') {
        try { Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue } catch {}
    }
}
$result = [ordered]@{
    package = $pkg
    exit = $script:exit
    failure = $script:fail
    finished_at = (Get-Date).ToString('o')
}
# Evidence is written before cleanup removes the temp dir.
$result | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $outDir 'ui-result.json') -Encoding utf8
if ($script:exit -ne 0) {
    Write-Host "UI_EXIT=1 failure=$($script:fail)"
}
exit $script:exit
