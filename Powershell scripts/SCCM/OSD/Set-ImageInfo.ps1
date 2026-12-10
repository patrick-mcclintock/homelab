<#
.SYNOPSIS
    Writes image information to HKLM\SOFTWARE\Homelab during OSD.

.DESCRIPTION
    Creates (or updates) the key HKLM\SOFTWARE\Homelab with:
        ImageType     - name of the image type
        ImageDate     - date the image was applied (yyyy-MM-dd)
        ImageVersion  - version of the image

    Edit the values in the CONFIGURATION section below before use.

    Always writes to the 64-bit registry view, even if the script is launched
    from 32-bit PowerShell by the task sequence.

    Run this in the full OS phase (after "Setup Windows and Configuration Manager"),
    NOT in WinPE, otherwise the key is written to the WinPE RAM disk and lost.
#>

# ===================== CONFIGURATION - EDIT HERE =====================
$ImageType    = 'Standard Laptop'                # Image type name
$ImageVersion = '1.0.0'                          # Image version
$ImageDate    = Get-Date -Format 'yyyy-MM-dd'    # Set manually (e.g. '1969-04-20') if preferred
# =====================================================================

$ErrorActionPreference = 'Stop'
$SubKey  = 'SOFTWARE\Homelab'
$LogDir  = 'C:\LOGS'
$LogFile = Join-Path $LogDir 'Set-ImageInfo.log'

function Write-Log {
    param([string]$Message)
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    Write-Output $line
    try {
        if (-not (Test-Path -Path $LogDir)) { New-Item -Path $LogDir -ItemType Directory -Force | Out-Null }
        Add-Content -Path $LogFile -Value $line
    } catch {}
}

try {
    if ([string]::IsNullOrWhiteSpace($ImageType) -or [string]::IsNullOrWhiteSpace($ImageVersion)) {
        throw 'ImageType and ImageVersion must be set in the CONFIGURATION section.'
    }

    Write-Log "Writing HKLM\$SubKey : ImageType='$ImageType' ImageDate='$ImageDate' ImageVersion='$ImageVersion'"

    # Open the 64-bit view explicitly to avoid WOW6432Node redirection
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry64)

    $key = $base.CreateSubKey($SubKey)   # creates if missing, opens if present
    $key.SetValue('ImageType',    $ImageType,    [Microsoft.Win32.RegistryValueKind]::String)
    $key.SetValue('ImageDate',    $ImageDate,    [Microsoft.Win32.RegistryValueKind]::String)
    $key.SetValue('ImageVersion', $ImageVersion, [Microsoft.Win32.RegistryValueKind]::String)
    $key.Close()
    $base.Close()

    Write-Log 'Registry values written successfully.'
    exit 0
}
catch {
    Write-Log "ERROR: $($_.Exception.Message)"
    exit 1
}