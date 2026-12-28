#requires -Version 7.3
<#
  Native interaction / accessibility probe for the Windows P3 close-out (68号 §4).

  Covers the items 67号 left open: four-layout screenshots, default and 880x690 narrow
  screenshots, DPI reading plus a simulated 200% logical-size layout, high contrast toggle
  (restored in finally), Tab traversal and focus visibility, UIA accessible-name audit, and
  command-palette result names. Isolated config directory and daemon; no real user data.
#>
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [string]$OutputDirectory)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new()
$OutputEncoding = [System.Text.UTF8Encoding]::new()
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing,System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class InteractionProbe {
    [StructLayout(LayoutKind.Sequential)]
    public struct HIGHCONTRAST { public uint cbSize; public uint dwFlags; public IntPtr lpszDefaultScheme; }
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr x);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr h, int x, int y, int w, int hgt, bool repaint);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern void mouse_event(uint flags, int dx, int dy, uint data, UIntPtr extra);
    [DllImport("user32.dll")] public static extern IntPtr GetWindowThreadProcessId(IntPtr h, IntPtr pid);
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(IntPtr a, IntPtr b, bool attach);
    [DllImport("kernel32.dll")] public static extern IntPtr GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetFocus(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool SystemParametersInfo(uint action, uint param, ref HIGHCONTRAST data, uint winIni);
}
'@
[void][InteractionProbe]::SetProcessDpiAwarenessContext(-4)

$pkg = (Resolve-Path -LiteralPath $Package).Path
$cli = Join-Path $pkg 'tools\agent2ssh.exe'
$ts = Get-Date -Format 'yyyyMMdd-HHmmss'
if (!$OutputDirectory) { $OutputDirectory = Join-Path $pkg "..\Interaction probe-$ts" }
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
$shots = Join-Path $outDir 'shots'
[void](New-Item -ItemType Directory -Force -Path $shots)
$lines = [System.Collections.Generic.List[string]]::new()
function Log([string]$m) { $script:lines.Add($m); Write-Host $m }

function Get-FreePort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start(); try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
$root = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-Interaction-').FullName
$cfg = Join-Path $root 'cfg'; $layout = Join-Path $root 'layout'; $appdata = Join-Path $root 'appdata'; $codebuddy = Join-Path $root 'codebuddy'
New-Item -ItemType Directory -Force -Path $cfg, $layout, $appdata, $codebuddy | Out-Null
$script:app = $null; $script:hw = [IntPtr]::Zero; $script:win = $null
$daemonStarted = $false
$hcOriginal = $null
$hcChanged = $false

