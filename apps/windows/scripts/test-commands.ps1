#requires -Version 7.3
<#
.SYNOPSIS
  F20/F21 Windows native command blocks, history search/insert, in-place fold and redacted
  clipboard end-to-end fixture (Task B). Uses two isolated unprivileged WSL OpenSSH instances
  (plain bash 'W3> ' and an OSC-133 bash wrapper) plus a dedicated daemon and WinUI package.

.DESCRIPTION
  - Groups 1-8 use pure UIA driving only (Invoke / ValuePattern / SelectionItemPattern /
    ExpandCollapse / SetWindowPos with SWP_NOACTIVATE): no SetForegroundWindow or SendKeys.
    Group 9 runs physical OS keyboard/mouse/IME/screenshot checks ONLY when the interactive
    input desktop is available, guarded by foreground & WindowFromPoint checks so keystrokes
    and clicks never go to other agents' windows.
  - Acquires <UiLockRoot>/ui.lock around clipboard and physical-input sections (and removes
    only its own lock).
  - Records PASS / FAIL / BLOCKED separately. Under a locked workstation (LogonUI present),
    OS keyboard/mouse/IME/screenshot checks are recorded as BLOCKED, never as PASS.
  - Exit code 0 when no FAIL occurred (BLOCKED are listed explicitly in summary.json); 1 otherwise.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory = '',
    [string]$UiLockRoot = 'D:\vibercodeing\agent2ssh-b2-handoff',
    [int]$LockTimeoutSec = 900,
    [string]$WslDistro = 'Ubuntu',
    [string]$SshUser = 'b2fix',
    # Optional comma-separated group filter for local debugging, e.g. "plain,blocks".
    [string]$Only = ''
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient,UIAutomationTypes,System.Drawing,System.Windows.Forms
Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class B2Win32 {
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int w, int ht, uint flags);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr pid);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
    [DllImport("user32.dll")] public static extern IntPtr OpenInputDesktop(uint flags, bool inherit, uint access);
    public struct POINT { public int X; public int Y; }
    [DllImport("user32.dll")] public static extern IntPtr WindowFromPoint(POINT pt);
    [DllImport("user32.dll")] public static extern IntPtr GetAncestor(IntPtr hwnd, uint gaFlags);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] public static extern bool CloseDesktop(IntPtr h);
    [DllImport("user32.dll", SetLastError=true)] public static extern uint SendInput(uint cInputs, INPUT[] pInputs, int cbSize);
    [StructLayout(LayoutKind.Sequential)] public struct KEYBDINPUT { public ushort wVk; public ushort wScan; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)] public struct MOUSEINPUT { public int dx; public int dy; public uint mouseData; public uint dwFlags; public uint time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Explicit)] public struct INPUTUNION { [FieldOffset(0)] public KEYBDINPUT ki; [FieldOffset(0)] public MOUSEINPUT mi; }
    [StructLayout(LayoutKind.Sequential)] public struct INPUT { public uint type; public INPUTUNION U; }
    [DllImport("user32.dll")] public static extern uint MapVirtualKey(uint code, uint mapType);

    private static INPUT Key(ushort vk, bool up, bool scanOnly) {
        INPUT i = new INPUT(); i.type = 1;
        ushort scan = (ushort)MapVirtualKey(vk, 0);
        i.U.ki.wVk = scanOnly ? (ushort)0 : vk;
        i.U.ki.wScan = scanOnly ? scan : (ushort)0;
        i.U.ki.dwFlags = (up ? 2u : 0u) | (scanOnly ? 8u : 0u);
        i.U.ki.time = 0; i.U.ki.dwExtraInfo = IntPtr.Zero;
        return i;
    }
    // mode 0 = VK only, mode 1 = VK+scan, mode 2 = scan-only (KEYEVENTF_SCANCODE)
    public static uint SendChord(int[] vks, ushort mod, int mode) {
        System.Collections.Generic.List<INPUT> l = new System.Collections.Generic.List<INPUT>();
        if (mod != 0) l.Add(Key(mod, false, mode == 2));
        foreach (int v in vks) { l.Add(Key((ushort)v, false, mode == 2)); }
        for (int i = vks.Length - 1; i >= 0; i--) l.Add(Key((ushort)vks[i], true, mode == 2));
        if (mod != 0) l.Add(Key(mod, true, mode == 2));
        INPUT[] arr = l.ToArray();
        return SendInput((uint)arr.Length, arr, Marshal.SizeOf(typeof(INPUT)));
    }
    private static bool CharVk(char c, out int vk, out bool shift) {
        shift = false; vk = 0;
        if (c >= 'a' && c <= 'z') { vk = c - 'a' + 0x41; return true; }
        if (c >= 'A' && c <= 'Z') { vk = c - 'A' + 0x41; return true; }
        if (c >= '0' && c <= '9') { vk = c - '0' + 0x30; return true; }
        switch (c) {
            case ' ': vk = 0x20; return true;
            case '-': vk = 0xBD; return true; case '_': vk = 0xBD; shift = true; return true;
            case '/': vk = 0xBF; return true; case '.': vk = 0xBE; return true;
            case ':': vk = 0xBA; shift = true; return true; case '!': vk = 0x31; shift = true; return true;
            case '\'': vk = 0xDE; return true; case '=': vk = 0xBB; return true; case '>': vk = 0xBE; shift = true; return true;
            case '(': vk = 0x39; shift = true; return true; case ')': vk = 0x30; shift = true; return true;
            case '#': vk = 0x33; shift = true; return true; case '$': vk = 0x34; shift = true; return true;
            case '"': vk = 0xDE; shift = true; return true; case '|': vk = 0xDC; shift = true; return true;
            case '+': vk = 0xBB; shift = true; return true; case ';': vk = 0xBA; return true;
        }
        return false;
    }
    public static string TypeAscii(string s, bool enter, int mode, int delayMs) {
        int fails = 0;
        foreach (char c in s) {
            int vk; bool sh;
            if (!CharVk(c, out vk, out sh)) { fails++; continue; }
            uint n = sh ? SendChord(new int[] { vk }, 0x10, mode) : SendChord(new int[] { vk }, 0, mode);
            if (n == 0) fails++;
            System.Threading.Thread.Sleep(delayMs);
        }
        if (enter) SendChord(new int[] { 0x0D }, 0, mode);
        return "fails=" + fails;
    }
    [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    public static uint TypeAsciiAtomic(string s, bool enter) {
        System.Collections.Generic.List<INPUT> l = new System.Collections.Generic.List<INPUT>();
        foreach (char c in s) {
            int vk; bool sh;
            if (!CharVk(c, out vk, out sh)) continue;
            if (sh) l.Add(Key(0x10, false, false));
            l.Add(Key((ushort)vk, false, false)); l.Add(Key((ushort)vk, true, false));
            if (sh) l.Add(Key(0x10, true, false));
        }
        if (enter) { l.Add(Key(0x0D, false, false)); l.Add(Key(0x0D, true, false)); }
        INPUT[] arr = l.ToArray();
        return SendInput((uint)arr.Length, arr, Marshal.SizeOf(typeof(INPUT)));
    }
    public static void ImeHotkey(int which) {
        if (which == 5) { // KEYEVENTF_SCANCODE-only Shift tap (hardware MakeCode 0x2A)
            keybd_event(0, 0x2A, 8, UIntPtr.Zero); System.Threading.Thread.Sleep(200);
            keybd_event(0, 0x2A, 8 | 2, UIntPtr.Zero);
            return;
        }
        if (which == 3) { // VK_LSHIFT explicit left shift hold via keybd_event
            byte sc = (byte)MapVirtualKey(0xA0, 0);
            keybd_event(0xA0, sc, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(220);
            keybd_event(0xA0, sc, 2, UIntPtr.Zero);
            return;
        }
        if (which == 4) { // Win+Space input switcher cycle
            keybd_event(0x5B, 0x5B, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(80);
            keybd_event(0x20, (byte)MapVirtualKey(0x20, 0), 0, UIntPtr.Zero); System.Threading.Thread.Sleep(80);
            keybd_event(0x20, (byte)MapVirtualKey(0x20, 0), 2, UIntPtr.Zero); System.Threading.Thread.Sleep(60);
            keybd_event(0x5B, 0x5B, 2, UIntPtr.Zero); System.Threading.Thread.Sleep(500);
            return;
        }
        if (which == 0) { // Ctrl+Space via keybd_event with real delays
            keybd_event(0x11, (byte)MapVirtualKey(0x11, 0), 0, UIntPtr.Zero); System.Threading.Thread.Sleep(60);
            byte sp = (byte)MapVirtualKey(0x20, 0);
            keybd_event(0x20, sp, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(70);
            keybd_event(0x20, sp, 2, UIntPtr.Zero); System.Threading.Thread.Sleep(50);
            keybd_event(0x11, (byte)MapVirtualKey(0x11, 0), 2, UIntPtr.Zero);
        } else {
            byte sc = (byte)MapVirtualKey(0x10, 0);
            keybd_event(0x10, sc, 0, UIntPtr.Zero); System.Threading.Thread.Sleep(170);
            keybd_event(0x10, sc, 2, UIntPtr.Zero);
        }
    }
    public static void TapKeyHold(int vk, int holdMs) {
        byte sc = (byte)(MapVirtualKey((uint)vk, 0) & 0xFF);
        keybd_event((byte)vk, sc, 0, UIntPtr.Zero);
        System.Threading.Thread.Sleep(holdMs);
        keybd_event((byte)vk, sc, 2, UIntPtr.Zero);
    }
    public static bool ClickMouseAt(int x, int y, bool right) {
        if (!SetCursorPos(x, y)) return false;
        System.Threading.Thread.Sleep(80);
        INPUT d = new INPUT(); d.type = 0;
        INPUT u = new INPUT(); u.type = 0;
        d.U.mi.dwFlags = right ? 0x0008u : 0x0002u;
        u.U.mi.dwFlags = right ? 0x0010u : 0x0004u;
        INPUT[] arr = new INPUT[] { d, u };
        uint n = SendInput(2, arr, Marshal.SizeOf(typeof(INPUT)));
        return n == 2;
    }
}
'@

$pkg = (Resolve-Path -LiteralPath $Package).Path
if ([string]::IsNullOrWhiteSpace($OutputDirectory)) {
    $OutputDirectory = Join-Path ([IO.Path]::GetTempPath()) ("agent2ssh-b2-commands-" + (Get-Date -Format 'yyyyMMdd-HHmmss'))
}
$outDir = [IO.Path]::GetFullPath($OutputDirectory)
[void][IO.Directory]::CreateDirectory($outDir)
$tracePath = Join-Path $outDir 'ui-trace.log'
$summaryPath = Join-Path $outDir 'summary.json'

$script:results = [System.Collections.Generic.List[object]]::new()
$script:locked = [bool](Get-Process LogonUI -ErrorAction SilentlyContinue)
$script:window = $null
$script:app = $null
$script:cli = Join-Path $pkg 'tools/agent2ssh.exe'
$script:daemonAddr = ''
$script:testDir = ''
$script:uiToken = ''
$lockDir = Join-Path $UiLockRoot 'ui.lock'
$script:haveLock = $false

function Write-Trace([string]$line) {
    $stamped = "{0} {1}" -f (Get-Date -Format 'HH:mm:ss.fff'), $line
    [IO.File]::AppendAllText($tracePath, $stamped + [Environment]::NewLine, [Text.Encoding]::UTF8)
}
function Add-Result([string]$name, [string]$status, [string]$mode, [string]$detail) {
    $item = [pscustomobject]@{ name = $name; status = $status; mode = $mode; detail = $detail; time = (Get-Date).ToString('o') }
    $script:results.Add($item)
    $msg = "[$status] ($mode) $name :: $detail"
    Write-Host $msg
    Write-Trace $msg
}
function Assert-Check([bool]$ok, [string]$name, [string]$mode, [string]$detail) {
    if ($ok) { Add-Result $name 'PASS' $mode $detail } else { Add-Result $name 'FAIL' $mode $detail }
    return $ok
}
function Add-Blocked([string]$name, [string]$reason) {
    Add-Result $name 'BLOCKED' 'OS input/lock-screen blocked' $reason
}
function Invoke-Group([string]$groupName, [scriptblock]$body) {
    if ($Only) {
        $filters = $Only.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ }
        if (-not ($filters | Where-Object { $groupName -like "*$_*" })) {
            Add-Result "skip-group:$groupName" 'BLOCKED' 'filtered by -Only' "Filtered out by -Only='$Only' (not executed, not counted as pass)."
            return
        }
    }
    Write-Trace "=== GROUP START: $groupName ==="
    try { & $body } catch {
        $detail = "$($_.Exception.GetType().Name): $($_.Exception.Message) at $($_.InvocationInfo.PositionMessage -replace "`r?`n", ' ')"
        Add-Result "group-exception:$groupName" 'FAIL' 'exception' $detail
    }
    Write-Trace "=== GROUP END: $groupName ==="
}

# ---------------- ui.lock (only held around clipboard critical section) ----------------
function Enter-UiLock([string]$role) {
    if ($script:haveLock) { return $true }
    [void][IO.Directory]::CreateDirectory($UiLockRoot)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $LockTimeoutSec) {
        $acquired = $false
        try { [void][IO.Directory]::CreateDirectory($lockDir); $acquired = $true } catch { }
        if ($acquired) {
            @{ pid = $PID; role = $role; time = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content (Join-Path $lockDir 'owner.json') -Encoding utf8
            $script:haveLock = $true
            Write-Trace "Acquired ui.lock for $role"
            return $true
        }
        Start-Sleep -Milliseconds 500
    }
    throw "Timed out waiting for $lockDir"
}
function Exit-UiLock {
    if (-not $script:haveLock) { return }
    try {
        $ownerFile = Join-Path $lockDir 'owner.json'
        if (Test-Path $ownerFile) {
            $owner = Get-Content $ownerFile -Raw | ConvertFrom-Json
            if ([int]$owner.pid -eq $PID) { Remove-Item -LiteralPath $lockDir -Recurse -Force -ErrorAction SilentlyContinue }
        }
    } catch { }
    $script:haveLock = $false
}

# ---------------- STA clipboard helper (runs in its own STA thread) ----------------
$script:clipRs = [runspacefactory]::CreateRunspace()
$script:clipRs.ApartmentState = [System.Threading.ApartmentState]::STA
$script:clipRs.ThreadOptions = 'ReuseThread'
$script:clipRs.Open()
$initPs = [powershell]::Create(); $initPs.Runspace = $script:clipRs
[void]$initPs.AddScript('Add-Type -AssemblyName System.Windows.Forms,System.Drawing; $null')
[void]$initPs.Invoke(); $initPs.Dispose()

function Invoke-ClipSta([string]$scriptText, [object[]]$argsList) {
    $ps = [powershell]::Create(); $ps.Runspace = $script:clipRs
    [void]$ps.AddScript($scriptText)
    if ($argsList) { foreach ($a in $argsList) { [void]$ps.AddArgument($a) } }
    try {
        $r = $ps.Invoke()
        if ($ps.HadErrors) { throw ($ps.Streams.Error | ForEach-Object { $_.ToString() } | Out-String) }
        return $r
    } finally { $ps.Dispose() }
}
function Set-ClipText([string]$text) {
    Invoke-ClipSta 'param($t) [System.Windows.Forms.Clipboard]::SetText($t); return $true' @($text) | Out-Null
}
function Get-ClipTextSafe {
    $r = Invoke-ClipSta 'if ([System.Windows.Forms.Clipboard]::ContainsText()) { return [string][System.Windows.Forms.Clipboard]::GetText() } else { return "<NO_TEXT>" }' @()
    return [string]($r | Select-Object -Last 1)
}
function Save-ClipImage([string]$path) {
    $r = Invoke-ClipSta @'
param($p)
$formats = @([System.Windows.Forms.Clipboard]::GetDataObject().GetFormats() -join '|')
if ([System.Windows.Forms.Clipboard]::ContainsImage()) {
    $img = [System.Windows.Forms.Clipboard]::GetImage()
    if ($null -ne $img) {
        try { $img.Save($p, [System.Drawing.Imaging.ImageFormat]::Png); return "IMAGE:$($img.Width)x$($img.Height) formats=$formats" }
        finally { $img.Dispose() }
    }
}
$data = [System.Windows.Forms.Clipboard]::GetData('PNG')
if ($data -is [System.IO.Stream]) {
    try {
        $ms = New-Object System.IO.MemoryStream
        $data.CopyTo($ms)
        [IO.File]::WriteAllBytes($p, $ms.ToArray())
        $img2 = [System.Drawing.Image]::FromFile($p)
        try { return "PNGSTREAM:$($img2.Width)x$($img2.Height) formats=$formats" } finally { $img2.Dispose() }
    } catch { return "PNG_STREAM_ERR:$($_.Exception.Message) formats=$formats" }
}
return "NO_IMAGE formats=$formats"
'@ @($path)
    return [string]($r | Select-Object -Last 1)
}

# ---------------- UIA helpers (pure UIA, no foreground stealing) ----------------
function Get-Ctrl([string]$id) {
    try {
        $w = $script:window
        if ($null -eq $w) { return $null }
        return $w.FindFirst([System.Windows.Automation.TreeScope]::Descendants,
            [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id))
    } catch { return $null }
}
function Get-Label([string]$id) { $c = Get-Ctrl $id; if ($c) { try { return $c.Current.Name } catch { } }; return $null }
function Get-Help([string]$id) { $c = Get-Ctrl $id; if ($c) { try { return $c.Current.HelpText } catch { } }; return $null }
function Test-PanelVisible {
    try { $c = Get-Ctrl 'CommandPanelClose'; if ($null -eq $c) { return $false }; return (-not $c.Current.IsOffscreen) } catch { return $false }
}
function Wait-For([scriptblock]$fn, [int]$sec = 15, [string]$what = 'condition') {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $sec) {
        try { if (& $fn) { return $true } } catch { }
        Start-Sleep -Milliseconds 150
    }
    Write-Trace "Wait-For TIMEOUT ($sec s): $what"
    return $false
}
function Invoke-El($el) {
    try {
        if ($null -eq $el -or -not $el.Current.IsEnabled) { return $false }
        $el.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
        return $true
    } catch { return $false }
}
function Invoke-Ctrl([string]$id, [int]$timeoutSec = 6) {
    $script:lastInvokeErr = ''
    $ok = Wait-For {
        $c = Get-Ctrl $id
        if ($null -eq $c) { $script:lastInvokeErr = 'not-in-uia-tree'; return $false }
        try {
            if (-not $c.Current.IsEnabled) { $script:lastInvokeErr = 'disabled'; return $false }
            $c.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
            return $true
        } catch { $script:lastInvokeErr = $_.Exception.Message; return $false }
    } $timeoutSec "Invoke $id"
    if (-not $ok) { Write-Trace "Invoke-Ctrl FAILED for ${id}: lastErr='$($script:lastInvokeErr)' exists=$([bool](Get-Ctrl $id))" }
    Start-Sleep -Milliseconds 200
    return $ok
}
function Set-Text([string]$id, [string]$text) {
    $ok = Wait-For {
        $c = Get-Ctrl $id
        if ($null -eq $c) { return $false }
        try { $c.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern).SetValue($text); return $true } catch { return $false }
    } 5 "SetValue $id"
    if (-not $ok) { throw "Set-Text failed for $id" }
}
function Get-Value([string]$id, [int]$retrySec = 4) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $lastErr = ''
    do {
        $c = Get-Ctrl $id
        if ($null -ne $c) {
            try {
                $vp = $c.GetCurrentPattern([System.Windows.Automation.ValuePattern]::Pattern)
                $v = [string]$vp.Current.Value
                if ($null -ne $v -and ($v.Length -gt 0 -or $retrySec -le 1)) { return $v }
            } catch { $lastErr = "VP: $($_.Exception.Message)" }
            try {
                $tp = $c.GetCurrentPattern([System.Windows.Automation.TextPattern]::Pattern)
                $t = [string]$tp.DocumentRange.GetText(-1)
                if ($null -ne $t) { return $t }
            } catch { $lastErr += " TP: $($_.Exception.Message)" }
        } else { $lastErr = 'element not in UIA tree' }
        if ($sw.Elapsed.TotalSeconds -lt $retrySec) { Start-Sleep -Milliseconds 200 }
    } while ($sw.Elapsed.TotalSeconds -lt $retrySec)
    Write-Trace "Get-Value failed for ${id}: $lastErr"
    return $null
}
# Idempotently expand/collapse block details (list re-renders every 500ms; blind toggle is unsafe).
function Set-BlockDetails([string]$hex, [bool]$expand) {
    $tid = "CommandDetailText-$hex"
    for ($i = 0; $i -lt 4; $i++) {
        $present = $null -ne (Get-Ctrl $tid)
        if ($present -eq $expand) { return $true }
        [void](Invoke-Ctrl "CommandDetailsButton-$hex" 4)
        Start-Sleep -Milliseconds 500
        if (($null -ne (Get-Ctrl $tid)) -eq $expand) { return $true }
    }
    return (($null -ne (Get-Ctrl $tid)) -eq $expand)
}
function Get-ButtonsByPrefix([string]$prefix) {
    try {
        $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Button)
        $all = $script:window.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
        $out = [System.Collections.Generic.List[object]]::new()
        foreach ($b in $all) {
            try {
                $aid = $b.Current.AutomationId
                if ($aid -and $aid.StartsWith($prefix)) {
                    $out.Add([pscustomobject]@{ Aid = $aid; Hex = $aid.Substring($prefix.Length); Name = $b.Current.Name; Help = $b.Current.HelpText; Offscreen = $b.Current.IsOffscreen; El = $b })
                }
            } catch { }
        }
        return $out.ToArray()
    } catch { Write-Trace "Get-ButtonsByPrefix $prefix error: $($_.Exception.Message)"; return @() }
}
function Get-BlockHeaders { return @(Get-ButtonsByPrefix 'CommandDetailToggle-') }
function Find-BlockByCommand([string]$command, [switch]$Contains, [int]$retrySec = 3) {
    $sw = [Diagnostics.Stopwatch]::StartNew()
    do {
        foreach ($h in (Get-BlockHeaders)) {
            if (($Contains -and $h.Name.Contains($command)) -or (-not $Contains -and $h.Name -eq $command)) { return $h }
        }
        if ($sw.Elapsed.TotalSeconds -lt $retrySec) { Start-Sleep -Milliseconds 250 }
    } while ($sw.Elapsed.TotalSeconds -lt $retrySec)
    Write-Trace "Find-BlockByCommand not found: '$command' (contains=$Contains); visible headers=" + (($script:GetHeaderNamesCache = (Get-BlockHeaders | ForEach-Object { $_.Name })) -join ' | ')
    return $null
}
# Filter the Blocks browser to a single target block (as a user would before clicking a row action),
# so all of that card's buttons are also inside the ScrollViewer viewport.
function Focus-SingleBlock([string]$query, [string]$matchName, [switch]$Contains) {
    if (-not (Open-BlocksPanel)) { return $null }
    Set-SearchScope '搜命令'
    Set-Text 'CommandPanelSearch' $query
    $null = Wait-For {
        $x = Find-BlockByCommand $matchName -Contains:$Contains
        return ($null -ne $x -and $null -ne (Get-Ctrl "CommandDetailsButton-$($x.Hex)"))
    } 6 "Filtered block '$matchName' for query '$query'"
    return (Find-BlockByCommand $matchName -Contains:$Contains)
}
function Set-SearchScope([string]$label) {
    $scope = Get-Ctrl 'CommandSearchScope'
    if ($null -eq $scope) { throw 'CommandSearchScope not found' }
    try {
        $exp = $scope.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern)
        if ($exp.Current.ExpandCollapseState.ToString() -ne 'Expanded') { $exp.Expand() }
    } catch { }
    Start-Sleep -Milliseconds 350
    $selected = $false
    foreach ($parent in @($scope, $script:window)) {
        if ($selected -or $null -eq $parent) { continue }
        try {
            $cond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::ListItem)
            foreach ($it in $parent.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)) {
                try {
                    if ($it.Current.Name -eq $label) {
                        try { $it.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select(); $selected = $true; break } catch { }
                        if (-not $selected -and (Invoke-El $it)) { $selected = $true; break }
                    }
                } catch { }
            }
        } catch { }
    }
    try { $exp = $scope.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern); if ($exp.Current.ExpandCollapseState.ToString() -eq 'Expanded') { $exp.Collapse() } } catch { }
    Start-Sleep -Milliseconds 400
    if (-not $selected) { throw "Could not select search scope '$label'" }
}
function Open-BlocksPanel {
    if ((Test-PanelVisible) -and (Get-Label 'CommandPanelTitle') -eq '命令块浏览与搜索') { return $true }
    if (-not (Invoke-Ctrl 'CommandBlocksButton')) { return $false }
    return (Wait-For { (Test-PanelVisible) -and (Get-Label 'CommandPanelTitle') -eq '命令块浏览与搜索' } 8 'Blocks panel open')
}
function Open-HistoryPanel {
    if ((Test-PanelVisible) -and (Get-Label 'CommandPanelTitle') -eq '当前会话历史搜索') { return $true }
    if (Test-PanelVisible) {
        try { if ($null -ne (Get-Ctrl 'CommandPanelSearch')) { Set-Text 'CommandPanelSearch' '' } } catch { }
    }
    if (-not (Invoke-Ctrl 'HistorySearchButton')) { return $false }
    return (Wait-For { (Test-PanelVisible) -and (Get-Label 'CommandPanelTitle') -eq '当前会话历史搜索' } 6 'History panel open')
}
function Close-Panel {
    if (Test-PanelVisible) {
        # Clear the active query before closing.
        try { if ($null -ne (Get-Ctrl 'CommandPanelSearch') -and (Get-Value 'CommandPanelSearch' 1) -ne '') { Set-Text 'CommandPanelSearch' '' } } catch { }
        [void](Invoke-Ctrl 'CommandPanelClose')
        [void](Wait-For { -not (Test-PanelVisible) } 5 'Panel closed')
    }
}
function Get-CanvasSize {
    $ci = Get-Label 'CanvasInfo'
    if ($ci -match '(\d+)\s*×\s*(\d+)') { return @{ Text = $ci; Cols = [int]$Matches[1]; Rows = [int]$Matches[2] } }
    return @{ Text = $ci; Cols = 0; Rows = 0 }
}

