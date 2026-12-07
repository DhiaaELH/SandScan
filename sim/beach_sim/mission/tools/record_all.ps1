# Records the real flights replayed by the presentation (one per card). Needs the user's desktop session.
$root = (Resolve-Path "$PSScriptRoot\..\..\..\..").Path   # the repository folder (this file is in sim\beach_sim\mission\tools)
$sim = "$root\sim\beach_sim"
$out = "$sim\mission\recorded"
$godot = Join-Path $env:LOCALAPPDATA "Microsoft\WinGet\Links\godot.exe"
$opts = @("C3", "S3", "P1", "H1", "J1")
$brains = ($opts | % { "$_=opt:$_" }) -join ";"
$env:PYTHONUNBUFFERED = "1"
$srv = Start-Process -FilePath "$root\.venv\Scripts\python.exe" -WorkingDirectory $root -PassThru -WindowStyle Hidden `
  -RedirectStandardOutput "$out\brain.log" -RedirectStandardError "$out\brain.err" `
  -ArgumentList @("scripts\brain_server.py", "--port", "5556", "--brains", "`"$brains`"")
$t0 = Get-Date
while (-not (Get-NetTCPConnection -LocalPort 5556 -State Listen -ErrorAction SilentlyContinue)) {
  if ($srv.HasExited -or ((Get-Date) - $t0).TotalSeconds -gt 240) { break }
  Start-Sleep -Milliseconds 500
}
$start = Get-Date
for ($i = 0; $i -lt $opts.Count; $i++) {
  $o = $opts[$i]
  $secs = if ($o -in @("C3", "S3")) { "260" } else { "200" }
  Start-Process -FilePath $godot -Wait -RedirectStandardOutput "$out\$o.log" -RedirectStandardError "$out\$o.err" `
    -ArgumentList @("--path", "`"$sim`"", "-s", "res://mission/tools/record_run.gd", "--", "--demo", "--seconds", $secs,
      "--brain", "$($i + 1)", "--port", "5556", "--option", $o, "--out", "`"$out\$o.json`"") | Out-Null
}
taskkill /PID $srv.Id /T /F | Out-Null
Get-NetTCPConnection -LocalPort 5556 -State Listen -ErrorAction SilentlyContinue | % { Stop-Process -Id $_.OwningProcess -Force -ErrorAction SilentlyContinue }
# the sim's demo mode leaves screenshots and survey reports: remove only the ones made by these runs
Get-ChildItem "$root\runs\sim\shots\*.png" -ErrorAction SilentlyContinue | ? { $_.LastWriteTime -ge $start } | Remove-Item -Force
Get-ChildItem "$root\runs\sim\survey_*.json" -ErrorAction SilentlyContinue | ? { $_.LastWriteTime -ge $start } | Move-Item -Destination $out -Force
if ((Test-Path "$root\runs\sim\shots") -and -not (Get-ChildItem "$root\runs\sim\shots")) { Remove-Item "$root\runs\sim\shots" }
"done" | Out-File "$out\DONE"
