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
    3. Finds the image. A .wim or .esd file next to this script is used first, and then nothing is downloaded. Otherwise, uses the sources of
       Win-Install.json: asks for the accounts of the servers, which image to use if there are several, and the edition, and checks the signature.
    4. Asks what to do with the disk, for the computer name (shows the serial number), and for the domain and its account, which it checks.
       With DiskMode Format or WindowsOld it does not ask about the disk, and a countdown replaces the confirmation word.
    5. Shows the summary and asks for confirmation. Up to this point, nothing has changed.
    6. Copies the image that is next to the script, or downloads it (DownloadImageIn), and checks it. WinPE then needs no network. If the whole
       disk is going to be erased, the image goes to a temporary partition, made with unpartitioned space or by shrinking the one of this Windows.
       If that is not possible, a remote image is downloaded in WinPE, after the disk has been erased.
    7. Copies WinPE and the scripts to the disk, saves the answers encrypted, suspends BitLocker, and sets WinPE for the next boot only.
       That copy of WinPE runs only the scripts copied with it, even if a USB drive or another disk has a "scripts" folder.
       FirstBoot.ps1 and its FirstBoot folder, if they are next to this script, are copied next to the image, so their size does not matter.

    The answers are kept in \Win-Install.prepared, which only SYSTEM and administrators can open. They are encrypted with a random key combined with
    the identifiers of this computer, are valid for PreparedMaxAgeHours (24), and are deleted when they are used, just before the disk is modified.
    If anything does not match in WinPE, the installation stops without modifying the disk.

    Requirements: Windows 10/11 x64 with UEFI, Windows PowerShell 5.1, and a WinPE built with New-CustomWinPE.ps1.
    Version     : 2.2.1 (2027-01-01)
    Author      : <fill in>

    Exit codes: the same as Win-Install.ps1. The most common here:
        0      Success, or simulation
        10001  Invalid environment (not administrator, not UEFI, or it is WinPE)
        10004  The restart into WinPE could not be prepared
        10005  The disk of this Windows cannot be the target
        10008  No image available
        10013  The image could not be downloaded or copied. Everything is undone
        10016  Not enough space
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
    .\Start-WinReinstall.ps1 -DownloadImageIn WinPE
    Downloads the image after the restart, in WinPE. Without this parameter, DownloadImageIn of Win-Install.json is used (Windows by default).

.EXAMPLE
    .\Start-WinReinstall.ps1 -NoLocalBoot
    Only prepares the answers. The technician then boots WinPE from USB, ISO, or PXE.

.EXAMPLE
    .\Start-WinReinstall.ps1 -Cancel
    Undoes a preparation: deletes the answers, the image, and the copy of WinPE, removes the boot entry and the temporary partition, and resumes BitLocker.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    # WinPE made with New-CustomWinPE.ps1: ISO, folder of an extracted ISO, or boot.wim. Empty = it is looked for on the connected media and
    # next to the scripts (this folder, the one above, and Builder). If it is not found, it is requested.
    [string]$BootImagePath = '',

    # When an image that is on a web server or a share is downloaded. Windows: before the restart. WinPE: after it. Empty = the value in Win-Install.json.
    # It does not matter if there is an image next to this script: that one is used, and copied before the restart.
    [ValidateSet('', 'Windows', 'WinPE')]
    [string]$DownloadImageIn = '',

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
$request = @{ ConfigPath = $ConfigPath; LogPath = $LogPath; DownloadImageIn = $DownloadImageIn; WhatIf = [bool]$WhatIfPreference; Cmdlet = $PSCmdlet }
$engine = Join-Path $PSScriptRoot 'Win-Install.ps1'
if (-not (Test-Path -LiteralPath $engine)) { throw "Win-Install.ps1 must be in the same folder: $PSScriptRoot" }
. $engine
$ConfigPath = $request.ConfigPath
$LogPath = $request.LogPath
if ($request.DownloadImageIn) { $DownloadImageIn = $request.DownloadImageIn }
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
    $list = [string]::Join("`n", [string[]]@(& $dism /English /List-Image "/ImageFile:$Path" /Index:1))   # Tens of thousands of lines
    $list.IndexOf('\System32\WinPEBoot.json', [StringComparison]::OrdinalIgnoreCase) -ge 0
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

#region Image next to the script
function Resolve-FolderImage {
    # A .wim or .esd next to this script is used before the sources of Win-Install.json. Nothing if there is none, or if it cannot be used.
    $files = @(Get-DirectoryImage -Path $PSScriptRoot | Where-Object { $_.Name -like $ImageFilter -and @('boot.wim', 'winre.wim') -notcontains $_.Name })
    if ($files.Count -eq 0) { return }
    try {
        $file = Select-ImageFile -File @(Select-FolderImage -File $files -Origin $PSScriptRoot) -Origin $PSScriptRoot
        Write-InstallLog -Message "Image next to the script: $($file.Name). Nothing is downloaded."
        $trust = Resolve-ImageTrust -Name $file.Name -ImageLocation $file.Location -Size $file.Size
        $detail = Get-ImageDetail -Path $file.Location
        Assert-ImageHash -Path $file.Location -Trust $trust
        New-Object psobject -Property @{ Type = 'Folder'; Name = $file.Name; Location = $file.Location; Size = $file.Size; Detail = $detail; Trust = $trust; Verified = $true }
    } catch {
        $script:ExitCode = 0
        $script:ChosenName = ''
        Write-InstallLog -Level WARN -Message "The image next to the script is not used: $($_.Exception.Message). The sources of Win-Install.json are used."
    }
}
#endregion

