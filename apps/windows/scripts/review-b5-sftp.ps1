#requires -Version 7.3
<#
.SYNOPSIS
    Verifies advanced terminal SFTP in a WinUI directory package using isolated OpenSSH.
.EXAMPLE
    pwsh -STA -File .\scripts\review-b5-sftp.ps1 -Package C:\packages\Agent2SSH -OutputDirectory C:\evidence\b5-sftp
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Run with pwsh -STA.' }
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
[Console]::OutputEncoding = [Text.UTF8Encoding]::new()
$pkg = (Resolve-Path -LiteralPath $Package).Path
$exe = Join-Path $pkg 'Agent2SSHNative.exe'
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
$daemon = Join-Path $pkg 'tools\agent2ssh-daemon.exe'
foreach ($binary in @($exe, $cli, $daemon)) {
    if (!(Test-Path -LiteralPath $binary -PathType Leaf)) { throw "Missing package binary $binary" }
}
$docker = (Get-Command docker.exe).Source
$python = (Get-Command python).Source
& $docker image inspect agent2ssh-windows-sshd:local *> $null
if ($LASTEXITCODE -ne 0) { throw 'Missing local Docker image agent2ssh-windows-sshd:local' }
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $pkg) "b5-sftp-ui-$(Get-Date -Format 'yyyyMMdd-HHmmss')" }
$outDir = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$testRoot = [IO.Directory]::CreateTempSubdirectory('a2s-b5-sftp-').FullName
$cfg = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'layout')).FullName
$homeDir = [IO.Directory]::CreateDirectory((Join-Path $testRoot 'home')).FullName
$checks = [Collections.Generic.List[object]]::new()
$scope = [System.Windows.Automation.TreeScope]::Descendants
$window = $app = $proxy = $failure = $null
$daemonReady = $false

