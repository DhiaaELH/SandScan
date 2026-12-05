# Quick setup on a new Windows PC for running and testing the finished models (no training).
# Needs: uv (winget install astral-sh.uv) and the dataset extracted into the repo folder:
#   TUN-MED-MAR-UAV-LITTER\base non augmentée\base1\{train,valid,test}
# Run from the repo folder:   powershell -ExecutionPolicy Bypass -File scripts\setup_laptop.ps1
# Add -Gpu to install the CUDA 12.6 PyTorch build instead, for older NVIDIA cards such as a GTX 1050
# (not tested on one; the CPU build runs every option, just slower for the YOLO models).
param([switch]$Gpu)
$ErrorActionPreference = "Stop"
Set-Location (Split-Path $PSScriptRoot)

# wildcard instead of the accented folder name (Windows PowerShell 5.1 misreads accents in scripts)
$src = Get-ChildItem -Directory "TUN-MED-MAR-UAV-LITTER" -Filter "base non augment*" -ErrorAction SilentlyContinue
if (-not $src -or -not (Test-Path (Join-Path $src.FullName "base1\test\images"))) {
    Write-Host "Dataset not found. Extract TUN-MED-MAR-UAV-LITTER.rar (7-Zip) into this folder first." -ForegroundColor Red
    exit 1
}

$index = if ($Gpu) { "https://download.pytorch.org/whl/cu126" } else { "https://download.pytorch.org/whl/cpu" }
Write-Host "1/3 Python environment ($index)"
uv venv --python 3.12 .venv
uv pip install --python .venv\Scripts\python.exe torch==2.11.0 torchvision==0.26.0 --index-url $index
uv pip install --python .venv\Scripts\python.exe -r requirements-laptop.txt

Write-Host "2/3 Honest split + clean-sand pictures (same files as ours: fixed random seeds)"
foreach ($step in @("make_honest_split.py", "make_sim_assets.py test", "make_sim_ground.py test")) {
    $a = $step.Split(" ")
    .venv\Scripts\python "scripts\$($a[0])" $a[1..9] | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-Host "Failed: $step" -ForegroundColor Red; exit 1 }
}
Write-Host ("   train {0} / valid {1} / test {2} pictures (expected 2537 / 547 / 368)" -f `
    (Get-ChildItem data\honest\train\images).Count, (Get-ChildItem data\honest\valid\images).Count, (Get-ChildItem data\honest\test\images).Count)

Write-Host "3/3 Quick check (Pi Zero YOLO, about a minute)"
.venv\Scripts\python scripts\test_bench.py --option P1
Write-Host "Ready. Expected P1: finds 83.8, names 75.2 (on a CPU: +-0.1). All options: .venv\Scripts\python scripts\test_bench.py --list" -ForegroundColor Green
