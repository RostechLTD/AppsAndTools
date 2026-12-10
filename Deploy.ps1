<#
.SYNOPSIS
  SimpleOSD deployment engine. Starts automatically when the USB boots into WinPE.

.DESCRIPTION
  Mode Gui  : shows the SimpleOSD window (pick Windows version, edition, language, drivers, disk).
  Mode Auto : installs straight away from config.json / parameters, after a short cancel countdown.
  Anything already downloaded to the USB is reused - nothing is downloaded twice.

.EXAMPLE
  # From the WinPE command prompt:
  powershell -ExecutionPolicy Bypass -File X:\SimpleOSD\Deploy.ps1 -Mode Auto -OSVersion 25H2 -Brand Dell -Model 7450

.EXAMPLE
  # On a normal Windows PC, just fill the USB cache (no install):
  .\Deploy.ps1 -PrepareOnly -DataRoot E:\SimpleOSD -OSVersion 25H2 -Language en-gb -Brand Dell -Model 7450
#>
[CmdletBinding()]
param(
    [string]$OSVersion,
    [string]$Edition,
    [string]$Language,
    [string]$Brand,
    [string]$Model,
    [ValidateSet('Auto', 'None')][string]$DriverMode,
    [ValidateSet('Gui', 'Auto')][string]$Mode,
    [string]$TargetDisk,
    [string]$ComputerName,
    [switch]$NoProgress,
    [switch]$PrepareOnly,
    [switch]$Refresh,
    [switch]$NoReboot,
    [string]$DataRoot,
    [string]$ConfigPath
)
$ErrorActionPreference = 'Stop'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path

. (Join-Path $here 'Lib.ps1')

function Stop-WithMessage {
    param([string]$Text)
    Write-Host ''
    Write-Host $Text -ForegroundColor Red
    if ($script:IsWinPE) { Write-Host 'Type "exit" to close this window, or fix the problem and run:  powershell -File X:\SimpleOSD\Deploy.ps1' -ForegroundColor Yellow }
    exit 1
}

Initialize-SosdNetwork

$root = Find-SosdDataRoot -Override $DataRoot
if (-not $root) {
    Stop-WithMessage ('No SimpleOSD data partition found. Boot from the USB made by Build-SimpleOSD.ps1 -UsbDrive, ' +
        'or attach a disk labelled SIMPLEOSD (an ISO on its own has nowhere to keep downloads).')
}

# Scripts on the USB (\SimpleOSD\Scripts) win over the ones baked into boot.wim, so they can be edited without rebuilding.
$usbDeploy = Join-Path $root 'Scripts\Deploy.ps1'
if ((Test-Path $usbDeploy) -and (-not $env:SOSD_OVERRIDDEN) -and ($here -ne (Split-Path -Parent $usbDeploy))) {
    $env:SOSD_OVERRIDDEN = '1'
    Write-Host ('Using scripts from the USB: ' + $usbDeploy) -ForegroundColor DarkGray
    & $usbDeploy @PSBoundParameters
    exit $LASTEXITCODE
}

. (Join-Path $here 'Gui.ps1')

Initialize-SosdPaths -DataRoot $root

try {
    if (-not $ConfigPath) { $ConfigPath = Find-SosdConfig -DataRoot $root -ScriptDir $here }
    $settings = Get-SosdConfig -Path $ConfigPath

    foreach ($name in 'OSVersion', 'Edition', 'Language', 'Brand', 'Model', 'DriverMode', 'Mode', 'TargetDisk', 'ComputerName') {
        if ($PSBoundParameters.ContainsKey($name)) { Set-ConfigValue $settings $name (Get-Variable -Name $name -ValueOnly) }
    }
    if ($NoProgress) { Set-ConfigValue $settings 'ShowProgress' $false }
    if ($NoReboot)   { Set-ConfigValue $settings 'RebootWhenDone' $false }
    # Typing a Brand or Model on the command line means "use these drivers".
    if (($PSBoundParameters.ContainsKey('Brand') -or $PSBoundParameters.ContainsKey('Model')) -and (-not $PSBoundParameters.ContainsKey('DriverMode'))) {
        Set-ConfigValue $settings 'DriverMode' 'Auto'
    }
    $settings = Initialize-SosdSettings -Settings $settings

    $hw = Get-SosdHardware
    Start-SosdLog -Name $hw.Serial
    Write-Log ('SimpleOSD {0} starting. Scripts: {1} | Data: {2} | Config: {3}' -f $script:SosdVersion, $here, $root, $ConfigPath)
    Write-Log ('Device: {0} {1} (serial {2})' -f $hw.Manufacturer, $hw.Model, $hw.Serial)
    Write-Log ('Settings: Mode={0} ShowProgress={1} Countdown={2}s OS={3} Edition={4} Language={5} Brand={6} Model={7}' -f $settings.Mode, $settings.ShowProgress, $settings.AutoCountdownSeconds, $settings.OSVersion, $settings.Edition, $settings.Language, $settings.Brand, $settings.Model)
}
catch {
    Stop-WithMessage ('Start-up failed: ' + $_.Exception.Message)
}

