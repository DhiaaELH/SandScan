# Live showcase of the ESP32 DevKit V1: opens a page in the browser that sends the test pictures to the real
# board over USB and shows what the chip answers, with its speed and scores.
#   powershell -ExecutionPolicy Bypass -File chip_showcase.ps1              (finds the board)
#   powershell -ExecutionPolicy Bypass -File chip_showcase.ps1 -Port COM3
# Close this window (or Ctrl+C) to stop. See docs/TECHNICAL.md, "Tested on a real ESP32 DevKit V1".
param([string]$Port = "")
$root = $PSScriptRoot
$args2 = @("$root\scripts\chip_showcase.py")
if ($Port) { $args2 += @("--port", $Port) }
& "$root\.venv\Scripts\python.exe" @args2
