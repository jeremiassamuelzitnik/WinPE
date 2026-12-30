# Runs once, as SYSTEM and without a window, when the first startup of the new Windows has ended. See FirstBootScript in Win-Install.json.
# Exit code: 0 = done, 3010 = done and restart, any other = it is tried again. Files that it needs: "$PSScriptRoot\FirstBoot".
# This one installs Chocolatey and some applications from the internet. Edit the list, or replace the whole script. To run nothing, delete it.
$packages = 'GoogleChrome', 'doublecmd', '7zip', 'notepadplusplus', 'IrfanView', 'k-litecodecpackfull'

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072   # TLS 1.2
$choco = "$env:ProgramData\chocolatey\choco.exe"
if (-not (Test-Path -LiteralPath $choco)) {
    try { & ([scriptblock]::Create((New-Object Net.WebClient).DownloadString('https://community.chocolatey.org/install.ps1'))) }
    catch { Write-Output "Chocolatey could not be installed: $($_.Exception.Message)" }
    if (-not (Test-Path -LiteralPath $choco)) { exit 1 }
}
& $choco install -y @packages
if ($LASTEXITCODE -eq 1641) { exit 3010 }   # 1641 = an installer asked for a restart
exit $LASTEXITCODE
