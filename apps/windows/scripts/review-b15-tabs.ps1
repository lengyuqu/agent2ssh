#requires -Version 7.3
# Invoke through review-b4-hosts.ps1 -B15Tabs after the isolated WinUI, daemon and SSH fixtures start.
if (!$B15Tabs -or !$app -or !$window -or !$left -or !$right) {
    throw 'Use pwsh -STA -File review-b4-hosts.ps1 -Package <directory> -B15Tabs.'
}
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') { throw 'Use pwsh -STA.' }

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class B15TabDesktop
{
    [StructLayout(LayoutKind.Sequential)] private struct Point { public int X, Y; }
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] private static extern void mouse_event(uint flags, uint x, uint y, uint data, UIntPtr extra);
    [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Point point);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr CreateWindowEx(int exStyle, string type, string text, uint style,
        int x, int y, int width, int height, IntPtr parent, IntPtr menu, IntPtr instance, IntPtr param);
    [DllImport("user32.dll")] public static extern bool DestroyWindow(IntPtr window);

    public static void Move(int x, int y) {
        // Absolute injected movement delivers PointerMoved across the virtual desktop.
        uint dx = (uint)Math.Round((x - GetSystemMetrics(76) + 0.5) * 65536 / GetSystemMetrics(78));
        uint dy = (uint)Math.Round((y - GetSystemMetrics(77) + 0.5) * 65536 / GetSystemMetrics(79));
        mouse_event(0xC001, dx, dy, 0, UIntPtr.Zero);
    }
    public static void Button(uint flags) => mouse_event(flags, 0, 0, 0, UIntPtr.Zero);
    public static IntPtr Cover(int x, int y) {
        // Topmost tool window without activation, to exercise capture through another HWND.
        return CreateWindowEx(0x08000088, "BUTTON", "B15 fixture", 0x90800000,
            x - 22, y - 14, 44, 28, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
    }
    public static bool OwnsPoint(IntPtr window, int x, int y) => window != IntPtr.Zero &&
        WindowFromPoint(new Point { X = x, Y = y }) == window;
}
'@

function B15-TabPoint([string]$id) {
    Wait-Until { Visible $id } "No visible target $id"
    $bounds = (Ui $id).Current.BoundingRectangle
    Check (!$bounds.IsEmpty -and $bounds.Width -gt 20) "No usable bounds for $id"
    @( [int]($bounds.Left + ($bounds.Width * .34)), [int]($bounds.Top + ($bounds.Height * .5)) )
}
function B15-Click([string]$id, [switch]$rightButton) {
    Foreground
    $point = B15-TabPoint $id
    [B15TabDesktop]::Move($point[0], $point[1])
    Start-Sleep -Milliseconds 100
    if ($rightButton) {
        [B15TabDesktop]::Button(0x08)
        Start-Sleep -Milliseconds 60
        [B15TabDesktop]::Button(0x10)
    } else {
        [B15TabDesktop]::Button(0x02)
        Start-Sleep -Milliseconds 60
        [B15TabDesktop]::Button(0x04)
    }
}
function B15-Drag([string]$source, [string]$destination, [switch]$escape, [switch]$crossWindow) {
    Foreground
    $from = B15-TabPoint $source
    $to = B15-TabPoint $destination
    [B15TabDesktop]::Move($from[0], $from[1])
    Start-Sleep -Milliseconds 90
    $cover = [IntPtr]::Zero
    [B15TabDesktop]::Button(0x02)
    try {
        Start-Sleep -Milliseconds 130
        for ($step = 1; $step -le 12; $step++) {
            [B15TabDesktop]::Move([int]($from[0] + ($to[0] - $from[0]) * $step / 12),
                [int]($from[1] + ($to[1] - $from[1]) * $step / 12))
            Start-Sleep -Milliseconds 35
        }
        if ($escape) { Keys '{ESC}' }
        if ($crossWindow) {
            $cover = [B15TabDesktop]::Cover($to[0], $to[1])
            [System.Windows.Forms.Application]::DoEvents()
            Wait-Until { [B15TabDesktop]::OwnsPoint($cover, $to[0], $to[1]) } 'Independent HWND did not cover the drop point' 3
            Check ([HostReviewWindow]::GetForegroundWindow() -eq [IntPtr]$window.Current.NativeWindowHandle) 'Cover switched foreground window'
        }
    } finally {
        [B15TabDesktop]::Button(0x04)
        Start-Sleep -Milliseconds 230
        if ($cover -ne [IntPtr]::Zero) { [void][B15TabDesktop]::DestroyWindow($cover) }
    }
}
function B15-ExpectOrder([string[]]$ids) {
    Wait-Until {
        $last = [double]::NegativeInfinity
        foreach ($id in $ids) {
            if (!(Visible $id)) { return $false }
            $bounds = (Ui $id).Current.BoundingRectangle
            if ($bounds.IsEmpty -or $bounds.Left -le $last) { return $false }
            $last = $bounds.Left
        }
        return $true
    } "Tab order differs from $($ids -join ', ')"
}
function B15-Selected([string]$id) {
    if ($app.HasExited) { throw "WinUI exited with code $($app.ExitCode) while checking $id" }
    $tab = Ui $id
    return $tab -and $tab.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Current.IsSelected
}
function B15-Settle([int]$count) {
    Wait-Until {
        $rows = @((Api '/sessions/usage').sessions)
        $rows.Count -eq $count -and @($rows | Where-Object pending).Count -eq 0
    } "Expected $count settled daemon sessions" 30
    @((Api '/sessions/usage').sessions | Sort-Object host,id | Select-Object host,id,kind)
}
function B15-Snapshot([int]$count) {
    [ordered]@{
        sessions = @(B15-Settle $count)
        logins = @(Get-LoginCount $left; Get-LoginCount $right)
        terminalSends = @(Api '/audit?limit=100' | Where-Object action -CEQ 'terminal_send').Count
    }
}
function B15-ActiveId([string]$alias) {
    Invoke-Ui ActivityTab
    Wait-Until { (Label SessionInfo) -like "$alias*已收到远端输出*PTY  *" } "No live active PTY for $alias"
    Check ((Label SessionInfo) -match 'PTY  ([a-f0-9-]{36})') "No PTY ID for $alias"
    $id = $Matches[1]
    Invoke-Ui TerminalTab
    return $id
}
function B15-Open([string]$alias, [int]$number) {
    Invoke-Ui NewTerminalButton
    Invoke-Ui "NewTerminalHost-$alias"
    Wait-Until { (B15-Selected "TerminalSessionTab$number") -and (Label Bytes) -eq '已收到远端输出' } "Tab $number for $alias did not start" 30
    B15-ActiveId $alias
}