#region Image on a web server
function Get-UrlRange {
    # Part of a remote file. Nothing if the server does not send exactly that part; RangeProblem says why.
    # ShareLink: result of Get-ShareLink. The server is public, and with Internxt that part has to be decrypted.
    param([string]$Url, [long]$Offset, [int]$Length, [psobject]$ShareLink)
    $script:RangeProblem = ''
    $sample = Join-Path $env:TEMP ('r-{0}.bin' -f [Guid]::NewGuid().ToString('N'))
    $header = "$sample.txt"
    try {
        $result = Invoke-Curl -Url $Url -SampleFile $sample -HeaderFile $header -SampleByte $Length -PublicServer:([bool]$ShareLink) -Option @(
            'silent', 'no-buffer', 'limit-rate = 1M', "range = $Offset-$($Offset + $Length - 1)", "max-time = $ImageCheckTimeoutSec",
            "output = `"$($sample -replace '\\', '/')`"", "dump-header = `"$($header -replace '\\', '/')`"")
        $status = Get-HttpStatus -HeaderFile $header
        $size = if ([IO.File]::Exists($sample)) { [long](New-Object IO.FileInfo($sample)).Length } else { [long]0 }
        if ($status -eq 200) { $script:RangeProblem = 'the web server does not support partial downloads (it answered 200 instead of 206)' }
        elseif ($result.ExitCode -ne 0) { $script:RangeProblem = "curl exited with code $($result.ExitCode) (HTTP status $status)" }
        elseif ($status -ne 206) { $script:RangeProblem = "the web server answered with HTTP status $status instead of 206" }
        elseif ($size -ne $Length) { $script:RangeProblem = "the web server sent $size bytes instead of $Length" }
        if ($script:RangeProblem) { return }
        if ($ShareLink -and $ShareLink.Key) { Unprotect-InternxtFile -Path $sample -Key $ShareLink.Key -Index $ShareLink.Index -Offset $Offset }
        , [IO.File]::ReadAllBytes($sample)
    } finally { Remove-Item -LiteralPath $sample, $header -Force -ErrorAction SilentlyContinue -WhatIf:$false -Confirm:$false }
}

function ConvertFrom-WimXml {
    # Editions described inside a WIM or ESD, with the same properties that Get-WindowsImage uses. OtherName: see Test-EditionName.
    param([string]$Text)
    $document = New-Object Xml.XmlDocument
    $document.LoadXml($Text.Trim([char]0xFEFF, [char]0))
    foreach ($image in $document.SelectNodes('/WIM/IMAGE')) {
        $read = { param($Path) $node = $image.SelectSingleNode($Path); if ($node) { $node.InnerText } else { '' } }
        New-Object psobject -Property @{
            ImageIndex = [int]$image.GetAttribute('INDEX'); ImageName = (& $read 'NAME'); OtherName = (& $read 'DISPLAYNAME'); ExpandedSize = [long]('0' + (& $read 'TOTALBYTES'))
            EditionId = (& $read 'WINDOWS/EDITIONID'); Architecture = (& $read 'WINDOWS/ARCH'); InstallationType = (& $read 'WINDOWS/INSTALLATIONTYPE')
        }
    }
}

function Get-UrlImageEdition {
    # The header of a WIM or ESD (208 bytes) says where the list of editions is: only those two parts are downloaded.
    # A share link (Internxt, Google Drive) has to be changed for the address of the file.
    param([string]$Url)
    $link = $null
    if (Get-ShareService -Url $Url) {
        try { $link = Get-ShareLink -Url $Url; $Url = $link.Url }
        catch { $script:ExitCode = 0; $script:RangeProblem = $_.Exception.Message; return }
    }
    $header = Get-UrlRange -Url $Url -Offset 0 -Length 208 -ShareLink $link
    if (-not $header) { return }
    $length = [BitConverter]::ToInt64($header, 72) -band 0xFFFFFFFFFFFFFF   # 7 bytes of size and 1 of flags
    $offset = [BitConverter]::ToInt64($header, 80)
    if ($length -le 0 -or $length -gt 20MB -or $offset -le 0) { $script:RangeProblem = 'the header of the image does not say where the list is'; return }
    $bytes = Get-UrlRange -Url $Url -Offset $offset -Length ([int]$length) -ShareLink $link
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
    if ($script:ChosenName) { Write-InstallLog -Level WARN -Message "'$(@($script:ChosenName)[0])', chosen in another source, will be looked for after downloading it."; return }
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
    # Defer: if the editions cannot be listed, does not ask now. With the image downloaded in Windows, they are listed before the restart.
    param([psobject]$Source, [switch]$Defer)
    $images = @(Get-UrlImageEdition -Url $Source.Location)
    if ($images.Count -eq 0) {
        if (-not $script:RangeProblem) { $script:RangeProblem = 'the list is empty' }
        if ($Defer) { return }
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
    # Source: images that can be used, to decide where the one that is left on the disk will be (Stage).
    # Mode Format or WindowsOld (DiskMode): nothing is asked, and if it cannot be done, it stops.
    param([psobject]$Target, [long]$RequiredBytes, [object[]]$Source = @(), [ValidateSet('Menu', 'Format', 'WindowsOld')] [string]$Mode = 'Menu')
    $reserve = [bool]$SsdOverprovision
    while ($true) {
        Show-PartitionList -Disk $Target.Disk
        if ($Mode -ne 'Menu') { $answer = if ($Mode -eq 'Format') { '1' } else { '2' } }
        else {
            Write-Host "`n  WHAT DO YOU WANT TO DO?" -ForegroundColor Cyan
            Write-Host '    1. Erase the ENTIRE disk and install'
            Write-Host '    2. Keep the data: move this Windows to Windows.old and install'
            if ($Target.Disk.IsSsd) { Write-Host ('    R. Keep {0}% free for the SSD when erasing: {1}' -f $OverprovisionPercent, $(if ($reserve) { 'YES' } else { 'NO' })) }
            Write-Host '    C. Cancel'
            $answer = Read-Choice -Prompt '  Option' -Valid (@('1', '2', 'C') + @(if ($Target.Disk.IsSsd) { 'R' }))
            if ($answer -eq 'C') { Stop-Install -Code 10018 -Message 'Canceled by the user. Nothing was changed.' }
            if ($answer -eq 'R') { $reserve = -not $reserve; continue }
        }
        $plan = if ($answer -eq '1') { New-Object psobject -Property @{ Action = 'Format'; Disk = $Target.Disk; Partition = $null; ReserveMB = (Get-ReserveMB -Disk $Target.Disk -Enabled $reserve); Reserve = $reserve } }
        else { New-Object psobject -Property @{ Action = 'WindowsOld'; Disk = $Target.Disk; Partition = $Target.Partition; ReserveMB = 0; Reserve = $reserve } }
        try {
            Assert-PlanFeasible -Plan $plan -RequiredBytes $RequiredBytes
            $plan | Add-Member -MemberType NoteProperty -Name Stage -Value (Resolve-ImageStage -Target $Target -Plan $plan -Source $Source)
            return $plan
        }
        catch {
            if ($Mode -ne 'Menu') { throw }
            Write-InstallLog -Level WARN -Message $_.Exception.Message; $script:ExitCode = 0
        }
    }
}

function Test-WiredNetwork {
    # Ethernet adapters, also the one of a virtual machine: Hyper-V does not report its physical medium (0), so what is not Ethernet is ruled out.
    # NdisPhysicalMedium: 1 and 9 = Wi-Fi, 8 = mobile, 10 = Bluetooth, 12 = WiMAX. ROOT, SWD, and BTH = made by software (VPN, switches of Hyper-V).
    [bool]@(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object {
            [string]$_.Status -eq 'Up' -and [int]$_.NdisMedium -eq 0 -and @(1, 8, 9, 10, 12) -notcontains [int]$_.NdisPhysicalMedium -and
            [string]$_.PnPDeviceID -and [string]$_.PnPDeviceID -notmatch '^(ROOT|SWD|BTH\w*)\\'
        }).Count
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
    # WinPE needs a network only if it has to download the image. Returns the Wi-Fi profile to use, or empty with a cable.
    param([object[]]$Source)
    if (@($Source | Where-Object { $_.Type -ne 'Media' }).Count -eq 0 -or (Test-WiredNetwork)) { return '' }
    $wifi = if ($WifiMode -ne 'Off' -and $NetworkOrder -contains 'Wifi') { Get-CurrentWifiProfile } else { '' }
    if ($wifi) { Write-InstallLog -Message 'WinPE will use the Wi-Fi network that this Windows is using.'; return $wifi }
    Write-InstallLog -Level WARN -Message 'There is no network cable, and the current Wi-Fi cannot be used in WinPE. Connect a cable, or put a profile in the wifi folder.'
    if ((Read-Choice -Prompt '  1 = continue anyway, 0 = cancel' -Valid '0', '1') -eq '0') { Stop-Install -Code 10018 -Message 'Canceled by the user. Nothing was changed.' }
    ''
}
#endregion

#region Image left on the disk
function Get-ImagePartitionPlace {
    # Place on the disk of this Windows for a partition with the image that survives when everything else is erased: Offset, Size, and WindowsSize (the
    # new size of the partition of this Windows; 0 = it is not shrunk). Nothing if there is none. Unpartitioned space goes first, such as the SSD reserve.
    # Before the partition there must be room for the new Windows (WindowsBytes), which is created there while the image is still needed.
    param([psobject]$Target, [long]$ImageBytes, [long]$WindowsBytes)
    $size = [long][Math]::Ceiling($ImageBytes * 1.01 / 1MB + 256) * 1MB   # Room for the NTFS structures
    $firstOffset = $WindowsBytes + ($EfiPartitionMB + $MsrPartitionMB + 4) * 1MB
    $gaps = @(); $cursor = [long]1MB
    foreach ($item in @(Get-PartitionInfo -Number $Target.Disk.Number | Sort-Object -Property Offset)) {
        $gaps += New-Object psobject -Property @{ Start = $cursor; End = [long]$item.Offset }
        $cursor = [long]$item.Offset + [long]$item.Size
    }
    $gaps += New-Object psobject -Property @{ Start = $cursor; End = [long]$Target.Disk.Size - 2MB }   # The end of the disk has a copy of the GPT
    for ($i = $gaps.Count - 1; $i -ge 0; $i--) {
        $offset = [long][Math]::Floor(($gaps[$i].End - $size) / 1MB) * 1MB
        if ($offset -ge $gaps[$i].Start -and $offset -ge $firstOffset) { return New-Object psobject -Property @{ Offset = $offset; Size = $size; WindowsSize = [long]0 } }
    }
    # At the end of the partition of this Windows. Files that Windows cannot move limit how much it can be shrunk.
    $windows = $Target.Partition
    $offset = [long][Math]::Floor(([long]$windows.Offset + [long]$windows.Size) / 1MB) * 1MB - $size
    $newSize = $offset - [long]$windows.Offset
    if ($windows.Free -lt $size + 3GB -or $offset -lt $firstOffset) { return }   # 3 GB: WinPE is also copied to this partition
    try { $minimum = [long](Get-PartitionSupportedSize -DiskNumber $Target.Disk.Number -PartitionNumber $windows.Number).SizeMin }
    catch { Write-InstallLog -Level WARN -Message "Windows does not say how much $($windows.Letter): can be shrunk: $($_.Exception.Message)"; return }
    if ($newSize -lt $minimum) { return }
    New-Object psobject -Property @{ Offset = $offset; Size = $size; WindowsSize = $newSize }
}

function Resolve-ImageStage {
    # Where the image waits for WinPE: Separate (temporary partition, with its Place) or in \Win-Install.prepared. Nothing if it is not left on the disk:
    # it is used from the media, or it is downloaded in WinPE.
    param([psobject]$Target, [psobject]$Plan, [object[]]$Source)
    if (@($Source).Count -eq 0 -or $Source[0].Type -eq 'Media') { return }
    $isFolder = $Source[0].Type -eq 'Folder'
    if (-not $isFolder -and $DownloadImageIn -ne 'Windows') { return }
    if ($Plan.Action -ne 'Format') { return New-Object psobject -Property @{ Separate = $false; Place = $null } }
    $bytes = [long]($Source | ForEach-Object { [long]$_.Size } | Measure-Object -Maximum).Maximum + $script:FirstBootSize
    $known = @($Source | Where-Object { [long]$_.Size -le 0 }).Count -eq 0
    $place = $null
    if ($known) {
        Write-InstallLog -Message 'Looking for a place on the disk for the image, where it is not erased...'
        $local = @($Source | ForEach-Object { New-Object psobject -Property @{ Type = 'Disk'; Size = $_.Size; Detail = $_.Detail } })
        $place = Get-ImagePartitionPlace -Target $Target -ImageBytes $bytes -WindowsBytes (Get-RequiredSpace -Source $local)
    }
    if ($place) { return New-Object psobject -Property @{ Separate = $true; Place = $place } }
    $why = if ($known) { 'there is no unpartitioned space for a copy of {0:N1} GB, and the partition of this Windows cannot be shrunk that much' -f ($bytes / 1GB) } else { 'the server does not say the size of the image' }
    if ($isFolder) { Stop-Install -Code 10016 -Message "The image cannot be kept while the whole disk is erased: $why. Choose option 2, or use WinPE from a USB drive that also has the image" }
    Write-InstallLog -Level WARN -Message "The image will be downloaded in WinPE, after erasing the disk: $why."
}

function New-ImagePartition {
    # Creates the temporary partition. Each step is written down before it is done, so that it can be undone. Returns its identifier, number, and letter.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([psobject]$Target, [psobject]$Place)
    $number = $Target.Disk.Number
    $folder = Get-PreparedDirectory -Letter $Target.Letter
    Set-PrivateFolder -Path $folder
    $state = @{ Offset = $Place.Offset; Size = $Place.Size; WindowsSize = $(if ($Place.WindowsSize) { [long]$Target.Partition.Size } else { [long]0 }) }
    [IO.File]::WriteAllText((Join-Path $folder 'partition.json'), (ConvertTo-Json -InputObject $state -Compress))
    try {
        if ($Place.WindowsSize) {
            Write-InstallLog -Message ('Shrinking {0}: by {1:N1} GB, for the image. This may take a few minutes...' -f $Target.Letter, (($Target.Partition.Size - $Place.WindowsSize) / 1GB))
            Resize-Partition -DiskNumber $number -PartitionNumber $Target.Partition.Number -Size $Place.WindowsSize
        }
        [void](New-Partition -DiskNumber $number -Offset $Place.Offset -Size $Place.Size)
        $partition = Get-Partition -DiskNumber $number | Where-Object { [long]$_.Offset -eq $Place.Offset }
        if (@($partition).Count -ne 1 -or -not $partition.Guid) { throw 'the new partition does not appear' }
        [void](Format-Volume -Partition $partition -FileSystem NTFS -NewFileSystemLabel 'Win-Install' -Force -Confirm:$false)
        $letter = Get-FreeDriveLetter
        Add-PartitionAccessPath -DiskNumber $number -PartitionNumber $partition.PartitionNumber -AccessPath "${letter}:"
        [void](Get-PSDrive -PSProvider FileSystem)   # Forces PowerShell to detect the new drive
    } catch { Stop-Install -Code 10011 -Message "The temporary partition for the image could not be created: $($_.Exception.Message)" }
    Write-InstallLog -Message ('Temporary partition for the image: {0:N1} GB.' -f ($Place.Size / 1GB))
    New-Object psobject -Property @{ Guid = [string]$partition.Guid; Number = [int]$partition.PartitionNumber; Letter = $letter }
}

function Undo-ImagePartition {
    # Deletes the temporary partition and gives its space back to this Windows. Returns $true if there was one.
    param([string]$Letter)
    $file = Join-Path (Get-PreparedDirectory -Letter $Letter) 'partition.json'
    if (-not [IO.File]::Exists($file)) { return $false }
    try {
        $state = [IO.File]::ReadAllText($file) | ConvertFrom-Json
        $windows = Get-Partition -DriveLetter $Letter
        # Exactly the one that was created: same position, size, and type.
        $partition = @(Get-PartitionInfo -Number $windows.DiskNumber | Where-Object { $_.Offset -eq [long]$state.Offset -and $_.Size -eq [long]$state.Size -and $_.Kind -eq 'Data' })
        if ($partition.Count -eq 1) { Remove-Partition -DiskNumber $windows.DiskNumber -PartitionNumber $partition[0].Number -Confirm:$false }
        if ([long]$state.WindowsSize -gt [long]$windows.Size) { Resize-Partition -DiskNumber $windows.DiskNumber -PartitionNumber $windows.PartitionNumber -Size ([long]$state.WindowsSize) }
        [IO.File]::Delete($file)
        Write-InstallLog -Message 'The temporary partition of the image was deleted.'
    } catch { Write-InstallLog -Level WARN -Message "The temporary partition of the image ('Win-Install') could not be undone: $($_.Exception.Message). Delete it and extend ${Letter}: from Disk Management." }
    $true
}

function Set-StayAwake {
    # A long download must not be interrupted because the computer goes to sleep. Defined without Add-Type, like Get-NetworkApi.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([bool]$Enabled)
    try {
        $assembly = [Reflection.Emit.AssemblyBuilder]::DefineDynamicAssembly((New-Object Reflection.AssemblyName('WinInstallPower')), [Reflection.Emit.AssemblyBuilderAccess]::Run)
        $type = $assembly.DefineDynamicModule('WinInstallPower').DefineType('WinInstallPower', [Reflection.TypeAttributes]'Public, Class')
        $method = $type.DefinePInvokeMethod('SetThreadExecutionState', 'kernel32.dll', [Reflection.MethodAttributes]'Public, Static, PinvokeImpl', [Reflection.CallingConventions]::Standard,
            [uint32], [Type[]]@([uint32]), [Runtime.InteropServices.CallingConvention]::Winapi, [Runtime.InteropServices.CharSet]::Unicode)
        $method.SetImplementationFlags([Reflection.MethodImplAttributes]::PreserveSig)
        # ES_CONTINUOUS, alone or with ES_SYSTEM_REQUIRED
        [void]($type.CreateType())::SetThreadExecutionState([uint32]$(if ($Enabled) { 2147483649 } else { 2147483648 }))
    } catch { Write-InstallLog -Level DEBUG -Message "The sleep settings cannot be changed: $($_.Exception.Message)" }
}

function Save-PreparedImage {
    # Leaves the image on the disk, checked. Returns what WinPE needs to find it and check it again, and the edition.
    param([psobject]$Target, [psobject]$Stage, [object[]]$Source, [psobject]$FirstBoot)
    $partition = $null
    if ($Stage.Separate) {
        $partition = New-ImagePartition -Target $Target -Place $Stage.Place
        $relative = '\image'
        $directory = "$($partition.Letter):$relative"
    } else {
        $relative = "\$($script:PreparedFolder)\image"
        $directory = Join-Path (Get-PreparedDirectory -Letter $Target.Letter) 'image'
        $free = [long](Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID='$($Target.Letter):'").FreeSpace
        $needed = [long]($Source | ForEach-Object { [long]$_.Size } | Measure-Object -Maximum).Maximum + $script:FirstBootSize + 3GB
        if ($free -lt $needed) { Stop-Install -Code 10016 -Message ('{0:N1} GB are free on {1}: and {2:N1} are needed for the image and WinPE.' -f ($free / 1GB), $Target.Letter, ($needed / 1GB)) }
    }
    Set-PrivateFolder -Path $directory
    Set-StayAwake -Enabled $true
    try {
        $image = Get-SourceImage -Source $Source -Directory $directory
        $file = $image.Path
        if (-not $file.StartsWith($directory, [StringComparison]::OrdinalIgnoreCase)) { $file = Save-SmbImage -Path $file -Destination $directory }
    } finally { Set-StayAwake -Enabled $false }
    $name = 'install{0}' -f $(if ($file -match '\.esd$') { '.esd' } else { '.wim' })
    $final = Join-Path $directory $name
    if ($file -ne $final) { [IO.File]::Move($file, $final) }
    Clear-ReadOnly -Path $final
    $size = [long](New-Object IO.FileInfo($final)).Length
    if ($FirstBoot) { Copy-FirstBootFile -FirstBoot $FirstBoot -Destination (Join-Path $directory 'FirstBoot') }
    $used = @($Source | Where-Object { $_.Trust -eq $image.Trust }) | Select-Object -First 1
    if ($partition) {
        try { Remove-PartitionAccessPath -DiskNumber $Target.Disk.Number -PartitionNumber $partition.Number -AccessPath "$($partition.Letter):" }
        catch { Write-InstallLog -Level DEBUG -Message "The drive letter was not removed: $($_.Exception.Message)" }
    }
    Write-InstallLog -Level OK -Message ('Image ready on the disk ({0:N1} GB): {1}. WinPE needs no network.' -f ($size / 1GB), $image.Detail.Name)
    New-Object psobject -Property @{
        PartitionGuid = $(if ($partition) { $partition.Guid } else { $Target.PartitionGuid }); Separate = [bool]$partition; Path = "$relative\$name"; Size = $size
        Name = [string]$used.Name; Hash = [string[]]@($image.Trust.Hash); Algorithm = [string]$image.Trust.Algorithm; Signed = [bool]$image.Trust.Signed; Detail = $image.Detail
    }
}
#endregion

#region Preparation
function Get-PublicRoot {
    # Valid CAs that this Windows trusts, for the HTTPS connections of WinPE. They are public, and WinPE includes only a few.
    param([object[]]$Source)
    if (@($Source | Where-Object { $_.Type -eq 'Url' }).Count -eq 0) { return }
    $store = New-Object Security.Cryptography.X509Certificates.X509Store('Root', 'LocalMachine')
    try {
        $store.Open('ReadOnly')
        $store.Certificates | Where-Object { $_.NotAfter -gt (Get-Date) } | ForEach-Object { [Convert]::ToBase64String($_.RawData) } | Select-Object -Unique
    } catch { Write-InstallLog -Level WARN -Message "The CAs of this Windows cannot be read: $($_.Exception.Message)" }
    finally { $store.Close() }
}

function ConvertTo-PreparedText {
    # Everything that Win-Install.ps1 needs in order not to ask. Names in Setting are its parameters.
    param([psobject]$Target, [psobject]$Plan, [object[]]$Source, [string]$Name, [psobject]$Join, [string]$WifiProfile, [string[]]$RootCertificate = @(), [psobject]$Image)
    $setting = @{
        DiskMode = $Plan.Action; SsdOverprovision = $Plan.Reserve; ImageSourceOrder = @($Source | ForEach-Object { $_.Type }); RelocateScript = $true
        ComputerName = $Name; ComputerNameMode = 'Off'; DomainJoinMode = $(if ($Join) { 'Auto' } else { 'Off' })
    }
    foreach ($item in $Source) {
        switch ($item.Type) { 'Media' { $setting.ImagePath = $item.Location.Substring(2) } 'Url' { $setting.ImageUrl = $item.Location } 'Smb' { $setting.ImageSmbPath = $item.Location } }
    }
    # The index is valid only if it is known in every source and is the same. Otherwise, the name identifies the edition.
    # Without either, what Win-Install.json says is used. The name that Windows shows goes before the one read from a web list, because WinPE will
    # compare it with what Windows shows there, and they can be different.
    $details = @($Source | ForEach-Object { $_.Detail } | Where-Object { $_ })
    $names = @(@($Source | Where-Object { $_.Type -ne 'Url' }) + @($Source | Where-Object { $_.Type -eq 'Url' }) | ForEach-Object { $_.Detail } | Where-Object { $_ } | ForEach-Object { $_.Name } | Where-Object { $_ })
    $same = $details.Count -eq $Source.Count -and @($details | ForEach-Object { $_.Index } | Select-Object -Unique).Count -eq 1
    if ($same) { $setting.ImageIndex = [int]$details[0].Index; $setting.ImageName = '' }
    elseif ($names.Count -gt 0) { $setting.ImageIndex = 0; $setting.ImageName = $names[0] }
    else { $setting.ImageIndex = $ImageIndex; $setting.ImageName = $ImageName }
    $imageData = $null
    if ($Image) {
        # The image is already on the disk: WinPE uses only that one, and does not need the servers or their accounts.
        $setting.ImageSourceOrder = @('Media'); $setting.ImagePath = $Image.Path; $setting.ImageUrl = ''; $setting.ImageSmbPath = ''
        $setting.ImageIndex = [int]$Image.Detail.Index; $setting.ImageName = ''
        $imageData = @{
            PartitionGuid = $Image.PartitionGuid; Separate = $Image.Separate; Path = $Image.Path; Size = $Image.Size; Name = $Image.Name
            Hash = @($Image.Hash); Algorithm = $Image.Algorithm; Signed = $Image.Signed
        }
    }
    if ($Join) { $setting.DomainName = $Join.Domain; $setting.DomainOU = $Join.OU; $setting.DomainController = $Join.Controller }
    $account = { param([Management.Automation.PSCredential]$Credential) @{ User = $Credential.UserName; Password = $Credential.GetNetworkCredential().Password } }
    # Not with $(if ...): without a value, Windows PowerShell 5.1 writes {} in the JSON text instead of null.
    $joinAccount = $null
    if ($Join) { $joinAccount = & $account $Join.Credential }
    $data = @{
        Version = 1; Created = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); Setting = $setting; WifiProfile = $WifiProfile
        Disk = @{ Guid = $Target.Guid; Size = $Target.Size; PartitionGuid = $Target.PartitionGuid }
        DomainCredential = $joinAccount; ServerCredential = @(); RootCertificate = @($RootCertificate); Image = $imageData
    }
    foreach ($server in @(if (-not $Image) { $script:ServerCredential.Keys })) {
        $entry = & $account $script:ServerCredential[$server]
        $entry.Server = $server
        $data.ServerCredential += $entry
    }
    ConvertTo-Json -InputObject $data -Depth 5 -Compress
}

function Assert-PreparedAnswer {
    # Reads the saved answers as WinPE will. A problem has to appear here, and not after the restart.
    param([string]$Directory, [string]$Letter, [psobject]$Plan, [string]$Name, [psobject]$Join, [psobject]$Image)
    try {
        $read = ConvertFrom-PreparedText -Text (Read-ProtectedFile -Directory $Directory -Name 'install') -Letter $Letter
        $wanted = '{0}|{1}|{2}|{3}' -f $Plan.Action, $Name, $(if ($Image) { '{0}{1}' -f $Image.PartitionGuid, $Image.Path }), $(if ($Join) { '{0}|{1}' -f $Join.Domain, $Join.Credential.UserName })
        $found = '{0}|{1}|{2}|{3}' -f $read.Setting['DiskMode'], $read.Setting['ComputerName'], $(if ($read.Image) { '{0}{1}' -f $read.Image.PartitionGuid, $read.Image.Path }), $(if ($read.DomainCredential) { '{0}|{1}' -f $read.DomainName, $read.DomainCredential.UserName })
        if ($wanted -cne $found) { throw 'they are not the ones that were given' }
    } catch { Stop-Install -Code 10004 -Message "The saved answers cannot be used: $($_.Exception.Message)" }
}

function Copy-PreparedScript {
    # Copies the scripts to Folder or, if it is empty, to \scripts, where WinPE looks for them. Returns $false if they have to stay on the removable media.
    param([psobject]$Target, [string]$ConfigFile, [string]$AnswerFile, [string]$Folder = '', [switch]$SkipFirstBoot)
    if (-not $Folder) {
        $Folder = Get-PreparedScriptDirectory -Letter $Target.Letter
        if ($PSScriptRoot -eq $Folder) { return $true }
        if ([IO.Directory]::Exists($Folder) -and -not [IO.File]::Exists((Join-Path $Folder 'Win-Install.staged'))) {
            # That folder belongs to someone else.
            if ($Target.Letters -notcontains $PSScriptRoot.Substring(0, 1) -and $PSScriptRoot -match '^[A-Za-z]:\\scripts$') { return $false }
            Stop-Install -Code 10004 -Message "$Folder already exists and was not created by this script. Rename it, or run this script from the \scripts folder of a USB drive."
        }
    }
    $mark = Join-Path $Folder 'Win-Install.staged'
    Set-PrivateFolder -Path $folder
    [IO.File]::WriteAllText($mark, 'Created by Start-WinReinstall.ps1. Win-Install.ps1 deletes this folder.')
    $copy = Copy-ScriptToMemory -ScriptFile $engine -ConfigFile $ConfigFile -AnswerPath $AnswerFile -Destination $folder -SkipFirstBoot:$SkipFirstBoot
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

function Set-BootScriptPath {
    # Makes this copy of WinPE run only the prepared scripts. Otherwise, it would first run those of a USB drive, a CD, or another disk, which can be
    # older, have other settings, or not know about the prepared answers. Returns $false if the copy cannot be changed.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$BootImage, [string]$MountDirectory, [string]$ScriptPath)
    Write-InstallLog -Message 'Adjusting the copy of WinPE. This takes about a minute...'
    $mounted = $false
    try {
        [void][IO.Directory]::CreateDirectory($MountDirectory)
        Mount-WindowsImage -ImagePath $BootImage -Index 1 -Path $MountDirectory | Out-Null
        $mounted = $true
        $file = Join-Path (Join-Path (Join-Path $MountDirectory 'Windows') 'System32') 'WinPEBoot.json'
        $config = [IO.File]::ReadAllText($file) | ConvertFrom-Json
        foreach ($item in @{ InstallScriptPath = $ScriptPath; RemovableOnly = $false; FixedDiskDelaySec = 0 }.GetEnumerator()) {
            $config | Add-Member -MemberType NoteProperty -Name $item.Key -Value $item.Value -Force
        }
        [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject $config -Depth 5), (New-Object Text.UTF8Encoding($true)))
        Dismount-WindowsImage -Path $MountDirectory -Save | Out-Null
        return $true
    } catch {
        Write-InstallLog -Level WARN -Message "The copy of WinPE could not be adjusted: $($_.Exception.Message)"
        if ($mounted) { try { Dismount-WindowsImage -Path $MountDirectory -Discard | Out-Null } catch { Write-InstallLog -Level DEBUG -Message $_.Exception.Message } }
        return $false
    } finally {
        # Only if it is empty: it could still be mounted.
        try { [IO.Directory]::Delete($MountDirectory) } catch { Write-InstallLog -Level DEBUG -Message $_.Exception.Message }
    }
}

function Write-OtherScriptWarning {
    # Without an adjusted copy of WinPE, another drive with a scripts folder can run first.
    param([psobject]$Target)
    foreach ($logical in @(Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction SilentlyContinue | Where-Object { @(2, 3, 5) -contains $_.DriveType })) {
        $letter = ([string]$logical.DeviceID).TrimEnd(':')
        if ($letter -eq $Target.Letter -or $PSScriptRoot -eq "${letter}:\scripts" -or -not (Test-VolumeFile -Letter $letter -Path '\scripts\Win-Install.ps1')) { continue }
        Write-InstallLog -Level WARN -Message "${letter}:\scripts also has a Win-Install.ps1, and WinPE could run it instead of this one. Disconnect that drive before restarting."
    }
}

function Install-LocalBoot {
    # Copies WinPE to the disk and boots it into RAM, only in the next startup. Each entry is recorded as soon as it exists, so it can be undone.
    # Returns the folder of the scripts that this copy will run, or empty if it looks for \scripts on every drive.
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
    if ((Get-HashText -Path $BootImage) -ne (Get-HashText -Path $copy)) { Stop-Install -Code 10004 -Message 'The copy of WinPE is damaged. Check the media and the disk.' }
    $own = Set-BootScriptPath -BootImage $copy -MountDirectory (Join-Path $folder 'mount') -ScriptPath "\$($script:PreparedFolder)\scripts\Win-Install.ps1"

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
    # The next startup must be from this disk, even if the firmware tries a USB drive or a CD first.
    try { [void](Invoke-BootTool -ArgumentList '/set', '{fwbootmgr}', 'bootsequence', '{bootmgr}') }
    catch { $script:ExitCode = 0; Write-InstallLog -Level WARN -Message 'The firmware did not accept this disk as the next startup. If it starts from USB or CD first, disconnect that media before restarting.' }
    [void](Invoke-BootTool -ArgumentList '/bootsequence', $loader)
    if ($own) { Join-Path $folder 'scripts' } else { '' }
}

function Undo-Preparation {
    # Leaves this Windows as it was. Safe to run even if there is nothing to undo.
    param([string]$Letter)
    # Only if this script suspended it: someone may have done it before for another reason.
    $suspended = [IO.File]::Exists((Join-Path (Get-PreparedDirectory -Letter $Letter) 'bitlocker.txt'))
    [void](Undo-ImagePartition -Letter $Letter)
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
            if (@('LogPath', 'DownloadImageIn') -contains $name -and $request[$name]) { continue }
            try { Set-Variable -Name $name -Value $settings[$name] -WhatIf:$false -Confirm:$false }
            catch { Stop-Install -Code 10002 -Message "Invalid value for $name in the JSON file: $($_.Exception.Message)" }
        }
        Write-InstallLog -Message "Configuration: $ConfigPath"
    }
    if (-not $UnattendPath -and -not $settings.ContainsKey('UnattendPath')) { $UnattendPath = Get-DefaultUnattend -ScriptDirectory $PSScriptRoot }

    # --- Checks: nothing is changed ---
    Confirm-PowerSupply
    $target = Get-CurrentTarget
    $media = Get-ReinstallMedia -Target $target
    if ($ObfuscatedCredential) { $script:Credential = ConvertFrom-ObfuscatedCredential -Text $ObfuscatedCredential -Key $ObfuscationKey }
    if ($SignatureMode -ne 'Off') {
        $script:TrustedKey = @(Import-TrustedKey -ScriptDirectory $PSScriptRoot)
        if ($SignatureMode -eq 'Required' -and $script:TrustedKey.Count -eq 0) { Stop-Install -Code 10002 -Message "SignatureMode is Required but there is no public key ($PublicKeyFilter) next to the script." }
    }
    [void](Import-ServerCertificate -ScriptDirectory $PSScriptRoot -MediaLetter $media.Letter)
    $folderImage = Resolve-FolderImage
    $active = @(if (-not $folderImage) { Get-ActiveSource })
    if (-not $folderImage) {
        if ($active.Count -eq 0) { Stop-Install -Code 10002 -Message 'There is no image next to this script, and none was specified (ImagePath, ImageUrl, or ImageSmbPath, listed in ImageSourceOrder).' }
        if ($active -contains 'Url' -and -not (Get-Command -Name $script:CurlExe -ErrorAction SilentlyContinue)) { Stop-Install -Code 10001 -Message 'This Windows does not include curl.exe.' }
        Assert-SecureSetting -Source $active
        if ($active -contains 'Url') { Assert-CurlVersion }
    }
    $answerFile = ''
    if ($UnattendPath) {
        $answerFile = @(Get-UnattendCandidate -Path $UnattendPath -ScriptDirectory $PSScriptRoot -MediaLetter $media.Letter | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf }) | Select-Object -First 1
        if (-not $answerFile) { Stop-Install -Code 10002 -Message "Answer file not found: $UnattendPath" }
        Assert-UnattendFile -Path $answerFile
    }
    $firstBoot = Resolve-FirstBoot -Directory $PSScriptRoot -AnswerFile $answerFile
    $windowsWifi = @(Get-WindowsWifiProfile -Media $media -AnswerFile $answerFile)
    $bootImage = if ($NoLocalBoot) { '' } else { Find-BootImage -Media $media -Wanted $BootImagePath }
    if ($bootImage) { Write-InstallLog -Message "WinPE: $bootImage" }

    # --- Questions ---
    $sources = @(if ($folderImage) { $folderImage } else { Resolve-ImageSource -Media $media })
    $remote = @($sources | Where-Object { $_.Type -eq 'Url' })
    foreach ($source in $remote) { Select-UrlImage -Source $source -Defer:($DownloadImageIn -eq 'Windows') }
    $plan = Read-ReinstallPlan -Target $target -RequiredBytes (Get-RequiredSpace -Source $sources) -Source $sources -Mode $DiskMode
    if (-not $plan.Stage) { foreach ($source in @($remote | Where-Object { -not $_.Detail })) { Select-UrlImage -Source $source } }
    elseif (@($sources | Where-Object { -not $_.Detail }).Count -gt 0) { Write-InstallLog -Level WARN -Message "The editions cannot be listed yet: $($script:RangeProblem). If one has to be chosen, it will be asked after the download, before the restart." }
    $wifi = if ($plan.Stage) { '' } else { Resolve-WinPeNetwork -Source $sources }
    if ($firstBoot -and -not $plan.Stage -and $firstBoot.Size -gt 200MB) { Write-InstallLog -Level WARN -Message ('The first boot files take {0:N0} MB, and WinPE will have to keep them in RAM. If they do not fit, it stops before modifying the disk.' -f ($firstBoot.Size / 1MB)) }
    if (-not $ComputerName -and $ComputerNameMode -ne 'Off' -and $answerFile -and (Test-ComputerName -Name $env:COMPUTERNAME)) { $ComputerName = $env:COMPUTERNAME }
    $newName = Resolve-ComputerName -AnswerFile $answerFile
    $system = Get-CimInstance -ClassName Win32_ComputerSystem
    if (-not $DomainName -and $system.PartOfDomain -and (Test-DomainAnswerFile -Path $answerFile)) { $DomainName = [string]$system.Domain }
    $domain = Resolve-DomainJoin -Media $media -AnswerFile $answerFile -Name $newName
    if ($domain) { Assert-DomainEdition -Source $sources }

    # --- Summary and confirmation ---
    $keepsWifi = $ConfigureWindowsWifi -and (Test-TaskAnswerFile -Path $answerFile)
    $detail = $sources[0].Detail
    $stageText = if (-not $plan.Stage) { if ($sources[0].Type -eq 'Media') { 'used from the media, which must stay connected' } else { 'downloaded in WinPE, after the restart' } }
    else { '{0} now, before the restart{1}' -f $(if ($folderImage) { 'copied' } else { 'downloaded' }), $(if ($plan.Stage.Separate) { ', to a temporary partition of {0:N1} GB{1}' -f ($plan.Stage.Place.Size / 1GB), $(if ($plan.Stage.Place.WindowsSize) { " taken from $($target.Letter):" }) }) }
    Write-Host "`n  SUMMARY" -ForegroundColor Cyan
    foreach ($line in @(
            ('Disk:      {0}: {1} ({2:N0} GB)' -f $target.Disk.Number, $target.Disk.Name, ($target.Disk.Size / 1GB)),
            ('Action:    {0}' -f $(if ($plan.Action -eq 'Format') { 'ERASE THE ENTIRE DISK, SSD reserve {0:N0} GB' -f ($plan.ReserveMB / 1024) } else { 'move this Windows to Windows.old and keep the other folders' })),
            ('Image:     {0} ({1})' -f $(if (-not $detail -and $plan.Stage) { 'edition checked after the download' } elseif (-not $detail) { 'edition of Win-Install.json, NOT CHECKED' } elseif ($detail.Name) { $detail.Name } else { "index $($detail.Index), NOT CHECKED" }), (@($sources | ForEach-Object { Get-SafeUrl -Url $_.Location }) -join ', ')),
            ('           {0}' -f $stageText),
            ('Name:      {0}' -f $(if ($newName) { $newName } else { 'the one in the answer file, or random' })),
            ('Domain:    {0}' -f $(if ($domain) { '{0}, with {1} ({2})' -f $domain.Domain, $domain.Credential.UserName, $(if ($domain.Checked) { 'checked' } else { 'NOT CHECKED' }) } else { 'none' })),
            ('Startup:   {0}' -f $(if ($firstBoot) { '{0} ({1:N1} MB)' -f $FirstBootScript, ($firstBoot.Size / 1MB) } else { 'no first boot script' })),
            ('Wi-Fi:     {0}' -f $(if ($windowsWifi.Count -gt 0) { @($windowsWifi | ForEach-Object { $_.Name }) -join ', ' } elseif ($wifi -and $keepsWifi) { 'the one that this Windows is using' } else { 'none for the new Windows' })),
            ('WinPE:     {0}' -f $(if ($bootImage) { 'next startup, from this disk' } else { 'must be booted by hand' })))) {
        Write-Host "    $line"
        Write-InstallLog -Level DEBUG -Message $line
    }
    if (-not $request.Cmdlet.ShouldProcess("disk $($target.Disk.Number)", "Prepare the reinstallation ($($plan.Action))")) { Write-InstallLog -Message 'Simulation: nothing was changed.'; return }
    $isFormat = $plan.Action -eq 'Format'
    $question = if ($isFormat) { "After the restart, ALL the data on disk $($target.Disk.Number) WILL BE ERASED without asking again." } else { 'After the restart, this Windows will move to Windows.old without asking again.' }
    if ($DiskMode -eq 'Menu') { $confirmed = Confirm-ByWord -Message $question -Word $(if ($isFormat) { 'ERASE' } else { 'YES' }) }
    else {
        Write-InstallLog -Level WARN -Message "DiskMode is $DiskMode. $question"
        $confirmed = Wait-Countdown -Seconds $CountdownSec
    }
    if (-not $confirmed) { Stop-Install -Code 10018 -Message 'Canceled by the user. Nothing was changed.' }

    # --- This Windows is modified from here on (everything can be undone with -Cancel) ---
    $changed = $true
    # Previous preparation, if any. Without its partition, the disk is not as it was when the place of the image was chosen.
    $stage = $plan.Stage
    if (Undo-ImagePartition -Letter $target.Letter) {
        $target = Get-CurrentTarget
        if ($stage) { $stage = Resolve-ImageStage -Target $target -Plan $plan -Source $sources }
        if ($plan.Stage -and -not $stage) { Stop-Install -Code 10016 -Message 'After undoing the previous preparation there is no place for the image. Run the script again' }
    }
    # Also resumes BitLocker if that preparation suspended it: below, it is suspended and written down again.
    Undo-Preparation -Letter $target.Letter
    $folder = Get-PreparedDirectory -Letter $target.Letter
    $image = if ($stage) { Save-PreparedImage -Target $target -Stage $stage -Source $sources -FirstBoot $firstBoot } else { $null }
    if ($image -and $domain) { Assert-DomainEdition -Source $image }
    Write-ProtectedFile -Directory $folder -Name 'install' -Text (ConvertTo-PreparedText -Target $target -Plan $plan -Source $sources -Name $newName -Join $domain -WifiProfile $wifi -RootCertificate @(if (-not $image) { Get-PublicRoot -Source $sources }) -Image $image)
    Assert-PreparedAnswer -Directory $folder -Letter $target.Letter -Plan $plan -Name $newName -Join $domain -Image $image
    $scriptFolder = if ($bootImage) { Install-LocalBoot -Letter $target.Letter -BootImage $bootImage } else { '' }
    $local = Copy-PreparedScript -Target $target -ConfigFile $ConfigPath -AnswerFile $answerFile -Folder $scriptFolder -SkipFirstBoot:([bool]$image)
    if (-not $scriptFolder) { Write-OtherScriptWarning -Target $target }
    if (Suspend-TargetBitLocker -Letter $target.Letter -RebootCount $BitLockerRebootCount) { [IO.File]::WriteAllText((Join-Path $folder 'bitlocker.txt'), 'BitLocker was suspended by Start-WinReinstall.ps1.') }
    Write-InstallLog -Level OK -Message "Reinstallation prepared. It is valid for $PreparedMaxAgeHours hours. To undo it: Start-WinReinstall.ps1 -Cancel"
    if (-not $local -or (-not $image -and @($sources | Where-Object { $_.Type -eq 'Media' }).Count -gt 0)) { Write-InstallLog -Level WARN -Message 'Leave the installation media connected: WinPE needs it.' }
    if ($domain -and $wifi -and -not $keepsWifi) { Write-InstallLog -Level WARN -Message 'The new Windows will not know the Wi-Fi network. Connect it after the first sign-in: the computer joins the domain when it has a network.' }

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
