#requires -Version 7.3
<#
.SYNOPSIS
Check registered team config and templates using two isolated daemons.
.DESCRIPTION
Use the integrated Windows release directory as Package. Run under pwsh -STA
for WinUI and native file pickers. FixtureOnly runs the broker/peer protocol
without opening windows. Requires Python for the loopback receipt-loss proxy.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$FixtureOnly
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
if (!$FixtureOnly) {
    if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Run WinUI acceptance using pwsh -STA.' }
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$appPath = Join-Path $packageRoot 'Agent2SSHNative.exe'
$appDll = Join-Path $packageRoot 'Agent2SSHNative.dll'
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$daemon = Join-Path $packageRoot 'tools/agent2ssh-daemon.exe'
foreach ($path in $appPath, $appDll, $cli, $daemon) {
    if (!(Test-Path -LiteralPath $path -PathType Leaf)) { throw "Missing package file $path" }
}
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$run = [Guid]::NewGuid().ToString('N').Substring(0, 10)
$tmp = [IO.Directory]::CreateTempSubdirectory('a2s-b17-team-').FullName
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "b17-team-$run" }
$evidence = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$checks = [Collections.Generic.List[string]]::new()
$processes = [Collections.Generic.List[Diagnostics.Process]]::new()
$services = [Collections.Generic.List[hashtable]]::new()
$ports = [Collections.Generic.HashSet[int]]::new()
$app = $teamWindow = $failure = $null
$peerAlias = 'b17-peer'
$limitedAlias = 'b17-limited'
$plainAlias = 'b17-plain'
$sharedName = "team-shared-$run"
$newName = "team-new-$run"
$lostName = "team-lost-$run"
$sameName = "team-unchanged-$run"
$watchFiles = 'hosts.json', 'risk_rules.toml', 'playbooks.toml', 'policy.toml', 'execution_limits.toml'

