# Finding Report: NMG-0130 / NMG-0131

**Environment:** Northstar Medical Group lab (NMG.com AD + Entra ID tenant)
**Report date:** December 2026
**Prepared by:** Michael Gilles
**Status:** Closed (NMG-0130 remediated, NMG-0131 contained, pending owner confirmation)

> Lab note: both issues were planted on purpose to test whether the compliance report would catch changes made outside the normal process.

---

## 1. Summary

The identity compliance report (`Get-NMGIdentityReport.ps1`) found two accounts that didn't match the approved access model:

| Ticket | Account | Finding | Severity |
|---|---|---|---|
| NMG-0130 | lchen (Liam Chen, Operations Coordinator) | ExcessAccess: member of `APP-PayrollPortal`, which his role doesn't include | High |
| NMG-0131 | tcontractor (Temp Contractor) | UnmanagedAccount: enabled account with no employee ID or HR record | Medium |

Neither account was created or changed through a ticket.

## 2. Detection

Both were picked up by the compliance report, which compares every AD account against the role matrix (`role_matrix.csv`) and HR data, and checks the matching cloud account in Entra ID.

Rows from `reports\findings_2026-12-19_1713.csv` (report run Dec 19, 2026, 17:13):

```
"High","ExcessAccess","lchen","Liam Chen","E1004","Operations Coordinator","Not part of role 'Operations Coordinator': APP-PayrollPortal","Remove with a Reconcile request, or document an approved exception."
"Medium","UnmanagedAccount","tcontractor","Temp Contractor",,,"No employee ID, so it is not tied to an HR record or ticket.","Find the owner. Bring it under the lifecycle process or disable it."
```

Verification run, `reports\findings_2026-12-19_1717.csv` (after containment, before Cloud Sync caught up):

```
"Critical","CloudStillEnabled","tcontractor","Temp Contractor",,,"Disabled in AD but still enabled in Entra ID.","Check Cloud Sync, use Provision on demand, revoke sessions."
```

## 3. Impact

- **lchen:** an Operations user could sign in to the Northstar Payroll Portal through SSO. Payroll holds salary and personal employee data he has no job reason to see.
- **tcontractor:** an account nobody owns could sign in to AD and, through Cloud Sync, to Entra ID and any app assigned to its groups. Nobody would notice if it was used, since it isn't tied to a person or a ticket.
- **Compliance:** Northstar handles patient health information. HIPAA's minimum necessary rule says access should be limited to what a person needs for their job. Both accounts broke that rule.

## 4. Root Cause

Both changes were made directly in Active Directory (ADUC / PowerShell) instead of going through the ticketed lifecycle scripts. The scripts only grant access that's in the role matrix and only act on requests with a ticket number, but nothing stops an admin with AD rights from going around them.

## 5. Remediation

**NMG-0130 (lchen):** ran a Reconcile request through `Move-Employee.ps1`. The script compared Liam's groups to the role matrix for Operations Coordinator and removed `APP-PayrollPortal`. His normal access (`Operations-Users`) was kept, and his Entra sessions were revoked so any open Payroll Portal sign-in couldn't carry on.

From `logs\lifecycle-audit-log.csv`:

```
"2026-12-19 17:15:54","NMG-0130","Reconcile","E1004","lchen","Access before change","Info","APP-PayrollPortal; Operations-Users"
"2026-12-19 17:15:54","NMG-0130","Reconcile","E1004","lchen","Remove group","Success","APP-PayrollPortal"
"2026-12-19 17:15:55","NMG-0130","Reconcile","E1004","lchen","Revoke Entra sessions","Success"
"2026-12-19 17:15:55","NMG-0130","Reconcile","E1004","lchen","RequestComplete","Success","SLA target 24h","482.27","No"
```

Detected at 17:13, fixed at 17:15, so about 3 minutes from finding to fix.

The log marks the SLA as missed (482 hours). That's a lab data issue, not a real delay: the `RequestedAt` date in the test request file was set weeks before the lab was run. In production that date would come from the ticketing system when the finding was raised.

**NMG-0131 (tcontractor):** contained rather than deleted, since no owner had confirmed it wasn't needed:

```powershell
Disable-ADAccount -Identity tcontractor
Set-ADUser -Identity tcontractor -Description "DISABLED <date> via NMG-0131. Orphaned account, no HR record. Pending owner confirmation."
Get-ADUser tcontractor | Move-ADObject -TargetPath 'OU=Disabled Users,DC=NMG,DC=com'
```

**Verification:** reran the report. The first rerun flagged tcontractor as **CloudStillEnabled (Critical)** because Cloud Sync hadn't pushed the disable to Entra ID yet. After sync caught up, the final run showed 0 Critical/High findings. Only the Phase 1 legacy accounts (no employee ID) were left, and they're tracked separately.

## 6. Prevention

- **Run the report on a schedule** (weekly with Task Scheduler) so drift gets caught in days instead of at the next audit.
- **Limit who can change `APP-` group membership** to the IAM team, using delegated permissions on the Access Groups OU.
- **Cut cloud access right away on containment.** The sync delay means a disabled AD account can stay live in Entra for 15+ minutes. For urgent cases, revoke sessions or disable the account directly in Entra too.
- **In production**, use Entra ID access reviews so app owners recertify who has access on a regular basis.

## 7. Lessons Learned

Automation only covers what goes through it. A detective control like this report is what catches the changes people make around the process, and the sync-gap finding showed that "disabled in AD" doesn't mean "locked out everywhere" until the cloud catches up.
