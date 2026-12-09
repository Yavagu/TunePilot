[CmdletBinding()]
param(
    [ValidateSet('Status', 'Disable', 'Restore')] [string] $Action = 'Status',
    [string] $ExpectedUserSid,
    [ValidatePattern('^tunepilot-bitlocker-[0-9a-f]{32}\.json$')] [string] $ReportName
)

$ErrorActionPreference = 'Stop'
$systemDirectory = [Environment]::SystemDirectory
$systemDrive = [IO.Path]::GetPathRoot([Environment]::GetFolderPath('Windows')).TrimEnd('\')
if ($Action -eq 'Restore') {
    Start-Process -FilePath (Join-Path $systemDirectory 'control.exe') -ArgumentList '/name', 'Microsoft.BitLockerDriveEncryption'
    [pscustomobject]@{ Status = 'OpenedSettings'; MountPoint = $systemDrive } | ConvertTo-Json -Compress
    return
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$userSid = $identity.User.Value
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin -and -not $ReportName) {
    $powerShell = Join-Path $systemDirectory 'WindowsPowerShell\v1.0\powershell.exe'
    $childReport = 'tunepilot-bitlocker-' + [guid]::NewGuid().ToString('N') + '.json'
    $childReportPath = Join-Path $PSScriptRoot $childReport
    $arguments = '-NoProfile -NonInteractive -File "{0}" -Action {1} -ExpectedUserSid {2} -ReportName {3}' -f $PSCommandPath, $Action, $userSid, $childReport
    try {
        $null = Start-Process -FilePath $powerShell -ArgumentList $arguments -Verb RunAs -WindowStyle Hidden -Wait -PassThru
        if (-not (Test-Path -LiteralPath $childReportPath -PathType Leaf)) { throw 'Windows PowerShell returned no BitLocker result.' }
        Get-Content -LiteralPath $childReportPath -Raw -Encoding UTF8
    } finally {
        if (Test-Path -LiteralPath $childReportPath -PathType Leaf) { Remove-Item -LiteralPath $childReportPath }
    }
    return
}

$result = [ordered]@{ Status = 'Blocked'; MountPoint = $systemDrive; ProtectionStatus = $null; EncryptionPercentage = $null; Detail = $null }
try {
    if (-not $isAdmin -or ($ReportName -and $ExpectedUserSid -ne $userSid)) {
        throw 'BitLocker requires administrator access as the original Windows user.'
    }
    $volume = Get-BitLockerVolume -MountPoint $systemDrive
    if (-not $volume -or $volume.VolumeType -ne 'OperatingSystem') { throw 'Windows did not identify the operating-system volume.' }
    if ($Action -eq 'Disable' -and $volume.VolumeStatus -notin 'FullyDecrypted', 'DecryptionInProgress', 'DecryptionPaused') {
        Disable-BitLocker -MountPoint $systemDrive -Confirm:$false | Out-Null
        $volume = Get-BitLockerVolume -MountPoint $systemDrive
        if ($volume.VolumeStatus -notin 'FullyDecrypted', 'DecryptionInProgress', 'DecryptionPaused') {
            throw "Windows reported $($volume.VolumeStatus) after requesting decryption."
        }
    }
    $result.Status = [string]$volume.VolumeStatus
    $result.ProtectionStatus = [string]$volume.ProtectionStatus
    $result.EncryptionPercentage = $volume.EncryptionPercentage
} catch {
    $result.Detail = $_.Exception.Message
}

if ($ReportName) {
    $reportPath = Join-Path $PSScriptRoot $ReportName
    $report = [IO.StreamWriter]::new([IO.File]::Open($reportPath, 'CreateNew', 'Write', 'Read'))
    try { $report.WriteLine(($result | ConvertTo-Json -Compress)) } finally { $report.Dispose() }
} else {
    $result | ConvertTo-Json -Compress
}
