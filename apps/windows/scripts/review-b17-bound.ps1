#requires -Version 7.3
# Linux exports are allowed only after checking the isolated peer's identity and HOME.
param([Parameter(Mandatory)][string]$Package, [Parameter(Mandatory)][string]$OutputDirectory)
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/b17-linux-fixture.ps1"
$cli = (Resolve-Path "$Package/tools/agent2ssh.exe").Path
$root = [IO.Directory]::CreateTempSubdirectory('a2s-b17-binding-').FullName
$evidence = [IO.Directory]::CreateDirectory($OutputDirectory).FullName
$checks = [Collections.Generic.List[string]]::new()
$env:AGENT2SSH_CONFIG_DIR = $root
$local = $null
$linux = $null
$running = $false
function Free-Port {
    $socket = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback,0)
    try { $socket.Start(); $socket.LocalEndpoint.Port } finally { $socket.Stop() }
}
function Verify($condition, [string]$label) {
    if (!$condition) { throw $label }
    $checks.Add($label)
    Write-Host "PASS $label"
}
function Request([string]$path, $body = $null) {
    $params = @{ Uri="http://$local/$path"; NoProxy=$true; TimeoutSec=35; Headers=$headers }
    if ($null -ne $body) {
        $params.Method = 'Post'
        $params.ContentType = 'application/json'
        $params.Body = ConvertTo-Json -InputObject $body -Depth 15 -Compress
    }
    Invoke-RestMethod @params
}
try {
    $linux = Start-LinuxFixture -Port (Free-Port)
    $local = "127.0.0.1:$(Free-Port)"
    $env:AGENT2SSH_DAEMON_ADDR = $local
    $hostFile = Join-Path $root 'hosts.json'
    '{"schema_version":1,"hosts":[]}' | Set-Content -LiteralPath $hostFile -Encoding utf8NoBOM
    $before = (Get-FileHash $hostFile).Hash
    @"
[[remotes]]
alias = "binding-peer"
url = "http://$($linux.address)"
token = "$($linux.token)"
"@ | Set-Content -LiteralPath "$root/remotes.toml" -Encoding utf8NoBOM
    & $cli daemon start
    if ($LASTEXITCODE) { throw 'Broker failed to start' }
    $running = $true
    $health = Invoke-RestMethod "http://$local/health" -NoProxy -TimeoutSec 10
    Verify (($health.config_dir -replace '^[\\]{2}\?[\\]', '') -ieq $root) 'Broker uses its own temporary Windows configuration'
    $headers = @{Authorization="Bearer $((Get-Content -Raw -LiteralPath "$root/daemon.token").Trim())"
        'x-agent2ssh-workflow-instance'=$health.instance_id}
    $revision = ((& $cli daemon registry list | ConvertFrom-Json).snapshot.revision)
    $binding = Request 'remote-workflow/bind' @{alias='binding-peer';registry=$revision}
    Verify ($binding.health.instance_id -ceq $linux.instance -and
        $binding.health.config_dir -ceq "$($linux.home)/test-config" -and
        $binding.service_settings -and $binding.trusted_service_management) 'Bound peer uses the isolated Linux HOME'
    $prefix = "remote-workflow/binding-peer/$revision/$($linux.instance)"
    $bundle = @{hosts=@(@{name='b17-imported';host='192.0.2.55';port=22;user='fixture'})}
    $preview = Request "$prefix/config/import/preview" $bundle
    Verify ($preview.hosts_to_add -ccontains 'b17-imported' -and (Read-LinuxFixture $linux).host_count -eq 1) 'Import preview did not change the peer'
    $import = Request "$prefix/config/import" $bundle
    $export = Request "$prefix/config/export"
    Verify ($import.hosts_added -eq 1 -and $export.hosts.name -ccontains 'b17-imported') 'Imported host exported from the intended service'
    $delta = Request "$prefix/ssh-sync/diff"
    $initial = Read-LinuxFixture $linux
    Verify (!$initial.exists -and $initial.original -and $delta.conflicts.name -ccontains 'b17-linux-only' -and $delta.only_in_agent2ssh.name -ccontains 'b17-imported' -and
        $delta.only_in_ssh_config.name -ccontains 'local-untouched') 'Diff read both fixtures with no Include created'
    $written = Request "$prefix/ssh-sync/export" @{}
    $after = Read-LinuxFixture $linux
    Verify ($after.original -and $after.exists -and $written.hosts_exported -eq 2 -and
        $written.path -ceq "$($linux.home)/.ssh/config.d/agent2ssh.conf" -and $after.path -ceq $written.path -and
        $after.content -match 'b17-linux-only' -and $after.content -match 'b17-imported') 'Exact Include file contains both hosts and the original SSH file is intact'
    $report = Request "$prefix/doctor"
    Verify ($report.version -ceq $linux.health.version -and $report.checks.id -ccontains 'config_directory' -and
        $report.checks.id -ccontains 'embedded_ssh') 'Doctor checks the chosen service'
    Verify ((Get-FileHash $hostFile).Hash -ceq $before -and @( (Request 'config/export').hosts ).Count -eq 0) 'Broker host list stayed byte-identical'
    @{passed=$true;checks=$checks;commit=(Get-Content "$Package/versions.json" -Raw | ConvertFrom-Json).baseCommit} |
        ConvertTo-Json -Depth 5 | Set-Content "$evidence/summary.json" -Encoding utf8NoBOM
} finally {
    try {
        if ($running) { & $cli daemon stop }
    } finally {
        Stop-LinuxFixture $linux
        $resolved = (Resolve-Path -LiteralPath $root).Path
        if ((Split-Path -Leaf $resolved) -like 'a2s-b17-binding-*' -and
            (Split-Path -Parent $resolved).TrimEnd('\') -ieq [IO.Path]::GetTempPath().TrimEnd('\')) {
            Remove-Item -LiteralPath $resolved -Recurse -Force
        }
    }
}
