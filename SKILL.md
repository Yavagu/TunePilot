---
name: windows-optimizer-mini
description: Optimize a local Windows PC with a verified restore point, registry backup, workload picker, cleanup, and an app keep list. Reinstall apps removed by the optimizer.
---

# Windows Optimizer Mini

Run on the local Windows PC when the user asks to start the mini optimizer. Follow the steps in order for a full run. If the user requests a specific step, run only that step.

## 1. Create a restore point and back up the registry

Say **I’ll create a restore point and back up the registry. Select Yes if Windows asks for administrator access.** Immediately run [Start-TunePilotRecovery.ps1](scripts/Start-TunePilotRecovery.ps1) in Windows PowerShell 5.1. From Codex's restricted Windows shell, request per-command approval on the first attempt for both actions. Use the existing PowerShell policy.

The visible **TunePilot Helper** window uses the same green ASCII banner as cleanup and one Windows elevation prompt when needed. It creates and verifies the restore point, then uses Windows `reg save` for the SYSTEM, SOFTWARE, and signed-in user's hives, including the user's Classes hive when loaded. It saves each run with a manifest under `%LOCALAPPDATA%\TunePilot\RegistryBackups`. Report the verified restore point name and sequence number and link the backup folder.

Wait on the same tool session while it runs, for up to 30 seconds per poll. Require a verified restore point before applying optimization changes. If the outcome is uncertain, check the helper result, the backup manifest, and the restore-point list before retrying.

If approval is declined or the launch is blocked, state which one occurred. Ask for `Retry elevation` to request approval again if the blocker can be resolved, or `Read-only` for a brief summary of read-only PC checks. If System Protection is off, ask the user to open **Create a restore point → Configure** for the Windows drive, turn on System Protection, and reply `Ready`. If Windows reports its creation limit, give the earliest retry time if known and ask for `Ready` after that time. On `Ready`, recheck the blocker and attempt creation when eligible.

If the registry backup is incomplete, give the cause and offer **Retry registry backup**. On that reply, pass the verified point's `-RestorePointSequenceNumber` and `-RestorePointDescription` to the same launcher to retry the backup alone. If the restore point is blocked, use at most two short lines for the cause, the user's next action, and what TunePilot will do after it.

## 2. Choose a workload priority

In a full run, ask after the recovery helper exits and Step 1 has a verified restore point. Use Codex's native question picker (`request_user_input_async` or an equivalent that supports all five choices). Ask **What should this PC prioritize?** with these choices in order: **Gaming**, **Everyday work**, **Streaming**, **Video editing**, and **Office work**. Keep the picker's built-in free-text field available.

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

Use the verified restore point from Step 1. If it is missing, ask the user to run Step 1 first. Defer shared cleanup while a known setup, stream, or render is active. For Windows Update activity, let the helper check and defer the affected targets. Say **I’ll run Quick Cleanup for temporary files and old update downloads, empty your Recycle Bin, and run Disk Cleanup. Select Yes in the Windows elevation prompt.** Immediately run [Start-TunePilotCleanup.ps1](scripts/Start-TunePilotCleanup.ps1) with `-RestorePointSequenceNumber` and `-RestorePointDescription`. From Codex's restricted Windows shell, request per-command approval on the first launch attempt.

The launcher uses one native Windows elevation prompt for both cleanups and opens a visible PowerShell 5.1 window titled **TunePilot Helper**. The helper draws its green ASCII banner one line at a time and reports progress in the same window. For a preview, run [Invoke-SharedCleanup.ps1](scripts/Invoke-SharedCleanup.ps1) without `-Apply`. Preserve the host's PowerShell policy and report any block.

Quick Cleanup includes read-only, hidden, and system-marked files in the Temp folders once both creation and last modification are at least two days old. It skips links and files that fail the lock check. The two-day cutoff also applies to eligible Windows Update downloads, Edge and Chrome default-profile caches, and Explorer databases. Prefetch, crash dumps, and selected Windows and Internet cache logs use 14 days. Browser caches require the corresponding browser to be closed.

The old update download target is limited to the Windows `SoftwareDistribution\Download` folder. The helper checks for an installation, a servicing worker, unfinished downloads, or a pending update restart before deleting eligible files. A running idle service is allowed. It retries a busy check once after two seconds and keeps update services running.

The helper preserves the Windows user `Caches` directory, Defender logs, PowerShell command history, and WebCache database transaction logs. It then empties the current user's Recycle Bin and runs Windows Disk Cleanup for **Thumbnail Cache** and **Windows Update Cleanup** with a temporary profile. If Windows servicing is active or an update restart is pending, skip Windows Update Cleanup and report why.

