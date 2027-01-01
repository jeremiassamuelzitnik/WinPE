#Requires -Version 5.1
<#
.SYNOPSIS
    Installs Windows from WinPE by applying a WIM or ESD. Run by the WinPE image built with New-CustomWinPE.ps1.

.DESCRIPTION
    1. Excludes the installation media: it is never formatted. If it is not found, setup continues (the image can come from a URL or SMB)
       and rules out any disk that could be the media. It stops only if there is no other disk to install to.
       If the script is on an internal disk that is not the boot disk, it copies itself to RAM (with its JSON and unattend.xml)
       and runs from there, so that disk can be used as the target (RelocateScript).
    2. Looks for the image in the order set in ImageSourceOrder (by default: installation media, URL with curl, and SMB).
       Each source accepts one place or a list, and each place can be a file or a folder. If a source has several images, it asks which one to use.
       The network (wired or Wi-Fi) is set up only if a network source is needed. The image is checked before touching the disk.
    3. Prepares the disk: full format, move to Windows.old, or a menu for manual partitioning.
    4. If the image is remote, downloads it to the prepared Windows partition, never to the media.
    5. Verifies the hash, applies the image, and configures UEFI boot and the recovery partition.

    INTERNXT AND GOOGLE DRIVE: ImageUrl can be a share link of either service, to a file or to a folder. It is detected by its address. The disk is not
    touched until the link has been checked. To use one image of a folder without asking, add # and its name to the link: .../folder-link#install.wim
    The signature (install.wim.sig.json) is looked for in the same shared folder and, if it is not there, next to this script.
    Their certificates are public: the certs folder is not used with them, and neither is the account of your servers.
    - Internxt: https://.../sh/file/<id>/<code> or https://.../sh/folder/<id>/<code>. The image is downloaded through the Internxt API and decrypted on
      the prepared Windows partition. Links protected with a password are not supported.
    - Google Drive: https://drive.google.com/file/d/<id>/view or https://drive.google.com/drive/folders/<id>, shared with "Anyone with the link".
      Google limits how much can be downloaded from a file each day.

    IMAGE SIGNATURE: if there are public keys (*.pub.json) next to this script, the image must have a valid signature
    (install.wim.sig.json, next to the image or in ImageSignaturePath) or match ImageHash. See SignatureMode.
    Keys and signatures are created with Manage-ImageSigning.ps1.

    SECURE CONNECTIONS: with RequireSecureConnection (the default), http:// is refused, the HTTPS certificate must be valid,
    and SMB must be encrypted. Certificates that WinPE does not know go in the certs folder next to this script (ServerCertificatePath).
    CREDENTIALS: if a web server or a share asks for them, or rejects ObfuscatedCredential, they are requested on the screen,
    also in unattended mode. This happens before any disk is modified.

    COMPUTER NAME AND DOMAIN: the menu asks for the name (it shows the serial number) and for the domain to join. The account is requested
    on the screen and checked with a domain controller before any disk is modified. The check can be skipped only if it cannot be completed.
    WinPE does not join the domain: the new Windows does it after the first boot (DomainScript in unattend.xml). Until then the account is
    stored encrypted, with a random key made for this installation, in a folder that only SYSTEM and administrators can open.

    PREPARED REINSTALLATION: Start-WinReinstall.ps1 asks and checks everything from the Windows that will be replaced, and leaves the answers
    in \Win-Install.prepared. If this script finds them, it uses them without asking. They are valid once, on that computer, and for a limited time.
    That script can also leave the image on the disk, copied or downloaded before the restart (DownloadImageIn). To erase the whole disk, the image waits
    in a temporary partition: everything else is erased, and that partition is deleted, and its space used, when Windows has been applied.

    FIRST STARTUP: if there is a FirstBoot.ps1 next to this script, the new Windows runs it once, as SYSTEM and without a window, when the first
    startup has ended. The files it needs go in the FirstBoot folder, also next to this script: FirstBoot.ps1 finds them in "$PSScriptRoot\FirstBoot".
    Exit code 0 = done, 3010 = done and restart. With any other, it is tried again. See FirstBootScript, FirstBootFolder, and TaskScript in unattend.xml.

    WI-FI: the profiles of WifiProfilePath, and the network chosen in the menu, are also added to the new Windows (ConfigureWindowsWifi). Until then
    they are stored encrypted, like the domain account.

    CONFIGURATION: WinPE calls this script without parameters. Values are taken, from highest to lowest priority, from:
    the command line, the prepared reinstallation, Win-Install.json (next to the script, same names as the parameters), and the param() defaults.
    In the JSON file, paths can be written with / instead of \\.

    Requirements: x64 WinPE booted in UEFI mode, with WMI, NetFx, PowerShell, StorageWMI, DismCmdlets, and curl.exe.
    Version     : 2.2.1 (2027-01-01)
    Author      : <fill in>

    Exit codes:
        0      Success
        10000  Unhandled error
        10001  Invalid environment (not WinPE, not UEFI, or missing tools)
        10002  Invalid configuration
        10003  Another instance is already running
        10004  (Start-WinReinstall.ps1) The restart into WinPE could not be prepared
        10005  No valid target disk (for example, the only disk is the installation media)
        10006  Several possible targets and none was specified
        10007  The selected disk changed or is no longer safe
        10008  No image available
        10009  Hash mismatch
        10010  Invalid image, index, or edition
        10011  Partitioning or formatting failed
        10012  Moving to Windows.old failed
        10013  Downloading or copying the image failed
        10014  Applying the image failed
        10015  Boot configuration failed
        10016  Not enough space
        10017  Volume locked by BitLocker
        10018  Canceled by the user
        10019  This computer was installed very recently (reinstall loop protection)
        10020  Image signature missing or not valid
        10021  The server asks for credentials and none were entered
        10022  A secure connection could not be established
        10023  The domain settings cannot be used, or the domain account was not entered
        10024  The prepared reinstallation does not match this computer

.EXAMPLE
    .\Win-Install.ps1
    Uses Win-Install.json. Without configuration, shows the menu and looks for \sources\install.wim on the media.

.EXAMPLE
    .\Win-Install.ps1 -NewCredential
    Prompts for a user name and password and shows the text for ObfuscatedCredential. Run it on the administrator's computer.

.EXAMPLE
    .\Win-Install.ps1 -DiskMode Format -ImageUrl https://server/win11.wim -ImageIndex 1
    Unattended: ERASES the internal disk and leaves 10% unpartitioned if it is an SSD.

.EXAMPLE
    .\Win-Install.ps1 -ImageSourceOrder Url -ImageUrl 'https://drive.internxt.com/sh/file/<id>/<code>'
    Shows the menu and installs an image shared with Internxt.

.EXAMPLE
    .\Win-Install.ps1 -ImageSourceOrder Url -ImageUrl 'https://server/win10.wim', 'https://server/images/', 'https://drive.internxt.com/sh/folder/<id>/<code>'
    Lists the images of the three places together, and asks which one to use.

.EXAMPLE
    .\Win-Install.ps1 -WhatIf
    In WinPE: runs every check and shows the plan, without making changes.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    # Menu: asks. Format: erases the whole disk without asking. WindowsOld: keeps the data and moves Windows to Windows.old without asking.
    [ValidateSet('Menu', 'Format', 'WindowsOld')]
    [string]$DiskMode = 'Menu',

    # --- Image ---
    # Order in which the sources are tried. The first one available is used and the rest are fallbacks. A source that is not listed is not used.
    [ValidateSet('Media', 'Url', 'Smb')]
    [string[]]$ImageSourceOrder = @('Media', 'Url', 'Smb'),

    # ImagePath, ImageUrl, and ImageSmbPath accept one place or a list. Each place can be a .wim/.esd file or a folder: subfolders are not searched.
    # If a source has several images, in one place or in several, it asks which one to use. Without questions (Format, WindowsOld), it is an error.
    # Empty = do not use that source.
    # Path on the installation media, without a drive letter.
    [ValidatePattern('^$|^[^:*?"<>|]+$')]
    [string[]]$ImagePath = @('\sources\install.wim'),

    # http(s) URL of a file or a folder (ending in /, with directory listing enabled on the server).
    # http:// is accepted only if RequireSecureConnection is $false.
    # It can also be the share link of a file or a folder in Internxt or Google Drive. Anyone with the link can read what is shared.
    #   https://.../sh/file/<id>/<code> | https://.../sh/folder/<id>/<code>
    #   https://drive.google.com/file/d/<id>/view | https://drive.google.com/drive/folders/<id>
    [ValidatePattern('^$|^https?://\S+$')]
    [string[]]$ImageUrl = @(),

    # Domains whose /sh/ links are treated as Internxt links, with their subdomains.
    [ValidatePattern('^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$')]
    [string[]]$InternxtDomain = @('internxt.com'),

    # Address of the Internxt API. Always https://.
    [ValidatePattern('^https://[^\s?#]+$')]
    [string]$InternxtApiUrl = 'https://gateway.internxt.com',

    # Addresses of Google Drive: the site, and the one that sends the files. Always https://.
    [ValidatePattern('^https://[^\s?#]+$')]
    [string]$GoogleDriveUrl = 'https://drive.google.com',
    [ValidatePattern('^https://[^\s?#]+$')]
    [string]$GoogleDriveDownloadUrl = 'https://drive.usercontent.google.com/download',

    # \\server\share\folder\image.wim, or just the folder.
    [ValidatePattern('^$|^[\\/]{2}[^\\/]+[\\/][^\\/]+([\\/].*)?$')]
    [string[]]$ImageSmbPath = @(),

    # File name filter used when a folder is specified, for example 'win11*.wim'.
    [ValidateNotNullOrEmpty()]
    [string]$ImageFilter = '*',

    # Image hash. If images differ (several sources or a folder), list several hashes: one match is enough.
    [ValidatePattern('^$|^([0-9a-fA-F]{32}|[0-9a-fA-F]{40}|[0-9a-fA-F]{64}|[0-9a-fA-F]{96}|[0-9a-fA-F]{128})$')]
    [string[]]$ImageHash = @(),

    # Auto infers it from the length (40 characters = SHA1). RIPEMD160 exists only in PowerShell 5.1.
    [ValidateSet('Auto', 'MD5', 'SHA1', 'RIPEMD160', 'SHA256', 'SHA384', 'SHA512')]
    [string]$ImageHashAlgorithm = 'Auto',

    # Auto: with public keys next to the script, the image needs a valid signature or a matching ImageHash; without keys, only ImageHash is used.
    # Required: only a valid signature is accepted. Off: signatures are ignored.
    [ValidateSet('Auto', 'Required', 'Off')]
    [string]$SignatureMode = 'Auto',

    # Signature file, or folder with the signature files: http(s) URL, \\server\share\folder, or path. Name only: next to the script;
    # with a leading \: on the media. Empty = next to the image, with the same name plus .sig.json.
    # It can also be a share link of Internxt or Google Drive, to the signature file or to its folder. With an image of one of those services,
    # empty = in the same shared folder and, if it is not there or the link is to one file, next to the script.
    [ValidatePattern('^$|^https?://\S+$|^([A-Za-z]:)?[^:*?"<>|]+$')]
    [string]$ImageSignaturePath = '',

    # Public key files, always next to the script. There can be several, for example during a key rotation.
    [ValidatePattern('^[^\\/:"<>|]+$')]
    [string]$PublicKeyFilter = '*.pub.json',

    # Edition: by index or by name (wildcards allowed, for example 'Windows 11 Pro'). 0 and empty = the only one, or ask.
    # The name is the one that Get-WindowsImage shows.
    [ValidateRange(0, 99)]
    [int]$ImageIndex = 0,
    [string]$ImageName = '',

    # Obfuscated user name and password for the URL and SMB, generated with -NewCredential.
    # Empty, or rejected by the server: they are requested on the screen, also in unattended mode.
    [string]$ObfuscatedCredential = '',

    # Obfuscation key. Must be the same when generating and installing. This is NOT secure encryption: it travels with the script.
    [ValidateNotNullOrEmpty()]
    [string]$ObfuscationKey = 'Win-Install-2026',

    # $true: only secure connections. HTTPS with a valid certificate (TLS 1.2 or later), and SMB 3 with encryption.
    # $false: also accepts http://, HTTPS without checking the certificate, and SMB without encryption.
    [bool]$RequireSecureConnection = $true,

    # Certificates that identify the server: a file, or a folder with .cer, .crt, .pem, or .der files. Never private keys.
    # Name only: next to the script. With a leading \: on the media. Put the root CA certificate, or the server certificate if it is self-signed.
    # If there are any, HTTPS trusts only them. Without them, the roots included in WinPE are used.
    [ValidatePattern('^$|^([A-Za-z]:)?[^:*?"<>|]+$')]
    [string]$ServerCertificatePath = 'certs',

    # Tcp: normal SMB (port 445). It has no server certificate; the connection is encrypted with SMB 3.
    # Quic: SMB over QUIC (UDP 443), protected with TLS and a server certificate. Requires WinPE based on Windows 11 and a server that supports it.
    [ValidateSet('Tcp', 'Quic')]
    [string]$SmbTransport = 'Tcp',

    # Leaves a percentage of the disk unpartitioned, only if it is confirmed to be an SSD. The menu starts with this value and can change it.
    [bool]$SsdOverprovision = $true,
    [ValidateRange(1, 50)]
    [int]$OverprovisionPercent = 10,

    # Target disk (Get-Disk). -1 = automatic.
    [ValidateRange(-1, 99)]
    [int]$DiskNumber = -1,

    # Unattended mode with several valid disks. Abort: stops. PreferSsd: NVMe, then SSD, then the smallest.
    [ValidateSet('Abort', 'PreferSsd')]
    [string]$MultipleDiskPolicy = 'Abort',

    # Bus types allowed as a target. For eMMC devices, add 'SD' and 'MMC'. The media is always excluded.
    [ValidateSet('NVMe', 'SATA', 'ATA', 'RAID', 'SAS', 'SCSI', 'UFS', 'SD', 'MMC')]
    [string[]]$AllowedBusType = @('NVMe', 'SATA', 'ATA', 'RAID', 'SAS', 'SCSI', 'UFS'),

    # Optional answer file (unattend.xml). Name only: next to the script. With a leading \: on the media. A full path also works.
    # Not specified: the unattend.xml next to the script is used, if there is one. To skip it, set it to empty in the JSON file.
    [ValidatePattern('^$|^([A-Za-z]:)?[\\/]?[^:*?"<>|]+\.xml$')]
    [string]$UnattendPath = '',

    # --- Computer name and domain (applied by the answer file: they need UnattendPath) ---
    # Name of the new Windows. %SERIAL% is replaced with the serial number, for example 'PC-%SERIAL%'; if it does not fit in 15 characters, its end is kept.
    # When the name is requested, this is the suggested one. Empty: the serial number is suggested or, without questions, Windows chooses a random name.
    [ValidatePattern('^$|^[A-Za-z0-9-]*(%SERIAL%[A-Za-z0-9-]*)?$')]
    [string]$ComputerName = '',

    # Auto: asks with DiskMode Menu; the unattended modes use ComputerName without asking. Prompt: always asks. Off: never asks.
    [ValidateSet('Auto', 'Prompt', 'Off')]
    [string]$ComputerNameMode = 'Auto',

    # DNS name of the Active Directory domain to join, for example 'corp.example.com'. Empty = none.
    [ValidatePattern('^$|^(?=.{1,255}$)[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$')]
    [string]$DomainName = '',

    # Auto: with DiskMode Menu, asks for the domain (DomainName is the suggested one); the unattended modes join only if DomainName is set. Off: never joins.
    # The account is always requested on the screen, also in unattended mode. It is never read from the JSON file.
    [ValidateSet('Auto', 'Off')]
    [string]$DomainJoinMode = 'Auto',

    # Organizational unit for the computer account, for example 'OU=Laptops,DC=corp,DC=example,DC=com'. Empty = the default one of the domain.
    [ValidatePattern('^$|^(OU|CN)=.+,DC=.+$')]
    [string]$DomainOU = '',

    # Domain controller used to check the account and to join, with its full DNS name: a short name can make the join fail. Empty = Windows finds one through DNS.
    [ValidatePattern('^$|^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$')]
    [string]$DomainController = '',

    # Seconds to wait for a domain controller through LDAP when checking the account. SMB uses the time limits of Windows.
    [ValidateRange(3, 120)]
    [int]$DomainCheckTimeoutSec = 15,

    # The new Windows keeps trying to join while there is no domain controller. After this many hours it stops, and deletes the account.
    [ValidateRange(12, 720)]
    [int]$DomainJoinRetryHours = 72,

    # --- First startup (run by the answer file: it needs UnattendPath) ---
    # Script that the new Windows runs once, as SYSTEM. Always next to this script. Empty = none. The default one is optional; any other must exist.
    [ValidatePattern('^$|^[^\\/:*?"<>|]+\.ps1$')]
    [string]$FirstBootScript = 'FirstBoot.ps1',

    # Folder with the files that it needs, also next to this script. Optional. In the new Windows it is again next to FirstBootScript, with the same name.
    [ValidatePattern('^$|^[^\\/:*?"<>|]+$')]
    [string]$FirstBootFolder = 'FirstBoot',

    # --- Prepared reinstallation (Start-WinReinstall.ps1) ---
    # A preparation older than this is ignored, so a forgotten one can never erase a disk.
    [ValidateRange(1, 168)]
    [int]$PreparedMaxAgeHours = 24,

    # When Start-WinReinstall.ps1 gets an image that is on a web server or a share. Windows: before the restart, so that WinPE needs no network.
    # WinPE: after the restart. An image next to Start-WinReinstall.ps1 is always copied before, and nothing is downloaded.
    [ValidateSet('Windows', 'WinPE')]
    [string]$DownloadImageIn = 'Windows',

    # Do not use the prepared reinstallation, even if there is one.
    [switch]$IgnorePrepared,

    # Auto: bcdboot decides. CA2023: forces the files signed with Windows UEFI CA 2023 (bcdboot /bootex).
    [ValidateSet('Auto', 'CA2023')]
    [string]$BootSignature = 'Auto',

    # Seconds to cancel before erasing in unattended mode. 0 = no wait.
    [ValidateRange(0, 300)]
    [int]$CountdownSec = 10,

    # In unattended mode, do not reinstall a computer installed less than this many hours ago (the firmware booted from USB again). 0 = disabled.
    [ValidateRange(0, 720)]
    [int]$ReinstallGuardHours = 12,

    # Restart when done, only if the installation completed without errors. $false = stay in WinPE.
    [bool]$AutoRestart = $true,
    # Seconds to wait before restarting.
    [ValidateRange(0, 300)]
    [int]$RestartDelaySec = 3,

    # Partition sizes (MB). RecoveryPartitionMB 0 = no recovery partition.
    [ValidateRange(260, 4096)] [int]$EfiPartitionMB = 300,
    [ValidateRange(16, 128)] [int]$MsrPartitionMB = 16,
    [ValidateRange(0, 8192)] [int]$RecoveryPartitionMB = 1024,

    # Minimum target size and free space required after applying the image (GB).
    [ValidateRange(20, 2000)] [int]$MinimumTargetGB = 50,
    [ValidateRange(1, 500)] [int]$FreeSpaceMarginGB = 5,

    # --- Network: used only if a network source is needed ---
    # Order in which the connections are tried. The first one that gets an IP address is used. One that is not listed is not tried.
    [ValidateSet('Ethernet', 'Wifi')]
    [string[]]$NetworkOrder = @('Ethernet', 'Wifi'),

    # Prompt: profiles, then a menu to choose the network (only with DiskMode Menu). ProfileOnly: profiles only. Off: no Wi-Fi.
    [ValidateSet('Prompt', 'ProfileOnly', 'Off')]
    [string]$WifiMode = 'Prompt',

    # Folder with exported profiles (netsh wlan export profile key=clear). They contain the password in plain text.
    # Name only: next to the script. With a leading \: on the media.
    [ValidatePattern('^([A-Za-z]:)?[^:*?"<>|]+$')]
    [string]$WifiProfilePath = 'wifi',

    # Also adds those profiles, and the network used in WinPE, to the new Windows. It does not depend on WifiMode. Needs the included answer file.
    [bool]$ConfigureWindowsWifi = $true,

    # Seconds to wait for an IP address.
    [ValidateRange(5, 600)] [int]$EthernetTimeoutSec = 25,
    [ValidateRange(5, 600)] [int]$WifiTimeoutSec = 40,

    # Attempts to download the image, to read its list of editions, and to check a web server that does not answer.
    [ValidateRange(1, 50)] [int]$DownloadRetry = 5,
    [ValidateRange(5, 300)] [int]$ConnectTimeoutSec = 30,
    # Maximum time to check that the image is available at the URL. With an Internxt or Google Drive link, it applies to each request. SMB uses the time limits of Windows.
    [ValidateRange(3, 60)] [int]$ImageCheckTimeoutSec = 8,

    # Root folders that belong to Windows and go to Windows.old. Everything else stays where it is.
    [ValidateNotNullOrEmpty()]
    [string[]]$WindowsFolder = @(
        'Windows', 'Users', 'Program Files', 'Program Files (x86)', 'ProgramData', 'PerfLogs', 'Recovery',
        'Documents and Settings', '$WinREAgent', '$WINDOWS.~BT', '$Windows.~WS', '$GetCurrent', '$SysReset'
    ),

    # Copy the script to RAM if it is on an internal disk, so that disk can be formatted. $false = protect it as media.
    [bool]$RelocateScript = $true,

    # Empty = Win-Install.json next to the script.
    [string]$ConfigPath = '',

    # Folder for the logs. Empty = logs subfolder next to the script.
    [string]$LogPath = '',

    # Generates the text for -ObfuscatedCredential and exits.
    [switch]$NewCredential
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ExitCode = 0
$script:LogFile = $null
$script:CurlExe = 'curl.exe'
$script:Credential = $null       # From ObfuscatedCredential: valid for every configured server
$script:ServerCredential = @{}   # Entered on the screen, by server. Only in memory
$script:SkippedServer = @()      # Servers for which no credentials were entered, to avoid asking again
$script:CheckWatch = $null       # Time limit in progress. It is paused while credentials are requested
$script:CertificateFile = ''     # Certificates of ServerCertificatePath, in the format curl needs
$script:SmbShare = @()           # Connected shares
$script:NetworkApi = $null
$script:TrustedKey = @()          # Public keys found next to the script
$script:ChosenName = ''          # Names of the edition chosen in the menu, to avoid asking again with another source
$script:OldState = $null          # Move to Windows.old in progress, so it can be undone
$script:Prepared = $null          # Prepared reinstallation in use
$script:Preparing = $false        # $true only in Start-WinReinstall.ps1, which runs in Windows and not in WinPE
$script:StagedDisk = -1           # Disk with the copy of WinPE that Start-WinReinstall.ps1 left. It is the target, not the media
$script:StagedLetter = ''
$script:NetworkTried = $false
$script:UncheckedServer = @()      # Start-WinReinstall.ps1: servers whose account could not be checked
$script:FirstBootSize = [long]0    # Bytes of FirstBootScript and its folder
$script:PreparedFolder = 'Win-Install.prepared'
$script:LocalSource = @('Media', 'Folder', 'Disk')   # Images that are not downloaded: on the media, next to Start-WinReinstall.ps1, and prepared on the disk
$script:EspType = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'
$script:BasicType = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'

#region General functions
function Write-InstallLog {
    param(
        [Parameter(Mandatory = $true)] [AllowEmptyString()] [string]$Message,
        [ValidateSet('INFO', 'OK', 'WARN', 'ERROR', 'DEBUG')] [string]$Level = 'INFO'
    )
    if ($script:LogFile) {
        [IO.File]::AppendAllText($script:LogFile, ('{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f [DateTime]::Now, $Level, $Message) + [Environment]::NewLine, [Text.Encoding]::UTF8)
    }
    if ($Level -ne 'DEBUG') {
        $color = switch ($Level) { 'OK' { 'Green' } 'WARN' { 'Yellow' } 'ERROR' { 'Red' } default { 'Gray' } }
        Write-Host ('[{0:HH:mm:ss}] {1}' -f (Get-Date), $Message) -ForegroundColor $color
    }
}

function Stop-Install {
    # Aborts with a defined exit code.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory = $true)] [int]$Code, [Parameter(Mandatory = $true)] [string]$Message)
    $script:ExitCode = $Code
    throw $Message
}

function Import-InstallConfig {
    # Returns the JSON values. Fails on unknown names to catch typos.
    param([string]$Path, [string[]]$AllowedName)
    $values = @{}
    try { $json = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json }
    catch { Stop-Install -Code 10002 -Message "Could not read $Path. In JSON, backslashes must be doubled (\\); / also works. Details: $($_.Exception.Message)" }
    if (-not $json) { return $values }
    foreach ($property in $json.PSObject.Properties) {
        if ($property.Name.StartsWith('_')) { continue }   # Comments
        if ($AllowedName -notcontains $property.Name) { Stop-Install -Code 10002 -Message "Unknown parameter in ${Path}: $($property.Name)" }
        if ($null -eq $property.Value) { continue }
        foreach ($item in @($property.Value)) {
            # A single backslash can silently become a control character ("\new" -> line break).
            if ($item -is [string] -and $item -match '[\x00-\x1F]') {
                Stop-Install -Code 10002 -Message "$($property.Name) contains a control character. Use \\ or / in JSON paths."
            }
        }
        $values[$property.Name] = $property.Value
    }
    $values
}

function Get-ObfuscationKeyByte {
    param([Parameter(Mandatory = $true)] [string]$Text)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { , $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($Text)) } finally { $sha.Dispose() }
}

function ConvertTo-ObfuscatedCredential {
    param([Parameter(Mandatory = $true)] [Management.Automation.PSCredential]$Credential, [string]$Key)
    $text = "{0}`n{1}" -f $Credential.UserName, $Credential.GetNetworkCredential().Password
    $secure = New-Object Security.SecureString
    foreach ($char in $text.ToCharArray()) { $secure.AppendChar($char) }
    ConvertFrom-SecureString -SecureString $secure -Key (Get-ObfuscationKeyByte -Text $Key)
}

function ConvertFrom-ObfuscatedCredential {
    param([Parameter(Mandatory = $true)] [string]$Text, [string]$Key)
    try {
        $secure = ConvertTo-SecureString -String $Text -Key (Get-ObfuscationKeyByte -Text $Key)
        $parts = (New-Object Net.NetworkCredential('', $secure)).Password -split "`n", 2
        if ($parts.Count -ne 2 -or -not $parts[0]) { throw 'invalid content' }
    } catch { Stop-Install -Code 10002 -Message 'ObfuscatedCredential could not be read. Generate it again with -NewCredential and the same ObfuscationKey.' }
    $password = New-Object Security.SecureString
    foreach ($char in $parts[1].ToCharArray()) { $password.AppendChar($char) }
    New-Object Management.Automation.PSCredential($parts[0], $password)
}

function Invoke-Tool {
    # Runs a tool and writes its output to the log.
    param([Parameter(Mandatory = $true)] [string]$FilePath, [string[]]$ArgumentList = @())
    Write-InstallLog -Level DEBUG -Message ('> {0} {1}' -f $FilePath, ($ArgumentList -join ' '))
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = @(& $FilePath @ArgumentList 2>&1 | ForEach-Object { [string]$_ })
        $code = $LASTEXITCODE
    } catch {
        $output = @($_.Exception.Message); $code = -1
    } finally { $ErrorActionPreference = $previous }
    foreach ($line in $output) { if ($line.Trim()) { Write-InstallLog -Level DEBUG -Message "    $line" } }
    New-Object psobject -Property @{ ExitCode = $code; Output = $output }
}

function Invoke-ConsoleTool {
    # Runs a tool showing its progress on screen. Returns the exit code.
    param([Parameter(Mandatory = $true)] [string]$FilePath, [string[]]$ArgumentList = @())
    $quoted = @($ArgumentList | ForEach-Object { if ($_ -match '\s') { '"{0}"' -f $_ } else { $_ } })
    Write-InstallLog -Level DEBUG -Message ('> {0} {1}' -f $FilePath, ($quoted -join ' '))
    $process = Start-Process -FilePath $FilePath -ArgumentList $quoted -NoNewWindow -Wait -PassThru
    Write-Host ''
    $process.ExitCode
}

function Get-ErrorText {
    # Windows error code with its description.
    param([int]$Code)
    "error ${Code}: $((New-Object ComponentModel.Win32Exception($Code)).Message)"
}

function Read-Choice {
    # Asks until it gets one of the valid options.
    param([string]$Prompt, [string[]]$Valid)
    while ($true) {
        $answer = ([string](Read-Host $Prompt)).Trim()
        if ($Valid -contains $answer) { return $answer.ToUpperInvariant() }
        Write-Host "  Invalid option. Options: $($Valid -join ', ')" -ForegroundColor Yellow
    }
}

function Confirm-ByWord {
    param([string]$Message, [string]$Word)
    Write-Host ''
    Write-Host "  $Message" -ForegroundColor Yellow
    ([string](Read-Host "  Type $Word to continue, or press Enter to go back")).Trim() -eq $Word
}

function Wait-Countdown {
    # Returns $false if a key is pressed.
    param([int]$Seconds)
    if ($Seconds -le 0) { return $true }
    try { while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) } } catch { Write-InstallLog -Level DEBUG -Message 'Console without an interactive keyboard.' }
    for ($left = $Seconds; $left -gt 0; $left--) {
        Write-Host ("`r  Starting in {0,3} s. Press any key to cancel. " -f $left) -ForegroundColor Yellow -NoNewline
        Start-Sleep -Seconds 1
        try { if ([Console]::KeyAvailable) { [void][Console]::ReadKey($true); Write-Host ''; return $false } } catch { continue }
    }
    Write-Host ''
    $true
}
#endregion

#region Disks and installation media protection
function Get-BootSourceLetter {
    # Drive WinPE booted from. wpeutil writes it to the registry when it can identify it.
    $wpeutil = Join-Path $env:SystemRoot 'System32\wpeutil.exe'
    if (Test-Path -LiteralPath $wpeutil) { [void](Invoke-Tool -FilePath $wpeutil -ArgumentList 'UpdateBootInfo') }
    $control = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control' -ErrorAction SilentlyContinue
    $source = if ($control -and $control.PSObject.Properties['PEBootRamdiskSourceDrive']) { [string]$control.PEBootRamdiskSourceDrive } else { '' }
    # In a prepared reinstallation, WinPE boots from a copy on the disk of the previous Windows. That disk is the target, not the media.
    # The disk is compared, and not only the letter: after erasing it, Windows can report another partition of the same disk.
    if ($source -match '^([A-Za-z]):' -and $script:StagedDisk -ge 0) {
        $letter = $Matches[1]
        if ($letter -eq $script:StagedLetter) { return }
        $drive = Resolve-DriveLetter -Letter $letter
        if ($drive.Kind -eq 'Disk' -and $drive.Number -eq $script:StagedDisk) { return }
    }
    if ($source) { $source }
}

function Set-StagedDisk {
    # Remembers the disk with the copy of WinPE. Letter: the one with the prepared answers. Without it, it is looked for:
    # the answers can be used up or ignored, and the disk is still the target and not the media.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$Letter = '')
    $script:StagedDisk = -1; $script:StagedLetter = ''
    $letters = if ($Letter) { @($Letter) } else {
        @(Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.DriveType -eq 3 } | ForEach-Object { ([string]$_.DeviceID).TrimEnd(':') } |
            Where-Object { Test-VolumeFile -Letter $_ -Path "\$($script:PreparedFolder)\boot.json" })
    }
    foreach ($item in $letters) {
        $drive = Resolve-DriveLetter -Letter $item
        if ($drive.Kind -ne 'Disk') { continue }
        $disk = Get-Disk -Number $drive.Number -ErrorAction SilentlyContinue
        if (-not $disk -or @('USB', 'SD', 'MMC') -contains [string]$disk.BusType) { continue }
        $script:StagedDisk = $drive.Number; $script:StagedLetter = $item
        return
    }
}

function Test-NetworkBoot {
    # WinPE booted through PXE/WDS: there is no local media.
    $control = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control' -ErrorAction SilentlyContinue
    [bool]($control -and $control.PSObject.Properties['PEBootServerName'] -and $control.PEBootServerName)
}

function Find-BootMediaLetter {
    # Removable drives or CD/ISO with \sources\boot.wim. Internal disks do not count: they may hold a copy.
    foreach ($logical in @(Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction SilentlyContinue)) {
        $letter = ([string]$logical.DeviceID).TrimEnd(':')
        if (-not (Test-VolumeFile -Letter $letter -Path '\sources\boot.wim')) { continue }
        if (@(2, 5) -contains [int]$logical.DriveType) { $letter; continue }
        $drive = Resolve-DriveLetter -Letter $letter
        if ($drive.Kind -ne 'Disk') { continue }
        $disk = Get-Disk -Number $drive.Number -ErrorAction SilentlyContinue
        if ($disk -and @('USB', 'SD', 'MMC') -contains [string]$disk.BusType) { $letter }
    }
}

function Test-VolumeFile {
    param([string]$Letter, [string]$Path)
    [IO.File]::Exists("${Letter}:$Path")
}

