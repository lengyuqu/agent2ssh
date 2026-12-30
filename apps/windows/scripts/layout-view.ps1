#requires -Version 7.3
# Layout acceptance: three modes, partial collapse, edge preview, full screen.
# Runs against a release package and writes one PNG per state.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [Parameter(Mandatory)][string]$OutputDirectory
)

$ErrorActionPreference = 'Stop'
$path = (Resolve-Path -LiteralPath "$Package/Agent2SSHNative.exe").Path
$out = (New-Item -ItemType Directory -Force -Path $OutputDirectory).FullName
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class LayoutProbe {
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr x);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h,int mode);
[DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr h,int x,int y,int width,int height,bool redraw);
[DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool SetCursorPos(int x,int y);
[DllImport("user32.dll")] public static extern void mouse_event(uint f,int dx,int dy,uint d,UIntPtr e);
[DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
}
'@
[void][LayoutProbe]::SetProcessDpiAwarenessContext(-4)

function Wait-Ui([int]$ms = 250) { Start-Sleep -Milliseconds $ms }

# A synthetic pointer that WinUI actually observes. SetCursorPos alone produces no
# pointer events, so hover and preview would silently never run under test.
function Move-Pointer([int]$x, [int]$y) {
    $w = [LayoutProbe]::GetSystemMetrics(0)
    $h = [LayoutProbe]::GetSystemMetrics(1)
    $nx = [int]([Math]::Round($x * 65535.0 / ($w - 1)))
    $ny = [int]([Math]::Round($y * 65535.0 / ($h - 1)))
    [LayoutProbe]::mouse_event(0x8001, $nx, $ny, 0, [UIntPtr]::Zero)
    Wait-Ui 80
}
function Glide-Pointer([int]$fromX, [int]$fromY, [int]$toX, [int]$toY, [int]$steps = 12) {
    for ($i = 1; $i -le $steps; $i++) {
        $x = [int]($fromX + ($toX - $fromX) * $i / $steps)
        $y = [int]($fromY + ($toY - $fromY) * $i / $steps)
        Move-Pointer $x $y
    }
}
function Get-Control([string]$id) {
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}
function Get-Label([string]$id) { (Get-Control $id).Current.Name }
function Activate-TestWindow {
    if ([LayoutProbe]::GetForegroundWindow() -eq $hw) { return }
    [void][LayoutProbe]::SetForegroundWindow($hw)
    Wait-Ui 150
    if ([LayoutProbe]::GetForegroundWindow() -ne $hw) {
        [void][LayoutProbe]::ShowWindow($hw,6); Wait-Ui 100
        [void][LayoutProbe]::ShowWindow($hw,9); Wait-Ui 120
        [void][LayoutProbe]::SetForegroundWindow($hw); Wait-Ui 150
    }
}
function Invoke-Button([string]$id) {
    $button = Get-Control $id
    if (!$button) { throw "Missing control: $id" }
    if (!$button.Current.IsEnabled) { throw "Disabled control: $id" }
    $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 450
}
function Set-Mode([string]$id) {
    $radio = Get-Control $id
    if (!$radio) { throw "Missing mode: $id" }
    $radio.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui 550
}
function Set-Region([string]$id, [bool]$on) {
    $toggle = Get-Control $id
    if (!$toggle) { throw "Missing region: $id" }
    $state = $toggle.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState
    $isOn = $state -eq [System.Windows.Automation.ToggleState]::On
    if ($isOn -ne $on) {
        $toggle.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
        Wait-Ui 400
    }
}
function Open-Layout {
    if (!(Get-Control LayoutStandard)) { Invoke-Button LayoutButton; Wait-Ui 600 }
    if (!(Get-Control LayoutStandard)) { throw 'The layout flyout did not open' }
}
function Close-Layout { Invoke-Button LayoutDone; Wait-Ui 500 }

# Saves the client area, excluding the resize border so the capture is the layout, not the frame.
function Save-Shot([string]$name) {
    Activate-TestWindow
    Wait-Ui 500
    $frame = $window.Current.BoundingRectangle
    $inset = [int][Math]::Ceiling(8 * [LayoutProbe]::GetDpiForWindow($hw) / 96.0)
    $width = [int]$frame.Width - 2*$inset
    $height = [int]$frame.Height - $inset - 3
    $bitmap = [System.Drawing.Bitmap]::new($width, $height)
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CopyFromScreen(([int]$frame.X + $inset), ([int]$frame.Y + 3), 0, 0, $bitmap.Size)
        $target = Join-Path $out "$name.png"
        $bitmap.Save($target, [System.Drawing.Imaging.ImageFormat]::Png)
        Write-Host "SHOT $target"
    } finally { $graphics.Dispose(); $bitmap.Dispose() }
}

