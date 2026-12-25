param([Parameter(Mandatory)][string]$Package, [Parameter(Mandatory)][string]$Key,
      [int]$SshPort=24891, [int]$DaemonPort=24895)
$ErrorActionPreference = 'Stop'
$dir = [IO.Directory]::CreateTempSubdirectory('Agent2SSH-W3-').FullName
$pkg = (Resolve-Path -LiteralPath $Package).Path
Copy-Item -LiteralPath $Key -Destination (Join-Path $dir 'client')
@{schema_version=1;hosts=@(
    @{name='w3-one';host='127.0.0.1';port=$SshPort;user='a2stest';key_path=(Join-Path $dir 'client');tags=@('test')},
    @{name='w3-two';host='127.0.0.1';port=$SshPort;user='a2stest';key_path=(Join-Path $dir 'client');tags=@('test')})} |
    ConvertTo-Json -Depth 8 | Set-Content -Encoding utf8 (Join-Path $dir 'hosts.json')
$env:AGENT2SSH_CONFIG_DIR = $dir
$env:AGENT2SSH_DAEMON_ADDR = "127.0.0.1:$DaemonPort"
$env:HOME = $dir
$env:USERPROFILE = $dir
$cli = Join-Path $pkg 'tools/agent2ssh.exe'
try {
    & $cli daemon start
    if ($LASTEXITCODE -ne 0) { throw 'fixture daemon did not start' }
    & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'test-view.ps1') -Package $pkg -PlaybookFixture
    if ($LASTEXITCODE -ne 0) {
        $store = Join-Path $dir 'playbooks.toml'
        if (Test-Path -LiteralPath $store) { Write-Host "Fixture store:"; Get-Content -Raw -LiteralPath $store | Write-Host }
        throw "Playbook UI fixture failed ($LASTEXITCODE)"
    }
} finally {
    & $cli daemon stop
    $resolved = [IO.Path]::GetFullPath($dir)
    $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
    if ($resolved.StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase) -and
        [IO.Path]::GetFileName($resolved) -like 'Agent2SSH-W3-*') {
        Remove-Item -LiteralPath $resolved -Recurse -Force
    }
}
