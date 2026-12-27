#requires -Version 7.3
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [string]$OutputDirectory,
    [switch]$TransportOnly
)
$ErrorActionPreference = 'Stop'
$packagePath = (Resolve-Path -LiteralPath $Package).Path
if (!$OutputDirectory) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $OutputDirectory = Join-Path (Split-Path -Parent $packagePath) "b10-copy-$stamp"
}
$out = [IO.Path]::GetFullPath($OutputDirectory)
[void][IO.Directory]::CreateDirectory($out)
$pwshPath = (Get-Process -Id $PID).Path
& $pwshPath -NoProfile -NonInteractive -File (Join-Path $PSScriptRoot 'review-managed-batches.ps1') -Package $packagePath -OutputDirectory (Join-Path $out 'transport') -B10
if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

if (!$TransportOnly) {
    & $pwshPath -NoProfile -NonInteractive -File (Join-Path $PSScriptRoot 'review-managed-batches-ui.ps1') -Package $packagePath -OutputDirectory (Join-Path $out 'ui') -SameHostOnly | Tee-Object -FilePath (Join-Path $out 'ui.log')
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
}
