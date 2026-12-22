#requires -Version 7.3
<#
  P3 batch 2 real WinUI acceptance driver (PW18 snapshots/templates, PW19 WebDAV, PW21 containers,
  PW22 clipboard redaction, PW12 MCP registration, PW14 playbook preview binding) plus first-batch
  regression checks.

  Everything runs against isolated copies: a throwaway daemon config directory, a loopback WebDAV
  fixture with synthetic credentials, and one throwaway OpenSSH container. Nothing reads or writes
  the operator's real SSH config, SSH keys, MCP client configs, containers or PATH.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory, [switch]$Distractor)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$OutputEncoding = [System.Text.UTF8Encoding]::new()
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing,System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class P3BProbe {
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr x);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int mode);
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, uint data, UIntPtr extra);
    [DllImport("user32.dll")] public static extern IntPtr GetWindowThreadProcessId(IntPtr h, IntPtr pid);
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(IntPtr a, IntPtr b, bool attach);
    [DllImport("kernel32.dll")] public static extern IntPtr GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetFocus(IntPtr h);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr h, int x, int y, int w, int hgt, bool repaint);
}
'@
[void][P3BProbe]::SetProcessDpiAwarenessContext(-4)

$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
$script:lines = [System.Collections.Generic.List[string]]::new()
$script:skipped = 0
$script:passed = 0
function Log([string]$m) { $script:lines.Add($m); Write-Host $m }
function Pass([string]$m) { $script:passed++; Log "PASS $m" }
function Skip([string]$m) { $script:skipped++; Log "SKIP $m" }

$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
if (!$OutputDirectory) { $OutputDirectory = Join-Path $pkg "..\P3B shots-$ts" }
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
$shots = Join-Path $outDir 'shots'
[void](New-Item -ItemType Directory -Force -Path $shots)
$root = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-P3B-').FullName
$cfg = Join-Path $root 'cfg'; $layout = Join-Path $root 'layout'; $codebuddy = Join-Path $root 'codebuddy'
$appdata = Join-Path $root 'appdata'
New-Item -ItemType Directory -Force -Path $cfg, $layout, $codebuddy, $appdata | Out-Null

