#requires -Version 7.3
<#
  P3 batch 2 rectification regressions (2026-12-22):
    - Settings global reachability (PageMenu mouse + Ctrl+,) across layouts
    - Management pivot tail reachability at the default 970x690 window
    - O1 playbook 409 reload/notice/stale-reply/deleted/reload-fail/lost-run checks
    - O3 management dialog waiting feedback / stop-wait / timeout / double click /
      instance switch / read-back failure for import, WebDAV upload and restore
    - V3 old-daemon downgrade, V5 clipboard race, V6 413/limits where feasible

  Fully isolated: throwaway daemon config dirs, loopback daemon + fault proxy,
  loopback WebDAV fixture, throwaway OpenSSH container, temp layout/APPDATA.
  Never touches the operator's real config, keys, containers or services.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [string[]]$Only = @(),
    [string]$OldDaemonPackage = 'D:\vibercodeing\agent2ssh\apps\windows\artifacts\P3 build 20261221-3'
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$OutputEncoding = [System.Text.UTF8Encoding]::new()
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing,System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class P3CProbe {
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
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int z, uint flags);
}
'@
[void][P3CProbe]::SetProcessDpiAwarenessContext(-4)

$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
$script:lines = [System.Collections.Generic.List[string]]::new()
$script:skipped = 0
$script:passed = 0
function Log([string]$m) { $script:lines.Add($m); Write-Host $m }
function Pass([string]$m) { $script:passed++; Log "PASS $m" }
function Skip([string]$m) { $script:skipped++; Log "SKIP $m" }
function Want([string]$name) { return ($Only.Count -eq 0) -or ($Only -contains 'All') -or ($Only -contains $name) }

