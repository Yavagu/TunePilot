---
name: windows-optimizer-mini
description: Start a mini Windows optimization run on the local PC by verifying a fresh restore point.
---

# Windows Optimizer Mini

Run on the local Windows PC when the user asks to start the mini optimizer. Create and verify a restore point before applying optimization changes.

## 1. Request elevation and create a restore point

1. When the user asks to run this step, say **I’ll create and verify a restore point. Select Yes if Windows asks for administrator access.** Immediately submit the restore-point command. From Codex's restricted Windows shell, request per-command approval on the first launch attempt. Start Windows PowerShell 5.1 with `Start-Process -Verb RunAs` so Windows can prompt for elevation. Use an already elevated Windows PowerShell 5.1 session if available.
2. In that same elevated call, confirm a Windows 10 or 11 client using the installation type and build under `HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion` and verify the administrator token with `WindowsPrincipal.IsInRole`. Run `Checkpoint-Computer` once with a unique run description and `-RestorePointType MODIFY_SETTINGS`, then query `Get-ComputerRestorePoint` once and verify the matching new point. Time creation and verification separately with `Stopwatch`. Use the same query results to identify the latest point if needed to explain a creation limit. If the launcher cannot capture output, use a local result file unique to this run.

If the command is still running, wait on the same tool session for up to 30 seconds per poll. Require a verified restore point before applying optimization changes. If the outcome is uncertain after the process exits, query the restore-point list before retrying.

If approval is declined or the launch is blocked, state which one occurred. Ask for `Retry elevation` to request approval again if the blocker can be resolved, or `Read-only` for a brief summary of read-only PC checks. If System Protection is off, ask the user to open **Create a restore point → Configure** for the Windows drive, turn on System Protection, and reply `Ready`. If Windows reports its creation limit, give the earliest retry time if known and ask for `Ready` after that time. On `Ready`, recheck the blocker and attempt creation when eligible.

On success, use one line with the verified restore point's name, creation time, sequence number, and elapsed times. If blocked, use at most two short lines for the cause, what the user can do or reply, and what happens next.

