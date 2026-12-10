# SimpleOSD engine library.
# Dot-sourced by Deploy.ps1 (and used by Gui.ps1). Written for Windows PowerShell 5.1 (WinPE).
# Keep it 5.1-compatible: no ternary, no ??, no &&.

$script:SosdVersion    = '2026.12.09-splash'
$script:SosdLog        = $null
$script:SosdUi         = $null   # scriptblock: param($Kind, $Text, $Percent)  Kind = log|status|detail|progress
$script:SosdData       = $null
$script:SosdCache      = $null
$script:SosdCatalogDir = $null
$script:SosdOsDir      = $null
$script:SosdDriverDir  = $null
$script:SosdLogDir     = $null
$script:IsWinPE        = ($env:SystemDrive -eq 'X:')
$script:SosdReadOnly   = $false  # true when the data volume is a read-only ISO/DVD (nothing can be downloaded)

# ---------------------------------------------------------------- logging / UI plumbing

function Invoke-UiPump {
    if ($script:SosdUi -and ('System.Windows.Forms.Application' -as [type])) {
        [System.Windows.Forms.Application]::DoEvents()
    }
}

function Send-Ui {
    param([string]$Kind, [string]$Text, $Percent)
    if ($script:SosdUi) { try { & $script:SosdUi $Kind $Text $Percent } catch { } }
}

function Write-Log {
    param([string]$Message, [string]$Level = 'INFO')
    $line = '{0} [{1}] {2}' -f (Get-Date -Format 'HH:mm:ss'), $Level, $Message
    if ($Level -eq 'ERROR')    { Write-Host $line -ForegroundColor Red }
    elseif ($Level -eq 'WARN') { Write-Host $line -ForegroundColor Yellow }
    else                       { Write-Host $line }
    if ($script:SosdLog) { try { Add-Content -Path $script:SosdLog -Value $line -ErrorAction Stop } catch { } }
    Send-Ui 'log' $line $null
}

function Set-Status { param([string]$Text) Write-Log $Text; Send-Ui 'status' $Text $null; Invoke-UiPump }
function Set-Detail { param([string]$Text) Send-Ui 'detail' $Text $null; Invoke-UiPump }
function Set-Progress {
    param([int]$Percent)
    if ($Percent -lt 0) { $Percent = 0 }
    if ($Percent -gt 100) { $Percent = 100 }
    Send-Ui 'progress' $null $Percent
}

# ---------------------------------------------------------------- config

function Set-Step { param([string]$Id) Send-Ui 'step' $Id $null; Invoke-UiPump }

function Get-SosdConfig {
    param([Parameter(Mandatory)][string]$Path)
    Get-Content -Path $Path -Raw | ConvertFrom-Json
}

function Set-ConfigValue {
    param($Config, [string]$Name, $Value)
    if ($Config.PSObject.Properties[$Name]) { $Config.$Name = $Value }
    else { $Config | Add-Member -NotePropertyName $Name -NotePropertyValue $Value }
}

function Initialize-SosdSettings {
    param([Parameter(Mandatory)]$Settings)
    $defaults = [ordered]@{
        Mode                 = 'Gui'
        ShowProgress         = $true
        AutoCountdownSeconds = 15
        OSVersion            = ''
        Edition              = 'Pro'
        Language             = 'en-gb'
        DriverMode           = 'Auto'
        Brand                = ''
        Model                = ''
        TargetDisk           = 'Auto'
        ComputerName         = ''
        RebootWhenDone       = $true
        DriverFailureIsFatal = $false
        CatalogMaxAgeHours   = 72
        AfterInstall         = 'Reboot'
        LoopGuardHours       = 12
    }
    foreach ($k in $defaults.Keys) {
        if (-not $Settings.PSObject.Properties[$k]) { Set-ConfigValue $Settings $k $defaults[$k] }
    }
    if (-not $Settings.PSObject.Properties['WinPE']) {
        Set-ConfigValue $Settings 'WinPE' ([pscustomobject]@{ InputLocale = 'en-GB'; TimeZone = 'GMT Standard Time' })
    }
    if (-not $Settings.PSObject.Properties['Catalogs']) {
        throw 'config.json has no Catalogs section.'
    }
    if (-not $Settings.OSVersion) {
        $names = @($Settings.Catalogs.Windows.PSObject.Properties.Name)
        if ($names.Count -gt 0) { $Settings.OSVersion = $names[$names.Count - 1] }
    }
    $Settings.OSVersion = ([string]$Settings.OSVersion).ToUpper()
    $Settings.Language  = ([string]$Settings.Language).ToLower()
    if (-not $Settings.Edition) { $Settings.Edition = 'Pro' }
    $Settings
}

# ---------------------------------------------------------------- storage locations

function Test-WritableDir {
    param([string]$Dir)
    try {
        $t = Join-Path $Dir ('.w' + [guid]::NewGuid().ToString('N'))
        Set-Content -Path $t -Value 'x' -ErrorAction Stop
        Remove-Item $t -Force -ErrorAction SilentlyContinue
        return $true
    } catch { return $false }
}

function Find-SosdDataRoot {
    param([string]$Override)
    $script:SosdReadOnly = $false
    if ($Override) {
        if (-not (Test-Path $Override)) { New-Item -ItemType Directory -Path $Override -Force | Out-Null }
        return (Resolve-Path $Override).Path
    }
    $vols = @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter })
    $readOnlyRoot = $null
    # 1. A volume labelled SIMPLEOSD: a writable one (the USB data partition) wins; a CD/ISO is the read-only fallback.
    foreach ($v in @($vols | Where-Object { $_.FileSystemLabel -eq 'SIMPLEOSD' })) {
        $root = '{0}:\SimpleOSD' -f $v.DriveLetter
        if ([string]$v.DriveType -eq 'CD-ROM') {
            if ((Test-Path $root) -and (-not $readOnlyRoot)) { $readOnlyRoot = $root }
            continue
        }
        try { if (-not (Test-Path $root)) { New-Item -ItemType Directory -Path $root -Force | Out-Null } } catch { }
        if ((Test-Path $root) -and (Test-WritableDir $root)) { return $root }
    }
    # 2. Any other writable disk that already has a \SimpleOSD folder.
    foreach ($v in $vols) {
        if ([string]$v.DriveLetter -eq 'X') { continue }
        if ([string]$v.DriveType -eq 'CD-ROM') { continue }
        $root = '{0}:\SimpleOSD' -f $v.DriveLetter
        if ((Test-Path $root) -and (Test-WritableDir $root)) { return $root }
    }
    # 3. Read-only ISO: bundled content only, no downloads.
    if ($readOnlyRoot) { $script:SosdReadOnly = $true; return $readOnlyRoot }
    return $null
}

