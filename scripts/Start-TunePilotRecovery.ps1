[CmdletBinding()]
param(
    [ValidatePattern('^[a-f0-9]{32}$')] [string] $RunId,
    [ValidatePattern('^S-1-[0-9-]+$')] [string] $ExpectedUserSid,
    [ValidateRange(1, 2147483647)] [int] $RestorePointSequenceNumber,
    [ValidatePattern('^(TunePilot|Windows Optimizer Mini) [a-f0-9]{32}$')] [string] $RestorePointDescription
)

$ErrorActionPreference = 'Stop'

function Get-RestorePointTime {
    param($Point)
    if ($Point) {
        [Management.ManagementDateTimeConverter]::ToDateTime($Point.CreationTime).ToUniversalTime().ToString('o')
    }
}

function Get-TunePilotRestorePoint {
    param([string] $Description, [int] $SequenceNumber)

    $creationSeconds = $null
    $creationError = $null
    $checkpointWarning = @()
    if (-not $SequenceNumber) {
        Write-Host 'Creating a Windows restore point...' -ForegroundColor Green
        $timer = [Diagnostics.Stopwatch]::StartNew()
        try {
            Checkpoint-Computer -Description $Description -RestorePointType MODIFY_SETTINGS -WarningVariable checkpointWarning -WarningAction SilentlyContinue
        } catch {
            $creationError = $_.Exception.Message
        }
        $creationSeconds = [Math]::Round($timer.Elapsed.TotalSeconds, 2)
    } else {
        Write-Host 'Verifying the existing TunePilot restore point...' -ForegroundColor Green
    }

    $timer = [Diagnostics.Stopwatch]::StartNew()
    $verificationError = $null
    $points = @()
    $point = $null
    try {
        $points = @(Get-ComputerRestorePoint)
        $point = $points | Where-Object {
            $_.Description -eq $Description -and (-not $SequenceNumber -or $_.SequenceNumber -eq $SequenceNumber)
        } | Select-Object -First 1
    } catch {
        $verificationError = $_.Exception.Message
    }
    $verificationSeconds = [Math]::Round($timer.Elapsed.TotalSeconds, 2)

    $detail = (@($creationError) + @($checkpointWarning | ForEach-Object { [string]$_ }) |
        Where-Object { $_ }) -join ' '
    $retryAfter = $null
    if (-not $point -and $detail -match 'SystemRestorePointCreationFrequency|within (the last|the past)|already.*(hour|minute)') {
        $latest = $points | Sort-Object SequenceNumber -Descending | Select-Object -First 1
        $latestTime = Get-RestorePointTime $latest
        if ($latestTime) {
            $frequencyKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
            $setting = Get-ItemProperty -LiteralPath $frequencyKey -Name SystemRestorePointCreationFrequency -ErrorAction SilentlyContinue
            $minutes = 1440
            if ($null -ne $setting) { $minutes = $setting.SystemRestorePointCreationFrequency }
            $candidate = [DateTimeOffset]::Parse($latestTime).AddMinutes($minutes)
            if ($candidate -gt [DateTimeOffset]::UtcNow) { $retryAfter = $candidate.ToString('o') }
        }
    }

    [pscustomobject]@{
        Verified = [bool]$point
        Description = $Description
        CreationTimeUtc = if ($point) { Get-RestorePointTime $point } else { $null }
        SequenceNumber = $point.SequenceNumber
        CreationSeconds = $creationSeconds
        VerificationSeconds = $verificationSeconds
        RetryAfterUtc = $retryAfter
        Error = if ($point) { $null }
        elseif ($verificationError) { $verificationError }
        elseif ($detail) { $detail }
        else { 'Windows did not return the matching restore point.' }
    }
}