function Resolve-DriveLetter {
    # Tells what is behind a drive letter: Disk (with its number), Optical, Network, or Unknown.
    param([Parameter(Mandatory = $true)] [string]$Letter)
    $result = New-Object psobject -Property @{ Letter = $Letter; Kind = 'Unknown'; Number = -1 }
    $logical = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='${Letter}:'" -ErrorAction SilentlyContinue
    if (-not $logical) { return $result }
    if ($logical.DriveType -eq 5) { $result.Kind = 'Optical'; return $result }
    if ($logical.DriveType -eq 4) { $result.Kind = 'Network'; return $result }
    try { $result.Number = [int](Get-Partition -DriveLetter $Letter -ErrorAction Stop).DiskNumber }
    catch {
        $partition = Get-CimAssociatedInstance -InputObject $logical -ResultClassName Win32_DiskPartition -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $partition) {
            try { $match = Get-Partition -ErrorAction SilentlyContinue | Where-Object { [string]$_.DriveLetter -eq $Letter } | Select-Object -First 1 } catch { $match = $null }
            if ($match) { $result.Number = [int]$match.DiskNumber }
        } else { $result.Number = [int]$partition.DiskIndex }
    }
    if ($result.Number -ge 0) { $result.Kind = 'Disk' }
    $result
}

function Get-InstallMedia {
    # Media disks and letters: the script's drive, the one WinPE reports, and the boot drive.
    # If it cannot be identified, this does not abort: Identified stays $false and Get-MediaDiskReason applies more filters.
    param([string]$ScriptDirectory)
    $letters = @()
    $bootLetters = @(Find-BootMediaLetter)
    $source = [string](Get-BootSourceLetter)
    # The registry value is not always reliable: if the boot drive was found elsewhere and this one has no boot.wim, it is ignored.
    if ($source -match '^([A-Za-z]):' -and $bootLetters.Count -gt 0 -and -not (Test-VolumeFile -Letter $Matches[1] -Path '\sources\boot.wim')) { $source = '' }
    foreach ($candidate in @($ScriptDirectory, $env:WINPE_MEDIA, $source) + @($bootLetters | ForEach-Object { "${_}:" })) {
        if ($candidate -match '^([A-Za-z]):') { $letters += $Matches[1].ToUpperInvariant() }
    }
    $letters = @($letters | Select-Object -Unique)
    $scriptLetter = if ($ScriptDirectory -match '^([A-Za-z]):') { $Matches[1].ToUpperInvariant() } else { '' }
    $systemLetter = ([string]$env:SystemDrive).TrimEnd(':').ToUpperInvariant()

    $disks = @(); $media = @(); $resolved = @(); $unknownSize = @()
    foreach ($letter in $letters) {
        $drive = Resolve-DriveLetter -Letter $letter
        if ($drive.Kind -eq 'Unknown') {
            if ($letter -eq $systemLetter) { continue }   # X: is the WinPE RAM disk
            $volume = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='${letter}:'" -ErrorAction SilentlyContinue
            if ($volume) { $media += $letter; $unknownSize += [long]$volume.Size }   # Readable, even though its disk is unknown
            continue
        }
        if ($drive.Kind -eq 'Disk') { $disks += $drive.Number }
        $media += $letter
        $resolved += $letter
    }
    # If the script's drive is present but its disk is unknown, the media is still unidentified.
    # If the script runs from X: or the network, knowing where WinPE booted from is enough.
    $scriptUnknown = $scriptLetter -and $scriptLetter -ne $systemLetter -and $media -contains $scriptLetter -and $resolved -notcontains $scriptLetter
    $identified = -not $scriptUnknown -and ($resolved.Count -gt 0 -or (Test-NetworkBoot))
    if ($systemLetter -and $letters -notcontains $systemLetter) {
        $system = Resolve-DriveLetter -Letter $systemLetter
        if ($system.Kind -eq 'Disk') { $disks += $system.Number }   # System running from a real disk
    }
    New-Object psobject -Property @{
        DiskNumber = @($disks | Select-Object -Unique); Letter = $media; Identified = $identified; UnknownSize = $unknownSize
        ScriptPath = $(if ($scriptLetter) { $ScriptDirectory.Substring(2).TrimEnd('\') + '\Win-Install.ps1' } else { '\scripts\Win-Install.ps1' })
    }
}

function Get-UnattendCandidate {
    # Paths where the answer file is looked for.
    param([string]$Path, [string]$ScriptDirectory, [AllowEmptyCollection()] [string[]]$MediaLetter)
    $wanted = $Path -replace '/', '\'
    if ($wanted -match '^[A-Za-z]:\\') { return $wanted }
    if ($wanted -notmatch '^\\') { return (Join-Path $ScriptDirectory $wanted) }
    $MediaLetter | ForEach-Object { "${_}:$wanted" }
}

function Get-DefaultUnattend {
    # Without UnattendPath, the unattend.xml next to the script is used. Empty if there is none.
    param([string]$ScriptDirectory)
    if (Test-Path -LiteralPath (Join-Path $ScriptDirectory 'unattend.xml') -PathType Leaf) { 'unattend.xml' } else { '' }
}

function Get-RelocationDisk {
    # Number of the disk the script must be moved off before continuing. -1 = not needed or not allowed.
    param([string]$ScriptDirectory)
    if ($ScriptDirectory -notmatch '^([A-Za-z]):') { return -1 }
    $letter = $Matches[1].ToUpperInvariant()
    if ($letter -eq ([string]$env:SystemDrive).TrimEnd(':')) { return -1 }
    $drive = Resolve-DriveLetter -Letter $letter
    if ($drive.Kind -ne 'Disk') { return -1 }
    $disk = Get-Disk -Number $drive.Number -ErrorAction SilentlyContinue
    if (-not $disk -or $AllowedBusType -notcontains [string]$disk.BusType -or @('USB', 'SD', 'MMC') -contains [string]$disk.BusType) { return -1 }
    if ($drive.Number -eq $script:StagedDisk) { return $drive.Number }
    # With no other boot source identified, a disk with boot.wim (or the one WinPE reports) is treated as media.
    if (@(Find-BootMediaLetter).Count -eq 0 -and -not (Test-NetworkBoot)) {
        if (Find-DiskFile -Number $drive.Number -Path '\sources\boot.wim') { return -1 }
        if ([string](Get-BootSourceLetter) -match '^([A-Za-z]):') {
            $boot = Resolve-DriveLetter -Letter $Matches[1]
            if ($boot.Kind -eq 'Disk' -and $boot.Number -eq $drive.Number) { return -1 }
        }
    }
    $drive.Number
}

function Copy-ScriptToMemory {
    # Copies the script, configuration, public keys, signatures, server certificates, Wi-Fi profiles, answer file, and first boot files.
    # Returns the script path and the parameters that change. SkipFirstBoot: those files are already next to the prepared image.
    param([string]$ScriptFile, [string]$ConfigFile, [string]$AnswerPath, [string]$Destination, [switch]$SkipFirstBoot)
    [void][IO.Directory]::CreateDirectory($Destination)
    $result = @{ Script = (Join-Path $Destination (Split-Path -Path $ScriptFile -Leaf)); Parameter = @{} }
    [IO.File]::Copy($ScriptFile, $result.Script, $true)
    if ($ConfigFile -and (Test-Path -LiteralPath $ConfigFile)) {
        $result.Parameter['ConfigPath'] = Join-Path $Destination 'Win-Install.json'
        [IO.File]::Copy($ConfigFile, $result.Parameter['ConfigPath'], $true)
    }
    $scriptDirectory = Split-Path -Path $ScriptFile -Parent
    $letters = @((Get-InstallMedia -ScriptDirectory $scriptDirectory).Letter)
    foreach ($filter in $PublicKeyFilter, '*.sig.json') {
        foreach ($file in @(Get-ChildItem -LiteralPath $scriptDirectory -Filter $filter -File)) { [IO.File]::Copy($file.FullName, (Join-Path $Destination $file.Name), $true) }
    }
    # ImageSignaturePath can also be a file or a folder in a subfolder next to the script. Paths with .. are not copied.
    if ($SignatureMode -ne 'Off' -and $ImageSignaturePath -and $ImageSignaturePath -notmatch '^([\\/]|[A-Za-z]:|https?://)|(^|[\\/])\.\.([\\/]|$)') {
        $relative = $ImageSignaturePath -replace '/', '\'
        $source = Join-Path $scriptDirectory $relative
        $isFolder = [IO.Directory]::Exists($source)
        $signatures = @(if ($isFolder) { Get-ChildItem -LiteralPath $source -Filter '*.sig.json' -File } elseif ([IO.File]::Exists($source)) { Get-Item -LiteralPath $source })
        $folder = if ($isFolder) { Join-Path $Destination $relative } else { Split-Path -Path (Join-Path $Destination $relative) -Parent }
        foreach ($file in $signatures) {
            [void][IO.Directory]::CreateDirectory($folder)
            $target = Join-Path $folder $file.Name
            if ([IO.File]::Exists($target)) { Clear-ReadOnly -Path $target }
            [IO.File]::Copy($file.FullName, $target, $true)
        }
    }
    $profiles = @(Get-UnattendCandidate -Path $WifiProfilePath -ScriptDirectory $scriptDirectory -MediaLetter $letters | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
    if ($profiles.Count -gt 0) {
        $result.Parameter['WifiProfilePath'] = Join-Path $Destination 'wifi'
        [void][IO.Directory]::CreateDirectory($result.Parameter['WifiProfilePath'])
        foreach ($file in @($profiles | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter '*.xml' -File })) { [IO.File]::Copy($file.FullName, (Join-Path $result.Parameter['WifiProfilePath'] $file.Name), $true) }
    }
    $certificates = @(Get-ServerCertificateFile -ScriptDirectory $scriptDirectory -MediaLetter $letters)
    if ($certificates.Count -gt 0) {
        $result.Parameter['ServerCertificatePath'] = Join-Path $Destination 'certs'
        [void][IO.Directory]::CreateDirectory($result.Parameter['ServerCertificatePath'])
        foreach ($file in $certificates) { [IO.File]::Copy($file, (Join-Path $result.Parameter['ServerCertificatePath'] (Split-Path -Path $file -Leaf)), $true) }
    }
    if ($AnswerPath) {
        $found = @(Get-UnattendCandidate -Path $AnswerPath -ScriptDirectory $scriptDirectory -MediaLetter $letters |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) | Select-Object -First 1
        if (-not $found) { Stop-Install -Code 10002 -Message "Answer file not found: $AnswerPath" }
        $result.Parameter['UnattendPath'] = Join-Path $Destination 'unattend.xml'
        [IO.File]::Copy($found, $result.Parameter['UnattendPath'], $true)
    }
    $firstBoot = if ($SkipFirstBoot) { $null } else { Get-FirstBootFile -Directory $scriptDirectory }
    if ($firstBoot) {
        $free = [long](New-Object IO.DriveInfo([IO.Path]::GetPathRoot($Destination))).AvailableFreeSpace
        if ($free -lt $firstBoot.Size + 50MB) {
            Stop-Install -Code 10016 -Message ('The first boot files take {0:N0} MB and there are {1:N0} MB free on {2}. Run the script from a USB drive, or from Windows with DownloadImageIn Windows. No disk was modified.' -f ($firstBoot.Size / 1MB), ($free / 1MB), [IO.Path]::GetPathRoot($Destination))
        }
        Copy-FirstBootFile -FirstBoot $firstBoot -Destination $Destination
    }
    Clear-ReadOnly -Path $Destination
    $result
}

function Clear-ReadOnly {
    # What is copied from an ISO is read-only, and could not be changed or deleted later.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$Path)
    $files = if ([IO.Directory]::Exists($Path)) { [IO.Directory]::GetFiles($Path, '*', [IO.SearchOption]::AllDirectories) } else { @($Path) }
    foreach ($file in $files) { [IO.File]::SetAttributes($file, [IO.FileAttributes]::Normal) }
}

function Find-DiskFile {
    # First path in the list that exists on any partition of the disk. Empty if there is none.
    param([int]$Number, [string[]]$Path)
    foreach ($partition in @(Get-Partition -DiskNumber $Number -ErrorAction SilentlyContinue)) {
        $letter = ([string]$partition.DriveLetter).Trim([char]0, ' ')
        if (-not $letter) { continue }
        foreach ($item in $Path) { if (Test-VolumeFile -Letter $letter -Path $item) { return "${letter}:$item" } }
    }
    ''
}

function Get-MediaDiskReason {
    # Reason why a disk must not be touched. Empty = it is not the media and nothing suggests it is.
    param([Parameter(Mandatory = $true)] [psobject]$Disk, [Parameter(Mandatory = $true)] [psobject]$Media)
    if ($Media.DiskNumber -contains [int]$Disk.Number) { return 'INSTALLATION MEDIA (contains this script or the WinPE boot files)' }
    if ($Media.Identified) { return '' }
    # Chosen as the target in the previous Windows. What follows are only guesses for when the media is unknown.
    if ([int]$Disk.Number -eq $script:StagedDisk) { return '' }
    if (@('USB', 'SD', 'MMC') -contains [string]$Disk.BusType) { return "POSSIBLE INSTALLATION MEDIA (removable, $($Disk.BusType))" }
    # Media without a partition table: the volume takes up the whole disk.
    foreach ($size in $Media.UnknownSize) {
        if ($size -gt 0 -and [Math]::Abs($Disk.Size - $size) -lt $Disk.Size * 0.02) { return 'POSSIBLE INSTALLATION MEDIA (same size as the script drive)' }
    }
    $found = Find-DiskFile -Number $Disk.Number -Path $Media.ScriptPath, '\sources\boot.wim'
    if ($found) { return "POSSIBLE INSTALLATION MEDIA (contains $found)" }
    ''
}

function Test-SolidState {
    # $true only if Windows confirms it is an SSD. When in doubt, $false.
    param([Parameter(Mandatory = $true)] [psobject]$Disk)
    if ([string]$Disk.BusType -eq 'NVMe') { return $true }
    $physical = Get-PhysicalDisk -ErrorAction SilentlyContinue | Where-Object { [string]$_.DeviceId -eq [string]$Disk.Number } | Select-Object -First 1
    if (-not $physical) { return $false }
    $media = [string]$physical.MediaType
    if ($media -eq 'SSD') { return $true }
    if ($media -eq 'HDD') { return $false }
    # No type reported (RAID, virtual machines): speed 0 = non-rotational; 4294967295 = unknown.
    $null -ne $physical.SpindleSpeed -and [uint32]$physical.SpindleSpeed -eq 0
}

function Get-DiskFingerprint {
    # Identifies the disk even if numbering changes when a USB drive is connected or removed.
    param([Parameter(Mandatory = $true)] [psobject]$Disk)
    # Path is the PnP path: it does not depend on the partitions, unlike UniqueId on some disks.
    '{0}|{1}|{2}|{3}' -f ([string]$Disk.Path).Trim(), ([string]$Disk.SerialNumber).Trim(), ([string]$Disk.FriendlyName).Trim(), $Disk.Size
}

function Get-DiskInventory {
    # All disks. Empty Reason = suitable as a target.
    param([Parameter(Mandatory = $true)] [psobject]$Media)
    foreach ($disk in @(Get-Disk | Sort-Object -Property Number)) {
        $mediaReason = Get-MediaDiskReason -Disk $disk -Media $Media
        $isMedia = [bool]$mediaReason
        $reason = ''
        if ($isMedia) { $reason = $mediaReason }
        elseif ($AllowedBusType -notcontains [string]$disk.BusType) { $reason = "external or bus type not allowed ($($disk.BusType))" }
        elseif ($disk.Size -lt ($MinimumTargetGB * 1GB)) { $reason = "less than $MinimumTargetGB GB" }
        New-Object psobject -Property @{
            Number = [int]$disk.Number; Name = ([string]$disk.FriendlyName).Trim(); BusType = [string]$disk.BusType; Size = [long]$disk.Size
            IsSsd = (Test-SolidState -Disk $disk); IsMedia = $isMedia; Reason = $reason; Fingerprint = (Get-DiskFingerprint -Disk $disk)
        }
    }
}

function Assert-DiskSafe {
    # Last line of defense. Called right before EVERY operation that modifies a disk; rechecks everything from scratch.
    param([Parameter(Mandatory = $true)] [psobject]$Disk)
    if ($WhatIfPreference) { Stop-Install -Code 10007 -Message 'Simulation: disk operation blocked.' }
    $media = Get-InstallMedia -ScriptDirectory $PSScriptRoot
    $current = Get-Disk -Number $Disk.Number -ErrorAction SilentlyContinue
    if (-not $current) { Stop-Install -Code 10007 -Message "Disk $($Disk.Number) is no longer available." }
    if ((Get-DiskFingerprint -Disk $current) -ne $Disk.Fingerprint) { Stop-Install -Code 10007 -Message "Disk $($Disk.Number) is no longer the one selected. Operation refused." }
    $mediaReason = Get-MediaDiskReason -Disk $current -Media $media
    if ($mediaReason) { Stop-Install -Code 10007 -Message "Disk $($Disk.Number): $mediaReason. Operation refused." }
    if ($AllowedBusType -notcontains [string]$current.BusType) { Stop-Install -Code 10007 -Message "Disk $($Disk.Number) uses a bus type that is not allowed ($($current.BusType)). Operation refused." }
}

function Assert-TargetAvailable {
    param([AllowEmptyCollection()] [object[]]$Inventory)
    if (@($Inventory | Where-Object { -not $_.Reason }).Count -gt 0) { return }
    if ($Inventory.Count -eq 0) { Stop-Install -Code 10005 -Message 'No disk was detected. The storage driver may be missing (Intel RST/VMD).' }
    if (@($Inventory | Where-Object { -not $_.IsMedia }).Count -eq 0) {
        $why = @($Inventory | ForEach-Object { 'disk {0}: {1}' -f $_.Number, $_.Reason }) -join '; '
        Stop-Install -Code 10005 -Message "There is no other disk to install to. $why. If the internal disk is missing, it may need the storage driver (Intel RST/VMD)."
    }
    $detail = @($Inventory | ForEach-Object { 'disk {0} {1}: {2}' -f $_.Number, $_.Name, $_.Reason }) -join '; '
    Stop-Install -Code 10005 -Message "No disk is suitable as a target. $detail"
}

function Select-TargetDisk {
    # Selection without prompts.
    param([AllowEmptyCollection()] [object[]]$Inventory, [hashtable]$WindowsByDisk = @{})
    Assert-TargetAvailable -Inventory $Inventory
    $eligible = @($Inventory | Where-Object { -not $_.Reason })
    if ($DiskNumber -ge 0) {
        $chosen = @($Inventory | Where-Object { $_.Number -eq $DiskNumber })
        if ($chosen.Count -eq 0) { Stop-Install -Code 10005 -Message "Disk $DiskNumber specified in -DiskNumber does not exist." }
        if ($chosen[0].Reason) { Stop-Install -Code 10005 -Message "Disk $DiskNumber cannot be used: $($chosen[0].Reason)." }
        return $chosen[0]
    }
    if ($DiskMode -eq 'WindowsOld') {
        $withWindows = @($eligible | Where-Object { $WindowsByDisk.ContainsKey($_.Number) -and @($WindowsByDisk[$_.Number]).Count -gt 0 })
        if ($withWindows.Count -gt 0) { $eligible = $withWindows }
    }
    if ($eligible.Count -eq 1) { return $eligible[0] }
    if ($MultipleDiskPolicy -eq 'PreferSsd') {
        return $eligible | Sort-Object -Property @{ Expression = { $_.BusType -eq 'NVMe' }; Descending = $true },
            @{ Expression = { $_.IsSsd }; Descending = $true }, Size, Number | Select-Object -First 1
    }
    $list = @($eligible | ForEach-Object { 'disk {0} {1}' -f $_.Number, $_.Name }) -join '; '
    Stop-Install -Code 10006 -Message "There are several possible disks ($list). Specify DiskNumber or MultipleDiskPolicy."
}

function Get-FreeDriveLetter {
    param([int]$Count = 1)
    $used = @(Get-CimInstance -ClassName Win32_LogicalDisk | ForEach-Object { $_.DeviceID.Substring(0, 1) })
    $used += @(Get-PSDrive -PSProvider FileSystem | ForEach-Object { $_.Name })
    $free = @('W', 'S', 'R', 'V', 'T', 'U', 'Q', 'P', 'O', 'N', 'M', 'L', 'K', 'J', 'I', 'H', 'G' | Where-Object { $used -notcontains $_ })
    if ($free.Count -lt $Count) { Stop-Install -Code 10011 -Message 'No free drive letters left.' }
    $free | Select-Object -First $Count
}

function Get-ReserveMB {
    # Unpartitioned space. Zero if not requested or if it is not an SSD.
    param([Parameter(Mandatory = $true)] [psobject]$Disk, [bool]$Enabled)
    if (-not $Enabled -or -not $Disk.IsSsd) { return 0 }
    [int][Math]::Ceiling($Disk.Size / 1MB * $OverprovisionPercent / 100)
}

function Get-WindowsPartitionMB {
    param([psobject]$Disk, [int]$ReserveMB)
    # 64 MB of slack for alignment and the GPT tables.
    [int]([Math]::Floor($Disk.Size / 1MB) - $EfiPartitionMB - $MsrPartitionMB - $RecoveryPartitionMB - $ReserveMB - 64)
}

function Get-DiskPartLayout {
    # Layout recommended by Microsoft: EFI, MSR, Windows, Recovery and, at the end, the reserve.
    # DeletePartition: numbers of the partitions to delete, instead of cleaning the disk, when one of them has the image. The recovery partition is then
    # created at the end (Complete-Target), when its place is free.
    param([int]$WindowsMB, [string]$SystemLetter, [string]$WindowsLetter, [string]$RecoveryLetter, [int[]]$DeletePartition, [switch]$KeepImage)
    # With the image in the middle there are several free spaces, and diskpart could choose any of them: the position (in KB) is given, from 1 MB.
    $at = if ($KeepImage) { ' offset=1024', " offset=$((1 + $EfiPartitionMB) * 1024)", " offset=$((1 + $EfiPartitionMB + $MsrPartitionMB) * 1024)" } else { '', '', '' }
    'attributes disk clear readonly noerr'
    'online disk noerr'
    if ($KeepImage) { foreach ($number in $DeletePartition) { "select partition $number"; 'delete partition override' } }
    else {
        'clean'
        'convert gpt'
    }
    "create partition efi size=$EfiPartitionMB$($at[0])"
    'format quick fs=fat32 label="System"'
    "assign letter=$SystemLetter"
    "create partition msr size=$MsrPartitionMB$($at[1])"
    "create partition primary size=$WindowsMB$($at[2])"
    'format quick fs=ntfs label="Windows"'
    "assign letter=$WindowsLetter"
    if ($RecoveryPartitionMB -gt 0 -and -not $KeepImage) { Get-RecoveryLayout -Letter $RecoveryLetter }
}

function Get-RecoveryLayout {
    # OffsetMB: position. 0 = right after the previous partition, on a disk that was cleaned.
    param([string]$Letter, [long]$OffsetMB = 0)
    "create partition primary size=$RecoveryPartitionMB$(if ($OffsetMB) { " offset=$($OffsetMB * 1024)" })"
    'format quick fs=ntfs label="Recovery"'
    "assign letter=$Letter"
    'set id="de94bba4-06d1-4d40-a16a-bfd50179d6ac"'
    'gpt attributes=0x8000000000000001'
}

function Get-FirstWindowsMB {
    # Size of the Windows partition when it is created. If the image is on the same disk, it has to fit before it, and grows at the end.
    param([psobject]$Disk, [int]$ReserveMB, [psobject]$ImagePartition)
    $total = Get-WindowsPartitionMB -Disk $Disk -ReserveMB $ReserveMB
    if (-not $ImagePartition) { return $total }
    [int][Math]::Min($total, [Math]::Floor($ImagePartition.Offset / 1MB) - $EfiPartitionMB - $MsrPartitionMB - 4)   # 4 MB for the alignment
}

function Find-ImagePartition {
    # Reads again the partition that has the image. By its position and size: its number can change when others are deleted and created.
    param([psobject]$Disk, [psobject]$Info)
    $found = @(Get-PartitionInfo -Number $Disk.Number | Where-Object { $_.Offset -eq $Info.Offset -and $_.Size -eq $Info.Size })
    if ($found.Count -ne 1) { Stop-Install -Code 10011 -Message "The temporary partition with the image is not on disk $($Disk.Number)." }
    $found[0]
}

function Clear-SsdReserve {
    # Quick format sends TRIM, so the SSD knows the reserved area is free. No noerr: if creation fails, diskpart stops.
    param([psobject]$Disk, [int]$ReserveMB)
    if (-not $ReserveMB) { return }
    Invoke-DiskPart -Disk $Disk -AllowFailure -Command 'create partition primary', 'format quick fs=ntfs', 'delete partition override'
    Write-InstallLog -Message ('SSD reserve: {0:N0} GB unpartitioned.' -f ($ReserveMB / 1024))
}

function Invoke-DiskPart {
    # Always on the verified disk: the "select disk" command itself is generated here.
    param([Parameter(Mandatory = $true)] [psobject]$Disk, [Parameter(Mandatory = $true)] [string[]]$Command, [switch]$AllowFailure)
    $file = Join-Path $env:TEMP ('dp-{0}.txt' -f [Guid]::NewGuid().ToString('N'))
    try {
        $lines = @("select disk $($Disk.Number)") + $Command + 'exit'
        [IO.File]::WriteAllLines($file, [string[]]$lines, [Text.Encoding]::ASCII)
        foreach ($line in $lines) { Write-InstallLog -Level DEBUG -Message "    diskpart: $line" }
        Assert-DiskSafe -Disk $Disk
        $result = Invoke-Tool -FilePath (Join-Path $env:SystemRoot 'System32\diskpart.exe') -ArgumentList '/s', $file
    } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
    Update-HostStorageCache -ErrorAction SilentlyContinue   # Get-Partition does not always see diskpart changes right away
    if ($result.ExitCode -eq 0) { return }
    if ($AllowFailure) { Write-InstallLog -Level WARN -Message "diskpart exited with code $($result.ExitCode). Continuing."; return }
    Stop-Install -Code 10011 -Message "diskpart exited with code $($result.ExitCode): $(@($result.Output | Where-Object { $_.Trim() } | Select-Object -Last 2) -join ' ')"
}

function Assert-TargetVolume {
    # Checks that a newly prepared drive letter responds and belongs to the target disk.
    param([psobject]$Disk, [string]$Letter)
    for ($attempt = 0; $attempt -lt 15; $attempt++) {
        if ($attempt) { Start-Sleep -Seconds 1 }
        [void](Get-PSDrive -PSProvider FileSystem)   # Forces PowerShell to detect new drives
        if (-not (Test-Path -LiteralPath "${Letter}:\")) { continue }
        $drive = Resolve-DriveLetter -Letter $Letter
        if ($drive.Kind -eq 'Disk' -and $drive.Number -eq $Disk.Number) { return }
    }
    Stop-Install -Code 10011 -Message "Drive ${Letter}: does not respond or does not belong to disk $($Disk.Number)."
}

function Get-PartitionInfo {
    # Partitions of a disk with what is needed to show and select them.
    param([int]$Number)
    foreach ($partition in @(Get-Partition -DiskNumber $Number -ErrorAction SilentlyContinue | Sort-Object -Property Offset)) {
        $letter = ([string]$partition.DriveLetter).Trim([char]0, ' ')
        $label = ''; $fileSystem = ''; $free = [long]0; $hasWindows = $false; $locked = $false
        if ($letter) {
            $logical = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='${letter}:'" -ErrorAction SilentlyContinue
            if ($logical) { $label = [string]$logical.VolumeName; $fileSystem = [string]$logical.FileSystem; $free = [long]$logical.FreeSpace }
            $locked = Test-BitLockerLocked -Letter $letter
            if (-not $locked) {
                $hasWindows = [IO.File]::Exists("${letter}:\Windows\System32\ntoskrnl.exe") -and [IO.File]::Exists("${letter}:\Windows\System32\config\SYSTEM")
            }
        }
        $gptType = ([string]$partition.GptType).ToLowerInvariant()
        $kind = switch ($gptType) {
            $script:EspType { 'EFI system' }
            '{e3c9e316-0b5c-4db8-817d-f92df00215ae}' { 'MSR reserved' }
            '{de94bba4-06d1-4d40-a16a-bfd50179d6ac}' { 'Recovery' }
            default { 'Data' }
        }
        New-Object psobject -Property @{
            Number = [int]$partition.PartitionNumber; Letter = $letter; Size = [long]$partition.Size; Offset = [long]$partition.Offset; Kind = $kind; GptType = $gptType
            Label = $label; FileSystem = $fileSystem; Free = $free; HasWindows = $hasWindows; Locked = $locked
        }
    }
}

function Get-VerifiedPartition {
    # Reads the partition again and confirms it is the one that was shown.
    param([psobject]$Disk, [psobject]$Info)
    Assert-DiskSafe -Disk $Disk
    $partition = Get-Partition -DiskNumber $Disk.Number -PartitionNumber $Info.Number -ErrorAction SilentlyContinue
    if (-not $partition -or [long]$partition.Offset -ne $Info.Offset -or [long]$partition.Size -ne $Info.Size) {
        Stop-Install -Code 10007 -Message "Partition $($Info.Number) on disk $($Disk.Number) changed. Operation refused."
    }
    $partition
}

function Format-TargetPartition {
    param([psobject]$Disk, [psobject]$Info, [string]$Label)
    $partition = Get-VerifiedPartition -Disk $Disk -Info $Info
    try { Format-Volume -Partition $partition -FileSystem NTFS -NewFileSystemLabel $Label -Force -Confirm:$false | Out-Null }
    catch { Stop-Install -Code 10011 -Message "Could not format partition $($Info.Number): $($_.Exception.Message)" }
}

function Get-PartitionLetter {
    # Drive letter of a partition; assigns one if it has none.
    param([psobject]$Disk, [psobject]$Info)
    if ($Info.Letter) { return $Info.Letter }
    [void](Get-VerifiedPartition -Disk $Disk -Info $Info)
    $letter = Get-FreeDriveLetter
    try { Add-PartitionAccessPath -DiskNumber $Disk.Number -PartitionNumber $Info.Number -AccessPath "${letter}:" }
    catch { Stop-Install -Code 10011 -Message "Could not assign a drive letter to partition $($Info.Number): $($_.Exception.Message)" }
    Assert-TargetVolume -Disk $Disk -Letter $letter
    $letter
}

function Get-BitLockerVolumeInfo {
    param([string]$Letter)
    Get-CimInstance -Namespace 'root\cimv2\Security\MicrosoftVolumeEncryption' -ClassName Win32_EncryptableVolume -Filter "DriveLetter='${Letter}:'" -ErrorAction SilentlyContinue
}

function Test-BitLockerLocked {
    param([string]$Letter)
    $volume = Get-BitLockerVolumeInfo -Letter $Letter
    if (-not $volume) { return $false }
    [int](Invoke-CimMethod -InputObject $volume -MethodName GetLockStatus).LockStatus -eq 1
}

function Unlock-TargetVolume {
    # Prompts for the recovery key. Used only from the menu.
    param([string]$Letter)
    $key = ([string](Read-Host "  ${Letter}: is locked by BitLocker. 48-digit recovery key (Enter = cancel)")).Trim()
    if (-not $key) { return $false }
    $result = Invoke-CimMethod -InputObject (Get-BitLockerVolumeInfo -Letter $Letter) -MethodName UnlockWithNumericalPassword -Arguments @{ NumericalPassword = $key }
    if ($result.ReturnValue -eq 0) { return $true }
    Write-Host ('  Could not unlock (0x{0:X8}).' -f $result.ReturnValue) -ForegroundColor Yellow
    $false
}

function Suspend-TargetBitLocker {
    # Without this, the new Windows would ask for the recovery key on first boot. RebootCount 0 = until it is resumed by hand.
    param([string]$Letter, [uint32]$RebootCount = 0)
    $volume = Get-BitLockerVolumeInfo -Letter $Letter
    if (-not $volume) { return $false }
    if ([int](Invoke-CimMethod -InputObject $volume -MethodName GetProtectionStatus).ProtectionStatus -ne 1) { return $false }
    $result = Invoke-CimMethod -InputObject $volume -MethodName DisableKeyProtectors -Arguments @{ DisableCount = $RebootCount }
    if ($result.ReturnValue -ne 0) { Stop-Install -Code 10017 -Message ('Could not suspend BitLocker on {0}: (0x{1:X8}).' -f $Letter, $result.ReturnValue) }
    if ($RebootCount) { Write-InstallLog -Level WARN -Message "BitLocker is suspended on ${Letter}: until this Windows has started $RebootCount time(s)." }
    else { Write-InstallLog -Level WARN -Message "BitLocker is now suspended on ${Letter}:. Resume it from the new Windows." }
    $true
}
#endregion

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

function Write-NetworkMessage([string]$Message, [string]$Level = 'INFO') { Write-InstallLog -Message $Message -Level $Level }

function Connect-InstallNetwork {
    # Sets up the network before the first network source. If it fails, the sources are still tried: each one has its own time limit.
    # Does nothing if it was already done, or in the running Windows, which manages its own network.
    param([psobject]$Media)
    if ($script:NetworkTried -or $script:Preparing) { return }
    $script:NetworkTried = $true
    # Unattended installations must never stop at a menu.
    $mode = if ($WifiMode -eq 'Prompt' -and $DiskMode -ne 'Menu') { 'ProfileOnly' } else { $WifiMode }
    $folders = @(Get-UnattendCandidate -Path $WifiProfilePath -ScriptDirectory $PSScriptRoot -MediaLetter $Media.Letter)
    $own = Join-Path $env:TEMP 'Win-Install-wifi'   # Wi-Fi network that the previous Windows was using
    try {
        if ($script:Prepared -and $script:Prepared.WifiProfile) {
            [void][IO.Directory]::CreateDirectory($own)
            [IO.File]::WriteAllText((Join-Path $own 'prepared.xml'), $script:Prepared.WifiProfile, (New-Object Text.UTF8Encoding($false)))
            $folders = @($own) + $folders
        }
        [void](Initialize-Network -Order $NetworkOrder -EthernetTimeoutSec $EthernetTimeoutSec -WifiTimeoutSec $WifiTimeoutSec -WifiMode $mode -ProfileFolder $folders)
    } catch { Write-InstallLog -Level WARN -Message "Network setup failed: $($_.Exception.Message)" }
    finally { Remove-Item -LiteralPath $own -Recurse -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

#region Signature check (this block is identical in Win-Install.ps1 and Manage-ImageSigning.ps1)
function Get-SigningAlgorithm {
    # RS = RSA PKCS#1 v1.5, PS = RSA-PSS, ES = ECDSA (P-256, P-384, P-521). The number is the SHA-2 size.
    param([string]$Name)
    if ($Name -cnotmatch '^(RS|PS|ES)(256|384|512)$') { throw "Algorithm not supported: $Name" }
    $family = $Matches[1]; $size = [int]$Matches[2]
    New-Object psobject -Property @{
        Family  = $(if ($family -eq 'ES') { 'ECDSA' } else { 'RSA' })
        Hash    = New-Object Security.Cryptography.HashAlgorithmName("SHA$size")
        Padding = $(if ($family -eq 'PS') { [Security.Cryptography.RSASignaturePadding]::Pss } else { [Security.Cryptography.RSASignaturePadding]::Pkcs1 })
        Curve   = $(switch ($size) { 256 { 'P-256' } 384 { 'P-384' } 512 { 'P-521' } })
    }
}

function Get-RsaProvider {
    # In PowerShell 5.1 the default RSA class supports neither PSS nor every SHA-2 size: RSACng does.
    if ($PSVersionTable.PSVersion.Major -lt 6) { New-Object Security.Cryptography.RSACng } else { [Security.Cryptography.RSA]::Create() }
}

function Get-EcCurve {
    param([string]$Name)
    switch ($Name) {
        'P-256' { [Security.Cryptography.ECCurve+NamedCurves]::nistP256 }
        'P-384' { [Security.Cryptography.ECCurve+NamedCurves]::nistP384 }
        'P-521' { [Security.Cryptography.ECCurve+NamedCurves]::nistP521 }
        default { throw "Curve not supported: $Name" }
    }
}

function Get-SigningKeyId {
    # Computed from the key itself, so a wrong label in a file cannot be trusted by mistake.
    param([string]$Algorithm, [byte[]]$First, [byte[]]$Second)
    $text = '{0}|{1}|{2}' -f $Algorithm, [Convert]::ToBase64String($First), [Convert]::ToBase64String($Second)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))) -replace '-', '').Substring(0, 32).ToLowerInvariant() } finally { $sha.Dispose() }
}

function ConvertFrom-PublicKeyText {
    # Loads a public key file (*.pub.json). The algorithm comes from the key, never from the signature file.
    param([string]$Text)
    $json = $Text | ConvertFrom-Json
    if ([string]$json.type -cne 'win-install-public-key' -or [int]$json.version -ne 1) { throw 'it is not a public key file' }
    $algorithm = [string]$json.algorithm
    $info = Get-SigningAlgorithm -Name $algorithm
    if ($info.Family -eq 'RSA') {
        $first = [Convert]::FromBase64String([string]$json.n); $second = [Convert]::FromBase64String([string]$json.e)
        if ($first.Length -lt 256) { throw 'RSA keys must have at least 2048 bits' }
        $parameters = New-Object Security.Cryptography.RSAParameters
        $parameters.Modulus = $first; $parameters.Exponent = $second
        $provider = Get-RsaProvider
    } else {
        $first = [Convert]::FromBase64String([string]$json.x); $second = [Convert]::FromBase64String([string]$json.y)
        $point = New-Object Security.Cryptography.ECPoint
        $point.X = $first; $point.Y = $second
        $parameters = New-Object Security.Cryptography.ECParameters
        $parameters.Curve = Get-EcCurve -Name $info.Curve
        $parameters.Q = $point
        $provider = [Security.Cryptography.ECDsa]::Create()
    }
    $provider.ImportParameters($parameters)
    New-Object psobject -Property @{ KeyId = (Get-SigningKeyId -Algorithm $algorithm -First $first -Second $second); Algorithm = $algorithm; Provider = $provider }
}

function Test-SignedByte {
    param([psobject]$Key, [byte[]]$Data, [byte[]]$Signature)
    $info = Get-SigningAlgorithm -Name $Key.Algorithm
    if ($info.Family -eq 'RSA') { $Key.Provider.VerifyData($Data, $Signature, $info.Hash, $info.Padding) }
    else { $Key.Provider.VerifyData($Data, $Signature, $info.Hash) }
}

function Read-ImageSignature {
    # Returns the signed data (File, Size, HashAlgorithm, Hash, KeyId) only if one of the trusted keys signed it. Otherwise, it throws.
    param([string]$Text, [AllowEmptyCollection()] [object[]]$Key)
    try {
        $json = $Text | ConvertFrom-Json
        if ([string]$json.type -cne 'win-install-image-signature' -or [int]$json.version -ne 1) { throw 'unexpected type' }
        $payload = [Convert]::FromBase64String([string]$json.payload)
        $signatures = @($json.signatures | ForEach-Object { New-Object psobject -Property @{ KeyId = [string]$_.keyId; Value = [Convert]::FromBase64String([string]$_.signature) } })
    } catch { throw 'the signature file is not valid' }
    $signer = $null
    foreach ($signature in $signatures) {
        foreach ($candidate in @($Key | Where-Object { $_.KeyId -ceq $signature.KeyId })) {
            if (-not (Test-SignedByte -Key $candidate -Data $payload -Signature $signature.Value)) { throw "the signature made with key $($candidate.KeyId) is not valid" }
            if (-not $signer) { $signer = $candidate }
        }
    }
    if (-not $signer) {
        $ids = @($signatures | ForEach-Object { $_.KeyId -replace '[^0-9a-f]', '' }) -join ', '
        throw "it was not signed with any trusted key (signed with: $ids)"
    }
    # From here on the contents are trusted.
    $data = [Text.Encoding]::UTF8.GetString($payload) | ConvertFrom-Json
    if ([string]$data.type -cne 'win-install-image') { throw 'the signed data is not about an image' }
    $length = switch -CaseSensitive ([string]$data.hashAlgorithm) { 'SHA256' { 64 } 'SHA384' { 96 } 'SHA512' { 128 } default { throw 'the signed hash algorithm is not allowed' } }
    if ([string]$data.hash -notmatch "^[0-9a-fA-F]{$length}$") { throw 'the signed hash is not valid' }
    New-Object psobject -Property @{
        File = [string]$data.file; Size = [long]$data.size; HashAlgorithm = [string]$data.hashAlgorithm; Hash = [string]$data.hash
        KeyId = $signer.KeyId; Algorithm = $signer.Algorithm; Payload = $payload; Signatures = $signatures
    }
}
#endregion

#region Secure connections and credentials
function Test-PublicServerOnly {
    # $true if the only servers are those of Internxt or Google Drive. Then the certificates of the own servers are not needed.
    $active = @(Get-ActiveSource)
    if ($active -notcontains 'Url' -or @(Get-ImagePlace -Type Url | Where-Object { -not (Get-ShareService -Url $_) }).Count -gt 0) { return $false }
    if ($active -contains 'Smb' -and $SmbTransport -eq 'Quic') { return $false }
    -not ($SignatureMode -ne 'Off' -and $ImageSignaturePath -match '^https://' -and -not (Get-ShareService -Url $ImageSignaturePath))
}

function Get-ServerCertificateFile {
    # Files of ServerCertificatePath. A missing folder is normal; a missing file is an error.
    param([string]$ScriptDirectory, [AllowEmptyCollection()] [string[]]$MediaLetter)
    if (-not $ServerCertificatePath -or (Test-PublicServerOnly)) { return }
    $candidates = @(Get-UnattendCandidate -Path $ServerCertificatePath -ScriptDirectory $ScriptDirectory -MediaLetter $MediaLetter)
    $file = @($candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) | Select-Object -First 1
    if ($file) { return $file }
    if ($ServerCertificatePath -match '\.(cer|crt|pem|der)$') { Stop-Install -Code 10002 -Message "Server certificate not found: $ServerCertificatePath" }
    foreach ($folder in @($candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Container })) {
        foreach ($item in @(Get-ChildItem -LiteralPath $folder -File | Sort-Object -Property Name)) {
            if ($item.Extension -match '^\.(pfx|p12|key)$') { Stop-Install -Code 10002 -Message "$($item.Name) contains a private key. Remove it from the media: only the public certificate is needed." }
            if ($item.Extension -match '^\.(cer|crt|pem|der)$') { $item.FullName }
        }
    }
}

function ConvertFrom-CertificateFile {
    # Certificates in a PEM (one or several) or DER file.
    param([string]$Path)
    $bytes = [IO.File]::ReadAllBytes($Path)
    $text = [Text.Encoding]::ASCII.GetString($bytes)
    if ($text -match 'PRIVATE KEY-----') { throw 'it contains a private key. Remove it from the media: only the public certificate is needed' }
    $blocks = [regex]::Matches($text, '(?s)-----BEGIN CERTIFICATE-----(.+?)-----END CERTIFICATE-----')
    if ($blocks.Count -eq 0) { return (New-Object Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, $bytes)) }
    foreach ($block in $blocks) {
        New-Object Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, [Convert]::FromBase64String(($block.Groups[1].Value -replace '\s', '')))
    }
}

