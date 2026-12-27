#requires -Version 7.3
<# pwsh -STA -File review-b11-editor.ps1 -Package <integrated directory> -OutputDirectory <evidence>
   -FixtureOnly verifies the bound daemon protocol without opening desktop windows.
 #>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$FixtureOnly)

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
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path $pkg) "b11-editor-$run" }
$outDir = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b11-editor-').FullName
$cfg = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$homeDir = [IO.Directory]::CreateDirectory((Join-Path $temp 'home')).FullName
$folder = "/tmp/a2s-b11-$run"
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
    $name = "a2s-b11-editor-$run-$Side"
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
    DockerRun @('exec','-u','fixture',$name,'mkdir',$folder) | Out-Null
    @{ container = $name; profile = @{ name = "b11-editor-$Side"; host = '127.0.0.1'; port = $port;
        user = 'fixture'; key_path = $key; group = 'default' } }
}
function WriteHosts($Profiles) {
    @{ schema_version = 1; hosts = $Profiles } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8NoBOM
}
function Api([string]$Path, [string]$Method = 'GET', $Body, [switch]$Raw, [switch]$ViaRelay) {
    $address = if ($ViaRelay) { "127.0.0.1:$proxy" } else { $real }
    $argsMap = @{ Uri = "http://$address$Path"; Method = $Method; NoProxy = $true; TimeoutSec = 35 }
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
function Writes { @(Trace | Where-Object { $_.method -eq 'POST' -and $_.path -eq '/sftp/write' }).Count }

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
function RemoteSeed($Fixture, [string]$Name, [byte[]]$Bytes) {
    $program = 'import base64,pathlib,sys; pathlib.Path(sys.argv[1]).write_bytes(base64.b64decode(sys.argv[2]))'
    DockerRun @('exec','-u','fixture',$Fixture.container,'python3','-c',$program,"$folder/$Name",[Convert]::ToBase64String($Bytes)) | Out-Null
}
function RemoteB64($Fixture, [string]$Name) {
    $program = 'import base64,pathlib,sys; print(base64.b64encode(pathlib.Path(sys.argv[1]).read_bytes()).decode())'
    DockerRun @('exec','-u','fixture',$Fixture.container,'python3','-c',$program,"$folder/$Name")
}
function B64([string]$Text) { [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Text)) }
function Digest([string]$Base64) { [Convert]::ToHexStringLower([Security.Cryptography.SHA256]::HashData([Convert]::FromBase64String($Base64))) }
function ReadBody($Profile, [string]$Name) {
    @{ host = $Profile.name; source = 'native'; path = "$folder/$Name"
        expected_route = @{ profiles = @($Profile); proxies = @() }; max_bytes = 1048576 }
}
function WriteBody($Read, [string]$Expected, [string]$Content) {
    @{ host = $Read.host; source = 'native'; path = $Read.path; expected_route = $Read.expected_route
        expected_sha256 = $Expected; content_base64 = $Content; append = $false; verify = $true }
}
function Editor([string]$Pane, [string]$Name) {
    SelectRows $Pane @($Name)
    Click "${Pane}Edit"
    Await { (Find IndependentEditorTarget) -and (Label IndependentEditorStatus) -match '^已读取|^无法读取' } "Editor did not read $Name."
}
function Edit([string]$Content) {
    SetField IndependentEditorText $Content
    Await { (Label IndependentEditorState) -eq '未保存草稿' } 'Editor did not observe the draft.'
}
function CloseEditor([switch]$Discard) {
    Click IndependentEditorClose
    if ($Discard) { Click IndependentEditorConfirmDiscard '放弃草稿并关闭' }
    Await { !(Find IndependentEditorTarget) } 'Editor did not close.'
}
function PendingApproval([string]$FileName) {
    foreach ($row in (Api '/approvals')) {
        if ($row.status -eq 'pending' -and $row.command -ceq "sftp write $folder/$FileName") { return $row }
    }
}

$real = "127.0.0.1:$(Port)"
$proxy = Port
$control = Port
$localFile = Join-Path $homeDir 'local.txt'
$cr = [string][char]13
$lf = [string][char]10
$crlf = $cr + $lf
$bom = [string][char]0xfeff
$originalB64 = B64 "${bom}alpha${crlf}line2${lf}line3${cr}last${lf}"
$replacementB64 = B64 "${bom}ALPHA${crlf}line2${lf}line3${cr}last${lf}"
$externalB64 = B64 "${bom}BRAVO${crlf}line2${lf}line3${cr}last${lf}"
$edited = "ALPHA${crlf}line2${crlf}line3${crlf}last${crlf}"
$draft = "DELTA${crlf}line2${crlf}line3${crlf}last${crlf}"
$isolated = @{ AGENT2SSH_CONFIG_DIR = $cfg; AGENT2SSH_DAEMON_ADDR = $real; AGENT2SSH_LAYOUT_DIR = Join-Path $temp 'layout';
    HOME = $homeDir; USERPROFILE = $homeDir; APPDATA = $temp; LOCALAPPDATA = $temp }
