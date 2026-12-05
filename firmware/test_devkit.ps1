# Flash and test the three ESP32 DevKit V1 programs on a REAL board, one after the other.
#   powershell -ExecutionPolicy Bypass -File firmware\test_devkit.ps1            (finds the board's COM port)
#   powershell -ExecutionPolicy Bypass -File firmware\test_devkit.ps1 -Port COM5
# Needs firmware\prebuilt\*.bin (see PREBUILT_FOR_LAPTOP.md) and esptool in .venv.
# For each program: flash -> record the chip's self-test (memory, model, detections on the built-in picture)
# -> compare the chip with the PC on 25 test pictures (two-step and helper programs).
# Everything is saved in runs\devkit_real\ (one log per program + summary.txt).
param([string]$Port = "")
$ErrorActionPreference = "Continue"
$root = Split-Path $PSScriptRoot -Parent
$py = "$root\.venv\Scripts\python.exe"
$out = "$root\runs\devkit_real"
New-Item -ItemType Directory -Force $out | Out-Null

if (-not $Port) {
  $ports = @([System.IO.Ports.SerialPort]::GetPortNames())
  if ($ports.Count -eq 0) {
    Write-Host "No board found. Plug the ESP32 in with a DATA USB cable (some cables only charge)." -ForegroundColor Red
    Write-Host "If Device Manager shows an unknown device, install the CP210x or CH340 driver."
    exit 1
  }
  $Port = $ports[-1]
}
Write-Host "Board on $Port" -ForegroundColor Green
$det = "runs\fomo\devkit_mnv4s050_96_stem16_kd"
$slim = "runs\cls\devkit_mnv4s050_96_stem16_cut3_kd"
$tests = @(
  @{ n = "d1_detector"; test = @() },
  @{ n = "d2_two_step"; test = @("scripts\chip_link_test.py", "--detector", $det, "--classifier", $slim, "--serial", $Port, "--n", "25") },
  @{ n = "d3_helper";   test = @("scripts\laptop_helper.py", "--detector", $det, "--link", "img", "--serial", $Port, "--n", "25") }
)
$summary = @()
Push-Location $root
foreach ($t in $tests) {
  $log = "$out\$($t.n).log"
  Write-Host "`n=== $($t.n): flashing..." -ForegroundColor Cyan
  & $py -m esptool --chip esp32 -p $Port -b 460800 write-flash 0 "firmware\prebuilt\$($t.n).bin" 2>&1 | Out-File -Encoding utf8 "$out\$($t.n)_flash.log"
  if ($LASTEXITCODE -ne 0) {
    Write-Host "Flashing failed (see $out\$($t.n)_flash.log). Hold the BOOT button while it connects and try again." -ForegroundColor Red
    $summary += "$($t.n): FLASH FAILED"
    continue
  }
  Write-Host "=== $($t.n): chip self-test (20 s)..."
  & $py -c @"
import serial, sys, time
s = serial.Serial(); s.port, s.baudrate, s.timeout = sys.argv[1], 921600, 0.5
s.dtr = s.rts = False; s.open()
s.rts = True; time.sleep(0.1); s.reset_input_buffer(); s.rts = False    # reset the board
t = time.time(); buf = b''
while time.time() - t < 20:
    buf += s.read(4096)
open(sys.argv[2], 'wb').write(buf)
"@ $Port "$out\$($t.n)_selftest.log"
  $st = @(Get-Content "$out\$($t.n)_selftest.log" -ErrorAction SilentlyContinue)
  $st | Select-String "MODEL MEMORY|SPEED|found|named|ERR|READY" | Select-Object -First 12
  $speed = ($st | Select-String "SPEED: ([0-9.]+) ms" | Select-Object -First 1).Matches.Groups[1].Value
  $found = @($st | Select-String "^\s+found ").Count
  $ready = if ($st | Select-String "READY") { "self-test OK" } else { "NO READY (self-test did not finish)" }
  $line = "$($t.n): flashed OK, $ready, $speed ms per picture, $found litter found on the built-in test photo"
  if ($t.test.Count -gt 0) {
    Write-Host "=== $($t.n): chip vs PC on 25 test pictures..."
    & $py @($t.test) 2>&1 | Out-File -Encoding utf8 $log
    $res = Get-Content $log | Select-Object -Last 6
    $res
    $line += " | " + (($res | Where-Object { $_ -match "identical|same|match|finds|names" }) -join " / ")
  }
  $summary += $line
}
Pop-Location
$summary | Set-Content -Encoding utf8 "$out\summary.txt"
Write-Host "`n=== SUMMARY (saved in runs\devkit_real\summary.txt)" -ForegroundColor Green
$summary
