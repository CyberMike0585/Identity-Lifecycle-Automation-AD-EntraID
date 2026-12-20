# ==========================================================
# Remove-Employee.ps1
# Northstar Medical Group - LEAVER script (terminations)
#
# For each Terminate request, in THIS order:
#   1. save a list of what the user had (for the audit)
#   2. disable the AD account          -> no new sign-ins on-prem
#   3. revoke Entra ID sessions        -> kills sessions already open in the cloud
#   4. scramble the password
#   5. remove every group membership
#   6. stamp the description with the ticket number and what was removed
#   7. move the account to the Disabled Users OU
#   8. (optional) wait until Cloud Sync disables the cloud account too,
#      and log how many minutes that took
#
# Why the order matters: disabling first stops new sign-ins right away,
# and revoking right after stops the sessions that were already open.
# Cleanup (groups, OU) can happen after the person is locked out.
#
# How to run:
#   .\Remove-Employee.ps1 -WhatIf
#   .\Remove-Employee.ps1 -WaitForCloud
# ==========================================================

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$CsvFile = "$PSScriptRoot\..\data\hr_changes_run3_leaver.csv",
    [switch]$SkipCloud,
    [switch]$WaitForCloud
)

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

$settings = Import-PowerShellDataFile "$PSScriptRoot\..\config\nmg-settings.psd1"

if (-not (Test-Path $settings.LogFolder)) {
    New-Item -ItemType Directory -Path $settings.LogFolder -WhatIf:$false | Out-Null
}
$logFile = Join-Path $settings.LogFolder 'lifecycle-audit-log.csv'


# ---- functions ----

function Write-Log($Request, $User, $Step, $Result, $Detail, $Hours = '', $SlaMet = '') {
    $line = [pscustomobject]@{
        Timestamp       = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
        TicketID        = $Request.TicketID
        Action          = $Request.Action
        EmployeeID      = $Request.EmployeeID
        SamAccountName  = $User
        Step            = $Step
        Result          = $Result
        Detail          = $Detail
        HoursToComplete = $Hours
        SlaMet          = $SlaMet
        RunBy           = $env:USERNAME
    }
    $line | Export-Csv -Path $logFile -Append -NoTypeInformation -WhatIf:$false
    Write-Host "[$Result] $($Request.TicketID) $User - $Step $Detail"
}

