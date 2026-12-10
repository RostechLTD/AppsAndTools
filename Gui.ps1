# SimpleOSD GUI (Windows Forms - works in WinPE with the NetFx + PowerShell packages).
# Dot-sourced by Deploy.ps1 after Lib.ps1.

$script:ui  = @{}
$script:gui = @{}

function New-GuiControl {
    param([string]$Type, [int]$X, [int]$Y, [int]$W, [int]$H, [string]$Text = '')
    $c = New-Object ('System.Windows.Forms.' + $Type)
    $c.Location = New-Object System.Drawing.Point($X, $Y)
    $c.Size = New-Object System.Drawing.Size($W, $H)
    if ($Text) { $c.Text = $Text }
    return $c
}

function Get-LanguageChoices {
    @(
        'English (United Kingdom)|en-gb', 'English (United States)|en-us', 'French (France)|fr-fr', 'French (Canada)|fr-ca',
        'German|de-de', 'Spanish (Spain)|es-es', 'Spanish (Mexico)|es-mx', 'Italian|it-it', 'Dutch|nl-nl',
        'Portuguese (Brazil)|pt-br', 'Portuguese (Portugal)|pt-pt', 'Polish|pl-pl', 'Swedish|sv-se', 'Danish|da-dk',
        'Norwegian|nb-no', 'Finnish|fi-fi', 'Czech|cs-cz', 'Hungarian|hu-hu', 'Romanian|ro-ro', 'Greek|el-gr',
        'Turkish|tr-tr', 'Russian|ru-ru', 'Ukrainian|uk-ua', 'Japanese|ja-jp', 'Korean|ko-kr',
        'Chinese (Simplified)|zh-cn', 'Chinese (Traditional)|zh-tw', 'Arabic|ar-sa', 'Hebrew|he-il'
    )
}

function Get-GuiSettings {
    $u = $script:ui
    $s = $script:gui.Settings | ConvertTo-Json -Depth 8 | ConvertFrom-Json
    Set-ConfigValue $s 'OSVersion' ([string]$u.Version.SelectedItem)
    Set-ConfigValue $s 'Edition'   ([string]$u.Edition.SelectedItem)
    $m = [regex]::Match([string]$u.Language.SelectedItem, '\[([^\]]+)\]\s*$')
    Set-ConfigValue $s 'Language' $m.Groups[1].Value
    if ($u.DrvNone.Checked) {
        Set-ConfigValue $s 'DriverMode' 'None'; Set-ConfigValue $s 'Brand' ''; Set-ConfigValue $s 'Model' ''
    }
    elseif ($u.DrvManual.Checked) {
        Set-ConfigValue $s 'DriverMode' 'Auto'; Set-ConfigValue $s 'Brand' ([string]$u.Brand.SelectedItem); Set-ConfigValue $s 'Model' ($u.Model.Text.Trim())
    }
    else {
        Set-ConfigValue $s 'DriverMode' 'Auto'; Set-ConfigValue $s 'Brand' ''; Set-ConfigValue $s 'Model' ''
    }
    $di = $u.Disk.SelectedIndex
    if (($di -ge 0) -and ($script:gui.Disks.Count -gt $di)) { Set-ConfigValue $s 'TargetDisk' ([string]$script:gui.Disks[$di].Number) }
    Set-ConfigValue $s 'ComputerName' ($u.CompName.Text.Trim())
    return $s
}

function Update-GuiCacheStatus {
    $u = $script:ui
    if (-not $u.OsStatus) { return }
    try {
        $s = Get-GuiSettings
        if (Test-OsCached $s) {
            $u.OsStatus.Text = '[on USB]  This Windows image is already downloaded - no internet needed.'
            $u.OsStatus.ForeColor = [System.Drawing.Color]::FromArgb(0, 128, 0)
        }
        elseif ($script:SosdReadOnly) {
            $u.OsStatus.Text = '[not on this ISO]  This image is not bundled and an ISO cannot download. Choose a bundled one, or use the USB stick.'
            $u.OsStatus.ForeColor = [System.Drawing.Color]::Firebrick
        }
        else {
            $u.OsStatus.Text = '[download]  This Windows image will be downloaded to the USB first (about 5 GB). It is reused next time.'
            $u.OsStatus.ForeColor = [System.Drawing.Color]::FromArgb(200, 110, 0)
        }
        if ($u.DrvNone.Checked) {
            $u.DrvStatus.Text = 'No driver pack. Windows Update will look for drivers after install.'
            $u.DrvStatus.ForeColor = [System.Drawing.Color]::Gray
        }
        elseif (Test-DriversCached $s $script:gui.Hardware) {
            $u.DrvStatus.Text = '[on USB]  Driver pack already downloaded - no internet needed.'
            $u.DrvStatus.ForeColor = [System.Drawing.Color]::FromArgb(0, 128, 0)
        }
        elseif ($script:SosdReadOnly) {
            $u.DrvStatus.Text = '[not on this ISO]  No bundled driver pack for this model; Windows Update will look for drivers after install.'
            $u.DrvStatus.ForeColor = [System.Drawing.Color]::FromArgb(200, 110, 0)
        }
        else {
            $u.DrvStatus.Text = '[download]  The driver pack will be downloaded to the USB first. It is reused next time.'
            $u.DrvStatus.ForeColor = [System.Drawing.Color]::FromArgb(200, 110, 0)
        }
    } catch { }
}