function Test-SelfSigned {
    param([Security.Cryptography.X509Certificates.X509Certificate2]$Certificate)
    [Convert]::ToBase64String($Certificate.SubjectName.RawData) -ceq [Convert]::ToBase64String($Certificate.IssuerName.RawData)
}

function Import-ServerCertificate {
    # Loads the certificates and writes them to a file for curl. A damaged file is an error, so that it cannot go unnoticed.
    param([string]$ScriptDirectory, [AllowEmptyCollection()] [string[]]$MediaLetter)
    if (Test-PublicServerOnly) {
        $service = @(Get-ImagePlace -Type Url | ForEach-Object { Get-ShareService -Url $_ } | Select-Object -Unique) -join ' and '
        Write-InstallLog -Message "${service}: public certificate. The certificates in ServerCertificatePath are not used."
        return
    }
    $certificates = @()
    foreach ($file in @(Get-ServerCertificateFile -ScriptDirectory $ScriptDirectory -MediaLetter $MediaLetter)) {
        $name = Split-Path -Path $file -Leaf
        try { $loaded = @(ConvertFrom-CertificateFile -Path $file) }
        catch { Stop-Install -Code 10002 -Message "Could not load server certificate ${name}: $($_.Exception.Message)" }
        foreach ($certificate in $loaded) {
            Write-InstallLog -Message "Server certificate: $name ($($certificate.Subject), until $($certificate.NotAfter.ToString('yyyy-MM-dd')), $($certificate.Thumbprint))"
            if ((Get-Date) -lt $certificate.NotBefore -or (Get-Date) -gt $certificate.NotAfter) {
                Write-InstallLog -Level WARN -Message "$name is not valid on the date of this computer ($(Get-Date -Format 'yyyy-MM-dd HH:mm')). Check the certificate and the clock."
            }
        }
        $certificates += $loaded
    }
    if ($certificates.Count -eq 0) { return }
    # Windows builds the chain up to a root. A certificate issued by a CA proves nothing without that CA.
    if (@($certificates | Where-Object { Test-SelfSigned -Certificate $_ }).Count -eq 0) {
        Stop-Install -Code 10002 -Message "The server certificates do not include a root. Add the certificate of the root CA above '$($certificates[0].Issuer)'."
    }
    $lines = foreach ($certificate in $certificates) {
        '-----BEGIN CERTIFICATE-----'
        [Convert]::ToBase64String($certificate.RawData) -split '(.{64})' | Where-Object { $_ }
        '-----END CERTIFICATE-----'
    }
    $script:CertificateFile = Join-Path $env:TEMP 'Win-Install-certs.pem'
    [IO.File]::WriteAllLines($script:CertificateFile, [string[]]$lines, [Text.Encoding]::ASCII)
    $certificates
}

function Add-TrustedCertificate {
    # SMB over QUIC uses the Windows certificate store. In WinPE it is in RAM: the change is lost on restart.
    param([AllowEmptyCollection()] [object[]]$Certificate)
    foreach ($item in $Certificate) {
        $name = if (Test-SelfSigned -Certificate $item) { 'Root' } else { 'CA' }
        $store = New-Object Security.Cryptography.X509Certificates.X509Store($name, 'LocalMachine')
        $store.Open('ReadWrite')
        try { $store.Add($item) } finally { $store.Close() }
    }
}

function Import-PublicRoot {
    # CAs that the previous Windows trusted. WinPE includes only a few and gets the others from the internet, if it can. They stay in RAM.
    param([AllowEmptyCollection()] [string[]]$Certificate)
    if (-not $Certificate) { return }
    try {
        Add-TrustedCertificate -Certificate @($Certificate | ForEach-Object { New-Object Security.Cryptography.X509Certificates.X509Certificate2 -ArgumentList (, [Convert]::FromBase64String($_)) })
        Write-InstallLog -Message "$($Certificate.Count) CAs that the previous Windows trusted were added to WinPE."
    } catch { Write-InstallLog -Level WARN -Message "The CAs of the previous Windows could not be added: $($_.Exception.Message)" }
}

function Assert-SecureSetting {
    # Stops at the beginning if the configuration asks for something that is not secure. Redirects are checked by curl.
    param([AllowEmptyCollection()] [string[]]$Source)
    if (-not $RequireSecureConnection) {
        Write-InstallLog -Level WARN -Message 'RequireSecureConnection is false: http://, unchecked certificates, and SMB without encryption are accepted.'
        return
    }
    $plain = @()
    if ($Source -contains 'Url' -and @(Get-ImagePlace -Type Url | Where-Object { $_ -match '^http://' }).Count -gt 0) { $plain += 'ImageUrl' }
    if ($SignatureMode -ne 'Off' -and $ImageSignaturePath -match '^http://') { $plain += 'ImageSignaturePath' }
    if ($plain.Count -gt 0) { Stop-Install -Code 10002 -Message "$($plain -join ' and ') uses http://, which is not secure. Use https://, or set RequireSecureConnection to false." }
}

function Assert-CurlVersion {
    # The curl included in Windows accepts a certificate file since version 7.60.
    if (-not $script:CertificateFile -or -not $RequireSecureConnection) { return }
    $text = [string](@((Invoke-Tool -FilePath $script:CurlExe -ArgumentList '--version').Output) | Select-Object -First 1)
    if ($text -match '^curl (\d+\.\d+)' -and [version]$Matches[1] -lt [version]'7.60') {
        Stop-Install -Code 10001 -Message "curl $($Matches[1]) cannot use the certificates in ServerCertificatePath. Build WinPE again with a newer curl.exe (-CurlPath)."
    }
}

function Get-ServerCredential {
    # Credential for a server: the one entered on the screen or, otherwise, ObfuscatedCredential.
    param([string]$Server)
    if ($script:ServerCredential.ContainsKey($Server)) { $script:ServerCredential[$Server] } else { $script:Credential }
}

