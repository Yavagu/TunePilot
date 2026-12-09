[CmdletBinding()]
param(
    [switch] $Apply,
    [string] $ExpectedUserSid,
    [ValidatePattern('^tunepilot-edge-[0-9a-f]{32}\.json$')] [string] $ReportName
)

$ErrorActionPreference = 'Stop'
$result = [ordered]@{ Status = 'Skipped'; Detail = $null }
$placeholder = $null
$legacyFolder = $null
$createdFolder = $false
$createdPlaceholder = $false
try {
    $policyPath = 'HKLM:\SOFTWARE\Policies\Microsoft\EdgeUpdate'
    if (Test-Path -LiteralPath $policyPath) {
        $policy = Get-Item -LiteralPath $policyPath
        if ($policy.GetValue('Uninstall{56eb18f8-b008-4cbd-b6d2-8c97fe7e9062}') -eq 3) {
            throw 'Microsoft Edge removal is blocked by Edge Update policy.'
        }
    }

    # The uninstall registration identifies the stable browser and its local setup.
    $uninstallRoots = @(
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge'
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\Microsoft Edge'
    )
    $setup = $null
    foreach ($key in $uninstallRoots) {
        $edge = Get-ItemProperty -LiteralPath $key -ErrorAction SilentlyContinue
        if ($edge.DisplayName -eq 'Microsoft Edge' -and $edge.Publisher -eq 'Microsoft Corporation' -and
            $edge.UninstallString -match '^"([^"]+)"\s+.*--channel=stable\b') {
            $setup = $Matches[1]
            break
        }
    }
    if (-not $setup) { throw 'The stable Microsoft Edge installer was not identified.' }
    $setup = [IO.Path]::GetFullPath($setup)
    $programFolders = @([Environment]::GetFolderPath('ProgramFilesX86'), [Environment]::GetFolderPath('ProgramFiles')) |
        Where-Object { $_ } | Select-Object -Unique
    $expected = @($programFolders | ForEach-Object {
        [regex]::Escape((Join-Path $_ 'Microsoft\Edge\Application')) + '\\(?:\d+\.){3}\d+\\Installer\\setup\.exe'
    })
    if ($setup -notmatch ('^(?:' + ($expected -join '|') + ')$') -or -not (Test-Path -LiteralPath $setup -PathType Leaf)) {
        throw 'Edge Setup was not found in its expected Program Files location.'
    }
    $signature = Get-AuthenticodeSignature -LiteralPath $setup
    if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch '(?:^|,\s*)O=Microsoft Corporation(?:,|$)') {
        throw 'Edge Setup does not have a valid Microsoft signature.'
    }
    $result.Status = 'Eligible'

    if ($Apply) {
        $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
        $principal = [Security.Principal.WindowsPrincipal]::new($identity)
        if ($identity.User.Value -ne $ExpectedUserSid -or -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
            throw 'Run the Edge uninstaller with administrator access as the original Windows user.'
        }
        if (Get-Process -Name msedge -ErrorAction SilentlyContinue | Where-Object MainWindowHandle -NE 0) {
            throw 'Close open Microsoft Edge windows and retry its removal.'
        }

        # WinUtil's legacy Edge marker lets the stable installer select its browser uninstall path.
        $systemApps = Join-Path ([Environment]::GetFolderPath('Windows')) 'SystemApps'
        $legacyFolder = Join-Path $systemApps 'Microsoft.MicrosoftEdge_8wekyb3d8bbwe'
        $systemAppsItem = Get-Item -LiteralPath $systemApps -Force
        if ($systemAppsItem.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'The Windows SystemApps path is redirected.' }
        $legacyItem = Get-Item -LiteralPath $legacyFolder -Force -ErrorAction SilentlyContinue
        if (-not $legacyItem) {
            $legacyItem = New-Item -ItemType Directory -Path $legacyFolder
            $createdFolder = $true
        }
        if (-not $legacyItem.PSIsContainer -or ($legacyItem.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw 'The legacy Edge path is not a local directory.'
        }
        $placeholder = Join-Path $legacyFolder 'MicrosoftEdge.exe'
        $marker = Get-Item -LiteralPath $placeholder -Force -ErrorAction SilentlyContinue
        if ($marker) {
            if ($marker.PSIsContainer -or ($marker.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'The legacy Edge marker path is redirected.'
            }
        } else {
            $stream = [IO.File]::Open($placeholder, 'CreateNew', 'Write', 'None')
            $createdPlaceholder = $true
            $stream.Dispose()
        }

        $arguments = '--uninstall', '--msedge', '--channel=stable', '--system-level', '--force-uninstall'
        $process = Start-Process -FilePath $setup -ArgumentList $arguments -WindowStyle Hidden -Wait -PassThru
        if ($process.ExitCode -ne 0) { throw "Edge Setup exited with code $($process.ExitCode)." }
        $remaining = Get-ItemProperty -LiteralPath $uninstallRoots -ErrorAction SilentlyContinue | Where-Object DisplayName -EQ 'Microsoft Edge'
        $browser = Join-Path (Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $setup))) 'msedge.exe'
        if ($remaining -or (Test-Path -LiteralPath $browser -PathType Leaf)) { throw 'Microsoft Edge is still installed after running Setup.' }
        $result.Status = 'Removed'
    }
} catch {
    $result.Status = if ($Apply) { 'Failed' } else { 'Skipped' }
    $result.Detail = $_.Exception.Message
} finally {
    try {
        if ($createdPlaceholder -and (Test-Path -LiteralPath $placeholder)) {
            $marker = Get-Item -LiteralPath $placeholder -Force
            if (-not ($marker -is [IO.FileInfo]) -or $marker.Length -ne 0 -or ($marker.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw 'The temporary Edge marker changed during removal.'
            }
            Remove-Item -LiteralPath $placeholder
        }
        if ($createdFolder -and (Test-Path -LiteralPath $legacyFolder) -and -not (Get-ChildItem -LiteralPath $legacyFolder -Force)) {
            [IO.Directory]::Delete($legacyFolder)
        }
    } catch {
        $result.Detail = (@($result.Detail; $_.Exception.Message) -ne $null) -join ' '
    }
}

if ($ReportName) {
    $reportPath = Join-Path $PSScriptRoot $ReportName
    $report = [IO.StreamWriter]::new([IO.File]::Open($reportPath, 'CreateNew', 'Write', 'Read'))
    try { $report.WriteLine(($result | ConvertTo-Json -Compress)) } finally { $report.Dispose() }
} else {
    [pscustomobject] $result
}