function Find-SosdConfig {
    param([string]$DataRoot, [string]$ScriptDir)
    $p = Join-Path $DataRoot 'config.json'
    if (Test-Path $p) { return $p }
    # Running from the project folder on a normal PC (e.g. -PrepareOnly): config.json sits beside WinPE\ or the scripts.
    if ($ScriptDir) {
        foreach ($d in $ScriptDir, (Split-Path -Parent $ScriptDir)) {
            if (-not $d) { continue }
            $p = Join-Path $d 'config.json'
            if (Test-Path $p) { return $p }
        }
    }
    foreach ($v in @(Get-Volume -ErrorAction SilentlyContinue | Where-Object { $_.DriveLetter })) {
        $p = '{0}:\SimpleOSD\config.json' -f $v.DriveLetter
        if (Test-Path $p) { return $p }
    }
    $p = 'X:\SimpleOSD\config.json'
    if (Test-Path $p) { return $p }
    throw 'No config.json found on any drive.'
}

function Initialize-SosdPaths {
    param([Parameter(Mandatory)][string]$DataRoot)
    $script:SosdData       = $DataRoot
    $script:SosdCache      = Join-Path $DataRoot 'Cache'
    $script:SosdCatalogDir = Join-Path $script:SosdCache 'Catalog'
    $script:SosdOsDir      = Join-Path $script:SosdCache 'OS'
    $script:SosdDriverDir  = Join-Path $script:SosdCache 'Drivers'
    $script:SosdLogDir     = Join-Path $DataRoot 'Logs'
    if ($script:SosdReadOnly) {
        # Read-only media: logs go to RAM, and the cache can only be read.
        $script:SosdLogDir = Join-Path $env:TEMP 'SimpleOSD-Logs'
        if (-not (Test-Path $script:SosdLogDir)) { New-Item -ItemType Directory -Path $script:SosdLogDir -Force | Out-Null }
        return
    }
    foreach ($d in $script:SosdCache, $script:SosdCatalogDir, $script:SosdOsDir, $script:SosdDriverDir, $script:SosdLogDir) {
        if (-not (Test-Path $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
    }
}

function Assert-Writable {
    param([string]$What)
    if ($script:SosdReadOnly) {
        throw ('{0} is not bundled on this read-only ISO, and an ISO has nowhere to download to. Rebuild the ISO with it included (Build-SimpleOSD-ISO.ps1 -CachePath), or boot from the USB stick instead.' -f $What)
    }
}

function Start-SosdLog {
    param([string]$Name = 'device')
    $safe = ($Name -replace '[^A-Za-z0-9_-]', '')
    if (-not $safe) { $safe = 'device' }
    $script:SosdLog = Join-Path $script:SosdLogDir ('{0}_{1}.log' -f $safe, (Get-Date -Format 'yyyyMMdd-HHmmss'))
}

# ---------------------------------------------------------------- running tools

function Invoke-Cmd {
    param([Parameter(Mandatory)][string]$File, [string[]]$Arguments = @(), [switch]$IgnoreExit)
    Write-Log ('> {0} {1}' -f $File, ($Arguments -join ' '))
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $File @Arguments 2>&1 | ForEach-Object { $s = "$_".TrimEnd(); if ($s) { Write-Log $s 'CMD' } }
        $code = $LASTEXITCODE
    }
    finally { $ErrorActionPreference = $prev }
    if (-not $IgnoreExit -and $code -ne 0) { throw ('{0} failed with exit code {1}' -f $File, $code) }
    return $code
}

function Invoke-Process {
    param([Parameter(Mandatory)][string]$File, [string]$ArgLine, [string]$Label = 'Working', [int]$TimeoutMin = 45)
    Write-Log ('> {0} {1}' -f $File, $ArgLine)
    $p = Start-Process -FilePath $File -ArgumentList $ArgLine -PassThru -WindowStyle Hidden
    $null = $p.Handle   # PowerShell 5.1 quirk: without touching the handle, ExitCode comes back blank
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while (-not $p.HasExited) {
        Start-Sleep -Milliseconds 500
        Set-Detail ('{0} ({1:N0}s)' -f $Label, $sw.Elapsed.TotalSeconds)
        if ($sw.Elapsed.TotalMinutes -gt $TimeoutMin) {
            try { $p.Kill() } catch { }
            throw ('{0} timed out after {1} minutes' -f $Label, $TimeoutMin)
        }
    }
    $p.WaitForExit()
    $c = $p.ExitCode
    if ($null -eq $c) { $c = 0 }   # callers verify the result themselves (e.g. .inf files present)
    return $c
}

# DISM with live percentage (parses its progress bar from a redirected log).
function Invoke-DismLive {
    param([Parameter(Mandatory)][string[]]$Arguments, [string]$Label = 'DISM')
    $out = Join-Path $env:TEMP ('dism-{0}.log' -f [guid]::NewGuid().ToString('N'))
    $argLine = ($Arguments | ForEach-Object { if ($_ -match '\s') { '"{0}"' -f $_ } else { $_ } }) -join ' '
    Write-Log ('> dism.exe {0}' -f $argLine)
    $p = Start-Process -FilePath 'dism.exe' -ArgumentList $argLine -RedirectStandardOutput $out -NoNewWindow -PassThru
    $null = $p.Handle   # PowerShell 5.1 quirk: without touching the handle, ExitCode comes back blank
    $last = -1
    while (-not $p.HasExited) {
        Start-Sleep -Milliseconds 400
        try {
            $fs = [IO.File]::Open($out, 'Open', 'Read', 'ReadWrite')
            $sr = New-Object IO.StreamReader($fs)
            $txt = $sr.ReadToEnd()
            $sr.Close(); $fs.Close()
            $m = [regex]::Matches($txt, '(\d{1,3}(?:\.\d)?)%')
            if ($m.Count -gt 0) {
                $pct = [int][double]$m[$m.Count - 1].Groups[1].Value
                if ($pct -ne $last) { $last = $pct; Set-Progress $pct; Set-Detail ('{0}: {1}%' -f $Label, $pct) }
            }
        } catch { }
        Invoke-UiPump
    }
    $p.WaitForExit()
    $code = $p.ExitCode
    $txt = ''
    try { $txt = Get-Content -Path $out -Raw } catch { }
    if ($null -eq $code) {
        # Exit code unavailable: trust DISM's own success message, otherwise treat as failure.
        if ($txt -match 'The operation completed successfully') { $code = 0 } else { $code = -1 }
    }
    foreach ($line in ($txt -split "`r?`n")) {
        $t = $line.Trim()
        if ($t -and $t -notmatch '^\[[= ]*[\d.]+%[= ]*\]$') { Write-Log $t 'CMD' }
    }
    Remove-Item $out -Force -ErrorAction SilentlyContinue
    if ($code -ne 0) { throw ('dism.exe failed with exit code {0} ({1})' -f $code, $Label) }
}

function Expand-Cab {
    param([Parameter(Mandatory)][string]$Cab, [Parameter(Mandatory)][string]$Dest)
    if (-not (Test-Path $Dest)) { New-Item -ItemType Directory -Path $Dest -Force | Out-Null }
    Invoke-Cmd -File 'expand.exe' -Arguments @($Cab, '-F:*', $Dest) | Out-Null
}

# ---------------------------------------------------------------- network + downloads

function Initialize-SosdNetwork {
    try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch { }
    try { & wpeutil.exe InitializeNetwork 2>&1 | Out-Null } catch { }
}

# WinPE ships with very few trusted root certificates, so some HTTPS sites (e.g. Lenovo) fail with
# "Could not establish trust relationship". This pulls Microsoft's trusted root list from Windows Update
# and adds it to the machine store. Certificate checking is never switched off.
function Update-TrustedRoots {
    $sst = Join-Path $env:TEMP 'sosd-roots.sst'
    Remove-Item $sst -Force -ErrorAction SilentlyContinue
    try {
        Invoke-Cmd -File 'certutil.exe' -Arguments @('-f', '-generateSSTFromWU', $sst) -IgnoreExit | Out-Null
        if (Test-Path $sst) {
            Invoke-Cmd -File 'certutil.exe' -Arguments @('-f', '-addstore', 'Root', $sst) -IgnoreExit | Out-Null
            Write-Log 'Trusted root certificates refreshed.'
        }
        else { Write-Log 'Could not download the trusted root certificate list.' 'WARN' }
    }
    catch { Write-Log ('Root certificate refresh failed: {0}' -f $_.Exception.Message) 'WARN' }
}

function Test-Online {
    foreach ($u in 'http://www.msftconnecttest.com/connecttest.txt', 'https://go.microsoft.com/fwlink/?LinkId=2156292') {
        try {
            $r = [Net.WebRequest]::Create($u)
            $r.Timeout = 4000
            $x = $r.GetResponse()
            $x.Close()
            return $true
        } catch { }
    }
    return $false
}

function Wait-Online {
    param([int]$TimeoutSec = 60)
    $end = (Get-Date).AddSeconds($TimeoutSec)
    do {
        if (Test-Online) { return $true }
        Start-Sleep -Milliseconds 1500
        Invoke-UiPump
    } while ((Get-Date) -lt $end)
    return $false
}

function Assert-Online {
    if (Test-Online) { return }
    Set-Status 'Waiting for a network connection...'
    if (-not (Wait-Online -TimeoutSec 90)) {
        throw 'No network connection. Plug in a wired network cable (WinPE has no Wi-Fi). If the cable is in, the network card needs a WinPE driver: add it to Content\WinPE-Drivers and rebuild.'
    }
}

function Invoke-HttpDownload {
    param([string]$Url, [string]$Part, [string]$Label)
    $start = 0L
    if (Test-Path $Part) { $start = (Get-Item $Part).Length }
    $req = [Net.HttpWebRequest]::Create($Url)
    $req.UserAgent = 'SimpleOSD/1.0'
    $req.AllowAutoRedirect = $true
    $req.Timeout = 30000
    $req.ReadWriteTimeout = 60000
    if ($start -gt 0) { $req.AddRange([long]$start) }
    try { $resp = $req.GetResponse() }
    catch [Net.WebException] {
        $r = $_.Exception.Response
        if ($r -and ([int]$r.StatusCode -eq 416) -and ($start -gt 0)) { return }   # already complete
        throw
    }
    try {
        $resuming = (($start -gt 0) -and ([int]$resp.StatusCode -eq 206))
        if (-not $resuming) { $start = 0L }
        $total = $resp.ContentLength
        if (($total -gt 0) -and $resuming) { $total += $start }
        if ($resuming) { $mode = [IO.FileMode]::Append } else { $mode = [IO.FileMode]::Create }
        $in  = $resp.GetResponseStream()
        $out = New-Object IO.FileStream($Part, $mode, [IO.FileAccess]::Write, [IO.FileShare]::None)
        try {
            $buf = New-Object byte[] 1048576
            $done = $start
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $lastTick = 0L
            while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) {
                $out.Write($buf, 0, $n)
                $done += $n
                if (($sw.ElapsedMilliseconds - $lastTick) -ge 400) {
                    $lastTick = $sw.ElapsedMilliseconds
                    if ($total -gt 0) { $pct = [int](100.0 * $done / $total) } else { $pct = 0 }
                    Set-Progress $pct
                    $secs = $sw.Elapsed.TotalSeconds
                    if ($secs -gt 0) { $speed = ($done - $start) / 1MB / $secs } else { $speed = 0 }
                    Set-Detail ('{0}: {1:N0} / {2:N0} MB ({3:N1} MB/s)' -f $Label, ($done / 1MB), ($total / 1MB), $speed)
                }
            }
        }
        finally { $out.Close(); $in.Close() }
        $len = (Get-Item $Part).Length
        if (($total -gt 0) -and ($len -ne $total)) { throw ('Incomplete download ({0} of {1} bytes)' -f $len, $total) }
    }
    finally { $resp.Close() }
}