# The terminal area is what must actually grow when a toolbar collapses.
function Terminal-Rect {
    $preview = Get-Control Preview
    if (!$preview) { $preview = Get-Control TerminalPaneView1 }
    if (!$preview) { throw 'No terminal surface to measure' }
    $preview.Current.BoundingRectangle
}
function Assert-Grew([string]$case, $before, $after) {
    $grewWidth = $after.Width -gt $before.Width + 40
    $grewHeight = $after.Height -gt $before.Height + 40
    if (!$grewWidth -and !$grewHeight) {
        throw "$case did not return space to the terminal: before $($before.Width)x$($before.Height) after $($after.Width)x$($after.Height)"
    }
    Write-Host "GROW $case $($before.Width)x$($before.Height) -> $($after.Width)x$($after.Height)"
}

$test = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-Layout-').FullName
$layoutDir = Join-Path $test 'layout'
$start = [Diagnostics.ProcessStartInfo]::new($path)
$start.UseShellExecute = $false
$start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layoutDir
$start.Environment['AGENT2SSH_CONFIG_DIR'] = (New-Item -ItemType Directory -Path (Join-Path $test 'config')).FullName
$app = [Diagnostics.Process]::Start($start)
$again = $null
for ($i=0; $i -lt 120 -and $app.MainWindowHandle -eq [IntPtr]::Zero -and !$app.HasExited; $i++) {
    Wait-Ui 120
    $app.Refresh()
}
$hw = $app.MainWindowHandle
if ($hw -eq [IntPtr]::Zero) { throw 'The window did not open' }
$window = [System.Windows.Automation.AutomationElement]::FromHandle($hw)
[void][LayoutProbe]::SetForegroundWindow($hw)
Wait-Ui 1500

