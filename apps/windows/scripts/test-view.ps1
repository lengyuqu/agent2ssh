#requires -Version 7.3
# Interactive Win11 desktop. Keep the test window in front while keys are sent.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package, [switch]$ChineseIme, [switch]$RemoteFixture)

$ErrorActionPreference = 'Stop'
$path = (Resolve-Path -LiteralPath "$Package/Agent2SSHNative.exe").Path
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing,System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class WindowProbe {
[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr x);
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h,int mode);
[DllImport("user32.dll")] public static extern bool MoveWindow(IntPtr h,int x,int y,int width,int height,bool redraw);
[DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr h);
[DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h,uint message,IntPtr w,IntPtr l);
}
'@
[void][WindowProbe]::SetProcessDpiAwarenessContext(-4)
function Get-Control([string]$Id) {
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
    $window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}
function Get-Label([string]$Id) { (Get-Control $Id).Current.Name }
function Wait-Ui([int]$ms=250){ Start-Sleep -Milliseconds $ms }
function Check-Foreground {
    if ([WindowProbe]::GetForegroundWindow() -ne $hw) { throw 'Test window lost foreground. No keys sent.' }
}
function Send-Keys([string]$value){ Check-Foreground; [System.Windows.Forms.SendKeys]::SendWait($value); Wait-Ui }
function Invoke-Button([string]$id) {
    (Get-Control $id).GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
    Wait-Ui
}
function Invoke-Toggle([string]$id) {
    (Get-Control $id).GetCurrentPattern([System.Windows.Automation.TogglePattern]::Pattern).Toggle()
    Wait-Ui
}
function Get-Events { (Get-Control Bytes).Current.HelpText }

function Open-FixtureHost([int]$Index) {
    Invoke-Button HostsTab
    for ($i=0; $i -lt 150 -and (Get-Label Service) -notlike '*2 台主机*'; $i++) { Wait-Ui 200 }
    $items = (Get-Control HostList).FindAll([System.Windows.Automation.TreeScope]::Children,
        [System.Windows.Automation.Condition]::TrueCondition)
    Assert-View ($items.Count -eq 2 -and $items[0].Current.Name -like 'w3-one*127.0.0.1*') 'Fixture discovery'
    $items[$Index].GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
    Wait-Ui
    Invoke-Button OpenHost
}

function Test-RemoteView {
    $dir = $env:AGENT2SSH_CONFIG_DIR
    if (!$dir -or (Split-Path $dir -Leaf) -notlike 'Agent2SSH-W3-*' -or
        !(Test-Path -LiteralPath "$dir/client") -or $env:AGENT2SSH_DAEMON_ADDR -notmatch '^127\.0\.0\.1:\d+$') {
        throw 'Only use with test-pty.ps1 -Window'
    }
    Open-FixtureHost 0
    for ($i=0; $i -lt 80 -and (Get-Label Bytes) -ne '已收到远端输出'; $i++) { Wait-Ui 150 }
    Assert-View ((Get-Label Bytes) -eq '已收到远端输出') 'No PTY output'
    [void][WindowProbe]::PostMessage($hw,0x50,0,0x4090409)
    Wait-Ui 400
    Send-Keys 'stty size{ENTER}'
    Wait-Ui
    Assert-Anchor
    Send-Keys 'seq 1 310000'
    Check-Foreground
    [System.Windows.Forms.SendKeys]::SendWait('{ENTER}')
    Invoke-Button ActivityTab
    Assert-View ((Get-Label SessionInfo) -match 'PTY  ([a-f0-9-]+)') 'Missing terminal ID'
    $id = $Matches[1]
    Assert-View ((Get-Label FocusLabel) -eq '暂停输入') 'Background input enabled'
    for ($i=0; $i -lt 180; $i++) {
        $info = Get-Label SessionInfo
        if ($info -match '接收  ([\d,]+) B' -and [long]($Matches[1].Replace(',','')) -gt 2368900) { break }
        Wait-Ui 200
    }
    Assert-View ($i -lt 180 -and $info.Contains($id)) 'Output stopped or terminal changed'
    Invoke-Button TerminalTab
    Assert-Anchor
    Send-Keys 'exit{ENTER}'
    for ($i=0; $i -lt 40 -and (Get-Label Bytes) -ne '已关闭'; $i++) { Wait-Ui 150 }
    Assert-View ((Get-Label Bytes) -eq '已关闭' -and !(Get-Events)) 'No clean close or remote input retained'
    Write-Host "PASS WinUI host selection, terminal $id, background output, resume and exit"
    Open-FixtureHost 0
    for ($i=0; $i -lt 80 -and (Get-Label Bytes) -ne '已收到远端输出'; $i++) { Wait-Ui 150 }
    Invoke-Button ActivityTab
    $prior = Get-Label SessionInfo
    Assert-View ($prior -like 'w3-one*已收到远端输出*' -and !$prior.Contains($id)) 'Reopen'
    Open-FixtureHost 1
    Invoke-Button CloseButton
    Invoke-Button ActivityTab
    Assert-View ((Get-Label SessionInfo) -eq $prior) 'Cancelled switch'
    Open-FixtureHost 1
    Invoke-Button PrimaryButton
    for ($i=0; $i -lt 80 -and (Get-Label TitleLabel) -ne 'w3-two'; $i++) { Wait-Ui 150 }
    for ($i=0; $i -lt 80 -and (Get-Label Bytes) -ne '已收到远端输出'; $i++) { Wait-Ui 150 }
    Invoke-Button ActivityTab
    Assert-View ((Get-Label SessionInfo) -like 'w3-two*已收到远端输出*') 'Replacement terminal'
    [void]$app.CloseMainWindow()
    Wait-Ui 500
    Invoke-Button PrimaryButton
    Assert-View ($app.WaitForExit(5000)) 'Close active terminal'
    Write-Host 'PASS reopen, cancel switch, replace PTY and confirm active window close'
}

