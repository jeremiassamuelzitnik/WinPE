Win-Install 2.2.1 - Windows 10/11 installation from WinPE

START HERE: Docs\Win-Install Guide.pdf

WARNING: this package can erase disks. Test it on a virtual machine first.

Docs\      Implementation and test guide
Builder\   New-CustomWinPE.ps1 - builds the bootable ISO or USB drive
Signing\   Manage-ImageSigning.ps1 - creates keys and signs images
Media\     Copy the "scripts" folder to the root of the installation media
           Win-Install.ps1        - runs in WinPE and installs Windows
           Start-WinReinstall.ps1 - runs in the Windows to be replaced
           FirstBoot.ps1          - runs once in the new Windows (optional)
Tests\     Automated tests (Pester 4.10.1)

New in 2.2.1
- Faster checks: the hash of the images and of boot.wim, the log, the headers of
  the web servers, and the drivers of the builder are now read with .NET instead
  of with PowerShell commands, with the same results. The gain has not been
  measured yet. Downloads still use curl.exe.
- Fixed: a web download could continue a file left by an interrupted
  installation, and use the wrong image if there was no hash or signature.
- Fixed: after preparing a reinstallation twice, -Cancel did not resume
  BitLocker.
- Fixed: with ImageSignaturePath in a subfolder next to the script, the
  signatures were not copied when the script moved to RAM or to the disk.
- Fixed: the exit code of a simulation (-WhatIf) that runs from RAM, and the
  speed limit when a Google Drive link is checked.

New in 2.2.0
- Signatures in Internxt: install.wim.sig.json is now looked for in the same
  shared folder as the image. If it is not there, or the link is to one file,
  it is looked for next to the script, as before.
- Google Drive: ImageUrl accepts share links to a file or to a folder, with the
  same functions as Internxt, also for signatures.
- ImageSignaturePath accepts share links of both services.

New in 2.1.0
- ImagePath, ImageUrl, and ImageSmbPath accept one place or a list, and each
  place can be a file or a folder. If a source has several images, the script
  asks which one to use.
- Internxt: links to folders also work, and not only links to files.
- Start-WinReinstall.ps1 asks for the edition only once. In 2.0.0 it asked again
  after the download if the image and Windows gave it different names, as with
  "Windows 10 Enterprise LTSC 2021" and "Windows 10 Enterprise LTSC".

Quick path
1. Build WinPE with Builder\New-CustomWinPE.ps1.
2. Prepare the Windows image and, optionally, sign it.
3. Edit Media\scripts\Win-Install.json.
4. If the image comes from an HTTPS server with your own CA or a self-signed
   certificate, copy that certificate to Media\scripts\certs. Internxt and
   Google Drive do not need any.
5. Review Media\scripts\FirstBoot.ps1: it installs Chocolatey and several
   applications. Edit its list, or delete the file to run nothing.
6. Copy Media\scripts to the root of the media.
7. Follow the tests in section 10 of the guide.

What it does
- Installs from a menu or unattended, with the image on the media, on an HTTPS
  server, on an SMB share, or in Internxt or Google Drive (share link of a file
  or a folder). Checks the signature or the hash of the image.
- Several images: "ImageUrl": ["https://server/win10.wim", "https://server/images/"]
  With "DiskMode": "Format" or "WindowsOld" nothing is asked: there must be only
  one image, or only one that matches ImageFilter.
- Computer name: the menu shows the serial number and suggests a name.
  In unattended mode, use ComputerName, for example "PC-%SERIAL%".
- Domain join: the technician types the account, and it is checked with a
  domain controller before any disk is modified. The check can be skipped only
  if it cannot be completed. The new Windows joins after the first boot.
- The domain account is stored only on the target disk, encrypted, and is
  deleted after the join. It can still be recovered by whoever has the disk
  before that: use an account that can only join computers.
- Start-WinReinstall.ps1 asks and checks everything from the running Windows,
  and restarts into an unattended installation. To undo it: -Cancel.
  Put WinPE-Custom.iso next to the scripts, or extracted in a subfolder: it is
  mounted automatically. If it is not found, the script asks for its path.
  Image: a .wim or .esd next to that script is used first, and nothing is
  downloaded. Otherwise, the image chosen among those of Win-Install.json is
  downloaded before the restart. To download it in WinPE instead:
  "DownloadImageIn": "WinPE".
  The copy of WinPE that it prepares runs only the scripts and the settings of
  that folder, even if a USB drive or another disk also has a "scripts" folder.
  With "DiskMode": "Format" or "WindowsOld", it does not ask about the disk, and
  a countdown replaces the confirmation word: "Format" ERASES THE DISK.
- First startup: the new Windows runs FirstBoot.ps1 once, as SYSTEM, with the
  files of the "FirstBoot" folder next to it. It also gets the Wi-Fi networks of
  the "wifi" folder and the one used in WinPE ("ConfigureWindowsWifi").
- If the web server does not support partial downloads, the editions are listed
  after the download. If the image is downloaded in WinPE, that script warns and
  asks for the index, without checking it.

The automated tests passed in 2.2.0. In 2.2.1 they have NOT been run yet: run
them before using this version (section 9 of the guide). No complete
installation has been validated yet on real computers or with a real domain. The
downloads from Google Drive, and the signatures in shared folders, were tested
with a server that imitates those services, and not with the real ones. Complete
the tests in the guide before production use.

Never copy the private signing key, or the private key of a server certificate,
to the installation media. Never write the domain account in any file.