function Check($Condition, [string]$Message) {
    if (!$Condition) { throw $Message }
}
function Pass([string]$Name, $Evidence) {
    $checks.Add([ordered]@{ case = $Name; evidence = $Evidence })
    Write-Host "PASS $Name"
}
function Await([scriptblock]$Condition, [string]$Message, [int]$Seconds = 20) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $Condition) { return } }
        catch [System.Windows.Automation.ElementNotAvailableException] {}
        Start-Sleep -Milliseconds 130
    } while ($timer.Elapsed.TotalSeconds -lt $Seconds)
    throw $Message
}
function Free-Port {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
function Start-Child([string]$File, [string[]]$Arguments, [string]$Working, [hashtable]$ChildEnvironment, [bool]$Hidden) {
    $info = [Diagnostics.ProcessStartInfo]::new($File)
    $info.WorkingDirectory = $Working
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $Hidden
    foreach ($item in $Arguments) { [void]$info.ArgumentList.Add($item) }
    foreach ($key in $ChildEnvironment.Keys) { $info.Environment[$key] = $ChildEnvironment[$key] }
    [Diagnostics.Process]::Start($info)
}
function Docker-Checked([string[]]$Arguments) {
    $output = & $docker @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) { throw "Docker $($Arguments[0]) failed. $output" }
    $output
}
function Start-Sshd([string]$Container, [int]$Port, [string]$Side, [string]$Key) {
    $log = Join-Path $outDir "$Container.out"
    $errLog = Join-Path $outDir "$Container.err"
    $arguments = @('run', '--rm', '-i', '--name', $Container, '--publish', ("127.0.0.1:{0}:{0}" -f $Port),
        '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0', 'agent2ssh-windows-sshd:local', "$Port", '/tmp/fixture-client', 'sftp', $Side)
    $process = Start-Process -FilePath $docker -ArgumentList $arguments -WorkingDirectory $testRoot -WindowStyle Hidden `
        -PassThru -RedirectStandardOutput $log -RedirectStandardError $errLog
    Await { !$process.HasExited -and (Get-Content -LiteralPath $log -TotalCount 1) -eq 'READY fixture' } "OpenSSH fixture $Container did not start" 35
    Docker-Checked @('cp', ('{0}:/tmp/fixture-client' -f $Container), $Key) | Out-Null
}
function Seed([string]$Container, [string]$Side) {
    # Encode Unicode path components to keep the Docker CLI independent of the host locale.
    $name = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($firstName))
    $seed = @'
import base64,pathlib,sys
root=pathlib.Path(sys.argv[1]); name=base64.b64decode(sys.argv[2]).decode()
root.mkdir(); (root/'nested').mkdir(); (root/'bulk').mkdir()
for relative in [name,'second.txt','nested/located target.txt']:
    path=root/relative; path.write_text(sys.argv[3]); path.chmod(0o640)
(root/'link').symlink_to(name); (root/'dangling').symlink_to('missing.txt')
if sys.argv[3]=='a':
    for i in range(205): (root/'bulk'/f'{i:03}.dat').touch()
'@
    Docker-Checked @('exec', '-u', 'fixture', $Container, 'python3', '-c', $seed, $folder, $name, $Side) | Out-Null
}
function Remote-Modes([string]$Container) {
    # Keep the stat output itself for evidence.
    @(Docker-Checked @('exec', '-u', 'fixture', $Container, 'stat', '-c', '%a', '--', "$folder/$firstName", "$folder/second.txt")) -join ','
}
function Proxy-Control($Body) {
    Invoke-RestMethod "http://127.0.0.1:$proxyControl/control" -NoProxy -Method Post -TimeoutSec 6 `
        -ContentType application/json -Body ($Body | ConvertTo-Json -Depth 8 -Compress)
}
function Trace {
    (Invoke-RestMethod "http://127.0.0.1:$proxyControl/stats" -NoProxy -TimeoutSec 6).requests
}
function Advanced-Trace([string]$Operation) { Trace | Where-Object { $_.semantic -eq $Operation } }
function Health([string]$Address) {
    try { Invoke-RestMethod "http://$Address/health" -NoProxy -TimeoutSec 2 } catch { $null }
}
function By-Id([string]$Id) {
    $match = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
    $element = $window.FindFirst($scope, $match)
    if ($element) { return $element }
    $owner = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)
    [System.Windows.Automation.AutomationElement]::RootElement.FindFirst($scope, [System.Windows.Automation.AndCondition]::new($match, $owner))
}
function Label([string]$Id) { if ($node = By-Id $Id) { [string]$node.Current.Name } }
function Click([string]$Id) {
    Await { ($node = By-Id $Id) -and $node.Current.IsEnabled -and !$node.Current.IsOffscreen } "Unavailable control $Id"
    (By-Id $Id).GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Start-Sleep -Milliseconds 160
}
function Field([string]$Id) { (By-Id $Id).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern) }
function Set-Field([string]$Id, [string]$Value) { (Field $Id).SetValue($Value) }
function Menu([string]$Action) { Click FileAdvancedMenu; Click "FileAdvanced$Action" }
function Navigate-Remote([string]$Path) {
    Set-Field FileRemotePath $Path
    Click FileRemoteGo
    Await { (By-Id FileRemoteNew).Current.IsEnabled -and (Field FileRemotePath).Current.Value -ceq $Path } "Directory $Path did not settle"
}
function Open-Host([string]$Alias) {
    if (!($sidebar = By-Id HostList) -or $sidebar.Current.IsOffscreen) { Click HostsTab }
    Await { ($list = By-Id HostList) -and @($list.FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -like "$Alias*" }).Count -eq 1 } "Host $Alias missing"
    $row = (By-Id HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -like "$Alias*" }
    $row.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Click OpenHost
    Await { (Label Bytes) -eq '已收到远端输出' } "Terminal $Alias did not receive SSH output" 30
    if (!($path = By-Id FileRemotePath) -or $path.Current.IsOffscreen) { Click FilesToggle }
    Await { (Label FileTarget) -like "*$Alias*" -and (By-Id FileRemotePath).Current.IsEnabled } "$Alias file panel not ready"
    if (($sidebar = By-Id HostList) -and !$sidebar.Current.IsOffscreen) { Click HostsTab }
}
function Switch-Tab([int]$Number, [string]$Alias) {
    (By-Id "TerminalSessionTab$Number").GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Await { (Label FileTarget) -like "*$Alias*" } "Wrong active terminal after selecting $Alias" 8
}
function Selection([string]$Name) {
    $match = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'FileRowName')
    $row = (By-Id FileRemoteList).FindAll($scope, $match) | Where-Object { $_.Current.Name -ceq $Name } | Select-Object -First 1
    $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
    for ($depth = 0; $row -and $depth -lt 8; $depth++) {
        $pattern = $null
        if ($row.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) { return $pattern }
        $row = $walker.GetParent($row)
    }
}
function Select-Remote([string[]]$Names) {
    for ($index = 0; $index -lt $Names.Count; $index++) {
        Await { $null -ne (Selection $Names[$index]) } "Missing remote file $($Names[$index])"
        $pattern = Selection $Names[$index]
        if ($index -eq 0) { $pattern.Select() } else { $pattern.AddToSelection() }
        Start-Sleep -Milliseconds 110
    }
}
function Search-Remote([string]$Glob, [string]$Status) {
    Set-Field FileAdvancedGlob $Glob
    Click FileAdvancedSearchRun
    Await { (Label FileAdvancedStatus) -like $Status } "Unexpected search status for $Glob"
}
function Start-Chmod([string]$Mode, [string[]]$Names) {
    Select-Remote $Names
    Menu Stat
    Await { (Label FileAdvancedStatus) -like "已读取 $($Names.Count) 项*" -and (By-Id FileAdvancedMode).Current.IsEnabled } 'Mode stat did not finish'
    Set-Field FileAdvancedMode $Mode
    Click FileAdvancedPreview
    Check ((Label FileAdvancedChange-0) -like "*→ $Mode") 'Mode preview did not show the intended change'
    Click FileAdvancedConfirm
}
function Pending-Chmod {
    $rows = Invoke-RestMethod "http://$realAddr/approvals" -NoProxy -Headers $headers -TimeoutSec 5
    $rows |
        Where-Object { $_.status -eq 'pending' -and $_.host -eq 'b5-sftp-a' -and $_.command -like 'sftp chmod *' }
}
function Decide-Chmod([string]$Decision) {
    Await { @(Pending-Chmod).Count -eq 1 } "No isolated chmod approval for $Decision" 18
    $card = Pending-Chmod
    if (!($button = By-Id ReviewCloseButton) -or $button.Current.IsOffscreen) { Click ApprovalsTab }
    Click "$Decision-$($card.id)"
    Await { @(Pending-Chmod | Where-Object id -EQ $card.id).Count -eq 0 } "Approval $($card.id) is still pending" 10
    $card.id
}
function Set-Fault([string]$Path, [hashtable]$Rule) {
    Proxy-Control @{ op = 'set'; rules = @{ $Path = $Rule } } | Out-Null
}