function Get-Ctl([string]$Id) {
    if (!$script:win) { return $null }
    $c = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
    $script:win.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $c)
}
function Get-CtlText([string]$Id) {
    $e = Get-Ctl $Id
    if (!$e) { return '' }
    "$($e.Current.Name) $($e.Current.HelpText)".Trim()
}
function Wait-Until([scriptblock]$Cond, [string]$Case, [int]$Seconds = 12) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $Cond) { return } } catch [System.Windows.Automation.ElementNotAvailableException] { }
        Start-Sleep -Milliseconds 100
    } while ($sw.Elapsed.TotalSeconds -lt $Seconds)
    throw "TIMEOUT: $Case"
}
function Invoke-Ctl([string]$Id, [int]$Seconds = 10) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    do {
        $e = Get-Ctl $Id
        if ($e -and $e.Current.IsEnabled) {
            $e.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            Start-Sleep -Milliseconds 250
            return
        }
        Start-Sleep -Milliseconds 100
    } while ($sw.Elapsed.TotalSeconds -lt $Seconds)
    throw "TIMEOUT: control unavailable $Id"
}
function Focus-App {
    if ([InteractionProbe]::GetForegroundWindow() -eq $script:hw) { return }
    $fg = [InteractionProbe]::GetForegroundWindow()
    $fgThread = [InteractionProbe]::GetWindowThreadProcessId($fg, [IntPtr]::Zero)
    $mine = [InteractionProbe]::GetCurrentThreadId()
    [void][InteractionProbe]::AttachThreadInput($mine, $fgThread, $true)
    try {
        [void][InteractionProbe]::BringWindowToTop($script:hw)
        [void][InteractionProbe]::SetForegroundWindow($script:hw)
        [void][InteractionProbe]::SetFocus($script:hw)
    } finally { [void][InteractionProbe]::AttachThreadInput($mine, $fgThread, $false) }
    Start-Sleep -Milliseconds 150
}
function Send-Keys([string]$Keys, [int]$AfterMs = 250) {
    Focus-App
    [System.Windows.Forms.SendKeys]::SendWait($Keys)
    Start-Sleep -Milliseconds $AfterMs
}
function Snap([string]$Name) {
    try {
        $frame = $script:win.Current.BoundingRectangle
        $inset = [int][Math]::Ceiling(9 * [InteractionProbe]::GetDpiForWindow($script:hw) / 96.0)
        $w = [Math]::Max(1, [int]$frame.Width - 2 * $inset)
        $h = [Math]::Max(1, [int]$frame.Height - $inset - 3)
        $bmp = [System.Drawing.Bitmap]::new($w, $h)
        $g = [System.Drawing.Graphics]::FromImage($bmp)
        try { $g.CopyFromScreen(([int]$frame.X + $inset), ([int]$frame.Y + 3), 0, 0, $bmp.Size); $bmp.Save((Join-Path $shots $Name), [System.Drawing.Imaging.ImageFormat]::Png) }
        finally { $g.Dispose(); $bmp.Dispose() }
    } catch { Log "SNAPSHOT_FAILED $Name : $($_.Exception.Message)" }
}
function Describe-Focus {
    for ($attempt = 0; $attempt -lt 4; $attempt++) {
        $f = [System.Windows.Automation.AutomationElement]::FocusedElement
        if (!$f) { return '<none>' }
        try {
            $r = $f.Current.BoundingRectangle
            return "$($f.Current.ControlType.ProgrammaticName)|name=[$($f.Current.Name)]|id=[$($f.Current.AutomationId)]|focus=$($f.Current.HasKeyboardFocus)|off=$($f.Current.IsOffscreen)|rect=$([int]$r.Width)x$([int]$r.Height)"
        } catch { Start-Sleep -Milliseconds 80 }
    }
    try {
        $cand = @($script:win.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) |
            Where-Object { try { $_.Current.HasKeyboardFocus } catch { $false } })
        if ($cand.Count -gt 0) {
            $c = $cand[0]
            $r = $c.Current.BoundingRectangle
            return "$($c.Current.ControlType.ProgrammaticName)|name=[$($c.Current.Name)]|id=[$($c.Current.AutomationId)]|focus=$($c.Current.HasKeyboardFocus)|off=$($c.Current.IsOffscreen)|rect=$([int]$r.Width)x$([int]$r.Height)"
        }
    } catch { }
    return '<stale>'
}
function Set-Size([int]$W, [int]$H, [string]$Label) {
    $r = $script:win.Current.BoundingRectangle
    [void][InteractionProbe]::MoveWindow($script:hw, [int]$r.X, [int]$r.Y, $W, $H, $true)
    Start-Sleep -Milliseconds 700
    $now = $script:win.Current.BoundingRectangle
    Log "resize $Label requested=${W}x${H} actual=$([int]$now.Width)x$([int]$now.Height)"
    return $now
}

