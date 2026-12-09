---
name: windows-optimizer-mini
description: Optimize a local Windows PC with a verified restore point, a workload picker, and shared temporary-file cleanup.
---

# Windows Optimizer Mini

Run on the local Windows PC when the user asks to start the mini optimizer. Follow the steps in order for a full run. If the user requests a specific step, run only that step.

## 1. Request elevation and create a restore point

1. When the user asks to run this step, say **I’ll create and verify a restore point. Select Yes if Windows asks for administrator access.** Immediately submit the restore-point command. From Codex's restricted Windows shell, request per-command approval on the first launch attempt. Start Windows PowerShell 5.1 with `Start-Process -Verb RunAs` so Windows can prompt for elevation. Use an already elevated Windows PowerShell 5.1 session if available.
2. In that same elevated call, confirm a Windows 10 or 11 client using the installation type and build under `HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion` and verify the administrator token with `WindowsPrincipal.IsInRole`. Run `Checkpoint-Computer` once with a unique run description and `-RestorePointType MODIFY_SETTINGS`, then query `Get-ComputerRestorePoint` once and verify the matching new point. Time creation and verification separately with `Stopwatch`. Use the same query results to identify the latest point if needed to explain a creation limit. If the launcher cannot capture output, use a local result file unique to this run.

If the command is still running, wait on the same tool session for up to 30 seconds per poll. Require a verified restore point before applying optimization changes. If the outcome is uncertain after the process exits, query the restore-point list before retrying.

If approval is declined or the launch is blocked, state which one occurred. Ask for `Retry elevation` to request approval again if the blocker can be resolved, or `Read-only` for a brief summary of read-only PC checks. If System Protection is off, ask the user to open **Create a restore point → Configure** for the Windows drive, turn on System Protection, and reply `Ready`. If Windows reports its creation limit, give the earliest retry time if known and ask for `Ready` after that time. On `Ready`, recheck the blocker and attempt creation when eligible.

On success, use one line with the verified restore point's name, creation time, sequence number, and elapsed times. If blocked, use at most two short lines for the cause, what the user can do or reply, and what happens next.

## 2. Choose a workload priority

In a full run, ask after Step 1 verifies the restore point. Use Codex's native question picker (`request_user_input_async` or an equivalent that supports all five choices). Ask **What should this PC prioritize?** with these choices in order: **Gaming**, **Everyday work**, **Streaming**, **Video editing**, and **Office work**. Keep the picker's built-in free-text field available.

The async picker returns immediately. Keep the turn active while the same picker is pending. Use the session's wait-for-reply tool if available, or call the interruptible `clock.sleep` for 30 seconds at a time and check for the reply after each wait. Route the answer to the matching workload, or stop Step 2 if the user cancels. For a custom workload, keep the answer and use the same shared cleanup.

If the picker cannot open, hold all five choices, or stay open while waiting, ask the same question with all five choices in one chat line. Resume Step 2 from the user's typed answer.

### Workload routes

Each route starts with shared cleanup.

- **2a. Gaming**
- **2b. Everyday work**
- **2c. Streaming**
- **2d. Video editing**
- **2e. Office work**

### Shared cleanup

Use the verified restore point from Step 1. If it is missing, ask the user to run Step 1 first. Defer while a known setup, update, stream, or render is active. Otherwise say **I’ll run Quick Cleanup, empty your Recycle Bin, and run Disk Cleanup for thumbnails and superseded Windows update files. Select Yes in the Windows elevation prompt.** Immediately run [Start-TunePilotCleanup.ps1](scripts/Start-TunePilotCleanup.ps1) with `-RestorePointSequenceNumber` and `-RestorePointDescription`. From Codex's restricted Windows shell, request per-command approval on the first launch attempt.

The launcher uses one native Windows elevation prompt for both cleanups and opens a visible PowerShell 5.1 window titled **TunePilot Helper**. The helper draws its green ASCII banner one line at a time and reports progress in the same window. For a preview, run [Invoke-SharedCleanup.ps1](scripts/Invoke-SharedCleanup.ps1) without `-Apply`. Preserve the host's PowerShell policy and report any block.

Quick Cleanup covers eligible files at least two days old in the Temp folders, Windows Update downloads, Edge and Chrome default-profile caches, and Explorer databases. It also covers Prefetch files, crash dumps, and selected Windows and Internet cache logs at least 14 days old. Browser caches require the corresponding browser to be closed. Update downloads are deferred while Windows Update, BITS, or Windows Modules Installer is running. The helper skips linked folders and files that fail the lock check.

The helper preserves the Windows user `Caches` directory, Defender logs, PowerShell command history, and WebCache database transaction logs. It then empties the current user's Recycle Bin and runs Windows Disk Cleanup for **Thumbnail Cache** and **Windows Update Cleanup** with a temporary profile. If Windows servicing is active or an update restart is pending, skip Windows Update Cleanup and report why.

Wait for the same process and report the removed file count and logical size, Recycle Bin status, Disk Cleanup status, and any issue. If interrupted, check the existing result and process before retrying.
