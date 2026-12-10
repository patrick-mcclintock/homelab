#Requires -Modules ActiveDirectory
<#
.SYNOPSIS
    Moves disabled user objects to a holding OU, stamps the description, and logs in CMTrace format.

.DESCRIPTION
    - Finds every disabled user account under $SearchBase
    - Skips accounts already in the target OU
    - Skips accounts in any -ExcludeOU (default: OU=Accounts,OU=Resources,OU=Retained Accounts,DC=COMPANY,DC=LOCAL), including sub-OUs
    - Skips built-in/well-known accounts (any SID with a RID below 1000: Administrator, Guest, krbtgt, etc.),
      plus DefaultAccount / WDAGUtilityAccount and anything in the Builtin or Managed Service Accounts containers
    - Moves each one to $TargetOU
    - Sets the Description to: when / why / by which account it was moved (plus original OU and old description)
    - Logs everything to C:\LOGS\Disabled_User_cleanup.log in CMTrace (SCCM) format

    Safe to test with -WhatIf (nothing is changed; log entries are marked WHATIF).

.NOTES
    The account running the script needs rights to move user objects out of their current OUs,
    into the target OU, and to write the Description attribute.
    Users with "Protect object from accidental deletion" enabled cannot be moved until that is cleared;
    these will be logged as errors.
    Exit codes: 0 = success, 1 = completed with errors, 2 = fatal (prereq failure).
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$TargetOU   = 'OU=DisabledAccounts,OU=zMaintenance,DC=OHL,DC=LOCAL',
    [string]$SearchBase = 'OU=Accounts,DC=OHL,DC=LOCAL',
    [string[]]$ExcludeOU = @('OU=Accounts,OU=Resources,OU=Retained Accounts,DC=OHL,DC=LOCAL'),   # users in these OUs (and sub-OUs) are never touched
    [string]$LogPath    = 'C:\LOGS\Disabled_User_cleanup.log'
)

$ErrorActionPreference = 'Stop'
$Component  = 'DisabledUserCleanup'
$RunAs      = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name   # e.g. COMPANY\svc_cleanup
$Invariant  = [System.Globalization.CultureInfo]::InvariantCulture

# Accounts that are disabled by design and must never be moved
$ProtectedNames = @('DefaultAccount', 'WDAGUtilityAccount', 'Guest', 'krbtgt')

# ---------------------------------------------------------------- logging (CMTrace)
function Write-CMLog {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet(1,2,3)][int]$Type = 1      # 1 = Info, 2 = Warning, 3 = Error
    )
    try {
        $now    = Get-Date
        $offset = [TimeZoneInfo]::Local.GetUtcOffset($now).TotalMinutes
        $bias   = -1 * $offset                  # CMTrace stores bias as minutes behind UTC
        $sign   = if ($bias -ge 0) { '+' } else { '-' }
        $time   = '{0}{1}{2:000}' -f $now.ToString('HH:mm:ss.fff', $Invariant), $sign, [math]::Abs($bias)
        $date   = $now.ToString('MM-dd-yyyy', $Invariant)

        $line = '<![LOG[{0}]LOG]!><time="{1}" date="{2}" component="{3}" context="{4}" type="{5}" thread="{6}" file="">' -f `
                 $Message, $time, $date, $Component, $RunAs, $Type, $PID

        Add-Content -Path $LogPath -Value $line -Encoding UTF8
    }
    catch {
        # Never let a logging failure kill the run
        Write-Warning "Log write failed: $($_.Exception.Message)"
    }
}

# ---------------------------------------------------------------- prep
try {
    $logDir = Split-Path -Path $LogPath -Parent
    if (-not (Test-Path -LiteralPath $logDir)) {
        New-Item -Path $logDir -ItemType Directory -Force | Out-Null
    }
}
catch {
    Write-Error "Cannot create log directory: $($_.Exception.Message)"
    exit 2
}

$modeTag = if ($WhatIfPreference) { ' [WHATIF - no changes will be made]' } else { '' }
Write-CMLog "===== Disabled user cleanup started on $env:COMPUTERNAME by $RunAs$modeTag ====="
Write-CMLog "SearchBase: $SearchBase | TargetOU: $TargetOU | ExcludeOU: $($ExcludeOU -join '; ')"

try {
    Import-Module ActiveDirectory
    [void](Get-ADOrganizationalUnit -Identity $TargetOU)
}
catch {
    Write-CMLog "Prerequisite failure (AD module or target OU not reachable): $($_.Exception.Message)" 3
    Write-CMLog "===== Disabled user cleanup aborted =====" 3
    exit 2
}

# ---------------------------------------------------------------- find disabled users
try {
    $all = @(Get-ADUser -Filter 'Enabled -eq $false' -SearchBase $SearchBase `
                -Properties Description, DistinguishedName, SamAccountName)
}
catch {
    Write-CMLog "Failed to query disabled users: $($_.Exception.Message)" 3
    Write-CMLog "===== Disabled user cleanup aborted =====" 3
    exit 2
}

