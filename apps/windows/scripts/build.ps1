#requires -Version 7.3
[CmdletBinding()]
param([string]$OutputDirectory, [switch]$Installer, [switch]$Archive)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$root = Split-Path $PSScriptRoot
$project = Join-Path $root 'App/Agent2SSHNative.csproj'
$versionNode = ([xml](Get-Content -LiteralPath $project -Raw)).SelectSingleNode('/Project/PropertyGroup/Version')
$appVersion = $versionNode.InnerText.Trim()
if ($appVersion -notmatch '^\d+\.\d+\.\d+$') { throw 'Expected a three-part Windows client version' }
$makeInstaller = $Installer -or (!$OutputDirectory -and !$Archive)
if (!$OutputDirectory) {
    $OutputDirectory = Join-Path $root "artifacts/Agent2SSH Native $appVersion win-x64 $(Get-Date -Format yyyyMMdd-HHmmss)/app"
}
$out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
if (Test-Path -LiteralPath $out) { throw "Choose a new output directory: $out" }

Push-Location $root
try {
    & "$PSScriptRoot/prepare-ghostty.ps1"
    dotnet restore $project --locked-mode
    $rust = @('build', '--locked', '--release', '--manifest-path', '../../src-tauri/Cargo.toml',
              '--target-dir', "$root/.build/rust", '--no-default-features')
    cargo @rust --bin agent2ssh
    cargo @rust --features daemon --bin agent2ssh-daemon
    # The MCP server is built here too. Copying it from the target directory without this line
    # shipped whatever binary happened to be lying there, which is not the current source.
    cargo @rust --bin agent2ssh-mcp
    # Stamp the build with the commit it came from. Without this the assembly carries only the
    # csproj version, so a package built from an older tree looks identical to a current one —
    # which is exactly how a delivered package once reported the wrong base commit.
    # A source tree copied out of a checkout has no .git, and a build must still work there.
    $commit = try { (git rev-parse HEAD 2>$null).Trim() } catch { '' }
    if (!$commit) { $commit = 'nogit' }
    $dirty = try { [bool](git status --porcelain 2>$null) } catch { $false }
    $buildVersion = "$appVersion+$commit"
    if ($dirty) { $buildVersion += '.dirty' }
    dotnet publish $project -c Release --no-restore -o $out `
        -p:InformationalVersion="$buildVersion"
    if ($LASTEXITCODE -ne 0) { throw 'dotnet publish failed' }

    $tools = New-Item -ItemType Directory -Path "$out/tools"
    $licenses = New-Item -ItemType Directory -Path "$out/licenses"
    # The MCP server ships too: the Agent integration page registers it into a client's config,
    # and the daemon resolves its path next to itself, so a package without it cannot configure
    # any client at all.
    foreach ($tool in 'agent2ssh','agent2ssh-daemon','agent2ssh-mcp') {
        Copy-Item -LiteralPath ".build/rust/release/$tool.exe" -Destination $tools.FullName
    }
    $vt = '.build/ghostty-vt-1.1.0-x86_64-windows-gnu'
    Copy-Item -LiteralPath "$vt/LICENSE" -Destination "$licenses/Ghostty.txt"
    Copy-Item -LiteralPath '../../LICENSE' -Destination "$licenses/Agent2SSH.txt"
    $assets = Get-Content App/obj/project.assets.json -Raw | ConvertFrom-Json
    $packages = $assets.packageFolders.PSObject.Properties.Name | Select-Object -First 1
    $runtime = (Get-Content -LiteralPath "$out/Agent2SSHNative.runtimeconfig.json" -Raw |
        ConvertFrom-Json).runtimeOptions.includedFrameworks[0].version
    $deps = (Get-Content App/packages.lock.json -Raw | ConvertFrom-Json).dependencies.'net10.0-windows10.0.26100'
    $conpty = $deps.'Microsoft.Windows.Console.ConPTY'.resolved
    $consolePackage = Join-Path $packages "microsoft.windows.console.conpty/$conpty"
    Copy-Item -LiteralPath "$consolePackage/runtimes/win-x64/native/conpty.dll",
        "$consolePackage/build/native/runtimes/x64/OpenConsole.exe" -Destination $tools.FullName
    $conptyDllHash = (Get-FileHash -LiteralPath "$out/tools/conpty.dll").Hash
    $openConsoleHash = (Get-FileHash -LiteralPath "$out/tools/OpenConsole.exe").Hash
    if ($conptyDllHash -ne (Get-FileHash "$consolePackage/runtimes/win-x64/native/conpty.dll").Hash -or
        $openConsoleHash -ne (Get-FileHash "$consolePackage/build/native/runtimes/x64/OpenConsole.exe").Hash) {
        throw 'Published ConPTY files differ from the pinned NuGet package'
    }
    $sdk = $deps.'Microsoft.WindowsAppSDK'.resolved
    Copy-Item "$packages/microsoft.windowsappsdk/$sdk/license.txt" "$licenses/WindowsAppSDK.txt"
    Copy-Item "$packages/microsoft.windowsappsdk/$sdk/NOTICE.txt" "$licenses/WindowsAppSDK-NOTICE.txt"
    Copy-Item "$packages/microsoft.netcore.app.runtime.win-x64/$runtime/LICENSE.TXT" "$licenses/DotNet.txt"
    Copy-Item "$packages/microsoft.netcore.app.runtime.win-x64/$runtime/THIRD-PARTY-NOTICES.TXT" "$licenses/DotNet-NOTICES.txt"
    $win2d = $deps.'Microsoft.Graphics.Win2D'.resolved
    $win2dSpec = [xml](Get-Content "$packages/microsoft.graphics.win2d/$win2d/microsoft.graphics.win2d.nuspec" -Raw)
    $win2dSpec.package.metadata.licenseUrl | Set-Content -LiteralPath "$licenses/Win2D-license-url.txt"
    $yamlVersion = $deps.'YamlDotNet'.resolved
    $yamlSpec = [xml](Get-Content "$packages/yamldotnet/$yamlVersion/yamldotnet.nuspec" -Raw)
    $yamlSpec.package.metadata.licenseUrl | Set-Content -LiteralPath "$licenses/YamlDotNet-license-url.txt"

    $dllHash = (Get-FileHash -LiteralPath "$out/ghostty-vt.dll").Hash
    if ($dllHash -ne (Get-FileHash "$vt/bin/ghostty-vt.dll").Hash) { throw 'Published Ghostty DLL mismatch' }
    [ordered]@{
        appVersion = $appVersion
        informationalVersion = $buildVersion
        baseCommit = $commit
        workingTreeModified = $dirty
        architecture = 'win-x64'
        dotnetSdk = (dotnet --version)
        dotnetRuntime = $runtime
        windowsAppSdk = $sdk
        conpty = $conpty
        conptyDllSha256 = $conptyDllHash
        openConsoleSha256 = $openConsoleHash
        win2d = $win2d
        ghostty = '1.1.0'
        ghosttyDllSha256 = $dllHash
        rustc = (rustc --version)
        cli = (& "$out/tools/agent2ssh.exe" --version)
        daemon = (& "$out/tools/agent2ssh-daemon.exe" --version)
        mcp = (& "$out/tools/agent2ssh-mcp.exe" --version)
    } | ConvertTo-Json | Set-Content -LiteralPath "$out/versions.json" -Encoding utf8
    $assembly = [Reflection.AssemblyName]::GetAssemblyName("$out/Agent2SSHNative.dll")
    if ($assembly.Version.ToString() -cne "$appVersion.0") { throw 'Assembly version mismatch' }
    foreach ($name in 'Agent2SSHNative.exe','Agent2SSHNative.dll') {
        $info = [Diagnostics.FileVersionInfo]::GetVersionInfo("$out/$name")
        if ($info.FileVersion -cne "$appVersion.0" -or $info.ProductVersion -cne $buildVersion) {
            throw "Version mismatch in $name ($($info.FileVersion), $($info.ProductVersion))"
        }
    }
    if ($makeInstaller) {
        & "$PSScriptRoot/package-installer.ps1" -Package $out
    } else {
        & "$PSScriptRoot/verify-conpty-package.ps1" -Package $out
    }
    if ($Archive) {
        $zip = Join-Path (Split-Path $out) "Agent2SSH-Native-$appVersion-win-x64.zip"
        if ((Test-Path -LiteralPath $zip) -or (Test-Path -LiteralPath "$zip.sha256")) {
            throw "Choose a new archive directory: $zip"
        }
        [IO.Compression.ZipFile]::CreateFromDirectory($out, $zip)
        $hash = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        [IO.File]::WriteAllText("$zip.sha256", "$hash  $(Split-Path -Leaf $zip)`n", [Text.Encoding]::ASCII)
        Write-Host "Windows archive: $zip"
    }
    Write-Host "Windows Native $appVersion release: $out"
}
finally {
    Pop-Location
}
