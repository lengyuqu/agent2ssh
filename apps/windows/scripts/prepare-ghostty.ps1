#requires -Version 7.3
# Keep the verified tool and the unmodified upstream archive out of source control.
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $true
$cache = Join-Path $PSScriptRoot '../.build'
New-Item -ItemType Directory -Force -Path $cache | Out-Null
$cache = (Resolve-Path $cache).Path

function Get-CachedFile([string]$Url, [string]$Name, [string]$Digest) {
    $dest = Join-Path $cache $Name
    if (!(Test-Path -LiteralPath $dest) -or ($Digest -and (Get-FileHash -LiteralPath $dest).Hash -ne $Digest)) {
        Invoke-WebRequest -Uri $Url -OutFile $dest -MaximumRetryCount 2
    }
    if ($Digest -and (Get-FileHash -LiteralPath $dest).Hash -ne $Digest) {
        throw "SHA-256 mismatch for $Name"
    }
    return $dest
}

# Same archive and SHA-256 as Scoop Main's minisign 2.0.1 x64 manifest.
$toolZip = Get-CachedFile 'https://github.com/jedisct1/minisign/releases/download/2.0.1/minisign-2.0.1-win64.zip' 'minisign.zip' 'c96dba875b7b8ad9c0e5f1341182ee1854f03f8b0315dfd7faa39a9770297bf9'
Expand-Archive -LiteralPath $toolZip -DestinationPath $cache -Force
$base = 'https://release.files.ghostty.org/libghostty-vt/1.1.0'
$name = 'ghostty-vt-1.1.0-x86_64-windows-gnu'
$checksums = Get-CachedFile "$base/SHA256SUMS" 'SHA256SUMS'
$signature = Get-CachedFile "$base/SHA256SUMS.minisig" 'SHA256SUMS.minisig'
# https://lib.ghostty.org/vt/installing.html
& "$cache/minisign-win64/x86_64/minisign.exe" -Vm $checksums -x $signature -P RWQlAjJC23149WL2sEpT/l0QKy7hMIFhYdQOFy0Z7z7PbneUgvlsnYcV
$digest = '60682358c929102311e06f73581359bbf2f14deeb6aa146ceb56d013755a2d7c'
if ((Get-Content -LiteralPath $checksums) -notcontains "$digest  $name.zip") {
    throw "Ghostty release digest not found in the signed list"
}
$archive = Get-CachedFile "$base/$name.zip" "$name.zip" $digest
Expand-Archive -LiteralPath $archive -DestinationPath $cache -Force
Write-Host "Verified $name.zip ($digest)"
