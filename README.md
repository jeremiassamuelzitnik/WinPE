Win-Install 1.6.1 - Windows 10/11 installation from WinPE

START HERE: Docs\Win-Install Guide.pdf

WARNING: this package can erase disks. Test it on a virtual machine first.

Docs\      Implementation and test guide
Builder\   New-CustomWinPE.ps1 - builds the bootable ISO or USB drive
Signing\   Manage-ImageSigning.ps1 - creates keys and signs images
Media\     Copy the "scripts" folder to the root of the installation media
Tests\     Automated tests (Pester 4.10.1)

Quick path
1. Build WinPE with Builder\New-CustomWinPE.ps1.
2. Prepare the Windows image and, optionally, sign it.
3. Edit Media\scripts\Win-Install.json.
4. Copy Media\scripts to the root of the media.
5. Follow the tests in section 8 of the guide.

Never copy the private signing key to the installation media.
