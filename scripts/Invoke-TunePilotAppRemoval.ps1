[CmdletBinding(DefaultParameterSetName = 'Remove')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Remove')]
    [ValidateSet('Automatic', 'Optional')] [string] $Phase,
    [Parameter(ParameterSetName = 'Remove')] [string[]] $Keep,
    [Parameter(ParameterSetName = 'Remove')] [switch] $KeepNone,
    [Parameter(ParameterSetName = 'Remove')] [ValidateNotNullOrEmpty()] [string[]] $OfferedApps,
    [Parameter(Mandatory, ParameterSetName = 'Restore')] [string] $Journal,
    [Parameter(ParameterSetName = 'Restore')] [string[]] $App,
    [Parameter(ParameterSetName = 'Restore')] [switch] $All,
    [switch] $Apply
)

$ErrorActionPreference = 'Stop'
$catalog = Import-PowerShellDataFile (Join-Path $PSScriptRoot 'TunePilotApps.psd1')
$windowsUser = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$appPackageTypes = 'Main', 'Bundle', 'Framework'
$teamsAddInName = 'Microsoft Teams Meeting Add-in for Microsoft Office'
$teamsAddInHelp = 'https://learn.microsoft.com/en-us/troubleshoot/microsoftteams/meetings/resolve-teams-meeting-add-in-issues'
$edgeFallback = Join-Path $PSScriptRoot 'Invoke-TunePilotEdgeFallback.ps1'

function Get-DesktopPrograms {
    $roots = @{
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' = 'user'
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall' = 'machine'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall' = 'machine'
    }
    foreach ($root in $roots.Keys) {
        if (Test-Path -LiteralPath $root) {
            Get-ItemProperty -Path "$root\*" | Select-Object DisplayName, Publisher, PSChildName, NoRemove, WindowsInstaller, UninstallString,
                @{ Name = 'Scope'; Expression = { $roots[$root] } }
        }
    }
}

function Find-AppxPackage([string] $Family) {
    Get-AppxPackage -Name ($Family.Split('_')[0]) -PackageTypeFilter $appPackageTypes |
        Where-Object PackageFamilyName -EQ $Family
}

function Invoke-WinGet([string[]] $Arguments) {
    $alias = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'Microsoft\WindowsApps\winget.exe'
    if (-not (Test-Path -LiteralPath $alias -PathType Leaf)) { throw 'WinGet is unavailable.' }
    $ErrorActionPreference = 'Continue'
    $message = (& $alias @Arguments 2>&1 | Out-String).Trim()
    if ($LASTEXITCODE -ne 0) { throw "WinGet exited with code $LASTEXITCODE. $message" }
}

function New-AppResult($Name, $Type, $Identity, $Scope, $Status, $Detail) {
    [pscustomobject]@{ Name = $Name; Type = $Type; Identity = $Identity; Scope = $Scope; Status = $Status; Detail = $Detail }
}

function Test-DesktopOfficeApp([string] $Executable) {
    $roots = @(
        'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths'
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths'
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\App Paths'
    )
    foreach ($appPaths in $roots) {
        $key = Get-Item -LiteralPath "$appPaths\$Executable" -ErrorAction SilentlyContinue
        if (-not $key) { continue }
        $path = $key.GetValue('')
        if ($path -and (Test-Path -LiteralPath $path.Trim('"') -PathType Leaf)) { return $true }
    }
    return $false
}

