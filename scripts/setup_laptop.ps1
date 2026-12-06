# Quick setup on a new Windows PC for running and testing the finished models (no training).
# Needs: uv (installed automatically if missing) and the dataset extracted into the repo folder:
#   TUN-MED-MAR-UAV-LITTER\base non augmentée\base1\{train,valid,test}
# Run from the repo folder:   powershell -ExecutionPolicy Bypass -File scripts\setup_laptop.ps1
# (or right-click > Run with PowerShell). Safe to run again: it reuses what is already done.
# Add -Gpu to install the CUDA 12.6 PyTorch build instead, for older NVIDIA cards such as a GTX 1050
# (not tested on one; the CPU build runs every option, just slower for the YOLO models).
param([switch]$Gpu)
$ErrorActionPreference = "Continue"     # programs like uv print progress on stderr; we check exit codes instead
Set-Location (Split-Path $PSScriptRoot)
$log = Join-Path (Get-Location) "setup_laptop.log"

function Stop-Setup($msg) {
    Write-Host ""
    Write-Host "SETUP STOPPED: $msg" -ForegroundColor Red
    Write-Host "Details: $log" -ForegroundColor Red
    Read-Host "Press Enter to close"
    exit 1
}

# run a program, keep its messages in setup_laptop.log, stop with the last lines if it fails
function Invoke-Step($what, $exe, [string[]]$arguments) {
    "`r`n===== $what : $exe $($arguments -join ' ')" | Out-File -Append -Encoding utf8 $log
    $out = & $exe @arguments 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    $out | Out-File -Append -Encoding utf8 $log
    if ($code -ne 0) {
        Write-Host ($out | Select-Object -Last 15 | Out-String)
        Stop-Setup "$what failed (exit code $code)."
    }
}

"setup started $(Get-Date)" | Out-File -Encoding utf8 $log

# 0. dataset present? (wildcard instead of the accented folder name: Windows PowerShell 5.1 misreads accents)
$src = Get-ChildItem -Directory "TUN-MED-MAR-UAV-LITTER" -Filter "base non augment*" -ErrorAction SilentlyContinue |
       Select-Object -First 1
if (-not $src -or -not (Test-Path (Join-Path $src.FullName "base1\test\images"))) {
    Stop-Setup ("Dataset not found. Extract TUN-MED-MAR-UAV-LITTER.rar (7-Zip) into $(Get-Location) so that " +
                "this folder exists: TUN-MED-MAR-UAV-LITTER\base non augmentee\base1\test\images")
}

# 0b. uv (installs Python and the packages); install it if missing
$uv = Get-Command uv -ErrorAction SilentlyContinue
if (-not $uv) {
    foreach ($p in @("$env:USERPROFILE\.local\bin\uv.exe", "$env:USERPROFILE\.cargo\bin\uv.exe",
                     "$env:LOCALAPPDATA\Microsoft\WinGet\Links\uv.exe")) {
        if (Test-Path $p) { $uv = Get-Item $p; break }
    }
}
if (-not $uv) {
    Write-Host "0/3 uv not found: installing it (needs internet)"
    try {
        powershell -NoProfile -ExecutionPolicy Bypass -Command "irm https://astral.sh/uv/install.ps1 | iex" *>> $log
    } catch { }
    $p = "$env:USERPROFILE\.local\bin\uv.exe"
    if (Test-Path $p) { $uv = Get-Item $p }
    if (-not $uv) {
        Stop-Setup ("Could not install uv. Install it by hand (open PowerShell and run: winget install astral-sh.uv), " +
                    "close and reopen PowerShell, then run this script again.")
    }
}
$uvExe = if ($uv.Source) { $uv.Source } else { $uv.FullName }

$index = if ($Gpu) { "https://download.pytorch.org/whl/cu126" } else { "https://download.pytorch.org/whl/cpu" }
$py = ".venv\Scripts\python.exe"
Write-Host "1/3 Python environment ($index) - a few minutes the first time"
Invoke-Step "create .venv (Python 3.12)" $uvExe @("venv", "--python", "3.12", "--allow-existing", ".venv")
Invoke-Step "install PyTorch" $uvExe @("pip", "install", "--python", $py, "torch==2.11.0", "torchvision==0.26.0",
                                      "--index-url", $index)
Invoke-Step "install the other packages" $uvExe @("pip", "install", "--python", $py, "-r", "requirements-laptop.txt")

Write-Host "2/3 Splits + simulation pictures (same files as ours: fixed random seeds) - about a minute"
Invoke-Step "build the splits" $py @("scripts\make_honest_split.py")
Invoke-Step "build the simulation pictures" $py @("scripts\make_sim_assets.py", "test")
Invoke-Step "build the clean-sand pictures" $py @("scripts\make_sim_ground.py", "test")
Write-Host ("   honest split: train {0} / valid {1} / test {2} pictures (expected 2537 / 547 / 368)" -f `
    (Get-ChildItem data\honest\train\images).Count, (Get-ChildItem data\honest\valid\images).Count, (Get-ChildItem data\honest\test\images).Count)
Write-Host ("   original split: train {0} / valid {1} / test {2} pictures (expected 2946 / 551 / 179)" -f `
    (Get-ChildItem data\official\train\images).Count, (Get-ChildItem data\official\valid\images).Count, (Get-ChildItem data\official\test\images).Count)
# fair beach for the GREENATHON final model (card 7, live_cards.ps1 -Beach jury), from the augmented folder
if (Get-ChildItem -Directory "TUN-MED-MAR-UAV-LITTER" -Filter "base augment*" -ErrorAction SilentlyContinue) {
    Invoke-Step "build the jury beach" $py @("scripts\make_jury_beach.py")
    Write-Host "   jury beach: data\sim_assets_jury (expected: 493 of 493 pictures)"
} else {
    Write-Host "   jury beach skipped: the 'base augmentee' folder of the dataset is missing (card 7 then uses the normal beach)" -ForegroundColor Yellow
}

Write-Host "3/3 Quick check (Pi Zero YOLO, about a minute)"
Invoke-Step "quick check" $py @("scripts\test_bench.py", "--option", "P1")
Get-Content $log -Tail 3 | Where-Object { $_ -match "^\| P1" } | ForEach-Object { Write-Host "   $_" }
Write-Host "Ready. Expected P1: finds 83.8, names 75.2 (on a CPU: +-0.1). All options: .venv\Scripts\python scripts\test_bench.py --list" -ForegroundColor Green
Read-Host "Press Enter to close"
