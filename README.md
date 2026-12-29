# Identity Lifecycle Automation (AD + Entra ID)

Phase 2 of my Northstar Medical Group lab. In [Phase 1](https://github.com/CyberMike0585/Basic-Employee-Onboarding-AD-RBAC-) I rebuilt the Active Directory structure (OUs, security groups, RBAC). In this one I automated the part that comes after that: giving people access when they're hired, changing it when they switch jobs, and taking it all away when they leave, both on-prem and in the cloud.

## Video Walkthrough

[![Watch the walkthrough on YouTube](https://img.youtube.com/vi/iZoUZH73qS0/hqdefault.jpg)](https://youtu.be/iZoUZH73qS0)

About 15 minutes: new hires, a transfer, a termination, single sign-on with MFA, and the compliance report, all running live. Sensitive info is blacked out on purpose.

## Problem Statement

After Phase 1 the AD structure was clean, but everything around it was still done by hand. That causes a few problems:

- New hires get set up differently depending on who does it, so two people with the same job can end up with different access.
- When someone changes jobs, they get the new access, but nobody removes the old access. Over time people collect access they shouldn't have anymore.
- When someone leaves, disabling them in AD doesn't kick them out of cloud apps right away. They can still be signed in.
- There's no record of who asked for a change or how long it took.

Northstar is a healthcare company, so this matters more than usual. Under HIPAA, people should only have access to what they need for their job, and you need to be able to prove that.

## Solution Overview

I connected the on-prem domain (NMG.com) to a Microsoft Entra ID tenant using Entra Cloud Sync, then wrote four PowerShell scripts that work from HR request files:

- `New-Hires.ps1` creates new accounts and gives them access based on their job title.
- `Move-Employee.ps1` handles transfers. It removes the old access and adds the new access.
- `Remove-Employee.ps1` handles people leaving. It disables the account, kicks them out of their cloud sessions, removes their groups and moves them to a Disabled Users OU.
- `Get-NMGIdentityReport.ps1` checks every account against the role matrix and flags anything that looks wrong.

Every request needs a ticket number, every script can do a dry run with `-WhatIf` first, and everything gets written to an audit log.

In Entra I set up a test payroll app with SAML single sign-on, where only people in the right group can get in, and a Conditional Access policy that requires MFA for everyone except a break-glass admin account.

---

## Who Gets What Access

Access is based on job title. If a job title isn't in this table, the script rejects the request instead of guessing.

| Job Title | Groups |
|---|---|
| HR Coordinator | HR-Users |
| HR Payroll Specialist | HR-Users, APP-PayrollPortal |
| HR Manager | HR-Users, APP-PayrollPortal |
| Accountant | Finance-Users, APP-FinanceERP |
| Finance Manager | Finance-Users, APP-FinanceERP, APP-PayrollPortal |
| IT Support Analyst | IT-Users, APP-ITSM |
| Operations Coordinator | Operations-Users |
| Operations Manager | Operations-Users, APP-FinanceERP |

The `-Users` groups are what everyone in that department gets. The `APP-` groups are for specific apps.

## What I Tested

| Ticket | What happened | Result |
|---|---|---|
| NMG-0101 to 0104 | Hired four people in different departments | Accounts created in the right OU with the right groups, synced to Entra |
| NMG-0105 | Tried to hire a "Payroll Wizard" (not a real job title) | Rejected, no account created |
| NMG-0106 | Two hires didn't get their groups (see Troubleshooting) | Found the cause, fixed it with a ticket |
| NMG-0110 | Maya moved from HR Payroll to Operations | Lost her HR and payroll access, gained Operations, blocked from the payroll app |
| NMG-0111 | Daniel promoted to Finance Manager | Got payroll access added |
| NMG-0120 | Daniel left the company | Disabled in AD and Entra, sessions revoked, all groups removed |
| NMG-0130 | I added Liam to the payroll group by hand to test the report | Report caught it, fixed with a ticket |
| NMG-0131 | I created a contractor account with no HR record | Report caught it, account disabled |

I wrote up the last two as a finding report: [Incident Reports/NMG-0130-0131-Finding.md](Incident%20Reports/NMG-0130-0131-Finding.md)

---

## Walkthrough

### 1. Starting point and app groups

First I checked what was already in AD from Phase 1, then made the three `APP-` groups in their own OU.

![AD inventory](Screenshots/P2-00-01-ad-inventory.png)
![ADUC before](Screenshots/P2-00-02-aduc-before.png)
![Create app groups](Screenshots/P2-01-01-create-app-groups.png)
![App groups verified](Screenshots/P2-01-02-app-groups-verified.png)

### 2. Entra ID tenant

I set a $3 budget alert first so I wouldn't get surprise charges, then set up the tenant with my admin account and a break-glass account.

![Budget alert](Screenshots/P2-02-01-budget-alert.png)
![Tenant overview](Screenshots/P2-02-02-tenant-overview.png)
![Admin accounts](Screenshots/P2-02-03-admin-accounts.png)

### 3. Cloud Sync

I installed the provisioning agent on the domain controller and only synced the OUs that need to be in the cloud.

![Agent installed](Screenshots/P2-03-01-agent-installed.png)
![Agent services](Screenshots/P2-03-02-agent-services.png)
![Agent active](Screenshots/P2-03-03-agent-active.png)
![Scoping filters](Screenshots/P2-03-04-scoping-filters.png)
![Provision on demand](Screenshots/P2-03-05-provision-on-demand.png)
![Synced users](Screenshots/P2-03-06-synced-users.png)
![Synced groups](Screenshots/P2-03-07-synced-groups.png)

### 4. New hires

The scripts connect to Microsoft Graph with a certificate and only two permissions (read users and revoke sessions). New hires show up in the right OU with their ticket number in the description. The "Payroll Wizard" request got rejected, and running the same file again doesn't create duplicates.

![Graph connected app-only](Screenshots/P2-04-01-graph-connected-app-only.png)
![New hires in AD](Screenshots/P2-04-02-new-hires-in-ad.png)
![Maya ADUC properties](Screenshots/P2-04-03-maya-aduc-properties.png)
![Audit log rejected](Screenshots/P2-04-04-audit-log-rejected.png)
![Maya synced to Entra](Screenshots/P2-04-05-maya-synced-to-entra.png)
![Rerun idempotent](Screenshots/P2-04-06-rerun-idempotent.png)
![Group name mismatch](Screenshots/P2-04-07-group-name-mismatch.png)

### 5. Single sign-on and MFA

The Northstar Payroll Portal only lets in people from the `APP-PayrollPortal` group. Maya (HR Payroll) gets in, and Liam (Operations) gets blocked with error AADSTS50105. I also turned on a Conditional Access policy that requires MFA for everyone except the break-glass account.

![P2 trial](Screenshots/P2-05-01-p2-trial-active.png)
![App properties](Screenshots/P2-05-02-app-properties.png)
![SAML config](Screenshots/P2-05-03-saml-config.png)
![CA policy on](Screenshots/P2-05-04-ca-policy-on.png)
![Maya My Apps tile](Screenshots/P2-05-05-maya-myapps-tile.png)
![Maya SSO success](Screenshots/P2-05-06-maya-sso-success.png)
![Liam denied](Screenshots/P2-05-07-liam-denied-aadsts50105.png)
![Sign-in logs](Screenshots/P2-05-08-signin-logs.png)

### 6. Transfers and someone leaving

After Maya moved to Operations, the same app that let her in before blocked her. Daniel got promoted, then I ran him through the leaver script. It saves a record of his access first, disables him, then cleans everything up and waits until Entra shows him as disabled too.

![Movers run](Screenshots/P2-06-01-movers-run.png)
![Maya moved to Operations](Screenshots/P2-06-02-maya-moved-to-operations.png)
![Maya denied after move](Screenshots/P2-06-03-maya-denied-after-move.png)
![Daniel gains payroll](Screenshots/P2-06-04-daniel-gains-payroll.png)
![Leaver run](Screenshots/P2-06-05-leaver-run.png)
![Daniel disabled in Entra](Screenshots/P2-06-06-daniel-disabled-entra.png)
![Daniel disabled in AD](Screenshots/P2-06-07-daniel-disabled-ad.png)

### 7. Compliance report

I ran the report once for a baseline. Then I broke two things on purpose (gave Liam payroll access by hand and made a contractor account with no HR record), ran it again to see if it caught them, fixed both and ran it one more time.

![Report baseline](Screenshots/P2-07-01-report-baseline.png)
![Drift detected](Screenshots/P2-07-02-drift-detected.png)
![tcontractor containment](Screenshots/P2-07-03-tcontractor-containment.png)
![Report clean](Screenshots/P2-07-04-report-clean.png)

The 15 Medium findings that are left are my Phase 1 users. I made them before I was using employee IDs, so the report can't tie them to an HR record. In a real company the next step would be matching them to HR and adding their IDs.

---

## Troubleshooting (what went wrong and how I fixed it)

**Two new hires didn't get their groups.** The script said it worked, but Maya and Daniel had no access. It turned out two of my groups from Phase 1 had a different "pre-Windows 2000" name than their display name (`HR- Users` with a space and `Finance Users` with no dash). The script was searching by that name, so it couldn't find them. I fixed the names, changed the scripts to search by the normal name instead, and gave them their access through a ticket (NMG-0106).

**I couldn't sign in to Microsoft Graph from the server.** The sign-in pop-up kept failing, and the backup sign-in method was blocked by security defaults. I ended up setting up certificate sign-in for an app registration instead. It's actually the better way for scripts anyway, since nobody has to type a password.

**The Microsoft SAML test app stopped working.** I first used Microsoft's SAML Toolkit to test single sign-on. It kept giving errors and then the whole site went down (403, app stopped). I switched to a different free test site, IAMShowcase, and it worked first try. That's why the SAML config screenshot still shows the old toolkit URLs.

**Cloud Sync stopped working after a week.** When I came back to the lab, sync said "quarantined." The agent service on the server had stopped and the server clock was 3 hours off because the time zone was wrong. I fixed the time zone, pointed the server at an internet time source, restarted the agent and restarted sync.

**It took 17.5 minutes for Daniel to be disabled in the cloud.** Cloud Sync isn't instant. That's why my leaver script kicks people out of their cloud sessions right away through Graph instead of waiting for sync. My report caught the same delay with the contractor account.

**I overwrote my own settings file.** When I copied in updated scripts, I also replaced my config file with the blank template, and Graph stopped connecting. Now I keep config separate and don't copy over it.

**Some SLA numbers in the report look weird.** Transfer shows -1.32 hours and Reconcile shows 482 hours. That's because I forgot to update the request dates in my test files before running them. In a real setup the date would come from the ticketing system.

## What I'd Change in a Real Company

- Use a real company domain instead of the default `onmicrosoft.com` one.
- Store the Graph certificate somewhere safer than the server's certificate store, like a key vault.
- Pull HR changes straight from the HR system instead of CSV files.
- Put the Cloud Sync agent on its own server and add a second one in case the first goes down.
- Look at Entra ID Governance (lifecycle workflows and access reviews), which does a lot of this without custom scripts.

---

## Tools Used

Windows Server AD DS, Microsoft Entra ID (P2 trial), Entra Cloud Sync, Microsoft Graph PowerShell, Conditional Access, SAML 2.0, PowerShell 5.1

Scripts drafted with AI assistance (Claude), then tested, debugged, run and documented by me.

## Project Timeline

- **Day 1:** App groups, Entra tenant, Cloud Sync, new hire script, fixed the group name issue
- **Day 2:** Single sign-on app, MFA policy, transfers and leaver
- **Day 3:** Compliance report, planted findings, write-ups

## Key Accomplishments

- Automated hiring, transfers and terminations for a hybrid AD and Entra ID setup, with ticket numbers, dry runs and an audit log
- Synced on-prem AD to Entra ID with Cloud Sync, only for the OUs that needed it
- Set up SAML single sign-on locked to one group, and MFA for all users through Conditional Access
- Made sure people who leave lose cloud access right away, instead of waiting 17+ minutes for sync
- Built a report that caught access that was added outside the process and an account with no owner, then fixed both through tickets

## What's in This Repo

```
config/            settings file (IDs removed) and role matrix
data/              HR request files for each run
scripts/           the four lifecycle scripts
logs/              sample audit log
reports/           sample compliance report
Incident Reports/  finding report for NMG-0130 and NMG-0131
Screenshots/       screenshots for every section
```
