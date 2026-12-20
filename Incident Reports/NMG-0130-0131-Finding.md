[NMG-0130-0131-Finding.md](https://github.com/user-attachments/files/36623048/NMG-0130-0131-Finding.md)
# Finding Report: NMG-0130 and NMG-0131

**Lab:** Northstar Medical Group (NMG.com AD + Entra ID)
**Date:** December 19, 2026
**Written by:** Michael Gilles
**Status:** Closed. NMG-0130 fixed, NMG-0131 disabled and waiting on an owner.

> Note: I set up both of these problems on purpose to test if my compliance report would catch changes made outside the normal process.

---

## 1. Summary

My compliance report (`Get-NMGIdentityReport.ps1`) found two accounts that didn't match what they should have:

| Ticket | Account | What was wrong | Severity |
|---|---|---|---|
| NMG-0130 | lchen (Liam Chen, Operations Coordinator) | In the `APP-PayrollPortal` group, but his job doesn't need it | High |
| NMG-0131 | tcontractor (Temp Contractor) | Enabled account with no employee ID or HR record | Medium |

Neither change was made through a ticket.

## 2. How it was found

The report checks every AD account against the role matrix and HR data, and also checks the matching account in Entra ID.

These are the rows from `reports\findings_2026-12-19_1713.csv` (report run on Dec 19 at 5:13 PM):

```
"High","ExcessAccess","lchen","Liam Chen","E1004","Operations Coordinator","Not part of role 'Operations Coordinator': APP-PayrollPortal","Remove with a Reconcile request, or document an approved exception."
"Medium","UnmanagedAccount","tcontractor","Temp Contractor",,,"No employee ID, so it is not tied to an HR record or ticket.","Find the owner. Bring it under the lifecycle process or disable it."
```

## 3. Why it matters

- **lchen:** Liam works in Operations but could sign in to the payroll app, which has salary and personal info for every employee. He has no reason to see that.
- **tcontractor:** nobody owns this account, but it could still sign in to AD, and through Cloud Sync, to Entra ID and any apps its groups have. If someone used it, nobody would notice.
- **HIPAA:** Northstar handles patient health info, and HIPAA says people should only have the access they need for their job. Both of these break that.

## 4. Root cause

Both changes were made directly in Active Directory instead of through my lifecycle scripts. The scripts only give access from the role matrix and only run with a ticket number, but nothing stops someone with admin rights in AD from going around them.

## 5. What I did to fix it

**NMG-0130 (lchen):** I ran a Reconcile request through `Move-Employee.ps1`. It compared Liam's groups to what an Operations Coordinator should have and removed `APP-PayrollPortal`. He kept his normal `Operations-Users` access, and his Entra sessions were revoked so he couldn't stay signed in to the payroll app.

From `logs\lifecycle-audit-log.csv`:

```
"2026-12-19 17:15:54","NMG-0130","Reconcile","E1004","lchen","Access before change","Info","APP-PayrollPortal; Operations-Users"
"2026-12-19 17:15:54","NMG-0130","Reconcile","E1004","lchen","Remove group","Success","APP-PayrollPortal"
"2026-12-19 17:15:55","NMG-0130","Reconcile","E1004","lchen","Revoke Entra sessions","Success"
"2026-12-19 17:15:55","NMG-0130","Reconcile","E1004","lchen","RequestComplete","Success","SLA target 24h","482.27","No"
```

It was found at 5:13 and fixed at 5:15, so about 3 minutes.

The log says the SLA was missed (482 hours), but that's my mistake with the test data, not a real delay. I didn't update the request date in the test file before running it. In a real company that date would come from the ticketing system.

**NMG-0131 (tcontractor):** I disabled it instead of deleting it, since nobody had confirmed it wasn't needed. If you delete an account and it turns out someone needed it, it's a lot harder to get back.

```powershell
Disable-ADAccount -Identity tcontractor
Set-ADUser -Identity tcontractor -Description "DISABLED <date> via NMG-0131. Orphaned account, no HR record. Pending owner confirmation."
Get-ADUser tcontractor | Move-ADObject -TargetPath 'OU=Disabled Users,DC=NMG,DC=com'
```

**Checking the fix:** when I ran the report again, it flagged tcontractor as **Critical** because the account was disabled in AD but still enabled in Entra. Cloud Sync just hadn't caught up yet.

From `reports\findings_2026-12-19_1717.csv`:

```
"Critical","CloudStillEnabled","tcontractor","Temp Contractor",,,"Disabled in AD but still enabled in Entra ID.","Check Cloud Sync, use Provision on demand, revoke sessions."
```

After sync caught up, the final report had 0 Critical or High findings. The only things left were my Phase 1 users with no employee IDs, which are a separate backlog.

## 6. How to stop it happening again

- Run the report on a schedule (weekly with Task Scheduler) so problems get caught within days instead of at the next audit.
- Only let the IAM team change who's in the `APP-` groups.
- When disabling an account urgently, also revoke its sessions or disable it directly in Entra. Waiting for Cloud Sync can leave it active in the cloud for 15+ minutes.
- In a real company, use Entra ID access reviews so app owners regularly confirm who should still have access.

## 7. What I learned

My scripts only control changes that go through them. Anyone with admin rights can still make changes by hand, so you need something like this report to catch those. The tcontractor result also showed me that "disabled in AD" doesn't mean someone is locked out everywhere until the cloud catches up.