function Assert-View($Condition, [string]$Case) {
    if (!$Condition) { throw "$Case / $(Get-Label CanvasInfo) / $(Get-Label Bytes) / $(Get-Events)" }
}
function Assert-Anchor {
    $grid = Get-Label CanvasInfo
    Assert-View ($grid -match '行 (\d+)\s+列 (\d+)') 'No visible cursor'
    $row = [int]$Matches[1] - 1
    $col = [int]$Matches[2] - 1
    $point = (Get-Control Input).Current.BoundingRectangle
    $view = (Get-Control Preview).Current.BoundingRectangle
    $size = [int](Get-Label SizeLabel)
    $ratio = [WindowProbe]::GetDpiForWindow($hw) / 96
    $dx = $point.Left - $view.Left - $col * [Math]::Ceiling($size * 0.6 * $ratio)
    $dy = $point.Top - $view.Top - $row * [Math]::Ceiling($size * 1.5 * $ratio)
    Assert-View ([Math]::Abs($dx) -le 1 -and [Math]::Abs($dy) -le 1) "IME anchor mismatch $dx,$dy px"
}
function Test-ChineseInput {
    Send-Keys 'zhongwen'
    Assert-View ((Get-Events) -match '组合开始' -and (Get-Label Bytes) -eq '等待输入') 'Expected Chinese composition'
    Send-Keys '{RIGHT}{LEFT}{BACKSPACE}{ESC}'
    Assert-View ((Get-Label Bytes) -eq '等待输入') 'Candidate navigation or cancellation emitted bytes'
    Send-Keys 'zhongwen'
    (Get-Control Reload).SetFocus()
    Wait-Ui
    Assert-View ((Get-Label Bytes) -eq '等待输入') 'Focus loss emitted bytes'
    (Get-Control Input).SetFocus()
    Wait-Ui
    Assert-View ((Get-Label FocusLabel) -eq '终端已聚焦') 'Refocus terminal'
    foreach ($choice in '1',' ','1',' ') {
        Send-Keys 'zhongwen'
        $before = Get-Events
        Assert-View (($before -split "`n")[0] -match '更新') 'Expected preedit before selection'
        Send-Keys "$choice{ENTER}"
        $events = Get-Events
        $first = [int](($before.Trim() -split '\s+')[0])
        $sent = @($events -split "`n" | Where-Object {
            [int](($_.Trim() -split '\s+')[0]) -gt $first -and $_ -match '文本   |按键   '
        })
        Assert-View ($sent.Count -eq 2 -and $sent[1] -match '文本   E4 B8 AD E6 96 87$' -and
            $sent[0] -match '按键   0D$') 'Expected a single Chinese commit then CR'
        Assert-Anchor
    }
    Write-Host 'PASS Chinese composition, navigation, cancel, focus loss and four lines'
}

