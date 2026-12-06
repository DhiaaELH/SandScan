# The SandScan pitch: 3D slides on the sim beach (sim/beach_sim/mission). No AI server or internet needed:
# the flights replay detections recorded from our real models.
#   powershell -ExecutionPolicy Bypass -File presentation.ps1            (full screen)
#   powershell -ExecutionPolicy Bypass -File presentation.ps1 -Window    (in a window)
#   powershell -ExecutionPolicy Bypass -File presentation.ps1 -Slide 9   (start at slide 9 and stay there)
# Keys: Space / Right / click = next, Left = back, R = replay the slide, 1-9 and 0 = jump, F = full screen,
# Shift+Esc = quit. The first start after a "git pull" with new models imports them (about 1 minute).
param([switch]$Window, [int]$Slide = 0)
$root = $PSScriptRoot
$godot = (Get-Command godot -ErrorAction SilentlyContinue).Source
if (-not $godot) {
  $godot = @("$env:USERPROFILE\Godot\godot.exe", (Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\godot.exe")) |
    Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $godot) { Write-Host "Godot 4 not found: install it, or put godot.exe on the PATH." -ForegroundColor Red; exit 1 }
if (-not (Test-Path "$root\sim\beach_sim\.godot\imported")) {
  Write-Host "First start: importing the 3D models, fonts and sounds (about 1 minute)..."
  Start-Process -FilePath $godot -ArgumentList @("--headless", "--path", "`"$root\sim\beach_sim`"", "--import") -Wait -WindowStyle Hidden
}
$a = @("--path", "`"$root\sim\beach_sim`"", "res://mission/mission.tscn", "--")
if (-not $Window) { $a += "--fullscreen" }
if ($Slide -gt 0) { $a += @("--only", "$Slide") }
Start-Process -FilePath $godot -ArgumentList $a
