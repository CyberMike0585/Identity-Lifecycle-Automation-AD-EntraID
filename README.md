# Identity Lifecycle Automation (AD + Entra ID)

Automated joiner, mover and leaver lifecycle for a hybrid Active Directory and Microsoft Entra ID environment, with SSO, MFA and compliance reporting.

**Northstar Medical Group, Phase 2.** [Phase 1](https://github.com/CyberMike0585/Basic-Employee-Onboarding-AD-RBAC-) rebuilt the AD structure (OUs, security groups, RBAC). Phase 2 automates who gets access, when it changes, and when it's removed, on-prem and in the cloud.

---

## Video Walkthrough

*Coming soon.*

---

## Problem Statement

After Phase 1, Northstar had a clean AD structure, but the access lifecycle was still manual:

- New hires waited on someone to create accounts and pick groups by hand, so two people in the same job could end up with different access.
- Transfers only ever added access. Nobody removed the old groups, so people built up access they no longer needed.
- Leavers were disabled in AD, but their cloud sessions stayed active, so they could keep using cloud apps after they left.
- There was no record of who requested a change, who made it, or how long it took.

For a healthcare company handling patient data, that means HIPAA exposure. Access has to be limited to what each person needs for their job, and you have to be able to prove it.

## Solution Overview

I connected the on-prem domain (NMG.com) to a Microsoft Entra ID tenant with Entra Cloud Sync and built a set of PowerShell scripts that handle the full lifecycle from HR request files:

- **Joiners** (`New-Hires.ps1`): create the account in the right OU and grant access only from a role matrix. Unknown job titles are rejected, not guessed.
- **Movers** (`Move-Employee.ps1`): remove the old role's access, grant the new role's access, move the OU, and revoke cloud sessions.
- **Leavers** (`Remove-Employee.ps1`): disable, revoke Entra sessions through Microsoft Graph, scramble the password, remove all groups, stamp the description, move to Disabled Users, and confirm the cloud account is disabled.
- **Compliance report** (`Get-NMGIdentityReport.ps1`): compares every account to the role matrix and flags excess access, orphaned accounts, and accounts disabled on-prem but still live in the cloud.

Every action needs a ticket number, supports a `-WhatIf` dry run, and is written to an audit log with SLA timing.

On the cloud side, a SAML app (Northstar Payroll Portal) is assigned by group only, and a Conditional Access policy requires MFA for everyone except a break-glass account.

---

## Architecture

```mermaid
flowchart LR
  HR[HR change file<br/>ticket + action] --> ENG[My PowerShell scripts]
  RM[role_matrix.csv] --> ENG
  ENG -->|create / update / disable| AD[(NMG.com AD)]
  ENG -->|revoke sessions| GRAPH[Microsoft Graph]
  ENG --> LOG[Audit log + SLA]
  AD --> AGENT[Cloud Sync agent] --> ENTRA[(Entra ID tenant)]
  GRAPH --> ENTRA
  ENTRA -->|SAML + CA MFA| APP[Northstar Payroll Portal]
  AD --> REP[Get-NMGIdentityReport.ps1]
  ENTRA --> REP
```

## Access Model

Access comes from the job title, never from who's asking. The role matrix (`config/role_matrix.csv`):

| Job Title | Department | Groups |
|---|---|---|
| HR Coordinator | HR | HR-Users |
| HR Payroll Specialist | HR | HR-Users, APP-PayrollPortal |
| HR Manager | HR | HR-Users, APP-PayrollPortal |
| Accountant | Finance | Finance-Users, APP-FinanceERP |
| Finance Manager | Finance | Finance-Users, APP-FinanceERP, APP-PayrollPortal |
| IT Support Analyst | IT | IT-Users, APP-ITSM |
| Operations Coordinator | Operations | Operations-Users |
| Operations Manager | Operations | Operations-Users, APP-FinanceERP |

`*-Users` groups are birthright access for the department. `APP-*` groups grant access to a specific application and live in their own `Access Groups` OU.

## Controls Demonstrated

| Control | Type | Where it lives | Evidence |
|---|---|---|---|
| Every change needs a ticket | Preventive | All lifecycle scripts | Audit log |
| Access only from the role matrix | Preventive | `New-Hires.ps1` | NMG-0105 rejected |
| No duplicate accounts | Preventive | Joiner duplicate check | Idempotent rerun |
| Old access removed on transfer | Preventive | `Move-Employee.ps1` | NMG-0110, AADSTS50105 |
| Leaver cut off on-prem and in cloud | Corrective | `Remove-Employee.ps1` + Graph revoke | NMG-0120 |
| App access by group, assignment required | Preventive | Entra enterprise app | Liam denied |
| MFA for all users, break-glass excluded | Preventive | Conditional Access NMG-CA01 | Policy On |
| Access drift and orphan detection | Detective | `Get-NMGIdentityReport.ps1` | Findings report |
| SLA measurement | Monitoring | Audit log + report | SLA table |

---

## Test Scenarios and Results

| Ticket | Scenario | Expected | Result |
|---|---|---|---|
| NMG-0101 to 0104 | Four new hires (HR, Finance, IT, Operations) | Accounts in the right OU with role-matrix groups, synced to Entra | Pass |
| NMG-0105 | New hire with job title "Payroll Wizard" | Rejected, no account, no access | Pass |
| NMG-0106 | Incident: group adds silently failed (see Lessons Learned) | Root cause found, access fixed through a Reconcile ticket | Pass |
| NMG-0110 | Maya Patel moves from HR Payroll Specialist to Operations Coordinator | Loses HR-Users and APP-PayrollPortal, gains Operations-Users, blocked from Payroll Portal | Pass |
| NMG-0111 | Daniel Okafor promoted to Finance Manager | Gains APP-PayrollPortal | Pass |
| NMG-0120 | Daniel Okafor terminated | Disabled on-prem and in Entra, sessions revoked, all groups removed | Pass (cloud disabled 17.5 min after AD) |
| NMG-0130 | Planted: Liam Chen added to APP-PayrollPortal outside the process | Report flags ExcessAccess, Reconcile removes it | Pass |
| NMG-0131 | Planted: orphaned "Temp Contractor" account | Report flags it, account contained | Pass |

Full write-up of the planted findings: [Incident Reports/NMG-0130-0131-Finding.md](Incident%20Reports/NMG-0130-0131-Finding.md)

---

## Walkthrough

### 1. Starting point and access groups

Inventory of the Phase 1 domain, then the three `APP-` groups created in their own OU.

![AD inventory](Screenshots/P2-00-01-ad-inventory.png)
![ADUC before](Screenshots/P2-00-02-aduc-before.png)
![Create app groups](Screenshots/P2-01-01-create-app-groups.png)
![App groups verified](Screenshots/P2-01-02-app-groups-verified.png)

### 2. Entra ID tenant

Cost guardrail first ($3 budget, no Azure resources created), then the tenant and admin accounts: a named Global Admin and a break-glass account.

![Budget alert](Screenshots/P2-02-01-budget-alert.png)
![Tenant overview](Screenshots/P2-02-02-tenant-overview.png)
![Admin accounts](Screenshots/P2-02-03-admin-accounts.png)

### 3. Entra Cloud Sync

Provisioning agent installed on the DC (runs as a gMSA), scoped to the department OUs, Access Groups and Disabled Users only.

![Agent installed](Screenshots/P2-03-01-agent-installed.png)
![Agent services](Screenshots/P2-03-02-agent-services.png)
![Agent active](Screenshots/P2-03-03-agent-active.png)
![Scoping filters](Screenshots/P2-03-04-scoping-filters.png)
![Provision on demand](Screenshots/P2-03-05-provision-on-demand.png)
![Synced users](Screenshots/P2-03-06-synced-users.png)
![Synced groups](Screenshots/P2-03-07-synced-groups.png)

### 4. Joiners

Graph connects app-only with a certificate and only two permissions (`User.Read.All`, `User.RevokeSessions.All`). New hires land in the right OU with an employee ID, a ticket stamped in the description, and a synced cloud account. The rejected "Payroll Wizard" request is in the audit log, and rerunning the same file changes nothing.

![Graph connected app-only](Screenshots/P2-04-01-graph-connected-app-only.png)
![New hires in AD](Screenshots/P2-04-02-new-hires-in-ad.png)
![Maya ADUC properties](Screenshots/P2-04-03-maya-aduc-properties.png)
![Audit log rejected](Screenshots/P2-04-04-audit-log-rejected.png)
![Maya synced to Entra](Screenshots/P2-04-05-maya-synced-to-entra.png)
![Rerun idempotent](Screenshots/P2-04-06-rerun-idempotent.png)
![Group name mismatch](Screenshots/P2-04-07-group-name-mismatch.png)

### 5. SSO and MFA

Northstar Payroll Portal is a SAML app with "assignment required" turned on and access granted only through `APP-PayrollPortal`. Maya (HR Payroll Specialist) gets in. Liam (Operations) is blocked with AADSTS50105. Conditional Access requires MFA for all users, with the break-glass account excluded.

![P2 trial](Screenshots/P2-05-01-p2-trial-active.png)
![App properties](Screenshots/P2-05-02-app-properties.png)
![SAML config](Screenshots/P2-05-03-saml-config.png)
![CA policy on](Screenshots/P2-05-04-ca-policy-on.png)
![Maya My Apps tile](Screenshots/P2-05-05-maya-myapps-tile.png)
![Maya SSO success](Screenshots/P2-05-06-maya-sso-success.png)
![Liam denied](Screenshots/P2-05-07-liam-denied-aadsts50105.png)
![Sign-in logs](Screenshots/P2-05-08-signin-logs.png)

### 6. Movers and leaver

Maya transfers to Operations and loses payroll access, so the same app that let her in now blocks her. Daniel is promoted and gains it, then is terminated. The leaver run records his access first, disables him before the cleanup steps, and waits until Entra confirms the cloud account is disabled.

![Movers run](Screenshots/P2-06-01-movers-run.png)
![Maya moved to Operations](Screenshots/P2-06-02-maya-moved-to-operations.png)
![Maya denied after move](Screenshots/P2-06-03-maya-denied-after-move.png)
![Daniel gains payroll](Screenshots/P2-06-04-daniel-gains-payroll.png)
![Leaver run](Screenshots/P2-06-05-leaver-run.png)
![Daniel disabled in Entra](Screenshots/P2-06-06-daniel-disabled-entra.png)
![Daniel disabled in AD](Screenshots/P2-06-07-daniel-disabled-ad.png)

### 7. Compliance report

Baseline report, then two planted problems (a no-ticket payroll grant and an orphaned contractor account), caught, fixed through tickets, and a clean rerun.

![Report baseline](Screenshots/P2-07-01-report-baseline.png)
![Drift detected](Screenshots/P2-07-02-drift-detected.png)
![tcontractor containment](Screenshots/P2-07-03-tcontractor-containment.png)
![Report clean](Screenshots/P2-07-04-report-clean.png)

The 15 remaining Medium findings are the Phase 1 accounts, which were created before employee IDs existed. They're tracked as a backlog: match them to HR records and add employee IDs.

---

## Lessons Learned / Troubleshooting

- **Group adds silently failed (NMG-0106).** The scripts looked groups up by `sAMAccountName`, but two groups from Phase 1 had different pre-Windows 2000 names (`HR- Users`, `Finance Users`). The display names looked right, so nothing seemed wrong until the users had no access. Fixed the names with `Set-ADGroup -SamAccountName`, changed the scripts to look groups up by `Name`, and remediated through a Reconcile ticket.
- **Revoke vs sync timing.** Cloud Sync took 17.5 minutes to disable Daniel in Entra. That's why the leaver revokes sessions through Graph immediately instead of waiting for sync. The compliance report caught the same gap on the contractor account (`CloudStillEnabled`, Critical) until sync caught up.
- **Graph interactive sign-in blocked.** The WAM sign-in window failed on the server and device code sign-in was blocked by security defaults (AADSTS530035). Switched to app-only certificate auth, which is how unattended scripts should authenticate anyway.
- **SAML test app went down.** Microsoft's SAML Toolkit test site started returning errors and then 403 (app stopped). I moved the same enterprise app to the IAMShowcase test service provider, which worked first try.
- **Cloud Sync quarantined after the lab sat off for a week.** The agent service had stopped and the DC's clock was 3 hours off (wrong time zone, no time source). Fixed the time zone, pointed the DC at an NTP source, restarted the agent, and restarted sync.
- **Config overwritten during an update.** Copying new scripts replaced the real settings file with placeholders, so Graph auth failed. Lesson: keep config separate from code and never overwrite it on update.
- **SLA numbers in the sample report.** The Transfer and Reconcile figures are off (-1.32 h and 482 h) because the `RequestedAt` dates in the test request files weren't updated before running. In production that timestamp would come from the ticketing system.

## Lab Limitations and Production Changes

- Tenant uses the default `onmicrosoft.com` domain. Production would use a verified custom domain.
- The Graph certificate sits in the DC's user certificate store. Production would keep it in a key vault or hardware module.
- HR changes come from CSV files. Production would pull them from the HR system's API.
- One Cloud Sync agent on the DC. Production would use a dedicated tier 0 server and a second agent for high availability.
- Entra ID Governance (lifecycle workflows, access reviews) is the managed alternative to these scripts and is where I'd take this next.

---

## Tools Used

Windows Server AD DS · Microsoft Entra ID (P2 trial) · Microsoft Entra Cloud Sync · Microsoft Graph PowerShell · Conditional Access · SAML 2.0 · PowerShell 5.1

Scripts drafted with AI assistance (Claude), then tested, debugged, run and documented by me.

## Project Timeline

- **Day 1:** Access groups, Entra tenant, Cloud Sync, joiner automation, NMG-0106 incident
- **Day 2:** SSO app, Conditional Access, movers and leaver
- **Day 3:** Compliance report, planted findings, documentation

## Key Accomplishments

- Built a ticket-driven joiner/mover/leaver process for a hybrid AD and Entra ID environment, with dry-run mode and a full audit log
- Connected on-prem AD to Entra ID with Cloud Sync, scoped to only the OUs that should exist in the cloud
- Locked a SAML app to group-based assignment and enforced MFA through Conditional Access with a break-glass exclusion
- Cut leavers off in the cloud immediately with Graph session revocation instead of waiting 17+ minutes for sync
- Built a compliance report that caught planted access drift and an orphaned account, then fixed both through tickets and wrote up root cause and prevention

## Repo Structure

```
config/            nmg-settings.psd1 (IDs removed), role_matrix.csv
data/              HR request files for each run
scripts/           New-Hires.ps1, Move-Employee.ps1, Remove-Employee.ps1, Get-NMGIdentityReport.ps1
logs/              sample-lifecycle-audit-log.csv
reports/           sample-identity-report.html, sample-findings.csv
Incident Reports/  NMG-0130-0131-Finding.md
Screenshots/       evidence for every section
```