function Get-FreePort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start(); try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
$script:step = 'startup'
function Wait-Until([scriptblock]$Cond, [string]$Case, [int]$Seconds = 15) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $last = $null
    do {
        try { if (& $Cond) { return } }
        catch [System.Windows.Automation.ElementNotAvailableException] { $last = $_.Exception.Message }
        catch [System.Windows.Automation.ElementNotEnabledException] { $last = $_.Exception.Message }
        Start-Sleep -Milliseconds 80
    } while ($sw.Elapsed.TotalSeconds -lt $Seconds)
    $pidText = if ($script:app -and $script:app.Process) { "targetPid=$($script:app.Process.Id) hwnd=$($script:hw)" } else { 'targetPid=?' }
    throw "TIMEOUT [$($script:step)]: $Case ($pidText, ${Seconds}s)$(if ($last) { " lastError=$last" })"
}
function Get-Ctl($window, [string]$Id) {
    if (!$window) { return $null }
    $c = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
    $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $c)
}
function Get-WindowLabel($window) {
    if (!$window) { return '<none>' }
    try { return "$($window.Current.Name)[pid=$($window.Current.ProcessId)]" } catch { return '<stale>' }
}
function Wait-Ctl($window, [string]$Id, [int]$Seconds = 12) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $last = $null
    do {
        try {
            $e = Get-Ctl $window $Id
            if ($e) { return $e }
        } catch [System.Windows.Automation.ElementNotAvailableException] { $last = $_.Exception.Message }
        catch [System.Windows.Automation.ElementNotEnabledException] { $last = $_.Exception.Message }
        Start-Sleep -Milliseconds 80
    } while ($sw.Elapsed.TotalSeconds -lt $Seconds)
    throw "TIMEOUT [$($script:step)]: control $Id not found in '$(Get-WindowLabel $window)' after ${Seconds}s$(if ($last) { " lastError=$last" })"
}
function Get-AppTopWindows {
    $wanted = if ($script:app -and $script:app.Process) { $script:app.Process.Id } else { -1 }
    $list = @()
    if ($wanted -le 0) { return $list }
    foreach ($top in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) {
        try { if ($top.Current.ProcessId -eq $wanted) { $list += $top } } catch { }
    }
    return $list
}
function Wait-AppWindow([string]$Name, [int]$Seconds = 12) {
    $wanted = $script:app.Process.Id
    $sw = [Diagnostics.Stopwatch]::StartNew()
    do {
        foreach ($top in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) {
            try {
                if ($top.Current.ProcessId -eq $wanted -and $top.Current.Name -eq $Name) { return $top }
            } catch { }
        }
        Start-Sleep -Milliseconds 100
    } while ($sw.Elapsed.TotalSeconds -lt $Seconds)
    $owned = @(Get-AppTopWindows | ForEach-Object { Get-WindowLabel $_ })
    throw "TIMEOUT [$($script:step)]: window '$Name' owned by target pid=$wanted not found after ${Seconds}s (owned=[$($owned -join ', ')] fg=$(Get-ForegroundLabel))"
}
function Get-ForegroundLabel {
    try {
        $fg = [P3BProbe]::GetForegroundWindow()
        if ($fg -eq [IntPtr]::Zero) { return '<none>' }
        try {
            $el = [System.Windows.Automation.AutomationElement]::FromHandle($fg)
            return "$($el.Current.Name)[pid=$($el.Current.ProcessId) hwnd=$fg]"
        } catch { return "hwnd=$fg" }
    } catch { return '?' }
}
function Get-WindowDiagnostics {
    $targetPid = if ($script:app -and $script:app.Process) { $script:app.Process.Id } else { -1 }
    $owned = @(Get-AppTopWindows | ForEach-Object {
        try { "$($_.Current.Name)[$($_.Current.ClassName)]@$($_.Current.BoundingRectangle)" } catch { '<stale>' }
    })
    $fg = Get-ForegroundLabel
    $distractor = if ($script:distractorInstance -and $script:distractorInstance.Process) {
        try { "distractorPid=$($script:distractorInstance.Process.Id) alive=$(!$script:distractorInstance.Process.HasExited)" } catch { 'distractor=? ' }
    } else { 'distractor=none' }
    return "targetPid=$targetPid targetHwnd=$($script:hw) fg=$fg $distractor owned=[$($owned -join ' || ')]"
}
function Get-CtlText($window, [string]$Id) {
    $e = Get-Ctl $window $Id
    if (!$e) { return '' }
    "$($e.Current.Name) $($e.Current.HelpText)".Trim()
}
function Wait-Text($window, [string]$Id, [string]$Like, [string]$Case, [int]$Seconds = 15) {
    Wait-Until { (Get-CtlText $window $Id) -like $Like } "$Case (text of $Id = '$(Get-CtlText $window $Id)')" $Seconds
}
function Set-Value($window, [string]$Id, [string]$Value) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            $e = Wait-Ctl $window $Id
            $e.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($Value)
            Start-Sleep -Milliseconds 140
            return
        } catch [System.Windows.Automation.ElementNotAvailableException] { }
        catch [System.Windows.Automation.ElementNotEnabledException] { }
        Start-Sleep -Milliseconds 80
    } while ($sw.Elapsed.TotalSeconds -lt 8)
    throw "TIMEOUT [$($script:step)]: cannot set value of $Id"
}
function Get-Value($window, [string]$Id) {
    $e = Get-Ctl $window $Id
    if (!$e) { return '' }
    $p = $null
    if ($e.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$p)) { return [string]$p.Current.Value }
    $e.Current.Name
}
function Set-Secret($window, [string]$Id, [string]$Value) {
    $e = Wait-Ctl $window $Id
    $p = $null
    if ($e.TryGetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern, [ref]$p)) {
        try { $p.SetValue($Value); Start-Sleep -Milliseconds 140; return } catch { }
    }
    $e.SetFocus(); Start-Sleep -Milliseconds 200
    [void][P3BProbe]::SetForegroundWindow($script:hw)
    [void][P3BProbe]::BringWindowToTop($script:hw)
    Start-Sleep -Milliseconds 150
    if ($Value.Length -gt 0) { [System.Windows.Forms.SendKeys]::SendWait($Value) }
    Start-Sleep -Milliseconds 200
}
function Invoke-Ctl($window, [string]$Id, [int]$Seconds = 12) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $last = $null
    do {
        try {
            $e = Get-Ctl $window $Id
            if ($e -and $e.Current.IsEnabled) {
                $e.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                Start-Sleep -Milliseconds 220
                return
            }
        } catch [System.Windows.Automation.ElementNotAvailableException] { $last = $_.Exception.Message }
        catch [System.Windows.Automation.ElementNotEnabledException] { $last = $_.Exception.Message }
        Start-Sleep -Milliseconds 100
    } while ($sw.Elapsed.TotalSeconds -lt $Seconds)
    throw "TIMEOUT [$($script:step)]: control unavailable for invoke: $Id in '$(Get-WindowLabel $window)' after ${Seconds}s$(if ($last) { " lastError=$last" })"
}
function Set-Check($window, [string]$Id, [bool]$On) {
    $e = Wait-Ctl $window $Id
    $tp = $e.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    $isOn = $tp.Current.ToggleState -eq 'On'
    if ($isOn -ne $On) { $tp.Toggle(); Start-Sleep -Milliseconds 150 }
}
function Submit-Dialog($window) {
    Wait-Ctl $window 'PrimaryButton' | Out-Null
    Invoke-Ctl $window 'PrimaryButton'
    Wait-Until { $null -eq (Get-Ctl $window 'PrimaryButton') } 'dialog closed after primary'
    Start-Sleep -Milliseconds 220
}
function Cancel-Dialog($window) {
    Wait-Ctl $window 'CloseButton' | Out-Null
    Invoke-Ctl $window 'CloseButton'
    Wait-Until { $null -eq (Get-Ctl $window 'CloseButton') } 'dialog closed after cancel'
    Start-Sleep -Milliseconds 220
}
function Send-Keys([string]$Keys) {
    [void][P3BProbe]::SetForegroundWindow($script:hw)
    Start-Sleep -Milliseconds 120
    [System.Windows.Forms.SendKeys]::SendWait($Keys)
    Start-Sleep -Milliseconds 260
}
function Snap($Path) {
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            $frame = $script:app.Window.Current.BoundingRectangle
            if ($frame.Width -lt 100 -or $frame.Height -lt 100) { throw "window rect unavailable: $frame" }
            $inset = [int][Math]::Ceiling(9 * [P3BProbe]::GetDpiForWindow($script:hw) / 96.0)
            $w = [Math]::Max(1, [int]$frame.Width - 2 * $inset)
            $h = [Math]::Max(1, [int]$frame.Height - $inset - 3)
            $bmp = [System.Drawing.Bitmap]::new($w, $h)
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            try {
                $g.CopyFromScreen(([int]$frame.X + $inset), ([int]$frame.Y + 3), 0, 0, $bmp.Size)
                $bmp.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
            } finally { $g.Dispose(); $bmp.Dispose() }
            return
        } catch {
            if ($attempt -eq 4) { Log "SNAPSHOT_FAILED $([IO.Path]::GetFileName($Path)): $($_.Exception.Message)"; return }
            [void][P3BProbe]::SetForegroundWindow($script:hw)
            Start-Sleep -Milliseconds 400
        }
    }
}
function Api-Raw([string]$Method, [string]$Route, $Body = $null) {
    $p = @{ Uri = "$($script:daemonBase)/$Route"; Method = $Method; NoProxy = $true; TimeoutSec = 30; SkipHttpErrorCheck = $true
            Headers = @{ Authorization = "Bearer $($script:token)" } }
    if ($null -ne $Body) {
        $p.ContentType = 'application/json; charset=utf-8'
        $p.Body = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 12 -Compress }
    }
    Invoke-WebRequest @p
}
function Api([string]$Method, [string]$Route, $Body = $null) {
    $r = Api-Raw $Method $Route $Body
    if ($r.StatusCode -ge 400) { throw "HTTP $($r.StatusCode) $Route : $($r.Content)" }
    if ($r.Content.Length -gt 0) { $r.Content | ConvertFrom-Json } else { $null }
}
function Api-Array([string]$Method, [string]$Route, $Body = $null) {
    $parsed = Api $Method $Route $Body
    if ($null -eq $parsed) { return @() }
    return @($parsed | ForEach-Object { $_ })
}
function Cli-Run([string]$Exe, [string[]]$CliArgs, [string]$LogBase) {
    $so = "$LogBase.out.log"; $se = "$LogBase.err.log"
    $proc = Start-Process -FilePath $Exe -ArgumentList $CliArgs -WorkingDirectory (Split-Path $Exe) `
        -RedirectStandardOutput $so -RedirectStandardError $se -NoNewWindow -PassThru
    if (-not $proc.WaitForExit(20000)) { try { $proc.Kill() } catch { }; throw "cli $($CliArgs -join ' ') timed out" }
}
function Open-Settings([string]$Category) {
    $overlay = Get-Ctl $script:app.Window 'SettingsOverlay'
    $open = $false
    try { $open = $overlay -and !$overlay.Current.IsOffscreen -and $overlay.Current.BoundingRectangle.Width -gt 100 } catch { }
    if (!$open) {
        Invoke-Ctl $script:app.Window 'ManagementTab'
        Wait-Ctl $script:app.Window 'OpenSettingsButton' | Out-Null
        Invoke-Ctl $script:app.Window 'OpenSettingsButton'
        Wait-Until {
            $o = Get-Ctl $script:app.Window 'SettingsOverlay'
            $o -and !$o.Current.IsOffscreen -and $o.Current.BoundingRectangle.Width -gt 100
        } 'settings overlay visible' 10
        Wait-Ctl $script:app.Window 'SettingsCategories' | Out-Null
    }
    Select-Category $Category
}
function Select-Category([string]$Title) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $last = $null
    while ($sw.Elapsed.TotalSeconds -lt 10) {
        try {
            $cats = Wait-Ctl $script:app.Window 'SettingsCategories' 5
            $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, $Title)
            $item = $cats.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
            if ($item) {
                $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
                Start-Sleep -Milliseconds 350
                # The category list can rebuild on selection; verify on a fresh lookup.
                $fresh = Get-Ctl $script:app.Window 'SettingsCategories'
                $now = if ($fresh) { $fresh.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond) } else { $null }
                if ($now -and $now.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected) { return }
            }
        } catch [System.Windows.Automation.ElementNotAvailableException] { $last = $_.Exception.Message }
        catch [System.Windows.Automation.ElementNotEnabledException] { $last = $_.Exception.Message }
        Start-Sleep -Milliseconds 150
    }
    $catsText = @(Get-Ctl $script:app.Window 'SettingsCategories' | ForEach-Object {
        $_.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object { $_.Current.Name }
    }) -join ','
    throw "TIMEOUT [$($script:step)]: settings category '$Title' not selectable (categories=[$catsText] lastError=$last)"
}
function Close-Settings {
    if (Get-Ctl $script:app.Window 'SettingsClose') { Invoke-Ctl $script:app.Window 'SettingsClose'; Start-Sleep -Milliseconds 300 }
}
function Open-Palette {
    Send-Keys '^+p'
    Wait-Ctl $script:app.Window 'PaletteInput' | Out-Null
    Wait-Until { (Get-Ctl $script:app.Window 'PaletteInput').Current.IsOffscreen -eq $false } 'palette visible'
    Start-Sleep -Milliseconds 250
}
function Palette-Go([string]$Query) {
    Set-Value $script:app.Window 'PaletteInput' $Query
    Start-Sleep -Milliseconds 300
    Send-Keys '{ENTER}'
    Start-Sleep -Milliseconds 450
}
function Ensure-Listed([string]$Id, [int]$Min = 1) {
    Wait-Until {
        $list = Get-Ctl $script:app.Window $Id
        if (!$list) { return $false }
        @($list.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)).Count -ge $Min
    } "list $Id has items"
    $list = Get-Ctl $script:app.Window $Id
    @($list.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition))
}
function Select-ChildByContains([string]$Id, [string]$Contains, [int]$Index = 0) {
    $children = @(Ensure-Listed $Id)
    $match = @($children | Where-Object { $_.Current.Name -like "*$Contains*" })
    if ($match.Count -eq 0) { throw "list $Id has no child containing '$Contains': $((@($children | ForEach-Object { $_.Current.Name })) -join ' | ')" }
    $match[$Index].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 300
}
function Select-CodeBuddy {
    for ($i = 0; $i -lt 12; $i++) {
        $l = Get-Ctl $script:app.Window 'AgentMcpList'
        if ($l) {
            $items = @($l.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition))
            $item = $items | Where-Object { $_.Current.Name -like '*CodeBuddy*' } | Select-Object -First 1
            if ($item) { try { $item.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select() } catch { } }
        }
        Start-Sleep -Milliseconds 300
        if ((Get-CtlText $script:app.Window 'AgentMcpRecommended') -like '*recommended_command*') { return $true }
        Start-Sleep -Milliseconds 250
    }
    return $false
}

function Stop-ProcessTree($proc) {
    if (!$proc -or $proc.HasExited) { return $false }
    try { & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null } catch { }
    try { if (!$proc.HasExited) { $proc.Kill() } } catch { }
    return $true
}
$script:exited = $false
$script:daemonStarted = $false
$script:containerName = "agent2ssh-p3b-$([Guid]::NewGuid().ToString('N'))"
$script:dav = $null
$script:app = $null
$script:distractorInstance = $null
$script:jobs = @()

try {
    # ---------------------------------------------------------------- fixtures
    $sshPort = Get-FreePort
    $davPort = Get-FreePort
    do { $daemonPort = Get-FreePort } while ($daemonPort -in @($sshPort, $davPort))
    $script:daemonBase = "http://127.0.0.1:$daemonPort"

    # Isolated OpenSSH container (reused by playbook/approval/copy tests).
    $img = & docker.exe image inspect agent2ssh-windows-sshd:local 2>$null
    if ($LASTEXITCODE -ne 0) {
        & docker.exe build -f "$PSScriptRoot/fixture-sshd.Dockerfile" -t agent2ssh-windows-sshd:local $PSScriptRoot | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'Could not build the isolated OpenSSH fixture image' }
    }
    $sshOut = Join-Path $root 'sshd.out'; $sshErr = Join-Path $root 'sshd.err'
    $sshProc = Start-Process -FilePath 'docker.exe' -ArgumentList @('run','--rm','-i','--name',$script:containerName,
        '--publish',"127.0.0.1:${sshPort}:${sshPort}",'-e','A2S_FIXTURE_LISTEN=0.0.0.0',
        'agent2ssh-windows-sshd:local',"$sshPort",'/tmp/fixture-client') `
        -RedirectStandardOutput $sshOut -RedirectStandardError $sshErr -PassThru -WindowStyle Hidden
    $sshUser = $null
    for ($i = 0; $i -lt 100 -and !$sshUser; $i++) {
        Start-Sleep -Milliseconds 150
        if (Test-Path $sshOut) {
            $first = Get-Content -LiteralPath $sshOut -TotalCount 1 -ErrorAction SilentlyContinue
            if ($first -match '^READY (.+)$') { $sshUser = $Matches[1] }
        }
    }
    if (!$sshUser) { throw "SSH fixture did not start: $(Get-Content -Raw $sshErr -ErrorAction SilentlyContinue)" }
    & docker.exe cp "$($script:containerName):/tmp/fixture-client" "$cfg\client" | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'Could not copy fixture client key' }

    # Loopback WebDAV fixture with synthetic credentials.
    $davOut = Join-Path $root 'dav.out'; $davErr = Join-Path $root 'dav.err'
    $script:dav = Start-Process -FilePath 'python' -ArgumentList @('-u', "`"$PSScriptRoot/fixture-webdav.py`"", '--port', "$davPort",
        '--user', 'davuser', '--password', 'davpass') -RedirectStandardOutput $davOut -RedirectStandardError $davErr -PassThru -WindowStyle Hidden
    $davBase = "http://127.0.0.1:$davPort"
    $davReady = $false
    for ($i = 0; $i -lt 60 -and !$davReady; $i++) {
        Start-Sleep -Milliseconds 120
        try { $st = Invoke-RestMethod "$davBase/__ctl/state" -NoProxy -TimeoutSec 2; if ($null -ne $st.objects) { $davReady = $true } } catch { }
    }
    if (!$davReady) { throw "WebDAV fixture not ready: $(Get-Content -Raw $davErr -ErrorAction SilentlyContinue)" }

    # ---------------------------------------------------------------- seed isolated config
    $seedHosts = @(
        @{ name = 'p3b-a'; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = "$cfg\client"; tags = @('p3b') },
        @{ name = 'p3b-b'; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = "$cfg\client"; tags = @('p3b') }
    )
    @{ schema_version = 1; hosts = $seedHosts } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8
    @'
[[policies]]
name = "P3B dual approval"
hosts = ["p3b-a"]
command_pattern = "*P3BDUAL*"
requires_approval = true
ttl_secs = 120
'@ | Set-Content -LiteralPath (Join-Path $cfg 'approval_policies.toml') -Encoding utf8
    $copyRules = @(
        @{ pattern = 'sk-[A-Za-z0-9_\-]{20,}'; replacement = '[REDACTED:api-key]' },
        @{ pattern = 'P3BCLIP-[0-9]+'; replacement = '[REDACTED:clip]' }
    ) | ConvertTo-Json -Depth 5
    Set-Content -LiteralPath (Join-Path $cfg 'copy_redact_rules.json') -Value $copyRules -Encoding utf8

    # Isolated CodeBuddy config (existing file with another service first).
    $cbConfig = Join-Path $codebuddy 'mcp.json'
    Set-Content -LiteralPath $cbConfig -Encoding utf8 -Value '{"mcpServers":{"keepme":{"command":"echo","args":["keep"]}}}'

    # Environment for daemon and WinUI app.
    $env:AGENT2SSH_CONFIG_DIR = $cfg
    $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$daemonPort"
    $env:HOME = $cfg
    $env:USERPROFILE = $cfg
    $env:APPDATA = $appdata
    $env:CODEBUDDY_CONFIG_DIR = $codebuddy
    $env:AGENT2SSH_LAYOUT_DIR = $layout
    # Clear any inherited token so the app talks to the isolated daemon with its own file token.
    # Test-Path first: a fail-closed Remove-Item wrapper turns a missing variable into a hard
    # error even with -ErrorAction SilentlyContinue.
    if (Test-Path Env:AGENT2SSH_DAEMON_TOKEN) { Remove-Item Env:AGENT2SSH_DAEMON_TOKEN -ErrorAction SilentlyContinue }

    Cli-Run $cli @('daemon', 'start') (Join-Path $cfg 'cli-start')
    $script:daemonStarted = $true
    $health = $null
    for ($i = 0; $i -lt 100 -and !$health; $i++) {
        Start-Sleep -Milliseconds 150
        try { $health = Invoke-RestMethod "$($script:daemonBase)/health" -NoProxy -TimeoutSec 2 } catch { }
    }
    if (!$health -or !$health.ok) { throw 'isolated daemon did not become healthy' }
    $script:token = (Get-Content -Raw -LiteralPath (Join-Path $cfg 'daemon.token')).Trim()
    $caps = @($health.capabilities)
    foreach ($cap in 'config.snapshots', 'config.templates', 'webdav.sync', 'containers.discover', 'redact.clipboard',
        'playbooks.dry_run_expected', 'playbooks.run_expected') {
        if ($caps -notcontains $cap) { throw "daemon missing capability $cap" }
    }
    Log "fixture daemon pid=$($health.pid) caps ok; sshPort=$sshPort davPort=$davPort"

    # Seed a bound playbook used by PW14.
    $seedPb = @{
        name = 'p3b-run'; description = 'P3B A'; steps = @(); tags = @('p3b')
        advanced_steps = @(@{ command = 'echo run-{{tag}} >> /tmp/p3b-runs.log'; description = 'append once';
            params = @(@{ name = 'tag'; default = 'A'; required = $false }) })
    }
    [void](Api 'Post' 'playbooks' $seedPb)
    & docker.exe exec $script:containerName /bin/sh -c 'rm -f /tmp/p3b-runs.log' | Out-Null

    # PW18 / PA12: templates apply live without restarting the daemon. Production limits
    # (10 requests/minute per source) must reject the 11th request with 429; switching to
    # development (120/min) must let the next request through on the same daemon pid.
    [void](Api 'Post' 'config/templates/apply' @{ templateId = 'production' })
    $prodCodes = @()
    for ($i = 1; $i -le 11; $i++) {
        $r = Api-Raw 'Post' 'exec' @{ host = 'p3b-a'; command = 'true'; timeout_secs = 15 }
        $prodCodes += $r.StatusCode
    }
    [void](Api 'Post' 'config/templates/apply' @{ templateId = 'development' })
    $afterDev = Api-Raw 'Post' 'exec' @{ host = 'p3b-a'; command = 'true'; timeout_secs = 15 }
    $healthLive = Invoke-RestMethod "$($script:daemonBase)/health" -NoProxy -TimeoutSec 3
    $prodOk = @($prodCodes | Where-Object { $_ -eq 200 }).Count
    $prod429 = @($prodCodes | Where-Object { $_ -eq 429 }).Count
    if ($prodOk -ne 8 -or $prod429 -ne 3 -or $prodCodes[8] -ne 429 -or $afterDev.StatusCode -ne 200 -or $healthLive.pid -ne $health.pid) {
        throw "template live-effect mismatch: production=[$($prodCodes -join ',')] developmentNext=$($afterDev.StatusCode) pid=$($health.pid)->$($healthLive.pid)"
    }
    Pass "PW18/PA12 template live effect without restart: production statuses=[$($prodCodes -join ',')] (host limit 8/min -> 9th..11th 429); development next exec=$($afterDev.StatusCode); daemon pid unchanged ($($health.pid))"

    # ---------------------------------------------------------------- start WinUI
    $appExe = Join-Path $pkg 'Agent2SSHNative.exe'
    $appStart = [Diagnostics.ProcessStartInfo]::new($appExe)
    $appStart.UseShellExecute = $false
    $appProc = [Diagnostics.Process]::Start($appStart)
    $script:hw = [IntPtr]::Zero; $win = $null
    for ($i = 0; $i -lt 160; $i++) {
        Start-Sleep -Milliseconds 100
        $appProc.Refresh()
        if ($appProc.HasExited) { throw "WinUI exited early with $($appProc.ExitCode)" }
        if ($appProc.MainWindowHandle -ne [IntPtr]::Zero) {
            $script:hw = $appProc.MainWindowHandle
            $win = [System.Windows.Automation.AutomationElement]::FromHandle($script:hw)
            if (Get-Ctl $win 'PreviewStatus') { break }
        }
    }
    if ($script:hw -eq [IntPtr]::Zero -or !(Get-Ctl $win 'PreviewStatus')) { throw 'WinUI window not ready' }
    $script:app = @{ Process = $appProc; Window = $win; Hwnd = $script:hw; Name = 'main' }
    [void][P3BProbe]::SetForegroundWindow($script:hw)
    Wait-Until { (Get-CtlText $win 'FocusLabel') -like '*终端已聚焦*' } 'initial terminal focus' 12
    Pass 'WinUI started in the isolated daemon fixture (970x690 default, terminal focused)'

    # Optional second controlled instance kept in the background with the same window titles
    # (main console + Playbooks) to prove every lookup, click and cleanup is scoped to this
    # run's PID/handle rather than matching a window by name.
    if ($Distractor) {
        $script:step = 'distractor setup'
        $layout2 = Join-Path $root 'layout-distractor'
        $appdata2 = Join-Path $root 'appdata-distractor'
        New-Item -ItemType Directory -Force -Path $layout2, $appdata2 | Out-Null
        $distStart = [Diagnostics.ProcessStartInfo]::new($appExe)
        $distStart.UseShellExecute = $false
        $distStart.WorkingDirectory = $pkg
        $distStart.Environment['AGENT2SSH_LAYOUT_DIR'] = $layout2
        $distStart.Environment['APPDATA'] = $appdata2
        $distProc = [Diagnostics.Process]::Start($distStart)
        $distHwnd = [IntPtr]::Zero; $distWin = $null
        for ($i = 0; $i -lt 160; $i++) {
            Start-Sleep -Milliseconds 100
            $distProc.Refresh()
            if ($distProc.HasExited) { throw "distractor WinUI exited early with $($distProc.ExitCode)" }
            if ($distProc.MainWindowHandle -ne [IntPtr]::Zero) {
                $distHwnd = $distProc.MainWindowHandle
                $distWin = [System.Windows.Automation.AutomationElement]::FromHandle($distHwnd)
                if (Get-Ctl $distWin 'PreviewStatus') { break }
            }
        }
        if ($distHwnd -eq [IntPtr]::Zero -or !(Get-Ctl $distWin 'PreviewStatus')) { throw 'distractor WinUI window not ready' }
        [void][P3BProbe]::MoveWindow($distHwnd, 1440, 80, 940, 700, $true)
        [void][P3BProbe]::SetForegroundWindow($distHwnd)
        Start-Sleep -Milliseconds 300
        [System.Windows.Forms.SendKeys]::SendWait('^+p')
        Wait-Until { $e = Get-Ctl $distWin 'PaletteInput'; $e -and !$e.Current.IsOffscreen } 'distractor palette' 8
        $distInput = Wait-Ctl $distWin 'PaletteInput' 6
        $distInput.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue('打开 Playbooks')
        Start-Sleep -Milliseconds 350
        [void][P3BProbe]::SetForegroundWindow($distHwnd)
        [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
        $distPb = $null
        for ($i = 0; $i -lt 100 -and !$distPb; $i++) {
            Start-Sleep -Milliseconds 150
            foreach ($top in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) {
                try {
                    if ($top.Current.ProcessId -eq $distProc.Id -and $top.Current.Name -eq 'Playbooks') { $distPb = $top; break }
                } catch { }
            }
        }
        if (!$distPb) { throw 'distractor Playbooks window did not open' }
        $distPbHwnd = [IntPtr]$distPb.Current.NativeWindowHandle
        [void][P3BProbe]::MoveWindow($distPbHwnd, 1440, 800, 940, 600, $true)
        Wait-Until { $l = Get-Ctl $distPb 'PlaybookList'; if ($l) { @($l.FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition)).Count -ge 1 } else { $false } } 'distractor playbook list' 12
        $distState = @{
            MainTitle = $distWin.Current.Name
            MainHwnd = $distHwnd
            PbHwnd = $distPbHwnd
            PbDesc = Get-Value $distPb 'PlaybookDescription'
            PbResult = Get-Value $distPb 'PlaybookResult'
            PbSteps = Get-Value $distPb 'PlaybookSteps'
            PbListCount = @((Get-Ctl $distPb 'PlaybookList').FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition)).Count
        }
        $script:distractorInstance = @{ Process = $distProc; Hwnd = $distHwnd; Window = $distWin; PlaybooksWindow = $distPb; PlaybooksHwnd = $distPbHwnd; State = $distState }
        [void][P3BProbe]::SetForegroundWindow($script:hw)
        Start-Sleep -Milliseconds 300
        Log "distractor instance pid=$($distProc.Id) mainHwnd=$distHwnd playbooksHwnd=$distPbHwnd kept in background with same-named windows"
    }
    $script:step = 'PW18 snapshots/templates'

    # ============================================================ PW18: snapshots & templates
    Open-Settings '配置与同步'
    Wait-Text $win 'ConfigSnapshotStatus' '*快照*' 'snapshot page loaded'
    Set-Value $win 'ConfigSnapshotLabel' 'p3b-ui-snap'
    Invoke-Ctl $win 'ConfigSnapshotCreate'
    Wait-Text $win 'ConfigSnapshotStatus' '*已创建快照*' 'snapshot created'
    $snaps = @(Api-Array 'Get' 'config/snapshots')
    $createdSnap = $snaps | Where-Object { $_.label -eq 'p3b-ui-snap' } | Select-Object -First 1
    if (!$createdSnap) { throw 'created snapshot not listed by daemon' }
    Log "PW18 snapshot created id=$($createdSnap.id) files=$($createdSnap.files -join ',')"
    [void](Api 'Put' 'hosts' @{ intent = 'create'; host = @{ name = 'p3b-ui-added'; host = '127.0.0.2'; port = 22; user = 'u' } })
    $addedBefore = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-ui-added' }).Count
    Select-ChildByContains 'ConfigSnapshotList' 'p3b-ui-snap'
    Invoke-Ctl $win 'ConfigSnapshotRestore'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    $dialogBody = Get-CtlText $win 'ManagementDialogBody'
    if ($dialogBody -notlike "*$($createdSnap.id)*" -or $dialogBody -notlike '*pre-restore*') { throw "restore dialog missing target/rollback wording: $dialogBody" }
    Cancel-Dialog $win
    Wait-Text $win 'ConfigSnapshotStatus' '*已取消恢复*' 'snapshot cancel status'
    $addedAfterCancel = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-ui-added' }).Count
    if ($addedBefore -ne 1 -or $addedAfterCancel -ne 1) { throw "snapshot restore cancel wrote changes: $addedBefore -> $addedAfterCancel" }
    Log "PW18 snapshot restore cancel: dialog names target & pre-restore, zero write (added=$addedAfterCancel)"
    Invoke-Ctl $win 'ConfigSnapshotRestore'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Submit-Dialog $win
    Wait-Text $win 'ConfigSnapshotStatus' '*已恢复快照*' 'snapshot restored'
    $addedAfterRestore = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-ui-added' }).Count
    if ($addedAfterRestore -ne 0) { throw 'snapshot restore did not restore hosts' }
    $undoInfo = Get-CtlText $win 'ConfigSnapshotUndoInfo'
    if ($undoInfo -notlike '*回退快照*') { throw "undo info missing: $undoInfo" }
    Snap (Join-Path $shots '01-config-snapshots-restored.png')
    Invoke-Ctl $win 'ConfigSnapshotUndo'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Cancel-Dialog $win
    $addedAfterUndoCancel = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-ui-added' }).Count
    if ($addedAfterUndoCancel -ne 0) { throw 'undo cancel changed hosts' }
    Invoke-Ctl $win 'ConfigSnapshotUndo'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Submit-Dialog $win
    Wait-Text $win 'ConfigSnapshotStatus' '*已撤销*' 'snapshot undo done'
    $addedAfterUndo = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-ui-added' }).Count
    if ($addedAfterUndo -ne 1) { throw 'snapshot undo did not restore pre-restore state' }
    Log "PW18 snapshot restore/undo: hosts removed then restored; rollback snapshot kept and undo chained (added=$addedAfterUndo)"

    # delete: cancel zero-write, then delete and verify it does not create a snapshot
    Set-Value $win 'ConfigSnapshotLabel' 'p3b-ui-del'
    Invoke-Ctl $win 'ConfigSnapshotCreate'
    Wait-Until { @((Get-Ctl $win 'ConfigSnapshotList').FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -like '*p3b-ui-del*' }).Count -eq 1 } 'del snapshot listed'
    $countBeforeDel = (@(Api-Array 'Get' 'config/snapshots')).Count
    Select-ChildByContains 'ConfigSnapshotList' 'p3b-ui-del'
    Invoke-Ctl $win 'ConfigSnapshotDelete'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    $delBody = Get-CtlText $win 'ManagementDialogBody'
    if ($delBody -notlike '*不修改当前配置*' -or $delBody -notlike '*不会生成回退快照*') { throw "delete dialog wording: $delBody" }
    Cancel-Dialog $win
    $countAfterCancelDel = (@(Api-Array 'Get' 'config/snapshots')).Count
    if ($countAfterCancelDel -ne $countBeforeDel) { throw 'snapshot delete cancel removed a snapshot' }
    Invoke-Ctl $win 'ConfigSnapshotDelete'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Submit-Dialog $win
    Wait-Text $win 'ConfigSnapshotStatus' '*已删除快照*' 'snapshot deleted'
    $countAfterDel = (@(Api-Array 'Get' 'config/snapshots')).Count
    if ($countAfterDel -ne $countBeforeDel - 1) { throw 'snapshot delete count mismatch / created rollback snapshot' }
    Log "PW18 snapshot delete: cancel zero write; delete removes only that snapshot ($countBeforeDel -> $countAfterDel)"

    # templates
    Select-ChildByContains 'ConfigTemplateList' 'Development' 0
    Invoke-Ctl $win 'ConfigTemplateApply'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    $tplBody = Get-CtlText $win 'ManagementDialogBody'
    if ($tplBody -notlike '*policy.toml*' -or $tplBody -notlike '*execution_limits.toml*' -or $tplBody -notlike '*pre-template*') { throw "template dialog wording: $tplBody" }
    $limitsBefore = if (Test-Path (Join-Path $cfg 'execution_limits.toml')) { Get-Content -Raw (Join-Path $cfg 'execution_limits.toml') } else { '' }
    Cancel-Dialog $win
    $limitsAfterCancel = if (Test-Path (Join-Path $cfg 'execution_limits.toml')) { Get-Content -Raw (Join-Path $cfg 'execution_limits.toml') } else { '' }
    if ($limitsBefore -ne $limitsAfterCancel) { throw 'template cancel wrote execution_limits.toml' }
    Invoke-Ctl $win 'ConfigTemplateApply'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Submit-Dialog $win
    Wait-Text $win 'ConfigTemplateStatus' '*已应用模板*' 'template applied'
    $limitsDev = Get-Content -Raw (Join-Path $cfg 'execution_limits.toml')
    if ($limitsDev -notmatch 'default_source_per_minute = 120') { throw 'template apply did not write development limits' }
    $undoInfo2 = Get-CtlText $win 'ConfigSnapshotUndoInfo'
    if ($undoInfo2 -notlike '*应用模板 development*') { throw "template undo info: $undoInfo2" }
    Log "PW18 template development: dialog names only two files + pre-template snapshot; cancel zero write; apply wrote limits ($($undoInfo2.Trim()))"

    # W3R-02 / W3R-03 regression: a preview is bound to the current path file and consumed by
    # one import attempt, so a confirm can never submit a different file or replay the same one.
    $bundleA = Join-Path $root 'import-a.json'; $bundleB = Join-Path $root 'import-b.json'
    '{"hosts":[{"name":"p3b-imp-a","host":"127.0.0.2","port":22,"user":"u"}]}' | Set-Content -LiteralPath $bundleA -Encoding utf8
    '{"hosts":[{"name":"p3b-imp-b","host":"127.0.0.3","port":22,"user":"u"}]}' | Set-Content -LiteralPath $bundleB -Encoding utf8
    Set-Value $win 'ConfigImportPath' $bundleA
    Invoke-Ctl $win 'ConfigImportPick'
    Wait-Text $win 'ConfigStatus' '*已读取 import-a.json*' 'bundle A previewed'
    if (!(Get-Ctl $win 'ConfigImportApply').Current.IsEnabled) { throw 'apply not enabled after bundle A preview' }
    Set-Value $win 'ConfigImportPath' $bundleB
    Wait-Text $win 'ConfigStatus' '*路径已改变*' 'path change invalidates preview'
    if ((Get-Ctl $win 'ConfigImportApply').Current.IsEnabled) { throw 'apply stayed enabled after path change (W3R-02)' }
    Invoke-Ctl $win 'ConfigImportPick'
    Wait-Text $win 'ConfigStatus' '*已读取 import-b.json*' 'bundle B previewed'
    Set-Value $win 'ConfigImportPath' ''
    Wait-Text $win 'ConfigStatus' '*路径已清空*' 'clearing path invalidates preview'
    if ((Get-Ctl $win 'ConfigImportApply').Current.IsEnabled) { throw 'apply stayed enabled after clearing path (W3R-02)' }
    Set-Value $win 'ConfigImportPath' $bundleB
    Invoke-Ctl $win 'ConfigImportPick'
    Wait-Text $win 'ConfigStatus' '*已读取 import-b.json*' 'bundle B previewed again'
    Invoke-Ctl $win 'ConfigImportApply'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Submit-Dialog $win
    Wait-Until { (Get-CtlText $win 'ConfigStatus') -like '*daemon 响应*' } 'bundle B imported' 12
    Wait-Text $win 'ConfigReadback' '*全部已生效*' 'bundle B readback'
    if ((Get-Ctl $win 'ConfigImportApply').Current.IsEnabled) { throw 'apply re-enabled after successful import (W3R-03)' }
    $impA = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-imp-a' }).Count
    $impB = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-imp-b' }).Count
    if ($impA -ne 0 -or $impB -ne 1) { throw "imported wrong file: impA=$impA impB=$impB" }
    Log 'PW18/W3R-02/03: changing or clearing ConfigImportPath invalidates preview; confirm imports the shown file (imp-b only) and consumes the preview (apply disabled again)'

    $script:step = 'PW19 webdav'
    # ============================================================ PW19: WebDAV
    Select-Category 'WebDAV 备份'
    Wait-Text $win 'WebDavStatusText' '*配置*' 'webdav loaded'
    if ((Get-Ctl $win 'WebDavRestoreDownload').Current.IsEnabled) { throw 'restore download enabled before any pull' }
    Set-Value $win 'WebDavUrl' $davBase
    Set-Check $win 'WebDavEnabled' $true
    Set-Value $win 'WebDavUsername' 'davuser'
    Set-Value $win 'WebDavRemotePath' '/agent2ssh/backup.json'
    Set-Secret $win 'WebDavPassword' 'davpass'
    Set-Secret $win 'WebDavSyncPassword' 'sync-secret-1'
    Invoke-Ctl $win 'WebDavSave'
    Wait-Text $win 'WebDavNotice' '*已保存 WebDAV 配置*' 'webdav saved'
    $view = Api 'Get' 'webdav/config'
    if (!$view.enabled -or !$view.password_configured -or !$view.sync_password_configured) {
        throw "webdav save flags wrong: enabled=$($view.enabled) pw=$($view.password_configured) sync=$($view.sync_password_configured) url=[$($view.url)] remote=[$($view.remote_path)] notice=[$(Get-CtlText $win 'WebDavNotice')]"
    }
    $settingsPane = @((Wait-Ctl $win 'SettingsOverlay').FindAll([System.Windows.Automation.TreeScope]::Descendants,[System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object { "$($_.Current.Name) $($_.Current.HelpText)" }) -join ' '
    $paneText = $settingsPane
    if ($paneText -match 'davpass|sync-secret-1') { throw 'webdav secret echoed in UI text' }
    if ($paneText -notlike '*已设置*') { throw 'webdav secret state not shown as configured' }
    Log 'PW19 save: flags on daemon true; neither password appears in UI text; secret state says configured'
    # wrong password -> save succeeds, test fails with explicit failure (config vs delivery distinction)
    Set-Secret $win 'WebDavPassword' 'wrongpass'
    Invoke-Ctl $win 'WebDavSave'
    Wait-Text $win 'WebDavNotice' '*已保存 WebDAV 配置*' 'webdav wrong saved'
    Invoke-Ctl $win 'WebDavTest'
    Wait-Text $win 'WebDavNotice' '*连接测试失败*' 'webdav test failure'
    Wait-Until { (Get-CtlText $win 'WebDavStatusText') -like '*失败*' } 'failed status reflected'
    Log "PW19 wrong password: save ok, test failed with status [$(Get-CtlText $win 'WebDavStatusText' | Select-Object -First 1)]"
    Set-Secret $win 'WebDavPassword' 'davpass'
    Invoke-Ctl $win 'WebDavSave'
    Wait-Text $win 'WebDavNotice' '*已保存 WebDAV 配置*' 'webdav pass resaved'
    Invoke-Ctl $win 'WebDavTest'
    Wait-Text $win 'WebDavNotice' '*连接测试成功*' 'webdav test ok'
    Snap (Join-Path $shots '02-webdav-saved-tested.png')
    Pass 'PW19 save + test connection against loopback WebDAV fixture succeed; wrong password fails explicitly'

    # upload cancel then confirm
    Invoke-Ctl $win 'WebDavPush'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Cancel-Dialog $win
    $davState0 = Invoke-RestMethod "$davBase/__ctl/state" -NoProxy
    if ($davState0.objects.PSObject.Properties.Name -contains '/agent2ssh/backup.json') { throw 'upload cancel still uploaded' }
    Invoke-Ctl $win 'WebDavPush'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Submit-Dialog $win
    Wait-Text $win 'WebDavNotice' '*上传成功*' 'webdav uploaded'
    $davState1 = Invoke-RestMethod "$davBase/__ctl/state" -NoProxy
    if (!($davState1.objects.PSObject.Properties.Name -contains '/agent2ssh/backup.json')) { throw 'upload did not reach fixture' }
    $backupBytes = $davState1.objects.'/agent2ssh/backup.json'
    Log "PW19 upload: cancel uploaded nothing; confirm wrote encrypted backup ($backupBytes bytes) to /agent2ssh/backup.json"

    # pull (download only, no local modification), then restore specific old download after remote moved on
    $hostsPrePull = (@(Api-Array 'Get' 'hosts' | Where-Object { $_.name -in 'p3b-a','p3b-b','p3b-ui-added' })).Count
    Invoke-Ctl $win 'WebDavPull'
    Wait-Text $win 'WebDavNotice' '*已下载并校验备份*' 'webdav pulled'
    $pullId = if ((Get-CtlText $win 'WebDavPullText') -match '(download-[0-9A-Za-z-]+)') { $Matches[1] } else { throw "no download id in UI: $(Get-CtlText $win 'WebDavPullText')" }
    $hostsAfterPull = (@(Api-Array 'Get' 'hosts' | Where-Object { $_.name -in 'p3b-a','p3b-b','p3b-ui-added' })).Count
    if ($hostsAfterPull -ne $hostsPrePull) { throw 'pull changed live hosts' }
    if (!(Get-Ctl $win 'WebDavRestoreDownload').Current.IsEnabled) { throw 'restore downloaded stayed disabled after pull' }
    # advance the remote with a new host and upload backup2
    [void](Api 'Put' 'hosts' @{ intent = 'create'; host = @{ name = 'p3b-cloud2'; host = '127.0.0.2'; port = 22; user = 'u' } })
    Invoke-Ctl $win 'WebDavPush'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Submit-Dialog $win
    Wait-Text $win 'WebDavNotice' '*上传成功*' 'webdav pushed backup2'
    # restore specific download: cancel then confirm
    Invoke-Ctl $win 'WebDavRestoreDownload'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    $dlBody = Get-CtlText $win 'ManagementDialogBody'
    if ($dlBody -notlike "*$pullId*") { throw "download restore dialog lacks download id: $dlBody" }
    Cancel-Dialog $win
    $cloud2AfterCancel = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-cloud2' }).Count
    if ($cloud2AfterCancel -ne 1) { throw 'restore cancel changed hosts' }
    Invoke-Ctl $win 'WebDavRestoreDownload'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Submit-Dialog $win
    Wait-Text $win 'WebDavNotice' '*已下载备份*' 'webdav restore download'
    $cloud2AfterDl = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-cloud2' }).Count
    $uiAdded = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-ui-added' }).Count
    if ($cloud2AfterDl -ne 0 -or $uiAdded -ne 1) { throw "restore downloaded applied wrong backup (cloud2=$cloud2AfterDl uiAdded=$uiAdded)" }
    Snap (Join-Path $shots '03-webdav-restored-download.png')
    Log "PW19 pull: download $pullId saved without touching live hosts; restore from that download ignored the newer remote backup (p3b-cloud2 absent); cancel zero write"
    Invoke-Ctl $win 'WebDavRestoreLatest'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    $latestBody = Get-CtlText $win 'ManagementDialogBody'
    if ($latestBody -notlike '*云端当前最新备份*' -or $latestBody -notlike '*不是已下载的指定版本*') { throw "latest restore wording: $latestBody" }
    Submit-Dialog $win
    Wait-Text $win 'WebDavNotice' '*最新备份*' 'webdav restore latest'
    $cloud2AfterLatest = @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq 'p3b-cloud2' }).Count
    if ($cloud2AfterLatest -ne 1) { throw 'restore latest did not apply current remote backup' }
    Log 'PW19 restore latest: dialog distinguishes cloud latest from downloaded id; applied remote backup2 (p3b-cloud2 present)'
    # explicit clear of WebDAV password, then restore for remaining tests
    Set-Check $win 'WebDavClearPassword' $true
    Invoke-Ctl $win 'WebDavSave'
    Wait-Text $win 'WebDavNotice' '*已保存 WebDAV 配置*' 'webdav cleared pw saved'
    $viewCleared = Api 'Get' 'webdav/config'
    if ($viewCleared.password_configured) { throw 'explicit clear did not clear webdav password' }
    Log 'PW19 explicit clear: password_configured=false after checkbox + save'
    Set-Check $win 'WebDavClearPassword' $false
    Set-Secret $win 'WebDavPassword' 'davpass'
    Invoke-Ctl $win 'WebDavSave'
    Wait-Text $win 'WebDavNotice' '*已保存 WebDAV 配置*' 'webdav pw restored'
    Pass 'PW19 WebDAV save/test/upload/pull/restore download/restore latest/clear flows verified'
    Close-Settings

    $script:step = 'PW22 algo warning'
    # ============================================================ PW22 F55 unknown algo warning + clipboard note
    Open-Settings 'SSH 算法'
    Wait-Text $win 'AlgoMode' '*当前生效*' 'algo loaded'
    $origKex = Get-Value $win 'AlgoKex'
    Set-Value $win 'AlgoKex' 'bogus-algo-name'
    Invoke-Ctl $win 'AlgoSave'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    $algoWarn = Get-CtlText $win 'ManagementDialogBody'
    if ($algoWarn -notlike '*未知算法*' -or $algoWarn -notlike '*bogus-algo-name*') { throw "unknown algo warning dialog missing: $algoWarn" }
    Cancel-Dialog $win
    $prefsAfterCancel = Api 'Get' 'algo/prefs'
    if ($prefsAfterCancel.custom) { throw 'cancelled unknown algo save changed daemon prefs' }
    if ((Get-Value $win 'AlgoKex') -ne 'bogus-algo-name') { throw 'draft not kept after cancelled unknown save' }
    Set-Value $win 'AlgoKex' $origKex
    Snap (Join-Path $shots '04-algo-warning-context.png')
    Log 'PW22 F55 unknown algorithm: save opens explicit unknown-algo warning; cancel keeps draft and leaves daemon prefs unchanged'
    Select-Category '脱敏规则'
    Wait-Text $win 'RedactClipboardNote' '*redact/clipboard*' 'clipboard note'
    $note = Get-CtlText $win 'RedactClipboardNote'
    if ($note -notlike '*失败时不会写入剪贴板*') { throw "clipboard note: $note" }
    # W3R-15: global layout shortcut must not fire while modal settings is open
    $modeBefore = Get-CtlText $win 'ModeName'
    Send-Keys '^+2'
    Start-Sleep -Milliseconds 250
    $modeAfter = Get-CtlText $win 'ModeName'
    if ($modeAfter -ne $modeBefore) { throw "layout shortcut leaked behind settings overlay: $modeBefore -> $modeAfter" }
    Log "PW22/W3R-15 settings modal blocks Ctrl+Shift+2 layout shortcut (mode stays $modeAfter)"
    Close-Settings

    $script:step = 'PW21 containers'
    # ============================================================ PW21 Activity → Containers
    Open-Palette
    Palette-Go '容器'
    Wait-Ctl $win 'ContainerStatus' | Out-Null
    Wait-Until { $rt = Get-CtlText $win 'ContainerRuntimesText'; $rt -like '*Docker*' -and $rt -like '*wslc*' -and (Get-CtlText $win 'ContainerStatus') -notlike '*正在读取*' } 'containers loaded' 20
    $rtText = Get-CtlText $win 'ContainerRuntimesText'
    if ($rtText -notlike '*Docker*' -or $rtText -notlike '*wslc*') { throw "runtime matrix text: $rtText" }
    try { $containerItems = @(Ensure-Listed 'ContainerList' 1) }
    catch {
        Log "PW21 container list empty: status=[$(Get-CtlText $win 'ContainerStatus')] missing=[$(Get-CtlText $win 'ContainerMissingNote')] runtimes=[$(Get-CtlText $win 'ContainerRuntimesText')] api=[$((Api 'Get' 'containers?includeStopped=true' | ConvertTo-Json -Compress -Depth 4))]"
        throw
    }
    $apiContainers = @((Api 'Get' 'containers?includeStopped=true').containers)
    Log "PW21 containers: runtimes show Docker/wslc; UI list items=$($containerItems.Count) api(includeStopped)=$($apiContainers.Count)"
    if ($containerItems.Count -eq 0) { throw 'container list empty on a host with containers' }
    $firstName = ($containerItems[0].Current.Name -split ' · ')[0]
    Set-Value $win 'ContainerSearch' $firstName
    Wait-Until { $sc = Get-CtlText $win 'ContainerStatus'; $sc -like '*显示*' -or $sc -like '*个容器*' } 'container search filtered'
    $visible = @((Get-Ctl $win 'ContainerList').FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition))
    if ($visible.Count -eq 0 -or @($visible | Where-Object { $_.Current.Name -notlike "*$firstName*" }).Count -gt 0) { throw "container search did not filter: $($visible.Count)" }
    $containerItems[0].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 300
    $detail = Get-Value $win 'ContainerDetail'
    if ($detail -notlike '*PowerShell 命令*' -or $detail -notlike "*& '*" -or $detail -notlike '*exec*') { throw "container detail command: $detail" }
    Invoke-Ctl $win 'ContainerCopyExec'
    Wait-Text $win 'ContainerCopyNote' '*已复制*' 'container command copied'
    $clipCmd = Get-Clipboard -Raw
    if ($clipCmd -notlike "& '*" -or $clipCmd -notlike "* 'exec' *") { throw "clipboard exec command wrong: $clipCmd" }
    if ((Get-Ctl $win 'ContainerStartService').Current.IsEnabled) {
        Skip 'PW21 start-service confirmation: host reported a startable runtime; not started in this run'
    } else {
        Log "PW21 start-service disabled (no runtime reported installed+stopped); hint=[$((Get-CtlText $win 'ContainerStartHint'))]"
    }
    Snap (Join-Path $shots '05-containers.png')
    Set-Value $win 'ContainerSearch' ''
    Log "PW21 container discover/search/detail: first=[$firstName] detail shows generated command; copy put [$clipCmd] on clipboard without running anything"
    # palette tool jump: >containers_start_service copies name and opens containers
    Open-Palette
    Set-Value $win 'PaletteInput' '>containers_start_service'
    Start-Sleep -Milliseconds 350
    $toolItems = @((Get-Ctl $win 'PaletteResults').FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition))
    if ($toolItems.Count -ne 1) { throw "tool search count: $($toolItems.Count)" }
    if ($toolItems[0].Current.Name -like '*Keywords =*' -or $toolItems[0].Current.Name -notlike '*containers_start_service*') { throw "palette accessible name: $($toolItems[0].Current.Name)" }
    Send-Keys '{ENTER}'
    Start-Sleep -Milliseconds 500
    $toolClip = Get-Clipboard -Raw
    if ($toolClip -ne 'containers_start_service') { throw "tool clipboard: $toolClip" }
    $statusAfterTool = Get-CtlText $win 'PreviewStatus'
    if ($statusAfterTool -notlike '*containers_start_service*' -or $statusAfterTool -notlike '*已打开对应模块*') { throw "tool palette status: $statusAfterTool" }
    if ($null -eq (Get-Ctl $win 'ContainerList')) { throw 'tool jump did not open containers page' }
    Log "PW25/PW21 tool entry: accessible name is human readable, clipboard=[$toolClip], status=[$statusAfterTool]"

    $script:step = 'PW22 clipboard'
    # ============================================================ PW22 F23 clipboard redaction on real SSH terminal
    # Open a real terminal for p3b-a through the palette host entry.
    Open-Palette
    Set-Value $win 'PaletteInput' 'p3b-a'
    Start-Sleep -Milliseconds 350
    Send-Keys '{ENTER}'
    Wait-Until { (Get-CtlText $win 'Bytes') -eq '已收到远端输出' -or (Get-CtlText $win 'PreviewStatus') -like '*SSH*' } 'terminal connected' 20
    Wait-Until { (Get-CtlText $win 'FocusLabel') -like '*终端已聚焦*' } 'terminal focused' 10
    $inputBox = Wait-Ctl $win 'Input'
    $inputBox.SetFocus()
    Start-Sleep -Milliseconds 200
    $inputBox.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue('echo P3BCLIP-7788 MARKER')
    Send-Keys '{ENTER}'
    Start-Sleep -Milliseconds 1200
    # Select by dragging across the terminal pane, then invoke the toolbar copy button.
    $pane = Wait-Ctl $win 'TerminalPaneView1'
    $rect = $pane.Current.BoundingRectangle
    $sx = [int]($rect.X + 6); $sy = [int]($rect.Y + 6); $ex = [int]($rect.X + [Math]::Min($rect.Width - 8, 620)); $ey = [int]($rect.Y + [Math]::Min($rect.Height - 20, 220))
    [void][P3BProbe]::SetCursorPos($sx, $sy)
    [P3BProbe]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 80
    for ($i = 1; $i -le 12; $i++) {
        [void][P3BProbe]::SetCursorPos([int]($sx + ($ex - $sx) * $i / 12), [int]($sy + ($ey - $sy) * $i / 12))
        Start-Sleep -Milliseconds 30
    }
    [P3BProbe]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 250
    Set-Clipboard -Value 'P3B_PRESERVED_CLIPBOARD'
    Invoke-Ctl $win 'CopyButton'
    Wait-Until { (Get-CtlText $win 'Bytes') -like '*已复制选区*' -or (Get-CtlText $win 'Bytes') -like '*复制已取消*' } 'copy finished' 12
    $bytesAfterCopy = Get-CtlText $win 'Bytes'
    $clipAfterCopy = Get-Clipboard -Raw
    if ($clipAfterCopy -like '*P3BCLIP-7788*') { throw 'clipboard still contains the raw secret' }
    if ($clipAfterCopy -notlike '*[REDACTED:clip]*') { throw "clipboard missing redacted marker: [$clipAfterCopy] bytes=[$bytesAfterCopy]" }
    Log "PW22/F23 clipboard copy: Bytes=[$bytesAfterCopy]; clipboard redacted P3BCLIP marker -> [$([regex]::Match($clipAfterCopy,'\[REDACTED:[^\]]+\]').Value)]"
    # corrupt rules -> 500 -> clipboard must keep previous content and show failure
    $rulesBackup = Get-Content -Raw (Join-Path $cfg 'copy_redact_rules.json')
    Set-Content -LiteralPath (Join-Path $cfg 'copy_redact_rules.json') -Value '{broken' -Encoding utf8
    # re-select (selection was kept after copy? re-drag to be safe)
    [void][P3BProbe]::SetCursorPos($sx, $sy)
    [P3BProbe]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 80
    for ($i = 1; $i -le 8; $i++) {
        [void][P3BProbe]::SetCursorPos([int]($sx + ($ex - $sx) * $i / 8), [int]($sy + ($ey - $sy) * $i / 8))
        Start-Sleep -Milliseconds 25
    }
    [P3BProbe]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 200
    # The "original clipboard" to preserve is the redacted result from the successful copy above.
    # Avoiding an external Set-Clipboard here keeps the assertion independent of clipboard timing.
    $clipBeforeFailure = Get-Clipboard -Raw
    if ($clipBeforeFailure -notlike '*[REDACTED:clip]*') { throw "pre-failure clipboard baseline missing redaction: [$clipBeforeFailure]" }
    Invoke-Ctl $win 'CopyButton'
    Wait-Until { (Get-CtlText $win 'Bytes') -like '*复制已取消：脱敏失败*' } 'copy failed safely' 12
    $clipOnFailure = Get-Clipboard -Raw
    if ($clipOnFailure -ne $clipBeforeFailure) { throw "failure changed clipboard: before=[$clipBeforeFailure] after=[$clipOnFailure]" }
    Log "PW22/F23 clipboard failure path (corrupt rules -> 500): clipboard unchanged (kept previous redacted content); Bytes=[$(Get-CtlText $win 'Bytes')]"
    Set-Content -LiteralPath (Join-Path $cfg 'copy_redact_rules.json') -Value $rulesBackup -Encoding utf8
    Snap (Join-Path $shots '06-terminal-clipboard-redacted.png')
    Pass 'PW22/F23 real SSH terminal copy uses /redact/clipboard; failure preserves clipboard and reports explicitly'

    $script:step = 'W3R-01/08 approvals'
    # ============================================================ W3R-01 / W3R-08 approvals: dual same-host locate
    # The development template above replaced policy.toml. Set the dual-approval policy through
    # the daemon API so its policy cache is invalidated and policy.toml stays the single source.
    [void](Api 'Put' 'approval/policies' '[{"name":"P3B dual approval","hosts":["p3b-a"],"command_pattern":"*P3BDUAL*","requires_approval":true,"ttl_secs":120}]')
    $pendingFile = Join-Path $root 'pending-approvals.py'
    $pendingLog = Join-Path $root 'pending.log'
    @"
import json, sys, threading, time, urllib.request, urllib.error
base, token, out = sys.argv[1], sys.argv[2], sys.argv[3]
def log(msg):
    with open(out, "a", encoding="utf-8") as fh: fh.write(msg + "\n")
def fire(cmd):
    req = urllib.request.Request(base + "/exec", data=json.dumps({"host": "p3b-a", "command": cmd, "timeout_secs": 30}).encode(), method="POST",
        headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    try:
        r = urllib.request.urlopen(req, timeout=120)
        log(cmd + " -> " + str(r.status) + " " + r.read().decode("utf-8", "replace")[:300])
    except urllib.error.HTTPError as e:
        log(cmd + " -> HTTP " + str(e.code) + " " + e.read().decode("utf-8", "replace")[:300])
    except Exception as e:
        log(cmd + " -> ERR " + repr(e))
for cmd in ["echo P3BDUAL_ONE", "echo P3BDUAL_TWO"]:
    threading.Thread(target=fire, args=(cmd,), daemon=True).start()
time.sleep(300)
"@ | Set-Content -LiteralPath $pendingFile -Encoding utf8
    $pendingProc = Start-Process -FilePath 'python' -ArgumentList @("`"$pendingFile`"", $script:daemonBase, $script:token, "`"$pendingLog`"") -PassThru -WindowStyle Hidden
    $script:jobs += $pendingProc
    $approvals = $null
    for ($i = 0; $i -lt 80; $i++) {
        Start-Sleep -Milliseconds 250
        try {
            $snapApprovals = @(Api 'Get' 'approvals')
            $pendingList = @($snapApprovals | Where-Object { $_.status -eq 'pending' -and $_.host -eq 'p3b-a' -and $_.command -like '*P3BDUAL*' })
            if ($pendingList.Count -ge 2) { $approvals = $pendingList; break }
        } catch { }
    }
    if (!$approvals) {
        $plog = if (Test-Path $pendingLog) { Get-Content -Raw $pendingLog } else { '(no log)' }
        $policies = try { (Api 'Get' 'approval/policies' | ConvertTo-Json -Compress -Depth 6) } catch { $_.Exception.Message }
        throw "two P3BDUAL approvals were not created; pendingLog=[$plog] policies=[$policies]"
    }
    $aOne = $approvals | Where-Object { $_.command -like '*P3BDUAL_ONE*' } | Select-Object -First 1
    $aTwo = $approvals | Where-Object { $_.command -like '*P3BDUAL_TWO*' } | Select-Object -First 1
    Start-Sleep -Milliseconds 1800
    Open-Palette
    $approvalPaletteReady = $false
    for ($attempt = 0; $attempt -lt 10 -and !$approvalPaletteReady; $attempt++) {
        Set-Value $win 'PaletteInput' 'P3BDUAL_ONE'
        Start-Sleep -Milliseconds 350
        $paletteItems = @((Get-Ctl $win 'PaletteResults').FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition))
        if (@($paletteItems | Where-Object { $_.Current.Name -like '*定位待审批*' }).Count -ge 1) { $approvalPaletteReady = $true }
        else { Start-Sleep -Milliseconds 500 }
    }
    if (!$approvalPaletteReady) { throw 'palette never offered the pending approval entry (review snapshot did not include the new approvals)' }
    Send-Keys '{ENTER}'
    Wait-Until { $sb = Get-Ctl $win 'ApprovalFilter'; $sb -and $sb.Current.IsOffscreen -eq $false -and $sb.Current.BoundingRectangle.Width -gt 100 } 'approval sidebar visible (filter control on screen)' 12
    $filterEl = Wait-Ctl $win 'ApprovalFilter'
    $winRect = $win.Current.BoundingRectangle
    $sbRect = $filterEl.Current.BoundingRectangle
    if ($sbRect.Right -gt $winRect.Right + 2 -or $sbRect.Left -lt $winRect.Left - 2 -or $sbRect.Width -lt 100) {
        throw "approval filter outside window: filter=$sbRect win=$winRect"
    }
    $filterText = Get-Value $win 'ApprovalFilter'
    if ($filterText.Length -ne 0) { throw "approval filter unexpectedly set to [$filterText]" }
    try {
        Wait-Until {
            $cmdId = "Command-$($aOne.id.ToString())"
            $e = Get-Ctl $win $cmdId
            $e -and !$e.Current.IsOffscreen -and $e.Current.BoundingRectangle.Width -gt 30
        } 'located approval card visible in sidebar' 12
    } catch {
        $dump = @($win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { $_.Current.AutomationId -like 'Command-*' -or $_.Current.AutomationId -like 'Approval*' -or $_.Current.Name -like '*P3BDUAL*' -or $_.Current.Name -like '*待审批*' -or $_.Current.Name -like '*审批*' } |
            ForEach-Object { "$($_.Current.AutomationId)[$($_.Current.Name)] off=$($_.Current.IsOffscreen)" })
        $apiNow = @(Api-Array 'Get' 'approvals' | ForEach-Object { "$($_.id):$($_.status):$($_.command)" })
        Snap (Join-Path $shots 'debug-approval2.png')
        throw "approval target card not visible; want Command-$($aOne.id); UI=[$($dump -join ' || ')] api=[$($apiNow -join ' ; ')] filter=[$(Get-Value $win 'ApprovalFilter')] status=[$(Get-CtlText $win 'PreviewStatus')]"
    }
    $cmdEl = Get-Ctl $win "Command-$($aOne.id.ToString())"
    $cardOneRect = $cmdEl.Current.BoundingRectangle
    if ($cardOneRect.Right -gt $winRect.Right + 2 -or $cardOneRect.Left -lt $winRect.Left - 2 -or
        $cardOneRect.Top -lt $winRect.Top -or $cardOneRect.Bottom -gt $winRect.Bottom) {
        throw "located card outside window: card=$cardOneRect win=$winRect"
    }
    # The target must be the first approval card in document order; a second same-host card may sit
    # below the scroll viewport, which is fine as long as it comes after the target.
    $allCommands = @($win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.AutomationId -like 'Command-*' })
    $firstCardId = $allCommands[0].Current.AutomationId
    $approvalsAfter = @(Api-Array 'Get' 'approvals')
    $stillPending = @($approvalsAfter | Where-Object { $_.status -eq 'pending' -and $_.id -in @($aOne.id.ToString(), $aTwo.id.ToString()) }).Count
    if ($stillPending -ne 2) { throw 'locate unexpectedly decided an approval' }
    Snap (Join-Path $shots '07-approval-locate-970.png')
    $firstCmdName = ($cmdEl.Current.Name -replace '\s+', ' ')
    Log "W3R-01/08 locate approval: sidebar filter visible at ($([int]$sbRect.X),$([int]$sbRect.Y) $([int]$sbRect.Width)x$([int]$sbRect.Height)) within window $([int]$winRect.X),$([int]$winRect.Y) $([int]$winRect.Width)x$([int]$winRect.Height); filter empty; first UIA command card=$firstCardId [$firstCmdName] rect=$([int]$cardOneRect.X),$([int]$cardOneRect.Y) $([int]$cardOneRect.Width)x$([int]$cardOneRect.Height); two same-host approvals and both stay pending"
    if ($firstCardId -ne "Command-$($aOne.id.ToString())") { throw "target approval card is not ordered first: $firstCardId" }
    if ($firstCmdName -notlike '*P3BDUAL_ONE*') { throw "target card text mismatch: $firstCmdName" }

    # close approval sidebar and reset gate? leave approvals pending; their /exec threads wait (cleanup kills python).
    try { if ($pendingProc -and !$pendingProc.HasExited) { $pendingProc.Kill() } } catch { }

    # ============================================================ PW14 Playbooks preview binding
    $script:step = 'PW14 playbooks'
    Open-Palette
    Palette-Go '打开 Playbooks'
    $pbWin = Wait-AppWindow 'Playbooks' 12
    Wait-Until { $l = Get-Ctl $pbWin 'PlaybookList'; if ($l) { @($l.FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -like '*p3b-run*' }).Count -ge 1 } else { $false } } 'playbook listed'
    $pbItems = @((Get-Ctl $pbWin 'PlaybookList').FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition))
    ($pbItems | Where-Object { $_.Current.Name -like '*p3b-run*' } | Select-Object -First 1).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 400
    if ((Get-Value $pbWin 'PlaybookSteps') -notlike '*echo run-{{tag}}*') { throw 'playbook steps not loaded' }
    if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run enabled before any preview' }
    Set-Value $pbWin 'PlaybookParams' 'tag=A'
    Invoke-Ctl $pbWin 'PlaybookDryRun'
    Wait-Ctl $pbWin 'PlaybookResult' | Out-Null
    Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*echo run-A*' } 'dry run resolved' 12
    $binding = Get-Value $pbWin 'PlaybookBindingStatus'
    if ($binding -notlike '*预览已绑定*' -or $binding -notlike '*expected_playbook*') { throw "binding status: $binding" }
    if (!(Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run not enabled after bound preview' }
    # editing params invalidates preview
    Set-Value $pbWin 'PlaybookParams' 'tag=B'
    Start-Sleep -Milliseconds 250
    if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run still enabled after param change' }
    Set-Value $pbWin 'PlaybookParams' 'tag=A'
    Start-Sleep -Milliseconds 250
    Invoke-Ctl $pbWin 'PlaybookDryRun'
    Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*echo run-A*' } 'dry run again' 12
    Invoke-Ctl $pbWin 'PlaybookRun'
    Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*全部成功*' -or (Get-Value $pbWin 'PlaybookResult') -like '*存在失败*' } 'playbook run finished' 30
    $runResult1 = Get-Value $pbWin 'PlaybookResult'
    if ($runResult1 -notlike '*全部成功*') { throw "first playbook run failed: $runResult1" }
    $count1 = (& docker.exe exec $script:containerName /bin/sh -c 'wc -l < /tmp/p3b-runs.log' 2>$null | Out-String).Trim()
    if ($count1 -ne '1') { throw "run line count after first run: $count1" }
    if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run stayed enabled after a run without fresh preview' }
    Log "PW14 bound preview+run: resolved echo run-A, result success, remote log lines=$count1, Run disabled until re-preview; binding=[$binding]"
    # other client replaces definition with B, original window still holds A -> preview 409, no execution
    $modB = @{
        name = 'p3b-run'; description = 'P3B B'; steps = @(); tags = @('p3b')
        advanced_steps = @(@{ command = 'echo run-{{tag}}-B >> /tmp/p3b-runs.log'; description = 'B';
            params = @(@{ name = 'tag'; default = 'A'; required = $false }) })
    }
    $origA = @{
        name = 'p3b-run'; description = 'P3B A'; steps = @(); tags = @('p3b')
        advanced_steps = @(@{ command = 'echo run-{{tag}} >> /tmp/p3b-runs.log'; description = 'append once';
            params = @(@{ name = 'tag'; default = 'A'; required = $false }) })
    }
    [void](Api 'Post' 'playbooks' $modB)
    Set-Value $pbWin 'PlaybookParams' 'tag=A'
    Invoke-Ctl $pbWin 'PlaybookDryRun'
    Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*409*' -and (Get-Value $pbWin 'PlaybookResult') -like '*已重新加载*' } 'dry run 409 conflict' 12
    Start-Sleep -Milliseconds 500
    $countAfter409 = (& docker.exe exec $script:containerName /bin/sh -c 'wc -l < /tmp/p3b-runs.log' 2>$null | Out-String).Trim()
    if ($countAfter409 -ne '1') { throw "409 preview executed something: $countAfter409" }
    if ((Get-Value $pbWin 'PlaybookDescription') -ne 'P3B B') { throw "window did not reload latest definition B: $(Get-Value $pbWin 'PlaybookDescription')" }
    if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run enabled after 409' }
    Log "PW14 other-client replace: original window preview got 409, zero execution (lines=$countAfter409), reloaded B into editor"
    [void](Api 'Post' 'playbooks' $origA)
    # window holds B now; restore A externally -> preview with B gets 409 -> reload A
    Invoke-Ctl $pbWin 'PlaybookDryRun'
    Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*409*' } 'dry run 409 after restore' 12
    Start-Sleep -Milliseconds 500
    if ((Get-Value $pbWin 'PlaybookDescription') -ne 'P3B A') { throw "window did not reload restored A: $(Get-Value $pbWin 'PlaybookDescription')" }
    Invoke-Ctl $pbWin 'PlaybookDryRun'
    Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*echo run-A*' -and (Get-Value $pbWin 'PlaybookResult') -notlike '*409*' } 'dry run restored A' 12
    Snap (Join-Path $shots '08-playbooks-bound-preview.png')
    Invoke-Ctl $pbWin 'PlaybookRun'
    Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*全部成功*' } 'playbook run restored A' 30
    $count2 = (& docker.exe exec $script:containerName /bin/sh -c 'wc -l < /tmp/p3b-runs.log' 2>$null | Out-String).Trim()
    if ($count2 -ne '2') { throw "run line count after restored A run: $count2 (expected 2)" }
    Log "PW14 restore/confirm: after reload B -> A and fresh preview, confirmed A ran exactly once more (lines 1 -> $count2); total 409 attempts executed 0"
    try { $pbWin.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close() } catch { }
    Start-Sleep -Milliseconds 600

    $script:step = 'PW12 MCP integration'
    # ============================================================ PW12 MCP integration (CodeBuddy isolated)
    Open-Palette
    Palette-Go 'Agent 集成'
    Wait-Until { $l = Get-Ctl $win 'AgentMcpList'; if ($l) { @($l.FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition) | Where-Object { $_.Current.Name -like '*CodeBuddy*' }).Count -eq 1 } else { $false } } 'codebuddy listed' 15
    $mcpItems = @((Get-Ctl $win 'AgentMcpList').FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition))
    for ($attempt = 0; $attempt -lt 2; $attempt++) {
        if (Select-CodeBuddy) { break }
        try { Invoke-Ctl $win 'ManagementRefresh' } catch { }
        Start-Sleep -Milliseconds 500
    }
    $recommendedText = Get-CtlText $win 'AgentMcpRecommended'
    if ($recommendedText -notlike '*recommended_command*' -or $recommendedText -notlike '*agent2ssh-mcp.exe*') { throw "recommended text: [$recommendedText] detail=[$(Get-CtlText $win 'AgentMcpDetail')] status=[$(Get-CtlText $win 'AgentStatus')]" }
    if ($recommendedText -match 'BINDING|secret|token=') { throw "registration text leaks secret material: $recommendedText" }
    if ($recommendedText -notlike '*integrate add*') { throw "registration command missing: $recommendedText" }
    Invoke-Ctl $win 'AgentMcpCopyCommand'
    Wait-Until { (Get-CtlText $win 'AgentStatus') -like '*已复制*注册命令*' } 'copy registration command' 10
    $regClip = Get-Clipboard -Raw
    if ($regClip -notlike "*tools\agent2ssh.exe' integrate add 'codebuddy'") { throw "registration command clipboard: $regClip" }
    Log "PW12 registration command: recommended_command shown as MCP program path; clipboard=[$regClip]; no secrets"
    # configure via UI with existing keepme service
    Invoke-Ctl $win 'AgentMcpInstall'
    Wait-Ctl $win 'ManagementDialogMessage' | Out-Null
    Submit-Dialog $win
    Wait-Until { (Get-CtlText $win 'AgentStatus') -like '*已配置 CodeBuddy*' } 'mcp configured' 15
    $cbAfter = Get-Content -Raw $cbConfig
    if ($cbAfter -notlike '*agent2ssh*' -or $cbAfter -notlike '*keepme*') { throw "configured mcp.json missing entries: $cbAfter" }
    # add another service after install (the known backup-restore caveat)
    $cbObj = $cbAfter | ConvertFrom-Json
    $cbObj.mcpServers | Add-Member -NotePropertyName 'later' -NotePropertyValue ([pscustomobject]@{ command = 'echo'; args = @('later') }) -Force
    ($cbObj | ConvertTo-Json -Depth 10) | Set-Content -LiteralPath $cbConfig -Encoding utf8
    # refresh list in UI
    Invoke-Ctl $win 'ManagementRefresh'
    Start-Sleep -Milliseconds 600
    if (!(Select-CodeBuddy)) { throw 'codebuddy not selectable after refresh (remove)' }
    Wait-Until { (Get-Ctl $win 'AgentMcpRemove').Current.IsEnabled } 'AgentMcpRemove enabled' 8
    Invoke-Ctl $win 'AgentMcpRemove'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    $removeBody = Get-CtlText $win 'ManagementDialogBody'
    if ($removeBody -notlike '*原始备份*' -or $removeBody -notlike '*覆盖丢失*' -or $removeBody -notlike '*不是合并式移除*') { throw "remove backup warning wording: $removeBody" }
    Cancel-Dialog $win
    $cbAfterCancel = Get-Content -Raw $cbConfig
    if ($cbAfterCancel -notlike '*agent2ssh*' -or $cbAfterCancel -notlike '*later*') { throw 'remove cancel changed config' }
    Invoke-Ctl $win 'AgentMcpRemove'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    Submit-Dialog $win
    Wait-Until { (Get-CtlText $win 'AgentStatus') -like '*已移除 CodeBuddy*' } 'mcp removed' 15
    $cbRemoved = Get-Content -Raw $cbConfig
    if ($cbRemoved -notlike '*keepme*' -or $cbRemoved -like '*agent2ssh*' -or $cbRemoved -like '*later*') { throw "uninstall did not restore pre-install bytes: $cbRemoved" }
    Log 'PW12 existing-file case: remove dialog now states backup restore overwrites later-added services; cancel zero write; confirmed uninstall restored original bytes (keepme remains, later/agent2ssh gone)'
    # absent-file origin: delete config, configure, API rebind, remove via UI -> entry removed, not restored
    Remove-Item -LiteralPath $cbConfig -Force -ErrorAction SilentlyContinue
    $cbAbsent = Join-Path $codebuddy '.mcp.json'
    Remove-Item -LiteralPath $cbAbsent -Force -ErrorAction SilentlyContinue
    Invoke-Ctl $win 'ManagementRefresh'
    Start-Sleep -Milliseconds 600
    if (!(Select-CodeBuddy)) { throw 'codebuddy not selectable after file removal' }
    Wait-Until { (Get-Ctl $win 'AgentMcpInstall').Current.IsEnabled } 'AgentMcpInstall enabled (absent)' 8
    Invoke-Ctl $win 'AgentMcpInstall'
    Wait-Ctl $win 'ManagementDialogMessage' | Out-Null
    Submit-Dialog $win
    Wait-Until { (Get-CtlText $win 'AgentStatus') -like '*已配置 CodeBuddy*' } 'mcp absent configured' 15
    # When no CodeBuddy config exists the daemon picks the first candidate: .mcp.json.
    if (!(Test-Path -LiteralPath $cbAbsent)) { throw "configure did not create .mcp.json (mcp.json exists=$(Test-Path -LiteralPath $cbConfig); dir=[$((Get-ChildItem $codebuddy -Force | ForEach-Object { $_.Name }) -join ',')])" }
    [void](Api 'Post' 'integrations/mcp/codebuddy' @{ action = 'rebind' })
    Invoke-Ctl $win 'ManagementRefresh'
    Start-Sleep -Milliseconds 600
    if (!(Select-CodeBuddy)) { throw 'codebuddy not selectable after rebind' }
    Wait-Until { (Get-Ctl $win 'AgentMcpRemove').Current.IsEnabled } 'AgentMcpRemove enabled after rebind' 8
    Invoke-Ctl $win 'AgentMcpRemove'
    Wait-Ctl $win 'ManagementDialogBody' | Out-Null
    $removeAbsent = Get-CtlText $win 'ManagementDialogBody'
    if ($removeAbsent -notlike '*不存在*' -or $removeAbsent -notlike '*只移除 agent2ssh*') { throw "absent-origin remove wording: $removeAbsent" }
    Submit-Dialog $win
    Wait-Until { (Get-CtlText $win 'AgentStatus') -like '*已移除 CodeBuddy*' } 'mcp absent removed' 15
    $existsAfter = Test-Path -LiteralPath $cbAbsent
    if ($existsAfter -and ((Get-Content -Raw $cbAbsent) -like '*agent2ssh*')) { throw 'uninstall after rebind restored agent2ssh entry (backend gap regressed)' }
    Log "PW12 absent-file case: configure created .mcp.json -> rebind -> uninstall removed the entry (file exists=$existsAfter; mcp.json exists=$(Test-Path -LiteralPath $cbConfig); no own entry restored)"
    Snap (Join-Path $shots '09-agent-integration.png')
    Pass 'PW12 registration command, recommended_command, backup warning, existing & absent origin configure/rebind/uninstall verified'
    # close settings overlay if open
    Close-Settings

    if ($script:distractorInstance) {
        $script:step = 'distractor unchanged check'
        $d = $script:distractorInstance
        $d.Process.Refresh()
        if ($d.Process.HasExited) { throw 'distractor instance exited during the run' }
        $distTop = @()
        foreach ($top in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) {
            try { if ($top.Current.ProcessId -eq $d.Process.Id) { $distTop += $top } } catch { }
        }
        $distMainNow = $distTop | Where-Object { [IntPtr]$_.Current.NativeWindowHandle -eq $d.Hwnd } | Select-Object -First 1
        $distPbNow = $distTop | Where-Object { [IntPtr]$_.Current.NativeWindowHandle -eq $d.PlaybooksHwnd } | Select-Object -First 1
        if (!$distMainNow) { throw "distractor main window (hwnd=$($d.Hwnd)) disappeared during the run; owned=[$(@($distTop | ForEach-Object { "$($_.Current.Name)[$($_.Current.NativeWindowHandle)]" }) -join ', ')]" }
        if (!$distPbNow) { throw "distractor Playbooks window (hwnd=$($d.PlaybooksHwnd)) disappeared during the run; owned=[$(@($distTop | ForEach-Object { "$($_.Current.Name)[$($_.Current.NativeWindowHandle)]" }) -join ', ')]" }
        $nowState = @{
            MainTitle = $distMainNow.Current.Name
            PbDesc = Get-Value $distPbNow 'PlaybookDescription'
            PbResult = Get-Value $distPbNow 'PlaybookResult'
            PbSteps = Get-Value $distPbNow 'PlaybookSteps'
            PbListCount = @((Get-Ctl $distPbNow 'PlaybookList').FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition)).Count
        }
        foreach ($key in 'MainTitle','PbDesc','PbResult','PbSteps','PbListCount') {
            if ("$($nowState[$key])" -ne "$($d.State[$key])") { throw "distractor changed ${key}: [$($d.State[$key])] -> [$($nowState[$key])]" }
        }
        Log "distractor unchanged: pid=$($d.Process.Id) mainHwnd=$($d.Hwnd) playbooksHwnd=$($d.PlaybooksHwnd) windows=$($distTop.Count) title=[$($nowState.MainTitle)] desc=[$($nowState.PbDesc)] result=[$($nowState.PbResult)] listCount=$($nowState.PbListCount)"
    }
    Log "P3B PASSED=$($script:passed) SKIPPED=$($script:skipped)"
    $result = 0
}
catch {
    Log "FAILED step=$($script:step): $($_.Exception.Message)"
    Log $_.ScriptStackTrace
    Log ("window ownership: " + (Get-WindowDiagnostics))
    $result = 1
}
finally {
    $cleanup = @()
    if ($script:distractorInstance -and $script:distractorInstance.Process) {
        $dp = $script:distractorInstance.Process
        try { if (Stop-ProcessTree $dp) { $dp.WaitForExit(3000) | Out-Null; $cleanup += "distractor pid=$($dp.Id)" } } catch { }
    }
    if ($script:app -and $script:app.Process) {
        $tp = $script:app.Process
        try { if (Stop-ProcessTree $tp) { $tp.WaitForExit(3000) | Out-Null; $cleanup += "target pid=$($tp.Id)" } } catch { }
    }
    foreach ($job in $script:jobs) {
        try { if (Stop-ProcessTree $job) { $cleanup += "job pid=$($job.Id)" } } catch { }
    }
    try { if ($script:dav -and (Stop-ProcessTree $script:dav)) { $cleanup += "dav pid=$($script:dav.Id)" } } catch { }
    try { & docker.exe rm -f $script:containerName 2>$null | Out-Null } catch { }
    if ($cleanup.Count -gt 0) { Log "cleanup (only processes started by this run): $($cleanup -join ', ')" }
    if ($script:daemonStarted) {
        try {
            $sp = Start-Process -FilePath $cli -ArgumentList @('daemon', 'stop') -WindowStyle Hidden -PassThru
            if (-not $sp.WaitForExit(8000)) { try { $sp.Kill() } catch { } }
        } catch { }
        Start-Sleep -Milliseconds 500
    }
    $logPath = Join-Path $outDir 'review-p3b.log'
    $script:lines | Set-Content -LiteralPath $logPath -Encoding utf8
    Write-Host "P3B log: $logPath"
    foreach ($file in Get-ChildItem -LiteralPath $root -File -Recurse -ErrorAction SilentlyContinue) {
        try { if ($file.IsReadOnly) { $file.IsReadOnly = $false } } catch { }
    }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
exit $result