function Set-GuiInputsEnabled {
    param([bool]$Enabled)
    $u = $script:ui
    foreach ($k in 'Version', 'Edition', 'Language', 'DrvAuto', 'DrvNone', 'DrvManual', 'Disk', 'CompName', 'Install') { $u[$k].Enabled = $Enabled }
    $u.Brand.Enabled = ($Enabled -and $u.DrvManual.Checked)
    $u.Model.Enabled = ($Enabled -and $u.DrvManual.Checked)
}

function Start-GuiInstall {
    param([switch]$SkipConfirm)
    $g = $script:gui
    $u = $script:ui
    if ($g.Running) { return }
    $s = Get-GuiSettings
    if ($g.Disks.Count -eq 0) { [void][System.Windows.Forms.MessageBox]::Show('No internal disk was found to install onto.', 'SimpleOSD', 'OK', 'Warning'); return }
    $disk = $g.Disks[$u.Disk.SelectedIndex]
    if ($u.DrvManual.Checked -and (-not $u.Model.Text.Trim())) {
        [void][System.Windows.Forms.MessageBox]::Show('Type the model name or number for the drivers (for example 7450), or choose Auto-detect.', 'SimpleOSD', 'OK', 'Information')
        return
    }
    if (-not $SkipConfirm) {
        $msg = ('ERASE {0} and install Windows 11 {1} {2} ({3})?' -f $disk.Label, $s.OSVersion, $s.Edition, $s.Language)
        $r = [System.Windows.Forms.MessageBox]::Show($msg, 'SimpleOSD - confirm erase', 'YesNo', 'Warning', 'Button2')
        if ($r -ne 'Yes') { return }
    }
    $g.Running = $true
    $u.Timer.Stop()
    $u.CancelAuto.Visible = $false
    Set-GuiInputsEnabled $false
    $u.Status.ForeColor = [System.Drawing.Color]::Black
    try {
        Invoke-SosdInstall -Settings $s -Refresh:$g.Refresh
        $u.Status.ForeColor = [System.Drawing.Color]::FromArgb(0, 128, 0)
        $g.Done = $true
        if ($s.RebootWhenDone -and $script:IsWinPE) {
            $g.Mode = 'reboot'; $g.Countdown = 15
            $u.Detail.Text = 'Restarting in 15 seconds - remove the USB when the screen goes dark.'
            $u.Timer.Start()
        }
        else { $u.Detail.Text = 'Done. Use "Restart now" when you are ready.' }
    }
    catch {
        Write-Log ('FAILED: ' + $_.Exception.Message) 'ERROR'
        $u.Status.Text = 'Failed: ' + $_.Exception.Message
        $u.Status.ForeColor = [System.Drawing.Color]::Firebrick
        $u.Detail.Text = 'Fix the problem and press Install to retry. The log is on the USB in \SimpleOSD\Logs.'
        Set-GuiInputsEnabled $true
    }
    finally { $g.Running = $false }
}

