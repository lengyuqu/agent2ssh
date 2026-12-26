#requires -Version 7.3
<#
Run with pwsh -STA -File review-b3-palette.ps1 -Package <path>. Uses an
isolated config, daemon, HTTP relay and Docker OpenSSH. Idle reaping takes two minutes.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PaletteReviewWindow {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr window, uint message, IntPtr wp, IntPtr lp);
}
'@

$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $packageRoot 'tools/agent2ssh.exe'
$mcp = Join-Path $packageRoot 'tools/agent2ssh-mcp.exe'
$exe = Join-Path $packageRoot 'Agent2SSHNative.exe'
$versions = Get-Content -Raw -LiteralPath (Join-Path $packageRoot 'versions.json') | ConvertFrom-Json
foreach ($item in $cli, $mcp, $exe) {
    if (!(Test-Path -LiteralPath $item -PathType Leaf)) { throw "Missing package file $item" }
}
$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '../../..')).Path
$python = (Get-Command python.exe -CommandType Application | Select-Object -First 1).Source
$docker = (Get-Command docker.exe -CommandType Application | Select-Object -First 1).Source
$runId = [Guid]::NewGuid().ToString('N').Substring(0, 10)
if (!$OutputDirectory) { $OutputDirectory = Join-Path (Split-Path -Parent $packageRoot) "palette-review-$runId" }
$output = [IO.Path]::GetFullPath($OutputDirectory)
[void][IO.Directory]::CreateDirectory($output)
$temp = [IO.Directory]::CreateTempSubdirectory('a2s-palette-review-').FullName
$config = [IO.Directory]::CreateDirectory((Join-Path $temp 'config')).FullName
$layout = [IO.Directory]::CreateDirectory((Join-Path $temp 'layout')).FullName
$container = "a2s-palette-$runId"
$image = 'agent2ssh-windows-sshd:local'
$app = $relay = $sshd = $daemon = $http = $window = $null
$failure = $null
$checks = [Collections.Generic.List[string]]::new()
$transport = [Collections.Generic.List[object]]::new()

