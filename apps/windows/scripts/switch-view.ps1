#requires -Version 7.3
# U14 / U16 / U18 on a live SSH fixture: switching layout must not rebuild a session,
# drop terminal state, interrupt a transfer or steal the IME focus.
[CmdletBinding()]
param([string]$SwitchOutput)
if (!$SwitchOutput) { $SwitchOutput = Join-Path ([IO.Path]::GetTempPath()) 'Agent2SSH-Switch-Shots' }
$out = (New-Item -ItemType Directory -Force -Path $SwitchOutput).FullName
$ErrorActionPreference = 'Stop'

Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class SwitchProbe {
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr x);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h,int mode);
[DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr h,int x,int y,int width,int height,bool redraw);
[DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
[DllImport("user32.dll")] public static extern void mouse_event(uint f,int dx,int dy,uint d,UIntPtr e);
[DllImport("user32.dll")] public static extern int GetSystemMetrics(int i);
}
'@
[void][SwitchProbe]::SetProcessDpiAwarenessContext(-4)
function Wait-Ui([int]$ms = 250) { Start-Sleep -Milliseconds $ms }
function Get-Control([string]$id) {
    $c = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id)
    $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $c)
}
function Get-Label([string]$id) { (Get-Control $id).Current.Name }
function Wait-Ui2([scriptblock]$Condition, [string]$Case, [int]$Seconds = 20) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    do {
        try { if (& $Condition) { return } } catch [System.Windows.Automation.ElementNotAvailableException] {}
        Wait-Ui 100
    } while ($watch.Elapsed.TotalSeconds -lt $Seconds)
    throw $Case
}
function Activate-TestWindow {
    if ([SwitchProbe]::GetForegroundWindow() -eq $hw) { return }
    [void][SwitchProbe]::SetForegroundWindow($hw); Wait-Ui 150
    if ([SwitchProbe]::GetForegroundWindow() -ne $hw) {
        [void][SwitchProbe]::ShowWindow($hw,6); Wait-Ui 100
        [void][SwitchProbe]::ShowWindow($hw,9); Wait-Ui 120
        [void][SwitchProbe]::SetForegroundWindow($hw); Wait-Ui 150
    }
}
function Invoke-Button([string]$id) {
    $b = Get-Control $id
    if (!$b) { throw "Missing control: $id" }
    if (!$b.Current.IsEnabled) { throw "Disabled control: $id" }
    $b.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke(); Wait-Ui 400
}
function Set-Mode([string]$id) {
    (Get-Control $id).GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select(); Wait-Ui 550
}
function Set-Region([string]$id, [bool]$on) {
    $t = Get-Control $id
    $state = $t.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState
    if (($state -eq [System.Windows.Automation.ToggleState]::On) -ne $on) {
        $t.GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle(); Wait-Ui 400
    }
}
function Open-Layout { if (!(Get-Control LayoutStandard)) { Invoke-Button LayoutButton; Wait-Ui 600 } }
function Open-Menu {
    if (!(Get-Control MenuTerminal)) { Invoke-Button TopMenuNav; Wait-Ui 600 }
    if (!(Get-Control MenuTerminal)) { throw 'The title menu did not open' }
}
function Close-Layout { Invoke-Button LayoutDone; Wait-Ui 500 }
function Set-PtyText([string]$text) {
    $input = Get-Control Input
    Activate-TestWindow
    $input.SetFocus()
    Wait-Ui2 { (Get-Control Input).Current.HasKeyboardFocus } 'Terminal did not take focus'
    $input.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($text)
    Wait-Ui 150
}
function Send-PtyLine([string]$text) {
    Set-PtyText $text
    Activate-TestWindow
    (Get-Control Input).SetFocus()
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
    Wait-Ui 400
}

