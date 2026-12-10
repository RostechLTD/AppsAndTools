#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Builds a standalone SimpleOSD ISO (no USB stick needed).

.DESCRIPTION
  The ISO is READ-ONLY, so it cannot download anything while it runs. To make it useful, bundle the
  Windows image and driver packs INSIDE it with -CachePath (made on a normal PC with Deploy.ps1 -PrepareOnly).
  Anything not bundled is simply not available when the ISO boots (the GUI marks it clearly).

  Boots on UEFI and legacy BIOS VMs / machines. Use it for Hyper-V/VMware/VirtualBox testing, PXE/WDS/MDT,
  or a DVD. For daily field use the USB stick (Build-SimpleOSD.ps1 -UsbDrive) is better: it can download and cache.

.PARAMETER CachePath
  A SimpleOSD data folder that contains a Cache\ folder, e.g. E:\SimpleOSD or C:\OSDCache\SimpleOSD.
  Make it with:  .\WinPE\Deploy.ps1 -PrepareOnly -DataRoot C:\OSDCache\SimpleOSD -OSVersion 25H2 -Language en-gb -Brand Dell -Model 7450
  Run that once per model you want bundled. Windows 5 GB + each driver pack = the ISO size.

.PARAMETER ConfigPath
  config.json to bake in (default: .\config.json). Use Samples\config.auto-dell-7450.json for a hands-off ISO.

.EXAMPLE
  .\Build-SimpleOSD-ISO.ps1                                   # small ISO, no bundled content
  .\Build-SimpleOSD-ISO.ps1 -CachePath C:\OSDCache\SimpleOSD  # offline ISO with Windows + drivers inside
  .\Build-SimpleOSD-ISO.ps1 -CachePath C:\OSDCache\SimpleOSD -ConfigPath .\Samples\config.auto-dell-7450.json
#>
[CmdletBinding()]
param(
    [string]$WorkDir     = 'C:\SimpleOSD-Build-ISO',
    [string]$OutputIso   = (Join-Path $PSScriptRoot 'SimpleOSD-Offline.iso'),
    [string]$ConfigPath  = (Join-Path $PSScriptRoot 'config.json'),
    [string]$CachePath,
    [string]$ContentPath = (Join-Path $PSScriptRoot 'Content'),
    [string]$DriversPath = (Join-Path $PSScriptRoot 'WinPE-Drivers')
)
$ErrorActionPreference = 'Stop'

function Invoke-Native([string]$File, [string[]]$Arguments) {
    Write-Host "> $File $($Arguments -join ' ')" -ForegroundColor DarkGray
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $File @Arguments 2>&1 | ForEach-Object { "$_" } | Where-Object { $_ -and ($_ -notmatch '^\[[= ]*[\d.]+%[= ]*\]\s*$') } | Out-Host
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    if ($code -ne 0) { throw "$File failed with exit code $code" }
}

function Invoke-AdkCmd([string]$Bat, [string[]]$Lines) {
    $tmp = Join-Path $env:TEMP 'simpleosd-adk.cmd'
    @('@echo off', "call `"$Bat`"") + $Lines + @('exit /b %errorlevel%') | Set-Content -Path $tmp -Encoding ASCII
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & cmd.exe /c $tmp 2>&1 | ForEach-Object { "$_" } | Out-Host
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    if ($code -ne 0) { throw "ADK command failed ($code): $($Lines -join ' ')" }
}

function Copy-Tree([string]$From, [string]$To) {
    if (-not (Test-Path $To)) { New-Item -ItemType Directory -Path $To -Force | Out-Null }
    & robocopy.exe $From $To /E /R:2 /W:2 /NFL /NDL /NJH /NJS /NP | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy failed ($LASTEXITCODE): $From -> $To" }
    $global:LASTEXITCODE = 0
}

# ---- Source files + checks (before the long build) ----
$engine = Join-Path $PSScriptRoot 'WinPE'
foreach ($f in 'Deploy.ps1', 'Lib.ps1', 'Gui.ps1') {
    if (-not (Test-Path (Join-Path $engine $f))) { throw "Missing $engine\$f - keep the SimpleOSD folder structure intact." }
}
if (-not (Test-Path $ConfigPath)) { throw "Config not found: $ConfigPath" }
$config = Get-Content $ConfigPath -Raw | ConvertFrom-Json

$cacheSrc = $null
if ($CachePath) {
    $cacheSrc = Join-Path $CachePath 'Cache'
    if (-not (Test-Path (Join-Path $cacheSrc 'cache-index.json'))) {
        throw "No Cache\cache-index.json under $CachePath. Fill it first with:  .\WinPE\Deploy.ps1 -PrepareOnly -DataRoot `"$CachePath`" -OSVersion 25H2 -Language en-gb -Brand Dell -Model 7450"
    }
    # Only the OS images and unpacked drivers go on the ISO (catalogues and half-finished downloads stay out).
    $mb = [math]::Round(((Get-ChildItem $cacheSrc -Recurse -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '*.part' } | Measure-Object Length -Sum).Sum) / 1MB)
    Write-Host ("Bundling {0:N1} GB from {1}" -f ($mb / 1024), $cacheSrc) -ForegroundColor Cyan
}

