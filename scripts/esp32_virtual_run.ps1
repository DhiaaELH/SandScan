# Virtual lab for the ESP32 boards: build the firmware, run it in Espressif's QEMU emulator,
# print the chip's own report (free memory, model memory, test picture result).
#
# Usage (from any PowerShell):
#   powershell -ExecutionPolicy Bypass -File scripts\esp32_virtual_run.ps1                 # ESP32 DevKit V1
#   powershell -ExecutionPolicy Bypass -File scripts\esp32_virtual_run.ps1 -Psram          # ESP32-CAM (4 MB PSRAM)
#   powershell -ExecutionPolicy Bypass -File scripts\esp32_virtual_run.ps1 -Target esp32s3 # ESP32-S3
#   ... -Tcp 5556   keep the emulated chip running with its serial port on TCP 5556 (PC link: brain_server.py
#                   "tcp:127.0.0.1:5556", or scripts/chip_link_test.py); stop it with Task Manager / Stop-Process
# Speed numbers printed inside the emulator are NOT real (the emulator is not cycle-accurate).
param(
    [string]$Target = "esp32",
    [switch]$Psram,
    [switch]$NoEspNn,   # use plain reference math instead of the ESP-NN tuned kernels (for checking correctness)
    [int]$Seconds = 120,
    [int]$Tcp = 0,      # >0: serial port on this TCP port, emulator keeps running
    [string]$Project = "$PSScriptRoot\..\firmware\litter_fomo"
)
$ErrorActionPreference = "Continue"
Remove-Item Env:MSYSTEM -ErrorAction SilentlyContinue   # idf.py refuses to run when started from Git Bash
. 'C:\Espressif\tools\Microsoft.v6.1.1.PowerShell_profile.ps1' *> $null
$Project = (Resolve-Path $Project).Path
Set-Location $Project

# board-specific build settings
$extra = "$Project\sdkconfig.board"
if ($Psram) {
    # (real S3 camera boards often use octal PSRAM, but the emulator only boots with quad mode; memory size is the same)
    "CONFIG_SPIRAM=y`nCONFIG_SPIRAM_USE_MALLOC=y`nCONFIG_SPIRAM_MALLOC_ALWAYSINTERNAL=4096" | Out-File -Encoding ascii $extra
} else { "" | Out-File -Encoding ascii $extra }
if ($NoEspNn) { "CONFIG_ESP_TFLITE_MICRO_USE_ESP_NN=n" | Out-File -Encoding ascii -Append $extra }
$build = "build_$Target$(if ($Psram) {'_psram'})$(if ($NoEspNn) {'_ref'})"
# settings changed since the last build? -> regenerate this board's sdkconfig from the defaults
$cfg = "$Project\$build\sdkconfig"
if ((Test-Path $cfg) -and ((Get-Item "$Project\sdkconfig.defaults").LastWriteTime -gt (Get-Item $cfg).LastWriteTime -or
    (Get-Item "$Project\partitions.csv").LastWriteTime -gt (Get-Item $cfg).LastWriteTime)) { Remove-Item $cfg }
idf.py -B $build -D SDKCONFIG="$build\sdkconfig" -D "SDKCONFIG_DEFAULTS=sdkconfig.defaults;sdkconfig.board" -D IDF_TARGET=$Target build 2>&1 | Out-File -Encoding utf8 "$build.log"
if (-not (Select-String -Path "$build.log" -Pattern "Project build complete" -Quiet)) { Write-Output "BUILD FAILED (try again: antivirus can disturb the compiler), see $build.log"; Get-Content "$build.log" | Select-String "error" | Select-Object -First 10; exit 1 }

Push-Location $build
python -m esptool --chip $Target merge-bin --fill-flash-size 4MB -o qemu_flash.bin '@flash_args' *> $null
Pop-Location

$qemuDir = if ($Target -eq "esp32") { "qemu-xtensa" } else { "qemu-xtensa" }
$q = (Get-ChildItem "C:\Espressif\tools\tools\$qemuDir" -Recurse -Filter qemu-system-xtensa.exe | Select-Object -First 1).FullName
$log = "$Project\$build\qemu_serial.log"
if (Test-Path $log) { Remove-Item $log }
$serial = if ($Tcp -gt 0) { "tcp::$($Tcp),server,wait" } else { "file:$log" }
$qargs = "-M $Target -drive file=$Project\$build\qemu_flash.bin,if=mtd,format=raw -nographic -serial $serial -monitor none"
if ($Psram) { $qargs += $(if ($Target -eq "esp32s3") { " -m 8M" } else { " -m 4M" }) }
if ($Target -eq "esp32") { $qargs += " -global driver=timer.esp32.timg,property=wdt_disable,value=true" }
$p = Start-Process -FilePath $q -ArgumentList $qargs -PassThru -WindowStyle Hidden
if ($Tcp -gt 0) { Write-Output "EMULATOR RUNNING: pid $($p.Id), serial on tcp port $Tcp"; exit 0 }
$t = 0
while ($t -lt $Seconds) {
    Start-Sleep -Seconds 3; $t += 3
    if ((Test-Path $log) -and (Select-String -Path $log -Pattern "READY|ERROR|Didn't find|Guru" -Quiet)) { break }
}
Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
Get-Content $log | Select-String -Pattern "===|Free memory|MODEL MEMORY|ERROR|SPEED|truth|found|classified|TWO-STEP|named|dropped|PC int8|Didn.t|Guru|Requested" | ForEach-Object { $_.Line }
