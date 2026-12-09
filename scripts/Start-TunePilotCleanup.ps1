[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateRange(1, 2147483647)] [int] $RestorePointSequenceNumber,
    [Parameter(Mandatory)] [ValidateNotNullOrEmpty()] [string] $RestorePointDescription
)

$ErrorActionPreference = 'Stop'

function ConvertTo-ProcessArgument {
    param([string] $Value)

    # Start-Process joins its argument list. Quote each string for the Windows command line.
    return '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}

$powerShell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
$helper = Join-Path $PSScriptRoot 'Invoke-SharedCleanup.ps1'
$resultPath = Join-Path $PSScriptRoot ('tunepilot-result-' + [guid]::NewGuid().ToString('N') + '.json')
$userSid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$arguments = @(
    '-NoLogo -NoProfile -NonInteractive -File'
    (ConvertTo-ProcessArgument $helper)
    '-Apply -ShowWindow -RestorePointSequenceNumber'
    $RestorePointSequenceNumber
    '-RestorePointDescription'
    (ConvertTo-ProcessArgument $RestorePointDescription)
    '-ExpectedUserSid'
    (ConvertTo-ProcessArgument $userSid)
    '-ResultPath'
    (ConvertTo-ProcessArgument $resultPath)
) -join ' '

try {
    $child = Start-Process -FilePath $powerShell -ArgumentList $arguments -Verb RunAs -WorkingDirectory $PSScriptRoot -WindowStyle Normal -PassThru -Wait
    if (-not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
        throw "TunePilot Helper returned no report (exit code $($child.ExitCode)). Check whether Windows PowerShell blocked the script before retrying."
    }
    $report = Get-Content -Raw -Encoding UTF8 -LiteralPath $resultPath
    if ([string]::IsNullOrWhiteSpace($report)) { throw 'TunePilot Helper stopped before writing its report. Check the cleanup status before retrying.' }
    $report
    Remove-Item -LiteralPath $resultPath
    if ($child.ExitCode -ne 0) { exit $child.ExitCode }
} catch {
    $cause = $_.Exception
    while ($cause -and -not ($cause -is [ComponentModel.Win32Exception])) { $cause = $cause.InnerException }
    if ($cause -and $cause.NativeErrorCode -eq 1223) {
        [pscustomobject]@{ Status = 'Cancelled'; Error = 'Windows elevation was cancelled.' } | ConvertTo-Json -Compress
        exit 1
    }
    throw
}