$offline = 'TerminalOfflineTab'
$one = 'TerminalSessionTab1'
$two = 'TerminalSessionTab2'
$three = 'TerminalSessionTab3'
Wait-Until { Visible TerminalTabStrip } 'Terminal tab strip has no accessible identifier'
$first = B15-Open 'prod-api' 1
$second = B15-Open 'prod-api' 2
$third = B15-Open 'stage-worker' 3
Check ($first -cne $second) 'Same-host tabs shared a PTY ID'
B15-ExpectOrder @($offline, $one, $two, $three)
Invoke-Ui SplitTerminal
Invoke-Ui SplitRight
Wait-Until { (Visible TerminalPaneSelect3) -and (Visible TerminalPaneSelect4) -and
    (Label Bytes) -eq '已收到远端输出' } 'The third tab did not split into two live panes' 30
$fourth = B15-ActiveId 'stage-worker'
Check ($third -cne $fourth -and !(Visible TerminalSessionTab4)) 'Split did not preserve the group or opened a separate tab'

# Generate genuine delayed output before the measured interval, while moving no terminal input.
B15-Click $one
Wait-Until { B15-Selected $one } 'Click did not select the first same-host tab'
(Ui Input).SetFocus()
Set-Value Input 'sleep 4; echo B15_BACKGROUND_READY'
Keys '{ENTER}'
B15-Click $three
Wait-Until { B15-Selected $three } 'Click did not select the split tab'
if (!(Visible FileRemotePath)) { Invoke-Ui FilesToggle }
Wait-Until { (Visible FileRemotePath) -and (Ui FileRemotePath).Current.IsEnabled } 'No attached file drawer'
Set-Value FileRemotePath '/tmp'
Invoke-Ui FileRemoteGo
Wait-Until { (Get-Value FileRemotePath) -eq '/tmp' -and (Ui FileRemoteList).Current.IsEnabled } 'File drawer could not read /tmp'
B15-Click $three -rightButton
Invoke-Ui TabContextRename
Wait-Until { Visible TabRenameInput } 'Missing existing tab rename action'
Set-Value TabRenameInput 'B15 split'
Invoke-Ui PrimaryButton
Wait-Until { (Label $three) -like 'B15 split*2 格*' -and (Label $one) -like '*•*' } 'Missing named split group or real unread output'
(Ui Input).SetFocus()
Wait-Until { (Ui Input).Current.HasKeyboardFocus } 'Terminal input did not take focus'
$inputIdentity = (Ui Input).GetRuntimeId() -join ','
$before = B15-Snapshot 4
Check (($before.logins -join ',') -eq '2,2' -and ($before.sessions.id -contains $first) -and
    ($before.sessions.id -contains $second) -and ($before.sessions.id -contains $third) -and
    ($before.sessions.id -contains $fourth)) 'The original four PTYs did not match two logins per fixture'
Write-Json 'b15-tabs-before.json' $before

B15-Drag $two $one
B15-ExpectOrder @($offline, $two, $one, $three)
Check ((B15-Selected $three) -and (Ui Input).Current.HasKeyboardFocus -and
    ((Ui Input).GetRuntimeId() -join ',') -eq $inputIdentity) 'Background drag changed the current input or focus'