try {
    @{ schema_version = 1; hosts = @(@{ name = 'probe-host'; host = '127.0.0.2'; port = 22; user = 'u'; tags = @('probe') }) } |
        ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $cfg 'hosts.json') -Encoding utf8
    $daemonPort = Get-FreePort
    $addr = "127.0.0.1:$daemonPort"
    $env:AGENT2SSH_CONFIG_DIR = $cfg
    $env:AGENT2SSH_DAEMON_ADDR = $addr
    $env:HOME = $cfg; $env:USERPROFILE = $cfg; $env:APPDATA = $appdata
    $env:CODEBUDDY_CONFIG_DIR = $codebuddy; $env:AGENT2SSH_LAYOUT_DIR = $layout
    if (Test-Path Env:AGENT2SSH_DAEMON_TOKEN) { Remove-Item Env:AGENT2SSH_DAEMON_TOKEN -ErrorAction SilentlyContinue }
    $sp = Start-Process -FilePath $cli -ArgumentList @('daemon', 'start') -WindowStyle Hidden -PassThru
    if (-not $sp.WaitForExit(20000)) { try { $sp.Kill() } catch { } }
    $daemonStarted = $true
    $health = $null
    for ($i = 0; $i -lt 100 -and !$health; $i++) {
        Start-Sleep -Milliseconds 150
        try { $health = Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 2 } catch { }
    }
    if (!$health -or !$health.ok) { throw 'isolated daemon did not become healthy' }

    $appExe = Join-Path $pkg 'Agent2SSHNative.exe'
    $appStart = [Diagnostics.ProcessStartInfo]::new($appExe)
    $appStart.UseShellExecute = $false
    $appProc = [Diagnostics.Process]::Start($appStart)
    for ($i = 0; $i -lt 160; $i++) {
        Start-Sleep -Milliseconds 100
        $appProc.Refresh()
        if ($appProc.HasExited) { throw "WinUI exited early with $($appProc.ExitCode)" }
        if ($appProc.MainWindowHandle -ne [IntPtr]::Zero) {
            $script:hw = $appProc.MainWindowHandle
            $script:win = [System.Windows.Automation.AutomationElement]::FromHandle($script:hw)
            if (Get-Ctl 'PreviewStatus') { break }
        }
    }
    if (!$script:win -or !(Get-Ctl 'PreviewStatus')) { throw 'WinUI window not ready' }
    $script:app = $appProc
    Focus-App
    Wait-Until { (Get-CtlText 'FocusLabel') -like '*终端已聚焦*' } 'initial terminal focus' 15
    $dpi = [InteractionProbe]::GetDpiForWindow($script:hw)
    $rect0 = $script:win.Current.BoundingRectangle
    Log "window rect $([int]$rect0.X),$([int]$rect0.Y) $([int]$rect0.Width)x$([int]$rect0.Height) dpi=$dpi scale=$([Math]::Round($dpi/96*100))%"

    # ---- Four layout screenshots + narrow window ----
    Snap 'layout-standard.png'
    Send-Keys '^+2' 500
    Wait-Until { (Get-CtlText 'ModeName') -like '*紧凑*' } 'compact layout' 6
    Snap 'layout-compact.png'
    Send-Keys '^+3' 500
    Wait-Until { (Get-CtlText 'ModeName') -like '*专注*' } 'focus layout' 6
    Snap 'layout-focus.png'
    Send-Keys '^+1' 500
    Wait-Until { (Get-CtlText 'ModeName') -like '*标准*' } 'standard layout' 6
    Send-Keys '^+h' 500
    Snap 'layout-collapsed.png'
    Send-Keys '^+h' 500
    $narrow = Set-Size 880 690 'narrow'
    Snap 'narrow-880x690.png'
    Log "four layout screenshots + narrow 880x690 captured (actual narrow $([int]$narrow.Width)x$([int]$narrow.Height))"

    # ---- Simulated 200% logical size at 100% DPI (real 200% scaling is not changed) ----
    $sim = Set-Size 493 365 'simulated-200pct-logical'
    Snap 'simulated-200pct-logical-493x365.png'
    Log "simulated 200% logical size at 100% DPI: requested 493x365 actual $([int]$sim.Width)x$([int]$sim.Height); real 200% system scaling NOT changed in this session"
    $restored = Set-Size 986 729 'restore-default'

    # ---- Command palette result names ----
    $paletteProblems = @()
    $paletteSamples = @()
    Send-Keys '^+p' 400
    Wait-Until { $e = Get-Ctl 'PaletteInput'; $e -and !$e.Current.IsOffscreen } 'palette visible' 8
    $paletteInput = Get-Ctl 'PaletteInput'
    foreach ($query in @('', '设置', 'webhook', '容器', 'playbook', 'ssh', 'a', '>', '>ssh_', '>containers_start_service')) {
        $paletteInput.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($query)
        Start-Sleep -Milliseconds 350
        $list = Get-Ctl 'PaletteResults'
        if (!$list) { continue }
        $items = @($list.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition))
        foreach ($item in $items) {
            $name = ''
            try { $name = $item.Current.Name } catch { continue }
            if ([string]::IsNullOrWhiteSpace($name) -or $name -like '*PaletteEntry*' -or $name -like '*Keywords =*' -or $name -like '*Agent2SSHNative.*') {
                $paletteProblems += "query=[$query] name=[$name]"
            }
        }
        if ($paletteSamples.Count -lt 6 -and $items.Count -gt 0) {
            $paletteSamples += "query=[$query] count=$($items.Count) first=[$($items[0].Current.Name)]"
        }
        Log "palette query=[$query] results=$($items.Count)$(if ($items.Count -gt 0) { " first=[$($items[0].Current.Name)]" })"
    }
    if ($paletteProblems.Count -gt 0) { Log "palette NAME PROBLEMS: $($paletteProblems -join ' || ')" } else { Log 'palette result names: all checked items have human-readable non-empty accessible names (no internal record dump)' }
    Send-Keys '{ESC}' 300
    Wait-Until { $e = Get-Ctl 'PaletteInput'; -not $e -or $e.Current.IsOffscreen } 'palette closed' 5
    Log "after palette closed focus=$(Describe-Focus) focusLabel=[$(Get-CtlText 'FocusLabel')]"

    # ---- Main window Tab order (start from the focused sidebar search after the palette) ----
    Log "main Tab start focus=$(Describe-Focus) focusLabel=[$(Get-CtlText 'FocusLabel')]"
    $seen = @{}; $tabLog = @(); $offscreenFocus = @(); $missingNames = @()
    for ($i = 1; $i -le 60; $i++) {
        Send-Keys '{TAB}' 160
        $desc = Describe-Focus
        $tabLog += "#$i $desc"
        if ($desc -match 'off=True' -or $desc -match 'rect=0x0') { $offscreenFocus += "#$i $desc" }
        if ($desc -match 'name=\[\]') { $missingNames += "#$i $desc" }
        $key = ($desc -replace '\|focus=.*$', '')
        if ($seen.ContainsKey($key) -and $i -gt 6) { Log "tab cycle returned to #$($seen[$key]) at #$i"; break }
        if (!$seen.ContainsKey($key)) { $seen[$key] = $i }
    }
    Log ("main Tab sequence ($($tabLog.Count) stops): " + ($tabLog -join ' >> '))
    if ($offscreenFocus.Count -gt 0) { Log "TAB offscreen/zero-size focus: $($offscreenFocus -join ' || ')" } else { Log 'main Tab focus: every stop is on-screen with a non-zero rect' }
    if ($missingNames.Count -gt 0) { Log "TAB stops without accessible Name: $($missingNames -join ' || ')" } else { Log 'main Tab focus: every stop has a non-empty accessible Name' }

    # ---- Settings overlay Tab order + focus screenshot ----
    Focus-App
    Send-Keys '^,' 600
    Wait-Until { $e = Get-Ctl 'SettingsSearch'; $e -and !$e.Current.IsOffscreen } 'settings keyboard shortcut opens search' 10
    Invoke-Ctl 'SettingsClose'
    Wait-Until { !(Get-Ctl 'SettingsSearch') } 'settings shortcut overlay closes' 8
    Invoke-Ctl 'SettingsTab'
    Wait-Until {
        $e = Get-Ctl 'SettingsSearch'
        $e -and !$e.Current.IsOffscreen -and $e.Current.HasKeyboardFocus
    } 'settings rail opens and focuses search' 10
    Wait-Until { $null -ne (Get-Ctl 'SettingsCategories') } 'settings categories present' 8
    Start-Sleep -Milliseconds 600
    Log "settings initial focus=$(Describe-Focus) focusLabel=[$(Get-CtlText 'FocusLabel')]"
    Snap 'settings-focus-categories.png'
    $settingsSeen = @{}; $settingsLog = @(); $settingsOff = @(); $settingsMissing = @()
    for ($i = 1; $i -le 45; $i++) {
        Send-Keys '{TAB}' 150
        $desc = Describe-Focus
        $settingsLog += "#$i $desc"
        if ($desc -match 'off=True' -or $desc -match 'rect=0x0') { $settingsOff += "#$i $desc" }
        if ($desc -match 'name=\[\]') { $settingsMissing += "#$i $desc" }
        if ($i -eq 4) { Snap 'settings-focus-step4.png' }
        $key = ($desc -replace '\|focus=.*$', '')
        if ($settingsSeen.ContainsKey($key) -and $i -gt 6) { Log "settings tab cycle returned to #$($settingsSeen[$key]) at #$i"; break }
        if (!$settingsSeen.ContainsKey($key)) { $settingsSeen[$key] = $i }
    }
    Log ("settings Tab sequence ($($settingsLog.Count) stops): " + ($settingsLog -join ' >> '))
    if ($settingsOff.Count -gt 0) { Log "SETTINGS offscreen focus: $($settingsOff -join ' || ')" } else { Log 'settings Tab focus: every stop is on-screen with non-zero rect' }
    if ($settingsMissing.Count -gt 0) { Log "SETTINGS focus stops without accessible Name: $($settingsMissing -join ' || ')" } else { Log 'settings Tab focus: every stop has a non-empty accessible Name' }

    # ---- UIA accessible-name audit of interactive controls in settings overlay ----
    $interactiveTypes = @('ControlType.Button','ControlType.CheckBox','ControlType.ComboBox','ControlType.Edit','ControlType.ListItem','ControlType.TabItem','ControlType.MenuItem','ControlType.RadioButton')
    $audit = @()
    $missing = @()
    foreach ($scope in @(@{ Name = 'settings'; Root = (Get-Ctl 'SettingsOverlay') }, @{ Name = 'main'; Root = $script:win })) {
        if (!$scope.Root) { continue }
        $all = @($scope.Root.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition))
        foreach ($el in $all) {
            try {
                $ct = $el.Current.ControlType.ProgrammaticName
                if ($ct -notin $interactiveTypes) { continue }
                if ($el.Current.IsOffscreen) { continue }
                $name = $el.Current.Name
                $audit += 1
                if ([string]::IsNullOrWhiteSpace($name) -or $name -like '*PaletteEntry*' -or $name -like '*Keywords =*' -or $name -like '*Agent2SSHNative.*') {
                    $missing += "$($scope.Name):$ct id=[$($el.Current.AutomationId)] name=[$name]"
                }
            } catch { }
        }
    }
    Log "UIA audit: interactive visible controls checked=$audit missing/bad names=$($missing.Count)"
    if ($missing.Count -gt 0) { Log ("UIA NAME PROBLEMS: " + ($missing -join ' || ')) } else { Log 'UIA audit: every visible interactive control has a readable non-empty accessible Name' }

    # ---- High contrast toggle (restored in finally) ----
    try {
        $hc = [InteractionProbe+HIGHCONTRAST]::new()
        $hc.cbSize = [System.Runtime.InteropServices.Marshal]::SizeOf([type][InteractionProbe+HIGHCONTRAST])
        if ([InteractionProbe]::SystemParametersInfo(0x0042, $hc.cbSize, [ref]$hc, 0)) {
            $hcOriginal = $hc
            Log "high contrast original flags=0x$('{0:X}' -f $hc.dwFlags)"
            $on = [InteractionProbe+HIGHCONTRAST]::new()
            $on.cbSize = $hc.cbSize; $on.dwFlags = ($hc.dwFlags -bor 0x1); $on.lpszDefaultScheme = [IntPtr]::Zero
            if ([InteractionProbe]::SystemParametersInfo(0x0043, $on.cbSize, [ref]$on, 3)) {
                $hcChanged = $true
                Start-Sleep -Milliseconds 1200
                Snap 'high-contrast-settings.png'
                $stillVisible = @((Get-Ctl 'SettingsOverlay').FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition) | Where-Object { -not $_.Current.IsOffscreen -and $_.Current.Name }).Count
                Log "high contrast ON: settings visible named controls=$stillVisible; screenshot captured"
            } else { Log "high contrast ON failed: $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
        } else { Log "high contrast GET failed: $([System.Runtime.InteropServices.Marshal]::GetLastWin32Error())" }
    } catch { Log "high contrast probe error: $($_.Exception.Message)" }

    Invoke-Ctl 'SettingsClose'
    Wait-Until { !(Get-Ctl 'SettingsSearch') } 'settings overlay closes after audit' 8
    Log 'Narrator: no automated screen-reader speech check was run (cannot verify spoken output); UIA accessible-name/control-type audit above is the substitute and must be recorded as such.'
    Log 'real 200% system display scaling: not changed in this session (requires display setting change / sign-out); simulated 493x365 logical-equivalent layout captured separately.'
    Log 'INTERACTION PROBE PASS'
    $result = 0
}
catch {
    Log "FAILED: $($_.Exception.Message)"
    Log $_.ScriptStackTrace
    $result = 1
}
finally {
    if ($hcChanged -and $hcOriginal) {
        try {
            $restore = [InteractionProbe+HIGHCONTRAST]::new()
            $restore.cbSize = $hcOriginal.cbSize; $restore.dwFlags = $hcOriginal.dwFlags; $restore.lpszDefaultScheme = [IntPtr]::Zero
            $ok = [InteractionProbe]::SystemParametersInfo(0x0043, $restore.cbSize, [ref]$restore, 3)
            Log "high contrast restored=$ok flags=0x$('{0:X}' -f $restore.dwFlags)"
        } catch { Log "high contrast restore failed: $($_.Exception.Message)" }
    }
    try { if ($script:app -and !$script:app.HasExited) { $script:app.Kill(); $script:app.WaitForExit(3000) | Out-Null } } catch { }
    if ($daemonStarted) {
        try {
            $env:AGENT2SSH_CONFIG_DIR = $cfg
            $env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$daemonPort"
            $sp = Start-Process -FilePath $cli -ArgumentList @('daemon', 'stop') -WindowStyle Hidden -PassThru
            if (-not $sp.WaitForExit(8000)) { try { $sp.Kill() } catch { } }
        } catch { }
        Start-Sleep -Milliseconds 400
    }
    $logPath = Join-Path $outDir 'interaction-probe.log'
    $lines | Set-Content -LiteralPath $logPath -Encoding utf8
    Write-Host "interaction probe log: $logPath"
    foreach ($file in Get-ChildItem -LiteralPath $root -File -Recurse -ErrorAction SilentlyContinue) {
        try { if ($file.IsReadOnly) { $file.IsReadOnly = $false } } catch { }
    }
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
exit $result
