# Prebuilt ESP32 DevKit programs for the laptop

The laptop has no ESP-IDF (about 2 GB to download), so the desktop builds the three DevKit programs and
the laptop only flashes them with `esptool`.

## On the desktop (ESP-IDF v6.1.1 installed)

Build each of the three DevKit builds and save one merged file per build in `firmware/prebuilt/`.
Run these from the repository root, in the ESP-IDF PowerShell
(`C:\Espressif\tools\Microsoft.v6.1.1.PowerShell_profile.ps1`):

```
$det  = "runs\fomo\devkit_mnv4s050_96_stem16_kd"
$slim = "runs\cls\devkit_mnv4s050_96_stem16_cut3_kd"
New-Item -ItemType Directory -Force firmware\prebuilt | Out-Null
foreach ($b in @(@{n="d1_detector"; a=@()}, @{n="d2_two_step"; a=@("--cls", $slim)}, @{n="d3_helper"; a=@("--helper")})) {
  .venv\Scripts\python scripts\make_firmware_assets.py $det @($b.a)
  Push-Location firmware\litter_fomo
  idf.py set-target esp32
  idf.py build
  # one file with bootloader + partition table + app, flashed at address 0
  python -m esptool --chip esp32 merge-bin -o ..\prebuilt\$($b.n).bin "@build\flash_args"
  Pop-Location
}
Get-ChildItem firmware\prebuilt
```

Then copy the `firmware/prebuilt/` folder to the laptop (USB stick, or commit it).

## On the laptop

1. Plug the ESP32 DevKit V1 into USB. In Device Manager, under "Ports (COM & LPT)", note the COM port
   (for example COM5). If no port appears, Windows needs the CP210x or CH340 driver (depends on the board).
2. Install the flashing tool once: `.venv\Scripts\python -m pip install esptool`
3. **One click for all three:** `powershell -ExecutionPolicy Bypass -File firmware\test_devkit.ps1`
   flashes and tests each build in turn (about 4 minutes) and writes `runs\devkit_real\summary.txt`.
   Last run (2026-12-05, COM3): all three pass, and the chip matched the PC on 25 of 25 pictures for
   the two-step and helper builds. See [TECHNICAL.md](../docs/TECHNICAL.md) for the numbers.
4. Or flash one build by hand, then test it (replace COM5):

| Build | Flash | Test (25 test pictures, chip vs PC) |
|---|---|---|
| D1 detector alone | `.venv\Scripts\python -m esptool --chip esp32 -p COM5 -b 460800 write-flash 0 firmware\prebuilt\d1_detector.bin` | `.venv\Scripts\python scripts\brain_server.py --brains "D1chip=serial:COM5"` + the sim, or the self-test below |
| D2 two-step | `... write-flash 0 firmware\prebuilt\d2_two_step.bin` | `.venv\Scripts\python scripts\chip_link_test.py --detector runs\fomo\devkit_mnv4s050_96_stem16_kd --classifier runs\cls\devkit_mnv4s050_96_stem16_cut3_kd --serial COM5 --n 25` |
| D3 laptop helper | `... write-flash 0 firmware\prebuilt\d3_helper.bin` | `.venv\Scripts\python scripts\laptop_helper.py --detector runs\fomo\devkit_mnv4s050_96_stem16_kd --link img --serial COM5 --n 25` |

**Self-test of every build:** right after flashing, open the serial monitor
(`.venv\Scripts\python -m serial.tools.miniterm COM5 921600`, Ctrl+] to quit) and press the board's EN
(reset) button. The chip prints its free memory, the model memory and its detections on the built-in test
picture, next to the PC's answer.