$app=[Diagnostics.Process]::Start($path)
try {
    for($i=0; $i -lt 100; $i++){
        Wait-Ui 100
        $app.Refresh()
        if($app.HasExited){throw "early exit $($app.ExitCode)"}
        $hw=$app.MainWindowHandle
        if ($hw -ne 0){
            $window=[System.Windows.Automation.AutomationElement]::FromHandle($hw)
            if(Get-Label PreviewStatus){break}
        }
    }
    if (!$hw -or !(Get-Label PreviewStatus)) { throw 'Timed out waiting for WinUI' }
    [void][WindowProbe]::SetForegroundWindow($hw)
    Wait-Ui 500
    if ([WindowProbe]::GetForegroundWindow() -ne $hw) {
        [void][WindowProbe]::ShowWindow($hw,6); Wait-Ui 180
        [void][WindowProbe]::ShowWindow($hw,9); Wait-Ui 180
        (Get-Control Input).SetFocus()
        Wait-Ui 300
    }

    Check-Foreground
    Assert-View ((Get-Label PreviewStatus) -like '*回读成功*') 'Startup'
    Assert-Anchor
    if ($RemoteFixture) { Test-RemoteView; return }
    if ($ChineseIme) { Test-ChineseInput }
    Send-Keys '{F6}'
    Assert-View ((Get-Label FocusLabel) -eq '点击终端输入') 'Leave terminal'
    Send-Keys '{F6}'
    Send-Keys '{TAB}'
    Assert-View ((Get-Label Bytes) -eq '09') 'Tab'
    Send-Keys '{UP}'
    Assert-View ((Get-Label Bytes) -eq '1B 5B 41') 'Normal cursor'
    Invoke-Toggle Alternate
    Send-Keys '{UP}'
    Assert-View ((Get-Label CanvasInfo) -like '副屏*' -and (Get-Label Bytes) -eq '1B 4F 41') 'Application cursor'
    Invoke-Toggle Alternate
    $history = (Get-Control History).GetCurrentPattern([System.Windows.Automation.RangeValuePattern]::Pattern)
    $history.SetValue(0)
    Wait-Ui
    Assert-View ((Get-Label CanvasInfo) -like '*历史*') 'Scrollback'
    $history.SetValue($history.Current.Maximum)
    Wait-Ui
    Assert-Anchor
    Invoke-Button Larger
    Assert-Anchor
    Invoke-Button Smaller
    Assert-Anchor
    foreach ($width in 1280,1200,1150,1230,1350) {
        [void][WindowProbe]::MoveWindow($hw,80,80,$width,920,$true)
        Wait-Ui 180
        Assert-Anchor
    }
    [void][WindowProbe]::ShowWindow($hw,6)
    Wait-Ui
    [void][WindowProbe]::ShowWindow($hw,9)
    Wait-Ui
    (Get-Control Input).SetFocus()
    Wait-Ui
    Assert-Anchor
    $before = Get-Label CanvasInfo
    Send-Keys '{F11}'
    Wait-Ui
    Assert-View ((Get-Label CanvasInfo) -ne $before) 'Enter fullscreen'
    Assert-Anchor
    Send-Keys '{F11}'
    Wait-Ui
    Assert-View ((Get-Label CanvasInfo) -eq $before) 'Restore fullscreen'
    Assert-Anchor
    Send-Keys '^c'
    Assert-View ((Get-Label Bytes) -eq '03') 'Interrupt'
    Write-Host "PASS focus, keys, screen switch, history, font, resize, restore and fullscreen / $(Get-Label CanvasInfo)"
} finally {
    if(!$app.HasExited) {
        [void]$app.CloseMainWindow()
        if(!$app.WaitForExit(4000)){ $app.Kill(); throw "Window hung" }
    }
    if ($app.ExitCode) { throw "App exited with $($app.ExitCode)" }
    $app.Dispose()
}