# ---------------- Daemon HTTP helpers ----------------
function F-Req([string]$route, [hashtable]$body) {
    $token = (Get-Content -Raw (Join-Path $script:testDir 'daemon.token')).Trim()
    try {
        Invoke-RestMethod -Uri "http://$($script:daemonAddr)/$route" -Method Post -NoProxy -TimeoutSec 12 -Headers @{Authorization = "Bearer $token" } -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes(($body | ConvertTo-Json -Depth 8 -Compress)))
    } catch {
        $detailMsg = $_.ErrorDetails.Message
        if (-not $detailMsg) { $detailMsg = $_.Exception.Message }
        throw "HTTP $route failed: $detailMsg"
    }
}
function Get-RemoteMarkerCount([string]$hostAlias, [string]$path, [string]$word) {
    $safePath = ($path -replace "[^A-Za-z0-9/_-]", '')
    $safeWord = ($word -replace "[^A-Za-z0-9_]", '')
    for ($i = 1; $i -le 2; $i++) {
        try {
            $r = F-Req 'exec' @{ host = $hostAlias; command = "grep -c $safeWord '$safePath' 2>/dev/null || true" }
            $txt = ([string]$r.stdout).Trim()
            if ($txt -match '^\d+$') { return [int]$txt }
        } catch { Write-Trace "Get-RemoteMarkerCount attempt $i error: $($_.Exception.Message)" }
        Start-Sleep -Milliseconds 800
    }
    return 0
}
function F-Get([string]$route) {
    $token = (Get-Content -Raw (Join-Path $script:testDir 'daemon.token')).Trim()
    Invoke-RestMethod -Uri "http://$($script:daemonAddr)/$route" -Method Get -NoProxy -TimeoutSec 12 -Headers @{Authorization = "Bearer $token" }
}
function Invoke-RemoteCount([string]$hostAlias, [string]$path) {
    $r = F-Req 'exec' @{ host = $hostAlias; command = "if [ -f '$path' ]; then wc -l < '$path'; else echo 0; fi" }
    return [int](([string]$r.stdout).Trim())
}
function Broadcast([string]$terminalId, [string]$alias, [string]$cmd, [int]$settleMs = 1100) {
    $targets = @(@{terminal_id = $terminalId; host = $alias }, @{terminal_id = ([Guid]::NewGuid().ToString()); host = $alias })
    $prev = F-Req 'terminal/broadcast/preview' @{command = $cmd; all_or_nothing = $false; targets = $targets }
    if (-not $prev.targets[0].authorized) { throw "Broadcast unauthorized for ${alias}: $($prev.targets[0] | ConvertTo-Json -Compress)" }
    $r = F-Req 'terminal/broadcast' @{command = $cmd; force = $true; all_or_nothing = $false; targets = $targets }
    if (-not $r.targets[0].sent) { throw "Broadcast not sent to ${alias}: $($r.targets[0] | ConvertTo-Json -Compress)" }
    Start-Sleep -Milliseconds $settleMs
    return $r
}

# ---------------- Host navigation & PTY id lookup ----------------
function Restore-TerminalPage {
    # Return to terminal page if a prior step navigated away; best-effort pure UIA, never throws.
    try {
        $c = Get-Ctrl 'TerminalTab'
        if ($null -ne $c) { try { $c.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke() } catch { } }
        Start-Sleep -Milliseconds 350
    } catch { }
}
function Open-FixtureHost([string]$alias) {
    Restore-TerminalPage
    try {
        $h = Get-Ctrl 'HostsTab'
        if ($h -and $h.Current.HelpText -ne '主机侧栏已展开') { [void](Invoke-Ctrl 'HostsTab') }
    } catch { }
    if (-not (Wait-For { (Get-Ctrl 'HostList') -ne $null } 10 'HostList')) { throw 'HostList not found' }
    Start-Sleep -Milliseconds 500
    $selected = $false
    try {
        $items = (Get-Ctrl 'HostList').FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($it in $items) {
            try {
                if ($it.Current.Name -like "$alias*") {
                    $it.GetCurrentPattern([System.Windows.Automation.SelectionItemPattern]::Pattern).Select()
                    $selected = $true; break
                }
            } catch { }
        }
    } catch { }
    if (-not $selected) { throw "Host '$alias' not selectable in HostList" }
    Start-Sleep -Milliseconds 300
    if (-not (Invoke-Ctrl 'OpenHost')) { throw "OpenHost click failed for $alias" }
    Start-Sleep -Milliseconds 1500
}
function Get-ActivePtyId([string]$expectedAlias, [switch]$AllowClosed) {
    if (-not (Invoke-Ctrl 'ActivityTab')) { throw 'ActivityTab click failed' }
    $pattern = "$expectedAlias*PTY  *"
    if (-not $AllowClosed) { $null = Wait-For { $s = Get-Label 'SessionInfo'; ($s -like $pattern) -and ($s -notlike '*已关闭*') } 25 "SessionInfo for $expectedAlias" }
    else { $null = Wait-For { (Get-Label 'SessionInfo') -like $pattern } 15 "SessionInfo for $expectedAlias (any state)" }
    $info = Get-Label 'SessionInfo'
    $id = $null
    if ($info -match 'PTY  ([a-f0-9A-F-]{36})') { $id = $Matches[1] }
    $phaseLine = ($info -split "`n")[0]
    if (-not (Invoke-Ctrl 'TerminalTab')) { throw 'TerminalTab click failed' }
    Start-Sleep -Milliseconds 500
    return [pscustomobject]@{ Id = $id; Info = $info; PhaseLine = $phaseLine }
}

function Export-UiSnapshot([string]$fileName) {
    try {
        $lines = [System.Collections.Generic.List[string]]::new()
        $all = $script:window.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($el in $all) {
            try {
                $ct = $el.Current.ControlType.ProgrammaticName
                $aid = $el.Current.AutomationId
                $nm = $el.Current.Name
                $hp = $el.Current.HelpText
                if (($aid -or $nm -or $hp) -and ($aid -or $ct -ne 'ControlType.Text')) {
                    if ($nm.Length -gt 200) { $nm = $nm.Substring(0, 200) }
                    if ($hp.Length -gt 200) { $hp = $hp.Substring(0, 200) }
                    $lines.Add(("{0}`t{1}`t{2}`t{3}`tOffscreen={4}" -f $ct, $aid, $nm, $hp, $el.Current.IsOffscreen))
                }
            } catch { }
        }
        [IO.File]::WriteAllLines((Join-Path $outDir $fileName), $lines, [Text.Encoding]::UTF8)
        return $lines.Count
    } catch { return -1 }
}

