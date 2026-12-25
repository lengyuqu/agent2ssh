$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/wa03-audit-assertions.ps1"
$rows = @(
    [pscustomobject]@{host='w3-one';command='expected';reason='other';decision='approved'},
    [pscustomobject]@{host='other';command='other';reason='route changed';decision='rejected'}
)
if (@(Find-WA03RejectedAudit (,$rows) 'w3-one' 'expected').Count -ne 0) { throw 'cross-row false positive' }
$rows += [pscustomobject]@{host='w3-one';command='expected';reason='route changed';decision='rejected'}
if (@(Find-WA03RejectedAudit (,$rows) 'w3-one' 'expected').Count -ne 1) { throw 'exact row not found' }
$rows += [pscustomobject]@{host='w3-one';command='expected';reason='route changed';decision='rejected'}
if (@(Find-WA03RejectedAudit (,$rows) 'w3-one' 'expected').Count -ne 2) { throw 'duplicate row was hidden' }
Write-Host 'PASS exact audit row matching and cross-row negative case'