try {
    if ($PrepareOnly) {
        Invoke-SosdInstall -Settings $settings -PrepareOnly -Refresh:$Refresh
        exit 0
    }

    $disks = @()
    if ($script:IsWinPE) { $disks = @(Get-TargetDiskList) }

    $showWindow = ($settings.Mode -eq 'Gui') -or ($settings.ShowProgress -ne $false)

    if ($settings.Mode -eq 'Auto' -and -not $showWindow) {
        # Fully hidden: console only, with a cancel countdown.
        $secs = [int]$settings.AutoCountdownSeconds
        $cancelled = $false
        # Loop guard: USB still plugged in after a finished install -> do not wipe the device again.
        $age = Get-RecentInstallAge -Hours ([double]$settings.LoopGuardHours)
        if ($age) {
            Write-Host ('This device was installed by SimpleOSD {0:N0} minutes ago. Remove the USB stick and restart.' -f $age.TotalMinutes) -ForegroundColor Green
            Write-Host 'Press R within 30 seconds to reinstall anyway; otherwise nothing is changed.' -ForegroundColor Yellow
            $reinstall = $false
            for ($i = 0; $i -lt 60; $i++) {
                Start-Sleep -Milliseconds 500
                try { if ($Host.UI.RawUI.KeyAvailable) { $k = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown'); if ($k.Character -match '[rR]') { $reinstall = $true }; break } } catch { }
            }
            if (-not $reinstall) { exit 0 }
        }
        Write-Host ''
        Write-Host ('SimpleOSD AUTO install: Windows 11 {0} {1} ({2})' -f $settings.OSVersion, $settings.Edition, $settings.Language) -ForegroundColor Cyan
        Write-Host 'This will ERASE the internal disk. Press any key to cancel and open the menu instead.' -ForegroundColor Yellow
        for ($i = $secs; $i -gt 0; $i--) {
            Write-Host ('  starting in {0}s   ' -f $i) -NoNewline
            Write-Host "`r" -NoNewline
            Start-Sleep -Seconds 1
            try { if ($Host.UI.RawUI.KeyAvailable) { $null = $Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown'); $cancelled = $true; break } } catch { }
        }
        if (-not $cancelled) {
            Invoke-SosdInstall -Settings $settings -Refresh:$Refresh
            if ($settings.RebootWhenDone -and $script:IsWinPE) { Write-Log 'Restarting in 10 seconds...'; Start-Sleep -Seconds 10; Invoke-PowerAction $settings.AfterInstall }
            exit 0
        }
        Set-ConfigValue $settings 'Mode' 'Gui'
    }

    # Unattended with the splash screen: no options on screen, just progress.
    if ($settings.Mode -eq 'Auto') {
        $res = @(Show-SosdSplash -Settings $settings -Hardware $hw -Refresh:$Refresh)
        if ($res -notcontains 'menu') { exit 0 }
        Set-ConfigValue $settings 'Mode' 'Gui'    # ESC / "Open menu": fall through to the full window
    }

    Show-SosdGui -Settings $settings -Hardware $hw -Disks $disks -AutoStart:($settings.Mode -eq 'Auto') -Refresh:$Refresh
    exit 0
}
catch {
    Write-Log ('FAILED: ' + $_.Exception.Message) 'ERROR'
    if ($_.ScriptStackTrace) { Write-Log $_.ScriptStackTrace 'ERROR' }
    Stop-WithMessage ('Install failed: ' + $_.Exception.Message + "`nThe full log is on the USB in \SimpleOSD\Logs.")
}
