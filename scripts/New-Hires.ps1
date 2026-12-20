# ==========================================================
# New-Hires.ps1
# Northstar Medical Group - JOINER script
#
# Reads HR hire requests from a CSV file and creates the AD accounts.
# Access comes ONLY from the role matrix (job title -> groups).
#
# Checks before creating anyone:
#   - request must have a ticket number
#   - job title must exist in the role matrix
#   - department must match the role
#   - employee ID must not already have an account (no duplicates)
#
# Every step is written to logs\lifecycle-audit-log.csv
#
# How to run:
#   .\New-Hires.ps1 -WhatIf      (dry run, changes nothing)
#   .\New-Hires.ps1              (real run)
# ==========================================================

[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$CsvFile = "$PSScriptRoot\..\data\hr_changes_run1_joiners.csv"
)

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

# ---- load settings and role matrix ----
$settings = Import-PowerShellDataFile "$PSScriptRoot\..\config\nmg-settings.psd1"

$roles = @{}
foreach ($row in Import-Csv "$PSScriptRoot\..\config\role_matrix.csv") {
    $roles[$row.JobTitle] = $row     # look up a role by job title
}

# make sure the log folder exists
if (-not (Test-Path $settings.LogFolder)) {
    New-Item -ItemType Directory -Path $settings.LogFolder -WhatIf:$false | Out-Null
}
$logFile = Join-Path $settings.LogFolder 'lifecycle-audit-log.csv'


# ---- functions ----

# writes one line to the audit log and shows it on screen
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

# random temporary password (never shown or logged)
# note: Get-Random is fine for a lab, a real system would use a stronger generator
function New-RandomPassword {
    $chars = 'abcdefghjkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789!@#$%'
    $random = -join (1..20 | ForEach-Object { $chars[(Get-Random -Maximum $chars.Length)] })
    return ConvertTo-SecureString ('Nm9!' + $random) -AsPlainText -Force
}

# how many hours since the request came in, and did we meet the SLA?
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


# ---- main ----
$requests = Import-Csv $CsvFile
Write-Host "Processing $($requests.Count) request(s) from $CsvFile"

foreach ($r in $requests) {

    # this script only does hires
    if ($r.Action -ne 'Hire') {
        Write-Log $r '' 'Check action' 'Skipped' 'Not a Hire request, use the mover or leaver script'
        continue
    }

    # check 1: ticket number
    if (-not $r.TicketID) {
        Write-Log $r '' 'Check ticket' 'Rejected' 'No ticket number. Every change needs an approved request.'
        continue
    }

    # check 2: job title must be in the role matrix
    $role = $roles[$r.JobTitle]
    if (-not $role) {
        Write-Log $r '' 'Check role' 'Rejected' "Job title '$($r.JobTitle)' is not in the role matrix. No access granted."
        continue
    }

    # check 3: department must match the role
    if ($role.Department -ne $r.Department) {
        Write-Log $r '' 'Check role' 'Rejected' "'$($r.JobTitle)' belongs to $($role.Department), not $($r.Department)."
        continue
    }

    # check 4: no duplicate accounts
    $existing = Get-ADUser -Filter "EmployeeID -eq '$($r.EmployeeID)'"
    if ($existing) {
        Write-Log $r $existing.SamAccountName 'Check duplicate' 'Skipped' 'This employee already has an account.'
        continue
    }

    # username = first initial + last name (Jane Cooper = jcooper)
    $username = ($r.FirstName.Substring(0, 1) + $r.LastName).ToLower() -replace '[^a-z0-9]', ''
    $base = $username
    $number = 2
    while (Get-ADUser -Filter "SamAccountName -eq '$username'") {
        $username = "$base$number"      # jcooper taken? try jcooper2
        $number++
    }

    $fullName = "$($r.FirstName) $($r.LastName)"
    $ou = $settings.DepartmentOUs[$r.Department]
    $groups = $role.Groups -split ';'

    if ($PSCmdlet.ShouldProcess($fullName, "Create $username in $ou and add to $($groups -join ', ')")) {
        try {
            New-ADUser -Name $fullName `
                -GivenName $r.FirstName `
                -Surname $r.LastName `
                -DisplayName $fullName `
                -SamAccountName $username `
                -UserPrincipalName "$username@$($settings.UpnSuffix)" `
                -EmployeeID $r.EmployeeID `
                -Title $r.JobTitle `
                -Department $r.Department `
                -Company $settings.Company `
                -Path $ou `
                -AccountPassword (New-RandomPassword) `
                -ChangePasswordAtLogon $true `
                -Enabled $true `
                -Description "Hired via $($r.TicketID) on $(Get-Date -Format 'yyyy-MM-dd')"
            Write-Log $r $username 'Create account' 'Success' $ou

            foreach ($g in $groups) {
                # look the group up by its Name (what you see in ADUC and the role matrix)
                $group = Get-ADGroup -Filter "Name -eq '$g'"
                if (-not $group) { throw "Group '$g' not found in AD. Check role_matrix.csv." }
                Add-ADGroupMember -Identity $group -Members $username
                Write-Log $r $username 'Add to group' 'Success' $g
            }

            $sla = Get-Sla $r
            Write-Log $r $username 'RequestComplete' 'Success' "SLA target $($sla.Target)h" $sla.Hours $sla.Met
        }
        catch {
            Write-Log $r $username 'Error' 'Error' $_.Exception.Message
        }
    }
    else {
        Write-Log $r $username 'Create account' 'WhatIf' 'Dry run, nothing changed'
    }
}

Write-Host "Done. Log file: $logFile"
