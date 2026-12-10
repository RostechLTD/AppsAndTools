#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Builds SimpleOSD: a WinPE boot image with the SimpleOSD engine, and (optionally) the USB stick.

.DESCRIPTION
  Run with no switches to make SimpleOSD.iso (handy for testing in a VM).
  Run with -UsbDrive to make the real thing: a two-partition stick.
     SOSDBOOT   FAT32  WinPE (boots on UEFI + Secure Boot machines)
     SIMPLEOSD  NTFS   config.json, unattend.xml, Scripts, Cache (Windows images + driver packs), Logs

  After the build you can edit config.json / unattend.xml / Scripts on the SIMPLEOSD partition without rebuilding.

.PARAMETER UsbDrive
  Drive letter of the USB stick, e.g. E:   The stick is ERASED. Only USB disks are accepted.

.PARAMETER BootSizeGB
  Size of the FAT32 boot partition (default 2). The rest of the stick becomes the NTFS data partition.

.PARAMETER ContentPath
  Optional folder copied onto the SIMPLEOSD partition. Use it for config.json overrides, unattend.xml,
  SetupComplete.cmd. Put extra WinPE network drivers (.inf) in  <script folder>\WinPE-Drivers  .

.PARAMETER UpdateOnly
  With -UsbDrive: refresh the SIMPLEOSD partition files (config.json, unattend.xml, Scripts) without
  reformatting the stick, so the downloaded Cache is kept.

.EXAMPLE
  .\Build-SimpleOSD.ps1                       # ISO only
  .\Build-SimpleOSD.ps1 -UsbDrive E:          # ISO + bootable USB (asks you to type YES)
  .\Build-SimpleOSD.ps1 -UsbDrive E: -UpdateOnly   # push edited scripts/config to an existing stick
#>
[CmdletBinding()]
param(
    [string]$WorkDir     = 'C:\SimpleOSD-Build',
    [string]$OutputIso   = (Join-Path $PSScriptRoot 'SimpleOSD.iso'),
    [string]$ContentPath = (Join-Path $PSScriptRoot 'Content'),
    [string]$DriversPath = (Join-Path $PSScriptRoot 'WinPE-Drivers'),
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'config.json'),
    [string]$UsbDrive,
    [int]$BootSizeGB = 2,
    [switch]$UpdateOnly,
    [switch]$Force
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

# oscdimg and friends write progress text to stderr; Windows PowerShell 5.1 would treat that as an error.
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

# ---- Source files ----
$engine = Join-Path $PSScriptRoot 'WinPE'
foreach ($f in 'Deploy.ps1', 'Lib.ps1', 'Gui.ps1') {
    if (-not (Test-Path (Join-Path $engine $f))) { throw "Missing $engine\$f - keep the SimpleOSD folder structure intact." }
}
$cfgPath = $ConfigPath
$cfgExplicit = $PSBoundParameters.ContainsKey('ConfigPath')   # -UpdateOnly keeps the stick's own config.json unless you name one
if (-not (Test-Path $cfgPath)) { throw "Missing $cfgPath" }
$config = Get-Content $cfgPath -Raw | ConvertFrom-Json

# ---- USB sanity checks first, so we fail before a long build ----
$disk = $null
$letter = $null
if ($UsbDrive) {
    $letter = $UsbDrive.TrimEnd(':', '\').ToUpper()
    $part = Get-Partition -DriveLetter $letter -ErrorAction Stop
    $disk = $part | Get-Disk
    if ($disk.BusType -ne 'USB') { throw "${letter}: is not a USB drive (bus type $($disk.BusType)). Refusing to continue." }
    if ($UpdateOnly) {
        $data = Get-Volume -FileSystemLabel 'SIMPLEOSD' -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter } | Select-Object -First 1
        if (-not $data) { throw 'No volume labelled SIMPLEOSD found. Run once without -UpdateOnly to create the stick.' }
    }
    elseif (-not $Force) {
        $ans = Read-Host ("ERASE ALL DATA on disk {0}: {1} ({2} GB) and make it a SimpleOSD stick? Type YES" -f $disk.Number, $disk.FriendlyName, [math]::Round($disk.Size / 1GB))
        if ($ans -ne 'YES') { throw 'Cancelled.' }
    }
    if ((-not $UpdateOnly) -and ($disk.Size / 1GB) -lt ($BootSizeGB + 16)) { throw "The stick is too small. Use 32 GB or more (64 GB+ recommended: each Windows image is 5 GB, plus driver packs)." }
}

# ---- Locate ADK + WinPE add-on ----
$kits    = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Assessment and Deployment Kit'
$envBat  = Join-Path $kits 'Deployment Tools\DandISetEnv.bat'
$peRoot  = Join-Path $kits 'Windows Preinstallation Environment\amd64'
if (-not (Test-Path $envBat)) { throw 'Windows ADK not found. Install the Windows ADK (Deployment Tools) and the WinPE add-on from Microsoft, then re-run.' }
if (-not (Test-Path (Join-Path $peRoot 'en-us\winpe.wim'))) { throw 'The WinPE add-on for the ADK is not installed.' }

$ws    = Join-Path $WorkDir 'winpe'
$mount = Join-Path $ws 'mount'
$media = Join-Path $ws 'media'

