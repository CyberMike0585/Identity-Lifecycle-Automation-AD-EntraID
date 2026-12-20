# ==========================================================
# Get-NMGIdentityReport.ps1
# Northstar Medical Group - identity compliance report
#
# Compares what every account HAS in AD to what its job title
# SHOULD have in the role matrix, and lists the problems:
#
#   Critical  EnabledInDisabledOU  enabled account sitting in Disabled Users
#   Critical  CloudStillEnabled    disabled in AD, still enabled in Entra (-IncludeCloud)
#   High      ExcessAccess         has groups the role doesn't give (access creep)
#   High      NoRoleMapping        job title isn't in the role matrix
#   High      DisabledWithAccess   disabled account still in groups
#   Medium    UnmanagedAccount     enabled account with no employee ID (no HR record)
#   Medium    MissingAccess        role gives a group the user doesn't have
#   Medium    WrongOU              account isn't in its department's OU
#   Low       DisabledOutsideOU    disabled account not moved to Disabled Users
#
# Also summarises the audit log: requests per type, SLA met %, rejections, errors.
# Saves a CSV and an HTML report in the reports folder.
#
# How to run:
#   .\Get-NMGIdentityReport.ps1
#   .\Get-NMGIdentityReport.ps1 -IncludeCloud
# ==========================================================

param(
    [switch]$IncludeCloud
)

$ErrorActionPreference = 'Stop'
Import-Module ActiveDirectory

$settings = Import-PowerShellDataFile "$PSScriptRoot\..\config\nmg-settings.psd1"
if (-not (Test-Path $settings.ReportFolder)) { New-Item -ItemType Directory -Path $settings.ReportFolder | Out-Null }

$roles = @{}
foreach ($row in Import-Csv "$PSScriptRoot\..\config\role_matrix.csv") {
    $roles[$row.JobTitle] = $row
}

$findings = @()

# adds one problem to the list
function Add-Finding($Severity, $Type, $User, $Detail, $Fix) {
    $script:findings += [pscustomobject]@{
        Severity       = $Severity
        Finding        = $Type
        Username       = $User.SamAccountName
        Name           = $User.Name
        EmployeeID     = $User.EmployeeID
        Title          = $User.Title
        Detail         = $Detail
        Recommendation = $Fix
    }
}


# ---- 1. get every account in the department OUs and Disabled Users ----
$searchOUs = @($settings.DepartmentOUs.Values) + $settings.DisabledOU
$users = @()
foreach ($ou in $searchOUs) {
    $users += Get-ADUser -SearchBase $ou -Filter * -Properties EmployeeID, Title, Department, MemberOf, Enabled
}

