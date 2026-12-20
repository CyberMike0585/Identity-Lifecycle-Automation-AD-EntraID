@{
    # ---------------------------------------------------------------
    # Northstar Medical Group - lifecycle engine settings
    # Edit these values to match YOUR domain before the first run.
    # Section 0 of the guide shows how to check each one.
    # ---------------------------------------------------------------

    # On-prem domain
    DomainDN      = 'DC=NMG,DC=com'
    UpnSuffix     = 'NMG.com'
    Company       = 'Northstar Medical Group'

    # Your Entra tenant's initial domain (Section 1). Used for reference in reports.
    TenantDomain  = '<tenant>.onmicrosoft.com'

    # Microsoft Graph app-only sign-in (app registration "NMG Lifecycle Automation")
    # The scripts use these to connect with the certificate, no browser needed.
    # Blank these out before posting the file to GitHub.
    GraphClientId  = 'PASTE-APPLICATION-CLIENT-ID'
    GraphTenantId  = 'PASTE-DIRECTORY-TENANT-ID'
    GraphCertSubject = 'CN=NMG-Lifecycle-Automation'

    # Department name (must match role_matrix.csv) -> OU where those users live
    DepartmentOUs = @{
        'Finance'    = 'OU=Finance,DC=NMG,DC=com'
        'HR'         = 'OU=HR,DC=NMG,DC=com'
        'IT'         = 'OU=IT,DC=NMG,DC=com'
        'Operations' = 'OU=Operations,DC=NMG,DC=com'
    }

    # New OUs created in Section 3
    GroupsOU      = 'OU=Access Groups,DC=NMG,DC=com'
    DisabledOU    = 'OU=Disabled Users,DC=NMG,DC=com'

    # SLA targets in hours, per request type
    SlaHours      = @{
        Hire      = 48
        Transfer  = 24
        Reconcile = 24
        Terminate = 4
    }

    # How long -WaitForCloud waits for Cloud Sync to disable a leaver in Entra ID
    CloudSyncWaitMinutes = 20

    # Output folders
    LogFolder     = 'C:\NMG-Lifecycle\logs'
    ReportFolder  = 'C:\NMG-Lifecycle\reports'
}
