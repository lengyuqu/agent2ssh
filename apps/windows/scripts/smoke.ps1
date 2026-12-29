#requires -Version 7.3
# Requires an interactive Windows desktop. Exercise only windows started here.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$Package)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
$source = (Resolve-Path -LiteralPath $Package).Path
$manifest = Get-Content -LiteralPath "$source/versions.json" -Raw | ConvertFrom-Json
$work = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-W0-').FullName
$copy = Join-Path $work '独立目录 Windows 11'
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
$listener.Start()
try { $fixtureDaemonPort = ([Net.IPEndPoint]$listener.LocalEndpoint).Port } finally { $listener.Stop() }

function Find-Control($Window, [string]$Id) {
    $condition = [System.Windows.Automation.PropertyCondition]::new(
        [System.Windows.Automation.AutomationElement]::AutomationIdProperty, $Id)
    $Window.FindFirst([System.Windows.Automation.TreeScope]::Descendants, $condition)
}

function Start-OfflinePreview($Process) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt 20) {
        $Process.Refresh()
        if ($Process.HasExited) { throw "Early exit: $($Process.ExitCode)" }
        if ($Process.MainWindowHandle -ne [IntPtr]::Zero) {
            $window = [System.Windows.Automation.AutomationElement]::FromHandle($Process.MainWindowHandle)
            $menu = Find-Control $window 'TopMenuTerminal'
            if ($menu -and (Find-Control $window 'WorkspaceWelcomeTitle')) {
                if (Find-Control $window 'OfflineDemoLabel') { throw 'Offline demo was opened at startup' }
                $menu.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                $item = $null
                for ($i = 0; $i -lt 35 -and !$item; $i++) {
                    Start-Sleep -Milliseconds 100
                    $item = Find-Control $window 'OpenOfflineDemo'
                }
                if (!$item) { throw 'Offline demo menu item unavailable' }
                $item.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                return
            }
        }
        Start-Sleep -Milliseconds 120
    }
    throw 'Timed out waiting for the workspace'
}

function Wait-Preview($Process, [int]$Count, [switch]$MissingLibrary) {
    $timer = [Diagnostics.Stopwatch]::StartNew()
    while ($timer.Elapsed.TotalSeconds -lt 20) {
        $Process.Refresh()
        if ($Process.HasExited) { throw "Early exit: $($Process.ExitCode)" }
        if ($Process.MainWindowHandle -ne [IntPtr]::Zero) {
            $window = [System.Windows.Automation.AutomationElement]::FromHandle($Process.MainWindowHandle)
            $status = (Find-Control $window 'PreviewStatus').Current.Name
            if ($status -eq '预览失败') {
                $reason = (Find-Control $window 'Error').Current.Name
                if ($MissingLibrary -and $reason -like '缺少终端库*ghostty-vt.dll') { return $window }
                throw $reason
            }
            if ($status -eq "Ghostty VT 1.1.0   ·   回读成功   #$Count") {
                if ($MissingLibrary) { throw 'Unexpected success without app-local Ghostty' }
                return $window
            }
        }
        Start-Sleep -Milliseconds 120
    }
    throw "Timed out waiting for preview $Count (last status: $status)"
}

function New-IsolatedProcess([string]$Name) {
    $info = [Diagnostics.ProcessStartInfo]::new((Join-Path $copy $Name))
    $info.WorkingDirectory = $work
    $info.UseShellExecute = $false
    $info.Environment['PATH'] = "$env:WINDIR\System32;$env:WINDIR"
    $info.Environment['AGENT2SSH_CONFIG_DIR'] = Join-Path $work 'profile'
    $info.Environment['AGENT2SSH_LAYOUT_DIR'] = Join-Path $work 'layout'
    $info.Environment['AGENT2SSH_DAEMON_ADDR'] = "127.0.0.1:$fixtureDaemonPort"
    foreach ($key in @($info.Environment.Keys)) {
        if ($key -like 'DOTNET_*' -or $key -like 'NUGET_*') { [void]$info.Environment.Remove($key) }
    }
    return $info
}

