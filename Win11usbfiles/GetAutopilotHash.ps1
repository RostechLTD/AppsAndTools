# ============================================================
# Export Autopilot Hardware Hash to D:\
# File name = Device Serial Number
# ============================================================

# Get device serial number
$serialNumber = (Get-CimInstance -ClassName Win32_BIOS).SerialNumber.Trim()

# Create output file path using serial number
$outputPath = "D:\$serialNumber.csv"

# Ensure NuGet provider present (needed to install the script from PSGallery)
if (-not (Get-PackageProvider -Name NuGet -ErrorAction SilentlyContinue)) {
    Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force -Scope CurrentUser
}

Set-PSRepository -Name PSGallery -InstallationPolicy Trusted

# Install/update the Get-WindowsAutoPilotInfo script
Install-Script -Name Get-WindowsAutoPilotInfo -Force -Scope CurrentUser

$scriptPath = (Get-InstalledScript -Name Get-WindowsAutoPilotInfo).InstalledLocation

# Export hash to D:\SerialNumber.csv
& "$scriptPath\Get-WindowsAutoPilotInfo.ps1" -OutputFile $outputPath

Write-Output "Hash exported to $outputPath"