try {
    $ssh = Fixture a
    WriteHosts @($ssh.profile)
    @"
[[policies]]
name = "B11 rejectable content write"
hosts = ["b11-editor-a"]
command_pattern = "sftp write */approval.txt"
requires_approval = true
ttl_secs = 75
"@ | Set-Content -LiteralPath (Join-Path $cfg 'approval_policies.toml') -Encoding utf8NoBOM
    @"
enabled = true
window_secs = 60
default_source_per_minute = 1000
default_host_per_minute = 1000
default_tag_per_minute = 1000
default_source_max_sessions = 16
default_host_max_sessions = 16
"@ | Set-Content -LiteralPath (Join-Path $cfg 'execution_limits.toml') -Encoding utf8NoBOM
    foreach ($name in 'remote.txt','approval.txt','lost.txt','alias.txt') {
        RemoteSeed $ssh $name ([Convert]::FromBase64String($originalB64))
    }
    [IO.File]::WriteAllBytes($localFile, [Convert]::FromBase64String($originalB64))
    [IO.File]::WriteAllBytes((Join-Path $homeDir 'binary.txt'), [byte[]]@(65,0,66))
    [IO.File]::WriteAllBytes((Join-Path $homeDir 'invalid.txt'), [byte[]]@(192,175))
    [IO.File]::WriteAllBytes((Join-Path $homeDir 'huge.txt'), [byte[]]::new(1048577))
    DockerRun @('exec','-u','fixture',$ssh.container,'ln','-s',"$folder/remote.txt","$folder/link.txt") | Out-Null

    $start = Spawn $cli @('daemon','start') $isolated
    Check ($start.WaitForExit(20000) -and $start.ExitCode -eq 0) 'Isolated daemon start failed.'
    $daemonStarted = $true
    Await { (Api '/health').ok } 'Daemon health unavailable.'
    $health = Api '/health'
    Check (($health.config_dir -replace '^\\\\\?\\','') -eq $cfg) 'Wrong daemon configuration.'
    Check ('sftp.content.bound_route' -in $health.capabilities) 'Bound SSH file editor unavailable.'
    $auth = @{ Authorization = 'Bearer ' + (Get-Content -LiteralPath (Join-Path $cfg 'daemon.token') -Raw).Trim() }
    $before = @(Api '/sessions' | Where-Object { $_ }).Count
    $profile = @(foreach ($item in (Api '/hosts')) { if ($item.name -ceq $ssh.profile.name) { $item } })[0]
    Check ($null -ne $profile) 'Fixture SSH profile is missing.'
    $python = (Get-Command python.exe | Select-Object -First 1).Source
    $null = Spawn $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),'--listen',"$proxy",'--upstream',
        $real,'--control',"$control",'--semantic-trace')
    Await { (Api '/health' -ViaRelay).ok } 'Proxy unavailable.'
    if ($FixtureOnly) {
        $body = ReadBody $profile 'remote.txt'
        $originalReply = Api '/sftp/read' POST $body -ViaRelay
        Check ($originalReply.content_base64 -ceq $originalB64 -and $originalReply.sha256 -ceq (Digest $originalB64)) 'SSH bytes mismatch.'
        $receipt = Api '/sftp/write' POST (WriteBody $body $originalReply.sha256 $replacementB64) -ViaRelay
        Check ($receipt.replaced -and $receipt.verified -and $receipt.sha256 -ceq (Digest $replacementB64) -and
            (RemoteB64 $ssh 'remote.txt') -ceq $replacementB64) 'Verified write did not preserve exact SSH bytes.'
        Pass 'route and SHA-bound SSH byte write' @{ remote = $receipt.sha256; bytes = $receipt.size }

        RemoteSeed $ssh 'remote.txt' ([Convert]::FromBase64String($externalB64))
        $conflict = Api '/sftp/write' POST (WriteBody $body $receipt.sha256 $originalB64) -ViaRelay -Raw
        Check ($conflict.StatusCode -eq 400 -and $conflict.Content -match 'content conflict' -and
            (RemoteB64 $ssh 'remote.txt') -ceq $externalB64) 'Same-size external edit was overwritten.'
        $link = Api '/sftp/read' POST (ReadBody $profile 'link.txt') -ViaRelay -Raw
        Check ($link.StatusCode -eq 400 -and $link.Content -match 'not a regular remote file') 'Link allowed.'
        $stale = $profile.PSObject.Copy(); $stale.port = $profile.port + 1
        $blocked = Api '/sftp/write' POST (WriteBody (ReadBody $stale 'remote.txt') $receipt.sha256 $originalB64) -ViaRelay -Raw
        Check ($blocked.StatusCode -eq 409 -and $blocked.Content -match 'route_changed') 'Stale route allowed.'
        Pass 'SSH conflict, symlink and stale-route refusal' @{ statuses = @($conflict.StatusCode,$link.StatusCode,$blocked.StatusCode) }

        $null = Api '/gate/pause' POST @{ source = 'fixture'; reason = 'B11 editor test' }
        try {
            $paused = Api '/sftp/write' POST (WriteBody $body (Digest $externalB64) $originalB64) -ViaRelay -Raw
            Check ($paused.StatusCode -eq 423 -and (RemoteB64 $ssh 'remote.txt') -ceq $externalB64) 'Gate permitted a write.'
        } finally { $null = Api '/gate/resume' POST @{ source = 'fixture' } }
        Pass 'daemon Gate refused the editor write' @{ status = $paused.StatusCode }

        $handler = [Net.Http.HttpClientHandler]::new()
        $handler.UseProxy = $false
        $http = [Net.Http.HttpClient]::new($handler)
        try {
            $http.DefaultRequestHeaders.Add('Authorization', $auth.Authorization)
            $request = WriteBody (ReadBody $profile 'approval.txt') (Digest $originalB64) $replacementB64
            $json = $request | ConvertTo-Json -Depth 12 -Compress
            $bodyContent = [Net.Http.StringContent]::new($json, [Text.Encoding]::UTF8, 'application/json')
            try {
                $posts = Writes
                $pendingWrite = $http.PostAsync("http://127.0.0.1:$proxy/sftp/write", $bodyContent)
                Await { PendingApproval 'approval.txt' } 'Daemon did not issue the isolated approval.'
                $approval = PendingApproval 'approval.txt'
                $decision = Api "/approvals/$($approval.id)/reject" POST -Raw
                Check ($decision.StatusCode -eq 200) 'Daemon did not accept rejection.'
                $denied = $pendingWrite.WaitAsync([TimeSpan]::FromSeconds(10)).GetAwaiter().GetResult()
                try {
                    Check ([int]$denied.StatusCode -eq 403 -and (RemoteB64 $ssh 'approval.txt') -ceq $originalB64 -and
                        (Writes) -eq ($posts + 1)) 'Rejected approval wrote or replayed the request.'
                } finally { $denied.Dispose() }
            } finally { $bodyContent.Dispose() }
        } finally { $http.Dispose() }
        Pass 'real daemon approval rejected the SSH write' @{ approval = $approval.id; writePosts = (Writes) - $posts }

        $lost = ReadBody $profile 'lost.txt'
        $posts = Writes
        $null = Fault '/sftp/write' drop
        $dropped = $false
        try { $null = Api '/sftp/write' POST (WriteBody $lost (Digest $originalB64) $replacementB64) -ViaRelay }
        catch [Net.Http.HttpRequestException] { $dropped = $true }
        catch [System.Net.WebException] { $dropped = $true }
        Check $dropped 'Fault relay did not drop write reply.'
        $observed = Api '/sftp/read' POST $lost -ViaRelay
        Check ((Writes) -eq ($posts + 1) -and $observed.content_base64 -ceq $replacementB64 -and
            (RemoteB64 $ssh 'lost.txt') -ceq $replacementB64) 'Lost reply replayed or read-back did not match.'
        Pass 'protocol lost reply and no replay' @{ writePosts = (Writes) - $posts; digest = $observed.sha256 }
    } else {
        $gui = $isolated.Clone(); $gui.AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$proxy"
        $app = Spawn $exe @() $gui -Gui
        Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not open.'
        $mainHandle = $app.MainWindowHandle
        Click ManagementTab
        Await { (Label PreviewStatus) -like '*回读成功*' } 'WinUI did not bind to the isolated daemon.'
        Click OpenIndependentFilesButton
        Await { Find "${left}Entry:local.txt" } 'Local listing did not load.'
        Editor $left 'local.txt'
        Edit $edited
        Click IndependentEditorClose
        Click IndependentEditorCancelDiscard '取消'
        Check ((Label IndependentEditorState) -eq '未保存草稿' -and
            [Convert]::ToBase64String([IO.File]::ReadAllBytes($localFile)) -ceq $originalB64) 'Cancel discarded or wrote a local draft.'
        Click IndependentEditorSave
        Await { (Label IndependentEditorStatus) -like '已保存*' } 'Local save did not finish.'
        Check ([Convert]::ToBase64String([IO.File]::ReadAllBytes($localFile)) -ceq $replacementB64) 'Local write changed BOM or line endings.'
        Edit $draft
        [IO.File]::WriteAllBytes($localFile,[Convert]::FromBase64String($externalB64))
        Click IndependentEditorSave
        Await { (Label IndependentEditorStatus) -like '*外部修改*' } 'Local same-size conflict did not surface.'
        Check ((Label IndependentEditorState) -eq '未保存草稿' -and
            [Convert]::ToBase64String([IO.File]::ReadAllBytes($localFile)) -ceq $externalB64) 'Local same-size conflict lost draft or overwrote file.'
        Click IndependentEditorReload
        Click IndependentEditorCancelDiscard '取消'
        Check ((Field IndependentEditorText).Current.Value -match '^DELTA') 'Cancelled reload lost local draft.'
        Click IndependentEditorReload
        Click IndependentEditorConfirmDiscard '放弃并读取'
        Await { (Field IndependentEditorText).Current.Value -match '^BRAVO' } 'Reload did not read current local bytes.'
        CloseEditor
        foreach ($name in 'binary.txt','invalid.txt','huge.txt') {
            Editor $left $name
            Check (!(Find IndependentEditorSave).Current.IsEnabled -and
                (Label IndependentEditorStatus) -match '二进制|编码|上限') "Unreadable local file enabled write: $name."
            CloseEditor
        }
        Pass 'local exact bytes, external conflict, cancelled discard and reload, invalid files' @{
            digest = (Digest $externalB64); writePosts = (Writes)
        }

        Await { (Find IndependentFilesRefreshHosts).Current.IsEnabled } 'SSH hosts did not load.'
        Choose $right $profile.name
        Navigate $right $folder
        SelectRows $right @('link.txt')
        Check (!(Find "${right}Edit").Current.IsEnabled) 'Remote symlink exposed the editor.'
        Editor $right 'remote.txt'
        Edit $edited
        Click IndependentEditorSave
        Await { (Label IndependentEditorStatus) -like '已保存*' } 'SSH save did not finish.'
        Check ((RemoteB64 $ssh 'remote.txt') -ceq $replacementB64) 'SSH write changed BOM or line endings.'
        Edit $draft
        RemoteSeed $ssh 'remote.txt' ([Convert]::FromBase64String($externalB64))
        $posts = Writes
        Click IndependentEditorSave
        Await { (Label IndependentEditorStatus) -like '*外部修改*' } 'SSH same-size conflict did not surface.'
        Check ((Writes) -eq $posts -and (RemoteB64 $ssh 'remote.txt') -ceq $externalB64 -and
            (Label IndependentEditorState) -eq '未保存草稿') 'SSH same-size conflict dispatched or lost draft.'
        CloseEditor -Discard
        Pass 'SSH exact bytes and external conflict' @{ digest = (Digest $externalB64); writePosts = (Writes) }
        Editor $right 'alias.txt'
        Edit 'not saved'
        $posts = Writes
        $changed = $ssh.profile.Clone(); $changed.port = $profile.port + 1
        WriteHosts @($changed)
        Click IndependentEditorSave
        Await { (Label IndependentEditorStatus) -match '^保存未提交|原端点.*变化' } 'Changed SSH route was not refused.'
        Check ((Writes) -eq $posts -and (RemoteB64 $ssh 'alias.txt') -ceq $originalB64) 'Changed route dispatched a write.'
        WriteHosts @($ssh.profile)
        SetField "${right}Path" "$folder/"
        Await { !(Find IndependentEditorSave).Current.IsEnabled } 'Directory generation did not invalidate the edit target.'
        Check ((Label IndependentEditorState) -eq '未保存草稿' -and
            (Field IndependentEditorText).Current.Value -ceq 'not saved') 'Invalid target lost its draft.'
        CloseEditor -Discard
        Navigate $right $folder
        Pass 'stale route and directory change retain the draft without write' @{ writePosts = (Writes) }

        Editor $right 'approval.txt'
        Edit 'rejected bytes'
        $null = Api '/gate/pause' POST @{ source = 'fixture'; reason = 'B11 editor test' }
        try {
            $posts = Writes
            Click IndependentEditorSave
            Await { (Label IndependentEditorStatus) -like '保存未提交或已拒绝*' } 'Paused Gate did not refuse pre-save read.'
            Check ((Writes) -eq $posts -and (RemoteB64 $ssh 'approval.txt') -ceq $originalB64) 'Paused Gate permitted an SSH write.'
        } finally { $null = Api '/gate/resume' POST @{ source = 'fixture' } }
        Click IndependentEditorSave
        Await { PendingApproval 'approval.txt' } 'SSH write never entered the daemon approval gate.'
        $approval = PendingApproval 'approval.txt'
        $main = [Windows.Automation.AutomationElement]::FromHandle($mainHandle)
        $main.GetCurrentPattern([Windows.Automation.WindowPattern]::Pattern).Close()
        Await { (Find PreviewStatus).Current.HelpText -like '*独立文件编辑器正在保存*' } 'Main exit did not block on the save.'
        Check ((PendingApproval 'approval.txt').id -eq $approval.id) 'Main exit changed the pending request.'
        Click ApprovalsTab
        SetField ApprovalLocateId $approval.id
        Click ApprovalLocate
        Click "Reject-$($approval.id)"
        Await { (Label IndependentEditorStatus) -like '保存未提交或已拒绝*' } 'Rejected SSH save did not settle.'
        Check ((RemoteB64 $ssh 'approval.txt') -ceq $originalB64 -and
            (Label IndependentEditorState) -eq '未保存草稿' -and (Writes) -eq ($posts + 1)) 'Rejected approval wrote file or discarded draft.'
        CloseEditor -Discard
        Pass 'paused Gate and rejected approval retain draft' @{ approval = $approval.id; writePosts = (Writes); exitBlocked = $true }

        Editor $right 'lost.txt'
        Edit $edited
        $posts = Writes
        $null = Fault '/sftp/write' drop
        Click IndependentEditorSave
        Await { (Label IndependentEditorStatus) -like '已读回核对*' } 'Dropped write response was not reconciled through a read.'
        $write = @(Trace | Where-Object { $_.path -eq '/sftp/write' -and $_.mode -eq 'drop' })[-1]
        Check ((Writes) -eq ($posts + 1) -and @(Trace | Where-Object { $_.path -eq '/sftp/read' -and $_.at -gt $write.at }).Count -ge 1 -and
            (RemoteB64 $ssh 'lost.txt') -ceq $replacementB64) 'Dropped reply replayed or did not read expected bytes.'
        CloseEditor
        Pass 'lost write reply verified by read with one write POST' @{ writePosts = (Writes) - $posts; digest = (Digest $replacementB64) }
    }

    $audit = @(foreach ($row in (Api '/audit?limit=120')) {
        if ($row.host -ceq $profile.name -and $row.command -like "sftp write $folder/*") { $row }
    })
    Check (@($audit | Where-Object { $_.command -ceq "sftp write $folder/lost.txt" -and $_.exit_code -eq 0 }).Count -eq 1 -and
        @($audit | Where-Object { $_.command -ceq "sftp write $folder/approval.txt" -and $_.decision -eq 'rejected' }).Count -eq 1) 'Expected verified write and rejected write audit rows are missing.'
    ConvertTo-Json -InputObject $audit -Depth 8 | Set-Content -LiteralPath (Join-Path $outDir 'editor-audit.json') -Encoding utf8
    Pass 'daemon recorded one lost-reply write success and one approval rejection' @{ verified = 1; rejected = 1 }
    $after = @(Api '/sessions' | Where-Object { $_ }).Count
    $pty = @(Trace | Where-Object { $_.path -match '^/terminal(?:[/?]|$)|^/sftp/terminal/' })
    Check ($before -eq 0 -and $after -eq 0 -and $pty.Count -eq 0) 'Editor started or relied on a PTY.'
    Pass 'daemon has zero PTY requests and sessions' @{ before = $before; after = $after; pty = $pty.Count }
} catch { $failure = $_ }
finally {
    try { ConvertTo-Json -InputObject @(Trace) -Depth 8 | Set-Content -LiteralPath (Join-Path $outDir 'trace.json') -Encoding utf8 } catch {}
    if ($app) {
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
        (Split-Path $resolved -Leaf).StartsWith('a2s-b11-editor-')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    @{ fixtureOnly = $FixtureOnly.IsPresent; package = $pkg; checks = $checks; failure = if ($failure) { "$failure" } else { $null } } |
        ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $outDir 'summary.json') -Encoding utf8
}
if ($failure) { throw $failure }
