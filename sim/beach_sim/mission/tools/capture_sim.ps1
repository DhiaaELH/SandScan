# Records the simulator stills for the presentation (needs the user's desktop session and the brain server).
$root = (Resolve-Path "$PSScriptRoot\..\..\..\..").Path   # the repository folder (this file is in sim\beach_sim\mission\tools)
$sim = "$root\sim\beach_sim"
$log = "$sim\mission\simcap_log"
New-Item -ItemType Directory -Force $log | Out-Null
$godot = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\godot.exe"
$env:PYTHONUNBUFFERED = "1"
$srv = Start-Process -FilePath "$root\.venv\Scripts\python.exe" -WorkingDirectory $root -PassThru -WindowStyle Hidden `
  -RedirectStandardOutput "$log\brain.log" -RedirectStandardError "$log\brain.err" `
  -ArgumentList @("scripts\brain_server.py", "--port", "5556", "--brains", "`"P1=opt:P1`"")
$t0 = Get-Date
while (-not (Get-NetTCPConnection -LocalPort 5556 -State Listen -ErrorAction SilentlyContinue)) {
  if ($srv.HasExited -or ((Get-Date) - $t0).TotalSeconds -gt 240) { break }
  Start-Sleep -Milliseconds 500
}
Start-Process -FilePath $godot -Wait -RedirectStandardOutput "$log\godot.log" -RedirectStandardError "$log\godot.err" `
  -ArgumentList @("--path", "`"$sim`"", "--resolution", "1280x720", "-s", "res://mission/tools/capture_sim.gd", "--", "--brain", "1", "--port", "5556") | Out-Null
taskkill /PID $srv.Id /T /F | Out-Null
Get-NetTCPConnection -LocalPort 5556 -State Listen -ErrorAction SilentlyContinue | % { Stop-Process -Id $_.OwningProcess -Force -ErrorAction SilentlyContinue }
"done" | Out-File "$log\DONE"