function Get-RemovalPlan {
    param($Packages, $DesktopPrograms, $RequestedApps)

    foreach ($name in ($RequestedApps.Keys | Sort-Object)) {
        $entry = $RequestedApps[$name]
        if ($name -in $Keep) {
            New-AppResult $name $null $null $null 'Kept' $null
            continue
        }
        if ($entry.Reason) {
            New-AppResult $name $null $null $null 'Skipped' $entry.Reason
            continue
        }
        if ($entry.ProtectedReason) {
            $systemPath = Join-Path ([Environment]::GetFolderPath('Windows')) $entry.SystemFile
            if ((Test-Path -LiteralPath $systemPath -PathType Leaf) -or ($Packages | Where-Object { $_.PackageFamilyName -in $entry.Appx })) {
                New-AppResult $name 'WindowsComponent' $null 'machine' 'Skipped' $entry.ProtectedReason
            } else {
                New-AppResult $name $null $null $null 'Absent' $null
            }
            continue
        }

        $found = $false
        foreach ($family in $entry.Appx) {
            $matches = @($Packages | Where-Object PackageFamilyName -EQ $family)
            if (-not $matches) { continue }
            $found = $true
            if ($matches | Where-Object { $_.NonRemovable -or $_.IsFramework -or $_.IsPartiallyStaged }) {
                New-AppResult $name 'Appx' $family 'user' 'Skipped' 'Windows marks this package as protected, shared, or incomplete.'
            } else {
                New-AppResult $name 'Appx' $family 'user' 'Eligible' $null
            }
        }
        if ($entry.Desktop) {
            $desktop = $entry.Desktop
            $matches = $DesktopPrograms | Where-Object { $_.DisplayName -in $desktop.Names -and $_.Publisher -in $desktop.Publishers }
            foreach ($scope in ($matches.Scope | Sort-Object -Unique)) {
                $found = $true
                if (-not $desktop.Id) {
                    New-AppResult $name 'Desktop' $null $scope 'Skipped' "Use Installed apps for this desktop edition. Official site: $($desktop.Url)"
                } elseif ($matches | Where-Object { $_.Scope -eq $scope -and ($_.NoRemove -eq 1 -or -not $_.UninstallString) }) {
                    if ($desktop.Id -eq 'Microsoft.Edge' -and $scope -eq 'machine') {
                        $fallback = & $edgeFallback
                        New-AppResult $name 'Desktop' $desktop.Id $scope $fallback.Status $fallback.Detail
                    } else {
                        New-AppResult $name 'Desktop' $desktop.Id $scope 'Skipped' 'Windows does not expose an uninstaller for this installation.'
                    }
                } else {
                    New-AppResult $name 'Desktop' $desktop.Id $scope 'Eligible' $null
                }
            }
        }
        if ($entry.OfficeExe -and (Test-DesktopOfficeApp $entry.OfficeExe)) {
            $found = $true
            New-AppResult $name 'Desktop' 'Office suite' $null 'Skipped' 'This desktop Office application is outside the Store app uninstall.'
        }
        if ($entry.TeamsAddIn) {
            foreach ($item in ($DesktopPrograms | Where-Object DisplayName -EQ $teamsAddInName)) {
                $found = $true
                if ($item.Publisher -eq 'Microsoft Corporation' -and $item.WindowsInstaller -eq 1 -and
                    $item.PSChildName -match '^\{[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}\}$' -and $item.NoRemove -ne 1) {
                    New-AppResult $name 'TeamsAddIn' $item.PSChildName $item.Scope 'Eligible' $null
                } else {
                    New-AppResult $name 'TeamsAddIn' $null $item.Scope 'Skipped' 'The Microsoft Teams add-in installer could not be verified.'
                }
            }
        }
        if (-not $found) { New-AppResult $name $null $null $null 'Absent' $null }
    }
}

function Invoke-EdgeFallback {
    $reportName = 'tunepilot-edge-' + [guid]::NewGuid().ToString('N') + '.json'
    $reportPath = Join-Path $PSScriptRoot $reportName
    $powerShell = Join-Path ([Environment]::SystemDirectory) 'WindowsPowerShell\v1.0\powershell.exe'
    $arguments = '-NoProfile -NonInteractive -File "{0}" -Apply -ExpectedUserSid {1} -ReportName {2}' -f $edgeFallback, $windowsUser, $reportName
    try {
        $null = Start-Process -FilePath $powerShell -ArgumentList $arguments -Verb RunAs -WindowStyle Hidden -Wait -PassThru
        if (-not (Test-Path -LiteralPath $reportPath -PathType Leaf)) { throw 'The elevated Edge helper returned no result.' }
        Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } finally {
        if (Test-Path -LiteralPath $reportPath -PathType Leaf) { Remove-Item -LiteralPath $reportPath }
    }
}