B15-Drag $three $two
B15-ExpectOrder @($offline, $three, $two, $one)
Check ((B15-Selected $three) -and (Ui Input).Current.HasKeyboardFocus -and
    ((Ui Input).GetRuntimeId() -join ',') -eq $inputIdentity -and (Visible TerminalPaneSelect3) -and
    (Visible TerminalPaneSelect4) -and (Get-Value FileRemotePath) -eq '/tmp' -and
    (Label $three) -like 'B15 split*2 格*' -and (Label $one) -like '*•*') 'Active group drag changed split, focus, name, file drawer or unread output'
Pass 'Physical mouse moved a background same-host tab and the active split group, preserving focus, name, unread output and drawer'

B15-Drag $three $offline
B15-ExpectOrder @($offline, $three, $two, $one)
B15-Drag $one $two -escape
B15-ExpectOrder @($offline, $three, $two, $one)
B15-Drag $one $two -crossWindow
B15-ExpectOrder @($offline, $three, $two, $one)
Check ((B15-Selected $three) -and (Ui Input).Current.HasKeyboardFocus) 'Rejected or cancelled drop changed the current pane'
Pass 'Offline tab, Escape and a separate covering window all reject a drop'

B15-Click $three -rightButton
Wait-Until { (Visible TabContextMoveLeft) -and (Visible TabContextMoveRight) } 'No tab move menu'
Check (!(Ui TabContextMoveLeft -popup).Current.IsEnabled -and (Ui TabContextMoveRight -popup).Current.IsEnabled) 'Left boundary menu state is wrong'
Invoke-Ui TabContextMoveRight
B15-ExpectOrder @($offline, $two, $three, $one)
Check (B15-Selected $three) 'Move-right menu changed the active group'
B15-Click $one -rightButton
Wait-Until { (Visible TabContextMoveLeft) -and (Visible TabContextMoveRight) } 'No background tab move menu'
Check ((Ui TabContextMoveLeft -popup).Current.IsEnabled -and !(Ui TabContextMoveRight -popup).Current.IsEnabled) 'Right boundary menu state is wrong'
Invoke-Ui TabContextMoveLeft
B15-ExpectOrder @($offline, $two, $one, $three)
Check ((B15-Selected $three) -and (Label $one) -like '*•*') 'Background menu action activated that tab or cleared unread output'
$after = B15-Snapshot 4
Write-Json 'b15-tabs-after-moves.json' $after
Check (($after | ConvertTo-Json -Depth 5 -Compress) -ceq ($before | ConvertTo-Json -Depth 5 -Compress)) 'Moves changed PTY identities, OpenSSH logins or terminal-send audit count'
Check ((B15-ActiveId 'stage-worker') -ceq $fourth) 'Moved split group changed the active pane PTY'
Pass 'Accessible tab menu moves both ways, disables crossing boundaries and leaves all four daemon PTYs, logins and terminal audit counts intact'

# Reordering the background prod-api tab must not count as visiting it for host reuse.
Ensure-Sidebar
Select-Host 'prod-api'
Invoke-Ui OpenHost
Wait-Until { B15-Selected $one } 'Same-host reuse ignored the actual most recently active tab'
Check ((B15-ActiveId 'prod-api') -ceq $first) 'Host reuse did not return to the original most recent PTY'
Keys '^{TAB}'
Wait-Until { B15-Selected $three } 'Ctrl+Tab did not follow the visual order into the split group'
Check ((B15-ActiveId 'stage-worker') -ceq $fourth -and (Get-Value FileRemotePath) -eq '/tmp') 'Keyboard return lost the split pane or drawer'
Keys '^{TAB}'
Wait-Until { B15-Selected $two } 'Ctrl+Tab did not wrap to the first SSH tab'
Check ((B15-ActiveId 'prod-api') -ceq $second) 'Keyboard wrap changed the same-host PTY identity'
Keys '^+{TAB}'
Wait-Until { B15-Selected $three } 'Ctrl+Shift+Tab did not wrap backwards'
Pass 'Host reuse preserves activation order and keyboard traversal follows the reordered visual strip in both directions'

$buttonCondition = [System.Windows.Automation.PropertyCondition]::new(
    [System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
$close = (Ui $one).FindFirst([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
foreach ($id in $one, $two, $three) {
    $button = (Ui $id).FindFirst([System.Windows.Automation.TreeScope]::Descendants, $buttonCondition)
    Check ($button -and !$button.Current.IsOffscreen -and !$button.Current.BoundingRectangle.IsEmpty) "Missing native tab template or close button on $id"
}
$close.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
Invoke-Ui PrimaryButton
Wait-Until { !(Visible $one) } 'Closing the moved group did not remove it'
B15-ExpectOrder @($offline, $two, $three)
$remaining = B15-Snapshot 3
Write-Json 'b15-tabs-after-close.json' $remaining
Check ((B15-Selected $three) -and $remaining.sessions.id -notcontains $first -and
    (($remaining.logins -join ',') -eq '2,2')) 'Closing removed the wrong group or changed SSH login counts'
Keys '^+{TAB}'
Wait-Until { B15-Selected $two } 'Keyboard navigation still visited the closed group'
Pass 'Closing a moved group removes only its own PTY and keyboard position'