$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
if (!$OutputDirectory) { $OutputDirectory = Join-Path $pkg "..\P3C shots-$ts" }
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
$shots = Join-Path $outDir 'shots'
[void](New-Item -ItemType Directory -Force -Path $shots)
$root = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-P3C-').FullName
$cfg = Join-Path $root 'cfg'; $cfg2 = Join-Path $root 'cfg2'; $layout = Join-Path $root 'layout'
$codebuddy = Join-Path $root 'codebuddy'; $appdata = Join-Path $root 'appdata'
New-Item -ItemType Directory -Force -Path $cfg, $cfg2, $layout, $codebuddy, $appdata | Out-Null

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
function Get-AppTopWindows {
    $wanted = if ($script:app -and $script:app.Process) { $script:app.Process.Id } else { -1 }
    $list = @()
    if ($wanted -le 0) { return $list }
    foreach ($top in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) {
        try { if ($top.Current.ProcessId -eq $wanted) { $list += $top } } catch { }
    }
    return $list
}
function Get-ForegroundLabel {
    try {
        $fg = [P3CProbe]::GetForegroundWindow()
        if ($fg -eq [IntPtr]::Zero) { return '<none>' }
        try {
            $el = [System.Windows.Automation.AutomationElement]::FromHandle($fg)
            return "$($el.Current.Name)[pid=$($el.Current.ProcessId) hwnd=$fg]"
        } catch { return "hwnd=$fg" }
    } catch { return '?' }
}
function Test-AppForeground {
    $fg = [P3CProbe]::GetForegroundWindow()
    if ($fg -eq $script:hw) { return $true }
    if ($fg -eq [IntPtr]::Zero) { return $false }
    $appPid = if ($script:app -and $script:app.Process) { $script:app.Process.Id } else { -1 }
    if ($appPid -le 0) { return $false }
    try {
        $el = [System.Windows.Automation.AutomationElement]::FromHandle($fg)
        return $el.Current.ProcessId -eq $appPid
    } catch { return $false }
}
function Get-WindowDiagnostics {
    $targetPid = if ($script:app -and $script:app.Process) { $script:app.Process.Id } else { -1 }
    $owned = @(Get-AppTopWindows | ForEach-Object {
        try { "$($_.Current.Name)[$($_.Current.ClassName)]@$($_.Current.BoundingRectangle)" } catch { '<stale>' }
    })
    return "targetPid=$targetPid targetHwnd=$($script:hw) fg=$(Get-ForegroundLabel) owned=[$($owned -join ' || ')]"
}
# Visible, enabled desktop element owned by this run's app process (flyouts, pickers, menu items).
function Get-AppDesktopElement([string]$Id, [int]$Seconds = 4) {
    $appPid = if ($script:app -and $script:app.Process) { $script:app.Process.Id } else { -1 }
    if ($appPid -le 0) { return $null }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    do {
        foreach ($top in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) {
            try {
                if ($top.Current.ProcessId -ne $appPid) { continue }
                $c = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
                $found = $top.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $c)
                if ($found -and $found.Current.IsEnabled -and !$found.Current.IsOffscreen) {
                    $r = $found.Current.BoundingRectangle
                    if ($r.Width -ge 5 -and $r.Height -ge 5) { return $found }
                }
            } catch [System.Windows.Automation.ElementNotAvailableException] { }
            catch [System.Windows.Automation.ElementNotEnabledException] { }
        }
        Start-Sleep -Milliseconds 80
    } while ($sw.Elapsed.TotalSeconds -lt $Seconds)
    return $null
}
function Get-DesktopId([string]$Id) {
    return Get-AppDesktopElement $Id 0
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
    throw "secret field $Id has no ValuePattern"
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
function Focus-Window([IntPtr]$Handle) {
    if ($Handle -eq [IntPtr]::Zero) { $Handle = $script:hw }
    if ($Handle -eq [IntPtr]::Zero) { return }
    $fg = [P3CProbe]::GetForegroundWindow()
    if ($fg -eq $Handle) { return }
    # SetForegroundWindow only works for the foreground thread, so borrow the foreground
    # thread's input queue before asking for focus; otherwise the keystrokes of a shortcut
    # go to whatever window happens to be in front.
    $fgThread = [P3CProbe]::GetWindowThreadProcessId($fg, [IntPtr]::Zero)
    $mine = [P3CProbe]::GetCurrentThreadId()
    [void][P3CProbe]::AttachThreadInput($mine, $fgThread, $true)
    try {
        [void][P3CProbe]::BringWindowToTop($Handle)
        [void][P3CProbe]::SetForegroundWindow($Handle)
    } finally {
        [void][P3CProbe]::AttachThreadInput($mine, $fgThread, $false)
    }
    Start-Sleep -Milliseconds 150
    if ([P3CProbe]::GetForegroundWindow() -ne $Handle) {
        # Last resort: a real click on the window's own chrome puts the keyboard in it.
        $rect = [System.Windows.Automation.AutomationElement]::FromHandle($Handle).Current.BoundingRectangle
        if (-not [double]::IsInfinity($rect.X)) {
            [void][P3CProbe]::SetCursorPos([int]($rect.X + $rect.Width / 2), [int]($rect.Y + 12))
            Start-Sleep -Milliseconds 80
            [P3CProbe]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 60
            [P3CProbe]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 200
        }
    }
}
function Focus-App { Focus-Window $script:hw }
function Click-Rect-NoFocus($rect) {
    if ($rect.Width -lt 2 -or $rect.Height -lt 2) { throw "cannot click empty rect $rect" }
    $x = [int]($rect.X + $rect.Width / 2); $y = [int]($rect.Y + $rect.Height / 2)
    [void][P3CProbe]::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds 80
    [P3CProbe]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 60
    [P3CProbe]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 280
}
function Click-PopupRect($rect) {
    if ($rect.Width -lt 2 -or $rect.Height -lt 2) { throw "cannot click empty rect $rect" }
    $x = [int]($rect.X + $rect.Width / 2); $y = [int]($rect.Y + $rect.Height / 2)
    [void][P3CProbe]::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds 160
    [void][P3CProbe]::SetCursorPos($x + 1, $y)
    Start-Sleep -Milliseconds 60
    [void][P3CProbe]::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds 120
    [P3CProbe]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 80
    [P3CProbe]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
    Start-Sleep -Milliseconds 450
}
function Click-Rect($rect) {
    Focus-App
    Click-Rect-NoFocus $rect
}
function Click-Ctl($window, [string]$Id, [int]$Seconds = 12) {
    $e = Wait-Ctl $window $Id $Seconds
    if (!$e.Current.IsEnabled) { throw "control disabled: $Id" }
    Click-Rect $e.Current.BoundingRectangle
}
function Set-Check($window, [string]$Id, [bool]$On) {
    $e = Wait-Ctl $window $Id
    $tp = $e.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern)
    $isOn = $tp.Current.ToggleState -eq 'On'
    if ($isOn -ne $On) { $tp.Toggle(); Start-Sleep -Milliseconds 150 }
}
function Send-Keys([string]$Keys) {
    Focus-App
    Start-Sleep -Milliseconds 120
    [System.Windows.Forms.SendKeys]::SendWait($Keys)
    Start-Sleep -Milliseconds 260
}
function Snap($Path) {
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        try {
            $frame = $script:app.Window.Current.BoundingRectangle
            if ($frame.Width -lt 100 -or $frame.Height -lt 100) { throw "window rect unavailable: $frame" }
            $inset = [int][Math]::Ceiling(9 * [P3CProbe]::GetDpiForWindow($script:hw) / 96.0)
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
            Focus-App
            Start-Sleep -Milliseconds 400
        }
    }
}
function Api-Raw([string]$Method, [string]$Route, $Body = $null) {
    $p = @{ Uri = "$($script:daemonBase)/$Route"; Method = $Method; NoProxy = $true; TimeoutSec = 60; SkipHttpErrorCheck = $true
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
function Proxy-Call([hashtable]$Payload) {
    $json = $Payload | ConvertTo-Json -Depth 12 -Compress
    Invoke-RestMethod "$proxyCtrl/$($Payload.op)" -Method Post -NoProxy -TimeoutSec 5 `
        -ContentType 'application/json' -Body $json
}
function Proxy-Set([hashtable]$Rules) { [void](Proxy-Call @{ op = 'set'; rules = $Rules }) }
function Proxy-Clear { [void](Proxy-Call @{ op = 'clear' }) }
function Proxy-Reset { [void](Proxy-Call @{ op = 'reset'; rules = $true }) }
function Proxy-Stats { (Invoke-RestMethod "$proxyCtrl/stats" -NoProxy -TimeoutSec 5).requests }
function Proxy-Count([string]$Path, [string]$Method = '') {
    @(Proxy-Stats | Where-Object { $_.path -eq $Path -and ($Method -eq '' -or $_.method -eq $Method) }).Count
}
function Open-Settings([string]$Category = 'config') {
    $overlay = Get-Ctl $script:app.Window 'SettingsOverlay'
    if (!$overlay -or $overlay.Current.IsOffscreen -or $overlay.Current.BoundingRectangle.Width -lt 100) {
        Send-Keys '^,'
        try { Wait-Until { $o = Get-Ctl $script:app.Window 'SettingsOverlay'; $o -and !$o.Current.IsOffscreen -and $o.Current.BoundingRectangle.Width -gt 100 } 'settings overlay via Ctrl+,' 3 }
        catch {
            # Keyboard focus can be lost if the desktop foreground changed during startup;
            # the visible menu remains a real fallback path.
            Open-SettingsViaPageMenu
        }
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
                $fresh = Get-Ctl $script:app.Window 'SettingsCategories'
                $now = if ($fresh) { $fresh.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond) } else { $null }
                if ($now -and $now.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected) { return }
            }
        } catch [System.Windows.Automation.ElementNotAvailableException] { $last = $_.Exception.Message }
        catch [System.Windows.Automation.ElementNotEnabledException] { $last = $_.Exception.Message }
        Start-Sleep -Milliseconds 150
    }
    throw "TIMEOUT [$($script:step)]: settings category '$Title' not selectable in '$(Get-WindowLabel $script:app.Window)' lastError=$last"
}
function Close-Settings {
    if (Get-Ctl $script:app.Window 'SettingsClose') { Invoke-Ctl $script:app.Window 'SettingsClose'; Start-Sleep -Milliseconds 300 }
}
function Open-Palette {
    Focus-App
    Send-Keys '^+p'
    try {
        Wait-Ctl $script:app.Window 'PaletteInput' | Out-Null
        Wait-Until { (Get-Ctl $script:app.Window 'PaletteInput').Current.IsOffscreen -eq $false } 'palette visible'
    } catch {
        $fg = [P3CProbe]::GetForegroundWindow()
        $exited = $false
        try { $exited = $script:app.Process.HasExited } catch { }
        $tops = @([System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition) |
            ForEach-Object {
                $r = $_.Current.BoundingRectangle
                $geom = if ([double]::IsInfinity($r.X) -or [double]::IsInfinity($r.Y) -or [double]::IsInfinity($r.Width)) { 'off-screen' } else { "$([int]$r.X),$([int]$r.Y) $([int]$r.Width)x$([int]$r.Height)" }
                "$($_.Current.Name)[$($_.Current.ClassName)]@$geom"
            })
        Log "palette open failed: appExited=$exited fg=$fg appHwnd=$($script:hw) tops=$($tops -join ' || ')"
        throw
    }
    Start-Sleep -Milliseconds 250
}
function Palette-Go([string]$Query) {
    Set-Value $script:app.Window 'PaletteInput' $Query
    Start-Sleep -Milliseconds 300
    Send-Keys '{ENTER}'
    Start-Sleep -Milliseconds 450
}
function Settings-Visible {
    $o = Get-Ctl $script:app.Window 'SettingsOverlay'
    return ($o -and !$o.Current.IsOffscreen -and $o.Current.BoundingRectangle.Width -gt 100)
}
function Wait-SettingsVisible([string]$Case) {
    Wait-Until { Settings-Visible } $Case 8
}
function Open-SettingsViaPageMenu {
    if (Settings-Visible) { return }
    for ($menuAttempt = 1; $menuAttempt -le 3; $menuAttempt++) {
        if (!(Test-AppForeground)) { Focus-App }
        Wait-Until {
            $p = Get-Ctl $script:app.Window 'PageMenu'
            $p -and !$p.Current.IsOffscreen -and $p.Current.BoundingRectangle.Width -ge 5 -and $p.Current.BoundingRectangle.Height -ge 5
        } 'PageMenu visible' 4
        $pm = Wait-Ctl $script:app.Window 'PageMenu'
        $pmRect = $pm.Current.BoundingRectangle
        Log "PageMenu rect=$([int]$pmRect.Width)x$([int]$pmRect.Height) at $([int]$pmRect.X),$([int]$pmRect.Y) off=$($pm.Current.IsOffscreen) attempt=$menuAttempt"
        Click-Rect-NoFocus $pmRect
        # Wait for the flyout item owned by this app process, then wait until its rect is stable
        # so a rebuilding flyout never gets clicked at a stale coordinate.
        $item = Get-AppDesktopElement 'MenuSettings' 4
        if (!$item) {
            Log "menu not found after PageMenu click: fg=$(Get-ForegroundLabel) hwnd=$($script:hw) mouse=$([int]($pmRect.X + $pmRect.Width/2)),$([int]($pmRect.Y + $pmRect.Height/2))"
            continue
        }
        $stable = $null; $prev = $null
        for ($s = 0; $s -lt 20; $s++) {
            $cur = Get-AppDesktopElement 'MenuSettings' 0
            if (!$cur) { $prev = $null; Start-Sleep -Milliseconds 80; continue }
            $r = $cur.Current.BoundingRectangle
            $key = "$([int]$r.X),$([int]$r.Y),$([int]$r.Width),$([int]$r.Height)"
            if ($prev -eq $key -and $r.Width -ge 5 -and $r.Height -ge 5) { $stable = $r; break }
            $prev = $key
            Start-Sleep -Milliseconds 80
        }
        if (!$stable) { Log 'MenuSettings rect did not stabilize; reopening PageMenu'; continue }
        Log "MenuSettings rect=$([int]$stable.Width)x$([int]$stable.Height) at $([int]$stable.X),$([int]$stable.Y)"
        if (!(Test-AppForeground)) { Log "foreground changed before MenuSettings click: fg=$(Get-ForegroundLabel); reopening PageMenu"; continue }
        # Click the flyout item without re-focusing the main window: SetForegroundWindow on the
        # owner closes an open flyout before the mouse click lands. Re-locate the item before each
        # click; a popup that only takes activation on the first click gets a second real click.
        for ($clickTry = 1; $clickTry -le 2; $clickTry++) {
            $cur = Get-AppDesktopElement 'MenuSettings' 0
            if (!$cur) { break }
            $r = $cur.Current.BoundingRectangle
            if ($r.Width -lt 5 -or $r.Height -lt 5) { break }
            Click-PopupRect $r
            Start-Sleep -Milliseconds 200
            if (Settings-Visible) { return }
            Log "MenuSettings click $clickTry did not open settings (attempt $menuAttempt, fg=$(Get-ForegroundLabel))"
        }
        $ov = Get-Ctl $script:app.Window 'SettingsOverlay'
        $ovInfo = if ($ov) { try { "off=$($ov.Current.IsOffscreen) rect=$($ov.Current.BoundingRectangle)" } catch { '<stale>' } } else { '<none>' }
        Log "PageMenu -> MenuSettings click did not open settings (attempt $menuAttempt, fg=$(Get-ForegroundLabel), overlay=$ovInfo)"
        if ($menuAttempt -eq 1) { Snap (Join-Path $shots 'debug-settings-menu.png') }
    }
    Wait-SettingsVisible 'settings overlay via PageMenu'
}
function Get-PivotTabs {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $last = $null
    do {
        try {
            $pivot = Get-Ctl $script:app.Window 'ManagementTabs'
            if ($pivot) {
                $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty,
                    [System.Windows.Automation.ControlType]::TabItem)
                $tabs = @($pivot.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond))
                if ($tabs.Count -gt 0) { return $tabs }
            }
        } catch [System.Windows.Automation.ElementNotAvailableException] { $last = $_.Exception.Message }
        catch [System.Windows.Automation.ElementNotEnabledException] { $last = $_.Exception.Message }
        Start-Sleep -Milliseconds 80
    } while ($sw.Elapsed.TotalSeconds -lt 8)
    throw "TIMEOUT [$($script:step)]: ManagementTabs tab items not available after 8s$(if ($last) { " lastError=$last" })"
}
function Get-DesktopListItem([string]$Name) {
    $appPid = if ($script:app -and $script:app.Process) { $script:app.Process.Id } else { -1 }
    if ($appPid -le 0) { return $null }
    $cond = [System.Windows.Automation.AndCondition]::new(
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty,
            [System.Windows.Automation.ControlType]::ListItem),
        [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::NameProperty, $Name))
    foreach ($top in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)) {
        try {
            if ($top.Current.ProcessId -ne $appPid) { continue }
            $found = $top.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $cond)
            if ($found -and !$found.Current.IsOffscreen -and $found.Current.BoundingRectangle.Width -ge 5) { return $found }
        } catch [System.Windows.Automation.ElementNotAvailableException] { }
    }
    return $null
}
function Select-PickerSection([string]$Name) {
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        if (!(Test-AppForeground)) { Focus-App }
        $picker = Wait-Ctl $script:app.Window 'ManagementSectionPicker'
        Click-Rect-NoFocus $picker.Current.BoundingRectangle
        $item = $null
        Wait-Until { $script:pickItem = Get-DesktopListItem $Name; $null -ne $script:pickItem } "picker item $Name" 4
        $r = $script:pickItem.Current.BoundingRectangle
        Click-PopupRect $r
        Start-Sleep -Milliseconds 250
        if ($null -eq (Get-DesktopListItem $Name)) { return }
        Log "picker item $Name still visible after click (attempt $attempt); reopening picker"
    }
}
function Get-TabByName([string]$Name) {
    return (Get-PivotTabs | Where-Object { $_.Current.Name -eq $Name } | Select-Object -First 1)
}
function Wait-WindowByName([string]$Name, [int]$Seconds = 12) {
    $wanted = if ($script:app -and $script:app.Process) { $script:app.Process.Id } else { -1 }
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
function Ensure-ListedIn($window, [string]$Id, [int]$Min = 1) {
    Wait-Until {
        $list = Get-Ctl $window $Id
        if (!$list) { return $false }
        @($list.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)).Count -ge $Min
    } "list $Id has >= $Min items" 12
    $list = Get-Ctl $window $Id
    return @($list.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition))
}
function Select-ListChild($window, [string]$Id, [string]$Contains) {
    $children = @(Ensure-ListedIn $window $Id)
    $match = @($children | Where-Object { $_.Current.Name -like "*$Contains*" })
    if ($match.Count -eq 0) { throw "list $Id has no child containing '$Contains': $((@($children | ForEach-Object { $_.Current.Name })) -join ' | ')" }
    $match[0].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Start-Sleep -Milliseconds 350
}
function DoubleClick-Rect($rect, [IntPtr]$Handle = [IntPtr]::Zero) {
    Focus-Window $Handle
    $x = [int]($rect.X + $rect.Width / 2); $y = [int]($rect.Y + $rect.Height / 2)
    [void][P3CProbe]::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds 120
    for ($i = 0; $i -lt 2; $i++) {
        [P3CProbe]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 35
        [P3CProbe]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
        Start-Sleep -Milliseconds 70
    }
}
function Playbook-Definition([string]$Description, [string]$Command) {
    return @{
        name = 'p3c-run'; description = $Description; steps = @(); tags = @('p3c')
        advanced_steps = @(@{ command = $Command; description = $Description;
            params = @(@{ name = 'tag'; default = 'A'; required = $false }) })
    }
}
function Wait-DialogOpen { Wait-Ctl $script:app.Window 'ManagementDialogMessage' 8 | Out-Null }
function Wait-DialogClosed([int]$Seconds = 8) {
    Wait-Until { $null -eq (Get-Ctl $script:app.Window 'PrimaryButton') } 'dialog closed' $Seconds
    Start-Sleep -Milliseconds 180
}
function Cancel-Dialog {
    $b = Wait-Ctl $script:app.Window 'CloseButton' 6
    Invoke-Ctl $script:app.Window 'CloseButton'
    Wait-DialogClosed
}
function Get-StopButton {
    $s = Get-Ctl $script:app.Window 'ManagementDialogStopWait'
    if (!$s) { $s = Get-Ctl $script:app.Window 'SecondaryButton' }
    return $s
}
function Click-DialogStop {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $btn = $null
    do {
        $btn = Get-StopButton
        if ($btn -and $btn.Current.IsEnabled -and $btn.Current.BoundingRectangle.Width -gt 5) { break }
        Start-Sleep -Milliseconds 60
    } while ($sw.Elapsed.TotalSeconds -lt 6)
    if (!$btn -or !$btn.Current.IsEnabled) { throw 'stop-wait button unavailable' }
    $label = "$($btn.Current.Name) $($btn.Current.HelpText)"
    Log "stop button: id=[$($btn.Current.AutomationId)] name=[$($btn.Current.Name)] rect=$([int]$btn.Current.BoundingRectangle.Width)x$([int]$btn.Current.BoundingRectangle.Height)"
    Click-Rect $btn.Current.BoundingRectangle
    return $label
}
function DoubleClick-Primary {
    $p = Wait-Ctl $script:app.Window 'PrimaryButton' 6
    DoubleClick-Rect $p.Current.BoundingRectangle $script:hw
}
function Write-ImportBundle([string]$Name, [string]$HostName) {
    $path = Join-Path $root "$Name.json"
    @{ hosts = @(@{ name = $HostName; host = '127.0.0.2'; port = 22; user = 'u' }) } |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $path -Encoding utf8
    return $path
}
function Preview-Import([string]$Path) {
    Select-Category '配置与同步'
    Set-Value $script:app.Window 'ConfigImportPath' $Path
    Invoke-Ctl $script:app.Window 'ConfigImportPick'
    Wait-Until {
        (Get-CtlText $script:app.Window 'ConfigStatus') -like "*已读取 $([IO.Path]::GetFileName($Path))*" -and
        (Get-Ctl $script:app.Window 'ConfigImportApply').Current.IsEnabled
    } "import preview $(Split-Path $Path -Leaf)" 10
}
function Host-Count([string]$Name) {
    @(Api-Array 'Get' 'hosts' | Where-Object { $_.name -eq $Name }).Count
}
function Dav-Has([string]$Path) {
    $st = Invoke-RestMethod "$davBase/__ctl/state" -NoProxy -TimeoutSec 5
    $want = $Path.TrimStart('/')
    return @($st.objects.PSObject.Properties.Name | Where-Object { $_.TrimStart('/') -eq $want }).Count -gt 0
}
function Save-WebDavRemote([string]$RemotePath) {
    Select-Category 'WebDAV 备份'
    Set-Value $script:app.Window 'WebDavRemotePath' $RemotePath
    Invoke-Ctl $script:app.Window 'WebDavSave'
    Wait-Until {
        (Get-CtlText $script:app.Window 'WebDavNotice') -like '*已保存 WebDAV 配置*' -and
        (Get-Ctl $script:app.Window 'WebDavPush').Current.IsEnabled
    } "save WebDAV remote $RemotePath" 12
}
function Stop-ProcessTree($proc) {
    if (!$proc -or $proc.HasExited) { return $false }
    try { & taskkill.exe /PID $proc.Id /T /F 2>$null | Out-Null } catch { }
    try { if (!$proc.HasExited) { $proc.Kill() } } catch { }
    return $true
}
function Stop-AppProcess {
    try { if ($script:app -and $script:app.Process -and !$script:app.Process.HasExited) { $script:app.Process.Kill(); $script:app.Process.WaitForExit(3000) | Out-Null } } catch { }
    $script:app = $null; $script:hw = [IntPtr]::Zero
}
function Focus-TerminalInput([int]$Seconds = 8) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    do {
        try {
            $e = Get-Ctl $script:app.Window 'Input'
            if ($e -and $e.Current.IsEnabled) {
                $e.SetFocus()
                Start-Sleep -Milliseconds 120
                $f = [System.Windows.Automation.AutomationElement]::FocusedElement
                if ($f -and $f.Current.AutomationId -eq 'Input') { return }
            }
        } catch [System.Windows.Automation.ElementNotAvailableException] { }
        Start-Sleep -Milliseconds 120
    } while ($sw.Elapsed.TotalSeconds -lt $Seconds)
    throw "TIMEOUT [$($script:step)]: terminal input did not take keyboard focus"
}
function Start-AppAgainst([string]$Address, [string]$ConfigDir) {
    $env:AGENT2SSH_CONFIG_DIR = $ConfigDir
    $env:AGENT2SSH_DAEMON_ADDR = $Address
    $env:HOME = $ConfigDir
    $env:USERPROFILE = $ConfigDir
    $env:APPDATA = $appdata
    $env:AGENT2SSH_LAYOUT_DIR = $layout
    $appExePath = Join-Path $pkg 'Agent2SSHNative.exe'
    $psi = [Diagnostics.ProcessStartInfo]::new($appExePath)
    $psi.UseShellExecute = $false
    $psi.WorkingDirectory = $pkg
    $proc = [Diagnostics.Process]::Start($psi)
    $hwnd = [IntPtr]::Zero; $autoWin = $null
    for ($i = 0; $i -lt 180; $i++) {
        Start-Sleep -Milliseconds 100
        $proc.Refresh()
        if ($proc.HasExited) { throw "WinUI exited early with $($proc.ExitCode)" }
        if ($proc.MainWindowHandle -ne [IntPtr]::Zero) {
            $hwnd = $proc.MainWindowHandle
            $autoWin = [System.Windows.Automation.AutomationElement]::FromHandle($hwnd)
            if (Get-Ctl $autoWin 'PreviewStatus') { break }
        }
    }
    if ($hwnd -eq [IntPtr]::Zero -or !(Get-Ctl $autoWin 'PreviewStatus')) { throw 'WinUI window not ready' }
    $script:hw = $hwnd; $script:app = @{ Process = $proc; Window = $autoWin; Hwnd = $hwnd; Name = 'main' }
    # Keep this run's window above unrelated desktop windows so an external app cannot steal
    # foreground between focus setup and a real key/mouse action.
    [void][P3CProbe]::SetWindowPos($hwnd, [IntPtr](-1), 0, 0, 0, 0, 0x0001 -bor 0x0002)
    Focus-App
    Focus-TerminalInput
    Wait-Until { (Get-CtlText $autoWin 'FocusLabel') -like '*终端已聚焦*' } 'terminal focused after app restart' 15
    return $autoWin
}
function Restart-DaemonProcess {    $env:AGENT2SSH_CONFIG_DIR = $cfg
    $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$daemonPort"
    $oldPid = $script:daemonPid
    $sp = Start-Process -FilePath $cli -ArgumentList @('daemon', 'stop') -WindowStyle Hidden -PassThru
    if (-not $sp.WaitForExit(8000)) { try { $sp.Kill() } catch { } }
    Wait-Until { try { Invoke-RestMethod "$daemonBase/health" -NoProxy -TimeoutSec 1 | Out-Null; $false } catch { $true } } 'old daemon stopped' 12
    Start-Process -FilePath $cli -ArgumentList @('daemon', 'start') -WindowStyle Hidden | Out-Null
    $h = $null
    for ($i = 0; $i -lt 120 -and !$h; $i++) {
        Start-Sleep -Milliseconds 150
        try { $h = Invoke-RestMethod "$daemonBase/health" -NoProxy -TimeoutSec 2 } catch { }
    }
    if (!$h -or !$h.ok) { throw 'restarted daemon did not become healthy' }
    $script:daemonPid = $h.pid
    $script:token = (Get-Content -Raw -LiteralPath (Join-Path $cfg 'daemon.token')).Trim()
    $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$proxyPort"
    Log "daemon restarted same address: pid $oldPid -> $($h.pid)"
    return $h.pid
}

$script:exited = $false
$script:daemonStarted = $false
$script:containerName = "agent2ssh-p3c-$([Guid]::NewGuid().ToString('N'))"
$script:dav = $null
$script:webhook = $null
$script:proxy = $null
$script:app = $null
$script:jobs = @()

try {
    # ---------------------------------------------------------------- fixtures
    $sshPort = Get-FreePort
    $davPort = Get-FreePort
    $webhookPort = Get-FreePort
    $ctrlPort = Get-FreePort
    do { $daemonPort = Get-FreePort } while ($daemonPort -in @($sshPort, $davPort, $webhookPort, $ctrlPort))
    do { $proxyPort = Get-FreePort } while ($proxyPort -in @($sshPort, $davPort, $webhookPort, $ctrlPort, $daemonPort))
    $daemonBase = "http://127.0.0.1:$daemonPort"
    $script:daemonBase = $daemonBase
    $proxyCtrl = "http://127.0.0.1:$ctrlPort"
    $script:proxyCtrl = $proxyCtrl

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

    $webhookOut = Join-Path $root 'webhook.out'; $webhookErr = Join-Path $root 'webhook.err'
    $script:webhook = Start-Process -FilePath 'python' -ArgumentList @('-u', "`"$PSScriptRoot/fixture-webhook.py`"", '--port', "$webhookPort") `
        -RedirectStandardOutput $webhookOut -RedirectStandardError $webhookErr -PassThru -WindowStyle Hidden
    $webhookBase = "http://127.0.0.1:$webhookPort"
    $webhookReady = $false
    for ($i = 0; $i -lt 60 -and !$webhookReady; $i++) {
        Start-Sleep -Milliseconds 120
        try { $wst = Invoke-RestMethod "$webhookBase/__ctl/state" -NoProxy -TimeoutSec 2; if ($null -ne $wst.count) { $webhookReady = $true } } catch { }
    }
    if (!$webhookReady) { throw "Webhook fixture not ready: $(Get-Content -Raw $webhookErr -ErrorAction SilentlyContinue)" }

    $seedHosts = @(
        @{ name = 'p3c-a'; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = "$cfg\client"; tags = @('p3c') },
        @{ name = 'p3c-b'; host = '127.0.0.1'; port = $sshPort; user = $sshUser; key_path = "$cfg\client"; tags = @('p3c') }
    )
    @{ schema_version = 1; hosts = $seedHosts } | ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8
    $copyRules = @(
        @{ pattern = 'sk-[A-Za-z0-9_\-]{20,}'; replacement = '[REDACTED:api-key]' },
        @{ pattern = 'P3CCLIP-[0-9]+'; replacement = '[REDACTED:clip]' },
        @{ pattern = 'P3CCLIPA-[0-9]+'; replacement = '[REDACTED:A]' },
        @{ pattern = 'P3CCLIPB-[0-9]+'; replacement = '[REDACTED:B]' }
    ) | ConvertTo-Json -Depth 5
    Set-Content -LiteralPath (Join-Path $cfg 'copy_redact_rules.json') -Value $copyRules -Encoding utf8
    $cbConfig = Join-Path $codebuddy 'mcp.json'
    Set-Content -LiteralPath $cbConfig -Encoding utf8 -Value '{"mcpServers":{"keepme":{"command":"echo","args":["keep"]}}}'

    # daemon env (actual endpoint), then proxy env for the app.
    $env:AGENT2SSH_CONFIG_DIR = $cfg
    $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$daemonPort"
    $env:HOME = $cfg
    $env:USERPROFILE = $cfg
    $env:APPDATA = $appdata
    $env:CODEBUDDY_CONFIG_DIR = $codebuddy
    $env:AGENT2SSH_LAYOUT_DIR = $layout
    [Environment]::SetEnvironmentVariable('AGENT2SSH_DAEMON_TOKEN', $null, 'Process')
    Start-Process -FilePath $cli -ArgumentList @('daemon', 'start') -WindowStyle Hidden | Out-Null
    $script:daemonStarted = $true
    $health = $null
    for ($i = 0; $i -lt 100 -and !$health; $i++) {
        Start-Sleep -Milliseconds 150
        try { $health = Invoke-RestMethod "$daemonBase/health" -NoProxy -TimeoutSec 2 } catch { }
    }
    if (!$health -or !$health.ok) { throw 'isolated daemon did not become healthy' }
    $script:token = (Get-Content -Raw -LiteralPath (Join-Path $cfg 'daemon.token')).Trim()
    $script:daemonPid = $health.pid
    $caps = @($health.capabilities)
    foreach ($cap in 'config.snapshots', 'config.templates', 'webdav.sync', 'containers.discover', 'redact.clipboard',
        'playbooks.dry_run_expected', 'playbooks.run_expected') {
        if ($caps -notcontains $cap) { throw "daemon missing capability $cap" }
    }

    $proxyOut = Join-Path $root 'proxy.out'; $proxyErr = Join-Path $root 'proxy.err'
    $script:proxy = Start-Process -FilePath 'python' -ArgumentList @('-u', "`"$PSScriptRoot/fixture-proxy.py`"", '--listen', "$proxyPort",
        '--upstream', "127.0.0.1:$daemonPort", '--control', "$ctrlPort") `
        -RedirectStandardOutput $proxyOut -RedirectStandardError $proxyErr -PassThru -WindowStyle Hidden
    $proxyReady = $false
    for ($i = 0; $i -lt 60 -and !$proxyReady; $i++) {
        Start-Sleep -Milliseconds 120
        try {
            $pHealth = Invoke-RestMethod "http://127.0.0.1:$proxyPort/health" -NoProxy -TimeoutSec 2
            if ($pHealth.ok) { $proxyReady = $true; $script:proxyCtrl = $proxyCtrl }
        } catch { }
    }
    if (!$proxyReady) { throw "Fault proxy not ready: $(Get-Content -Raw $proxyErr -ErrorAction SilentlyContinue)" }

    # Seed only when playbook tests are selected? Cheap to always seed.
    $origA = @{
        name = 'p3c-run'; description = 'P3C A'; steps = @(); tags = @('p3c')
        advanced_steps = @(@{ command = 'echo run-{{tag}} >> /tmp/p3c-runs.log'; description = 'append once';
            params = @(@{ name = 'tag'; default = 'A'; required = $false }) })
    }
    $otherPb = @{
        name = 'p3c-other'; description = 'P3C other'; steps = @('echo other'); tags = @('p3c')
    }
    [void](Api 'Post' 'playbooks' $origA)
    [void](Api 'Post' 'playbooks' $otherPb)
    & docker.exe exec $script:containerName /bin/sh -c 'rm -f /tmp/p3c-runs.log' | Out-Null
    Log "fixture daemon pid=$($health.pid) proxy=$proxyPort ctrl=$ctrlPort sshPort=$sshPort davPort=$davPort webhookPort=$webhookPort caps=$($caps.Count)"

    # ---------------------------------------------------------------- start WinUI
    $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$proxyPort"
    $appExe = Join-Path $pkg 'Agent2SSHNative.exe'
    $appStart = [Diagnostics.ProcessStartInfo]::new($appExe)
    $appStart.UseShellExecute = $false
    $appStart.WorkingDirectory = $pkg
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
    [void][P3CProbe]::SetWindowPos($script:hw, [IntPtr](-1), 0, 0, 0, 0, 0x0001 -bor 0x0002)
    Focus-App
    Focus-TerminalInput
    Wait-Until { (Get-CtlText $win 'FocusLabel') -like '*终端已聚焦*' } 'initial terminal focus' 15
    Pass 'WinUI started against isolated daemon via fault proxy (default 970x690)'

    $script:step = 'Settings'
    # ============================================================ Settings global reachability
    if (Want 'Settings') {
        $winRect = $win.Current.BoundingRectangle
        Log "window rect $([int]$winRect.Width)x$([int]$winRect.Height) at $([int]$winRect.X),$([int]$winRect.Y)"
        # Standard: Ctrl+, from terminal
        Send-Keys '^,'
        Wait-SettingsVisible 'Ctrl+, from terminal standard'
        if ((Get-CtlText $win 'SettingsOverlay') -notlike '*设置与规则*') { throw 'settings overlay inaccessible' }
        Snap (Join-Path $shots '09-settings-standard-terminal.png')
        $tFirst = [Diagnostics.Stopwatch]::StartNew()
        Close-Settings
        Wait-Until { (Get-CtlText $win 'FocusLabel') -like '*终端已聚焦*' } 'terminal focus restored after settings' 6
        Log "Settings standard Ctrl+, from terminal opened + closed, focus restored ($([int]$tFirst.ElapsedMilliseconds) ms)"

        # Standard: real mouse PageMenu -> MenuSettings
        Open-SettingsViaPageMenu
        Snap (Join-Path $shots '09b-settings-standard-pagemenu.png')
        Close-Settings
        Wait-Until { (Get-CtlText $win 'FocusLabel') -like '*终端已聚焦*' } 'terminal focus restored after PageMenu settings' 6
        Log 'Settings standard real mouse PageMenu -> MenuSettings opened'

        # Activity page via palette, Ctrl+,
        Open-Palette; Palette-Go '活动'
        Wait-Until { $e = Get-Ctl $win 'ActivityFilter'; $e -and !$e.Current.IsOffscreen } "activity page (status=[$(Get-CtlText $win 'PreviewStatus')])" 8
        Send-Keys '^,'
        Wait-SettingsVisible 'Ctrl+, from activity'
        Snap (Join-Path $shots '10-settings-from-activity-standard.png')
        Close-Settings
        Log 'Settings from Activity page via Ctrl+, opened'

        # Compact layout
        Open-Palette; Palette-Go '终端'
        Start-Sleep -Milliseconds 300
        Send-Keys '^+2'
        Wait-Until { (Get-CtlText $win 'ModeName') -like '*紧凑*' } 'compact layout' 6
        if ((Get-Ctl $win 'PageMenu').Current.IsOffscreen) { throw 'PageMenu hidden in compact mode' }
        Send-Keys '^,'
        Wait-SettingsVisible 'Ctrl+, compact'
        Snap (Join-Path $shots '11-settings-compact-ctrl.png')
        Close-Settings
        Open-SettingsViaPageMenu
        Snap (Join-Path $shots '11b-settings-compact-menu.png')
        Close-Settings
        Log 'Settings compact: Ctrl+, and real-mouse PageMenu -> MenuSettings both reachable'

        # Focus layout
        Send-Keys '^+3'
        Wait-Until { (Get-CtlText $win 'ModeName') -like '*专注*' } 'focus layout' 6
        if ((Get-Ctl $win 'PageMenu').Current.IsOffscreen) { throw 'PageMenu hidden in focus mode' }
        Send-Keys '^,'
        Wait-SettingsVisible 'Ctrl+, focus'
        Snap (Join-Path $shots '12-settings-focus-ctrl.png')
        Close-Settings
        Open-SettingsViaPageMenu
        Snap (Join-Path $shots '12b-settings-focus-menu.png')
        Close-Settings
        Log 'Settings focus: Ctrl+, and real-mouse PageMenu -> MenuSettings both reachable'

        # Standard + sidebar collapsed
        Send-Keys '^+1'
        Wait-Until { (Get-CtlText $win 'ModeName') -like '*标准*' } 'standard layout restored' 6
        Send-Keys '^+h'
        Start-Sleep -Milliseconds 300
        Snap (Join-Path $shots '12c-layout-collapsed.png')
        Open-SettingsViaPageMenu
        Snap (Join-Path $shots '12d-settings-collapsed-menu.png')
        Close-Settings
        Send-Keys '^+h'
        Start-Sleep -Milliseconds 300
        Log 'Settings standard with sidebar collapsed: real-mouse PageMenu -> MenuSettings reachable'

        # Management page keeps its button and Ctrl+,
        Open-Palette; Palette-Go '管理'
        Wait-Ctl $win 'ManagementTabs' | Out-Null
        Wait-Ctl $win 'OpenSettingsButton' | Out-Null
        Click-Ctl $win 'OpenSettingsButton'
        Wait-SettingsVisible 'OpenSettingsButton'
        Close-Settings
        Send-Keys '^,'
        Wait-SettingsVisible 'Ctrl+, management'
        Close-Settings
        Log 'Settings management: existing OpenSettingsButton + Ctrl+, both reachable'
        Pass 'Settings global reachability: terminal/activity/management, standard/compact/focus/collapsed sidebar via real mouse menu and Ctrl+,'
    }

    # ============================================================ Management pivot tail reachability
    if (Want 'Pivot') {
        $script:step = 'Pivot'
        function Get-SelectedPivotNames {
            return @(Get-PivotTabs | Where-Object {
                try { $_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected } catch { $false }
            } | ForEach-Object { $_.Current.Name })
        }
        function Select-FirstViaMouse([string]$LayoutLabel) {
            $cred = Get-TabByName '凭据'
            $returned = $false
            if ($cred -and !$cred.Current.IsOffscreen -and $cred.Current.BoundingRectangle.Width -ge 30) {
                for ($try = 0; $try -lt 2 -and !$returned; $try++) {
                    $c = Get-TabByName '凭据'
                    if (!$c -or $c.Current.IsOffscreen -or $c.Current.BoundingRectangle.Width -lt 30) { break }
                    Click-Rect $c.Current.BoundingRectangle
                    Start-Sleep -Milliseconds 450
                    $returned = ((Get-SelectedPivotNames) -contains '凭据')
                }
                if ($returned) { Log "$LayoutLabel return to first via real header click" }
            }
            if (!$returned) {
                Select-PickerSection '凭据'
                $returned = ((Get-SelectedPivotNames) -contains '凭据')
                Log "$LayoutLabel return to first via visible ManagementSectionPicker=$returned"
            }
            if (!$returned) { throw "$LayoutLabel first tab not selectable via real header click or picker" }
            Wait-Until { $e = Get-Ctl $script:app.Window 'VaultStatus'; $e -and !$e.Current.IsOffscreen } "$LayoutLabel vault content visible" 8
        }
        function Reach-AgentViaMouse([string]$LayoutLabel) {
            $winRectNow = $script:app.Window.Current.BoundingRectangle
            $agent = Get-TabByName 'Agent 集成'
            if (!$agent) { throw "$LayoutLabel Agent 集成 tab missing" }
            $rect = $agent.Current.BoundingRectangle
            $visible = (!$agent.Current.IsOffscreen) -and $rect.Width -gt 10 -and $rect.Right -le ($winRectNow.Right + 4) -and $rect.Left -ge ($winRectNow.Left -4)
            $how = 'none'
            if ($visible) {
                for ($try = 0; $try -lt 2; $try++) {
                    $a = Get-TabByName 'Agent 集成'
                    if (!$a -or $a.Current.IsOffscreen -or $a.Current.BoundingRectangle.Width -lt 10) { break }
                    Click-Rect $a.Current.BoundingRectangle
                    Start-Sleep -Milliseconds 450
                    if ((Get-SelectedPivotNames) -contains 'Agent 集成') { $how = 'header-click'; break }
                }
            }
            if ($how -eq 'none') {
                # Mouse wheel over the header strip can scroll a clipped Pivot header.
                $first = Get-TabByName '凭据'
                $prect = $first.Current.BoundingRectangle
                Focus-App
                [void][P3CProbe]::SetCursorPos([int]($winRectNow.X + $winRectNow.Width / 2), [int]($prect.Y + $prect.Height / 2))
                [P3CProbe]::mouse_event(0x0800, 0, 0, [uint32](-360), [UIntPtr]::Zero)
                Start-Sleep -Milliseconds 400
                $a2 = Get-TabByName 'Agent 集成'; $r2 = $a2.Current.BoundingRectangle
                if ((!$a2.Current.IsOffscreen) -and $r2.Width -gt 10 -and $r2.Right -le ($winRectNow.Right + 4)) {
                    Click-Rect $r2
                    Start-Sleep -Milliseconds 400
                    if ((Get-SelectedPivotNames) -contains 'Agent 集成') { $how = 'mouse-wheel' }
                }
            }
            if ($how -eq 'none') {
                # Visible overflow picker: real mouse click on a list item.
                Select-PickerSection 'Agent 集成'
                if ((Get-SelectedPivotNames) -contains 'Agent 集成') { $how = 'picker-mouse' }
            }
            if ($how -eq 'none') { throw "$LayoutLabel Agent 集成 not reachable by real mouse header, wheel or picker" }
            Wait-Until { $e = Get-Ctl $script:app.Window 'AgentMcpList'; $e -and !$e.Current.IsOffscreen } "$LayoutLabel Agent content visible" 10
            Log "$LayoutLabel Agent 集成 reached via $how; content visible"
            return $how
        }
        function Reach-AgentViaKeyboard([string]$LayoutLabel) {
            Select-FirstViaMouse $LayoutLabel
            $first = Get-TabByName '凭据'
            if ($first -and !$first.Current.IsOffscreen -and $first.Current.BoundingRectangle.Width -ge 30) {
                Click-Rect $first.Current.BoundingRectangle
                Start-Sleep -Milliseconds 300
            }
            $steps = 0
            $reached = $false
            for ($k = 0; $k -lt 14; $k++) {
                if ((Get-SelectedPivotNames) -contains 'Agent 集成') { $reached = $true; break }
                Send-Keys '{RIGHT}'
                $steps++
                Start-Sleep -Milliseconds 120
            }
            $selected = Get-SelectedPivotNames
            Log "$LayoutLabel keyboard Right x$steps selected=[$($selected -join ',')] focus=[$(Get-ForegroundLabel)]"
            if (-not $reached) {
                $focused = [System.Windows.Automation.AutomationElement]::FocusedElement
                Log "$LayoutLabel keyboard did not reach Agent 集成; focused=[$($focused.Current.Name)] id=[$($focused.Current.AutomationId)]"
                throw "$LayoutLabel Agent 集成 not reachable by keyboard arrows from 凭据"
            }
            Wait-Until { $e = Get-Ctl $script:app.Window 'AgentMcpList'; $e -and !$e.Current.IsOffscreen } "$LayoutLabel Agent content visible (keyboard)" 10
            $back = 0
            for ($k = 0; $k -lt 14; $k++) {
                if ((Get-SelectedPivotNames) -contains '凭据') { break }
                Send-Keys '{LEFT}'
                $back++
                Start-Sleep -Milliseconds 120
            }
            if (-not ((Get-SelectedPivotNames) -contains '凭据')) { throw "$LayoutLabel keyboard could not return to 凭据" }
            Wait-Until { $e = Get-Ctl $script:app.Window 'VaultStatus'; $e -and !$e.Current.IsOffscreen } "$LayoutLabel vault content visible (keyboard back)" 8
            $focused = [System.Windows.Automation.AutomationElement]::FocusedElement
            Log "$LayoutLabel keyboard Left x$back returned to 凭据; focused=[$($focused.Current.Name)] id=[$($focused.Current.AutomationId)]"
        }
        function Test-PivotLayout([string]$LayoutLabel, [int]$Width, [int]$Height) {
            if ($Width -gt 0 -and $Height -gt 0) {
                $r = $script:app.Window.Current.BoundingRectangle
                [void][P3CProbe]::MoveWindow($script:hw, [int]$r.X, [int]$r.Y, $Width, $Height, $true)
                Start-Sleep -Milliseconds 700
                Wait-Until {
                    $wr = $script:app.Window.Current.BoundingRectangle
                    [Math]::Abs($wr.Width - $Width) -le 30 -and [Math]::Abs($wr.Height - $Height) -le 40
                } "$LayoutLabel window resized to ${Width}x${Height}" 6
            }
            $winRect = $script:app.Window.Current.BoundingRectangle
            Log "$LayoutLabel window rect at $([int]$winRect.X),$([int]$winRect.Y) $([int]$winRect.Width)x$([int]$winRect.Height) right=$([int]$winRect.Right)"
            Open-Palette; Palette-Go '管理'
            Wait-Until { $e = Get-Ctl $script:app.Window 'ManagementTabs'; $e -and !$e.Current.IsOffscreen -and $e.Current.BoundingRectangle.Width -gt 100 } "$LayoutLabel management page visible" 8
            $names = @('凭据','SSH 密钥','主机分组','代理','SSH 信任','命令片段','终端录制','诊断','帮助','Agent 集成')
            Wait-Until {
                $nowTabs = @(Get-PivotTabs)
                $nowNames = @($nowTabs | ForEach-Object { $_.Current.Name })
                @($names | Where-Object { $_ -notin $nowNames }).Count -eq 0
            } "$LayoutLabel pivot tabs loaded" 8
            $lastLayout = ''; $stableTabs = $false
            for ($p = 0; $p -lt 25; $p++) {
                $tabs = @(Get-PivotTabs)
                $layout = (@($tabs | ForEach-Object { $_.Current.Name + '@' + [int]$_.Current.BoundingRectangle.X + ',' + [int]$_.Current.BoundingRectangle.Width }) -join '|')
                if ($layout -eq $lastLayout) { $stableTabs = $true; break }
                $lastLayout = $layout
                Start-Sleep -Milliseconds 100
            }
            if (!$stableTabs) { $tabs = @(Get-PivotTabs) }
            Log ("$LayoutLabel tabs found=$($tabs.Count): " + (@($tabs | ForEach-Object { "$($_.Current.Name)[off=$($_.Current.IsOffscreen),sel=$($_.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected)]@$([int]$_.Current.BoundingRectangle.X),$([int]$_.Current.BoundingRectangle.Width)w" }) -join ' | '))
            $missing = @($names | Where-Object { $_ -notin @($tabs | ForEach-Object { $_.Current.Name }) })
            if ($missing.Count -gt 0) { throw "$LayoutLabel pivot tabs missing: $($missing -join ',')" }
            # Mouse path: first -> tail -> first (real clicks / visible picker, no UIA selection).
            Select-FirstViaMouse $LayoutLabel
            $mouseHow = Reach-AgentViaMouse $LayoutLabel
            Snap (Join-Path $shots "14-pivot-$LayoutLabel-agent.png")
            Select-FirstViaMouse $LayoutLabel
            Snap (Join-Path $shots "14-pivot-$LayoutLabel-first.png")
            # Keyboard path: first -> tail -> first using real arrow keys.
            Reach-AgentViaKeyboard $LayoutLabel
            Snap (Join-Path $shots "14-pivot-$LayoutLabel-keyboard.png")
            Log "$LayoutLabel mouse=$mouseHow keyboard=arrows both directions verified with content and screenshots"
        }
        Test-PivotLayout 'default' 0 0
        Test-PivotLayout 'narrow' 880 690
        # Restore the default window size for the sections that follow.
        $orig = $script:app.Window.Current.BoundingRectangle
        [void][P3CProbe]::MoveWindow($script:hw, [int]$orig.X, [int]$orig.Y, 986, 729, $true)
        Start-Sleep -Milliseconds 500
        Pass 'Management pivot at default and narrow (880x690) windows: tail Agent 集成 reachable from first section by real mouse (header/wheel/picker) and keyboard arrows, returns to first, content and focus verified with screenshots'
    }

    $script:step = 'O1'
    # ============================================================ O1 Playbook conflict notice + stale replies
    if (Want 'O1') {
        Proxy-Reset
        $pbWin = $null
        function Open-PlaybooksWindow {
            Open-Palette; Palette-Go '打开 Playbooks'
            $w = Wait-WindowByName 'Playbooks' 12
            [void](Ensure-ListedIn $w 'PlaybookList' 2)
            return $w
        }
        $pbWin = Open-PlaybooksWindow
        Select-ListChild $pbWin 'PlaybookList' 'p3c-run'
        Wait-Until { (Get-Value $pbWin 'PlaybookSteps') -like '*echo run-{{tag}}*' } 'p3c-run A loaded' 8
        if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run enabled before preview' }
        Set-Value $pbWin 'PlaybookParams' 'tag=A'
        Invoke-Ctl $pbWin 'PlaybookDryRun'
        Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*echo run-A*' } 'preview A bound' 10
        if ((Get-Value $pbWin 'PlaybookBindingStatus') -notlike '*预览已绑定*') { throw 'binding state missing after preview' }
        if (!(Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run not enabled after preview' }
        $runsBefore = (& docker.exe exec $script:containerName /bin/sh -c 'wc -l < /tmp/p3c-runs.log 2>/dev/null || echo 0' | Out-String).Trim()

        # Other client changes the definition to B; the old A preview's Run gets 409.
        [void](Api 'Post' 'playbooks' (Playbook-Definition 'P3C B' 'echo run-{{tag}}-B >> /tmp/p3c-runs.log'))
        Invoke-Ctl $pbWin 'PlaybookRun'
        try {
            Wait-Until { (Get-Value $pbWin 'PlaybookDescription') -eq 'P3C B' -and (Get-Value $pbWin 'PlaybookResult') -like '*409*' -and (Get-Value $pbWin 'PlaybookResult') -like '*已重新加载最新定义*' } '409 run reload B' 10
        } catch {
            Log ("O1 debug after 409 run: desc=[$(Get-Value $pbWin 'PlaybookDescription')] name=[$(Get-Value $pbWin 'PlaybookName')] result=[$(Get-Value $pbWin 'PlaybookResult')] binding=[$(Get-Value $pbWin 'PlaybookBindingStatus')] runEnabled=$((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) api=[$((Api 'Get' 'playbooks' | ConvertTo-Json -Compress -Depth 5))] proxy=[$(Proxy-Stats | ConvertTo-Json -Compress -Depth 4)]")
            throw
        }
        if (!(Get-Ctl $pbWin 'PlaybookDryRun').Current.IsEnabled) { throw 'DryRun not restored after conflict reload' }
        if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run stayed enabled after 409' }
        $resAfter409 = Get-Value $pbWin 'PlaybookResult'
        if ($resAfter409 -notlike '*未执行任何命令*' -or $resAfter409 -notlike '*重新预演*') { throw "409 result wording: $resAfter409" }
        Start-Sleep -Milliseconds 1300
        $resStable = Get-Value $pbWin 'PlaybookResult'
        if ($resStable -notlike '*409*' -or $resStable -notlike '*已重新加载最新定义*' -or $resStable.Length -lt 20) {
            throw "409 notice did not survive stable reload: [$resStable]"
        }
        $runsAfter409 = (& docker.exe exec $script:containerName /bin/sh -c 'wc -l < /tmp/p3c-runs.log 2>/dev/null || echo 0' | Out-String).Trim()
        if ($runsAfter409 -ne $runsBefore) { throw "409 run executed something: $runsBefore -> $runsAfter409" }
        Log "O1 run 409 after external B: notice survived 1.3s after reload (len=$($resStable.Length)); Run disabled; remote lines=$runsAfter409"

        # Restore A externally; window holds B -> preview with B gets 409 and reloads A; no execution.
        [void](Api 'Post' 'playbooks' (Playbook-Definition 'P3C A' 'echo run-{{tag}} >> /tmp/p3c-runs.log'))
        Invoke-Ctl $pbWin 'PlaybookDryRun'
        Wait-Until { (Get-Value $pbWin 'PlaybookDescription') -eq 'P3C A' -and (Get-Value $pbWin 'PlaybookResult') -like '*409*' -and (Get-Value $pbWin 'PlaybookResult') -like '*已重新加载最新定义*' } '409 dry-run reload A' 10
        Start-Sleep -Milliseconds 900
        $resA = Get-Value $pbWin 'PlaybookResult'
        if ($resA -notlike '*409*' -or (Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw "A reload 409 unstable or Run enabled: [$resA]" }
        $runsAfterA = (& docker.exe exec $script:containerName /bin/sh -c 'wc -l < /tmp/p3c-runs.log 2>/dev/null || echo 0' | Out-String).Trim()
        if ($runsAfterA -ne $runsBefore) { throw "stale B preview executed: $runsAfterA" }

        # Fresh preview of A then real double click on Run: exactly one execution, preview consumed.
        Invoke-Ctl $pbWin 'PlaybookDryRun'
        Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*echo run-A*' } 'preview A again' 10
        if (!(Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run not enabled after fresh preview' }
        $runPostsBefore = Proxy-Count '/playbooks/run' 'POST'
        $pbHwnd = [IntPtr]$pbWin.Current.NativeWindowHandle
        DoubleClick-Rect (Get-Ctl $pbWin 'PlaybookRun').Current.BoundingRectangle $pbHwnd
        try {
            Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*全部成功*' } 'double-click run success' 20
        } catch {
            Log ("O1 double-click debug: result=[$(Get-Value $pbWin 'PlaybookResult')] runEnabled=$((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) desc=[$(Get-Value $pbWin 'PlaybookDescription')] rect=$((Get-Ctl $pbWin 'PlaybookRun').Current.BoundingRectangle) lines=[$(& docker.exe exec $script:containerName /bin/sh -c 'cat /tmp/p3c-runs.log 2>/dev/null' | Out-String).Trim()]")
            throw
        }
        Start-Sleep -Milliseconds 500
        $runsAfterDbl = (& docker.exe exec $script:containerName /bin/sh -c 'wc -l < /tmp/p3c-runs.log 2>/dev/null || echo 0' | Out-String).Trim()
        $runPostsAfter = Proxy-Count '/playbooks/run' 'POST'
        if ([int]$runsAfterDbl -ne [int]$runsBefore + 1) { throw "double click executed wrong count: $runsBefore -> $runsAfterDbl" }
        if (($runPostsAfter - $runPostsBefore) -ne 1) { throw "double click sent $($runPostsAfter - $runPostsBefore) run posts" }
        if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run enabled after run without fresh preview' }
        Log "O1 A->B->A: 409 previews executed 0; fresh preview + real double-click run executed exactly once (lines $runsBefore -> $runsAfterDbl, POSTs +$($runPostsAfter - $runPostsBefore))"

        # Response lost after upstream success on Run: unknown result, no automatic resend.
        Proxy-Reset
        Proxy-Set @{ '/playbooks/run' = @{ exact = $true; mode = 'drop'; method = 'POST'; times = 1 } }
        Invoke-Ctl $pbWin 'PlaybookDryRun'
        Wait-Until { (Get-Value $pbWin 'PlaybookResult') -like '*echo run-A*' } 'preview before lost run' 10
        $lostBefore = (& docker.exe exec $script:containerName /bin/sh -c 'wc -l < /tmp/p3c-runs.log 2>/dev/null || echo 0' | Out-String).Trim()
        Invoke-Ctl $pbWin 'PlaybookRun'
        try {
            Wait-Until { $r = Get-Value $pbWin 'PlaybookResult'; ($r -like '*运行未确认*' -or $r -like '*待确认*') -and $r -like '*不会自动重发*' -and $r -like '*可能已发送并生效*' } 'lost run response notice' 12
        } catch {
            Log ("O1 lost-run debug: result=[$(Get-Value $pbWin 'PlaybookResult')] runEnabled=$((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) proxy=[$(Proxy-Stats | ConvertTo-Json -Compress -Depth 4)]")
            throw
        }
        Start-Sleep -Milliseconds 600
        $lostAfter = (& docker.exe exec $script:containerName /bin/sh -c 'wc -l < /tmp/p3c-runs.log 2>/dev/null || echo 0' | Out-String).Trim()
        $lostPosts = Proxy-Count '/playbooks/run' 'POST'
        if ([int]$lostAfter -ne [int]$lostBefore + 1) { throw "lost run side effect expected once: $lostBefore -> $lostAfter" }
        if ($lostPosts -ne 1) { throw "lost run resent automatically: posts=$lostPosts" }
        if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run enabled after unknown run result' }
        Log "O1 lost Run response: side effect once ($lostBefore -> $lostAfter), POSTs=$lostPosts, notice=[$((Get-Value $pbWin 'PlaybookResult') -replace '\s+',' ')]"
        Proxy-Clear

        # Reload failure: 409 then list reload GET /playbooks dropped -> no false "reloaded" claim.
        [void](Api 'Post' 'playbooks' (Playbook-Definition 'P3C B' 'echo run-{{tag}}-B >> /tmp/p3c-runs.log'))
        Proxy-Set @{ '/playbooks' = @{ exact = $true; mode = 'drop'; method = 'GET' } }
        Invoke-Ctl $pbWin 'PlaybookDryRun'
        Wait-Until { $r = Get-Value $pbWin 'PlaybookResult'; $r -like '*409*' -and $r -like '*重新加载最新定义失败*' } '409 reload failure notice' 10
        Start-Sleep -Milliseconds 700
        $failRes = Get-Value $pbWin 'PlaybookResult'
        if ($failRes -like '*已重新加载*') { throw "reload failure falsely claimed reloaded: $failRes" }
        if ((Get-Value $pbWin 'PlaybookDescription') -ne 'P3C A') { throw 'reload failure overwrote draft' }
        if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run enabled after failed reload' }
        Log "O1 reload failure: notice says failure, not reloaded; draft preserved; Run disabled; text=[$($failRes -replace '\s+',' ')]"
        Proxy-Clear
        Invoke-Ctl $pbWin 'PlaybookDryRun'
        Wait-Until { (Get-Value $pbWin 'PlaybookDescription') -eq 'P3C B' -and (Get-Value $pbWin 'PlaybookResult') -like '*已重新加载最新定义*' } 'reload succeeds after network restored' 10
        if ((Get-Value $pbWin 'PlaybookResult') -notlike '*409*') { throw 'successful reload missing 409 reason' }

        # Target deleted: preview/run returns 404 -> clears selection with distinct deleted notice.
        [void](Api 'Delete' 'playbooks/p3c-run')
        Invoke-Ctl $pbWin 'PlaybookDryRun'
        Wait-Until { $r = Get-Value $pbWin 'PlaybookResult'; $r -like '*未找到*' -and $r -like '*删除*' -and $r -like '*已清除选择*' } 'missing target deleted notice' 10
        Start-Sleep -Milliseconds 700
        $delRes = Get-Value $pbWin 'PlaybookResult'
        if ($delRes -notlike '*未找到*' -or (Get-Value $pbWin 'PlaybookName').Length -ne 0) { throw "deleted target state not cleared: [$delRes] name=[$(Get-Value $pbWin 'PlaybookName')]" }
        if ((Get-Ctl $pbWin 'PlaybookDelete').Current.IsEnabled) { throw 'Delete enabled with no selection' }
        Log ("O1 target deleted (daemon playbook not found): distinct notice, selection/draft cleared, Run/Delete disabled; text=[$($delRes -replace '\s+',' ')]")

        # Stale delayed preview replies must not overwrite a new selection or an edited draft.
        [void](Api 'Post' 'playbooks' $origA)
        try { $pbWin.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close() } catch { }
        Start-Sleep -Milliseconds 500
        $pbWin = Open-PlaybooksWindow
        Select-ListChild $pbWin 'PlaybookList' 'p3c-run'
        Wait-Until { (Get-Value $pbWin 'PlaybookSteps') -like '*echo run-{{tag}}*' } 'reopened p3c-run' 8
        Proxy-Reset
        Proxy-Set @{ '/playbooks/p3c-run/dry-run' = @{ exact = $true; mode = 'delay'; seconds = 2; method = 'POST' } }
        Set-Value $pbWin 'PlaybookParams' 'tag=A'
        Invoke-Ctl $pbWin 'PlaybookDryRun'
        Start-Sleep -Milliseconds 200
        Select-ListChild $pbWin 'PlaybookList' 'p3c-other'
        Wait-Until { (Get-Value $pbWin 'PlaybookDescription') -eq 'P3C other' } 'switched to other while preview pending' 5
        Start-Sleep -Milliseconds 2600
        if ((Get-Value $pbWin 'PlaybookDescription') -ne 'P3C other') { throw 'stale preview changed selected document' }
        if ((Get-Value $pbWin 'PlaybookResult') -like '*echo run-A*') { throw 'stale preview wrote result into other document' }
        if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run enabled on other doc after stale preview' }
        Log 'O1 stale delayed preview after switching to another playbook: selection/draft/notice untouched'
        # Edit draft while delayed preview is pending
        Select-ListChild $pbWin 'PlaybookList' 'p3c-run'
        Wait-Until { (Get-Value $pbWin 'PlaybookDescription') -eq 'P3C A' } 'back to p3c-run' 5
        Proxy-Reset
        Proxy-Set @{ '/playbooks/p3c-run/dry-run' = @{ exact = $true; mode = 'delay'; seconds = 2; method = 'POST' } }
        Set-Value $pbWin 'PlaybookParams' 'tag=A'
        Invoke-Ctl $pbWin 'PlaybookDryRun'
        Start-Sleep -Milliseconds 200
        Set-Value $pbWin 'PlaybookDescription' 'DRAFT-EDIT'
        Start-Sleep -Milliseconds 2600
        if ((Get-Value $pbWin 'PlaybookDescription') -ne 'DRAFT-EDIT') { throw 'stale preview overwrote edited draft' }
        if ((Get-Value $pbWin 'PlaybookResult') -like '*echo run-A*') { throw 'stale preview wrote notice over edit' }
        if ((Get-Ctl $pbWin 'PlaybookRun').Current.IsEnabled) { throw 'Run enabled after stale preview with edit' }
        Proxy-Clear
        Log 'O1 stale delayed preview after operator edited draft: draft and cleared notice preserved'
        Snap (Join-Path $shots '15-playbooks-o1.png')
        try { $pbWin.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close() } catch { }
        Start-Sleep -Milliseconds 500
        Pass 'O1 playbook 409/404 notice: survives reload, distinct reload-failure/deleted states, stale replies never override selection/draft/notice, double-click and lost response run once'
    }

    $script:step = 'O3'
    # ============================================================ O3 management write wait/cancel
    if (Want 'O3') {
        Open-Settings '配置与同步'
        Wait-Text $win 'ConfigStatus' '*配置*' 'config pane loaded'

        # ---- O3-1 slow but eventually successful import: feedback, elapsed, target, stop button
        $b1 = Write-ImportBundle 'imp-slow' 'p3c-slow-imp'
        Preview-Import $b1
        Proxy-Reset
        Proxy-Set @{ '/config/import' = @{ exact = $true; mode = 'delay'; seconds = 2.5; method = 'POST' } }
        $sw1 = [Diagnostics.Stopwatch]::StartNew()
        Invoke-Ctl $win 'ConfigImportApply'
        Wait-DialogOpen
        $body1 = Get-CtlText $win 'ManagementDialogBody'
        if ($body1 -notlike '*p3c-slow-imp*') { throw "import confirm body missing target host: $body1" }
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        $t0 = $sw1.ElapsedMilliseconds
        Wait-Until { (Get-CtlText $win 'ManagementDialogMessage') -like '*正在提交给 daemon*' -and (Get-CtlText $win 'ManagementDialogMessage') -like '*imp-slow.json*' } 'import first feedback' 3
        $firstFeedback = $sw1.ElapsedMilliseconds - $t0
        Wait-Until {
            $m = Get-CtlText $win 'ManagementDialogMessage'
            $m -like '*仍在等待*' -and $m -like '*已等待 *' -and $m -like '*停止等待*' -and $m -like '*imp-slow.json*' -and $m -like '*可能已生效*'
        } 'import elapsed feedback' 5
        $elapsedMs = $sw1.ElapsedMilliseconds - $t0
        $stopBtn = Get-StopButton
        if (!$stopBtn -or $stopBtn.Current.IsEnabled -ne $true) { throw 'stop-wait button not enabled during slow import' }
        $stopLabel = "$($stopBtn.Current.Name) $($stopBtn.Current.HelpText)"
        if ($stopLabel -notlike '*停止等待*') { throw "stop button label: $stopLabel" }
        Wait-DialogClosed 10
        $totalMs = $sw1.ElapsedMilliseconds - $t0
        Wait-Until { (Get-CtlText $win 'ConfigStatus') -like '*daemon 响应*' } 'slow import result' 8
        Wait-Text $win 'ConfigReadback' '*全部已生效*' 'slow import readback'
        $cSlow = Host-Count 'p3c-slow-imp'
        $pSlow = Proxy-Count '/config/import' 'POST'
        if ($cSlow -ne 1 -or $pSlow -ne 1) { throw "slow import count host=$cSlow posts=$pSlow" }
        if ((Get-Ctl $win 'ConfigImportApply').Current.IsEnabled) { throw 'import preview not consumed after slow import' }
        Log "O3 slow import: confirm->first feedback ${firstFeedback}ms, elapsed-feedback ${elapsedMs}ms, completed ${totalMs}ms; stopButton=[$stopLabel]; posts=$pSlow sideEffects(hosts)=$cSlow; readback=[$((Get-CtlText $win 'ConfigReadback') -replace '\s+',' ')]"

        # ---- O3-2 cancel before confirm: zero write and zero import request
        $b2 = Write-ImportBundle 'imp-cancel' 'p3c-cancel-imp'
        Preview-Import $b2
        Proxy-Reset
        Invoke-Ctl $win 'ConfigImportApply'
        Wait-DialogOpen
        Cancel-Dialog
        Wait-Until { (Get-CtlText $win 'ConfigStatus') -like '*已取消导入*' } 'import cancel notice' 5
        $cCancel = Host-Count 'p3c-cancel-imp'
        $pCancel = Proxy-Count '/config/import' 'POST'
        if ($cCancel -ne 0 -or $pCancel -ne 0) { throw "cancel-before-confirm wrote: host=$cCancel posts=$pCancel" }
        if ((Get-Ctl $win 'ConfigImportApply').Current.IsEnabled) { throw 'preview stayed active after cancel' }
        Log 'O3 import cancel before confirm: notice 已取消导入, POSTs=0, hosts changed=0, preview consumed'

        # ---- O3-3 stop waiting after the request was sent (upstream side effect completed)
        $b3 = Write-ImportBundle 'imp-stop' 'p3c-stop-imp'
        Preview-Import $b3
        Proxy-Reset
        Proxy-Set @{ '/config/import' = @{ exact = $true; mode = 'delay'; seconds = 15; method = 'POST' } }
        $sw3 = [Diagnostics.Stopwatch]::StartNew()
        Invoke-Ctl $win 'ConfigImportApply'
        Wait-DialogOpen
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        $t3 = $sw3.ElapsedMilliseconds
        Wait-Until { $m = Get-CtlText $win 'ManagementDialogMessage'; $m -like '*仍在等待*' -and $m -like '*已等待 *' } 'stop-wait import waiting shown' 5
        $waitShownMs = $sw3.ElapsedMilliseconds - $t3
        Snap (Join-Path $shots '15-import-stop-waiting.png')
        $stopClickStart = $sw3.ElapsedMilliseconds
        $stopLabel3 = Click-DialogStop
        Start-Sleep -Milliseconds 600
        Log ("stop-post click: msg=[$((Get-CtlText $win 'ManagementDialogMessage') -replace '\s+',' ')] primary=$([bool](Get-Ctl $win 'PrimaryButton')) stopName=[$((Get-StopButton).Current.Name)] stopEnabled=$((Get-StopButton).Current.IsEnabled)")
        Snap (Join-Path $shots '15b-import-stop-after-click.png')
        Wait-DialogClosed 4
        $exitMs = $sw3.ElapsedMilliseconds - $stopClickStart
        Start-Sleep -Milliseconds 600
        Log ("stop-import post: status=[$((Get-CtlText $win 'ConfigStatus') -replace '\s+',' ')] readback=[$((Get-CtlText $win 'ConfigReadback') -replace '\s+',' ')]")
        Wait-Until { $s = Get-CtlText $win 'ConfigStatus'; $s -like '*已停止等待*' -or $s -like '*导入结果待确认*' } 'import stop-wait notice' 8
        Wait-Until { (Get-CtlText $win 'ConfigReadback') -like '*全部已生效*' } 'stop-wait readback actual state' 10
        $cStop = Host-Count 'p3c-stop-imp'
        $pStop = Proxy-Count '/config/import' 'POST'
        if ($cStop -ne 1 -or $pStop -ne 1) { throw "stop-wait import count host=$cStop posts=$pStop" }
        $statusStop = Get-CtlText $win 'ConfigStatus'
        if ($statusStop -notlike '*可能已发送并生效*' -or $statusStop -notlike '*自动重试*') { throw "stop-wait import wording: $statusStop" }
        if (!$win.Current.IsEnabled) { throw 'window disabled after stop-wait' }
        if ((Get-Ctl $win 'ConfigExport').Current.IsEnabled -ne $true) { throw 'config busy not released after stop-wait' }
        Start-Sleep -Milliseconds 1200
        if ((Proxy-Count '/config/import' 'POST') -ne 1) { throw 'stop-wait import auto-retried' }
        Log "O3 import stop-wait: waiting text at ${waitShownMs}ms; stop->dialog gone ${exitMs}ms; [$($stopLabel3 -replace '\s+',' ')]; POSTs=$pStop sideEffects(host)=$cStop; notice=[$($statusStop -replace '\s+',' ')]; readback=[$((Get-CtlText $win 'ConfigReadback') -replace '\s+',' ')]"
        Proxy-Clear

        # ---- O3-4 double-click confirm sends one import
        $b4 = Write-ImportBundle 'imp-dbl' 'p3c-dbl-imp'
        Preview-Import $b4
        Proxy-Reset
        Proxy-Set @{ '/config/import' = @{ exact = $true; mode = 'delay'; seconds = 1.5; method = 'POST' } }
        Invoke-Ctl $win 'ConfigImportApply'
        Wait-DialogOpen
        DoubleClick-Primary
        Wait-DialogClosed 8
        Wait-Until { (Get-CtlText $win 'ConfigStatus') -like '*daemon 响应*' } 'double-click import result' 8
        $cDbl = Host-Count 'p3c-dbl-imp'
        $pDbl = Proxy-Count '/config/import' 'POST'
        if ($cDbl -ne 1 -or $pDbl -ne 1) { throw "double-click import count host=$cDbl posts=$pDbl" }
        Log "O3 import real double-click Primary: POSTs=$pDbl, hosts added=$cDbl (not duplicated)"
        Proxy-Clear

        # ---- O3-5 lost response after successful import: unknown notice + read-back, no resend
        $b5 = Write-ImportBundle 'imp-lost' 'p3c-lost-imp'
        Preview-Import $b5
        Proxy-Reset
        Proxy-Set @{ '/config/import' = @{ exact = $true; mode = 'drop'; seconds = 0; method = 'POST'; times = 1 } }
        Invoke-Ctl $win 'ConfigImportApply'
        Wait-DialogOpen
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        Wait-Text $win 'ConfigStatus' '*结果待确认*' 'lost import unknown notice' 10
        Wait-Until { (Get-CtlText $win 'ConfigReadback') -like '*全部已生效*' } 'lost import readback' 10
        $cLost = Host-Count 'p3c-lost-imp'
        $pLost = Proxy-Count '/config/import' 'POST'
        if ($cLost -ne 1 -or $pLost -ne 1) { throw "lost import count host=$cLost posts=$pLost" }
        $noticeLost = Get-CtlText $win 'ConfigStatus'
        if ($noticeLost -notlike '*未完整成功*' -or $noticeLost -notlike '*结果待确认*' -or $noticeLost -like '*已重新提交*') { throw "lost import wording: $noticeLost" }
        if ((Get-Ctl $win 'ConfigImportApply').Current.IsEnabled) { throw 'preview re-enabled after lost import' }
        Start-Sleep -Milliseconds 1000
        if ((Proxy-Count '/config/import' 'POST') -ne 1) { throw 'lost import auto-retried' }
        Log "O3 import lost response: POSTs=$pLost (no resend), host added=$cLost, status=[$($noticeLost -replace '\s+',' ')], readback=[$((Get-CtlText $win 'ConfigReadback') -replace '\s+',' ')]"
        Proxy-Clear

        # ---- O3-6 read-back failure after import: unknown result plus explicit read-back failure
        $b6 = Write-ImportBundle 'imp-rbfail' 'p3c-rbfail-imp'
        Preview-Import $b6
        Proxy-Reset
        Proxy-Set @{ '/config/export' = @{ exact = $true; mode = 'drop'; seconds = 0; method = 'GET' } }
        Invoke-Ctl $win 'ConfigImportApply'
        Wait-DialogOpen
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        Wait-Until { (Get-CtlText $win 'ConfigStatus') -like '*daemon 响应*' } 'readback-fail import result' 8
        Wait-Text $win 'ConfigReadback' '*无法回读实际状态*' 'readback failure wording' 10
        $cRbf = Host-Count 'p3c-rbfail-imp'
        $pRbf = Proxy-Count '/config/import' 'POST'
        $pExp = Proxy-Count '/config/export' 'GET'
        if ($cRbf -ne 1 -or $pRbf -ne 1 -or $pExp -lt 1) { throw "readback fail counts host=$cRbf import=$pRbf export=$pExp" }
        if ((Get-Ctl $win 'ConfigExport').Current.IsEnabled -ne $true) { throw 'config busy stuck after readback failure' }
        Log "O3 import read-back failure: import POSTs=$pRbf host=$cRbf; export GETs=$pExp; readback=[$((Get-CtlText $win 'ConfigReadback') -replace '\s+',' ')]"
        Proxy-Clear

        # ---- O3/V4 instance switch while confirm is open: no write to the new instance, preview invalidated, UI recovers
        $script:step = 'O3 instance switch'
        $b7 = Write-ImportBundle 'imp-switch' 'p3c-switch-imp'
        Preview-Import $b7
        Proxy-Reset
        Invoke-Ctl $win 'ConfigImportApply'
        Wait-DialogOpen
        $oldPid = $script:daemonPid
        $newPid = Restart-DaemonProcess
        if ($newPid -eq $oldPid) { throw 'daemon restart produced same pid' }
        # Wait for the app to detect the replacement daemon (old review stopped -> settings reset
        # closes the overlay) before touching the confirm, so the click cannot race a live old
        # connection and leak a request to the proxy.
        Wait-Until {
            $overlay = Get-Ctl $win 'SettingsOverlay'
            $overlayOpen = $false
            try { $overlayOpen = $overlay -and !$overlay.Current.IsOffscreen -and $overlay.Current.BoundingRectangle.Width -gt 100 } catch { }
            -not $overlayOpen
        } 'app reset settings after daemon instance change' 20
        if (Get-Ctl $win 'PrimaryButton') {
            # The stale confirm may still be on screen after rediscovery; activating it must be
            # refused locally and must not send the old preview to the replacement daemon.
            try { Click-Rect (Wait-Ctl $win 'PrimaryButton' 2).Current.BoundingRectangle } catch { }
        }
        Wait-DialogClosed 8
        Start-Sleep -Milliseconds 400
        # RediscoverReview resets settings and closes the overlay on instance loss; reopen it to
        # read the final notice and confirm stale preview/state is gone.
        if (!(Settings-Visible)) { Send-Keys '^,'; Wait-SettingsVisible 'reopen settings after switch' }
        Select-Category '配置与同步'
        Wait-Until {
            $s = Get-CtlText $win 'ConfigStatus'
            $s -like '*更换*' -or $s -like '*变更*' -or $s -like '*实例*'
        } "instance switch notice (status=[$(Get-CtlText $win 'ConfigStatus')])" 12
        $noticeSwitch = Get-CtlText $win 'ConfigStatus'
        $cSwitch = Host-Count 'p3c-switch-imp'
        $pSwitch = Proxy-Count '/config/import' 'POST'
        if ($cSwitch -ne 0) { throw "instance-switch import wrote to new instance: host count=$cSwitch" }
        if ($pSwitch -ne 0) { throw "instance-switch import sent a POST to new instance: posts=$pSwitch" }
        # Prove the UI rediscovered and is connected to the replacement daemon.
        if (Settings-Visible) { Close-Settings }
        Open-Palette; Palette-Go '管理'
        Wait-Until { (Get-CtlText $win 'ManagementStatus') -like "*daemon $newPid*" } 'new daemon instance discovered' 15
        Send-Keys '^,'
        Wait-SettingsVisible 'reopen settings after switch'
        Select-Category '配置与同步'
        Wait-Until { (Get-Ctl $win 'ConfigImportApply').Current.IsEnabled -eq $false } 'old import preview invalid after switch' 6
        if ((Get-Ctl $win 'ConfigImportApply').Current.IsEnabled) { throw 'stale preview still confirmable after instance switch' }
        Snap (Join-Path $shots '16-o3-instance-switch.png')
        Log "O3/V4 confirm-open instance switch: pid $oldPid -> $newPid, UI shows management status daemon $newPid; import POSTs=$pSwitch, new-instance host=$cSwitch, notice=[$($noticeSwitch -replace '\s+',' ')]; old preview not confirmable"
        Proxy-Clear

        # ---- WebDAV O3: configure isolated backup target
        Select-Category 'WebDAV 备份'
        Wait-Text $win 'WebDavStatusText' '*配置*' 'webdav pane loaded'
        Set-Value $win 'WebDavUrl' $davBase
        Set-Check $win 'WebDavEnabled' $true
        Set-Value $win 'WebDavUsername' 'davuser'
        Set-Value $win 'WebDavRemotePath' '/p3c/upload-slow.json'
        Set-Secret $win 'WebDavPassword' 'davpass'
        Set-Secret $win 'WebDavSyncPassword' 'sync-secret-1'
        Invoke-Ctl $win 'WebDavSave'
        Wait-Text $win 'WebDavNotice' '*已保存 WebDAV 配置*' 'webdav config saved'
        Wait-Until { (Get-Ctl $win 'WebDavPush').Current.IsEnabled } 'webdav push enabled' 8

        # ---- O3-7 slow upload succeeds with feedback + elapsed
        Proxy-Reset
        Proxy-Set @{ '/webdav/push' = @{ exact = $true; mode = 'delay'; seconds = 2.5; method = 'POST' } }
        $swU = [Diagnostics.Stopwatch]::StartNew()
        Invoke-Ctl $win 'WebDavPush'
        Wait-DialogOpen
        if ((Get-CtlText $win 'ManagementDialogBody') -notlike '*remote*' -and (Get-CtlText $win 'ManagementDialogBody') -notlike '*远端路径*') { throw 'upload confirm body missing remote path' }
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        $tU = $swU.ElapsedMilliseconds
        Wait-Text $win 'ManagementDialogMessage' '*正在提交给 daemon*' 'upload first feedback' 3
        $uFirst = $swU.ElapsedMilliseconds - $tU
        Wait-Text $win 'ManagementDialogMessage' '*仍在等待*' 'upload elapsed feedback' 5
        $uElapsed = $swU.ElapsedMilliseconds - $tU
        if ((Get-CtlText $win 'ManagementDialogMessage') -notlike '*upload-slow.json*') { throw "upload waiting message missing remote target: [$((Get-CtlText $win 'ManagementDialogMessage') -replace '\s+',' ')]" }
        if (!$win.Current.IsEnabled -or (Get-StopButton).Current.IsEnabled -ne $true) { throw 'upload stop button unavailable' }
        Wait-DialogClosed 10
        $uTotal = $swU.ElapsedMilliseconds - $tU
        Wait-Text $win 'WebDavNotice' '*上传成功*' 'upload slow success notice' 8
        $pU = Proxy-Count '/webdav/push' 'POST'
        if ($pU -ne 1 -or !(Dav-Has '/p3c/upload-slow.json')) { throw "upload slow posts=$pU dav=$((Dav-Has '/p3c/upload-slow.json'))" }
        Log "O3 slow upload: confirm->first feedback ${uFirst}ms, elapsed-feedback ${uElapsed}ms, done ${uTotal}ms; POSTs=$pU; DAV object=/p3c/upload-slow.json present; notice=[$((Get-CtlText $win 'WebDavNotice') -replace '\s+',' ')]"
        Proxy-Clear

        # ---- O3-8 upload cancel before confirm zero request / zero remote change
        Save-WebDavRemote '/p3c/upload-cancel.json'
        Proxy-Reset
        Invoke-Ctl $win 'WebDavPush'
        Wait-DialogOpen
        Cancel-Dialog
        Wait-Text $win 'WebDavNotice' '*已取消上传*' 'upload cancel notice' 5
        if ((Proxy-Count '/webdav/push' 'POST') -ne 0 -or (Dav-Has '/p3c/upload-cancel.json')) { throw 'upload cancel touched remote' }
        Log 'O3 upload cancel before confirm: POSTs=0, no DAV object, notice 已取消上传'
        Proxy-Clear

        # ---- O3-9 upload stop-wait: unknown result, side effect may exist, no retry
        Save-WebDavRemote '/p3c/upload-stop.json'
        Proxy-Reset
        Proxy-Set @{ '/webdav/push' = @{ exact = $true; mode = 'delay'; seconds = 15; method = 'POST' } }
        $swUS = [Diagnostics.Stopwatch]::StartNew()
        Invoke-Ctl $win 'WebDavPush'
        Wait-DialogOpen
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        Wait-Text $win 'ManagementDialogMessage' '*仍在等待*' 'upload stop-wait waiting shown' 5
        $stopClickU = $swUS.ElapsedMilliseconds
        $stopLabelU = Click-DialogStop
        Wait-DialogClosed 4
        $exitU = $swUS.ElapsedMilliseconds - $stopClickU
        Wait-Until { $n = Get-CtlText $win 'WebDavNotice'; $n -like '*已停止等待上传*' -or $n -like '*上传未确认*' } 'upload stop-wait notice' 8
        $nStopU = Get-CtlText $win 'WebDavNotice'
        if ($nStopU -notlike '*可能已发送并生效*' -or $nStopU -notlike '*结果未知*') { throw "upload stop-wait wording: $nStopU" }
        $pUS = Proxy-Count '/webdav/push' 'POST'
        if ($pUS -ne 1 -or !(Dav-Has '/p3c/upload-stop.json')) { throw "upload stop-wait posts=$pUS dav=$((Dav-Has '/p3c/upload-stop.json'))" }
        if ((Get-Ctl $win 'WebDavSave').Current.IsEnabled -ne $true) { throw 'webdav busy stuck after stop-wait upload' }
        Start-Sleep -Milliseconds 1200
        if ((Proxy-Count '/webdav/push' 'POST') -ne 1) { throw 'upload stop-wait retried' }
        Log "O3 upload stop-wait: stop->dialog gone ${exitU}ms; [$($stopLabelU -replace '\s+',' ')]; POSTs=$pUS; DAV=/p3c/upload-stop.json present; notice=[$($nStopU -replace '\s+',' ')]"
        Proxy-Clear

        # ---- O3-10 upload lost response: dialog unknown result, close, refresh, no retry
        Save-WebDavRemote '/p3c/upload-lost.json'
        Proxy-Reset
        Proxy-Set @{ '/webdav/push' = @{ exact = $true; mode = 'drop'; seconds = 0; method = 'POST'; times = 1 } }
        Invoke-Ctl $win 'WebDavPush'
        Wait-DialogOpen
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        Wait-Text $win 'ManagementDialogMessage' '*结果待确认*' 'upload lost dialog message' 8
        $msgLostU = Get-CtlText $win 'ManagementDialogMessage'
        if ($msgLostU -notlike '*未自动重试*' -or $msgLostU -notlike '*回读核对*') { throw "upload lost dialog wording: $msgLostU" }
        if ((Wait-Ctl $win 'PrimaryButton').Current.IsEnabled) { throw 'upload lost dialog primary re-enabled' }
        Cancel-Dialog
        Wait-Until { $n = Get-CtlText $win 'WebDavNotice'; $n -like '*上传未确认*' } 'upload lost notice after close' 8
        $nLostU = Get-CtlText $win 'WebDavNotice'
        if ($nLostU -notlike '*可能已发送并生效*') { throw "upload lost notice wording: $nLostU" }
        $pLU = Proxy-Count '/webdav/push' 'POST'
        if ($pLU -ne 1 -or !(Dav-Has '/p3c/upload-lost.json')) { throw "upload lost posts=$pLU dav=$((Dav-Has '/p3c/upload-lost.json'))" }
        Log "O3 upload lost response: dialog/notice both say result unknown; POSTs=$pLU; DAV=/p3c/upload-lost.json present; notice=[$($nLostU -replace '\s+',' ')]"
        Proxy-Clear

        # ---- Restore via downloaded id: prepare remote backup containing a sentinel host
        Save-WebDavRemote '/p3c/restore-base.json'
        [void](Api 'Put' 'hosts' @{ intent = 'create'; host = @{ name = 'p3c-restore-sentinel'; host = '127.0.0.3'; port = 22; user = 'u' } })
        Proxy-Reset
        Invoke-Ctl $win 'WebDavPush'
        Wait-DialogOpen
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        Wait-Text $win 'WebDavNotice' '*上传成功*' 'restore base upload' 8
        if (!(Dav-Has '/p3c/restore-base.json')) { throw 'restore base upload missing on DAV' }
        [void](Api 'Delete' 'hosts/p3c-restore-sentinel')
        if ((Host-Count 'p3c-restore-sentinel') -ne 0) { throw 'sentinel not deleted before pull' }
        Invoke-Ctl $win 'WebDavPull'
        Wait-Text $win 'WebDavNotice' '*已下载并校验备份*' 'pull before restore' 10
        $pullText = Get-CtlText $win 'WebDavPullText'
        if ($pullText -notmatch '(download-[0-9A-Za-z-]+)') { throw "no download id after pull: $pullText" }
        $pullId = $Matches[1]
        if (!(Get-Ctl $win 'WebDavRestoreDownload').Current.IsEnabled) { throw 'restore-download disabled after pull' }
        Proxy-Reset
        Proxy-Clear

        # ---- O3-11 restore stop-wait: unknown result, side effect may have happened, snapshot check
        $snapBeforeRestore = @(Api-Array 'Get' 'config/snapshots').Count
        Proxy-Set @{ '/webdav/restore' = @{ exact = $true; mode = 'delay'; seconds = 15; method = 'POST' } }
        Invoke-Ctl $win 'WebDavRestoreDownload'
        Wait-DialogOpen
        if ((Get-CtlText $win 'ManagementDialogBody') -notlike "*$pullId*") { throw 'restore confirm body missing download id' }
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        Wait-Text $win 'ManagementDialogMessage' '*仍在等待*' 'restore stop-wait waiting shown' 5
        if ((Get-CtlText $win 'ManagementDialogMessage') -notlike "*$pullId*") { throw 'restore waiting message missing target download id' }
        $stopClickR = [Diagnostics.Stopwatch]::StartNew()
        $stopLabelR = Click-DialogStop
        Wait-DialogClosed 4
        $exitR = $stopClickR.ElapsedMilliseconds
        Wait-Until { $n = Get-CtlText $win 'WebDavNotice'; $n -like '*已停止等待恢复*' -or $n -like '*恢复未确认*' } 'restore stop-wait notice' 8
        $nStopR = Get-CtlText $win 'WebDavNotice'
        if ($nStopR -notlike '*可能已发送*' -or $nStopR -notlike '*结果未知*') { throw "restore stop-wait wording: $nStopR" }
        $pR = Proxy-Count '/webdav/restore' 'POST'
        $cR = Host-Count 'p3c-restore-sentinel'
        $snapAfter = @(Api-Array 'Get' 'config/snapshots').Count
        if ($pR -ne 1) { throw "restore stop-wait posts=$pR" }
        if ((Get-Ctl $win 'WebDavSave').Current.IsEnabled -ne $true) { throw 'webdav busy stuck after stop-wait restore' }
        Start-Sleep -Milliseconds 1200
        if ((Proxy-Count '/webdav/restore' 'POST') -ne 1) { throw 'restore stop-wait retried' }
        Log "O3 restore stop-wait: stop->dialog gone ${exitR}ms; [$($stopLabelR -replace '\s+',' ')]; POSTs=$pR; sentinel host=$cR; snapshots $snapBeforeRestore->$snapAfter; notice=[$($nStopR -replace '\s+',' ')]"
        Proxy-Clear

        # ---- O3-12 restore lost response: unknown plus sentinel restored, no resend
        if ((Host-Count 'p3c-restore-sentinel') -ne 0) { [void](Api 'Delete' 'hosts/p3c-restore-sentinel') }
        Proxy-Reset
        Proxy-Set @{ '/webdav/restore' = @{ exact = $true; mode = 'drop'; seconds = 0; method = 'POST'; times = 1 } }
        Invoke-Ctl $win 'WebDavRestoreDownload'
        Wait-DialogOpen
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        Wait-Text $win 'ManagementDialogMessage' '*结果待确认*' 'restore lost dialog message' 8
        $msgLostR = Get-CtlText $win 'ManagementDialogMessage'
        if ($msgLostR -notlike '*未自动重试*') { throw "restore lost dialog wording: $msgLostR" }
        Cancel-Dialog
        Wait-Until { $n = Get-CtlText $win 'WebDavNotice'; $n -like '*恢复未确认*' } 'restore lost notice after close' 8
        $nLostR = Get-CtlText $win 'WebDavNotice'
        if ($nLostR -notlike '*可能已发送并生效*') { throw "restore lost notice wording: $nLostR" }
        $pLR = Proxy-Count '/webdav/restore' 'POST'
        $cLR = Host-Count 'p3c-restore-sentinel'
        if ($pLR -ne 1 -or $cLR -ne 1) { throw "restore lost posts=$pLR sentinel=$cLR" }
        if ((Get-Ctl $win 'WebDavSave').Current.IsEnabled -ne $true) { throw 'webdav busy stuck after lost restore' }
        Log "O3 restore lost response: dialog/notice say result unknown; POSTs=$pLR; sentinel restored=$cLR; notice=[$($nLostR -replace '\s+',' ')]"
        Proxy-Clear
        Snap (Join-Path $shots '17-o3-webdav-restore.png')
        Pass 'O3 management waits: import/upload/restore slow-success, cancel zero-write, stop-wait unknown + read-back, double-click once, lost response unknown/no retry, read-back failure, confirm-open instance switch'
    }

    $script:step = 'Clipboard'
    # ============================================================ V5/V6 clipboard race + 413/limits
    if (Want 'Clipboard') {
        Proxy-Clear
        Open-Palette; Palette-Go 'p3c-a'
        try {
            Wait-Until { (Get-CtlText $win 'Bytes') -eq '已收到远端输出' -or (Get-CtlText $win 'PreviewStatus') -like '*SSH*' } 'ssh terminal connected' 20
        } catch {
            Log ("clipboard ssh debug: Bytes=[$(Get-CtlText $win 'Bytes')] Preview=[$(Get-CtlText $win 'PreviewStatus')] focus=[$(Get-CtlText $win 'FocusLabel')] tabs=[$((@(Get-Ctl $win 'SshTabs').FindAll([System.Windows.Automation.TreeScope]::Descendants,[System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object { $_.Current.Name }) -join '|')]")
            throw
        }
        Wait-Until { (Get-CtlText $win 'FocusLabel') -like '*终端已聚焦*' } 'terminal focused' 10
        function Send-Terminal([string]$Command) {
            $input = Wait-Ctl $script:app.Window 'Input'
            $input.SetFocus(); Start-Sleep -Milliseconds 150
            $input.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($Command)
            Send-Keys '{ENTER}'
            Start-Sleep -Milliseconds 700
        }
        function Drag-SelectPane {
            $pane = Wait-Ctl $script:app.Window 'TerminalPaneView1'
            $r = $pane.Current.BoundingRectangle
            $sx = [int]($r.X + 6); $sy = [int]($r.Y + 6)
            $ex = [int]($r.X + [Math]::Min($r.Width - 8, 640)); $ey = [int]($r.Y + [Math]::Min($r.Height - 20, 260))
            Focus-App
            [void][P3CProbe]::SetCursorPos($sx, $sy)
            Start-Sleep -Milliseconds 80
            [P3CProbe]::mouse_event(0x0002, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 60
            for ($i = 1; $i -le 10; $i++) {
                [void][P3CProbe]::SetCursorPos([int]($sx + ($ex - $sx) * $i / 10), [int]($sy + ($ey - $sy) * $i / 10))
                Start-Sleep -Milliseconds 25
            }
            [P3CProbe]::mouse_event(0x0004, 0, 0, 0, [UIntPtr]::Zero)
            Start-Sleep -Milliseconds 220
        }

        Send-Terminal 'echo P3CCLIPA-1111'
        Drag-SelectPane
        Set-Clipboard -Value 'SENTINEL_KEEP_A'
        Proxy-Reset
        Proxy-Set @{ '/redact/clipboard' = @{ exact = $true; mode = 'delay'; seconds = 3; method = 'POST'; times = 1 } }
        Invoke-Ctl $win 'CopyButton'
        Wait-Until { @(Proxy-Stats | Where-Object { $_.path -eq '/redact/clipboard' -and $_.method -eq 'POST' }).Count -ge 1 } 'first clipboard request reached proxy' 3
        if ((Get-Clipboard -Raw) -ne 'SENTINEL_KEEP_A') { throw "slow copy changed clipboard before reply: $(Get-Clipboard -Raw)" }
        # While A is still delayed, clear and copy a different token B in the same pane.
        Send-Terminal 'clear'
        Send-Terminal 'echo P3CCLIPB-2222'
        Drag-SelectPane
        Invoke-Ctl $win 'CopyButton'
        Wait-Until { (Get-CtlText $win 'Bytes') -like '*已复制选区*' -and (Get-Clipboard -Raw).Contains('[REDACTED:B]') } 'fast B copy completed' 5
        $clipAfterB = Get-Clipboard -Raw
        if (!$clipAfterB.Contains('[REDACTED:B]') -or $clipAfterB -like '*P3CCLIPB*') { throw "B copy wrong: [$clipAfterB]" }
        Start-Sleep -Milliseconds 3600
        $clipAfterLateA = Get-Clipboard -Raw
        if ($clipAfterLateA -ne $clipAfterB -or $clipAfterLateA.Contains('[REDACTED:A]')) { throw "late A overwrote B clipboard: [$clipAfterB] -> [$clipAfterLateA]" }
        $reqsClip = @(Proxy-Stats | Where-Object { $_.path -eq '/redact/clipboard' -and $_.method -eq 'POST' })
        if ($reqsClip.Count -ne 2) { throw "clipboard copy request count: $($reqsClip.Count)" }
        Log "V5 same-pane slow A(3s)/fast B: B clipboard=[$($clipAfterB -replace '\s+',' ')]; after late A clipboard unchanged=[$($clipAfterLateA -replace '\s+',' ')]; copy POSTs=$($reqsClip.Count)"
        Proxy-Clear

        # V6: real UI receives JSON 413 and plain-text 413 through the proxy -> clipboard sentinel kept
        Drag-SelectPane
        foreach ($case in @(
            @{ Name = 'json413'; Type = 'application/json'; Body = '{"error":"payload_too_large","message":"text exceeds the 1048576 byte limit"}' },
            @{ Name = 'text413'; Type = 'text/plain'; Body = '413 payload too large' }
        )) {
            Proxy-Reset
            Proxy-Set @{ '/redact/clipboard' = @{ exact = $true; mode = 'respond'; status = 413; method = 'POST'; content_type = $case.Type; body = $case.Body } }
            Set-Clipboard -Value "SENTINEL_$($case.Name)"
            $bytesBefore = Get-CtlText $win 'Bytes'
            Invoke-Ctl $win 'CopyButton'
            Wait-Until { $b = Get-CtlText $win 'Bytes'; $b -like '*复制已取消*' -or $b -like '*脱敏失败*' } 'copy 413 failure notice' 6
            Start-Sleep -Milliseconds 250
            $clip413 = Get-Clipboard -Raw
            if ($clip413 -ne "SENTINEL_$($case.Name)") { throw "$($case.Name) changed clipboard: [$clip413]" }
            if ($clip413 -like '*P3CCLIPB*') { throw "$($case.Name) copied original text" }
            Log "V6 $($case.Name) response via real UI copy: clipboard sentinel kept [$clip413], Bytes=[$((Get-CtlText $win 'Bytes') -replace '\s+',' ')]"
        }
        Proxy-Clear
        # Restore normal copy and verify clipboard redaction still works afterwards.
        Drag-SelectPane
        Invoke-Ctl $win 'CopyButton'
        Wait-Until { (Get-Clipboard -Raw).Contains('[REDACTED:B]') } 'clipboard redaction works after 413 cases' 5

        # V6 direct API boundary: text length is UTF-8 bytes, limit 1 MiB (ASCII and multibyte)
        $mb = 1024 * 1024
        $asciiOk = 'a' * $mb
        $rOk = Api-Raw 'Post' 'redact/clipboard' @{ text = $asciiOk }
        if ($rOk.StatusCode -ne 200 -or ($rOk.Content | ConvertFrom-Json).redacted.Length -ne $mb) { throw "ASCII 1 MiB boundary expected 200: $($rOk.StatusCode) $($rOk.Content.Substring(0,[Math]::Min(120,$rOk.Content.Length)))" }
        $asciiOver = 'a' * ($mb + 1)
        $rOver = Api-Raw 'Post' 'redact/clipboard' @{ text = $asciiOver }
        if ($rOver.StatusCode -ne 413 -or $rOver.Content -notlike '*payload_too_large*') { throw "ASCII 1 MiB+1 expected 413: $($rOver.StatusCode) $($rOver.Content.Substring(0,[Math]::Min(160,$rOver.Content.Length)))" }
        $cjkOk = [string]::new([char]0x4E2D, 349525) # 3 bytes each = 1048575 <= 1 MiB
        $rCjkOk = Api-Raw 'Post' 'redact/clipboard' @{ text = $cjkOk }
        $cjkBytes = [Text.Encoding]::UTF8.GetByteCount($cjkOk)
        if ($rCjkOk.StatusCode -ne 200) { throw "UTF-8 $cjkBytes bytes expected 200: $($rCjkOk.StatusCode) $($rCjkOk.Content.Substring(0,[Math]::Min(120,$rCjkOk.Content.Length)))" }
        $cjkOver = [string]::new([char]0x4E2D, 349526) # 1048578 > 1 MiB
        $rCjkOver = Api-Raw 'Post' 'redact/clipboard' @{ text = $cjkOver }
        $cjkOverBytes = [Text.Encoding]::UTF8.GetByteCount($cjkOver)
        if ($rCjkOver.StatusCode -ne 413 -or $rCjkOver.Content -notlike '*payload_too_large*') { throw "UTF-8 $cjkOverBytes bytes expected 413: $($rCjkOver.StatusCode)" }
        if ($rOver.Content -like '*aaaaaaaa*' -or $rCjkOver.Content -like '*中中中*') { throw '413 error echoed the payload' }
        Log "V6 API boundary: ASCII 1048576 bytes -> 200; ASCII 1048577 -> 413 payload_too_large; UTF-8 $cjkBytes bytes -> 200; UTF-8 $cjkOverBytes -> 413; errors never echo payload"
        Snap (Join-Path $shots '18-v5-v6-clipboard.png')
        Pass 'V5/V6 clipboard: slow A/fast B same pane keeps B clipboard; JSON/plain 413 keep sentinel and never copy original; UTF-8 byte boundary 1 MiB direct API passes and 1 MiB+1 returns 413 payload_too_large'
    }

    # ============================================================ U5 webhook test delivery + latest results
    if (Want 'U5') {
        $script:step = 'U5'
        function Webhook-Ctl([string]$Action, $Body = $null) {
            if ($null -eq $Body) {
                return Invoke-RestMethod "$webhookBase/__ctl/$Action" -NoProxy -TimeoutSec 5
            }
            return Invoke-RestMethod "$webhookBase/__ctl/$Action" -Method Post -NoProxy -TimeoutSec 5 `
                -ContentType 'application/json' -Body ($Body | ConvertTo-Json -Compress)
        }
        function Webhook-Reset([hashtable]$Behavior = @{}) {
            [void](Webhook-Ctl 'reset' @{})
            if ($Behavior.Count -gt 0) { [void](Webhook-Ctl 'set' $Behavior) }
        }
        function Webhook-Count { return [int](Webhook-Ctl 'state').count }
        function Webhook-Request([int]$Index = 0) { return @((Webhook-Ctl 'state').requests)[$Index] }
        function Webhook-Signature([string]$Secret, [string]$Body) {
            $hash = [System.Security.Cryptography.HMACSHA256]::HashData(
                [Text.Encoding]::UTF8.GetBytes($Secret), [Text.Encoding]::UTF8.GetBytes($Body))
            return 'sha256=' + [Convert]::ToHexString($hash).ToLowerInvariant()
        }
        function Get-WebhookConfigApi { return Api 'Get' 'webhook/config' }
        function Get-WebhookStatusApi { return Api 'Get' 'webhook/status' }
        function Wait-WebhookSaved([string]$Url, [string]$NotRevision) {
            $sw = [Diagnostics.Stopwatch]::StartNew()
            do {
                $c = Get-WebhookConfigApi
                $current = if ($null -eq $c.url) { '' } else { [string]$c.url }
                if ($c.revision -ne $NotRevision -and $current -eq $Url) { return $c }
                Start-Sleep -Milliseconds 100
            } while ($sw.Elapsed.TotalSeconds -lt 10)
            throw "TIMEOUT [U5]: webhook config did not save url=[$Url]"
        }
        function Wait-WebhookResult([string]$Like, [string]$Case, [int]$Seconds = 15) {
            Wait-Text $script:app.Window 'WebhookTestResult' $Like $Case $Seconds
        }
        function Scroll-WebhookResults {
            foreach ($id in 'WebhookTestResult','WebhookBusinessResult') {
                try {
                    $e = Get-Ctl $script:app.Window $id
                    if ($e) {
                        $p = $null
                        if ($e.TryGetCurrentPattern([System.Windows.Automation.ScrollItemPattern]::Pattern, [ref]$p)) { $p.ScrollIntoView() }
                    }
                } catch { }
            }
            Start-Sleep -Milliseconds 200
        }
        function Click-WebhookTestConfirm([bool]$DoubleClick = $false) {
            Invoke-Ctl $script:app.Window 'WebhookTestButton'
            Wait-Ctl $script:app.Window 'ManagementDialogBody' 8 | Out-Null
            Wait-Until { $b = Get-CtlText $script:app.Window 'ManagementDialogBody'; $b.Length -gt 20 } 'webhook test confirm body' 5
            if ($DoubleClick) { DoubleClick-Rect (Wait-Ctl $script:app.Window 'PrimaryButton').Current.BoundingRectangle $script:hw }
            else { Click-Rect (Wait-Ctl $script:app.Window 'PrimaryButton').Current.BoundingRectangle $script:hw }
        }

        $webhookUrl = "$webhookBase/hook"
        $webhookSecret = 'whsec-u5-test-secret'
        Webhook-Reset @{}
        Open-Settings 'Webhook 通知'
        Wait-Text $win 'WebhookStatus' '*配置已保存*' 'webhook pane loaded'
        Wait-Ctl $win 'WebhookTestButton' 8 | Out-Null
        if ((Get-Ctl $win 'WebhookCapabilityNote').Current.Name.Length -gt 0 -and (Get-CtlText $win 'WebhookCapabilityNote') -ne '') {
            $note = Get-CtlText $win 'WebhookCapabilityNote'
            if ($note -like '*旧版本*' -or $note -like '*缺少修订*') { throw "new daemon should support webhook.test/status: $note" }
        }
        $initialStatus = Get-WebhookStatusApi
        if ($initialStatus.last_test -ne $null -or $initialStatus.last_business -ne $null) { throw 'fresh webhook status should have null slots' }
        $initialTestText = Get-CtlText $win 'WebhookTestResult'
        if ($initialTestText -notlike '*尚无测试记录*' -and $initialTestText -notlike '*未配置保存的 Webhook URL*') { throw "initial test result text: $initialTestText" }
        if ((Get-CtlText $win 'WebhookBusinessResult') -notlike '*尚无业务投递记录*' -and (Get-CtlText $win 'WebhookBusinessResult') -notlike '*未配置*') { throw "initial business text: $(Get-CtlText $win 'WebhookBusinessResult')" }
        Log "U5 initial: status revision=$($initialStatus.revision) configured=$($initialStatus.configured) last_test=null last_business=null; UI test=[$((Get-CtlText $win 'WebhookTestResult') -replace '\s+',' ')] business=[$((Get-CtlText $win 'WebhookBusinessResult') -replace '\s+',' ')]"

        # Draft edit must prompt to save instead of sending the draft target.
        Set-Value $win 'WebhookUrl' $webhookUrl
        Wait-Text $win 'WebhookDraftHint' '*草稿已修改*' 'draft hint after URL edit' 5
        Invoke-Ctl $win 'WebhookTestButton'
        Wait-WebhookResult '*草稿已修改*尚未保存*' 'draft blocks test' 6
        if (Get-Ctl $win 'PrimaryButton') { throw 'draft test opened a confirmation dialog' }
        if ((Webhook-Count) -ne 0) { throw 'draft test reached the receiver' }
        Log 'U5 draft: editing URL shows save-first hint; Test sends nothing and opens no confirm dialog'

        # Save target + exec_completed subscription + signing secret.
        Set-Check $win 'WebhookEventApproval' $false
        Set-Check $win 'WebhookEventCompleted' $true
        Set-Secret $win 'WebhookSecret' $webhookSecret
        Invoke-Ctl $win 'WebhookSave'
        $cfgA = Wait-WebhookSaved $webhookUrl $initialStatus.revision
        Wait-Until { $t = Get-CtlText $win 'WebhookStatus'; $t -like "*修订 $($cfgA.revision.Substring(0,8))*" -and $t -like '*已订阅 1 个事件*' -and $t -like '*密钥已设置（不回显）*' } 'webhook saved summary' 10
        if ((Get-CtlText $win 'WebhookDraftHint') -ne '') { throw "draft hint not cleared after save: $(Get-CtlText $win 'WebhookDraftHint')" }
        if ($cfgA.revision.Length -ne 32 -or $cfgA.url -ne $webhookUrl -or ($cfgA.events -join ',') -ne 'exec_completed') { throw "saved config mismatch: rev=$($cfgA.revision) url=$($cfgA.url) events=$($cfgA.events -join ',')" }
        if ((Webhook-Count) -ne 0) { throw 'saving webhook config triggered an outbound request' }
        $paneText = @((Wait-Ctl $win 'SettingsOverlay').FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | ForEach-Object { "$($_.Current.Name) $($_.Current.HelpText)" }) -join ' '
        if ($paneText -match [regex]::Escape($webhookSecret)) { throw 'webhook signing secret echoed in settings UI text' }
        if ((Get-WebhookStatusApi).last_test -ne $null) { throw 'save created a test record' }
        Log "U5 save: revision=$($cfgA.revision.Substring(0,8))… url saved, 1 subscribed event, secret kept but not echoed; save sent 0 requests"

        # 204 delivered with a real double-click on confirm: exactly one request, signature + synthetic payload.
        Webhook-Reset @{ mode = 'respond'; status = 204 }
        Invoke-Ctl $win 'WebhookTestButton'
        Wait-Ctl $win 'ManagementDialogBody' 8 | Out-Null
        Wait-Until { $b = Get-CtlText $win 'ManagementDialogBody'; $b.Length -gt 20 } 'test confirm body' 5
        $confirmBody = Get-CtlText $win 'ManagementDialogBody'
        $redacted = "http://127.0.0.1:$webhookPort/…（路径与参数已隐藏）"
        if ($confirmBody -notlike "*$redacted*") { throw "confirm body missing redacted target [$redacted]: $confirmBody" }
        if ($confirmBody -notlike "*$($cfgA.revision.Substring(0,8))*") { throw "confirm body missing revision prefix: $confirmBody" }
        if ($confirmBody -notlike '*webhook_test*' -or $confirmBody -notlike '*不会自动重试*') { throw "confirm body missing synthetic/no-retry wording: $confirmBody" }
        if ($confirmBody -like "*$webhookUrl*" -or $confirmBody -like "*$webhookSecret*") { throw 'confirm body leaked full URL or secret' }
        if ((Webhook-Count) -ne 0) { throw 'opening the confirm dialog sent a request before confirmation' }
        DoubleClick-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        Wait-DialogClosed 15
        Wait-WebhookResult '*成功*HTTP 204*' '204 test result' 15
        Wait-Until { (Webhook-Count) -ge 1 } '204 receiver request' 8
        Start-Sleep -Milliseconds 700
        if ((Webhook-Count) -ne 1) { throw "double-click sent $(Webhook-Count) requests" }
        $req = Webhook-Request 0
        if ($req.method -ne 'POST' -or $req.path -ne '/hook') { throw "receiver request wrong: $($req.method) $($req.path)" }
        $expectedSig = Webhook-Signature $webhookSecret $req.body
        if ($req.headers.'x-agent2ssh-signature' -ne $expectedSig) { throw "signature mismatch: got [$($req.headers.'x-agent2ssh-signature')] want [$expectedSig]" }
        $payload = $req.body | ConvertFrom-Json
        if ($payload.event -ne 'webhook_test' -or $payload.test -ne $true -or $payload.host -ne 'agent2ssh') { throw "synthetic payload mismatch: $($req.body)" }
        $st204 = Get-WebhookStatusApi
        if ($st204.last_test.result -ne 'delivered' -or $st204.last_test.http_status -ne 204 -or $st204.last_test.kind -ne 'test' -or $st204.last_test.event -ne 'webhook_test') { throw "status last_test mismatch: $($st204.last_test | ConvertTo-Json -Compress)" }
        if ($st204.last_business -ne $null) { throw 'test delivery touched last_business' }
        $rawStatus204 = Api-Raw 'Get' 'webhook/status'
        $atRaw = [regex]::Match($rawStatus204.Content, '"at"\s*:\s*"([^"]+)"').Groups[1].Value
        $uiTime = [DateTimeOffset]::Parse($atRaw, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind).ToLocalTime().ToString('yyyy-MM-dd HH:mm:ss')
        if ((Get-CtlText $win 'WebhookTestResult') -notlike "*$uiTime*") { throw "test result time mismatch: want $uiTime got [$(Get-CtlText $win 'WebhookTestResult')]" }
        if ((Get-CtlText $win 'WebhookBusinessResult') -notlike '*尚无业务投递记录*') { throw "business slot should stay empty: $(Get-CtlText $win 'WebhookBusinessResult')" }
        Scroll-WebhookResults
        Snap (Join-Path $shots '19-u5-webhook-204.png')
        Log "U5 204: confirm showed redacted target + revision; double-click sent exactly 1 signed synthetic POST; result=delivered HTTP 204 at $($st204.last_test.at); UI time $uiTime; last_business untouched"

        # HTTP 500 from receiver.
        Webhook-Reset @{ mode = 'respond'; status = 500 }
        Click-WebhookTestConfirm
        Wait-DialogClosed 15
        Wait-WebhookResult '*失败*HTTP 500*' '500 test result' 12
        Wait-Until { (Webhook-Count) -ge 1 } '500 receiver request' 8
        $st500 = Get-WebhookStatusApi
        if ($st500.last_test.result -ne 'http_error' -or $st500.last_test.http_status -ne 500) { throw "500 status mismatch: $($st500.last_test | ConvertTo-Json -Compress)" }
        Log "U5 HTTP 500: receiver got 1 POST; delivery.result=http_error http_status=500; UI=[$((Get-CtlText $win 'WebhookTestResult') -replace '\s+',' ')]"

        # Connection refused: save a closed loopback target through the UI (secret left blank keeps stored secret).
        $closedPort = Get-FreePort
        $revBeforeClosed = (Get-WebhookConfigApi).revision
        Set-Value $win 'WebhookUrl' "http://127.0.0.1:$closedPort/hook"
        Invoke-Ctl $win 'WebhookSave'
        $cfgClosed = Wait-WebhookSaved "http://127.0.0.1:$closedPort/hook" $revBeforeClosed
        Wait-Until { $t = Get-CtlText $win 'WebhookStatus'; $t -like "*修订 $($cfgClosed.revision.Substring(0,8))*" -and $t -like "*:$closedPort/…*" } 'closed-port config reflected' 10
        Wait-WebhookResult '*尚无测试记录*' 'save clears old test result' 8
        if ($cfgClosed.secret -ne $webhookSecret) { throw 'blank secret field did not keep the stored secret' }
        if ($cfgClosed.revision -eq $cfgA.revision) { throw 'config revision did not change after URL change' }
        if ((Get-WebhookStatusApi).last_test -ne $null) { throw 'new revision still exposes old test record' }
        Click-WebhookTestConfirm
        Wait-DialogClosed 15
        Wait-WebhookResult '*失败*无法连接接收端*' 'connect refused result' 12
        $stConn = Get-WebhookStatusApi
        if ($stConn.last_test.result -ne 'connect_failed' -or $stConn.last_test.http_status -ne $null) { throw "connect_failed mismatch: $($stConn.last_test | ConvertTo-Json -Compress)" }
        if ((Webhook-Count) -ne 1) { throw 'connection-refused test reached the unrelated receiver' }
        Log "U5 connect refused: UI save changed revision $($cfgClosed.revision.Substring(0,8))… and cleared old test record; blank secret kept; result=connect_failed (http_status null); receiver requests still 1"

        # Timeout (daemon 10 s timeout, receiver sleeps 12 s).
        $revBeforeRestore = (Get-WebhookConfigApi).revision
        Set-Value $win 'WebhookUrl' $webhookUrl
        Invoke-Ctl $win 'WebhookSave'
        $cfgRestore = Wait-WebhookSaved $webhookUrl $revBeforeRestore
        Wait-Until { $t = Get-CtlText $win 'WebhookStatus'; $t -like "*修订 $($cfgRestore.revision.Substring(0,8))*" -and $t -like "*:$webhookPort/…*" } 'receiver config reflected' 10
        Webhook-Reset @{ mode = 'respond'; status = 204; delay_ms = 12000 }
        Invoke-Ctl $win 'WebhookTestButton'
        Wait-Ctl $win 'ManagementDialogBody' 8 | Out-Null
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        Wait-Until { (Get-CtlText $win 'ManagementDialogMessage') -like '*仍在等待*' } 'timeout waiting feedback' 4
        if ((Get-CtlText $win 'WebhookTestResult') -notlike '*投递中*') { throw "in-flight result text missing: $(Get-CtlText $win 'WebhookTestResult')" }
        Wait-DialogClosed 25
        Wait-WebhookResult '*失败*超时*' 'timeout test result' 12
        Wait-Until { (Webhook-Count) -ge 1 } 'timeout receiver request' 8
        $stTimeout = Get-WebhookStatusApi
        if ($stTimeout.last_test.result -ne 'timeout' -or $stTimeout.last_test.http_status -ne $null) { throw "timeout mismatch: $($stTimeout.last_test | ConvertTo-Json -Compress)" }
        Scroll-WebhookResults
        Snap (Join-Path $shots '20-u5-webhook-timeout.png')
        Log "U5 timeout: waiting feedback shown; 10s timeout -> result=timeout; receiver received the request once; UI=[$((Get-CtlText $win 'WebhookTestResult') -replace '\s+',' ')]"

        # Unknown outcome: receiver accepts then drops before responding.
        Webhook-Reset @{ mode = 'drop' }
        Click-WebhookTestConfirm
        Wait-DialogClosed 15
        Wait-WebhookResult '*结果未知*可能已发送*' 'unknown test result' 12
        Wait-Until { (Webhook-Count) -ge 1 } 'drop receiver request' 8
        $stUnknown = Get-WebhookStatusApi
        if ($stUnknown.last_test.result -ne 'unknown') { throw "unknown mismatch: $($stUnknown.last_test | ConvertTo-Json -Compress)" }
        if ((Get-CtlText $win 'WebhookTestResult') -notlike '*不会自动重试*') { throw 'unknown result missing no-retry wording' }
        Webhook-Reset @{}
        Log "U5 unknown: receiver dropped before response -> result=unknown, UI says result unknown/no auto-retry"

        # Config changed by another client while the confirm is open: 409, nothing sent, UI reloads config.
        $cfgNow = Get-WebhookConfigApi
        $revBeforeConflict = $cfgNow.revision
        Webhook-Reset @{ mode = 'respond'; status = 204 }
        Invoke-Ctl $win 'WebhookTestButton'
        Wait-Ctl $win 'ManagementDialogBody' 8 | Out-Null
        Wait-Until { $b = Get-CtlText $win 'ManagementDialogBody'; $b.Length -gt 20 } 'conflict confirm body' 5
        if ((Get-CtlText $win 'ManagementDialogBody') -notlike "*$($revBeforeConflict.Substring(0,8))*") { throw 'confirm body lacks current revision prefix' }
        $changedUrl = "$webhookBase/hook-changed"
        $savedB = Api 'Put' 'webhook/config' @{ url = $changedUrl; events = @('exec_completed'); secret = $cfgNow.secret }
        if ($savedB.revision -eq $revBeforeConflict) { throw 'external config change did not change revision' }
        Click-Rect (Wait-Ctl $win 'PrimaryButton').Current.BoundingRectangle $script:hw
        Wait-DialogClosed 15
        Wait-WebhookResult '*配置已被他端更改*未发送*' 'conflict notice' 12
        Wait-Until { $t = Get-CtlText $win 'WebhookStatus'; $t -like "*修订 $($savedB.revision.Substring(0,8))*" } 'conflict reloaded config' 10
        if ((Get-Value $win 'WebhookUrl') -ne $changedUrl) { throw "UI did not reload changed URL: $(Get-Value $win 'WebhookUrl')" }
        if ((Webhook-Count) -ne 0) { throw 'stale confirmation sent a request after config change' }
        Start-Sleep -Milliseconds 1200
        if ((Webhook-Count) -ne 0) { throw 'conflict path auto-resent the test' }
        $stConflict = Get-WebhookStatusApi
        if ($stConflict.revision -ne $savedB.revision -or $stConflict.last_test -ne $null) { throw 'conflict status mismatch' }
        Log "U5 config changed: external PUT changed revision to $($savedB.revision.Substring(0,8))… while confirm open; 409 refused, 0 requests, no auto-retry; UI reloaded new URL/revision and asks to confirm again"

        # Restore receiver target through UI, then trigger a real subscribed exec_completed event.
        $revBeforeBiz = (Get-WebhookConfigApi).revision
        Set-Value $win 'WebhookUrl' $webhookUrl
        Set-Check $win 'WebhookEventApproval' $false
        Set-Check $win 'WebhookEventCompleted' $true
        Invoke-Ctl $win 'WebhookSave'
        $cfgBiz = Wait-WebhookSaved $webhookUrl $revBeforeBiz
        Wait-Until { $t = Get-CtlText $win 'WebhookStatus'; $t -like "*修订 $($cfgBiz.revision.Substring(0,8))*" -and $t -like "*:$webhookPort/…*" -and $t -like '*已订阅 1 个事件*' } 'business config reflected' 10
        Webhook-Reset @{ mode = 'respond'; status = 204 }
        $execResp = Api-Raw 'Post' 'local-exec' @{ host = 'local'; command = 'echo U5-WEBHOOK-BUSINESS'; timeout_secs = 20 }
        if ($execResp.StatusCode -ne 200) { throw "local-exec for webhook business event failed: $($execResp.StatusCode) $($execResp.Content)" }
        Wait-Until { (Webhook-Count) -ge 1 } 'business receiver request' 12
        Wait-Until { $s = Get-WebhookStatusApi; $s.last_business -ne $null -and $s.last_business.result -eq 'delivered' } 'business delivery recorded' 10
        $stBiz = Get-WebhookStatusApi
        if ($stBiz.last_business.event -ne 'exec_completed' -or $stBiz.last_business.http_status -ne 204 -or $stBiz.last_business.kind -ne 'business') { throw "business record mismatch: $($stBiz.last_business | ConvertTo-Json -Compress)" }
        if ($stBiz.last_test -ne $null) { throw 'business event overwrote last_test' }
        $bizReq = Webhook-Request 0
        $bizPayload = $bizReq.body | ConvertFrom-Json
        if ($bizPayload.event -ne 'exec_completed' -or $bizPayload.test -eq $true) { throw "business payload mismatch: $($bizReq.body)" }
        if ($bizReq.headers.'x-agent2ssh-signature' -ne (Webhook-Signature $webhookSecret $bizReq.body)) { throw 'business delivery signature mismatch' }
        Invoke-Ctl $win 'WebhookRefresh'
        Wait-Text $win 'WebhookBusinessResult' '*成功*HTTP 204*exec_completed*' 'business UI result' 10
        Wait-WebhookResult '*尚无测试记录*' 'test slot still empty after business event' 8
        Scroll-WebhookResults
        Snap (Join-Path $shots '21-u5-webhook-business.png')
        Log "U5 real subscribed event: local-exec echo completed -> 1 signed exec_completed POST (no test flag); last_business=delivered HTTP 204; last_test stays null; UI business result shows success, test result stays empty"

        # Service restart: config/revision survive, in-memory test/business records clear.
        # Leave an unsaved draft in a settings field to prove W3R-07 clears old settings state.
        Set-Value $win 'WebhookUrl' 'http://127.0.0.1:9/u5-draft-must-clear'
        Wait-Text $win 'WebhookDraftHint' '*草稿已修改*' 'draft before restart' 5
        $revBeforeRestart = (Get-WebhookConfigApi).revision
        $oldPid = $script:daemonPid
        $newPid = Restart-DaemonProcess
        if ($newPid -eq $oldPid) { throw 'daemon restart produced same pid' }
        Wait-Until {
            $overlay = Get-Ctl $win 'SettingsOverlay'
            $overlayOpen = $false
            try { $overlayOpen = $overlay -and !$overlay.Current.IsOffscreen -and $overlay.Current.BoundingRectangle.Width -gt 100 } catch { }
            -not $overlayOpen
        } 'app reset settings after daemon restart (U5)' 20
        if (Settings-Visible) { Close-Settings }
        Open-Palette; Palette-Go '管理'
        Wait-Until { (Get-CtlText $win 'ManagementStatus') -like "*daemon $newPid*" } 'new daemon rediscovered (U5)' 15
        Send-Keys '^,'
        Wait-SettingsVisible 'reopen settings after restart (U5)'
        Select-Category 'Webhook 通知'
        Wait-Text $win 'WebhookStatus' '*配置已保存*' 'webhook reloaded after restart' 10
        Wait-Until { $t = Get-CtlText $win 'WebhookStatus'; $t -like "*修订 $($revBeforeRestart.Substring(0,8))*" -and $t -like "*:$webhookPort/…*" } 'config/revision preserved after restart' 10
        if ((Get-Value $win 'WebhookUrl') -ne $webhookUrl) { throw "old settings draft survived daemon switch (W3R-07): $(Get-Value $win 'WebhookUrl')" }
        if ((Get-CtlText $win 'WebhookDraftHint') -ne '') { throw 'draft hint survived daemon switch (W3R-07)' }
        Wait-WebhookResult '*尚无测试记录*' 'test record cleared after restart' 10
        Wait-Text $win 'WebhookBusinessResult' '*尚无业务投递记录*' 'business record cleared after restart' 10
        $stRestart = Get-WebhookStatusApi
        if ($stRestart.revision -ne $revBeforeRestart -or -not $stRestart.configured -or $stRestart.last_test -ne $null -or $stRestart.last_business -ne $null) {
            throw "post-restart status mismatch: $($stRestart | ConvertTo-Json -Compress -Depth 5)"
        }
        $cfgRestart = Get-WebhookConfigApi
        if ($cfgRestart.url -ne $webhookUrl -or $cfgRestart.secret -ne $webhookSecret) { throw 'webhook config did not survive daemon restart' }
        Scroll-WebhookResults
        Snap (Join-Path $shots '22-u5-webhook-after-restart.png')
        Log "U5 service restart: pid $oldPid -> $newPid; config/revision preserved; last_test/last_business null; UI shows no-record wording for both slots"

        # Disabled (empty URL) state never shows green success; test refuses without a dialog.
        Webhook-Reset @{}
        $revBeforeDisabled = (Get-WebhookConfigApi).revision
        Set-Value $win 'WebhookUrl' ''
        Invoke-Ctl $win 'WebhookSave'
        $cfgDisabled = Wait-WebhookSaved '' $revBeforeDisabled
        Wait-Until { $t = Get-CtlText $win 'WebhookStatus'; $t -like "*修订 $($cfgDisabled.revision.Substring(0,8))*" -and $t -like '*已停用*' } 'disabled summary shown' 10
        Wait-WebhookResult '*未配置保存的 Webhook URL*' 'disabled test wording' 8
        Wait-Text $win 'WebhookBusinessResult' '*已停用*' 'disabled business wording' 8
        if ((Get-CtlText $win 'WebhookBusinessResult') -like '*成功：*') { throw 'disabled config displayed a success business result' }
        Invoke-Ctl $win 'WebhookTestButton'
        Wait-WebhookResult '*未配置保存的 Webhook URL*无法发送测试*' 'disabled test click notice' 6
        if (Get-Ctl $win 'PrimaryButton') { throw 'disabled config opened a test confirmation' }
        if ((Webhook-Count) -ne 0) { throw 'disabled config test reached the receiver' }
        Log 'U5 disabled: empty URL save shows stopped/disabled wording for test and business slots, no green success, Test refuses without dialog and sends 0 requests'
        Close-Settings
        Pass 'U5 webhook: saved config vs test result vs business delivery separated; draft save-first; confirm shows redacted target/revision; 204 signed synthetic single delivery; 500/connect refused/timeout/unknown; stale confirm 409 zero send + reload; real subscribed exec_completed delivery; restart clears records; disabled never green'
    }

    $script:step = 'V3'
    # ============================================================ V3 old daemon downgrade
    if (Want 'V3') {
        # --- Simulated V3 combinations on the current daemon through the fault proxy ---
        $script:step = 'V3 simulated 404'
        Open-Settings 'SSH 算法'
        Wait-Until { $t = Get-CtlText $win 'AlgoMode'; $t -like '*当前生效*' } 'real algo prefs loaded before 404' 10
        $beforeKex = Get-Value $win 'AlgoKex'
        if ($beforeKex.Length -eq 0) { throw 'algo prefs loaded empty before 404 simulation' }
        Proxy-Reset
        Proxy-Set @{ '/algo/prefs' = @{ exact = $true; mode = 'respond'; status = 404; method = 'GET'; content_type = 'application/json'; body = '{"error":"not found"}' } }
        Invoke-Ctl $win 'AlgoRefresh'
        Wait-Until { $t = Get-CtlText $win 'AlgoMode'; $t -like '*404*' -or $t -like '*未提供*' -or $t -like '*不可用*' -or $t -like '*旧版本*' } 'simulated algo 404 notice' 10
        $algoNotice404 = Get-CtlText $win 'AlgoMode'
        if ((Get-Ctl $win 'AlgoSave').Current.IsEnabled) { throw 'simulated 404: AlgoSave still enabled' }
        if ((Get-Value $win 'AlgoKex') -ne '') { throw "simulated 404: old algo value retained [$(Get-Value $win 'AlgoKex')]" }
        Proxy-Reset
        Select-Category '脱敏规则'
        Select-Category 'SSH 算法'
        Wait-Until { $t = Get-CtlText $win 'AlgoMode'; $t -like '*当前生效*' -and (Get-Value $win 'AlgoKex').Length -gt 0 } 'algo recovered after route restored' 10
        Log "V3 simulated /algo/prefs 404: notice=[$($algoNotice404 -replace '\s+',' ')]; old field value [$beforeKex] cleared; save disabled; switching category after restore reloads"
        Select-Category '脱敏规则'
        Wait-Until { @((Get-Ctl $win 'RedactList').FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)).Count -gt 0 } 'redact list loaded' 10
        Proxy-Reset
        Proxy-Set @{ '/redact/rules' = @{ exact = $true; mode = 'respond'; status = 404; method = 'GET'; content_type = 'application/json'; body = '{"error":"not found"}' } }
        Invoke-Ctl $win 'RedactRefresh'
        Wait-Until { $t = Get-CtlText $win 'RedactStatus'; $t -like '*404*' -or $t -like '*未提供*' -or $t -like '*不可用*' -or $t -like '*旧版本*' } 'simulated redact 404 notice' 10
        $redactCount = @((Get-Ctl $win 'RedactList').FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)).Count
        if ($redactCount -ne 0) { throw "simulated redact 404 kept $redactCount old rules" }
        if ((Get-Ctl $win 'RedactAdd').Current.IsEnabled) { throw 'simulated redact 404: RedactAdd still enabled' }
        Proxy-Reset
        Select-Category 'SSH 算法'
        Select-Category '脱敏规则'
        Wait-Until { @((Get-Ctl $win 'RedactList').FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)).Count -gt 0 } 'redact list recovered' 10
        Log 'V3 simulated /redact/rules 404: old list cleared, add disabled, notice explains unavailable; route restored reloads'
        Close-Settings

        function Start-AppWithCapabilities([string[]]$RemoveCaps, [string]$Label) {
            $raw = (Invoke-WebRequest "$daemonBase/health" -NoProxy -TimeoutSec 3).Content
            $obj = $raw | ConvertFrom-Json -AsHashtable
            $obj.capabilities = @($obj.capabilities | Where-Object { $_ -notin $RemoveCaps })
            $json = $obj | ConvertTo-Json -Depth 10 -Compress
            Proxy-Reset
            Proxy-Set @{ '/health' = @{ exact = $true; mode = 'respond'; status = 200; method = 'GET'; content_type = 'application/json'; body = $json } }
            Stop-AppProcess
            $script:step = "V3 simulated $Label"
            return Start-AppAgainst "127.0.0.1:$proxyPort" $cfg
        }
        # A daemon can support desktop backups but silently ignore expected_target. Even
        # with a usable saved config and a downloaded backup, no write can be confirmed.
        [void](Api 'Put' 'webdav/config' @{
            enabled = $true; url = $davBase; remote_path = 'p3c/legacy.json'
            username = 'davuser'; password = 'davpass'; sync_password = 'sync-secret-1'
        })
        [void](Api 'Post' 'webdav/push' @{})
        $win = Start-AppWithCapabilities @('webdav.expected_target') 'webdav.sync only'
        Wait-Text $win 'FocusLabel' '*终端已聚焦*' 'WebDAV legacy app ready'
        Open-Settings 'WebDAV 备份'
        Wait-Text $win 'WebDavMissingNote' '*webdav.expected_target*' 'WebDAV target upgrade notice'
        Invoke-Ctl $win 'WebDavPull'
        Wait-Text $win 'WebDavNotice' '*已下载并校验备份*' 'legacy WebDAV download remains available'
        Wait-Until { (Get-Ctl $win 'WebDavRefresh').Current.IsEnabled } 'download complete'
        foreach ($id in 'WebDavPush','WebDavRestoreDownload','WebDavRestoreLatest') {
            if ((Wait-Ctl $win $id).Current.IsEnabled) { throw "unguarded WebDAV action enabled: $id" }
        }
        if ((Proxy-Count '/webdav/push' 'POST') -or (Proxy-Count '/webdav/restore' 'POST')) {
            throw 'unguarded WebDAV write sent'
        }
        Log 'V3 webdav.sync without expected_target: downloaded successfully, upload and both restores disabled'
        Close-Settings
        foreach ($combo in @(
            @{ Label = 'dry-missing'; Remove = @('playbooks.dry_run_expected'); ExpectMissing = 'playbooks.dry_run_expected'; ExpectOther = 'playbooks.run_expected' },
            @{ Label = 'run-missing'; Remove = @('playbooks.run_expected'); ExpectMissing = 'playbooks.run_expected'; ExpectOther = 'playbooks.dry_run_expected' }
        )) {
            $win = Start-AppWithCapabilities $combo.Remove $combo.Label
            Wait-Until { (Get-CtlText $win 'FocusLabel') -like '*终端已聚焦*' } "simulated $($combo.Label) app ready" 12
            $dryBefore = Proxy-Count '/playbooks/p3c-run/dry-run' 'POST'
            $runBefore = Proxy-Count '/playbooks/run' 'POST'
            Open-Palette; Palette-Go '打开 Playbooks'
            $simPb = Wait-WindowByName 'Playbooks' 12
            Select-ListChild $simPb 'PlaybookList' 'p3c-run'
            Wait-Until { (Get-Value $simPb 'PlaybookSteps') -like '*echo run-{{tag}}*' } "simulated $($combo.Label) playbook selected" 8
            Wait-Until { $b = Get-Value $simPb 'PlaybookBindingStatus'; $b -like '*缺少*' -and $b -like "*$($combo.ExpectMissing)*" } "simulated $($combo.Label) capability gate" 8
            $binding = Get-Value $simPb 'PlaybookBindingStatus'
            if ($binding -like "*$($combo.ExpectOther)*") { throw "simulated $($combo.Label): gate names the capability that is present: $binding" }
            if ((Get-Ctl $simPb 'PlaybookDryRun').Current.IsEnabled) { throw "simulated $($combo.Label): DryRun enabled with only $($combo.ExpectMissing) missing" }
            if ((Get-Ctl $simPb 'PlaybookRun').Current.IsEnabled) { throw "simulated $($combo.Label): Run enabled with only $($combo.ExpectMissing) missing" }
            if ((Proxy-Count '/playbooks/p3c-run/dry-run' 'POST') -ne $dryBefore -or (Proxy-Count '/playbooks/run' 'POST') -ne $runBefore) { throw "simulated $($combo.Label): preview/run request sent" }
            Log "V3 simulated playbooks $($combo.Label): binding=[$($binding -replace '\s+',' ')]; DryRun/Run disabled; 0 preview/run requests"
            try { $simPb.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close() } catch { }
            Start-Sleep -Milliseconds 400
            Proxy-Reset
            Stop-AppProcess
        }
        $script:step = 'V3'
        Proxy-Reset
        Log 'V3 simulated capability combinations complete: dry_run_expected missing only and run_expected missing only both gate preview+run with zero requests (real old binary below covers both missing)'

        $oldPkg = (Resolve-Path -LiteralPath $OldDaemonPackage).Path
        $oldCli = Join-Path $oldPkg 'tools\agent2ssh.exe'
        $oldDaemonExe = Join-Path $oldPkg 'tools\agent2ssh-daemon.exe'
        if (!(Test-Path -LiteralPath $oldDaemonExe)) { throw "old daemon binary missing: $oldDaemonExe" }
        $newDaemonExe = Join-Path $pkg 'tools\agent2ssh-daemon.exe'
        $oldHash = (Get-FileHash -LiteralPath $oldDaemonExe).Hash
        $newHash = (Get-FileHash -LiteralPath $newDaemonExe).Hash
        Log "V3 binaries: old daemon sha256=$oldHash ($oldDaemonExe); new daemon sha256=$newHash"
        if ($oldHash -eq $newHash) { throw 'old daemon binary equals new package binary; cannot test downgrade' }
        $oldPort = Get-FreePort
        while ($oldPort -in @($daemonPort, $proxyPort, $sshPort, $davPort, $ctrlPort)) { $oldPort = Get-FreePort }
        $oldBase = "http://127.0.0.1:$oldPort"
        $oldCfg = Join-Path $root 'cfg-old'
        New-Item -ItemType Directory -Force -Path $oldCfg | Out-Null
        @{ schema_version = 1; hosts = @(@{ name = 'p3c-old'; host = '127.0.0.2'; port = 22; user = 'u'; tags = @('old') }) } |
            ConvertTo-Json -Depth 8 | Set-Content -LiteralPath (Join-Path $oldCfg 'hosts.json') -Encoding utf8
        $oldEnvBackup = @{ cfg = $env:AGENT2SSH_CONFIG_DIR; addr = $env:AGENT2SSH_DAEMON_ADDR; home = $env:HOME; profile = $env:USERPROFILE }
        $env:AGENT2SSH_CONFIG_DIR = $oldCfg
        $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$oldPort"
        $env:HOME = $oldCfg; $env:USERPROFILE = $oldCfg
        Start-Process -FilePath $oldCli -ArgumentList @('daemon', 'start') -WindowStyle Hidden | Out-Null
        $script:oldDaemonStarted = $true
        $script:oldCli = $oldCli
        $script:oldCfg = $oldCfg
        $script:oldPort = $oldPort
        $oldHealth = $null
        for ($i = 0; $i -lt 120 -and !$oldHealth; $i++) {
            Start-Sleep -Milliseconds 150
            try { $oldHealth = Invoke-RestMethod "$oldBase/health" -NoProxy -TimeoutSec 2 } catch { }
        }
        if (!$oldHealth -or !$oldHealth.ok) { throw 'old daemon did not become healthy' }
        $oldToken = (Get-Content -Raw -LiteralPath (Join-Path $oldCfg 'daemon.token')).Trim()
        $oldCaps = @($oldHealth.capabilities)
        Log "V3 old daemon pid=$($oldHealth.pid) version=$($oldHealth.version) caps=$($oldCaps.Count)"
        function Old-Raw([string]$Method, [string]$Route, $Body = $null) {
            $p = @{ Uri = "$oldBase/$Route"; Method = $Method; NoProxy = $true; TimeoutSec = 15; SkipHttpErrorCheck = $true
                    Headers = @{ Authorization = "Bearer $oldToken" } }
            if ($null -ne $Body) {
                $p.ContentType = 'application/json; charset=utf-8'
                $p.Body = if ($Body -is [string]) { $Body } else { $Body | ConvertTo-Json -Depth 10 -Compress }
            }
            Invoke-WebRequest @p
        }
        $oldProbe = @{}
        foreach ($route in 'algo/prefs','redact/rules','webhook/config','highlight/rules','config/snapshots','webdav/config','containers/runtimes') {
            $oldProbe[$route] = (Old-Raw 'Get' $route).StatusCode
        }
        Log ("V3 old route statuses: " + (@($oldProbe.Keys | Sort-Object | ForEach-Object { "$_=$($oldProbe[$_])" }) -join ' '))
        $missing = @('config.snapshots','config.templates','webdav.sync','containers.discover','redact.clipboard',
            'playbooks.dry_run_expected','playbooks.run_expected') | Where-Object { $oldCaps -notcontains $_ }
        Log "V3 missing new capabilities: $($missing -join ',')"
        # Pre-create one playbook on the old daemon through its own API (if it supports it).
        $oldPb = @{ name = 'p3c-old-pb'; description = 'old'; steps = @('echo OLD-PB'); tags = @('old') }
        $oldPbRes = Old-Raw 'Post' 'playbooks' $oldPb
        Log "V3 old playbook seed status=$($oldPbRes.StatusCode)"

        # Restart the WinUI client against the old daemon using the new package binary.
        Stop-AppProcess
        $win = Start-AppAgainst "127.0.0.1:$oldPort" $oldCfg
        Log 'V3 new WinUI launched against real old daemon (isolated config/dir/port)'

        # Settings: missing capabilities hide/disable new blocks; old 404 routes clear and disable.
        if (!(Settings-Visible)) {
            Send-Keys '^,'
            try { Wait-SettingsVisible 'V3 settings overlay' 3 }
            catch {
                Log "V3 Ctrl+, did not open settings after restart (fg=$(Get-ForegroundLabel)); using visible PageMenu fallback"
                Open-SettingsViaPageMenu
            }
        }
        Select-Category '配置与同步'
        if ($missing -contains 'config.snapshots' -or $missing -contains 'config.templates') {
            Wait-Until {
                $t = Get-CtlText $win 'ConfigSnapshotMissingNote'
                $t -like '*未声明*' -or $t -like '*不可用*'
            } "V3 snapshot missing note (text=[$(Get-CtlText $win 'ConfigSnapshotMissingNote')])" 10
            $snapMissing = Get-CtlText $win 'ConfigSnapshotMissingNote'
            $snapCreate = Get-Ctl $win 'ConfigSnapshotCreate'
            if ($snapCreate -and $snapCreate.Current.IsEnabled) { throw 'old daemon: snapshot create enabled' }
            if (!$snapCreate -or $snapCreate.Current.IsOffscreen) { Log "V3 config pane: snapshot/template block hidden; note=[$($snapMissing -replace '\s+',' ')]" }
            else { Log "V3 config pane: snapshot create disabled; note=[$($snapMissing -replace '\s+',' ')]" }
        }
        if ($missing -contains 'webdav.sync' -or $oldProbe['webdav/config'] -eq 404) {
            Select-Category 'WebDAV 备份'
            Wait-Until {
                $t = Get-CtlText $win 'WebDavMissingNote'
                $t -like '*未声明*' -or $t -like '*不支持*' -or $t -like '*禁用*'
            } "V3 webdav missing note (text=[$(Get-CtlText $win 'WebDavMissingNote')])" 10
            $webNote = Get-CtlText $win 'WebDavMissingNote'
            $webSave = Get-Ctl $win 'WebDavSave'
            if ($webSave -and $webSave.Current.IsEnabled) { throw 'old daemon: WebDAV save enabled' }
            Log "V3 WebDAV pane disabled on old daemon; note=[$($webNote -replace '\s+',' ')]"
        }
        foreach ($item in @(
            @{ Cat = 'SSH 算法'; Route = 'algo/prefs'; Status = 'AlgoMode'; Save = 'AlgoSave' },
            @{ Cat = '脱敏规则'; Route = 'redact/rules'; Status = 'RedactStatus'; Save = 'RedactAdd' },
            @{ Cat = 'Webhook 通知'; Route = 'webhook/config'; Status = 'WebhookStatus'; Save = 'WebhookSave' },
            @{ Cat = '终端高亮'; Route = 'highlight/rules'; Status = 'HighlightStatus'; Save = 'HighlightAdd' }
        )) {
            Select-Category $item.Cat
            Start-Sleep -Milliseconds 500
            $st = Get-CtlText $win $item.Status
            $save = Get-Ctl $win $item.Save
            if ($oldProbe[$item.Route] -eq 404) {
                Wait-Until {
                    $t = Get-CtlText $win $item.Status
                    $t -like '*404*' -or $t -like '*未提供*' -or $t -like '*不可用*'
                } "V3 $($item.Cat) 404 notice (text=[$st])" 8
                if ($save -and $save.Current.IsEnabled) { throw "old daemon: $($item.Cat) action still enabled after 404" }
                Log "V3 $($item.Cat): old route /$($item.Route)=404 -> status=[$((Get-CtlText $win $item.Status) -replace '\s+',' ')]; action $($item.Save) disabled"
            } else {
                Skip "V3 $($item.Cat): old daemon route /$($item.Route) answered $($oldProbe[$item.Route]); 404-clear path not applicable to this old build"
            }
            if ($item.Route -eq 'webhook/config' -and $oldProbe[$item.Route] -eq 200) {
                # U5 downgrade: old daemon lacks webhook.test/webhook.status and returns no revision.
                Wait-Until { (Get-CtlText $win 'WebhookStatus') -like '*配置已保存*' -and (Get-CtlText $win 'WebhookStatus') -like '*无修订标识*' } 'V3 webhook config loaded without revision' 10
                Wait-Until { $n = Get-CtlText $win 'WebhookCapabilityNote'; $n -like '*webhook.test*' -and $n -like '*webhook.status*' -and $n -like '*旧版本*' } 'V3 webhook capability note' 8
                $note = Get-CtlText $win 'WebhookCapabilityNote'
                $testBtn = Get-Ctl $win 'WebhookTestButton'
                if ($testBtn -and $testBtn.Current.IsEnabled) { throw 'old daemon: webhook test button enabled without webhook.test capability' }
                if (-not $save -or -not $save.Current.IsEnabled) { throw 'old daemon: webhook save disabled although config route exists' }
                if ((Get-CtlText $win 'WebhookTestResult') -notlike '*旧版本*' -or (Get-CtlText $win 'WebhookBusinessResult') -notlike '*旧版本*') {
                    throw "old daemon: test/business result slots do not explain the missing capabilities: test=[$(Get-CtlText $win 'WebhookTestResult')] business=[$(Get-CtlText $win 'WebhookBusinessResult')]"
                }
                # Saving still works on the old daemon; no test capability, so no delivery is attempted.
                Set-Value $win 'WebhookUrl' 'http://127.0.0.1:9/old-daemon-never-called'
                Invoke-Ctl $win 'WebhookSave'
                Wait-Until { $t = Get-CtlText $win 'WebhookStatus'; $t -like '*配置已保存*' -and $t -like '*无修订标识*' -and $t -like '*127.0.0.1:9*' } 'V3 webhook save on old daemon' 10
                $oldWebCfg = Old-Raw 'Get' 'webhook/config'
                if ($oldWebCfg.StatusCode -ne 200 -or $oldWebCfg.Content -notlike '*127.0.0.1:9*') { throw "old daemon webhook save did not persist: $($oldWebCfg.StatusCode) $($oldWebCfg.Content)" }
                Log "V3 webhook downgrade: old daemon has no webhook.test/status and no revision; capability note=[$($note -replace '\s+',' ')]; Test disabled; save still works and reports 修订 （无修订标识）; no delivery attempted"
            }
        }
        Close-Settings

        # Containers page against old daemon without containers.discover capability.
        if ($missing -contains 'containers.discover') {
            Open-Palette; Palette-Go '容器'
            Start-Sleep -Milliseconds 900
            # The status line lives inside the body grid, which is hidden when the capability is
            # missing, so the visible note is what the operator actually reads.
            Wait-Until {
                $s = Get-CtlText $win 'ContainerMissingNote'
                $s -like '*未声明*' -or $s -like '*不支持*' -or $s -like '*不可用*' -or $s -like '*未提供*'
            } "V3 containers unavailable (note=[$((Get-CtlText $win 'ContainerMissingNote') -replace '\s+',' ')])" 12
            $cNote = Get-CtlText $win 'ContainerMissingNote'
            # The body grid is collapsed, so its children are not reachable at all.
            $cList = Get-Ctl $win 'ContainerList'
            if ($cList -and $cList.Current.BoundingRectangle.Width -gt 5) { throw 'old daemon: container list still visible' }
            $startBtn = Get-Ctl $win 'ContainerStartService'
            if ($startBtn -and $startBtn.Current.IsEnabled) { throw 'old daemon: container start-service enabled' }
            Log "V3 containers: missing containers.discover -> visible note=[$($cNote -replace '\s+',' ')]; list/start-service not reachable; no discovery path"
        }

        # Playbooks: capability gate must disable preview/run when expected-definition validation is absent.
        $pbDrySupported = $oldCaps -contains 'playbooks.dry_run_expected'
        $pbRunSupported = $oldCaps -contains 'playbooks.run_expected'
        Open-Palette; Palette-Go '打开 Playbooks'
        $oldPbWin = Wait-WindowByName 'Playbooks' 12
        Wait-Until { $l = Get-Ctl $oldPbWin 'PlaybookList'; $l -and @($l.FindAll([System.Windows.Automation.TreeScope]::Children,[System.Windows.Automation.Condition]::TrueCondition)).Count -ge 1 } 'V3 old playbook list' 10
        if (!$pbDrySupported -or !$pbRunSupported) {
            $binding = Get-Value $oldPbWin 'PlaybookBindingStatus'
            Wait-Until { $b = Get-Value $oldPbWin 'PlaybookBindingStatus'; $b -like '*缺少*' -and $b -like '*禁用*' } 'V3 playbook capability gate' 8
            $binding = Get-Value $oldPbWin 'PlaybookBindingStatus'
            if ((Get-Ctl $oldPbWin 'PlaybookDryRun').Current.IsEnabled) { throw 'old daemon: DryRun enabled without dry_run_expected capability' }
            if ((Get-Ctl $oldPbWin 'PlaybookRun').Current.IsEnabled) { throw 'old daemon: Run enabled without expected capabilities' }
            Log "V3 playbooks capability gate: dryExpected=$pbDrySupported runExpected=$pbRunSupported; binding=[$($binding -replace '\s+',' ')]; DryRun/Run disabled (no execution path)"
        }
        try { $oldPbWin.GetCurrentPattern([System.Windows.Automation.WindowPattern]::Pattern).Close() } catch { }
        Start-Sleep -Milliseconds 400
        Log "V3 old-daemon downgrade verified: new features hidden/disabled with explanations; old 404 routes clear and disable; playbook preview/run gated (single-missing capability combinations were covered above by proxy-simulated /health on the new daemon)"
        Pass 'V3 real old daemon (sha256 prefix 1757961F, distinct from new) with new WinUI: missing capabilities hidden/disabled, old 404 routes disabled with clear text, playbook dry-run/run gated against unvalidated execution; simulated old-route 404 and single-missing capability combinations covered separately'
    }

    Log "P3C partial PASSED=$($script:passed) SKIPPED=$($script:skipped)"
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
    if ($script:app -and $script:app.Process) {
        $tp = $script:app.Process
        try { if (Stop-ProcessTree $tp) { $tp.WaitForExit(3000) | Out-Null; $cleanup += "target pid=$($tp.Id)" } } catch { }
    }
    foreach ($job in $script:jobs) {
        try { if (Stop-ProcessTree $job) { $cleanup += "job pid=$($job.Id)" } } catch { }
    }
    try { if ($script:proxy -and (Stop-ProcessTree $script:proxy)) { $script:proxy.WaitForExit(2000) | Out-Null; $cleanup += "proxy pid=$($script:proxy.Id)" } } catch { }
    try { if ($script:dav -and (Stop-ProcessTree $script:dav)) { $script:dav.WaitForExit(2000) | Out-Null; $cleanup += "dav pid=$($script:dav.Id)" } } catch { }
    try { if ($script:webhook -and (Stop-ProcessTree $script:webhook)) { $script:webhook.WaitForExit(2000) | Out-Null; $cleanup += "webhook pid=$($script:webhook.Id)" } } catch { }
    try { & docker.exe rm -f $script:containerName 2>$null | Out-Null } catch { }
    if ($cleanup.Count -gt 0) { Log "cleanup (only processes started by this run): $($cleanup -join ', ')" }
    if ($script:daemonStarted) {
        try {
            $env:AGENT2SSH_CONFIG_DIR = $cfg
            $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$daemonPort"
            $sp = Start-Process -FilePath $cli -ArgumentList @('daemon', 'stop') -WindowStyle Hidden -PassThru
            if (-not $sp.WaitForExit(8000)) { try { $sp.Kill() } catch { } }
        } catch { }
        Start-Sleep -Milliseconds 400
    }
    if ($script:oldDaemonStarted) {
        try {
            $env:AGENT2SSH_CONFIG_DIR = $script:oldCfg
            $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$($script:oldPort)"
            $env:HOME = $script:oldCfg; $env:USERPROFILE = $script:oldCfg
            $sp = Start-Process -FilePath $script:oldCli -ArgumentList @('daemon', 'stop') -WindowStyle Hidden -PassThru
            if (-not $sp.WaitForExit(8000)) { try { $sp.Kill() } catch { } }
        } catch { }
        Start-Sleep -Milliseconds 400
    }
    $logPath = Join-Path $outDir 'review-p3c.log'
    $script:lines | Set-Content -LiteralPath $logPath -Encoding utf8
    Write-Host "P3C log: $logPath"
    foreach ($file in Get-ChildItem -LiteralPath $root -File -Recurse -ErrorAction SilentlyContinue) {
        try { if ($file.IsReadOnly) { $file.IsReadOnly = $false } } catch { }
    }
    Start-Sleep -Milliseconds 200
    try { Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue } catch { }
}
exit $result
