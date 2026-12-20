# ==========================================================
# Move-Employee.ps1
# Northstar Medical Group - MOVER script (transfers and promotions)
#
# For each Transfer (or Reconcile) request:
#   1. looks up the NEW job title in the role matrix
#   2. removes groups the old role had that the new role doesn't need
#   3. adds groups the new role needs
#   4. updates title and department, moves the account to the right OU
#   5. if any access was removed, revokes the user's Entra ID sessions
#      so they have to sign in again with their new (smaller) access
#
# Why this matters: if you only ADD access when people move,
# they keep everything from every job they ever had (access creep).
#
# How to run:
#   .\Move-Employee.ps1 -WhatIf
#   .\Move-Employee.ps1
#   .\Move-Employee.ps1 -CsvFile ..\data\hr_changes_run4_remediation.csv
# ==========================================================

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$CsvFile = "$PSScriptRoot\..\data\hr_changes_run2_movers.csv",
    [switch]$SkipCloud
)

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

# ---- load settings and role matrix ----
$settings = Import-PowerShellDataFile "$PSScriptRoot\..\config\nmg-settings.psd1"

$roles = @{}
$allRoleGroups = @()
foreach ($row in Import-Csv "$PSScriptRoot\..\config\role_matrix.csv") {
    $roles[$row.JobTitle] = $row
    $allRoleGroups += $row.Groups -split ';'
}
# every group the role matrix controls. Only these get removed automatically.
$allRoleGroups = $allRoleGroups | Sort-Object -Unique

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

# finds the user's cloud account (by their AD username) and kills their sessions
function Revoke-CloudSessions($Request, $Username) {
    if (-not $cloudConnected) {
        Write-Log $Request $Username 'Revoke Entra sessions' 'Skipped' 'Not connected to Graph. Do it manually: Entra > Users > Revoke sessions.'
        return
    }
    $count = $null
    $cloudUser = Get-MgUser -Filter "onPremisesSamAccountName eq '$Username'" -ConsistencyLevel eventual -CountVariable count -Property Id, UserPrincipalName | Select-Object -First 1
    if (-not $cloudUser) {
        Write-Log $Request $Username 'Revoke Entra sessions' 'Skipped' 'No cloud account found (not synced yet?)'
        return
    }
    Revoke-MgUserSignInSession -UserId $cloudUser.Id | Out-Null
    Write-Log $Request $Username 'Revoke Entra sessions' 'Success' $cloudUser.UserPrincipalName
}


# ---- connect to Microsoft Graph (for revoking sessions) ----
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

    if ($r.Action -ne 'Transfer' -and $r.Action -ne 'Reconcile') {
        Write-Log $r '' 'Check action' 'Skipped' 'Not a Transfer or Reconcile request'
        continue
    }
    if (-not $r.TicketID) {
        Write-Log $r '' 'Check ticket' 'Rejected' 'No ticket number. Every change needs an approved request.'
        continue
    }

    # find the person by employee ID
    $user = Get-ADUser -Filter "EmployeeID -eq '$($r.EmployeeID)'" -Properties MemberOf, Title, Department
    if (-not $user) {
        Write-Log $r '' 'Find account' 'Rejected' 'No account found for this employee ID.'
        continue
    }
    $username = $user.SamAccountName

    if (-not $user.Enabled) {
        Write-Log $r $username 'Find account' 'Rejected' 'Account is disabled (terminated). A rehire needs a new Hire request.'
        continue
    }

    # look up the NEW role
    $role = $roles[$r.JobTitle]
    if (-not $role -or $role.Department -ne $r.Department) {
        Write-Log $r $username 'Check role' 'Rejected' "'$($r.JobTitle)' in $($r.Department) is not a valid role in the matrix."
        continue
    }

    # what do they have now vs what does the new role need?
    $currentGroups = @($user.MemberOf | ForEach-Object { (Get-ADGroup $_).Name })
    $newGroups     = @($role.Groups -split ';')
    $toRemove      = @($currentGroups | Where-Object { ($allRoleGroups -contains $_) -and ($newGroups -notcontains $_) })
    $toAdd         = @($newGroups | Where-Object { $currentGroups -notcontains $_ })

    $newOU     = $settings.DepartmentOUs[$r.Department]
    $currentOU = $user.DistinguishedName -replace '^CN=[^,]+,', ''

    $nothingToDo = ($toRemove.Count -eq 0) -and ($toAdd.Count -eq 0) -and
                   ($user.Title -eq $r.JobTitle) -and ($currentOU -eq $newOU)
    if ($nothingToDo) {
        Write-Log $r $username 'Compare access' 'Skipped' 'Access already matches the role. Nothing to change.'
        continue
    }

    Write-Log $r $username 'Access before change' 'Info' ($currentGroups -join '; ')

    $plan = "remove [$($toRemove -join ', ')], add [$($toAdd -join ', ')], move to $newOU"
    if ($PSCmdlet.ShouldProcess($username, $plan)) {
        try {
            foreach ($g in $toRemove) {
                # look the group up by its Name (what you see in ADUC and the role matrix)
                $group = Get-ADGroup -Filter "Name -eq '$g'"
                Remove-ADGroupMember -Identity $group -Members $username -Confirm:$false
                Write-Log $r $username 'Remove group' 'Success' $g
            }
            foreach ($g in $toAdd) {
                $group = Get-ADGroup -Filter "Name -eq '$g'"
                if (-not $group) { throw "Group '$g' not found in AD. Check role_matrix.csv." }
                Add-ADGroupMember -Identity $group -Members $username
                Write-Log $r $username 'Add group' 'Success' $g
            }

            Set-ADUser -Identity $username -Title $r.JobTitle -Department $r.Department `
                -Description "$($r.Action) via $($r.TicketID) on $(Get-Date -Format 'yyyy-MM-dd')"
            Write-Log $r $username 'Update title and department' 'Success' "$($r.JobTitle), $($r.Department)"

            if ($currentOU -ne $newOU) {
                Move-ADObject -Identity $user.DistinguishedName -TargetPath $newOU
                Write-Log $r $username 'Move OU' 'Success' $newOU
            }

            # access was taken away, so force a fresh sign-in
            if ($toRemove.Count -gt 0) {
                Revoke-CloudSessions $r $username
            }

            $sla = Get-Sla $r
            Write-Log $r $username 'RequestComplete' 'Success' "SLA target $($sla.Target)h" $sla.Hours $sla.Met
        }
        catch {
            Write-Log $r $username 'Error' 'Error' $_.Exception.Message
        }
    }
    else {
        Write-Log $r $username 'Apply new role' 'WhatIf' "Dry run: would $plan"
    }
}

Write-Host "Done. Log file: $logFile"
