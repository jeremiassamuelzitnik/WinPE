Win-Install 1.7.2 - Windows 10/11 installation from WinPE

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
4. If the image comes from an HTTPS server with your own CA or a self-signed
   certificate, copy that certificate to Media\scripts\certs.
5. Copy Media\scripts to the root of the media.
6. Follow the tests in section 8 of the guide.

Fixed in 1.7.2
- An SMB server could be skipped with "does not respond within 8 s", without
  asking for credentials, although "net use" could reach it. The script now
  always tries the real connection. Version 1.7.1 did not fix this completely.

New in 1.7.0
- WinPE asks for the user name and password if the web server or the share
  requires them, also in unattended mode.
- Only secure connections are accepted by default: HTTPS with a valid
  certificate, and encrypted SMB. To change it: RequireSecureConnection.

Never copy the private signing key, or the private key of a server certificate,
to the installation media.
