# SimpleOSD

Plug in a USB stick, boot the device, pick (or don't pick) options, walk away. Windows 11 and the right
drivers are downloaded to the stick once, then reused for every later device.

## What you need
- A PC with the **Windows ADK** and the **WinPE add-on** installed (you already have these).
- A **USB stick, 64 GB or more** (each Windows image is about 5 GB, each driver pack 0.5 to 3 GB). It is erased.
- Target devices: UEFI, wired network (WinPE has no Wi-Fi).

## Build (once)
Open PowerShell **as administrator** in this folder:

    Get-ChildItem -Recurse | Unblock-File
    .\Build-SimpleOSD.ps1 -UsbDrive E:          # E: = your stick. Type YES to confirm.

No `-UsbDrive` builds only `SimpleOSD.iso` (for testing in a VM; attach a second virtual disk
labelled `SIMPLEOSD` so it has somewhere to keep downloads).

The stick gets two partitions:

| Partition | Format | Holds |
|---|---|---|
| SOSDBOOT | FAT32 | WinPE |
| SIMPLEOSD | NTFS | `\SimpleOSD\config.json`, `unattend.xml`, `Scripts\`, `Cache\` (images + drivers), `Logs\` |

Edit `config.json`, `unattend.xml` or `Scripts\*.ps1` on the SIMPLEOSD partition any time, no rebuild needed.
To push changed files from this folder to an existing stick without losing the cache:
`.\Build-SimpleOSD.ps1 -UsbDrive E: -UpdateOnly`

### Network drivers for WinPE (important)
If a device can't get online in WinPE, it needs its WinPE driver pack. Download the Dell, HP or Lenovo
**WinPE driver pack** (or a USB-C/dock ethernet driver), unzip it into `.\WinPE-Drivers`, and rebuild.

## Build an ISO instead (no USB)

    .\Build-SimpleOSD-ISO.ps1                                    # small ISO: boots to the menu only
    .\Build-SimpleOSD-ISO.ps1 -CachePath C:\OSDCache\SimpleOSD   # offline ISO with Windows + drivers inside

An ISO is read-only, so it **cannot download** while running. Anything you want must be bundled at build time.
Fill a cache folder on any PC first (once per model; Windows is only downloaded once):

    .\WinPE\Deploy.ps1 -PrepareOnly -DataRoot C:\OSDCache\SimpleOSD -OSVersion 25H2 -Language en-gb -Brand Dell -Model 7450
    .\WinPE\Deploy.ps1 -PrepareOnly -DataRoot C:\OSDCache\SimpleOSD -OSVersion 25H2 -Language en-gb -Brand HP -Model "EliteBook 840"

The ISO size is about 5 GB for Windows plus the driver packs. It is a UDF ISO (files over 4 GB are fine) and boots
on UEFI and legacy BIOS. For a hands-off ISO add `-ConfigPath .\Samples\config.auto-dell-7450.json`.
Things not bundled show as `[not on this ISO]` in the GUI. Good for VMs, PXE/WDS/MDT and DVDs; for daily field work
the USB stick is better because it can download and remember.

## Using it

**GUI mode (default).** Boot from the stick. Choose Windows version, edition and language; drivers default to
"auto-detect from this device" (or pick a brand and model by hand); choose the disk; press **Install**.
Each choice shows `[on USB]` (no download needed) or `[download]`. Nothing already on the stick is downloaded twice.

**Auto mode, no GUI choices.** WinPE can't take command-line switches at boot, so set them in
`\SimpleOSD\config.json` on the stick (see `Samples\config.auto-dell-7450.json`):

    "Mode": "Auto", "ShowProgress": false,
    "OSVersion": "25H2", "Brand": "Dell", "Model": "7450"

- `ShowProgress: true` keeps a progress window; `false` is console only.
- A countdown (`AutoCountdownSeconds`) lets you cancel before the disk is wiped.
- Leave `Brand` and `Model` blank and it detects them from the hardware.

The same names work as real parameters, from the WinPE command prompt:

    powershell -ExecutionPolicy Bypass -File X:\SimpleOSD\Deploy.ps1 -Mode Auto -OSVersion 25H2 -Brand Dell -Model 7450 -NoProgress

**Fill the cache from your own PC** (so field installs need no internet at all):

    .\WinPE\Deploy.ps1 -PrepareOnly -DataRoot E:\SimpleOSD -OSVersion 25H2 -Language en-gb -Brand Dell -Model 7450

Run it again with other models; they all land in `Cache`.

## Fully automatic, with the splash screen

Edit `config.json` on the stick (`E:\SimpleOSD\config.json`, the SIMPLEOSD partition). No rebuild needed:

    "Mode": "Auto",
    "ShowProgress": true,          <- true = full-screen splash, false = console only
    "AutoCountdownSeconds": 10,    <- ESC cancels; 0 = start immediately (no safety net)
    "OSVersion": "25H2", "Edition": "Pro", "Language": "en-gb",
    "Brand": "", "Model": "",      <- blank = detect from the device (or set "Dell" / "7450")
    "TargetDisk": "Auto",
    "ComputerName": "PC-%SERIAL%",
    "RebootWhenDone": true,
    "AfterInstall": "Reboot",      <- or "Shutdown" (then you pull the stick, no loop risk)
    "LoopGuardHours": 12

Plug in, boot, walk away. The splash shows a seven-step checklist, a progress bar and the device details.
ESC during the countdown opens the normal menu. If something fails it stays on screen with **Try again**,
**Open menu** and **Command prompt**.

**Reboot-loop guard.** If the stick is still plugged in after the reboot, an unattended stick would wipe the device
again. SimpleOSD leaves a marker in the new Windows install; if it finds one younger than `LoopGuardHours`
it refuses, says so on screen, and offers Restart / Shut down / **Reinstall anyway**. Set `LoopGuardHours` to 0 to
turn this off (not recommended). Setting the USB lower in the boot order, or `"AfterInstall": "Shutdown"`, also avoids it.

Quickest way to switch a stick to unattended (replaces the stick's config.json with the ready-made automatic one):

    .\Build-SimpleOSD.ps1 -UsbDrive E: -UpdateOnly -ConfigPath .\Samples\config.auto.json

`-UpdateOnly` on its own pushes new scripts but KEEPS the config.json already on the stick. The build prints
`Stick config Mode = Auto` at the end so you can see what the stick will do; each run's log
(`\SimpleOSD\Logs`) also has a `Settings:` line showing the Mode it actually used.
If you edit config.json by hand, check it did not save as `config.json.txt` (turn on file extensions in Explorer)
and that it is valid JSON (quotes and commas).

## How it works
1. Finds the stick (volume label `SIMPLEOSD`), reads `config.json`.
2. Windows: checks `Cache` first; otherwise reads Microsoft's products catalogue, downloads the ESD for the
   chosen version, language and edition (resumable, SHA1-checked).
3. Drivers: matches the device (or typed brand/model) in the Dell, HP or Lenovo catalogue, downloads the
   Windows 11 driver pack, unpacks it to `Cache\Drivers`. Other brands fall back to Windows Update.
4. Wipes the target disk (never a USB disk, never the SimpleOSD stick), GPT/UEFI layout, applies the image
   with DISM, writes boot files, injects drivers, applies `unattend.xml` and `SetupComplete.cmd`, reboots.
5. A log per device is saved in `\SimpleOSD\Logs` and copied to `C:\Windows\Logs\SimpleOSD`.

## Adding other Windows versions
`config.json` > `Catalogs.Windows` maps a version name to a Microsoft `products.xml` / `products.cab` URL.
Only **25H2** is included. Add another (for example `"26H2": "<url>"`) and it appears in the GUI dropdown.

## Known limits (please read)
- UEFI only. No Wi-Fi in WinPE. Windows 11 x64 only.
- Not yet tested on real hardware by the author: do a first run on a spare device.
- Product keys: devices with a firmware key activate by themselves; otherwise add `<ProductKey>` to `unattend.xml`.
- Microsoft, Dell, HP and Lenovo change their catalogues now and then. If a lookup stops matching, the log in
  `\SimpleOSD\Logs` says which step failed.
