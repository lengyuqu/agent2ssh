<#
  Delivery self-check for the Windows client.

  Four rounds of defects had the same shape: the code existed, compiled, its unit test passed,
  and the real path never reached it. A test exercises the method; nothing checked that the
  product called it. This script is the cheap check that would have caught all four.

  It only flags candidates. XAML bindings, delegates, event subscriptions and cross-file calls
  are all real call sites that a text search cannot see, so every hit needs a human look —
  the goal is to shorten the list, not to delete code.
#>
[CmdletBinding()]
param([switch]$FailOnFindings)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$problems = [System.Collections.Generic.List[string]]::new()

function Add-Problem([string]$text) { $script:problems.Add($text) }

# 1. Private methods with no call site anywhere and no XAML binding.
Write-Host '== 1. methods with no call site'
$sources = Get-ChildItem "$root/App","$root/Daemon","$root/Terminal" -Filter *.cs -Recurse -ErrorAction SilentlyContinue
$xaml = Get-ChildItem "$root/App" -Filter *.xaml -ErrorAction SilentlyContinue
$xamlText = ($xaml | ForEach-Object { Get-Content -Raw $_.FullName }) -join "`n"
foreach ($file in $sources) {
    $text = Get-Content -Raw $file.FullName
    foreach ($m in [regex]::Matches($text, 'private\s+(?:static\s+)?(?:async\s+)?(?:void|Task|bool|string|int|double)\s+([A-Z][A-Za-z0-9]*)\s*\(')) {
        $name = $m.Groups[1].Value
        $total = 0
        foreach ($other in $sources) {
            $total += ([regex]::Matches((Get-Content -Raw $other.FullName), "\b$name\s*\(")).Count
        }
        if ($total -le 1 -and $xamlText -notmatch "\b$name\b") {
            Add-Problem "no call site: $($file.Name) :: $name"
        }
    }
}

# 2. XAML handlers that name a method the code does not define.
Write-Host '== 2. XAML handlers without a method'
$handlers = [regex]::Matches($xamlText, '(?:Click|Toggled|TextChanged|SelectionChanged|Loaded|Changed|Invoked|PointerPressed|SizeChanged|DoubleTapped)="([A-Z][A-Za-z0-9]*)"')
$allCode = ($sources | ForEach-Object { Get-Content -Raw $_.FullName }) -join "`n"
foreach ($h in $handlers) {
    $name = $h.Groups[1].Value
    if ($allCode -notmatch "\b$name\s*\(") { Add-Problem "XAML handler missing: $name" }
}

# 3. AutomationIds the UI tests read, and whether they still exist in XAML.
Write-Host '== 3. automation ids used by tests'
$tests = Get-ChildItem "$root/scripts" -Filter *.ps1 -ErrorAction SilentlyContinue
$testText = ($tests | ForEach-Object { Get-Content -Raw $_.FullName }) -join "`n"
$ids = [regex]::Matches($testText, "(?:Get-Control|P1-Control|Pb-Control|Sp-Control|Replay-Control)\s+(?:`$window\s+|`$pb\s+|`$replay\s+)?'([A-Za-z0-9_]+)'") |
    ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
foreach ($id in $ids) {
    if ($xamlText -notmatch "AutomationId=`"$id`"" -and $xamlText -notmatch "x:Name=`"$id`"") {
        Add-Problem "test reads a control that XAML no longer defines: $id"
    }
}

# 4. A skipped branch must never be counted as a pass.
Write-Host '== 4. skips counted as passes'
foreach ($t in $tests) {
    if ($t.Name -eq 'check-windows-quality.ps1') { continue }
    $body = Get-Content -Raw $t.FullName
    if ($body -match 'SKIPPED' -and $body -notmatch 'skipped\s*\+=' -and $body -notmatch 'skipped=\$') {
        Add-Problem "reports a skip without counting it: $($t.Name)"
    }
}

# 5. HTTP failures must not be read as a business result.
Write-Host '== 5. http failures treated as success'
foreach ($t in $tests) {
    $body = Get-Content -Raw $t.FullName
    if ($body -match 'catch\s*\{[^}]*=\s*0' -or $body -match 'else\s*\{\s*0\s*\}') {
        Add-Problem "a failed request can be read as zero: $($t.Name)"
    }
}

# 6. The package must name the commit it came from.
Write-Host '== 6. package provenance'
$versions = Get-ChildItem "$root/artifacts" -Filter versions.json -Recurse -ErrorAction SilentlyContinue |
    Sort-Object LastWriteTime -Descending | Select-Object -First 1
if ($versions) {
    $meta = Get-Content -Raw $versions.FullName | ConvertFrom-Json
    $head = (& git -C $root rev-parse HEAD 2>$null)
    if ($head -and $meta.baseCommit -and -not $head.StartsWith($meta.baseCommit)) {
        Add-Problem "newest package is not from HEAD: package=$($meta.baseCommit.Substring(0,7)) head=$($head.Substring(0,7))"
    }
    if ($meta.workingTreeModified) { Add-Problem 'newest package was built from a modified tree' }
} else {
    Add-Problem 'no package metadata found'
}

Write-Host ''
if ($problems.Count -eq 0) {
    Write-Host 'PASS windows quality self-check'
} else {
    Write-Host "FINDINGS ($($problems.Count)) - each needs a human look, not automatic deletion:"
    $problems | ForEach-Object { Write-Host "  - $_" }
    if ($FailOnFindings) { exit 1 }
}