# Resumable download with retries. Writes to <Destination>.part, then renames.
function Get-RemoteFile {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Destination,
        [string]$Label,
        [int]$Retries = 4
    )
    $dir = Split-Path -Parent $Destination
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (-not $Label) { $Label = Split-Path -Leaf $Destination }
    $part = $Destination + '.part'
    for ($try = 1; $try -le $Retries; $try++) {
        try {
            Invoke-HttpDownload -Url $Url -Part $part -Label $Label
            if (Test-Path $Destination) { Remove-Item $Destination -Force }
            Move-Item -Path $part -Destination $Destination -Force
            return $Destination
        }
        catch {
            $msg = $_.Exception.Message
            if (($msg -match 'trust relationship|certificate') -and (-not $script:RootsRefreshed)) {
                $script:RootsRefreshed = $true
                Write-Log 'WinPE does not trust this site''s certificate. Refreshing trusted root certificates, then retrying...' 'WARN'
                Update-TrustedRoots
                $try--          # this does not count as a failed attempt
                continue
            }
            Write-Log ('Download attempt {0}/{1} failed: {2}' -f $try, $Retries, $msg) 'WARN'
            if ($try -eq $Retries) { throw }
            Start-Sleep -Seconds (2 * $try)
        }
    }
}

# ---------------------------------------------------------------- cache index (what is already on the USB)

function Get-CacheIndex {
    $p = Join-Path $script:SosdCache 'cache-index.json'
    $idx = $null
    if (Test-Path $p) { try { $idx = Get-Content -Path $p -Raw | ConvertFrom-Json } catch { $idx = $null } }
    if (-not $idx) { $idx = [pscustomobject]@{ os = @(); drivers = @() } }
    foreach ($s in 'os', 'drivers') {
        if (-not $idx.PSObject.Properties[$s]) { $idx | Add-Member -NotePropertyName $s -NotePropertyValue @() }
    }
    $idx
}

function Save-CacheIndex {
    param($Index)
    $p = Join-Path $script:SosdCache 'cache-index.json'
    $Index | ConvertTo-Json -Depth 6 | Set-Content -Path $p -Encoding UTF8
}

