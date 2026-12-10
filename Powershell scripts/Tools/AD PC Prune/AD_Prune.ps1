<#
.SYNOPSIS
    Finds enabled AD computer accounts that have not logged on in X days,
    disables them, stamps the Description, and moves them to a holding OU.

.EXAMPLE
    # Dry run - shows what would happen, changes nothing
    .\AD_Prune.ps1 -WhatIf

.EXAMPLE
    # Real run - no confirmation prompts, safe for a scheduled task
    .\AD_Prune.ps1

.NOTES
    Requires the ActiveDirectory module (RSAT) and rights to disable and move computer objects.
    Uses LastLogonTimestamp, which replicates and is accurate to roughly 14 days. That is fine for a 120-day threshold.
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'None')]
param(
    [int]$DaysInactive = 120,

    [string]$TargetOU = 'OU=DisabledMachines,OU=zMaintenance,DC=OHL,DC=LOCAL',

    # OU to search (includes child OUs).
    [string]$SearchBase = 'OU=Machines,DC=OHL,DC=LOCAL',

    [string]$LogPath = 'C:\LOGS\AD_Prune.log'
)

Import-Module ActiveDirectory -ErrorAction Stop

# Create the log folder if needed
$logDir = Split-Path -Path $LogPath -Parent
if (-not (Test-Path -Path $logDir)) {
    New-Item -Path $logDir -ItemType Directory -Force | Out-Null
}

# CMTrace-format logging: <![LOG[message]LOG]!><time=".." date=".." component=".." context=".." type=".." thread=".." file="">
# type: 1 = Info, 2 = Warning, 3 = Error
function Write-Log {
    param(
        [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO',
        [string]$Component = 'AD_Prune'
    )
    $now  = Get-Date
    $type = switch ($Level) { 'INFO' { 1 } 'WARN' { 2 } 'ERROR' { 3 } }

    # CMTrace time bias = minutes to add to local time to get UTC (e.g. +300 for US Eastern)
    $bias    = -[int][TimeZoneInfo]::Local.GetUtcOffset($now).TotalMinutes
    $biasStr = if ($bias -ge 0) { "+$bias" } else { "$bias" }

    $line = '<![LOG[{0}]LOG]!><time="{1}{2}" date="{3}" component="{4}" context="{5}" type="{6}" thread="{7}" file="">' -f `
        $Message, $now.ToString('HH:mm:ss.fff'), $biasStr, $now.ToString('MM-dd-yyyy'), $Component, $script:runAs, $type, $PID
    Add-Content -Path $LogPath -Value $line -Encoding UTF8
}

$script:runAs = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
$runHost = $env:COMPUTERNAME
Write-Log "Run started by $script:runAs on host $runHost. DaysInactive=$DaysInactive TargetOU=$TargetOU SearchBase=$SearchBase WhatIf=$([bool]$WhatIfPreference)"

# Make sure the target OU exists before touching anything
try {
    $null = Get-ADOrganizationalUnit -Identity $TargetOU -ErrorAction Stop
}
catch {
    Write-Log "Target OU not found: $TargetOU" 'ERROR'
    throw "Target OU not found: $TargetOU"
}

$cutoff = (Get-Date).AddDays(-$DaysInactive)

Write-Host "Cutoff date: $cutoff  (inactive more than $DaysInactive days)" -ForegroundColor Cyan

$props = 'LastLogonTimestamp', 'whenCreated', 'Description', 'OperatingSystem'

$stale = Get-ADComputer -Filter 'Enabled -eq $true' -SearchBase $SearchBase -Properties $props |
    Where-Object {
        # Skip domain controllers, anything already in the target OU
        $_.DistinguishedName -notlike '*OU=Domain Controllers,*' -and
        $_.DistinguishedName -notlike "*,$TargetOU" -and

        # Created before the cutoff, so brand-new accounts are not caught
        $_.whenCreated -lt $cutoff -and

        # Stale logon, or never logged on at all
        ( -not $_.LastLogonTimestamp -or
          [DateTime]::FromFileTime($_.LastLogonTimestamp) -lt $cutoff )
    }

Write-Host "Found $(@($stale).Count) stale computer account(s)." -ForegroundColor Cyan
Write-Log "Found $(@($stale).Count) stale computer account(s) with cutoff $cutoff"

$results = foreach ($c in $stale) {
    $lastLogon = if ($c.LastLogonTimestamp) { [DateTime]::FromFileTime($c.LastLogonTimestamp) } else { $null }
    $status = 'Skipped'

    if ($PSCmdlet.ShouldProcess($c.DistinguishedName, "Disable and move to $TargetOU")) {
        try {
            $note = "Disabled {0:yyyy-MM-dd} by {3} - inactive {1}+ days (last logon: {2})" -f `
                (Get-Date), $DaysInactive, $(if ($lastLogon) { $lastLogon.ToString('yyyy-MM-dd') } else { 'never' }), $script:runAs

            # Keep the previous description by appending it (AD description limit is 1024 chars)
            if ($c.Description) { $note = "$note | Previous description: $($c.Description)" }
            if ($note.Length -gt 1024) { $note = $note.Substring(0, 1024) }

            Set-ADComputer -Identity $c.DistinguishedName -Enabled $false -Description $note -ErrorAction Stop
            Move-ADObject  -Identity $c.DistinguishedName -TargetPath $TargetOU -ErrorAction Stop
            $status = 'Disabled and moved'
        }
        catch {
            $status = "ERROR: $($_.Exception.Message)"
            Write-Warning "$($c.Name): $status"
        }
    }

    $originalOU = ($c.DistinguishedName -replace '^CN=.+?(?<!\\),', '')
    $lastLogonText = if ($lastLogon) { $lastLogon.ToString('yyyy-MM-dd') } else { 'never' }
    $level = if ($status -like 'ERROR*') { 'ERROR' } else { 'INFO' }

    # The log records the original OU so any account can be restored
    Write-Log "$($c.Name) | $status | LastLogon=$lastLogonText | OS=$($c.OperatingSystem) | OriginalOU=$originalOU" $level

    [PSCustomObject]@{
        Name            = $c.Name
        OperatingSystem = $c.OperatingSystem
        LastLogon       = $lastLogon
        WhenCreated     = $c.whenCreated
        OriginalOU      = $originalOU
        Status          = $status
    }
}

if ($results) {
    $results | Format-Table Name, LastLogon, OriginalOU, Status -AutoSize
}
else {
    Write-Host 'Nothing to do.' -ForegroundColor Green
}

Write-Log 'Run finished.'
Write-Host "Log written to $LogPath" -ForegroundColor Green