Wait for the same process and report the removed file count and logical size, Recycle Bin status, Disk Cleanup status, and any issue. Use `QuickCleanup.WindowsUpdateDownloads` for the specific reason if old update downloads were deferred or only partially cleaned. If blocked by an update, tell the user to finish the update or its requested restart, then rerun shared cleanup. If interrupted, check the existing result and process before retrying.

## 3. Remove preinstalled apps

For every workload, start after Auto Disk Cleanup returns a result. Stop if shared cleanup was cancelled or blocked. For standalone app removal, verify Step 1 and go straight here. Run [Invoke-TunePilotAppRemoval.ps1](scripts/Invoke-TunePilotAppRemoval.ps1) in Windows PowerShell 5.1 under the signed-in user. From Codex's restricted shell, request per-command approval on the **first** attempt (`sandbox_permissions: "require_escalated"`). Use `-NoProfile -NonInteractive -File` for previews and `-Command` for commands with arrays. Windows may also prompt for administrator access for desktop uninstallers.

Preview the [automatic list](scripts/TunePilotApps.psd1) with `-Phase Automatic`. If the preview has no `Eligible` rows, skip both the uninstall and its approval request. Otherwise run `-Phase Automatic -Apply -OfferedApps @(…)` with only the eligible app names. In the shell approval, name the apps being uninstalled and say that uninstalling may delete local app data. A cleanup approval covers disk cleanup only. If the automatic uninstall is rejected, report the rejection reason and continue to the read-only optional inventory.

If an earlier restricted launch returned `AuthorizationManager check failed`, retry that phase once with per-command approval before diagnosing Windows policy. If the approved launch is declined, ask the user to reply **Retry app removal** to request approval again. If Windows still blocks the approved launch, report the error and ask the user to have the script allowed under their Windows policy, then reply **Retry app removal**. On retry, resume only the blocked phase.

Run the script with `-Phase Optional` for a read-only inventory. Use `Choices` to print a numbered list of installed, removable apps in normal chat. Microsoft Edge is eligible via the regular uninstaller or the verified stable Edge Setup fallback. Briefly note installed items with only `Skipped` results. When BitLocker is detected, mention its separate Windows-drive action below. If `Choices` is empty, report that there are no optional apps to remove. Otherwise use `send_message_to_user_async` when available and wait for the reply, or end the turn with the question and resume when the user answers.

> Which of these installed apps do you want to keep? Reply with their numbers or names, **Keep all**, or **Keep none**. I’ll remove the other apps on this list.

When offered, say that Teams includes its Outlook meeting add-in and Surface Hub Teams, and Xbox includes Game Bar and Xbox components.

Wait for the reply. Resolve numbers against the exact list already shown, including when a reply mixes numbers and names. Clarify unknown or ambiguous choices. For **Keep all** or cancellation, end the phase. Otherwise invoke `-Phase Optional -Apply -OfferedApps @(...)` with the exact names shown. Pass the chosen names as `-Keep @(...)` or use `-KeepNone` for an explicit **Keep none**. In the shell approval, name only the apps selected for uninstall and mention possible local app data loss. For the Edge Setup fallback, ask the user to close Edge windows if they are open. The fallback uses Windows elevation and leaves Edge profile data out of its uninstall request.

Summarize removed apps and anything skipped or failed. Windows-protected packages, AppLocker, and bundled desktop Office apps have no standalone uninstall in this flow. Give the removal journal path for each applied phase. Running either phase without `-Apply` previews it.

### BitLocker on the Windows drive

BitLocker is drive encryption. Handle **Turn off BitLocker** as a separate, explicit request, independent of the app keep list. Tell the user it decrypts the Windows drive and request shell approval that names this change. Run [Invoke-TunePilotBitLocker.ps1](scripts/Invoke-TunePilotBitLocker.ps1) with `-Action Disable`. The script uses native Windows elevation, checks the OS volume first, and reports whether decryption started or the drive was already decrypted. Use `-Action Status` for progress and `-Action Restore` to open the Windows BitLocker setup for re-encryption and recovery-key backup.

### Reinstall an app

Find the user's requested app in the removal journals under `%LOCALAPPDATA%\TunePilot\AppRemoval`. Run [Restore-TunePilotApps.ps1](scripts/Restore-TunePilotApps.ps1) with `-Journal <path> -App @('<app name>') -Apply`. Use `-All` only when asked to restore everything in that journal. The script first tries the locally staged package, then verified Store or WinGet installers where available. Report any Store or publisher recovery step still required. Reinstallation restores the app, with local data and settings depending on the app and its sync or backup.