function Remove-CatalogApp($item, $entry) {
    switch ($item.Type) {
        'Appx' {
            $packages = @(Find-AppxPackage $item.Identity)
            if (-not $packages) { $item.Status = 'Absent'; return }
            if ($packages | Where-Object { $_.NonRemovable -or $_.IsFramework -or $_.IsPartiallyStaged }) {
                throw 'Windows now marks the package as protected, shared, or incomplete.'
            }
            $bundle = @($packages | Where-Object IsBundle)
            if ($bundle) { $packages = $bundle }
            foreach ($package in $packages) { Remove-AppxPackage -Package $package.PackageFullName -Confirm:$false }
            if (Find-AppxPackage $item.Identity) { throw 'The package is still registered.' }
        }
        'Desktop' {
            $current = @(Get-DesktopPrograms | Where-Object { $_.DisplayName -in $entry.Desktop.Names -and $_.Publisher -in $entry.Desktop.Publishers -and $_.Scope -eq $item.Scope })
            if (-not $current) { $item.Status = 'Absent'; return }
            if ($current | Where-Object { $_.NoRemove -eq 1 -or -not $_.UninstallString }) {
                if ($entry.Desktop.Id -ne 'Microsoft.Edge' -or $item.Scope -ne 'machine') {
                    throw 'Windows does not expose an uninstaller for this installation.'
                }
                $fallback = Invoke-EdgeFallback
                if ($fallback.Status -ne 'Removed') { throw $fallback.Detail }
                $item.Detail = $fallback.Detail
            } else {
                Invoke-WinGet @('uninstall', '--id', $entry.Desktop.Id, '--exact', '--scope', $item.Scope, '--source', 'winget', '--silent', '--disable-interactivity')
            }
            if (Get-DesktopPrograms | Where-Object { $_.DisplayName -in $entry.Desktop.Names -and $_.Publisher -in $entry.Desktop.Publishers -and $_.Scope -eq $item.Scope }) {
                throw 'The desktop program is still registered in Windows.'
            }
        }
        'TeamsAddIn' {
            $current = Get-DesktopPrograms | Where-Object { $_.PSChildName -eq $item.Identity -and $_.Scope -eq $item.Scope }
            if (-not $current) { $item.Status = 'Absent'; return }
            if (Get-Process -Name OUTLOOK -ErrorAction SilentlyContinue) { throw 'Close classic Outlook before retrying the Teams Meeting Add-in.' }
            $installer = New-Object -ComObject WindowsInstaller.Installer
            $productName = $installer.GetType().InvokeMember('ProductInfo', 'GetProperty', $null, $installer, @($item.Identity, 'InstalledProductName'))
            if ($productName -ne $teamsAddInName) { throw 'Windows Installer did not identify this product as the Teams add-in.' }
            $msiexec = Join-Path ([Environment]::SystemDirectory) 'msiexec.exe'
            $options = @{ FilePath = $msiexec; ArgumentList = @('/x', $item.Identity, '/qn', '/norestart'); WindowStyle = 'Hidden' }
            $principal = [Security.Principal.WindowsPrincipal]::new([Security.Principal.WindowsIdentity]::GetCurrent())
            if ($item.Scope -eq 'machine' -and -not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
                $options.Verb = 'RunAs'
            }
            $process = Start-Process @options -Wait -PassThru
            if ($process.ExitCode -notin 0, 3010) { throw "Windows Installer exited with code $($process.ExitCode)." }
            if (Get-DesktopPrograms | Where-Object { $_.PSChildName -eq $item.Identity -and $_.Scope -eq $item.Scope }) {
                throw 'The Teams add-in is still registered in Windows.'
            }
            if ($process.ExitCode -eq 3010) { $item.Detail = 'Windows Installer requested a restart.' }
        }
    }
}

