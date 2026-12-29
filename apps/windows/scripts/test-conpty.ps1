#requires -Version 7.3
# Run in a separate pwsh process. Both real test binaries must use the locked
# WinUI runtime; a standalone cargo output directory has no Windows PTY by itself.
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$windows = Split-Path $PSScriptRoot
$testHome = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-ConPTY-').FullName
$env:AGENT2SSH_CONFIG_DIR = $testHome
$env:AGENT2SSH_TEST_REQUIRE_LOCAL_PTY = '1'
Push-Location "$windows/../../src-tauri"
try {
    dotnet restore "$windows/App/Agent2SSHNative.csproj" --locked-mode
    $assets = Get-Content "$windows/App/obj/project.assets.json" -Raw | ConvertFrom-Json
    $packages = $assets.packageFolders.PSObject.Properties.Name | Select-Object -First 1
    $lock = Get-Content "$windows/App/packages.lock.json" -Raw | ConvertFrom-Json
    $version = $lock.dependencies.'net10.0-windows10.0.26100'.'Microsoft.Windows.Console.ConPTY'.resolved
    $pkg = Join-Path $packages "microsoft.windows.console.conpty/$version"
    $argsTest = @('test','--locked','--no-default-features','--features','daemon',
        '--test','local_pty_windows','--test','daemon_local_terminal_e2e')
    $bins = cargo @argsTest --no-run --message-format=json-render-diagnostics |
        ForEach-Object { $_ | ConvertFrom-Json } |
        Where-Object { $_.reason -eq 'compiler-artifact' -and $_.executable -and
            $_.target.name -in 'local_pty_windows','agent2ssh-daemon' }
    foreach ($name in 'local_pty_windows','agent2ssh-daemon') {
        $exe = @($bins | Where-Object { $_.target.name -eq $name })
        if ($exe.Count -ne 1) { throw "Expected one $name artifact" }
        $dest = Split-Path $exe[0].executable
        Write-Host "Stage Microsoft.Windows.Console.ConPTY $version for $name in $dest"
        foreach ($relative in 'runtimes/win-x64/native/conpty.dll','build/native/runtimes/x64/OpenConsole.exe') {
            $file = Join-Path $pkg $relative
            $out = Join-Path $dest (Split-Path $file -Leaf)
            if (!(Test-Path $out) -or (Get-FileHash $out).Hash -ne (Get-FileHash $file).Hash) {
                Copy-Item -LiteralPath $file -Destination $out
            }
        }
    }
    cargo @argsTest --no-fail-fast -- --test-threads=1 --nocapture
} finally {
    Pop-Location
}