$test = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-Switch-').FullName
$layoutDir = Join-Path $test 'layout'
$start = [Diagnostics.ProcessStartInfo]::new($path)
$start.UseShellExecute = $false
$start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layoutDir
$app = [Diagnostics.Process]::Start($start)
for ($i=0; $i -lt 120 -and $app.MainWindowHandle -eq [IntPtr]::Zero; $i++) { Wait-Ui 120; $app.Refresh() }
$hw = $app.MainWindowHandle
if ($hw -eq [IntPtr]::Zero) { throw 'The window did not open' }
$window = [System.Windows.Automation.AutomationElement]::FromHandle($hw)
[void][SwitchProbe]::SetForegroundWindow($hw)
Wait-Ui 1500
try {
    $scale = [SwitchProbe]::GetDpiForWindow($hw) / 96.0
    [void][SwitchProbe]::MoveWindow($hw, 40, 30, [int](1440*$scale), [int](940*$scale), $true)
    Wait-Ui 1000

    # Open a real session so the switch has something to preserve.
    if ((Get-Control HostsTab).Current.HelpText -ne '主机侧栏已展开') { Invoke-Button HostsTab }
    Wait-Ui2 { (Get-Label Service) -like '*2 台主机*' } 'Fixture hosts did not load' 30
    $items = @((Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition) |
        Where-Object { $_.Current.Name -like 'w3-one*127.0.0.1*' })
    if ($items.Count -ne 1) { throw 'Expected exactly one w3-one fixture row' }
    $items[0].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Invoke-Button OpenHost
    Wait-Ui2 { (Get-Label Bytes) -eq '已收到远端输出' } 'PTY did not connect' 30
    Invoke-Button ActivityTab
    Wait-Ui2 { (Get-Label SessionInfo) -match 'PTY  [a-f0-9-]{36}' } 'No terminal id'
    $beforeInfo = Get-Label SessionInfo
    $idBefore = if ($beforeInfo -match 'PTY  ([a-f0-9-]{36})') { $Matches[1] } else { throw 'no id' }
    Invoke-Button TerminalTab

    # Leave uncommitted input in the terminal: a mode switch must not commit or drop it.
    Set-PtyText 'echo W00-uncommitted'
    $bufferBefore = (Get-Control Input).GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value

    # U14: standard -> compact -> focus -> exit, checking the session each time.
    Open-Layout; Set-Mode LayoutCompact; Close-Layout; Wait-Ui 800
    if (Get-Control ActivityTab) { throw 'Compact did not collapse the navigation rail' }
    Open-Menu; Invoke-Button MenuActivity; Wait-Ui 700
    $midInfo = Get-Label SessionInfo
    if ($midInfo -notmatch "PTY  $idBefore") { throw "Compact mode changed the PTY: $midInfo" }
    Open-Menu; Invoke-Button MenuTerminal; Wait-Ui 700
    Open-Layout; Set-Mode LayoutFocus; Close-Layout; Wait-Ui 900
    if (Get-Control TerminalTab) { throw 'Focus did not collapse the navigation rail' }
    Open-Menu; Invoke-Button MenuActivity; Wait-Ui 700
    $focusInfo = Get-Label SessionInfo
    if ($focusInfo -notmatch "PTY  $idBefore") { throw "Focus mode changed the PTY: $focusInfo" }
    Open-Menu; Invoke-Button MenuTerminal; Wait-Ui 700
    Open-Layout; Set-Mode LayoutStandard; Close-Layout; Wait-Ui 800

    # The uncommitted text is still there and was never sent.
    $input = Get-Control Input
    $bufferAfter = $input.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).Current.Value
    if ($bufferAfter -ne $bufferBefore) {
        throw "Switching modes changed the uncommitted input: [$bufferBefore] -> [$bufferAfter]"
    }

    # U18: the target chooser, layout, and exit stay reachable while tabs are collapsed.
    Open-Layout; Set-Mode LayoutFocus; Close-Layout; Wait-Ui 900
    if ((Get-Control ResidentTarget).Current.IsOffscreen) { throw 'The target chooser is not reachable in focus mode' }
    if ((Get-Control ExitFocus).Current.IsOffscreen) { throw 'Exit focus is not reachable in focus mode' }
    if ((Get-Control LayoutButton).Current.IsOffscreen) { throw 'The layout entry is not reachable in focus mode' }

    # F11 is independent of the mode.
    Invoke-Button Full; Wait-Ui 1200
    if ((Get-Label ModeName) -ne '专注') { throw 'Full screen changed the layout mode' }
    Invoke-Button Full; Wait-Ui 1000
    if ((Get-Label ModeName) -ne '专注') { throw 'Leaving full screen changed the layout mode' }

    # U16: a preview never writes a preference.
    Invoke-Button ExitFocus; Wait-Ui 800
    Open-Layout; Set-Mode LayoutStandard; Set-Region RegionSide $false; Close-Layout
    $grip = Get-Control PeekSide
    if (!$grip) { throw 'No left grip while the host panel is collapsed' }
    $r = $grip.Current.BoundingRectangle
    Activate-TestWindow
    $w = [SwitchProbe]::GetSystemMetrics(0); $h = [SwitchProbe]::GetSystemMetrics(1)
    function Move-PointerTo([int]$x, [int]$y) {
        [SwitchProbe]::mouse_event(0x8001, [int]([Math]::Round($x*65535.0/($w-1))),
            [int]([Math]::Round($y*65535.0/($h-1))), 0, [UIntPtr]::Zero); Wait-Ui 80
    }
    for ($i=1; $i -le 18; $i++) { Move-PointerTo ([int]($r.X+320-($i*18))) ([int]($r.Y+300)) }
    Wait-Ui 1500
    if (!(Get-Control Search)) { throw 'The edge preview did not show the host panel' }
    for ($i=1; $i -le 16; $i++) { Move-PointerTo ([int]($r.X+3+($i*38))) ([int]($r.Y+300+($i*8))) }
    Wait-Ui 1500
    if (Get-Control Search) { throw 'The preview did not retract' }
    Open-Layout
    if ((Get-Control RegionSide).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Current.ToggleState -ne
        [System.Windows.Automation.ToggleState]::Off) { throw 'The preview wrote a preference' }
    Close-Layout

    # Save one frame of the fully collapsed state for the record.
    Open-Layout; Set-Mode LayoutFocus; Close-Layout; Wait-Ui 900
    Activate-TestWindow; Wait-Ui 400
    $frame = $window.Current.BoundingRectangle
    $inset = [int][Math]::Ceiling(8 * [SwitchProbe]::GetDpiForWindow($hw) / 96.0)
    $bmp = [System.Drawing.Bitmap]::new([int]$frame.Width - 2*$inset, [int]$frame.Height - $inset - 3)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try {
        $g.CopyFromScreen(([int]$frame.X + $inset), ([int]$frame.Y + 3), 0, 0, $bmp.Size)
        $bmp.Save((Join-Path $out '10-focus-live-session.png'), [System.Drawing.Imaging.ImageFormat]::Png)
        Write-Host "SHOT $(Join-Path $out '10-focus-live-session.png')"
    } finally { $g.Dispose(); $bmp.Dispose() }

    Write-Host "PASS mode switching kept PTY $idBefore, uncommitted input, focus-mode exit, F11 independence and preview non-persistence"
}
finally {
    try { if (!$app.HasExited) { $app.CloseMainWindow(); [void]$app.WaitForExit(8000) } } catch {}
    try { Remove-Item -LiteralPath $test -Recurse -Force } catch {}
}