try {
    Copy-Item -LiteralPath $source -Destination $copy -Recurse
    if ((Get-FileHash -LiteralPath "$copy/ghostty-vt.dll").Hash -ne $manifest.ghosttyDllSha256) {
        throw 'Ghostty DLL differs from versions.json'
    }

    foreach ($name in 'cli','daemon','mcp') {
        $tool = if ($name -eq 'cli') { 'agent2ssh' } else { "agent2ssh-$name" }
        $info = New-IsolatedProcess "tools/$tool.exe"
        $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true
        $info.ArgumentList.Add('--version')
        $helper = [Diagnostics.Process]::Start($info)
        try {
            if (!$helper.WaitForExit(10000)) { $helper.Kill(); throw "$tool timed out" }
            $version = $helper.StandardOutput.ReadToEnd().Trim()
            if ($helper.ExitCode -ne 0 -or $version -ne $manifest.$name) { throw "$tool version mismatch" }
            Write-Host $version
        } finally { $helper.Dispose() }
    }

    foreach ($round in 1..3) {
        $missing = $round -eq 3
        if ($missing) {
            Rename-Item -LiteralPath "$copy/ghostty-vt.dll" -NewName 'ghostty-vt.dll.disabled'
        }
        $app = [Diagnostics.Process]::Start((New-IsolatedProcess 'Agent2SSHNative.exe'))
        try {
            Start-OfflinePreview $app
            $window = Wait-Preview $app 1 -MissingLibrary:$missing
            if (!(Find-Control $window 'OfflineDemoLabel')) { throw 'Offline preview badge unavailable' }
            if (!$missing) {
                foreach ($file in 'ghostty-vt.dll','coreclr.dll','Microsoft.UI.Xaml.dll','Microsoft.Graphics.Canvas.dll') {
                    $module = $app.Modules | Where-Object ModuleName -EQ $file
                    if ($module.FileName -ne (Join-Path $copy $file)) {
                        throw "Expected app-local $file, found $($module.FileName)"
                    }
                    Write-Host $module.FileName
                }
                $button = Find-Control $window 'Reload'
                $button.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern).Invoke()
                $window = Wait-Preview $app 2
            }
            Write-Host "Run $round / PID $($app.Id) / $((Find-Control $window 'PreviewStatus').Current.Name)"
            if (!$app.CloseMainWindow() -or !$app.WaitForExit(10000) -or $app.ExitCode -ne 0) {
                throw "Window did not close normally (PID $($app.Id))"
            }
        }
        finally {
            if (!$app.HasExited) { $app.Kill(); $app.WaitForExit() }
            $app.Dispose()
        }
    }
    Write-Host 'PASS: two independent launches, VT recreation, missing DLL diagnostic and normal exits'
}
finally {
    # The app can start a daemon on first launch. Stop only the daemon tied to
    # this fixture's own port and config before removing its executable.
    if (Test-Path -LiteralPath "$copy/tools/agent2ssh.exe") {
        try {
            $stopInfo = New-IsolatedProcess 'tools/agent2ssh.exe'
            $stopInfo.CreateNoWindow = $true
            $stopInfo.ArgumentList.Add('daemon')
            $stopInfo.ArgumentList.Add('stop')
            $stop = [Diagnostics.Process]::Start($stopInfo)
            if (!$stop.WaitForExit(10000)) { $stop.Kill(); $stop.WaitForExit() }
            $stop.Dispose()
        } catch { Write-Warning "Fixture daemon stop failed: $($_.Exception.Message)" }
    }
    $temp = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\')
    if ([IO.Path]::GetDirectoryName($work) -eq $temp -and [IO.Path]::GetFileName($work) -like 'Agent2SSH-W0-*') {
        Remove-Item -LiteralPath $work -Recurse -Force
    }
}