if ($UpdateOnly) {
    Write-Host '== UpdateOnly: skipping the WinPE build ==' -ForegroundColor Cyan
}
else {
    # ---- Clean old workspace (unmount leftovers first) ----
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
        # Order matters: WMI -> NetFx -> Scripting -> PowerShell -> StorageWMI -> DismCmdlets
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

        # Network drivers: anything you drop in .\WinPE-Drivers (Dell/HP/Lenovo WinPE driver packs, USB-C ethernet, ...)
        if ((Test-Path $DriversPath) -and (Get-ChildItem $DriversPath -Recurse -Filter *.inf -ErrorAction SilentlyContinue | Select-Object -First 1)) {
            Write-Host "== Adding WinPE drivers from $DriversPath ==" -ForegroundColor Cyan
            Invoke-Native 'dism.exe' @("/Image:$mount", '/Add-Driver', "/Driver:$DriversPath", '/Recurse', '/ForceUnsigned')
        }
        else {
            Write-Warning 'No WinPE drivers found in .\WinPE-Drivers. Many business laptops need their WinPE driver pack for wired network (and USB-C docks). See the README.'
        }

        # Engine + fallback config baked into boot.wim (the copies on the USB win at run time)
        $peDir = Join-Path $mount 'SimpleOSD'
        New-Item -ItemType Directory -Path $peDir -Force | Out-Null
        foreach ($f in 'Deploy.ps1', 'Lib.ps1', 'Gui.ps1') { Copy-Item (Join-Path $engine $f) $peDir -Force }
        Copy-Item $cfgPath (Join-Path $peDir 'config.json') -Force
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

    # ---- ISO (for VM testing; attach a second virtual disk labelled SIMPLEOSD to give it somewhere to cache) ----
    Write-Host '== Building ISO ==' -ForegroundColor Cyan
    if (Test-Path $OutputIso) { Remove-Item $OutputIso -Force }
    Invoke-AdkCmd $envBat @("MakeWinPEMedia /ISO `"$ws`" `"$OutputIso`"")
    Write-Host "ISO: $OutputIso" -ForegroundColor Green
}

# ---- USB ----
if ($UsbDrive) {
    if ($UpdateOnly) {
        $dataLetter = ($data.DriveLetter + ':')
    }
    else {
        Write-Host '== Partitioning the USB stick ==' -ForegroundColor Cyan
        $dn = $disk.Number
        Clear-Disk -Number $dn -RemoveData -RemoveOEM -Confirm:$false
        Initialize-Disk -Number $dn -PartitionStyle GPT
        $bootPart = New-Partition -DiskNumber $dn -Size ($BootSizeGB * 1GB) -AssignDriveLetter
        Format-Volume -Partition $bootPart -FileSystem FAT32 -NewFileSystemLabel 'SOSDBOOT' -Confirm:$false | Out-Null
        $dataPart = New-Partition -DiskNumber $dn -UseMaximumSize -AssignDriveLetter
        Format-Volume -Partition $dataPart -FileSystem NTFS -NewFileSystemLabel 'SIMPLEOSD' -Confirm:$false | Out-Null
        $bootLetter = ($bootPart | Get-Partition).DriveLetter
        $dataLetter = (($dataPart | Get-Partition).DriveLetter + ':')

        Write-Host "== Copying WinPE to ${bootLetter}: ==" -ForegroundColor Cyan
        Copy-Tree $media ($bootLetter + ':\')
    }

    Write-Host "== Writing SimpleOSD files to $dataLetter ==" -ForegroundColor Cyan
    $root = Join-Path ($dataLetter + '\') 'SimpleOSD'
    foreach ($d in $root, "$root\Scripts", "$root\Cache", "$root\Logs") { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    foreach ($f in 'Deploy.ps1', 'Lib.ps1', 'Gui.ps1') { Copy-Item (Join-Path $engine $f) "$root\Scripts" -Force }
    $verLine = Select-String -Path (Join-Path $root 'Scripts\Lib.ps1') -Pattern "SosdVersion\s*=\s*'([^']+)'" | Select-Object -First 1
    if ($verLine) { Write-Host ("Scripts on the stick: version {0}" -f $verLine.Matches[0].Groups[1].Value) -ForegroundColor Cyan }
    $stickCfg = Join-Path $root 'config.json'
    if ((-not $UpdateOnly) -or $cfgExplicit -or (-not (Test-Path $stickCfg))) {
        Copy-Item $cfgPath $stickCfg -Force
        Write-Host "config.json on the stick set from: $cfgPath" -ForegroundColor Green
    }
    else { Write-Host "Kept the stick's existing config.json (pass -ConfigPath to replace it)." -ForegroundColor Yellow }
    try { Write-Host ("Stick config Mode = {0}" -f ((Get-Content $stickCfg -Raw | ConvertFrom-Json).Mode)) -ForegroundColor Cyan } catch { Write-Warning "The stick's config.json is not valid JSON: $($_.Exception.Message)" }
    foreach ($f in 'unattend.xml', 'SetupComplete.cmd') {
        $src = Join-Path $PSScriptRoot "Samples\$f"
        if ((Test-Path $src) -and (-not (Test-Path (Join-Path $root $f)))) { Copy-Item $src $root -Force }
    }
    if (Test-Path $ContentPath) { Copy-Tree $ContentPath $root }   # your files win

    Write-Host "USB ready. Edit $root\config.json, unattend.xml and Scripts any time - no rebuild needed." -ForegroundColor Green
    Write-Host "Optional: fill the cache from this PC so installs need no internet:" -ForegroundColor Green
    Write-Host "  .\WinPE\Deploy.ps1 -PrepareOnly -DataRoot $root -OSVersion 25H2 -Language en-gb -Brand Dell -Model 7450" -ForegroundColor Green
}
