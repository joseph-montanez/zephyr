# Windows installers (Inno Setup)

Two per-architecture installers are built in CI from the staged portable
payload (`Zephyr.exe`, DLLs, `.dxil` shaders, `Fonts`, `Plot Styles`,
`Patterns`, `lisp`, `Tools/mcp-bridge.py`):

- `zephyr-x64.iss` → `Zephyr-Setup-Windows-x64.exe`
  (`ArchitecturesAllowed=x64compatible`, installs on x64 Windows and
  Arm64 Windows 11 via emulation)
- `zephyr-arm64.iss` → `Zephyr-Setup-Windows-arm64.exe`
  (`ArchitecturesAllowed=arm64`, native Snapdragon / Arm64 only)

Both share one `AppId`, install to `{autopf}\Zephyr`, and ship unsigned
(SmartScreen will warn until signing is added).

## Local build

Install [Inno Setup 6](https://jrsoftware.org/isinfo.php), stage a payload
dir (same layout as CI's `pkg-<arch>`), then:

```powershell
ISCC "/DMyAppVersion=1.0.0" "/DMySrcDir=C:\dev\pkg-x64" packaging\windows\zephyr-x64.iss
ISCC "/DMyAppVersion=1.0.0" "/DMySrcDir=C:\dev\pkg-arm64" packaging\windows\zephyr-arm64.iss
```

CI instead passes the `RUNNER_TEMP\pkg-<arch>` stage dir, derives
`MyAppVersion` from the tag (`v` stripped) or `0.0.<run_number>` for
nightly, and uploads both the zip and the setup exe.

## Exe icon stamping

`build-windows.yml` step 9a stamps the app icon + version strings into
`Zephyr.exe` with rcedit. rcedit v2.0.0 corrupts lld-link executables
(SwiftPM links debug builds with `-debug:dwarf`, which puts the COFF
symbol table after the last section): it shifts `PointerToSymbolTable`
but drops the data, and `dumpbin` then fails with
`LNK1106: invalid file or disk full: cannot seek`. Step 9a therefore
stashes the symbol table with `restore_pe_symbols.py` before stamping
and restores it after. The loader, Inno Setup, and version-info readers
are unaffected either way; the restore just keeps PE tools happy.