# ---- Locate ADK + WinPE add-on ----
$kits    = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Assessment and Deployment Kit'
$envBat  = Join-Path $kits 'Deployment Tools\DandISetEnv.bat'
$peRoot  = Join-Path $kits 'Windows Preinstallation Environment\amd64'
$oscdDir = Join-Path $kits 'Deployment Tools\amd64\Oscdimg'
if (-not (Test-Path $envBat)) { throw 'Windows ADK not found. Install the Windows ADK (Deployment Tools) and the WinPE add-on, then re-run.' }
if (-not (Test-Path (Join-Path $peRoot 'en-us\winpe.wim'))) { throw 'The WinPE add-on for the ADK is not installed.' }
foreach ($f in 'oscdimg.exe', 'etfsboot.com', 'efisys_noprompt.bin') {
    if (-not (Test-Path (Join-Path $oscdDir $f))) { throw "Missing $oscdDir\$f (install the ADK 'Deployment Tools' feature)." }
}

$ws    = Join-Path $WorkDir 'winpe'
$mount = Join-Path $ws 'mount'
$media = Join-Path $ws 'media'

# ---- Clean old workspace ----
if (Test-Path $mount) { & dism.exe /Unmount-Image /MountDir:$mount /Discard 2>&1 | Out-Null }
& dism.exe /Cleanup-Wim 2>&1 | Out-Null
if (Test-Path $ws) { Remove-Item $ws -Recurse -Force }
New-Item -ItemType Directory -Path $WorkDir -Force | Out-Null

