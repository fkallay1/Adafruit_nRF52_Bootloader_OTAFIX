# Kill any leftover DFU client that is still holding the target's COM port.
#
# adafruit-nrfutil is launched through a shim, so an aborted transfer can leave an
# orphaned python process with the port open. Every later test then fails with
# "Access is denied" / "Target is not in DFU mode", which is easy to misread as a
# bootloader bug. Run this between tests.
$pat = 'adafruit-nrfutil|dfu_serial\.py'
$procs = Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match $pat }
if (-not $procs) { Write-Output "no DFU client processes running"; exit 0 }
foreach ($p in $procs) {
  try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; Write-Output "killed $($p.ProcessId) $($p.Name)" }
  catch { Write-Output "could not kill $($p.ProcessId) $($p.Name)" }
}
Start-Sleep -Milliseconds 800
$left = Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match $pat }
Write-Output ("remaining: " + $(if ($left) { ($left | Measure-Object).Count } else { 0 }))