function Request-ServerCredential {
    # Asks for the credentials of a server, also in unattended mode: without them that source cannot be used.
    param([string]$Server, [string]$Reason)
    if ($script:SkippedServer -contains $Server) { Stop-Install -Code 10021 -Message "$Server asks for credentials and none were entered" }
    $watch = $script:CheckWatch
    $paused = $watch -and $watch.IsRunning
    if ($paused) { $watch.Stop() }
    $user = ''; $password = $null
    try {
        Write-InstallLog -Level WARN -Message "${Server}: $Reason. Waiting for a user name and password."
        Write-Host "`n  CREDENTIALS FOR $Server" -ForegroundColor Cyan
        $user = ([string](Read-Host '  User (DOMAIN\user or SERVER\user; Enter = do not use this server)')).Trim()
        if ($user) { $password = Read-Host '  Password' -AsSecureString }
    } catch {
        Write-InstallLog -Level WARN -Message "Credentials cannot be requested: $($_.Exception.Message)"
        $user = ''
    } finally { if ($paused) { $watch.Start() } }
    if (-not $user) {
        $script:SkippedServer += $Server
        Stop-Install -Code 10021 -Message "$Server asks for credentials and none were entered"
    }
    $script:ServerCredential[$Server] = New-Object Management.Automation.PSCredential($user, $password)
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

#region Image
function Test-WimHeader {
    # WIM and ESD files start with "MSWIM". Detects error pages downloaded with status 200.
    param([string]$Path)
    $stream = [IO.File]::Open($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite)
    try {
        $buffer = New-Object byte[] 5
        if ($stream.Read($buffer, 0, 5) -ne 5) { return $false }
        [Text.Encoding]::ASCII.GetString($buffer) -ceq 'MSWIM'
    } finally { $stream.Dispose() }
}

function Assert-ImageHash {
    # Succeeds if it matches any of the expected hashes. Trust: result of Resolve-ImageTrust; without it, ImageHash is used.
    param([string]$Path, [psobject]$Trust)
    $expected = @(if ($Trust) { $Trust.Hash } else { $ImageHash | Where-Object { $_ } })
    $configured = if ($Trust) { $Trust.Algorithm } else { $ImageHashAlgorithm }
    if ($expected.Count -eq 0) { Write-InstallLog -Level WARN -Message 'No ImageHash or signature: image integrity is not verified.'; return }
    $computed = @{}
    foreach ($hash in $expected) {
        $algorithm = $configured
        if ($algorithm -eq 'Auto') { $algorithm = switch ($hash.Length) { 32 { 'MD5' } 40 { 'SHA1' } 64 { 'SHA256' } 96 { 'SHA384' } 128 { 'SHA512' } } }
        if (-not $computed.ContainsKey($algorithm)) {
            Write-InstallLog -Message "Calculating the image $algorithm hash. This may take several minutes..."
            $computed[$algorithm] = Get-HashText -Path $Path -Algorithm $algorithm
        }
        if ($computed[$algorithm] -eq $hash) { Write-InstallLog -Level OK -Message "$algorithm hash verified."; return }
    }
    $detail = @($computed.Keys | ForEach-Object { '{0} {1}' -f $_, $computed[$_] }) -join '; '
    Stop-Install -Code 10009 -Message "The image hash does not match. Actual: $detail"
}

function Test-EditionName {
    # $true if one of the names of the edition matches one of the wanted ones. An image has two names for each edition, NAME and DISPLAYNAME, and they
    # can be different: "Windows 10 Enterprise LTSC 2021" and "Windows 10 Enterprise LTSC". Windows shows only one of them (ImageName). OtherName, with
    # both, exists only if the list was read from the web (Start-WinReinstall.ps1).
    param([psobject]$Edition, [string[]]$Name)
    $names = @($Edition.ImageName) + @(Get-JsonValue -Object $Edition -Name 'OtherName')
    foreach ($item in $Name) { if ($item -and @($names -like $item).Count -gt 0) { return $true } }
    $false
}

function Select-ImageIndex {
    # Selects the edition by index, by name, the only one available, or by asking.
    param([object[]]$Image)
    if ($ImageIndex -gt 0) {
        $found = @($Image | Where-Object { [int]$_.ImageIndex -eq $ImageIndex })
        if ($found.Count -eq 0) { Stop-Install -Code 10010 -Message "The image does not have index $ImageIndex (it has $($Image.Count))." }
        return $ImageIndex
    }
    if ($ImageName) {
        $found = @($Image | Where-Object { Test-EditionName -Edition $_ -Name $ImageName })
        if ($found.Count -ne 1) {
            $list = @($Image | ForEach-Object { '{0} = {1}' -f $_.ImageIndex, $_.ImageName }) -join '; '
            Stop-Install -Code 10010 -Message "'$ImageName' matches $($found.Count) editions; it must match exactly one. The image has: $list"
        }
        return [int]$found[0].ImageIndex
    }
    if ($Image.Count -eq 1) { return [int]$Image[0].ImageIndex }
    if ($script:ChosenName) {
        $found = @($Image | Where-Object { Test-EditionName -Edition $_ -Name @($script:ChosenName | ForEach-Object { [Management.Automation.WildcardPattern]::Escape($_) }) })
        if ($found.Count -eq 1) { return [int]$found[0].ImageIndex }
    }
    if ($DiskMode -ne 'Menu') { Stop-Install -Code 10010 -Message "The image has $($Image.Count) editions. Specify ImageIndex or ImageName." }
    Write-Host "`n  EDITION TO INSTALL" -ForegroundColor Cyan
    foreach ($item in $Image) { Write-Host ('  {0,3}. {1}' -f $item.ImageIndex, $item.ImageName) }
    $chosen = [int](Read-Choice -Prompt '  Number' -Valid @($Image | ForEach-Object { [string]$_.ImageIndex }))
    $edition = $Image | Where-Object { [int]$_.ImageIndex -eq $chosen }
    $script:ChosenName = @(@($edition.ImageName) + @(Get-JsonValue -Object $edition -Name 'OtherName') | Where-Object { $_ } | Select-Object -Unique)
    $chosen
}

function Invoke-ImageRead {
    # Runs a read of the image, with up to DownloadRetry attempts: over the network, it can fail once and work a few seconds later.
    param([Parameter(Mandatory = $true)] [string]$Path, [Parameter(Mandatory = $true)] [scriptblock]$Read)
    for ($attempt = 1; $attempt -le $DownloadRetry; $attempt++) {
        try { return (& $Read) }
        catch {
            $problem = $_.Exception.Message
            Write-InstallLog -Level WARN -Message "Could not read image $Path (attempt $attempt of $DownloadRetry): $problem"
        }
        if ($attempt -lt $DownloadRetry) { Start-Sleep -Seconds 5 }
    }
    Stop-Install -Code 10010 -Message "Could not read image ${Path}: $problem"
}

function Get-ImageDetail {
    # Selected index and expanded size. Rejects images that are not x64 Windows.
    # Chosen: edition already chosen in the list of this same image, before it was downloaded or copied. It is not asked again.
    param([string]$Path, [psobject]$Chosen)
    # Only the reads are repeated. A file that is not a WIM fails at once, and the edition is asked only once.
    if (-not (Invoke-ImageRead -Path $Path -Read { Test-WimHeader -Path $Path })) { Stop-Install -Code 10010 -Message "Not a valid WIM or ESD: $Path" }
    $images = @(Invoke-ImageRead -Path $Path -Read { Get-WindowsImage -ImagePath $Path })
    $index = 0
    if ($Chosen) {
        # The index identifies it, and not the name: the web list and Windows can give different names to the same edition.
        if (@($images | Where-Object { [int]$_.ImageIndex -eq [int]$Chosen.Index }).Count -eq 1) { $index = [int]$Chosen.Index }
        else { Stop-Install -Code 10010 -Message "The image does not have index $($Chosen.Index), which was chosen in its list. It is not the same file: it may have been replaced on the server" }
    } else { $index = Select-ImageIndex -Image $images }
    $detail = Invoke-ImageRead -Path $Path -Read { Get-WindowsImage -ImagePath $Path -Index $index }
    if ([string]$detail.InstallationType -eq 'WindowsPE') { Stop-Install -Code 10010 -Message "Index $index is a WinPE image, not a Windows edition." }
    if ([string]$detail.Architecture -notmatch '^(9|x64|amd64)$') { Stop-Install -Code 10010 -Message "Index $index is not 64-bit (x64)." }
    $edition = if ($detail.PSObject.Properties['EditionId']) { [string]$detail.EditionId } else { '' }
    if ($Chosen -and $edition -and $Chosen.EditionId -and $edition -ne $Chosen.EditionId) {
        Stop-Install -Code 10010 -Message "Index $index is $edition, and $($Chosen.EditionId) was chosen. It is not the same file: it may have been replaced on the server"
    }
    New-Object psobject -Property @{ Index = $index; Name = [string]$detail.ImageName; Version = [string]$detail.Version; ExpandedSize = [long]$detail.ImageSize; EditionId = $edition }
}

function Get-SafeUrl {
    # URL for the log, without credentials or query parameters (they may carry tokens), or what gives access to a share link: the code in Internxt, and
    # most of the identifier in Google Drive. With an image of a shared folder, its name goes at the end.
    # A path of the media or of a share is returned as it is.
    param([string]$Url)
    if ($Url -notmatch '^https?://') { return $Url }
    $safe = ($Url -replace '[?#].*$', '') -replace '^(https?://)[^/@]*@', '$1'
    $service = Get-ShareService -Url $Url
    if (-not $service) { return $safe }
    if ($service -eq 'Internxt') { $safe = $safe -replace '(/sh/(file|folder)/[^/]+)/.*$', '$1/***' }
    elseif ($safe -match '/(d|folders)/') { $safe = $safe -replace '(/(d|folders)/[\w-]{1,6}).*$', '$1***' }
    elseif ($Url -match '[?&]id=([\w-]{1,6})') { $safe += "?id=$($Matches[1])***" }
    if ($Url -match '#(.+)$' -and @('list', 'grid') -notcontains $Matches[1]) { $safe += '/' + [Uri]::UnescapeDataString($Matches[1]) }
    $safe
}

function Get-HttpStatus {
    # Status of the last response: with redirects or authentication there are several.
    param([string]$HeaderFile)
    if (-not (Test-Path -LiteralPath $HeaderFile)) { return 0 }
    $status = [regex]::Matches([IO.File]::ReadAllText($HeaderFile, [Text.Encoding]::Default), '(?m)^HTTP/\S+\s+(\d{3})')
    if ($status.Count -gt 0) { [int]$status[$status.Count - 1].Groups[1].Value } else { 0 }
}

function Get-FinalUrl {
    # Address that answered, after following the redirects.
    param([Uri]$Url, [string]$HeaderFile)
    if (Test-Path -LiteralPath $HeaderFile) {
        foreach ($line in [IO.File]::ReadAllLines($HeaderFile, [Text.Encoding]::Default)) {
            $next = $null
            if ($line -match '^location:\s*(\S+)' -and [Uri]::TryCreate($Url, $Matches[1], [ref]$next)) { $Url = $next }
        }
    }
    $Url
}

function Get-CurlSecurityOption {
    # Certificate revocation is not checked: the revocation lists are usually out of reach from WinPE and would use up the time limit.
    # PublicServer: always over HTTPS and with a valid certificate, issued by a CA that Windows knows.
    param([switch]$PublicServer)
    if ($PublicServer) { return 'proto = "=https"', 'tlsv1.2', 'ssl-no-revoke' }
    if (-not $RequireSecureConnection) { return 'insecure', 'proto = "=http,https"' }
    'proto = "=https"', 'tlsv1.2', 'ssl-no-revoke'
    if ($script:CertificateFile) { 'cacert = "{0}"' -f ($script:CertificateFile -replace '\\', '/') }
}

function Invoke-Curl {
    # Runs curl. If the server asks for credentials or rejects them, requests them and tries again.
    # PublicServer: the server belongs to someone else (Internxt, Google Drive). It never gets the configured account, none is requested, and the certificates of
    # ServerCertificatePath, which are those of the own servers, are not used to check it.
    param([Parameter(Mandatory = $true)] [string]$Url, [string[]]$Option = @(), [switch]$ShowProgress, [string]$SampleFile = '', [string]$HeaderFile = '', [long]$SampleByte = 5, [switch]$PublicServer)
    $server = ([Uri]$Url).Host
    $ownHeader = ''
    if (-not $HeaderFile) {
        $HeaderFile = $ownHeader = Join-Path $env:TEMP ('h-{0}.txt' -f [Guid]::NewGuid().ToString('N'))
        $Option += "dump-header = `"$($HeaderFile -replace '\\', '/')`""
    }
    $attempt = 1
    try {
        while ($true) {
            $credential = if ($PublicServer) { $null } else { Get-ServerCredential -Server $server }
            # curl prefers the user name in the address. If another one was entered, that one must be used.
            if ($script:ServerCredential.ContainsKey($server)) { $Url = $Url -replace '^(https?://)[^/@]*@', '$1' }
            $result = Invoke-CurlOnce -Url $Url -Option $Option -Credential $credential -ShowProgress:$ShowProgress -SampleFile $SampleFile -HeaderFile $HeaderFile -SampleByte $SampleByte -PublicServer:$PublicServer
            # 22 = HTTP error (56 in some versions with HTTP/2).
            if (-not $PublicServer -and @(22, 56) -contains $result.ExitCode -and (Get-HttpStatus -HeaderFile $HeaderFile) -eq 401) {
                $final = Get-FinalUrl -Url $Url -HeaderFile $HeaderFile
                if ($final.GetLeftPart('Authority') -ne ([Uri]$Url).GetLeftPart('Authority')) {
                    # Credentials must never be sent to a server other than the configured one.
                    Stop-Install -Code 10021 -Message "$server redirects to $($final.GetLeftPart('Authority')), which asks for credentials. Use that address in the settings"
                }
                Request-ServerCredential -Server $server -Reason $(if ($credential) { 'the user name or password was rejected' } else { 'the server requires credentials' })
                foreach ($file in @($SampleFile, $HeaderFile | Where-Object { $_ })) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
                continue
            }
            # A check without any answer: name not resolved, no connection, or time limit. With a slow DNS, or a network that has just started, the next
            # attempt usually works. Downloads have their own attempts.
            if (-not $ShowProgress -and $attempt -lt $DownloadRetry -and @(5, 6, 7, 28, 52, 55, 56) -contains $result.ExitCode -and (Get-HttpStatus -HeaderFile $HeaderFile) -eq 0) {
                Write-InstallLog -Level WARN -Message "$server did not answer (attempt $attempt of $DownloadRetry): $(@($result.Output | Where-Object { $_ -match 'curl:' }) | Select-Object -First 1)"
                foreach ($file in @($SampleFile, $HeaderFile | Where-Object { $_ })) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
                Start-Sleep -Seconds 5
                $attempt++
                if ($script:CheckWatch -and $script:CheckWatch.IsRunning) { $script:CheckWatch.Restart() }   # Each attempt has the whole time limit
                continue
            }
            # 1 = redirect to http://. The rest are certificate and TLS errors. During the download they are retried like any other.
            if (($RequireSecureConnection -or $PublicServer) -and -not $ShowProgress -and @(1, 35, 51, 60, 77, 83, 90, 91) -contains $result.ExitCode) {
                if ($result.ExitCode -eq 1) { Stop-Install -Code 10022 -Message "$server uses or redirects to an address without encryption (http://). Use the https:// address, or set RequireSecureConnection to false" }
                $detail = @($result.Output | Where-Object { $_ -match 'curl:' }) -join ' '
                if ($PublicServer) {
                    Stop-Install -Code 10022 -Message ("no secure connection to $server. $detail. Its certificate is public, and the certs folder is not used. " +
                        "Check the clock of this computer ($(Get-Date -Format 'yyyy-MM-dd HH:mm')). If it is right, WinPE does not know the CA: start from Windows with Start-WinReinstall.ps1, which brings the CAs that Windows trusts")
                }
                Stop-Install -Code 10022 -Message ("no secure connection to $server. $detail. " +
                    "Check that the root CA certificate is in ServerCertificatePath, that the certificate includes the name $server, and the clock of this computer ($(Get-Date -Format 'yyyy-MM-dd HH:mm')).")
            }
            return $result
        }
    } finally { if ($ownHeader) { Remove-Item -LiteralPath $ownHeader -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false } }
}

function Invoke-CurlOnce {
    # Options go in a temporary file in RAM so the password does not appear on the command line or in the log.
    param([string]$Url, [string[]]$Option, [Management.Automation.PSCredential]$Credential, [switch]$ShowProgress, [string]$SampleFile, [string]$HeaderFile, [long]$SampleByte, [switch]$PublicServer)
    $quote = { param($text) '"{0}"' -f ($text -replace '\\', '\\' -replace '"', '\"') }
    $lines = @("url = $(& $quote $Url)", 'location', 'fail', 'show-error', "connect-timeout = $(if ($SampleFile) { $ImageCheckTimeoutSec } else { $ConnectTimeoutSec })") + @(Get-CurlSecurityOption -PublicServer:$PublicServer) + $Option
    if ($Credential) {
        $lines += 'anyauth'
        $lines += "user = $(& $quote ('{0}:{1}' -f $Credential.UserName, $Credential.GetNetworkCredential().Password))"
    }
    $file = Join-Path $env:TEMP ('c-{0}.cfg' -f [Guid]::NewGuid().ToString('N'))
    try {
        [IO.File]::WriteAllLines($file, [string[]]$lines, (New-Object Text.UTF8Encoding($false)))
        if ($SampleFile) { return Wait-CurlSample -ConfigFile $file -SampleFile $SampleFile -HeaderFile $HeaderFile -SampleByte $SampleByte }
        if ($ShowProgress) { return New-Object psobject -Property @{ ExitCode = (Invoke-ConsoleTool -FilePath $script:CurlExe -ArgumentList '-q', '-K', $file); Output = @() } }
        Invoke-Tool -FilePath $script:CurlExe -ArgumentList '-q', '-K', $file
    } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

function Wait-CurlSample {
    # Stops curl as soon as the HTTP and WIM headers arrive, even if the server keeps sending the file.
    param([string]$ConfigFile, [string]$SampleFile, [string]$HeaderFile, [long]$SampleByte = 5)
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = $script:CurlExe
    $start.Arguments = '-q -K "{0}"' -f $ConfigFile
    $start.UseShellExecute = $false
    $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    $errorText = $process.StandardError.ReadToEndAsync()
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $enough = $false
    try {
        while (-not $process.WaitForExit(100)) {
            if ([IO.File]::Exists($SampleFile) -and (New-Object IO.FileInfo($SampleFile)).Length -ge $SampleByte -and [IO.File]::Exists($HeaderFile) -and (New-Object IO.FileInfo($HeaderFile)).Length -gt 0) { $enough = $true; break }
            if ($watch.Elapsed.TotalSeconds -ge $ImageCheckTimeoutSec) { break }
        }
    } finally {
        if (-not $process.HasExited) { try { $process.Kill() } catch { Write-InstallLog -Level DEBUG -Message 'curl had already exited.' } }
        $process.WaitForExit()
    }
    $code = if ($enough) { 0 } else { $process.ExitCode }
    $output = @($errorText.Result -split "`r?`n" | Where-Object { $_ })
    if (-not $enough -and $watch.Elapsed.TotalSeconds -ge $ImageCheckTimeoutSec) { $code = 28; $output += "curl: no response within $ImageCheckTimeoutSec s" }
    New-Object psobject -Property @{ ExitCode = $code; Output = $output }
}

function Test-UrlImage {
    # Requests only the first bytes: checks access, credentials, and that it is a WIM. Returns the size (0 = unknown).
    # ShareLink: result of Get-ShareLink. The server is public, and with Internxt they have to be decrypted.
    param([string]$Url, [psobject]$ShareLink)
    $sample = Join-Path $env:TEMP ('s-{0}.bin' -f [Guid]::NewGuid().ToString('N'))
    $header = "$sample.txt"
    try {
        # limit-rate keeps the sample small if the server ignores the range and sends the whole file.
        $result = Invoke-Curl -Url $Url -SampleFile $sample -HeaderFile $header -PublicServer:([bool]$ShareLink) -Option @(
            'silent', 'show-error', 'no-buffer', 'range = 0-255', 'limit-rate = 1M', "max-time = $ImageCheckTimeoutSec",
            "output = `"$($sample -replace '\\', '/')`"", "dump-header = `"$($header -replace '\\', '/')`"")
        # 28 = timed out: normal if the range was ignored, as long as the WIM header arrived.
        if (@(0, 28) -notcontains $result.ExitCode -or -not (Test-Path -LiteralPath $sample)) {
            Stop-Install -Code 10008 -Message "curl exited with code $($result.ExitCode): $(@($result.Output | Where-Object { $_ -match 'curl:' }) -join ' ')"
        }
        if ($ShareLink -and $ShareLink.Key) { Unprotect-InternxtFile -Path $sample -Key $ShareLink.Key -Index $ShareLink.Index }
        if (-not (Test-WimHeader -Path $sample)) { Stop-Install -Code 10010 -Message 'The URL does not return a WIM or ESD.' }
        $text = if (Test-Path -LiteralPath $header) { [IO.File]::ReadAllText($header, [Text.Encoding]::Default) } else { '' }
        $total = [regex]::Matches($text, '(?im)^content-range:\s*bytes\s+\d+-\d+/(\d+)')
        if ($total.Count -eq 0) { $total = [regex]::Matches($text, '(?im)^content-length:\s*(\d+)') }
        if ($total.Count -gt 0) { [long]$total[$total.Count - 1].Groups[1].Value } else { [long]0 }
    } finally { Remove-Item -LiteralPath $sample, $header -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

function Save-UrlImage {
    # Each retry resumes the download from where it stopped.
    param([string]$Url, [string]$Destination)
    # A file from an earlier run could be another image: only what this run downloads is resumed.
    Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
    for ($attempt = 1; $attempt -le $DownloadRetry; $attempt++) {
        Write-InstallLog -Message "Downloading $(Get-SafeUrl -Url $Url) (attempt $attempt of $DownloadRetry)"
        $option = @("output = `"$($Destination -replace '\\', '/')`"", 'speed-limit = 1024', 'speed-time = 120')
        if (Test-Path -LiteralPath $Destination) { $option += 'continue-at = -' }
        $code = (Invoke-Curl -Url $Url -Option $option -ShowProgress).ExitCode
        if ($code -eq 0) { return }
        Write-InstallLog -Level WARN -Message "curl exited with code $code."
        if (@(33, 36) -contains $code) { Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue }   # The server does not support resuming
        if ($attempt -lt $DownloadRetry) { Start-Sleep -Seconds 5 }
    }
    Stop-Install -Code 10013 -Message "Could not download the image from $(Get-SafeUrl -Url $Url)."
}

function Test-UrlFolder {
    # Folder: the path ends in /, or its last segment has no extension and there are no query parameters.
    param([string]$Url)
    $uri = [Uri]$Url
    $uri.AbsolutePath.EndsWith('/') -or (-not $uri.Query -and $uri.Segments[-1] -notmatch '\.')
}

function Get-UrlFolderImage {
    # .wim and .esd links in the folder's HTML directory listing (IIS, Apache, nginx, and similar).
    param([string]$Url)
    $folder = New-Object UriBuilder($Url)
    if (-not $folder.Path.EndsWith('/')) { $folder.Path += '/' }
    $page = Join-Path $env:TEMP ('l-{0}.htm' -f [Guid]::NewGuid().ToString('N'))
    $header = "$page.txt"
    try {
        $result = Invoke-Curl -Url $folder.Uri.AbsoluteUri -SampleFile $page -HeaderFile $header -SampleByte ([long]::MaxValue) -Option @(
            'silent', "max-time = $ImageCheckTimeoutSec", 'max-filesize = 5000000',
            "output = `"$($page -replace '\\', '/')`"", "dump-header = `"$($header -replace '\\', '/')`"")
        if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $page)) {
            $reason = switch ($result.ExitCode) {
                6 { "the name $($folder.Uri.Host) could not be resolved (curl 6). Check the name and the DNS" }
                7 { "$($folder.Uri.Host) refused the connection or cannot be reached (curl 7)" }
                28 { "$($folder.Uri.Host) did not answer in time (curl 28)" }
                default { "could not list the folder (curl $($result.ExitCode)). The server must allow directory listing" }
            }
            Stop-Install -Code 10008 -Message $reason
        }
        # Links are relative to the final address, in case of redirects.
        $base = Get-FinalUrl -Url $folder.Uri -HeaderFile $header
        # Credentials must never be sent to a server other than the configured one.
        $allowedHost = if (Get-ServerCredential -Server $folder.Uri.Host) { $folder.Uri.Host } else { $base.Host }
        $allowedScheme = if ($RequireSecureConnection) { @('https') } else { @('http', 'https') }
        $seen = @{}
        foreach ($match in [regex]::Matches([IO.File]::ReadAllText($page), '(?i)\bhref\s*=\s*(?:"([^"]*)"|''([^'']*)''|([^\s>"'']+))')) {
            $link = $null
            $target = [Net.WebUtility]::HtmlDecode($match.Groups[1].Value + $match.Groups[2].Value + $match.Groups[3].Value)
            if (-not [Uri]::TryCreate($base, $target, [ref]$link)) { continue }
            if ($allowedScheme -notcontains $link.Scheme -or $link.Host -ne $allowedHost) { continue }
            $name = [Uri]::UnescapeDataString($link.Segments[-1]) -replace '[\x00-\x1F\x7F]', ''
            if ($name -notmatch '\.(wim|esd)$' -or $seen.ContainsKey($link.AbsoluteUri)) { continue }
            $seen[$link.AbsoluteUri] = $true
            New-Object psobject -Property @{ Name = $name; Location = $link.AbsoluteUri; Size = [long]0; Listed = $true }
        }
    } finally { Remove-Item -LiteralPath $page, $header -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

function Get-DirectoryImage {
    # .wim and .esd files in a local or network folder (subfolders are not searched).
    param([string]$Path)
    foreach ($file in @(Get-ChildItem -LiteralPath $Path -File -ErrorAction Stop | Where-Object { $_.Extension -match '^\.(wim|esd)$' })) {
        New-Object psobject -Property @{ Name = $file.Name; Location = $file.FullName; Size = [long]$file.Length; Listed = $true }
    }
}

function Select-FolderImage {
    # Images of a folder that can be installed, by name. Stops if there are none.
    param([AllowEmptyCollection()] [object[]]$File, [string]$Origin)
    # boot.wim and winre.wim are WinPE images, not Windows editions.
    $found = @($File | Where-Object { $_ -and $_.Name -like $ImageFilter -and @('boot.wim', 'winre.wim') -notcontains $_.Name } | Sort-Object -Property Name, Location)
    if ($found.Count -eq 0) { Stop-Install -Code 10008 -Message "there are no .wim or .esd files matching '$ImageFilter' in $Origin" }
    $found
}

function Select-ImageFile {
    # Selects one of the images found. Preferred: name already selected in a higher-priority source; only that one is a valid fallback.
    # ShowPlace: they come from several places, so the menu shows where each one is. AlwaysAsk: also with only one, because others could not be checked.
    param([object[]]$File, [string]$Origin, [string]$Preferred = '', [switch]$ShowPlace, [switch]$AlwaysAsk)
    if ($Preferred) {
        $same = @($File | Where-Object { $_.Name -eq $Preferred })
        if ($same.Count -eq 0) { Stop-Install -Code 10008 -Message "$Preferred is not in $Origin" }
        return $same[0]
    }
    if ($File.Count -eq 1 -and -not $AlwaysAsk) { return $File[0] }
    if ($DiskMode -ne 'Menu') {
        if ($File.Count -eq 1) { Stop-Install -Code 10008 -Message "some places of $Origin could not be checked. Without questions, the image cannot depend on which ones answer" }
        Stop-Install -Code 10010 -Message "there are $($File.Count) images in $Origin ($(@($File | ForEach-Object { $_.Name }) -join ', ')). Specify the file or ImageFilter"
    }
    Write-Host "`n  IMAGES IN $Origin" -ForegroundColor Cyan
    for ($i = 0; $i -lt $File.Count; $i++) {
        $size = if ($File[$i].Size) { '  ({0:N1} GB)' -f ($File[$i].Size / 1GB) } else { '' }
        Write-Host ('  {0,3}. {1}{2}' -f ($i + 1), $File[$i].Name, $size)
        if ($ShowPlace -or @($File | Where-Object { $_.Name -eq $File[$i].Name }).Count -gt 1) { Write-Host "       $(Get-SafeUrl -Url $File[$i].Location)" -ForegroundColor DarkGray }
    }
    Write-Host '    0. None of these (the next source is used, if there is one)'
    $answer = [int](Read-Choice -Prompt '  Number' -Valid @(0..$File.Count | ForEach-Object { [string]$_ }))
    if ($answer -eq 0) { Stop-Install -Code 10008 -Message 'skipped by the user' }
    $File[$answer - 1]
}

function Resolve-UrlImage {
    # Images at a web address: Name, Location, and Size. Listed: it comes from the list of a folder, and the file itself has not been checked yet.
    # ImageCheckTimeoutSec covers all the requests together, except with a share link.
    param([string]$Url)
    if (Get-ShareService -Url $Url) { return Resolve-ShareImage -Url $Url }
    $limit = $ImageCheckTimeoutSec
    $watch = $script:CheckWatch = [Diagnostics.Stopwatch]::StartNew()
    $isFolder = Test-UrlFolder -Url $Url
    if (-not $isFolder -or -not ([Uri]$Url).AbsolutePath.EndsWith('/')) {
        # A path without an extension can also be a direct download link, so it is tried as a file first.
        try { return New-Object psobject -Property @{ Name = [Uri]::UnescapeDataString(([Uri]$Url).Segments[-1]); Location = $Url; Size = (Test-UrlImage -Url $Url); Listed = $false } }
        catch { if (-not $isFolder -or @(10021, 10022) -contains $script:ExitCode -or $watch.Elapsed.TotalSeconds -ge $limit - 1) { throw } }
        $script:ExitCode = 0
        $ImageCheckTimeoutSec = [Math]::Max(1, [int][Math]::Floor($limit - $watch.Elapsed.TotalSeconds))
    }
    Select-FolderImage -File @(Get-UrlFolderImage -Url $Url) -Origin (Get-SafeUrl -Url $Url)
}

function Get-NetworkApi {
    # Windows functions to connect to a share. Defined without Add-Type, so WinPE does not need the C# compiler.
    if (-not $script:NetworkApi) {
        $assembly = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly((New-Object Reflection.AssemblyName('WinInstallNetwork')), [Reflection.Emit.AssemblyBuilderAccess]::Run)
        $type = $assembly.DefineDynamicModule('WinInstallNetwork').DefineType('WinInstallNetwork', [Reflection.TypeAttributes]'Public, Class')
        $signatures = @{
            WNetAddConnection2W    = [Type[]]@([IntPtr], [IntPtr], [IntPtr], [int])   # Resource, password, user, flags
            WNetCancelConnection2W = [Type[]]@([IntPtr], [int], [int])                # Name, flags, force
        }
        foreach ($name in $signatures.Keys) {
            $method = $type.DefinePInvokeMethod($name, 'mpr.dll', [Reflection.MethodAttributes]'Public, Static, PinvokeImpl', [Reflection.CallingConventions]::Standard,
                [int], $signatures[$name], [Runtime.InteropServices.CallingConvention]::Winapi, [Runtime.InteropServices.CharSet]::Unicode)
            $method.SetImplementationFlags([Reflection.MethodImplAttributes]::PreserveSig)
        }
        $script:NetworkApi = $type.CreateType()
    }
    $script:NetworkApi
}

function Enable-SmbEncryption {
    # Hardened UNC path: Windows refuses any connection to this server that is not signed and encrypted.
    param([string]$Server)
    if ($script:Preparing) { return }   # In the running Windows, the flags of Connect-SmbShare are enough and no policy is changed
    [Microsoft.Win32.Registry]::SetValue('HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Microsoft\Windows\NetworkProvider\HardenedPaths', "\\$Server\*",
        'RequireMutualAuthentication=0, RequireIntegrity=1, RequirePrivacy=1')
}

function Connect-SmbShare {
    # Returns the Windows error code (0 = connected). The password never becomes text.
    # SignOnly: only to check an account on a domain controller, where nothing is transferred. IPC$ is not a disk share.
    param([string]$Root, [Management.Automation.PSCredential]$Credential, [switch]$SignOnly)
    $marshal = [Runtime.InteropServices.Marshal]
    $user = $password = [IntPtr]::Zero
    $remote = $marshal::StringToHGlobalUni($Root)
    $resource = $marshal::AllocHGlobal(16 + 4 * [IntPtr]::Size)   # NETRESOURCE: four numbers and four pointers
    try {
        for ($i = 0; $i -lt 16 + 4 * [IntPtr]::Size; $i++) { $marshal::WriteByte($resource, $i, 0) }
        $marshal::WriteInt32($resource, 4, $(if ($Root -like '*\IPC$') { 0 } else { 1 }))   # dwType = RESOURCETYPE_ANY or RESOURCETYPE_DISK
        $marshal::WriteIntPtr($resource, 16 + [IntPtr]::Size, $remote)        # lpRemoteName
        if ($Credential) {
            $user = $marshal::StringToHGlobalUni($Credential.UserName)
            $password = $marshal::SecureStringToGlobalAllocUnicode($Credential.Password)
        }
        # CONNECT_REQUIRE_INTEGRITY and CONNECT_REQUIRE_PRIVACY
        $flags = if ($SignOnly) { 0x4000 } elseif ($RequireSecureConnection) { 0x4000 -bor 0x8000 } else { 0 }
        (Get-NetworkApi)::WNetAddConnection2W($resource, $password, $user, $flags)
    } finally {
        $marshal::FreeHGlobal($resource)
        $marshal::FreeHGlobal($remote)
        if ($user -ne [IntPtr]::Zero) { $marshal::FreeHGlobal($user) }
        if ($password -ne [IntPtr]::Zero) { $marshal::ZeroFreeGlobalAllocUnicode($password) }
    }
}

function Connect-QuicShare {
    # SMB over QUIC is only available through "net use". Returns the Windows error code (0 = connected).
    param([string]$Root, [Management.Automation.PSCredential]$Credential)
    $quote = { param($text) '"{0}"' -f ($text -replace '(\\+)$', '$1$1') }
    $arguments = 'use {0}' -f (& $quote $Root)
    if ($Credential) {
        $secret = $Credential.GetNetworkCredential().Password
        if ($secret -match '^/|"') { Stop-Install -Code 10002 -Message 'With SmbTransport Quic, the password cannot start with / or contain quotation marks' }
        $arguments += ' {0} {1}' -f (& $quote $secret), (& $quote "/user:$($Credential.UserName)")
    }
    Write-InstallLog -Level DEBUG -Message "> net use $Root /transport:quic"   # Without the password
    $start = New-Object Diagnostics.ProcessStartInfo
    $start.FileName = 'net.exe'
    $start.Arguments = "$arguments /transport:quic /persistent:no"
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $start.RedirectStandardOutput = $start.RedirectStandardError = $true
    $process = [Diagnostics.Process]::Start($start)
    $process.StandardInput.Close()   # So "net use" does not ask for the user name itself
    $output = $process.StandardOutput.ReadToEndAsync(); $errorText = $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($ConnectTimeoutSec * 1000)) { try { $process.Kill() } catch { Write-InstallLog -Level DEBUG -Message 'net had already exited.' }; return 1460 }
    if ($process.ExitCode -eq 0) { return 0 }
    $text = "$($errorText.Result) $($output.Result)" -replace '\s+', ' '
    Write-InstallLog -Level DEBUG -Message "    $text"
    if ($text -match '\b(\d{1,5})\b') { [int]$Matches[1] } else { 1 }
}

function Disconnect-ImageShare {
    # Windows keeps one session per server. It must be closed before trying another account.
    param([string[]]$Name)
    foreach ($item in $Name) {
        $text = [Runtime.InteropServices.Marshal]::StringToHGlobalUni($item)
        try { $code = (Get-NetworkApi)::WNetCancelConnection2W($text, 0, 1); Write-InstallLog -Level DEBUG -Message "Disconnect ${item}: $code" }
        catch { Write-InstallLog -Level DEBUG -Message "Disconnect ${item}: $($_.Exception.Message)" }
        finally { [Runtime.InteropServices.Marshal]::FreeHGlobal($text) }
    }
    $script:SmbShare = @($script:SmbShare | Where-Object { $Name -notcontains $_ })
}

function Confirm-UncheckedAccount {
    # Only in the running Windows: it is already connected to that server with another account, so the one for WinPE cannot be checked.
    param([string]$Server)
    Write-InstallLog -Level WARN -Message "This Windows is already connected to $Server with another account, so the account for WinPE cannot be checked. To check it, close those connections (net use) and start again."
    (Read-Choice -Prompt '  1 = continue without checking it, 0 = do not use this server' -Valid '0', '1') -eq '1'
}

function Connect-ImageShare {
    # Connects to the SMB share. If the server asks for credentials or rejects them, requests them and tries again.
    # Images and signatures can be on different shares. AccessDenied: connected, but the account cannot read the file.
    param([string]$Path, [switch]$AccessDenied)
    if ($Path -notmatch '^\\\\([^\\]+)\\[^\\]+') { Stop-Install -Code 10002 -Message "Invalid SMB path: $Path" }
    $root = $Matches[0]; $server = $Matches[1]
    if ($AccessDenied) {
        Request-ServerCredential -Server $server -Reason "the account cannot read $Path"
        Disconnect-ImageShare -Name $root, "\\$server\IPC$"
    } elseif ($script:SmbShare -contains $root) { return }
    if ($RequireSecureConnection -and $SmbTransport -eq 'Tcp') { Enable-SmbEncryption -Server $server }
    if ($script:Preparing -and -not (Get-ServerCredential -Server $server)) { Request-ServerCredential -Server $server -Reason 'WinPE has no signed-in user and needs an account to read this share' }
    # No check of port 445 first: Windows finds servers in more ways than .NET, so only the real connection can tell.
    Write-InstallLog -Message "Connecting to $root (up to a minute or so if the server does not answer)"
    while ($true) {
        $credential = Get-ServerCredential -Server $server
        $code = [int]$(if ($SmbTransport -eq 'Quic') { Connect-QuicShare -Root $root -Credential $credential } else { Connect-SmbShare -Root $root -Credential $credential })
        if ($code -eq 0) {
            $script:SmbShare += $root
            Write-InstallLog -Level DEBUG -Message "Connected to $root (transport $SmbTransport, secure $RequireSecureConnection)"
            return
        }
        $detail = Get-ErrorText -Code $code
        # Server or share not found, or no network.
        if (@(2, 3, 51, 53, 54, 55, 59, 64, 67, 121, 1203, 1214, 1231, 1232, 1460) -contains $code) { Stop-Install -Code 10008 -Message "could not connect to $root ($detail)" }
        if ($code -eq 1219 -and $script:Preparing -and $credential -and ($script:UncheckedServer -contains $server -or (Confirm-UncheckedAccount -Server $server))) { $script:UncheckedServer += $server; return }
        if ($code -eq 1219) { Stop-Install -Code 10008 -Message "could not connect to ${root}: Windows accepts only one account per server. Use one that can read every share of $server" }
        # Without an account, servers reject the connection with many different codes. With one, only these mean that it is not valid.
        $rejected = @(5, 65, 86, 1244, 1272, 1311, 1312, 1326, 1327, 1328, 1329, 1330, 1331, 1385, 1793, 1907, 1909, 2202) -contains $code
        if ($credential -and -not $rejected) {
            if ($RequireSecureConnection) { Stop-Install -Code 10022 -Message "no secure connection to $root ($detail). The server must support $(if ($SmbTransport -eq 'Quic') { 'SMB over QUIC, with a certificate that WinPE trusts' } else { 'SMB 3 encryption' })" }
            Stop-Install -Code 10008 -Message "could not connect to $root ($detail)"
        }
        $reason = if ($credential) { "the account was rejected ($detail)" } else { "the server requires credentials ($detail)" }
        Request-ServerCredential -Server $server -Reason $reason
        Disconnect-ImageShare -Name "\\$server\IPC$"
    }
}

function Test-SmbDenied {
    # $true only if the path exists but the account cannot read it.
    param([string]$Path)
    try { [void][IO.File]::GetAttributes($Path); $false } catch [UnauthorizedAccessException] { $true } catch { $false }
}

function Save-SmbImage {
    # Copies an image from a share, or from a local folder, with progress.
    param([string]$Path, [string]$Destination)
    Write-InstallLog -Message "Copying $Path"
    $robocopy = Join-Path $env:SystemRoot 'System32\robocopy.exe'
    $source = $Path.Substring(0, $Path.LastIndexOf('\'))
    if ($source -match ':$') { $source += '\' }   # "E:" alone is the current folder of that drive
    $name = $Path.Substring($Path.LastIndexOf('\') + 1)
    if (Test-Path -LiteralPath $robocopy) {
        $code = Invoke-ConsoleTool -FilePath $robocopy -ArgumentList $source, $Destination, $name, '/J', "/R:$DownloadRetry", '/W:5', '/NJH', '/NJS', '/NDL'
        if ($code -ge 8) { Stop-Install -Code 10013 -Message "robocopy exited with code $code." }
    } else { Copy-Item -LiteralPath $Path -Destination $Destination }
    $file = "$Destination\$name"
    if (-not (Test-Path -LiteralPath $file)) { Stop-Install -Code 10013 -Message "$Path was not copied." }
    $file
}

function Import-TrustedKey {
    # Public keys next to the script. A damaged key file is an error: ignoring it could turn off the signature check unnoticed.
    param([string]$ScriptDirectory)
    foreach ($file in @(Get-ChildItem -LiteralPath $ScriptDirectory -Filter $PublicKeyFilter -File -ErrorAction SilentlyContinue | Sort-Object -Property Name)) {
        try { $key = ConvertFrom-PublicKeyText -Text ([IO.File]::ReadAllText($file.FullName)) }
        catch { Stop-Install -Code 10002 -Message "Could not load public key $($file.Name): $($_.Exception.Message)" }
        Write-InstallLog -Message "Public key: $($file.Name) ($($key.Algorithm), $($key.KeyId))"
        $key
    }
}

function Get-UrlText {
    # Downloads a small text file.
    param([string]$Url)
    $page = Join-Path $env:TEMP ('t-{0}.txt' -f [Guid]::NewGuid().ToString('N'))
    $header = "$page.hdr"
    try {
        $result = Invoke-Curl -Url $Url -SampleFile $page -HeaderFile $header -SampleByte ([long]::MaxValue) -Option @(
            'silent', "max-time = $ImageCheckTimeoutSec", 'max-filesize = 1000000',
            "output = `"$($page -replace '\\', '/')`"", "dump-header = `"$($header -replace '\\', '/')`"")
        if ($result.ExitCode -eq 22) { return '' }   # 404 and similar
        if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $page)) { throw "curl exited with code $($result.ExitCode)" }
        [IO.File]::ReadAllText($page)
    } finally { Remove-Item -LiteralPath $page, $header -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

function Get-SignatureLocation {
    # Where the signature file of an image is: ImageSignaturePath (file or folder) or, if it is empty, next to the image.
    param([string]$Name, [string]$ImageLocation)
    $target = if ($ImageSignaturePath) { $ImageSignaturePath } else { $ImageLocation }
    if (Get-ShareService -Url $target) {
        $share = Get-ShareData -Url $target
        if ($share.Kind -eq 'folder' -and -not ($ImageSignaturePath -and $share.File)) { return "$($target -replace '#.*$', '')#$([Uri]::EscapeDataString("$Name.sig.json"))" }
        # A link to a file: it is the signature itself or, if it is the image, it has nothing next to it. Then the signature goes next to the script.
        if ($ImageSignaturePath) { return $target }
        return "$Name.sig.json"
    }
    if ($target -match '^https?://') {
        $address = New-Object UriBuilder($target)
        if (-not $ImageSignaturePath) { $address.Path += '.sig.json' }
        elseif ($address.Path -notmatch '\.json$') { $address.Path = $address.Path.TrimEnd('/') + '/' + [Uri]::EscapeDataString($Name) + '.sig.json' }
        return $address.Uri.AbsoluteUri
    }
    $target = $target -replace '/', '\'
    if (-not $ImageSignaturePath) { return "$target.sig.json" }
    if ($target -notmatch '\.json$') { $target = $target.TrimEnd('\') + "\$Name.sig.json" }
    $target
}

function Get-SignatureText {
    # Contents of the signature file. Empty if there is none.
    param([string]$Name, [string]$ImageLocation)
    $location = Get-SignatureLocation -Name $Name -ImageLocation $ImageLocation
    $problem = $null
    if (Get-ShareService -Url $location) {
        Write-InstallLog -Message "Looking for the signature: $(Get-SafeUrl -Url $location)"
        try { $text = Get-ShareText -Url $location } catch { if ($ImageSignaturePath) { throw }; $text = ''; $problem = $_; $script:ExitCode = 0 }
        if ($text -or $ImageSignaturePath) { return $text }
        $location = "$Name.sig.json"   # Next to the script
    }
    if ($location -match '^https?://') { return (Get-UrlText -Url $location) }
    if ($location -match '^\\\\') {
        Connect-ImageShare -Path $location
        while (Test-SmbDenied -Path $location) { Connect-ImageShare -Path $location -AccessDenied }
        $candidates = @($location)
    } else {
        $letters = @((Get-InstallMedia -ScriptDirectory $PSScriptRoot).Letter)
        $candidates = @(Get-UnattendCandidate -Path $location -ScriptDirectory $PSScriptRoot -MediaLetter $letters)
    }
    $file = @($candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) | Select-Object -First 1
    if ($file) { [IO.File]::ReadAllText($file) } elseif ($problem) { throw $problem } else { '' }
}

function Resolve-ImageTrust {
    # Decides which hash an image must have. Runs before the disk is touched: a bad signature never costs a format.
    # A valid signature replaces ImageHash, because it carries the hash of that exact image.
    param([string]$Name, [string]$ImageLocation, [long]$Size = 0)
    $byHash = New-Object psobject -Property @{ Hash = @($ImageHash | Where-Object { $_ }); Algorithm = $ImageHashAlgorithm; Signed = $false }
    if ($SignatureMode -eq 'Off' -or ($SignatureMode -eq 'Auto' -and $script:TrustedKey.Count -eq 0)) { return $byHash }

    $shared = Get-ShareService -Url $ImageLocation
    $place = if ($ImageSignaturePath) { 'in ImageSignaturePath' } elseif (-not $shared) { 'next to the image' }
    elseif ((Get-ShareData -Url $ImageLocation).Kind -eq 'folder') { "in the $shared folder or next to the script" } else { "next to the script (the $shared link is to one file: share its folder to keep both together)" }
    $text = ''; $problem = "there is no signature file, $Name.sig.json, $place"
    try { $text = [string](Get-SignatureText -Name $Name -ImageLocation $ImageLocation) } catch { $problem = $_.Exception.Message; $script:ExitCode = 0 }
    if (-not $text) {
        if ($SignatureMode -eq 'Required' -or $byHash.Hash.Count -eq 0) { Stop-Install -Code 10020 -Message "$Name cannot be trusted: $problem" }
        Write-InstallLog -Level WARN -Message "${Name}: $problem. ImageHash is used instead."
        return $byHash
    }
    try { $signed = Read-ImageSignature -Text $text -Key $script:TrustedKey } catch { Stop-Install -Code 10020 -Message "signature of $Name rejected: $($_.Exception.Message)" }
    # The name is checked so that another signed image (for example, an older one) cannot take its place.
    if ($Name -match '\.(wim|esd)$' -and $signed.File -ne $Name) { Stop-Install -Code 10020 -Message "the signature found for $Name belongs to $($signed.File)" }
    if ($Size -gt 0 -and $signed.Size -ne $Size) { Stop-Install -Code 10020 -Message "$Name does not have the signed size: it is a different file" }
    Write-InstallLog -Level OK -Message "Signature of $Name verified ($($signed.Algorithm), key $($signed.KeyId))."
    New-Object psobject -Property @{ Hash = @($signed.Hash); Algorithm = $signed.HashAlgorithm; Signed = $true }
}

function Resolve-MediaImage {
    # Images in a path of the installation media: Name, Location, and Size. Nothing if it is not there.
    param([psobject]$Media, [string]$Path)
    $relative = ($Path -replace '/', '\').TrimStart('\')
    $candidates = @($Media.Letter | ForEach-Object { "${_}:\$relative" })
    $file = @($candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) | Select-Object -First 1
    if ($file) { return New-Object psobject -Property @{ Name = $file.Substring($file.LastIndexOf('\') + 1); Location = $file; Size = [long](Get-Item -LiteralPath $file).Length; Listed = $false } }
    $folders = @($candidates | Where-Object { Test-Path -LiteralPath $_ -PathType Container })
    if ($folders.Count -gt 0) { return Select-FolderImage -File @($folders | ForEach-Object { Get-DirectoryImage -Path $_ }) -Origin ($folders -join ', ') }
    Write-InstallLog -Message "\$relative does not exist on the installation media."
}

function Resolve-SmbImage {
    # Images in a path of a network share: Name, Location, and Size.
    param([string]$Path)
    Connect-ImageShare -Path $Path
    while (Test-SmbDenied -Path $Path) { Connect-ImageShare -Path $Path -AccessDenied }
    if (Test-Path -LiteralPath $Path -PathType Container) { return Select-FolderImage -File @(Get-DirectoryImage -Path $Path) -Origin $Path }
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { Stop-Install -Code 10008 -Message 'it does not exist or access is denied' }
    New-Object psobject -Property @{ Name = $Path.Substring($Path.LastIndexOf('\') + 1); Location = $Path; Size = [long](Get-Item -LiteralPath $Path).Length; Listed = $false }
}

function Get-ImagePlace {
    # Configured places of a source, without empty or repeated values.
    param([ValidateSet('Media', 'Url', 'Smb')] [string]$Type)
    $value = switch ($Type) { 'Media' { $ImagePath } 'Url' { $ImageUrl } 'Smb' { $ImageSmbPath -replace '/', '\' } }
    $value | Where-Object { $_ } | Select-Object -Unique
}

function Get-ActiveSource {
    # Sources to use, in the configured order: listed in ImageSourceOrder and with a path.
    foreach ($type in @($ImageSourceOrder | Select-Object -Unique)) { if (@(Get-ImagePlace -Type $type).Count -gt 0) { $type } }
}

function Select-SourceImage {
    # Image of a source, among those of all its places. Nothing if the media does not have any. Asked: it was chosen among several.
    # Preferred: name chosen in a source with more priority. PreferredAsked: it was chosen among several, so another name is never a fallback.
    param([string]$Type, [psobject]$Media, [string]$Preferred = '', [bool]$PreferredAsked)
    $places = @(Get-ImagePlace -Type $Type)
    $found = @(); $failed = 0; $code = 0
    foreach ($place in $places) {
        if ($Type -ne 'Media') { Write-InstallLog -Message "Checking $(Get-SafeUrl -Url $place)" }
        try {
            $found += @(switch ($Type) {
                    'Media' { Resolve-MediaImage -Media $Media -Path $place }
                    'Url' { Resolve-UrlImage -Url $place }
                    'Smb' { Resolve-SmbImage -Path $place }
                })
        } catch {
            if ($places.Count -eq 1) { throw }
            # The others can still be used.
            $failed++; $code = $script:ExitCode; $script:ExitCode = 0
            Write-InstallLog -Level WARN -Message "$(Get-SafeUrl -Url $place) skipped: $($_.Exception.Message)"
        }
    }
    # The same file can be in the list by itself and inside a folder.
    $seen = @{}
    $found = @($found | Where-Object { $_ -and -not $seen.ContainsKey($_.Location) } | ForEach-Object { $seen[$_.Location] = $true; $_ })
    if ($found.Count -eq 0) {
        if ($failed) { Stop-Install -Code $(if ($code) { $code } else { 10008 }) -Message "none of its $($places.Count) places has an image that can be used" }
        return
    }
    $setting = @{ Media = 'ImagePath'; Url = 'ImageUrl'; Smb = 'ImageSmbPath' }[$Type]
    $origin = if ($places.Count -eq 1) { Get-SafeUrl -Url $places[0] } else { "$setting ($($places.Count) places)" }
    # One file, configured by itself, is a valid fallback with any name: whoever wrote it there says that it is the same image.
    if (-not $PreferredAsked -and $places.Count -eq 1 -and -not $found[0].Listed) { $Preferred = '' }
    $selected = Select-ImageFile -File $found -Origin $origin -Preferred $Preferred -ShowPlace:($places.Count -gt 1) -AlwaysAsk:($failed -gt 0)
    if ($Type -eq 'Url' -and $selected.Listed) { $selected = Resolve-UrlImage -Url $selected.Location }   # Now the file itself
    New-Object psobject -Property @{ Name = $selected.Name; Location = $selected.Location; Size = [long]$selected.Size; Asked = ($PreferredAsked -or $found.Count -gt 1 -or $failed -gt 0) }
}

function Resolve-ImageSource {
    # Usable sources, by priority. They are checked BEFORE touching the disk.
    # The network is set up only when a network source is reached: with a local image it is not needed.
    param([psobject]$Media)
    if (Get-JsonValue -Object $script:Prepared -Name 'Image') { return Resolve-PreparedImage }
    $sources = @()
    $failure = 0
    $chosenName = ''
    $asked = $false
    $networkTried = $false
    foreach ($type in @(Get-ActiveSource)) {
        if ($type -ne 'Media' -and -not $networkTried) {
            $networkTried = $true
            Connect-InstallNetwork -Media $Media
        }
        try {
            $selected = Select-SourceImage -Type $type -Media $Media -Preferred $chosenName -PreferredAsked $asked
            if (-not $selected) { continue }
            $chosenName = $selected.Name
            $asked = $selected.Asked
            Write-InstallLog -Message "Image found ($type): $(Get-SafeUrl -Url $selected.Location)"
            $trust = Resolve-ImageTrust -Name $selected.Name -ImageLocation $selected.Location -Size $selected.Size
            # The editions of a URL image are known only after downloading it.
            $detail = if ($type -eq 'Url') { $null } else { Get-ImageDetail -Path $selected.Location }
            $source = New-Object psobject -Property @{ Type = $type; Name = $selected.Name; Location = $selected.Location; Size = [long]$selected.Size; Detail = $detail; Trust = $trust; Verified = $false }
            if ($type -eq 'Media' -and $sources.Count -eq 0) {
                # A verified local image needs no fallback.
                Assert-ImageHash -Path $source.Location -Trust $trust
                $source.Verified = $true
                $script:ExitCode = 0
                return $source
            }
            $sources += $source
        } catch {
            $failure = $script:ExitCode
            Write-InstallLog -Level WARN -Message "$type source skipped: $($_.Exception.Message)"
        }
    }
    if ($sources.Count -eq 0) {
        $code = if (@(10009, 10010, 10020, 10021, 10022) -contains $failure) { $failure } else { 10008 }
        Stop-Install -Code $code -Message 'There is no usable image. No disk was modified.'
    }
    $script:ExitCode = 0
    $sources
}

function Get-SourceImage {
    # Gets the first image that can be read and verified. Remote images are downloaded to Directory; local ones are used in place.
    param([object[]]$Source, [string]$Directory)
    $failure = 10013
    foreach ($item in $Source) {
        $download = $null
        try {
            if ($script:LocalSource -contains $item.Type) { $file = $item.Location }
            elseif ($item.Type -eq 'Url') {
                $shared = Get-ShareService -Url $item.Location
                $fileName = if ($shared) { $item.Name } else { Get-SafeUrl -Url $item.Location }
                $extension = if ($fileName -match '\.esd$') { 'esd' } else { 'wim' }
                $file = $download = "$Directory\url.$extension"
                if ($shared) { Save-ShareImage -Url $item.Location -Destination $download } else { Save-UrlImage -Url $item.Location -Destination $download }
            } else { $file = $download = Save-SmbImage -Path $item.Location -Destination $Directory }
            if (-not $item.Verified) { Assert-ImageHash -Path $file -Trust $item.Trust }
            if ($script:LocalSource -notcontains $item.Type) { $item.Detail = Get-ImageDetail -Path $file -Chosen $item.Detail }
            $script:ExitCode = 0
            return New-Object psobject -Property @{ Path = $file; Detail = $item.Detail; Trust = $item.Trust }
        } catch {
            if ($script:ExitCode -ne 0) { $failure = $script:ExitCode }
            Write-InstallLog -Level WARN -Message "$($item.Type) source skipped: $($_.Exception.Message)"
            if ($download) { Remove-Item -LiteralPath $download -Force -ErrorAction SilentlyContinue }   # Never the file on the media
        }
    }
    Stop-Install -Code $failure -Message 'Could not get a valid image from any source.'
}

function Get-RequiredSpace {
    # Space needed on the Windows partition: downloaded file + expanded image + first boot files + margin.
    param([object[]]$Source)
    $needed = [long]0
    foreach ($item in $Source) {
        $expanded = if ($item.Detail) { [long]$item.Detail.ExpandedSize } else { [long][Math]::Max(20GB, 2 * $item.Size) }
        $file = if (@('Media', 'Disk') -contains $item.Type) { [long]0 } else { [long]$item.Size }
        $needed = [Math]::Max($needed, $expanded + $file)
    }
    $needed + $script:FirstBootSize + $FreeSpaceMarginGB * 1GB
}
#endregion

#region Internxt
# A share link (https://.../sh/file/<id>/<code>) opens a web page, not the file. The API gives a temporary address of the file, which is stored
# encrypted with AES-256 CTR, and its key. The share code and the key are never written to the log.
# With a link to a folder (https://.../sh/folder/<id>/<code>), the API lists its files. In this script, # and a name after it mean one file of the folder.
function Test-InternxtUrl {
    # $true for the share links of InternxtDomain and its subdomains, to files and to folders.
    param([string]$Url)
    $uri = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) { return $false }
    if ($uri.Scheme -notmatch '^https?$' -or $uri.AbsolutePath -notmatch '/sh/(file|folder)(/|$)') { return $false }
    @($InternxtDomain | Where-Object { $uri.Host -eq $_ -or $uri.Host -like "*.$_" }).Count -gt 0
}

function Get-InternxtShare {
    # Kind (file or folder), identifier (a GUID, written as Base64 in the link), and code of a share link. File: name after #, in a link to a folder.
    param([string]$Url)
    if ($Url -notmatch '/sh/(file|folder)/([A-Za-z0-9_-]{22})/([^/?#]+)[^#]*(?:#(.+))?$') {
        Stop-Install -Code 10002 -Message "$(Get-SafeUrl -Url $Url) is not a complete Internxt link (https://.../sh/file/<id>/<code> or https://.../sh/folder/<id>/<code>)"
    }
    $kind = $Matches[1]; $code = $Matches[3]
    $file = if ($kind -eq 'folder' -and $Matches[4]) { [Uri]::UnescapeDataString($Matches[4]) } else { '' }
    $bytes = [Convert]::FromBase64String($Matches[2].Replace('-', '+').Replace('_', '/') + '==')
    New-Object psobject -Property @{ Kind = $kind; Id = ([guid]([BitConverter]::ToString($bytes) -replace '-', '')).ToString(); Code = $code; File = $file }
}

function Get-JsonValue {
    # Property of a JSON answer, or nothing if it is missing: strict mode does not allow reading it directly.
    param([AllowNull()] [object]$Object, [string]$Name)
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { $Object.$Name }
}

function ConvertFrom-HexText {
    param([string]$Text)
    $bytes = New-Object byte[] ($Text.Length / 2)
    for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = [Convert]::ToByte($Text.Substring(2 * $i, 2), 16) }
    , $bytes
}

function Invoke-InternxtApi {
    # Returns the HTTP status and, if it is successful, the JSON answer. ImageCheckTimeoutSec applies to each request.
    param([string]$Path, [string[]]$Header = @(), [string]$Body = '')
    $page = Join-Path $env:TEMP ('i-{0}.json' -f [Guid]::NewGuid().ToString('N'))
    $headerFile = "$page.txt"
    $quote = { param($text) '"{0}"' -f ($text -replace '\\', '\\' -replace '"', '\"') }
    $option = @('silent', "max-time = $ImageCheckTimeoutSec", 'max-filesize = 1000000',
        "output = `"$($page -replace '\\', '/')`"", "dump-header = `"$($headerFile -replace '\\', '/')`"")
    if ($Body) { $Header += 'Content-Type: application/json; charset=utf-8'; $option += "data = $(& $quote $Body)" }
    $option += @($Header | ForEach-Object { "header = $(& $quote $_)" })
    try {
        $result = Invoke-Curl -Url ($InternxtApiUrl.TrimEnd('/') + $Path) -SampleFile $page -HeaderFile $headerFile -SampleByte ([long]::MaxValue) -Option $option -PublicServer
        $status = Get-HttpStatus -HeaderFile $headerFile
        if ($result.ExitCode -ne 0 -and $status -ge 400) { return New-Object psobject -Property @{ Status = $status; Data = $null } }
        if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $page)) {
            Stop-Install -Code 10008 -Message "the Internxt API did not answer (curl $($result.ExitCode)): $(@($result.Output | Where-Object { $_ -match 'curl:' }) -join ' ')"
        }
        try { $data = [IO.File]::ReadAllText($page) | ConvertFrom-Json } catch { Stop-Install -Code 10008 -Message 'the Internxt API gave an answer that is not JSON' }
        New-Object psobject -Property @{ Status = $status; Data = $data }
    } finally { Remove-Item -LiteralPath $page, $headerFile -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

function Get-InternxtHeader {
    # Headers of a request about a share. The first form is the one of the official client. The second one is a fallback.
    param([psobject]$Share)
    $simple = @("x-share-code: $($Share.Code)")
    , @($simple + 'internxt-client: powershell-script' + 'internxt-version: 1.0.0')
    , $simple
}

function Get-InternxtFileName {
    # Name with its extension, without the characters that Windows does not allow.
    param([psobject]$Item)
    $name = [string](Get-JsonValue -Object $Item -Name 'plainName')
    $type = [string](Get-JsonValue -Object $Item -Name 'type')
    if ($type) { $name = "$name.$type" }
    $name -replace '[\x00-\x1F\x7F\\/:*?"<>|]', ''
}

function Get-InternxtMeta {
    # What is shared: identifier (Uuid) and the data of the file or the folder (Item).
    param([psobject]$Share)
    $header = @(Get-InternxtHeader -Share $Share)
    $meta = $null; $status = @()
    foreach ($form in @{ Header = $header[0]; Query = '' }, @{ Header = $header[1]; Query = '' }, @{ Header = @(); Query = "?code=$([Uri]::EscapeDataString($Share.Code))" }) {
        $answer = Invoke-InternxtApi -Path "/drive/sharings/$($Share.Id)/meta$($form.Query)" -Header $form.Header
        if ($answer.Data) { $meta = $answer.Data; break }
        $status += $answer.Status
    }
    if (-not $meta) { Stop-Install -Code 10008 -Message "Internxt refused the link (HTTP $($status -join ', ')). Check that it still exists and has no password" }
    $item = Get-JsonValue -Object $meta -Name 'item'
    $uuid = [string](Get-JsonValue -Object $item -Name 'uuid')
    if (-not $uuid) { $uuid = [string](Get-JsonValue -Object $meta -Name 'itemId') }
    if (-not $uuid) { Stop-Install -Code 10008 -Message "Internxt did not give the identifier of the $($Share.Kind)" }
    New-Object psobject -Property @{ Uuid = $uuid; Item = $item }
}

function Get-InternxtFolderFile {
    # Files of a shared folder: Uuid, Name, Size, and Token, which the request of the download address needs. Subfolders are not searched.
    param([psobject]$Share)
    $folder = (Get-InternxtMeta -Share $Share).Uuid
    $perPage = 30   # The same as the official client
    for ($page = 0; $page -lt 100; $page++) {
        $data = $null; $status = @()
        foreach ($header in @(Get-InternxtHeader -Share $Share)) {
            # The token goes empty: it is only for moving to a subfolder.
            $answer = Invoke-InternxtApi -Path "/drive/sharings/public/items/$folder/files?token=&page=$page&perPage=$perPage" -Header $header
            if ($answer.Data) { $data = $answer.Data; break }
            $status += $answer.Status
        }
        if (-not $data) { Stop-Install -Code 10008 -Message "Internxt did not list the folder (HTTP $($status -join ', '))" }
        $items = @(Get-JsonValue -Object $data -Name 'items' | Where-Object { $_ })
        $token = [string](Get-JsonValue -Object $data -Name 'token')
        foreach ($item in $items) {
            New-Object psobject -Property @{ Uuid = [string](Get-JsonValue -Object $item -Name 'uuid'); Name = (Get-InternxtFileName -Item $item); Size = [long](Get-JsonValue -Object $item -Name 'size'); Token = $token }
        }
        if ($items.Count -lt $perPage) { return }
    }
}

function Get-InternxtLink {
    # Name, size, temporary address, and decryption data of a shared file. The address expires: a new one is requested for each download attempt.
    # Optional: returns nothing if the folder does not have that file.
    param([string]$Url, [switch]$Optional)
    $share = Get-InternxtShare -Url $Url
    if ($share.Kind -eq 'folder') {
        if (-not $share.File) { Stop-Install -Code 10002 -Message "$(Get-SafeUrl -Url $Url) is a folder, and one of its files was expected" }
        $file = @(Get-InternxtFolderFile -Share $share | Where-Object { $_.Name -eq $share.File }) | Select-Object -First 1
        if (-not $file -and $Optional) { return }
        if (-not $file) { Stop-Install -Code 10008 -Message "$($share.File) is not in the Internxt folder" }
    } else {
        $meta = Get-InternxtMeta -Share $share
        $file = New-Object psobject -Property @{ Uuid = $meta.Uuid; Name = (Get-InternxtFileName -Item $meta.Item); Size = [long](Get-JsonValue -Object $meta.Item -Name 'size'); Token = '' }
    }
    if (-not $file.Uuid -or $file.Size -le 0) { Stop-Install -Code 10008 -Message 'Internxt did not give the identifier or the size of the file' }

    $request = @{ type = 'file'; fileUuids = @($file.Uuid) }
    if ($file.Token) { $request.token = $file.Token }
    $body = ConvertTo-Json -InputObject $request -Compress
    $links = $null; $status = @()
    foreach ($header in @(Get-InternxtHeader -Share $share)) {
        $answer = Invoke-InternxtApi -Path "/drive/sharings/public/$($share.Id)/download-links" -Header $header -Body $body
        if ($answer.Data) { $links = $answer.Data; break }
        $status += $answer.Status
    }
    if (-not $links) { Stop-Install -Code 10008 -Message "Internxt did not give a download address (HTTP $($status -join ', '))" }
    $link = @(Get-JsonValue -Object $links -Name 'links') | Select-Object -First 1
    $address = @(Get-JsonValue -Object $link -Name 'urls' | Where-Object { $_ })
    if ($address.Count -ne 1) { Stop-Install -Code 10008 -Message "Internxt gave $($address.Count) download addresses, and exactly one was expected" }
    $key = [string](Get-JsonValue -Object $link -Name 'encryptionKey')
    $index = [string](Get-JsonValue -Object $link -Name 'index')
    if ($key -notmatch '^[0-9a-fA-F]{64}$' -or $index -notmatch '^[0-9a-fA-F]{32,}$') { Stop-Install -Code 10008 -Message 'Internxt gave decryption data in an unknown format' }
    New-Object psobject -Property @{ Name = $file.Name; Size = $file.Size; Url = [string]$address[0]; Key = $key; Index = $index }
}

function Unprotect-InternxtFile {
    # Decrypts a file in place, so it needs no extra space. .NET has no CTR mode: the key stream is the counter encrypted with ECB.
    # Like Get-NetworkApi, it does without the C# compiler. A PowerShell loop over every byte would take hours, so BitArray does the XOR.
    # Each 1 MB block holds the 65536 values of the last two bytes of the counter: from one block to the next, only the first 14 bytes change.
    # Offset: position in the shared file of the first byte of Path, when it is only a part.
    param([string]$Path, [string]$Key, [string]$Index, [long]$Offset = 0)
    $blockSize = 1MB
    $low = New-Object byte[] $blockSize
    for ($i = 0; $i -lt 65536; $i++) { $low[16 * $i + 14] = $i -shr 8; $low[16 * $i + 15] = $i -band 255 }
    $lowBits = New-Object Collections.BitArray -ArgumentList (, $low)
    $counter = ConvertFrom-HexText -Text $Index.Substring(0, 32)
    # The counter goes up by one every 16 bytes.
    $carry = $Offset -shr 4
    for ($i = 15; $i -ge 0 -and $carry -gt 0; $i--) { $carry += $counter[$i]; $counter[$i] = [byte]($carry -band 255); $carry = $carry -shr 8 }
    $skip = 16 * (256 * $counter[14] + $counter[15]) + [int]($Offset -band 15)   # The first block starts at the initial value of the counter
    $counter[14] = 0; $counter[15] = 0
    $plain = New-Object byte[] $blockSize; $mask = New-Object byte[] $blockSize; $data = New-Object byte[] $blockSize
    $aes = [Security.Cryptography.Aes]::Create()
    $stream = $null
    try {
        $aes.Mode = 'ECB'; $aes.Padding = 'None'; $aes.Key = ConvertFrom-HexText -Text $Key
        $encryptor = $aes.CreateEncryptor()
        $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::ReadWrite)
        while ($true) {
            $count = 0
            while ($skip + $count -lt $blockSize -and ($read = $stream.Read($data, $skip + $count, $blockSize - $skip - $count)) -gt 0) { $count += $read }
            if ($count -eq 0) { break }
            # Counters of this block: the 14 high bytes, repeated, plus the low ones.
            [Buffer]::BlockCopy($counter, 0, $plain, 0, 16)
            for ($length = 16; $length -lt $blockSize; $length *= 2) { [Buffer]::BlockCopy($plain, 0, $plain, $length, $length) }
            $bits = New-Object Collections.BitArray -ArgumentList (, $plain)
            [void]$bits.Xor($lowBits)
            $bits.CopyTo($plain, 0)
            [void]$encryptor.TransformBlock($plain, 0, $blockSize, $mask, 0)
            $bits = New-Object Collections.BitArray -ArgumentList (, $data)
            [void]$bits.Xor((New-Object Collections.BitArray -ArgumentList (, $mask)))
            $bits.CopyTo($data, 0)
            [void]$stream.Seek(-$count, [IO.SeekOrigin]::Current)
            $stream.Write($data, $skip, $count)
            $skip = 0
            for ($i = 13; $i -ge 0; $i--) { if ($counter[$i] -eq 255) { $counter[$i] = 0 } else { $counter[$i]++; break } }
        }
    } finally {
        if ($stream) { $stream.Dispose() }
        $aes.Dispose()
    }
}
#endregion

#region Google Drive
# A share link opens a web page, not the file. The files are requested from GoogleDriveDownloadUrl with their identifier, and a folder is listed with the
# page that Drive offers to embed it in other sites. No account is used: the link has to be shared with "Anyone with the link".
function Test-DriveUrl {
    # $true for the links of Google Drive, to files and to folders.
    param([string]$Url)
    $uri = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) { return $false }
    if (@(([Uri]$GoogleDriveUrl).Host, ([Uri]$GoogleDriveDownloadUrl).Host, 'docs.google.com') -notcontains $uri.Host) { return $false }
    $uri.Scheme -match '^https?$' -and $uri.AbsolutePath -match '^/(a/[^/]+/)?(file|drive|open|uc|download|folderview|embeddedfolderview)(/|$)'
}

function Get-DriveShare {
    # Kind (file or folder), identifier, and resource key (only in some old links) of a link. File: name after #, in a link to a folder.
    param([string]$Url)
    $address = $Url -replace '#.*$', ''
    if ($address -match '/folders/([\w-]{10,})') { $kind = 'folder'; $id = $Matches[1] }
    elseif ($address -match '/file/(?:u/\d+/)?d/([\w-]{10,})') { $kind = 'file'; $id = $Matches[1] }
    elseif ($address -match '^[^?]*?/(\w+)/?\?(?:.*&)?id=([\w-]{10,})') { $kind = if ($Matches[1] -like '*folderview') { 'folder' } else { 'file' }; $id = $Matches[2] }
    else { Stop-Install -Code 10002 -Message "$(Get-SafeUrl -Url $Url) is not a complete Google Drive link (https://drive.google.com/file/d/<id>/view or https://drive.google.com/drive/folders/<id>)" }
    $key = if ($address -match '[?&]resourcekey=([\w-]+)') { $Matches[1] } else { '' }
    $file = if ($kind -eq 'folder' -and $Url -match '#(.+)$' -and @('list', 'grid') -notcontains $Matches[1]) { [Uri]::UnescapeDataString($Matches[1]) } else { '' }
    New-Object psobject -Property @{ Kind = $kind; Id = $id; ResourceKey = $key; File = $file }
}

function Get-DriveAddress {
    # Adds the identifier and, if there is one, the resource key.
    param([string]$Address, [psobject]$Item, [string]$Query = '')
    $key = if ($Item.ResourceKey) { "&resourcekey=$($Item.ResourceKey)" } else { '' }
    "${Address}?id=$($Item.Id)$Query$key"
}

function Get-DriveAnswer {
    # Answer of Google Drive: Status, Header, Text, and Address (after the redirects). With an error status, Text is the page that explains it.
    # First: only the first bytes are requested, for a file. A web page is sent whole anyway.
    param([string]$Url, [switch]$First)
    $page = Join-Path $env:TEMP ('g-{0}.htm' -f [Guid]::NewGuid().ToString('N'))
    $headerFile = "$page.txt"
    try {
        $result = Invoke-Curl -Url $Url -SampleFile $page -HeaderFile $headerFile -SampleByte ([long]::MaxValue) -PublicServer -Option (@(if ($First) { 'range = 0-255'; 'limit-rate = 1M' }) + @(
                'silent', 'no-fail', "max-time = $ImageCheckTimeoutSec", 'max-filesize = 5000000',
                "output = `"$($page -replace '\\', '/')`"", "dump-header = `"$($headerFile -replace '\\', '/')`""))
        $status = Get-HttpStatus -HeaderFile $headerFile
        if ($status -eq 0) { Stop-Install -Code 10008 -Message "Google Drive did not answer (curl $($result.ExitCode)): $(@($result.Output | Where-Object { $_ -match 'curl:' }) -join ' ')" }
        # Only the headers of the last answer: a redirect has its own.
        $header = @([IO.File]::ReadAllText($headerFile) -split '(?m)^(?=HTTP/)' | Where-Object { $_.Trim() })[-1]
        $text = if ([IO.File]::Exists($page)) { [IO.File]::ReadAllText($page) } else { '' }
        New-Object psobject -Property @{ Status = $status; Header = $header; Text = $text; Address = (Get-FinalUrl -Url $Url -HeaderFile $headerFile) }
    } finally { Remove-Item -LiteralPath $page, $headerFile -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

function Invoke-DriveFailure {
    # Stops with the reason why Google Drive did not give what was requested.
    param([psobject]$Answer, [string]$Wanted)
    $share = 'Check that it still exists and is shared with "Anyone with the link"'
    if ($Answer.Address.Host -eq 'accounts.google.com' -or (@(401, 403, 404) -contains $Answer.Status -and $Answer.Text -notmatch 'uc-error-subcaption">')) {
        Stop-Install -Code 10008 -Message "Google Drive did not give the $Wanted (HTTP $($Answer.Status)). $share"
    }
    $reason = if ($Answer.Text -match '(?s)uc-error-subcaption">(.*?)</p>') { ([Net.WebUtility]::HtmlDecode(($Matches[1] -replace '<[^>]+>', ' ')) -replace '\s+', ' ').Trim() } else { '' }
    if ($reason) { Stop-Install -Code 10008 -Message "Google Drive did not give the ${Wanted}: $reason" }
    Stop-Install -Code 10008 -Message "Google Drive did not give the $Wanted (HTTP $($Answer.Status)): the answer is a web page. $share"
}

function Get-DriveFolderFile {
    # Files of a shared folder: Id, ResourceKey, Name, and Size, which the list does not have (0). Subfolders and Google documents are not included.
    param([psobject]$Share)
    $answer = Get-DriveAnswer -Url (Get-DriveAddress -Address "$($GoogleDriveUrl.TrimEnd('/'))/embeddedfolderview" -Item $Share)
    if (@(200, 206) -notcontains $answer.Status -or $answer.Address.Host -eq 'accounts.google.com') { Invoke-DriveFailure -Answer $answer -Wanted 'list of the folder' }
    foreach ($match in [regex]::Matches($answer.Text, '(?is)<a\b[^>]*?\bhref\s*=\s*"([^"]+)"[^>]*>(.*?)</a>')) {
        $target = [Net.WebUtility]::HtmlDecode($match.Groups[1].Value)
        if ($target -notmatch '/file/(?:u/\d+/)?d/([\w-]{10,})') { continue }
        $id = $Matches[1]
        $key = if ($target -match '[?&]resourcekey=([\w-]+)') { $Matches[1] } else { '' }
        $name = [Net.WebUtility]::HtmlDecode(($match.Groups[2].Value -replace '<[^>]*>', '')).Trim() -replace '[\x00-\x1F\x7F\\/:*?"<>|]', ''
        if ($name) { New-Object psobject -Property @{ Id = $id; ResourceKey = $key; Name = $name; Size = [long]0 } }
    }
}

function Get-DriveLink {
    # Name, size, and address of a shared file. Key and Index are empty: it is not encrypted.
    # Optional: returns nothing if the folder does not have that file.
    param([string]$Url, [switch]$Optional)
    $share = Get-DriveShare -Url $Url
    $file = $share
    if ($share.Kind -eq 'folder') {
        if (-not $share.File) { Stop-Install -Code 10002 -Message "$(Get-SafeUrl -Url $Url) is a folder, and one of its files was expected" }
        $found = @(Get-DriveFolderFile -Share $share | Where-Object { $_.Name -eq $share.File })
        if ($found.Count -eq 0 -and $Optional) { return }
        if ($found.Count -eq 0) { Stop-Install -Code 10008 -Message "$($share.File) is not in the Google Drive folder" }
        # Drive allows it. Choosing one of them could install the wrong image.
        if ($found.Count -gt 1) { Stop-Install -Code 10008 -Message "the Google Drive folder has $($found.Count) files named $($share.File). Delete or rename the others" }
        $file = $found[0]
    }
    # confirm=t: a file over 100 MB is not scanned for viruses, and without it Google answers with a page that asks for confirmation.
    $address = Get-DriveAddress -Address $GoogleDriveDownloadUrl -Item $file -Query '&export=download&confirm=t'
    foreach ($try in 1, 2) {
        $answer = Get-DriveAnswer -Url $address -First
        if (@(200, 206) -contains $answer.Status -and $answer.Header -match '(?im)^content-disposition:\s*attachment') { break }
        # The page can still ask for confirmation. Its form has the address, and it must be of the same server.
        $form = [regex]::Match($answer.Text, '(?is)<form\b[^>]*\bid="download-form".*?</form>').Value
        $action = [Net.WebUtility]::HtmlDecode([regex]::Match($form, '(?i)\baction="([^"]+)"').Groups[1].Value)
        $next = $null
        if ($try -eq 2 -or -not [Uri]::TryCreate($action, [UriKind]::Absolute, [ref]$next) -or $next.Host -ne ([Uri]$GoogleDriveDownloadUrl).Host) { Invoke-DriveFailure -Answer $answer -Wanted 'file' }
        $field = @(foreach ($tag in [regex]::Matches($form, '(?i)<input\b[^>]*\btype="hidden"[^>]*>')) {
                $name = [regex]::Match($tag.Value, '(?i)\bname="([^"]*)"').Groups[1].Value; $value = [regex]::Match($tag.Value, '(?i)\bvalue="([^"]*)"').Groups[1].Value
                '{0}={1}' -f [Uri]::EscapeDataString([Net.WebUtility]::HtmlDecode($name)), [Uri]::EscapeDataString([Net.WebUtility]::HtmlDecode($value))
            }) -join '&'
        $address = "$($next.GetLeftPart([UriPartial]::Path))?$field"
    }
    $size = [regex]::Match($answer.Header, '(?im)^content-range:\s*bytes\s+\d+-\d+/(\d+)').Groups[1].Value
    if (-not $size -and $answer.Status -eq 200) { $size = [regex]::Match($answer.Header, '(?im)^content-length:\s*(\d+)').Groups[1].Value }
    if ([long]"0$size" -le 0) { Stop-Install -Code 10008 -Message 'Google Drive did not give the size of the file' }
    $name = if ($share.Kind -eq 'folder') { $file.Name }
    elseif ($answer.Header -match "(?im)^content-disposition:.*?filename\*=UTF-8''([^;\r\n]+)") { [Uri]::UnescapeDataString($Matches[1].Trim()) }
    elseif ($answer.Header -match '(?im)^content-disposition:.*?filename="([^"]+)"') { $Matches[1] } else { '' }
    New-Object psobject -Property @{ Name = ($name -replace '[\x00-\x1F\x7F\\/:*?"<>|]', ''); Size = [long]$size; Url = $address; Key = ''; Index = '' }
}
#endregion

#region Share links (Internxt and Google Drive)
# What follows is the same for both. In this script, # and a name after a link to a folder mean one file of the folder.
function Get-ShareService {
    # Service of a share link, or nothing if it is any other address or path.
    param([string]$Url)
    if (Test-InternxtUrl -Url $Url) { 'Internxt' } elseif (Test-DriveUrl -Url $Url) { 'Google Drive' }
}

function Get-ShareData {
    # Kind (file or folder), and File: name after #.
    param([string]$Url)
    if (Test-InternxtUrl -Url $Url) { Get-InternxtShare -Url $Url } else { Get-DriveShare -Url $Url }
}

function Get-ShareLink {
    # Name, Size, Url (the real address), Key, and Index (only with encrypted files). Optional: returns nothing if the folder does not have that file.
    param([string]$Url, [switch]$Optional)
    if (Test-InternxtUrl -Url $Url) { Get-InternxtLink -Url $Url -Optional:$Optional } else { Get-DriveLink -Url $Url -Optional:$Optional }
}

function Resolve-ShareImage {
    # Images behind a share link: Name, Location, and Size. With a file, its first bytes are downloaded (and decrypted), so a wrong key or link never
    # costs a format. A folder is only listed: the location of each image is the link of the folder, # and its name.
    param([string]$Url)
    $service = Get-ShareService -Url $Url
    $share = Get-ShareData -Url $Url
    if ($share.Kind -eq 'folder' -and -not $share.File) {
        $base = $Url -replace '#.*$', ''
        $all = @(if ($service -eq 'Internxt') { Get-InternxtFolderFile -Share $share } else { Get-DriveFolderFile -Share $share })
        $files = @($all | Where-Object { $_.Name -match '\.(wim|esd)$' } | ForEach-Object {
                New-Object psobject -Property @{ Name = $_.Name; Location = "$base#$([Uri]::EscapeDataString($_.Name))"; Size = $_.Size; Listed = $true }
            })
        return Select-FolderImage -File $files -Origin (Get-SafeUrl -Url $Url)
    }
    $link = Get-ShareLink -Url $Url
    Write-InstallLog -Message ('{0} file: {1} ({2:N1} GB)' -f $service, $link.Name, ($link.Size / 1GB))
    $size = Test-UrlImage -Url $link.Url -ShareLink $link
    if ($size -gt 0 -and $size -ne $link.Size) { Stop-Install -Code 10008 -Message "the stored file has $size bytes, and $service reports $($link.Size)" }
    New-Object psobject -Property @{ Name = $link.Name; Location = $Url; Size = $link.Size; Listed = $false }
}

function Get-ShareText {
    # Contents of a small text file behind a share link. Empty if the shared folder does not have it.
    param([string]$Url)
    $link = Get-ShareLink -Url $Url -Optional
    if (-not $link) { return '' }
    if ($link.Size -gt 1MB) { Stop-Install -Code 10008 -Message "$($link.Name) is too large to be a signature" }
    $page = Join-Path $env:TEMP ('t-{0}.txt' -f [Guid]::NewGuid().ToString('N'))
    $header = "$page.hdr"
    try {
        $result = Invoke-Curl -Url $link.Url -SampleFile $page -HeaderFile $header -SampleByte ([long]::MaxValue) -PublicServer -Option @(
            'silent', "max-time = $ImageCheckTimeoutSec", 'max-filesize = 1000000',
            "output = `"$($page -replace '\\', '/')`"", "dump-header = `"$($header -replace '\\', '/')`"")
        if ($result.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $page)) { Stop-Install -Code 10008 -Message "$($link.Name) could not be downloaded (curl $($result.ExitCode))" }
        if ($link.Key) { Unprotect-InternxtFile -Path $page -Key $link.Key -Index $link.Index }
        [IO.File]::ReadAllText($page)
    } finally { Remove-Item -LiteralPath $page, $header -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

function Save-ShareImage {
    # Downloads and, if it is encrypted, decrypts. Each retry gets a new address and resumes the download from where it stopped.
    param([string]$Url, [string]$Destination)
    # A file from an earlier run could be already decrypted, or be another image: only what this run downloads is resumed.
    Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
    for ($attempt = 1; $attempt -le $DownloadRetry; $attempt++) {
        if ($attempt -gt 1) { Start-Sleep -Seconds 5 }
        Write-InstallLog -Message "Downloading $(Get-SafeUrl -Url $Url) (attempt $attempt of $DownloadRetry)"
        # This loop already has its own attempts: those of Invoke-Curl would multiply them. The value is changed only inside this block.
        try { $link = & { Set-Variable -Name DownloadRetry -Value 1; Get-ShareLink -Url $Url } }
        catch { $script:ExitCode = 0; Write-InstallLog -Level WARN -Message $_.Exception.Message; continue }
        $have = if ([IO.File]::Exists($Destination)) { (New-Object IO.FileInfo($Destination)).Length } else { [long]0 }
        if ($have -lt $link.Size) {
            $option = @("output = `"$($Destination -replace '\\', '/')`"", 'speed-limit = 1024', 'speed-time = 120')
            if ($have) { $option += 'continue-at = -' }
            $code = (Invoke-Curl -Url $link.Url -Option $option -ShowProgress -PublicServer).ExitCode
            if ($code -ne 0) { Write-InstallLog -Level WARN -Message "curl exited with code $code." }
            if (@(33, 36) -contains $code) { Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue }   # The server does not support resuming
            $have = if ([IO.File]::Exists($Destination)) { (New-Object IO.FileInfo($Destination)).Length } else { [long]0 }
            if ($code -eq 0 -and $have -lt $link.Size) { Write-InstallLog -Level WARN -Message "The download is incomplete: $have of $($link.Size) bytes." }
        }
        if ($have -eq $link.Size) {
            if ($link.Key) {
                Write-InstallLog -Message 'Decrypting the image. This may take several minutes...'
                Unprotect-InternxtFile -Path $Destination -Key $link.Key -Index $link.Index
            }
            return
        }
        if ($have -gt $link.Size) {
            Write-InstallLog -Level WARN -Message "The file has $have bytes, and $($link.Size) were expected. It is downloaded again."
            Remove-Item -LiteralPath $Destination -Force -ErrorAction SilentlyContinue
        }
    }
    Stop-Install -Code 10013 -Message "Could not download the image from $(Get-SafeUrl -Url $Url)."
}
#endregion

#region Protected data (this block is identical in Win-Install.ps1 and in DomainScript and TaskScript of unattend.xml)
function Get-ComputerBinding {
    # Firmware identifiers, the same in WinPE and in Windows. What is protected on one computer cannot be read on another.
    $product = Get-CimInstance -ClassName Win32_ComputerSystemProduct
    ('{0}|{1}' -f $product.UUID, $product.IdentifyingNumber).ToUpperInvariant() -replace '\s', ''
}

function Get-DerivedKey {
    param([byte[]]$Key, [string]$Purpose)
    $hmac = New-Object Security.Cryptography.HMACSHA256 -ArgumentList (, $Key)
    try { , $hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes("$Purpose|$(Get-ComputerBinding)")) } finally { $hmac.Dispose() }
}

function Read-ProtectedFile {
    # Reverses Write-ProtectedFile. Fails if a file is missing, was changed, or belongs to another computer.
    param([string]$Directory, [string]$Name)
    $key = [IO.File]::ReadAllBytes((Join-Path $Directory "$Name.key"))
    $data = [IO.File]::ReadAllBytes((Join-Path $Directory "$Name.dat"))
    if ($key.Length -ne 32 -or $data.Length -lt 64) { throw 'the file is damaged' }
    $hmac = New-Object Security.Cryptography.HMACSHA256 -ArgumentList (, (Get-DerivedKey -Key $key -Purpose 'verify'))
    try { $hash = $hmac.ComputeHash($data, 0, $data.Length - 32) } finally { $hmac.Dispose() }
    if ([Convert]::ToBase64String($hash) -cne [Convert]::ToBase64String($data, $data.Length - 32, 32)) { throw 'the file was changed or belongs to another computer' }
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Key = Get-DerivedKey -Key $key -Purpose 'encrypt'
        $aes.IV = [byte[]]$data[0..15]
        $decryptor = $aes.CreateDecryptor()
        [Text.Encoding]::UTF8.GetString($decryptor.TransformFinalBlock($data, 16, $data.Length - 48))
    } finally { $aes.Dispose() }
}

function Remove-ProtectedFile {
    # Overwrites and deletes the key first: without it, the data is useless even if it could be recovered.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$Directory, [string]$Name)
    foreach ($file in (Join-Path $Directory "$Name.key"), (Join-Path $Directory "$Name.dat")) {
        if (-not [IO.File]::Exists($file)) { continue }
        $noise = New-Object byte[] ([int](New-Object IO.FileInfo($file)).Length)
        $random = [Security.Cryptography.RandomNumberGenerator]::Create()
        try { $random.GetBytes($noise) } finally { $random.Dispose() }
        $stream = New-Object IO.FileStream($file, [IO.FileMode]::Open, [IO.FileAccess]::Write)
        try { $stream.Write($noise, 0, $noise.Length); $stream.Flush($true) } finally { $stream.Dispose() }
        [IO.File]::Delete($file)
    }
}
#endregion

#region Computer name and domain
function Set-PrivateFolder {
    # Creates the folder and leaves access only to SYSTEM and the administrators group (by SID: the names depend on the language).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$Path)
    [void][IO.Directory]::CreateDirectory($Path)
    $acl = New-Object Security.AccessControl.DirectorySecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in 'S-1-5-18', 'S-1-5-32-544') {
        $identity = New-Object Security.Principal.SecurityIdentifier($sid)
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule($identity, 'FullControl', 'ContainerInherit, ObjectInherit', 'None', 'Allow')))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl -WhatIf:$false -Confirm:$false
}

function Write-ProtectedFile {
    # Encrypts a text with AES-256 and signs it with HMAC-SHA256. The key is random, new every time, and combined with the identifiers of this computer.
    # The key is stored next to the data: this protects against copies and changes, not against an administrator of this same computer.
    param([string]$Directory, [string]$Name, [string]$Text)
    Set-PrivateFolder -Path $Directory
    $key = New-Object byte[] 32
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($key) } finally { $random.Dispose() }
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Key = Get-DerivedKey -Key $key -Purpose 'encrypt'
        $aes.GenerateIV()
        $plain = [Text.Encoding]::UTF8.GetBytes($Text)
        $encryptor = $aes.CreateEncryptor()
        $body = [byte[]]($aes.IV + $encryptor.TransformFinalBlock($plain, 0, $plain.Length))
    } finally { $aes.Dispose() }
    $hmac = New-Object Security.Cryptography.HMACSHA256 -ArgumentList (, (Get-DerivedKey -Key $key -Purpose 'verify'))
    try { $data = [byte[]]($body + $hmac.ComputeHash($body)) } finally { $hmac.Dispose() }
    [IO.File]::WriteAllBytes((Join-Path $Directory "$Name.key"), $key)
    [IO.File]::WriteAllBytes((Join-Path $Directory "$Name.dat"), $data)
}

function New-AccountCredential {
    # Credential from text that was already decrypted.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$User, [string]$Secret)
    $secure = New-Object Security.SecureString
    foreach ($char in $Secret.ToCharArray()) { $secure.AppendChar($char) }
    New-Object Management.Automation.PSCredential($User, $secure)
}

function Get-ComputerIdentity {
    # Serial number and model, from the firmware. Empty serial number if the manufacturer left a filler text.
    $bios = Get-CimInstance -ClassName Win32_BIOS
    $system = Get-CimInstance -ClassName Win32_ComputerSystem
    $serial = ([string]$bios.SerialNumber).Trim()
    if ($serial -match '^(0+|x+|none|n/a|default string|to be filled by o\.?e\.?m\.?|system serial number|not (specified|applicable|available)|0?123456789\w*)$') { $serial = '' }
    New-Object psobject -Property @{ Serial = $serial; Model = ('{0} {1}' -f $system.Manufacturer, $system.Model).Trim() }
}

function Test-ComputerName {
    # Up to 15 characters: letters, digits, and hyphens, not only digits.
    param([string]$Name)
    $Name -match '^(?!\d+$)[A-Za-z0-9]([A-Za-z0-9-]{0,13}[A-Za-z0-9])?$'
}

function ConvertTo-ComputerName {
    # Replaces %SERIAL%. Empty if the result is not a valid name.
    param([string]$Template, [string]$Serial)
    if ($Template -match '%SERIAL%') {
        $clean = ($Serial -replace '[^A-Za-z0-9-]', '').Trim('-')
        $room = 15 - ($Template.Length - '%SERIAL%'.Length)
        if (-not $clean -or $room -lt 1) { return '' }
        # The end is what changes from one computer to the next.
        if ($clean.Length -gt $room) { $clean = $clean.Substring($clean.Length - $room) }
        $Template = $Template -replace '%SERIAL%', $clean
    }
    $name = $Template.Trim('-')
    if (Test-ComputerName -Name $name) { $name } else { '' }
}

function Read-ComputerName {
    # Shows the serial number and asks for the name. Empty = random name.
    param([psobject]$Identity, [string]$Suggested)
    Write-Host "`n  COMPUTER NAME" -ForegroundColor Cyan
    Write-Host ('  Serial number: {0}' -f $(if ($Identity.Serial) { $Identity.Serial } else { '(the firmware does not report one)' })) -ForegroundColor Green
    Write-Host "  Model:         $($Identity.Model)"
    $prompt = if ($Suggested) { "  Name (Enter = $Suggested, * = random name)" } else { '  Name (* = random name)' }
    while ($true) {
        $answer = ([string](Read-Host $prompt)).Trim()
        if (-not $answer -and $Suggested) { return $Suggested }
        if ($answer -eq '*') { return '' }
        if (Test-ComputerName -Name $answer) { return $answer.ToUpperInvariant() }
        Write-Host '  Not valid. Use 1 to 15 letters, digits, and hyphens. It cannot be only digits, or start or end with a hyphen.' -ForegroundColor Yellow
    }
}

function Resolve-ComputerName {
    # Name of the new Windows. Empty = the one in the answer file (random in the included one).
    param([string]$AnswerFile)
    $ask = $ComputerNameMode -eq 'Prompt' -or ($ComputerNameMode -eq 'Auto' -and $DiskMode -eq 'Menu')
    if (-not $AnswerFile) {
        if ($ComputerName -or $ComputerNameMode -eq 'Prompt') { Stop-Install -Code 10002 -Message 'The computer name is applied by the answer file. Set UnattendPath, or leave ComputerName empty and ComputerNameMode in Auto or Off.' }
        return ''
    }
    if (-not $ask -and -not $ComputerName) { return '' }
    $identity = Get-ComputerIdentity
    $name = if ($ComputerName) { ConvertTo-ComputerName -Template $ComputerName -Serial $identity.Serial } else { '' }
    if (-not $ask) {
        if (-not $name) { Stop-Install -Code 10002 -Message "ComputerName '$ComputerName' does not give a valid name with serial number '$($identity.Serial)'." }
    } else {
        if (-not $name) { $name = ConvertTo-ComputerName -Template '%SERIAL%' -Serial $identity.Serial }
        if (-not $name) { $name = ConvertTo-ComputerName -Template 'PC-%SERIAL%' -Serial $identity.Serial }   # Serial numbers with only digits
        $name = Read-ComputerName -Identity $identity -Suggested $name
    }
    Write-InstallLog -Message "Computer name: $(if ($name) { $name } else { 'random' }) (serial number $($identity.Serial))"
    $name
}

function Set-UnattendComputerName {
    # Writes the name in the copy of the answer file, never in the original.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$Path, [string]$Name)
    $space = 'urn:schemas-microsoft-com:unattend'
    $document = New-Object Xml.XmlDocument
    $document.PreserveWhitespace = $true
    $document.Load($Path)
    $names = New-Object Xml.XmlNamespaceManager($document.NameTable)
    $names.AddNamespace('u', $space)
    $settings = $document.SelectSingleNode("/u:unattend/u:settings[@pass='specialize']", $names)
    if (-not $settings) {
        $settings = $document.CreateElement('settings', $space)
        $settings.SetAttribute('pass', 'specialize')
        [void]$document.DocumentElement.PrependChild($settings)
    }
    $components = @($settings.SelectNodes("u:component[@name='Microsoft-Windows-Shell-Setup']", $names))
    if ($components.Count -eq 0) {
        $component = $document.CreateElement('component', $space)
        foreach ($item in @('name', 'Microsoft-Windows-Shell-Setup'), @('processorArchitecture', 'amd64'), @('publicKeyToken', '31bf3856ad364e35'), @('language', 'neutral'), @('versionScope', 'nonSxS')) {
            $component.SetAttribute($item[0], $item[1])
        }
        $components = @($settings.AppendChild($component))
    }
    foreach ($component in $components) {
        $element = $component.SelectSingleNode('u:ComputerName', $names)
        if (-not $element) { $element = $component.AppendChild($document.CreateElement('ComputerName', $space)) }
        $element.InnerText = $Name
    }
    $document.Save($Path)
}

function Test-DomainAnswerFile {
    # The new Windows joins the domain with DomainScript, which AdminScript starts. An answer file without them cannot do it.
    param([string]$Path)
    if (-not $Path) { return $false }
    $document = New-Object Xml.XmlDocument
    $document.Load($Path)
    $admin = $document.GetElementsByTagName('AdminScript')
    $document.GetElementsByTagName('DomainScript').Count -eq 1 -and $admin.Count -eq 1 -and $admin.Item(0).InnerText -match 'Register-DomainJoin'
}

function Read-DomainName {
    # Empty = do not join.
    Write-Host "`n  DOMAIN" -ForegroundColor Cyan
    $prompt = if ($DomainName) { "  Domain to join (Enter = $DomainName, 0 = do not join)" } else { '  Domain to join, for example corp.example.com (Enter = do not join)' }
    while ($true) {
        $answer = ([string](Read-Host $prompt)).Trim().TrimEnd('.')
        if (-not $answer) { return $DomainName }
        if ($answer -eq '0') { return '' }
        if ($answer.Length -le 255 -and $answer -match '^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$') { return $answer }
        Write-Host '  Not valid. Type the DNS name of the domain.' -ForegroundColor Yellow
    }
}

function Format-DomainUser {
    # A name without a domain belongs to the domain that is being joined.
    param([string]$User, [string]$Domain)
    if ($User -match '[\\@]') { return $User }
    if ($Domain -match '\.') { "$User@$Domain" } else { "$Domain\$User" }
}

function New-DomainCheck {
    # Result of a check. Valid, Rejected (the domain controller answered no), Unreachable, or Unknown (it could not be decided).
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([ValidateSet('Valid', 'Rejected', 'Unreachable', 'Unknown')] [string]$Status, [string]$Detail = '')
    New-Object psobject -Property @{ Status = $Status; Detail = $Detail; ExistingAccount = ''; MissingOU = $false }
}

function ConvertFrom-LdapError {
    # PowerShell wraps the exception: the one that matters is LdapException.
    param([Exception]$Exception)
    while ($Exception.GetType().Name -ne 'LdapException' -and $Exception.InnerException) { $Exception = $Exception.InnerException }
    if ($Exception.GetType().Name -ne 'LdapException') { return New-DomainCheck -Status Unknown -Detail $Exception.Message }
    $code = [int]$Exception.ErrorCode
    if ($code -eq 49) {
        # The server adds the Windows error in hexadecimal, for example "data 775" = account locked.
        $detail = if ([string]$Exception.ServerErrorMessage -match '\bdata ([0-9a-fA-F]{1,8})\b') { Get-ErrorText -Code ([Convert]::ToInt32($Matches[1], 16)) } else { 'wrong user name or password' }
        return New-DomainCheck -Status Rejected -Detail $detail
    }
    $status = if (@(52, 81, 85, 91) -contains $code) { 'Unreachable' } else { 'Unknown' }
    New-DomainCheck -Status $status -Detail "LDAP error ${code}: $($Exception.Message)"
}

function New-DomainConnection {
    # LDAP on port 389, signed and encrypted with the session of the account. The password is never sent.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$Server, [Management.Automation.PSCredential]$Credential)
    $connection = New-Object DirectoryServices.Protocols.LdapConnection((New-Object DirectoryServices.Protocols.LdapDirectoryIdentifier($Server, 389)))
    $connection.Timeout = [TimeSpan]::FromSeconds($DomainCheckTimeoutSec)
    $connection.AuthType = [DirectoryServices.Protocols.AuthType]::Negotiate
    $connection.SessionOptions.ProtocolVersion = 3
    $connection.SessionOptions.Signing = $true
    $connection.SessionOptions.Sealing = $true
    $connection.Credential = $Credential.GetNetworkCredential()
    $connection
}

function Get-DomainObject {
    # Attribute of the first object found. Empty if there is none.
    param([object]$Connection, [string]$Base, [string]$Filter, [string]$Scope, [string]$Attribute)
    $request = New-Object DirectoryServices.Protocols.SearchRequest($Base, $Filter, [DirectoryServices.Protocols.SearchScope]$Scope, [string[]]@($Attribute))
    $response = $Connection.SendRequest($request)
    if ($response.Entries.Count -eq 0) { return '' }
    $values = $response.Entries[0].Attributes[$Attribute]
    if ($values) { [string]$values[0] } else { [string]$response.Entries[0].DistinguishedName }
}

function Test-DomainLdap {
    # Checks the account and, with it, the organizational unit and whether the computer already has an account.
    param([string]$Server, [Management.Automation.PSCredential]$Credential, [string]$Name, [string]$OU)
    try { Add-Type -AssemblyName System.DirectoryServices.Protocols } catch { return New-DomainCheck -Status Unknown -Detail 'this WinPE does not include LDAP' }
    $connection = $null
    try {
        try { $connection = New-DomainConnection -Server $Server -Credential $Credential; $connection.Bind() }
        catch { return ConvertFrom-LdapError -Exception $_.Exception }
        $result = New-DomainCheck -Status Valid
        # The account is valid. A failure from here on does not change that.
        try {
            if ($Name) {
                $root = Get-DomainObject -Connection $connection -Base '' -Filter '(objectClass=*)' -Scope Base -Attribute 'defaultNamingContext'
                $result.ExistingAccount = Get-DomainObject -Connection $connection -Base $root -Filter "(&(objectCategory=computer)(sAMAccountName=$Name`$))" -Scope Subtree -Attribute 'distinguishedName'
            }
            if ($OU) {
                try { [void](Get-DomainObject -Connection $connection -Base $OU -Filter '(objectClass=*)' -Scope Base -Attribute 'distinguishedName') }
                catch { if ($_.Exception.InnerException -and [string]$_.Exception.InnerException.Response.ResultCode -eq 'NoSuchObject') { $result.MissingOU = $true } else { throw } }
            }
        } catch { Write-InstallLog -Level DEBUG -Message "Domain query: $($_.Exception.Message)" }
        $result
    } finally { if ($connection) { $connection.Dispose() } }
}

function Test-DomainSmb {
    # Checks the account by connecting to the domain controller as "net use" does. It works in any WinPE.
    param([string]$Server, [Management.Automation.PSCredential]$Credential)
    $root = "\\$Server\IPC$"
    $code = [int](Connect-SmbShare -Root $root -Credential $Credential -SignOnly)
    $detail = if ($code) { Get-ErrorText -Code $code } else { '' }
    if ($code -eq 0) { Disconnect-ImageShare -Name $root; return New-DomainCheck -Status Valid }
    if (@(86, 1326, 1327, 1328, 1329, 1330, 1331, 1793, 1907, 1909, 2202) -contains $code) { return New-DomainCheck -Status Rejected -Detail $detail }
    if (@(2, 3, 51, 53, 54, 55, 59, 64, 67, 121, 1203, 1214, 1231, 1232, 1311, 1355, 1460) -contains $code) { return New-DomainCheck -Status Unreachable -Detail $detail }
    New-DomainCheck -Status Unknown -Detail $detail
}

function Test-DomainAccount {
    # LDAP first, because it can also check the organizational unit. If it cannot decide, SMB. A rejected account is not tried twice: it could be locked.
    param([string]$Server, [Management.Automation.PSCredential]$Credential, [string]$Name, [string]$OU)
    Write-InstallLog -Message "Checking the account with $Server (up to a minute or so if it does not answer)"
    $ldap = Test-DomainLdap -Server $Server -Credential $Credential -Name $Name -OU $OU
    Write-InstallLog -Level DEBUG -Message "LDAP: $($ldap.Status). $($ldap.Detail)"
    if (@('Valid', 'Rejected') -contains $ldap.Status) { return $ldap }
    $smb = Test-DomainSmb -Server $Server -Credential $Credential
    Write-InstallLog -Level DEBUG -Message "SMB: $($smb.Status). $($smb.Detail)"
    $smb
}

function Request-DomainAccount {
    # Asks for the account until a domain controller accepts it. Only if the check cannot be completed can it be skipped. Nothing = do not join.
    param([string]$Domain, [string]$Server, [string]$Name, [string]$OU)
    while ($true) {
        Write-Host "`n  ACCOUNT TO JOIN $Domain" -ForegroundColor Cyan
        $user = ''; $password = $null
        try {
            $user = ([string](Read-Host "  User (name, DOMAIN\user, or user@domain; Enter = $(if ($DiskMode -eq 'Menu') { 'do not join' } else { 'stop' }))")).Trim()
            if ($user) { $password = Read-Host '  Password' -AsSecureString }
        } catch { Write-InstallLog -Level WARN -Message "The domain account cannot be requested: $($_.Exception.Message)"; $user = '' }
        if (-not $user) { return }
        # Without a password, a domain controller accepts any name as an anonymous session.
        if (-not $password -or $password.Length -eq 0) { Write-Host '  The password cannot be empty.' -ForegroundColor Yellow; continue }
        $credential = New-Object Management.Automation.PSCredential((Format-DomainUser -User $user -Domain $Domain), $password)
        $again = $true
        while ($again) {
            $again = $false
            $check = Test-DomainAccount -Server $Server -Credential $credential -Name $Name -OU $OU
            if ($check.Status -eq 'Valid') {
                Write-InstallLog -Level OK -Message "The domain accepted the account $($credential.UserName)."
                if ($check.MissingOU) { Stop-Install -Code 10023 -Message "DomainOU does not exist in ${Domain}, or $($credential.UserName) cannot see it: $OU" }
                if ($check.ExistingAccount) {
                    Write-InstallLog -Level WARN -Message ("The domain already has an account for this name: $($check.ExistingAccount). The join will reuse it, " +
                        'but Windows allows that only to its creator or to the owners allowed by policy (error 2732). Otherwise, delete it first or choose another name.')
                }
                return New-Object psobject -Property @{ Credential = $credential; Checked = $true }
            }
            if ($check.Status -eq 'Rejected') {
                Write-InstallLog -Level WARN -Message "The domain rejected the account $($credential.UserName): $($check.Detail). Several failed attempts can lock it."
                break
            }
            Write-InstallLog -Level WARN -Message "The account could not be checked. $(if ($check.Status -eq 'Unreachable') { 'No domain controller answered' } else { 'The answer was not conclusive' }) ($($check.Detail))."
            Write-Host '    1. Check again'
            Write-Host '    2. Enter another account'
            Write-Host '    3. Continue WITHOUT checking the account' -ForegroundColor Yellow
            Write-Host '    0. Do not join the domain'
            switch (Read-Choice -Prompt '  Option' -Valid '0', '1', '2', '3') {
                '0' { return }
                '1' { $again = $true }
                '3' {
                    Write-InstallLog -Level WARN -Message "Continuing without checking $($credential.UserName). If it is not valid, the computer will not join the domain."
                    return New-Object psobject -Property @{ Credential = $credential; Checked = $false }
                }
            }
        }
    }
}

function Resolve-DomainJoin {
    # Domain, account, and options of the join. Nothing = the computer stays in a workgroup. Runs before the disk is touched.
    param([psobject]$Media, [string]$AnswerFile, [string]$Name)
    if ($DomainJoinMode -eq 'Off') { return }
    $ask = $DiskMode -eq 'Menu'
    if (-not $ask -and -not $DomainName) { return }
    if (-not (Test-DomainAnswerFile -Path $AnswerFile)) {
        if ($DomainName) { Stop-Install -Code 10023 -Message 'To join a domain, the answer file must include AdminScript and DomainScript, as the included unattend.xml does.' }
        Write-InstallLog -Message 'The answer file cannot join a domain: not asking for one.'
        return
    }
    $domain = if ($ask) { Read-DomainName } else { $DomainName }
    if (-not $domain) { Write-InstallLog -Message 'The computer will not join a domain.'; return }
    # These two settings belong to the configured domain. They mean nothing in another one.
    $configured = $domain -eq $DomainName
    $join = New-Object psobject -Property @{
        Domain = $domain; OU = $(if ($configured) { $DomainOU } else { '' }); Controller = $(if ($configured) { $DomainController } else { '' }); Credential = $null; Checked = $false
    }
    if ($script:Prepared -and $script:Prepared.DomainCredential -and $script:Prepared.DomainName -eq $domain) {
        $join.Credential = $script:Prepared.DomainCredential
        Write-InstallLog -Message "The computer will join $domain with the account that was prepared ($($join.Credential.UserName))."
        return $join
    }
    Connect-InstallNetwork -Media $Media
    $account = Request-DomainAccount -Domain $domain -Server $(if ($join.Controller) { $join.Controller } else { $domain }) -Name $Name -OU $join.OU
    if (-not $account) {
        if (-not $ask) { Stop-Install -Code 10023 -Message "No account was entered to join $domain. No disk was modified." }
        Write-InstallLog -Level WARN -Message 'No domain account was entered: the computer will not join a domain.'
        return
    }
    $join.Credential = $account.Credential
    $join.Checked = $account.Checked
    if (-not $Name) { Write-InstallLog -Level WARN -Message 'The computer will join the domain with the name in the answer file, or a random one.' }
    $join
}

function Test-HomeEdition {
    # Editions that cannot join an Active Directory domain.
    param([string]$EditionId)
    $EditionId -match '^(Core|Cloud)'
}

function Assert-DomainEdition {
    # The editions of a URL image are known only after downloading it: Install-DomainJoin checks them.
    param([object[]]$Source)
    foreach ($item in $Source) {
        if ($item.Detail -and (Test-HomeEdition -EditionId $item.Detail.EditionId)) { Stop-Install -Code 10010 -Message "$($item.Detail.Name) cannot join a domain. Choose another edition, or do not join. No disk was modified." }
    }
}

function Install-DomainJoin {
    # Leaves the account in the new Windows, protected, for DomainScript. A failure here does not cancel an installation that is otherwise complete.
    param([psobject]$Join, [string]$Name, [string]$EditionId, [string]$WindowsLetter)
    if (Test-HomeEdition -EditionId $EditionId) { Write-InstallLog -Level WARN -Message "The installed edition ($EditionId) cannot join a domain. The computer stays in a workgroup."; return }
    $directory = "${WindowsLetter}:\Windows\Win-Install"
    try {
        $data = @{
            Domain = $Join.Domain; OU = $Join.OU; Controller = $Join.Controller; ComputerName = $Name; RetryHours = $DomainJoinRetryHours
            User = $Join.Credential.UserName; Password = $Join.Credential.GetNetworkCredential().Password; Created = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')
        }
        Write-ProtectedFile -Directory $directory -Name 'domain' -Text (ConvertTo-Json -InputObject $data -Compress)
        Write-InstallLog -Level OK -Message "The new Windows will join $($Join.Domain) after the first boot."
    } catch {
        Write-InstallLog -Level ERROR -Message "The domain join could not be prepared, and must be done by hand: $($_.Exception.Message)"
        try { Remove-ProtectedFile -Directory $directory -Name 'domain' } catch { Write-InstallLog -Level DEBUG -Message $_.Exception.Message }
    }
}
#endregion

#region First startup of the new Windows: script and Wi-Fi
function Test-TaskAnswerFile {
    # The new Windows does this with TaskScript, which AdminScript starts. An answer file without them cannot do it.
    param([string]$Path)
    if (-not $Path) { return $false }
    $document = New-Object Xml.XmlDocument
    $document.Load($Path)
    $admin = $document.GetElementsByTagName('AdminScript')
    $document.GetElementsByTagName('TaskScript').Count -eq 1 -and $admin.Count -eq 1 -and $admin.Item(0).InnerText -match 'Register-LaterTask'
}

function Get-FirstBootFile {
    # FirstBootScript and FirstBootFolder of a folder, with their size. Nothing if the script is not there.
    param([string]$Directory)
    if (-not $FirstBootScript) { return }
    $file = Join-Path $Directory $FirstBootScript
    $folder = if ($FirstBootFolder) { Join-Path $Directory $FirstBootFolder } else { '' }
    if ($folder -and -not [IO.Directory]::Exists($folder)) { $folder = '' }
    if (-not [IO.File]::Exists($file)) {
        if ($folder) { Write-InstallLog -Level WARN -Message "There is a $FirstBootFolder folder, but no ${FirstBootScript} next to it: nothing will run in the first startup." }
        return
    }
    $files = @($file) + @(if ($folder) { [IO.Directory]::GetFiles($folder, '*', [IO.SearchOption]::AllDirectories) })
    New-Object psobject -Property @{ Script = $file; Folder = $folder; Size = [long]($files | ForEach-Object { (New-Object IO.FileInfo($_)).Length } | Measure-Object -Sum).Sum }
}

function Copy-FirstBootFile {
    # The script and its folder keep their names, one next to the other.
    param([psobject]$FirstBoot, [string]$Destination)
    [void][IO.Directory]::CreateDirectory($Destination)
    [IO.File]::Copy($FirstBoot.Script, (Join-Path $Destination (Split-Path -Path $FirstBoot.Script -Leaf)), $true)
    if ($FirstBoot.Folder) { Copy-Item -LiteralPath $FirstBoot.Folder -Destination $Destination -Recurse -Force -WhatIf:$false -Confirm:$false }
    Clear-ReadOnly -Path $Destination
}

function Resolve-FirstBoot {
    # Checked before the disk is touched. Nothing if there is no script.
    param([string]$Directory, [string]$AnswerFile)
    $script:FirstBootSize = [long]0
    $found = Get-FirstBootFile -Directory $Directory
    if (-not $found) {
        if ($FirstBootScript -and $FirstBootScript -ne 'FirstBoot.ps1') { Stop-Install -Code 10002 -Message "FirstBootScript not found: $FirstBootScript" }
        return
    }
    if (-not (Test-TaskAnswerFile -Path $AnswerFile)) { Stop-Install -Code 10002 -Message "To run $FirstBootScript, the answer file must include AdminScript and TaskScript, as the included unattend.xml does. To install without it, leave FirstBootScript empty." }
    $problem = $null
    [void][Management.Automation.Language.Parser]::ParseFile($found.Script, [ref]$null, [ref]$problem)
    if (@($problem).Count -gt 0) { Stop-Install -Code 10002 -Message "$FirstBootScript has a syntax error in line $($problem[0].Extent.StartLineNumber): $($problem[0].Message)" }
    $script:FirstBootSize = $found.Size
    Write-InstallLog -Message ('First boot script: {0}, {1} ({2:N1} MB)' -f $FirstBootScript, $(if ($found.Folder) { "with the $FirstBootFolder folder" } else { 'without a folder' }), ($found.Size / 1MB))
    $found
}

function Install-FirstBoot {
    # Leaves the script and its files in the new Windows, for TaskScript. A failure here does not cancel an installation that is otherwise complete.
    param([psobject]$FirstBoot, [string]$WindowsLetter)
    $directory = "${WindowsLetter}:\Windows\Win-Install"
    try {
        # They will run as SYSTEM: nobody else can be able to change them.
        Set-PrivateFolder -Path $directory
        Copy-FirstBootFile -FirstBoot $FirstBoot -Destination "$directory\FirstBoot"
        Write-InstallLog -Level OK -Message "The new Windows will run $FirstBootScript in the first startup."
    } catch {
        Write-InstallLog -Level ERROR -Message "The first boot files could not be copied, and $FirstBootScript will not run: $($_.Exception.Message)"
        try { if ([IO.Directory]::Exists("$directory\FirstBoot")) { [IO.Directory]::Delete("$directory\FirstBoot", $true) } } catch { Write-InstallLog -Level DEBUG -Message $_.Exception.Message }
    }
}

function ConvertFrom-WifiProfile {
    # Name and text of an exported profile. Fails if it cannot work on another computer. In the new Windows it connects by itself, also if it was manual.
    param([Xml.XmlDocument]$Document)
    $root = $Document.DocumentElement
    $name = if ($root -and $root.LocalName -eq 'WLANProfile') { $root.SelectSingleNode("*[local-name()='name']") } else { $null }
    if (-not $name) { throw 'it is not a Wi-Fi profile' }
    if ($root.SelectSingleNode("//*[local-name()='protected' and translate(text(), 'TRUE', 'true')='true']")) { throw 'its password is encrypted and works only on the computer where it was exported. Export it again with: netsh wlan export profile key=clear' }
    $mode = $root.SelectSingleNode("*[local-name()='connectionMode']")
    if ($mode) { $mode.InnerText = 'auto' }
    New-Object psobject -Property @{ Name = $name.InnerText; Xml = $Document.OuterXml }
}

function Export-WinPeWifi {
    # Networks that WinPE knows, such as the one chosen in the menu. Nothing if Wi-Fi was not started.
    param([string]$Folder)
    $service = Get-Service -Name WlanSvc -ErrorAction SilentlyContinue
    if (-not $service -or [string]$service.Status -ne 'Running') { return }
    [void][IO.Directory]::CreateDirectory($Folder)
    netsh.exe wlan export profile key=clear folder="$Folder" | Out-Null
    Get-ChildItem -LiteralPath $Folder -Filter '*.xml' -File | ForEach-Object { $_.FullName }
}

function Get-WindowsWifiProfile {
    # Wi-Fi profiles for the new Windows: the one that the previous Windows was using, those of WifiProfilePath, and those used in WinPE.
    # In Start-WinReinstall.ps1, the networks of the running Windows are not exported. A profile that is not valid is a warning.
    param([psobject]$Media, [string]$AnswerFile)
    if (-not $ConfigureWindowsWifi) { return }
    $result = @()
    $temporary = Join-Path $env:TEMP 'Win-Install-wifi-export'
    try {
        if ($script:Prepared -and $script:Prepared.WifiProfile) {
            $document = New-Object Xml.XmlDocument
            $document.LoadXml($script:Prepared.WifiProfile)
            $result += ConvertFrom-WifiProfile -Document $document
        }
        $folders = @(Get-UnattendCandidate -Path $WifiProfilePath -ScriptDirectory $PSScriptRoot -MediaLetter $Media.Letter | Where-Object { [IO.Directory]::Exists($_) })
        $files = @($folders | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter '*.xml' -File | Sort-Object -Property Name | ForEach-Object { $_.FullName } })
        if (-not $script:Preparing) { $files += @(Export-WinPeWifi -Folder $temporary) }
        foreach ($file in $files) {
            try {
                $document = New-Object Xml.XmlDocument
                $document.Load($file)
                $item = ConvertFrom-WifiProfile -Document $document
                if (@($result | ForEach-Object { $_.Name }) -cnotcontains $item.Name) { $result += $item }
            } catch { Write-InstallLog -Level WARN -Message "Wi-Fi profile $(Split-Path -Path $file -Leaf) is not used in the new Windows: $($_.Exception.Message)" }
        }
    } catch { Write-InstallLog -Level WARN -Message "The Wi-Fi profiles could not be read: $($_.Exception.Message)" }
    finally { Remove-Item -LiteralPath $temporary -Recurse -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
    if ($result.Count -eq 0) { return }
    $names = @($result | ForEach-Object { $_.Name }) -join ', '
    if (-not (Test-TaskAnswerFile -Path $AnswerFile)) { Write-InstallLog -Level WARN -Message "The new Windows will not know the Wi-Fi networks ($names): the answer file does not include TaskScript, as the included unattend.xml does."; return }
    Write-InstallLog -Message "Wi-Fi for the new Windows: $names"
    $result
}

function Install-WindowsWifi {
    # Leaves the profiles in the new Windows, protected, for TaskScript. A failure here does not cancel the installation.
    param([object[]]$WifiProfile, [string]$WindowsLetter)
    $directory = "${WindowsLetter}:\Windows\Win-Install"
    try {
        $data = @{ Created = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); Network = @($WifiProfile | ForEach-Object { @{ Name = $_.Name; Xml = $_.Xml } }) }
        Write-ProtectedFile -Directory $directory -Name 'wifi' -Text (ConvertTo-Json -InputObject $data -Depth 4 -Compress)
        Write-InstallLog -Level OK -Message 'The new Windows will add the Wi-Fi networks in the first startup.'
    } catch {
        Write-InstallLog -Level ERROR -Message "The Wi-Fi networks could not be prepared for the new Windows: $($_.Exception.Message)"
        try { Remove-ProtectedFile -Directory $directory -Name 'wifi' } catch { Write-InstallLog -Level DEBUG -Message $_.Exception.Message }
    }
}
#endregion

#region Prepared reinstallation (written by Start-WinReinstall.ps1)
function Get-PreparedDirectory {
    param([string]$Letter)
    "${Letter}:\$($script:PreparedFolder)"
}

function Get-PreparedScriptDirectory {
    # Where WinPE looks for the scripts (InstallScriptPath of New-CustomWinPE.ps1).
    param([string]$Letter)
    "${Letter}:\scripts"
}

function ConvertFrom-PreparedText {
    # Answers of Start-WinReinstall.ps1. Fails if their format is unknown or they are too old.
    param([string]$Text, [string]$Letter)
    $data = $Text | ConvertFrom-Json
    if ([int]$data.Version -ne 1) { throw 'its format is unknown' }
    # Both dates are the clock of the computer without a time zone, because WinPE does not know the time zone.
    $created = [datetime]::ParseExact([string]$data.Created, 'yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    $hours = [Math]::Abs(((Get-Date) - $created).TotalHours)
    if ($hours -gt $PreparedMaxAgeHours) { throw ('it was made {0:N0} hours ago and is valid for {1}' -f $hours, $PreparedMaxAgeHours) }
    $setting = @{}
    foreach ($property in $data.Setting.PSObject.Properties) { $setting[$property.Name] = $property.Value }
    $server = @{}
    foreach ($item in @($data.ServerCredential | Where-Object { $_ })) { $server[[string]$item.Server] = New-AccountCredential -User $item.User -Secret $item.Password }
    # Without a domain it is null, or an empty object.
    $user = [string](Get-JsonValue -Object $data.DomainCredential -Name 'User')
    $account = if ($user) { New-AccountCredential -User $user -Secret $data.DomainCredential.Password } else { $null }
    New-Object psobject -Property @{
        Letter = $Letter; Created = [string]$data.Created; Setting = $setting; Disk = $data.Disk; ServerCredential = $server; WifiProfile = [string]$data.WifiProfile
        Image = (Get-JsonValue -Object $data -Name 'Image')
        RootCertificate = @(Get-JsonValue -Object $data -Name 'RootCertificate' | Where-Object { $_ })
        DomainName = [string]$setting['DomainName']; DomainCredential = $account
    }
}

function Find-PreparedInstall {
    # Looks for the prepared answers on the disks of this computer. What cannot be read, or is not for this computer, is ignored.
    foreach ($logical in @(Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.DriveType -eq 3 })) {
        $letter = ([string]$logical.DeviceID).TrimEnd(':')
        if (-not (Test-VolumeFile -Letter $letter -Path "\$($script:PreparedFolder)\install.dat")) { continue }
        try { return ConvertFrom-PreparedText -Text (Read-ProtectedFile -Directory (Get-PreparedDirectory -Letter $letter) -Name 'install') -Letter $letter }
        catch { Write-InstallLog -Level WARN -Message "The prepared reinstallation on ${letter}: is ignored: $($_.Exception.Message)." }
    }
}

function Write-PreparedProblem {
    # The menu appears instead of the prepared installation: says why, so that nobody has to guess. If the answers are there and cannot be used,
    # waits for a decision (only with the menu: an unattended installation never stops here).
    param([string]$ScriptDirectory)
    $staged = $false
    foreach ($logical in @(Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction SilentlyContinue | Where-Object { $_.DriveType -eq 3 })) {
        $letter = ([string]$logical.DeviceID).TrimEnd(':')
        if (-not (Test-VolumeFile -Letter $letter -Path "\$($script:PreparedFolder)\boot.json")) { continue }
        $staged = $true
        if (-not (Test-VolumeFile -Letter $letter -Path "\$($script:PreparedFolder)\install.dat")) {
            Write-InstallLog -Level WARN -Message "The prepared reinstallation on ${letter}: was already used or canceled: its answers are valid only once. Prepare it again from Windows, or answer the questions here."
        } elseif ($DiskMode -eq 'Menu') {
            Write-Host '  The answers given in Windows CANNOT BE USED. The reason is in the line above.' -ForegroundColor Red
            if ((Read-Choice -Prompt '  1 = answer everything here, 0 = exit without changing anything' -Valid '0', '1') -eq '0') { Stop-Install -Code 10024 -Message 'The prepared answers cannot be used. No disk was modified.' }
        }
    }
    if (-not $staged) { Write-InstallLog -Message "There is no prepared reinstallation: the settings of $ScriptDirectory are used." }
}

function Get-PreparedDiskNumber {
    # The disk is recognized by its GPT identifier and size: the numbers can change from Windows to WinPE.
    $wanted = $script:Prepared.Disk
    $found = @(Get-Disk | Where-Object { [string]$_.Guid -eq [string]$wanted.Guid -and [long]$_.Size -eq [long]$wanted.Size })
    if ($found.Count -ne 1) { Stop-Install -Code 10024 -Message "The disk chosen in the previous Windows was found $($found.Count) times. No disk was modified. To choose it by hand, run the script with -IgnorePrepared -DiskMode Menu." }
    [int]$found[0].Number
}

function Get-PreparedImagePartition {
    # Partition with the image that Start-WinReinstall.ps1 left, by its GPT identifier.
    param([int]$DiskNumber)
    $found = @(Get-Partition -DiskNumber $DiskNumber | Where-Object { [string]$_.Guid -eq [string]$script:Prepared.Image.PartitionGuid })
    $info = if ($found.Count -eq 1) { Get-PartitionInfo -Number $DiskNumber | Where-Object { $_.Number -eq [int]$found[0].PartitionNumber } }
    if (-not $info) { Stop-Install -Code 10024 -Message 'The partition with the image that was prepared in Windows was not found. No disk was modified.' }
    $info
}

function Resolve-PreparedImage {
    # Image that Start-WinReinstall.ps1 copied or downloaded. It was checked then, and it is checked again: hours may have passed.
    $wanted = $script:Prepared.Image
    $number = Get-PreparedDiskNumber
    $info = Get-PreparedImagePartition -DiskNumber $number
    $letter = $info.Letter
    if (-not $letter) {
        $letter = Get-FreeDriveLetter
        try { Add-PartitionAccessPath -DiskNumber $number -PartitionNumber $info.Number -AccessPath "${letter}:" }
        catch { Stop-Install -Code 10008 -Message "The partition with the prepared image cannot be opened: $($_.Exception.Message). No disk was modified." }
        [void](Get-PSDrive -PSProvider FileSystem)
    }
    $file = "${letter}:$($wanted.Path)"
    $size = if ([IO.File]::Exists($file)) { [long](New-Object IO.FileInfo($file)).Length } else { [long]-1 }
    if ($size -ne [long]$wanted.Size) { Stop-Install -Code 10008 -Message "The prepared image is not on the disk, or its size is not the expected one ($file). No disk was modified." }
    $trust = New-Object psobject -Property @{ Hash = @($wanted.Hash | Where-Object { $_ }); Algorithm = [string]$wanted.Algorithm; Signed = [bool]$wanted.Signed }
    if ($SignatureMode -eq 'Required' -and -not $trust.Signed) { Stop-Install -Code 10020 -Message 'The prepared image has no verified signature. No disk was modified.' }
    Write-InstallLog -Message "Image prepared in the previous Windows: $($wanted.Name). It needs no network."
    $detail = Get-ImageDetail -Path $file
    Assert-ImageHash -Path $file -Trust $trust
    $script:ExitCode = 0
    New-Object psobject -Property @{ Type = 'Disk'; Name = [string]$wanted.Name; Location = $file; Size = $size; Detail = $detail; Trust = $trust; Verified = $true }
}

function Get-PreparedPlan {
    # The partition is also recognized by its identifier.
    param([object[]]$Inventory)
    $wanted = $script:Prepared.Disk
    $number = Get-PreparedDiskNumber
    $target = $Inventory | Where-Object { $_.Number -eq $number } | Select-Object -First 1
    if ($target.Reason) { Stop-Install -Code 10005 -Message "Disk $($target.Number) cannot be used: $($target.Reason)." }
    if ($DiskMode -eq 'Format') {
        $image = Get-JsonValue -Object $script:Prepared -Name 'Image'
        $keep = if ($image -and $image.Separate) { Get-PreparedImagePartition -DiskNumber $number } else { $null }
        return New-Object psobject -Property @{ Action = 'Format'; Disk = $target; Partition = $null; ReserveMB = (Get-ReserveMB -Disk $target -Enabled ([bool]$SsdOverprovision)); ImagePartition = $keep }
    }

    $partition = @(Get-Partition -DiskNumber $target.Number | Where-Object { [string]$_.Guid -eq [string]$wanted.PartitionGuid })
    $info = if ($partition.Count -eq 1) { Get-PartitionInfo -Number $target.Number | Where-Object { $_.Number -eq [int]$partition[0].PartitionNumber } }
    if ($info -and $info.Locked) { Stop-Install -Code 10017 -Message 'The volume is locked by BitLocker. Run the script with -IgnorePrepared -DiskMode Menu to enter the recovery key.' }
    if (-not $info -or -not $info.HasWindows) { Stop-Install -Code 10024 -Message 'The Windows partition chosen in the previous Windows was not found. No disk was modified.' }
    New-Object psobject -Property @{ Action = 'WindowsOld'; Disk = $target; Partition = $info; ReserveMB = 0 }
}

function Remove-PreparedBoot {
    # Deletes the local copy of WinPE and of the scripts, and its boot entries. After a full format there is nothing left to delete.
    # SystemLetter: drive of the EFI partition. Empty = the boot configuration of the running Windows.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$Letter, [string]$SystemLetter = '')
    $directory = Get-PreparedDirectory -Letter $Letter
    if (-not [IO.Directory]::Exists($directory)) { return }
    try {
        Remove-ProtectedFile -Directory $directory -Name 'install'
        $file = Join-Path $directory 'boot.json'
        $boot = if ([IO.File]::Exists($file)) { [IO.File]::ReadAllText($file) | ConvertFrom-Json } else { $null }
        $store = @(if ($SystemLetter) { '/store', "${SystemLetter}:\EFI\Microsoft\Boot\BCD" })
        foreach ($entry in @(if ($boot) { $boot.Entry })) {
            if ($entry) { [void](Invoke-Tool -FilePath (Join-Path $env:SystemRoot 'System32\bcdedit.exe') -ArgumentList ($store + @('/delete', [string]$entry, '/cleanup'))) }
        }
        # Only the folder that Start-WinReinstall.ps1 created, which has its mark.
        $scripts = Get-PreparedScriptDirectory -Letter $Letter
        if ([IO.File]::Exists((Join-Path $scripts 'Win-Install.staged'))) { Clear-ReadOnly -Path $scripts; [IO.Directory]::Delete($scripts, $true) }
        Clear-ReadOnly -Path $directory
        [IO.Directory]::Delete($directory, $true)
        Write-InstallLog -Message 'Temporary copy of WinPE deleted from the disk.'
    } catch { Write-InstallLog -Level WARN -Message "The temporary files of the reinstallation could not be deleted from ${Letter}: ($($_.Exception.Message)). They can be deleted by hand." }
}
#endregion

#region Windows.old
function Move-WindowsToOld {
    # Moves the installation to Windows.old. These are renames on the same volume: immediate and reversible.
    param([Parameter(Mandatory = $true)] [string]$Root)
    $old = Join-Path $Root 'Windows.old'
    if (Test-Path -LiteralPath $old) {
        $number = 0
        do { $previous = Join-Path $Root ('Windows.old.{0:000}' -f $number); $number++ } while (Test-Path -LiteralPath $previous)
        [IO.Directory]::Move($old, $previous)
        Write-InstallLog -Message "The previous Windows.old folder is now $(Split-Path -Path $previous -Leaf)."
    }
    [void][IO.Directory]::CreateDirectory($old)
    $script:OldState = @{ Root = $Root; Old = $old; Moved = (New-Object Collections.ArrayList) }
    try {
        foreach ($name in $WindowsFolder) {
            $source = Join-Path $Root $name
            if (-not [IO.Directory]::Exists($source)) { continue }
            [IO.Directory]::Move($source, (Join-Path $old $name))   # For a junction, moves the junction and not its target
            [void]$script:OldState.Moved.Add($name)
        }
    } catch { Stop-Install -Code 10012 -Message "Could not move '$name' to Windows.old: $($_.Exception.Message)" }
    foreach ($name in 'pagefile.sys', 'swapfile.sys', 'hiberfil.sys') {
        try { [IO.File]::Delete((Join-Path $Root $name)) } catch { Write-InstallLog -Level DEBUG -Message "Could not delete ${name}: $($_.Exception.Message)" }
    }
    Write-InstallLog -Level OK -Message "Previous installation moved to Windows.old ($($script:OldState.Moved.Count) folders)."
}

function Restore-WindowsFromOld {
    # Undoes the move if the installation fails. Partially applied files are set aside.
    $state = $script:OldState
    if (-not $state) { return }
    Write-InstallLog -Level WARN -Message 'Restoring the previous installation from Windows.old...'
    $failed = Join-Path $state.Root ('Windows.failed-{0:yyyyMMdd-HHmmss}' -f (Get-Date))
    $errors = 0
    foreach ($name in @($state.Moved)) {
        try {
            $target = Join-Path $state.Root $name
            if ([IO.Directory]::Exists($target)) {
                [void][IO.Directory]::CreateDirectory($failed)
                [IO.Directory]::Move($target, (Join-Path $failed $name))
            }
            [IO.Directory]::Move((Join-Path $state.Old $name), $target)
        } catch { $errors++; Write-InstallLog -Level ERROR -Message "Could not restore '$name': $($_.Exception.Message)" }
    }
    if ($errors -eq 0) {
        try { [IO.Directory]::Delete($state.Old) } catch { Write-InstallLog -Level DEBUG -Message 'Windows.old was not left empty.' }
        Write-InstallLog -Level OK -Message 'Previous installation restored.'
        if ([IO.Directory]::Exists($failed)) { Write-InstallLog -Level WARN -Message "Partially applied files are in $failed and can be deleted." }
    }
    $script:OldState = $null
}
#endregion

#region Menu
function Show-DiskList {
    param([object[]]$Inventory)
    Write-Host "`n  DISKS" -ForegroundColor Cyan
    foreach ($disk in $Inventory) {
        $type = if ($disk.IsSsd) { 'SSD' } else { 'HDD or unknown' }
        $line = '  {0,3}. {1}  |  {2:N0} GB  |  {3}  |  {4}' -f $disk.Number, $disk.Name, ($disk.Size / 1GB), $disk.BusType, $type
        if ($disk.Reason) { Write-Host "$line  |  NOT AVAILABLE: $($disk.Reason)" -ForegroundColor DarkGray } else { Write-Host $line }
    }
}

function Show-PartitionList {
    param([psobject]$Disk)
    $partitions = @(Get-PartitionInfo -Number $Disk.Number)
    Write-Host ("`n  DISK {0}: {1} ({2:N0} GB)" -f $Disk.Number, $Disk.Name, ($Disk.Size / 1GB)) -ForegroundColor Cyan
    if ($partitions.Count -eq 0) { Write-Host '  (no partitions)' }
    foreach ($item in $partitions) {
        $note = if ($item.Locked) { 'LOCKED BY BITLOCKER' } elseif ($item.HasWindows) { 'contains Windows' } else { '' }
        Write-Host ('  {0,3}. {1,8:N1} GB  {2,-14} {3,-3} {4,-6} {5} {6}' -f $item.Number, ($item.Size / 1GB), $item.Kind, $item.Letter, $item.FileSystem, $item.Label, $note)
    }
    $raw = Get-Disk -Number $Disk.Number
    Write-Host ('       {0,8:N1} GB  unpartitioned' -f (($raw.Size - $raw.AllocatedSize) / 1GB)) -ForegroundColor DarkGray
}

function Read-PartitionChoice {
    # Offers only partitions that match the filter.
    param([psobject]$Disk, [string]$Prompt, [scriptblock]$Filter)
    $valid = @(Get-PartitionInfo -Number $Disk.Number | Where-Object -FilterScript $Filter)
    if ($valid.Count -eq 0) { Write-Host '  There are no suitable partitions for that action.' -ForegroundColor Yellow; return $null }
    $answer = Read-Choice -Prompt "  $Prompt (0 = back)" -Valid (@('0') + @($valid | ForEach-Object { [string]$_.Number }))
    if ($answer -eq '0') { return $null }
    $valid | Where-Object { $_.Number -eq [int]$answer }
}

function New-MenuPartition {
    # Creates a partition in the largest free space. The first time, also adds EFI and MSR.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([psobject]$Disk, [int]$ReserveMB)
    $raw = Get-Disk -Number $Disk.Number
    $partitions = @(Get-PartitionInfo -Number $Disk.Number)
    if ([string]$raw.PartitionStyle -eq 'MBR' -and $partitions.Count -gt 0) {
        Write-Host '  The disk uses MBR and cannot boot in UEFI mode. Delete all its partitions or use the option to erase the disk.' -ForegroundColor Yellow
        return
    }
    $isGpt = [string]$raw.PartitionStyle -eq 'GPT'
    $needEsp = @($partitions | Where-Object { $_.GptType -eq $script:EspType }).Count -eq 0
    $overheadMB = if ($needEsp) { $EfiPartitionMB + $MsrPartitionMB } else { 0 }
    $largestMB = if ($isGpt) { [Math]::Floor($raw.LargestFreeExtent / 1MB) } else { [Math]::Floor($raw.Size / 1MB) }
    $totalFreeMB = if ($isGpt) { [Math]::Floor(($raw.Size - $raw.AllocatedSize) / 1MB) } else { $largestMB }
    $maximumGB = [int][Math]::Floor(([Math]::Min($largestMB, $totalFreeMB - $ReserveMB) - $overheadMB - 64) / 1024)
    if ($maximumGB -lt 1) { Write-Host '  There is not enough free space.' -ForegroundColor Yellow; return }
    if ($ReserveMB) { Write-Host ('  {0:N0} GB are set aside as SSD reserve.' -f ($ReserveMB / 1024)) }

    $answer = ([string](Read-Host "  Size in GB, from 1 to $maximumGB (Enter = all, 0 = back)")).Trim()
    $sizeGB = 0
    if (-not $answer) { $sizeGB = $maximumGB }
    elseif (-not [int]::TryParse($answer, [ref]$sizeGB) -or $sizeGB -lt 0 -or $sizeGB -gt $maximumGB) { Write-Host '  Invalid size.' -ForegroundColor Yellow; return }
    if ($sizeGB -eq 0) { return }

    $command = @()
    if (-not $isGpt) { $command += 'attributes disk clear readonly noerr', 'online disk noerr', 'convert gpt' }
    if ($needEsp) {
        $command += "create partition efi size=$EfiPartitionMB", 'format quick fs=fat32 label="System"', "create partition msr size=$MsrPartitionMB"
    }
    $command += "create partition primary size=$($sizeGB * 1024)", 'format quick fs=ntfs', "assign letter=$(Get-FreeDriveLetter)"
    Invoke-DiskPart -Disk $Disk -Command $command
    Write-InstallLog -Level OK -Message "$sizeGB GB partition created on disk $($Disk.Number)."
}

function Read-WindowsAction {
    # For a partition that already has Windows (or is locked). Returns Partition, WindowsOld, or nothing.
    param([psobject]$Info)
    Write-Host "`n  That partition contains Windows or is encrypted:"
    Write-Host '    1. Keep the data and move Windows to Windows.old'
    Write-Host '    2. Format it (its contents are lost)'
    Write-Host '    0. Back'
    switch (Read-Choice -Prompt '  Option' -Valid '0', '1', '2') {
        '1' {
            if ($Info.Locked) {
                if (-not (Unlock-TargetVolume -Letter $Info.Letter)) { return }
                if (-not (Test-Path -LiteralPath "$($Info.Letter):\Windows")) { Write-Host '  The partition does not contain Windows.' -ForegroundColor Yellow; return }
            }
            'WindowsOld'
        }
        '2' { 'Partition' }
    }
}

function Show-ManualMenu {
    # Returns a plan, or nothing if the user goes back.
    param([psobject]$Disk, [int]$ReserveMB)
    $basic = { $_.Kind -eq 'Data' }
    while ($true) {
        Show-PartitionList -Disk $Disk
        Write-Host ''
        Write-Host '    1. Create a partition in the free space'
        Write-Host '    2. Delete a partition'
        Write-Host '    3. Format a partition'
        Write-Host '    4. INSTALL Windows on a partition' -ForegroundColor Green
        Write-Host '    0. Back'
        $option = Read-Choice -Prompt '  Option' -Valid '0', '1', '2', '3', '4'
        if ($option -eq '0') { return }
        if ($WhatIfPreference -and $option -ne '4') { Write-Host '  Simulation: action not available.' -ForegroundColor Yellow; continue }
        try {
            if ($option -eq '1') { New-MenuPartition -Disk $Disk -ReserveMB $ReserveMB }
            elseif ($option -eq '2') {
                $info = Read-PartitionChoice -Disk $Disk -Prompt 'Number of the partition to DELETE' -Filter { $true }
                if ($info -and (Confirm-ByWord -Message ('Partition {0} ({1:N1} GB, {2}) and all its data will be deleted.' -f $info.Number, ($info.Size / 1GB), $info.Kind) -Word 'YES')) {
                    Get-VerifiedPartition -Disk $Disk -Info $info | Remove-Partition -Confirm:$false
                    Write-InstallLog -Level OK -Message "Partition $($info.Number) deleted."
                }
            } elseif ($option -eq '3') {
                $info = Read-PartitionChoice -Disk $Disk -Prompt 'Number of the partition to FORMAT' -Filter $basic
                if ($info -and (Confirm-ByWord -Message ('All data on partition {0} ({1:N1} GB) will be erased.' -f $info.Number, ($info.Size / 1GB)) -Word 'YES')) {
                    Format-TargetPartition -Disk $Disk -Info $info -Label ''
                    Write-InstallLog -Level OK -Message "Partition $($info.Number) formatted."
                }
            } else {
                if (@(Get-PartitionInfo -Number $Disk.Number | Where-Object { $_.GptType -eq $script:EspType }).Count -eq 0) {
                    Write-Host '  The EFI system partition is missing. It is created automatically when you use option 1 with free space.' -ForegroundColor Yellow
                    continue
                }
                $info = Read-PartitionChoice -Disk $Disk -Prompt 'Number of the partition to INSTALL to' -Filter $basic
                if (-not $info) { continue }
                if ($info.Size -lt ($MinimumTargetGB * 1GB)) { Write-Host "  At least $MinimumTargetGB GB are required." -ForegroundColor Yellow; continue }
                $action = if ($info.HasWindows -or $info.Locked) { Read-WindowsAction -Info $info } else { 'Partition' }
                if (-not $action) { continue }
                if ($action -eq 'WindowsOld') { $info = Get-PartitionInfo -Number $Disk.Number | Where-Object { $_.Number -eq $info.Number } }
                return New-Object psobject -Property @{ Action = $action; Disk = $Disk; Partition = $info; ReserveMB = 0 }
            }
        } catch {
            # A safety failure cannot be retried from the menu.
            if ($script:ExitCode -eq 10007) { throw }
            Write-InstallLog -Level ERROR -Message $_.Exception.Message
            $script:ExitCode = 0
        }
    }
}

function Show-InstallMenu {
    # Main menu. Returns the selected plan.
    param([object[]]$Inventory)
    Assert-TargetAvailable -Inventory $Inventory
    $eligible = @($Inventory | Where-Object { -not $_.Reason })
    $reserve = [bool]$SsdOverprovision
    $disk = $null
    if ($DiskNumber -ge 0) { $disk = Select-TargetDisk -Inventory $Inventory }
    elseif ($eligible.Count -eq 1) { $disk = $eligible[0] }
    while ($true) {
        if (-not $disk) {
            Show-DiskList -Inventory $Inventory
            $answer = Read-Choice -Prompt '  Number of the disk to install to (C = cancel)' -Valid (@($eligible | ForEach-Object { [string]$_.Number }) + 'C')
            if ($answer -eq 'C') { Stop-Install -Code 10018 -Message 'Canceled by the user.' }
            $disk = $eligible | Where-Object { $_.Number -eq [int]$answer }
        }
        Show-PartitionList -Disk $disk
        $reserveMB = Get-ReserveMB -Disk $disk -Enabled $reserve
        Write-Host "`n  WHAT DO YOU WANT TO DO?" -ForegroundColor Cyan
        Write-Host '    1. Erase the ENTIRE disk and install'
        Write-Host '    2. Keep the data: move the current Windows to Windows.old and install'
        Write-Host '    3. Partition or format manually'
        if ($disk.IsSsd) { Write-Host ('    R. Keep {0}% free for the SSD: {1}' -f $OverprovisionPercent, $(if ($reserve) { 'YES' } else { 'NO' })) }
        if ($eligible.Count -gt 1) { Write-Host '    D. Choose another disk' }
        Write-Host '    C. Cancel'
        $valid = @('1', '2', '3', 'C', $(if ($disk.IsSsd) { 'R' }), $(if ($eligible.Count -gt 1) { 'D' })) | Where-Object { $_ }
        switch (Read-Choice -Prompt '  Option' -Valid $valid) {
            'C' { Stop-Install -Code 10018 -Message 'Canceled by the user.' }
            'D' { $disk = $null }
            'R' { $reserve = -not $reserve }
            '1' {
                if (Confirm-ByWord -Message ('The ENTIRE disk {0} WILL BE ERASED: {1} ({2:N0} GB).' -f $disk.Number, $disk.Name, ($disk.Size / 1GB)) -Word 'ERASE') {
                    return New-Object psobject -Property @{ Action = 'Format'; Disk = $disk; Partition = $null; ReserveMB = $reserveMB }
                }
            }
            '2' {
                $plan = $null
                $candidates = @(Get-PartitionInfo -Number $disk.Number | Where-Object { $_.HasWindows -or $_.Locked })
                if ($candidates.Count -eq 0) { Write-Host '  Windows was not found on this disk.' -ForegroundColor Yellow }
                else {
                    $info = if ($candidates.Count -eq 1) { $candidates[0] } else { Read-PartitionChoice -Disk $disk -Prompt 'Partition with the Windows installation to keep' -Filter { $_.HasWindows -or $_.Locked } }
                    if ($info -and $info.Locked) {
                        if (Unlock-TargetVolume -Letter $info.Letter) { $info = Get-PartitionInfo -Number $disk.Number | Where-Object { $_.Number -eq $info.Number -and $_.HasWindows } } else { $info = $null }
                    }
                    if ($info -and (Confirm-ByWord -Message "Windows, Users, and Program Files on $($info.Letter): will move to Windows.old. Other folders are not touched." -Word 'YES')) {
                        $plan = New-Object psobject -Property @{ Action = 'WindowsOld'; Disk = $disk; Partition = $info; ReserveMB = 0 }
                    }
                }
                if ($plan) { return $plan }
            }
            '3' {
                $plan = Show-ManualMenu -Disk $disk -ReserveMB $reserveMB
                if ($plan) {
                    if ($plan.Action -eq 'WindowsOld' -or (Confirm-ByWord -Message ('Partition {0} ({1:N1} GB) WILL BE FORMATTED and Windows will be installed.' -f $plan.Partition.Number, ($plan.Partition.Size / 1GB)) -Word 'YES')) { return $plan }
                }
            }
        }
    }
}
#endregion

#region Installation
function Get-UnattendedPlan {
    param([object[]]$Inventory)
    if ($script:Prepared) { return Get-PreparedPlan -Inventory $Inventory }
    Assert-TargetAvailable -Inventory $Inventory
    $windows = @{}
    foreach ($disk in @($Inventory | Where-Object { -not $_.Reason })) {
        $windows[$disk.Number] = @(Get-PartitionInfo -Number $disk.Number | Where-Object { $_.HasWindows -or $_.Locked })
    }
    $target = Select-TargetDisk -Inventory $Inventory -WindowsByDisk $windows
    Assert-NotJustInstalled -Partition $windows[$target.Number]
    $format = New-Object psobject -Property @{ Action = 'Format'; Disk = $target; Partition = $null; ReserveMB = (Get-ReserveMB -Disk $target -Enabled ([bool]$SsdOverprovision)) }
    if ($DiskMode -eq 'Format') { return $format }

    $found = @($windows[$target.Number])
    if (@($found | Where-Object { $_.Locked }).Count -gt 0) { Stop-Install -Code 10017 -Message 'A volume is locked by BitLocker. Use DiskMode Menu to enter the recovery key.' }
    if ($found.Count -eq 1) { return New-Object psobject -Property @{ Action = 'WindowsOld'; Disk = $target; Partition = $found[0]; ReserveMB = 0 } }
    if ($found.Count -gt 1) { Stop-Install -Code 10006 -Message "Disk $($target.Number) has $($found.Count) Windows installations. Use DiskMode Menu." }
    # No Windows: it is formatted only if the disk is empty, because there is nothing to lose.
    if (@(Get-Partition -DiskNumber $target.Number -ErrorAction SilentlyContinue).Count -eq 0) {
        Write-InstallLog -Message "Disk $($target.Number) is empty: partitioning the whole disk."
        return $format
    }
    Stop-Install -Code 10005 -Message "Disk $($target.Number) has data but no Windows to move. Use DiskMode Menu or Format."
}

function Get-HoursSinceInstall {
    # Hours since this script installed Windows on one of these partitions. Nothing if it was longer than ReinstallGuardHours ago.
    param([AllowEmptyCollection()] [AllowNull()] [object[]]$Partition)
    if ($ReinstallGuardHours -le 0) { return }
    foreach ($item in @($Partition | Where-Object { $_ -and $_.HasWindows })) {
        $marker = "$($item.Letter):\Windows\Panther\Win-Install.done"
        if (-not (Test-Path -LiteralPath $marker)) { continue }
        $hours = [Math]::Abs(((Get-Date) - (Get-Item -LiteralPath $marker -Force).LastWriteTime).TotalHours)
        if ($hours -lt $ReinstallGuardHours) { return $hours }
    }
}

function Assert-NotJustInstalled {
    # Prevents the loop: install, restart, boot from USB again, and reinstall.
    param([AllowEmptyCollection()] [AllowNull()] [object[]]$Partition)
    $hours = Get-HoursSinceInstall -Partition $Partition
    if ($null -ne $hours) { Stop-Install -Code 10019 -Message ('Windows was installed here {0:N1} h ago. Remove the USB drive and restart. To reinstall anyway, use ReinstallGuardHours 0.' -f $hours) }
}

function Assert-PlanFeasible {
    # Space and boot checks, before modifying anything.
    param([psobject]$Plan, [long]$RequiredBytes)
    if ($Plan.Action -eq 'Format') { $available = [long](Get-FirstWindowsMB -Disk $Plan.Disk -ReserveMB $Plan.ReserveMB -ImagePartition (Get-JsonValue -Object $Plan -Name 'ImagePartition')) * 1MB }
    else {
        $available = if ($Plan.Action -eq 'WindowsOld') { $Plan.Partition.Free } else { $Plan.Partition.Size }
        if ([string](Get-Disk -Number $Plan.Disk.Number).PartitionStyle -ne 'GPT') { Stop-Install -Code 10011 -Message 'The disk uses MBR and cannot boot in UEFI mode unless it is completely erased.' }
        if (@(Get-PartitionInfo -Number $Plan.Disk.Number | Where-Object { $_.GptType -eq $script:EspType }).Count -eq 0) {
            Stop-Install -Code 10011 -Message "Disk $($Plan.Disk.Number) has no EFI system partition."
        }
    }
    if ($available -lt $RequiredBytes) {
        Stop-Install -Code 10016 -Message ('{0:N1} GB are required and {1:N1} GB are available. The partition was not modified.' -f ($RequiredBytes / 1GB), ($available / 1GB))
    }
}

function Initialize-Target {
    # Prepares the target and returns the letter of each partition.
    param([psobject]$Plan)
    $disk = $Plan.Disk
    if ($Plan.Action -eq 'Format') {
        $letters = @(Get-FreeDriveLetter -Count 3)
        $keep = Get-JsonValue -Object $Plan -Name 'ImagePartition'
        $layout = @{ WindowsMB = (Get-FirstWindowsMB -Disk $disk -ReserveMB $Plan.ReserveMB -ImagePartition $keep); WindowsLetter = $letters[0]; SystemLetter = $letters[1]; RecoveryLetter = $letters[2] }
        $target = @{ Windows = $letters[0]; System = $letters[1]; Recovery = '' }
        if ($keep) {
            $keep = Find-ImagePartition -Disk $disk -Info $keep
            Write-InstallLog -Message "Erasing and partitioning disk $($disk.Number). Only the partition with the image is kept, until Windows has been applied."
            $others = @(Get-PartitionInfo -Number $disk.Number | Where-Object { $_.Number -ne $keep.Number } | ForEach-Object { $_.Number })
            Invoke-DiskPart -Disk $disk -Command @(Get-DiskPartLayout @layout -KeepImage -DeletePartition $others)
            [void](Find-ImagePartition -Disk $disk -Info $keep)
        } else {
            Write-InstallLog -Message "Erasing and partitioning disk $($disk.Number)"
            Invoke-DiskPart -Disk $disk -Command @(Get-DiskPartLayout @layout)
            Clear-SsdReserve -Disk $disk -ReserveMB $Plan.ReserveMB
            if ($RecoveryPartitionMB -gt 0) { $target.Recovery = $letters[2] }
        }
    } else {
        $esp = Get-PartitionInfo -Number $disk.Number | Where-Object { $_.GptType -eq $script:EspType } | Select-Object -First 1
        $target = @{ System = (Get-PartitionLetter -Disk $disk -Info $esp); Windows = ''; Recovery = '' }
        if ($Plan.Action -eq 'Partition') {
            Write-InstallLog -Message "Formatting partition $($Plan.Partition.Number) on disk $($disk.Number)"
            Format-TargetPartition -Disk $disk -Info $Plan.Partition -Label 'Windows'
            $Plan.Partition.Letter = ([string](Get-Partition -DiskNumber $disk.Number -PartitionNumber $Plan.Partition.Number).DriveLetter).Trim([char]0, ' ')
            $target.Windows = Get-PartitionLetter -Disk $disk -Info $Plan.Partition
        } else {
            [void](Get-VerifiedPartition -Disk $disk -Info $Plan.Partition)
            $target.Windows = $Plan.Partition.Letter
            [void](Suspend-TargetBitLocker -Letter $target.Windows)
            Move-WindowsToOld -Root "$($target.Windows):\"
        }
    }
    foreach ($letter in @($target.Windows, $target.System)) { Assert-TargetVolume -Disk $disk -Letter $letter }
    $target
}

function Complete-Target {
    # Deletes the temporary partition with the image, gives its space to Windows, and creates the recovery partition and the SSD reserve.
    # Windows is already installed: a problem here is a warning. Returns the letter of the recovery partition, if there is one.
    param([psobject]$Plan, [string]$WindowsLetter)
    $keep = Get-JsonValue -Object $Plan -Name 'ImagePartition'
    if (-not $keep) { return }
    $disk = $Plan.Disk
    try {
        $keep = Find-ImagePartition -Disk $disk -Info $keep
        $windows = Get-PartitionInfo -Number $disk.Number | Where-Object { $_.Letter -eq $WindowsLetter }
        $command = @("select partition $($keep.Number)", 'delete partition override')
        $extraMB = (Get-WindowsPartitionMB -Disk $disk -ReserveMB $Plan.ReserveMB) - [int][Math]::Floor($windows.Size / 1MB)
        if ($extraMB -gt 0) { $command += "select partition $($windows.Number)", "extend size=$extraMB" }
        Invoke-DiskPart -Disk $disk -Command $command
        Write-InstallLog -Message 'The temporary partition with the image was deleted, and its space is used.'
        $letter = ''
        if ($RecoveryPartitionMB -gt 0) {
            $windows = Get-PartitionInfo -Number $disk.Number | Where-Object { $_.Letter -eq $WindowsLetter }
            $letter = Get-FreeDriveLetter
            Invoke-DiskPart -Disk $disk -Command @(Get-RecoveryLayout -Letter $letter -OffsetMB ([long][Math]::Ceiling(($windows.Offset + $windows.Size) / 1MB)))
        }
        Clear-SsdReserve -Disk $disk -ReserveMB $Plan.ReserveMB
        $letter
    } catch {
        $script:ExitCode = 0
        Write-InstallLog -Level WARN -Message "Windows is installed, but the partitions could not be finished: $($_.Exception.Message). The space can be used later from Disk Management."
    }
}

function Install-WindowsImage {
    param([string]$ImageFile, [int]$Index, [string]$Letter, [string]$ScratchDirectory)
    $dism = Join-Path $env:SystemRoot 'System32\dism.exe'
    $code = Invoke-ConsoleTool -FilePath $dism -ArgumentList '/Apply-Image', "/ImageFile:$ImageFile", "/Index:$Index", "/ApplyDir:${Letter}:\",
        "/ScratchDir:$ScratchDirectory", "/LogPath:$(Join-Path $env:TEMP 'Win-Install-dism.log')"
    if ($code -ne 0) { Stop-Install -Code 10014 -Message ('DISM exited with code {0} (0x{0:X8}).' -f $code) }
    if (-not (Test-Path -LiteralPath "${Letter}:\Windows\System32\config\SYSTEM")) { Stop-Install -Code 10014 -Message 'The applied image does not contain Windows.' }
}

function Install-BootFile {
    param([string]$WindowsLetter, [string]$SystemLetter)
    $arguments = @("${WindowsLetter}:\Windows", '/s', "${SystemLetter}:", '/f', 'UEFI')
    if ($BootSignature -eq 'CA2023') { $arguments += '/bootex' }
    # First the bcdboot from the image itself, which knows its files; if it fails, the WinPE one.
    $done = $false
    foreach ($tool in "${WindowsLetter}:\Windows\System32\bcdboot.exe", (Join-Path $env:SystemRoot 'System32\bcdboot.exe')) {
        if (-not (Test-Path -LiteralPath $tool)) { continue }
        if ((Invoke-Tool -FilePath $tool -ArgumentList $arguments).ExitCode -eq 0) { $done = $true; break }
    }
    foreach ($file in 'EFI\Microsoft\Boot\bootmgfw.efi', 'EFI\Microsoft\Boot\BCD', 'EFI\Boot\bootx64.efi') {
        if (-not (Test-Path -LiteralPath "${SystemLetter}:\$file")) { $done = $false; Write-InstallLog -Level WARN -Message "$file is missing from the EFI partition." }
    }
    if (-not $done) { Stop-Install -Code 10015 -Message 'Could not create the boot files. See the log for details.' }
}

function Assert-UnattendFile {
    # Checked before touching the disk.
    param([string]$Path)
    $document = New-Object Xml.XmlDocument
    try { $document.Load($Path) } catch { Stop-Install -Code 10002 -Message "$Path is not valid XML: $($_.Exception.Message)" }
    if ($document.DocumentElement.LocalName -ne 'unattend' -or $document.DocumentElement.NamespaceURI -ne 'urn:schemas-microsoft-com:unattend') {
        Stop-Install -Code 10002 -Message "$Path is not a Windows answer file."
    }
    $passes = @($document.GetElementsByTagName('settings') | ForEach-Object { $_.GetAttribute('pass') })
    if (@($passes | Where-Object { @('specialize', 'oobeSystem') -contains $_ }).Count -eq 0) {
        Stop-Install -Code 10002 -Message "$Path has no specialize or oobeSystem passes, which are the ones applied when installing an image."
    }
    if ($passes -contains 'windowsPE') { Write-InstallLog -Level WARN -Message 'The windowsPE pass of the answer file is ignored: Windows Setup is not used here.' }
}

function Get-OfflineImageState {
    # Sysprep state of the applied image. Empty if it cannot be read.
    param([string]$WindowsLetter)
    $reg = Join-Path $env:SystemRoot 'System32\reg.exe'
    $hive = 'HKLM\WinInstallSoftware'
    if ((Invoke-Tool -FilePath $reg -ArgumentList 'load', $hive, "${WindowsLetter}:\Windows\System32\config\SOFTWARE").ExitCode -ne 0) { return '' }
    try {
        $result = Invoke-Tool -FilePath $reg -ArgumentList 'query', "$hive\Microsoft\Windows\CurrentVersion\Setup\State", '/v', 'ImageState'
        [regex]::Match(($result.Output -join ' '), 'IMAGE_STATE_\w+').Value
    } finally { [void](Invoke-Tool -FilePath $reg -ArgumentList 'unload', $hive) }
}

function Install-UnattendFile {
    param([string]$Path, [string]$WindowsLetter)
    $panther = "${WindowsLetter}:\Windows\Panther"
    [void][IO.Directory]::CreateDirectory($panther)
    # Panther\Unattend takes precedence: a file that came with the image would override the specified one.
    foreach ($name in 'Unattend.xml', 'Autounattend.xml') {
        $embedded = "$panther\Unattend\$name"
        if (-not [IO.File]::Exists($embedded)) { continue }
        [IO.File]::Copy($embedded, "$embedded.bak", $true)
        [IO.File]::Delete($embedded)
        Write-InstallLog -Level WARN -Message "The image came with its own $name. It was disabled (kept as $name.bak)."
    }
    [IO.File]::Copy($Path, "$panther\unattend.xml", $true)
    Write-InstallLog -Message "Answer file copied: $Path"

    $state = Get-OfflineImageState -WindowsLetter $WindowsLetter
    Write-InstallLog -Level DEBUG -Message "Image state: $state"
    switch -Regex ($state) {
        'COMPLETE$' { Write-InstallLog -Level WARN -Message 'The image was captured without Sysprep: Windows WILL IGNORE the answer file.' }
        'SPECIALIZE_RESEAL_TO_OOBE$' { Write-InstallLog -Level WARN -Message 'The image was captured with Sysprep without /generalize: the specialize pass of the answer file will not run.' }
        'TO_AUDIT$' { Write-InstallLog -Level WARN -Message 'The image boots into audit mode: the OOBE settings in the answer file will not apply yet.' }
    }
}

function Install-RecoveryImage {
    # Not critical: if it fails, Windows uses the WinRE copy on its own partition.
    param([string]$WindowsLetter, [string]$RecoveryLetter)
    try {
        $source = "${WindowsLetter}:\Windows\System32\Recovery\Winre.wim"
        if (-not [IO.File]::Exists($source)) { Write-InstallLog -Level WARN -Message 'The image does not include WinRE.'; return }
        $directory = "${RecoveryLetter}:\Recovery\WindowsRE"
        [void][IO.Directory]::CreateDirectory($directory)
        [IO.File]::Copy($source, "$directory\Winre.wim", $true)
        $result = Invoke-Tool -FilePath "${WindowsLetter}:\Windows\System32\reagentc.exe" -ArgumentList '/setreimage', '/path', $directory, '/target', "${WindowsLetter}:\Windows"
        if ($result.ExitCode -ne 0) { Write-InstallLog -Level WARN -Message "reagentc exited with code $($result.ExitCode)." }
    } catch { Write-InstallLog -Level WARN -Message "Recovery partition not configured: $($_.Exception.Message)" }
}

function Save-InstallLog {
    # Copies the logs to the media and, if the installation finished, to the new Windows.
    param([string]$MediaDirectory, [string]$WindowsLetter)
    $targets = @($MediaDirectory)
    if ($WindowsLetter) { $targets += "${WindowsLetter}:\Windows\Panther" }
    foreach ($target in @($targets | Where-Object { $_ })) {
        try {
            New-Item -Path $target -ItemType Directory -Force -WhatIf:$false -Confirm:$false | Out-Null
            foreach ($file in @($script:LogFile, (Join-Path $env:TEMP 'Win-Install-dism.log'))) {
                if (-not (Test-Path -LiteralPath $file)) { continue }
                $name = if ($file -eq $script:LogFile) { Split-Path -Path $file -Leaf } else { (Split-Path -Path $script:LogFile -Leaf) -replace '\.log$', '-dism.log' }
                Copy-Item -LiteralPath $file -Destination (Join-Path $target $name) -Force -WhatIf:$false -Confirm:$false
            }
        } catch { Write-Host "  Could not copy the log to ${target}: $($_.Exception.Message)" -ForegroundColor Yellow }
    }
}
#endregion

# When dot-sourced (tests), only the functions are loaded.
if ($MyInvocation.InvocationName -eq '.') { return }

#region Main
$mutex = $null
$ownsMutex = $false
$workDirectory = $null
$finishedLetter = ''
$relocated = $false
$restart = $false

try {
    $script:LogFile = Join-Path $env:TEMP ('Win-Install-{0}-{1:yyyyMMdd-HHmmss}.log' -f $env:COMPUTERNAME, (Get-Date))
    Write-InstallLog -Message "Running $PSCommandPath"

    # --- Configuration: command line > JSON > param() defaults ---
    if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'Win-Install.json' }
    elseif (-not (Test-Path -LiteralPath $ConfigPath)) { Stop-Install -Code 10002 -Message "$ConfigPath does not exist." }
    $settings = @{}
    if (Test-Path -LiteralPath $ConfigPath) {
        $excluded = @([Management.Automation.PSCmdlet]::CommonParameters) + @([Management.Automation.PSCmdlet]::OptionalCommonParameters) + @('ConfigPath', 'NewCredential', 'IgnorePrepared')
        $allowed = @($MyInvocation.MyCommand.Parameters.Keys | Where-Object { $excluded -notcontains $_ })
        $settings = Import-InstallConfig -Path $ConfigPath -AllowedName $allowed
        foreach ($name in @($settings.Keys)) {
            if ($PSBoundParameters.ContainsKey($name)) { continue }
            # The variable keeps the type and validations declared in param().
            try { Set-Variable -Name $name -Value $settings[$name] -WhatIf:$false -Confirm:$false }
            catch { Stop-Install -Code 10002 -Message "Invalid value for $name in the JSON file: $($_.Exception.Message)" }
        }
        Write-InstallLog -Message "Configuration: $ConfigPath"
    }

    if ($NewCredential) {
        $user = Read-Host 'User (DOMAIN\user or SERVER\user)'
        $secret = Read-Host 'Password' -AsSecureString
        if (-not $user) { Stop-Install -Code 10002 -Message 'The user name cannot be empty.' }
        Write-Host "`nCopy this text to ObfuscatedCredential in Win-Install.json:`n" -ForegroundColor Cyan
        ConvertTo-ObfuscatedCredential -Credential (New-Object Management.Automation.PSCredential($user, $secret)) -Key $ObfuscationKey
        Write-Host "`nThis is obfuscation, not encryption: anyone with the media can recover it. Use a read-only account.`n" -ForegroundColor Yellow
        return
    }

    # --- Environment ---
    if (-not (Test-Path -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\MiniNT')) {
        Stop-Install -Code 10001 -Message 'This script only works inside WinPE. Outside WinPE, use only -NewCredential.'
    }

    # --- Answers prepared from the previous Windows ---
    if (-not $IgnorePrepared) { $script:Prepared = Find-PreparedInstall }
    if ($script:Prepared) {
        Write-InstallLog -Level OK -Message "Prepared reinstallation found on $($script:Prepared.Letter): (made on $($script:Prepared.Created)). Its answers are used."
        foreach ($name in @($script:Prepared.Setting.Keys)) {
            if ($PSBoundParameters.ContainsKey($name)) { continue }
            try { Set-Variable -Name $name -Value $script:Prepared.Setting[$name] -WhatIf:$false -Confirm:$false }
            catch { Stop-Install -Code 10024 -Message "Invalid value for $name in the prepared reinstallation: $($_.Exception.Message)" }
        }
        foreach ($name in @($script:Prepared.ServerCredential.Keys)) { $script:ServerCredential[$name] = $script:Prepared.ServerCredential[$name] }
        Set-StagedDisk -Letter $script:Prepared.Letter
        if ($ImageUrl) { Import-PublicRoot -Certificate $script:Prepared.RootCertificate }
    }
    # Without valid answers, only a person in front of the menu can choose that disk.
    elseif ($DiskMode -eq 'Menu') { Set-StagedDisk }
    if (-not $script:Prepared -and -not $IgnorePrepared) { Write-PreparedProblem -ScriptDirectory $PSScriptRoot }

    if (-not $UnattendPath -and -not $PSBoundParameters.ContainsKey('UnattendPath') -and -not $settings.ContainsKey('UnattendPath')) {
        $UnattendPath = Get-DefaultUnattend -ScriptDirectory $PSScriptRoot
    }
    Write-InstallLog -Message $(if ($UnattendPath) { "Answer file: $UnattendPath" } else { 'No answer file: first boot will ask the usual questions.' })

    # --- The script is on a disk that can be formatted: continue from RAM ---
    $relocationDisk = if ($RelocateScript) { Get-RelocationDisk -ScriptDirectory $PSScriptRoot } else { -1 }
    if ($relocationDisk -ge 0) {
        Write-InstallLog -Level WARN -Message "The script is on disk $relocationDisk. Copying it to RAM so that disk can be used.$(if (-not (Get-JsonValue -Object $script:Prepared -Name 'Image')) { ' An image stored on it will not be used.' })"
        $copy = Copy-ScriptToMemory -ScriptFile $PSCommandPath -ConfigFile $ConfigPath -AnswerPath $UnattendPath -Destination (Join-Path $env:TEMP 'Win-Install.run') -SkipFirstBoot:([bool](Get-JsonValue -Object $script:Prepared -Name 'Image'))
        $arguments = @{}
        foreach ($name in $PSBoundParameters.Keys) { $arguments[$name] = $PSBoundParameters[$name] }
        foreach ($name in $copy.Parameter.Keys) { $arguments[$name] = $copy.Parameter[$name] }
        if (-not $script:Prepared) { $arguments['IgnorePrepared'] = $true }   # Already explained and decided here
        $env:WINPE_MEDIA = Split-Path -Path $copy.Script -Parent
        Set-Location -LiteralPath $env:WINPE_MEDIA
        [Environment]::CurrentDirectory = $env:WINPE_MEDIA
        $relocated = $true
        & $copy.Script @arguments
        exit $LASTEXITCODE
    }

    # Set-Location does not change the process directory. If it stays on the disk being formatted, DISM fails when returning to it.
    [Environment]::CurrentDirectory = $env:TEMP

    $mutex = New-Object Threading.Mutex($false, 'Global\Win-Install')
    try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { Stop-Install -Code 10003 -Message 'Another instance is already running.' }
    foreach ($command in 'Get-Disk', 'Get-Partition', 'Get-PhysicalDisk', 'Get-WindowsImage') {
        if (-not (Get-Command -Name $command -ErrorAction SilentlyContinue)) { Stop-Install -Code 10001 -Message "This WinPE does not include $command. Build it with WinPE-StorageWMI and WinPE-DismCmdlets." }
    }
    $active = @(Get-ActiveSource)
    if ($active -contains 'Url' -and -not (Get-Command -Name $script:CurlExe -ErrorAction SilentlyContinue)) { Stop-Install -Code 10001 -Message 'This WinPE does not include curl.exe.' }
    if ($active.Count -eq 0) { Stop-Install -Code 10002 -Message 'No image was specified (ImagePath, ImageUrl, or ImageSmbPath, listed in ImageSourceOrder).' }
    if ($DiskMode -ne 'Menu' -and $active -contains 'Url' -and $ImageIndex -eq 0 -and -not $ImageName) {
        # The editions in a URL image are known only after downloading it, when the disk is already prepared.
        Stop-Install -Code 10002 -Message 'In unattended mode with ImageUrl, ImageIndex or ImageName is required.'
    }
    Assert-SecureSetting -Source $active
    if ($ObfuscatedCredential) { $script:Credential = ConvertFrom-ObfuscatedCredential -Text $ObfuscatedCredential -Key $ObfuscationKey }
    $ProgressPreference = 'SilentlyContinue'
    if ($SignatureMode -ne 'Off') {
        $script:TrustedKey = @(Import-TrustedKey -ScriptDirectory $PSScriptRoot)
        if ($SignatureMode -eq 'Required' -and $script:TrustedKey.Count -eq 0) { Stop-Install -Code 10002 -Message "SignatureMode is Required but there is no public key ($PublicKeyFilter) next to the script." }
    }

    # --- Media and disks: the most important part first ---
    $media = Get-InstallMedia -ScriptDirectory $PSScriptRoot
    Write-InstallLog -Level DEBUG -Message "Script in $PSScriptRoot. WINPE_MEDIA=$($env:WINPE_MEDIA). Media: identified=$($media.Identified); drives=$($media.Letter -join ','); disks=$($media.DiskNumber -join ',')"
    if (-not $media.Identified) { Write-InstallLog -Level WARN -Message 'Installation media not found. Continuing: the image can come from a URL or SMB. No disk that could be the media will be used.' }
    $certificates = @(Import-ServerCertificate -ScriptDirectory $PSScriptRoot -MediaLetter $media.Letter)
    if ($active -contains 'Url') { Assert-CurlVersion }
    if ($active -contains 'Smb' -and $SmbTransport -eq 'Quic') { Add-TrustedCertificate -Certificate $certificates }
    $firmware = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control' -Name PEFirmwareType -ErrorAction SilentlyContinue
    if (-not $firmware -or [int]$firmware.PEFirmwareType -ne 2) { Stop-Install -Code 10001 -Message 'WinPE did not boot in UEFI mode. Disable legacy boot (CSM) and boot again.' }
    $inventory = @(Get-DiskInventory -Media $media)
    Show-DiskList -Inventory $inventory
    foreach ($disk in $inventory) { Write-InstallLog -Level DEBUG -Message "Disk $($disk.Number): $($disk.Fingerprint) | $($disk.BusType) | SSD=$($disk.IsSsd) | $($disk.Reason)" }
    Assert-TargetAvailable -Inventory $inventory
    if ($DiskMode -eq 'Menu') {
        foreach ($disk in @($inventory | Where-Object { -not $_.Reason })) {
            $hours = Get-HoursSinceInstall -Partition @(Get-PartitionInfo -Number $disk.Number)
            if ($null -ne $hours) { Write-InstallLog -Level WARN -Message ('Windows was installed on disk {0} only {1:N1} h ago, and WinPE started again. To start that Windows, close this window, remove the media (USB or ISO), and restart.' -f $disk.Number, $hours) }
        }
    }

    $unattendFile = $null
    if ($UnattendPath) {
        $unattendFile = @(Get-UnattendCandidate -Path $UnattendPath -ScriptDirectory $PSScriptRoot -MediaLetter $media.Letter |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) | Select-Object -First 1
        if ($unattendFile) {
            Assert-UnattendFile -Path $unattendFile
            # Copy in RAM, in case the media is removed while the image downloads.
            $copy = Join-Path $env:TEMP 'Win-Install-unattend.xml'
            if ($unattendFile -ne $copy) {
                if ([IO.File]::Exists($copy)) { Clear-ReadOnly -Path $copy }
                [IO.File]::Copy($unattendFile, $copy, $true)
                Clear-ReadOnly -Path $copy
            }
            $unattendFile = $copy
        }
        elseif ($UnattendPath -notmatch '^[\\/]' -or $media.Letter.Count -gt 0) { Stop-Install -Code 10002 -Message "Answer file not found: $UnattendPath" }
        else { Write-InstallLog -Level WARN -Message 'Without the media there is no answer file: first boot will ask the usual questions.' }
    }

    # --- Image, name, domain, and plan: no changes yet (except what the user does in the manual menu) ---
    $sources = @(Resolve-ImageSource -Media $media)
    # Start-WinReinstall.ps1 leaves the first boot files next to the image that it prepared.
    $firstBoot = Resolve-FirstBoot -AnswerFile $unattendFile -Directory $(if ($sources[0].Type -eq 'Disk') { $sources[0].Location.Substring(0, $sources[0].Location.LastIndexOf('\')) + '\FirstBoot' } else { $PSScriptRoot })
    $required = Get-RequiredSpace -Source $sources
    $newName = Resolve-ComputerName -AnswerFile $unattendFile
    $domain = Resolve-DomainJoin -Media $media -AnswerFile $unattendFile -Name $newName
    if ($domain) { Assert-DomainEdition -Source $sources }
    $windowsWifi = @(Get-WindowsWifiProfile -Media $media -AnswerFile $unattendFile)   # Now that WinPE has already used its network, if it needed one
    if ($newName) { Set-UnattendComputerName -Path $unattendFile -Name $newName }
    $plan = if ($DiskMode -eq 'Menu') { Show-InstallMenu -Inventory $inventory } else { Get-UnattendedPlan -Inventory $inventory }
    Assert-PlanFeasible -Plan $plan -RequiredBytes $required

    $what = switch ($plan.Action) {
        'Format' { 'ERASE THE ENTIRE DISK' }
        'Partition' { "FORMAT partition $($plan.Partition.Number)" }
        'WindowsOld' { "move $($plan.Partition.Letter):\Windows to Windows.old" }
    }
    $summary = '{0}, SSD reserve {1:N0} GB, and install from {2}' -f $what, ($plan.ReserveMB / 1024), $sources[0].Type
    $targetText = 'disk {0}: {1} ({2:N0} GB)' -f $plan.Disk.Number, $plan.Disk.Name, ($plan.Disk.Size / 1GB)
    $identityText = 'Computer name: {0}. Domain: {1}' -f $(if ($newName) { $newName } else { 'the one in the answer file, or random' }), $(if ($domain) { $domain.Domain } else { 'none' })
    $identityText += '. First boot script: {0}. Wi-Fi networks: {1}' -f $(if ($firstBoot) { $FirstBootScript } else { 'none' }), $windowsWifi.Count
    if ($SsdOverprovision -and -not $plan.ReserveMB -and $plan.Action -ne 'Partition') { Write-InstallLog -Message 'No SSD reserve is left: the disk is not an SSD, or the existing partitioning is kept.' }
    if (-not $PSCmdlet.ShouldProcess($targetText, $summary)) { Write-InstallLog -Message "Simulation: $targetText -> $summary. $identityText"; exit 0 }   # Not "return": the copy in RAM would give the code of the last tool
    Write-InstallLog -Message "Target: $targetText"
    Write-InstallLog -Message "Action: $summary"
    Write-InstallLog -Message $identityText
    $confirmed = $DiskMode -eq 'Menu' -or (Wait-Countdown -Seconds $CountdownSec)
    # The prepared answers are valid only once, also if the installation is canceled here.
    if ($script:Prepared) { Remove-ProtectedFile -Directory (Get-PreparedDirectory -Letter $script:Prepared.Letter) -Name 'install' }
    if (-not $confirmed) {
        $image = Get-JsonValue -Object $script:Prepared -Name 'Image'
        Stop-Install -Code 10018 -Message "Canceled by the user. No disk was modified.$(if ($image) { ' To delete the image that was left on the disk, start Windows and run Start-WinReinstall.ps1 -Cancel.' })"
    }

    # --- The disk is modified from here on ---
    $target = Initialize-Target -Plan $plan
    $workDirectory = "$($target.Windows):\Win-Install.tmp"
    [void][IO.Directory]::CreateDirectory("$workDirectory\scratch")

    $image = Get-SourceImage -Source $sources -Directory $workDirectory

    $free = [long](Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$($target.Windows):'").FreeSpace
    if ($free -lt $image.Detail.ExpandedSize + $script:FirstBootSize + $FreeSpaceMarginGB * 1GB) { Stop-Install -Code 10016 -Message ('{0:N1} GB are left and the image takes {1:N1} GB.' -f ($free / 1GB), ($image.Detail.ExpandedSize / 1GB)) }

    Write-InstallLog -Message "Applying $($image.Detail.Name) $($image.Detail.Version) (index $($image.Detail.Index))"
    Install-WindowsImage -ImageFile $image.Path -Index $image.Detail.Index -Letter $target.Windows -ScratchDirectory "$workDirectory\scratch"
    if ($unattendFile) { Install-UnattendFile -Path $unattendFile -WindowsLetter $target.Windows }
    if ($domain) { Install-DomainJoin -Join $domain -Name $newName -EditionId $image.Detail.EditionId -WindowsLetter $target.Windows }
    if ($windowsWifi.Count -gt 0) { Install-WindowsWifi -WifiProfile $windowsWifi -WindowsLetter $target.Windows }
    if ($firstBoot) { Install-FirstBoot -FirstBoot $firstBoot -WindowsLetter $target.Windows }
    Write-InstallLog -Message 'Configuring boot'
    Install-BootFile -WindowsLetter $target.Windows -SystemLetter $target.System
    $script:OldState = $null   # New Windows ready: no longer undone
    $finishedLetter = $target.Windows
    if ($script:Prepared) { Remove-PreparedBoot -Letter $target.Windows -SystemLetter $target.System }
    if (Get-JsonValue -Object $plan -Name 'ImagePartition') { $target.Recovery = [string](Complete-Target -Plan $plan -WindowsLetter $target.Windows) }
    if ($target.Recovery) { Install-RecoveryImage -WindowsLetter $target.Windows -RecoveryLetter $target.Recovery }
    [void][IO.Directory]::CreateDirectory("$($target.Windows):\Windows\Panther")
    [IO.File]::WriteAllText("$($target.Windows):\Windows\Panther\Win-Install.done", (Get-Date -Format 's'))
    Write-InstallLog -Level OK -Message 'Windows installed.'
    $restart = $AutoRestart
} catch {
    if ($script:ExitCode -eq 0) { $script:ExitCode = 10000 }
    Write-InstallLog -Level ERROR -Message "$($_.Exception.Message) (code $($script:ExitCode))"
    Write-InstallLog -Level DEBUG -Message $_.ScriptStackTrace
    Restore-WindowsFromOld
} finally {
    if ($workDirectory -and [IO.Directory]::Exists($workDirectory)) {
        try { [IO.Directory]::Delete($workDirectory, $true) } catch { Write-InstallLog -Level WARN -Message "Could not delete $workDirectory" }
    }
    if ($script:SmbShare.Count -gt 0) { Disconnect-ImageShare -Name $script:SmbShare }
    if ($script:CertificateFile) { Remove-Item -LiteralPath $script:CertificateFile -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
    if (-not $NewCredential -and -not $relocated) {   # After relocation, the copy saves the logs
        if (-not $LogPath) { $LogPath = Join-Path $PSScriptRoot 'logs' }
        Save-InstallLog -MediaDirectory $LogPath -WindowsLetter $finishedLetter
    }
    if ($script:LogFile) { Remove-Item -LiteralPath $script:LogFile -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
# Outside try/finally: by now the logs are saved and the temporary files are deleted.
if ($restart) {
    Write-Host "The computer will restart in $RestartDelaySec seconds..." -ForegroundColor Green
    Start-Sleep -Seconds $RestartDelaySec
    Restart-Computer -Force
}
exit $script:ExitCode
#endregion