Write-Host '== Creating WinPE workspace ==' -ForegroundColor Cyan
Invoke-AdkCmd $envBat @("copype amd64 `"$ws`"")

$bootWim = Join-Path $media 'sources\boot.wim'
Write-Host '== Customising boot.wim ==' -ForegroundColor Cyan
Invoke-Native 'dism.exe' @('/Mount-Image', "/ImageFile:$bootWim", '/Index:1', "/MountDir:$mount")
try {
    $oc = Join-Path $peRoot 'WinPE_OCs'
    foreach ($pkg in 'WinPE-WMI', 'WinPE-NetFx', 'WinPE-Scripting', 'WinPE-PowerShell', 'WinPE-StorageWMI', 'WinPE-DismCmdlets', 'WinPE-SecureBootCmdlets') {
        $cab = Join-Path $oc "$pkg.cab"
        if (-not (Test-Path $cab)) { Write-Warning "Skipping $pkg (not in this ADK)"; continue }
        Invoke-Native 'dism.exe' @("/Image:$mount", '/Add-Package', "/PackagePath:$cab")
        $lang = Join-Path $oc "en-us\${pkg}_en-us.cab"
        if (Test-Path $lang) { Invoke-Native 'dism.exe' @("/Image:$mount", '/Add-Package', "/PackagePath:$lang") }
    }
    Invoke-Native 'dism.exe' @("/Image:$mount", '/Set-ScratchSpace:512')
    try {
        Invoke-Native 'dism.exe' @("/Image:$mount", "/Set-InputLocale:$($config.WinPE.InputLocale)")
        Invoke-Native 'dism.exe' @("/Image:$mount", "/Set-TimeZone:$($config.WinPE.TimeZone)")
    } catch { Write-Warning "Locale/time zone not set: $($_.Exception.Message)" }

    if ((Test-Path $DriversPath) -and (Get-ChildItem $DriversPath -Recurse -Filter *.inf -ErrorAction SilentlyContinue | Select-Object -First 1)) {
        Write-Host "== Adding WinPE drivers from $DriversPath ==" -ForegroundColor Cyan
        Invoke-Native 'dism.exe' @("/Image:$mount", '/Add-Driver', "/Driver:$DriversPath", '/Recurse', '/ForceUnsigned')
    }
    elseif (-not $CachePath) {
        Write-Warning 'No WinPE drivers in .\WinPE-Drivers. Fine for VMs; real devices may need them for wired network.'
    }

    $peDir = Join-Path $mount 'SimpleOSD'
    New-Item -ItemType Directory -Path $peDir -Force | Out-Null
    foreach ($f in 'Deploy.ps1', 'Lib.ps1', 'Gui.ps1') { Copy-Item (Join-Path $engine $f) $peDir -Force }
    Copy-Item $ConfigPath (Join-Path $peDir 'config.json') -Force
    @(
        '@echo off',
        'wpeinit',
        'powershell.exe -NoProfile -ExecutionPolicy Bypass -File X:\SimpleOSD\Deploy.ps1',
        'echo.',
        'echo SimpleOSD has stopped. Type  exit  to restart, or run:  powershell -ExecutionPolicy Bypass -File X:\SimpleOSD\Deploy.ps1',
        'cmd.exe'
    ) | Set-Content -Path (Join-Path $mount 'Windows\System32\startnet.cmd') -Encoding ASCII
}
catch {
    & dism.exe /Unmount-Image /MountDir:$mount /Discard | Out-Null
    throw
}
Invoke-Native 'dism.exe' @('/Unmount-Image', "/MountDir:$mount", '/Commit')

# ---- Content on the ISO: \SimpleOSD (found at run time by the volume label SIMPLEOSD) ----
Write-Host '== Adding SimpleOSD content to the ISO ==' -ForegroundColor Cyan
$root = Join-Path $media 'SimpleOSD'
New-Item -ItemType Directory -Path $root -Force | Out-Null
Copy-Item $ConfigPath (Join-Path $root 'config.json') -Force
foreach ($f in 'unattend.xml', 'SetupComplete.cmd') {
    $src = Join-Path $PSScriptRoot "Samples\$f"
    if (Test-Path $src) { Copy-Item $src $root -Force }
}
if (Test-Path $ContentPath) { Copy-Tree $ContentPath $root }   # your files win
if ($cacheSrc) {
    $dst = Join-Path $root 'Cache'
    New-Item -ItemType Directory -Path $dst -Force | Out-Null
    Copy-Item (Join-Path $cacheSrc 'cache-index.json') $dst -Force
    foreach ($sub in 'OS', 'Drivers') {
        if (Test-Path (Join-Path $cacheSrc $sub)) {
            & robocopy.exe (Join-Path $cacheSrc $sub) (Join-Path $dst $sub) /E /XF *.part /R:2 /W:2 /NFL /NDL /NJH /NJS /NP | Out-Null
            if ($LASTEXITCODE -ge 8) { throw "robocopy failed ($LASTEXITCODE) copying $sub" }
            $global:LASTEXITCODE = 0
        }
    }
}

# ---- ISO: UDF (files over 4 GB), BIOS + UEFI boot, volume label SIMPLEOSD ----
Write-Host '== Building ISO ==' -ForegroundColor Cyan
if (Test-Path $OutputIso) { Remove-Item $OutputIso -Force }
$etfs = Join-Path $oscdDir 'etfsboot.com'
$efi  = Join-Path $oscdDir 'efisys_noprompt.bin'
$boot = "-bootdata:2#p0,e,b`"$etfs`"#pEF,e,b`"$efi`""
Invoke-AdkCmd $envBat @("`"$(Join-Path $oscdDir 'oscdimg.exe')`" -m -o -u2 -udfver102 -lSIMPLEOSD $boot `"$media`" `"$OutputIso`"")
if (-not (Test-Path $OutputIso)) { throw 'oscdimg reported success but no ISO was created.' }
$gb = [math]::Round((Get-Item $OutputIso).Length / 1GB, 2)
Write-Host "ISO: $OutputIso  ($gb GB)" -ForegroundColor Green
if ($cacheSrc) { Write-Host 'Bundled Windows/driver content is read-only on the ISO; the install works offline.' -ForegroundColor Green }
else { Write-Host 'No content bundled: this ISO can only boot to the menu. Re-run with -CachePath to include Windows and drivers.' -ForegroundColor Yellow }
