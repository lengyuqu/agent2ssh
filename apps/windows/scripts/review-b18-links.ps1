# The activity view and management shortcuts must reuse one scoped credentials
# window. Navigation neither reads a credential nor answers any prompt.
Wait-Until { (Ui RegisteredActivityCredentials -popup).Current.IsEnabled -and
    (Label RegisteredActivityCredentialSummary) -like '凭据 · *' } 'Bound credential summary not available'
Invoke-Ui RegisteredActivityCredentials
Wait-Until {
    (Label RegisteredCredentialsSource) -like "*$peerAlias*" -and (Visible RegisteredCredentialsCredentialStatus)
} 'Overview credentials action lost its service'
$credentialHandle = (Tool-Window RegisteredCredentialsService).Current.NativeWindowHandle
Check ($credentialHandle -ne 0) 'Missing credential window'
B16-Click Prompts
Wait-Until {
    (Tool-Window RegisteredCredentialsService).Current.NativeWindowHandle -eq $credentialHandle -and
        (Label RegisteredCredentialsPromptCount) -like '*0 条*' -and (Label RegisteredCredentialsSource) -like "*$peerAlias*"
} 'Prompt route changed the bound window or showed unexpected data'
B16-Click Credentials
Wait-Until { (Visible RegisteredCredentialsCredentialStatus) -and
    (Tool-Window RegisteredCredentialsService).Current.NativeWindowHandle -eq $credentialHandle
} 'Could not restore the original service status'
Foreground
Choose-Navigation '登记服务凭据' 'nav-registered-credentials'
Check ((Tool-Window RegisteredCredentialsService).Current.NativeWindowHandle -eq $credentialHandle -and
    (Label RegisteredCredentialsSource) -like "*$peerAlias*") 'Main palette discarded the selected registration'
Close-Tool RegisteredCredentialsService
B16-CheckSelection
Write-Json 'b18-cross.json' @{alias=$peerAlias;credentialSummary=$true;sameWindow=$true;emptyPrompts=$true}
Pass 'B18 credential summary, prompt navigation and active window stayed on the peer without writing'