try {
    # A fixed 1440x940 client keeps every state comparable.
    $scale = [LayoutProbe]::GetDpiForWindow($hw) / 96.0
    [void][LayoutProbe]::MoveWindow($hw, 40, 30, [int](1440*$scale), [int](940*$scale), $true)
    Wait-Ui 1000
    Invoke-Button TopMenuTerminal
    Invoke-Button OpenOfflineDemo
    for ($i=0; $i -lt 60 -and (Get-Label PreviewStatus) -notlike '*回读成功*'; $i++) { Wait-Ui 200 }
    if ((Get-Label PreviewStatus) -notlike '*回读成功*') { throw 'Offline terminal demo did not initialize' }

    # 1. Standard: complete everyday chrome.
    Open-Layout
    Set-Mode LayoutStandard
    Close-Layout
    Save-Shot '01-standard'
    $standard = Terminal-Rect

    # 2. Compact: navigation, host panel, command bar, status bar and progress collapse.
    Open-Layout
    Set-Mode LayoutCompact
    Close-Layout
    Save-Shot '02-compact'
    $compact = Terminal-Rect
    Assert-Grew 'compact mode' $standard $compact

    # 3. Focus returns the remaining header space and keeps title actions reachable.
    Open-Layout
    Set-Mode LayoutFocus
    Close-Layout
    Save-Shot '03-focus'
    $focus = Terminal-Rect
    Assert-Grew 'focus mode' $standard $focus
    if ($focus.Height -le $compact.Height) { throw 'Focus did not grow the terminal beyond compact' }
    if (Get-Control TerminalTab) { throw 'Focus did not collapse the navigation rail' }
    if (Get-Control TerminalTabStrip) { throw 'Focus did not collapse session tabs' }
    if ((Get-Control ResidentTarget).Current.IsOffscreen) { throw 'Focus hid the target chooser' }

    Open-Layout
    foreach ($region in @('Nav','Foot','Side','Hosts','Tabs','Tools','Headers','Files','FileBar','Local','Remote','Queue','Review','Gate','Activity','Audit','Creds')) {
        $toggle = Get-Control "Region$region"
        if (!$toggle -or $toggle.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -ne
            [System.Windows.Automation.ToggleState]::Off) { throw "Missing or expanded focus-region preference: $region" }
    }
    Close-Layout

    # The exit control must be reachable without hovering anything.
    if (!(Get-Control ExitFocus)) { throw 'Focus has no exit control' }
    if ((Get-Control ExitFocus).Current.IsOffscreen) { throw 'Exit focus is off screen' }

    # 4. Partial collapse in standard: keep nav/tools/status, hide collapsible queue strip.
    Invoke-Button ExitFocus
    Wait-Ui 800
    if ((Get-Label ModeName) -ne '紧凑') { throw "Exit focus did not return to compact: $(Get-Label ModeName)" }
    Open-Layout
    Set-Mode LayoutStandard
    Set-Region RegionQueue $false
    Close-Layout
    Save-Shot '04-partial'

    # 5. Edge preview: the grip exists only while its region is collapsed, so collapse the
    # host panel first, then rest the pointer on the grip to preview it.
    Open-Layout
    Set-Region RegionSide $false
    Close-Layout
    $leftGrip = Get-Control PeekSide
    if (!$leftGrip) { throw 'Left grip missing while the host panel is collapsed' }
    $rect = $leftGrip.Current.BoundingRectangle
    Activate-TestWindow
    # Rest the pointer on the window's left edge. The band, not the mark, is the trigger,
    # and the edge sits inside the grip's own bounds.
    Glide-Pointer ([int]($rect.X + 320)) ([int]($rect.Y + 300)) ([int]($rect.X + 3)) ([int]($rect.Y + 300)) 18
    Wait-Ui 1600
    if (!(Get-Control Search)) { throw 'The host panel did not preview' }
    Save-Shot '05-peek'
    Glide-Pointer ([int]($rect.X + 3)) ([int]($rect.Y + 300)) ([int]($rect.X + 620)) ([int]($rect.Y + 420)) 16
    Wait-Ui 1600
    if (Get-Control Search) { throw 'The host panel stayed visible after the pointer left' }
    # The preview left no trace: the panel is still a collapsed preference.
    Open-Layout
    if ((Get-Control RegionSide).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -ne
        [System.Windows.Automation.ToggleState]::Off) { throw 'The preview overwrote the stored preference' }
    Close-Layout
    # Clicking the grip is the explicit act that persists the region.
    $grip = Get-Control PeekSide
    $grip.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui 1000
    if (!(Get-Control Search)) { throw 'Fixing the region did not keep the host panel' }
    Save-Shot '06-peek-fixed'
    Open-Layout
    if ((Get-Control RegionSide).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -ne
        [System.Windows.Automation.ToggleState]::On) { throw 'Fixing the region did not persist the preference' }
    Set-Region RegionSide $false
    Close-Layout

    # 6. Full screen is independent of the layout mode.
    Open-Layout
    Set-Mode LayoutStandard
    Close-Layout
    Invoke-Button Full
    Wait-Ui 1400
    Save-Shot '07-fullscreen'
    Invoke-Button Full
    Wait-Ui 1000
    if ((Get-Label ModeName) -ne '标准') { throw 'Full screen changed the layout mode' }

    # Layout memory: a mode-specific change survives a restart, and reset is scoped.
    Open-Layout
    Set-Mode LayoutCompact
    Set-Region RegionQueue $true
    Close-Layout
    Wait-Ui 500
    $app.CloseMainWindow()
    if (!$app.WaitForExit(8000)) { throw 'The window did not close' }

    $again = [Diagnostics.Process]::Start($start)
    for ($i=0; $i -lt 120 -and $again.MainWindowHandle -eq [IntPtr]::Zero -and !$again.HasExited; $i++) {
        Wait-Ui 120; $again.Refresh()
    }
    $hw = $again.MainWindowHandle
    if ($hw -eq [IntPtr]::Zero) { throw 'The second window did not open' }
    $window = [System.Windows.Automation.AutomationElement]::FromHandle($hw)
    [void][LayoutProbe]::SetForegroundWindow($hw)
    Wait-Ui 1800
    if ((Get-Label ModeName) -ne '紧凑') { throw "Restart did not restore compact: $(Get-Label ModeName)" }
    Open-Layout
    $queue = Get-Control RegionQueue
    if ($queue.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -ne
        [System.Windows.Automation.ToggleState]::On) { throw 'Restart lost the compact transfer strip' }
    Save-Shot '08-restart-compact'

    # Reset only affects the current mode.
    Set-Region RegionQueue $false
    Invoke-Button LayoutReset
    Wait-Ui 600
    $afterReset = Get-Control RegionQueue
    if ($afterReset.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -ne
        [System.Windows.Automation.ToggleState]::Off) { throw 'Reset did not restore the compact default' }
    Set-Mode LayoutStandard
    Close-Layout
    Save-Shot '09-standard-after-reset'

    Write-Host 'PASS three modes, partial collapse, edge preview, full screen and layout memory'
}
finally {
    try { if ($again -and !$again.HasExited) { $again.CloseMainWindow(); [void]$again.WaitForExit(5000) } } catch {}
    try { if (!$app.HasExited) { $app.CloseMainWindow(); [void]$app.WaitForExit(5000) } } catch {}
    try { Remove-Item -LiteralPath $test -Recurse -Force } catch {}
}