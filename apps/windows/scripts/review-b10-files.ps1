#requires -Version 7.3
<# pwsh -STA -File review-b10-files.ps1 -Package <integrated directory> -OutputDirectory <evidence>
   -FixtureOnly verifies the bound daemon protocol without opening desktop windows.
   -DefaultLimits keeps the daemon default request limits instead of the high-volume fixture limits. #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$FixtureOnly, [switch]$DefaultLimits)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
}
$pkg = (Resolve-Path -LiteralPath $Package).Path
$exe = Join-Path $pkg 'Agent2SSHNative.exe'
$cli = Join-Path $pkg 'tools/agent2ssh.exe'
foreach ($file in $exe, $cli, (Join-Path $pkg 'tools/agent2ssh-daemon.exe')) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing package binary $file" }
}
$docker = (Get-Command docker.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if ((!$docker -or $env:DOCKER_HOST) -and (Test-Path 'D:/workbuddy/tools/docker-cli/docker/docker.exe')) {
    $docker = 'D:/workbuddy/tools/docker-cli/docker/docker.exe'
}
if (!$docker) { throw 'Docker CLI not found.' }
& $docker image inspect agent2ssh-windows-sshd:local *> $null
if ($LASTEXITCODE) { throw 'Local image agent2ssh-windows-sshd:local unavailable.' }
$run = [guid]::NewGuid().ToString('N').Substring(0, 10)
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path $pkg) "b10-files-$run" }
$outDir = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b10-files-').FullName
$cfg = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$homeDir = [IO.Directory]::CreateDirectory((Join-Path $temp 'home')).FullName
$folder = "/tmp/a2s-b10-$run"
$left = 'IndependentFilesLeft'
$right = 'IndependentFilesRight'
$checks = [Collections.Generic.List[object]]::new()
$processes = [Collections.Generic.List[Diagnostics.Process]]::new()
$containers = [Collections.Generic.List[string]]::new()
$app = $failure = $auth = $null
$daemonStarted = $false