function Assert-Review($condition, [string]$message) {
    if (!$condition) { throw $message }
}
function Pass([string]$message) {
    $checks.Add($message)
    Write-Host "PASS $message"
}
function Wait-Until([scriptblock]$condition, [string]$message, [int]$seconds = 20) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            if (& $condition) { return }
        } catch [System.Windows.Automation.ElementNotAvailableException], [System.Net.Http.HttpRequestException], [System.Net.WebException] {}
        Start-Sleep -Milliseconds 120
    } while ($watch.Elapsed.TotalSeconds -lt $seconds)
    throw $message
}
function Start-Isolated([string]$file, [string[]]$arguments, [hashtable]$environment,
    [string]$directory = $temp, [switch]$redirect, [switch]$inheritProfile) {
    $start = [Diagnostics.ProcessStartInfo]::new($file)
    $start.UseShellExecute = $false
    $start.WorkingDirectory = $directory
    $start.CreateNoWindow = $file -ne $exe
    $start.RedirectStandardInput = $redirect.IsPresent
    $start.RedirectStandardOutput = $redirect.IsPresent
    $start.RedirectStandardError = $redirect.IsPresent
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $start.Environment['AGENT2SSH_CONFIG_DIR'] = $config
    $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout
    if (!$inheritProfile) {
        $start.Environment['HOME'] = $temp
        $start.Environment['USERPROFILE'] = $temp
    }
    foreach ($key in $environment.Keys) { $start.Environment[$key] = $environment[$key] }
    [Diagnostics.Process]::Start($start)
}
function Get-Port {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
function Write-Json([string]$name, $value) {
    ConvertTo-Json -InputObject $value -Depth 20 |
        Set-Content -LiteralPath (Join-Path $output $name) -Encoding utf8
}
function Api([string]$route) {
    Invoke-RestMethod "$daemonUrl$route" -Headers @{ Authorization = "Bearer $token" } -NoProxy -TimeoutSec 10
}
function Relay([string]$op, [hashtable]$extra = @{}) {
    $payload = @{ op = $op } + $extra
    $request = @{ Uri = "$relayControl/$op"; NoProxy = $true; TimeoutSec = 6; Method = 'POST'
        ContentType = 'application/json'; Body = (ConvertTo-Json -InputObject $payload -Depth 10 -Compress) }
    Invoke-RestMethod @request
}
function Is-ReadOnly($request) {
    if ($request.semantic -eq 'websocket') { return $false }
    if ($request.method -in 'GET', 'HEAD') { return $true }
    if ($request.method -ne 'POST') { return $false }
    $path = ($request.path -split '\?', 2)[0]
    if ($path -in '/exec/preview', '/risk/check', '/approvals/check') { return $true }
    if ($path -match '^/tasks/[^/]+/output$') { return $true }
    return $path -match '^/sftp/terminal/[^/]+$' -and $request.semantic -in 'list', 'read'
}
function Get-LoginCount {
    $count = (& $docker exec $container bash /tmp/a2s-sftp-login-count | Out-String).Trim()
    if ($LASTEXITCODE -ne 0 -or $count -notmatch '^\d+$') { throw "Could not read SSH authentication count [$count]" }
    return [int]$count
}
function Get-NavigationFixtureState([switch]$allowFileReadAudit) {
    $usage = Api '/sessions/usage'
    $journal = Join-Path $config 'approvals.jsonl'
    $approvalHash = if (Test-Path -LiteralPath $journal) { (Get-FileHash -LiteralPath $journal).Hash } else { '' }
    $audit = @(Api '/audit?limit=100' | ForEach-Object { $_ } | Where-Object {
        !$allowFileReadAudit -or $_.command -notmatch '^sftp (ls|read) '
    })
    ConvertTo-Json -InputObject @{ approvals = @(Api '/approvals'); journal = $approvalHash; audit = $audit
        sessions = @($usage.sessions | ForEach-Object { $_.id } | Sort-Object); logins = Get-LoginCount } -Depth 15 -Compress
}
function Verify-QuietNavigation([string]$label, [string]$before, [switch]$allowFileReadAudit) {
    $trace = @((Relay stats).requests)
    Write-Json "$label-requests.json" $trace
    $unexpected = @($trace | Where-Object { !(Is-ReadOnly $_) })
    Assert-Review ($unexpected.Count -eq 0) "Navigation issued writes: $($unexpected | ConvertTo-Json -Compress)"
    Assert-Review ((Get-NavigationFixtureState -allowFileReadAudit:$allowFileReadAudit) -ceq $before) 'Navigation changed SSH logins, session IDs, approvals or unexpected audit records'
    Pass "$label allowed $(@($trace | Where-Object method -eq POST).Count) read-only POSTs, zero writes, zero new SSH logins"
}
function Find-Ui([string]$id, $scope = $window) {
    if (!$scope) { return $null }
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    $scope.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}
function Visible-Ui([string]$id, $scope = $window) {
    $node = Find-Ui $id $scope
    return $node -and !$node.Current.IsOffscreen
}
function Ui-Text([string]$id, $scope = $window) {
    $node = Find-Ui $id $scope
    if (!$node) { return '' }
    $pattern = $null
    if ($node.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$pattern)) {
        return [string]$pattern.Current.Value
    }
    return "$($node.Current.Name) $($node.Current.HelpText)"
}
function Invoke-Ui([string]$id, $scope = $window) {
    Wait-Until { ($node = Find-Ui $id $scope) -and $node.Current.IsEnabled -and !$node.Current.IsOffscreen } "Unavailable UI control $id"
    (Find-Ui $id $scope).GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
}
function Send-Keys([string]$keys) {
    [System.Windows.Forms.SendKeys]::SendWait($keys)
}
function Open-Palette {
    $handle = [IntPtr]$window.Current.NativeWindowHandle
    [void][PaletteReviewWindow]::SetForegroundWindow($handle)
    Wait-Until { [PaletteReviewWindow]::GetForegroundWindow() -eq $handle } 'Could not focus the candidate WinUI window' 5
    if (!(Visible-Ui PaletteInput)) { Send-Keys '^+p' }
    Wait-Until { Visible-Ui PaletteInput } 'Ctrl+Shift+P did not open the palette'
    (Find-Ui PaletteInput).SetFocus()
}
function Search-Palette([string]$query, [string]$entry) {
    Open-Palette
    (Find-Ui PaletteInput).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($query)
    Wait-Until {
        $list = Find-Ui PaletteResults
        $selected = $list.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
        $selected.Count -eq 1 -and $selected[0].Current.AutomationId -ceq "PaletteEntry-$entry"
    } "Palette query [$query] did not select [$entry] first"
}
function Choose-Palette([string]$query, [string]$entry, [switch]$stayOpen) {
    Search-Palette $query $entry
    Send-Keys '{ENTER}'
    if (!$stayOpen) { Wait-Until { !(Visible-Ui PaletteInput) } "Palette stayed open while opening $entry" }
}
function Tool([string]$name, [switch]$stayOpen) {
    if (!$script:clipboardTouched) {
        $script:previousClipboard = [System.Windows.Forms.Clipboard]::GetDataObject()
        $script:clipboardTouched = $true
    }
    Choose-Palette "> $name" "tool-$name" -stayOpen:$stayOpen
    # Let the WinRT delayed data provider finish before opening the clipboard.
    Start-Sleep -Milliseconds 350
    try {
        Wait-Until { [System.Windows.Forms.Clipboard]::GetText() -ceq $name } "Clipboard did not contain the exact MCP name [$name]" 6
    } catch {
        Write-Host "Tool $name appExited=$($app.HasExited) palette=$(Ui-Text PaletteStatus) status=$(Ui-Text Status)"
        throw
    }
    Write-Host "Verified clipboard tool $name"
}
function Find-WindowWith([string]$id) {
    $root = [System.Windows.Automation.AutomationElement]::RootElement
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)
    $root.FindAll([System.Windows.Automation.TreeScope]::Children, $condition) |
        Where-Object { Visible-Ui $id $_ } | Select-Object -First 1
}
function Close-ToolWindow([string]$id) {
    $toolWindow = Find-WindowWith $id
    Assert-Review ($null -ne $toolWindow) "Tool window with $id was not open"
    [void][PaletteReviewWindow]::PostMessage([IntPtr]$toolWindow.Current.NativeWindowHandle, 0x10, 0, 0)
    Wait-Until { !(Find-WindowWith $id) } "Tool window containing $id did not close"
}
function Select-Row([string]$list, [string]$name) {
    $scope = Find-Ui $list
    if (!$scope) { return $false }
    $items = $scope.FindAll([System.Windows.Automation.TreeScope]::Descendants,
        [System.Windows.Automation.Condition]::TrueCondition)
    foreach ($item in $items) {
        if ($item.Current.Name -notlike "$name*") { continue }
        $row = $item
        for ($depth = 0; $row -and $depth -lt 4; $depth++) {
            $pattern = $null
            if ($row.TryGetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern, [ref]$pattern)) {
                if (!$pattern.Current.IsSelected) { $pattern.Select() }
                return $true
            }
            $row = [System.Windows.Automation.TreeWalker]::ControlViewWalker.GetParent($row)
        }
    }
    return $false
}
function Get-McpTools([string]$profile) {
    $process = Start-Isolated $mcp @() @{ AGENT2SSH_MCP_TOOLS = $profile; AGENT2SSH_DAEMON_ADDR = $daemonAddr } -redirect
    try {
        $process.StandardInput.WriteLine('{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"palette-review","version":"1"}}}')
        $init = $process.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(15)).GetAwaiter().GetResult() | ConvertFrom-Json
        Assert-Review ($init.id -eq 1 -and $init.result) "Packaged MCP initialization failed in profile [$profile]"
        $process.StandardInput.WriteLine('{"jsonrpc":"2.0","method":"notifications/initialized"}')
        $process.StandardInput.WriteLine('{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}')
        $listed = $process.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(15)).GetAwaiter().GetResult() | ConvertFrom-Json
        Assert-Review ($listed.id -eq 2 -and $listed.result.tools) "Packaged MCP tools/list failed in profile [$profile]"
        $listed.result.tools.name
    }
    finally {
        $process.StandardInput.Close()
        if (!$process.WaitForExit(3000)) { $process.Kill() }
        $process.Dispose()
    }
}
function Assert-Catalog([string]$name, [string[]]$expected, [string[]]$actual) {
    $delta = @(Compare-Object -ReferenceObject $expected -DifferenceObject $actual -CaseSensitive)
    Assert-Review ($expected.Count -eq $actual.Count -and $delta.Count -eq 0) "$name mismatch: $($delta | ConvertTo-Json -Compress)"
}
function Get-Connection {
    Api '/connections' | ForEach-Object { $_ } | Where-Object host -eq 'reuse-a' | Select-Object -First 1
}
function Wait-ConnectionUi([string]$title, [string]$counts = '', [int]$seconds = 15) {
    Wait-Until { Select-Row ConnectionList reuse-a } 'Connection list did not show fixture host'
    Wait-Until {
        $detail = Ui-Text ConnectionDetail
        $detail.Contains($title) -and (!$counts -or $detail.Contains($counts))
    } "Connection detail missing [$title] [$counts]; initially [$(Ui-Text ConnectionDetail)]" $seconds
}
function Record-Connection([string]$stage, $row) {
    $transport.Add([ordered]@{ stage = $stage; daemon = $row; ui = Ui-Text ConnectionDetail; logins = Get-LoginCount })
}
function Begin-Exec([string]$command) {
    $body = @{ host = 'reuse-a'; command = $command; timeout_secs = 25; source = 'native' } | ConvertTo-Json -Compress
    $http.PostAsync('/exec', [Net.Http.StringContent]::new($body, [Text.Encoding]::UTF8, 'application/json'))
}
function Complete-Exec($pending) {
    $response = $pending.WaitAsync([TimeSpan]::FromSeconds(30)).GetAwaiter().GetResult()
    try {
        $json = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        Assert-Review ($response.IsSuccessStatusCode) "Fixture exec failed with $($response.StatusCode) [$json]"
        $result = $json | ConvertFrom-Json
        Assert-Review ($result.exit_code -eq 0) "Fixture remote exit was $($result.exit_code) [$json]"
        return $result
    }
    finally { $response.Dispose() }
}

