#requires -Version 7.3
<#
.SYNOPSIS
Verify the 95-row registered operations matrix and exercise isolated daemon and SSH workflows.
.DESCRIPTION
Use pwsh -STA on the test desktop for WinUI and pass -FixtureOnly for headless verification.
The packaged app is used for desktop tests. The packaged Rust tools are used for both modes.
Each suite provisions its own disposable config, ports, OpenSSH containers and fault relay.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$Package,
    [Parameter(Mandatory)][string]$OutputDirectory,
    [switch]$FixtureOnly,
    [string]$DockerPath = 'docker.exe'
)

$ErrorActionPreference = 'Stop'
if (!$FixtureOnly -and [Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    throw 'Use pwsh -STA to drive the packaged WinUI application.'
}
$packageRoot = (Resolve-Path -LiteralPath $Package).Path
$output = [IO.Directory]::CreateDirectory([IO.Path]::GetFullPath($OutputDirectory)).FullName
$root = Resolve-Path -LiteralPath "$PSScriptRoot/../../.."
$matrixPath = Join-Path $root 'apps/windows/registered-operation-matrix.md'
$catalog = Get-Content -LiteralPath (Join-Path $root 'src-tauri/src/bin/agent2ssh_mcp/catalog.rs') -Raw
$model = Get-Content -LiteralPath (Join-Path $root 'apps/windows/Daemon/RegisteredPaletteModel.cs') -Raw
$mac = Get-Content -LiteralPath (Join-Path $root 'apps/macos/docs/mcp-native-operation-catalog.md') -Raw
$matrix = Get-Content -LiteralPath $matrixPath -Raw
$expected = [regex]::Matches($catalog, '(?m)^\s*\("(\w+)",\s*(\w+),') | ForEach-Object {
    "$($_.Groups[1].Value) $($_.Groups[2].Value.ToLowerInvariant())"
}
$windows = [regex]::Matches($model, '(?m)^\s*new\("(\w+)",\s*"[^"]+",\s*"(\w+)"') | ForEach-Object {
    "$($_.Groups[1].Value) $($_.Groups[2].Value)"
}
$macTools = [regex]::Matches($mac, '(?m)^\| `(\w+)` \| `(\w+)` \|') | ForEach-Object {
    "$($_.Groups[1].Value) $($_.Groups[2].Value)"
}
$rows = [regex]::Matches($matrix, '(?m)^\| `(\w+)` \| (\w+) \| ([^|]+) \| ([^|]+) \| ([^|]+) \| ([^|]+) \|') |
    ForEach-Object {
        [ordered]@{ tool = $_.Groups[1].Value; group = $_.Groups[2].Value; classification = $_.Groups[3].Value
            entry = $_.Groups[4].Value; evidence = $_.Groups[5].Value; limits = $_.Groups[6].Value }
    }
$matrixTools = $rows | ForEach-Object { "$($_.tool) $($_.group)" }
if ($expected.Count -ne 95 -or @($expected | Sort-Object -Unique).Count -ne 95 -or
    ($expected -join "`n") -cne ($windows -join "`n") -or ($expected -join "`n") -cne ($macTools -join "`n") -or
    ($expected -join "`n") -cne ($matrixTools -join "`n")) {
    throw 'The Rust, Windows, macOS and review matrix catalogs must have the same 95 ordered names and groups.'
}
$protocol = @($rows | Where-Object { $_.classification -ceq '协议说明' } | ForEach-Object tool)
if (($protocol -join ',') -cne 'ssh_load_tools,ssh_events_subscribe') { throw 'Unexpected protocol entries.' }

function Save-Evidence([string]$file, $value) {
    ConvertTo-Json -InputObject $value -Depth 18 | Set-Content -LiteralPath (Join-Path $output $file) -Encoding utf8NoBOM
}

$hashes = [ordered]@{}
foreach ($relative in 'Agent2SSHNative.exe', 'Agent2SSHNative.dll', 'tools/agent2ssh.exe', 'tools/agent2ssh-daemon.exe') {
    $hashes[$relative] = (Get-FileHash -LiteralPath (Join-Path $packageRoot $relative) -Algorithm SHA256).Hash
}
Save-Evidence 'catalog.json' ([ordered]@{
    entries = 95; operations = 93; protocols = $protocol; matrix_sha256 = (Get-FileHash -LiteralPath $matrixPath).Hash
    groups = @($rows | ForEach-Object group | Group-Object | ForEach-Object { @{ name = $_.Name; count = $_.Count } })
    package_sha256 = $hashes; rows = $rows
})

$results = [ordered]@{}
foreach ($section in 'palette', 'files') {
    $caseOutput = Join-Path $output $section
    try {
        & (Join-Path $PSScriptRoot "review-b16-$section.ps1") -Package $packageRoot -OutputDirectory $caseOutput `
            -DockerPath $DockerPath -FixtureOnly:$FixtureOnly -B19Operations
        $results[$section] = @{ passed = $true; evidence = "$section/summary.json" }
    } catch {
        $results[$section] = @{ passed = $false; evidence = "$section/summary.json"; error = $_.Exception.Message }
        Write-Warning "$section fixture failed. $($_.Exception.Message)"
    }
}
$failed = @($results.Values | Where-Object { !$_.passed }).Count
Save-Evidence 'summary.json' @{ passed = $failed -eq 0; fixture_only = $FixtureOnly.IsPresent; suites = $results }
if ($failed -gt 0) { throw "$failed registered operations suites failed. See $output." }