function Show-SosdGui {
    param([Parameter(Mandatory)]$Settings, $Hardware, $Disks, [switch]$AutoStart, [switch]$Refresh)

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $script:gui = @{ Running = $false; Done = $false; Mode = ''; Countdown = 0; Settings = $Settings; Hardware = $Hardware; Disks = @($Disks); Refresh = [bool]$Refresh }
    $script:ui = @{}
    $u = $script:ui
    $blue = [System.Drawing.Color]::FromArgb(0, 90, 158)

    $f = New-Object System.Windows.Forms.Form
    $f.Text = ('SimpleOSD {0}' -f $script:SosdVersion)
    $f.ClientSize = New-Object System.Drawing.Size(700, 690)
    $f.StartPosition = 'CenterScreen'
    $f.FormBorderStyle = 'FixedSingle'
    $f.MaximizeBox = $false
    $f.BackColor = [System.Drawing.Color]::White
    $f.Font = New-Object System.Drawing.Font('Segoe UI', 9)
    $u.Form = $f

    $title = New-GuiControl Label 20 10 660 34 'SimpleOSD'
    $title.Font = New-Object System.Drawing.Font('Segoe UI', 18, [System.Drawing.FontStyle]::Bold)
    $title.ForeColor = $blue
    $sub = New-GuiControl Label 22 42 660 18 'Manual mode - pick what you need, then press Install.   (For unattended installs set "Mode": "Auto" in \SimpleOSD\config.json on the USB.)'
    $sub.ForeColor = [System.Drawing.Color]::Gray

    # ---- 1. Windows
    $g1 = New-GuiControl GroupBox 20 66 660 128 '1   Windows'
    $l = New-GuiControl Label 16 33 70 20 'Version';   $g1.Controls.Add($l)
    $u.Version = New-GuiControl ComboBox 90 29 150 24; $u.Version.DropDownStyle = 'DropDownList'
    foreach ($k in $Settings.Catalogs.Windows.PSObject.Properties.Name) { [void]$u.Version.Items.Add($k) }
    $i = $u.Version.Items.IndexOf([string]$Settings.OSVersion)
    if ($i -lt 0) { [void]$u.Version.Items.Add([string]$Settings.OSVersion); $i = $u.Version.Items.Count - 1 }
    $u.Version.SelectedIndex = $i
    $g1.Controls.Add($u.Version)
    $l = New-GuiControl Label 270 33 60 20 'Edition';  $g1.Controls.Add($l)
    $u.Edition = New-GuiControl ComboBox 330 29 190 24; $u.Edition.DropDownStyle = 'DropDownList'
    foreach ($e in 'Home', 'Pro', 'Education', 'Enterprise', 'Pro Education', 'Pro for Workstations') { [void]$u.Edition.Items.Add($e) }
    $i = $u.Edition.Items.IndexOf([string]$Settings.Edition); if ($i -lt 0) { $i = 1 }
    $u.Edition.SelectedIndex = $i
    $g1.Controls.Add($u.Edition)
    $l = New-GuiControl Label 16 67 70 20 'Language'; $g1.Controls.Add($l)
    $u.Language = New-GuiControl ComboBox 90 63 430 24; $u.Language.DropDownStyle = 'DropDownList'
    $sel = -1
    foreach ($pair in (Get-LanguageChoices)) {
        $p = $pair.Split('|')
        [void]$u.Language.Items.Add(('{0}  [{1}]' -f $p[0], $p[1]))
        if ($p[1] -eq [string]$Settings.Language) { $sel = $u.Language.Items.Count - 1 }
    }
    if ($sel -lt 0) { [void]$u.Language.Items.Add(('{0}  [{0}]' -f [string]$Settings.Language)); $sel = $u.Language.Items.Count - 1 }
    $u.Language.SelectedIndex = $sel
    $g1.Controls.Add($u.Language)
    $u.OsStatus = New-GuiControl Label 16 98 630 20; $g1.Controls.Add($u.OsStatus)

    # ---- 2. Drivers
    $g2 = New-GuiControl GroupBox 20 202 660 148 '2   Drivers'
    $detected = 'Auto-detect from this device'
    if ($Hardware) { $detected = ('Auto-detect: {0} {1}' -f $Hardware.Manufacturer, $Hardware.Model) }
    $u.DrvAuto = New-GuiControl RadioButton 16 26 630 22 $detected
    $u.DrvNone = New-GuiControl RadioButton 16 50 630 22 'No driver pack (Windows Update will find drivers)'
    $u.DrvManual = New-GuiControl RadioButton 16 76 130 22 'Choose manually:'
    $u.Brand = New-GuiControl ComboBox 150 74 100 24; $u.Brand.DropDownStyle = 'DropDownList'
    foreach ($b in 'Dell', 'HP', 'Lenovo') { [void]$u.Brand.Items.Add($b) }
    $bi = $u.Brand.Items.IndexOf([string]$Settings.Brand); if ($bi -lt 0) { $bi = 0 }
    $u.Brand.SelectedIndex = $bi
    $u.Model = New-GuiControl TextBox 260 74 220 24; $u.Model.Text = [string]$Settings.Model
    $hint = New-GuiControl Label 490 78 160 18 'e.g. 7450 or EliteBook 840'; $hint.ForeColor = [System.Drawing.Color]::Gray
    if ([string]$Settings.DriverMode -eq 'None') { $u.DrvNone.Checked = $true }
    elseif ([string]$Settings.Model) { $u.DrvManual.Checked = $true }
    else { $u.DrvAuto.Checked = $true }
    $u.DrvStatus = New-GuiControl Label 16 108 630 32
    foreach ($c in $u.DrvAuto, $u.DrvNone, $u.DrvManual, $u.Brand, $u.Model, $hint, $u.DrvStatus) { $g2.Controls.Add($c) }

    # ---- 3. Disk
    $g3 = New-GuiControl GroupBox 20 358 660 82 '3   Install onto'
    $u.Disk = New-GuiControl ComboBox 16 26 628 24; $u.Disk.DropDownStyle = 'DropDownList'
    $selDisk = 0
    $n = 0
    foreach ($d in @($Disks)) {
        [void]$u.Disk.Items.Add($d.Label)
        if ([string]$Settings.TargetDisk -eq [string]$d.Number) { $selDisk = $n }
        $n++
    }
    if ($u.Disk.Items.Count -eq 0) { [void]$u.Disk.Items.Add('(no internal disk found)') }
    $u.Disk.SelectedIndex = $selDisk
    $warn = New-GuiControl Label 16 54 628 20 'Everything on this disk will be erased. USB sticks are never listed.'
    $warn.ForeColor = [System.Drawing.Color]::Firebrick
    $g3.Controls.Add($u.Disk); $g3.Controls.Add($warn)

    # ---- computer name
    $lc = New-GuiControl Label 20 453 150 20 'Computer name (optional)'
    $u.CompName = New-GuiControl TextBox 175 449 180 24; $u.CompName.Text = [string]$Settings.ComputerName
    $lh = New-GuiControl Label 365 453 320 20 'Tip: PC-%SERIAL% uses the serial number'; $lh.ForeColor = [System.Drawing.Color]::Gray

    # ---- buttons
    $u.Install = New-GuiControl Button 20 484 210 44 'Install Windows 11'
    $u.Install.Font = New-Object System.Drawing.Font('Segoe UI', 11, [System.Drawing.FontStyle]::Bold)
    $u.Install.BackColor = $blue; $u.Install.ForeColor = [System.Drawing.Color]::White; $u.Install.FlatStyle = 'Flat'
    $u.CancelAuto = New-GuiControl Button 240 484 190 44 'Cancel auto-start'
    $u.CancelAuto.Visible = $false
    $btnCmd = New-GuiControl Button 440 484 115 44 'Command prompt'
    $btnReboot = New-GuiControl Button 565 484 115 44 'Restart now'

    # ---- progress
    $u.Status = New-GuiControl Label 20 540 660 22 'Ready.'
    $u.Status.Font = New-Object System.Drawing.Font('Segoe UI', 10, [System.Drawing.FontStyle]::Bold)
    $u.Bar = New-GuiControl ProgressBar 20 566 660 20
    $u.Detail = New-GuiControl Label 20 590 660 20
    $u.Detail.ForeColor = [System.Drawing.Color]::Gray
    $u.Log = New-GuiControl TextBox 20 614 660 68
    $u.Log.Multiline = $true; $u.Log.ReadOnly = $true; $u.Log.ScrollBars = 'Vertical'
    $u.Log.Font = New-Object System.Drawing.Font([System.Drawing.FontFamily]::GenericMonospace, 8)

    foreach ($c in $title, $sub, $g1, $g2, $g3, $lc, $u.CompName, $lh, $u.Install, $u.CancelAuto, $btnCmd, $btnReboot, $u.Status, $u.Bar, $u.Detail, $u.Log) { $f.Controls.Add($c) }

    $u.Timer = New-Object System.Windows.Forms.Timer
    $u.Timer.Interval = 1000

    # ---- events (dynamic scoping resolves $script:ui / $script:gui)
    $changed = { Update-GuiCacheStatus }
    $u.Version.Add_SelectedIndexChanged($changed)
    $u.Edition.Add_SelectedIndexChanged($changed)
    $u.Language.Add_SelectedIndexChanged($changed)
    $u.Brand.Add_SelectedIndexChanged($changed)
    $u.Model.Add_TextChanged($changed)
    $radio = {
        $script:ui.Brand.Enabled = ($script:ui.DrvManual.Checked -and (-not $script:gui.Running))
        $script:ui.Model.Enabled = $script:ui.Brand.Enabled
        Update-GuiCacheStatus
    }
    $u.DrvAuto.Add_CheckedChanged($radio)
    $u.DrvNone.Add_CheckedChanged($radio)
    $u.DrvManual.Add_CheckedChanged($radio)

    $u.Install.Add_Click({ Start-GuiInstall })
    $u.CancelAuto.Add_Click({
            $script:ui.Timer.Stop(); $script:gui.Mode = ''
            $script:ui.CancelAuto.Visible = $false
            $script:ui.Detail.Text = 'Auto-start cancelled. Check the options, then press Install.'
        })
    $btnCmd.Add_Click({ try { Start-Process -FilePath 'cmd.exe' } catch { } })
    $btnReboot.Add_Click({
            $r = [System.Windows.Forms.MessageBox]::Show('Restart this device now?', 'SimpleOSD', 'YesNo', 'Question')
            if ($r -eq 'Yes') { if ($script:IsWinPE) { & wpeutil.exe reboot } else { $script:ui.Form.Close() } }
        })
    $u.Timer.Add_Tick({
            $g = $script:gui; $ui = $script:ui
            $g.Countdown--
            if ($g.Mode -eq 'auto') {
                if ($g.Countdown -le 0) { $ui.Timer.Stop(); $g.Mode = ''; Start-GuiInstall -SkipConfirm }
                else { $ui.Detail.Text = ('Auto install starts in {0}s. Press "Cancel auto-start" to stop.' -f $g.Countdown) }
            }
            elseif ($g.Mode -eq 'reboot') {
                if ($g.Countdown -le 0) { $ui.Timer.Stop(); Invoke-PowerAction $g.Settings.AfterInstall }
                else { $ui.Detail.Text = ('Restarting in {0}s - remove the USB when the screen goes dark.' -f $g.Countdown) }
            }
        })
    $f.Add_FormClosing({ if ($script:gui.Running) { $_.Cancel = $true } })
    $f.Add_Shown({
            Update-GuiCacheStatus
            if ($script:gui.AutoStart) {
                $script:gui.Mode = 'auto'
                $script:gui.Countdown = [int]$script:gui.Settings.AutoCountdownSeconds
                $script:ui.CancelAuto.Visible = $true
                $script:ui.Detail.Text = ('Auto install starts in {0}s. Press "Cancel auto-start" to stop.' -f $script:gui.Countdown)
                $script:ui.Timer.Start()
            }
        })
    $script:gui.AutoStart = [bool]$AutoStart

    # radios start state
    $u.Brand.Enabled = $u.DrvManual.Checked
    $u.Model.Enabled = $u.DrvManual.Checked
    if ($u.Disk.Items.Count -eq 0 -or @($Disks).Count -eq 0) { $u.Install.Enabled = $false }

    # progress + log hook used by Lib.ps1
    $script:SosdUi = {
        param($Kind, $Text, $Percent)
        $x = $script:ui
        switch ($Kind) {
            'log'      { if ($x.Log) { $x.Log.AppendText($Text + "`r`n") } }
            'status'   { if ($x.Status) { $x.Status.Text = $Text } }
            'detail'   { if ($x.Detail) { $x.Detail.Text = $Text } }
            'progress' { if ($x.Bar) { $x.Bar.Value = [int][Math]::Max(0, [Math]::Min(100, [int]$Percent)) } }
        }
    }

    try { [void]$f.ShowDialog() }
    finally { $script:SosdUi = $null; $u.Timer.Dispose() }
}

