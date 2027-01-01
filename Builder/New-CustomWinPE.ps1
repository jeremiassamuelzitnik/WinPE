#Requires -Version 5.1
<#
.SYNOPSIS
    Builds a WinPE image (amd64, UEFI) with PowerShell 5.1, curl.exe, and Ethernet/Wi-Fi drivers for modern
    computers (Lenovo, Dell, and generic) that runs \scripts\Win-Install.ps1 at boot from a USB drive, CD, or disk.

.DESCRIPTION
    1. Uses WinRE as the base image, because the ADK winpe.wim has no Wi-Fi support (with -NoWifi it uses winpe.wim).
    2. Adds the ADK optional components (WMI, NetFx, Scripting, PowerShell, StorageWMI, etc.).
    3. Copies curl.exe and the DLLs that WinRE needs for Wi-Fi.
    4. Downloads and injects drivers:
         - Dell       : current WinPE 11 Driver Pack (Ethernet + storage), located in the signed catalog.
         - IntelWifi  : Intel Wi-Fi package for administrators (URL and hash are parameters).
         - MicrosoftCatalog : by hardware ID, only what the previous packages do not cover
                              (MediaTek, Qualcomm, Realtek, Lenovo docks and USB adapters).
    5. Builds an ISO, a USB drive (FAT32 boot + NTFS data), and/or a folder with the media.

    The installation script is NOT included in the image or the ISO: only the path where it is looked for at boot
    is stored (-InstallScriptPath), relative to a drive root. It is looked for first on USB/SD/CD and, if it is
    not there, on any other disk (internal or virtual). With -RemovableOnly, internal disks are not checked.

    At boot the script is run as soon as it is found, without waiting for the network. The network (wired, then
    Wi-Fi) is set up only if the script is not found. Win-Install.ps1 sets up the network when it needs a remote image.

    Win-Install.ps1 receives these environment variables:
        WINPE_MEDIA          Drive that contains the script (for example E:)
        WINPE_SCRIPT_SOURCE  Removable or Fixed
        WINPE_SCRIPT_DISK    Number of the disk (Get-Disk) that contains the script. Empty if it is a CD/DVD or unknown

    Everything stays next to the script: the output in its own folder and the temporary files in the winpe-temp
    subfolder, which is deleted when done, even after an error. Logs and the driver report go to -LogPath.

    Requirements: Windows 10/11 or Server x64, elevated PowerShell 5.1 or 7, Windows ADK + WinPE add-on
                  (or -InstallAdk), outbound HTTPS/HTTP access to Microsoft, Dell, and Intel.
    Version     : 2.2.1 (2027-01-01)
    Author      : <fill in>

    Exit codes:
        0      Success
        10000  Unhandled error
        10001  Not elevated, or the process/computer is not 64-bit (amd64)
        10002  Another instance is already running
        10003  ADK or WinPE add-on not found
        10004  ADK installation failed
        10005  Windows Installer busy
        10006  Base image (WinRE) not found or not valid
        10007  The base image build does not match the ADK build
        10008  A download failed
        10009  An integrity check failed (hash or signature)
        10010  A DISM or other tool operation failed
        10011  The finished image did not pass validation
        10012  ISO creation failed
        10013  USB drive preparation failed
        10014  Incompatible parameters or not enough disk space

.EXAMPLE
    .\New-CustomWinPE.ps1 -Console
    Builds WinPE-Custom.iso in the script folder, using the WinRE of the local computer.

.EXAMPLE
    .\New-CustomWinPE.ps1 -OutputType Usb -UsbDiskNumber 2 -Console
    Prepares a USB drive. ERASES ALL of disk 2 (asks for confirmation, unless -Force is used).

.EXAMPLE
    .\New-CustomWinPE.ps1 -WinReSource D:\ISO\Win11_25H2_x64.iso -InstallAdk -OutputType Iso,Usb -UsbDiskNumber 2 -Console
    Installs the ADK if it is missing and takes WinRE from the Windows ISO (recommended: reproducible result).

.EXAMPLE
    .\New-CustomWinPE.ps1 -InstallScriptPath \deploy\Install.ps1 -Console
    WinPE will look for \deploy\Install.ps1 on the computer's drives, instead of \scripts\Win-Install.ps1.

.EXAMPLE
    .\New-CustomWinPE.ps1 -WhatIf -Console
    Validates the requirements and shows what it would do, without making changes.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    # Path where WinPE looks for the script at boot, relative to the drive root (no drive letter).
    # The file is not included in the ISO and does not need to exist when it is built.
    [ValidatePattern('^\\[\w\-. \\]+\.ps1$')]
    [string]$InstallScriptPath = '\scripts\Win-Install.ps1',

    # What to build.
    [ValidateSet('Iso', 'Usb', 'Folder')]
    [string[]]$OutputType = @('Iso'),

    # USB disk number (Get-Disk). Required with -OutputType Usb. THE WHOLE DISK IS ERASED.
    [ValidateRange(0, 99)]
    [int]$UsbDiskNumber,

    # Output folder. Empty = the script folder.
    [ValidateNotNullOrEmpty()]
    [string]$OutputPath,

    [ValidatePattern('^[\w\-. ]+\.iso$')]
    [string]$IsoName = 'WinPE-Custom.iso',

    # WinRE source: winre.wim, install.wim, install.esd, or a Windows ISO. Empty = WinRE from this computer.
    [ValidateScript({ (Test-Path -LiteralPath $_ -PathType Leaf) -and ($_ -match '\.(wim|esd|iso)$') })]
    [string]$WinReSource,

    # Index inside install.wim/esd to extract WinRE from.
    [ValidateRange(1, 99)]
    [int]$InstallImageIndex = 1,

    # Boot manager signature. CA2011: computers that have not revoked PCA 2011. CA2023: firmware with Windows UEFI CA 2023.
    [ValidateSet('CA2011', 'CA2023')]
    [string]$BootSignature = 'CA2011',

    # Driver sources to use.
    [ValidateSet('Dell', 'IntelWifi', 'MicrosoftCatalog')]
    [string[]]$DriverSource = @('Dell', 'IntelWifi', 'MicrosoftCatalog'),

    # Folders with your own extracted drivers (.inf), for example a Lenovo WinPE pack.
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string[]]$ExtraDriverPath = @(),

    # Builds a WinPE without Wi-Fi from the ADK winpe.wim (smaller and simpler).
    [switch]$NoWifi,

    # Wi-Fi, only when the script is not found: Prompt: profiles, then a menu. ProfileOnly: XML profiles only. Off: do not try Wi-Fi.
    [ValidateSet('Prompt', 'ProfileOnly', 'Off')]
    [string]$WifiMode = 'Prompt',

    # Folder on the media with exported profiles (netsh wlan export profile key=clear). They contain the password in plain text.
    [ValidatePattern('^\\[\w\-. \\]+$')]
    [string]$WifiProfileRelativePath = '\scripts\wifi',

    # What to do when Win-Install.ps1 exits with code 0.
    [ValidateSet('None', 'Reboot', 'Shutdown')]
    [string]$PostInstallAction = 'None',

    # Looks for the script only on USB/SD/CD. Without this switch, if it is not there all disks are searched.
    [switch]$RemovableOnly,

    # Downloads and installs the ADK and the WinPE add-on if they are missing.
    [switch]$InstallAdk,

    # Skips confirmations (including erasing the USB drive).
    [switch]$Force,

    # Shows progress on the console in addition to the log.
    [switch]$Console,

    [ValidateNotNullOrEmpty()]
    [string]$LogPath = (Join-Path $env:ProgramData 'WinPEBuilder\Logs'),

    # Temporary folder, on a local NTFS disk. Empty = winpe-temp subfolder next to the script. Deleted when done.
    [ValidateNotNullOrEmpty()]
    [string]$WorkPath,

    # Keyboard layout in WinPE, for example '0409:00000409' (US) or '0c0a:0000080a' (Latin American).
    [ValidatePattern('^([0-9a-fA-F]{4}:[0-9a-fA-F]{8})?$')]
    [string]$InputLocale = '',

    # Optional cumulative update (.msu/.cab) for the image. Must match its build.
    [ValidateScript({ (Test-Path -LiteralPath $_ -PathType Leaf) -and ($_ -match '\.(msu|cab)$') })]
    [string]$CumulativeUpdatePath,

    # Optional components, in dependency order.
    [string[]]$OptionalComponent = @(
        'WinPE-WMI', 'WinPE-NetFx', 'WinPE-Scripting', 'WinPE-PowerShell', 'WinPE-StorageWMI',
        'WinPE-DismCmdlets', 'WinPE-SecureStartup', 'WinPE-SecureBootCmdlets', 'WinPE-EnhancedStorage', 'WinPE-Dot3Svc'
    ),

    # Intel Wi-Fi. Intel removes old versions: update the URL and hash together.
    # https://www.intel.com/content/www/us/en/download/18231/
    [ValidatePattern('^https://')]
    [string]$IntelWifiUrl = 'https://downloadmirror.intel.com/933046/WiFi-24.90.0-Driver64-Win10-Win11.zip',

    [ValidatePattern('^([0-9a-fA-F]{64}|[0-9a-fA-F]{128})$')]
    [string]$IntelWifiHash = '692f884d56e77c7275d42085c93af41b62d426f2044e20612f1de762d969b7eb598cb20251306ec2018e0496b4ff59b4e0834302fa4158f8998d060f575b0dd0',

    [ValidatePattern('^https://')]
    [string]$DellCatalogUrl = 'https://downloads.dell.com/catalog/DriverPackCatalog.cab',

    [ValidatePattern('^https://')]
    [string]$MicrosoftCatalogUrl = 'https://www.catalog.update.microsoft.com',

    # Ethernet hardware IDs that must be covered.
    [string[]]$EthernetHardwareId = @(
        'VEN_8086&DEV_1A1C', 'VEN_8086&DEV_1A1E', 'VEN_8086&DEV_0DC7', 'VEN_8086&DEV_550A',  # Intel I219 (12th to 14th gen, Meteor Lake)
        'VEN_8086&DEV_57A0', 'VEN_8086&DEV_57B3',                                            # Intel I219 (Arrow Lake and later)
        'VEN_8086&DEV_15F3', 'VEN_8086&DEV_125B', 'VEN_8086&DEV_125C',                       # Intel I225/I226
        'VEN_10EC&DEV_8168', 'VEN_10EC&DEV_8125', 'VEN_10EC&DEV_8126',                       # Realtek PCIe 1/2.5/5 GbE
        'VID_0BDA&PID_8153', 'VID_0BDA&PID_8156',                                            # Realtek USB 1/2.5 GbE
        'VID_17EF&PID_720C', 'VID_17EF&PID_3069', 'VID_17EF&PID_3082', 'VID_17EF&PID_A387',  # Lenovo: USB-C/TB adapter and docks
        'VID_0B95&PID_1790'                                                                  # ASIX AX88179
    ),

    # Non-Intel Wi-Fi hardware IDs that must be covered (Intel is handled by -IntelWifiUrl).
    [string[]]$WifiHardwareId = @(
        'VEN_14C3&DEV_7961', 'VEN_14C3&DEV_0608',                       # MediaTek MT7921 / AMD RZ608
        'VEN_14C3&DEV_7922', 'VEN_14C3&DEV_0616',                       # MediaTek MT7922 / AMD RZ616
        'VEN_14C3&DEV_7925', 'VEN_14C3&DEV_0717',                       # MediaTek MT7925 / AMD RZ717
        'VEN_17CB&DEV_1103', 'VEN_17CB&DEV_1107',                       # Qualcomm FastConnect 6900 / 7800
        'VEN_10EC&DEV_8852', 'VEN_10EC&DEV_B852', 'VEN_10EC&DEV_C852',  # Realtek RTL8852 AE/BE/CE
        'VEN_10EC&DEV_8922'                                             # Realtek RTL8922AE
    ),

    # Subsystem vendor IDs (PCI) of interest: 17AA = Lenovo, 1028 = Dell.
    [ValidatePattern('^[0-9A-Fa-f]{4}$')]
    [string[]]$TargetSubsystemVendor = @('17AA', '1028'),

    # Product filter for Microsoft Update Catalog.
    [ValidateNotNullOrEmpty()]
    [string]$CatalogProductPattern = 'Windows 11.*24H2',

    # Maximum number of packages to download per hardware ID until it is covered.
    [ValidateRange(1, 20)]
    [int]$MaxCandidatePerHardwareId = 6,

    # ADK installers. Hashes are optional: a valid Microsoft signature is always required.
    [ValidatePattern('^https://')]
    [string]$AdkSetupUrl = 'https://go.microsoft.com/fwlink/?linkid=2289980',

    [ValidatePattern('^([0-9a-fA-F]{64})?$')]
    [string]$AdkSetupSha256 = '',

    [ValidatePattern('^https://')]
    [string]$AdkWinPeSetupUrl = 'https://go.microsoft.com/fwlink/?linkid=2289981',

    [ValidatePattern('^([0-9a-fA-F]{64})?$')]
    [string]$AdkWinPeSetupSha256 = '',

    # curl.exe to include. Empty = the one from the source Windows image or from this computer.
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$CurlPath,

    # Seconds to wait at boot: wired network, Wi-Fi connection, and media detection. The network waits apply only when the script is not found.
    [ValidateRange(5, 600)] [int]$EthernetTimeoutSec = 25,
    [ValidateRange(5, 600)] [int]$WifiTimeoutSec = 40,
    [ValidateRange(5, 600)] [int]$MediaTimeoutSec = 60,

    # Head start, in seconds, for removable media before checking other disks (some USB drives take a while to appear).
    [ValidateRange(0, 300)] [int]$FixedDiskDelaySec = 10,

    # Writable scratch space in WinPE (MB).
    [ValidateSet(32, 64, 128, 256, 512)]
    [int]$ScratchSpaceMB = 512,

    # Size of the FAT32 boot partition on the USB drive (MB).
    [ValidateRange(1024, 32000)]
    [int]$UsbBootPartitionMB = 2048,

    [ValidatePattern('^[A-Za-z0-9_\-]{1,11}$')]
    [string]$VolumeLabel = 'WINPE',

    [ValidateRange(5, 500)]
    [int]$MinimumFreeSpaceGB = 15,

    # -WorkPath length that triggers a warning: drivers add deep paths and the limit is 260.
    [ValidateRange(20, 200)]
    [int]$WorkPathLengthWarning = 80,

    [ValidateRange(0, 120)]
    [int]$InstallerBusyTimeoutMin = 10,

    # Allows mixing a base image with an ADK from another build. Use at your own risk.
    [switch]$SkipVersionCheck
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ExitCode = 0
$script:LogFile = $null
$script:LogEncoding = New-Object Text.UTF8Encoding($PSVersionTable.PSVersion.Major -lt 6)   # With a byte order mark only in 5.1, as Add-Content does
$script:DismExe = $null
$script:DismLog = $null
$script:ScratchDir = $null
$script:MountedPath = New-Object System.Collections.ArrayList

