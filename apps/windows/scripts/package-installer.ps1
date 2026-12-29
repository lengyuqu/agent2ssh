#requires -Version 7.3
# Package an existing WinUI publish directory without rebuilding its binaries.
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [string]$Compiler
)

$ErrorActionPreference = 'Stop'
$root = (Resolve-Path -LiteralPath $Package).ProviderPath
if (!$OutputDirectory) { $OutputDirectory = Split-Path -Parent $root }
$out = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputDirectory)
$relative = [IO.Path]::GetRelativePath($root, $out)
if (![IO.Path]::IsPathRooted($relative) -and $relative -ne '..' -and !$relative.StartsWith('..\')) {
    throw 'Choose an installer output directory outside the published application.'
}

$manifest = Get-Content -LiteralPath "$root/versions.json" -Raw | ConvertFrom-Json
$version = $manifest.appVersion
if ($manifest.architecture -ne 'win-x64' -or $version -notmatch '^\d+\.\d+\.\d+$') {
    throw 'Expected a versioned Windows x64 publish directory.'
}
foreach ($file in 'Agent2SSHNative.exe','Agent2SSHNative.dll','coreclr.dll','Microsoft.UI.Xaml.dll',
         'Microsoft.Graphics.Canvas.dll','ghostty-vt.dll','licenses/Agent2SSH.txt','licenses/Ghostty.txt',
         'tools/conpty.dll','tools/OpenConsole.exe',
         'tools/agent2ssh.exe','tools/agent2ssh-daemon.exe','tools/agent2ssh-mcp.exe') {
    if (!(Test-Path -LiteralPath "$root/$file" -PathType Leaf)) { throw "Missing payload file: $file" }
}
foreach ($file in 'Agent2SSHNative.exe','Agent2SSHNative.dll') {
    $info = [Diagnostics.FileVersionInfo]::GetVersionInfo("$root/$file")
    if ($info.FileVersion -cne "$version.0" -or $info.ProductVersion -cne $manifest.informationalVersion) {
        throw "Version mismatch in $file"
    }
}
if ((Get-FileHash -LiteralPath "$root/ghostty-vt.dll").Hash -ne $manifest.ghosttyDllSha256) {
    throw 'Ghostty DLL differs from versions.json'
}
& "$PSScriptRoot/verify-conpty-package.ps1" -Package $root
if (!$Compiler) {
    $Compiler = (Get-Command ISCC.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1).Source
    if (!$Compiler) {
        :search foreach ($base in $env:ProgramFiles, ${env:ProgramFiles(x86)}, "$env:LOCALAPPDATA/Programs") {
            foreach ($major in 7,6) {
                $path = "$base/Inno Setup $major/ISCC.exe"
                if (Test-Path -LiteralPath $path -PathType Leaf) { $Compiler = $path; break search }
            }
        }
    }
}
if (!$Compiler) { throw 'Install Inno Setup 6.3+ or specify -Compiler <path to ISCC.exe>.' }

$name = "Agent2SSH-Native-$version-win-x64-Setup.exe"
$setup = Join-Path $out $name
if ((Test-Path -LiteralPath $setup) -or (Test-Path -LiteralPath "$setup.sha256")) {
    throw "Choose a new output directory: $setup"
}
[void][IO.Directory]::CreateDirectory($out)
& $Compiler '/Q' "/DPackageDir=$root" "/DAppVersion=$version" "/O$out" "$PSScriptRoot/../installer/Agent2SSH.iss"
if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $setup -PathType Leaf)) {
    throw "Inno Setup failed (exit $LASTEXITCODE)"
}
$hash = (Get-FileHash -LiteralPath $setup -Algorithm SHA256).Hash.ToLowerInvariant()
[IO.File]::WriteAllText("$setup.sha256", "$hash  $name`n", [Text.Encoding]::ASCII)
Write-Host "Windows installer: $setup"
Write-Host "SHA-256: $hash"
