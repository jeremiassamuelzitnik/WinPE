#Requires -Version 5.1
<#
.SYNOPSIS
    Prepares the reinstallation of this computer from the Windows that is running: asks and checks everything now, and restarts into WinPE,
    where Win-Install.ps1 installs without questions.

.DESCRIPTION
    Run it as administrator in the Windows that will be replaced, from the "scripts" folder (USB drive, network share, or local folder).
    It uses the functions and the settings (Win-Install.json) of Win-Install.ps1, which must be in the same folder.

    1. Checks the computer: administrator, UEFI, x64, GPT disk, power supply. The target is always the disk of this Windows; no other disk is touched.
    2. Finds the WinPE made with New-CustomWinPE.ps1: on the connected media, or next to the scripts as an ISO (it is mounted and dismounted
       automatically), an extracted ISO, or boot.wim. If it is not there, asks for its path.
    3. Finds the image, asks for the accounts of the servers, checks the signature, and asks for the edition.
       With a web server, the editions are read without downloading the image. If the server does not support partial downloads, warns
       and asks for the index of the edition, which cannot be checked until the image is downloaded.
    4. Asks what to do with the disk, for the computer name (shows the serial number), and for the domain and its account, which it checks.
    5. Shows the summary and asks for confirmation. Up to this point, nothing has changed.
    6. Copies WinPE and the scripts to the disk, saves the answers encrypted, suspends BitLocker, and sets WinPE for the next boot only.

    The answers are kept in \Win-Install.prepared, which only SYSTEM and administrators can open. They are encrypted with a random key combined with
    the identifiers of this computer, are valid for PreparedMaxAgeHours (24), and are deleted when they are used, just before the disk is modified.
    If anything does not match in WinPE, the installation stops without modifying the disk.

    Requirements: Windows 10/11 x64 with UEFI, Windows PowerShell 5.1, and a WinPE built with New-CustomWinPE.ps1.
    Version     : 1.0.0 (2026-12-26)
    Author      : <fill in>

    Exit codes: the same as Win-Install.ps1. The most common here:
        0      Success, or simulation
        10001  Invalid environment (not administrator, not UEFI, or it is WinPE)
        10004  The restart into WinPE could not be prepared
        10005  The disk of this Windows cannot be the target
        10008  No image available
        10018  Canceled by the user
        10023  The domain settings cannot be used

.EXAMPLE
    .\Start-WinReinstall.ps1
    Asks and checks everything, and restarts into WinPE after a confirmation.

.EXAMPLE
    .\Start-WinReinstall.ps1 -WhatIf
    Asks and checks everything and shows the summary, without changing anything.

.EXAMPLE
    .\Start-WinReinstall.ps1 -BootImagePath D:\ISO\WinPE-Custom.iso
    Takes WinPE from that ISO. It can also be an extracted ISO or a boot.wim, for example \\server\winpe\boot.wim.

.EXAMPLE
    .\Start-WinReinstall.ps1 -NoLocalBoot
    Only prepares the answers. The technician then boots WinPE from USB, ISO, or PXE.

.EXAMPLE
    .\Start-WinReinstall.ps1 -Cancel
    Undoes a preparation: deletes the answers and the copy of WinPE, removes the boot entry, and resumes BitLocker.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    # WinPE made with New-CustomWinPE.ps1: ISO, folder of an extracted ISO, or boot.wim. Empty = it is looked for on the connected media and
    # next to the scripts (this folder, the one above, and Builder). If it is not found, it is requested.
    [string]$BootImagePath = '',

    # Does not copy WinPE or change the boot: the technician boots it by other means.
    [switch]$NoLocalBoot,

    # Leaves everything ready, but does not restart.
    [switch]$NoRestart,

    # Undoes a preparation.
    [switch]$Cancel,

    # Seconds to cancel the restart with any key.
    [ValidateRange(0, 300)]
    [int]$RestartCountdownSec = 15,

    # Startups of this Windows after which BitLocker protection resumes by itself, in case WinPE does not install.
    [ValidateRange(1, 15)]
    [int]$BitLockerRebootCount = 2,

    # Empty = Win-Install.json next to the script.
    [string]$ConfigPath = '',

    # Folder for the logs. Empty = logs subfolder next to the script.
    [string]$LogPath = ''
)

# Win-Install.ps1 has parameters with the same names, and loading it replaces the values.
$request = @{ ConfigPath = $ConfigPath; LogPath = $LogPath; WhatIf = [bool]$WhatIfPreference; Cmdlet = $PSCmdlet }
$engine = Join-Path $PSScriptRoot 'Win-Install.ps1'
if (-not (Test-Path -LiteralPath $engine)) { throw "Win-Install.ps1 must be in the same folder: $PSScriptRoot" }
. $engine
$ConfigPath = $request.ConfigPath
$LogPath = $request.LogPath
$script:Preparing = $true
$script:MountedIso = @()   # ISO files mounted by this script, to dismount them at the end
$script:RangeProblem = ''  # Why the last partial download did not work

#region Checks
function Test-Administrator {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($identity)).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-FirmwareType {
    # 1 = BIOS, 2 = UEFI.
    $control = Get-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control' -ErrorAction SilentlyContinue
    if ($control -and $control.PSObject.Properties['PEFirmwareType']) { return [int]$control.PEFirmwareType }
    if ($env:firmware_type -eq 'UEFI') { 2 } else { 1 }
}

