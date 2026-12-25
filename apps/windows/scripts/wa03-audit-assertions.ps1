function Find-WA03RejectedAudit($inputRows, [string]$hostName, [string]$command) {
    $flat = @(foreach ($group in @($inputRows)) { foreach ($row in @($group)) { $row } })
    @($flat | Where-Object { $_.host -ceq $hostName -and $_.command -ceq $command -and
        $_.reason -like '*route changed*' -and $_.decision -ceq 'rejected' })
}
