[CmdletBinding()]
param(
    [switch] $Apply,
    [int] $RestorePointSequenceNumber,
    [string] $RestorePointDescription,
    [string] $ExpectedUserSid,
    [string] $ResultPath,
    [switch] $ShowWindow
)

$ErrorActionPreference = 'Stop'

function Write-CleanupStatus {
    param([string] $Message)

    if ($ShowWindow) { Write-Host $Message -ForegroundColor Green }
}

function Test-LocalCleanupFolder {
    param([string] $Path)

    if ([string]::IsNullOrEmpty($Path) -or $Path -notmatch '^[a-z]:\\') { return $false }
    $folder = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (-not ($folder -is [IO.DirectoryInfo])) { return $false }
    if ([IO.DriveInfo]::new($folder.Root.FullName).DriveType -ne [IO.DriveType]::Fixed) { return $false }
    while ($folder) {
        if ($folder.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
        $folder = $folder.Parent
    }
    return $true
}

function Test-OldCleanupFile {
    param([IO.FileInfo] $File, [datetime] $Cutoff, $Target)

    $protectedAttributes = [IO.FileAttributes]::ReparsePoint
    if (-not $Target.Force) { $protectedAttributes = $protectedAttributes -bor [IO.FileAttributes]'ReadOnly, System, Hidden' }
    return ($File.Name -like $Target.Pattern -and
        $File.CreationTimeUtc -le $Cutoff -and $File.LastWriteTimeUtc -le $Cutoff -and
        -not ($File.Attributes -band $protectedAttributes))
}

function New-CleanupTarget {
    param(
        [string] $Name, [string] $Path, [string] $Pattern = '*', [int] $Days = 2,
        [switch] $Recursive, [string] $BrowserProcess, [switch] $UpdateDownloads, [switch] $Force
    )

    [pscustomobject]@{
        Name = $Name
        Path = $Path
        Pattern = $Pattern
        Days = $Days
        Recursive = $Recursive.IsPresent
        BrowserProcess = $BrowserProcess
        UpdateDownloads = $UpdateDownloads.IsPresent
        Force = $Force.IsPresent
    }
}

function Get-QuickCleanupTargets {
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    $profile = [Environment]::GetFolderPath('UserProfile')
    $windows = [Environment]::GetFolderPath('Windows')
    $tempRoots = [Collections.Generic.List[string]]::new()
    if ($local) { $tempRoots.Add((Join-Path $local 'Temp')) }
    if ($profile) { $tempRoots.Add((Join-Path $profile 'AppData\LocalLow\Temp')) }
    if ($windows) { $tempRoots.Add((Join-Path $windows 'Temp')) }
    if ($local -and $profile -and $env:TEMP -match '^[a-z]:\\') {
        $excludedCache = Join-Path $local 'Microsoft\Windows\Caches'
        try { $configuredTemp = [IO.Path]::GetFullPath($env:TEMP).TrimEnd('\') } catch { $configuredTemp = '' }
        if ($configuredTemp.StartsWith("$profile\", [StringComparison]::OrdinalIgnoreCase) -and
            -not $configuredTemp.StartsWith("$excludedCache\", [StringComparison]::OrdinalIgnoreCase) -and
            (Split-Path -Leaf $configuredTemp) -in 'Temp', 'Tmp' -and
            -not ($tempRoots | Where-Object {
                $configuredTemp -eq $_ -or
                $configuredTemp.StartsWith("$_\", [StringComparison]::OrdinalIgnoreCase) -or
                $_.StartsWith("$configuredTemp\", [StringComparison]::OrdinalIgnoreCase)
            })) {
            $tempRoots.Add($configuredTemp)
        }
    }
    foreach ($root in $tempRoots) { New-CleanupTarget "Temp ($root)" $root -Recursive -Force }

    if ($local) {
        New-CleanupTarget 'Application crash dumps' (Join-Path $local 'CrashDumps') -Pattern '*.dmp' -Days 14
        New-CleanupTarget 'Explorer databases' (Join-Path $local 'Microsoft\Windows\Explorer') -Pattern '*.db' -Recursive
        New-CleanupTarget 'Windows Internet cache logs' (Join-Path $local 'Microsoft\Windows\INetCache') -Pattern '*.log' -Days 14 -Recursive
        $edge = Join-Path $local 'Microsoft\Edge\User Data\Default'
        $chrome = Join-Path $local 'Google\Chrome\User Data\Default'
        New-CleanupTarget 'Edge cache' (Join-Path $edge 'Cache') -Recursive -BrowserProcess 'msedge'
        New-CleanupTarget 'Edge code cache' (Join-Path $edge 'Code Cache') -Recursive -BrowserProcess 'msedge'
        New-CleanupTarget 'Chrome cache' (Join-Path $chrome 'Cache') -Recursive -BrowserProcess 'chrome'
        New-CleanupTarget 'Chrome code cache' (Join-Path $chrome 'Code Cache') -Recursive -BrowserProcess 'chrome'
    }
    if ($windows) {
        New-CleanupTarget 'Windows memory dump' $windows -Pattern 'MEMORY.DMP' -Days 14
        New-CleanupTarget 'Windows minidumps' (Join-Path $windows 'Minidump') -Pattern '*.dmp' -Days 14
        New-CleanupTarget 'Prefetch files' (Join-Path $windows 'Prefetch') -Pattern '*.pf' -Days 14
        New-CleanupTarget 'Top-level Windows logs' (Join-Path $windows 'Logs') -Pattern '*.log' -Days 14
        New-CleanupTarget 'Archived CBS logs' (Join-Path $windows 'Logs\CBS') -Pattern 'CbsPersist*.log' -Days 14
        New-CleanupTarget 'Archived CBS logs folder' (Join-Path $windows 'Logs\CBS\CbsPersist') -Pattern '*.log' -Days 14
        New-CleanupTarget 'MoSetup logs' (Join-Path $windows 'Logs\MoSetup') -Pattern '*.log' -Days 14
        New-CleanupTarget 'Panther setup logs' (Join-Path $windows 'Panther') -Pattern '*.log' -Days 14
        New-CleanupTarget 'DISM servicing logs' (Join-Path $windows 'Logs\DISM') -Pattern '*.log' -Days 14
        New-CleanupTarget 'Windows Update downloads' (Join-Path $windows 'SoftwareDistribution\Download') -Recursive -UpdateDownloads -Force
    }
}

function Assert-CleanupTargetIdle {
    param($Target)

    if ($Target.BrowserProcess -and (Get-Process -Name $Target.BrowserProcess -ErrorAction SilentlyContinue)) {
        throw 'The browser is running. Close it before retrying this cache cleanup.'
    }
}

function Test-UpdateRestartPending {
    (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
        (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
}

function Get-UpdateDownloadBlocker {
    param([string] $DownloadPath)

    $check = 'Windows restart and servicing status'
    try {
        if (Test-UpdateRestartPending) {
            return [pscustomobject]@{ Status = 'RestartRequired'; Reason = 'Windows Update is waiting for a restart.' }
        }
        $worker = Get-Process -Name TiWorker, Dism, DismHost, setuphost, setupplatform, WindowsUpdateBox -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($worker) {
            return [pscustomobject]@{ Status = 'Busy'; Reason = "Windows servicing worker $($worker.ProcessName) is running." }
        }
        $check = 'update service status'
        $services = Get-Service -Name wuauserv, BITS, DoSvc -ErrorAction Stop
        $transition = $services | Where-Object { $_.Status -like '*Pending' } | Select-Object -First 1
        if ($transition) {
            return [pscustomobject]@{ Status = 'Busy'; Reason = "$($transition.DisplayName) is changing state ($($transition.Status))." }
        }
        if ($services | Where-Object { $_.Name -eq 'wuauserv' -and $_.Status -ne 'Stopped' }) {
            $check = 'Windows Update installation status'
            $installer = New-Object -ComObject Microsoft.Update.Installer
            try {
                if ($installer.IsBusy) {
                    return [pscustomobject]@{ Status = 'Busy'; Reason = 'Windows Update is installing or uninstalling an update.' }
                }
            } finally {
                if ([Runtime.InteropServices.Marshal]::IsComObject($installer)) {
                    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($installer)
                }
            }
        }
        if ($services | Where-Object { $_.Name -eq 'BITS' -and $_.Status -ne 'Stopped' }) {
            $check = 'BITS transfers'
            $prefix = $DownloadPath.TrimEnd('\') + '\'
            $jobs = Get-BitsTransfer -AllUsers -ErrorAction Stop | Where-Object {
                $_.JobState -in 'Queued', 'Connecting', 'Transferring', 'Transferred', 'Suspended', 'TransientError'
            }
            $cacheTransfer = $jobs.FileList | Where-Object {
                $_.LocalName -and $_.LocalName.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
            } | Select-Object -First 1
            if ($cacheTransfer) {
                return [pscustomobject]@{ Status = 'Busy'; Reason = 'BITS has an unfinished transfer into the Windows Update download folder.' }
            }
        }
        if ($services | Where-Object { $_.Name -eq 'DoSvc' -and $_.Status -ne 'Stopped' }) {
            $check = 'Delivery Optimization transfers'
            $download = Get-DeliveryOptimizationStatus -ErrorAction Stop | Where-Object {
                $_.Status -eq 'Downloading' -or
                    ($_.Status -eq 'Paused' -and ($_.FileSize -le 0 -or $_.TotalBytesDownloaded -lt $_.FileSize))
            } | Select-Object -First 1
            if ($download) {
                return [pscustomobject]@{ Status = 'Busy'; Reason = 'Delivery Optimization has an unfinished download.' }
            }
        }
    } catch {
        return [pscustomobject]@{ Status = 'CheckFailed'; Reason = "Could not verify $check. $($_.Exception.Message)" }
    }
}

function Get-CleanupFiles {
    param($Target, [Collections.Generic.List[string]] $Issues)

    $protectedAttributes = [IO.FileAttributes]::ReparsePoint
    if (-not $Target.Force) { $protectedAttributes = $protectedAttributes -bor [IO.FileAttributes]'System, Hidden' }
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($Target.Path)
    while ($pending.Count -gt 0) {
        $path = $pending.Pop()
        if (-not (Test-LocalCleanupFolder $path)) { continue }
        try { $entries = Get-ChildItem -LiteralPath $path -Force } catch {
            $Issues.Add($_.Exception.Message)
            continue
        }
        foreach ($entry in $entries) {
            if ($entry.Attributes -band $protectedAttributes) { continue }
            if ($entry -is [IO.FileInfo]) { $entry }
            elseif ($Target.Recursive -and $entry -is [IO.DirectoryInfo]) {
                $pending.Push($entry.FullName)
            }
        }
    }
}

function Invoke-QuickCleanup {
    param([object[]] $Targets, [switch] $Apply)

    $eligible = 0
    $removed = 0
    $bytes = 0L
    $issues = [Collections.Generic.List[string]]::new()
    $downloadReport = $null

    foreach ($target in $Targets) {
        if ($target.UpdateDownloads) {
            $downloadReport = [pscustomobject]@{
                Status = 'NotFound'; Candidates = 0; FilesRemoved = 0; FileBytesRemoved = 0; Reason = $null
            }
        }
        try {
            if (-not (Test-Path -LiteralPath $target.Path -PathType Container)) { continue }
            if (-not (Test-LocalCleanupFolder $target.Path)) { throw 'Folder is unavailable, redirected, or linked.' }
            Assert-CleanupTargetIdle $target
            Write-CleanupStatus "Checking $($target.Name)..."
            $cutoff = [datetime]::UtcNow.AddDays(-$target.Days)
            $nextActivityCheck = [datetime]::UtcNow.AddSeconds(2)
            $checkedDownloads = $false
            $issuesBeforeTarget = $issues.Count
            Get-CleanupFiles $target $issues | ForEach-Object {
                $file = $_
                if (-not (Test-OldCleanupFile $file $cutoff $target)) { return }
                $eligible++
                if ($target.UpdateDownloads) { $downloadReport.Candidates++ }
                if (-not $Apply) { return }
                if ($target.UpdateDownloads -and (-not $checkedDownloads -or [datetime]::UtcNow -ge $nextActivityCheck)) {
                    $blocker = Get-UpdateDownloadBlocker $target.Path
                    if (-not $checkedDownloads -and $blocker.Status -eq 'Busy') {
                        Write-CleanupStatus "$($blocker.Reason) Checking once more in two seconds..."
                        Start-Sleep -Seconds 2
                        $blocker = Get-UpdateDownloadBlocker $target.Path
                    }
                    if ($blocker) {
                        $downloadReport.Status = $blocker.Status
                        throw $blocker.Reason
                    }
                    $checkedDownloads = $true
                    $nextActivityCheck = [datetime]::UtcNow.AddSeconds(2)
                } elseif ($target.BrowserProcess -and [datetime]::UtcNow -ge $nextActivityCheck) {
                    Assert-CleanupTargetIdle $target
                    $nextActivityCheck = [datetime]::UtcNow.AddSeconds(2)
                }

                try {
                    if (-not (Test-LocalCleanupFolder $file.DirectoryName)) { throw 'The cleanup folder changed during cleanup.' }
                    $current = Get-Item -LiteralPath $file.FullName -Force
                    if (-not ($current -is [IO.FileInfo] -and (Test-OldCleanupFile $current $cutoff $target))) { return }
                    $size = $current.Length
                    $probe = [IO.File]::Open($current.FullName, 'Open', 'Read', 'None')
                    $probe.Dispose()
                    Remove-Item -LiteralPath $current.FullName -Force:$target.Force
                    $removed++
                    $bytes += $size
                    if ($target.UpdateDownloads) {
                        $downloadReport.FilesRemoved++
                        $downloadReport.FileBytesRemoved += $size
                    }
                } catch {
                    $issues.Add($_.Exception.Message)
                }
            }
            if ($target.UpdateDownloads) {
                $downloadReport.Status = if ($issues.Count -gt $issuesBeforeTarget) { 'Partial' }
                elseif ($downloadReport.Candidates -eq 0) { 'NoEligibleFiles' }
                elseif ($Apply) { 'Completed' }
                else { 'Preview' }
                if ($downloadReport.Status -eq 'Partial') { $downloadReport.Reason = $issues[$issuesBeforeTarget] }
            }
        } catch {
            if ($target.UpdateDownloads) {
                if ($downloadReport.Status -eq 'NotFound') { $downloadReport.Status = 'CheckFailed' }
                $downloadReport.Reason = $_.Exception.Message
            }
            $issue = "$($target.Name): $($_.Exception.Message)"
            $issues.Add($issue)
            Write-CleanupStatus $issue
        }
    }

    [pscustomobject]@{
        Status = if ($issues.Count -gt 0) { 'Partial' } elseif ($Apply) { 'Completed' } else { 'Preview' }
        Candidates = $eligible
        FilesRemoved = $removed
        FileBytesRemoved = $bytes
        IssueCount = $issues.Count
        FirstIssue = if ($issues.Count -gt 0) { $issues[0] } else { $null }
        WindowsUpdateDownloads = $downloadReport
    }
}

function Invoke-RecycleBinCleanup {
    param([switch] $Apply)

    if (-not $Apply) { return 'Preview' }
    Write-CleanupStatus 'Emptying the Recycle Bin for this Windows user...'
    Clear-RecycleBin -Force
    return 'Completed'
}

function Invoke-AutoDiskCleanup {
    param([switch] $Apply)

    $systemDirectory = [Environment]::SystemDirectory
    $executable = Join-Path $systemDirectory 'cleanmgr.exe'
    $volumeCaches = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer\VolumeCaches'
    $handlers = [ordered]@{
        'Thumbnail Cache' = @{ Name = 'Thumbnail Cache'; ClassId = '{889900c3-59f3-4c2f-ae21-a409ea01e605}'; Dll = 'thumbcache.dll' }
        'Update Cleanup' = @{ Name = 'Windows Update Cleanup'; ClassId = '{606B3777-3051-401F-974A-E66ACA82A3A3}'; Dll = 'scavengeui.dll' }
    }
    $selected = [ordered]@{}
    $issues = [Collections.Generic.List[string]]::new()
    $created = @{}
    $profile = $null
    $status = 'Skipped'

    try {
        if (-not (Test-Path -LiteralPath $executable -PathType Leaf)) { throw 'Disk Cleanup is unavailable.' }
        $registrations = @(Get-ChildItem -LiteralPath $volumeCaches)
        foreach ($entry in $handlers.GetEnumerator()) {
            $handler = $entry.Value
            try {
                $registration = $registrations | Where-Object PSChildName -EQ $entry.Key
                if (-not $registration -or $registration.GetValue('') -ne $handler.ClassId) {
                    throw "$($handler.Name) is unavailable or could not be verified."
                }
                $comPath = "SOFTWARE\Classes\CLSID\$($handler.ClassId)"
                $server = (Get-Item -LiteralPath "HKLM:\$comPath\InProcServer32").GetValue('')
                $expectedServer = Join-Path $systemDirectory $handler.Dll
                if ($server -ne $expectedServer -or -not (Test-Path -LiteralPath $expectedServer -PathType Leaf) -or
                    (Test-Path -LiteralPath "HKCU:\$comPath")) {
                    throw "$($handler.Name) does not use the expected Windows component."
                }
                if ($entry.Key -eq 'Update Cleanup') {
                    $servicing = Get-Process -Name TiWorker, MoUsoCoreWorker -ErrorAction SilentlyContinue
                    if ($servicing -or (Test-UpdateRestartPending)) {
                        throw 'Windows Update Cleanup skipped because servicing is active or an update restart is pending.'
                    }
                }
                $selected[$entry.Key] = $handler.Name
            } catch {
                $issues.Add($_.Exception.Message)
            }
        }

        if ($Apply -and $selected.Count -gt 0) {
            if (Get-Process -Name cleanmgr -ErrorAction SilentlyContinue) { throw 'Disk Cleanup is already running.' }
            $used = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            foreach ($key in $registrations) {
                foreach ($name in $key.GetValueNames()) { [void] $used.Add($name) }
            }
            $number = 5000..9999 | Where-Object { -not $used.Contains("StateFlags$_") } | Get-Random
            if ($null -eq $number) { throw 'No unused Disk Cleanup profile was available.' }
            $profile = "StateFlags$number"

            foreach ($key in $registrations) {
                $selection = if ($selected.Contains($key.PSChildName)) { 2 } else { 0 }
                New-ItemProperty -LiteralPath $key.PSPath -Name $profile -PropertyType DWord -Value $selection | Out-Null
                $created[$key.PSPath] = $selection
            }
            $currentRegistrations = @(Get-ChildItem -LiteralPath $volumeCaches)
            if ($currentRegistrations.Count -ne $created.Count) { throw 'The Disk Cleanup handler list changed before launch.' }
            foreach ($key in $currentRegistrations) {
                if (-not $created.ContainsKey($key.PSPath) -or $key.GetValue($profile, -1) -ne $created[$key.PSPath]) {
                    throw 'The temporary Disk Cleanup selection changed before launch.'
                }
            }
            Write-CleanupStatus "Running Windows Disk Cleanup for $($selected.Values -join ' and ')..."
            $process = Start-Process -FilePath $executable -ArgumentList "/sagerun:$number" -WindowStyle Hidden -PassThru -Wait
            if ($process.ExitCode -ne 0) { throw "Disk Cleanup exited with code $($process.ExitCode)." }
            $status = 'Completed'
        } elseif ($selected.Count -gt 0) {
            $status = 'Preview'
        }
    } catch {
        $issues.Add($_.Exception.Message)
    } finally {
        foreach ($path in $created.Keys) {
            try {
                $key = Get-Item -LiteralPath $path
                if ($key.GetValue($profile, -1) -ne $created[$path]) { throw "Temporary profile value changed at $path." }
                Remove-ItemProperty -LiteralPath $path -Name $profile
            } catch {
                $issues.Add($_.Exception.Message)
            }
        }
    }

    [pscustomobject]@{
        Status = if ($issues.Count -gt 0 -and $null -ne $profile) { 'Partial' } else { $status }
        Category = $selected.Values -join ', '
        IssueCount = $issues.Count
        FirstIssue = if ($issues.Count -gt 0) { $issues[0] } else { $null }
    }
}

$result = [ordered]@{ Status = 'Blocked'; QuickCleanup = $null; RecycleBin = $null; AutoDiskCleanup = $null; Error = $null }
$mutex = $null
$ownsMutex = $false
$reportStream = $null
try {
    if ($ResultPath) { $reportStream = [IO.File]::Open($ResultPath, 'CreateNew', 'Write', 'None') }
    if ($ShowWindow) {
        . (Join-Path $PSScriptRoot 'Show-TunePilotBanner.ps1')
        Show-TunePilotBanner
    }
    if ($Apply) {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'Administrator access is required for cleanup.' }
        if ($identity.User.Value -ne $ExpectedUserSid) { throw 'Run elevated as the original Windows user.' }
        if ($RestorePointSequenceNumber -le 0 -or [string]::IsNullOrWhiteSpace($RestorePointDescription)) {
            throw 'Supply the verified restore point for this run.'
        }
        $restorePoint = Get-ComputerRestorePoint -RestorePoint $RestorePointSequenceNumber
        if (-not $restorePoint -or $restorePoint.Description -ne $RestorePointDescription) { throw 'The restore point for this run could not be verified.' }
        if (Get-Process -Name setuphost, setupplatform, WindowsUpdateBox -ErrorAction SilentlyContinue) {
            throw 'Windows setup is running. Retry cleanup after it finishes.'
        }
        $mutex = [Threading.Mutex]::new($false, 'Global\WindowsOptimizerMiniCleanup')
        try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
        if (-not $ownsMutex) { throw 'Another mini optimizer cleanup is already running.' }
    }

    if ($Apply) {
        Write-CleanupStatus 'Quick Cleanup starting. Recent, locked, and linked files are skipped.'
    } else {
        Write-CleanupStatus 'Previewing Quick Cleanup. Files and the Recycle Bin will be preserved.'
    }
    $result.QuickCleanup = Invoke-QuickCleanup -Targets @(Get-QuickCleanupTargets) -Apply:$Apply
    try {
        $result.RecycleBin = [ordered]@{ Status = (Invoke-RecycleBinCleanup -Apply:$Apply); Error = $null }
    } catch {
        $result.RecycleBin = [ordered]@{ Status = 'Partial'; Error = $_.Exception.Message }
        Write-CleanupStatus "Recycle Bin: $($_.Exception.Message)"
    }
    $result.AutoDiskCleanup = Invoke-AutoDiskCleanup -Apply:$Apply
    if ($result.AutoDiskCleanup.FirstIssue) { Write-CleanupStatus $result.AutoDiskCleanup.FirstIssue }
    $result.Status = if ($result.QuickCleanup.IssueCount -gt 0 -or $result.RecycleBin.Error -or $result.AutoDiskCleanup.IssueCount -gt 0) {
        'Partial'
    } elseif ($Apply) { 'Completed' } else { 'Preview' }
} catch {
    $result.Error = $_.Exception.Message
} finally {
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($null -ne $mutex) { $mutex.Dispose() }
    if ($null -ne $reportStream) {
        try {
            $report = [Text.Encoding]::UTF8.GetBytes(($result | ConvertTo-Json -Depth 4 -Compress))
            $reportStream.Write($report, 0, $report.Length)
        } finally {
            $reportStream.Dispose()
        }
    }
}
if ($ShowWindow) {
    if ($result.Error) {
        Write-CleanupStatus "Cleanup blocked. $($result.Error)"
    } else {
        Write-CleanupStatus "Cleanup $($result.Status.ToLowerInvariant()). Files removed: $($result.QuickCleanup.FilesRemoved). Disk Cleanup: $($result.AutoDiskCleanup.Status)."
    }
    Start-Sleep -Milliseconds 1600
} else {
    [pscustomobject] $result
}
if ($result.Status -eq 'Blocked') { exit 1 }
