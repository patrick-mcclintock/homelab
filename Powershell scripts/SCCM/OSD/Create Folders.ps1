
# Create temp and log folder during OSD

$Folders = @(
    "C:\LOGS",
    "C:\TEMP"
)

try {
    foreach ($Folder in $Folders) {
        if (!(Test-Path -LiteralPath $Folder)) {
            New-Item -Path $Folder -ItemType Directory -Force -ErrorAction Stop | Out-Null
        }
    }

    Write-Output "Successfully created/verified C:\LOGS and C:\TEMP"
    exit 0
}
catch {
    Write-Error "Folder creation failed: $($_.Exception.Message)"
    exit 1
}