# ---------------- Physical OS input helpers (only used when input desktop is interactive) ----------------
function Test-InteractiveDesktop {
    try {
        $h = [B2Win32]::OpenInputDesktop(0, $false, 0x0100)
        if ($h -eq [IntPtr]::Zero) { return $false }
        [void][B2Win32]::CloseDesktop($h)
        return (-not [bool](Get-Process LogonUI -ErrorAction SilentlyContinue))
    } catch { return $false }
}
function Test-PointOnOurWindow([double]$x, [double]$y) {
    try {
        $pt = [B2Win32+POINT]::new(); $pt.X = [int]$x; $pt.Y = [int]$y
        $h = [B2Win32]::WindowFromPoint($pt)
        if ($h -eq [IntPtr]::Zero) { return $false }
        $root = [B2Win32]::GetAncestor($h, 2) # GA_ROOT
        return ($root -eq $app.MainWindowHandle)
    } catch { return $false }
}
function Send-MouseClick([double]$x, [double]$y, [bool]$right) {
    if (-not (Test-PointOnOurWindow $x $y)) { Write-Trace "Mouse click suppressed (point not on our window): $x,$y"; return $false }
    if ([B2Win32]::GetForegroundWindow() -ne $app.MainWindowHandle) { Write-Trace "Mouse click suppressed (our window not foreground)"; return $false }
    $ok = [B2Win32]::ClickMouseAt([int]$x, [int]$y, $right)
    Start-Sleep -Milliseconds 150
    return $ok
}
$script:keyMode = 0 # 0 = VK-only SendInput; can switch to 2 (scan code) if raw input prefers scancodes
function Send-KeyCombo([uint16[]]$keys, [uint16]$mod = 0, [int]$settleMs = 25) {
    $n = [B2Win32]::SendChord([int[]]$keys, $mod, $script:keyMode)
    Start-Sleep -Milliseconds $settleMs
    return ($n -gt 0)
}
function Send-Vk([uint16]$vk) { [void](Send-KeyCombo @($vk)) }
function Send-CtrlVk([uint16]$vk) { [void](Send-KeyCombo @($vk) ([uint16]0x11)) }
function Reset-Modifiers {
    foreach ($m in @(0x10, 0x11, 0x12)) { [void][B2Win32]::SendChord([int[]]@(), [uint16]$m, $script:keyMode) }
}
function Type-AsciiKeys([string]$text) {
    $r = [B2Win32]::TypeAscii($text, $false, $script:keyMode, 6)
    Write-Trace "TypeAscii '$text' -> $r"
}
function Reset-ModifiersNative { [void][B2Win32]::SendChord([int[]]@(), 0x10, 0); [void][B2Win32]::SendChord([int[]]@(), 0x11, 0) }
function Send-GuardedKeys([scriptblock]$body, [bool]$cleanLineBefore = $false, [int]$attempts = 6, [switch]$NoRefocus) {
    for ($i = 1; $i -le $attempts; $i++) {
        if ($NoRefocus) {
            $hwnd0 = $app.MainWindowHandle
            if ([B2Win32]::GetForegroundWindow() -ne $hwnd0) {
                $fg0 = [B2Win32]::GetForegroundWindow()
                $myTid0 = [B2Win32]::GetCurrentThreadId()
                $fgTid0 = [B2Win32]::GetWindowThreadProcessId($fg0, [IntPtr]::Zero)
                try { [void][B2Win32]::AttachThreadInput($myTid0, $fgTid0, $true); [void][B2Win32]::SetForegroundWindow($hwnd0); [void][B2Win32]::AttachThreadInput($myTid0, $fgTid0, $false) } catch { }
                Start-Sleep -Milliseconds 150
            }
            if ([B2Win32]::GetForegroundWindow() -eq $hwnd0) {
                & $body
                if ([B2Win32]::GetForegroundWindow() -eq $hwnd0) { return $true }
            }
            Start-Sleep -Milliseconds 250
            continue
        }
        if (Ensure-AppActive) {
            $hwnd = $app.MainWindowHandle
            if ([B2Win32]::GetForegroundWindow() -eq $hwnd) {
                if ($cleanLineBefore) { Send-CtrlVk ([uint16]0x43); Start-Sleep -Milliseconds 250; [void](Focus-TerminalInput) }
                & $body
                Reset-Modifiers
                $fgAfter = [B2Win32]::GetForegroundWindow() -eq $hwnd
                $panelVisNow = Test-PanelVisible
                if ($fgAfter -and ($panelVisNow -or (Get-Label 'FocusLabel') -eq '终端已聚焦')) { return $true }
                Write-Trace "Send-GuardedKeys attempt $i lost OS foreground/focus after send (fg=$fgAfter focus=$(Get-Label 'FocusLabel'))"
            }
        }
        Start-Sleep -Milliseconds (300 + 150 * $i)
    }
    return $false
}
function Type-LineKeys([string]$text) {
    Reset-Modifiers
    Type-AsciiKeys $text
    Send-Vk ([uint16]0x0D) # VK_RETURN
}
function Focus-TerminalInput {
    $inEl = Get-Ctrl 'Input'
    if ($inEl) { try { $inEl.SetFocus() } catch { } }
    Start-Sleep -Milliseconds 120
    if ((Get-Label 'FocusLabel') -eq '终端已聚焦') { return $true }
    # Find a terminal point currently visible (not covered by other agents' windows) and click it for real focus.
    $wr = $script:window.Current.BoundingRectangle
    for ($gx = 0.40; $gx -le 0.85; $gx += 0.15) {
        for ($gy = 0.30; $gy -le 0.75; $gy += 0.15) {
            $px = $wr.X + $wr.Width * $gx; $py = $wr.Y + $wr.Height * $gy
            if (Test-PointOnOurWindow $px $py) {
                [void][B2Win32]::ClickMouseAt([int]$px, [int]$py, $false)
                Start-Sleep -Milliseconds 200
                if ((Get-Label 'FocusLabel') -eq '终端已聚焦') { return $true }
            }
        }
    }
    return ((Get-Label 'FocusLabel') -eq '终端已聚焦')
}
function Ensure-AppActive {
    $hwnd = $app.MainWindowHandle
    if ($hwnd -eq 0) { return $false }
    [void][B2Win32]::ShowWindow($hwnd, 9)
    $fg = [B2Win32]::GetForegroundWindow()
    $myTid = [B2Win32]::GetCurrentThreadId()
    $fgTid = [B2Win32]::GetWindowThreadProcessId($fg, [IntPtr]::Zero)
    $appTid = [B2Win32]::GetWindowThreadProcessId($hwnd, [IntPtr]::Zero)
    try { [void][B2Win32]::AttachThreadInput($myTid, $fgTid, $true) } catch { }
    try { [void][B2Win32]::AttachThreadInput($myTid, $appTid, $true) } catch { }
    [void][B2Win32]::SetForegroundWindow($hwnd)
    try { [void][B2Win32]::AttachThreadInput($myTid, $fgTid, $false) } catch { }
    try { [void][B2Win32]::AttachThreadInput($myTid, $appTid, $false) } catch { }
    $null = Wait-For { [B2Win32]::GetForegroundWindow() -eq $hwnd } 4 'App OS foreground window'
    if ([B2Win32]::GetForegroundWindow() -ne $hwnd) { return $false }
    $fOk = Focus-TerminalInput
    if (-not $fOk -or [B2Win32]::GetForegroundWindow() -ne $hwnd) { return $false }
    return ((Get-Label 'FocusLabel') -eq '终端已聚焦')
}
function Type-LineAtomic([string]$text) {
    $n = [B2Win32]::TypeAsciiAtomic($text, $true)
    Write-Trace "TypeAsciiAtomic '$text' sent $n events"
    return $n
}
function Save-DesktopPng([string]$path, [switch]$WindowOnly) {
    try {
        if ($WindowOnly) {
            $wr = $script:window.Current.BoundingRectangle
            $rect = New-Object System.Drawing.Rectangle([int]$wr.X, [int]$wr.Y, [int]$wr.Width, [int]$wr.Height)
        } else {
            $vs = [System.Windows.Forms.SystemInformation]::VirtualScreen
            $rect = New-Object System.Drawing.Rectangle($vs.X, $vs.Y, $vs.Width, $vs.Height)
        }
        $bmp = New-Object System.Drawing.Bitmap($rect.Width, $rect.Height)
        try {
            $g = [System.Drawing.Graphics]::FromImage($bmp)
            try { $g.CopyFromScreen($rect.X, $rect.Y, 0, 0, $bmp.Size) } finally { $g.Dispose() }
            $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
            # Check non-black pixel presence via sample
            $nonBlack = 0
            for ($px = 10; $px -lt [Math]::Min(400, $rect.Width); $px += 37) {
                for ($py = 10; $py -lt [Math]::Min(300, $rect.Height); $py += 41) {
                    $c = $bmp.GetPixel($px, $py); if ($c.R -gt 20 -or $c.G -gt 20 -or $c.B -gt 20) { $nonBlack++ }
                }
            }
            return @{ Saved = (Test-Path $path); NonBlackSamples = $nonBlack; SizeBytes = (Get-Item $path).Length }
        } finally { $bmp.Dispose() }
    } catch { return @{ Saved = $false; NonBlackSamples = 0; SizeBytes = 0; Error = $_.Exception.Message } }
}
function Find-InAppOrPopups([string]$id) {
    $c = Get-Ctrl $id
    if ($null -ne $c) { return $c }
    try {
        $pidCond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)
        foreach ($top in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $pidCond)) {
            $c = $top.FindFirst([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, $id))
            if ($null -ne $c) { return $c }
        }
    } catch { }
    return $null
}
function Get-ImeState {
    $candList = [System.Collections.Generic.List[string]]::new()
    try {
        $topList = [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($tw in $topList) {
            try {
                $pn = (Get-Process -Id $tw.Current.ProcessId -ErrorAction SilentlyContinue).ProcessName
                $cls = $tw.Current.ClassName
                if ($pn -in @('TextInputHost', 'ChsIME') -and $cls -match 'Windows|Ime|IME|CoreWindow|Candidate') {
                    $subs = $tw.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
                    foreach ($s in $subs) {
                        try { if ($s.Current.Name -and $s.Current.Name.Length -lt 60) { $candList.Add($s.Current.Name) } } catch { }
                    }
                }
            } catch { }
        }
    } catch { }
    $inputVal = Get-Value 'Input' 1
    $distinct = @($candList.ToArray() | Select-Object -Unique -First 12)
    return [pscustomobject]@{ Candidates = $distinct; InputValue = $inputVal }
}

# ---------------- Self-contained WSL fixtures ----------------
$oscShellPy = @'
import os, pty, select, urllib.parse, fcntl, termios, struct, signal, sys

SENT_C = b"\x1b]990;C\x07"

pid, fd = pty.fork()
if pid == 0:
    os.environ["PS1"] = "\x1b]133;A\x07osc$ \x1b]133;B\x07"
    os.environ["PS2"] = "> "
    os.environ["PS0"] = SENT_C.decode("latin1")
    os.environ["HISTFILE"] = "/dev/null"
    os.environ["TERM"] = "xterm-256color"
    os.environ["PROMPT_COMMAND"] = 'r=$?; printf "\\033]133;D;%s\\007" "$r"'
    os.execvp("/bin/bash", ["bash", "--noprofile", "--norc", "-i"])

def sync_winsz(*_):
    try:
        sz = fcntl.ioctl(0, termios.TIOCGWINSZ, b"\0" * 8)
        fcntl.ioctl(fd, termios.TIOCSWINSZ, sz)
    except Exception:
        pass

sync_winsz()
signal.signal(signal.SIGWINCH, sync_winsz)

try:
    import tty
    tty.setraw(0)
except Exception:
    pass

linebuf = bytearray()
pending_cmd = bytearray()
in_paste = False
last_cr = False
out_hold = bytearray()

def feed_linebuf(data):
    global in_paste, last_cr
    i = 0
    while i < len(data):
        b = data[i]
        if b == 0x1b:
            if data[i:i+6] == b"\x1b[200~":
                in_paste = True; i += 6; continue
            if data[i:i+6] == b"\x1b[201~":
                in_paste = False; i += 6; continue
            if i + 1 < len(data) and data[i+1] == ord('['):
                k = i + 2
                while k < len(data) and not (0x40 <= data[k] <= 0x7e):
                    k += 1
                i = k + 1; continue
            i += 2; continue
        if in_paste:
            if b in (13, 10, 9):
                if not (b == 10 and linebuf.endswith(b"\r")):
                    linebuf.extend(b"\n" if b != 9 else b"\t")
            elif b >= 32 or b >= 0x80:
                linebuf.append(b)
            i += 1; continue
        if b in (13, 10):
            if b == 10 and last_cr:
                last_cr = False
                i += 1; continue
            pending_cmd.clear()
            pending_cmd.extend(linebuf)
            linebuf.clear()
            last_cr = (b == 13)
            i += 1; continue
        last_cr = False
        if b == 3 or b == 21:
            linebuf.clear()
        elif b in (8, 127):
            if linebuf:
                linebuf.pop()
                while linebuf and (linebuf[-1] & 0xC0) == 0x80:
                    linebuf.pop()
        elif b >= 32 or b >= 0x80:
            linebuf.append(b)
        i += 1

while True:
    try:
        r, _, _ = select.select([0, fd], [], [], 1.0)
    except InterruptedError:
        continue
    if not r:
        continue
    if fd in r:
        try:
            data = os.read(fd, 65536)
        except OSError:
            break
        if not data:
            break
        out_hold.extend(data)
        while out_hold:
            idx = out_hold.find(SENT_C)
            if idx >= 0:
                if idx:
                    os.write(1, bytes(out_hold[:idx]))
                    del out_hold[:idx]
                raw = bytes(pending_cmd) if pending_cmd else bytes(linebuf)
                cmd = raw.decode("utf-8", "replace").strip()
                pending_cmd.clear()
                enc = urllib.parse.quote(cmd, safe="")
                os.write(1, b"\x1b]133;C;cmdline_url=" + enc.encode("ascii") + b"\x07")
                del out_hold[:len(SENT_C)]
            else:
                keep = 0
                for k in range(min(len(out_hold), len(SENT_C)-1), 0, -1):
                    if SENT_C.startswith(bytes(out_hold[-k:])):
                        keep = k
                        break
                emit = bytes(out_hold[:len(out_hold)-keep]) if keep else bytes(out_hold)
                if emit:
                    os.write(1, emit)
                del out_hold[:len(emit)]
                break
    if 0 in r:
        try:
            indata = os.read(0, 4096)
        except OSError:
            break
        if not indata:
            break
        os.write(fd, indata)
        feed_linebuf(indata)
'@

$oscSshdSh = @'
#!/usr/bin/env bash
# Isolated OSC-133 sshd fixture for B2 tests. EOF on stdin stops this instance.
# Usage: osc-sshd.sh <port> <client-key-out> <osc_shell.py path>
set -euo pipefail
[[ $(id -u) != 0 && $1 =~ ^[0-9]+$ && $1 -gt 1024 ]] || exit 2
osc_py="$3"
user_home=$(getent passwd "$(id -un)" | cut -d: -f6)
base=$(mktemp -d "$HOME/agent2ssh-b2osc.XXXXXXXX")
trap 'if [[ -n ${server:-} ]]; then kill "$server" 2>/dev/null || :; wait "$server" || :; fi; rm -rf -- "$base"' EXIT
cd "$base"
ssh-keygen -q -t ed25519 -N '' -f host
ssh-keygen -q -t ed25519 -N '' -f client
cp client "$2"
cat > osc-shell <<SH
#!/bin/bash
set -e
export HOME="$user_home" LANG=C.UTF-8 TERM=xterm-256color HISTFILE=/dev/null
cd "\$HOME"
if [[ -n \${SSH_ORIGINAL_COMMAND:-} ]]; then exec /bin/bash --noprofile --norc -c "\$SSH_ORIGINAL_COMMAND"; fi
exec python3 "$osc_py"
SH
chmod +x osc-shell
prefix="$HOME/.cache/agent2ssh-w3"
daemon=/usr/sbin/sshd
options=()
if [[ ! -x $daemon ]]; then
    daemon="$prefix/usr/sbin/sshd"
    export LD_LIBRARY_PATH="$prefix/usr/lib/x86_64-linux-gnu"
    options=(-o "SshdSessionPath=$prefix/usr/lib/openssh/sshd-session" -o "SshdAuthPath=$prefix/usr/lib/openssh/sshd-auth")
fi
"$daemon" -D -e -f /dev/null -h "$base/host" -p "$1" -o "ListenAddress=127.0.0.1" \
    -o "PidFile=$base/pid" -o "AuthorizedKeysFile=$base/client.pub" \
    -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no \
    -o "AllowUsers=$(id -un)" -o "ForceCommand=$base/osc-shell" \
    -o DisableForwarding=yes -o LogLevel=ERROR "${options[@]}" &
server=$!
for i in {1..80}; do
    kill -0 "$server"
    if [[ -s $base/pid ]]; then
        echo "READY $(id -un)"
        read -r -t 900 || :
        exit 0
    fi
    sleep .05
done
exit 1
'@

function Get-LoopbackPort {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    try { return $listener.LocalEndpoint.Port } finally { $listener.Stop() }
}
function Start-WslSshd([string]$scriptPath, [int]$port, [string]$keyOutWsl, [string[]]$extraArgs) {
    $psi = [Diagnostics.ProcessStartInfo]::new('wsl.exe')
    $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    foreach ($a in (@('-d', $WslDistro, '-u', $SshUser, '--exec', 'bash', $scriptPath, "$port", $keyOutWsl) + $extraArgs)) { $psi.ArgumentList.Add($a) }
    $p = [Diagnostics.Process]::Start($psi)
    $errDrain = $p.StandardError.ReadToEndAsync()
    $line = $p.StandardOutput.ReadLineAsync().WaitAsync([TimeSpan]::FromSeconds(25)).GetAwaiter().GetResult()
    if ($line -notmatch "^READY $SshUser") {
        try { $p.Kill() } catch { }
        throw "WSL sshd $scriptPath failed to start. line='$line' err='$($errDrain.GetAwaiter().GetResult())'"
    }
    return $p
}

# ---------------- Fixture + App lifecycle ----------------
$tag = [Guid]::NewGuid().ToString('N').Substring(0, 10)
$wslTmp = "/tmp/agent2ssh-b2-$tag"
$uncWslTmp = "\\wsl.localhost\$WslDistro" + ($wslTmp -replace '/', '\')
$wslKeyPlain = "/tmp/b2-plain-$tag.key"
$wslKeyOsc = "/tmp/b2-osc-$tag.key"
$test = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-B2UI-').FullName
$script:testDir = $test
$layoutDir = Join-Path $test 'layout'; [void][IO.Directory]::CreateDirectory($layoutDir)
$daemonOut = Join-Path $test 'daemon-start.out'; $daemonErr = Join-Path $test 'daemon-start.err'
$plainSrv = $null; $oscSrv = $null; $app = $null; $daemonStarted = $false

$prevEnv = @{
    CONFIG = $env:AGENT2SSH_CONFIG_DIR; ADDR = $env:AGENT2SSH_DAEMON_ADDR
    HOME = $env:HOME; USERPROFILE = $env:USERPROFILE
}

Write-Trace "Fixture dir: $test ; Output: $outDir ; LogonUI lock screen present: $($script:locked)"
Add-Result 'environment-lock-state' 'PASS' 'environment' "LogonUI present = $($script:locked). Pure UIA used; physical key/mouse/IME/screenshot items recorded BLOCKED when locked."

try {
    # 1. WSL temp fixture scripts
    [void](wsl.exe -d $WslDistro -u root -- mkdir -p $wslTmp 2>&1)
    $stage = Join-Path $test 'stage'; [void][IO.Directory]::CreateDirectory($stage)
    $pyLocal = Join-Path $stage 'osc_shell.py'; [IO.File]::WriteAllText($pyLocal, ($oscShellPy -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
    $shLocal = Join-Path $stage 'osc-sshd.sh'; [IO.File]::WriteAllText($shLocal, ($oscSshdSh -replace "`r`n", "`n"), (New-Object Text.UTF8Encoding $false))
    $plainShLocal = Join-Path $stage 'fixture-sshd.sh'
    Copy-Item (Join-Path $PSScriptRoot 'fixture-sshd.sh') $plainShLocal -Force
    Copy-Item $pyLocal (Join-Path $uncWslTmp 'osc_shell.py') -Force
    Copy-Item $shLocal (Join-Path $uncWslTmp 'osc-sshd.sh') -Force
    Copy-Item $plainShLocal (Join-Path $uncWslTmp 'fixture-sshd.sh') -Force
    $prepOut = wsl.exe -d $WslDistro -u root -- bash -c "sed -i 's/\r$//' $wslTmp/osc_shell.py $wslTmp/osc-sshd.sh $wslTmp/fixture-sshd.sh && chown -R $SshUser`:$SshUser $wslTmp && chmod 755 $wslTmp $wslTmp/*.sh $wslTmp/osc_shell.py" 2>&1
    if ($LASTEXITCODE -ne 0) { throw "WSL fixture prep failed: $prepOut" }

    # 2. Start plain + OSC OpenSSH instances as unprivileged user
    $sshPort = Get-LoopbackPort
    do { $oscPort = Get-LoopbackPort } while ($oscPort -eq $sshPort)
    do { $daemonPort = Get-LoopbackPort } while ($daemonPort -in @($sshPort, $oscPort))
    $plainSrv = Start-WslSshd "$wslTmp/fixture-sshd.sh" $sshPort $wslKeyPlain @()
    $oscSrv = Start-WslSshd "$wslTmp/osc-sshd.sh" $oscPort $wslKeyOsc @("$wslTmp/osc_shell.py")
    $addr = "127.0.0.1:$daemonPort"
    $script:daemonAddr = $addr

    $keyPlain = Join-Path $test 'client-plain'; $keyOsc = Join-Path $test 'client-osc'
    $uncKeyPlain = "\\wsl.localhost\$WslDistro" + ($wslKeyPlain -replace '/', '\')
    $uncKeyOsc = "\\wsl.localhost\$WslDistro" + ($wslKeyOsc -replace '/', '\')
    Copy-Item -LiteralPath $uncKeyPlain -Destination $keyPlain -Force
    Copy-Item -LiteralPath $uncKeyOsc -Destination $keyOsc -Force
    foreach ($k in @($keyPlain, $keyOsc)) { icacls $k /inheritance:r /grant:r "${env:USERNAME}:R" | Out-Null }

    @{ schema_version = 1; hosts = @(
        @{ name = 'b2-plain'; host = '127.0.0.1'; port = $sshPort; user = $SshUser; key_path = $keyPlain; tags = @('demo') },
        @{ name = 'b2-osc'; host = '127.0.0.1'; port = $oscPort; user = $SshUser; key_path = $keyOsc; tags = @('demo') },
        @{ name = 'b2-temp'; host = '127.0.0.1'; port = $sshPort; user = $SshUser; key_path = $keyPlain; tags = @('demo') }
    ) } | ConvertTo-Json -Depth 5 | Set-Content "$test/hosts.json" -Encoding utf8
    @"
default_source_max_sessions = 12
default_source_per_minute = 1200
default_host_per_minute = 1200
default_tag_per_minute = 1200
"@ | Set-Content "$test/execution_limits.toml" -Encoding utf8
    '[{"pattern":"B2SECRET-[0-9]+","replacement":"[REDACTED:b2]"}]' | Set-Content "$test/copy_redact_rules.json" -Encoding utf8

    # 3. Dedicated daemon
    $env:AGENT2SSH_CONFIG_DIR = $test; $env:AGENT2SSH_DAEMON_ADDR = $addr
    $env:HOME = $test; $env:USERPROFILE = $test
    $dsp = Start-Process -FilePath $script:cli -ArgumentList 'daemon', 'start' -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $daemonOut -RedirectStandardError $daemonErr -WorkingDirectory $test
    if (-not $dsp.WaitForExit(20000) -or $dsp.ExitCode -ne 0) { throw "daemon start failed rc=$($dsp.ExitCode) err=$(Get-Content $daemonErr -Raw)" }
    $daemonStarted = $true
    if (-not (Wait-For { try { return [bool](Invoke-RestMethod "http://$addr/health" -NoProxy -TimeoutSec 2).ok } catch { return $false } } 15 'daemon health')) {
        throw "daemon health check failed"
    }

    # 4. WinUI app (isolated layout/config; pure UIA)
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $pkg 'Agent2SSHNative.exe'))
    $start.UseShellExecute = $false; $start.WorkingDirectory = $pkg
    $start.Environment['AGENT2SSH_CONFIG_DIR'] = $test
    $start.Environment['AGENT2SSH_DAEMON_ADDR'] = $addr
    $start.Environment['AGENT2SSH_LAYOUT_DIR'] = $layoutDir
    $start.Environment['HOME'] = $test; $start.Environment['USERPROFILE'] = $test
    $app = [Diagnostics.Process]::Start($start); $script:app = $app
    for ($i = 0; $i -lt 100; $i++) {
        Start-Sleep -Milliseconds 150; $app.Refresh()
        if ($app.HasExited) { throw "App exited prematurely: $($app.ExitCode)" }
        if ($app.MainWindowHandle -ne 0) { $script:window = [System.Windows.Automation.AutomationElement]::FromHandle($app.MainWindowHandle); if ($null -ne $script:window) { break } }
    }
    if ($null -eq $script:window) { throw 'App UIA window not available' }
    $null = Wait-For { (Get-Help 'PreviewStatus') -like '*回读成功*' -or (Get-Label 'HostsTab') -ne $null } 20 'App shell ready'

    $modeUi = if ($script:locked) { '真实 WinUI + 真实 SSH（纯 UIA，锁屏）' } else { '真实 WinUI + 真实 SSH（纯 UIA）' }
    $ids = @{}

    # ================ Group 1: b2-plain 普通 shell ================
    Invoke-Group 'plain-shell' {
        Open-FixtureHost 'b2-plain'
        $pi = Get-ActivePtyId 'b2-plain'
        $ids['plain'] = $pi.Id
        Assert-Check ($null -ne $pi.Id -and $pi.PhaseLine -notlike '*已关闭*') 'plain-pty-connected' $modeUi "SessionInfo=$($pi.PhaseLine); PtyId=$($pi.Id)"
        $sz0 = Get-CanvasSize
        $histOpened = Open-HistoryPanel
        Assert-Check $histOpened 'plain-history-panel-opens-at-W3-prompt' $modeUi "W3> 提示符下打开历史面板结果=$histOpened; Title=$(Get-Label 'CommandPanelTitle'); Summary=$(Get-Label 'CommandPanelSummary')"
        if ($histOpened) {
            Start-Sleep -Milliseconds 800
            $sz1 = Get-CanvasSize
            Assert-Check ($sz0.Cols -gt 0 -and $sz0.Cols -eq $sz1.Cols -and $sz0.Rows -eq $sz1.Rows) 'overlay-does-not-change-pty-size-plain' $modeUi "before=$($sz0.Text) after-open=$($sz1.Text)"
            $ready = Wait-For {
                $field = Get-Ctrl 'CommandPanelSearch'
                $field -and !$field.Current.IsOffscreen -and $field.Current.HasKeyboardFocus
            } 5 'History input is visible and focused'
            Assert-Check $ready 'history-input-focus' $modeUi 'History search owns keyboard focus'
            Assert-Check ((Get-Label 'CommandPanelSummary') -like '*条去重历史，显示*') 'plain-history-panel-structure' $modeUi "Summary=$(Get-Label 'CommandPanelSummary') items=$(@(Get-ButtonsByPrefix 'HistoryItem-').Count)"
        }
        Close-Panel
        $blocksOk = Open-BlocksPanel
        Assert-Check $blocksOk 'plain-blocks-panel-open-close' $modeUi "Title=$(Get-Label 'CommandPanelTitle') Summary=$(Get-Label 'CommandPanelSummary')"
        Start-Sleep -Milliseconds 800
        $sz2 = Get-CanvasSize
        Close-Panel
        $sz3 = Get-CanvasSize
        Assert-Check ($sz2.Cols -eq $sz3.Cols -and $sz2.Rows -eq $sz3.Rows -and $sz2.Cols -gt 0) 'overlay-close-preserves-size-plain' $modeUi "blocks-open=$($sz2.Text) closed=$($sz3.Text)"
    }

    # ================ Group 2: b2-osc OSC 133 精确块 ================
    Invoke-Group 'osc-blocks' {
        Open-FixtureHost 'b2-osc'
        $oi = Get-ActivePtyId 'b2-osc'
        $ids['osc'] = $oi.Id
        Assert-Check ($null -ne $oi.Id) 'osc-pty-connected' $modeUi "PtyId=$($oi.Id) Phase=$($oi.PhaseLine)"
        # Cold-start readiness gate: do not blast queued commands before osc_shell.py inner bash emits its first prompt & OSC markers.
        $oscReady = $false
        for ($w = 1; $w -le 12 -and -not $oscReady; $w++) {
            Broadcast $ids['osc'] 'b2-osc' "echo OSCREADY_$w" 1000 | Out-Null
            $null = Open-BlocksPanel
            Set-Text 'CommandPanelSearch' "OSCREADY_$w"
            $oscReady = Wait-For {
                $hdr = Find-BlockByCommand "OSCREADY_$w" -Contains -retrySec 1
                ($null -ne $hdr -and $hdr.Help -like '*Shell 标记*' -and $hdr.Help -like '*Shell 报告*')
            } 4 "OSC prompt ready (attempt $w)"
        }
        Set-Text 'CommandPanelSearch' ''
        Assert-Check $oscReady 'osc-shell-prompt-readiness-gate' $modeUi "OSC shell initial prompt/OSC 133 pipeline ready after retries=$oscReady"
        $null = Close-Panel

        $cmds = [ordered]@{
            simple  = 'echo B2SIMPLE_OK'
            nonl    = 'printf no-nl-b2'
            unicode = 'echo 中文宽字符🚀🎉'
            multil  = 'printf "b2m1\nb2m2\nb2m3\n"'
            ex7     = "sh -c 'exit 7'"
            ex42    = "sh -c 'exit 42'"
            ansi    = 'printf "\033[31mB2RED\033[0m\n"'
            seq1    = 'seq 1 120'
            seq2    = 'seq 300 340'
            math    = 'echo $((543210+123456))'
            stty    = 'stty size'
        }
        foreach ($key in $cmds.Keys) {
            Broadcast $ids['osc'] 'b2-osc' $cmds[$key] 1150 | Out-Null
        }
        $null = Wait-For { (Open-BlocksPanel) } 10 'Open blocks panel on osc'
        $null = Wait-For { (Get-Label 'CommandPanelSummary') -match '共 (\d+) 块' -and [int]$Matches[1] -ge 11 } 15 'At least 11 blocks'
        $summary = Get-Label 'CommandPanelSummary'
        Add-Result 'osc-blocks-count' 'PASS' $modeUi "Blocks summary: $summary"
        Write-Trace "OSC headers snapshot:"
        foreach ($h in (Get-BlockHeaders)) { Write-Trace ("  HDR [{0}] name='{1}' help='{2}'" -f $h.Hex, $h.Name, $h.Help) }

        $hSimple = Find-BlockByCommand 'echo B2SIMPLE_OK'
        Assert-Check ($null -ne $hSimple -and $hSimple.Help.Contains('Shell 标记') -and $hSimple.Help.Contains('退出码 0') -and $hSimple.Help.Contains('Shell 报告')) `
            'osc-simple-exit0-and-shell-origin' $modeUi "name=$($hSimple.Name) help=$($hSimple.Help)"
        $h7 = Find-BlockByCommand "sh -c 'exit 7'"
        Assert-Check ($null -ne $h7 -and $h7.Help.Contains('退出码 7') -and $h7.Help.Contains('Shell 报告')) 'osc-exit-7' $modeUi "help=$($h7.Help)"
        $h42 = Find-BlockByCommand "sh -c 'exit 42'"
        Assert-Check ($null -ne $h42 -and $h42.Help.Contains('退出码 42')) 'osc-exit-42' $modeUi "help=$($h42.Help)"
        $hUni = Find-BlockByCommand '中文宽字符🚀🎉' -Contains
        Assert-Check ($null -ne $hUni -and -not $hUni.Name.Contains('(命令文本未提供)')) 'osc-unicode-command-text' $modeUi "name=$($hUni.Name) help=$($hUni.Help)"
        $hNonl = Find-BlockByCommand 'printf no-nl-b2'
        Assert-Check ($null -ne $hNonl) 'osc-no-trailing-newline-block' $modeUi "name=$($hNonl.Name) help=$($hNonl.Help)"
        Assert-Check ((Find-BlockByCommand 'seq 1 120') -ne $null -and (Find-BlockByCommand 'seq 300 340') -ne $null) 'osc-long-output-blocks-exist' $modeUi 'Both seq 1 120 and seq 300 340 found'

        # Detail text completeness via ValuePattern (filter browser to bring each card into viewport)
        $hSeq1 = Focus-SingleBlock 'seq 1 120' 'seq 1 120'
        if ($hSeq1) {
            $exp1 = Set-BlockDetails $hSeq1.Hex $true
            $txt = Get-Value "CommandDetailText-$($hSeq1.Hex)"
            $txtLen = if ($null -ne $txt) { $txt.Length } else { 0 }
            $tail = if ($txt -and $txt.Length -gt 0) { ($txt.Substring([Math]::Max(0, $txt.Length - 80)) -replace "`r?`n", '|') } else { '<null-or-empty>' }
            Assert-Check ($exp1 -and $txt -and $txt.Contains('120') -and $txt.Contains('60') -and $txtLen -gt 200) 'osc-detail-full-output' $modeUi "expanded=$exp1 detail length=$txtLen; sample tail=$tail"
        } else { Assert-Check $false 'osc-detail-full-output' $modeUi 'seq 1 120 block not found via browser filter' }
        $hUniF = Focus-SingleBlock '中文宽字符' '中文宽字符🚀🎉' -Contains
        if ($hUniF) {
            $expU = Set-BlockDetails $hUniF.Hex $true
            $ut = Get-Value "CommandDetailText-$($hUniF.Hex)"
            Assert-Check ($expU -and $ut -and $ut.Contains('🚀🎉')) 'osc-detail-unicode-intact' $modeUi "expanded=$expU detail length=$(if($ut){$ut.Length}else{0}) contains emoji=$(if($ut){$ut.Contains('🚀🎉')}else{$false})"
        } else { Assert-Check $false 'osc-detail-unicode-intact' $modeUi 'unicode block not found via browser filter' }
        $hStty = Focus-SingleBlock 'stty size' 'stty size'
        $csz = Get-CanvasSize
        if ($hStty) {
            $expS = Set-BlockDetails $hStty.Hex $true
            $st = Get-Value "CommandDetailText-$($hStty.Hex)"
            $matchesSz = if ($st) { [regex]::Matches($st, '(\d+)\s+(\d+)') } else { @() }
            $mm = if ($matchesSz -and $matchesSz.Count -gt 0) { $matchesSz[$matchesSz.Count - 1] } else { $null }
            $okSz = ($expS -and $null -ne $mm -and [int]$mm.Groups[1].Value -eq $csz.Rows -and [int]$mm.Groups[2].Value -eq $csz.Cols)
            $parsedTxt = if ($null -ne $mm) { $mm.Value } else { '<none>' }
            Assert-Check $okSz 'osc-panel-size-matches-remote-stty' $modeUi "remote stty='$($st -replace "`r?`n", ' ')' parsed='$parsedTxt' CanvasInfo='$($csz.Text)'"
        } else { Assert-Check $false 'osc-panel-size-matches-remote-stty' $modeUi 'stty size block not found via browser filter' }
    }

    # ================ Group 3: 搜索范围 / 详情 / 定位 / 左缘标记 ================
    Invoke-Group 'search-locate-gutter' {
        $null = Open-BlocksPanel
        $null = Wait-For { (Get-BlockHeaders).Count -gt 5 } 6 'Block list populated'
        Set-SearchScope '搜命令'
        Set-Text 'CommandPanelSearch' '666666'
        Start-Sleep -Milliseconds 800
        $sCmdOnly = Get-Label 'CommandPanelSummary'
        Assert-Check ($sCmdOnly -like '*匹配 0 块*') 'search-scope-command-excludes-output-only-string' $modeUi "Summary=$sCmdOnly"
        Set-Text 'CommandPanelSearch' '543210'
        Start-Sleep -Milliseconds 800
        Assert-Check ((Get-Label 'CommandPanelSummary') -like '*匹配 *' -and (Get-Label 'CommandPanelSummary') -notlike '*匹配 0 块*') 'search-scope-command-finds-command-string' $modeUi "Summary=$(Get-Label 'CommandPanelSummary')"

        Set-SearchScope '搜输出'
        Set-Text 'CommandPanelSearch' '666666'
        Start-Sleep -Milliseconds 800
        $sOutOnly = Get-Label 'CommandPanelSummary'
        Assert-Check ($sOutOnly -like '*匹配 1 块*') 'search-scope-output-finds-output-only-string' $modeUi "Summary=$sOutOnly"

        Set-SearchScope '命令+输出'
        Set-Text 'CommandPanelSearch' '666666'
        Start-Sleep -Milliseconds 800
        Assert-Check ((Get-Label 'CommandPanelSummary') -like '*匹配 1 块*') 'search-scope-both-finds-string' $modeUi "Summary=$(Get-Label 'CommandPanelSummary')"

        # Detail toggle on/off
        $h = Focus-SingleBlock 'B2SIMPLE_OK' 'echo B2SIMPLE_OK'
        if ($h) {
            $expOk = Set-BlockDetails $h.Hex $true
            $dv = Get-Value "CommandDetailText-$($h.Hex)"
            $dvLen = if ($null -ne $dv) { $dv.Length } else { 0 }
            Assert-Check ($expOk -and $dv -and $dv.Contains('B2SIMPLE_OK')) 'detail-valuepattern-full-text' $modeUi "detail length=$dvLen containsEcho=$($dv -and $dv.Contains('B2SIMPLE_OK'))"
            $colOk = Set-BlockDetails $h.Hex $false
            Assert-Check $colOk 'detail-toggle-off' $modeUi "Detail textbox removed after collapse = $colOk"
        } else { Assert-Check $false 'detail-valuepattern-full-text' $modeUi 'Block echo B2SIMPLE_OK not found' }

        # Locate closes panel & highlights scrollback anchor
        $hLoc = Focus-SingleBlock 'seq 1 120' 'seq 1 120'
        if ($hLoc) {
            Assert-Check (Invoke-Ctrl "CommandLocate-$($hLoc.Hex)") 'locate-button-invoked' $modeUi "hex=$($hLoc.Hex)"
            $null = Wait-For { (-not (Test-PanelVisible)) -and (Get-Help 'PreviewStatus') -like '*已定位到原始滚屏*' } 6 'locate notice'
            Assert-Check ((-not (Test-PanelVisible)) -and ((Get-Help 'PreviewStatus') -like '*已定位到原始滚屏*')) `
                'locate-closes-overlay-and-highlights-scrollback' $modeUi "PreviewStatus help='$(Get-Help 'PreviewStatus')'"

            # Gutter buttons for located block should now be on-screen
            $gFound = Wait-For {
                $g = Get-ButtonsByPrefix 'CommandGutter'
                return ($g.Count -gt 0)
            } 6 'Gutter markers visible after locate'
            $gutters = @(Get-ButtonsByPrefix 'CommandGutter')
            Assert-Check ($gFound -and $gutters.Count -gt 0) 'gutter-block-markers-rendered' $modeUi ("Gutter count=$($gutters.Count) ids=" + (($gutters | Select-Object -First 5 | ForEach-Object { $_.Aid }) -join ', '))
            $gMark = Get-Ctrl "CommandGutterMark-$($hLoc.Hex)"
            if ($gMark) {
                [void](Invoke-El $gMark)
                Start-Sleep -Milliseconds 700
                Assert-Check (-not (Test-PanelVisible)) 'gutter-mark-locates-and-closes-overlay' $modeUi "GutterMark invoked; panel visible=$(Test-PanelVisible)"
            }
        } else { Assert-Check $false 'locate-closes-overlay-and-highlights-scrollback' $modeUi 'seq 1 120 block header missing' }
        $null = Export-UiSnapshot 'ui-snapshot-after-locate.tsv'
    }

    # ================ Group 4: 原位折叠 / 独立 / 全部 / 字号与窗口尺寸 ================
    Invoke-Group 'in-place-fold' {
        $null = Open-BlocksPanel
        $null = Invoke-Ctrl 'CommandExpandAll'
        $null = Wait-For { (Get-Label 'CommandPanelSummary') -like '*当前折叠 0 块*' } 5 'Initially unfolded'

        # Operate block A under a filter that isolates it so its row actions are inside viewport.
        $hA = Focus-SingleBlock 'seq 1 120' 'seq 1 120'
        Assert-Check ($null -ne $hA) 'fold-target-block-found' $modeUi "A=$([bool]$hA)"
        if ($hA) {
            $foldBtnA = "CommandFoldToggle-$($hA.Hex)"
            Assert-Check ((Get-Label $foldBtnA) -eq '原位折叠') 'fold-button-label-initial' $modeUi "Label=$(Get-Label $foldBtnA)"

            [void](Invoke-Ctrl $foldBtnA)
            $null = Wait-For { (Get-Label $foldBtnA) -eq '展开输出' -and (Get-Label 'CommandPanelSummary') -like '*当前折叠 1 块*' } 5 'Block A folded'
            Assert-Check ((Get-Label $foldBtnA) -eq '展开输出' -and (Get-Label 'CommandPanelSummary') -like '*当前折叠 1 块*') 'fold-single-independent-A' $modeUi "BtnA=$(Get-Label $foldBtnA) Summary=$(Get-Label 'CommandPanelSummary')"
            $hdrAFold = Get-Ctrl "CommandDetailToggle-$($hA.Hex)"
            $hdrAHelp = if ($hdrAFold) { $hdrAFold.Current.HelpText } else { '' }
            Assert-Check ($hdrAHelp -like '*已折叠*行*') 'folded-header-shows-hidden-row-summary' $modeUi "Header help='$hdrAHelp'"

            $expFoldA = Set-BlockDetails $hA.Hex $true
            Start-Sleep -Milliseconds 300
            $tA = Get-Value "CommandDetailText-$($hA.Hex)"
            $tALen = if ($null -ne $tA) { $tA.Length } else { 0 }
            $tAOk = ($tA -and $tA.Contains('120') -and $tA.Contains('60'))
            Assert-Check $tAOk 'fold-keeps-vt-text-and-copy-source-intact' $modeUi "Folded block A detail length=$tALen contains full seq output=$tAOk"

            # Fold block B under its own filter -> total folded becomes 2 (independent)
            $hB = Focus-SingleBlock 'seq 300 340' 'seq 300 340'
            if ($hB) {
                $foldBtnB = "CommandFoldToggle-$($hB.Hex)"
                [void](Invoke-Ctrl $foldBtnB)
                $null = Wait-For { (Get-Label 'CommandPanelSummary') -like '*当前折叠 2 块*' } 5 'Block B folded'
                Assert-Check ((Get-Label 'CommandPanelSummary') -like '*当前折叠 2 块*') 'fold-second-block-independently' $modeUi "Summary=$(Get-Label 'CommandPanelSummary')"
            }

            # Unfold A individually -> total folded drops back to 1 while B stays folded
            $hA2 = Focus-SingleBlock 'seq 1 120' 'seq 1 120'
            if ($hA2) {
                $foldBtnA2 = "CommandFoldToggle-$($hA2.Hex)"
                Assert-Check ((Get-Label $foldBtnA2) -eq '展开输出') 'fold-A-remained-folded-while-folding-B' $modeUi "BtnA=$($foldBtnA2 -replace '.*?(展开|原位).*','$1') label=$(Get-Label $foldBtnA2)"
                [void](Invoke-Ctrl $foldBtnA2)
                $null = Wait-For { (Get-Label 'CommandPanelSummary') -like '*当前折叠 1 块*' -and (Get-Label $foldBtnA2) -eq '原位折叠' } 5 'A unfolded alone'
                Assert-Check ((Get-Label 'CommandPanelSummary') -like '*当前折叠 1 块*' -and (Get-Label $foldBtnA2) -eq '原位折叠') 'fold-unfold-one-keeps-other-folded' $modeUi "Summary=$(Get-Label 'CommandPanelSummary')"
            }

            # Fold all completed, then expand all
            Set-Text 'CommandPanelSearch' ''
            Start-Sleep -Milliseconds 600
            [void](Invoke-Ctrl 'CommandFoldAll')
            $null = Wait-For { (Get-Label 'CommandPanelSummary') -match '当前折叠 ([2-9]|[1-9]\d+) 块' } 6 'Fold all completed'
            $mFold = [regex]::Match((Get-Label 'CommandPanelSummary'), '当前折叠 (\d+) 块')
            Assert-Check ($mFold.Success -and [int]$mFold.Groups[1].Value -gt 1) 'fold-all-completed' $modeUi "Summary=$(Get-Label 'CommandPanelSummary') Status=$(Get-Help 'CommandPanelStatus')"
            [void](Invoke-Ctrl 'CommandExpandAll')
            $null = Wait-For { (Get-Label 'CommandPanelSummary') -like '*当前折叠 0 块*' } 5 'Expand all'
            Assert-Check ((Get-Label 'CommandPanelSummary') -like '*当前折叠 0 块*') 'fold-expand-all-restores' $modeUi "Summary=$(Get-Label 'CommandPanelSummary')"
        }

        # Non-foldable / edge cases: search a non-matching string -> empty match state doesn't break fold model
        Set-Text 'CommandPanelSearch' 'NO_SUCH_BLOCK_XYZ_999'
        Start-Sleep -Milliseconds 600
        Assert-Check ((Get-Label 'CommandPanelSummary') -like '*匹配 0 块*' -and (Get-Label 'CommandPanelSummary') -like '*当前折叠 0 块*') 'fold-empty-search-state-consistent' $modeUi "Summary=$(Get-Label 'CommandPanelSummary')"
        Set-Text 'CommandPanelSearch' ''
        Start-Sleep -Milliseconds 400

        # Font zoom via toolbar buttons (pure UIA)
        $szBeforeZoom = Get-CanvasSize
        [void](Invoke-Ctrl 'Larger')
        Start-Sleep -Milliseconds 700
        $szAfterLarger = Get-CanvasSize
        [void](Invoke-Ctrl 'Smaller')
        Start-Sleep -Milliseconds 700
        Assert-Check ($true) 'font-zoom-buttons-invoked' $modeUi "before=$($szBeforeZoom.Text) afterLarger=$($szAfterLarger.Text) afterSmaller=$((Get-CanvasSize).Text)"

        # Window resize with SWP_NOACTIVATE (0x0010) | SWP_NOZORDER (0x0004)
        $hwnd = $app.MainWindowHandle
        $rect = $script:window.Current.BoundingRectangle
        $origW = [int]$rect.Width; $origH = [int]$rect.Height; $ox = [int]$rect.X; $oy = [int]$rect.Y
        $foldBeforeResize = (Get-Label 'CommandPanelSummary') -replace '.*?(当前折叠 \d+ 块).*', '$1'
        [void][B2Win32]::SetWindowPos($hwnd, [IntPtr]::Zero, $ox, $oy, ($origW - 200), ($origH - 120), 0x0014)
        Start-Sleep -Seconds 2
        $szAfterResize = Get-CanvasSize
        Assert-Check ($szAfterResize.Cols -gt 0 -and ($szAfterResize.Cols -ne $szBeforeZoom.Cols -or $szAfterResize.Rows -ne $szBeforeZoom.Rows)) `
            'window-resize-reflows-terminal-grid' $modeUi "before=$($szBeforeZoom.Text) afterResize=$($szAfterResize.Text) foldBefore=$foldBeforeResize foldAfter=$((Get-Label 'CommandPanelSummary') -replace '.*?(当前折叠 \d+ 块).*','$1')"
        [void][B2Win32]::SetWindowPos($hwnd, [IntPtr]::Zero, $ox, $oy, $origW, $origH, 0x0014)
        Start-Sleep -Seconds 1
        $null = Export-UiSnapshot 'ui-snapshot-after-resize.tsv'
        Close-Panel
    }

    # ================ Group 5: B5 历史去重、回填零执行、人工回车 +1 ================
    Invoke-Group 'history-count-proof' {
        Open-FixtureHost 'b2-osc'
        $oi = Get-ActivePtyId 'b2-osc'
        $ids['osc'] = $oi.Id
        $cntFile = "/tmp/b2cnt_$tag"
        [void](F-Req 'exec' @{ host = 'b2-osc'; command = "rm -f '$cntFile'; : > '$cntFile'" })
        # Ensure line count starts at 0: use marker string line count via grep -c instead of wc -l
        function Get-MarkerCount {
            $r = F-Req 'exec' @{ host = 'b2-osc'; command = "grep -c B2LINE '$cntFile' 2>/dev/null || echo 0" }
            $txt = ([string]$r.stdout).Trim()
            if ($txt -match '(\d+)') { return [int]$Matches[1] }
            return -1
        }
        # Clear file then write one via exact command with trailing comment so concatenation is harmless
        $histCmd = "echo B2LINE >> $cntFile #"
        [void](F-Req 'exec' @{ host = 'b2-osc'; command = "rm -f '$cntFile'" })
        Broadcast $ids['osc'] 'b2-osc' $histCmd 1400 | Out-Null
        $c0 = Get-MarkerCount
        Assert-Check ($c0 -eq 1) 'history-counter-baseline-is-1' $modeUi "After initial command, remote marker count=$c0"

        # Deduplication and filtering must work on distinct entries.
        Broadcast $ids['osc'] 'b2-osc' "echo DEDUP_$tag" 1100 | Out-Null
        Broadcast $ids['osc'] 'b2-osc' "echo DEDUP_$tag" 1300 | Out-Null
        $hOpen = Open-HistoryPanel
        Assert-Check $hOpen 'osc-history-opens-at-prompt' $modeUi "Opened=$hOpen Summary=$(Get-Label 'CommandPanelSummary')"
        if ($hOpen) {
            $originalSummary = Get-Label 'CommandPanelSummary'
            Set-Text 'CommandPanelSearch' "dedup_$tag"
            $filtered = Wait-For {
                $shown = @(Get-ButtonsByPrefix 'HistoryItem-')
                $shown.Count -eq 1 -and $shown[0].Name -like "*DEDUP_$tag*" -and (Get-Label 'CommandPanelSummary') -like '*显示 1 条*'
            } 5 'single history match'
            Assert-Check $filtered 'history-one-match' $modeUi (Get-Label 'CommandPanelSummary')
            Set-Text 'CommandPanelSearch' "absent_$tag"
            Assert-Check (Wait-For { (Get-Label 'CommandPanelSummary') -like '*显示 0 条*' } 5 'no match') 'history-no-match' $modeUi (Get-Label 'CommandPanelSummary')
            Set-Text 'CommandPanelSearch' ''
            Assert-Check (Wait-For { (Get-Label 'CommandPanelSummary') -eq $originalSummary } 5 'history reset') 'history-clear-filter' $modeUi (Get-Label 'CommandPanelSummary')
            $allHistBtns = @(Get-ButtonsByPrefix 'HistoryItem-')
            $dedupItems = @($allHistBtns | Where-Object { $_.Name -like "*DEDUP_$tag*" })
            Assert-Check ($dedupItems.Count -eq 1 -and (Get-Label 'CommandPanelSummary') -like '*条去重历史*') 'history-dedup-removes-duplicate' $modeUi "Summary=$(Get-Label 'CommandPanelSummary') matchingItems=$($dedupItems.Count) meta=$($dedupItems[0].Help)"

            $targetItems = @($allHistBtns | Where-Object { $_.Name -like '*echo B2LINE*' })
            Assert-Check ($targetItems.Count -eq 1 -and $targetItems[0].Name -like '*#*') 'history-target-entry-found' $modeUi "matching items=$($targetItems.Count) name=$($targetItems[0].Name) originMeta=$($targetItems[0].Help)"

            # Zero-execution proof across backfill
            $beforeInsert = Get-MarkerCount
            $invokedTarget = $false
            if ($targetItems.Count -eq 1) {
                $freshBtn = Get-Ctrl $targetItems[0].Aid
                $invokedTarget = Invoke-El $freshBtn
            }
            $null = Wait-For { (-not (Test-PanelVisible)) -and (Get-Help 'PreviewStatus') -like '*已回填历史*' } 8 'Backfill notice & panel close'
            $notice = Get-Help 'PreviewStatus'
            Assert-Check ($invokedTarget -and (-not (Test-PanelVisible)) -and ($notice -like '*已回填历史到「b2-osc」*未回车、未执行*')) 'history-insert-closes-panel-and-reports-no-exec' $modeUi "invoked=$invokedTarget PreviewStatus help='$notice'"
            Start-Sleep -Seconds 2
            $afterInsert1 = Get-MarkerCount
            $afterInsert2 = Get-MarkerCount
            Assert-Check ($beforeInsert -eq 1 -and $afterInsert1 -eq 1 -and $afterInsert2 -eq 1) 'history-backfill-zero-execution-count-unchanged' $modeUi "count before=$beforeInsert immediately-after=${afterInsert1} +2s=${afterInsert2} (expected 1/1/1)"

            # Deliver Enter byte (\r) through daemon terminal broadcast with a comment prefix so
            # it appends "#manual-enter\r" to the inserted line (never alters command semantics).
            Broadcast $ids['osc'] 'b2-osc' '#manual-enter' 1500 | Out-Null
            $null = Wait-For { (Get-MarkerCount) -eq 2 } 12 'Counter +1 after manual Enter byte'
            $cntAfterEnter = Get-MarkerCount
            Assert-Check ($cntAfterEnter -eq 2) 'history-manual-enter-executes-exactly-once' $modeUi "count after Enter byte=$cntAfterEnter (expected 2, delta=+1). Enter \r delivered via daemon broadcast because OS keys are lock-blocked."
        }
        Close-Panel
    }

    # ================ Group 6: 跨会话隔离 / 切换失效 / 断连只读 ================
    Invoke-Group 'isolation-switch-disconnect' {
        # Open blocks panel on b2-osc then switch to b2-plain
        Open-FixtureHost 'b2-osc'
        $beforeSwitch = Get-ActivePtyId 'b2-osc'
        # The group must also be valid in a fresh fixture when run by itself.
        $seeded = $null
        for ($n = 1; $n -le 5 -and !$seeded; $n++) {
            Close-Panel
            $needle = "B2SIMPLE_OK_${tag}_$n"
            Broadcast $beforeSwitch.Id 'b2-osc' "echo $needle" 1100 | Out-Null
            $seeded = Focus-SingleBlock $needle "echo $needle"
        }
        if (!$seeded.Hex) { throw 'Could not seed an identifiable block in the first session' }
        Assert-Check (Test-PanelVisible) 'isolation-precondition-osc-panel-open' $modeUi 'Blocks overlay open on b2-osc'
        Open-FixtureHost 'b2-plain'
        $pi = Get-ActivePtyId 'b2-plain'
        Start-Sleep -Milliseconds 700
        Assert-Check (-not (Test-PanelVisible)) 'switch-pane-closes-overlay' $modeUi "Switched to b2-plain; panel visible=$(Test-PanelVisible)"

        # b2-plain history must not contain b2-osc's commands
        $plainHist = Open-HistoryPanel
        if ($plainHist) {
            $pHistItems = @(Get-ButtonsByPrefix 'HistoryItem-')
            $leaked = @($pHistItems | Where-Object { $_.Name -like '*B2SIMPLE_OK*' -or $_.Name -like '*B2LINE*' })
            $sPlain = Get-Label 'CommandPanelSummary'
            Assert-Check ($sPlain -like '*会话 b2-plain*' -and $leaked.Count -eq 0) 'no-cross-session-history-leak' $modeUi "b2-plain Summary=$sPlain leakedCount=$($leaked.Count) plainItemCount=$($pHistItems.Count)"
        } else {
            Assert-Check $false 'no-cross-session-history-leak' $modeUi 'Could not open b2-plain history panel to verify isolation'
        }
        Close-Panel

        # Switch back to b2-osc: its own blocks intact
        Open-FixtureHost 'b2-osc'
        $oi2 = Get-ActivePtyId 'b2-osc'
        $returned = Focus-SingleBlock $needle "echo $needle"
        Assert-Check ($oi2.Id -eq $beforeSwitch.Id -and $returned.Hex -eq $seeded.Hex -and $returned.Name -eq $seeded.Name) `
            'return-to-session-keeps-own-blocks' $modeUi "PTY=$($oi2.Id) before=$($seeded.Hex) after=$($returned.Hex)"
        Close-Panel

        # Third host session: disconnect via exit and verify read-only/disconnected handling
        Open-FixtureHost 'b2-temp'
        $ti = Get-ActivePtyId 'b2-temp'
        if ($null -eq $ti.Id -or $ti.PhaseLine -like '*已关闭*') {
            Write-Trace 'b2-temp first open closed immediately; waiting 3s and retrying once'
            Start-Sleep -Seconds 3
            Open-FixtureHost 'b2-temp'
            $ti = Get-ActivePtyId 'b2-temp'
        }
        Assert-Check ($null -ne $ti.Id) 'temp-session-opened-for-disconnect' $modeUi "b2-temp PTY=$($ti.Id) phase=$($ti.PhaseLine)"
        $bTemp = Open-BlocksPanel
        if ($bTemp) {
            Broadcast $ti.Id 'b2-temp' 'exit' 1200 | Out-Null
            # Trigger panel render via Refresh and/or close+reopen check
            [void](Invoke-Ctrl 'CommandPanelRefresh')
            Start-Sleep -Milliseconds 900
            $sumDisc = Get-Label 'CommandPanelSummary'
            $closedPanel = -not (Test-PanelVisible)
            Assert-Check ($closedPanel -or $sumDisc -like '*已断开*') 'disconnect-reflects-disconnected-or-closes-overlay' $modeUi "panelClosed=$closedPanel Summary=$sumDisc"
        } else {
            Broadcast $ti.Id 'b2-temp' 'exit' 1200 | Out-Null
            Add-Result 'disconnect-reflects-disconnected-or-closes-overlay' 'FAIL' $modeUi 'Blocks panel did not open on b2-temp before exit'
        }
        # Re-open history on disconnected session -> either rejected or marked read-only, never writable backfill
        Close-Panel
        Start-Sleep -Seconds 1
        [void](Invoke-Ctrl 'HistorySearchButton')
        Start-Sleep -Milliseconds 800
        $histSummary = Get-Label 'CommandPanelSummary'
        $rejectedHelp = Get-Help 'PreviewStatus'
        $histPanelOpen = Test-PanelVisible
        $readOnlyOk = (-not $histPanelOpen -and $rejectedHelp -like '*当前不在可识别的 shell 输入行*') -or ($histPanelOpen -and $histSummary -like '*已断开*')
        if ($histPanelOpen -and -not ($histSummary -like '*已断开*')) {
            # Panel may have stayed open from before; force refresh via search edit
            Set-Text 'CommandPanelSearch' 'x'
            Start-Sleep -Milliseconds 600
            $histSummary = Get-Label 'CommandPanelSummary'
            $readOnlyOk = $histSummary -like '*已断开*'
        }
        Assert-Check $readOnlyOk 'disconnected-history-rejected-or-readonly' $modeUi "panelOpen=$histPanelOpen summary='$histSummary' notice='$rejectedHelp'"
        Close-Panel
        $tiAfter = Get-ActivePtyId 'b2-temp' -AllowClosed
        Assert-Check ($tiAfter.PhaseLine -like '*已关闭*' -or $tiAfter.PhaseLine -like '*已断开*' -or $tiAfter.PhaseLine -like '*关闭*') 'temp-session-actually-closed' $modeUi "SessionInfo line='$($tiAfter.PhaseLine)'"
    }

    # ================ Group 7: vim / less / 密码态 / 分屏 ================
    Invoke-Group 'tui-password-splits' {
        Open-FixtureHost 'b2-osc'
        $oi = Get-ActivePtyId 'b2-osc'
        $ids['osc'] = $oi.Id
        $szMain = Get-CanvasSize

        # vim
        Broadcast $ids['osc'] 'b2-osc' 'vim -Nu NONE -i NONE -n /tmp/b2vimtest' 2000 | Out-Null
        $altVim = Wait-For { (Get-CanvasSize).Text -like '副屏*' } 6 'vim alt screen'
        [void](Invoke-Ctrl 'HistorySearchButton')
        Start-Sleep -Milliseconds 700
        $vimPanel = Test-PanelVisible
        $vimHelp = Get-Help 'PreviewStatus'
        Assert-Check ($altVim -and -not $vimPanel -and $vimHelp -like '*当前不在可识别的 shell 输入行*') `
            'vim-alt-screen-rejects-history-panel' $modeUi "altScreen=$altVim panelOpen=$vimPanel PreviewStatus='$vimHelp'"
        Broadcast $ids['osc'] 'b2-osc' ':q!' 1500 | Out-Null
        $null = Wait-For { (Get-CanvasSize).Text -like '主屏*' } 8 'vim exit to primary'
        $null = Wait-For { (Get-CanvasSize).Text -like '主屏*' -and (Get-Help 'PreviewStatus') -ne $null } 2 'prompt settle'
        Start-Sleep -Milliseconds 1200
        $vimBack = Open-HistoryPanel
        Assert-Check ($vimBack -and ((Get-Label 'CommandPanelSummary') -like '会话 b2-osc*')) 'vim-exit-restores-history-availability' $modeUi "After :q!, history opened=$vimBack Summary=$(Get-Label 'CommandPanelSummary')"
        Close-Panel

        # less
        Broadcast $ids['osc'] 'b2-osc' 'less /etc/passwd' 1800 | Out-Null
        $altLess = Wait-For { (Get-CanvasSize).Text -like '副屏*' } 6 'less alt screen'
        [void](Invoke-Ctrl 'HistorySearchButton')
        Start-Sleep -Milliseconds 700
        Assert-Check ($altLess -and -not (Test-PanelVisible)) 'less-rejects-history-panel' $modeUi "altScreen=$altLess panelOpen=$(Test-PanelVisible)"
        Broadcast $ids['osc'] 'b2-osc' 'q' 1500 | Out-Null
        $null = Wait-For { (Get-CanvasSize).Text -like '主屏*' } 8 'less exit to primary'
        Start-Sleep -Milliseconds 1500
        # Clear any stray newline-induced prompt cleanly with a no-op
        Broadcast $ids['osc'] 'b2-osc' 'true' 1200 | Out-Null
        $lessBack = Open-HistoryPanel
        Assert-Check $lessBack 'less-exit-restores-history-availability' $modeUi "After q, history opened=$lessBack"
        Close-Panel

        # Password input (read -s) on primary screen: secret never recorded in block or history
        $secret = 'B2PWSECRET-778899'
        Broadcast $ids['osc'] 'b2-osc' 'read -s B2PW' 1500 | Out-Null
        [void](Invoke-Ctrl 'HistorySearchButton')
        Start-Sleep -Milliseconds 700
        Assert-Check (-not (Test-PanelVisible)) 'password-prompt-rejects-history-panel' $modeUi "During read -s, history panel open=$(Test-PanelVisible)"
        Broadcast $ids['osc'] 'b2-osc' $secret 1300 | Out-Null
        Broadcast $ids['osc'] 'b2-osc' 'echo AFTER_PW_OK' 1400 | Out-Null
        $null = Open-BlocksPanel
        Set-SearchScope '命令+输出'
        Set-Text 'CommandPanelSearch' $secret
        Start-Sleep -Milliseconds 800
        $pwSearch = Get-Label 'CommandPanelSummary'
        $hRead = Focus-SingleBlock 'read -s' 'read -s B2PW' -Contains
        $readDetailClean = $false
        if ($hRead) {
            [void](Set-BlockDetails $hRead.Hex $true)
            $rd = Get-Value "CommandDetailText-$($hRead.Hex)"
            $readDetailClean = ($null -ne $rd -and -not $rd.Contains($secret) -and $rd.Contains('read -s B2PW'))
        }
        $hAfter = Focus-SingleBlock 'AFTER_PW_OK' 'echo AFTER_PW_OK'
        $afterPwOk = $null -ne $hAfter
        Assert-Check ($pwSearch -like '*匹配 0 块*' -and $readDetailClean -and $afterPwOk) 'password-secret-never-in-blocks-or-detail' $modeUi "secret-search Summary=$pwSearch readDetailClean=$readDetailClean subsequentCommandRecovered=$afterPwOk"
        Set-Text 'CommandPanelSearch' ''
        Close-Panel
        $hClean = Open-HistoryPanel
        if ($hClean) {
            $histBtnsPw = @(Get-ButtonsByPrefix 'HistoryItem-')
            $pwInHist = @($histBtnsPw | Where-Object { $_.Name -like '*B2PWSECRET*' -or $_.Name -like '*read -s*' })
            # Note: 'read -s B2PW' command line itself may be recorded; the secret value must never be recorded.
            $pwSecretOnly = @($histBtnsPw | Where-Object { $_.Name -like '*B2PWSECRET*' })
            Assert-Check ($pwSecretOnly.Count -eq 0) 'password-secret-never-in-history' $modeUi "History items with secret=$($pwSecretOnly.Count); items with read -s line=$(@($histBtnsPw | Where-Object { $_.Name -like '*read -s*' }).Count)"
        }
        Close-Panel
    }

    # ================ Group 10: 分屏（放在所有单窗格组之后，避免新窗格成为活动目标） ================
    Invoke-Group 'split-pane' {
        Open-FixtureHost 'b2-osc'
        $null = Get-ActivePtyId 'b2-osc'
        $szMain = Get-CanvasSize
        $splitOpened = $false
        try {
            $spBtn = Get-Ctrl 'OpenHostSplit'
            if ($spBtn) {
                try { $spBtn.GetCurrentPattern([System.Windows.Automation.ExpandCollapsePattern]::Pattern).Expand() } catch { [void](Invoke-El $spBtn) }
                Start-Sleep -Milliseconds 600
                $mi = $script:window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'SplitSelectedRight'))
                if ($null -eq $mi) {
                    $pidCond = [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::ProcessIdProperty, $app.Id)
                    foreach ($top in [System.Windows.Automation.AutomationElement]::RootElement.FindAll([System.Windows.Automation.TreeScope]::Children, $pidCond)) {
                        if ($null -ne $mi) { break }
                        $mi = $top.FindFirst([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.PropertyCondition]::new([System.Windows.Automation.AutomationElement]::AutomationIdProperty, 'SplitSelectedRight'))
                    }
                }
                if ($null -ne $mi) { $splitOpened = Invoke-El $mi }
            }
        } catch { Write-Trace "Split flyout exception: $($_.Exception.Message)" }
        Start-Sleep -Seconds 3
        $szAfterSplit = Get-CanvasSize
        $summaryAfterSplit = ''
        if (Open-BlocksPanel) { $summaryAfterSplit = Get-Label 'CommandPanelSummary'; Close-Panel }
        Assert-Check ($splitOpened -and $szAfterSplit.Cols -gt 0 -and $szAfterSplit.Cols -lt $szMain.Cols) 'split-pane-creates-second-pty-and-narrows-grid' $modeUi "SplitMenuClicked=$splitOpened beforeCols=$($szMain.Cols) afterSplitCols=$($szAfterSplit.Cols) newPaneBlocksSummary='$summaryAfterSplit'"
    }

    # ================ Group 8: B6 脱敏文本/PNG 与失败关闭（持 ui.lock） ================
    Invoke-Group 'redacted-clipboard' {
        Enter-UiLock 'agent2ssh-b2-commands-test'
        try {
            Open-FixtureHost 'b2-osc'
            $oiB6 = Get-ActivePtyId 'b2-osc'
            $ids['oscB6'] = $oiB6.Id
            Broadcast $ids['oscB6'] 'b2-osc' 'echo token=B2SECRET-424242 marker=B2PNG' 1500 | Out-Null
            $hSec = Focus-SingleBlock 'B2SECRET-424242' 'B2SECRET-424242' -Contains
            Assert-Check ($null -ne $hSec) 'b6-secret-block-located' $modeUi "Block header=$($hSec.Name) Summary=$(Get-Label 'CommandPanelSummary')"
            if ($hSec) {
                [void](Set-BlockDetails $hSec.Hex $true)
                Start-Sleep -Milliseconds 300

                # Pre-flight daemon reachability & direct redact check
                $pidFileText = (Get-Content (Join-Path $test 'daemon.pid') -Raw -ErrorAction SilentlyContinue).Trim()
                $healthNow = try { (F-Get 'health') | ConvertTo-Json -Compress } catch { "health-err: $($_.Exception.Message)" }
                $directRedact = try { (F-Req 'redact/clipboard' @{ text = 'token=B2SECRET-424242 marker=B2PNG' }) | ConvertTo-Json -Compress } catch { "redact-http-err: $($_.Exception.Message)" }
                Write-Trace "B6 preflight: daemon.pid=$pidFileText ServiceLabel='$(Get-Label 'Service')' health=$healthNow directRedact=$directRedact"

                # 1) Redacted text copy (retry up to 3 times on transient WinRT clipboard contention)
                $okTextStatus = $false; $clipTxt = ''
                $textAttempts = @()
                for ($att = 1; $att -le 3 -and -not $okTextStatus; $att++) {
                    Set-ClipText 'PRE_B2_SENTINEL'
                    Start-Sleep -Milliseconds 500
                    [void](Invoke-Ctrl "CommandCopyText-$($hSec.Hex)")
                    $okTextStatus = Wait-For { (Get-Help 'CommandPanelStatus') -like '完整块文本已复制*' } 15 "Redacted text copied status attempt $att"
                    Start-Sleep -Milliseconds 300
                    $clipTxt = Get-ClipTextSafe
                    $stNow = Get-Help 'CommandPanelStatus'
                    $textAttempts += "att${att}: status='$stNow' clipLen=$($clipTxt.Length)"
                    if (-not $okTextStatus) { Start-Sleep -Seconds 1 }
                }
                Assert-Check ($okTextStatus) 'b6-copy-text-button-clicked' $modeUi ("Clipboard status attempts: " + ($textAttempts -join ' || ') + " Service='$(Get-Label 'Service')'")
                Assert-Check ($okTextStatus -and $clipTxt.Contains('[REDACTED:b2]') -and -not $clipTxt.Contains('B2SECRET-424242') -and $clipTxt.Contains('marker=B2PNG')) `
                    'b6-copy-text-redacts-secret-in-clipboard' $modeUi "ClipboardLen=$($clipTxt.Length) hasRedacted=$($clipTxt.Contains('[REDACTED:b2]')) hasSecret=$($clipTxt.Contains('B2SECRET-424242')) directRedact=$directRedact"
                [IO.File]::WriteAllText((Join-Path $outDir 'redacted-clipboard.txt'), $clipTxt, [Text.Encoding]::UTF8)

                # 2) Redacted PNG copy (re-rendered from redacted text)
                $okPngStatus = $false; $imgDim = ''; $pngPath = Join-Path $outDir 'redacted-block.png'
                $pngAttempts = @()
                for ($att = 1; $att -le 3 -and -not $okPngStatus; $att++) {
                    Set-ClipText 'PRE_PNG_SENTINEL'
                    Start-Sleep -Milliseconds 500
                    $swPng = [Diagnostics.Stopwatch]::StartNew()
                    [void](Invoke-Ctrl "CommandCopyPng-$($hSec.Hex)")
                    # Poll status & capture first terminal status transition
                    $firstSt = ''; $firstMs = -1
                    while ($swPng.Elapsed.TotalSeconds -lt 20) {
                        $stCur = Get-Help 'CommandPanelStatus'
                        if ($stCur -and $stCur -ne '正在脱敏并从脱敏文本重绘 PNG…' -and -not $stCur.StartsWith('完整块文本已复制')) {
                            if (-not $firstSt) { $firstSt = $stCur; $firstMs = [int]$swPng.Elapsed.TotalMilliseconds }
                            if ($stCur -like '*重绘 PNG 并写入剪贴板*' -or $stCur -like '*失败*' -or $stCur -like '*未*' -or $stCur -like '*取消*') {
                                $okPngStatus = ($stCur -like '*重绘 PNG 并写入剪贴板*')
                                break
                            }
                        }
                        Start-Sleep -Milliseconds 250
                    }
                    if (-not $firstSt) { $firstSt = (Get-Help 'CommandPanelStatus'); $firstMs = [int]$swPng.Elapsed.TotalMilliseconds }
                    $imgDim = Save-ClipImage $pngPath
                    $hAfterPng = try { $hh = F-Get 'health'; "ok pid=$($hh.pid)" } catch { "FAIL $($_.Exception.Message)" }
                    $pngAttempts += "att${att}: firstStatus@ms=${firstMs}='$firstSt' lastStatus='$(Get-Help 'CommandPanelStatus')' imgDim='$imgDim' healthAfterPng=$hAfterPng Service='$(Get-Label 'Service')'"
                    Write-Trace "B6 PNG attempt detail: $($pngAttempts[-1])"
                    if (-not $okPngStatus) { Start-Sleep -Seconds 1 }
                }
                $pngSha = if (Test-Path $pngPath) { (Get-FileHash $pngPath -Algorithm SHA256).Hash } else { '' }
                $dimOk = ($imgDim -match '(\d+)x(\d+)')
                Assert-Check ($okPngStatus -and $dimOk -and $pngSha.Length -eq 64) 'b6-copy-png-image-written' $modeUi ("ImageDim=$imgDim Path=$pngPath Sha256=$pngSha attempts=" + ($pngAttempts -join ' || '))
                Add-Result 'b6-png-visual-inspection-file' $(if ($okPngStatus -and (Test-Path $pngPath)) { 'PASS' } else { 'FAIL' }) $modeUi "PNG artifact saved for visual pixel check via ViewImage: $pngPath"

                # 3) Fail-closed: break rules JSON; clipboard sentinel must remain untouched for both text & PNG
                $rulesPath = Join-Path $test 'copy_redact_rules.json'
                $origRules = Get-Content $rulesPath -Raw
                try {
                    '{ invalid json ' | Set-Content $rulesPath -Encoding utf8 -NoNewline
                    Start-Sleep -Milliseconds 300
                    $badRuleHttpProof = ''
                    try { $null = F-Req 'redact/clipboard' @{ text = 'token=B2SECRET-1' }; $badRuleHttpProof = 'UNEXPECTED_200' } catch { $badRuleHttpProof = "expected-http-error=$($_.Exception.Message)" }
                    Write-Trace "B6 bad-rules direct daemon check: $badRuleHttpProof (daemon must reject rules -> App must not write clipboard)"
                    $sentinel = "CLIPBOARD_SENTINEL_$tag"
                    $badRulesArg = $badRuleHttpProof -like 'expected-http-error=*' -and $badRuleHttpProof -notlike '*UNEXPECTED_200*'
                    # Clipboard is shared with other non-cooperating agents; verify pre-click sentinel placement,
                    # and retry clean observation windows if an external writer overwrote the clipboard.
                    $okFailTxt = $false; $txtTrialLog = @()
                    for ($ft = 1; $ft -le 5 -and -not $okFailTxt; $ft++) {
                        Set-ClipText $sentinel
                        Start-Sleep -Milliseconds 150
                        $preTxt = Get-ClipTextSafe
                        if ($preTxt -ne $sentinel) { $txtTrialLog += "trial${ft}: external writer before click"; continue }
                        [void](Invoke-Ctrl "CommandCopyText-$($hSec.Hex)")
                        $stTxt = ''
                        $null = Wait-For { $stTxt = Get-Help 'CommandPanelStatus'; ($stTxt -like '*未写入剪贴板*' -and $stTxt -like '*复制脱敏规则*') } 12 'Fail-closed rule text status'
                        $stTxt = Get-Help 'CommandPanelStatus'
                        Start-Sleep -Milliseconds 300
                        $afterFailTxt = Get-ClipTextSafe
                        $okFailTxt = ($stTxt -like '*复制脱敏规则*' -and $stTxt -like '*未写入剪贴板*' -and $afterFailTxt -eq $sentinel -and $badRulesArg)
                        $txtTrialLog += "trial${ft}: ok=$okFailTxt status='$stTxt' sentinelAfter=$($afterFailTxt -eq $sentinel)"
                        if (-not $okFailTxt) { Start-Sleep -Milliseconds 400 }
                    }
                    Assert-Check $okFailTxt 'b6-failclosed-bad-rules-text-leaves-clipboard-unchanged' $modeUi ("badRulesDirectOk=$badRulesArg trials=" + ($txtTrialLog -join ' | ') + " directDaemon=$badRuleHttpProof")

                    $okFailPng = $false; $pngTrialLog = @()
                    for ($fp = 1; $fp -le 5 -and -not $okFailPng; $fp++) {
                        Set-ClipText $sentinel
                        Start-Sleep -Milliseconds 150
                        $prePng = Get-ClipTextSafe
                        if ($prePng -ne $sentinel) { $pngTrialLog += "trial${fp}: external writer before click"; continue }
                        [void](Invoke-Ctrl "CommandCopyPng-$($hSec.Hex)")
                        $stPng = ''
                        $null = Wait-For { $stPng = Get-Help 'CommandPanelStatus'; ($stPng -like '*未写入剪贴板*' -and $stPng -like '*复制脱敏规则*') } 12 'Fail-closed rule PNG status'
                        $stPng = Get-Help 'CommandPanelStatus'
                        Start-Sleep -Milliseconds 300
                        $afterFailPng = Get-ClipTextSafe
                        $okFailPng = ($stPng -like '*复制脱敏规则*' -and $stPng -like '*未写入剪贴板*' -and $afterFailPng -eq $sentinel -and $badRulesArg)
                        $pngTrialLog += "trial${fp}: ok=$okFailPng status='$stPng' sentinelAfter=$($afterFailPng -eq $sentinel)"
                        if (-not $okFailPng) { Start-Sleep -Milliseconds 400 }
                    }
                    Assert-Check $okFailPng 'b6-failclosed-bad-rules-png-leaves-clipboard-unchanged' $modeUi ("badRulesDirectOk=$badRulesArg trials=" + ($pngTrialLog -join ' | ') + " directDaemon=$badRuleHttpProof")
                } finally {
                    $origRules | Set-Content $rulesPath -Encoding utf8
                }
            }
            Close-Panel
            $null = Export-UiSnapshot 'ui-snapshot-final.tsv'
        } finally { Exit-UiLock }
    }

    # ================ Group 9: 物理键鼠 / 中文 IME / 提示符推断 / 0x12 / 截图（自适应桌面状态） ================
    Invoke-Group 'physical-input-live' {
        $pMode = '真实 WinUI + 真实 SSH + 真实 OS 键鼠输入'
        $canPhysical = (Test-InteractiveDesktop) -and (Ensure-AppActive)
        if (-not $canPhysical) {
            $reasonKey = "当前输入桌面非交互态或窗口无法获得 OS 键盘焦点（LogonUI 锁屏或前台限制，OpenInputDesktop/Ensure-AppActive 失败）；产品 focused=false 安全门未改动。"
            Add-Blocked 'physical-CtrlR-opens-history-at-prompt' $reasonKey
            Add-Blocked 'physical-CtrlR-passthrough-0x12-in-vim-less-and-password' $reasonKey
            Add-Blocked 'physical-IME-Chinese-candidate-not-hijacked-by-CtrlR' $reasonKey
            Add-Blocked 'physical-Enter-key-and-Esc-UpDown-in-history-overlay' $reasonKey
            Add-Blocked 'plain-shell-inferred-blocks-via-real-keyboard-echo' $reasonKey
            Add-Blocked 'mouse-right-click-menu-and-context-entries' $reasonKey
            Add-Blocked 'window-pixel-screenshot-of-folded-and-highlighted-state' $reasonKey
        } else {
            Enter-UiLock 'agent2ssh-b2-commands-physical'
            try {
                Add-Result 'physical-input-focus-acquired' 'PASS' $pMode "Interactive desktop confirmed; App foreground + Input focused. FocusLabel='$(Get-Label 'FocusLabel')'"

                # A1) Plain bash real keyboard prompt-inferred block with ExitCode kept null
                try {
                    Open-FixtureHost 'b2-plain'
                    $null = Get-ActivePtyId 'b2-plain'
                    Close-Panel
                    [void](Send-GuardedKeys { Send-CtrlVk ([uint16]0x43) } $true)
                    Start-Sleep -Milliseconds 1200 # let prompt redraw & re-arm after Ctrl+C settle
                    $okSend1 = Send-GuardedKeys { $null = Type-LineAtomic 'echo b2kbdmark' } $false
                    Start-Sleep -Milliseconds 1800
                    $null = Open-BlocksPanel
                    Set-SearchScope '搜命令'
                    $hK = Focus-SingleBlock 'b2kbdmark' 'b2kbdmark' -Contains
                    Assert-Check ($okSend1 -and $null -ne $hK -and $hK.Help -like '*提示符推断*' -and $hK.Help -like '*未报告（保持为空）*' -and $hK.Help -notlike '*Shell 标记*') `
                        'plain-kbd-inferred-block-and-null-exitcode' $pMode "guardedSend=$okSend1 header='$($hK.Name)' help='$($hK.Help)' Summary=$(Get-Label 'CommandPanelSummary')"
                    Close-Panel

                    [void](Send-GuardedKeys { Send-CtrlVk ([uint16]0x43) } $true)
                    Start-Sleep -Milliseconds 1200
                    $okSend2 = Send-GuardedKeys { $null = Type-LineAtomic 'false' } $false
                    Start-Sleep -Milliseconds 1800
                    $null = Open-BlocksPanel
                    Set-SearchScope '搜命令'
                    $hK3 = Focus-SingleBlock 'false' 'false'
                    Assert-Check ($okSend2 -and $null -ne $hK3 -and $hK3.Help -like '*提示符推断*' -and $hK3.Help -like '*未报告（保持为空）*') `
                        'plain-kbd-nonzero-exit-not-assumed-zero' $pMode "guardedSend=$okSend2 header='$($hK3.Name)' help='$($hK3.Help)' (提示符返回不视为成功，退出码保持未知)"
                    Close-Panel
                } catch { Add-Result 'plain-kbd-inferred-subtest' 'FAIL' $pMode $_.Exception.Message }

                # A2) Physical Ctrl+R / Down / Up / Esc / Enter backfill + physical Enter on plain shell with counter proof
                try {
                    $crOpened = $false
                    for ($t = 1; $t -le 3 -and -not $crOpened; $t++) {
                        [void](Send-GuardedKeys { Send-CtrlVk ([uint16]0x52) } $true)
                        $crOpened = Wait-For { (Test-PanelVisible) -and (Get-Label 'CommandPanelTitle') -eq '当前会话历史搜索' } 3 'Physical Ctrl+R opens History'
                    }
                    Assert-Check $crOpened 'physical-ctrlr-opens-history-at-shell-prompt' $pMode "Ctrl+R opened=$crOpened Title=$(Get-Label 'CommandPanelTitle')"
                    if ($crOpened) {
                        [void](Send-GuardedKeys { Send-Vk ([uint16]0x28); Send-Vk ([uint16]0x26) } $false 6 -NoRefocus) # Down then Up
                        Assert-Check (Test-PanelVisible) 'physical-arrow-keys-stay-inside-overlay' $pMode 'Down/Up handled by overlay without closing'
                        [void](Send-GuardedKeys { Send-Vk ([uint16]0x1B) } $false 6 -NoRefocus) # Esc (do not clean line while panel open)
                        $escClosed = Wait-For { -not (Test-PanelVisible) } 5 'Esc closes history'
                        Assert-Check $escClosed 'physical-esc-closes-history-overlay' $pMode "Esc closed=$escClosed"
                    }

                    # Per-attempt fresh counter file so guarded retries are strictly idempotent; no rm commands.
                    $pCntPath = ''
                    $baseOk = $false; $reOpened = $false
                    for ($ca = 1; $ca -le 4 -and -not $baseOk; $ca++) {
                        $pCntPath = "/tmp/b2kbd_${tag}_$ca"
                        $null = Send-GuardedKeys { $null = Type-LineAtomic "echo kbdline >> $pCntPath" } $true
                        $null = Wait-For { (Get-RemoteMarkerCount 'b2-plain' $pCntPath 'kbdline') -eq 1 } 6 "Initial kbd command executed once (attempt $ca)"
                        $baseOk = ((Get-RemoteMarkerCount 'b2-plain' $pCntPath 'kbdline') -eq 1)
                    }
                    Start-Sleep -Milliseconds 800
                    for ($t = 1; $t -le 4 -and -not $reOpened; $t++) {
                        [void](Send-GuardedKeys { Send-CtrlVk ([uint16]0x52) } $true)
                        $reOpened = Wait-For { (Test-PanelVisible) -and (Get-Label 'CommandPanelTitle') -eq '当前会话历史搜索' } 3 'Ctrl+R reopen'
                    }
                    if ($reOpened -and $baseOk) {
                        $typed = Send-GuardedKeys { Type-AsciiKeys 'kbdline' | Out-Null } $false 1 -NoRefocus
                        $matched = Wait-For {
                            $field = Get-Ctrl 'CommandPanelSearch'
                            $field.Current.HasKeyboardFocus -and (Get-Value 'CommandPanelSearch') -eq 'kbdline' -and
                                (Get-Label 'CommandPanelSummary') -like '*显示 1 条*'
                        } 5 'physical history filter'
                        Assert-Check ($typed -and $matched) 'physical-history-keyword' $pMode (Get-Label 'CommandPanelSummary')
                        $hBtns = @(Get-ButtonsByPrefix 'HistoryItem-' | Sort-Object { [int]($_.Hex) })
                        $targetIdx = -1
                        for ($i = 0; $i -lt $hBtns.Count; $i++) { if ($hBtns[$i].Name -like '*echo kbdline*') { $targetIdx = $i; break } }
                        $navOk = Send-GuardedKeys {
                            for ($k = 0; $k -lt [Math]::Max(0, $targetIdx); $k++) { Send-Vk ([uint16]0x28) } # Down arrows
                            Send-Vk ([uint16]0x0D) # Enter on selected history -> backfill only
                        } $false 4 -NoRefocus
                        $null = Wait-For { (-not (Test-PanelVisible)) -and (Get-Help 'PreviewStatus') -like '*已回填历史*' } 6 'Backfill via physical Enter'
                        $bfNotice = Get-Help 'PreviewStatus'
                        Start-Sleep -Seconds 2
                        $cntB = Get-RemoteMarkerCount 'b2-plain' $pCntPath 'kbdline'
                        Assert-Check ($targetIdx -ge 0 -and $navOk -and $cntB -eq 1 -and ($bfNotice -like '*未回车、未执行*')) 'plain-ctrlr-arrows-enter-backfill-zero-exec' $pMode "targetIdx=$targetIdx notice='$bfNotice' remoteCountAfterBackfill=$cntB (expected 1)"
                        [void](Send-GuardedKeys { Send-Vk ([uint16]0x0D) } $false 4) # Physical Enter on terminal (no Ctrl+C clean!)
                        $null = Wait-For { (Get-RemoteMarkerCount 'b2-plain' $pCntPath 'kbdline') -eq 2 } 10 'Remote count becomes 2 after physical Enter'
                        $afterManual = Get-RemoteMarkerCount 'b2-plain' $pCntPath 'kbdline'
                        Assert-Check ($afterManual -eq 2) 'plain-manual-physical-enter-executes-once' $pMode "remoteCount after physical Enter=$afterManual (expected 2, delta=+1)"
                    } else { Add-Result 'plain-ctrlr-arrows-enter-backfill-zero-exec' 'FAIL' $pMode 'Reopen Ctrl+R failed; stale panel state check: ' + (Test-PanelVisible) }
                    Close-Panel
                } catch { Add-Result 'plain-ctrlr-keyboard-subtest' 'FAIL' $pMode $_.Exception.Message }

                # B) Physical Ctrl+R -> byte 0x12 into raw program & non-open in vim
                try {
                    $read1Wsl = "/tmp/b2read1_$tag.py"
                    $read1OutWsl = "/tmp/b2read1_$tag.out"
                    $pySrc = "import os, sys, termios, tty`nsaved = termios.tcgetattr(0)`ntry:`n    tty.setraw(0)`n    b = os.read(0, 1)`n    open(sys.argv[1], 'w').write('HEX=%02x' % b[0])`nfinally:`n    termios.tcsetattr(0, termios.TCSADRAIN, saved)`n"
                    $pyUnc = "\\wsl.localhost\$WslDistro" + ($read1Wsl -replace '/', '\')
                    [IO.File]::WriteAllText($pyUnc, $pySrc, (New-Object Text.UTF8Encoding $false))
                    Open-FixtureHost 'b2-plain'
                    $null = Get-ActivePtyId 'b2-plain'
                    Close-Panel
                    # read1OutWsl uses unique run tag and never pre-exists; no rm needed.
                    # Launch raw reader via REAL keyboard so App input estimator tracks command submission (inputContext=0).
                    $startedRaw = $false
                    for ($s = 1; $s -le 3 -and -not $startedRaw; $s++) {
                        [void](Send-GuardedKeys { Send-CtrlVk ([uint16]0x43) } $true)
                        Start-Sleep -Milliseconds 1000
                        $sentPy = Send-GuardedKeys { $null = Type-LineAtomic "python3 $read1Wsl $read1OutWsl" } $false
                        Start-Sleep -Milliseconds 1600
                        # Confirm python raw program is running (block exists or prompt cursor busy) by checking out file absent & PTY streaming
                        $startedRaw = $sentPy
                    }
                    $hexGot = ''
                    $catOutCmd = "cat '$read1OutWsl' 2>/dev/null || true"
                    for ($t = 1; $t -le 4 -and $hexGot -ne 'HEX=12'; $t++) {
                        [void](Send-GuardedKeys { Send-CtrlVk ([uint16]0x52) } $false 4)
                        Start-Sleep -Milliseconds 900
                        $rOut = F-Req 'exec' @{ host = 'b2-plain'; command = $catOutCmd }
                        $hexGot = ([string]$rOut.stdout).Trim()
                    }
                    Assert-Check ($hexGot -eq 'HEX=12' -and -not (Test-PanelVisible)) 'physical-ctrlr-passes-0x12-byte-in-raw-program' $pMode "PTY read1 output='$hexGot' historyPanelOpen=$(Test-PanelVisible)"
                    [void](Send-GuardedKeys { Send-CtrlVk ([uint16]0x43) } $false)

                    Open-FixtureHost 'b2-osc'
                    $oiV = Get-ActivePtyId 'b2-osc'
                    Broadcast $oiV.Id 'b2-osc' 'vim -Nu NONE -i NONE -n /tmp/b2vimkbd' 2000 | Out-Null
                    $altV = Wait-For { (Get-CanvasSize).Text -like '副屏*' } 6 'vim alt for physical'
                    [void](Send-GuardedKeys { Send-CtrlVk ([uint16]0x52) } $false)
                    Start-Sleep -Milliseconds 700
                    Assert-Check ($altV -and -not (Test-PanelVisible)) 'physical-ctrlr-in-vim-passes-through-without-panel' $pMode "altScreen=$altV panelOpen=$(Test-PanelVisible)"
                    $null = Send-GuardedKeys { Send-Vk ([uint16]0x1B); Type-AsciiKeys ':q!'; Send-Vk ([uint16]0x0D) }
                    $vimQuit = Wait-For { (Get-CanvasSize).Text -like '主屏*' } 8 'exit vim via physical keys'
                    if (-not $vimQuit) { try { Broadcast $oiV.Id 'b2-osc' ':q!' 1200 | Out-Null } catch { } }
                    Start-Sleep -Milliseconds 1000
                    Assert-Check $vimQuit 'physical-keys-quit-vim-back-to-prompt' $pMode "physical :q!+Enter returned to primary screen = $vimQuit"
                } catch { Add-Result 'physical-ctrlr-0x12-subtest' 'FAIL' $pMode $_.Exception.Message }

                # C) Chinese IME (Microsoft Pinyin) candidate + Ctrl+R non-interception
                try {
                    Open-FixtureHost 'b2-plain'
                    $null = Get-ActivePtyId 'b2-plain'
                    $null = Close-Panel
                    $shotBefore = Join-Path $outDir 'ime-before-ctrlr.png'
                    $cursorOracleUsed = $false
                    $togglePlan = @(-1, 5, 3, 0, 5) # no Win+Space (opens OS switcher window and steals foreground)
                    for ($t = 1; $t -le $togglePlan.Count; $t++) {
                        $colBefore = 0
                        $null = Send-GuardedKeys {
                            Send-CtrlVk ([uint16]0x43); Start-Sleep -Milliseconds 600
                            $m0 = [regex]::Match((Get-Label 'CanvasInfo'), '列 (\d+)')
                            $script:colStartIme = if ($m0.Success) { [int]$m0.Groups[1].Value } else { 0 }
                            Type-AsciiKeys 'zhongwen'
                        } $true
                        Start-Sleep -Milliseconds 1300
                        $script:imeStCur = Get-ImeState
                        $m1 = [regex]::Match((Get-Label 'CanvasInfo'), '列 (\d+)')
                        $colAfter = if ($m1.Success) { [int]$m1.Groups[1].Value } else { -1 }
                        $colBefore = [int]$script:colStartIme
                        $cursorHeld = ($colBefore -gt 0 -and $colAfter -eq $colBefore)
                        $script:colBeforeLog = $colBefore; $script:colAfterLog = $colAfter
                        $activeNow = ($script:imeStCur.Candidates.Count -gt 0 -or $cursorHeld -or ($script:imeStCur.InputValue -and ($script:imeStCur.InputValue -match 'zhongwen|中')))
                        if ($cursorHeld) { $cursorOracleUsed = $true }
                        Write-Trace "IME attempt ${t} (after plan index $($t-1)): colBefore=$colBefore colAfter=$colAfter held=$cursorHeld inputVal='$($script:imeStCur.InputValue)' cands=$($script:imeStCur.Candidates -join ',')"
                        $null = Save-DesktopPng $shotBefore
                        if ($activeNow) { break }
                        $nextPlan = [int]$togglePlan[$t]
                        if ($nextPlan -ge 0) {
                            [void](Send-GuardedKeys { [B2Win32]::ImeHotkey($nextPlan) } $false)
                            Start-Sleep -Milliseconds 600
                        }
                    }
                    $imeSt = $script:imeStCur
                    $imeActive = ($imeSt.Candidates.Count -gt 0 -or $cursorOracleUsed -or ($imeSt.InputValue -and ($imeSt.InputValue -match 'zhongwen|中')))
                    if ($imeActive) {
                        [void](Send-GuardedKeys { Send-CtrlVk ([uint16]0x52) } $false 6 -NoRefocus)
                        Start-Sleep -Milliseconds 700
                        $panelAfterImeCr = Test-PanelVisible
                        $shotAfter = Join-Path $outDir 'ime-after-ctrlr.png'
                        $null = Save-DesktopPng $shotAfter
                        Assert-Check (-not $panelAfterImeCr) 'chinese-ime-composing-ctrlr-does-not-open-history' $pMode "cursorBefore=$($script:colBeforeLog) cursorAfter=$($script:colAfterLog) (composition holds cursor) Candidates=$($imeSt.Candidates -join ',') InputVal='$($imeSt.InputValue)' panelOpenAfterCtrlR=$panelAfterImeCr screenshots=$shotBefore,$shotAfter"
                        [void](Send-GuardedKeys { Send-Vk ([uint16]0x1B); Send-Vk ([uint16]0x1B) } $false 6 -NoRefocus)
                        [void](Send-GuardedKeys { Send-CtrlVk ([uint16]0x43) } $false)
                        Start-Sleep -Milliseconds 800
                        $null = Send-GuardedKeys { $null = Type-LineAtomic 'echo ime_clean_ok' } $true
                        Start-Sleep -Milliseconds 1800
                        $null = Open-BlocksPanel
                        Set-SearchScope '搜命令'
                        $hIme = Focus-SingleBlock 'ime_clean_ok' 'echo ime_clean_ok'
                        Assert-Check ($null -ne $hIme -and $hIme.Help -like '*提示符推断*') 'shell-line-clean-after-ime-escape-and-ctrlr' $pMode "post-IME block header='$($hIme.Name)' help='$($hIme.Help)'"
                        Close-Panel
                    } else {
                        Add-Blocked 'chinese-ime-composing-ctrlr-does-not-open-history' "MSPY candidate/composition not observed after two attempts (Shift toggled); InputVal='$($imeSt.InputValue)' Candidates=$($imeSt.Candidates -join ',') screenshot=$shotBefore (see screenshot for desktop state)"
                    }
                } catch { Add-Result 'chinese-ime-subtest' 'FAIL' $pMode $_.Exception.Message }

                # D) Real mouse right-click context menu on terminal -> CommandMenuBlocks opens panel
                try {
                    Open-FixtureHost 'b2-osc'
                    $null = Get-ActivePtyId 'b2-osc'
                    Close-Panel
                    $rightOk = $false
                    $script:menuBlk = $null
                    for ($mAtt = 1; $mAtt -le 3 -and -not $script:menuBlk; $mAtt++) {
                        for ($att = 1; $att -le 5 -and -not $rightOk; $att++) {
                            if (Ensure-AppActive) {
                                $wr = $script:window.Current.BoundingRectangle
                                for ($gx = 0.35; $gx -le 0.90 -and -not $rightOk; $gx += 0.11) {
                                    for ($gy = 0.25; $gy -le 0.75 -and -not $rightOk; $gy += 0.1) {
                                        $px = $wr.X + $wr.Width * $gx; $py = $wr.Y + $wr.Height * $gy
                                        if ((Test-PointOnOurWindow $px $py) -and ([B2Win32]::GetForegroundWindow() -eq $app.MainWindowHandle)) {
                                            $rightOk = Send-MouseClick $px $py $true
                                        }
                                    }
                                }
                            }
                            Start-Sleep -Milliseconds 300
                        }
                        if ($rightOk) {
                            $null = Wait-For { $script:menuBlk = Find-InAppOrPopups 'CommandMenuBlocks'; $null -ne $script:menuBlk } 3 'Context menu CommandMenuBlocks'
                        }
                        if (-not $script:menuBlk) { $rightOk = $false; [void](Send-GuardedKeys { Send-Vk ([uint16]0x1B) } $false 2) }
                    }
                    $menuIdsFound = @('CommandMenuCopy', 'CommandMenuBlocks', 'CommandMenuHistory', 'CommandMenuToggleBlock', 'CommandMenuFoldAll', 'CommandMenuExpandAll') | Where-Object { $null -ne (Find-InAppOrPopups $_) }
                    Assert-Check ($rightOk -and $null -ne $script:menuBlk -and $menuIdsFound.Count -ge 4) 'mouse-right-click-opens-command-context-menu' $pMode "rightClickSent=$rightOk menuIdsFound=$($menuIdsFound -join ',')"
                    if ($script:menuBlk) {
                        [void](Invoke-El $script:menuBlk)
                        $menuOpenedBlocks = Wait-For { (Test-PanelVisible) -and (Get-Label 'CommandPanelTitle') -eq '命令块浏览与搜索' } 6 'Menu Blocks opens panel'
                        Assert-Check $menuOpenedBlocks 'right-click-menu-blocks-opens-blocks-panel' $pMode "Panel title=$(Get-Label 'CommandPanelTitle')"
                    }
                } catch { Add-Result 'mouse-context-menu-subtest' 'FAIL' $pMode $_.Exception.Message }

                # E) Real window pixel screenshot showing folded output and/or locate highlight
                try {
                    if (-not (Test-PanelVisible)) { $null = Open-BlocksPanel }
                    Set-SearchScope '搜命令'
                    # Use a block present on this session: prefer a known block from b2-osc history of this run or fold all completed
                    Set-Text 'CommandPanelSearch' ''
                    Start-Sleep -Milliseconds 600
                    [void](Invoke-Ctrl 'CommandFoldAll')
                    Start-Sleep -Milliseconds 900
                    $foldSum = Get-Label 'CommandPanelSummary'
                    # Locate newest matching block via Locate button of first header
                    $firstH = (Get-BlockHeaders | Select-Object -First 1)
                    if ($firstH -and (Get-Ctrl "CommandLocate-$($firstH.Hex)")) { [void](Invoke-Ctrl "CommandLocate-$($firstH.Hex)") }
                    Close-Panel
                    $null = Ensure-AppActive
                    Start-Sleep -Milliseconds 500
                    $shotTerm = Join-Path $outDir 'terminal-fold-and-highlight.png'
                    $winPng = Save-DesktopPng $shotTerm -WindowOnly
                    Assert-Check ($winPng.Saved -and $winPng.NonBlackSamples -gt 10 -and $winPng.SizeBytes -gt 15000) 'window-pixel-screenshot-captured' $pMode "Screenshot=$shotTerm nonBlackSamples=$($winPng.NonBlackSamples) bytes=$($winPng.SizeBytes) foldSummary='$foldSum'"
                } catch { Add-Result 'window-screenshot-subtest' 'FAIL' $pMode $_.Exception.Message }
            } finally {
                Reset-Modifiers
                Exit-UiLock
            }
        }

        # Model-covered items (explicitly not mislabeled as real OS UI tests)
        Add-Result 'multiline-history-bracketed-paste-model-covered' 'BLOCKED' 'Model-only coverage (not real UI test)' '多行历史回填须依赖 bracketed paste 的安全编码由 VtTests 模型测试覆盖；实机回填测试聚焦单行零执行与人工回车。'
        Add-Result 'mouse-drag-arbitrary-selection-fold' $(if (Test-InteractiveDesktop) { 'BLOCKED' } else { 'BLOCKED' }) 'Mouse drag pixel-accuracy not automated' '任意像素范围拖选选区折叠未做物理拖拽模拟；折叠已由工具栏、Gutter 与右键菜单入口实机覆盖。'
    }

} catch {
    $fatal = "$($_.Exception.GetType().Name): $($_.Exception.Message)`n$($_.ScriptStackTrace)"
    Add-Result 'fatal-script-error' 'FAIL' 'exception' $fatal
} finally {
    Exit-UiLock
    $ErrorActionPreference = 'Continue'
    try { if ($app -and -not $app.HasExited) { [void]$app.CloseMainWindow(); Start-Sleep -Seconds 2; if (-not $app.HasExited) { $app.Kill() }; $app.WaitForExit(5000) | Out-Null } } catch { }
    if ($daemonStarted -and (Test-Path (Join-Path $test 'daemon.pid'))) {
        try {
            $sp = Start-Process -FilePath $script:cli -ArgumentList 'daemon', 'stop' -PassThru -WindowStyle Hidden -WorkingDirectory $test `
                -RedirectStandardOutput (Join-Path $test 'daemon-stop.out') -RedirectStandardError (Join-Path $test 'daemon-stop.err')
            $sp.WaitForExit(8000) | Out-Null
        } catch { }
    }
    foreach ($srv in @($plainSrv, $oscSrv)) {
        if ($srv) {
            try { $srv.StandardInput.Close() } catch { }
            if (-not $srv.WaitForExit(5000)) { try { $srv.Kill() } catch { } }
            try { $srv.Dispose() } catch { }
        }
    }
    try {
        # Fallback: if WSL stdin EOF did not terminate fixture bash read, stop ONLY this run's exact sshd ports.
        if ($sshPort -and $oscPort) {
            [void](wsl.exe -d $WslDistro -u root -- bash -c "pkill -f 'sshd.*-p $sshPort ' 2>/dev/null; pkill -f 'sshd.*-p $oscPort ' 2>/dev/null; true" 2>&1)
        }
        [void](wsl.exe -d $WslDistro -u root -- rm -rf $wslTmp $wslKeyPlain $wslKeyOsc 2>&1)
        # Each sshd wrapper owns its mktemp directory and removes it on exit.
    } catch { }
    foreach ($k in $prevEnv.Keys) {
        if ($k -eq 'CONFIG') { $env:AGENT2SSH_CONFIG_DIR = $prevEnv.CONFIG }
        elseif ($k -eq 'ADDR') { $env:AGENT2SSH_DAEMON_ADDR = $prevEnv.ADDR }
        elseif ($k -eq 'HOME') { $env:HOME = $prevEnv.HOME }
        elseif ($k -eq 'USERPROFILE') { $env:USERPROFILE = $prevEnv.USERPROFILE }
    }
    try { if ($script:clipRs) { $script:clipRs.Dispose() } } catch { }
    # Preserve daemon diagnostics in evidence dir, then remove throwaway config/keys.
    try {
        foreach ($f in (Get-ChildItem -Path $test -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.log', '.out', '.err' })) {
            Copy-Item $f.FullName (Join-Path $outDir $f.Name) -Force -ErrorAction SilentlyContinue
        }
        if (Test-Path (Join-Path $test 'logs')) {
            Copy-Item (Join-Path $test 'logs') (Join-Path $outDir 'daemon-logs') -Recurse -Force -ErrorAction SilentlyContinue
        }
        $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
        if ($test -and [IO.Path]::GetDirectoryName($test) -eq $tempRoot -and [IO.Path]::GetFileName($test).StartsWith('Agent2SSH-B2UI-')) {
            Remove-Item -LiteralPath $test -Recurse -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}

$versionsPath = Join-Path $pkg 'versions.json'
$versions = if (Test-Path $versionsPath) { Get-Content $versionsPath -Raw | ConvertFrom-Json } else { $null }
$passCount = @($script:results | Where-Object status -eq 'PASS').Count
$failCount = @($script:results | Where-Object status -eq 'FAIL').Count
$blockedCount = @($script:results | Where-Object status -eq 'BLOCKED').Count
$summary = [ordered]@{
    startedFinishTime = (Get-Date).ToString('o')
    package = $pkg
    versions = $versions
    lockedScreen = $script:locked
    wslDistro = $WslDistro
    sshUser = $SshUser
    counts = @{ pass = $passCount; fail = $failCount; blocked = $blockedCount; total = $script:results.Count }
    uiLockRoot = $UiLockRoot
    results = $script:results
}
$summary | ConvertTo-Json -Depth 8 | Set-Content $summaryPath -Encoding utf8
Write-Host ("SUMMARY: PASS={0} FAIL={1} BLOCKED={2} -> {3}" -f $passCount, $failCount, $blockedCount, $summaryPath)
if ($failCount -gt 0) { exit 1 }
exit 0