function New-RegistryBackupDirectory {
    param([Security.Principal.SecurityIdentifier] $UserSid, [string] $Id)

    $localData = Get-Item -LiteralPath ([Environment]::GetFolderPath('LocalApplicationData')) -Force
    if (-not ($localData -is [IO.DirectoryInfo]) -or [IO.DriveInfo]::new($localData.Root.FullName).DriveType -ne 'Fixed') {
        throw 'Registry backups require a local AppData folder on a fixed drive.'
    }
    for ($parent = $localData; $parent; $parent = $parent.Parent) {
        if ($parent.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Registry backup path includes a linked directory ($($parent.FullName))."
        }
    }

    $folder = $localData.FullName
    foreach ($part in 'TunePilot', 'RegistryBackups') {
        $folder = Join-Path $folder $part
        $directory = [IO.Directory]::CreateDirectory($folder)
        if ($directory.Attributes -band [IO.FileAttributes]::ReparsePoint) {
            throw "Registry backup path includes a linked directory ($folder)."
        }
    }

    $path = Join-Path $folder $Id
    if (Test-Path -LiteralPath $path) { throw "The registry backup folder already exists ($path)." }
    $security = [Security.AccessControl.DirectorySecurity]::new()
    $security.SetAccessRuleProtection($true, $false)
    foreach ($sid in $UserSid, ([Security.Principal.SecurityIdentifier]::new('S-1-5-18'))) {
        $rule = [Security.AccessControl.FileSystemAccessRule]::new(
            $sid, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow'
        )
        $security.AddAccessRule($rule)
    }
    [IO.Directory]::CreateDirectory($path, $security).FullName
}

function Save-TunePilotRegistry {
    param([Security.Principal.SecurityIdentifier] $UserSid, [string] $Id, $RestorePoint)

    $timer = [Diagnostics.Stopwatch]::StartNew()
    $reg = Join-Path ([Environment]::SystemDirectory) 'reg.exe'
    $path = New-RegistryBackupDirectory $UserSid $Id
    $hives = [ordered]@{
        'SYSTEM.hiv' = 'HKLM\SYSTEM'
        'SOFTWARE.hiv' = 'HKLM\SOFTWARE'
        'NTUSER.hiv' = "HKU\$UserSid"
    }
    if (Test-Path -LiteralPath "Registry::HKEY_USERS\${UserSid}_Classes") {
        $hives['UsrClass.hiv'] = "HKU\${UserSid}_Classes"
    }
    $entries = foreach ($hive in $hives.GetEnumerator()) {
        Write-Host "Saving $($hive.Key)..." -ForegroundColor Green
        $file = Join-Path $path $hive.Key
        try {
            # Capture native stderr as part of the result on Windows PowerShell 5.1.
            $ErrorActionPreference = 'Continue'
            try { $output = & $reg save $hive.Value $file 2>&1 } finally { $ErrorActionPreference = 'Stop' }
            if ($LASTEXITCODE -ne 0) {
                $message = ($output | ForEach-Object { [string]$_ }) -join ' '
                if ($message) { throw $message }
                throw "reg save exited with code $LASTEXITCODE."
            }
            $stream = [IO.File]::OpenRead($file)
            try {
                $header = New-Object byte[] 4
                if ($stream.Length -lt 4096 -or $stream.Read($header, 0, 4) -ne 4 -or
                    [Text.Encoding]::ASCII.GetString($header) -cne 'regf') {
                    throw 'The saved file did not have a valid registry hive header.'
                }
                [pscustomobject]@{ Key = $hive.Value; File = $hive.Key; Saved = $true; Bytes = $stream.Length }
            } finally {
                $stream.Dispose()
            }
        } catch {
            [pscustomobject]@{ Key = $hive.Value; File = $hive.Key; Saved = $false; Error = $_.Exception.Message }
        }
    }

    $backup = [pscustomobject]@{
        Status = if ($entries.Saved -contains $false) { 'Incomplete' } else { 'Completed' }
        Path = $path
        RestorePoint = $RestorePoint
        Hives = @($entries)
        ElapsedSeconds = [Math]::Round($timer.Elapsed.TotalSeconds, 2)
        Error = $null
    }
    try {
        $backup | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $path 'manifest.json') -Encoding UTF8
    } catch {
        $backup.Status = 'Incomplete'
        $backup.Error = "Could not write the backup manifest. $($_.Exception.Message)"
    }
    $backup
}

if ([bool]$RestorePointSequenceNumber -ne [bool]$RestorePointDescription) {
    throw 'Supply both the verified restore point sequence number and its description to retry only the backup.'
}
if (-not $RunId) { $RunId = [guid]::NewGuid().ToString('N') }
$reportPath = Join-Path $PSScriptRoot "tunepilot-recovery-$RunId.json"
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$description = if ($RestorePointDescription) { $RestorePointDescription } else { "TunePilot $RunId" }