function Stop-FixtureDaemon {
    $termination = Start-Isolated $cli @('daemon', 'stop') @{ AGENT2SSH_DAEMON_ADDR = $daemonAddr } (Split-Path $cli) -redirect
    if (!$termination.WaitForExit(10000)) {
        $termination.Kill()
        throw 'Isolated daemon stop timed out'
    }
    if ($termination.ExitCode -ne 0) { throw "Could not stop isolated daemon: $($termination.StandardError.ReadToEnd())" }
}

$sshPort = Get-Port
$daemonPort = Get-Port
$listenPort = Get-Port
$controlPort = Get-Port
$daemonAddr = "127.0.0.1:$daemonPort"
$daemonUrl = "http://$daemonAddr"
$relayAddr = "127.0.0.1:$listenPort"
$relayControl = "http://127.0.0.1:$controlPort"

try {
    $rust = Get-Content -Raw -LiteralPath (Join-Path $repo 'src-tauri/src/bin/agent2ssh_mcp/catalog.rs')
    $rustRows = [Regex]::Matches($rust, '(?m)^\s*\("([a-z0-9_]+)", (Core|Ops|Admin|Rules|Diagnostics),')
    $expected = @($rustRows | ForEach-Object { $_.Groups[1].Value })
    $core = @($rustRows | Where-Object { $_.Groups[2].Value -eq 'Core' } | ForEach-Object { $_.Groups[1].Value })
    $mac = Get-Content -Raw -LiteralPath (Join-Path $repo 'apps/macos/Sources/Agent2SSHNative/PaletteModel.swift')
    $macNames = @([Regex]::Matches($mac, '\bhost\("([a-z0-9_]+)",') | ForEach-Object { $_.Groups[1].Value })
    Assert-Review ($expected.Count -eq 95 -and @($expected | Sort-Object -Unique).Count -eq 95 -and $core.Count -eq 35) 'Unexpected Rust catalog size'
    Assert-Catalog Mac $expected $macNames
    Assert-Catalog 'Packaged MCP all' $expected @(Get-McpTools all)
    Assert-Catalog 'Packaged MCP default' $core @(Get-McpTools '')
    Write-Json 'catalog.json' @{ full = $expected; core = $core }
    Pass 'Rust, macOS and packaged MCP have the same 95 names; MCP default exposes the same 35 core tools'

    & $docker image inspect $image *> $null
    if ($LASTEXITCODE -ne 0) {
        & $docker build -f (Join-Path $PSScriptRoot 'fixture-sshd.Dockerfile') -t $image $PSScriptRoot
        Assert-Review ($LASTEXITCODE -eq 0) 'Could not build the OpenSSH fixture image'
    }
    $sshd = Start-Isolated $docker @('run', '--rm', '-i', '--name', $container,
        '--publish', "127.0.0.1:$($sshPort):$sshPort", '-e', 'A2S_FIXTURE_LISTEN=0.0.0.0',
        $image, "$sshPort", '/tmp/fixture-client', 'sftp', 'a') @{} -redirect -inheritProfile
    $ready = $sshd.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(35)).GetAwaiter().GetResult()
    if ($ready -notmatch '^READY (.+)$') { throw "OpenSSH fixture failed to start [$ready]" }
    $sshUser = $Matches[1]
    $key = Join-Path $config 'client'
    & $docker cp "$($container):/tmp/fixture-client" $key
    Assert-Review ($LASTEXITCODE -eq 0) 'Could not read the isolated SSH key'
    $hosts = @('reuse-a', 'locate-b' | ForEach-Object {
        @{ name = $_; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = $key; group = 'default'; tags = @('fixture') }
    })
    @{ schema_version = 1; hosts = $hosts } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
    @'