function Assert-ReinstallEnvironment {
    if (Test-Path -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\MiniNT') { Stop-Install -Code 10001 -Message 'This is WinPE. Run Win-Install.ps1 here.' }
    if (-not [Environment]::Is64BitProcess -or $env:PROCESSOR_ARCHITECTURE -ne 'AMD64') { Stop-Install -Code 10001 -Message 'Run it in 64-bit PowerShell, on an x64 computer.' }
    if (-not (Test-Administrator)) { Stop-Install -Code 10001 -Message 'Run it as administrator.' }
    if ((Get-FirmwareType) -ne 2) { Stop-Install -Code 10001 -Message 'This Windows did not boot in UEFI mode. Change the firmware to UEFI and use WinPE from a USB drive.' }
    foreach ($command in 'Get-Disk', 'Get-Partition', 'Get-WindowsImage') {
        if (-not (Get-Command -Name $command -ErrorAction SilentlyContinue)) { Stop-Install -Code 10001 -Message "This Windows does not include $command." }
    }
}

function Confirm-PowerSupply {
    # A computer that turns off while it is being installed is left without Windows. BatteryStatus 1 = running on battery.
    while (@(Get-CimInstance -ClassName Win32_Battery -ErrorAction SilentlyContinue | Where-Object { [int]$_.BatteryStatus -eq 1 }).Count -gt 0) {
        Write-InstallLog -Level WARN -Message 'The computer is running on battery. Connect the power supply.'
        $answer = Read-Choice -Prompt '  1 = check again, 2 = continue on battery, 0 = cancel' -Valid '0', '1', '2'
        if ($answer -eq '0') { Stop-Install -Code 10018 -Message 'Canceled by the user.' }
        if ($answer -eq '2') { break }
    }
}

function Get-CurrentTarget {
    # Disk and partition of this Windows, with the identifiers that WinPE will use to recognize them.
    $letter = ([string]$env:SystemDrive).TrimEnd(':')
    $drive = Resolve-DriveLetter -Letter $letter
    if ($drive.Kind -ne 'Disk') { Stop-Install -Code 10005 -Message "The disk of ${letter}: cannot be identified." }
    $raw = Get-Disk -Number $drive.Number
    $none = New-Object psobject -Property @{ DiskNumber = @(); Letter = @(); Identified = $true; UnknownSize = @(); ScriptPath = '' }
    $disk = Get-DiskInventory -Media $none | Where-Object { $_.Number -eq $drive.Number }
    if ($disk.Reason) { Stop-Install -Code 10005 -Message "Disk $($disk.Number), where this Windows is, cannot be the target: $($disk.Reason)." }
    if ([string]$raw.PartitionStyle -ne 'GPT' -or -not $raw.Guid) { Stop-Install -Code 10005 -Message "Disk $($disk.Number) is not GPT." }
    $twin = @(Get-Disk | Where-Object { [string]$_.Guid -eq [string]$raw.Guid -and [long]$_.Size -eq [long]$raw.Size })
    if ($twin.Count -ne 1) { Stop-Install -Code 10005 -Message 'Another connected disk is a clone of the one of this Windows. Disconnect it: WinPE could not tell them apart.' }
    $partition = Get-Partition -DriveLetter $letter
    New-Object psobject -Property @{
        Letter = $letter; Disk = $disk; Partition = (Get-PartitionInfo -Number $disk.Number | Where-Object { $_.Letter -eq $letter })
        Guid = [string]$raw.Guid; Size = [long]$raw.Size; PartitionGuid = [string]$partition.Guid
        Letters = @(Get-Partition -DiskNumber $disk.Number | ForEach-Object { ([string]$_.DriveLetter).Trim([char]0, ' ') } | Where-Object { $_ })
    }
}

function Get-ReinstallMedia {
    # Drives where the image is looked for. Those of the target disk do not count, because WinPE will not use an image stored there,
    # nor do mounted ISO files, which will not be there after the restart. BootLetter: drives where WinPE is looked for, with all of them.
    param([psobject]$Target)
    $media = Get-InstallMedia -ScriptDirectory $PSScriptRoot
    New-Object psobject -Property @{
        DiskNumber = @($media.DiskNumber | Where-Object { $_ -ne $Target.Disk.Number })
        Letter = @($media.Letter | Where-Object { $Target.Letters -notcontains $_ -and -not (Test-MountedImage -Letter $_) })
        BootLetter = @($media.Letter); Identified = $true; UnknownSize = @(); ScriptPath = $media.ScriptPath
    }
}

function Test-MountedImage {
    # $true if the drive is an ISO file mounted in Windows, and not a real CD.
    param([string]$Letter)
    if ((Resolve-DriveLetter -Letter $Letter).Kind -ne 'Optical') { return $false }
    try { [bool](Get-Volume -DriveLetter $Letter | Get-DiskImage).ImagePath } catch { $false }
}

function Test-BootImage {
    # $true if it was made with New-CustomWinPE.ps1. The boot.wim of a Windows USB drive would start Windows Setup instead.
    param([string]$Path)
    if (-not (Test-WimHeader -Path $Path)) { return $false }
    $dism = Join-Path $env:SystemRoot 'System32\dism.exe'
    [bool](& $dism /English /List-Image "/ImageFile:$Path" /Index:1 | Select-String -SimpleMatch '\System32\WinPEBoot.json' -Quiet)
}

function Mount-BootIso {
    # Mounts an ISO and returns its drive letter. Empty if it cannot be mounted. If it was already mounted, it is used and left as it was.
    param([string]$Path)
    try {
        $image = Get-DiskImage -ImagePath $Path
        if (-not $image.Attached) {
            # Also in a simulation: it is read-only and is dismounted at the end.
            Mount-DiskImage -ImagePath $Path -Access ReadOnly -WhatIf:$false -Confirm:$false | Out-Null
            $script:MountedIso += $Path
        }
        for ($attempt = 0; $attempt -lt 10; $attempt++) {
            if ($attempt) { Start-Sleep -Seconds 1 }
            $letter = [string](Get-DiskImage -ImagePath $Path | Get-Volume | Select-Object -First 1).DriveLetter
            $letter = $letter.Trim([char]0, ' ')
            if ($letter) { return $letter }
        }
        Write-InstallLog -Level WARN -Message "$Path was mounted, but Windows did not give it a drive letter."
    } catch { Write-InstallLog -Level WARN -Message "$Path could not be mounted: $($_.Exception.Message)" }
    ''
}

function Dismount-BootIso {
    # Only what this script mounted.
    foreach ($path in $script:MountedIso) {
        try { Dismount-DiskImage -ImagePath $path -WhatIf:$false -Confirm:$false | Out-Null }
        catch { Write-InstallLog -Level WARN -Message "$path could not be dismounted: $($_.Exception.Message)" }
    }
    $script:MountedIso = @()
}

function Resolve-BootImage {
    # boot.wim inside an ISO, an extracted ISO, or itself. Empty if there is none or it was not made with New-CustomWinPE.ps1.
    param([string]$Path)
    if ([IO.File]::Exists($Path) -and $Path -match '\.iso$') {
        Write-InstallLog -Message "Mounting $Path"
        $letter = Mount-BootIso -Path $Path
        if (-not $letter) { return '' }
        $files = @("${letter}:\sources\boot.wim")
    }
    elseif ([IO.Directory]::Exists($Path)) { $files = @((Join-Path (Join-Path $Path 'sources') 'boot.wim'), (Join-Path $Path 'boot.wim')) }
    else { $files = @($Path) }
    foreach ($file in $files) {
        if (-not [IO.File]::Exists($file)) { continue }
        if (Test-BootImage -Path $file) { return $file }
        Write-InstallLog -Level WARN -Message "$Path is not a WinPE made with New-CustomWinPE.ps1: it is not used."
        return ''
    }
    ''
}

function Get-BootImageCandidate {
    # Places where WinPE is looked for, in order. ISO files go last, because they have to be mounted; those named *WinPE* go first among them.
    param([string[]]$Letter, [string]$ScriptDirectory)
    $Letter | Where-Object { $_ } | ForEach-Object { "${_}:\" }
    $parent = Split-Path -Path $ScriptDirectory -Parent
    $folders = @($ScriptDirectory)
    if ($parent) {
        $folders += $parent
        $root = Split-Path -Path $parent -Parent
        if ($root) { $folders += Join-Path $root 'Builder' }   # Where New-CustomWinPE.ps1 leaves the ISO in the package
    }
    $folders = @($folders | Where-Object { [IO.Directory]::Exists($_) })
    $folders
    foreach ($folder in $folders) {
        Get-ChildItem -LiteralPath $folder -Directory -ErrorAction SilentlyContinue | Sort-Object -Property Name |
            Where-Object { [IO.File]::Exists((Join-Path (Join-Path $_.FullName 'sources') 'boot.wim')) } | ForEach-Object { $_.FullName }
    }
    $isos = @($folders | ForEach-Object { Get-ChildItem -LiteralPath $_ -Filter '*.iso' -File -ErrorAction SilentlyContinue | Sort-Object -Property Name })
    @($isos | Where-Object { $_.Name -like '*winpe*' }) + @($isos | Where-Object { $_.Name -notlike '*winpe*' }) | ForEach-Object { $_.FullName }
}

function Find-BootImage {
    # First usable WinPE: BootImagePath, the connected media, and next to the scripts. If there is none, asks for its path.
    param([psobject]$Media, [string]$Wanted)
    if ($Wanted) {
        $file = Resolve-BootImage -Path $Wanted
        if ($file) { return $file }
        Write-InstallLog -Level WARN -Message "BootImagePath does not have a usable WinPE: $Wanted"
    } else {
        foreach ($path in @(Get-BootImageCandidate -Letter $Media.BootLetter -ScriptDirectory $PSScriptRoot | Select-Object -Unique)) {
            $file = Resolve-BootImage -Path $path
            if ($file) { return $file }
        }
        Write-InstallLog -Level WARN -Message 'WinPE was not found on the connected media or next to the scripts.'
    }
    while ($true) {
        $answer = ([string](Read-Host '  Path of the WinPE made with New-CustomWinPE.ps1: ISO, extracted folder, or boot.wim (Enter = cancel)')).Trim().Trim('"')
        if (-not $answer) { Stop-Install -Code 10004 -Message 'Without WinPE the restart cannot be prepared. Nothing was changed. To boot WinPE by other means, use -NoLocalBoot.' }
        $file = Resolve-BootImage -Path $answer
        if ($file) { return $file }
        Write-Host '  There is no usable WinPE there.' -ForegroundColor Yellow
    }
}
#endregion

#region Image on a web server
function Get-UrlRange {
    # Part of a remote file. Nothing if the server does not send exactly that part; RangeProblem says why.
    param([string]$Url, [long]$Offset, [int]$Length)
    $script:RangeProblem = ''
    $sample = Join-Path $env:TEMP ('r-{0}.bin' -f [Guid]::NewGuid().ToString('N'))
    $header = "$sample.txt"
    try {
        $result = Invoke-Curl -Url $Url -SampleFile $sample -HeaderFile $header -SampleByte $Length -Option @(
            'silent', 'no-buffer', 'limit-rate = 1M', "range = $Offset-$($Offset + $Length - 1)", "max-time = $ImageCheckTimeoutSec",
            "output = `"$($sample -replace '\\', '/')`"", "dump-header = `"$($header -replace '\\', '/')`"")
        $status = Get-HttpStatus -HeaderFile $header
        $size = if ([IO.File]::Exists($sample)) { [long](New-Object IO.FileInfo($sample)).Length } else { [long]0 }
        if ($status -eq 200) { $script:RangeProblem = 'the web server does not support partial downloads (it answered 200 instead of 206)' }
        elseif ($result.ExitCode -ne 0) { $script:RangeProblem = "curl exited with code $($result.ExitCode) (HTTP status $status)" }
        elseif ($status -ne 206) { $script:RangeProblem = "the web server answered with HTTP status $status instead of 206" }
        elseif ($size -ne $Length) { $script:RangeProblem = "the web server sent $size bytes instead of $Length" }
        if ($script:RangeProblem) { return }
        , [IO.File]::ReadAllBytes($sample)
    } finally { Remove-Item -LiteralPath $sample, $header -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

function ConvertFrom-WimXml {
    # Editions described inside a WIM or ESD, with the same names that Get-WindowsImage uses.
    param([string]$Text)
    $document = New-Object Xml.XmlDocument
    $document.LoadXml($Text.Trim([char]0xFEFF, [char]0))
    foreach ($image in $document.SelectNodes('/WIM/IMAGE')) {
        $read = { param($Path) $node = $image.SelectSingleNode($Path); if ($node) { $node.InnerText } else { '' } }
        New-Object psobject -Property @{
            ImageIndex = [int]$image.GetAttribute('INDEX'); ImageName = (& $read 'NAME'); ExpandedSize = [long]('0' + (& $read 'TOTALBYTES'))
            EditionId = (& $read 'WINDOWS/EDITIONID'); Architecture = (& $read 'WINDOWS/ARCH'); InstallationType = (& $read 'WINDOWS/INSTALLATIONTYPE')
        }
    }
}

function Get-UrlImageEdition {
    # The header of a WIM or ESD (208 bytes) says where the list of editions is: only those two parts are downloaded.
    param([string]$Url)
    $header = Get-UrlRange -Url $Url -Offset 0 -Length 208
    if (-not $header) { return }
    $length = [BitConverter]::ToInt64($header, 72) -band 0xFFFFFFFFFFFFFF   # 7 bytes of size and 1 of flags
    $offset = [BitConverter]::ToInt64($header, 80)
    if ($length -le 0 -or $length -gt 20MB -or $offset -le 0) { $script:RangeProblem = 'the header of the image does not say where the list is'; return }
    $bytes = Get-UrlRange -Url $Url -Offset $offset -Length ([int]$length)
    if (-not $bytes) { return }
    try { ConvertFrom-WimXml -Text ([Text.Encoding]::Unicode.GetString($bytes)) }
    catch { $script:RangeProblem = "the list inside the image cannot be read: $($_.Exception.Message)" }
}

function Select-UnlistedImage {
    # Edition of a web image whose list cannot be read. A wrong answer is not detected until the image is downloaded, with the disk already prepared.
    param([psobject]$Source)
    Write-InstallLog -Level WARN -Message "The editions of $(Get-SafeUrl -Url $Source.Location) cannot be listed: $($script:RangeProblem)."
    if ($ImageIndex -gt 0 -or $ImageName) {
        Write-InstallLog -Level WARN -Message "$(if ($ImageIndex -gt 0) { "Index $ImageIndex" } else { "'$ImageName'" }) of Win-Install.json is used without checking it. If the image does not have it, the installation stops after preparing the disk."
        return
    }
    if ($script:ChosenName) { Write-InstallLog -Level WARN -Message "'$($script:ChosenName)', chosen in another source, will be looked for after downloading it."; return }
    Write-InstallLog -Level WARN -Message 'Type the index of the edition. It CANNOT BE CHECKED now: if the image does not have it, the installation stops after preparing the disk.'
    Write-Host '  To see the indexes, on the computer that has the image:  Get-WindowsImage -ImagePath install.wim'
    while ($true) {
        $answer = ([string](Read-Host '  Index (Enter = cancel)')).Trim()
        if (-not $answer) { Stop-Install -Code 10018 -Message 'Canceled by the user. Nothing was changed.' }
        if ($answer -match '^[1-9]\d{0,2}$') { break }
        Write-Host '  Type a number, for example 6.' -ForegroundColor Yellow
    }
    Write-InstallLog -Message "Index $answer, not checked."
    # Without a name or a size: the space is estimated as in Get-RequiredSpace.
    $Source.Detail = New-Object psobject -Property @{ Index = [int]$answer; Name = ''; Version = ''; ExpandedSize = [long][Math]::Max(20GB, 2 * $Source.Size); EditionId = '' }
}

function Select-UrlImage {
    # Edition of a web image. It must be right now: in WinPE it is not known until the disk has been erased.
    param([psobject]$Source)
    $images = @(Get-UrlImageEdition -Url $Source.Location)
    if ($images.Count -eq 0) {
        if (-not $script:RangeProblem) { $script:RangeProblem = 'the list is empty' }
        Select-UnlistedImage -Source $Source
        return
    }
    $index = Select-ImageIndex -Image $images
    $image = $images | Where-Object { $_.ImageIndex -eq $index }
    if ($image.InstallationType -eq 'WindowsPE' -or $image.Architecture -ne '9') { Stop-Install -Code 10010 -Message "Index $index is not a 64-bit (x64) Windows edition." }
    $Source.Detail = New-Object psobject -Property @{ Index = $index; Name = $image.ImageName; Version = ''; ExpandedSize = $image.ExpandedSize; EditionId = $image.EditionId }
}
#endregion

#region Questions
function Read-ReinstallPlan {
    # What to do with the disk. Partitions cannot be changed from the Windows that is using them: for that, use the menu in WinPE.
    param([psobject]$Target, [long]$RequiredBytes)
    $reserve = [bool]$SsdOverprovision
    while ($true) {
        Show-PartitionList -Disk $Target.Disk
        Write-Host "`n  WHAT DO YOU WANT TO DO?" -ForegroundColor Cyan
        Write-Host '    1. Erase the ENTIRE disk and install'
        Write-Host '    2. Keep the data: move this Windows to Windows.old and install'
        if ($Target.Disk.IsSsd) { Write-Host ('    R. Keep {0}% free for the SSD when erasing: {1}' -f $OverprovisionPercent, $(if ($reserve) { 'YES' } else { 'NO' })) }
        Write-Host '    C. Cancel'
        $answer = Read-Choice -Prompt '  Option' -Valid (@('1', '2', 'C') + @(if ($Target.Disk.IsSsd) { 'R' }))
        if ($answer -eq 'C') { Stop-Install -Code 10018 -Message 'Canceled by the user. Nothing was changed.' }
        if ($answer -eq 'R') { $reserve = -not $reserve; continue }
        $plan = if ($answer -eq '1') { New-Object psobject -Property @{ Action = 'Format'; Disk = $Target.Disk; Partition = $null; ReserveMB = (Get-ReserveMB -Disk $Target.Disk -Enabled $reserve); Reserve = $reserve } }
        else { New-Object psobject -Property @{ Action = 'WindowsOld'; Disk = $Target.Disk; Partition = $Target.Partition; ReserveMB = 0; Reserve = $reserve } }
        try { Assert-PlanFeasible -Plan $plan -RequiredBytes $RequiredBytes; return $plan }
        catch { Write-InstallLog -Level WARN -Message $_.Exception.Message; $script:ExitCode = 0 }
    }
}

function Test-WiredNetwork {
    # NdisPhysicalMedium 14 = 802.3. Virtual adapters do not count.
    [bool]@(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { [string]$_.Status -eq 'Up' -and [int]$_.NdisPhysicalMedium -eq 14 }).Count
}

function Get-CurrentWifiProfile {
    # Profile of the Wi-Fi network in use, with its password, so that WinPE can connect without asking. Empty if there is none.
    $ssid = ''
    foreach ($line in @(netsh.exe wlan show interfaces)) { if ($line -match '^\s*SSID\s*:\s?(.+?)\s*$') { $ssid = $Matches[1]; break } }   # "SSID" is not translated
    if (-not $ssid) { return '' }
    $folder = Join-Path $env:TEMP ('w-{0}' -f [Guid]::NewGuid().ToString('N'))
    try {
        Set-PrivateFolder -Path $folder
        netsh.exe wlan export profile name="$ssid" key=clear folder="$folder" | Out-Null
        $file = Get-ChildItem -LiteralPath $folder -Filter '*.xml' -File | Select-Object -First 1
        if (-not $file) { return '' }
        $text = [IO.File]::ReadAllText($file.FullName)
        if ($text -match '<useOneX>true</useOneX>') { Write-InstallLog -Level WARN -Message "'$ssid' uses 802.1X (user or certificate sign-in), which WinPE cannot reproduce."; return '' }
        $text
    } finally { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

function Resolve-WinPeNetwork {
    # WinPE needs a network only if the image is remote. Returns the Wi-Fi profile to use, or empty with a cable.
    param([object[]]$Source)
    if (@($Source | Where-Object { $_.Type -ne 'Media' }).Count -eq 0 -or (Test-WiredNetwork)) { return '' }
    $wifi = if ($WifiMode -ne 'Off' -and $NetworkOrder -contains 'Wifi') { Get-CurrentWifiProfile } else { '' }
    if ($wifi) { Write-InstallLog -Message 'WinPE will use the Wi-Fi network that this Windows is using.'; return $wifi }
    Write-InstallLog -Level WARN -Message 'There is no network cable, and the current Wi-Fi cannot be used in WinPE. Connect a cable, or put a profile in the wifi folder.'
    if ((Read-Choice -Prompt '  1 = continue anyway, 0 = cancel' -Valid '0', '1') -eq '0') { Stop-Install -Code 10018 -Message 'Canceled by the user. Nothing was changed.' }
    ''
}
#endregion

#region Preparation
function ConvertTo-PreparedText {
    # Everything that Win-Install.ps1 needs in order not to ask. Names in Setting are its parameters.
    param([psobject]$Target, [psobject]$Plan, [object[]]$Source, [string]$Name, [psobject]$Join, [string]$WifiProfile)
    $setting = @{
        DiskMode = $Plan.Action; SsdOverprovision = $Plan.Reserve; ImageSourceOrder = @($Source | ForEach-Object { $_.Type }); RelocateScript = $true
        ComputerName = $Name; ComputerNameMode = 'Off'; DomainJoinMode = $(if ($Join) { 'Auto' } else { 'Off' })
    }
    foreach ($item in $Source) {
        switch ($item.Type) { 'Media' { $setting.ImagePath = $item.Location.Substring(2) } 'Url' { $setting.ImageUrl = $item.Location } 'Smb' { $setting.ImageSmbPath = $item.Location } }
    }
    # The index is valid only if it is known in every source and is the same. Otherwise, the name identifies the edition.
    # Without either, what Win-Install.json says is used.
    $details = @($Source | ForEach-Object { $_.Detail } | Where-Object { $_ })
    $names = @($details | ForEach-Object { $_.Name } | Where-Object { $_ })
    $same = $details.Count -eq $Source.Count -and @($details | ForEach-Object { $_.Index } | Select-Object -Unique).Count -eq 1
    if ($same) { $setting.ImageIndex = [int]$details[0].Index; $setting.ImageName = '' }
    elseif ($names.Count -gt 0) { $setting.ImageIndex = 0; $setting.ImageName = $names[0] }
    else { $setting.ImageIndex = $ImageIndex; $setting.ImageName = $ImageName }
    if ($Join) { $setting.DomainName = $Join.Domain; $setting.DomainOU = $Join.OU; $setting.DomainController = $Join.Controller }
    $account = { param([Management.Automation.PSCredential]$Credential) @{ User = $Credential.UserName; Password = $Credential.GetNetworkCredential().Password } }
    $data = @{
        Version = 1; Created = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); Setting = $setting; WifiProfile = $WifiProfile
        Disk = @{ Guid = $Target.Guid; Size = $Target.Size; PartitionGuid = $Target.PartitionGuid }
        DomainCredential = $(if ($Join) { & $account $Join.Credential }); ServerCredential = @()
    }
    foreach ($server in @($script:ServerCredential.Keys)) {
        $entry = & $account $script:ServerCredential[$server]
        $entry.Server = $server
        $data.ServerCredential += $entry
    }
    ConvertTo-Json -InputObject $data -Depth 5 -Compress
}

function Copy-PreparedScript {
    # Copies the scripts to \scripts, where WinPE looks for them. Returns $false if they have to stay on the removable media.
    param([psobject]$Target, [string]$ConfigFile, [string]$AnswerFile)
    $folder = Get-PreparedScriptDirectory -Letter $Target.Letter
    if ($PSScriptRoot -eq $folder) { return $true }
    $mark = Join-Path $folder 'Win-Install.staged'
    if ([IO.Directory]::Exists($folder) -and -not [IO.File]::Exists($mark)) {
        # That folder belongs to someone else.
        if ($Target.Letters -notcontains $PSScriptRoot.Substring(0, 1) -and $PSScriptRoot -match '^[A-Za-z]:\\scripts$') { return $false }
        Stop-Install -Code 10004 -Message "$folder already exists and was not created by this script. Rename it, or run this script from the \scripts folder of a USB drive."
    }
    Set-PrivateFolder -Path $folder
    [IO.File]::WriteAllText($mark, 'Created by Start-WinReinstall.ps1. Win-Install.ps1 deletes this folder.')
    $copy = Copy-ScriptToMemory -ScriptFile $engine -ConfigFile $ConfigFile -AnswerPath $AnswerFile -Destination $folder
    # In the copy, everything is next to the script.
    $file = Join-Path $folder 'Win-Install.json'
    $json = if ([IO.File]::Exists($file)) { [IO.File]::ReadAllText($file) | ConvertFrom-Json } else { New-Object psobject }
    foreach ($item in @{ UnattendPath = 'unattend.xml'; WifiProfilePath = 'wifi'; ServerCertificatePath = 'certs' }.GetEnumerator()) {
        if ($copy.Parameter.ContainsKey($item.Key)) { $json | Add-Member -MemberType NoteProperty -Name $item.Key -Value $item.Value -Force }
    }
    [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $json -Depth 5), (New-Object Text.UTF8Encoding($true)))
    $true
}

function Invoke-BootTool {
    # bcdedit on the boot configuration of this Windows. Returns the identifier in the answer, if any.
    param([string[]]$ArgumentList)
    $result = Invoke-Tool -FilePath (Join-Path $env:SystemRoot 'System32\bcdedit.exe') -ArgumentList $ArgumentList
    if ($result.ExitCode -ne 0) { Stop-Install -Code 10004 -Message "bcdedit exited with code $($result.ExitCode): $(@($result.Output) -join ' ')" }
    if ((@($result.Output) -join ' ') -match '\{[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\}') { $Matches[0] }
}

function Install-LocalBoot {
    # Copies WinPE to the disk and boots it into RAM, only in the next startup. Each entry is recorded as soon as it exists, so it can be undone.
    param([string]$Letter, [string]$BootImage)
    $folder = Get-PreparedDirectory -Letter $Letter
    $size = [long](New-Object IO.FileInfo($BootImage)).Length
    $free = [long](Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='${Letter}:'").FreeSpace
    if ($free -lt $size + 1GB) { Stop-Install -Code 10016 -Message ('{0:N1} GB are free on {1}: and the copy of WinPE needs {2:N1}.' -f ($free / 1GB), $Letter, (($size + 1GB) / 1GB)) }
    $root = Split-Path -Path (Split-Path -Path $BootImage -Parent) -Parent
    $sdi = @($(if ($root) { Join-Path $root 'boot\boot.sdi' }), (Join-Path $env:SystemRoot 'Boot\DVD\EFI\boot.sdi')) | Where-Object { $_ -and [IO.File]::Exists($_) } | Select-Object -First 1
    if (-not $sdi) { Stop-Install -Code 10004 -Message 'boot.sdi was not found on the media or in this Windows.' }
    Write-InstallLog -Message ('Copying WinPE to the disk ({0:N0} MB)...' -f ($size / 1MB))
    $copy = Join-Path $folder 'boot.wim'
    [IO.File]::Copy($BootImage, $copy, $true)
    [IO.File]::Copy($sdi, (Join-Path $folder 'boot.sdi'), $true)
    Clear-ReadOnly -Path $folder
    if ((Get-FileHash -LiteralPath $BootImage).Hash -ne (Get-FileHash -LiteralPath $copy).Hash) { Stop-Install -Code 10004 -Message 'The copy of WinPE is damaged. Check the media and the disk.' }

    $entries = @()
    $save = { [IO.File]::WriteAllText((Join-Path $folder 'boot.json'), (ConvertTo-Json -InputObject @{ Entry = $entries } -Compress)) }
    $ramDisk = Invoke-BootTool -ArgumentList '/create', '/d', 'Win-Install RAM disk', '/device'
    if (-not $ramDisk) { Stop-Install -Code 10004 -Message 'bcdedit did not return the identifier of the new entry.' }
    $entries += $ramDisk; & $save
    [void](Invoke-BootTool -ArgumentList '/set', $ramDisk, 'ramdisksdidevice', "partition=${Letter}:")
    [void](Invoke-BootTool -ArgumentList '/set', $ramDisk, 'ramdisksdipath', "\$($script:PreparedFolder)\boot.sdi")
    $loader = Invoke-BootTool -ArgumentList '/create', '/d', 'Win-Install', '/application', 'osloader'
    if (-not $loader) { Stop-Install -Code 10004 -Message 'bcdedit did not return the identifier of the new entry.' }
    $entries += $loader; & $save
    $device = "ramdisk=[${Letter}:]\$($script:PreparedFolder)\boot.wim,$ramDisk"
    foreach ($item in @('device', $device), @('osdevice', $device), @('path', '\windows\system32\boot\winload.efi'), @('systemroot', '\windows'), @('detecthal', 'yes'), @('winpe', 'yes')) {
        [void](Invoke-BootTool -ArgumentList '/set', $loader, $item[0], $item[1])
    }
    [void](Invoke-BootTool -ArgumentList '/bootsequence', $loader)
}

function Undo-Preparation {
    # Leaves this Windows as it was. Safe to run even if there is nothing to undo.
    param([string]$Letter)
    # Only if this script suspended it: someone may have done it before for another reason.
    $suspended = [IO.File]::Exists((Join-Path (Get-PreparedDirectory -Letter $Letter) 'bitlocker.txt'))
    Remove-PreparedBoot -Letter $Letter
    if (-not $suspended) { return }
    $volume = Get-BitLockerVolumeInfo -Letter $Letter
    $result = Invoke-CimMethod -InputObject $volume -MethodName EnableKeyProtectors
    if ($result.ReturnValue -eq 0) { Write-InstallLog -Level OK -Message "BitLocker protection resumed on ${Letter}:." }
    else { Write-InstallLog -Level WARN -Message ('BitLocker protection could not be resumed on {0}: (0x{1:X8}). Resume it by hand.' -f $Letter, $result.ReturnValue) }
}
#endregion

# When dot-sourced (tests), only the functions are loaded.
if ($MyInvocation.InvocationName -eq '.') { return }

#region Main
$mutex = $null
$ownsMutex = $false
$changed = $false
$restart = $false
$systemLetter = ([string]$env:SystemDrive).TrimEnd(':')

try {
    $script:LogFile = Join-Path $env:TEMP ('Start-WinReinstall-{0}-{1:yyyyMMdd-HHmmss}.log' -f $env:COMPUTERNAME, (Get-Date))
    $ProgressPreference = 'SilentlyContinue'
    Assert-ReinstallEnvironment
    $mutex = New-Object Threading.Mutex($false, 'Global\Win-Install')
    try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { Stop-Install -Code 10003 -Message 'Another instance is already running.' }

    if ($Cancel) {
        if ($request.Cmdlet.ShouldProcess("${systemLetter}:", 'Undo the prepared reinstallation')) {
            Undo-Preparation -Letter $systemLetter
            Write-InstallLog -Level OK -Message 'There is no prepared reinstallation on this computer.'
        }
        return
    }

    # --- Configuration: JSON > defaults of Win-Install.ps1 ---
    if (-not $ConfigPath) { $ConfigPath = Join-Path $PSScriptRoot 'Win-Install.json' }
    elseif (-not (Test-Path -LiteralPath $ConfigPath)) { Stop-Install -Code 10002 -Message "$ConfigPath does not exist." }
    $settings = @{}
    if (Test-Path -LiteralPath $ConfigPath) {
        $excluded = @([Management.Automation.PSCmdlet]::CommonParameters) + @([Management.Automation.PSCmdlet]::OptionalCommonParameters) + @('ConfigPath', 'NewCredential', 'IgnorePrepared')
        $settings = Import-InstallConfig -Path $ConfigPath -AllowedName @((Get-Command -Name $engine).Parameters.Keys | Where-Object { $excluded -notcontains $_ })
        foreach ($name in @($settings.Keys)) {
            if ($name -eq 'LogPath' -and $LogPath) { continue }
            try { Set-Variable -Name $name -Value $settings[$name] -WhatIf:$false -Confirm:$false }
            catch { Stop-Install -Code 10002 -Message "Invalid value for $name in the JSON file: $($_.Exception.Message)" }
        }
        Write-InstallLog -Message "Configuration: $ConfigPath"
    }
    Set-Variable -Name 'DiskMode' -Value 'Menu' -WhatIf:$false -Confirm:$false   # Here everything is asked. The answers decide the mode in WinPE
    if (-not $UnattendPath -and -not $settings.ContainsKey('UnattendPath')) { $UnattendPath = Get-DefaultUnattend -ScriptDirectory $PSScriptRoot }

    # --- Checks: nothing is changed ---
    Confirm-PowerSupply
    $target = Get-CurrentTarget
    $media = Get-ReinstallMedia -Target $target
    $active = @(Get-ActiveSource)
    if ($active.Count -eq 0) { Stop-Install -Code 10002 -Message 'No image was specified (ImagePath, ImageUrl, or ImageSmbPath, listed in ImageSourceOrder).' }
    if ($active -contains 'Url' -and -not (Get-Command -Name $script:CurlExe -ErrorAction SilentlyContinue)) { Stop-Install -Code 10001 -Message 'This Windows does not include curl.exe.' }
    Assert-SecureSetting -Source $active
    if ($ObfuscatedCredential) { $script:Credential = ConvertFrom-ObfuscatedCredential -Text $ObfuscatedCredential -Key $ObfuscationKey }
    if ($SignatureMode -ne 'Off') {
        $script:TrustedKey = @(Import-TrustedKey -ScriptDirectory $PSScriptRoot)
        if ($SignatureMode -eq 'Required' -and $script:TrustedKey.Count -eq 0) { Stop-Install -Code 10002 -Message "SignatureMode is Required but there is no public key ($PublicKeyFilter) next to the script." }
    }
    [void](Import-ServerCertificate -ScriptDirectory $PSScriptRoot -MediaLetter $media.Letter)
    if ($active -contains 'Url') { Assert-CurlVersion }
    $answerFile = ''
    if ($UnattendPath) {
        $answerFile = @(Get-UnattendCandidate -Path $UnattendPath -ScriptDirectory $PSScriptRoot -MediaLetter $media.Letter | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) | Select-Object -First 1
        if (-not $answerFile) { Stop-Install -Code 10002 -Message "Answer file not found: $UnattendPath" }
        Assert-UnattendFile -Path $answerFile
    }
    $bootImage = if ($NoLocalBoot) { '' } else { Find-BootImage -Media $media -Wanted $BootImagePath }
    if ($bootImage) { Write-InstallLog -Message "WinPE: $bootImage" }

    # --- Questions ---
    $sources = @(Resolve-ImageSource -Media $media)
    foreach ($source in @($sources | Where-Object { $_.Type -eq 'Url' })) { Select-UrlImage -Source $source }
    $wifi = Resolve-WinPeNetwork -Source $sources
    $plan = Read-ReinstallPlan -Target $target -RequiredBytes (Get-RequiredSpace -Source $sources)
    if (-not $ComputerName -and $ComputerNameMode -ne 'Off' -and $answerFile -and (Test-ComputerName -Name $env:COMPUTERNAME)) { $ComputerName = $env:COMPUTERNAME }
    $newName = Resolve-ComputerName -AnswerFile $answerFile
    $system = Get-CimInstance -ClassName Win32_ComputerSystem
    if (-not $DomainName -and $system.PartOfDomain -and (Test-DomainAnswerFile -Path $answerFile)) { $DomainName = [string]$system.Domain }
    $domain = Resolve-DomainJoin -Media $media -AnswerFile $answerFile -Name $newName
    if ($domain) { Assert-DomainEdition -Source $sources }

    # --- Summary and confirmation ---
    $detail = $sources[0].Detail
    Write-Host "`n  SUMMARY" -ForegroundColor Cyan
    foreach ($line in @(
            ('Disk:      {0}: {1} ({2:N0} GB)' -f $target.Disk.Number, $target.Disk.Name, ($target.Disk.Size / 1GB)),
            ('Action:    {0}' -f $(if ($plan.Action -eq 'Format') { 'ERASE THE ENTIRE DISK, SSD reserve {0:N0} GB' -f ($plan.ReserveMB / 1024) } else { 'move this Windows to Windows.old and keep the other folders' })),
            ('Image:     {0} ({1})' -f $(if (-not $detail) { 'edition of Win-Install.json, NOT CHECKED' } elseif ($detail.Name) { $detail.Name } else { "index $($detail.Index), NOT CHECKED" }), (@($sources | ForEach-Object { Get-SafeUrl -Url $_.Location }) -join ', ')),
            ('Name:      {0}' -f $(if ($newName) { $newName } else { 'the one in the answer file, or random' })),
            ('Domain:    {0}' -f $(if ($domain) { '{0}, with {1} ({2})' -f $domain.Domain, $domain.Credential.UserName, $(if ($domain.Checked) { 'checked' } else { 'NOT CHECKED' }) } else { 'none' })),
            ('WinPE:     {0}' -f $(if ($bootImage) { 'next startup, from this disk' } else { 'must be booted by hand' })))) {
        Write-Host "    $line"
        Write-InstallLog -Level DEBUG -Message $line
    }
    if (-not $request.Cmdlet.ShouldProcess("disk $($target.Disk.Number)", "Prepare the reinstallation ($($plan.Action))")) { Write-InstallLog -Message 'Simulation: nothing was changed.'; return }
    $isFormat = $plan.Action -eq 'Format'
    $question = if ($isFormat) { "After the restart, ALL the data on disk $($target.Disk.Number) WILL BE ERASED without asking again." } else { 'After the restart, this Windows will move to Windows.old without asking again.' }
    if (-not (Confirm-ByWord -Message $question -Word $(if ($isFormat) { 'ERASE' } else { 'YES' }))) { Stop-Install -Code 10018 -Message 'Canceled by the user. Nothing was changed.' }

    # --- This Windows is modified from here on (everything can be undone with -Cancel) ---
    $changed = $true
    Remove-PreparedBoot -Letter $target.Letter   # Previous preparation, if any
    $folder = Get-PreparedDirectory -Letter $target.Letter
    Write-ProtectedFile -Directory $folder -Name 'install' -Text (ConvertTo-PreparedText -Target $target -Plan $plan -Source $sources -Name $newName -Join $domain -WifiProfile $wifi)
    $local = Copy-PreparedScript -Target $target -ConfigFile $ConfigPath -AnswerFile $answerFile
    if ($bootImage) { Install-LocalBoot -Letter $target.Letter -BootImage $bootImage }
    if (Suspend-TargetBitLocker -Letter $target.Letter -RebootCount $BitLockerRebootCount) { [IO.File]::WriteAllText((Join-Path $folder 'bitlocker.txt'), 'BitLocker was suspended by Start-WinReinstall.ps1.') }
    Write-InstallLog -Level OK -Message "Reinstallation prepared. It is valid for $PreparedMaxAgeHours hours. To undo it: Start-WinReinstall.ps1 -Cancel"
    if (-not $local -or @($sources | Where-Object { $_.Type -eq 'Media' }).Count -gt 0) { Write-InstallLog -Level WARN -Message 'Leave the installation media connected: WinPE needs it.' }
    if ($domain -and $wifi) { Write-InstallLog -Level WARN -Message 'The new Windows will not know the Wi-Fi network. Connect it after the first sign-in: the computer joins the domain when it has a network.' }

    if ($NoRestart -or $NoLocalBoot) { Write-InstallLog -Message $(if ($NoLocalBoot) { 'Restart the computer and boot WinPE.' } else { 'Restart the computer to begin.' }) }
    elseif (Wait-Countdown -Seconds $RestartCountdownSec) { $restart = $true }
    else { Stop-Install -Code 10018 -Message 'Canceled by the user. The preparation is undone.' }
} catch {
    if ($script:ExitCode -eq 0) { $script:ExitCode = 10000 }
    Write-InstallLog -Level ERROR -Message "$($_.Exception.Message) (code $($script:ExitCode))"
    Write-InstallLog -Level DEBUG -Message $_.ScriptStackTrace
    if ($changed) { try { Undo-Preparation -Letter $systemLetter } catch { Write-InstallLog -Level ERROR -Message "The preparation could not be undone: $($_.Exception.Message). Run Start-WinReinstall.ps1 -Cancel." } }
} finally {
    Dismount-BootIso
    if ($script:SmbShare.Count -gt 0) { Disconnect-ImageShare -Name $script:SmbShare }
    if ($script:CertificateFile) { Remove-Item -LiteralPath $script:CertificateFile -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
    if (-not $LogPath) { $LogPath = Join-Path $PSScriptRoot 'logs' }
    if ($script:LogFile -and (Test-Path -LiteralPath $script:LogFile)) {
        Save-InstallLog -MediaDirectory $LogPath
        Remove-Item -LiteralPath $script:LogFile -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false
    }
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
if ($restart) {
    Write-Host 'Restarting into WinPE...' -ForegroundColor Green
    Restart-Computer -Force
}
exit $script:ExitCode
#endregion
