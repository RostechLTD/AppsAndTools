# SimpleOSD repository

Used by the **SimpleOSD Creator** app (Start Menu > SimpleOSD Creator > Source > Check for updates).

- `manifest.json` - required; `"name": "SimpleOSD"` and a `version`.
- `engine/`       - the SimpleOSD scripts (Build-SimpleOSD.ps1, Build-SimpleOSD-ISO.ps1, config.json, WinPE/, Samples/). When this folder is complete it replaces the engine bundled with the installer.
- `presets/*.json` - wizard presets: `{ name, description, settings{...}, preload{ models["Brand;Model"], windows } }`.

Windows images and driver packs are NOT stored here; they download from Microsoft, Dell, HP and Lenovo.
Do not commit secrets: this repository is public.