function New-RandomPassword {
    $chars = 'abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789!@#$%'
    $random = -join (1..20 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
    return ConvertTo-SecureString ('Nm9!' + $random) -AsPlainText -Force
}

function Get-Sla($Request) {
    $target = $settings.SlaHours[$Request.Action]
    try {
        $requested = [datetime]::ParseExact($Request.RequestedAt, 'yyyy-MM-dd HH:mm', $null)
        $hours = [math]::Round(((Get-Date) - $requested).TotalHours, 2)
        if ($hours -le $target) { $met = 'Yes' } else { $met = 'No' }
    }
    catch {
        $hours = ''
        $met = 'Unknown'
    }
    return @{ Hours = $hours; Met = $met; Target = $target }
}

function Get-CloudUser($Username) {
    $count = $null
    Get-MgUser -Filter "onPremisesSamAccountName eq '$Username'" -ConsistencyLevel eventual -CountVariable count `
        -Property Id, UserPrincipalName, AccountEnabled | Select-Object -First 1
}


# ---- connect to Microsoft Graph ----
$cloudConnected = $false
if (-not $SkipCloud) {
    try {
        Import-Module Microsoft.Graph.Users, Microsoft.Graph.Users.Actions
        if (-not (Get-MgContext)) {
            # sign in as the app registration, using the certificate on this server (no browser)
            $thumb = (Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.Subject -eq $settings.GraphCertSubject } | Select-Object -First 1).Thumbprint
            if (-not $thumb) { throw "Certificate $($settings.GraphCertSubject) not found in your certificate store." }
            Connect-MgGraph -ClientId $settings.GraphClientId -TenantId $settings.GraphTenantId -CertificateThumbprint $thumb -NoWelcome
        }
        $cloudConnected = $true
    }
    catch {
        Write-Warning "Could not connect to Graph: $($_.Exception.Message). Session revokes will be skipped."
    }
}


# ---- main ----
$requests = Import-Csv $CsvFile
Write-Host "Processing $($requests.Count) request(s) from $CsvFile"

foreach ($r in $requests) {

    if ($r.Action -ne 'Terminate') {
        Write-Log $r '' 'Check action' 'Skipped' 'Not a Terminate request'
        continue
    }
    if (-not $r.TicketID) {
        Write-Log $r '' 'Check ticket' 'Rejected' 'No ticket number. Every change needs an approved request.'
        continue
    }

    $user = Get-ADUser -Filter "EmployeeID -eq '$($r.EmployeeID)'" -Properties MemberOf
    if (-not $user) {
        Write-Log $r '' 'Find account' 'Rejected' 'No account found for this employee ID.'
        continue
    }
    $username = $user.SamAccountName
    $groups = @($user.MemberOf | ForEach-Object { (Get-ADGroup $_).Name })
    $inDisabledOU = $user.DistinguishedName -like "*,$($settings.DisabledOU)"

    if ((-not $user.Enabled) -and $inDisabledOU -and $groups.Count -eq 0) {
        Write-Log $r $username 'Find account' 'Skipped' 'Already fully deprovisioned.'
        continue
    }

    # step 1: record what they had before we take it away
    Write-Log $r $username 'Access before removal' 'Info' ($groups -join '; ')

    if ($PSCmdlet.ShouldProcess($username, 'Disable, revoke sessions, scramble password, remove all groups, move to Disabled Users')) {
        try {
            # step 2: disable
            Disable-ADAccount -Identity $username
            Write-Log $r $username 'Disable AD account' 'Success' ''

            # step 3: revoke cloud sessions
            if ($cloudConnected) {
                $cloudUser = Get-CloudUser $username
                if ($cloudUser) {
                    Revoke-MgUserSignInSession -UserId $cloudUser.Id | Out-Null
                    Write-Log $r $username 'Revoke Entra sessions' 'Success' $cloudUser.UserPrincipalName
                }
                else {
                    Write-Log $r $username 'Revoke Entra sessions' 'Skipped' 'No cloud account found'
                }
            }
            else {
                Write-Log $r $username 'Revoke Entra sessions' 'Skipped' 'Not connected to Graph. Do it manually: Entra > Users > Revoke sessions.'
            }

            # step 4: scramble password
            Set-ADAccountPassword -Identity $username -Reset -NewPassword (New-RandomPassword)
            Write-Log $r $username 'Scramble password' 'Success' ''

            # step 5: remove every group
            foreach ($g in $groups) {
                # look the group up by its Name (what you see in ADUC)
                $group = Get-ADGroup -Filter "Name -eq '$g'"
                Remove-ADGroupMember -Identity $group -Members $username -Confirm:$false
                Write-Log $r $username 'Remove group' 'Success' $g
            }

            # step 6: stamp the description
            $note = "TERMINATED $(Get-Date -Format 'yyyy-MM-dd') via $($r.TicketID). Removed: $($groups -join ', ')"
            Set-ADUser -Identity $username -Description $note
            Write-Log $r $username 'Stamp description' 'Success' ''

            # step 7: move to Disabled Users
            if (-not $inDisabledOU) {
                Move-ADObject -Identity $user.DistinguishedName -TargetPath $settings.DisabledOU
                Write-Log $r $username 'Move to Disabled Users' 'Success' $settings.DisabledOU
            }

            # step 8 (optional): wait for Cloud Sync to disable the cloud account
            if ($WaitForCloud -and $cloudConnected) {
                Write-Host "Waiting for Cloud Sync to disable $username in Entra ID (checking every 30 seconds)..."
                $start = Get-Date
                $disabledInCloud = $false
                while (((Get-Date) - $start).TotalMinutes -lt $settings.CloudSyncWaitMinutes) {
                    Start-Sleep -Seconds 30
                    $cloudUser = Get-CloudUser $username
                    if ($cloudUser -and -not $cloudUser.AccountEnabled) {
                        $disabledInCloud = $true
                        break
                    }
                }
                $minutes = [math]::Round(((Get-Date) - $start).TotalMinutes, 1)
                if ($disabledInCloud) {
                    Write-Log $r $username 'Check Entra account disabled' 'Success' "Cloud account disabled $minutes min after the AD change"
                }
                else {
                    Write-Log $r $username 'Check Entra account disabled' 'Error' "Still enabled after $minutes min. Check Cloud Sync or use Provision on demand."
                }
            }

            $sla = Get-Sla $r
            Write-Log $r $username 'RequestComplete' 'Success' "SLA target $($sla.Target)h" $sla.Hours $sla.Met
        }
        catch {
            Write-Log $r $username 'Error' 'Error' $_.Exception.Message
        }
    }
    else {
        Write-Log $r $username 'Terminate' 'WhatIf' 'Dry run, nothing changed'
    }
}

Write-Host "Done. Log file: $logFile"