$runId = [Guid]::NewGuid().ToString('N').Substring(0, 8)
$containerA = "a2s-b5-sftp-$runId-a"
$containerB = "a2s-b5-sftp-$runId-b"
$portA, $portB, $daemonPort, $proxyPort, $proxyControl = 1..5 | ForEach-Object { Free-Port }
$realAddr = "127.0.0.1:$daemonPort"
$proxyAddr = "127.0.0.1:$proxyPort"
$daemonEnvironment = @{ AGENT2SSH_CONFIG_DIR = $cfg; AGENT2SSH_DAEMON_ADDR = $realAddr; AGENT2SSH_LAYOUT_DIR = $layout;
    HOME = $homeDir; USERPROFILE = $homeDir }
$folder = '/tmp/b5-sftp'
$firstName = 'with space 中文.txt'
$both = @($firstName, 'second.txt')

try {
    $keyA = Join-Path $cfg 'client-a'
    $keyB = Join-Path $cfg 'client-b'
    Start-Sshd $containerA $portA a $keyA
    Start-Sshd $containerB $portB b $keyB
    Seed $containerA a
    Seed $containerB b
    @{ schema_version = 1; hosts = @(
        @{ name = 'b5-sftp-a'; host = '127.0.0.1'; port = $portA; user = 'fixture'; key_path = $keyA; group = 'default' }
        @{ name = 'b5-sftp-b'; host = '127.0.0.1'; port = $portB; user = 'fixture'; key_path = $keyB; group = 'default' }
    ) } | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8
    @'
[[policies]]
name="b5 advanced SFTP"
hosts=["b5-sftp-a"]
command_pattern="sftp chmod *"
requires_approval=true
ttl_secs=55
'@ | Set-Content -LiteralPath (Join-Path $cfg 'approval_policies.toml') -Encoding utf8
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
    '{"Version":1,"Standard":{"FileHeight":0.60}}' | Set-Content -LiteralPath (Join-Path $layout 'layout.json') -Encoding utf8

    $launcher = Start-Child $cli @('daemon','start') (Split-Path -Parent $cli) $daemonEnvironment $true
    Check ($launcher.WaitForExit(20000) -and $launcher.ExitCode -eq 0) 'Isolated daemon start failed'
    $daemonReady = $true
    Await { $null -ne (Health $realAddr) } 'Isolated daemon health unavailable'
    $realHealth = Health $realAddr
    $reportedCfg = $realHealth.config_dir -replace '^\\\\\?\\',''
    Check ([IO.Path]::GetFullPath($reportedCfg) -eq $cfg -and $realHealth.capabilities -contains 'sftp.terminal.advanced') 'Wrong daemon config or missing advanced capability'
    $headers = @{ Authorization = 'Bearer ' + (Get-Content -LiteralPath (Join-Path $cfg 'daemon.token') -Raw).Trim() }
    $proxy = Start-Child $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$proxyPort", '--upstream',
        $realAddr, '--control', "$proxyControl", '--semantic-trace') $testRoot @{} $true
    Await { $null -ne (Health $proxyAddr) } 'Fixture proxy unavailable'
    $realHealth.capabilities = @($realHealth.capabilities | Where-Object { $_ -ne 'sftp.terminal.advanced' })
    Set-Fault '/health' @{ mode='respond'; exact=$true; body=($realHealth | ConvertTo-Json -Depth 12 -Compress) }
    $appEnvironment = $daemonEnvironment.Clone()
    $appEnvironment.AGENT2SSH_DAEMON_ADDR = $proxyAddr
    $app = Start-Child $exe @() $pkg $appEnvironment $false
    Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'No WinUI candidate window'
    $window = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    Await { (Label PreviewStatus) -like '*回读成功*' } 'WinUI did not bind to the isolated daemon'
    $window.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).SetWindowVisualState([System.Windows.Automation.WindowVisualState]::Maximized)
    Open-Host 'b5-sftp-a'
    Navigate-Remote $folder
    Check (!(By-Id FileAdvancedMenu).Current.IsEnabled -and (By-Id FileAdvancedMenu).Current.HelpText -like '*sftp.terminal.advanced*') 'Capability-gated button was enabled or lacked a reason'
    Pass 'advanced disabled for old capability set' (By-Id FileAdvancedMenu).Current.HelpText
    Proxy-Control @{ op = 'clear' } | Out-Null
    Navigate-Remote $folder
    Await { (By-Id FileAdvancedMenu).Current.IsEnabled } 'Restored capability was not reflected'

    Menu Search
    Search-Remote '*.absent' '找到 0 项*'
    Check (!(By-Id FileAdvancedResult-0)) 'Empty search displayed a stale row'
    Search-Remote '*.dat' '*已截断*'
    $truncated = Label FileAdvancedStatus
    Search-Remote '*中文.txt' '找到 1 项*'
    $unicodeResult = Label FileAdvancedResult-0
    Check ($unicodeResult -ceq "$folder/$firstName") 'Unicode or spaces changed in search result'
    Search-Remote '*located target.txt' '找到 1 项*'
    Click FileAdvancedResult-0
    Await { (Field FileRemotePath).Current.Value -ceq "$folder/nested" -and (Selection 'located target.txt').Current.IsSelected } 'Nested search result was not selected on the source pane'
    Pass 'glob empty, truncated, Unicode and same-pane locate' @{ truncated = $truncated; unicode = $unicodeResult; directory = (Field FileRemotePath).Current.Value }

    Navigate-Remote $folder
    Select-Remote @('link')
    Menu Readlink
    Await { (Label FileAdvancedLinkTarget) -ceq $firstName } 'Link target differs from the real relative target'
    Click FileAdvancedClose
    Menu Resolve
    Await { (Label FileAdvancedPath) -ceq "$folder/$firstName" } 'Canonical link path differs from actual file'
    Click FileAdvancedClose
    Select-Remote @('dangling')
    Menu Readlink
    Await { (Label FileAdvancedStatus) -like '*不存在*' -and (Label FileAdvancedLinkTarget) -ceq 'missing.txt' } 'Dangling link was not reported'
    Click FileAdvancedClose
    Docker-Checked @('exec','-u','fixture',$containerA,'rm',"$folder/dangling") | Out-Null
    Menu Readlink
    Await { (Label FileAdvancedStatus) -and (Label FileAdvancedStatus) -notlike '*正在*' -and !(By-Id FileAdvancedLinkTarget) } 'Expected an error for the removed link'
    Pass 'readlink, realpath, dangling and removed link' (Label FileAdvancedStatus)
    Click FileAdvancedClose

    Start-Chmod '0600' $both
    $rejected = Decide-Chmod Reject
    Await { (By-Id FileAdvancedRefresh).Current.IsEnabled -and !(By-Id FileAdvancedMode).Current.IsEnabled } 'Rejected preview was left active'
    Check ((Remote-Modes $containerA) -ceq '640,640' -and @(Advanced-Trace commit_chmod).Count -eq 0) 'Reject sent a commit or changed remote permissions'
    Pass 'rejected authorizations produce zero commits' @{ approval = $rejected; modes = (Remote-Modes $containerA); commits = 0 }
    Click FileAdvancedClose

    Start-Chmod '0600' $both
    $approved = @(Decide-Chmod Approve)
    Check ((Remote-Modes $containerA) -ceq '640,640') 'Prepare modified a file before the full batch was authorized'
    $approved += Decide-Chmod Approve
    Await { (Label FileAdvancedStatus) -like '已验证 2 项*' } 'Both commit results were not verified'
    Check ((Remote-Modes $containerA) -ceq '600,600' -and @(Advanced-Trace commit_chmod).Count -eq 1) 'Expected exactly one verified commit'
    Pass 'two approval cards and one verified dual-file chmod' @{ approvals = $approved; modes = (Remote-Modes $containerA); commits = 1 }
    Click FileAdvancedClose

    Start-Chmod '0640' $both
    $null = Decide-Chmod Approve
    Docker-Checked @('exec','-u','fixture',$containerA,'chmod','644',"$folder/second.txt") | Out-Null
    $null = Decide-Chmod Approve
    Await { (Label FileAdvancedStatus) -like '*权限变更被拒绝*' } 'Metadata conflict was not shown'
    Check ((Remote-Modes $containerA) -ceq '600,644' -and @(Advanced-Trace commit_chmod).Count -eq 2) 'Stale batch changed a file or retried'
    Pass 'external metadata change refuses the whole batch' @{ modes = (Remote-Modes $containerA); commits = 2; status = (Label FileAdvancedStatus) }
    Click FileAdvancedClose

    $advancedRoute = @(Advanced-Trace commit_chmod)[0].path
    Open-Host 'b5-sftp-b'
    Navigate-Remote $folder
    Switch-Tab 1 'b5-sftp-a'
    Set-Fault $advancedRoute @{ mode='delay'; operation='search'; exact=$true; times=1; seconds=4 }
    Menu Search
    Set-Field FileAdvancedGlob '*中文.txt'
    Click FileAdvancedSearchRun
    Await { @(Advanced-Trace search | Where-Object mode -EQ delay).Count -eq 1 } 'Search did not reach delayed reply proxy'
    Switch-Tab 2 'b5-sftp-b'
    Start-Sleep -Seconds 5
    Check (!(By-Id FileAdvancedClose) -and (Field FileRemotePath).Current.Value -ceq $folder) 'Delayed result painted on tab B'
    Switch-Tab 1 'b5-sftp-a'
    Check (!(By-Id FileAdvancedClose)) 'Canceled search returned when switching back'
    Start-Chmod '0640' @($firstName)
    Await { @(Pending-Chmod).Count -eq 1 } 'No approval pending for tab-switch test'
    Switch-Tab 2 'b5-sftp-b'
    $null = Decide-Chmod Approve
    Await { @(Advanced-Trace prepare_chmod).Count -eq 4 } 'Canceled prepare workflow never received its daemon outcome'
    Switch-Tab 1 'b5-sftp-a'
    Check (!(By-Id FileAdvancedClose) -and @(Advanced-Trace commit_chmod).Count -eq 2 -and
        (Remote-Modes $containerA) -ceq '600,644' -and (Remote-Modes $containerB) -ceq '640,640') 'Switched-out authorization sent a commit or painted a stale result'
    Pass 'switching tabs invalidates delayed search and pending authorization' @{ a = (Remote-Modes $containerA); b = (Remote-Modes $containerB); commits = 2 }

    Proxy-Control @{ op = 'clear' } | Out-Null
    Set-Fault $advancedRoute @{ mode='drop'; operation='commit_chmod'; exact=$true; times=1 }
    Start-Chmod '0640' $both
    $statBefore = @(Advanced-Trace stat).Count
    $null = Decide-Chmod Approve
    $null = Decide-Chmod Approve
    Await { (Label FileAdvancedStatus) -like '*只读核对的当前权限*' } 'Lost result was not reconciled by a read-only stat'
    Check (!(By-Id FileAdvancedConfirm).Current.IsEnabled -and !(By-Id FileAdvancedMode).Current.IsEnabled) 'Lost commit left a replayable plan'
    Check ((Remote-Modes $containerA) -ceq '640,640' -and @(Advanced-Trace commit_chmod).Count -eq 3 -and
        @(Advanced-Trace commit_chmod | Where-Object mode -EQ drop).Count -eq 1 -and @(Advanced-Trace stat).Count -eq ($statBefore + 1)) 'Lost commit was resent or did not produce exactly one read-back'
    Pass 'lost commit reply produces one write and exactly one stat read-back' @{ modes = (Remote-Modes $containerA); commits = 3; status = (Label FileAdvancedStatus) }

    $sshLogins = ((Docker-Checked @('exec','-u','fixture',$containerA,'bash','/tmp/a2s-sftp-login-count')) -join '').Trim()
    $otherLogins = ((Docker-Checked @('exec','-u','fixture',$containerB,'bash','/tmp/a2s-sftp-login-count')) -join '').Trim()
    Check ($sshLogins -eq '1' -and $otherLogins -eq '1' -and @(Trace | Where-Object semantic -EQ websocket).Count -eq 2) 'Advanced file operations opened another SSH connection or terminal WebSocket'
    Pass 'all advanced operations reused the terminal attachment' @{ ssh_logins_a = $sshLogins; ssh_logins_b = $otherLogins; terminal_websockets = 2 }
}
catch {
    $failure = $_.ToString() + "`n" + $_.ScriptStackTrace
    if ($window) { try { $failure += "`nPanel status: $(Label FileAdvancedStatus)" } catch {} }
    Write-Host "FAIL $failure"
}
finally {
    if ($proxy -and !$proxy.HasExited) {
        try { @(Trace) | ConvertTo-Json -Depth 9 | Set-Content -LiteralPath (Join-Path $outDir 'requests.json') -Encoding utf8 } catch { Write-Host 'Proxy trace unavailable' }
    }
    try {
        if ($app -and !$app.HasExited) {
            [void]$app.CloseMainWindow()
            if (!$app.WaitForExit(2500)) { $app.Kill(); [void]$app.WaitForExit(5000) }
        }
    } catch { Write-Host 'Candidate process cleanup could not be confirmed' }
    if ($proxy -and !$proxy.HasExited) { $proxy.Kill() }
    if ($daemonReady) {
        try {
            $stop = Start-Child $cli @('daemon','stop') (Split-Path -Parent $cli) $daemonEnvironment $true
            if (!$stop.WaitForExit(10000)) { $stop.Kill() }
        } catch { Write-Host 'Isolated daemon cleanup could not be confirmed' }
    }
    foreach ($container in @($containerA, $containerB)) { & $docker rm -f $container *> $null }
    $resolved = [IO.Path]::GetFullPath($testRoot)
    $temp = [IO.Path]::TrimEndingDirectorySeparator([IO.Path]::GetFullPath([IO.Path]::GetTempPath()))
    if ($resolved.StartsWith($temp + [IO.Path]::DirectorySeparatorChar, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved) -like 'a2s-b5-sftp-*') {
        Remove-Item -LiteralPath $resolved -Recurse -Force -ErrorAction SilentlyContinue
    }
}
$exitCode = [int][bool]$failure
[ordered]@{
    package = $pkg; app_sha256 = (Get-FileHash -LiteralPath $exe).Hash; cli_sha256 = (Get-FileHash -LiteralPath $cli).Hash
    daemon_sha256 = (Get-FileHash -LiteralPath $daemon).Hash; passed = $checks.ToArray(); failure = $failure
    finished_at = (Get-Date).ToString('o'); exit = $exitCode
} | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $outDir 'result.json') -Encoding utf8
exit $exitCode
