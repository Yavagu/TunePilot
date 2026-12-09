[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string] $Journal,
    [string[]] $App,
    [switch] $All,
    [switch] $Apply
)

& (Join-Path $PSScriptRoot 'Invoke-TunePilotAppRemoval.ps1') @PSBoundParameters