function Check($Condition, [string]$Message) { if (!$Condition) { throw $Message } }
function Pass([string]$Name, $Evidence) {
    $checks.Add(@{ case = $Name; evidence = $Evidence })
    Write-Host "PASS $Name"
}
function Await([scriptblock]$Condition, [string]$Message, [int]$Seconds = 25) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $Condition) { return } }
        catch [Microsoft.PowerShell.Commands.HttpResponseException], [Net.Http.HttpRequestException] {}
        catch {
            if ($_.Exception.GetType().FullName -ne 'System.Windows.Automation.ElementNotAvailableException') { throw }
        }
        Start-Sleep -Milliseconds 130
    } while ($watch.Elapsed.TotalSeconds -lt $Seconds)
    throw $Message
}
function Port {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
function Spawn([string]$File, [string[]]$Arguments, [hashtable]$ChildEnvironment = @{}, [switch]$Gui) {
    $start = [Diagnostics.ProcessStartInfo]::new($File)
    $start.WorkingDirectory = $temp
    $start.UseShellExecute = $false
    $start.CreateNoWindow = !$Gui
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    foreach ($name in 'AGENT2SSH_DAEMON_URL','AGENT2SSH_DAEMON_TOKEN') { $null = $start.Environment.Remove($name) }
    foreach ($key in $ChildEnvironment.Keys) { $start.Environment[$key] = $ChildEnvironment[$key] }
    $process = [Diagnostics.Process]::Start($start)
    $processes.Add($process)
    $process
}
function DockerRun([string[]]$Arguments) {
    $data = & $docker @Arguments
    if ($LASTEXITCODE) { throw "Docker $($Arguments[0]) failed." }
    $data
}
function Fixture([string]$Side) {
    $name = "a2s-b10-files-$run-$Side"
    $containers.Add($name)
    $port = Port
    $key = Join-Path $cfg "client-$Side"
    $argsList = @('run','--rm','-i','--name',$name,'--publish',('127.0.0.1:{0}:{0}' -f $port),
        '-e','A2S_FIXTURE_LISTEN=0.0.0.0','agent2ssh-windows-sshd:local',"$port",'/tmp/fixture-client','sftp',$Side)
    $log = Join-Path $outDir "ssh-$Side.out"
    $parameters = @{ FilePath = $docker; ArgumentList = $argsList; WorkingDirectory = $temp; WindowStyle = 'Hidden'
        PassThru = $true; RedirectStandardOutput = $log; RedirectStandardError = Join-Path $outDir "ssh-$Side.err" }
    $process = Start-Process @parameters
    $processes.Add($process)
    Await { !$process.HasExited -and (Get-Content -LiteralPath $log -TotalCount 1) -eq 'READY fixture' } "OpenSSH $Side not ready." 55
    DockerRun @('cp',('{0}:/tmp/fixture-client' -f $name),$key) | Out-Null
    $seed = 'import pathlib,sys; p=pathlib.Path(sys.argv[1]); p.mkdir(); (p/"same.txt").write_text("fixture-"+sys.argv[2]); (p/"second.txt").write_text("second-"+sys.argv[2]); (p/"nested").mkdir(); (p/"nested"/"inside.txt").write_text(sys.argv[2])'
    DockerRun @('exec','-u','fixture',$name,'python3','-c',$seed,$folder,$Side) | Out-Null
    @{ container = $name; profile = @{ name = "b10-files-$Side"; host = '127.0.0.1'; port = $port;
        user = 'fixture'; key_path = $key; group = 'default' } }
}
function Exists($Fixture, [string]$Name) {
    & $docker exec -u fixture $Fixture.container test -e "$folder/$Name" *> $null
    $LASTEXITCODE -eq 0
}
function WriteHosts($Profiles) {
    @{ schema_version = 1; hosts = $Profiles } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8NoBOM
}
function Api([string]$Path, [string]$Method = 'GET', $Body, [switch]$Raw) {
    $argsMap = @{ Uri = "http://$real$Path"; Method = $Method; NoProxy = $true; TimeoutSec = 35 }
    if ($auth) { $argsMap.Headers = $auth }
    if ($null -ne $Body) { $argsMap.ContentType = 'application/json'; $argsMap.Body = ConvertTo-Json $Body -Depth 12 -Compress }
    if ($Raw) { $argsMap.SkipHttpErrorCheck = $true; return Invoke-WebRequest @argsMap }
    Invoke-RestMethod @argsMap
}
function Fault([string]$Path, [string]$Mode, [int]$Seconds = 0) {
    $body = @{ op = 'set'; rules = @{ $Path = @{ mode = $Mode; seconds = $Seconds; exact = $true; times = 1; method = 'POST' } } }
    Invoke-RestMethod "http://127.0.0.1:$control/control" -NoProxy -Method Post -ContentType 'application/json' -Body ($body | ConvertTo-Json -Depth 6 -Compress)
}
function Trace { (Invoke-RestMethod "http://127.0.0.1:$control/stats" -NoProxy -TimeoutSec 5).requests }
function Mutations { @(Trace | Where-Object { $_.method -eq 'POST' -and $_.path -eq '/sftp/batch' }).Count }

function Find([string]$Id, [string]$Name, [switch]$Button, [switch]$ListItem) {
    $type = [System.Windows.Automation.AutomationElement]
    $scope = [System.Windows.Automation.TreeScope]
    $pidMatch = [System.Windows.Automation.PropertyCondition]::new($type::ProcessIdProperty, $app.Id)
    $prop = if ($Id) { $type::AutomationIdProperty } else { $type::NameProperty }
    $value = if ($Id) { $Id } else { $Name }
    $attribute = [System.Windows.Automation.PropertyCondition]::new($prop, $value)
    $controlType = if ($Button) { [System.Windows.Automation.ControlType]::Button }
        elseif ($ListItem) { [System.Windows.Automation.ControlType]::ListItem }
    if ($controlType) {
        $control = [System.Windows.Automation.PropertyCondition]::new($type::ControlTypeProperty, $controlType)
        $attribute = [System.Windows.Automation.AndCondition]::new($attribute, $control)
    }
    foreach ($surface in $type::RootElement.FindAll($scope::Children, $pidMatch)) {
        foreach ($node in $surface.FindAll($scope::Descendants, $attribute)) {
            if (!$node.Current.IsOffscreen) { return $node }
        }
    }
    if ($ListItem -or $Button) {
        $type::RootElement.FindAll($scope::Descendants, [System.Windows.Automation.AndCondition]::new($pidMatch, $attribute)) |
            Where-Object { !$_.Current.IsOffscreen } | Select-Object -First 1
    }
}
function Label([string]$Id) { if ($node = Find $Id) { $node.Current.Name } }
function Click([string]$Id, [string]$Name) {
    Await { $node = Find $Id; if (!$node -and $Name) { $node = Find -Name $Name -Button }; $node -and $node.Current.IsEnabled } "Unavailable button $Id / $Name."
    $node = Find $Id
    if (!$node -and $Name) { $node = Find -Name $Name -Button }
    $node.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Field([string]$Id) { (Find $Id).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern) }
function SetField([string]$Id, [string]$Value) {
    Await { $null -ne (Find $Id) } "Missing field $Id."
    (Field $Id).SetValue($Value)
}
function Choose([string]$Pane, [string]$Alias) {
    $combo = Find "$($Pane)Endpoint"
    $expand = $combo.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
    $expand.Expand()
    Await { Find -Name $Alias -ListItem } "Missing endpoint $Alias."
    $item = Find -Name $Alias -ListItem
    $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    $expand.Collapse()
}
function Navigate([string]$Pane, [string]$Path) {
    SetField "$($Pane)Path" $Path
    Click "$($Pane)Go"
    Await { (Field "$($Pane)Path").Current.Value -ceq $Path -and (Label "$($Pane)Status") -match '目录为空|共 .* 项' } "Directory $Path did not load."
}
function SelectRows([string]$Pane, [string[]]$Names) {
    for ($i = 0; $i -lt $Names.Count; $i++) {
        $id = "$($Pane)Entry:$($Names[$i])"
        Await { Find $id } "Missing row $id."
        $node = (Find $id).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
        if ($i -eq 0) { $node.Select() } else { $node.AddToSelection() }
    }
}
function Preview([string]$Pane, [string]$Text) {
    SelectRows $Pane @('same.txt')
    Click "$($Pane)Preview"
    Await { (Find "$($Pane)PreviewText") -and (Field "$($Pane)PreviewText").Current.Value -ceq $Text } "Wrong text from $Pane."
    Click "$($Pane)ClosePreview" '关闭'
}
function BeginChange([string]$Pane, [string]$Action, [string]$Name) {
    Click "$Pane$Action"
    if ($Name) { SetField "$($Pane)MutationName" $Name }
}

$real = "127.0.0.1:$(Port)"
$proxy = Port
$control = Port
$isolated = @{ AGENT2SSH_CONFIG_DIR = $cfg; AGENT2SSH_DAEMON_ADDR = $real; AGENT2SSH_LAYOUT_DIR = Join-Path $temp 'layout';
    HOME = $homeDir; USERPROFILE = $homeDir; APPDATA = $temp; LOCALAPPDATA = $temp }
try {
    $a = Fixture a
    $b = Fixture b
    WriteHosts @($a.profile, $b.profile)
    if (!$DefaultLimits) {
        @'
enabled = true
window_secs = 60
default_source_per_minute = 1000
default_host_per_minute = 1000
default_tag_per_minute = 1000
default_source_max_sessions = 16
default_host_max_sessions = 16
default_tag_max_sessions = 16
'@ | Set-Content -LiteralPath (Join-Path $cfg 'execution_limits.toml') -Encoding utf8NoBOM
    }
    'local-fixture' | Set-Content -LiteralPath (Join-Path $homeDir 'local.txt') -NoNewline
    $start = Spawn $cli @('daemon','start') $isolated
    Check ($start.WaitForExit(20000) -and $start.ExitCode -eq 0) 'Isolated daemon start failed.'
    $daemonStarted = $true
    Await { (Api '/health').ok } 'Daemon health unavailable.'
    $health = Api '/health'
    Check (($health.config_dir -replace '^\\\\\?\\','') -eq $cfg) 'Wrong daemon configuration.'
    $auth = @{ Authorization = 'Bearer ' + (Get-Content -LiteralPath (Join-Path $cfg 'daemon.token') -Raw).Trim() }
    Check ('sftp.batch.bound_route' -in $health.capabilities -and 'sftp.managed_exchange_tree' -in $health.capabilities) 'Independent SFTP unavailable.'
    $before = @(Api '/sessions' | Where-Object { $_ }).Count
    if ($FixtureOnly) {
        $profile = @(foreach ($hostEntry in (Api '/hosts')) { if ($hostEntry.name -ceq $a.profile.name) { $hostEntry } })[0]
        Check ($null -ne $profile) 'Fixture SSH host missing from daemon inventory.'
        $bound = @{ host = $a.profile.name; source = 'native'; expected_route = @{ profiles = @($profile); proxies = @() } }
        $resolved = Api '/sftp/file' POST ($bound + @{ path = $folder; action = 'resolve' })
        $list = Api '/sftp/entries' POST ($bound + @{ path = $resolved.path; offset = 0; limit = 1000 })
        $read = Api '/sftp/read' POST ($bound + @{ path = "$folder/same.txt"; max_bytes = 1048576 })
        Check ($list.path -ceq $folder -and $list.entries.name -contains 'same.txt') 'Bound remote listing mismatch.'
        Check ([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($read.content_base64)) -ceq 'fixture-a') 'Bound remote read mismatch.'
        Pass 'bound directory and text read' @{ path = $list.path; count = $list.total; digest = $read.sha256 }
        $id = [guid]::NewGuid().ToString('D')
        $items = @(
            $bound + @{ id = 'mkdir'; operation = 'mkdir'; path = "$folder/new-dir"; exclusive = $true }
            $bound + @{ id = 'rename'; operation = 'rename'; path = "$folder/new-dir"; old_path = "$folder/new-dir"; new_path = "$folder/renamed" }
            $bound + @{ id = 'delete'; operation = 'rm'; path = "$folder/second.txt" }
        )
        $report = Api '/sftp/batch' POST @{ batch_id = $id; items = $items; source = 'native'; stop_on_error = $true }
        $receipt = Api "/sftp/batch/$id"
        Check ($report.successful -eq 3 -and $receipt.finished -and @($receipt.results | Where-Object { $_.result.exit_code -eq 0 }).Count -eq 3) "Unexpected mutation report $($report | ConvertTo-Json -Depth 9 -Compress)."
        Check ((Exists $a 'renamed') -and !(Exists $a 'second.txt') -and (Exists $b 'second.txt')) 'Side effects differ.'
        $changed = $a.profile.Clone(); $changed.port = $b.profile.port
        WriteHosts @($changed, $b.profile)
        $denied = Api '/sftp/file' POST ($bound + @{ path = $folder; action = 'resolve' }) -Raw
        Check ($denied.StatusCode -eq 409 -and $denied.Content -match 'route_changed') 'Changed route was not refused.'
        Pass 'ordered mutations and replaced route' @{ id = $id; successful = $report.successful; status = [int]$denied.StatusCode }
    } else {
        $python = (Get-Command python.exe | Select-Object -First 1).Source
        $null = Spawn $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),'--listen',"$proxy",'--upstream',
            $real,'--control',"$control",'--semantic-trace')
        Await { (Invoke-RestMethod "http://127.0.0.1:$proxy/health" -NoProxy -TimeoutSec 3).ok } 'Proxy unavailable.'
        $gui = $isolated.Clone(); $gui.AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$proxy"
        $app = Spawn $exe @() $gui -Gui
        Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not open.'
        Click ManagementTab
        Await { (Label PreviewStatus) -like '*回读成功*' } 'WinUI did not bind to the isolated daemon.'
        Click OpenIndependentFilesButton
        Await { (Find "$($left)Entry:local.txt") -and (Find "$($right)Entry:local.txt") } 'Local defaults did not load.'
        Check (@(Trace | Where-Object path -like '/sftp/*').Count -eq 0) 'Opening local files contacted SSH.'
        Await { (Find IndependentFilesRefreshHosts).Current.IsEnabled } 'Host inventory did not settle.'
        Choose $left $a.profile.name
        Choose $right $b.profile.name
        Navigate $left $folder
        Navigate $right $folder
        Check ((Label "$($left)Address") -like "*:$($a.profile.port)*" -and (Label "$($right)Address") -like "*:$($b.profile.port)*") 'Wrong endpoint address display.'
        Preview $left 'fixture-a'
        Preview $right 'fixture-b'
        Pass 'identical name and directory on distinct SSH endpoints' @{ left = (Label "$($left)Address"); right = (Label "$($right)Address"); path = $folder }

        Navigate $left "$folder/nested"
        Check ((Find "$($left)Entry:inside.txt") -and (Find "$($right)Entry:same.txt")) 'Left navigation changed the right pane.'
        Click "$($left)Up"
        Await { Find "$($left)Entry:same.txt" } 'Parent directory did not load.'
        SetField "$($right)Search" 'second'
        Await { (Find "$($right)Entry:second.txt") -and !(Find "$($right)Entry:same.txt") } 'Right search filter is incorrect.'
        SetField "$($right)Search" ''
        SelectRows $left @('same.txt','second.txt')
        $baseline = Mutations
        BeginChange $left Delete
        Click "$($left)CancelMutation" '取消'
        Check ((Mutations) -eq $baseline -and (Exists $a 'same.txt') -and (Exists $a 'second.txt')) 'Cancel dispatched a mutation.'
        Pass 'independent navigation, search and canceled multi-delete' @{ mutationPosts = (Mutations) }

        BeginChange $left Mkdir 'new-dir'
        Click "$($left)ConfirmMutation" '新建目录'
        Await { Find "$($left)Entry:new-dir" } 'Created directory was not listed.'
        Check ((Exists $a 'new-dir') -and !(Exists $b 'new-dir')) 'Mkdir used the wrong endpoint.'
        SelectRows $left @('new-dir')
        BeginChange $left Rename 'renamed'
        Click "$($left)ConfirmMutation" '重命名'
        Await { Find "$($left)Entry:renamed" } 'Renamed directory was not listed.'
        Check ((Exists $a 'renamed') -and !(Exists $a 'new-dir') -and !(Exists $b 'renamed')) 'Wrong rename side effects.'
        SelectRows $left @('same.txt','second.txt')
        BeginChange $left Delete
        Click "$($left)ConfirmMutation" '删除'
        Await { !(Exists $a 'same.txt') -and !(Exists $a 'second.txt') } 'Confirmed multi-delete did not complete.'
        Check ((Exists $b 'same.txt') -and (Exists $b 'second.txt')) 'Confirmed delete changed the other SSH endpoint.'
        Pass 'confirmed mkdir, rename and multi-delete' @{ mutationPosts = (Mutations) }

        $baseline = Mutations
        BeginChange $left Mkdir 'stale-route'
        $changed = $a.profile.Clone(); $changed.port = $b.profile.port
        WriteHosts @($changed, $b.profile)
        Click "$($left)ConfirmMutation" '新建目录'
        Await { (Label "$($left)Status") -match '变化|失败' } 'Replaced SSH route was not reported.'
        Check ((Mutations) -eq $baseline -and !(Exists $a 'stale-route') -and !(Exists $b 'stale-route')) 'Replaced route dispatched a mutation.'
        WriteHosts @($a.profile, $b.profile)
        Navigate $left $folder
        SetField "$($left)Path" "$folder/missing"
        Click "$($left)Go"
        Await { (Label "$($left)Status") -like '读取目录失败*' } 'Missing-path error was not shown.'
        Navigate $left $folder
        Pass 'changed route refusal and missing-directory recovery' @{ mutationPosts = (Mutations) }

        $null = Fault '/sftp/entries' delay 4
        SetField "$($left)Path" "$folder/nested"
        Click "$($left)Go"
        Await { @(Trace | Where-Object { $_.path -eq '/sftp/entries' -and $_.mode -eq 'delay' }).Count -eq 1 } 'Delayed listing not dispatched.'
        Navigate $left $folder
        Start-Sleep -Seconds 5
        Check ((Field "$($left)Path").Current.Value -ceq $folder -and !(Find "$($left)Entry:inside.txt")) 'Old listing overwrote the current directory.'
        Pass 'late directory response discarded' @{ path = (Field "$($left)Path").Current.Value }

        $baseline = Mutations
        $null = Fault '/sftp/batch' drop
        BeginChange $right Mkdir 'reply-lost'
        Click "$($right)ConfirmMutation" '新建目录'
        Await { (Label "$($right)Status") -like '*结果待确认*' } 'Lost response was not reported.'
        Check ((Exists $b 'reply-lost') -and !(Exists $a 'reply-lost')) 'Lost response did not commit to the expected endpoint.'
        Click "$($right)Lookup"
        Await { (Find "$($right)Entry:reply-lost") -and (Label "$($right)Status") -like '*操作已完成*' } 'Read-only receipt did not settle correctly.'
        Check ((Mutations) -eq ($baseline + 1)) 'Unknown mutation was replayed.'
        $trace = @(Trace)
        Check (@($trace | Where-Object { $_.method -eq 'GET' -and $_.path -like '/sftp/batch/*' }).Count -eq 1) 'Expected one receipt GET.'
        Check (@($trace | Where-Object { $_.path -match '^/terminal(?:[/?]|$)|^/sftp/(managed|upload|download)' }).Count -eq 0) 'Browsing or direct actions started a PTY or transfer.'
        Pass 'lost reply, read-only reconciliation and no PTY or transfer' @{ mutationPosts = (Mutations); receiptQueries = 1; ptyRequests = 0 }
    }
    $after = @(Api '/sessions' | Where-Object { $_ }).Count
    Check ($before -eq 0 -and $after -eq 0) 'Daemon gained a terminal session.'
    Pass 'daemon has zero terminal sessions' @{ before = $before; after = $after }
} catch { $failure = $_ }
finally {
    if ($app) {
        try { ConvertTo-Json -InputObject @(Trace) -Depth 8 | Set-Content -LiteralPath (Join-Path $outDir 'trace.json') -Encoding utf8 } catch {}
        if (!$app.HasExited) { $null = $app.CloseMainWindow(); if (!$app.WaitForExit(1600)) { $app.Kill() } }
    }
    if ($daemonStarted) { try { $stop = Spawn $cli @('daemon','stop') $isolated; $null = $stop.WaitForExit(15000) } catch {} }
    foreach ($name in $containers) { & $docker rm -f $name *> $null }
    foreach ($process in $processes) {
        if (!$process.HasExited) { try { $process.Kill(); $null = $process.WaitForExit(3000) } catch {} }
        $process.Dispose()
    }
    $resolved = (Resolve-Path -LiteralPath $temp).Path
    if ($resolved.StartsWith([IO.Path]::GetTempPath(), [StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path $resolved -Leaf).StartsWith('a2s-b10-files-')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    @{ fixtureOnly = $FixtureOnly.IsPresent; package = $pkg; checks = $checks; failure = if ($failure) { "$failure" } else { $null } } |
        ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $outDir 'summary.json') -Encoding utf8
}
if ($failure) { throw $failure }