$disabled = foreach ($u in $all) {
    $dn  = $u.DistinguishedName
    $rid = [int](($u.SID.Value -split '-')[-1])

    if ($dn.EndsWith(",$TargetOU", [System.StringComparison]::OrdinalIgnoreCase)) { continue }   # already there
    $excluded = $ExcludeOU | Where-Object { $dn.EndsWith(",$_", [System.StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
    if ($excluded) { Write-CMLog "Skipped '$($u.SamAccountName)' (in excluded OU '$excluded')."; continue }
    if ($rid -lt 1000)                                { Write-CMLog "Skipped built-in account '$($u.SamAccountName)' (RID $rid)."; continue }
    if ($ProtectedNames -contains $u.SamAccountName)    { Write-CMLog "Skipped protected account '$($u.SamAccountName)'.";           continue }
    if ($dn -match ',CN=(Builtin|Managed Service Accounts),') { Write-CMLog "Skipped '$($u.SamAccountName)' (system container).";   continue }

    $u
}

$disabled = @($disabled)
Write-CMLog "Found $($disabled.Count) disabled user object(s) to process."

# ---------------------------------------------------------------- process
$moved = 0; $failed = 0; $descFailed = 0

foreach ($user in $disabled) {
    $sam        = $user.SamAccountName
    $originalDN = $user.DistinguishedName
    $originalOU = ($originalDN -split ',', 2)[1]
    $oldDesc    = $user.Description

    $stamp   = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $newDesc = "Disabled account moved $stamp by $RunAs - Reason: user account was disabled (automated cleanup). Original OU: $originalOU"
    if ($oldDesc) { $newDesc += " | Previous description: $oldDesc" }
    if ($newDesc.Length -gt 1024) { $newDesc = $newDesc.Substring(0, 1024) }   # AD description limit

    if (-not $PSCmdlet.ShouldProcess($originalDN, "Move to $TargetOU and update description")) {
        Write-CMLog "WHATIF: would move '$sam' from '$originalOU' to '$TargetOU' and set description: $newDesc"
        continue
    }

    # 1) Move (use ObjectGUID so the identity stays valid after the DN changes)
    try {
        Move-ADObject -Identity $user.ObjectGUID -TargetPath $TargetOU
        $moved++
        Write-CMLog "Moved '$sam' from '$originalOU' to '$TargetOU'."
    }
    catch {
        $failed++
        Write-CMLog "FAILED to move '$sam' ($originalDN): $($_.Exception.Message)" 3
        continue
    }

    # 2) Update description
    try {
        Set-ADUser -Identity $user.ObjectGUID -Description $newDesc
        Write-CMLog "Description updated on '$sam': $newDesc"
    }
    catch {
        $descFailed++
        Write-CMLog "'$sam' was moved but the description update FAILED: $($_.Exception.Message)" 2
    }
}

# ---------------------------------------------------------------- summary
$summaryType = if ($failed -gt 0) { 3 } elseif ($descFailed -gt 0) { 2 } else { 1 }
Write-CMLog "Summary: found=$($disabled.Count), moved=$moved, move failures=$failed, description failures=$descFailed" $summaryType
Write-CMLog "===== Disabled user cleanup finished ====="

if ($failed -gt 0 -or $descFailed -gt 0) { exit 1 } else { exit 0 }