# =====================================================================================================
# Full-screen splash for unattended (Mode = Auto) installs. No options, just progress.
# Returns 'done' normally, or 'menu' when the technician pressed ESC / chose "Open menu".
# Only uses solid-colour panels (no special fonts or symbols), so it renders the same in WinPE.
# =====================================================================================================

function Set-SplashProgress {
    param($Percent)
    $x = $script:sp
    if ((-not $x) -or (-not $x.Fill)) { return }
    $p = [Math]::Max(0, [Math]::Min(100, [int]$Percent))
    $x.Fill.Width = [int]($x.TrackWidth * $p / 100)
    $x.Pct.Text = ('{0}%' -f $p)
}

function Set-SplashStep {
    param([string]$Id)
    $x = $script:sp
    if (-not $x) { return }
    $idx = [Array]::IndexOf($x.Ids, $Id)
    if ($idx -lt 0) { return }
    for ($i = 0; $i -lt $x.Dots.Count; $i++) {
        if ($i -lt $idx)       { $x.Dots[$i].BackColor = $x.Green; $x.Labels[$i].ForeColor = $x.SoftText }
        elseif ($i -eq $idx)   { $x.Dots[$i].BackColor = $x.Blue;  $x.Labels[$i].ForeColor = [System.Drawing.Color]::White }
        else                   { $x.Dots[$i].BackColor = $x.Dim;   $x.Labels[$i].ForeColor = $x.DimText }
    }
    Set-SplashProgress 0
}

