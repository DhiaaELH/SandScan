# Fly the drone in the 3D beach simulation and compare the 4 cards live.
#   Right-click -> "Run with PowerShell"   (or:  powershell -ExecutionPolicy Bypass -File live_cards.ps1)
# Keys in the simulation:  1-5 switch card | W A S D move | R / F up / down | Q / E turn | Shift faster
#                          P autopilot survey | + / - autopilot speed | N new litter | M show real litter
#                          TAB big camera view | H help | Esc quit
# Each card answers at its ESTIMATED real speed (from runs/benchmark/boards.json); the accuracy is real
# (the chip cards use the int8 model = exactly what the chip computes).
$root = $PSScriptRoot
$brains = @(
  "DevKit=fomo-int8:runs/fomo/devkit_mnv4s050_96_stem16_kd@devkit",
  "ESP32-CAM=fomo-int8:runs/fomo/devkit_mnv4s050_96_stem16_kd@cam",
  "ESP32-S3=fomo-int8:runs/fomo/cam_mnv4s_96_kd@s3",
  "PiZero=yolo:runs/yolo/honest_yolo26n-seg_320_cp/weights/best.pt@pi",
  "Laptop-GPU=yolo:runs/yolo/honest_yolo26s-seg_640_cp/weights/best.pt"
) -join ";"
$server = Start-Process -FilePath "$root\.venv\Scripts\python.exe" -WorkingDirectory $root -PassThru `
  -ArgumentList @("scripts\brain_server.py", "--brains", "`"$brains`"")
Write-Host "Loading the 5 brains (about 20 s)..."
Start-Sleep -Seconds 20
& godot --path "$root\sim\beach_sim"
Stop-Process -Id $server.Id -ErrorAction SilentlyContinue