# Cache paths are stored RELATIVE to the Cache folder: the drive letter differs between your PC, WinPE and an ISO.
function Get-RelativeCachePath {
    param([string]$FullPath)
    $sep = [string][IO.Path]::DirectorySeparatorChar
    $base = $script:SosdCache.TrimEnd('\', '/') + $sep
    if ($FullPath.StartsWith($base, [StringComparison]::OrdinalIgnoreCase)) { return $FullPath.Substring($base.Length) }
    return $FullPath
}

function Resolve-CachePath {
    param([string]$Stored)
    if (-not $Stored) { return $null }
    $sep = [string][IO.Path]::DirectorySeparatorChar
    if ($Stored -match '^[A-Za-z]:[\\/]') {
        # absolute entry from another machine/drive letter: re-anchor on the Cache folder
        $m = [regex]::Match($Stored, '(?i)[\\/]Cache[\\/](.+)$')
        if ($m.Success) { return (Join-Path $script:SosdCache $m.Groups[1].Value.Replace('\', $sep).Replace('/', $sep)) }
        return $Stored
    }
    if ([IO.Path]::IsPathRooted($Stored)) { return $Stored }
    return (Join-Path $script:SosdCache $Stored.Replace('\', $sep).Replace('/', $sep))
}

function Set-IndexEntry {
    param($Index, [string]$Section, $Entry)
    $keep = @($Index.$Section | Where-Object { $_ -and ($_.Key -ne $Entry.Key) })
    $Index.$Section = @($keep + $Entry)
}

# ---------------------------------------------------------------- catalogues

# Downloads (if stale) and loads a catalogue as XML. Accepts .cab or plain .xml sources.
# Falls back to the cached copy when offline.
function Get-CatalogXml {
    param(
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$Name,
        [int]$MaxAgeHours = 72
    )
    $dir = $script:SosdCatalogDir
    $leaf = ($Url -split '\?')[0]
    $ext = [IO.Path]::GetExtension($leaf).ToLower()
    if (-not $ext) { $ext = '.xml' }
    $dl      = Join-Path $dir ($Name + $ext)
    $xmlPath = Join-Path $dir ($Name + '.xml')
    $fresh = $false
    if (Test-Path $xmlPath) {
        $age = (Get-Date) - (Get-Item $xmlPath).LastWriteTime
        $fresh = ($age.TotalHours -lt $MaxAgeHours)
    }
    if (-not $fresh) {
        try {
            Assert-Online
            Set-Status ('Updating {0} catalogue...' -f $Name)
            Remove-Item ($dl + '.part') -Force -ErrorAction SilentlyContinue
            Get-RemoteFile -Url $Url -Destination $dl -Label ('{0} catalogue' -f $Name) | Out-Null
            # Some links (fwlinks) carry no extension: sniff the first bytes for a cab header ("MSCF").
            $head = [IO.File]::ReadAllBytes($dl)[0..3]
            $isCab = (($head[0] -eq 0x4D) -and ($head[1] -eq 0x53) -and ($head[2] -eq 0x43) -and ($head[3] -eq 0x46))
            if ($isCab -and ($ext -ne '.cab')) {
                $cabCopy = Join-Path $dir ($Name + '.cab')
                Copy-Item $dl $cabCopy -Force
                $dl = $cabCopy
                $ext = '.cab'
            }
            if ($ext -eq '.cab') {
                $tmp = Join-Path $dir ($Name + '.expand')
                if (Test-Path $tmp) { Remove-Item $tmp -Recurse -Force }
                Expand-Cab -Cab $dl -Dest $tmp
                $x = Get-ChildItem -Path $tmp -Filter *.xml | Select-Object -First 1
                if (-not $x) { throw 'No XML file inside the catalogue cab.' }
                Copy-Item $x.FullName $xmlPath -Force
                Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
            }
            elseif ($dl -ne $xmlPath) { Copy-Item $dl $xmlPath -Force }
        }
        catch {
            if (Test-Path $xmlPath) { Write-Log ('Could not refresh {0} catalogue ({1}) - using the copy already on the USB.' -f $Name, $_.Exception.Message) 'WARN' }
            else { throw ('Cannot load the {0} catalogue: {1}' -f $Name, $_.Exception.Message) }
        }
    }
    $text = [IO.File]::ReadAllText($xmlPath).TrimStart([char]0xFEFF)
    $doc = New-Object System.Xml.XmlDocument
    $doc.LoadXml($text)
    return $doc
}

# ---------------------------------------------------------------- Windows image

function Get-OsKey {
    param($Settings)
    if ([string]$Settings.Edition -match 'Enterprise') { $channel = 'business' } else { $channel = 'consumer' }
    ('{0}|{1}|{2}' -f $Settings.OSVersion, $Settings.Language, $channel).ToLower()
}

function Get-CachedOsPath {
    param($Settings)
    if (-not $script:SosdCache) { return $null }
    $key = Get-OsKey $Settings
    $idx = Get-CacheIndex
    $hit = @($idx.os) | Where-Object { $_ -and ($_.Key -eq $key) } | Select-Object -First 1
    if ($hit) {
        $full = Resolve-CachePath ([string]$hit.Path)
        if ($full -and (Test-Path $full) -and ((Get-Item $full).Length -eq [int64]$hit.Size)) { return $full }
    }
    return $null
}

function Test-OsCached { param($Settings) return [bool](Get-CachedOsPath $Settings) }

# Picks the right <File> from a Microsoft products.xml document. Pure function (testable).
function Select-WindowsEsd {
    param([Parameter(Mandatory)]$Doc, [Parameter(Mandatory)][string]$Language, [string]$Edition = 'Pro')
    if ($Edition -match 'Enterprise') { $pattern = 'CLIENTBUSINESS' } else { $pattern = 'CLIENTCONSUMER' }
    $files = foreach ($n in $Doc.SelectNodes('//File')) {
        [pscustomobject]@{
            FileName = [string]$n.FileName
            Lang     = ([string]$n.LanguageCode).ToLower()
            Arch     = [string]$n.Architecture
            Size     = [int64]$n.Size
            Sha1     = [string]$n.Sha1
            Url      = [string]$n.FilePath
        }
    }
    $x64 = @($files | Where-Object { $_.Arch -eq 'x64' })
    $cands = @($x64 | Where-Object { ($_.Lang -eq $Language.ToLower()) -and ($_.FileName -match $pattern) })
    if ($cands.Count -eq 0) {
        $langs = (@($x64 | Select-Object -ExpandProperty Lang -Unique) -join ', ')
        throw ('No {0} x64 Windows image for language "{1}" in this catalogue. Available: {2}' -f $pattern.ToLower(), $Language, $langs)
    }
    $cands | Sort-Object FileName -Descending | Select-Object -First 1
}

function Resolve-WindowsImage {
    param([Parameter(Mandatory)]$Settings, [switch]$Refresh)
    $ver  = [string]$Settings.OSVersion
    $lang = [string]$Settings.Language
    if (-not $Refresh) {
        $cached = Get-CachedOsPath $Settings
        if ($cached) {
            Write-Log ('Windows {0} ({1}) is already on the USB - download skipped.' -f $ver, $lang)
            return $cached
        }
    }
    Assert-Writable ('Windows {0} ({1}, {2})' -f $ver, $lang, $Settings.Edition)
    $url = $Settings.Catalogs.Windows.$ver
    if (-not $url) { throw ('config.json has no Windows catalogue URL for "{0}" (Catalogs.Windows).' -f $ver) }
    $doc  = Get-CatalogXml -Url $url -Name ('Windows-' + $ver) -MaxAgeHours ([int]$Settings.CatalogMaxAgeHours)
    $pick = Select-WindowsEsd -Doc $doc -Language $lang -Edition ([string]$Settings.Edition)
    $dest = Join-Path $script:SosdOsDir $pick.FileName
    Assert-Online
    Set-Status ('Downloading Windows {0} ({1}) - {2:N1} GB' -f $ver, $lang, ($pick.Size / 1GB))
    Get-RemoteFile -Url $pick.Url -Destination $dest -Label ('Windows ' + $ver) | Out-Null
    if ($pick.Sha1) {
        Set-Status 'Verifying the download (this takes a minute)...'
        $h = (Get-FileHash -Path $dest -Algorithm SHA1).Hash
        if ($h -ne $pick.Sha1) {
            Remove-Item $dest -Force -ErrorAction SilentlyContinue
            throw 'The downloaded Windows image failed its SHA1 check and was deleted. Try again.'
        }
    }
    $idx = Get-CacheIndex
    Set-IndexEntry $idx 'os' ([pscustomobject]@{ Key = (Get-OsKey $Settings); Path = (Get-RelativeCachePath $dest); Size = (Get-Item $dest).Length; File = $pick.FileName })
    Save-CacheIndex $idx
    return $dest
}

function Get-ImageIndex {
    param([Parameter(Mandatory)][string]$ImagePath, [Parameter(Mandatory)][string]$Edition)
    $imgs = @(Get-WindowsImage -ImagePath $ImagePath)
    $want = 'Windows 11 ' + $Edition
    $m = $imgs | Where-Object { $_.ImageName -eq $want } | Select-Object -First 1
    if (-not $m) { $m = $imgs | Where-Object { $_.ImageName -like ('*' + $Edition) } | Select-Object -First 1 }
    if (-not $m) {
        $names = ($imgs | ForEach-Object { '[{0}] {1}' -f $_.ImageIndex, $_.ImageName }) -join '; '
        throw ('Edition "{0}" is not in this image. Available: {1}' -f $Edition, $names)
    }
    return [int]$m.ImageIndex
}

# ---------------------------------------------------------------- hardware + driver packs

function Get-SosdHardware {
    $cs   = Get-CimInstance -ClassName Win32_ComputerSystem
    $csp  = Get-CimInstance -ClassName Win32_ComputerSystemProduct
    $bb   = Get-CimInstance -ClassName Win32_BaseBoard
    $bios = Get-CimInstance -ClassName Win32_BIOS
    $mfr = ([string]$cs.Manufacturer).Trim()
    if ($mfr -match '^dell')              { $brand = 'Dell' }
    elseif ($mfr -match '^(hp|hewlett)')  { $brand = 'HP' }
    elseif ($mfr -match '^lenovo')        { $brand = 'Lenovo' }
    elseif ($mfr -match '^microsoft')     { $brand = 'Microsoft' }
    else                                  { $brand = $mfr }
    $model = ([string]$cs.Model).Trim()
    $id = ''
    switch ($brand) {
        'Dell'   { $id = [string]$cs.SystemSKUNumber }
        'HP'     { $id = [string]$bb.Product }
        'Lenovo' {
            $model = ([string]$csp.Version).Trim()
            $t = ([string]$csp.Name).Trim()
            if ($t.Length -ge 4) { $id = $t.Substring(0, 4) } else { $id = $t }
        }
    }
    [pscustomobject]@{
        Manufacturer = $mfr
        Brand        = $brand
        Model        = $model
        SystemId     = $id.Trim()
        Serial       = ([string]$bios.SerialNumber).Trim()
    }
}

function Get-DriverTarget {
    param($Settings, $Hardware)
    $brand = [string]$Settings.Brand
    $model = [string]$Settings.Model
    $sysid = ''
    if (-not $model) {
        # nothing typed: detect from this machine
        $model = $Hardware.Model
        $sysid = $Hardware.SystemId
        if (-not $brand) { $brand = $Hardware.Brand }
    }
    elseif (-not $brand) { $brand = $Hardware.Brand }
    if ($sysid) { $key = ('{0}|{1}' -f $brand, $sysid).ToLower() } else { $key = ('{0}|{1}' -f $brand, $model).ToLower() }
    [pscustomobject]@{ Brand = $brand; Model = $model; SystemId = $sysid; Key = $key }
}

function Get-CachedDriverFolder {
    param($Settings, $Hardware)
    if (-not $script:SosdCache) { return $null }
    $t = Get-DriverTarget $Settings $Hardware
    $idx = Get-CacheIndex
    $hit = @($idx.drivers) | Where-Object { $_ -and ($_.Key -eq $t.Key) } | Select-Object -First 1
    if ($hit) {
        $full = Resolve-CachePath ([string]$hit.Folder)
        if ($full -and (Test-Path $full)) {
            if (Get-ChildItem -Path $full -Recurse -Filter *.inf -ErrorAction SilentlyContinue | Select-Object -First 1) { return $full }
        }
    }
    return $null
}

function Test-DriversCached { param($Settings, $Hardware) return [bool](Get-CachedDriverFolder $Settings $Hardware) }

function Get-NewestByDate {
    param($Items, [string]$Property)
    $Items | Sort-Object -Property @{ Expression = { try { [datetime]$_.$Property } catch { [datetime]::MinValue } }; Descending = $true } | Select-Object -First 1
}

# Dell: DriverPackManifest/DriverPackage with SupportedSystems/Brand/Model(systemID,name)
function Find-DellPack {
    param([Parameter(Mandatory)]$Doc, [string]$Model, [string]$SystemId)
    $hits = @()
    foreach ($p in $Doc.SelectNodes('//DriverPackage')) {
        if ($p.GetAttribute('type') -ne 'win') { continue }
        $win11 = $false
        foreach ($o in $p.SelectNodes('SupportedOperatingSystems/OperatingSystem')) {
            if (($o.GetAttribute('osCode') -match 'Windows11') -and ($o.GetAttribute('osArch') -match '64')) { $win11 = $true }
        }
        if (-not $win11) { continue }
        foreach ($sys in $p.SelectNodes('SupportedSystems/Brand/Model')) {
            $name = $sys.GetAttribute('name')
            $sid  = $sys.GetAttribute('systemID')
            $idOk   = ($SystemId -and ($sid -eq $SystemId))
            $nameOk = ($Model -and ($name -like ('*' + $Model + '*')))
            if ($idOk -or $nameOk) {
                $rel = $p.GetAttribute('path')
                $hits += [pscustomobject]@{
                    Name     = ('Dell ' + $name)
                    Url      = ('https://downloads.dell.com/' + $rel.TrimStart('/'))
                    FileName = (Split-Path -Leaf $rel)
                    Md5      = $p.GetAttribute('hashMD5')
                    Date     = $p.GetAttribute('dateTime')
                }
                break
            }
        }
    }
    if ($hits.Count -eq 0) { return $null }
    Get-NewestByDate -Items $hits -Property 'Date'
}

# HP: NewDataSet/HPClientDriverPackCatalog/{ProductOSDriverPackList/ProductOSDriverPack, SoftPaqList/SoftPaq}
function Find-HpPack {
    param([Parameter(Mandatory)]$Doc, [string]$Model, [string]$SystemId)
    $root = $Doc.NewDataSet.HPClientDriverPackCatalog
    $softpaqs = @{}
    foreach ($s in @($root.SoftPaqList.SoftPaq)) { if ($s) { $softpaqs[[string]$s.Id] = $s } }
    $hits = @()
    foreach ($e in @($root.ProductOSDriverPackList.ProductOSDriverPack)) {
        if (-not $e) { continue }
        if ([string]$e.OSName -notlike 'Windows 11*') { continue }
        $ids = @(([string]$e.SystemId).Split(',') | ForEach-Object { $_.Trim() })
        $idOk   = ($SystemId -and ($ids -contains $SystemId))
        $nameOk = ($Model -and (([string]$e.SystemName) -like ('*' + $Model + '*')))
        if ($idOk -or $nameOk) {
            $sp = $softpaqs[[string]$e.SoftPaqId]
            if ($sp) {
                $hits += [pscustomobject]@{
                    Name     = [string]$e.SystemName
                    OSName   = [string]$e.OSName
                    Url      = [string]$sp.Url
                    FileName = (Split-Path -Leaf ([string]$sp.Url))
                    Md5      = [string]$sp.MD5
                }
            }
        }
    }
    if ($hits.Count -eq 0) { return $null }
    $hits | Sort-Object OSName -Descending | Select-Object -First 1
}

# Lenovo: ModelList/Model(name)/Types/Type + SCCM(os,version,date) = download url
function Find-LenovoPack {
    param([Parameter(Mandatory)]$Doc, [string]$Model, [string]$SystemId)
    $hits = @()
    foreach ($m in @($Doc.ModelList.Model)) {
        if (-not $m) { continue }
        $types = @()
        foreach ($t in @($m.Types.Type)) { if ($t) { $types += @(([string]$t).Split(',') | ForEach-Object { $_.Trim() }) } }
        $idOk   = ($SystemId -and ($types -contains $SystemId))
        $nameOk = ($Model -and (([string]$m.name) -like ('*' + $Model + '*')))
        if (-not ($idOk -or $nameOk)) { continue }
        foreach ($item in @($m.SCCM)) {
            if (-not $item) { continue }
            if ([string]$item.os -ne 'win11') { continue }
            $url = [string]$item.'#text'
            if (-not $url) { continue }
            $hits += [pscustomobject]@{
                Name     = ('Lenovo ' + [string]$m.name)
                Url      = $url
                FileName = (Split-Path -Leaf $url)
                Md5      = ''
                Date     = [string]$item.date
            }
        }
    }
    if ($hits.Count -eq 0) { return $null }
    Get-NewestByDate -Items $hits -Property 'Date'
}

function Resolve-DriverPack {
    param($Settings, $Target)
    $max = [int]$Settings.CatalogMaxAgeHours
    switch -Regex ($Target.Brand) {
        '^dell$'   { $doc = Get-CatalogXml -Url $Settings.Catalogs.Dell   -Name 'Dell-DriverPacks'   -MaxAgeHours $max; return (Find-DellPack   -Doc $doc -Model $Target.Model -SystemId $Target.SystemId) }
        '^hp$'     { $doc = Get-CatalogXml -Url $Settings.Catalogs.HP     -Name 'HP-DriverPacks'     -MaxAgeHours $max; return (Find-HpPack     -Doc $doc -Model $Target.Model -SystemId $Target.SystemId) }
        '^lenovo$' { $doc = Get-CatalogXml -Url $Settings.Catalogs.Lenovo -Name 'Lenovo-DriverPacks' -MaxAgeHours $max; return (Find-LenovoPack -Doc $doc -Model $Target.Model -SystemId $Target.SystemId) }
    }
    return $null
}

function Test-InfPresent {
    param([string]$Folder)
    if (-not (Test-Path $Folder)) { return $false }
    return [bool](Get-ChildItem -Path $Folder -Recurse -Filter *.inf -ErrorAction SilentlyContinue | Select-Object -First 1)
}

function Expand-DriverPack {
    param([string]$File, [string]$Dest, [string]$Brand)
    if (Test-Path $Dest) { Remove-Item $Dest -Recurse -Force }
    New-Item -ItemType Directory -Path $Dest -Force | Out-Null
    $ext = [IO.Path]::GetExtension($File).ToLower()
    if ($ext -eq '.cab') { Expand-Cab -Cab $File -Dest $Dest }
    elseif ($ext -eq '.zip') {
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($File, $Dest)
    }
    elseif ($ext -eq '.exe') {
        if ($Brand -eq 'Dell')        { $argLine = ('/s /e="{0}"' -f $Dest) }
        elseif ($Brand -eq 'HP')      { $argLine = ('/s /e /f "{0}"' -f $Dest) }
        elseif ($Brand -eq 'Lenovo')  { $argLine = ('/VERYSILENT /DIR="{0}" /EXTRACT="YES"' -f $Dest) }
        else { throw ('Do not know how to unpack a {0} .exe driver pack.' -f $Brand) }
        $code = Invoke-Process -File $File -ArgLine $argLine -Label ('Unpacking {0} driver pack' -f $Brand)
        Write-Log ('Unpacker exit code {0}' -f $code)
    }
    else { throw ('Unsupported driver pack type: {0}' -f $ext) }
    if (-not (Test-InfPresent $Dest)) { throw 'The driver pack unpacked but contains no .inf drivers.' }
}

function Get-DriverFolder {
    param($Pack, [string]$Brand)
    $brandDir = Join-Path $script:SosdDriverDir $Brand
    if (-not (Test-Path $brandDir)) { New-Item -ItemType Directory -Path $brandDir -Force | Out-Null }
    $file   = Join-Path $brandDir $Pack.FileName
    $folder = Join-Path $brandDir ([IO.Path]::GetFileNameWithoutExtension($Pack.FileName))
    if (Test-InfPresent $folder) {
        Write-Log 'Driver pack is already unpacked on the USB - download skipped.'
        return $folder
    }
    Assert-Online
    if (-not (Test-Path $file)) {
        Set-Status ('Downloading driver pack: {0}' -f $Pack.Name)
        Get-RemoteFile -Url $Pack.Url -Destination $file -Label ($Brand + ' driver pack') | Out-Null
    }
    if ($Pack.Md5) {
        Set-Status 'Verifying driver pack...'
        $h = (Get-FileHash -Path $file -Algorithm MD5).Hash
        if ($h -ne $Pack.Md5) {
            Remove-Item $file -Force -ErrorAction SilentlyContinue
            throw 'The driver pack failed its hash check and was deleted. Try again.'
        }
    }
    Set-Status 'Unpacking driver pack...'
    Expand-DriverPack -File $file -Dest $folder -Brand $Brand
    Remove-Item $file -Force -ErrorAction SilentlyContinue   # keep only the unpacked drivers
    return $folder
}

function Resolve-DriverFolder {
    param([Parameter(Mandatory)]$Settings, [Parameter(Mandatory)]$Hardware, [switch]$Refresh)
    $t = Get-DriverTarget $Settings $Hardware
    if (-not $Refresh) {
        $cached = Get-CachedDriverFolder $Settings $Hardware
        if ($cached) {
            Write-Log ('Drivers for {0} {1} are already on the USB - download skipped.' -f $t.Brand, $t.Model)
            return $cached
        }
    }
    if ($t.Brand -notmatch '^(Dell|HP|Lenovo)$') {
        Write-Log ('No driver pack source for brand "{0}" - Windows Update will supply drivers.' -f $t.Brand) 'WARN'
        return $null
    }
    Assert-Writable ('The driver pack for {0} {1}' -f $t.Brand, $t.Model)
    $pack = Resolve-DriverPack -Settings $Settings -Target $t
    if (-not $pack) { throw ('No Windows 11 driver pack found for {0} {1}.' -f $t.Brand, $t.Model) }
    Write-Log ('Driver pack: {0} ({1})' -f $pack.Name, $pack.FileName)
    $folder = Get-DriverFolder -Pack $pack -Brand $t.Brand
    $idx = Get-CacheIndex
    Set-IndexEntry $idx 'drivers' ([pscustomobject]@{ Key = $t.Key; Folder = (Get-RelativeCachePath $folder); Pack = $pack.Name })
    Save-CacheIndex $idx
    return $folder
}

# ---------------------------------------------------------------- disks

function Get-ProtectedDiskNumbers {
    $letters = @()
    if ($script:SosdData) { $letters += $script:SosdData.Substring(0, 1) }
    foreach ($v in @(Get-Volume -ErrorAction SilentlyContinue)) {
        if ($v.DriveLetter -and (@('SIMPLEOSD', 'SOSDBOOT') -contains [string]$v.FileSystemLabel)) { $letters += [string]$v.DriveLetter }
    }
    $nums = @()
    foreach ($l in ($letters | Select-Object -Unique)) {
        if ($l -eq 'X') { continue }
        try { $nums += (Get-Partition -DriveLetter $l -ErrorAction Stop | Get-Disk).Number } catch { }
    }
    @($nums | Select-Object -Unique)
}

function Get-TargetDiskList {
    $prot = @(Get-ProtectedDiskNumbers)
    $disks = @(Get-Disk -ErrorAction Stop | Where-Object {
            ([string]$_.BusType -ne 'USB') -and ($_.Size -ge 30GB) -and ($prot -notcontains $_.Number)
        })
    $sorted = $disks | Sort-Object -Property @{ Expression = { if ([string]$_.BusType -eq 'NVMe') { 0 } else { 1 } } }, @{ Expression = { $_.Size }; Descending = $true }
    foreach ($d in $sorted) {
        [pscustomobject]@{
            Number = [int]$d.Number
            Name   = [string]$d.FriendlyName
            SizeGB = [math]::Round($d.Size / 1GB)
            Bus    = [string]$d.BusType
            Label  = ('Disk {0}: {1} - {2} GB ({3})' -f $d.Number, $d.FriendlyName, [math]::Round($d.Size / 1GB), $d.BusType)
        }
    }
}

function Select-TargetDisk {
    param($Settings)
    $list = @(Get-TargetDiskList)
    if ($list.Count -eq 0) { throw 'No suitable internal disk found (USB disks and the SimpleOSD stick are never wiped).' }
    $want = [string]$Settings.TargetDisk
    if ($want -match '^\d+$') {
        $d = $list | Where-Object { $_.Number -eq [int]$want } | Select-Object -First 1
        if (-not $d) { throw ('Disk {0} is not an eligible internal disk.' -f $want) }
        return $d
    }
    if ($list.Count -gt 1) { Write-Log ('{0} internal disks found; using the first (NVMe/largest): {1}' -f $list.Count, $list[0].Label) 'WARN' }
    return $list[0]
}

function Get-FreeLetters {
    param([int]$Count = 2)
    $used = @(Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue | ForEach-Object { $_.Name.ToUpper() })
    $free = @()
    foreach ($c in 'W', 'S', 'V', 'U', 'T', 'R', 'Q', 'P', 'O', 'N', 'M', 'L', 'K') {
        if (($used -notcontains $c) -and ($free.Count -lt $Count)) { $free += $c }
    }
    if ($free.Count -lt $Count) { throw 'No free drive letters.' }
    $free
}

function Initialize-TargetDisk {
    param([Parameter(Mandatory)][int]$DiskNumber)
    $letters = Get-FreeLetters 2
    $win = $letters[0]
    $esp = $letters[1]
    $dp = @"
select disk $DiskNumber
clean
convert gpt
create partition efi size=300
format quick fs=fat32 label="System"
assign letter=$esp
create partition msr size=16
create partition primary
shrink minimum=1000
format quick fs=ntfs label="Windows"
assign letter=$win
create partition primary
format quick fs=ntfs label="Recovery"
set id="de94bba4-06d1-4d40-a16a-bfd50179d6ac"
gpt attributes=0x8000000000000001
exit
"@
    $f = Join-Path $env:TEMP 'sosd-diskpart.txt'
    Set-Content -Path $f -Value $dp -Encoding ASCII
    Invoke-Cmd -File 'diskpart.exe' -Arguments @('/s', $f) | Out-Null
    if (-not (Test-Path ($win + ':\'))) { throw 'Partitioning failed: the Windows volume did not appear.' }
    [pscustomobject]@{ Windows = ($win + ':'); Esp = ($esp + ':') }
}

# ---------------------------------------------------------------- post-install files

function ConvertTo-CultureName {
    param([string]$Code)
    $p = $Code.Split('-')
    if ($p.Count -eq 2) { return ('{0}-{1}' -f $p[0].ToLower(), $p[1].ToUpper()) }
    if ($p.Count -ge 3) { return ('{0}-{1}-{2}' -f $p[0].ToLower(), (Get-Culture).TextInfo.ToTitleCase($p[1].ToLower()), $p[2].ToUpper()) }
    return $Code
}

function Resolve-ComputerName {
    param($Settings, $Hardware)
    $n = [string]$Settings.ComputerName
    if (-not $n) { return '*' }
    $n = $n.Replace('%SERIAL%', [string]$Hardware.Serial)
    $n = ($n -replace '[^A-Za-z0-9-]', '')
    if ($n.Length -gt 15) { $n = $n.Substring(0, 15) }
    if (-not $n) { return '*' }
    return $n
}

function Copy-PostInstallFiles {
    param($Settings, $Hardware, [string]$WinDrive)
    $root = $script:SosdData
    $tpl = Join-Path $root 'unattend.xml'
    if (Test-Path $tpl) {
        $xml = Get-Content -Path $tpl -Raw
        $xml = $xml.Replace('{{InputLocale}}',  [string]$Settings.WinPE.InputLocale)
        $xml = $xml.Replace('{{TimeZone}}',     [string]$Settings.WinPE.TimeZone)
        $xml = $xml.Replace('{{UILanguage}}',   (ConvertTo-CultureName ([string]$Settings.Language)))
        $xml = $xml.Replace('{{ComputerName}}', (Resolve-ComputerName $Settings $Hardware))
        $dir = Join-Path $WinDrive 'Windows\Panther'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        [IO.File]::WriteAllText((Join-Path $dir 'unattend.xml'), $xml, (New-Object Text.UTF8Encoding($false)))
        Write-Log 'Applied unattend.xml'
    }
    $sc = Join-Path $root 'SetupComplete.cmd'
    if (Test-Path $sc) {
        $dir = Join-Path $WinDrive 'Windows\Setup\Scripts'
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
        Copy-Item $sc (Join-Path $dir 'SetupComplete.cmd') -Force
        Write-Log 'Copied SetupComplete.cmd'
    }
}

# ---------------------------------------------------------------- loop guard + power

# If the USB is still plugged in after the reboot, an unattended stick would wipe the device again, forever.
# Returns how long ago SimpleOSD installed a disk in this device (TimeSpan), or $null if not within $Hours.
function Get-RecentInstallAge {
    param([double]$Hours = 12, [string[]]$Roots)
    if ($Hours -le 0) { return $null }
    if (-not $Roots) {
        $Roots = @(Get-Volume -ErrorAction SilentlyContinue |
                Where-Object { $_.DriveLetter -and ([string]$_.DriveType -ne 'CD-ROM') -and ([string]$_.DriveLetter -ne 'X') } |
                ForEach-Object { '{0}:\' -f $_.DriveLetter })
    }
    foreach ($r in $Roots) {
        $f = Join-Path $r 'Windows\Logs\SimpleOSD\installed.flag'
        if (-not (Test-Path $f)) { continue }
        try {
            $t = [DateTime]::Parse((Get-Content -Path $f -Raw).Trim(), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
        } catch { continue }
        $age = [DateTime]::UtcNow - $t.ToUniversalTime()
        if (($age.TotalMinutes -ge -5) -and ($age.TotalHours -lt $Hours)) { return $age }
    }
    return $null
}

function Invoke-PowerAction {
    param([string]$Action)
    if (-not $script:IsWinPE) { Write-Log ('({0} skipped: not running in WinPE)' -f $Action); return }
    if ($Action -match 'shut') { & wpeutil.exe shutdown } else { & wpeutil.exe reboot }
}

# ---------------------------------------------------------------- the whole job

function Invoke-SosdInstall {
    param([Parameter(Mandatory)]$Settings, [switch]$PrepareOnly, [switch]$Refresh)

    $hw = Get-SosdHardware
    Write-Log ('Hardware: {0} | {1} | id {2} | serial {3}' -f $hw.Manufacturer, $hw.Model, $hw.SystemId, $hw.Serial)
    if ((-not $PrepareOnly) -and (-not $script:IsWinPE)) {
        throw 'Refusing to wipe a disk outside WinPE. Use -PrepareOnly to just download on a normal PC.'
    }
    Set-Progress 0

    # 1. Windows image (cache first, download only if missing)
    Set-Step 'image'
    $image = Resolve-WindowsImage -Settings $Settings -Refresh:$Refresh

    # 2. Drivers
    Set-Step 'drivers'
    $drivers = $null
    if ([string]$Settings.DriverMode -ne 'None') {
        try { $drivers = Resolve-DriverFolder -Settings $Settings -Hardware $hw -Refresh:$Refresh }
        catch {
            if ($Settings.DriverFailureIsFatal) { throw }
            Write-Log ('Driver pack skipped: {0}' -f $_.Exception.Message) 'WARN'
        }
    }
    if ($PrepareOnly) { Set-Progress 100; Set-Status 'All downloads are on the USB. Ready to install offline.'; return }

    # 3. Target
    $disk  = Select-TargetDisk -Settings $Settings
    $index = Get-ImageIndex -ImagePath $image -Edition ([string]$Settings.Edition)
    Write-Log ('Target: {0}; image index {1}' -f $disk.Label, $index)

    # 4. Partition
    Set-Step 'partition'
    Set-Status ('Partitioning {0}...' -f $disk.Label)
    Set-Progress 0
    $vol = Initialize-TargetDisk -DiskNumber $disk.Number
    $scratch = Join-Path $vol.Windows '_sosd_scratch'
    New-Item -ItemType Directory -Path $scratch -Force | Out-Null

    # 5. Apply Windows
    Set-Step 'apply'
    Set-Status ('Installing Windows 11 {0} {1} - this takes 10-20 minutes...' -f $Settings.OSVersion, $Settings.Edition)
    Invoke-DismLive -Label 'Applying Windows' -Arguments @('/Apply-Image', ('/ImageFile:' + $image), ('/Index:' + $index), ('/ApplyDir:' + $vol.Windows + '\'), ('/ScratchDir:' + $scratch))

    # 6. Boot files
    Set-Step 'boot'
    Set-Status 'Writing boot files...'
    Invoke-Cmd -File 'bcdboot.exe' -Arguments @(($vol.Windows + '\Windows'), '/s', $vol.Esp, '/f', 'UEFI') | Out-Null

    # 7. Drivers
    Set-Step 'inject'
    if ($drivers) {
        Set-Status 'Adding drivers...'
        Invoke-DismLive -Label 'Adding drivers' -Arguments @(('/Image:' + $vol.Windows + '\'), '/Add-Driver', ('/Driver:' + $drivers), '/Recurse', ('/ScratchDir:' + $scratch))
    }

    # 8. Unattend / SetupComplete / log
    Set-Step 'finish'
    Copy-PostInstallFiles -Settings $Settings -Hardware $hw -WinDrive $vol.Windows
    Remove-Item $scratch -Recurse -Force -ErrorAction SilentlyContinue
    try {
        $ld = Join-Path $vol.Windows 'Windows\Logs\SimpleOSD'
        New-Item -ItemType Directory -Path $ld -Force | Out-Null
        # Loop guard marker: lets an unattended run notice "I already installed this device a moment ago".
        Set-Content -Path (Join-Path $ld 'installed.flag') -Value ([DateTime]::UtcNow.ToString('o')) -Encoding ASCII
        if ($script:SosdLog -and (Test-Path $script:SosdLog)) { Copy-Item $script:SosdLog $ld -Force }
    } catch { }

    Set-Progress 100
    Set-Status 'Windows is installed. The device is ready to restart.'
}