function Set-SplashButtons {
    param([string[]]$Show)
    $x = $script:sp
    $w = 170; $gap = 12
    $visible = @($x.ButtonOrder | Where-Object { $Show -contains $_ })
    foreach ($k in $x.ButtonOrder) { $x.Buttons[$k].Visible = $false }
    $total = $visible.Count * $w + [Math]::Max(0, $visible.Count - 1) * $gap
    $left = [int](($x.Card.Width - $total) / 2)
    foreach ($k in $visible) {
        $b = $x.Buttons[$k]
        $b.Left = $left
        $b.Visible = $true
        $left += $w + $gap
    }
}

function Start-SplashInstall {
    $x = $script:sp
    if ($x.Running) { return }
    $x.Running = $true
    $x.State = 'running'
    Set-SplashButtons @()
    $x.Status.ForeColor = [System.Drawing.Color]::White
    $x.Status.Text = 'Starting...'
    $x.Detail.Text = ''
    try {
        Invoke-SosdInstall -Settings $x.Settings -Refresh:$x.Refresh
        Set-SplashProgress 100
        foreach ($d in $x.Dots) { $d.BackColor = $x.Green }
        foreach ($l in $x.Labels) { $l.ForeColor = $x.SoftText }
        $x.Status.ForeColor = $x.Green
        $x.Status.Text = 'Windows is installed'
        $x.State = 'done'
        if ($x.Settings.AfterInstall -match 'shut') { $x.PowerWord = 'Shutting down' } else { $x.PowerWord = 'Restarting' }
        if ($x.Settings.RebootWhenDone -and $script:IsWinPE) {
            $x.Countdown = 15
            $x.Detail.Text = ('{0} in 15s - remove the USB stick when the screen goes dark.' -f $x.PowerWord)
            $x.Timer.Start()
        }
        else {
            $x.Detail.Text = 'All done. Remove the USB stick, then restart or shut down.'
            Set-SplashButtons @('restart', 'shutdown')
        }
    }
    catch {
        Write-Log ('FAILED: ' + $_.Exception.Message) 'ERROR'
        $x.State = 'failed'
        $x.Status.ForeColor = $x.Red
        $x.Status.Text = 'Something went wrong'
        $x.Detail.Text = ('{0}   (full log: \SimpleOSD\Logs on the USB)' -f $_.Exception.Message)
        Set-SplashButtons @('retry', 'menu', 'cmd')
    }
    finally { $x.Running = $false }
}