function Check($condition, [string]$message) { if (!$condition) { throw $message } }
function Pass([string]$message) { $checks.Add($message); Write-Host "PASS $message" }
function Await([scriptblock]$condition, [string]$message, [int]$seconds = 28) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if ($result = & $condition) { return $result } }
        catch [Net.Http.HttpRequestException], [Net.WebException], [Threading.Tasks.TaskCanceledException] {}
        catch {
            if ($_.Exception.GetType().Name -notin 'ElementNotAvailableException', 'HttpResponseException',
                'TaskCanceledException', 'MethodInvocationException') { throw }
        }
        Start-Sleep -Milliseconds 120
    } while ($clock.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Write-Evidence([string]$name, $value) {
    ConvertTo-Json -InputObject $value -Depth 15 | Set-Content -LiteralPath (Join-Path $evidence "$name.json") -Encoding utf8NoBOM
}
function Port {
    do {
        $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
        $listener.Start()
        try { $number = $listener.LocalEndpoint.Port } finally { $listener.Stop() }
    } until ($ports.Add($number))
    $number
}
function Launch([string]$file, [string[]]$arguments, $service = $null, [switch]$Pipe) {
    $info = [Diagnostics.ProcessStartInfo]::new($file)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $file -cne $appPath
    $info.WorkingDirectory = $tmp
    $info.RedirectStandardOutput = $info.RedirectStandardError = $Pipe.IsPresent
    if ($service) {
        foreach ($key in 'AGENT2SSH_CONFIG_DIR','APPDATA','LOCALAPPDATA','HOME','USERPROFILE') { $info.Environment[$key] = $service.config }
        $info.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $service.config 'layout'
        $info.Environment['AGENT2SSH_DAEMON_ADDR'] = $service.address
        foreach ($key in 'AGENT2SSH_DAEMON_TOKEN','AGENT2SSH_DAEMON_URL','COMPLETE') { [void]$info.Environment.Remove($key) }
    }
    foreach ($argument in $arguments) { $info.ArgumentList.Add($argument) }
    $child = [Diagnostics.Process]::Start($info)
    $processes.Add($child)
    $child
}
function Fixture-Cli($service, [string[]]$arguments, [switch]$Lifecycle) {
    $child = Launch $cli $arguments $service -Pipe:(!$Lifecycle)
    if (!$Lifecycle) { $stdout = $child.StandardOutput.ReadToEndAsync(); $stderr = $child.StandardError.ReadToEndAsync() }
    Check ($child.WaitForExit(20000) -and $child.ExitCode -eq 0) "Fixture CLI failed: $($arguments -join ' ')"
    if (!$Lifecycle) {
        Check ($stdout.Wait(4000) -and $stderr.Wait(4000)) 'Fixture CLI output did not close.'
        $stdout.GetAwaiter().GetResult()
    }
}
function Api($service, [string]$path, [string]$method = 'GET', $body = $null, [switch]$Raw, [string]$Instance) {
    $headers = @{ Authorization = "Bearer $($service.token)" }
    if ($Instance) { $headers['x-agent2ssh-workflow-instance'] = $Instance }
    elseif ($service.health) { $headers['x-agent2ssh-workflow-instance'] = $service.health.instance_id }
    $request = @{ Method = $method; Uri = "http://$($service.address)$path"; Headers = $headers; NoProxy = $true; TimeoutSec = 30 }
    if ($null -ne $body) { $request.ContentType = 'application/json'; $request.Body = ConvertTo-Json $body -Depth 12 -Compress }
    if ($Raw) { return Invoke-WebRequest @request -SkipHttpErrorCheck }
    Invoke-RestMethod @request
}
function Host-Row([string]$name, [string]$address) { @{ name = $name; host = $address; user = 'fixture'; port = 22 } }
function Boot([string]$side, [string]$address, [int]$limit) {
    $service = @{ config = [IO.Directory]::CreateDirectory((Join-Path $tmp $side)).FullName; address = "127.0.0.1:$(Port)" }
    $services.Add($service)
    @{ schema_version = 1; hosts = @((Host-Row $sharedName $address), (Host-Row $sameName 'consistent.invalid')) } |
        ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $service.config 'hosts.json') -Encoding utf8NoBOM
    Set-Content -LiteralPath (Join-Path $service.config 'risk_rules.toml') -Encoding utf8NoBOM -Value "# risk fixture $side $run"
    Set-Content -LiteralPath (Join-Path $service.config 'policy.toml') -Encoding utf8NoBOM -Value "# policy fixture $side $run"
    Set-Content -LiteralPath (Join-Path $service.config 'execution_limits.toml') -Encoding utf8NoBOM -Value "default_source_per_minute = $limit"
    Fixture-Cli $service @('daemon','start') -Lifecycle
    $service.token = (Get-Content -Raw -LiteralPath (Join-Path $service.config 'daemon.token')).Trim()
    $service.health = Await { $health = Api $service '/health'; if ($health.ok) { $health } } "Daemon $side did not start."
    Check (($service.health.config_dir -replace '^[\\]{2}\?[\\]', '') -ieq $service.config) "Daemon $side config directory escaped the fixture."
    $service
}
function Config-State($service) {
    $state = [ordered]@{}
    foreach ($name in $watchFiles) {
        $path = Join-Path $service.config $name
        $state[$name] = if (Test-Path -LiteralPath $path -PathType Leaf) { (Get-FileHash -LiteralPath $path).Hash } else { 'absent' }
    }
    ConvertTo-Json $state -Compress
}
function Registry { (Fixture-Cli $broker @('daemon','registry','list') | ConvertFrom-Json).snapshot.revision }
function Prefix([string]$alias, [string]$revision) { "/remote-workflow/$alias/$revision/$($peer.health.instance_id)" }
function Relay([string]$operation, [hashtable]$body = @{}) {
    Invoke-RestMethod "http://127.0.0.1:$relayControl/$operation" -Method POST -NoProxy -TimeoutSec 5 -ContentType 'application/json' `
        -Body (ConvertTo-Json (@{ op = $operation } + $body) -Compress -Depth 12)
}
function Posts([string]$route) { (Relay stats).requests | Where-Object { $_.path -ceq $route -and $_.method -ceq 'POST' } }
function Assert-Local { Check ((Config-State $broker) -ceq $brokerBefore) 'Portable config on the Windows broker changed.' }
function Save-Bundle([string]$file, $bundle) {
    ConvertTo-Json $bundle -Depth 12 | Set-Content -LiteralPath $file -Encoding utf8NoBOM
}

function Prop($property, $value) { [Windows.Automation.PropertyCondition]::new($property, $value) }
function By-Id([string]$id) { Prop ([Windows.Automation.AutomationElement]::AutomationIdProperty) $id }
function Find($parent, [string]$id) {
    if ($parent) { $parent.FindFirst([Windows.Automation.TreeScope]::Descendants, (By-Id $id)) }
}
function Windows {
    [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,
        (Prop ([Windows.Automation.AutomationElement]::ProcessIdProperty) $app.Id))
}
function Control([string]$id) { Find $teamWindow "RegisteredTeam$id" }
function Element-Text($item) {
    if ($item) { if ($item.Current.HelpText) { $item.Current.HelpText } else { $item.Current.Name } }
}
function Text([string]$id) { Element-Text (Control $id) }
function Invoke-Control($item) { $item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Click([string]$id) {
    Invoke-Control (Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Control $id unavailable.")
}
function Set-Path([string]$value) {
    $field = Await { $item = Control ImportPath; if ($item -and $item.Current.IsEnabled) { $item } } 'Import file field unavailable.'
    $field.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}
. "$PSScriptRoot/registered-selection.ps1"
function Select-Choice($box, [string]$name, [switch]$Expand, [switch]$Contains) {
    $pattern = if ($Expand) { $box.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern) }
    if ($pattern) { $pattern.Expand() }
    $item = Await {
        $selectable = Prop ([Windows.Automation.AutomationElement]::IsSelectionItemPatternAvailableProperty) $true
        $parents = if ($Expand) { @($box) + @(Windows) } else { @($box) }
        foreach ($parent in $parents) {
            foreach ($row in $parent.FindAll([Windows.Automation.TreeScope]::Descendants, $selectable)) {
                if ($row.Current.Name -ceq $name -or ($Contains -and $row.Current.Name.Contains($name))) { return $row }
            }
        }
    } "Choice unavailable: $name"
    Select-RegisteredRow $box $item $pattern $name -Contains:$Contains
}
function Select-Team([string]$id, [string]$name, [switch]$Expand, [switch]$Contains) {
    $box = Await { $item = Control $id; if ($item -and $item.Current.IsEnabled) { $item } } "Selector $id unavailable."
    Select-Choice $box $name -Expand:$Expand -Contains:$Contains
}
function Find-Confirmation([string]$prefix = 'RegisteredTeam') {
    Windows | ForEach-Object { Find $_ "${prefix}Confirm" } | Select-Object -First 1
}
function Confirm([string]$prefix = 'RegisteredTeam', [switch]$Cancel, [string[]]$Expected = @()) {
    $dialog = Await { Find-Confirmation $prefix } "$prefix dialog unavailable."
    $details = Element-Text (Await { Find $dialog "${prefix}ConfirmTarget" } 'Confirmation details unavailable.')
    foreach ($part in $Expected) { Check ($details.Contains($part)) "Confirmation omits $part" }
    $button = if ($Cancel) { 'CloseButton' } else { 'PrimaryButton' }
    Invoke-Control (Await { Find $dialog $button } "Confirmation $button unavailable.")
}
if (!$FixtureOnly) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class B17TeamPicker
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
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern IntPtr GetWindow(IntPtr hwnd, uint command);
}
'@
}
function Native-Picker([string]$destination, [switch]$Save) {
    if (!$teamWindow -or $teamWindow.Current.ProcessId -ne $app.Id -or
        [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($destination)) -ine $tmp) { throw 'Unexpected fixture target' }
    if ($Save -and (Test-Path -LiteralPath $destination)) { throw 'Fixture export destination already exists' }
    if (!$Save -and !(Test-Path -LiteralPath $destination -PathType Leaf)) { throw 'Missing fixture import file' }
    $ownerHandle = [IntPtr]$teamWindow.Current.NativeWindowHandle
    $dialog = Await {
        $handle = [B17TeamPicker]::GetForegroundWindow()
        if ($ownerHandle -ne [IntPtr]::Zero -and $handle -ne [IntPtr]::Zero -and
            [B17TeamPicker]::GetWindow($handle,4) -eq $ownerHandle -and
            [Windows.Automation.AutomationElement]::FromHandle($handle).Current.ClassName -eq '#32770' -and
            [B17TeamPicker]::Child($handle,1,'Button') -ne [IntPtr]::Zero) { $handle }
    } 'The registered team window did not display its native file picker.'
    $null = Await { [B17TeamPicker]::Choose($dialog,$ownerHandle,1,$destination) } 'Could not submit the test file to the owned picker.'
    $null = Await { [B17TeamPicker]::GetForegroundWindow() -eq $ownerHandle } 'Picker did not return to the team window.'
}
function Run-WinUI {
    # The common dialog starts in the child profile's Desktop, not the caller's.
    foreach ($folder in 'Desktop','Documents','Downloads') {
        [void][IO.Directory]::CreateDirectory((Join-Path $broker.config $folder))
    }
    $script:app = Launch $appPath @() $broker
    $null = Await { $app.Refresh(); !$app.HasExited -and $app.MainWindowHandle -ne [IntPtr]::Zero } 'WinUI did not start.'
    $main = [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    $null = Await { (Get-Content -LiteralPath (Join-Path $broker.config 'app.log') -Tail 100 -ErrorAction SilentlyContinue) -match
        'event stream client connected' } 'WinUI did not connect to the isolated Windows broker.'
    Invoke-Control (Await { Find $main 'TopMenuTools' } 'Main navigation menu unavailable.')
    Expand-ReviewRegisteredMenu $main
    Invoke-Control (Await { Windows | ForEach-Object { Find $_ 'MenuRegisteredTeam' } | Select-Object -First 1 } 'Registered team menu unavailable.')
    $script:teamWindow = Await { Windows | Where-Object { Find $_ 'RegisteredTeamService' } | Select-Object -First 1 } 'Registered team window did not open.'
    $null = Await { (Text Status) -like '*请选择登记服务*' } 'A service was implicitly selected.'

    Select-Team Service $limitedAlias -Expand
    $null = Await { (Text Status) -like '*令牌受限*' } 'Scoped registration was not rejected in WinUI.'
    Check (!(Control Export).Current.IsEnabled) 'Scoped registration displayed a writable action.'
    Select-Team Service $plainAlias -Expand
    $null = Await { (Text Status) -like '*HTTPS*' } 'Untrusted HTTP registration was not rejected in WinUI.'
    Select-Team Service $peerAlias -Expand
    $null = Await { $value = Text Source; $value -like "*$peerAlias*" -and $value -like "*$($peer.health.instance_id)*" } 'WinUI did not bind the required peer instance.'

    Click Export
    Native-Picker $exportFile -Save
    $null = Await { (Text Result) -like "*$exportFile*" -and (Test-Path -LiteralPath $exportFile) } 'WinUI did not save export locally.'
    $exported = Get-Content -LiteralPath $exportFile -Raw | ConvertFrom-Json
    Check (($exported.hosts | Where-Object name -CEQ $sharedName).host -ceq 'peer-before.invalid') 'The saved file did not come from the selected peer.'
    Pass 'WinUI Save As wrote the selected peer export to the Windows fixture path.'

    Click Browse
    Native-Picker $bundleFile
    $null = Await { (Text Diff) -like "*新增 $newName*" -and (Text Diff) -like '*peer-before.invalid:22*' -and
        (Text Diff) -like '*peer-after.invalid:22*' -and (Text Diff) -like '*risk_rules.toml*' -and (Text Diff) -like "*$sameName*" } 'WinUI did not render exact peer changes.'
    Check (!(Control Service).Current.IsEnabled -and @(Posts '/config/import').Count -eq 0) 'Preview did not protect the draft or wrote before confirmation.'
    Click Import
    Confirm -Cancel -Expected @($peerAlias, $peer.health.instance_id, $bundleFile, $newName, 'risk_rules.toml')
    Check (@(Posts '/config/import').Count -eq 0) 'Cancel wrote a peer import.'

    Click Import
    $null = Await { Find-Confirmation } 'Import confirmation did not open for file expiry test.'
    Add-Content -LiteralPath $bundleFile -Encoding utf8NoBOM -Value ''
    Confirm
    $null = Await { (Text Status) -like '*本机文件已变化*' } 'External file edit did not invalidate its preview.'
    Check (@(Posts '/config/import').Count -eq 0) 'Expired file preview wrote to the peer.'

    Click Preview
    $null = Await { (Control Import).Current.IsEnabled } 'WinUI did not re-preview the file.'
    Click Import
    $null = Await { Find-Confirmation } 'Import confirmation did not open for remote expiry test.'
    $null = Api $peer '/config/import' POST @{ hosts = @((Host-Row $sharedName 'peer-concurrent.invalid')) }
    Confirm
    $null = Await { (Text Status) -like '*对端配置版本或差异已变化*' } 'A peer edit that preserved the same operation and host list did not expire the preview.'
    Check (@(Posts '/config/import').Count -eq 0) 'Expired peer preview wrote to the peer.'
    Pass 'WinUI preview renders concrete changes and protects the draft, and cancellation, file edits and peer edits cause zero forwarded writes.'

    Click Preview
    $null = Await { (Text Diff) -like '*peer-concurrent.invalid*' } 'WinUI preview did not show latest peer config.'
    Click Import
    Confirm -Expected @($peerAlias, $bundleFile, $sharedName)
    $null = Await { (Text Result) -like '*回读对端配置*' } 'WinUI did not show the actual peer readback.'
}

try {
    $broker = Boot 'broker' 'broker-before.invalid' 61
    $peer = Boot 'peer' 'peer-before.invalid' 57
    Check ($broker.health.instance_id -cne $peer.health.instance_id) 'Broker and peer instances must be distinct.'
    foreach ($service in $broker, $peer) {
        Check ($service.health.capabilities -contains 'remote.workflow.extended_settings') 'Both daemons must advertise the registered settings extension.'
    }
    $relayPort = Port
    $relayControl = Port
    $null = Launch $python @('-u',(Join-Path $PSScriptRoot 'fixture-proxy.py'),'--listen',"$relayPort",'--upstream',$peer.address,'--control',"$relayControl") -Pipe
    $null = Await { Invoke-RestMethod "http://127.0.0.1:$relayControl/stats" -NoProxy -TimeoutSec 2 } 'Fixture proxy did not start.'
    $registryPath = Join-Path $broker.config 'remotes.toml'
    $registryText = @"
[[remotes]]
alias = "$peerAlias"
url = "http://127.0.0.1:$relayPort"
token = "$($peer.token)"

[[remotes]]
alias = "$limitedAlias"
url = "http://127.0.0.1:$relayPort"
token = "$($peer.token)"
[remotes.scope]
allowed_hosts = ["$sharedName"]

[[remotes]]
alias = "$plainAlias"
url = "http://localhost:$relayPort"
token = "$($peer.token)"
"@
    Set-Content -LiteralPath $registryPath -Encoding utf8NoBOM -Value $registryText
    $revision = Registry
    $prefix = Prefix $peerAlias $revision
    $brokerBefore = Config-State $broker
    $peerBefore = Config-State $peer
    $bundleFile = Join-Path $tmp 'import-team.json'
    $exportFile = Join-Path $tmp 'saved-team.json'
    $lossFile = Join-Path $tmp 'loss-team.json'
    $bundle = @{ hosts = @((Host-Row $newName 'new.invalid'), (Host-Row $sharedName 'peer-after.invalid'),
        (Host-Row $sameName 'consistent.invalid')); risk_rules = "# imported-$run`n"; playbooks = "# playbooks-$run`n" }
    $lostBundle = @{ hosts = @((Host-Row $lostName 'lost.invalid')) }
    Save-Bundle $bundleFile $bundle
    Save-Bundle $lossFile $lostBundle

    $null = Relay reset
    $bound = Api $broker '/remote-workflow/bind' POST @{ alias = $peerAlias; registry = $revision }
    Check ($bound.service_settings -and $bound.trusted_service_management -and $bound.health.instance_id -ceq $peer.health.instance_id) 'Peer capability binding mismatch.'
    $limited = Prefix $limitedAlias $revision
    $plain = Prefix $plainAlias $revision
    $old = Prefix $peerAlias ('0' * 64)
    $otherInstance = "/remote-workflow/$peerAlias/$revision/$([Guid]::NewGuid())"
    foreach ($candidate in $limited, $plain, $old, $otherInstance) {
        $rejected = Api $broker "$candidate/config/import" POST $bundle -Raw
        Check ($rejected.StatusCode -in 403,409,412) "Unexpected rejection status $($rejected.StatusCode) for $candidate"
        $rejected = Api $broker "$candidate/config/templates/apply" POST @{ template_id = 'development' } -Raw
        Check ($rejected.StatusCode -in 403,409,412) "Unexpected template rejection status $($rejected.StatusCode) for $candidate"
    }
    Check (@(Posts '/config/import').Count -eq 0 -and @(Posts '/config/templates/apply').Count -eq 0 -and
        (Config-State $peer) -ceq $peerBefore) 'Denied requests reached a write on the peer.'
    Assert-Local
    Pass 'Scoped and untrusted registrations, stale registry, and wrong peer epoch forward zero writes.'

    $exported = Api $broker "$prefix/config/export"
    $delta = Api $broker "$prefix/config/import/preview" POST $bundle
    Check (($exported.hosts | Where-Object name -CEQ $sharedName).host -ceq 'peer-before.invalid' -and
        $delta.hosts_to_add -contains $newName -and $delta.hosts_to_update -contains $sharedName -and
        $delta.hosts_to_skip -contains $sameName -and $delta.risk_rules_change -ceq 'overwrite' -and
        $delta.playbooks_change -ceq 'new') 'Export or preview did not reflect the selected peer.'
    Assert-Local
    Check ((Config-State $peer) -ceq $peerBefore) 'Read-only export or preview rewrote peer configuration.'
    Write-Evidence preview $delta

    if (!$FixtureOnly) { Run-WinUI }
    else {
        $imported = Api $broker "$prefix/config/import" POST $bundle
        Check ($imported.hosts_added -eq 1 -and $imported.hosts_updated -eq 1 -and $imported.hosts_skipped -eq 1 -and
            $imported.risk_rules_imported -and $imported.playbooks_imported) 'Peer import receipt did not match the preview.'
    }
    $actual = Api $peer '/config/export'
    Check (@(Posts '/config/import').Count -eq 1 -and $actual.hosts.name -contains $newName -and
        ($actual.hosts | Where-Object name -CEQ $sharedName).host -ceq 'peer-after.invalid' -and
        $actual.risk_rules -ceq $bundle.risk_rules -and $actual.playbooks -ceq $bundle.playbooks) 'Import did not write the exact files exactly once to the selected peer.'
    Assert-Local
    Pass 'One confirmed broker submission writes the exact host changes, risk rules and playbooks to the peer only.'

    $null = Relay reset
    $template = (Api $broker "$prefix/config/templates") | Where-Object id -CEQ 'development'
    Check ($template -and $template.files -contains 'policy.toml' -and $template.files -contains 'execution_limits.toml') 'Peer template file manifest missing.'
    $beforeApply = Config-State $peer
    $snapshotsBefore = @((Api $peer '/config/snapshots') | ForEach-Object id)
    if (!$FixtureOnly) {
        Click Templates
        Select-Team TemplateList 'development' -Contains
        Click TemplateApply
        Confirm -Cancel -Expected @($peerAlias, 'development', 'policy.toml', 'execution_limits.toml', 'pre-template')
        Check (@(Posts '/config/templates/apply').Count -eq 0 -and (Config-State $peer) -ceq $beforeApply) 'Cancelled template modified the peer.'
        Click TemplateApply
        Confirm -Expected @($peerAlias, $peer.health.instance_id, 'development')
        $null = Await { (Text Status) -like '*模板应用回执*' -and (Text SnapshotDetails) -like '*pre-template*' } 'WinUI did not render the rollback receipt.'
        $snapshots = @((Api $peer '/config/snapshots') | Where-Object { $_.label -ceq 'pre-template' -and $_.id -cnotin $snapshotsBefore })
        Check ($snapshots.Count -eq 1 -and (Text SnapshotDetails).Contains($snapshots[0].id)) 'WinUI receipt did not name the exact new peer snapshot.'
        $rollbackId = $snapshots[0].id
    } else {
        $applied = Api $broker "$prefix/config/templates/apply" POST @{ template_id = $template.id }
        $rollbackId = $applied.rollback_snapshot_id
        Check ($applied.template_id -ceq $template.id -and $applied.rollback_snapshot.id -ceq $rollbackId -and
            $applied.rollback_snapshot.label -ceq 'pre-template') 'Peer template rollback receipt was invalid.'
    }
    Check (@(Posts '/config/templates/apply').Count -eq 1 -and (Config-State $peer) -cne $beforeApply) 'Template apply did not produce exactly one peer write.'
    Assert-Local
    if (!$FixtureOnly) {
        Click Rollback
        $settings = Await { Windows | Where-Object { Find $_ 'RegisteredSettingsSnapshotList' } |
            Select-Object -First 1 } 'Rollback navigation did not open registered snapshots.'
        $null = Await {
            $list = Find $settings 'RegisteredSettingsSnapshotList'
            if (!$list) { return $false }
            $rows = $list.GetCurrentPattern([Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
            $rows.Count -eq 1 -and $rows[0].Current.Name.Contains($rollbackId)
        } 'Rollback navigation failed to select the exact snapshot id.'
        Check ((Config-State $peer) -cne $beforeApply -and @(Posts "/config/snapshots/$rollbackId/restore").Count -eq 0) 'Rollback navigation restored configuration without confirmation.'
        Invoke-Control (Await { $button = Find $settings 'RegisteredSettingsSnapshotRestore'; if ($button.Current.IsEnabled) { $button } } 'Snapshot restore unavailable.')
        Confirm -prefix RegisteredSettings -Expected @($peerAlias, $rollbackId)
        $null = Await { (Element-Text (Find $settings 'RegisteredSettingsResult')) -like "*$rollbackId*" -and
            (Config-State $peer) -ceq $beforeApply } 'WinUI rollback did not restore the selected peer files.'
        Invoke-Control (Find $settings 'RegisteredSettingsClose')
    } else {
        $restored = Api $broker "$prefix/config/snapshots/$rollbackId/restore" POST @{}
        Check ($restored.restored.id -ceq $rollbackId) 'Restore did not use the exact rollback id.'
    }
    Check (@(Posts "/config/snapshots/$rollbackId/restore").Count -eq 1 -and (Config-State $peer) -ceq $beforeApply) 'Template rollback did not recover the exact peer files.'
    Assert-Local
    Pass 'Template application creates an exact peer rollback snapshot and the confirmed restore recovers the previous files.'

    $null = Relay reset
    $null = Relay set @{ rules = @{ '/config/templates/apply' = @{ mode = 'drop'; method = 'POST'; times = 1; exact = $true } } }
    $snapshotsBeforeLoss = @((Api $peer '/config/snapshots') | ForEach-Object id)
    if (!$FixtureOnly) {
        Click TemplateApply
        Confirm -Expected @($peerAlias, 'development')
        $null = Await { (Text Status) -like '*回执仍待确认*' -and
            (Text Result) -like '*发现新增 pre-template 快照*' } 'Lost template reply did not surface the new snapshot for review.'
        Check (!(Control TemplateApply).Current.IsEnabled -and [string]::IsNullOrEmpty((Text SnapshotDetails))) 'Unknown template displayed a confirmed rollback or allowed another write.'
        Click Acknowledge
        Confirm -Expected @($peerAlias, 'development')
    } else {
        $lostTemplate = Api $broker "$prefix/config/templates/apply" POST @{ template_id = $template.id } -Raw
        Check ($lostTemplate.StatusCode -eq 502 -and ($lostTemplate.Content | ConvertFrom-Json).code -ceq 'remote_service_receipt_unknown') 'Dropped template reply did not become unknown.'
        $null = Api $broker "$prefix/config/snapshots"
    }
    $lostSnapshot = @((Api $peer '/config/snapshots') | Where-Object { $_.label -ceq 'pre-template' -and $_.id -cnotin $snapshotsBeforeLoss })
    $templateTrace = @((Relay stats).requests)
    $templateWrites = @($templateTrace | Where-Object { $_.path -ceq '/config/templates/apply' -and $_.method -ceq 'POST' })
    Check ($lostSnapshot.Count -eq 1 -and $templateWrites.Count -eq 1 -and $templateWrites[0].mode -ceq 'drop' -and
        @($templateTrace | Where-Object { $_.path -ceq '/config/snapshots' -and $_.at -gt $templateWrites[0].at }).Count -gt 0) 'Lost template reply retried the write or failed to check peer snapshots.'
    Assert-Local
    Write-Evidence 'lost-template-trace' $templateTrace
    Pass 'A lost template receipt preserves one peer mutation and reads back newly observed snapshots without replay.'

    $null = Relay reset
    $null = Relay set @{ rules = @{ '/config/import' = @{ mode = 'drop'; method = 'POST'; times = 1; exact = $true } } }
    if (!$FixtureOnly) {
        Click Team
        Set-Path $lossFile
        Click Preview
        $null = Await { (Text Diff) -like "*$lostName*" } 'Could not preview the lost-response test file.'
        Click Import
        Confirm -Expected @($peerAlias, $lossFile, $lostName)
        $null = Await { (Text Status) -like '*回执仍待确认*' -and (Text Result) -like '*回读对端配置*' } 'Lost import reply did not enter read-only review.'
        Check (!(Control Service).Current.IsEnabled -and !(Control Import).Current.IsEnabled) 'Unknown import reopened the target picker or confirm button.'
        Click Review
        $null = Await { (Control Acknowledge).Current.IsEnabled } 'Unknown import could not be reviewed.'
        Click Acknowledge
        Confirm -Expected @($peerAlias, $lossFile)
        $null = Await { (Text Status) -like '*已结束结果核对*' } 'Unknown import review could not be completed.'
    } else {
        $lost = Api $broker "$prefix/config/import" POST $lostBundle -Raw
        Check ($lost.StatusCode -eq 502 -and ($lost.Content | ConvertFrom-Json).code -ceq 'remote_service_receipt_unknown') 'Dropped reply did not become unknown.'
        $afterLoss = Api $broker "$prefix/config/import/preview" POST $lostBundle
        Check ($afterLoss.hosts_to_skip -contains $lostName) 'Read-only preview did not see the applied host.'
    }
    $trace = @((Relay stats).requests)
    $writes = @($trace | Where-Object { $_.method -ceq 'POST' -and $_.path -ceq '/config/import' })
    Check ($writes.Count -eq 1 -and $writes[0].mode -ceq 'drop' -and
        @($trace | Where-Object { $_.path -ceq '/config/import/preview' -and $_.at -gt $writes[0].at }).Count -gt 0 -and
        (Api $peer '/config/export').hosts.name -contains $lostName) 'Unknown result retried the mutation or omitted the read-only verification.'
    Assert-Local
    Write-Evidence 'lost-receipt-trace' $trace
    Pass 'A lost import receipt preserved the one peer write and was followed by read-only observation with zero retries.'
} catch { $failure = $_ }
finally {
    if ($app -and !$app.HasExited) { $app.Kill(); $null = $app.WaitForExit(5000) }
    foreach ($service in $services) {
        if ($service.token) { try { Fixture-Cli $service @('daemon','stop') -Lifecycle } catch { Write-Warning 'Fixture daemon stop failed.' } }
    }
    foreach ($child in $processes) {
        if (!$child.HasExited) { $child.Kill(); $null = $child.WaitForExit(5000) }
        $child.Dispose()
    }
    $hashes = foreach ($path in $appPath, $appDll, $cli, $daemon) {
        @{ file = [IO.Path]::GetFileName($path); sha256 = (Get-FileHash -LiteralPath $path).Hash }
    }
    Write-Evidence summary @{ passed = !$failure; fixture_only = $FixtureOnly.IsPresent; checks = $checks;
        sha256 = @($hashes); error = if ($failure) { $failure.ToString() } }
    $resolvedTemp = [IO.Path]::GetFullPath($tmp)
    if ([IO.Path]::GetDirectoryName($resolvedTemp) -ieq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($resolvedTemp).StartsWith('a2s-b17-team-')) {
        Remove-Item -LiteralPath $resolvedTemp -Recurse -Force
    }
}
if ($failure) { throw $failure }
Write-Host "Evidence $evidence"
