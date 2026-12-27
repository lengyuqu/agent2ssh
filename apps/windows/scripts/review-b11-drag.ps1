#requires -Version 7.3
# Run on an interactive desktop: pwsh -STA -File review-b11-drag.ps1 -Package <candidate> -OutputDirectory <evidence>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA.' }
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class B11DragDesktop
{
    public delegate bool ChildProc(IntPtr child, IntPtr param);
    [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr parent, ChildProc cb, IntPtr param);
    [DllImport("user32.dll")] private static extern int GetDlgCtrlID(IntPtr child);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern int GetClassName(IntPtr child, System.Text.StringBuilder text, int size);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr child);
    [DllImport("user32.dll")] private static extern bool IsWindowEnabled(IntPtr child);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] private static extern IntPtr SendMessage(IntPtr child, int message, IntPtr param, string text);
    [DllImport("user32.dll")] private static extern bool PostMessage(IntPtr child, int message, IntPtr param, IntPtr value);
    public static IntPtr Child(IntPtr owner, int id, string type) {
        IntPtr result = IntPtr.Zero;
        EnumChildWindows(owner, (h,p) => {
            if (GetDlgCtrlID(h) != id || !IsWindowVisible(h) || !IsWindowEnabled(h)) return true;
            var name = new System.Text.StringBuilder(128);
            GetClassName(h, name, 128);
            if (name.ToString() != type) return true;
            result = h;
            return false;
        }, IntPtr.Zero);
        return result;
    }
    public static bool Choose(IntPtr dialog, IntPtr owner, int id, string selection) {
        if (GetForegroundWindow() != dialog || GetWindow(dialog, 4) != owner || !IsWindowEnabled(dialog)) return false;
        var button = Child(dialog, id, "Button");
        if (button == IntPtr.Zero) return false;
        if (id == 1) {
            var edit = Child(dialog, 1152, "Edit");
            if (edit == IntPtr.Zero) edit = Child(dialog, 1148, "Edit");
            if (edit == IntPtr.Zero) edit = Child(dialog, 1001, "Edit");
            if (edit == IntPtr.Zero || SendMessage(edit, 0x000c, IntPtr.Zero, selection) == IntPtr.Zero) return false;
        }
        return PostMessage(button, 0x00f5, IntPtr.Zero, IntPtr.Zero);
    }
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int index);
    public static void Move(int x, int y) {
        // SetCursorPos can move the cursor without delivering PointerMoved to WinUI.
        uint dx = (uint)Math.Round((x - GetSystemMetrics(76) + 0.5) * 65536 / GetSystemMetrics(78));
        uint dy = (uint)Math.Round((y - GetSystemMetrics(77) + 0.5) * 65536 / GetSystemMetrics(79));
        mouse_event(0xC001u, dx, dy, 0, UIntPtr.Zero);
    }
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hwnd);
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hwnd, uint command);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hwnd, IntPtr order, int x, int y, int cx, int cy, uint flags);
}
'@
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
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path $pkg) "b11-drag-$run" }
$outDir = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-b11-drag-').FullName
$cfg = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$homeDir = [IO.Directory]::CreateDirectory((Join-Path $temp 'home')).FullName
foreach ($folderName in 'Desktop','Documents','Downloads','Pictures') {
    $null = [IO.Directory]::CreateDirectory((Join-Path $homeDir $folderName))
}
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
    $name = "a2s-b11-drag-$run-$Side"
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
    @{ container = $name; profile = @{ name = "b11-drag-$Side"; host = '127.0.0.1'; port = $port;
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
function Trace { (Invoke-RestMethod "http://127.0.0.1:$control/stats" -NoProxy -TimeoutSec 5).requests }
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
    Await { $node = if ($Id) { Find $Id } else { Find -Name $Name -Button }; $node -and $node.Current.IsEnabled } "Unavailable button $Id / $Name."
    $node = if ($Id) { Find $Id } else { Find -Name $Name -Button }
    $node.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Field([string]$Id) {
    if ($node = Find $Id) { $node.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern) }
}
function SetField([string]$Id, [string]$Value) {
    Await { $null -ne (Find $Id) } "Missing field $Id."
    (Field $Id).SetValue($Value)
}
function Choose([string]$Pane, [string]$Alias, [string]$Suffix = 'Endpoint') {
    $combo = Find "$Pane$Suffix"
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

function PanelHandle {
    $type = [System.Windows.Automation.AutomationElement]
    $match = [System.Windows.Automation.PropertyCondition]::new($type::ProcessIdProperty, $app.Id)
    $control = [System.Windows.Automation.PropertyCondition]::new($type::AutomationIdProperty, 'IndependentFilesLeftEntries')
    foreach ($peer in $type::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $match)) {
        if ($peer.Current.NativeWindowHandle -and $peer.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $control)) {
            return [IntPtr]::new($peer.Current.NativeWindowHandle)
        }
    }
    throw 'UI Automation could not find the independent file window.'
}
function ResizeCompact {
    $handle = PanelHandle
    # Set the size in physical screen units while leaving the existing desktop position intact.
    $null = [B11DragDesktop]::SetWindowPos($handle, [IntPtr]::Zero, 0, 0, 900, 620, 0x0016)
    foreach ($pane in $left, $right) {
        foreach ($suffix in 'Path','ChooseDirectory','TypeFilter','Search','Preview','Entries') {
            Check ($null -ne (Find "$pane$suffix")) "Compact window lost $pane$suffix."
        }
    }
}
function Drag([string]$From, [string]$Name, [string]$To) {
    $row = Find "$($From)Entry:$Name"
    $destination = Find "$($To)Entries"
    Check ($row -and $destination) "Cannot drag $From/$Name onto $To."
    $handle = PanelHandle
    $null = [B11DragDesktop]::SetForegroundWindow($handle)
    Await { [B11DragDesktop]::GetForegroundWindow() -eq $handle } 'Independent files window did not gain focus.'
    $scroll = $null
    if ($row.TryGetCurrentPattern([Windows.Automation.ScrollItemPattern]::Pattern,[ref]$scroll)) {
        $scroll.ScrollIntoView()
        Start-Sleep -Milliseconds 400
    }
    $start = $row.Current.BoundingRectangle
    $finish = $destination.Current.BoundingRectangle
    $x0 = [int]($start.X + [Math]::Min(50, $start.Width / 2))
    $y0 = [int]($start.Y + $start.Height / 2)
    $x1 = [int]($finish.X + $finish.Width / 2)
    $y1 = [int]($finish.Y + $finish.Height / 2)
    Check ($start.Width -gt 20 -and $finish.Height -gt 24) 'File row or drop target is clipped.'
    [B11DragDesktop]::Move($x0, $y0)
    Start-Sleep -Milliseconds 70
    [B11DragDesktop]::mouse_event(2, 0, 0, 0, [UIntPtr]::Zero)
    try {
        Start-Sleep -Milliseconds 110
        for ($step = 1; $step -le 16; $step++) {
            [B11DragDesktop]::Move([int]($x0 + ($x1 - $x0) * $step / 16),
                [int]($y0 + ($y1 - $y0) * $step / 16))
            Start-Sleep -Milliseconds 26
        }
        Start-Sleep -Milliseconds 170
        Write-Host "Drag $Name at ($x0,$y0) to ($x1,$y1) height=$($start.Height) hint=$(Label IndependentFilesStatus)"
    } finally { [B11DragDesktop]::mouse_event(4, 0, 0, 0, [UIntPtr]::Zero) }
}
function OpenPicker([string]$Id) {
    $ownerWindow = PanelHandle
    $null = [B11DragDesktop]::SetForegroundWindow($ownerWindow)
    Click $Id
    Await {
        $foreground = [B11DragDesktop]::GetForegroundWindow()
        $foreground -ne [IntPtr]::Zero -and $foreground -ne $ownerWindow -and
            [B11DragDesktop]::GetWindow($foreground, 4) -eq $ownerWindow -and
            [System.Windows.Automation.AutomationElement]::FromHandle($foreground).Current.ClassName -eq '#32770'
    } "Owned system picker never appeared for $Id." 10
    $handle = [B11DragDesktop]::GetForegroundWindow()
    # Some Windows builds expose just the Shell file list to UIA. Bind the native
    # dialog controls to this file window via GW_OWNER and the foreground HWND.
    Await { [B11DragDesktop]::Child($handle, 2, 'Button') -ne [IntPtr]::Zero } "Native picker did not finish loading for $Id." 20
    $handle
}
function CancelPicker([string]$Id) {
    $ownerWindow = PanelHandle
    $picker = OpenPicker $Id
    Check ([B11DragDesktop]::Choose($picker, $ownerWindow, 2, '')) 'Cannot cancel owned picker.'
    Await { [B11DragDesktop]::GetForegroundWindow() -eq $ownerWindow } "System picker did not close for $Id." 10
}
function PickFiles([string]$Id, [string[]]$Paths) {
    $ownerWindow = PanelHandle
    $picker = OpenPicker $Id
    $selection = ($Paths | ForEach-Object { '"' + $_ + '"' }) -join ' '
    Check ([B11DragDesktop]::Choose($picker, $ownerWindow, 1, $selection)) 'Cannot select fixture files.'
    Await { [B11DragDesktop]::GetForegroundWindow() -eq $ownerWindow } 'Native multi-select did not close.' 10
}
function Writes {
    @(Trace | Where-Object { $_.method -eq 'POST' -and $_.path -in '/sftp/mkdir','/transfers','/sftp/batch' }).Count
}
function ReceiptIds {
    @((Api '/transfers').transfers | Where-Object transfer_id | ForEach-Object transfer_id)
}
function WaitTransfers([string[]]$Earlier, [int]$Count) {
    Await {
        $rows = @((Api '/transfers').transfers | Where-Object { $_.transfer_id -notin $Earlier })
        $rows.Count -eq $Count -and @($rows | Where-Object status -eq 'succeeded').Count -eq $Count
    } "Expected $Count successful, newly queued transfer IDs." 65
    $rows = @((Api '/transfers').transfers | Where-Object { $_.transfer_id -notin $Earlier })
    Check (@($rows.transfer_id | Sort-Object -Unique).Count -eq $Count) 'Duplicate or missing transfer ID.'
    $rows
}
function RemoteText($Fixture, [string]$RelativePath) {
    (DockerRun @('exec','-u','fixture',$Fixture.container,'cat',"$folder/$RelativePath")) -join [Environment]::NewLine
}
function PreviewText([string]$Expected) {
    Await { (Label ManagedBatchSummary) -like $Expected } "Managed preview missing or incorrect: $Expected. Status: $(Label IndependentFilesStatus)" 12
}
function ExitPreview([string]$Button) {
    Click '' $Button
    Await { !(Find ManagedBatchSummary) } "Managed preview did not close via $Button."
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
    # Exercise many previews and listings in seconds against these temporary hosts.
    @'
default_source_per_minute = 1000
default_host_per_minute = 1000
default_tag_per_minute = 1000
'@ | Set-Content -LiteralPath (Join-Path $cfg 'execution_limits.toml') -Encoding utf8NoBOM
    $null = DockerRun @('exec','-u','fixture',$a.container,'mkdir',"$folder/target","$folder/reverse")
    [IO.File]::WriteAllText((Join-Path $homeDir 'local.txt'), 'local-fixture')
    $start = Spawn $cli @('daemon','start') $isolated
    Check ($start.WaitForExit(20000) -and $start.ExitCode -eq 0) 'Isolated daemon start failed.'
    $daemonStarted = $true
    Await { (Api '/health').ok } 'Daemon health unavailable.'
    $health = Api '/health'
    Check (($health.config_dir -replace '^\\\\\?\\','') -eq $cfg) 'Wrong daemon configuration.'
    Check ('sftp.managed_exchange_same_host' -in $health.capabilities) 'Same-host transfer capability is missing.'
    $auth = @{ Authorization = 'Bearer ' + (Get-Content -LiteralPath (Join-Path $cfg 'daemon.token') -Raw).Trim() }
    Check (@(Api '/sessions' | Where-Object { $_ }).Count -eq 0) 'Fixture daemon started with terminal sessions.'
    $python = (Get-Command python.exe | Select-Object -First 1).Source
    $null = Spawn $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),'--listen',"$proxy",'--upstream',
        $real,'--control',"$control",'--semantic-trace')
    Await { (Invoke-RestMethod "http://127.0.0.1:$proxy/health" -NoProxy -TimeoutSec 3).ok } 'Proxy unavailable.'
    $gui = $isolated.Clone()
    $gui.AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$proxy"
    $app = Spawn $exe @() $gui -Gui
    Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not open.'
    Click ManagementTab
    Await { (Label PreviewStatus) -like '*回读成功*' } 'WinUI did not bind to the isolated daemon.'
    Click OpenIndependentFilesButton
    Await { (Find "$($left)Entry:local.txt") -and (Find "$($right)Entry:local.txt") } 'Isolated local pane missing.'
    ResizeCompact
    Pass 'compact panes retain path, filter, preview and drop targets' @{ width = 900; height = 620 }

    Await { (Find IndependentFilesRefreshHosts).Current.IsEnabled } 'Host inventory did not settle.'
    Choose $right $a.profile.name
    Navigate $right "$folder/target"
    SetField "$($left)Search" 'local.txt'
    Await { (Find "$($left)Entry:local.txt") -and !(Find "$($left)Entry:Desktop") } 'Local row not visible before pick.'
    $before = Writes
    foreach ($id in "$($left)ChooseDirectory","$($left)PickFiles") {
        CancelPicker $id
        Await { (Find $id).Current.IsEnabled -and (Find "$($left)Entry:local.txt") } 'Picker did not release original list.'
        Check ((Field "$($left)Path").Current.Value -ceq $homeDir -and (Find "$($left)Entry:local.txt") -and
            !(Find ManagedBatchSummary) -and (Writes) -eq $before) "Cancellation changed the plan for $id."
    }
    Pass 'native folder and multi-file pickers cancel without a plan or write' @{ mutationPosts = (Writes) }
    SetField "$($left)Search" ''
    $ownerWindow = PanelHandle
    $picker = OpenPicker "$($left)ChooseDirectory"
    $chosen = Join-Path $homeDir 'Documents'
    Check ([B11DragDesktop]::Choose($picker,$ownerWindow,1,$chosen)) 'Could not choose the fixture folder.'
    Await { [B11DragDesktop]::GetForegroundWindow() -eq $ownerWindow } 'Chosen folder did not close the native dialog.'
    Await { (Field "$($left)Path").Current.Value -ceq $chosen -and (Label "$($left)Status") -like '*目录为空*' } 'Folder selection did not navigate.'
    Pass 'native folder selection navigated only the local pane' @{ mutationPosts = (Writes) }
    Navigate $left $homeDir

    $localOne = Join-Path $homeDir 'picked-one.txt'
    $localTwo = Join-Path $homeDir 'picked-two.txt'
    [IO.File]::WriteAllText($localOne, 'picked-one')
    [IO.File]::WriteAllText($localTwo, 'picked-two')
    $ids = @(ReceiptIds)
    $before = Writes
    PickFiles "$($left)PickFiles" @($localOne, $localTwo)
    PreviewText '*上传*2 个文件*0 个目录*'
    $picked = Label ManagedBatchPickedSources
    Check ($picked -like "*$homeDir*" -and $picked -like '*picked-one.txt*' -and $picked -like '*picked-two.txt*' -and
        (Writes) -eq $before) 'System selection lost source details or submitted writes before confirmation.'
    ExitPreview '开始批次'
    $rows = WaitTransfers $ids 2
    Check ((RemoteText $a 'target/picked-one.txt') -ceq 'picked-one' -and
        (RemoteText $a 'target/picked-two.txt') -ceq 'picked-two' -and (Writes) -eq ($before + 2)) 'Picker upload differed.'
    Pass 'native multi-file selection, grouped source preview and Windows to SSH upload' @{ ids = @($rows.transfer_id) }

    Choose $left $a.profile.name
    Navigate $left $folder
    SelectRows $left @('nested','same.txt')
    Choose $left '目录' -Suffix 'TypeFilter'
    Await { (Find "$($left)Entry:nested") -and !(Find "$($left)Entry:same.txt") } 'Directory classification exposed regular files.'
    SetField "$($left)Search" 'nest'
    Await { (Find "$($left)Entry:nested") -and !(Find "$($left)Entry:target") } 'Search did not combine with directory classification.'
    SetField "$($left)Search" ''
    Choose $left '全部' -Suffix 'TypeFilter'
    Await { Find "$($left)Entry:same.txt" } 'All classification did not restore the row.'
    $fileSelect = (Find "$($left)Entry:same.txt").GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern)
    Check (!$fileSelect.Current.IsSelected) 'Hidden selection returned when switching the filter back.'
    Pass 'classification and search drop hidden selections' @{ pane = $left }

    $before = Writes
    SelectRows $left @('same.txt','nested')
    Drag $left 'same.txt' $right
    PreviewText '*同主机复制*2 个文件*1 个目录*'
    ExitPreview '取消'
    Check ((Writes) -eq $before -and !(Exists $a 'target/same.txt') -and !(Exists $a 'target/nested')) 'Preview cancellation wrote files.'
    Pass 'physical multi-row drag and shared preview cancellation write nothing' @{ direction = 'left-to-right'; mutationPosts = (Writes) }

    $ids = @(ReceiptIds)
    SelectRows $left @('same.txt','nested')
    Drag $left 'nested' $right
    PreviewText '*同主机复制*2 个文件*1 个目录*'
    ExitPreview '开始批次'
    $rows = WaitTransfers $ids 2
    Check ((RemoteText $a 'target/same.txt') -ceq 'fixture-a' -and
        (RemoteText $a 'target/nested/inside.txt') -ceq 'a' -and (Writes) -eq ($before + 3)) 'Same-host batch wrote unexpected content or request count.'
    Check (@($rows | Where-Object { $_.operation.destination_path -like "$folder/target/*" }).Count -eq 2) 'Wrong same-host transfer receipts.'
    Pass 'same-host file and directory copy from physical drag' @{ ids = @($rows.transfer_id); destination = "$folder/target" }

    Navigate $left "$folder/reverse"
    Choose $right $b.profile.name
    Navigate $right $folder
    $ids = @(ReceiptIds)
    $before = Writes
    SelectRows $right @('second.txt')
    Drag $right 'second.txt' $left
    PreviewText '*跨主机复制*1 个文件*0 个目录*'
    ExitPreview '开始批次'
    $rows = WaitTransfers $ids 1
    Check ((RemoteText $a 'reverse/second.txt') -ceq 'second-b' -and
        (RemoteText $b 'second.txt') -ceq 'second-b' -and (Writes) -eq ($before + 1)) 'Cross-host batch wrote unexpected content or request count.'
    Check ($rows.operation.destination_path -ceq "$folder/reverse/second.txt") 'Wrong cross-host destination receipt.'
    Pass 'cross-host copy from reverse physical drag' @{ ids = @($rows.transfer_id); direction = 'right-to-left'; destination = "$folder/reverse/second.txt" }

    Choose $left '本机'
    Navigate $left $homeDir
    $ids = @(ReceiptIds)
    SelectRows $right @('second.txt')
    Drag $right 'second.txt' $left
    PreviewText '*下载*1 个文件*'
    ExitPreview '开始批次'
    $rows = WaitTransfers $ids 1
    Check ([IO.File]::ReadAllText((Join-Path $homeDir 'second.txt')) -ceq 'second-b') 'Downloaded content differs.'
    Pass 'SSH to Windows download from physical drag' @{ ids = @($rows.transfer_id); name = 'second.txt' }

    $trace = @(Trace)
    Check (@($trace | Where-Object path -match '^/terminal(?:[/?]|$)').Count -eq 0 -and
        @(Api '/sessions' | Where-Object { $_ }).Count -eq 0) 'Independent drag started a terminal.'
    Pass 'all UI copy cases used zero PTY' @{ terminalRequests = 0 }
} catch { $failure = $_; Write-Host $_.ScriptStackTrace }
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
        (Split-Path $resolved -Leaf).StartsWith('a2s-b11-drag-')) {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
    @{ package = $pkg; checks = $checks; failure = if ($failure) { "$failure" } else { $null } } |
        ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $outDir 'summary.json') -Encoding utf8
}
if ($failure) { throw $failure }