# ---- 2. optional: get the cloud accounts so we can compare ----
$cloudUsers = @{}
if ($IncludeCloud) {
    Import-Module Microsoft.Graph.Users
    if (-not (Get-MgContext)) {
        # sign in as the app registration, using the certificate on this server (no browser)
        $thumb = (Get-ChildItem Cert:\CurrentUser\My | Where-Object { $_.Subject -eq $settings.GraphCertSubject } | Select-Object -First 1).Thumbprint
        if (-not $thumb) { throw "Certificate $($settings.GraphCertSubject) not found in your certificate store." }
        Connect-MgGraph -ClientId $settings.GraphClientId -TenantId $settings.GraphTenantId -CertificateThumbprint $thumb -NoWelcome
    }
    $count = $null
    $synced = Get-MgUser -All -Filter 'onPremisesSyncEnabled eq true' -ConsistencyLevel eventual -CountVariable count `
        -Property Id, UserPrincipalName, AccountEnabled, OnPremisesSamAccountName
    foreach ($c in $synced) { $cloudUsers[$c.OnPremisesSamAccountName] = $c }
}

# ---- 3. check every account ----
foreach ($u in $users) {
    $groups = @($u.MemberOf | ForEach-Object { (Get-ADGroup $_).Name })
    $ou = $u.DistinguishedName -replace '^CN=[^,]+,', ''
    $inDisabledOU = ($ou -eq $settings.DisabledOU)

    if ($u.Enabled) {

        if ($inDisabledOU) {
            Add-Finding 'Critical' 'EnabledInDisabledOU' $u 'Enabled account in the Disabled Users OU (re-enabled leaver?).' 'Check with HR. Disable unless there is a rehire ticket.'
        }

        # no employee ID = nobody in HR owns this account
        if (-not $u.EmployeeID) {
            Add-Finding 'Medium' 'UnmanagedAccount' $u 'No employee ID, so it is not tied to an HR record or ticket.' 'Find the owner. Bring it under the lifecycle process or disable it.'
            continue
        }

        $role = $roles[$u.Title]
        if (-not $role) {
            Add-Finding 'High' 'NoRoleMapping' $u "Title '$($u.Title)' is not in the role matrix." 'Fix the title or add the role to the matrix.'
            continue
        }

        $shouldHave = @($role.Groups -split ';')
        $extra   = @($groups | Where-Object { $shouldHave -notcontains $_ })
        $missing = @($shouldHave | Where-Object { $groups -notcontains $_ })

        if ($extra.Count -gt 0) {
            Add-Finding 'High' 'ExcessAccess' $u "Not part of role '$($u.Title)': $($extra -join ', ')" 'Remove with a Reconcile request, or document an approved exception.'
        }
        if ($missing.Count -gt 0) {
            Add-Finding 'Medium' 'MissingAccess' $u "Role gives but user lacks: $($missing -join ', ')" 'Run a Reconcile request.'
        }

        $expectedOU = $settings.DepartmentOUs[$role.Department]
        if (-not $inDisabledOU -and $ou -ne $expectedOU) {
            Add-Finding 'Medium' 'WrongOU' $u "In $ou, should be in $expectedOU" 'Move the account so the right policies apply (same issue as Phase 1 ticket NMG-0047).'
        }
    }
    else {
        if ($groups.Count -gt 0) {
            Add-Finding 'High' 'DisabledWithAccess' $u "Disabled but still in: $($groups -join ', ')" 'Remove all group memberships.'
        }
        if (-not $inDisabledOU) {
            Add-Finding 'Low' 'DisabledOutsideOU' $u "Disabled account still in $ou" 'Move it to the Disabled Users OU.'
        }
        if ($IncludeCloud -and $cloudUsers[$u.SamAccountName] -and $cloudUsers[$u.SamAccountName].AccountEnabled) {
            Add-Finding 'Critical' 'CloudStillEnabled' $u 'Disabled in AD but still enabled in Entra ID.' 'Check Cloud Sync, use Provision on demand, revoke sessions.'
        }
    }
}

# ---- 4. numbers from the audit log ----
$logFile = Join-Path $settings.LogFolder 'lifecycle-audit-log.csv'
$log = @()
if (Test-Path $logFile) {
    $log = @(Import-Csv $logFile | Where-Object { $_.Result -ne 'WhatIf' })
}
$done = @($log | Where-Object { $_.Step -eq 'RequestComplete' })

$slaTable = @()
foreach ($type in 'Hire', 'Transfer', 'Reconcile', 'Terminate') {
    $these = @($done | Where-Object { $_.Action -eq $type })
    $metCount = @($these | Where-Object { $_.SlaMet -eq 'Yes' }).Count
    $percent = ''
    $avgHours = ''
    if ($these.Count -gt 0) {
        $percent = [math]::Round(100 * $metCount / $these.Count)
        $timed = @($these | Where-Object { $_.HoursToComplete })
        if ($timed.Count -gt 0) {
            $avgHours = [math]::Round(($timed | ForEach-Object { [double]$_.HoursToComplete } | Measure-Object -Average).Average, 2)
        }
    }
    $slaTable += [pscustomobject]@{
        'Request type'   = $type
        'Completed'      = $these.Count
        'SLA target (h)' = $settings.SlaHours[$type]
        'Avg hours'      = $avgHours
        'SLA met %'      = $percent
    }
}
$rejected = @($log | Where-Object { $_.Result -eq 'Rejected' } | Select-Object Timestamp, TicketID, Action, EmployeeID, Detail)
$errors   = @($log | Where-Object { $_.Result -eq 'Error' }    | Select-Object Timestamp, TicketID, Action, SamAccountName, Detail)

$enabled = @($users | Where-Object { $_.Enabled })
$summary = [pscustomobject]@{
    'Accounts checked'          = $users.Count
    'Enabled'                   = $enabled.Count
    'Managed (has employee ID)' = @($enabled | Where-Object { $_.EmployeeID }).Count
    'Unmanaged'                 = @($enabled | Where-Object { -not $_.EmployeeID }).Count
    'Findings'                  = $findings.Count
    'Critical + High'           = @($findings | Where-Object { $_.Severity -eq 'Critical' -or $_.Severity -eq 'High' }).Count
}

# ---- 5. save CSV and HTML ----
$order = @{ Critical = 1; High = 2; Medium = 3; Low = 4 }
$findings = @($findings | Sort-Object { $order[$_.Severity] }, Finding, Username)

$date = Get-Date -Format 'yyyy-MM-dd_HHmm'
$csvPath  = Join-Path $settings.ReportFolder "findings_$date.csv"
$htmlPath = Join-Path $settings.ReportFolder "identity-report_$date.html"
$findings | Export-Csv $csvPath -NoTypeInformation

# turns a list into an HTML table, or a message if the list is empty
function Get-HtmlTable($Data, $EmptyMessage) {
    if (@($Data).Count -eq 0) { return "<p>$EmptyMessage</p>" }
    return ($Data | ConvertTo-Html -Fragment) -join "`n"
}

$style = @'
<style>
body  { font-family: Segoe UI, Arial, sans-serif; margin: 30px; color: #222; }
h1    { font-size: 22px; }
h2    { font-size: 16px; margin-top: 26px; }
table { border-collapse: collapse; font-size: 13px; }
th    { background: #1f3a5f; color: white; text-align: left; padding: 6px 10px; }
td    { border-bottom: 1px solid #ddd; padding: 6px 10px; }
</style>
'@

$body = "<h1>Northstar Medical Group - Identity Compliance Report</h1>"
$body += "<p>Run on $(Get-Date -Format 'yyyy-MM-dd HH:mm') by $env:USERNAME. Compared against role_matrix.csv.</p>"
$body += "<h2>Summary</h2>" + (Get-HtmlTable $summary 'No data')
$body += "<h2>Findings</h2>" + (Get-HtmlTable $findings 'No findings. Every account matches its role.')
$body += "<h2>Lifecycle requests and SLA</h2>" + (Get-HtmlTable $slaTable 'No completed requests yet.')
$body += "<h2>Rejected requests</h2>" + (Get-HtmlTable $rejected 'None')
$body += "<h2>Errors</h2>" + (Get-HtmlTable $errors 'None')

ConvertTo-Html -Head $style -Body $body -Title 'NMG Identity Report' | Out-File $htmlPath -Encoding utf8

# ---- 6. show it on screen too ----
$summary | Format-List
if ($findings.Count -gt 0) {
    $findings | Format-Table Severity, Finding, Username, Detail -AutoSize -Wrap
}
Write-Host "CSV report:  $csvPath"
Write-Host "HTML report: $htmlPath"
