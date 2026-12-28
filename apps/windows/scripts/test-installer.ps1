#requires -Version 7.3
# Exercise the real per-user installer only on an account without an existing install.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [Parameter(Mandatory)][string]$Setup,
    [switch]$Launch
)

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path -LiteralPath $Package).ProviderPath
$installer = (Resolve-Path -LiteralPath $Setup).ProviderPath
$manifest = Get-Content -LiteralPath "$source/versions.json" -Raw | ConvertFrom-Json
$key = 'HKCU:/Software/Microsoft/Windows/CurrentVersion/Uninstall/Agent2SSH.Native.Windows_is1'
$menu = Join-Path ([Environment]::GetFolderPath('Programs')) 'Agent2SSH Native.lnk'
$desktop = Join-Path ([Environment]::GetFolderPath('DesktopDirectory')) 'Agent2SSH Native.lnk'
foreach ($path in $key, $menu, $desktop, "$env:LOCALAPPDATA/Programs/Agent2SSH Native") {
    if (Test-Path -LiteralPath $path) { throw "Existing installation or shortcut: $path" }
}
if ((Get-FileHash -LiteralPath $installer).Hash -ne (Get-Content -LiteralPath "$installer.sha256" -Raw).Split(' ')[0]) {
    throw 'Installer checksum mismatch'
}
$work = [IO.Directory]::CreateTempSubdirectory('a2s-install-').FullName
$target = Join-Path $work '安装测试 Agent2SSH'
$uninstaller = Join-Path $target 'unins000.exe'
$exe = Join-Path $target 'Agent2SSHNative.exe'
$files = Get-ChildItem -LiteralPath $source -File -Recurse

function Invoke-Setup([string]$file, [string[]]$options) {
    $info = [Diagnostics.ProcessStartInfo]::new($file)
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    foreach ($arg in @('/SP-', '/VERYSILENT', '/SUPPRESSMSGBOXES', '/NORESTART') + $options) {
        $info.ArgumentList.Add($arg)
    }
    $proc = [Diagnostics.Process]::Start($info)
    try {
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) { throw "$file exited with $($proc.ExitCode)" }
    } finally { $proc.Dispose() }
}

try {
    foreach ($round in 1,2) {
        Invoke-Setup $installer @("/DIR=$target", '/NOCLOSEAPPLICATIONS')
        $entry = Get-ItemProperty -LiteralPath $key
        if ($entry.DisplayVersion -ne $manifest.appVersion -or $entry.InstallLocation.TrimEnd('\') -ne $target) {
            throw 'Installed app registration mismatch'
        }
        $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($menu)
        if ($shortcut.TargetPath -ne $exe -or (Test-Path -LiteralPath $desktop)) { throw 'Shortcut mismatch' }
        foreach ($file in $files) {
            $dest = Join-Path $target ([IO.Path]::GetRelativePath($source, $file.FullName))
            if ((Get-FileHash -LiteralPath $dest).Hash -ne (Get-FileHash -LiteralPath $file.FullName).Hash) {
                throw "Installed file differs: $dest"
            }
        }
        Write-Host "PASS installation $round, menu, uninstall entry and $($files.Count) payload hashes"
        if ($round -eq 1) {
            Set-Content -LiteralPath "$target/user-marker.txt" -Value 'preserve'
            Remove-Item -LiteralPath "$target/ghostty-vt.dll"
        }
    }
    if ($Launch) {
        & "$PSScriptRoot/review-b4-hosts.ps1" -Package $target -B19Version -OutputDirectory "$work/ui"
    }
} finally {
    if (Test-Path -LiteralPath $uninstaller) { Invoke-Setup $uninstaller @() }
}
# Inno's helper deletes the uninstaller after its parent process exits.
$deadline = [DateTime]::UtcNow.AddSeconds(15)
while ((Test-Path -LiteralPath $uninstaller) -and [DateTime]::UtcNow -lt $deadline) {
    Start-Sleep -Milliseconds 200
}
foreach ($path in $key, $menu, $desktop, $exe, $uninstaller, "$target/tools/agent2ssh-daemon.exe") {
    if (Test-Path -LiteralPath $path) { throw "Uninstall left $path" }
}
if ((Get-Content -LiteralPath "$target/user-marker.txt") -ne 'preserve') { throw 'Uninstall removed unowned data' }
if (@(Get-ChildItem -LiteralPath $target -Force).Count -ne 1) { throw 'Unexpected files left after uninstall' }
Write-Host "PASS uninstall removed registration, shortcuts and application, preserved unowned file"
Write-Host "Fixture: $work"
