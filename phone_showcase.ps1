# Phone showcase of the GREENATHON final model (card 7): the model runs ON THE PHONE in Chrome; this laptop only
# sends the page, the model and the test pictures over WiFi.
#   powershell -ExecutionPolicy Bypass -File phone_showcase.ps1
# Then, on the phone (same WiFi as this laptop): open Chrome and type the address this window prints (or scan its
# QR code). Keep this window open while you use the phone. See docs/TECHNICAL.md, "Phone showcase".
param([int]$Port = 8766)
$root = $PSScriptRoot
# Windows Firewall: if it is on for this network, open this one port, only for devices on the same WiFi
$profiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | ForEach-Object { "$($_.NetworkCategory)" -replace "DomainAuthenticated", "Domain" })
$on = @($profiles | Where-Object { (Get-NetFirewallProfile -Name $_ -ErrorAction SilentlyContinue).Enabled -eq "True" })
$rule = Get-NetFirewallRule -DisplayName "SandScan phone showcase" -ErrorAction SilentlyContinue
if ($on.Count -gt 0 -and -not $rule) {
  Write-Host "Windows Firewall would block the phone. Opening port $Port for this WiFi only (click Yes)..." -ForegroundColor Yellow
  $cmd = "New-NetFirewallRule -DisplayName 'SandScan phone showcase' -Direction Inbound -Protocol TCP -LocalPort $Port -RemoteAddress LocalSubnet -Action Allow -Profile Any"
  Start-Process powershell -Verb RunAs -Wait -ArgumentList "-NoProfile", "-Command", $cmd
}
& "$root\.venv\Scripts\python.exe" "$root\scripts\phone_showcase.py" --port $Port
