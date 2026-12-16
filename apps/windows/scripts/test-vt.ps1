#requires -Version 7.3
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
Push-Location "$PSScriptRoot/.."
try {
    & ./scripts/prepare-ghostty.ps1
    dotnet run --project Tests/VtTests.csproj --configuration Release
} finally {
    Pop-Location
}
