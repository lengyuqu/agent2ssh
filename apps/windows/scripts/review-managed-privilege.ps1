#requires -Version 7.3
# Interactive Windows desktop. Build fixture-privilege.Dockerfile as agent2ssh-auth16:local.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$DockerDistro)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class Auth16Dialog {
    [DllImport("user32.dll")] public static extern IntPtr SendMessageW(IntPtr window, uint msg, IntPtr w, IntPtr l);
}
'@
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$cli = "$packageRoot/tools/agent2ssh.exe"
$config = [IO.Directory]::CreateTempSubdirectory('a2s-auth16-').FullName
$alias = 'auth16-' + [guid]::NewGuid().ToString('N').Substring(0,10)
$login = [guid]::NewGuid().ToString('N')
$rootPassword = [guid]::NewGuid().ToString('N')
$server = $app = $daemon = $null
function Check($ok, $label) { if (!$ok) { throw $label } }
function Await([scriptblock]$probe,[string]$label,[int]$seconds=20) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { $value = & $probe; if ($value) { return $value } }
        catch [Windows.Automation.ElementNotAvailableException] {}
        Start-Sleep -Milliseconds 140
    } while ($timer.Elapsed.TotalSeconds -lt $seconds)
    throw "Timeout $label"
}
function Engine {
    if ($DockerDistro) { $input | wsl.exe -d $DockerDistro -u root -- docker @args }
    else { $input | docker.exe @args }
    Check ($LASTEXITCODE -eq 0) 'Docker fixture failed'
}
function Find-Control($scope,[string]$id) {
    if (!$scope) { return }
    $scope.FindFirst([Windows.Automation.TreeScope]::Descendants,
        [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::AutomationIdProperty,$id))
}
function Window([int]$owner,[string]$title) {
    $filter = [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::ProcessIdProperty,$owner)
    foreach ($item in [Windows.Automation.AutomationElement]::RootElement.FindAll([Windows.Automation.TreeScope]::Children,$filter)) {
        if ($item.Current.Name -ceq $title) { return $item }
    }
}
function Control([string]$id) { Await { Find-Control $main $id } $id }
function Press($item) { $item.GetCurrentPattern([Windows.Automation.InvokePattern]::Pattern).Invoke() }
function Fill([string]$id,[string]$value) {
    $item = Control $id
    if ($id -in 'HostPassword','HostSuPassword') { Check $item.Current.IsPassword "Unmasked $id" }
    $item.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern).SetValue($value)
}
function Edit-SuPassword([string]$choice, [string]$expected) {
    Press (Control WorkspaceEditHost)
    Check ((Control HostSuPasswordState).Current.Name -eq $expected) 'Unexpected su password state'
    $field = Control HostSuPasswordAction
    $field.SetFocus()
    $field.GetCurrentPattern([Windows.Automation.ExpandCollapsePattern]::Pattern).Expand()
    $option = Await {
        $field.FindFirst([Windows.Automation.TreeScope]::Descendants,
            [Windows.Automation.PropertyCondition]::new([Windows.Automation.AutomationElement]::NameProperty,$choice))
    } "su option $choice" 5
    $option.GetCurrentPattern([Windows.Automation.SelectionItemPattern]::Pattern).Select()
    if ($choice -eq '替换') { Fill HostSuPassword $rootPassword }
    Press (Control PrimaryButton)
    $null = Await { !(Find-Control $main HostSuPasswordAction) } "save $choice"
}
function Api([string]$path, [string]$mode) {
    $params = @{Uri="http://$address/$path"; NoProxy=$true; TimeoutSec=8; Headers=@{Authorization="Bearer $token"}}
    if ($mode) { $params.Method='Put'; $params.ContentType='application/json'; $params.Body=(@{mode=$mode}|ConvertTo-Json) }
    Invoke-RestMethod @params
}
function Launch([string]$exe,[string[]]$arguments,[switch]$gui) {
    $start = [Diagnostics.ProcessStartInfo]::new($exe)
    $start.WorkingDirectory = Split-Path $exe
    $start.UseShellExecute = $false
    $start.CreateNoWindow = !$gui
    $start.RedirectStandardOutput = $start.RedirectStandardInput = !$gui
    foreach ($name in @($start.Environment.Keys)) { if ($name -like 'AGENT2SSH_*') { [void]$start.Environment.Remove($name) } }
    foreach ($name in 'AGENT2SSH_CONFIG_DIR','AGENT2SSH_LAYOUT_DIR','APPDATA','LOCALAPPDATA') { $start.Environment[$name]=$config }
    $start.Environment['AGENT2SSH_DAEMON_ADDR']=$address
    $start.Environment['AGENT2SSH_AUTO_UNLOCK']='0'
    if ($exe -like '*agent2ssh-mcp.exe') {
        $start.Environment['AGENT2SSH_SOURCE']='auth16'
        $start.Environment['AGENT2SSH_BINDING_KEY']=$binding
    }
    foreach ($arg in $arguments) { $start.ArgumentList.Add($arg) }
    [Diagnostics.Process]::Start($start)
}
function Run-Client([string[]]$arguments,[switch]$json) {
    $proc = Launch $cli $arguments
    $output = $proc.StandardOutput.ReadToEndAsync()
    Check ($proc.WaitForExit(25000) -and $proc.ExitCode -eq 0) "CLI $($arguments[0..1]) failed"
    if ($json) { $output.Result | ConvertFrom-Json }
}
function Start-FixtureDaemon([string]$intent) {
    Run-Client @('daemon','start')
    $script:token = (Get-Content "$config/daemon.token" -Raw).Trim()
    $health = Api health
    $proc = Get-Process -Id $health.pid
    Check ($proc.Path -eq "$packageRoot\tools\agent2ssh-daemon.exe") 'Wrong daemon'
    $script:daemon = $proc
    $vault = Invoke-RestMethod -NoProxy -Uri "http://$address/secrets/unlock" -Method Post -TimeoutSec 15 -ContentType 'application/json' -Headers @{Authorization="Bearer $token"} -Body (@{intent=$intent;password=$master}|ConvertTo-Json)
    Check $vault.unlocked 'Fixture vault unavailable'
}
function Stop-Fixture {
    if ($app -and !$app.HasExited) {
        [void]$app.CloseMainWindow()
        if (!$app.WaitForExit(5000)) { $app.Kill(); $app.WaitForExit() }
    }
    if ($daemon -and !$daemon.HasExited) {
        Run-Client @('daemon','stop')
        Check ($daemon.WaitForExit(5000)) 'Fixture daemon still alive'
    }
}
function Test-Task([string]$mode,[string]$method,[string]$action,[switch]$mcp) {
    $null = Api approval/mode $mode
    Check ((Api approval/mode).mode -eq $mode) 'Posture readback failed'
    $request = [guid]::NewGuid().ToString('N')
    $command = 'id -u'
    if ($mcp) {
        $call = @{jsonrpc='2.0';id=1;method='tools/call';params=@{name='ssh_task_start';arguments=@{
            host=$alias;command=$command;privileged=$true;method=$method;request_id=$request}}}
        $client = Launch "$packageRoot/tools/agent2ssh-mcp.exe" @()
        try {
            $client.StandardInput.WriteLine(($call | ConvertTo-Json -Depth 6 -Compress))
            $client.StandardInput.Close()
            $reply = $client.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(20)).GetAwaiter().GetResult() | ConvertFrom-Json
            $task = $reply.result.structuredContent
        } finally { [void]$client.WaitForExit(3000) }
    } else {
        $task = Run-Client @('exec',$alias,$command,'--privileged','--method',$method,'--request-id',$request,'--background','--json') -json
    }
    Check ($task.task_id -and $task.request_id -ceq $request) "Missing $method receipt"
    $title = "Agent2SSH · $method · 单次提权审批"
    if ($mode -ne 'full') {
        $dialog = Await { Window $daemon.Id $title } "$mode $method approval"
        $details = Find-Control $dialog '101'
        $text = $details.Current.Name.TrimEnd()
        Check ($text.Contains($alias) -and $text.Contains("fixture → root ($method)") -and $text.EndsWith($command)) 'Different review target'
        Check (!$text.Contains($login) -and !$text.Contains($rootPassword)) 'Secret in review'
        $default = [Auth16Dialog]::SendMessageW($dialog.Current.NativeWindowHandle, 0x400, 0, 0)
        Check (($default.ToInt64() -band 0xffff) -eq 2) 'Deny must be the default'
        switch ($action) {
            { $_ -in 'approve','reject' } {
                $id = if ($action -eq 'approve') { '6' } else { '2' }
                $button = Find-Control $dialog $id
                Check ($button.Current.ProcessId -eq $daemon.Id -and $button.Current.ClassName -eq 'Button') 'Wrong dialog button'
                # BM_CLICK activates the real button on the isolated daemon window.
                [void][Auth16Dialog]::SendMessageW($button.Current.NativeWindowHandle, 0xf5, 0, 0)
            }
            cancel { $null = Run-Client @('task','stop',$task.task_id,'--json') -json }
            close { [void][Auth16Dialog]::SendMessageW($dialog.Current.NativeWindowHandle, 0x10, 0, 0) }
            expire {}
            default { throw 'Unexpected decision' }
        }
    }
    $end = Await {
        $row = Run-Client @('task','status',$task.task_id,'--json') -json
        if ($row.status -notin 'queued','waiting_approval','running','cancelling') { $row }
    } "$mode $method $action" 32
    $null = Await { !(Window $daemon.Id $title) } 'review window dismissal'
    $end = Api "tasks/$($task.task_id)/result"
    Check ($end.request_id -eq $request) 'Mismatched final receipt'
    Write-Host "$mode $method $action MCP=$mcp $($end.status) $($end.error.code) started=$($end.command_started)"
    if ($action -eq 'approve') {
        Check ($end.status -eq 'succeeded' -and $end.command_started -eq 'yes') 'Expected dispatch'
        $result = Run-Client @('task','result',$task.task_id,'--json') -json
        Check ($result.result.exit_code -eq 0 -and $result.result.stdout.Trim() -ceq '0') 'Expected UID 0'
        $expected = if ($mode -eq 'full') { 'mode_skipped' } else { 'user_approved' }
        Check ($end.approval -eq $expected) 'Wrong approval basis'
    } elseif ($action -in 'missing','denied') {
        Check ($end.dispatched -and $end.error.code -eq 'authentication_failed' -and $end.command_started -eq 'no') "Expected $method authentication refusal"
    } else {
        $code = @{reject='approval_rejected';close='approval_rejected';expire='approval_expired';cancel='operation_cancelled'}[$action]
        Check ($end.command_started -eq 'no' -and !$end.dispatched -and $end.error.code -eq $code) "Expected $code without SSH"
    }
}
try {
    $server = (Engine run --rm -d -p 127.0.0.1::22 agent2ssh-auth16:local).Trim()
    Check ($server -match '^[a-f0-9]{64}$') 'Missing disposable container'
    $port = (Engine port $server 22/tcp) -replace '^127.0.0.1:',''
    Check ($port -match '^\d+$') 'Expected loopback SSH'
    $key = "$config\fixture-key"
    ssh-keygen.exe -q -t ed25519 -N '' -f $key
    Check ($LASTEXITCODE -eq 0) 'Could not generate a disposable key'
    Get-Content "$key.pub" | Engine exec -i $server sh -c 'mkdir -p /home/fixture/.ssh && tr -d "\r" > /home/fixture/.ssh/authorized_keys && chown -R fixture:fixture /home/fixture/.ssh'
    "fixture:$login"+"`n"+"root:$rootPassword" | Engine exec -i $server sh -c 'tr -d "\r" | chpasswd'
    $master = [guid]::NewGuid().ToString('N')
    $binding = [guid]::NewGuid().ToString('N')
    @{keys=@{auth16=$binding}} | ConvertTo-Json | Set-Content "$config/mcp_bindings.json" -Encoding utf8NoBOM
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
    $listener.Start()
    $address = $listener.LocalEndpoint.ToString()
    $listener.Stop()
    @'
mode = "ask"
[[policies]]
name = "auth16"
requires_approval = true
ttl_secs = 8
'@ | Set-Content "$config/approval_policies.toml" -Encoding utf8NoBOM
    Start-FixtureDaemon initialize
    $app = Launch "$packageRoot/Agent2SSHNative.exe" @() -gui
    $main = Await {
        $app.Refresh()
        if ($app.MainWindowHandle -ne [IntPtr]::Zero) { [Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle) }
    } 'main window'
    $add = Await { $b = Find-Control $main WorkspaceAddHost; if ($b -and $b.Current.IsEnabled) { $b } } 'empty workspace'
    Press $add
    Fill HostAliasInput $alias
    Fill HostAddressInput '127.0.0.1'
    Fill HostUserInput 'fixture'
    Fill HostPortInput $port
    Fill HostKeyPathInput $key
    Check ((Control HostLoginPasswordHint).Current.Name -like '*托管 sudo*') 'Missing sudo hint'
    Check ((Control HostSuPasswordHint).Current.Name -like '*托管 su*root*') 'Missing su hint'
    Fill HostPassword $login
    Fill HostSuPassword $rootPassword
    Press (Control PrimaryButton)
    $null = Await {
        $msg = (Find-Control $main ManagementDialogMessage).Current.Name
        if ($msg -and $msg -notlike '正在*') { throw "Save failed $msg" }
        (Find-Control $main WorkspaceHostAlias).Current.Name -eq $alias
    } 'save and select host'
    Press (Control WorkspaceEditHost)
    Check ((Control HostSuPasswordState).Current.Name -eq 'su 密码已配置') 'Saved su state'
    Fill HostAliasInput "$alias-edited"
    Press (Control PrimaryButton)
    $alias += '-edited'
    $null = Await { (Find-Control $main WorkspaceHostAlias).Current.Name -eq $alias } 'host rename'
    Write-Host 'PASS WinUI masked login and su fields, managed hints, save, reopen and rename'
    foreach ($method in 'sudo','su') {
        Test-Task full $method approve
        foreach ($mode in 'ask','auto') {
            Test-Task $mode $method approve -mcp:($mode -eq 'auto')
            Test-Task $mode $method reject
        }
        Test-Task ask $method cancel
        Test-Task ask $method close
        Test-Task auto $method expire
    }
    $accepted = @(Engine logs $server 2>&1 | Select-String 'Accepted publickey for fixture')
    Check ($accepted.Count -eq 6) "Expected six key logins, got $($accepted.Count)"
    Edit-SuPassword 清除 'su 密码已配置'
    Test-Task full su missing
    Edit-SuPassword 替换 'su 密码未配置'
    Stop-Fixture
    # The same profile now has to use its saved login password.
    Engine exec $server sh -c 'mv /home/fixture/.ssh/authorized_keys /home/fixture/.ssh/disabled'
    Start-FixtureDaemon unlock
    $null = Api approval/mode full
    foreach ($method in 'sudo','su') {
        $result = Run-Client @('exec',$alias,'id -u','--privileged','--method',$method,'--request-id',[guid]::NewGuid().ToString('N'),'--json') -json
        Check ($result.result.exit_code -eq 0 -and $result.result.stdout.Trim() -eq '0') "Restart $method"
    }
    $fallback = @(Engine logs $server 2>&1 | Select-String 'Accepted password for fixture')
    Check ($fallback.Count -eq 2) "Expected two password logins, got $($fallback.Count)"
    Write-Host 'PASS six approved key logins, restart, two synchronous password logins'
    # Only this throwaway container loses sudo access. A saved su credential
    # must not make a sudo request succeed without an explicit change of method.
    Engine exec $server mv /etc/sudoers.d/fixture /tmp/disabled-fixture-policy
    Test-Task full sudo denied
    Test-Task full su approve
    Stop-Fixture
    foreach ($file in Get-ChildItem -LiteralPath $config -File) {
        $raw = [IO.File]::ReadAllText($file.FullName)
        Check (!$raw.Contains($login) -and !$raw.Contains($rootPassword) -and !$raw.Contains($master)) 'Plaintext fixture value'
    }
    Write-Host 'PASS isolated managed SSH and Windows approval lifecycle'
} finally {
    try { Stop-Fixture } catch { Write-Warning 'Check isolated daemon shutdown' }
    if ($server -match '^[a-f0-9]{64}$') { $null = Engine rm -f $server }
    $expected = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ((Split-Path $config -Parent) -eq $expected.TrimEnd('\') -and (Split-Path $config -Leaf) -like 'a2s-auth16-*' -and (!$daemon -or $daemon.HasExited)) {
        Remove-Item -LiteralPath $config -Recurse -Force
    }
}