function Restore-CatalogApp($item, $entry) {
    switch ($item.Type) {
        'Appx' {
            if ($item.Identity -notin $entry.Appx -or $item.Scope -ne 'user') { throw 'Invalid package in the removal journal.' }
            if (Find-AppxPackage $item.Identity) { $item.Status = 'AlreadyInstalled'; return }
            try { Add-AppxPackage -RegisterByFamilyName -MainPackage $item.Identity | Out-Null } catch { Write-Verbose $_.Exception.Message }
            if (Find-AppxPackage $item.Identity) { $item.Status = 'Restored'; return }
            if ($entry.Store -and $entry.Store.ContainsKey($item.Identity)) {
                $storeId = $entry.Store[$item.Identity]
                try {
                    Invoke-WinGet @('install', '--id', $storeId, '--exact', '--source', 'msstore', '--accept-source-agreements', '--accept-package-agreements', '--disable-interactivity')
                    if (Find-AppxPackage $item.Identity) { $item.Status = 'Restored'; return }
                    if ($item.Identity -eq 'MicrosoftTeams_8wekyb3d8bbwe' -and (Find-AppxPackage 'MSTeams_8wekyb3d8bbwe')) {
                        $item.Status = 'Restored'
                        $item.Detail = 'Installed the current Microsoft Teams app.'
                        return
                    }
                } catch { Write-Verbose $_.Exception.Message }
                $item.Detail = "Open ms-windows-store://pdp/?ProductId=$storeId and select Install."
            } else {
                $family = [uri]::EscapeDataString($item.Identity)
                $item.Detail = "Open ms-windows-store://pdp/?PFN=$family and select Install if available."
            }
            if ($entry.Help) { $item.Detail += " Official recovery information: $($entry.Help)" }
            $item.Status = 'NeedsUser'
        }
        'Desktop' {
            $desktop = $entry.Desktop
            if (-not $desktop.Id -or $item.Identity -ne $desktop.Id -or $item.Scope -notin 'user', 'machine') {
                throw 'Invalid desktop program in the removal journal.'
            }
            if (Get-DesktopPrograms | Where-Object { $_.DisplayName -in $desktop.Names -and $_.Publisher -in $desktop.Publishers -and $_.Scope -eq $item.Scope }) {
                $item.Status = 'AlreadyInstalled'
                return
            }
            try {
                Invoke-WinGet @('install', '--id', $desktop.Id, '--exact', '--scope', $item.Scope, '--source', 'winget', '--disable-interactivity')
                if (-not (Get-DesktopPrograms | Where-Object { $_.DisplayName -in $desktop.Names -and $_.Publisher -in $desktop.Publishers -and $_.Scope -eq $item.Scope })) {
                    throw 'The installer finished but the desktop program registration is missing.'
                }
                $item.Status = 'Restored'
            } catch {
                $item.Status = 'NeedsUser'
                $item.Detail = "$($_.Exception.Message) Official installer: $($desktop.Url)"
            }
        }
        'TeamsAddIn' {
            if (-not $entry.TeamsAddIn) { throw 'Invalid Teams add-in in the removal journal.' }
            if (Get-DesktopPrograms | Where-Object { $_.DisplayName -eq $teamsAddInName -and $_.Publisher -eq 'Microsoft Corporation' }) {
                $item.Status = 'AlreadyInstalled'
            } else {
                $item.Status = 'NeedsUser'
                $item.Detail = "Sign in to the current Teams app, then reopen classic Outlook. If the add-in remains absent, follow $teamsAddInHelp"
            }
        }
        default { throw 'Unknown app type in the removal journal.' }
    }
}

function Add-JournalEntry($Writer, $Item) {
    $Writer.WriteLine(($Item | ConvertTo-Json -Compress))
    $Writer.Flush()
}