if (-not $ExpectedUserSid) {
    $systemPath = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) {
        Join-Path ([Environment]::GetFolderPath('Windows')) 'Sysnative'
    } else { [Environment]::SystemDirectory }
    $powerShell = Join-Path $systemPath 'WindowsPowerShell\v1.0\powershell.exe'
    $arguments = "-NoLogo -NoProfile -NonInteractive -File ""$PSCommandPath"" -RunId $RunId -ExpectedUserSid $($identity.User.Value)"
    if ($RestorePointSequenceNumber) {
        $arguments += " -RestorePointSequenceNumber $RestorePointSequenceNumber -RestorePointDescription ""$description"""
    }
    $launch = @{
        FilePath = $powerShell; ArgumentList = $arguments; WorkingDirectory = $PSScriptRoot
        WindowStyle = 'Normal'; PassThru = $true; Wait = $true
    }
    if (-not $isAdmin) { $launch.Verb = 'RunAs' }
    try {
        $child = Start-Process @launch
        $report = Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
        if ([string]::IsNullOrWhiteSpace($report)) {
            throw "TunePilot Helper returned no report (exit $($child.ExitCode)). Check the restore point '$description' and backup run '$RunId' before retrying."
        }
        $report
        Remove-Item -LiteralPath $reportPath -ErrorAction SilentlyContinue
        exit $child.ExitCode
    } catch {
        $cause = $_.Exception
        while ($cause -and -not ($cause -is [ComponentModel.Win32Exception])) { $cause = $cause.InnerException }
        if ($cause -and $cause.NativeErrorCode -eq 1223) {
            [pscustomobject]@{ Status = 'Cancelled'; Error = 'Windows elevation was cancelled.' } | ConvertTo-Json -Compress
            exit 1
        }
        throw
    }
}

$result = [ordered]@{ Status = 'Blocked'; RunId = $RunId; RestorePoint = $null; RegistryBackup = $null; Error = $null }
$reportStream = [IO.File]::Open($reportPath, 'CreateNew', 'Write', 'None')
$mutex = $null
$ownsMutex = $false
try {
    . (Join-Path $PSScriptRoot 'Show-TunePilotBanner.ps1')
    Show-TunePilotBanner
    if (-not $isAdmin) { throw 'Administrator access is required for recovery setup.' }
    if ($identity.User.Value -ne $ExpectedUserSid) { throw 'Approve elevation as the original Windows user to back up their registry.' }
    $os = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    if ($os.InstallationType -ne 'Client' -or [int]$os.CurrentBuildNumber -lt 10240) {
        throw 'TunePilot recovery setup requires a Windows 10 or 11 client.'
    }

    $mutex = [Threading.Mutex]::new($false, 'Global\WindowsOptimizerMiniRecovery')
    try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { throw 'TunePilot recovery setup is already running. Wait for the existing helper.' }

    $result.RestorePoint = Get-TunePilotRestorePoint $description $RestorePointSequenceNumber
    if (-not $result.RestorePoint.Verified) { throw $result.RestorePoint.Error }

    Write-Host "Restore point verified (#$($result.RestorePoint.SequenceNumber)). Backing up the registry..." -ForegroundColor Green
    $result.Status = 'Partial'
    $result.RegistryBackup = Save-TunePilotRegistry $identity.User $RunId $result.RestorePoint
    if ($result.RegistryBackup.Status -eq 'Completed') {
        $result.Status = 'Completed'
        Write-Host "Registry backup saved to $($result.RegistryBackup.Path)" -ForegroundColor Green
    } else {
        Write-Host "Registry backup incomplete. See the result for $($result.RegistryBackup.Path)." -ForegroundColor Green
    }
} catch {
    $result.Error = $_.Exception.Message
    Write-Host $result.Error -ForegroundColor Green
} finally {
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
    try {
        $bytes = [Text.Encoding]::UTF8.GetBytes(($result | ConvertTo-Json -Depth 8 -Compress))
        $reportStream.Write($bytes, 0, $bytes.Length)
    } finally {
        $reportStream.Dispose()
    }
}
Start-Sleep -Milliseconds 1600
if ($result.Status -ne 'Completed') { exit 1 }
