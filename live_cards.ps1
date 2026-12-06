# Fly the drone in the 3D beach simulation and compare the cards live.
#   Right-click -> "Run with PowerShell"   (or:  powershell -ExecutionPolicy Bypass -File live_cards.ps1)
# Keys in the simulation:  1-6 switch card | O next option of that card (same beach, fresh score)
#                          W A S D move | R / F up / down | Q / E turn | Shift faster
#                          P autopilot on/off (any flying key also stops it) | + / - autopilot speed
#                          N new litter | M show real litter | TAB big camera view | H help | Esc quit
# Each card answers at its ESTIMATED real speed (from runs/benchmark/boards.json); the accuracy is real
# (the chip cards use the int8 model = exactly what the chip computes).
# -Beach jury: a beach made of the GREENATHON test pictures the final model never saw (the fair beach for the
#   final model, key 7). Build it once: .venv\Scripts\python scripts\make_jury_beach.py
#   Default beach: our own test pictures (the fair beach for the earlier cards).
param([string]$Beach = "")
$root = $PSScriptRoot
# Every option of docs/TESTING_OPTIONS.md (same models, settings and chip-exact maths as test_bench.py).
# Keys 1-6 = card (DevKit, CAM, S3, Pi Zero, laptop, Jetson), O = next option of that card.
# Each card opens on its recommended option (README): DevKit/CAM two-step, S3 two-step, Pi YOLO nano.
$options = "D2 D3 D1 C3 C4 C1 C2 S3 S5 S1 S2 S4 P1 P2 L1 J1 H1 O1".Split(" ")
$brains = ($options | ForEach-Object { "$_=opt:$_" }) -join ";"
# Challenge models (GREENATHON Coastal-FoundationSeg, challenge/kaggle/opus.py): every YOLO model found in
# runs\challenge\<name>\weights\best.pt (or runs\challenge\<name>.pt) becomes one more card (keys 7, 8, 9).
$challenge = @(Get-ChildItem "$root\runs\challenge" -Recurse -Filter "*.pt" -ErrorAction SilentlyContinue |
  Where-Object { $_.Name -eq "best.pt" -or $_.Directory.Name -eq "challenge" } | Select-Object -First 3)
foreach ($pt in $challenge) {
  $name = if ($pt.Name -eq "best.pt") { $pt.Directory.Parent.Name } else { $pt.BaseName }
  $brains += ";$name=yolo:$($pt.FullName)"
  Write-Host "Challenge model added as a card: $name ($($pt.FullName))"
}

function Test-Brain { [bool](Get-NetTCPConnection -LocalPort 5555 -State Listen -ErrorAction SilentlyContinue) }

function Stop-WithError($msg) {
  Write-Host $msg -ForegroundColor Red
  Read-Host "Press Enter to close"
  exit 1
}

# an AI helper left over from an earlier run may hold old code or settings: always start a fresh one
foreach ($c in @(Get-NetTCPConnection -LocalPort 5555 -State Listen -ErrorAction SilentlyContinue)) {
  $owner = Get-CimInstance Win32_Process -Filter "ProcessId=$($c.OwningProcess)"
  if (-not $owner -or $owner.CommandLine -notmatch "brain_server\.py") { continue }
  Write-Host "Stopping the AI helper left over from an earlier run..."
  $parent = Get-CimInstance Win32_Process -Filter "ProcessId=$($owner.ParentProcessId)"
  if ($parent -and $parent.Name -eq "python.exe") {
    taskkill /PID $parent.ProcessId /T /F | Out-Null      # the .venv launcher and its real Python
  } else {
    taskkill /PID $owner.ProcessId /T /F | Out-Null
  }
  Start-Sleep -Seconds 1
}

$server = $null
if (Test-Brain) {
  Stop-WithError "Port 5555 is still in use by another program; close it and try again."
} else {
  $logDir = Join-Path $root "runs\sim"
  New-Item -ItemType Directory -Force $logDir | Out-Null
  $log = Join-Path $logDir "brain_server.log"
  $env:PYTHONUNBUFFERED = "1"
  $env:SANDSCAN_BEACH = if ($Beach) { $Beach } else { "default" }
  # hidden window, so it cannot be closed by accident; everything it prints goes to the log
  $server = Start-Process -FilePath "$root\.venv\Scripts\python.exe" -WorkingDirectory $root -PassThru `
    -WindowStyle Hidden -RedirectStandardOutput $log -RedirectStandardError "$log.err" `
    -ArgumentList @("scripts\brain_server.py", "--brains", "`"$brains`"")
  Write-Host "Loading the AI models (usually 10-30 s)..."
  $t0 = Get-Date
  while (-not (Test-Brain)) {
    if ($server.HasExited) {
      Get-Content $log, "$log.err" -Tail 25 -ErrorAction SilentlyContinue
      Stop-WithError "The AI helper stopped while loading (messages above, full log: runs\sim\brain_server.log)."
    }
    if (((Get-Date) - $t0).TotalSeconds -gt 180) {
      Stop-Process -Id $server.Id -Force -ErrorAction SilentlyContinue
      Stop-WithError "The AI helper did not start within 3 minutes (see runs\sim\brain_server.log)."
    }
    Start-Sleep -Milliseconds 500
  }
  Get-Content $log | Where-Object { $_ -match '^\[' }
}

Write-Host "AI helper ready. Opening the simulation..." -ForegroundColor Green
# Godot is a window program: PowerShell would not wait for it with "& godot", and the AI helper would be
# stopped right away. So start it and wait explicitly until its window is closed.
$gargs = @("--path", "`"$root\sim\beach_sim`"")
if ($Beach) {
  if (-not (Test-Path "$root\data\sim_assets_$Beach\test\beach\beach.json")) {
    if ($server) { taskkill /PID $server.Id /T /F | Out-Null }
    Stop-WithError "No beach data\sim_assets_$Beach yet: build it first with .venv\Scripts\python scripts\make_jury_beach.py"
  }
  $gargs += @("--", "--beach", $Beach)
}
$godot = Start-Process -FilePath "godot" -ArgumentList $gargs -PassThru
$godot.WaitForExit()
# /T also stops the real Python process that the .venv launcher starts
if ($server) { taskkill /PID $server.Id /T /F | Out-Null }