$results = @()
$writer = $null
$ownsMutex = $false
$mutex = $null
try {
    if ($Apply) {
        $mutex = [Threading.Mutex]::new($false, "Global\TunePilotAppChanges-$windowsUser")
        try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
        if (-not $ownsMutex) { throw 'Another TunePilot app change is running for this Windows account.' }
    }
    if ($PSCmdlet.ParameterSetName -eq 'Remove') {
        $requestedApps = $catalog[$Phase]
        if ($Phase -eq 'Automatic' -and ($Keep -or $KeepNone)) { throw 'The keep list applies only to the Optional phase.' }
        if ($Apply -and -not $OfferedApps) { throw 'Supply -OfferedApps with the app names from the phase preview.' }
        if ($OfferedApps) {
            $requestedApps = @{}
            foreach ($name in $OfferedApps) {
                if (-not $catalog[$Phase].ContainsKey($name)) { throw "Unknown offered app: $name" }
                $requestedApps[$name] = $catalog[$Phase][$name]
            }
        }
        if ($Phase -eq 'Optional') {
            if (($KeepNone -and $Keep) -or ($Apply -and -not ($KeepNone -or $Keep))) { throw 'Supply an explicit keep list or -KeepNone.' }
            foreach ($name in $Keep) {
                if (-not $requestedApps.ContainsKey($name)) { throw "The keep-list app was not offered: $name" }
            }
        }
        $packages = @(Get-AppxPackage -PackageTypeFilter $appPackageTypes)
        $results = @(Get-RemovalPlan -Packages $packages -DesktopPrograms @(Get-DesktopPrograms) -RequestedApps $requestedApps)
        $eligible = @($results | Where-Object Status -EQ 'Eligible')
        if ($Apply -and $eligible) {
            $folder = Join-Path ([Environment]::GetFolderPath('LocalApplicationData')) 'TunePilot\AppRemoval'
            [void][IO.Directory]::CreateDirectory($folder)
            $Journal = Join-Path $folder ([guid]::NewGuid().ToString('N') + '.jsonl')
            $writer = [IO.StreamWriter]::new([IO.File]::Open($Journal, 'CreateNew', 'Write', 'Read'))
            Add-JournalEntry $writer @{ Version = 1; UserSid = $windowsUser; Phase = $Phase }
            foreach ($item in $eligible) {
                $item.Status = 'Pending'
                Add-JournalEntry $writer $item
                try {
                    Remove-CatalogApp $item $requestedApps[$item.Name]
                    if ($item.Status -eq 'Pending') { $item.Status = 'Removed' }
                } catch {
                    $item.Status = 'Failed'
                    $item.Detail = $_.Exception.Message
                }
                Add-JournalEntry $writer $item
            }
        }
    } else {
        if (($App -and $All) -or -not ($App -or $All)) { throw 'Supply an app name from the journal or explicitly select -All.' }
        $lines = @(Get-Content -LiteralPath $Journal -Encoding UTF8)
        if (-not $lines) { throw 'The removal journal is empty.' }
        $header = $lines[0] | ConvertFrom-Json
        if ($header.Version -ne 1 -or $header.UserSid -ne $windowsUser -or $header.Phase -notin 'Automatic', 'Optional') {
            throw 'This is not a TunePilot removal journal for the current Windows account.'
        }
        $requestedApps = $catalog[$header.Phase]
        $records = [ordered]@{}
        foreach ($line in ($lines | Select-Object -Skip 1)) {
            try { $item = $line | ConvertFrom-Json } catch { continue }
            if ($item.Name -and ($All -or $item.Name -in $App) -and $requestedApps.ContainsKey($item.Name)) {
                $records["$($item.Name)|$($item.Type)|$($item.Scope)|$($item.Identity)"] = $item
            }
        }
        $results = @($records.Values | Where-Object Status -In 'Removed', 'Pending' | Sort-Object { $_.Type -eq 'TeamsAddIn' })
        if (-not $results) { throw 'No matching removal was recorded in this journal.' }
        foreach ($item in $results) {
            $item.Status = 'Eligible'
            $item.Detail = $null
            if (-not $Apply) { continue }
            try { Restore-CatalogApp $item $requestedApps[$item.Name] } catch {
                $item.Status = 'Failed'
                $item.Detail = $_.Exception.Message
            }
        }
    }
    $report = [ordered]@{ Journal = $Journal; Results = $results }
    if ($Phase -eq 'Optional' -and -not $Apply) {
        $choiceNames = @($results | Where-Object Status -EQ 'Eligible' | Select-Object -ExpandProperty Name -Unique)
        $number = 0
        $report.Choices = @(foreach ($name in $catalog.OptionalOrder) {
            if ($name -in $choiceNames) {
                $number++
                [pscustomobject]@{ Number = $number; Name = $name }
            }
        })
    }
    [pscustomobject] $report | ConvertTo-Json -Depth 4
} finally {
    if ($writer) { $writer.Dispose() }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