#region Boot script embedded in the image
$script:BootScript = @'
# Start-WinPE.ps1 - Generated by New-CustomWinPE.ps1. Run from startnet.cmd.
[CmdletBinding()]
param([string]$ConfigPath = "$env:SystemRoot\System32\WinPEBoot.json")

$ErrorActionPreference = 'Continue'
$config = Get-Content -LiteralPath $ConfigPath -Raw | ConvertFrom-Json

function Write-Step([string]$Message, [string]$Color = 'Gray') {
    Write-Host ('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Message) -ForegroundColor $Color
}

function Write-NetworkMessage([string]$Message, [string]$Level = 'INFO') {
    Write-Step $Message $(switch ($Level) { 'OK' { 'Green' } 'WARN' { 'Yellow' } default { 'Gray' } })
}

function Get-ScriptDrive {
    # Every drive except the WinPE one. External = USB/SD/CD.
    foreach ($disk in @(Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction SilentlyContinue | Sort-Object -Property DeviceID)) {
        if ($disk.DeviceID -eq $env:SystemDrive -or @(2, 3, 5) -notcontains $disk.DriveType) { continue }
        $external = ($disk.DriveType -eq 2) -or ($disk.DriveType -eq 5)
        $number = $null
        if ($disk.DriveType -ne 5) {
            try {
                $number = (Get-Partition -DriveLetter $disk.DeviceID.Substring(0, 1) -ErrorAction Stop).DiskNumber
                if (@('USB', 'SD', 'MMC') -contains [string](Get-Disk -Number $number -ErrorAction Stop).BusType) { $external = $true }
            } catch { Write-Verbose "No disk data for $($disk.DeviceID)" }
        }
        New-Object psobject -Property @{ Root = $disk.DeviceID; External = $external; DiskNumber = $number; FileSystem = $disk.FileSystem }
    }
}

function Find-InstallScript([bool]$External) {
    foreach ($drive in @(Get-ScriptDrive | Where-Object { $_.External -eq $External })) {
        $file = $drive.Root + $config.InstallScriptPath
        if (Test-Path -LiteralPath $file -PathType Leaf -ErrorAction SilentlyContinue) {
            $drive | Add-Member -MemberType NoteProperty -Name File -Value $file -PassThru
        }
    }
}

function Enable-FixedDisk {
    # WinPE can leave SAS or virtual disks offline, or data partitions without a letter. Their contents are not modified.
    foreach ($disk in @(Get-Disk -ErrorAction SilentlyContinue | Where-Object { $_.IsOffline })) {
        try {
            Set-Disk -Number $disk.Number -IsOffline $false -ErrorAction Stop
            Write-Step "Disk $($disk.Number) ($($disk.FriendlyName)) brought online."
        } catch { Write-Step "Could not bring disk $($disk.Number) online: $($_.Exception.Message)" 'Yellow' }
    }
    $partitions = @(Get-Partition -ErrorAction SilentlyContinue | Where-Object {
        -not [int][char]$_.DriveLetter -and [string]$_.Type -match '^(Basic|IFS|FAT32|XINT13)' -and -not $_.IsHidden -and -not $_.NoDefaultDriveLetter
    })
    foreach ($partition in $partitions) {
        try { Add-PartitionAccessPath -DiskNumber $partition.DiskNumber -PartitionNumber $partition.PartitionNumber -AssignDriveLetter -ErrorAction Stop }
        catch { Write-Step "No drive letter for disk $($partition.DiskNumber), partition $($partition.PartitionNumber)." 'Yellow' }
    }
}

function Select-InstallScript([object[]]$Candidate) {
    # With several internal disks, none is picked at random: the script can erase disks.
    if ($Candidate.Count -eq 1) { return $Candidate[0] }
    Write-Step 'The script is on more than one disk:' 'Yellow'
    for ($i = 0; $i -lt $Candidate.Count; $i++) { Write-Host ('  {0}. {1}  (disk {2})' -f ($i + 1), $Candidate[$i].File, $Candidate[$i].DiskNumber) }
    while ($true) {
        $index = 0
        if ([int]::TryParse((Read-Host 'Number of the one to run'), [ref]$index) -and $index -ge 1 -and $index -le $Candidate.Count) { return $Candidate[$index - 1] }
    }
}

#region Network (this block is identical in Win-Install.ps1 and New-CustomWinPE.ps1)
function Get-WifiInterfaceId {
    # GUIDs of the Wi-Fi adapters. They tell Wi-Fi from Ethernet without depending on the display language.
    foreach ($line in @(netsh.exe wlan show interfaces)) {
        if ([string]$line -match '\b([0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})\b') { $Matches[1] }
    }
}

function Test-NetworkReady([string]$Kind = 'Any') {
    # IPv4 address of a connected adapter: Any, Ethernet, or Wifi. A gateway is not required: the server can be on the same network.
    $wifi = @(if ($Kind -ne 'Any') { Get-WifiInterfaceId })
    foreach ($adapter in @(Get-CimInstance -ClassName Win32_NetworkAdapterConfiguration -Filter 'IPEnabled = TRUE' -ErrorAction SilentlyContinue)) {
        $isWifi = $wifi -contains ([string]$adapter.SettingID).Trim('{', '}')
        if (($Kind -eq 'Wifi' -and $wifi.Count -gt 0 -and -not $isWifi) -or ($Kind -eq 'Ethernet' -and $isWifi)) { continue }
        foreach ($ip in @($adapter.IPAddress)) {
            if ($ip -match '^\d+\.' -and $ip -notmatch '^(169\.254\.|0\.0\.0\.0)') { return $ip }
        }
    }
    return $null
}

function Wait-NetworkReady([string]$Kind, [int]$TimeoutSec) {
    $limit = (Get-Date).AddSeconds($TimeoutSec)
    do {
        $ip = Test-NetworkReady -Kind $Kind
        if ($ip) { return $ip }
        Start-Sleep -Seconds 2
    } while ((Get-Date) -lt $limit)
    return $null
}

function Get-WifiNetwork {
    # "SSID <n> :" is not translated, so parsing does not depend on the display language.
    $result = @(); $current = $null
    foreach ($line in @(netsh.exe wlan show networks mode=bssid)) {
        if ($line -match '^SSID\s+\d+\s*:\s?(.*)$') {
            $current = New-Object psobject -Property @{ Ssid = $Matches[1].Trim(); Signal = 0; Wpa3 = $false }
            $result += $current
        } elseif ($current) {
            if ($line -match ':\s*(\d{1,3})%') { $current.Signal = [Math]::Max($current.Signal, [int]$Matches[1]) }
            if ($line -match 'WPA3') { $current.Wpa3 = $true }
        }
    }
    $result | Where-Object { $_.Ssid } | Sort-Object -Property Signal -Descending
}

function Connect-WifiNetwork([string]$Ssid, [string]$Key, [string]$Authentication, [bool]$Hidden, [int]$TimeoutSec) {
    $name = [Security.SecurityElement]::Escape($Ssid)
    $encryption = 'AES'; $shared = ''
    if ($Authentication -eq 'open') { $encryption = 'none' }
    else {
        $shared = '<sharedKey><keyType>passPhrase</keyType><protected>false</protected><keyMaterial>{0}</keyMaterial></sharedKey>' -f [Security.SecurityElement]::Escape($Key)
    }
    $xml = '<?xml version="1.0"?><WLANProfile xmlns="http://www.microsoft.com/networking/WLAN/profile/v1">' +
        "<name>$name</name><SSIDConfig><SSID><name>$name</name></SSID><nonBroadcast>$($Hidden.ToString().ToLower())</nonBroadcast></SSIDConfig>" +
        '<connectionType>ESS</connectionType><connectionMode>auto</connectionMode><MSM><security><authEncryption>' +
        "<authentication>$Authentication</authentication><encryption>$encryption</encryption><useOneX>false</useOneX></authEncryption>$shared</security></MSM></WLANProfile>"
    $file = Join-Path $env:TEMP ('{0}.xml' -f [Guid]::NewGuid())
    try {
        [IO.File]::WriteAllText($file, $xml, (New-Object Text.UTF8Encoding($false)))
        netsh.exe wlan add profile filename="$file" user=all | Out-Null
        if ($LASTEXITCODE -ne 0) { return $null }
    } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
    netsh.exe wlan connect name="$Ssid" ssid="$Ssid" | Out-Null
    $ip = Wait-NetworkReady -Kind 'Wifi' -TimeoutSec $TimeoutSec
    if (-not $ip) { netsh.exe wlan delete profile name="$Ssid" | Out-Null }
    return $ip
}

function Connect-WifiFromProfile([string[]]$ProfileFolder, [int]$TimeoutSec) {
    foreach ($folder in $ProfileFolder) {
        foreach ($file in @(Get-ChildItem -Path "$folder\*.xml" -ErrorAction SilentlyContinue)) {
            # Load detects the encoding of the file. Get-Content would damage names with accents.
            try { $xml = New-Object Xml.XmlDocument; $xml.Load($file.FullName); $name = $xml.WLANProfile.name } catch { continue }
            Write-NetworkMessage "Wi-Fi: trying profile '$name'"
            netsh.exe wlan add profile filename="$($file.FullName)" user=all | Out-Null
            netsh.exe wlan connect name="$name" | Out-Null
            $ip = Wait-NetworkReady -Kind 'Wifi' -TimeoutSec $TimeoutSec
            if ($ip) { return $ip }
        }
    }
    return $null
}

function Connect-WifiInteractive([int]$TimeoutSec) {
    while ($true) {
        $networks = @(Get-WifiNetwork)
        Write-Host "`n  WI-FI NETWORKS" -ForegroundColor Cyan
        for ($i = 0; $i -lt $networks.Count; $i++) {
            Write-Host ('  {0,2}. {1,3}%  {2}' -f ($i + 1), $networks[$i].Signal, $networks[$i].Ssid)
        }
        $answer = ([string](Read-Host '  Network number, R = rescan, H = hidden network, Enter = continue without network')).Trim()
        if (-not $answer) { return $null }
        if ($answer -eq 'R') { Start-Sleep -Seconds 3; continue }
        $hidden = $false; $wpa3 = $true
        if ($answer -eq 'H') {
            $ssid = Read-Host '  Network name (SSID)'; $hidden = $true
            if (-not $ssid) { continue }
        } else {
            $index = 0
            if (-not [int]::TryParse($answer, [ref]$index) -or $index -lt 1 -or $index -gt $networks.Count) { continue }
            $ssid = $networks[$index - 1].Ssid; $wpa3 = $networks[$index - 1].Wpa3
        }
        $secure = Read-Host '  Password (Enter if the network is open)' -AsSecureString
        $key = (New-Object Net.NetworkCredential('', $secure)).Password

        if (-not $key) { $modes = @('open') } elseif ($wpa3) { $modes = @('WPA3SAE', 'WPA2PSK') } else { $modes = @('WPA2PSK') }
        foreach ($mode in $modes) {
            Write-NetworkMessage "Wi-Fi: connecting to '$ssid' ($mode)"
            $ip = Connect-WifiNetwork -Ssid $ssid -Key $key -Authentication $mode -Hidden $hidden -TimeoutSec $TimeoutSec
            if ($ip) { return $ip }
        }
        Write-NetworkMessage 'Could not connect. Check the password or choose another network.' 'WARN'
    }
}

function Connect-Wifi([string]$Mode, [string[]]$ProfileFolder, [int]$TimeoutSec) {
    # Prompt: profiles, then a menu. ProfileOnly: profiles only. Off: nothing.
    if ($Mode -eq 'Off' -or -not (Test-Path -LiteralPath "$env:SystemRoot\System32\wlansvc.dll")) { return $null }
    Write-NetworkMessage 'Starting Wi-Fi...'
    Start-Service -Name WlanSvc -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 5
    netsh.exe wlan show interfaces | Out-Null
    if ($LASTEXITCODE -ne 0) { Write-NetworkMessage 'The Wi-Fi service is not responding, or there is no Wi-Fi adapter.' 'WARN'; return $null }
    $ip = Connect-WifiFromProfile -ProfileFolder $ProfileFolder -TimeoutSec $TimeoutSec
    if (-not $ip -and $Mode -eq 'Prompt') { $ip = Connect-WifiInteractive -TimeoutSec $TimeoutSec }
    return $ip
}

function Initialize-Network([string[]]$Order, [int]$EthernetTimeoutSec, [int]$WifiTimeoutSec, [string]$WifiMode, [string[]]$ProfileFolder) {
    # Tries each connection type in order. Returns the IP address, or nothing.
    foreach ($kind in @($Order | Select-Object -Unique)) {
        if ($kind -eq 'Ethernet') {
            Write-NetworkMessage 'Waiting for the wired network...'
            $ip = Wait-NetworkReady -Kind 'Ethernet' -TimeoutSec $EthernetTimeoutSec
        } else { $ip = Connect-Wifi -Mode $WifiMode -ProfileFolder $ProfileFolder -TimeoutSec $WifiTimeoutSec }
        if ($ip) { Write-NetworkMessage "Network available ($kind). IP: $ip" 'OK'; return $ip }
    }
    Write-NetworkMessage 'No network connection.' 'WARN'
    Get-CimInstance -ClassName Win32_PnPEntity -Filter 'ConfigManagerErrorCode <> 0' -ErrorAction SilentlyContinue |
        Where-Object { $_.DeviceID -match '^(PCI|USB)\\' } |
        ForEach-Object { Write-NetworkMessage "Device without a driver: $($_.Name) [$($_.DeviceID)]" 'WARN' }
    return $null
}
#endregion

# Variables missing in WinPE that many modules expect
$systemProfile = "$env:SystemRoot\System32\config\systemprofile"
if (-not $env:APPDATA) { $env:APPDATA = "$systemProfile\AppData\Roaming" }
if (-not $env:LOCALAPPDATA) { $env:LOCALAPPDATA = "$systemProfile\AppData\Local" }
if (-not $env:USERPROFILE) { $env:USERPROFILE = $systemProfile }
foreach ($folder in @($env:APPDATA, $env:LOCALAPPDATA)) { New-Item -Path $folder -ItemType Directory -Force | Out-Null }

Write-Host "`n  WinPE - PowerShell $($PSVersionTable.PSVersion)`n" -ForegroundColor Cyan

# 1. Find the script: first on USB/SD/CD, then on the other disks. The network is set up only if it is not found:
#    Win-Install.ps1 sets it up by itself when it needs a remote image.
Write-Step "Looking for $($config.InstallScriptPath)..."
$found = $null
$networkTried = $false
$fixedDelay = [Math]::Min([int]$config.FixedDiskDelaySec, [int]($config.MediaTimeoutSec / 2))
while (-not $found) {
    $start = Get-Date
    $prepared = $false
    do {
        $candidates = @(Find-InstallScript $true)
        if ($candidates.Count -gt 0) { $found = $candidates[0]; break }
        if (-not $config.RemovableOnly -and ((Get-Date) - $start).TotalSeconds -ge $fixedDelay) {
            if (-not $prepared) {
                Write-Step 'Not on removable media. Searching the other disks...'
                Enable-FixedDisk
                $prepared = $true
            }
            $candidates = @(Find-InstallScript $false)
            if ($candidates.Count -gt 0) { $found = Select-InstallScript $candidates; break }
        }
        Start-Sleep -Seconds 2
    } while (((Get-Date) - $start).TotalSeconds -lt $config.MediaTimeoutSec)

    if (-not $found) {
        Write-Step "$($config.InstallScriptPath) was not found. Drives checked:" 'Red'
        $drives = @(Get-ScriptDrive | Where-Object { $_.External -or -not $config.RemovableOnly } | Sort-Object -Property @{ Expression = 'External'; Descending = $true }, Root)
        foreach ($drive in $drives) {
            $kind = if ($drive.External) { 'removable' } else { 'internal' }
            $state = if ($drive.FileSystem) { $drive.FileSystem } else { 'not accessible: empty, unformatted, or BitLocker' }
            Write-Host ('  {0}  {1}, disk {2}, {3}' -f $drive.Root, $kind, $drive.DiskNumber, $state)
        }
        if (-not $networkTried) {
            $networkTried = $true
            $folders = @($drives | ForEach-Object { $_.Root + $config.WifiProfileRelativePath })
            [void](Initialize-Network -Order 'Ethernet', 'Wifi' -EthernetTimeoutSec $config.EthernetTimeoutSec -WifiTimeoutSec $config.WifiTimeoutSec -WifiMode $config.WifiMode -ProfileFolder $folders)
        }
        if ((Read-Host 'Connect the media and press Enter to retry, or X to exit to the console') -match '^[xX]$') { exit 1 }
    }
}

# 2. Run it
$scriptFile = $found.File
$env:WINPE_MEDIA = $found.Root
$env:WINPE_SCRIPT_SOURCE = if ($found.External) { 'Removable' } else { 'Fixed' }
$env:WINPE_SCRIPT_DISK = [string]$found.DiskNumber
if (-not $found.External) { Write-Step "The script is on an internal disk (disk $($found.DiskNumber))." 'Yellow' }
Set-Location -LiteralPath (Split-Path -Path $scriptFile -Parent)
Write-Step "Running $scriptFile" 'Cyan'
& "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File $scriptFile
$code = $LASTEXITCODE
Set-Location -LiteralPath "$env:SystemDrive\"

if ($code -eq 0) {
    Write-Step 'The installation script exited with code 0.' 'Green'
    if ($config.PostInstallAction -eq 'Reboot') { wpeutil.exe Reboot }
    elseif ($config.PostInstallAction -eq 'Shutdown') { wpeutil.exe Shutdown }
} else {
    Write-Step "The installation script exited with code $code. The console stays open for troubleshooting." 'Red'
}
exit $code
'@
#endregion

#region Helper functions
function Write-BuildLog {
    param(
        [Parameter(Mandatory = $true)] [AllowEmptyString()] [string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR', 'DEBUG')] [string]$Level = 'INFO'
    )
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    if ($script:LogFile) { [IO.File]::AppendAllText($script:LogFile, $line + [Environment]::NewLine, $script:LogEncoding) }
    if ($Console -and $Level -ne 'DEBUG') {
        $color = switch ($Level) { 'WARN' { 'Yellow' } 'ERROR' { 'Red' } default { 'Gray' } }
        Write-Host $line -ForegroundColor $color
    }
}

function Stop-Build {
    # Aborts with a defined exit code.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory = $true)] [int]$Code, [Parameter(Mandatory = $true)] [string]$Message)
    $script:ExitCode = $Code
    throw $Message
}

function Invoke-NativeCommand {
    # Runs a tool, logs its output, and returns the exit code and text.
    param(
        [Parameter(Mandatory = $true)] [string]$FilePath,
        [string[]]$ArgumentList = @(),
        [int[]]$SuccessCode = @(0),
        [switch]$AllowFailure
    )
    Write-BuildLog -Level DEBUG -Message ('> {0} {1}' -f (Split-Path -Path $FilePath -Leaf), ($ArgumentList -join ' '))
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& $FilePath @ArgumentList 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    } finally { $ErrorActionPreference = $previous }
    foreach ($line in $output) {
        if ($line.Trim() -and $line -notmatch '^\s*\[[= ]*\d+[.,]\d+%') { Write-BuildLog -Level DEBUG -Message "    $line" }
    }
    $success = $SuccessCode -contains $code
    if (-not $success -and -not $AllowFailure) {
        Stop-Build -Code 10010 -Message ('{0} exited with code {1} (0x{1:X8}). See the log for details.' -f (Split-Path -Path $FilePath -Leaf), $code)
    }
    New-Object psobject -Property @{ ExitCode = $code; Success = $success; Output = $output }
}

function Invoke-Dism {
    param([Parameter(Mandatory = $true)] [string[]]$ArgumentList, [switch]$AllowFailure)
    $common = @('/English', "/LogPath:$($script:DismLog)", "/ScratchDir:$($script:ScratchDir)")
    Invoke-NativeCommand -FilePath $script:DismExe -ArgumentList ($common + $ArgumentList) -SuccessCode 0, 3010 -AllowFailure:$AllowFailure
}

function Resolve-BuildPath {
    # Absolute path of a folder. With no value, uses the script folder (plus an optional subfolder).
    # Resolved here and not in param() because in PS 5.1 with -File, $PSScriptRoot can be empty there.
    param([AllowEmptyString()] [string]$Path, [AllowEmptyString()] [string]$ScriptDirectory, [string]$DefaultChild)
    if (-not $Path) {
        if (-not $ScriptDirectory) { Stop-Build -Code 10014 -Message 'Could not determine the script folder. Run it from a file or specify -OutputPath and -WorkPath.' }
        $Path = if ($DefaultChild) { Join-Path $ScriptDirectory $DefaultChild } else { $ScriptDirectory }
    }
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Assert-WorkVolume {
    # DISM only mounts images on local NTFS disks.
    param([string]$Path)
    if ($Path -notmatch '^[A-Za-z]:\\[^\\]') {
        Stop-Build -Code 10014 -Message "The temporary folder must be on a local disk, not on the network or in the root: $Path. Move the script or use -WorkPath."
    }
    $letter = $Path.Substring(0, 2)
    $drive = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$letter'"
    if (-not $drive) { Stop-Build -Code 10014 -Message "Drive $letter does not exist." }
    if ($drive.DriveType -ne 3 -or $drive.FileSystem -ne 'NTFS') {
        Stop-Build -Code 10014 -Message "Drive $letter ($($drive.FileSystem)) cannot hold the temporary files: a local NTFS disk is required. Move the script or use -WorkPath."
    }
    if (($drive.FreeSpace / 1GB) -lt $MinimumFreeSpaceGB) { Stop-Build -Code 10014 -Message "$MinimumFreeSpaceGB GB of free space are required on $letter." }
    if ($Path.Length -gt $WorkPathLengthWarning) {
        Write-BuildLog -Level WARN -Message "The temporary folder has a long path ($($Path.Length) characters). If driver extraction fails, move the script to a shorter path."
    }
    foreach ($name in 'OneDrive', 'OneDriveCommercial', 'OneDriveConsumer') {
        $cloud = [Environment]::GetEnvironmentVariable($name)
        if ($cloud -and $Path.StartsWith($cloud.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) {
            Write-BuildLog -Level WARN -Message 'The temporary folder is inside OneDrive, which will try to sync it. Moving the script to another folder is recommended.'
            break
        }
    }
}

function Remove-RunFolder {
    # Deletes a run-* folder. Retries because DISM or antivirus software can hold files for a few seconds.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$Path)
    for ($attempt = 1; $attempt -le 3 -and (Test-Path -LiteralPath $Path); $attempt++) {
        if ($attempt -gt 1) { Start-Sleep -Seconds 2 }
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Clear-StaleRun {
    # Leftovers from an interrupted run (power loss, closed window). The mutex guarantees no other run is active.
    param([string]$Path, [string]$Current)
    $currentName = Split-Path -Path $Current -Leaf
    foreach ($folder in @(Get-ChildItem -LiteralPath $Path -Directory | Where-Object { $_.Name -match '^run-[0-9a-f]{8}$' -and $_.Name -ne $currentName })) {
        Write-BuildLog -Message "Deleting leftovers from a previous run: $($folder.Name)"
        foreach ($name in 'mount', 'temp\os', 'temp\winpe') {
            $mounted = Join-Path $folder.FullName $name
            if (Test-Path -LiteralPath $mounted) { Invoke-Dism -ArgumentList '/Unmount-Image', "/MountDir:$mounted", '/Discard' -AllowFailure | Out-Null }
        }
        Remove-RunFolder -Path $folder.FullName
    }
}

function Mount-Wim {
    param([string]$ImageFile, [int]$Index, [string]$Path, [switch]$ReadOnly)
    New-Item -Path $Path -ItemType Directory -Force | Out-Null
    $arguments = @('/Mount-Image', "/ImageFile:$ImageFile", "/Index:$Index", "/MountDir:$Path")
    if ($ReadOnly) { $arguments += '/ReadOnly' }
    [void]$script:MountedPath.Add($Path)
    Invoke-Dism -ArgumentList $arguments | Out-Null
}

function Dismount-Wim {
    param([string]$Path, [switch]$Commit, [switch]$AllowFailure)
    $mode = if ($Commit) { '/Commit' } else { '/Discard' }
    $result = Invoke-Dism -ArgumentList '/Unmount-Image', "/MountDir:$Path", $mode -AllowFailure:$AllowFailure
    # If the mount had failed, the folder is empty and there is nothing left to unmount.
    $empty = -not (Get-ChildItem -LiteralPath $Path -Force -ErrorAction SilentlyContinue | Select-Object -First 1)
    if ($result.Success -or $empty) { $script:MountedPath.Remove($Path) }
}

function Get-HashAlgorithmName {
    param([Parameter(Mandatory = $true)] [string]$Hash)
    switch ($Hash.Length) {
        32 { 'MD5' }
        40 { 'SHA1' }
        64 { 'SHA256' }
        128 { 'SHA512' }
        default { throw "Unrecognized hash length: $($Hash.Length)" }
    }
}

function Assert-FileHash {
    param([string]$Path, [string]$Expected)
    $algorithm = Get-HashAlgorithmName -Hash $Expected
    $actual = Get-HashText -Path $Path -Algorithm $algorithm
    if ($actual -ne $Expected) {
        Stop-Build -Code 10009 -Message "$algorithm hash mismatch in $(Split-Path -Path $Path -Leaf). Expected: $Expected. Actual: $actual"
    }
    Write-BuildLog -Message "$algorithm hash verified: $(Split-Path -Path $Path -Leaf)"
}

function Assert-FileSignature {
    param([string]$Path, [string]$SignerPattern)
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    $subject = if ($signature.SignerCertificate) { $signature.SignerCertificate.Subject } else { '(not signed)' }
    if ($signature.Status -ne 'Valid' -or $subject -notmatch $SignerPattern) {
        Stop-Build -Code 10009 -Message "Invalid signature on $(Split-Path -Path $Path -Leaf): $($signature.Status), $subject"
    }
    $sha256 = Get-HashText -Path $Path -Algorithm SHA256
    Write-BuildLog -Message "Signature verified: $(Split-Path -Path $Path -Leaf) | SHA256 $sha256"
}

function Save-RemoteFile {
    # BITS first; WebClient as a fallback.
    param([Parameter(Mandatory = $true)] [string]$Uri, [Parameter(Mandatory = $true)] [string]$Destination)
    Write-BuildLog -Message "Downloading $Uri"
    try {
        Import-Module -Name BitsTransfer -ErrorAction Stop
        Start-BitsTransfer -Source $Uri -Destination $Destination -ErrorAction Stop
    } catch {
        Write-BuildLog -Level DEBUG -Message "BITS is not available for this download ($($_.Exception.Message)). Using WebClient."
        $client = New-Object System.Net.WebClient
        try {
            $client.Headers.Add('User-Agent', 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)')
            $client.DownloadFile($Uri, $Destination)
        } catch {
            Stop-Build -Code 10008 -Message "Could not download $Uri : $($_.Exception.Message)"
        } finally { $client.Dispose() }
    }
    if (-not (Test-Path -LiteralPath $Destination) -or (Get-Item -LiteralPath $Destination).Length -eq 0) {
        Stop-Build -Code 10008 -Message "The download is empty: $Uri"
    }
}

function Expand-CabFile {
    param([string]$Path, [string]$Destination)
    New-Item -Path $Destination -ItemType Directory -Force | Out-Null
    Invoke-NativeCommand -FilePath (Join-Path $env:SystemRoot 'System32\expand.exe') -ArgumentList $Path, '-F:*', $Destination | Out-Null
}

function Copy-FileToImage {
    # Robocopy in backup mode: allows replacing TrustedInstaller files in the mounted image.
    param([string]$SourceDirectory, [string[]]$FileName, [string]$Destination)
    $arguments = @($SourceDirectory, $Destination) + $FileName + @('/B', '/IS', '/IT', '/R:1', '/W:1', '/NP', '/NJH', '/NJS')
    Invoke-NativeCommand -FilePath (Join-Path $env:SystemRoot 'System32\robocopy.exe') -ArgumentList $arguments -SuccessCode (0..7) | Out-Null
}
#endregion

#region File hash (this block is identical in Win-Install.ps1, New-CustomWinPE.ps1, and Manage-ImageSigning.ps1)
function Get-HashText {
    # The same text as the Hash property of Get-FileHash, but faster with large files: it reads 1 MB at a time, and the next part is read while the
    # previous one is hashed. In Windows PowerShell 5.1 it uses the cryptography of Windows (CNG). Path must be a full path.
    param([Parameter(Mandatory = $true)] [string]$Path, [string]$Algorithm = 'SHA256')
    $size = 1MB
    $type = if ($PSVersionTable.PSVersion.Major -lt 6) { "System.Security.Cryptography.${Algorithm}Cng" -as [type] } else { $null }
    $hasher = if ($type) { [Activator]::CreateInstance($type) } else { [Security.Cryptography.HashAlgorithm]::Create($Algorithm) }   # RIPEMD160 has no CNG class
    if (-not $hasher) { throw "Hash algorithm not available: $Algorithm" }
    $stream = $null
    try {
        $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 4096, [IO.FileOptions]::SequentialScan)
        $current = New-Object byte[] $size; $next = New-Object byte[] $size
        $count = $stream.Read($current, 0, $size)
        while ($count -gt 0) {
            $reading = $stream.ReadAsync($next, 0, $size)
            [void]$hasher.TransformBlock($current, 0, $count, $null, 0)
            $count = $reading.GetAwaiter().GetResult()
            $current, $next = $next, $current
        }
        [void]$hasher.TransformFinalBlock($current, 0, 0)
        [BitConverter]::ToString($hasher.Hash).Replace('-', '')
    } finally {
        if ($stream) { $stream.Dispose() }
        $hasher.Dispose()
    }
}
#endregion

#region Drivers
function Get-HardwareIdCoverage {
    # Tells whether a set of INF texts covers a hardware ID, either generically or by vendor (SUBSYS).
    param(
        [Parameter(Mandatory = $true)] [string]$HardwareId,
        [AllowEmptyCollection()] [string[]]$InfText = @(),
        [string[]]$Vendor = @()
    )
    $escaped = [regex]::Escape($HardwareId)
    $generic = $false
    $found = @()
    foreach ($text in $InfText) {
        if ($text -match "(?i)$escaped(?![0-9A-F])(?!&SUBSYS_)") { $generic = $true }
        foreach ($match in [regex]::Matches($text, "(?i)$escaped&SUBSYS_[0-9A-F]{4}([0-9A-F]{4})")) {
            $found += $match.Groups[1].Value.ToUpperInvariant()
        }
    }
    $found = @($found | Sort-Object -Unique)
    $missing = @($Vendor | Where-Object { $found -notcontains $_.ToUpperInvariant() })
    New-Object psobject -Property @{
        HardwareId    = $HardwareId
        Generic       = $generic
        Vendors       = @($Vendor | Where-Object { $found -contains $_.ToUpperInvariant() })
        MissingVendor = $missing
        Covered       = ($generic -or ($Vendor.Count -gt 0 -and $missing.Count -eq 0))
    }
}

function Get-InfText {
    # Contents of the amd64 INF files in a folder, without comments.
    param([string]$Path)
    foreach ($inf in @(Get-ChildItem -LiteralPath $Path -Filter '*.inf' -Recurse -File -ErrorAction SilentlyContinue)) {
        $text = [IO.File]::ReadAllText($inf.FullName, [Text.Encoding]::Default)   # Without a byte order mark: ANSI in 5.1
        if ($text -and $text -match '(?i)NTamd64') { [regex]::Replace($text, '(?m);.*$', '') }
    }
}

function ConvertFrom-CatalogHtml {
    # Extracts the result rows from Microsoft Update Catalog.
    param([Parameter(Mandatory = $true)] [string]$Html)
    foreach ($row in ($Html -split '(?i)<tr\b')) {
        if ($row -notmatch '(?i)flatBlueButtonDownload|value="Download"') { continue }
        $cells = @([regex]::Matches($row, '(?is)<td\b[^>]*>(.*?)</td>') | ForEach-Object {
                [Net.WebUtility]::HtmlDecode(([regex]::Replace($_.Groups[1].Value, '(?s)<[^>]+>', ' ') -replace '\s+', ' ')).Trim()
            })
        if ($cells.Count -lt 7) { continue }
        $button = [regex]::Match($row, '(?is)<input\b[^>]*>(?!.*<input\b)').Value
        $guid = [regex]::Match($button, '(?i)[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}').Value
        if (-not $guid) { continue }
        $date = [datetime]::MinValue
        [void][datetime]::TryParse($cells[4], [Globalization.CultureInfo]::GetCultureInfo('en-US'), [Globalization.DateTimeStyles]::None, [ref]$date)
        New-Object psobject -Property @{
            Guid = $guid; Title = $cells[1]; Products = $cells[2]; Classification = $cells[3]; Date = $date; Version = $cells[5]; Size = $cells[6]
        }
    }
}

function Get-CatalogDriver {
    # Network results for a hardware ID, newest to oldest, without repeating version and size.
    param([string]$HardwareId)
    $uri = '{0}/Search.aspx?q={1}' -f $MicrosoftCatalogUrl.TrimEnd('/'), [Uri]::EscapeDataString($HardwareId)
    $response = Invoke-WebRequest -Uri $uri -UseBasicParsing -TimeoutSec 120
    $rows = @(ConvertFrom-CatalogHtml -Html $response.Content | Where-Object { $_.Classification -match 'Network' })
    $match = @($rows | Where-Object { $_.Products -match $CatalogProductPattern })
    if ($match.Count -eq 0) { $match = @($rows | Where-Object { $_.Products -match 'Windows 1[01]' }) }
    $match | Sort-Object -Property Date -Descending | Group-Object -Property Version, Size | ForEach-Object { $_.Group[0] } |
        Sort-Object -Property Date -Descending
}

function Get-CatalogDownloadUrl {
    param([string]$Guid)
    $body = @{ updateIDs = '[{{"size":0,"updateID":"{0}","uidInfo":"{0}"}}]' -f $Guid }
    $response = Invoke-WebRequest -Uri ('{0}/DownloadDialog.aspx' -f $MicrosoftCatalogUrl.TrimEnd('/')) -Method Post -Body $body -UseBasicParsing -TimeoutSec 120
    foreach ($match in [regex]::Matches($response.Content, 'https?://[^''"\s]+\.cab')) {
        if (([Uri]$match.Value).Host -match '\.(microsoft|windowsupdate)\.com$') { $match.Value }
    }
}

function Save-DellDriver {
    param([string]$DownloadDirectory, [string]$Destination)
    $catalogCab = Join-Path $DownloadDirectory 'DriverPackCatalog.cab'
    Save-RemoteFile -Uri $DellCatalogUrl -Destination $catalogCab
    Assert-FileSignature -Path $catalogCab -SignerPattern 'Dell'
    $catalogDirectory = Join-Path $DownloadDirectory 'DellCatalog'
    New-Item -Path $catalogDirectory -ItemType Directory -Force | Out-Null
    # Form documented by Dell: destination with a file name. Using -F:* with a folder did not produce the XML.
    $xmlPath = Join-Path $catalogDirectory 'DriverPackCatalog.xml'
    $result = Invoke-NativeCommand -FilePath (Join-Path $env:SystemRoot 'System32\expand.exe') -ArgumentList $catalogCab, $xmlPath
    if (-not (Test-Path -LiteralPath $xmlPath)) {
        Stop-Build -Code 10008 -Message "Could not extract the XML from the Dell catalog. expand output: $($result.Output -join ' | ')"
    }
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load($xmlPath)

    $pack = $xml.SelectNodes("//*[local-name()='DriverPackage']") |
        Where-Object { $_.GetAttribute('type') -eq 'WinPE' -and $_.GetAttribute('path') -match 'WinPE11' } |
        Sort-Object -Property { [datetime]$_.GetAttribute('dateTime') } -Descending | Select-Object -First 1
    if (-not $pack) { Stop-Build -Code 10008 -Message 'The WinPE 11 pack was not found in the Dell catalog.' }

    $base = $xml.DocumentElement.GetAttribute('baseLocation')
    if (-not $base) { $base = 'downloads.dell.com' }
    $base = ($base -replace '^\w+://', '').TrimEnd('/')
    $relative = $pack.GetAttribute('path').TrimStart('/')
    Write-BuildLog -Message "Dell WinPE pack: $(Split-Path -Path $relative -Leaf) ($($pack.GetAttribute('dellVersion')))"
    $packFile = Join-Path $DownloadDirectory (Split-Path -Path $relative -Leaf)
    Save-RemoteFile -Uri "https://$base/$relative" -Destination $packFile

    # Dell publishes only MD5, but inside a signed catalog. Without a hash, the package signature is required.
    $md5 = $pack.GetAttribute('hashMD5')
    if ($md5) { Assert-FileHash -Path $packFile -Expected $md5 }
    else { Assert-FileSignature -Path $packFile -SignerPattern 'Dell' }
    Expand-CabFile -Path $packFile -Destination $Destination
    Get-ChildItem -LiteralPath $Destination -Directory -Recurse | Where-Object { $_.Name -eq 'x86' } |
        ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force }
}

function Save-IntelWifiDriver {
    param([string]$DownloadDirectory, [string]$Destination)
    $zip = Join-Path $DownloadDirectory 'IntelWifi.zip'
    Save-RemoteFile -Uri $IntelWifiUrl -Destination $zip
    Assert-FileHash -Path $zip -Expected $IntelWifiHash
    # Expand-Archive does the same, but is very slow in Windows PowerShell 5.1. Destination is always a new folder.
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $Destination)
}

function Save-CatalogDriver {
    # Completes, by hardware ID, what the previous packages do not cover. Individual failures do not abort.
    param([string[]]$HardwareId, [string]$DownloadDirectory, [string]$Destination, [AllowEmptyCollection()] [string[]]$KnownInfText)
    $infText = New-Object System.Collections.ArrayList
    foreach ($text in $KnownInfText) { [void]$infText.Add($text) }
    $seen = @{}
    foreach ($id in $HardwareId) {
        if ((Get-HardwareIdCoverage -HardwareId $id -InfText $infText.ToArray() -Vendor $TargetSubsystemVendor).Covered) { continue }
        try {
            Write-BuildLog -Message "Searching Microsoft Update Catalog for a driver: $id"
            foreach ($driver in @(Get-CatalogDriver -HardwareId $id | Select-Object -First $MaxCandidatePerHardwareId)) {
                $url = Get-CatalogDownloadUrl -Guid $driver.Guid | Select-Object -First 1
                if (-not $url -or $seen.ContainsKey($url)) { continue }
                $seen[$url] = $true
                $cab = Join-Path $DownloadDirectory ('{0}.cab' -f $driver.Guid)
                Save-RemoteFile -Uri $url -Destination $cab
                # The name ends in _<SHA1>.cab and arrives over HTTPS, even if the download uses HTTP.
                # DISM also rejects unsigned drivers (/ForceUnsigned is never used).
                if ($url -match '_([0-9a-fA-F]{40})\.cab$') { Assert-FileHash -Path $cab -Expected $Matches[1] }
                else { Assert-FileSignature -Path $cab -SignerPattern 'Microsoft' }

                $target = Join-Path $Destination $driver.Guid
                Expand-CabFile -Path $cab -Destination $target
                Remove-Item -LiteralPath $cab -Force
                $newText = @(Get-InfText -Path $target)
                $before = Get-HardwareIdCoverage -HardwareId $id -InfText $infText.ToArray() -Vendor $TargetSubsystemVendor
                $after = Get-HardwareIdCoverage -HardwareId $id -InfText (@($infText.ToArray()) + $newText) -Vendor $TargetSubsystemVendor
                if (-not $after.Generic -and $after.MissingVendor.Count -ge $before.MissingVendor.Count) {
                    Remove-Item -LiteralPath $target -Recurse -Force   # Adds nothing for the vendors of interest
                    continue
                }
                foreach ($text in $newText) { [void]$infText.Add($text) }
                Write-BuildLog -Message "Added: $($driver.Title)"
                if ($after.Covered) { break }
            }
        } catch {
            $script:ExitCode = 0
            Write-BuildLog -Level WARN -Message "$id skipped: $($_.Exception.Message)"
        }
    }
}

function Add-DriverToImage {
    param([string]$MountPath, [string]$DriverPath)
    $total = @(Get-ChildItem -LiteralPath $DriverPath -Filter '*.inf' -Recurse -File).Count
    if ($total -eq 0) { return }
    Write-BuildLog -Message "Injecting drivers from $(Split-Path -Path $DriverPath -Leaf) ($total INF)"
    $result = Invoke-Dism -ArgumentList "/Image:$MountPath", '/Add-Driver', "/Driver:$DriverPath", '/Recurse' -AllowFailure
    if (-not $result.Success) {
        # DISM adds the valid ones and returns an error if any fails: failures are reported without aborting.
        $failed = @($result.Output | Where-Object { $_ -match '(?i)\.inf' -and $_ -match '(?i)error|fail' })
        Write-BuildLog -Level WARN -Message "Some drivers from $(Split-Path -Path $DriverPath -Leaf) were not added ($($failed.Count) reported). See the log."
    }
}
#endregion

#region ADK, base image, and media
function Get-AdkPath {
    $root = $null
    foreach ($key in 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows Kits\Installed Roots', 'HKLM:\SOFTWARE\Microsoft\Windows Kits\Installed Roots') {
        $item = Get-ItemProperty -Path $key -Name KitsRoot10 -ErrorAction SilentlyContinue
        if ($item) { $root = Join-Path $item.KitsRoot10 'Assessment and Deployment Kit'; break }
    }
    if (-not $root) { return $null }
    $paths = @{
        Dism       = Join-Path $root 'Deployment Tools\amd64\DISM\dism.exe'
        Oscdimg    = Join-Path $root 'Deployment Tools\amd64\Oscdimg\oscdimg.exe'
        WinPeWim   = Join-Path $root 'Windows Preinstallation Environment\amd64\en-us\winpe.wim'
        Media      = Join-Path $root 'Windows Preinstallation Environment\amd64\Media'
        Components = Join-Path $root 'Windows Preinstallation Environment\amd64\WinPE_OCs'
    }
    foreach ($value in $paths.Values) { if (-not (Test-Path -LiteralPath $value)) { return $null } }
    New-Object psobject -Property $paths
}

function Wait-WindowsInstaller {
    # Waits for Windows Installer to release its global mutex.
    $limit = (Get-Date).AddMinutes($InstallerBusyTimeoutMin)
    while ($true) {
        $busy = $false
        $installerMutex = $null
        try {
            $installerMutex = [Threading.Mutex]::OpenExisting('Global\_MSIExecute')
            if ($installerMutex.WaitOne(0)) { $installerMutex.ReleaseMutex() } else { $busy = $true }
        } catch [Threading.WaitHandleCannotBeOpenedException] {
            $busy = $false   # Does not exist: nothing is being installed
        } catch {
            $busy = $true
        } finally { if ($installerMutex) { $installerMutex.Dispose() } }
        if (-not $busy) { return }
        if ((Get-Date) -ge $limit) { Stop-Build -Code 10005 -Message 'Windows Installer is still busy.' }
        Write-BuildLog -Message 'Windows Installer is busy. Retrying in 15 s.'
        Start-Sleep -Seconds 15
    }
}

function Install-AdkPackage {
    param([string]$DownloadDirectory)
    $packages = @(
        @{ Url = $AdkSetupUrl; Hash = $AdkSetupSha256; File = 'adksetup.exe'; Feature = 'OptionId.DeploymentTools' },
        @{ Url = $AdkWinPeSetupUrl; Hash = $AdkWinPeSetupSha256; File = 'adkwinpesetup.exe'; Feature = 'OptionId.WindowsPreinstallationEnvironment' }
    )
    foreach ($package in $packages) {
        $file = Join-Path $DownloadDirectory $package.File
        Save-RemoteFile -Uri $package.Url -Destination $file
        if ($package.Hash) { Assert-FileHash -Path $file -Expected $package.Hash }
        Assert-FileSignature -Path $file -SignerPattern 'O=Microsoft Corporation'
        Wait-WindowsInstaller
        Write-BuildLog -Message "Installing $($package.File)"
        $process = Start-Process -FilePath $file -ArgumentList '/quiet', '/norestart', '/ceip', 'off', '/features', $package.Feature -Wait -PassThru
        if (@(0, 3010) -notcontains $process.ExitCode) {
            Stop-Build -Code 10004 -Message "$($package.File) exited with code $($process.ExitCode)."
        }
    }
}

function Get-DefaultLanguage {
    # Default language of the image in lowercase (es-mx, en-us...).
    param([Parameter(Mandatory = $true)] [psobject]$ImageInfo)
    $languages = @($ImageInfo.Languages | ForEach-Object { [string]$_ })
    $selected = $languages | Where-Object { $_ -match '\(' } | Select-Object -First 1   # "es-MX (Default)"
    if (-not $selected) {
        $index = 0
        if ($ImageInfo.PSObject.Properties['DefaultLanguageIndex']) { $index = [int]$ImageInfo.DefaultLanguageIndex }
        if ($index -lt 0 -or $index -ge $languages.Count) { $index = 0 }
        $selected = $languages[$index]
    }
    [regex]::Match($selected, '^[\w\-]+').Value.ToLowerInvariant()
}

function Export-BaseImage {
    # Leaves base.wim in $Destination and, if the source is a Windows image, its DLLs and curl.exe in $FileDirectory.
    param([string]$Destination, [string]$FileDirectory, [string]$TempDirectory)
    $systemFiles = @('curl.exe', 'dmcmnutils.dll', 'mdmpostprocessevaluator.dll', 'mdmregistration.dll')
    $hostSystem = Join-Path $env:SystemRoot 'System32'
    $isoMounted = $null
    $systemSource = $hostSystem
    try {
        if (-not $WinReSource) {
            # The path in the command output is not translated, unlike the rest of the text.
            $info = Invoke-NativeCommand -FilePath (Join-Path $hostSystem 'reagentc.exe') -ArgumentList '/info' -AllowFailure
            $location = [regex]::Match(($info.Output -join "`n"), '(?i)\\\\\?\\GLOBALROOT\\device\\harddisk\d+\\partition\d+\\[^\r\n]+').Value.Trim()
            if ($location) { $source = $location.TrimEnd('\') + '\winre.wim' }
            else {
                $source = Join-Path $hostSystem 'Recovery\Winre.wim'
                if (-not [IO.File]::Exists($source)) {
                    Stop-Build -Code 10006 -Message 'This computer has no WinRE available. Specify -WinReSource with a Windows 11 ISO, install.wim, or winre.wim.'
                }
            }
            Write-BuildLog -Message "Base image: WinRE from this computer ($source)"
            Invoke-Dism -ArgumentList '/Export-Image', "/SourceImageFile:$source", '/SourceIndex:1', "/DestinationImageFile:$Destination" | Out-Null
        } else {
            $image = (Resolve-Path -LiteralPath $WinReSource).ProviderPath
            if ($image -match '\.iso$') {
                $isoMounted = $image
                $volume = Mount-DiskImage -ImagePath $image -Access ReadOnly -PassThru | Get-Volume
                $candidates = @('install.wim', 'install.esd' | ForEach-Object { '{0}:\sources\{1}' -f $volume.DriveLetter, $_ } | Where-Object { Test-Path -LiteralPath $_ })
                if ($candidates.Count -eq 0) { Stop-Build -Code 10006 -Message 'The ISO does not contain sources\install.wim or install.esd.' }
                $image = $candidates[0]
            }
            $details = Get-WindowsImage -ImagePath $image -Index 1
            if ($details.InstallationType -eq 'WindowsPE') {
                Write-BuildLog -Message "Base image: $image"
                Invoke-Dism -ArgumentList '/Export-Image', "/SourceImageFile:$image", '/SourceIndex:1', "/DestinationImageFile:$Destination" | Out-Null
            } else {
                Write-BuildLog -Message "Extracting WinRE from $image (index $InstallImageIndex)"
                $index = $InstallImageIndex
                if ($image -match '\.esd$') {
                    # An ESD cannot be mounted: it is converted to WIM first.
                    $converted = Join-Path $TempDirectory 'install.wim'
                    Invoke-Dism -ArgumentList '/Export-Image', "/SourceImageFile:$image", "/SourceIndex:$index", "/DestinationImageFile:$converted", '/Compress:fast' | Out-Null
                    $image = $converted; $index = 1
                }
                $mount = Join-Path $TempDirectory 'os'
                Mount-Wim -ImageFile $image -Index $index -Path $mount -ReadOnly
                $winRe = Join-Path $mount 'Windows\System32\Recovery\Winre.wim'
                if (-not [IO.File]::Exists($winRe)) { Stop-Build -Code 10006 -Message 'The Windows image does not contain Winre.wim.' }
                Invoke-Dism -ArgumentList '/Export-Image', "/SourceImageFile:$winRe", '/SourceIndex:1', "/DestinationImageFile:$Destination" | Out-Null
                $systemSource = Join-Path $mount 'Windows\System32'
            }
        }
        foreach ($name in $systemFiles) {
            $file = Join-Path $systemSource $name
            if (Test-Path -LiteralPath $file) { Copy-Item -LiteralPath $file -Destination $FileDirectory }
        }
    } finally {
        foreach ($path in @($script:MountedPath)) { Dismount-Wim -Path $path -AllowFailure }
        if ($isoMounted) { Dismount-DiskImage -ImagePath $isoMounted | Out-Null }
    }
}

function Add-OptionalComponent {
    param([string]$MountPath, [string]$ComponentPath, [string]$Language)
    $required = @('WinPE-WMI', 'WinPE-NetFx', 'WinPE-Scripting', 'WinPE-PowerShell')
    foreach ($component in $OptionalComponent) {
        $files = @(
            (Join-Path $ComponentPath "$component.cab"),
            (Join-Path $ComponentPath ('{0}\{1}_{0}.cab' -f $Language, $component))
        )
        Write-BuildLog -Message "Component: $component ($Language)"
        foreach ($file in $files) {
            if (-not (Test-Path -LiteralPath $file)) {
                Write-BuildLog -Level WARN -Message "Not found in the ADK: $file"
                continue
            }
            $result = Invoke-Dism -ArgumentList "/Image:$MountPath", '/Add-Package', "/PackagePath:$file" -AllowFailure
            if (-not $result.Success) {
                $message = '{0}: DISM returned 0x{1:X8}' -f (Split-Path -Path $file -Leaf), $result.ExitCode
                if ($required -contains $component) { Stop-Build -Code 10010 -Message $message }
                Write-BuildLog -Level WARN -Message $message
            }
        }
    }
}

function Add-BootFile {
    # winpeshl.ini, startnet.cmd, boot script, and its configuration.
    param([string]$MountPath, [string]$StagingDirectory)
    $utf8Bom = New-Object Text.UTF8Encoding($true)
    $ascii = [Text.Encoding]::ASCII
    $config = @{
        InstallScriptPath = $InstallScriptPath
        WifiProfileRelativePath   = $WifiProfileRelativePath.TrimEnd('\')
        WifiMode                  = $WifiMode
        PostInstallAction         = $PostInstallAction
        EthernetTimeoutSec        = $EthernetTimeoutSec
        WifiTimeoutSec            = $WifiTimeoutSec
        MediaTimeoutSec           = $MediaTimeoutSec
        FixedDiskDelaySec         = $FixedDiskDelaySec
        RemovableOnly             = [bool]$RemovableOnly
    } | ConvertTo-Json
    # WinRE comes with a winpeshl.ini that opens the recovery environment: it is replaced.
    $winpeshl = "[LaunchApps]`r`n%SYSTEMROOT%\System32\cmd.exe, /k %SYSTEMROOT%\System32\startnet.cmd`r`n"
    $startnet = "@echo off`r`nwpeinit`r`npowershell.exe -NoProfile -ExecutionPolicy Bypass -File %SYSTEMROOT%\System32\Start-WinPE.ps1`r`n"
    [IO.File]::WriteAllText((Join-Path $StagingDirectory 'winpeshl.ini'), $winpeshl, $ascii)
    [IO.File]::WriteAllText((Join-Path $StagingDirectory 'startnet.cmd'), $startnet, $ascii)
    [IO.File]::WriteAllText((Join-Path $StagingDirectory 'WinPEBoot.json'), $config, $utf8Bom)
    [IO.File]::WriteAllText((Join-Path $StagingDirectory 'Start-WinPE.ps1'), ($script:BootScript -replace "`r?`n", "`r`n"), $utf8Bom)
    $names = @(Get-ChildItem -LiteralPath $StagingDirectory -File | ForEach-Object { $_.Name })
    Copy-FileToImage -SourceDirectory $StagingDirectory -FileName $names -Destination (Join-Path $MountPath 'Windows\System32')
}

function Assert-BootImage {
    param([string]$MountPath)
    $system = Join-Path $MountPath 'Windows\System32'
    $expected = @('WindowsPowerShell\v1.0\powershell.exe', 'curl.exe', 'startnet.cmd', 'winpeshl.ini', 'Start-WinPE.ps1', 'WinPEBoot.json')
    if (-not $NoWifi) { $expected += @('wlansvc.dll', 'dmcmnutils.dll', 'mdmregistration.dll') }
    $missing = @($expected | Where-Object { -not (Test-Path -LiteralPath (Join-Path $system $_)) })
    if ($missing.Count -gt 0) { Stop-Build -Code 10011 -Message "Files missing from the image: $($missing -join ', ')" }
    if ((Get-Content -LiteralPath (Join-Path $system 'winpeshl.ini') -Raw) -notmatch 'startnet\.cmd') {
        Stop-Build -Code 10011 -Message 'winpeshl.ini was not replaced correctly.'
    }
}

function Set-MediaBootSignature {
    # CA2023: same files used by Microsoft's Make2023BootableMedia.ps1. Returns the UEFI boot sector for the ISO.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$MediaPath, [psobject]$Adk, [string]$TempDirectory)
    $oscdimgDirectory = Split-Path -Path $Adk.Oscdimg -Parent
    $loader = Join-Path $MediaPath 'EFI\Boot\bootx64.efi'
    $bootSector = Join-Path $TempDirectory 'efisys.bin'
    if ($BootSignature -eq 'CA2011') {
        Copy-Item -LiteralPath (Join-Path $oscdimgDirectory 'efisys.bin') -Destination $bootSector
    } else {
        $mount = Join-Path $TempDirectory 'winpe'
        Mount-Wim -ImageFile $Adk.WinPeWim -Index 1 -Path $mount -ReadOnly
        try {
            $boot = Join-Path $mount 'Windows\Boot'
            if (-not (Test-Path -LiteralPath (Join-Path $boot 'EFI_EX\bootmgfw_EX.efi'))) {
                Stop-Build -Code 10003 -Message 'This ADK does not include the files signed with Windows UEFI CA 2023. Update the ADK.'
            }
            Copy-Item -LiteralPath (Join-Path $boot 'EFI_EX\bootmgfw_EX.efi') -Destination $loader -Force
            if (Test-Path -LiteralPath (Join-Path $boot 'EFI_EX\bootmgr_EX.efi')) {
                Copy-Item -LiteralPath (Join-Path $boot 'EFI_EX\bootmgr_EX.efi') -Destination (Join-Path $MediaPath 'bootmgr.efi') -Force
            }
            $fonts = Join-Path $MediaPath 'EFI\Microsoft\Boot\Fonts'
            New-Item -Path $fonts -ItemType Directory -Force | Out-Null
            foreach ($font in @(Get-ChildItem -Path (Join-Path $boot 'Fonts_EX\*.ttf') -ErrorAction SilentlyContinue)) {
                Copy-Item -LiteralPath $font.FullName -Destination (Join-Path $fonts ($font.Name -replace '_EX', '')) -Force
            }
            $candidates = @((Join-Path $boot 'DVD_EX\EFI\en-US\efisys_EX.bin'), (Join-Path $oscdimgDirectory 'efisys_EX.bin'))
            $sector = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
            if ($sector) { Copy-Item -LiteralPath $sector -Destination $bootSector -Force }
            elseif ($OutputType -contains 'Iso') { Stop-Build -Code 10012 -Message 'efisys_EX.bin was not found for the ISO with the CA2023 signature.' }
        } finally { Dismount-Wim -Path $mount -AllowFailure }
    }
    $certificate = (Get-AuthenticodeSignature -LiteralPath $loader).SignerCertificate
    $issuer = if ($certificate) { $certificate.Issuer } else { 'unknown' }
    Write-BuildLog -Message "Issuer of the bootx64.efi signature: $issuer"
    $pattern = if ($BootSignature -eq 'CA2023') { 'UEFI CA 2023' } else { 'PCA 2011' }
    if ($issuer -notmatch $pattern) { Write-BuildLog -Level WARN -Message "$BootSignature was requested but the issuer is: $issuer" }
    $bootSector
}

function Invoke-IsoBuild {
    param([string]$MediaPath, [string]$BootSector, [string]$OscdimgPath, [string]$TempDirectory)
    $biosSector = Join-Path $TempDirectory 'etfsboot.com'
    Copy-Item -LiteralPath (Join-Path (Split-Path -Path $OscdimgPath -Parent) 'etfsboot.com') -Destination $biosSector
    $temporary = Join-Path $TempDirectory 'output.iso'
    # Relative paths: -bootdata uses commas and # as separators and does not handle paths with spaces well.
    $bootData = '-bootdata:2#p0,e,b{0}#pEF,e,b{1}' -f (Split-Path -Path $biosSector -Leaf), (Split-Path -Path $BootSector -Leaf)
    $mediaRelative = Join-Path '..' (Split-Path -Path $MediaPath -Leaf)
    Push-Location -LiteralPath $TempDirectory
    try {
        $result = Invoke-NativeCommand -FilePath $OscdimgPath -ArgumentList "-l$VolumeLabel", $bootData, '-m', '-o', '-u2', '-udfver102', $mediaRelative, 'output.iso' -AllowFailure
    } finally { Pop-Location }
    if (-not $result.Success) { Stop-Build -Code 10012 -Message "oscdimg exited with code $($result.ExitCode)." }
    $iso = Join-Path $OutputPath $IsoName
    Move-Item -LiteralPath $temporary -Destination $iso -Force
    $hash = Get-HashText -Path $iso -Algorithm SHA256
    Write-BuildLog -Message "ISO: $iso | SHA256 $hash"
}

function Get-UsbTarget {
    # Accepts only USB disks that are not system or boot disks.
    $disk = Get-Disk -Number $UsbDiskNumber -ErrorAction SilentlyContinue
    if (-not $disk) { Stop-Build -Code 10013 -Message "Disk $UsbDiskNumber does not exist." }
    if ([string]$disk.BusType -ne 'USB' -or $disk.IsSystem -or $disk.IsBoot) {
        Stop-Build -Code 10013 -Message "Disk $UsbDiskNumber ($($disk.FriendlyName)) is not an external USB drive. Operation refused."
    }
    if ($disk.Size -lt (($UsbBootPartitionMB + 1024) * 1MB)) { Stop-Build -Code 10013 -Message 'The USB drive is too small.' }
    $disk
}

function Invoke-UsbBuild {
    # MBR with FAT32 (UEFI boot) + NTFS (installation script and images larger than 4 GB).
    param([string]$MediaPath)
    try {
        $disk = Get-UsbTarget
        if ($disk.IsReadOnly) { Set-Disk -Number $UsbDiskNumber -IsReadOnly $false }
        if ($disk.PartitionStyle -ne 'RAW') { Clear-Disk -Number $UsbDiskNumber -RemoveData -RemoveOEM -Confirm:$false }
        if ((Get-Disk -Number $UsbDiskNumber).PartitionStyle -eq 'RAW') { Initialize-Disk -Number $UsbDiskNumber -PartitionStyle MBR }
        elseif ((Get-Disk -Number $UsbDiskNumber).PartitionStyle -ne 'MBR') { Set-Disk -Number $UsbDiskNumber -PartitionStyle MBR }

        $bootPartition = New-Partition -DiskNumber $UsbDiskNumber -Size ($UsbBootPartitionMB * 1MB) -IsActive -AssignDriveLetter
        Format-Volume -Partition $bootPartition -FileSystem FAT32 -NewFileSystemLabel $VolumeLabel -Confirm:$false | Out-Null
        $dataPartition = New-Partition -DiskNumber $UsbDiskNumber -UseMaximumSize -AssignDriveLetter
        Format-Volume -Partition $dataPartition -FileSystem NTFS -NewFileSystemLabel 'WINPE-DATA' -Confirm:$false | Out-Null
        $bootRoot = '{0}:\' -f (Get-Partition -DiskNumber $UsbDiskNumber -PartitionNumber $bootPartition.PartitionNumber).DriveLetter
        $dataRoot = '{0}:\' -f (Get-Partition -DiskNumber $UsbDiskNumber -PartitionNumber $dataPartition.PartitionNumber).DriveLetter
    } catch {
        if ($script:ExitCode -eq 0) { $script:ExitCode = 10013 }
        throw
    }
    $robocopy = Join-Path $env:SystemRoot 'System32\robocopy.exe'
    $options = @('/E', '/R:2', '/W:2', '/NP', '/NJH', '/NJS', '/NFL', '/NDL')
    Invoke-NativeCommand -FilePath $robocopy -ArgumentList (@($MediaPath, $bootRoot) + $options) -SuccessCode (0..7) | Out-Null
    # Only the folder is created: the user copies the script.
    New-Item -Path (Join-Path $dataRoot (Split-Path -Path $InstallScriptPath -Parent)) -ItemType Directory -Force | Out-Null
    Write-BuildLog -Message "USB drive ready: boot partition $bootRoot. Copy the installation script to $(Join-Path $dataRoot $InstallScriptPath)"
}
#endregion

# When dot-sourced (tests), only the functions are loaded.
if ($MyInvocation.InvocationName -eq '.') { return }

#region Main
$mutex = $null
$ownsMutex = $false
$run = $null
$workCreated = $false
$usbRequested = $OutputType -contains 'Usb'

try {
    New-Item -Path $LogPath -ItemType Directory -Force -WhatIf:$false -Confirm:$false | Out-Null
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $script:LogFile = Join-Path (Resolve-BuildPath -Path $LogPath) "New-CustomWinPE-$stamp.log"   # .NET needs a full path
    $script:DismLog = Join-Path $LogPath "New-CustomWinPE-$stamp-dism.log"
    Write-BuildLog -Message "Started on $env:COMPUTERNAME, PowerShell $($PSVersionTable.PSVersion)"

    # --- Preliminary checks ---
    $principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Stop-Build -Code 10001 -Message 'Run the script in an elevated console.'
    }
    if ($env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { Stop-Build -Code 10001 -Message 'A 64-bit process on an x64 computer is required.' }

    $mutex = New-Object Threading.Mutex($false, 'Global\New-CustomWinPE')
    try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { Stop-Build -Code 10002 -Message 'Another instance is already running.' }

    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'

    if ($usbRequested -and -not $PSBoundParameters.ContainsKey('UsbDiskNumber')) {
        Stop-Build -Code 10014 -Message '-OutputType Usb requires -UsbDiskNumber (see Get-Disk).'
    }
    $defaultWork = -not $WorkPath
    $OutputPath = Resolve-BuildPath -Path $OutputPath -ScriptDirectory $PSScriptRoot
    $WorkPath = Resolve-BuildPath -Path $WorkPath -ScriptDirectory $PSScriptRoot -DefaultChild 'winpe-temp'
    Assert-WorkVolume -Path $WorkPath
    if ($usbRequested) { $usbDisk = Get-UsbTarget }

    $adk = Get-AdkPath
    if (-not $adk -and -not $InstallAdk) {
        Stop-Build -Code 10003 -Message 'The Windows ADK with the WinPE add-on was not found. Install them or use -InstallAdk.'
    }

    $summary = 'Build WinPE: base={0}; drivers={1}; signature={2}; output={3}; script={4}' -f $(
        if ($NoWifi) { 'ADK winpe.wim' } elseif ($WinReSource) { $WinReSource } else { 'WinRE from this computer' }),
        ($DriverSource -join ','), $BootSignature, ($OutputType -join ','), $InstallScriptPath
    $summary += "; destination=$OutputPath; temporary files=$WorkPath"
    if (-not $adk) { $summary += '; installs the ADK' }
    if ($usbRequested) { $summary += '; ERASES disk {0} ({1}, {2:N0} GB)' -f $UsbDiskNumber, $usbDisk.FriendlyName, ($usbDisk.Size / 1GB) }

    if (-not $PSCmdlet.ShouldProcess($OutputPath, $summary)) {
        Write-BuildLog -Message "Simulation or canceled: $summary"
        return
    }
    # Confirmed at the start so the process does not stop halfway through.
    if ($usbRequested -and -not $Force) {
        $question = 'The ENTIRE disk {0} will be erased: {1} ({2:N0} GB). Continue?' -f $UsbDiskNumber, $usbDisk.FriendlyName, ($usbDisk.Size / 1GB)
        if (-not $PSCmdlet.ShouldContinue($question, 'Erase USB disk')) {
            Write-BuildLog -Message 'Canceled by the user.'
            return
        }
    }
    $ConfirmPreference = 'None'
    Write-BuildLog -Message $summary

    # --- Preparation ---
    $workCreated = $defaultWork -or -not (Test-Path -LiteralPath $WorkPath)
    New-Item -Path $WorkPath -ItemType Directory -Force | Out-Null
    $run = Join-Path $WorkPath ('run-{0}' -f [Guid]::NewGuid().ToString('N').Substring(0, 8))
    $directory = @{}
    foreach ($name in 'download', 'drivers', 'files', 'temp', 'media', 'scratch') {
        $directory[$name] = Join-Path $run $name
        New-Item -Path $directory[$name] -ItemType Directory -Force | Out-Null
    }
    New-Item -Path $OutputPath -ItemType Directory -Force | Out-Null
    $script:ScratchDir = $directory.scratch

    if (-not $adk) {
        Install-AdkPackage -DownloadDirectory $directory.download
        $adk = Get-AdkPath
        if (-not $adk) { Stop-Build -Code 10004 -Message 'The ADK was installed but its files were not found.' }
    }
    $script:DismExe = $adk.Dism
    Invoke-Dism -ArgumentList '/Cleanup-Mountpoints' -AllowFailure | Out-Null
    Clear-StaleRun -Path $WorkPath -Current $run

    # --- Base image ---
    $baseWim = Join-Path $run 'base.wim'
    if ($NoWifi) {
        Copy-Item -LiteralPath $adk.WinPeWim -Destination $baseWim
        Set-ItemProperty -LiteralPath $baseWim -Name IsReadOnly -Value $false
        Copy-Item -LiteralPath (Join-Path $env:SystemRoot 'System32\curl.exe') -Destination $directory.files -ErrorAction SilentlyContinue
    } else {
        Export-BaseImage -Destination $baseWim -FileDirectory $directory.files -TempDirectory $directory.temp
    }
    if ($CurlPath) { Copy-Item -LiteralPath $CurlPath -Destination (Join-Path $directory.files 'curl.exe') -Force }
    $curlFile = Join-Path $directory.files 'curl.exe'
    if (-not (Test-Path -LiteralPath $curlFile)) { Stop-Build -Code 10006 -Message 'curl.exe was not found. Specify -CurlPath.' }

    $baseInfo = Get-WindowsImage -ImagePath $baseWim -Index 1
    $adkInfo = Get-WindowsImage -ImagePath $adk.WinPeWim -Index 1
    $baseBuild = ([version]$baseInfo.Version).Build
    $adkBuild = ([version]$adkInfo.Version).Build
    Write-BuildLog -Message "Base image version: $($baseInfo.Version). ADK: $($adkInfo.Version)"
    if ([string]$baseInfo.Architecture -notmatch '^(9|x64|amd64)$') { Stop-Build -Code 10006 -Message 'The base image is not amd64.' }
    if ($baseBuild -ne $adkBuild -and -not $SkipVersionCheck) {
        Stop-Build -Code 10007 -Message "The base image is build $baseBuild and the ADK is build $adkBuild. Use -WinReSource with a Windows 11 image of build $adkBuild, or the matching ADK."
    }
    $language = Get-DefaultLanguage -ImageInfo $baseInfo
    if (-not (Test-Path -LiteralPath (Join-Path $adk.Components $language))) {
        Stop-Build -Code 10006 -Message "The ADK has no components for the base image language ($language)."
    }

    # --- Drivers: downloaded before mounting, to fail early ---
    $driverRoot = $directory.drivers
    if ($DriverSource -contains 'Dell') {
        Save-DellDriver -DownloadDirectory $directory.download -Destination (Join-Path $driverRoot 'Dell')
    }
    if ($DriverSource -contains 'IntelWifi' -and -not $NoWifi) {
        Save-IntelWifiDriver -DownloadDirectory $directory.download -Destination (Join-Path $driverRoot 'IntelWifi')
    }
    $extraIndex = 0
    foreach ($path in $ExtraDriverPath) {
        $extraIndex++
        Copy-Item -LiteralPath $path -Destination (Join-Path $driverRoot "Extra$extraIndex") -Recurse
    }
    $hardwareId = @($EthernetHardwareId)
    if (-not $NoWifi) { $hardwareId += $WifiHardwareId }
    if ($DriverSource -contains 'MicrosoftCatalog') {
        $catalogDirectory = Join-Path $driverRoot 'MicrosoftCatalog'
        New-Item -Path $catalogDirectory -ItemType Directory -Force | Out-Null
        Save-CatalogDriver -HardwareId $hardwareId -DownloadDirectory $directory.download -Destination $catalogDirectory -KnownInfText @(Get-InfText -Path $driverRoot)
    }
    $allInf = @(Get-InfText -Path $driverRoot)
    $coverage = foreach ($id in $hardwareId) {
        $item = Get-HardwareIdCoverage -HardwareId $id -InfText $allInf -Vendor $TargetSubsystemVendor
        New-Object psobject -Property @{
            HardwareId = $id
            Status     = $(if ($item.Generic) { 'Generic' } elseif ($item.Vendors.Count) { 'Only ' + ($item.Vendors -join '+') } else { 'No driver added' })
        }
    }
    $coverageFile = Join-Path $LogPath "New-CustomWinPE-$stamp-drivers.csv"
    $coverage | Select-Object -Property HardwareId, Status | Export-Csv -LiteralPath $coverageFile -NoTypeInformation -Encoding UTF8
    $uncovered = @($coverage | Where-Object { $_.Status -like 'No driver*' } | ForEach-Object { $_.HardwareId })
    if ($uncovered.Count) { Write-BuildLog -Level WARN -Message "No driver added (they depend on what the image includes): $($uncovered -join ', ')" }

    # --- Image customization ---
    $mount = Join-Path $run 'mount'
    Write-BuildLog -Message 'Mounting the image'
    Mount-Wim -ImageFile $baseWim -Index 1 -Path $mount
    if (-not $NoWifi -and -not (Test-Path -LiteralPath (Join-Path $mount 'Windows\System32\wlansvc.dll'))) {
        Stop-Build -Code 10006 -Message 'The base image does not include Wi-Fi support (it is not a full WinRE).'
    }
    Add-OptionalComponent -MountPath $mount -ComponentPath $adk.Components -Language $language
    if ($CumulativeUpdatePath) {
        Write-BuildLog -Message "Applying $(Split-Path -Path $CumulativeUpdatePath -Leaf)"
        Invoke-Dism -ArgumentList "/Image:$mount", '/Add-Package', "/PackagePath:$CumulativeUpdatePath" | Out-Null
    }
    foreach ($folder in @(Get-ChildItem -LiteralPath $driverRoot -Directory)) { Add-DriverToImage -MountPath $mount -DriverPath $folder.FullName }
    Add-BootFile -MountPath $mount -StagingDirectory $directory.files
    Invoke-Dism -ArgumentList "/Image:$mount", "/Set-ScratchSpace:$ScratchSpaceMB" | Out-Null
    if ($InputLocale) { Invoke-Dism -ArgumentList "/Image:$mount", "/Set-InputLocale:$InputLocale" | Out-Null }
    Assert-BootImage -MountPath $mount
    Write-BuildLog -Message 'Cleaning up and saving the image'
    Invoke-Dism -ArgumentList "/Image:$mount", '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase' -AllowFailure | Out-Null
    Dismount-Wim -Path $mount -Commit

    # --- Media ---
    Copy-Item -Path (Join-Path $adk.Media '*') -Destination $directory.media -Recurse -Force
    $sources = Join-Path $directory.media 'sources'
    New-Item -Path $sources -ItemType Directory -Force | Out-Null
    $bootWim = Join-Path $sources 'boot.wim'
    Invoke-Dism -ArgumentList '/Export-Image', "/SourceImageFile:$baseWim", '/SourceIndex:1', "/DestinationImageFile:$bootWim", '/Compress:max', '/Bootable' | Out-Null
    Write-BuildLog -Message ('boot.wim: {0:N0} MB' -f ((Get-Item -LiteralPath $bootWim).Length / 1MB))
    $bootSector = Set-MediaBootSignature -MediaPath $directory.media -Adk $adk -TempDirectory $directory.temp

    if ($OutputType -contains 'Iso') { Invoke-IsoBuild -MediaPath $directory.media -BootSector $bootSector -OscdimgPath $adk.Oscdimg -TempDirectory $directory.temp }
    if ($OutputType -contains 'Folder') {
        $folderOutput = Join-Path $OutputPath ([IO.Path]::GetFileNameWithoutExtension($IsoName) + '-media')
        if (Test-Path -LiteralPath $folderOutput) { Remove-Item -LiteralPath $folderOutput -Recurse -Force }
        Copy-Item -LiteralPath $directory.media -Destination $folderOutput -Recurse
        Write-BuildLog -Message "Media folder: $folderOutput"
    }
    if ($usbRequested) { Invoke-UsbBuild -MediaPath $directory.media }
    Write-BuildLog -Message 'Process completed successfully.'
} catch {
    if ($script:ExitCode -eq 0) { $script:ExitCode = 10000 }
    Write-BuildLog -Level ERROR -Message "$($_.Exception.Message) (code $($script:ExitCode))"
    Write-BuildLog -Level DEBUG -Message $_.ScriptStackTrace
} finally {
    foreach ($path in @($script:MountedPath)) {
        try { Dismount-Wim -Path $path -AllowFailure } catch { Write-BuildLog -Level WARN -Message "Could not unmount $path" }
    }
    if ($run -and (Test-Path -LiteralPath $run)) {
        if ($script:MountedPath.Count -eq 0) { Remove-RunFolder -Path $run }
        if (Test-Path -LiteralPath $run) { Write-BuildLog -Level WARN -Message "Temporary files were left in $run. Run: dism /Cleanup-Mountpoints and delete the folder." }
    }
    # winpe-temp is deleted only if it is empty, so nothing else is touched.
    if ($workCreated -and (Test-Path -LiteralPath $WorkPath) -and -not (Get-ChildItem -LiteralPath $WorkPath -Force | Select-Object -First 1)) {
        Remove-Item -LiteralPath $WorkPath -Force -ErrorAction SilentlyContinue
    }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
    if ($Console -and $script:LogFile) { Write-Host "Log: $($script:LogFile)" }
}
exit $script:ExitCode
#endregion
