# Observation cheat-sheet from the test plan, in one command.
#   pwsh -File fkclaude/scripts/observe.ps1              # USB view only
#   pwsh -File fkclaude/scripts/observe.ps1 -Ble         # also scan for the BLE DFU advert
param(
  [string]$Vid = 'VID_239A',
  [switch]$Ble,
  [double]$BleTimeout = 8,
  [string]$BleName = 'PROM_DFU'
)

Write-Output "=== USB CDC ports ($Vid) ==="
$ports = Get-CimInstance Win32_SerialPort | Where-Object { $_.PNPDeviceID -like "*$Vid*" }
if ($ports) { $ports | Select-Object DeviceID, Description, PNPDeviceID | Format-Table -AutoSize }
else { Write-Output "  (none - no USB CDC device)" }

Write-Output "=== UF2 mass-storage volume (=> bootloader USB DFU, non serial-only) ==="
$vols = Get-Volume | Where-Object { $_.FileSystemLabel -match 'PROMICRO|NRF52BOOT|XIAO|BOOT' }
if ($vols) { $vols | Select-Object DriveLetter, FileSystemLabel, Size | Format-Table -AutoSize }
else { Write-Output "  (none)" }

if ($Ble) {
  Write-Output "=== BLE DFU advertisement ==="
  $py = 'd:/FkDev/FkProj/VSC/ZephCore/.venv/Scripts/python.exe'
  & $py "$PSScriptRoot/ble_scan.py" --name $BleName --timeout $BleTimeout
}
