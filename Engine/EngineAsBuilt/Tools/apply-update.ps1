# Standalone portable apply helper for Zephyr auto-update.
# The app generates this file at update time (see UpdateLauncher.swift);
# this committed copy is the canonical template for documentation and tests.
#
# Usage: powershell -NoProfile -ExecutionPolicy Bypass -File apply-update.ps1 `
#   -Zip <downloaded.zip> -Dest <install-dir> -WaitPid <pid>
[CmdletBinding()]
param(
  [Parameter(Mandatory)][string]$Zip,
  [Parameter(Mandatory)][string]$Dest,
  [Parameter(Mandatory)][int]$WaitPid
)
$ErrorActionPreference = "Continue"

# Wait for the old app to fully exit (all instances).
while ($true) {
  $still = Get-Process -Id $WaitPid -ErrorAction SilentlyContinue
  if (-not $still) { break }
  Start-Sleep -Milliseconds 200
}
Start-Sleep -Milliseconds 500

$backup = "$Dest.backup"
try {
  if (Test-Path $backup) { Remove-Item $backup -Recurse -Force }
  Copy-Item $Dest $backup -Recurse -Force
  $stage = "$env:TEMP\zephyr-update-stage"
  if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
  New-Item -ItemType Directory -Force -Path $stage | Out-Null
  Expand-Archive -Path $Zip -DestinationPath $stage -Force
  Copy-Item "$stage\*" $Dest -Recurse -Force
  Remove-Item $stage -Recurse -Force
  Start-Process "$Dest\Zephyr.exe" -WorkingDirectory $Dest
  exit 0
} catch {
  Write-Host "Update failed: $($_.Exception.Message)"
  try {
    if (Test-Path $backup) {
      Remove-Item $Dest -Recurse -Force
      Copy-Item $backup $Dest -Recurse -Force
    }
  } catch {}
  Start-Process "$Dest\Zephyr.exe" -WorkingDirectory $Dest
  exit 1
}