enabled = true
window_secs = 60
default_source_per_minute = 1000
default_host_per_minute = 1000
default_tag_per_minute = 1000
default_source_max_sessions = 16
default_host_max_sessions = 16
default_tag_max_sessions = 16
'@ | Set-Content -LiteralPath (Join-Path $config 'execution_limits.toml') -Encoding utf8
    $daemon = Start-Isolated $cli @('daemon', 'start') @{ AGENT2SSH_DAEMON_ADDR = $daemonAddr } (Split-Path $cli) -redirect
    Assert-Review ($daemon.WaitForExit(25000)) 'Daemon launcher timed out'
    if ($daemon.ExitCode -ne 0) { throw "Daemon launcher failed: $($daemon.StandardError.ReadToEnd())" }
    Wait-Until { (Invoke-RestMethod "$daemonUrl/health" -NoProxy -TimeoutSec 2).ok } 'Isolated daemon did not become healthy'
    $token = (Get-Content -Raw -LiteralPath (Join-Path $config 'daemon.token')).Trim()
    $relay = Start-Isolated $python @('-u', (Join-Path $PSScriptRoot 'fixture-proxy.py'), '--listen', "$listenPort",
        '--upstream', $daemonAddr, '--control', "$controlPort", '--semantic-trace') @{} -redirect
    Wait-Until { (Invoke-RestMethod "http://$relayAddr/health" -NoProxy -TimeoutSec 2).ok } 'HTTP relay did not become ready'
    $app = Start-Isolated $exe @() @{ AGENT2SSH_DAEMON_ADDR = $relayAddr } $packageRoot
    Wait-Until {
        $app.Refresh()
        if ($app.HasExited) { throw "WinUI exited with $($app.ExitCode)" }
        $app.MainWindowHandle -ne [IntPtr]::Zero
    } 'Candidate WinUI window did not open'
    $window = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle)
    Wait-Until { (Ui-Text PreviewStatus) -like '*回读成功*' } 'Candidate WinUI did not initialize'
    Open-Palette
    $initialPid = (Invoke-RestMethod "$daemonUrl/health" -NoProxy -TimeoutSec 3).pid
    Wait-Until { (Ui-Text Service) -match "\b$initialPid\b" } 'Candidate WinUI did not discover the fixture daemon' 30

    # Fixture probes use the direct daemon URL so the relay evidences only candidate requests.
    $before = Get-NavigationFixtureState
    $null = Relay reset
    Open-Palette
    (Find-Ui PaletteInput).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue('>')
    Wait-Until { (Ui-Text PaletteStatus) -match '95 项' } '> did not enumerate 95 MCP tools'
    foreach ($name in $expected) { Search-Palette "> $name" "tool-$name" }
    Search-Palette '> TASK 批量' 'tool-ssh_task_start_multi'
    Search-Palette '> ssh_task_start' 'tool-ssh_task_start'
    Send-Keys '{DOWN}'
    Wait-Until { (Find-Ui PaletteResults).Current.HelpText -like 'ssh_task_start_multi ·*' } 'Down did not select the next row'
    Send-Keys '{UP}'
    Wait-Until { (Find-Ui PaletteResults).Current.HelpText -like 'ssh_task_start ·*' } 'Up did not restore the preceding row'
    Send-Keys '{ESC}'
    Pass 'WinUI matches all 95 names individually, including 19 additions; mixed Chinese and English and keyboard selection work'

    Choose-Palette 'locate 主机 reuse-a' 'host:reuse-a'
    $selected = (Find-Ui HostList).GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    Assert-Review ($selected.Count -eq 1 -and $selected[0].Current.Name -like 'reuse-a*') 'Host sidebar did not select reuse-a'
    $focused = [System.Windows.Automation.AutomationElement]::FocusedElement
    Open-Palette
    Send-Keys '{ESC}'
    Wait-Until {
        $restored = [System.Windows.Automation.AutomationElement]::FocusedElement
        $restored -and (($restored.GetRuntimeId() -join ',') -eq ($focused.GetRuntimeId() -join ','))
    } 'Esc did not restore host-sidebar focus'

    foreach ($name in 'ssh_task_poll','ssh_task_status','ssh_task_stop','ssh_task_list','ssh_task_result') {
        Tool $name
        Wait-Until { Visible-Ui SharedTaskList } "$name did not open background tasks"
    }
    Tool ssh_transfer
    Wait-Until { Visible-Ui TransferTaskList } 'Transfer tool did not open the transfer list'
    Tool ssh_playbook_status
    Wait-Until { Visible-Ui PlaybookRunsList } 'Playbook status did not open the run history'
    Tool ssh_session_usage
    Wait-Until { Visible-Ui SessionOccupancyList } 'Session usage did not open occupancy'
    foreach ($name in 'ssh_connect','ssh_disconnect','ssh_connection_status') {
        Tool $name
        Wait-Until { Visible-Ui ConnectionList } "$name did not open connection diagnostics"
    }
    Tool ssh_forward_control
    Wait-Until { Visible-Ui TunnelCreate } 'Forward control did not open tunnels'
    Tool ssh_snippet_run
    Wait-Until { Visible-Ui SnippetRunSelected } 'Snippet run did not open snippet management'
    Tool ssh_load_tools
    Wait-Until { Visible-Ui AgentMcpList } 'Dynamic load did not open Agent integration'
    foreach ($name in 'ssh_playbook_save','ssh_playbook_delete') {
        Tool $name
        Wait-Until { Find-WindowWith PlaybookSearch } "$name did not open Playbooks"
        Close-ToolWindow PlaybookSearch
    }
    Tool ssh_task_start
    Wait-Until { Find-WindowWith BackgroundSingle } 'Single background task did not open single-host execution'
    $single = Find-Ui SingleTarget (Find-WindowWith BackgroundSingle)
    Assert-Review ($null -ne $single) 'Single workbench target control was not exposed'
    $target = $single.GetCurrentPattern([System.Windows.Automation.SelectionPattern]::Pattern).Current.GetSelection()
    Assert-Review ($target.Count -eq 1 -and $target[0].Current.Name -ceq 'reuse-a') 'Single workbench target was not prefilled'
    Close-ToolWindow BackgroundSingle
    Tool ssh_task_start_multi
    Wait-Until { Find-WindowWith BackgroundBatch } 'Multi-task did not open the batch workbench'
    Close-ToolWindow BackgroundBatch
    Tool ssh_sftp_write -stayOpen
    Wait-Until { (Ui-Text PaletteStatus) -like '*直接写入内容请使用 CLI 或 MCP*' } 'SFTP write did not explain its copy-only destination'
    Send-Keys '{ESC}'
    Tool ssh_sftp_batch -stayOpen
    Wait-Until { (Ui-Text PaletteStatus) -like '*已连接的 SSH 文件窗格*' } 'SFTP batch did not explain the missing file attachment'
    Send-Keys '{ESC}'
    Verify-QuietNavigation 'palette' $before

    Choose-Palette '打开 SSH 终端 locate-b' 'connect:locate-b'
    Wait-Until { (Ui-Text Bytes) -like '*已收到远端输出*' } 'Explicit connection did not open a live terminal'
    Assert-Review ((Get-LoginCount) -eq 1) 'Explicit connect did not create exactly one SSH authentication'
    $beforeFiles = Get-NavigationFixtureState -allowFileReadAudit
    $null = Relay reset
    foreach ($name in 'ssh_sftp_read','ssh_sftp_file','ssh_sftp_batch') {
        Tool $name
        Wait-Until { Visible-Ui FileRemotePath } "$name did not open the active file workspace"
    }
    Wait-Until {
        @((Relay stats).requests | Where-Object { $_.method -eq 'POST' -and $_.semantic -eq 'list' }).Count -gt 0
    } 'Opening the file workspace did not produce a classified read-only list POST'
    Verify-QuietNavigation 'files' $beforeFiles -allowFileReadAudit

    Tool ssh_connection_status
    Wait-ConnectionUi '未连接'
    $handler = [Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $http = [Net.Http.HttpClient]::new($handler)
    $http.BaseAddress = [Uri]$daemonUrl
    $http.DefaultRequestHeaders.Authorization = [Net.Http.Headers.AuthenticationHeaderValue]::new('Bearer', $token)
    $beforeAuto = Get-LoginCount
    $first = Complete-Exec (Begin-Exec 'printf first-reuse')
    $second = Complete-Exec (Begin-Exec 'printf second-reuse')
    $idle = Get-Connection
    Assert-Review ($first.stdout -ceq 'first-reuse' -and $second.stdout -ceq 'second-reuse' -and
        !$idle.connected -and $idle.auto_reuse.state -eq 'idle' -and $idle.auto_reuse.reused_channels -ge 1 -and
        (Get-LoginCount) -eq ($beforeAuto + 1)) 'Sequential exec did not reuse exactly one authenticated transport'
    Wait-ConnectionUi '自动复用 · 空闲' "活动通道 0 · 已复用通道 $($idle.auto_reuse.reused_channels)"
    Record-Connection sequential $idle
    Pass 'Sequential daemon exec reused one OpenSSH login and WinUI showed its idle transport'

    $parallelA = Begin-Exec 'sleep 12'
    $parallelB = Begin-Exec 'sleep 12'
    Wait-Until { (Get-Connection).auto_reuse.active_channels -ge 2 } 'Daemon did not report two overlapping SSH channels' 9
    $active = Get-Connection
    Wait-ConnectionUi '自动复用 · 使用中' "活动通道 $($active.auto_reuse.active_channels) · 已复用通道 $($active.auto_reuse.reused_channels)" 7
    Assert-Review (!$active.connected -and (Get-LoginCount) -eq ($beforeAuto + 1)) 'Parallel exec used additional transports'
    Record-Connection parallel $active
    $null = Complete-Exec $parallelA
    $null = Complete-Exec $parallelB
    $idle = Get-Connection
    Wait-ConnectionUi '自动复用 · 空闲' "活动通道 0 · 已复用通道 $($idle.auto_reuse.reused_channels)"
    $detail = Ui-Text ConnectionDetail
    Assert-Review ($detail -match '约 (\d+) 秒后回收' -and
        [Math]::Abs([int]$Matches[1] - [int]$idle.auto_reuse.idle_remaining_secs) -le 5) "WinUI idle countdown disagreed with daemon [$detail]"
    Record-Connection idle $idle
    Pass 'Concurrent exec showed two active channels, no additional SSH login and an idle countdown on completion'

    Write-Host "Waiting for the real idle reaper ($($idle.auto_reuse.idle_remaining_secs) seconds remaining)"
    Wait-Until { $row = Get-Connection; $row -and !$row.connected -and !$row.auto_reuse } 'Automatic transport did not reap' 150
    Wait-ConnectionUi '未连接'
    Record-Connection reaped (Get-Connection)
    Assert-Review ((Get-LoginCount) -eq ($beforeAuto + 1)) 'Reaper opened a new SSH login unexpectedly'
    Pass 'Real daemon idle reaping removed the automatic transport from WinUI'

    $null = Complete-Exec (Begin-Exec 'printf promotion')
    $promotable = Get-Connection
    Wait-ConnectionUi '自动复用 · 空闲'
    $logins = Get-LoginCount
    $null = Relay reset
    Invoke-Ui ConnectionReconnect
    Wait-Until { $row = Get-Connection; $row.connected -and $row.healthy -and !$row.auto_reuse } 'Explicit hold did not promote connection'
    Wait-ConnectionUi '显式保持 · 已连接'
    Record-Connection retained (Get-Connection)
    Assert-Review ($promotable.auto_reuse -and (Get-LoginCount) -eq $logins) 'Explicit hold did not promote the live transport in place'
    Invoke-Ui ConnectionDisconnect
    Wait-Until { $row = Get-Connection; $row -and !$row.connected -and !$row.auto_reuse } 'Explicit disconnect left a transport behind'
    Wait-ConnectionUi '未连接'
    Record-Connection disconnected (Get-Connection)
    $actions = @((Relay stats).requests | Where-Object { !(Is-ReadOnly $_) })
    Write-Json 'retention-requests.json' $actions
    Assert-Review ($actions.Count -eq 2 -and $actions[0].method -eq 'POST' -and
        $actions[0].path -eq '/connections/reuse-a/connect' -and $actions[1].method -eq 'POST' -and
        $actions[1].path -eq '/connections/reuse-a/disconnect') 'Hold and disconnect did not each send one explicit request'
    Pass 'Explicit keep promoted the transport, and explicit disconnect cleared it'

    $legacyRows = @(Api '/connections' | ForEach-Object { $_ } | ForEach-Object {
        $_.PSObject.Properties.Remove('auto_reuse')
        $_
    })
    $null = Relay set @{ rules = @{ '/connections' = @{ mode = 'respond'; method = 'GET'; exact = $true
        body = (ConvertTo-Json -InputObject $legacyRows -Depth 10 -Compress) } } }
    Wait-Until {
        @((Relay stats).requests | Where-Object { $_.path -eq '/connections' -and $_.mode -eq 'respond' }).Count -gt 0
    } 'WinUI did not read the legacy-shape connection response'
    Wait-ConnectionUi '未连接'
    Assert-Review ((Ui-Text ConnectionDetail) -notmatch '自动复用|秒后回收') 'Legacy rows acquired automatic transport state'
    $null = Relay clear
    Pass 'WinUI accepted a legacy connections payload without auto_reuse'

    Search-Palette 'connect reuse-a' 'connect:reuse-a'
    $oldPid = (Invoke-RestMethod "$daemonUrl/health" -NoProxy -TimeoutSec 3).pid
    $loginsBeforeRestart = Get-LoginCount
    Stop-FixtureDaemon
    $hosts[0].port = Get-Port
    @{ schema_version = 1; hosts = $hosts } | ConvertTo-Json -Depth 8 |
        Set-Content -LiteralPath (Join-Path $config 'hosts.json') -Encoding utf8
    $daemon = Start-Isolated $cli @('daemon', 'start') @{ AGENT2SSH_DAEMON_ADDR = $daemonAddr } (Split-Path $cli) -redirect
    Assert-Review ($daemon.WaitForExit(25000) -and $daemon.ExitCode -eq 0) 'Replacement daemon did not start'
    $newPid = (Invoke-RestMethod "$daemonUrl/health" -NoProxy -TimeoutSec 3).pid
    Assert-Review ($oldPid -and $newPid -and $oldPid -ne $newPid) 'Fixture did not change daemon instance'
    Wait-Until {
        (Ui-Text Service) -match "\b$newPid\b" -and
        (Visible-Ui 'PaletteEntry-connect:reuse-a') -and
        (Find-Ui 'PaletteEntry-connect:reuse-a').Current.Name -like "*:$($hosts[0].port)*"
    } 'Palette did not show the refreshed same-name host on the new daemon' 45
    $null = Relay reset
    Send-Keys '{ENTER}'
    Start-Sleep -Milliseconds 500
    Assert-Review (Visible-Ui PaletteInput) 'Enter dispatched the stale row after daemon replacement'
    Assert-Review ((Get-LoginCount) -eq $loginsBeforeRestart) 'Stale row initiated an SSH connection'
    Assert-Review (@((Relay stats).requests | Where-Object { !(Is-ReadOnly $_) }).Count -eq 0) 'Stale row issued a request'
    Send-Keys '{ESC}'
    Pass 'Daemon replacement refreshed a same-name host and disarmed the old selection'
}
catch {
    $failure = "$($_.Exception.Message) $($_.ScriptStackTrace)"
    Write-Host "FAIL $failure"
}
finally {
    if ($script:clipboardTouched) {
        try {
            if ([System.Windows.Forms.Clipboard]::GetText() -cin $expected) {
                if ($script:previousClipboard) { [System.Windows.Forms.Clipboard]::SetDataObject($script:previousClipboard, $true) }
                else { [System.Windows.Forms.Clipboard]::Clear() }
            }
        } catch { Write-Warning 'Clipboard restoration unavailable' }
    }
    Write-Json 'transport.json' $transport.ToArray()
    if ($app -and !$app.HasExited) { $app.Kill(); [void]$app.WaitForExit(5000) }
    if ($relay -and !$relay.HasExited) { $relay.Kill(); [void]$relay.WaitForExit(5000) }
    if ($http) { $http.Dispose() }
    if ($daemon) {
        if (!$daemon.HasExited) { $daemon.Kill() }
        try { Stop-FixtureDaemon } catch { Write-Host $_.Exception.Message }
    }
    if ($sshd) {
        & $docker rm -f $container *> $null
        if (!$sshd.WaitForExit(5000)) { $sshd.Kill() }
    }
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    $target = [IO.Path]::GetFullPath($temp)
    if ($target.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($target) -like 'a2s-palette-review-*') {
        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
    }
    Write-Json 'result.json' ([ordered]@{ package = $packageRoot; commit = $versions.baseCommit
        exe_sha256 = (Get-FileHash -LiteralPath $exe).Hash; checks = $checks.ToArray(); failure = $failure })
}

if ($failure) { throw $failure }
Write-Host "Palette acceptance evidence: $output"