function Show-SosdSplash {
    param([Parameter(Mandatory)]$Settings, $Hardware, [switch]$Refresh)

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()
    $C = [System.Drawing.Color]

    $sp = @{
        Settings = $Settings; Hardware = $Hardware; Refresh = [bool]$Refresh
        Running = $false; State = 'countdown'; Result = 'done'; PowerWord = 'Restarting'
        Countdown = [int]$Settings.AutoCountdownSeconds
        Navy = $C::FromArgb(9, 24, 46); Blue = $C::FromArgb(0, 132, 255); Green = $C::FromArgb(46, 184, 108)
        Red = $C::FromArgb(235, 87, 87); Dim = $C::FromArgb(40, 62, 92); DimText = $C::FromArgb(96, 118, 148); SoftText = $C::FromArgb(170, 190, 215)
        TrackWidth = 700
    }
    $script:sp = $sp

    $stepDefs = @(
        @('image', 'Windows image'), @('drivers', 'Device drivers'), @('partition', 'Prepare the disk'),
        @('apply', 'Install Windows'), @('boot', 'Boot files'), @('inject', 'Add drivers'), @('finish', 'Finishing up')
    )
    $sp.Ids = @($stepDefs | ForEach-Object { $_[0] })

    $f = New-Object System.Windows.Forms.Form
    $f.Text = 'SimpleOSD'
    $f.FormBorderStyle = 'None'
    $f.WindowState = 'Maximized'
    $f.TopMost = $true
    $f.BackColor = $sp.Navy
    $f.KeyPreview = $true
    $f.Font = New-Object System.Drawing.Font('Segoe UI', 10)
    $sp.Form = $f

    $card = New-Object System.Windows.Forms.Panel
    $card.Size = New-Object System.Drawing.Size(920, 610)
    $card.BackColor = $sp.Navy
    $sp.Card = $card

    $mk = {
        param([string]$Text, [int]$Y, [int]$H, [float]$Size, [bool]$Bold, $Color)
        $l = New-GuiControl Label 0 $Y 920 $H $Text
        $l.TextAlign = 'MiddleCenter'
        $l.ForeColor = $Color
        $style = [System.Drawing.FontStyle]::Regular
        if ($Bold) { $style = [System.Drawing.FontStyle]::Bold }
        $l.Font = New-Object System.Drawing.Font('Segoe UI', $Size, $style)
        $l.BackColor = [System.Drawing.Color]::Transparent
        $card.Controls.Add($l)
        return $l
    }

    # ---- header
    $langName = [string]$Settings.Language
    foreach ($pair in (Get-LanguageChoices)) { $p = $pair.Split('|'); if ($p[1] -eq [string]$Settings.Language) { $langName = $p[0] } }
    [void](& $mk 'SimpleOSD' 0 70 40 $true ([System.Drawing.Color]::White))
    [void](& $mk ('Installing Windows 11 {0} {1}   |   {2}' -f $Settings.OSVersion, $Settings.Edition, $langName) 72 30 14 $false $sp.SoftText)
    $dev = 'This device'
    if ($Hardware) { $dev = ('{0} {1}   |   Serial {2}' -f $Hardware.Manufacturer, $Hardware.Model, $Hardware.Serial) }
    if ([string]$Settings.DriverMode -eq 'None') { $drvText = 'No driver pack' }
    elseif ([string]$Settings.Model) { $drvText = ('Drivers: {0} {1}' -f $Settings.Brand, $Settings.Model) }
    else { $drvText = 'Drivers: auto-detected' }
    [void](& $mk ($dev + '   |   ' + $drvText) 104 24 10 $false $sp.DimText)

    # ---- steps (coloured dots: grey = waiting, blue = now, green = done)
    $sp.Dots = @(); $sp.Labels = @()
    $y = 150
    foreach ($s in $stepDefs) {
        $dot = New-Object System.Windows.Forms.Panel
        $dot.Size = New-Object System.Drawing.Size(14, 14)
        $dot.Location = New-Object System.Drawing.Point(330, ($y + 9))
        $dot.BackColor = $sp.Dim
        $lbl = New-GuiControl Label 358 $y 300 32 $s[1]
        $lbl.Font = New-Object System.Drawing.Font('Segoe UI', 13)
        $lbl.ForeColor = $sp.DimText
        $lbl.TextAlign = 'MiddleLeft'
        $lbl.BackColor = [System.Drawing.Color]::Transparent
        $card.Controls.Add($dot); $card.Controls.Add($lbl)
        $sp.Dots += $dot; $sp.Labels += $lbl
        $y += 36
    }

    # ---- progress bar (two panels: track + fill)
    $track = New-Object System.Windows.Forms.Panel
    $track.Location = New-Object System.Drawing.Point(110, 420)
    $track.Size = New-Object System.Drawing.Size($sp.TrackWidth, 14)
    $track.BackColor = $sp.Dim
    $fill = New-Object System.Windows.Forms.Panel
    $fill.Location = New-Object System.Drawing.Point(0, 0)
    $fill.Size = New-Object System.Drawing.Size(0, 14)
    $fill.BackColor = $sp.Blue
    $track.Controls.Add($fill)
    $card.Controls.Add($track)
    $sp.Fill = $fill
    $pct = New-GuiControl Label 824 414 90 26 '0%'
    $pct.Font = New-Object System.Drawing.Font('Segoe UI', 13, [System.Drawing.FontStyle]::Bold)
    $pct.ForeColor = [System.Drawing.Color]::White
    $pct.BackColor = [System.Drawing.Color]::Transparent
    $card.Controls.Add($pct)
    $sp.Pct = $pct

    $sp.Status = & $mk 'Preparing...' 450 38 17 $true ([System.Drawing.Color]::White)
    $sp.Detail = & $mk '' 490 46 10.5 $false $sp.SoftText
    [void](& $mk ('Please do not switch off this device.     SimpleOSD {0}' -f $script:SosdVersion) 580 24 9 $false $sp.DimText)

    # ---- buttons (shown only when needed)
    $sp.Buttons = @{}
    $sp.ButtonOrder = @('retry', 'reinstall', 'menu', 'cmd', 'restart', 'shutdown')
    $labels = @{ retry = 'Try again'; reinstall = 'Reinstall anyway'; menu = 'Open menu'; cmd = 'Command prompt'; restart = 'Restart'; shutdown = 'Shut down' }
    foreach ($k in $sp.ButtonOrder) {
        $b = New-GuiControl Button 0 540 170 36 $labels[$k]
        $b.FlatStyle = 'Flat'
        $b.BackColor = $sp.Dim
        $b.ForeColor = [System.Drawing.Color]::White
        $b.FlatAppearance.BorderSize = 0
        $b.Visible = $false
        $card.Controls.Add($b)
        $sp.Buttons[$k] = $b
    }
    $sp.Buttons['retry'].BackColor = $sp.Blue
    $sp.Buttons['reinstall'].BackColor = $sp.Red
    $f.Controls.Add($card)

    $sp.Timer = New-Object System.Windows.Forms.Timer
    $sp.Timer.Interval = 1000

    # ---- events
    $place = { $x = $script:sp; $x.Card.Left = [int][Math]::Max(0, ($x.Form.ClientSize.Width - $x.Card.Width) / 2); $x.Card.Top = [int][Math]::Max(0, ($x.Form.ClientSize.Height - $x.Card.Height) / 2) }
    $f.Add_Resize($place)

    $f.Add_KeyDown({
            $x = $script:sp
            if (($_.KeyCode -eq 'Escape') -and ($x.State -eq 'countdown')) { $x.Timer.Stop(); $x.Result = 'menu'; $x.Form.Close() }
        })
    $f.Add_FormClosing({ if ($script:sp.Running) { $_.Cancel = $true } })

    $sp.Buttons['retry'].Add_Click({ Start-SplashInstall })
    $sp.Buttons['menu'].Add_Click({ $x = $script:sp; $x.Timer.Stop(); $x.Result = 'menu'; $x.Form.Close() })
    $sp.Buttons['cmd'].Add_Click({ try { Start-Process -FilePath 'cmd.exe' } catch { } })
    $sp.Buttons['restart'].Add_Click({ Invoke-PowerAction 'Reboot'; $script:sp.Form.Close() })
    $sp.Buttons['shutdown'].Add_Click({ Invoke-PowerAction 'Shutdown'; $script:sp.Form.Close() })
    $sp.Buttons['reinstall'].Add_Click({
            $x = $script:sp
            Set-SplashButtons @()
            $x.State = 'countdown'
            $x.Countdown = [Math]::Max(5, [int]$x.Settings.AutoCountdownSeconds)
            $x.Status.ForeColor = [System.Drawing.Color]::White
            $x.Status.Text = 'Reinstalling this device'
            $x.Detail.Text = ('Starting in {0}s - press ESC to cancel.' -f $x.Countdown)
            $x.Timer.Start()
        })

    $sp.Timer.Add_Tick({
            $x = $script:sp
            $x.Countdown--
            if ($x.State -eq 'countdown') {
                if ($x.Countdown -le 0) { $x.Timer.Stop(); Start-SplashInstall }
                else { $x.Detail.Text = ('Starting in {0}s - press ESC to cancel and open the menu.' -f $x.Countdown) }
            }
            elseif ($x.State -eq 'done') {
                if ($x.Countdown -le 0) { $x.Timer.Stop(); Invoke-PowerAction $x.Settings.AfterInstall; $x.Form.Close() }
                else { $x.Detail.Text = ('{0} in {1}s - remove the USB stick when the screen goes dark.' -f $x.PowerWord, $x.Countdown) }
            }
        })

    $f.Add_Shown({
            try {
            $x = $script:sp
            & $place
            $age = $null
            try { $age = Get-RecentInstallAge -Hours ([double]$x.Settings.LoopGuardHours) } catch { }
            if ($age) {
                $x.State = 'guard'
                $x.Status.ForeColor = $x.Green
                $x.Status.Text = ('Windows was installed here {0:N0} minutes ago' -f [Math]::Max(0, $age.TotalMinutes))
                $x.Detail.Text = 'Remove the USB stick and restart so the device starts Windows. To wipe it again, press "Reinstall anyway".'
                Set-SplashButtons @('restart', 'shutdown', 'reinstall')
                return
            }
            if ($x.Countdown -le 0) { Start-SplashInstall; return }
            $x.Status.Text = 'Automatic install'
            $x.Detail.Text = ('Starting in {0}s - press ESC to cancel and open the menu.' -f $x.Countdown)
            $x.Timer.Start()
            }
            catch {
                # Errors inside WinForms event handlers vanish silently otherwise.
                Write-Log ('Splash error: ' + $_.Exception.Message) 'ERROR'
                try { $script:sp.Status.ForeColor = $script:sp.Red; $script:sp.Status.Text = 'Splash error'; $script:sp.Detail.Text = $_.Exception.Message; Set-SplashButtons @('menu', 'cmd') } catch { }
            }
        })

    $script:SosdUi = {
        param($Kind, $Text, $Percent)
        $x = $script:sp
        switch ($Kind) {
            'status'   { if ($x.Status) { $x.Status.Text = $Text } }
            'detail'   { if ($x.Detail) { $x.Detail.Text = $Text } }
            'progress' { Set-SplashProgress $Percent }
            'step'     { Set-SplashStep $Text }
        }
    }

    try { [void]$f.ShowDialog() }
    finally { $script:SosdUi = $null; $sp.Timer.Dispose() }
    return $sp.Result
}
