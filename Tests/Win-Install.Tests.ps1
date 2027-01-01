# Tests for Win-Install.ps1. They touch no disk: every storage command is mocked.
# Validated with Pester 4.10.1:  Invoke-Pester .\Win-Install.Tests.ps1

Describe 'Win-Install.ps1' {
    BeforeAll {
        # On computers without the Storage module or DISM, empty functions are created so they can be mocked.
        foreach ($name in 'Get-Disk', 'Get-Partition', 'Get-PhysicalDisk', 'Get-CimInstance', 'Get-CimAssociatedInstance', 'Invoke-CimMethod',
            'Get-WindowsImage', 'Update-HostStorageCache', 'Format-Volume', 'Remove-Partition') {
            if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                Set-Item -Path "function:global:$name" -Value { param($Number, $DiskNumber, $PartitionNumber, $DriveLetter, $ClassName, $Filter, $Namespace, $InputObject, $ResultClassName, $ImagePath, $Index, $Path) }
            }
        }
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        if (-not $env:SystemRoot) { $env:SystemRoot = $env:TEMP }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')

        function New-Raw([int]$Number, [string]$Bus = 'NVMe', [int]$SizeGB = 512, [string]$Serial = "SN$Number") {
            New-Object psobject -Property @{ Number = $Number; BusType = $Bus; Size = $SizeGB * 1GB; FriendlyName = "Disk$Number"; SerialNumber = $Serial; Path = "pnp-$Serial"; UniqueId = $Serial }
        }
        function New-Media([int[]]$Disk) { New-Object psobject -Property @{ DiskNumber = $Disk; Letter = @('E'); Identified = $true; UnknownSize = @(); ScriptPath = '\scripts\Win-Install.ps1' } }
        function New-UnknownMedia([long[]]$Size = @()) { New-Object psobject -Property @{ DiskNumber = @(); Letter = @(); Identified = $false; UnknownSize = $Size; ScriptPath = '\scripts\Win-Install.ps1' } }
        function Get-FailureCode([scriptblock]$Action) {
            $script:ExitCode = 0
            try { & $Action | Out-Null } catch { return $script:ExitCode }
            return 'no error'
        }
        Mock Write-InstallLog { }
        Mock Write-Host { }
        Mock Get-PhysicalDisk { }
        Mock Get-BootSourceLetter { }
        Mock Connect-InstallNetwork { }
        Mock Connect-ImageShare { }
    }

    Context 'Installation media identification' {
        BeforeEach {
            $env:WINPE_MEDIA = 'E:'; $env:SystemDrive = 'X:'
            Mock Find-BootMediaLetter { }
            Mock Test-NetworkBoot { $false }
        }

        It 'maps the script drive to its disk' {
            Mock Get-CimInstance { New-Object psobject -Property @{ DriveType = 2 } } -ParameterFilter { $Filter -like '*E:*' }
            Mock Get-Partition { New-Object psobject -Property @{ DiskNumber = 1 } }
            (Get-InstallMedia -ScriptDirectory 'E:\scripts').DiskNumber | Should -Be 1
        }
        It 'does not abort if the disk is unknown, and keeps the letter to read files' {
            Mock Get-CimInstance { New-Object psobject -Property @{ DriveType = 3; Size = 64GB } } -ParameterFilter { $Filter -like '*E:*' }
            Mock Get-Partition { throw 'does not exist' }
            Mock Get-CimAssociatedInstance { }
            $media = Get-InstallMedia -ScriptDirectory 'E:\scripts'
            $media.Identified | Should -Be $false
            $media.Letter | Should -Be 'E'
            $media.UnknownSize | Should -Be 64GB
        }
        It 'does not abort if the media is gone or the script runs from <Path>' -TestCases @(@{ Path = 'E:\scripts' }, @{ Path = 'X:\scripts' }, @{ Path = '\\server\share' }) {
            param($Path)
            $env:WINPE_MEDIA = ''
            Mock Get-CimInstance { }
            Mock Get-CimInstance { } -ParameterFilter { $Filter -like '*E:*' }
            $media = Get-InstallMedia -ScriptDirectory $Path
            $media.Identified | Should -Be $false
            $media.Letter.Count | Should -Be 0
        }
        It 'accepts a CD or ISO with no disk to protect' {
            Mock Get-CimInstance { New-Object psobject -Property @{ DriveType = 5 } } -ParameterFilter { $Filter -like '*E:*' }
            $media = Get-InstallMedia -ScriptDirectory 'E:\scripts'
            $media.DiskNumber.Count | Should -Be 0
            $media.Letter | Should -Be 'E'
        }
    }

    Context 'The installation media is never selected' {
        It 'only disk = media (<Bus>): aborts in all three modes' -TestCases @(@{ Bus = 'USB' }, @{ Bus = 'NVMe' }, @{ Bus = 'SATA' }) {
            param($Bus)
            Mock Get-Disk { New-Raw -Number 0 -Bus $Bus }
            $inventory = @(Get-DiskInventory -Media (New-Media 0))
            foreach ($DiskMode in 'Format', 'WindowsOld') { Get-FailureCode { Get-UnattendedPlan -Inventory $inventory } | Should -Be 10005 }
            Get-FailureCode { Show-InstallMenu -Inventory $inventory } | Should -Be 10005
        }
        It 'not even if its number is requested with -DiskNumber' {
            Mock Get-Disk { New-Raw 0; New-Raw 1 }
            $inventory = @(Get-DiskInventory -Media (New-Media 1))
            $DiskNumber = 1
            Get-FailureCode { Select-TargetDisk -Inventory $inventory } | Should -Be 10005
        }
        It 'with an internal disk and the media, selects the internal one' {
            Mock Get-Disk { New-Raw 0 'USB'; New-Raw 1 }
            (Select-TargetDisk -Inventory @(Get-DiskInventory -Media (New-Media 0))).Number | Should -Be 1
        }
        It 'rules out other USB disks even if they are not the media' {
            Mock Get-Disk { New-Raw 0 'USB'; New-Raw 1 'USB' }
            $inventory = @(Get-DiskInventory -Media (New-Media 0))
            Get-FailureCode { Select-TargetDisk -Inventory $inventory } | Should -Be 10005
        }
        It 'aborts with no disks' { Get-FailureCode { Assert-TargetAvailable -Inventory @() } | Should -Be 10005 }
    }

    Context 'Virtual machine: WinPE from an ISO and a single VHDX' {
        BeforeEach {
            $env:WINPE_MEDIA = ''; $env:SystemDrive = 'X:'
            Mock Test-NetworkBoot { $false }
            Mock Get-BootSourceLetter { }
            Mock Get-CimAssociatedInstance { }
            Mock Get-Disk { New-Raw 0 'SAS' 127 }
            Mock Get-Partition { New-Object psobject -Property @{ DiskNumber = 0; DriveLetter = 'C' } }
            Mock Get-CimInstance {
                $drives = @((New-Object psobject -Property @{ DeviceID = 'C:'; DriveType = 3; Size = 126GB }), (New-Object psobject -Property @{ DeviceID = 'D:'; DriveType = 5; Size = 1GB }))
                if ($Filter) { $drives | Where-Object { $Filter -like "*$($_.DeviceID)*" } } else { $drives }
            }
            Mock Test-VolumeFile { $true }   # Both the ISO and the VHDX have boot.wim and a copy of the script
        }
        It 'script in <Path>: the VHDX is a valid target' -TestCases @(@{ Path = 'X:\scripts' }, @{ Path = '\\server\share' }, @{ Path = 'D:\scripts' }) {
            param($Path)
            $media = Get-InstallMedia -ScriptDirectory $Path
            $media.Identified | Should -Be $true
            (Select-TargetDisk -Inventory @(Get-DiskInventory -Media $media)).Number | Should -Be 0
        }
        It 'ignores a wrong boot source in the registry' {
            Mock Get-BootSourceLetter { 'C:\' }
            Mock Test-VolumeFile { $Letter -eq 'D' }
            $media = Get-InstallMedia -ScriptDirectory 'X:\scripts'
            (Select-TargetDisk -Inventory @(Get-DiskInventory -Media $media)).Number | Should -Be 0
        }
        It 'script run from the VHDX itself: it is not formatted' {
            $inventory = @(Get-DiskInventory -Media (Get-InstallMedia -ScriptDirectory 'C:\scripts'))
            Get-FailureCode { Select-TargetDisk -Inventory $inventory } | Should -Be 10005
            $inventory[0].Reason | Should -Match 'contains this script'
        }
    }

    Context 'Installation media not found' {
        BeforeEach { Mock Find-DiskFile { '' } }

        It 'continues and selects the internal disk' {
            Mock Get-Disk { New-Raw 0; New-Raw 1 'USB' }
            (Select-TargetDisk -Inventory @(Get-DiskInventory -Media (New-UnknownMedia))).Number | Should -Be 0
        }
        It 'does not use <Bus> even if it is in AllowedBusType' -TestCases @(@{ Bus = 'SD' }, @{ Bus = 'MMC' }) {
            param($Bus)
            $AllowedBusType = @('NVMe', 'SD', 'MMC')
            Mock Get-Disk { New-Raw 0 $Bus }
            $inventory = @(Get-DiskInventory -Media (New-UnknownMedia))
            Get-FailureCode { Select-TargetDisk -Inventory $inventory } | Should -Be 10005
        }
        It 'does not use a disk that contains media files' {
            Mock Get-Disk { New-Raw 0; New-Raw 1 }
            Mock Find-DiskFile { if ($Number -eq 0) { 'C:\sources\boot.wim' } }
            (Select-TargetDisk -Inventory @(Get-DiskInventory -Media (New-UnknownMedia))).Number | Should -Be 1
        }
        It 'does not use a disk the same size as the unidentified volume' {
            Mock Get-Disk { New-Raw 0 'SATA' 500; New-Raw 1 'SATA' 1000 }
            (Select-TargetDisk -Inventory @(Get-DiskInventory -Media (New-UnknownMedia 499GB))).Number | Should -Be 1
        }
        It 'diskpart does not run on possible media either' {
            Mock Get-Disk { New-Raw 0 }
            Mock Find-DiskFile { 'C:\sources\boot.wim' }
            Mock Get-InstallMedia { New-UnknownMedia }
            Mock Invoke-Tool { }
            $target = New-Object psobject -Property @{ Number = 0; Fingerprint = (Get-DiskFingerprint -Disk (New-Raw 0)) }
            Get-FailureCode { Invoke-DiskPart -Disk $target -Command 'clean' } | Should -Be 10007
            Assert-MockCalled Invoke-Tool -Times 0 -Exactly -Scope It
        }
        It 'without media, the image comes from the URL' {
            $ImagePath = '\sources\install.wim'; $ImageUrl = 'https://s/a.wim'
            Mock Test-UrlImage { 5GB }
            @(Resolve-ImageSource -Media (New-UnknownMedia))[0].Type | Should -Be 'Url'
        }
    }

    Context 'Last line of defense before modifying a disk' {
        BeforeEach {
            Mock Invoke-Tool { New-Object psobject -Property @{ ExitCode = 0; Output = @() } }
            Mock Get-InstallMedia { New-Media 1 }
            $target = New-Object psobject -Property @{ Number = 0; Fingerprint = (Get-DiskFingerprint -Disk (New-Raw 0)) }
        }
        It 'runs diskpart if everything matches' {
            Mock Get-Disk { New-Raw 0 }
            Invoke-DiskPart -Disk $target -Command 'clean'
            Assert-MockCalled Invoke-Tool -Times 1 -Exactly -Scope It
        }
        It 'does not run it if the disk became the media' {
            Mock Get-Disk { New-Raw 0 }
            Mock Get-InstallMedia { New-Media 0 }
            Get-FailureCode { Invoke-DiskPart -Disk $target -Command 'clean' } | Should -Be 10007
            Assert-MockCalled Invoke-Tool -Times 0 -Exactly -Scope It
        }
        It 'does not run it if that number now belongs to another disk' {
            Mock Get-Disk { New-Raw -Number 0 -Serial 'OTHER' }
            Get-FailureCode { Invoke-DiskPart -Disk $target -Command 'clean' } | Should -Be 10007
            Assert-MockCalled Invoke-Tool -Times 0 -Exactly -Scope It
        }
        It 'does not run it in simulation' {
            Mock Get-Disk { New-Raw 0 }
            $WhatIfPreference = $true
            Get-FailureCode { Invoke-DiskPart -Disk $target -Command 'clean' } | Should -Be 10007
            $WhatIfPreference = $false
            Assert-MockCalled Invoke-Tool -Times 0 -Exactly -Scope It
        }
    }

    Context 'Several disks' {
        BeforeEach {
            Mock Get-Disk { New-Raw 0 'SATA' 2000; New-Raw 1 'NVMe' 1000; New-Raw 2 'NVMe' 512 }
            $inventory = @(Get-DiskInventory -Media (New-Media 9))
        }
        It 'Abort: does not guess' { Get-FailureCode { Select-TargetDisk -Inventory $inventory } | Should -Be 10006 }
        It 'PreferSsd: smallest NVMe' { $MultipleDiskPolicy = 'PreferSsd'; (Select-TargetDisk -Inventory $inventory).Number | Should -Be 2 }
        It 'WindowsOld: the one with Windows' {
            $DiskMode = 'WindowsOld'
            (Select-TargetDisk -Inventory $inventory -WindowsByDisk @{ 0 = @('x'); 1 = @(); 2 = @() }).Number | Should -Be 0
        }
    }

    Context 'SSD and overprovisioning' {
        It 'MediaType <Media>, speed <Speed> -> SSD <Expected>' -TestCases @(
            @{ Media = 'SSD'; Speed = 0; Expected = $true }, @{ Media = 'HDD'; Speed = 7200; Expected = $false },
            @{ Media = 'Unspecified'; Speed = 0; Expected = $true }, @{ Media = 'Unspecified'; Speed = 4294967295; Expected = $false }) {
            param($Media, $Speed, $Expected)
            Mock Get-PhysicalDisk { New-Object psobject -Property @{ DeviceId = '0'; MediaType = $Media; SpindleSpeed = $Speed } }
            Test-SolidState -Disk (New-Raw 0 'SATA') | Should -Be $Expected
        }
        It 'the reserve is on by default' {
            $command = Get-Command (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
            $command.ScriptBlock.Ast.ParamBlock.Parameters.Where({ $_.Name.VariablePath.UserPath -eq 'SsdOverprovision' })[0].DefaultValue.Extent.Text | Should -Be '$true'
        }
        It 'reserves space only if it is an SSD and it was requested' {
            $ssd = New-Object psobject -Property @{ IsSsd = $true; Size = 1000GB }
            $hdd = New-Object psobject -Property @{ IsSsd = $false; Size = 1000GB }
            Get-ReserveMB -Disk $ssd -Enabled $true | Should -Be 102400
            Get-ReserveMB -Disk $ssd -Enabled $false | Should -Be 0
            Get-ReserveMB -Disk $hdd -Enabled $true | Should -Be 0
        }
        It 'the partitions plus the reserve fit on the disk' {
            $disk = New-Object psobject -Property @{ IsSsd = $true; Size = 512110190592 }
            $reserve = Get-ReserveMB -Disk $disk -Enabled $true
            $layout = @(Get-DiskPartLayout -WindowsMB (Get-WindowsPartitionMB -Disk $disk -ReserveMB $reserve) -SystemLetter S -WindowsLetter W -RecoveryLetter R)
            $used = ($layout | ForEach-Object { if ($_ -match 'size=(\d+)') { [int]$Matches[1] } } | Measure-Object -Sum).Sum
            ($used + $reserve) | Should -BeLessThan ($disk.Size / 1MB)
            ($disk.Size / 1MB - $used) / ($disk.Size / 1MB) | Should -BeGreaterThan 0.1
        }
    }

    Context 'Hash' {
        BeforeAll { $file = Join-Path $TestDrive 'a.wim'; [IO.File]::WriteAllText($file, 'MSWIM content') }
        It 'accepts <Algorithm>' -TestCases @(@{ Algorithm = 'MD5' }, @{ Algorithm = 'SHA1' }, @{ Algorithm = 'SHA256' }, @{ Algorithm = 'SHA384' }, @{ Algorithm = 'SHA512' }) {
            param($Algorithm)
            $file = Join-Path $TestDrive 'a.wim'
            $ImageHash = @((Get-FileHash -LiteralPath $file -Algorithm $Algorithm).Hash.ToLower())
            Get-FailureCode { Assert-ImageHash -Path $file } | Should -Be 'no error'
        }
        It 'rejects a wrong one and accepts if any in the list matches' {
            $file = Join-Path $TestDrive 'a.wim'
            $ImageHash = @('0' * 64)
            Get-FailureCode { Assert-ImageHash -Path $file } | Should -Be 10009
            $ImageHash = @(('0' * 64), (Get-FileHash -LiteralPath $file -Algorithm SHA1).Hash)
            Get-FailureCode { Assert-ImageHash -Path $file } | Should -Be 'no error'
        }
    }

    Context 'Hash without Get-FileHash' {
        It '<Algorithm>: the same result, also with an empty file and around the size of each read' -TestCases @('MD5', 'SHA1', 'SHA256', 'SHA384', 'SHA512' | ForEach-Object { @{ Algorithm = $_ } }) {
            param($Algorithm)
            $file = Join-Path $TestDrive 'h.bin'
            foreach ($length in 0, 1, (1MB - 1), 1MB, (1MB + 1), (3MB + 7)) {
                $data = New-Object byte[] $length
                (New-Object Random 5).NextBytes($data)
                [IO.File]::WriteAllBytes($file, $data)
                Get-HashText -Path $file -Algorithm $Algorithm | Should -BeExactly (Get-FileHash -LiteralPath $file -Algorithm $Algorithm).Hash
            }
        }
        It 'a file that is not there is an error' { { Get-HashText -Path (Join-Path $TestDrive 'missing.bin') } | Should -Throw }
        It 'the code is the same in the three scripts' {
            $pattern = '(?s)#region File hash \(this block.*?#endregion'
            $own = [regex]::Match([IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')), $pattern).Value
            $own | Should -Not -BeNullOrEmpty
            foreach ($other in '..\Builder\New-CustomWinPE.ps1', '..\Signing\Manage-ImageSigning.ps1') {
                [regex]::Match([IO.File]::ReadAllText((Join-Path $PSScriptRoot $other)), $pattern).Value | Should -BeExactly $own
            }
        }
    }

    Context 'Obfuscated credentials' {
        It 'recovers a user name and password with special characters' {
            $secure = New-Object Security.SecureString
            'p"á\ñ:$ `x'.ToCharArray() | ForEach-Object { $secure.AppendChar($_) }
            $text = ConvertTo-ObfuscatedCredential -Credential (New-Object Management.Automation.PSCredential('DOM\user1', $secure)) -Key 'k'
            $text | Should -Not -Match 'user1'
            $result = ConvertFrom-ObfuscatedCredential -Text $text -Key 'k'
            $result.UserName | Should -Be 'DOM\user1'
            $result.GetNetworkCredential().Password | Should -BeExactly 'p"á\ñ:$ `x'
            Get-FailureCode { ConvertFrom-ObfuscatedCredential -Text $text -Key 'other' } | Should -Be 10002
        }
    }

    Context 'JSON configuration' {
        It '<Case>' -TestCases @(
            @{ Case = 'accepts comments and valid values'; Json = '{ "_note": "x", "DiskMode": "Format" }'; Expected = 'no error' }
            @{ Case = 'rejects unknown names'; Json = '{ "DiskMod": "Format" }'; Expected = 10002 }
            @{ Case = 'rejects single backslashes'; Json = '{ "ImagePath": "\new\boot.wim" }'; Expected = 10002 }) {
            param($Case, $Json, $Expected)
            $file = Join-Path $TestDrive 'c.json'
            [IO.File]::WriteAllText($file, $Json)
            Get-FailureCode { Import-InstallConfig -Path $file -AllowedName 'DiskMode', 'ImagePath' } | Should -Be $Expected
        }
    }

    Context 'Image priority' {
        BeforeEach {
            $media = New-Media 1
            $ImagePath = '\sources\install.wim'; $ImageUrl = 'https://s/a.wim'; $ImageSmbPath = '\\s\r\a.wim'
            Mock Get-ImageDetail { New-Object psobject -Property @{ Index = 1; Name = 'W'; Version = '10'; ExpandedSize = 15GB } }
            Mock Get-Item { New-Object psobject -Property @{ Length = 5GB } }
            Mock Assert-ImageHash { }
            Mock Test-UrlImage { 5GB }
        }
        It 'the media wins and the network is not queried' {
            Mock Test-Path { $true }
            (@(Resolve-ImageSource -Media $media) | ForEach-Object { $_.Type }) -join ',' | Should -Be 'Media'
            Assert-MockCalled Test-UrlImage -Times 0 -Exactly -Scope It
            Assert-MockCalled Connect-InstallNetwork -Times 0 -Exactly -Scope It
        }
        It 'no image on the media: URL, then SMB' {
            Mock Test-Path { $LiteralPath -notlike 'E:*' -and $PathType -ne 'Container' }
            (@(Resolve-ImageSource -Media $media) | ForEach-Object { $_.Type }) -join ',' | Should -Be 'Url,Smb'
        }
        It 'sets up the network once, only when a network source is reached' {
            Mock Test-Path { $false }
            @(Resolve-ImageSource -Media $media)[0].Type | Should -Be 'Url'
            Assert-MockCalled Connect-InstallNetwork -Times 1 -Exactly -Scope It
        }
        It 'ImageSourceOrder: <Order> -> <Expected>' -TestCases @(
            @{ Order = @('Smb', 'Url', 'Media'); Expected = 'Smb,Url,Media' }, @{ Order = @('Url', 'Media'); Expected = 'Url,Media' }, @{ Order = @('Url'); Expected = 'Url' }) {
            param($Order, $Expected)
            $ImageSourceOrder = $Order
            Mock Test-Path { $PathType -ne 'Container' }
            (@(Resolve-ImageSource -Media $media) | ForEach-Object { $_.Type }) -join ',' | Should -Be $Expected
        }
        It 'a media fallback is used in place and never deleted' {
            $file = Join-Path $TestDrive 'media.wim'; [IO.File]::WriteAllText($file, 'MSWIM')
            Mock Save-UrlImage { Stop-Install -Code 10013 -Message 'x' }
            $url = New-Object psobject -Property @{ Type = 'Url'; Location = 'http://s/a.wim'; Verified = $false; Trust = $null; Detail = $null }
            $local = New-Object psobject -Property @{ Type = 'Media'; Location = $file; Verified = $false; Trust = $null; Detail = 'd' }
            (Get-SourceImage -Source $url, $local -Directory $TestDrive).Path | Should -Be $file
            Mock Assert-ImageHash { Stop-Install -Code 10009 -Message 'x' }
            Get-FailureCode { Get-SourceImage -Source $local -Directory $TestDrive } | Should -Be 10009
            [IO.File]::Exists($file) | Should -Be $true
        }
        It 'hash mismatch on the media: moves on to the URL' {
            Mock Test-Path { $true }
            Mock Assert-ImageHash { Stop-Install -Code 10009 -Message 'x' }
            @(Resolve-ImageSource -Media $media)[0].Type | Should -Be 'Url'
        }
        It 'none available: aborts' {
            Mock Test-Path { $false }
            Mock Test-UrlImage { Stop-Install -Code 10008 -Message 'x' }
            Get-FailureCode { Resolve-ImageSource -Media $media } | Should -Be 10008
        }
    }

    Context 'Windows.old' {
        It 'moves only the Windows folders, keeps the previous Windows.old, and can be undone' {
            $root = Join-Path $TestDrive 'c'
            foreach ($name in 'Windows', 'Users', 'Data', 'Windows.old') { [void][IO.Directory]::CreateDirectory((Join-Path $root $name)) }
            [IO.File]::WriteAllText((Join-Path (Join-Path $root 'Windows') 'original.txt'), 'x')
            Move-WindowsToOld -Root $root
            Test-Path (Join-Path $root 'Windows') | Should -Be $false
            Test-Path (Join-Path $root 'Data') | Should -Be $true
            Test-Path (Join-Path $root 'Windows.old.000') | Should -Be $true
            Test-Path (Join-Path (Join-Path $root 'Windows.old') 'Users') | Should -Be $true

            [void][IO.Directory]::CreateDirectory((Join-Path $root 'Windows'))   # Partially applied image
            Restore-WindowsFromOld
            Test-Path (Join-Path (Join-Path $root 'Windows') 'original.txt') | Should -Be $true
            Test-Path (Join-Path $root 'Users') | Should -Be $true
            Test-Path (Join-Path $root 'Windows.old') | Should -Be $false
        }
    }

    Context 'Answer file' {
        It 'the included unattend.xml is valid' {
            Get-FailureCode { Assert-UnattendFile -Path (Join-Path $PSScriptRoot '..\Media\scripts\unattend.xml') } | Should -Be 'no error'
        }
        It 'rejects <Case>' -TestCases @(
            @{ Case = 'malformed XML'; Xml = '<unattend' }
            @{ Case = 'another kind of XML'; Xml = '<profile/>' }
            @{ Case = 'windowsPE only'; Xml = '<unattend xmlns="urn:schemas-microsoft-com:unattend"><settings pass="windowsPE"/></unattend>' }) {
            param($Case, $Xml)
            $file = Join-Path $TestDrive 'u.xml'
            [IO.File]::WriteAllText($file, $Xml)
            Get-FailureCode { Assert-UnattendFile -Path $file } | Should -Be 10002
        }
        It 'reads the image state and always unloads the registry hive' {
            Mock Invoke-Tool { New-Object psobject -Property @{ ExitCode = 0; Output = @('    ImageState    REG_SZ    IMAGE_STATE_COMPLETE') } }
            Get-OfflineImageState -WindowsLetter W | Should -Be 'IMAGE_STATE_COMPLETE'
            Assert-MockCalled Invoke-Tool -Times 1 -Exactly -Scope It -ParameterFilter { $ArgumentList[0] -eq 'unload' }
        }
    }
}

Describe 'AdminScript in unattend.xml' {
    BeforeAll {
        foreach ($name in 'Get-LocalUser', 'Rename-LocalUser', 'Enable-LocalUser', 'Set-LocalUser', 'Unregister-ScheduledTask', 'Get-ScheduledTask', 'sc.exe') {
            if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) {
                Set-Item -Path "function:global:$name" -Value { param($SID, $NewName, $PasswordNeverExpires, $TaskName, $Confirm) }
            }
        }
        if (-not $env:SystemRoot) { $env:SystemRoot = [IO.Path]::GetTempPath() }
        $xml = New-Object Xml.XmlDocument
        $xml.Load((Join-Path $PSScriptRoot '..\Media\scripts\unattend.xml'))
        $file = Join-Path $TestDrive 'admin.ps1'
        [IO.File]::WriteAllText($file, $xml.GetElementsByTagName('AdminScript').Item(0).InnerText, (New-Object Text.UTF8Encoding($true)))
        . $file -Stage LoadOnly
        $AnswerFile = Join-Path (Join-Path $TestDrive 'Unattend') 'Unattend.xml'
        $ScriptFile = Join-Path $TestDrive 'final.ps1'
        function New-User([string]$Name, [int]$Rid, [bool]$Enabled) { New-Object psobject -Property @{ Name = $Name; SID = "S-1-5-21-1-2-3-$Rid"; Enabled = $Enabled } }
        Mock Write-AdminLog { }
        Mock Rename-LocalUser { }
        Mock Enable-LocalUser { }
        Mock Set-LocalUser { }
        Mock Unregister-ScheduledTask { }
        Mock Register-FinalCheck { }
        Mock Get-ScheduledTask { 'task' }
        Mock Disable-Updates { }
        Mock Restore-Updates { }
        Mock Enable-NetworkDevice { }
        Mock Test-Path { $false } -ParameterFilter { $LiteralPath -eq $StateKey }
        Mock Set-QuietFirstLogon { }
        Mock Set-AutoLogon { }
        Mock Start-Sleep { }
        Mock Restart-Device { }
        Mock Get-ImageLanguage { 'es-MX' }
        Mock Get-LocalUser { New-User 'Guest' 501 $false; New-User 'Administrator' 500 $false }
    }
    BeforeEach { Remove-Item -LiteralPath $AnswerFile -Force -ErrorAction SilentlyContinue }

    It 'selects by SID, renames, and enables without touching the password' {
        Set-BuiltinAdmin | Should -Be $true
        Assert-MockCalled Rename-LocalUser -Times 1 -Exactly -Scope It -ParameterFilter { "$SID" -like '*-500' -and $NewName -eq 'admin' }
        Assert-MockCalled Enable-LocalUser -Times 1 -Exactly -Scope It -ParameterFilter { "$SID" -like '*-500' }
    }
    It 'sign-in code <Code> with a blank password -> <Expected>' -TestCases @(
        @{ Code = 0; Expected = $true }, @{ Code = 1327; Expected = $true }, @{ Code = 1326; Expected = $false }, @{ Code = 1909; Expected = $false }) {
        param($Code, $Expected)
        Mock Get-BlankLogonResult { $Code }
        Test-BlankPassword | Should -Be $Expected
    }
    It 'if it cannot be checked, assumes there is a password' {
        Mock Get-BlankLogonResult { throw 'x' }
        Test-BlankPassword | Should -Be $false
    }
    It 'no password: generates the answers and the automatic sign-in' {
        Mock Test-BlankPassword { $true }
        Invoke-Specialize
        $answer = [xml][IO.File]::ReadAllText($AnswerFile)
        $answer.GetElementsByTagName('Username').Item(0).InnerText | Should -Be 'admin'
        $answer.GetElementsByTagName('UILanguage').Item(0).InnerText | Should -Be 'es-MX'
        $answer.GetElementsByTagName('LocalAccount').Count | Should -Be 0
        Assert-MockCalled Set-AutoLogon -Times 1 -Exactly -Scope It
    }
    It 'with a password: writes none' {
        Mock Test-BlankPassword { $false }
        Invoke-Specialize
        Test-Path -LiteralPath $AnswerFile | Should -Be $false
        Assert-MockCalled Set-AutoLogon -Times 0 -Exactly -Scope It
        $static = New-Object Xml.XmlDocument
        $static.Load((Join-Path $PSScriptRoot '..\Media\scripts\unattend.xml'))
        $static.GetElementsByTagName('AdministratorPassword').Count | Should -Be 0
    }
    It 'registers the domain join only if there is an account for it (<Present>)' -TestCases @(@{ Present = $true }, @{ Present = $false }) {
        param($Present)
        Mock Test-Path { $Present } -ParameterFilter { $LiteralPath -like '*domain.dat' }
        Mock Register-SetupTask { }
        Register-DomainJoin
        Assert-MockCalled Register-SetupTask -Times ([int]$Present) -Exactly -Scope It -ParameterFilter { $Name -eq 'Win-Install-Domain' -and $Element -eq 'DomainScript' -and $FileStage -eq 'Join' }
    }
    It 'the first startup tasks are registered only if they have something to do (<Present>)' -TestCases @(@{ Present = $true }, @{ Present = $false }) {
        param($Present)
        Mock Test-Path { $Present } -ParameterFilter { $LiteralPath -like '*wifi.dat' -or $LiteralPath -like '*FirstBoot' }
        Mock Register-SetupTask { }
        Register-LaterTask
        Assert-MockCalled Register-SetupTask -Times (2 * [int]$Present) -Exactly -Scope It
        Assert-MockCalled Register-SetupTask -Times ([int]$Present) -Exactly -Scope It -ParameterFilter { $Name -eq 'Win-Install-FirstBoot' -and $Element -eq 'TaskScript' }
    }
    It 'final check: <Case>' -TestCases @(
        @{ Case = 'all good, does not restart'; Changed = $false; Blank = $true; Session = $true; Restart = 0 }
        @{ Case = 'account disabled by OOBE, restarts once'; Changed = $true; Blank = $true; Session = $false; Restart = 1 }
        @{ Case = 'with a password and the account enabled, does not restart'; Changed = $false; Blank = $false; Session = $false; Restart = 0 }) {
        param($Case, $Changed, $Blank, $Session, $Restart)
        Mock Test-SetupRunning { $false }
        Mock Set-BuiltinAdmin { $Changed }
        Mock Test-BlankPassword { $Blank }
        Mock Test-UserSession { $Session }
        Invoke-Final
        Assert-MockCalled Restart-Device -Times $Restart -Exactly -Scope It
        Assert-MockCalled Unregister-ScheduledTask -Times 1 -Exactly -Scope It
    }
    It 'final check: if OOBE has not finished, restores the network and tries again later' {
        Mock Wait-SetupEnd { $false }
        Invoke-Final
        Assert-MockCalled Restore-Updates -Times 1 -Exactly -Scope It
        Assert-MockCalled Restart-Device -Times 0 -Exactly -Scope It
        Assert-MockCalled Unregister-ScheduledTask -Times 0 -Exactly -Scope It
    }
}

Describe 'Script relocation to RAM' {
    BeforeAll {
        foreach ($name in 'Get-Disk', 'Get-Partition', 'Get-CimInstance') {
            if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($Number, $DiskNumber, $ClassName, $Filter) } }
        }
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { }
    }
    BeforeEach {
        $env:SystemDrive = 'X:'
        Mock Resolve-DriveLetter { New-Object psobject -Property @{ Kind = 'Disk'; Number = 0 } }
        Mock Get-Disk { New-Object psobject -Property @{ BusType = 'SAS' } }
        Mock Find-BootMediaLetter { 'D' }
        Mock Test-NetworkBoot { $false }
        Mock Find-DiskFile { '' }
        Mock Get-BootSourceLetter { }
    }
    It 'script on an internal disk, booted from ISO: relocated' {
        Get-RelocationDisk -ScriptDirectory 'C:\scripts' | Should -Be 0
    }
    It 'does not relocate from <Path>' -TestCases @(@{ Path = 'X:\Temp' }, @{ Path = '\\server\share' }) {
        param($Path)
        Get-RelocationDisk -ScriptDirectory $Path | Should -Be -1
    }
    It 'does not relocate from a USB drive' {
        Mock Get-Disk { New-Object psobject -Property @{ BusType = 'USB' } }
        Get-RelocationDisk -ScriptDirectory 'C:\scripts' | Should -Be -1
    }
    It 'with no other boot source, a disk with boot.wim stays protected' {
        Mock Find-BootMediaLetter { }
        Mock Find-DiskFile { 'C:\sources\boot.wim' }
        Get-RelocationDisk -ScriptDirectory 'C:\scripts' | Should -Be -1
    }
    It 'with no other boot source, the disk WinPE reports stays protected' {
        Mock Find-BootMediaLetter { }
        Mock Get-BootSourceLetter { 'C:\' }
        Get-RelocationDisk -ScriptDirectory 'C:\scripts' | Should -Be -1
    }
    It 'copies the script, JSON, and unattend' {
        $source = Join-Path $TestDrive 'source'; [void][IO.Directory]::CreateDirectory($source)
        foreach ($name in 'Win-Install.ps1', 'Win-Install.json', 'a.xml') { [IO.File]::WriteAllText((Join-Path $source $name), $name) }
        Mock Get-InstallMedia { New-Object psobject -Property @{ Letter = @() } }
        $copy = Copy-ScriptToMemory -ScriptFile (Join-Path $source 'Win-Install.ps1') -ConfigFile (Join-Path $source 'Win-Install.json') -AnswerPath 'a.xml' -Destination (Join-Path $TestDrive 'ram')
        [IO.File]::Exists($copy.Script) | Should -Be $true
        [IO.File]::ReadAllText($copy.Parameter.UnattendPath) | Should -Be 'a.xml'
        [IO.File]::Exists($copy.Parameter.ConfigPath) | Should -Be $true
    }
    It 'without UnattendPath, uses the unattend.xml next to the script and copies it to RAM' {
        $source = Join-Path $TestDrive 'nextto'; [void][IO.Directory]::CreateDirectory($source)
        Get-DefaultUnattend -ScriptDirectory $source | Should -Be ''
        foreach ($name in 'Win-Install.ps1', 'unattend.xml') { [IO.File]::WriteAllText((Join-Path $source $name), $name) }
        Mock Get-InstallMedia { New-Object psobject -Property @{ Letter = @('C') } }
        $answer = Get-DefaultUnattend -ScriptDirectory $source
        $copy = Copy-ScriptToMemory -ScriptFile (Join-Path $source 'Win-Install.ps1') -ConfigFile '' -AnswerPath $answer -Destination (Join-Path $TestDrive 'ram2')
        [IO.File]::ReadAllText($copy.Parameter.UnattendPath) | Should -Be 'unattend.xml'
    }
    It 'copies the signatures of ImageSignaturePath, next to the script: <Path>' -TestCases @(@{ Path = 'signatures' }, @{ Path = 'signatures/a.wim.sig.json' }) {
        param($Path)
        $name = [Guid]::NewGuid().ToString('N')
        $source = Join-Path $TestDrive $name; [void][IO.Directory]::CreateDirectory((Join-Path $source 'signatures'))
        [IO.File]::WriteAllText((Join-Path $source 'Win-Install.ps1'), 'x')
        [IO.File]::WriteAllText((Join-Path (Join-Path $source 'signatures') 'a.wim.sig.json'), 'signature')
        Mock Get-InstallMedia { New-Object psobject -Property @{ Letter = @() } }
        $SignatureMode = 'Auto'; $ImageSignaturePath = $Path
        $ram = Join-Path $TestDrive "$name-ram"
        [void](Copy-ScriptToMemory -ScriptFile (Join-Path $source 'Win-Install.ps1') -ConfigFile '' -AnswerPath '' -Destination $ram)
        [IO.File]::ReadAllText((Join-Path (Join-Path $ram 'signatures') 'a.wim.sig.json')) | Should -Be 'signature'
    }
    It 'looks for the unattend file: <Path>' -TestCases @(@{ Path = '/scripts/a.xml'; Expected = 'E:\scripts\a.xml' }, @{ Path = 'X:\t\a.xml'; Expected = 'X:\t\a.xml' }) {
        param($Path, $Expected)
        Get-UnattendCandidate -Path $Path -ScriptDirectory 'C:\scripts' -MediaLetter 'E' | Should -Be $Expected
    }
}

Describe 'Quick check and working directory' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { }
    }
    It 'the process leaves the script disk before preparing the target' {
        $text = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1'))
        $change = $text.IndexOf('[Environment]::CurrentDirectory = $env:TEMP')
        $change | Should -BeGreaterThan 0
        $change | Should -BeLessThan $text.IndexOf('Initialize-Target -Plan $plan')
    }
}

Describe 'Automatic restart' {
    BeforeAll { $text = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')) }
    It 'restarts only once and after the finally block' {
        [regex]::Matches($text, 'Restart-Computer -Force').Count | Should -Be 1
        $text.IndexOf('Restart-Computer -Force') | Should -BeGreaterThan $text.IndexOf('$mutex.Dispose()')
    }
    It 'is flagged only at the end of a successful installation' {
        $mark = $text.IndexOf('$restart = $AutoRestart')
        $mark | Should -BeGreaterThan $text.IndexOf("Message 'Windows installed.'")
        $mark | Should -BeLessThan $text.IndexOf('Restore-WindowsFromOld', $mark)
    }
}

Describe 'Image folders' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { }
        Mock Write-Host { }
        function New-Image($Name, $Place = 'x') { New-Object psobject -Property @{ Name = $Name; Location = "$Place\$Name"; Size = [long]0; Listed = $true } }
        function Select-Test($File) { Select-ImageFile -File @(Select-FolderImage -File $File -Origin 'o') -Origin 'o' }
    }
    It 'web folder: <Url> -> <Expected>' -TestCases @(
        @{ Url = 'http://s/'; Expected = $true }, @{ Url = 'http://s/img'; Expected = $true }, @{ Url = 'http://s/a.wim'; Expected = $false }, @{ Url = 'http://s/get?id=1'; Expected = $false }) {
        param($Url, $Expected)
        Test-UrlFolder -Url $Url | Should -Be $Expected
    }
    It 'lists only .wim and .esd files in a folder' {
        $folder = Join-Path $TestDrive 'img'; [void][IO.Directory]::CreateDirectory($folder)
        foreach ($name in 'a.wim', 'b.ESD', 'c.txt', 'd.wim.bak') { [IO.File]::WriteAllText((Join-Path $folder $name), 'x') }
        (@(Get-DirectoryImage -Path $folder) | ForEach-Object { $_.Name } | Sort-Object) -join ',' | Should -Be 'a.wim,b.ESD'
    }
    It 'web listing: relative and absolute links, no other servers' {
        Mock Invoke-Curl {
            $file = [regex]::Match(($Option -join "`n"), 'output = "([^"]+)"').Groups[1].Value
            [IO.File]::WriteAllText($file, '<a href="../">..</a><A HREF="/img/Win%2011.wim">x</A><a href="b.esd">b</a><a href="b.esd">b</a><a href="https://other/c.wim">c</a>')
            New-Object psobject -Property @{ ExitCode = 0; Output = @('https://s/img/') }
        }
        $list = @(Get-UrlFolderImage -Url 'https://s/img')
        ($list | ForEach-Object { $_.Name }) -join ',' | Should -Be 'Win 11.wim,b.esd'
        $list[1].Location | Should -Be 'https://s/img/b.esd'
    }
    It 'unattended: selects the only one that matches the filter' {
        $DiskMode = 'Format'; $ImageFilter = 'win11*'
        (Select-Test (New-Image 'win10.wim'), (New-Image 'win11.wim')).Name | Should -Be 'win11.wim'
    }
    It 'unattended with several: 10010' {
        $DiskMode = 'Format'; $script:ExitCode = 0
        { Select-ImageFile -File (New-Image 'a.wim'), (New-Image 'b.wim') -Origin 'o' } | Should -Throw
        $script:ExitCode | Should -Be 10010
    }
    It 'never offers boot.wim' {
        $DiskMode = 'Format'
        (Select-Test (New-Image 'boot.wim'), (New-Image 'install.wim')).Name | Should -Be 'install.wim'
    }
    It 'a fallback source must have the image already selected' {
        $DiskMode = 'Menu'; $script:ExitCode = 0
        (Select-ImageFile -File (New-Image 'a.wim'), (New-Image 'b.wim') -Origin 'o' -Preferred 'b.wim').Name | Should -Be 'b.wim'
        { Select-ImageFile -File (New-Image 'a.wim') -Origin 'o' -Preferred 'b.wim' } | Should -Throw
        $script:ExitCode | Should -Be 10008
    }
    It 'with credentials, a redirect to another server lists nothing' {
        $script:Credential = 'x'
        Mock Invoke-Curl {
            [IO.File]::WriteAllText($SampleFile, '<a href="b.wim">b</a>')
            [IO.File]::WriteAllText($HeaderFile, "HTTP/1.1 302 Found`r`nLocation: https://other/img/`r`n`r`nHTTP/1.1 200 OK`r`n")
            New-Object psobject -Property @{ ExitCode = 0; Output = @() }
        }
        @(Get-UrlFolderImage -Url 'https://s/img/').Count | Should -Be 0
        $script:Credential = $null
        @(Get-UrlFolderImage -Url 'https://s/img/')[0].Location | Should -Be 'https://other/img/b.wim'
    }
    It 'a media folder is listed and wins over the URL' {
        $ImagePath = '/images'; $ImageUrl = 'https://s/a.wim'; $ImageSmbPath = ''; $DiskMode = 'Format'
        Mock Test-Path { $PathType -eq 'Container' }
        Mock Get-DirectoryImage { New-Image 'install.wim' }
        Mock Get-ImageDetail { 'detail' }
        Mock Assert-ImageHash { }
        Mock Connect-InstallNetwork { }
        Mock Get-Item { New-Object psobject -Property @{ Length = 5 } }
        $result = Resolve-ImageSource -Media (New-Object psobject -Property @{ Letter = @('E') })
        $result.Type | Should -Be 'Media'
        $result.Location | Should -Be 'x\install.wim'
        Assert-MockCalled Connect-InstallNetwork -Times 0 -Exactly -Scope It
    }
    It 'menu: returns the selected one' {
        $DiskMode = 'Menu'
        Mock Read-Choice { '2' }
        (Select-Test (New-Image 'b.wim'), (New-Image 'a.wim')).Name | Should -Be 'b.wim'
    }

    Context 'Several places for the same source' {
        BeforeEach {
            $media = New-Object psobject -Property @{ Letter = @('E') }
            $ImageSourceOrder = @('Media', 'Url', 'Smb'); $ImagePath = ''; $ImageUrl = ''; $ImageSmbPath = ''; $ImageFilter = '*'; $DiskMode = 'Menu'; $script:ExitCode = 0
            $script:Shown = ''; $script:Answer = '1'; $script:Questions = 0
            function Get-Failure([scriptblock]$Action) { $script:ExitCode = 0; try { & $Action | Out-Null } catch { return $script:ExitCode }; 'no error' }
            Mock Write-Host { $script:Shown += "$Object`n" }
            Mock Read-Choice { $script:Questions++; $script:Answer }
            Mock Connect-InstallNetwork { }
            Mock Connect-ImageShare { }
            Mock Test-SmbDenied { $false }
            Mock Get-ImageDetail { New-Object psobject -Property @{ Index = 1; Name = 'W'; ExpandedSize = 15GB; EditionId = '' } }
            Mock Assert-ImageHash { }
            Mock Get-Item { New-Object psobject -Property @{ Length = 5GB } }
            Mock Test-UrlImage { if ($Url -like '*bad*') { Stop-Install -Code 10008 -Message 'no answer' }; 4GB }
            Mock Get-UrlFolderImage { foreach ($name in 'boot.wim', 'win10.wim', 'win11.wim') { New-Object psobject -Property @{ Name = $name; Location = "https://s/img/$name"; Size = [long]0; Listed = $true } } }
            Mock Test-Path { $PathType -eq $(if ($LiteralPath -match '\.(wim|esd)$') { 'Leaf' } else { 'Container' }) }
            Mock Get-DirectoryImage { New-Image 'a.wim' $Path; New-Image 'b.wim' $Path }
        }
        It 'each source accepts text, a list, and empty values: <Case>' -TestCases @(
            @{ Case = 'text'; Value = 'https://s/a.wim'; Expected = 'https://s/a.wim' }, @{ Case = 'list'; Value = @('https://s/a.wim', '', 'https://s/b.wim', 'https://s/a.wim'); Expected = 'https://s/a.wim,https://s/b.wim' }
            @{ Case = 'empty text'; Value = ''; Expected = '' }, @{ Case = 'empty list'; Value = @(); Expected = '' }) {
            param($Case, $Value, $Expected)
            $file = Join-Path $TestDrive 'list.json'
            [IO.File]::WriteAllText($file, (ConvertTo-Json @{ ImageUrl = $Value }))
            $read = Import-InstallConfig -Path $file -AllowedName 'ImageUrl'
            Set-Variable -Name ImageUrl -Value $read['ImageUrl']
            @(Get-ImagePlace -Type Url) -join ',' | Should -Be $Expected
            @(Get-ActiveSource).Count | Should -Be $(if ($Expected) { 1 } else { 0 })
        }
        It 'a value of the list that is not valid is detected' {
            { & (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1') -ImageUrl 'https://s/a.wim', 'ftp://s/b.wim' } | Should -Throw
        }
        It 'web: the files and the folders of the list go in one menu, with their address' {
            $ImageUrl = 'https://one/a.wim', 'https://s/img/'; $script:Answer = '3'
            $source = @(Resolve-ImageSource -Media $media)[0]
            "$($source.Name) $($source.Location) $($source.Size)" | Should -Be "win11.wim https://s/img/win11.wim $(4GB)"
            $script:Questions | Should -Be 1
            $script:Shown | Should -Match 'https://one/a.wim'
            $script:Shown | Should -Match 'ImageUrl \(2 places\)'
            $script:Shown | Should -Not -Match 'boot.wim'
        }
        It 'share: same, with / or \' {
            $ImageSmbPath = '//s/r/one.wim', '\\s\r\folder'; $script:Answer = '3'
            @(Resolve-ImageSource -Media $media)[0].Location | Should -Be '\\s\r\folder\b.wim'
        }
        It 'media: same, and the network is not needed' {
            $ImagePath = '/one.wim', '/images'; $script:Answer = '2'; $ImageUrl = 'https://s/a.wim'
            @(Resolve-ImageSource -Media $media)[0].Location | Should -Be 'E:\images\a.wim'
            Assert-MockCalled Connect-InstallNetwork -Times 0 -Exactly -Scope It
        }
        It 'media: what does not exist is not offered, and with only one image there is no question' {
            $ImagePath = '/missing.wim', '/one.wim'
            Mock Test-Path { $LiteralPath -like '*one.wim' -and $PathType -eq 'Leaf' }
            @(Resolve-ImageSource -Media $media)[0].Name | Should -Be 'one.wim'
            $script:Questions | Should -Be 0
        }
        It 'the same file, by itself and in a folder, appears once' {
            $ImageUrl = 'https://s/img/win11.wim', 'https://s/img/'
            [void](Resolve-ImageSource -Media $media)
            ([regex]::Matches($script:Shown, 'win11\.wim  ?\(|\. win11\.wim')).Count | Should -Be 1
        }
        It '0 goes to the next source' {
            $ImageUrl = 'https://s/a.wim', 'https://s/b.wim'; $ImageSmbPath = '//s/r/c.wim'; $script:Answer = '0'
            (@(Resolve-ImageSource -Media $media) | ForEach-Object { $_.Name }) -join ',' | Should -Be 'c.wim'
        }
        It 'a place that cannot be checked does not stop the others, but the one left is not chosen by itself' {
            $ImageUrl = 'https://bad/a.wim', 'https://s/b.wim'
            @(Resolve-ImageSource -Media $media)[0].Name | Should -Be 'b.wim'
            $script:Questions | Should -Be 1
            $ImageUrl = 'https://bad/a.wim', 'https://bad/b.wim'
            Get-Failure { Resolve-ImageSource -Media $media } | Should -Be 10008
        }
        It 'without questions: <Case> -> <Expected>' -TestCases @(
            @{ Case = 'several images'; Url = @('https://s/a.wim', 'https://s/b.wim'); Filter = '*'; Expected = 10010 }
            @{ Case = 'one of them does not answer'; Url = @('https://bad/a.wim', 'https://s/b.wim'); Filter = '*'; Expected = 10008 }
            @{ Case = 'a folder, and only one matches ImageFilter'; Url = @('https://s/img/'); Filter = 'win11*'; Expected = 'no error' }) {
            param($Case, $Url, $Filter, $Expected)
            $DiskMode = 'Format'; $ImageUrl = $Url; $ImageFilter = $Filter
            Get-Failure { Resolve-ImageSource -Media $media } | Should -Be $Expected
            $script:Questions | Should -Be 0
        }
        It 'after choosing among several, only an image with the same name is a fallback; it is not asked again' {
            $ImageUrl = 'https://s/img/'; $ImageSmbPath = '//s/r/other.wim'; $script:Answer = '2'
            (@(Resolve-ImageSource -Media $media) | ForEach-Object { $_.Type }) -join ',' | Should -Be 'Url'
            $ImageSmbPath = '//s/r/other.wim', '//s/r/win11.wim'
            (@(Resolve-ImageSource -Media $media) | ForEach-Object { $_.Name }) -join ',' | Should -Be 'win11.wim,win11.wim'
            $script:Questions | Should -Be 2
        }
        It 'http:// in any place of the list is refused' {
            $RequireSecureConnection = $true; $ImageSignaturePath = ''; $ImageUrl = 'https://s/a.wim', 'http://s/b.wim'
            Get-Failure { Assert-SecureSetting -Source 'Url' } | Should -Be 10002
        }
    }
}

Describe 'The edition is asked only once' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        if (-not (Get-Command -Name Get-WindowsImage -ErrorAction SilentlyContinue)) { function global:Get-WindowsImage { param($ImagePath, $Index) } }
        Mock Write-InstallLog { }
        Mock Write-Host { }
    }
    BeforeEach {
        # What happened with Windows 10 LTSC 2021: the list inside the image and Windows give different names to the same edition.
        $script:FromWindows = @(@{ I = 1; N = 'Windows 10 Enterprise LTSC'; E = 'EnterpriseS' }, @{ I = 2; N = 'Windows 10 IoT Enterprise LTSC'; E = 'IoTEnterpriseS' }) | ForEach-Object {
            New-Object psobject -Property @{ ImageIndex = $_.I; ImageName = $_.N; EditionId = $_.E; InstallationType = 'Client'; Architecture = 9; Version = '10'; ImageSize = 15GB } }
        $script:FromWeb = @(@{ I = 1; N = 'Windows 10 Enterprise LTSC' }, @{ I = 2; N = 'Windows 10 IoT Enterprise LTSC' }) | ForEach-Object {
            New-Object psobject -Property @{ ImageIndex = $_.I; ImageName = "$($_.N) 2021"; OtherName = $_.N } }
        $ImageIndex = 0; $ImageName = ''; $DiskMode = 'Menu'; $script:ChosenName = ''; $script:ExitCode = 0; $script:Questions = 0
        Mock Get-WindowsImage { if ($Index) { $script:FromWindows[$Index - 1] } else { $script:FromWindows } }
        Mock Test-WimHeader { $true }
        Mock Read-Choice { $script:Questions++; '2' }
    }
    It 'the one chosen in the web list is used after the download, although its name is different' {
        Mock Save-UrlImage { }
        Mock Assert-ImageHash { }
        $source = New-Object psobject -Property @{ Type = 'Url'; Name = 'a.wim'; Location = 'https://s/a.wim'; Verified = $false; Trust = $null; Detail = (New-Object psobject -Property @{ Index = 2; Name = 'Windows 10 IoT Enterprise LTSC 2021'; EditionId = 'IoTEnterpriseS' }) }
        $image = Get-SourceImage -Source $source -Directory $TestDrive
        "$($image.Detail.Index) $($image.Detail.Name)" | Should -Be '2 Windows 10 IoT Enterprise LTSC'
        $script:Questions | Should -Be 0
    }
    It 'without a previous choice it asks, once' {
        (Get-ImageDetail -Path 'x').Index | Should -Be 2
        (Get-ImageDetail -Path 'x').Index | Should -Be 2
        $script:Questions | Should -Be 1
    }
    It 'the choice is also valid for another source, in both directions' {
        Select-ImageIndex -Image $script:FromWeb | Should -Be 2
        Select-ImageIndex -Image $script:FromWindows | Should -Be 2
        $script:ChosenName = 'Windows 10 IoT Enterprise LTSC'
        Select-ImageIndex -Image $script:FromWeb | Should -Be 2
        $script:Questions | Should -Be 1
    }
    It 'ImageName accepts any of the two names; if it matches none, the message lists the editions' {
        foreach ($ImageName in 'Windows 10 IoT Enterprise LTSC', 'Windows 10 IoT Enterprise LTSC 2021') { Select-ImageIndex -Image $script:FromWeb | Should -Be 2 }
        $ImageName = 'Windows 11 Pro'
        { Select-ImageIndex -Image $script:FromWindows } | Should -Throw '1 = Windows 10 Enterprise LTSC; 2 = Windows 10 IoT Enterprise LTSC'
    }
    It 'if the downloaded file is not the one that was listed, it stops: <Case>' -TestCases @(@{ Case = 'other edition'; Index = 2; Edition = 'Professional' }, @{ Case = 'no such index'; Index = 7; Edition = '' }) {
        param($Case, $Index, $Edition)
        { Get-ImageDetail -Path 'x' -Chosen (New-Object psobject -Property @{ Index = $Index; EditionId = $Edition }) } | Should -Throw 'not the same file'
        $script:ExitCode | Should -Be 10010
    }
}

Describe 'Secure connections and credentials' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { }
        Mock Write-Host { }
        # Test certificates (EC P-256, valid until 2126). They have no private key and protect nothing.
        $root = @'
-----BEGIN CERTIFICATE-----
MIIBlzCCAT2gAwIBAgIUAuGpm8v9ecsGiFBl26h5EczivP0wCgYIKoZIzj0EAwIw
IDEeMBwGA1UEAwwVV2luLUluc3RhbGwgVGVzdCBSb290MCAXDTI2MTIyNjAyMTI0
NFoYDzIxMjYxMjAyMDIxMjQ0WjAgMR4wHAYDVQQDDBVXaW4tSW5zdGFsbCBUZXN0
IFJvb3QwWTATBgcqhkjOPQIBBggqhkjOPQMBBwNCAAQZsxICiSpT/yko1RGOYmA4
g25xlIt5Mt9SV4tlQlxRLSlEJEV1bcd0rYG3PXbdp0xMTkzs4iZwha25jCEA2SvV
o1MwUTAdBgNVHQ4EFgQUaAQooaXzmG88ctQ8hjKvpodtJKEwHwYDVR0jBBgwFoAU
aAQooaXzmG88ctQ8hjKvpodtJKEwDwYDVR0TAQH/BAUwAwEB/zAKBggqhkjOPQQD
AgNIADBFAiEAzQJdbkukfXKXMBhhwLlWgaMZ/33W+o7FJsFzOExMgYQCIHrXcrs9
saLwBcnMJnZuIK9YXhgUv0+h981yMB8HRx5R
-----END CERTIFICATE-----
'@
        $leaf = @'
-----BEGIN CERTIFICATE-----
MIIBLTCB1AIUDX7D1MmWU3yZwMrJC9o7rhmRsFUwCgYIKoZIzj0EAwIwIDEeMBwG
A1UEAwwVV2luLUluc3RhbGwgVGVzdCBSb290MCAXDTI2MTIyNjAyMTI0NFoYDzIx
MjYxMjAyMDIxMjQ0WjARMQ8wDQYDVQQDDAZzZXJ2ZXIwWTATBgcqhkjOPQIBBggq
hkjOPQMBBwNCAARlkaG5yZu0AlIHXsm9ynYN+pZ4bUpde5fibFDsikyP6yNp1wBj
lCF5JQoVhFHpsBBN7uBtOtHq9d9U3VKmFrLcMAoGCCqGSM49BAMCA0gAMEUCIQDj
TicBzFf7CnxJHubfjGvh3GOkHQoLkqz2LLut4BBa1wIgeVbp9CH1EBSVi0p8PHf5
DaCW5H4GtTiXr4LmmSknviA=
-----END CERTIFICATE-----
'@
        function Get-FailureCode([scriptblock]$Action) {
            $script:ExitCode = 0
            try { & $Action | Out-Null } catch { return $script:ExitCode }
            return 'no error'
        }
        function New-Answer([string[]]$User) {
            # Answers for Read-Host: one user name per request. The password is always "secret".
            $script:Users = $User; $script:Asked = 0
        }
        Mock Read-Host { $script:Asked++; $script:Users[$script:Asked - 1] } -ParameterFilter { -not $AsSecureString }
        Mock Read-Host { $secure = New-Object Security.SecureString; 'secret'.ToCharArray() | ForEach-Object { $secure.AppendChar($_) }; $secure } -ParameterFilter { $AsSecureString }
    }
    BeforeEach {
        $script:Credential = $null; $script:ServerCredential = @{}; $script:SkippedServer = @(); $script:SmbShare = @(); $script:CertificateFile = ''; $script:Asked = 0
        $folder = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory((Join-Path $folder 'certs'))
    }

    Context 'RequireSecureConnection' {
        It 'is on by default, and in the included JSON file' {
            $command = Get-Command (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
            $command.ScriptBlock.Ast.ParamBlock.Parameters.Where({ $_.Name.VariablePath.UserPath -eq 'RequireSecureConnection' })[0].DefaultValue.Extent.Text | Should -Be '$true'
            (Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.json') -Raw | ConvertFrom-Json).RequireSecureConnection | Should -Be $true
        }
        It 'secure <Secure>, image <Image>, signature <Signature> -> <Expected>' -TestCases @(
            @{ Secure = $true; Image = 'http://s/a.wim'; Signature = ''; Source = 'Url'; Expected = 10002 }
            @{ Secure = $true; Image = 'https://s/a.wim'; Signature = 'http://s/sig/'; Source = 'Url'; Expected = 10002 }
            @{ Secure = $true; Image = 'https://s/a.wim'; Signature = ''; Source = 'Url'; Expected = 'no error' }
            @{ Secure = $true; Image = 'http://s/a.wim'; Signature = ''; Source = 'Media'; Expected = 'no error' }
            @{ Secure = $false; Image = 'http://s/a.wim'; Signature = 'http://s/sig/'; Source = 'Url'; Expected = 'no error' }) {
            param($Secure, $Image, $Signature, $Source, $Expected)
            $RequireSecureConnection = $Secure; $ImageUrl = $Image; $ImageSignaturePath = $Signature
            Get-FailureCode { Assert-SecureSetting -Source $Source } | Should -Be $Expected
        }
        It 'curl checks the certificate, and only skips it if allowed' {
            $script:CertificateFile = 'X:\t\c.pem'
            $option = @(Get-CurlSecurityOption)
            $option | Should -Not -Contain 'insecure'
            $option | Should -Contain 'proto = "=https"'
            $option | Should -Contain 'cacert = "X:/t/c.pem"'
            $RequireSecureConnection = $false
            @(Get-CurlSecurityOption) | Should -Contain 'insecure'
        }
        It 'curl error <Curl> -> <Expected>' -TestCases @(@{ Curl = 60; Expected = 10022 }, @{ Curl = 1; Expected = 10022 }, @{ Curl = 35; Expected = 10022 }, @{ Curl = 7; Expected = 'no error' }) {
            param($Curl, $Expected)
            Mock Invoke-CurlOnce { New-Object psobject -Property @{ ExitCode = $Curl; Output = @() } }
            Get-FailureCode { Invoke-Curl -Url 'https://s/a.wim' } | Should -Be $Expected
        }
        It 'a folder listing does not offer http:// links' {
            Mock Invoke-Curl { [IO.File]::WriteAllText($SampleFile, '<a href="http://s/a.wim">a</a><a href="b.wim">b</a>'); New-Object psobject -Property @{ ExitCode = 0; Output = @() } }
            @(Get-UrlFolderImage -Url 'https://s/img/' | ForEach-Object { $_.Name }) -join ',' | Should -Be 'b.wim'
        }
    }

    Context 'Server certificates' {
        It 'loads a <Kind> root next to the script and prepares the file for curl' -TestCases @(@{ Kind = 'PEM' }, @{ Kind = 'DER' }) {
            param($Kind)
            $file = Join-Path (Join-Path $folder 'certs') 'root.cer'
            if ($Kind -eq 'PEM') { [IO.File]::WriteAllText($file, $root) }
            else { [IO.File]::WriteAllBytes($file, [Convert]::FromBase64String(($root -replace '-----[A-Z ]+-----|\s', ''))) }
            @(Import-ServerCertificate -ScriptDirectory $folder -MediaLetter @())[0].Subject | Should -Be 'CN=Win-Install Test Root'
            @(ConvertFrom-CertificateFile -Path $script:CertificateFile).Count | Should -Be 1
            Remove-Item -LiteralPath $script:CertificateFile
        }
        It 'without certificates, uses the roots of WinPE' {
            @(Import-ServerCertificate -ScriptDirectory $folder -MediaLetter @()).Count | Should -Be 0
            $script:CertificateFile | Should -Be ''
        }
        It 'rejects <Case>' -TestCases @(
            @{ Case = 'a server certificate without its root'; Name = 'a.cer'; Content = 'LEAF' }
            @{ Case = 'a damaged file'; Name = 'a.pem'; Content = 'x' }
            @{ Case = 'a private key'; Name = 'a.pem'; Content = "-----BEGIN PRIVATE KEY-----`nAA==`n-----END PRIVATE KEY-----" }
            @{ Case = 'a PFX file'; Name = 'a.pfx'; Content = 'x' }) {
            param($Case, $Name, $Content)
            if ($Content -eq 'LEAF') { $Content = $leaf }
            [IO.File]::WriteAllText((Join-Path (Join-Path $folder 'certs') $Name), $Content)
            Get-FailureCode { Import-ServerCertificate -ScriptDirectory $folder -MediaLetter @() } | Should -Be 10002
        }
        It 'a file that was specified must exist' {
            $ServerCertificatePath = 'missing.cer'
            Get-FailureCode { Get-ServerCertificateFile -ScriptDirectory $folder -MediaLetter @() } | Should -Be 10002
        }
        It 'the certificates go with the script when it is copied to RAM' {
            [IO.File]::WriteAllText((Join-Path (Join-Path $folder 'certs') 'root.cer'), $root)
            [IO.File]::WriteAllText((Join-Path $folder 'Win-Install.ps1'), 'x')
            Mock Get-InstallMedia { New-Object psobject -Property @{ Letter = @('C') } }
            $copy = Copy-ScriptToMemory -ScriptFile (Join-Path $folder 'Win-Install.ps1') -ConfigFile '' -AnswerPath '' -Destination (Join-Path $TestDrive 'ram3')
            Test-Path -LiteralPath (Join-Path $copy.Parameter.ServerCertificatePath 'root.cer') | Should -Be $true
        }
        It 'curl <Version> with certificates -> <Expected>' -TestCases @(@{ Version = '7.55.1'; Expected = 10001 }, @{ Version = '8.9.1'; Expected = 'no error' }) {
            param($Version, $Expected)
            $script:CertificateFile = 'c.pem'
            Mock Invoke-Tool { New-Object psobject -Property @{ ExitCode = 0; Output = @("curl $Version (Windows) libcurl/$Version Schannel") } }
            Get-FailureCode { Assert-CurlVersion } | Should -Be $Expected
        }
    }

    Context 'Credentials for a web server' {
        BeforeEach {
            # Accepts only the user name "good".
            Mock Invoke-CurlOnce {
                $ok = $Credential -and $Credential.UserName -eq 'good'
                [IO.File]::WriteAllText($HeaderFile, "HTTP/1.1 $(if ($ok) { '200 OK' } else { '401 Unauthorized' })`r`n`r`n")
                New-Object psobject -Property @{ ExitCode = $(if ($ok) { 0 } else { 22 }); Output = @() }
            }
        }
        It 'asks with DiskMode <DiskMode>, and again if they are rejected' -TestCases @(@{ DiskMode = 'Menu' }, @{ DiskMode = 'Format' }, @{ DiskMode = 'WindowsOld' }) {
            param($DiskMode)
            New-Answer 'bad', 'good'
            (Invoke-Curl -Url 'https://s/a.wim').ExitCode | Should -Be 0
            $script:Asked | Should -Be 2
            (Invoke-Curl -Url 'https://s/a.wim.sig.json').ExitCode | Should -Be 0   # Not requested again
            $script:Asked | Should -Be 2
        }
        It 'asks if ObfuscatedCredential is rejected, and not if it is accepted' {
            $script:Credential = New-Object Management.Automation.PSCredential('good', (New-Object Security.SecureString))
            [void](Invoke-Curl -Url 'https://s/a.wim')
            $script:Asked | Should -Be 0
            $script:Credential = New-Object Management.Automation.PSCredential('old', (New-Object Security.SecureString))
            New-Answer 'good'
            (Invoke-Curl -Url 'https://s/a.wim').ExitCode | Should -Be 0
            $script:Asked | Should -Be 1
        }
        It 'without a user name, the source is skipped and it does not ask again' {
            New-Answer '', 'good'
            Get-FailureCode { Resolve-UrlImage -Url 'https://s/images' } | Should -Be 10021
            $script:Asked | Should -Be 1
        }
        It 'does not ask for another server after a redirect' {
            Mock Invoke-CurlOnce {
                [IO.File]::WriteAllText($HeaderFile, "HTTP/1.1 302 Found`r`nLocation: https://other/a.wim`r`n`r`nHTTP/1.1 401 Unauthorized`r`n`r`n")
                New-Object psobject -Property @{ ExitCode = 22; Output = @() }
            }
            Get-FailureCode { Invoke-Curl -Url 'https://s/a.wim' } | Should -Be 10021
            $script:Asked | Should -Be 0
        }
        It 'the time spent typing does not count' {
            $script:CheckWatch = [Diagnostics.Stopwatch]::StartNew()
            Mock Read-Host { Start-Sleep -Milliseconds 700; 'good' } -ParameterFilter { -not $AsSecureString }
            Request-ServerCredential -Server 's' -Reason 'x'
            $script:CheckWatch.ElapsedMilliseconds | Should -BeLessThan 500
            $script:CheckWatch.IsRunning | Should -Be $true
            $script:CheckWatch = $null
        }
    }

    Context 'SMB shares' {
        BeforeEach {
            $script:Hardened = @(); $script:Closed = @()
            Mock Enable-SmbEncryption { $script:Hardened += $Server }
            Mock Disconnect-ImageShare { $script:Closed += $Name }
            Mock Connect-SmbShare { if (-not $Credential) { 1272 } elseif ($Credential.UserName -eq 'good') { 0 } else { 1326 } }
        }
        It 'asks for credentials in unattended mode, and again if they are rejected' {
            $DiskMode = 'Format'
            New-Answer 'bad', 'good'
            Connect-ImageShare -Path '\\s\r\a.wim'
            Connect-ImageShare -Path '\\s\r\b.wim'
            $script:Asked | Should -Be 2
            Assert-MockCalled Connect-SmbShare -Times 3 -Exactly -Scope It
        }
        It 'requires encryption, except if RequireSecureConnection is false' {
            New-Answer 'good'
            Connect-ImageShare -Path '\\s\r\a.wim'
            $script:Hardened | Should -Be 's'
            $script:Hardened = @(); $script:SmbShare = @(); $RequireSecureConnection = $false
            Connect-ImageShare -Path '\\s\r\a.wim'
            $script:Hardened.Count | Should -Be 0
        }
        It 'error <Code> does not ask for credentials: <Expected>' -TestCases @(@{ Code = 53; Expected = 10008 }, @{ Code = 1219; Expected = 10008 }, @{ Code = 50; Expected = 10022 }) {
            param($Code, $Expected)
            $script:Credential = New-Object Management.Automation.PSCredential('good', (New-Object Security.SecureString))
            Mock Connect-SmbShare { $Code }
            Get-FailureCode { Connect-ImageShare -Path '\\s\r\a.wim' } | Should -Be $Expected
            $script:Asked | Should -Be 0
        }
        It 'asks for another account if the current one cannot read the file' {
            $script:Denied = $true
            Mock Test-SmbDenied { $script:Denied; $script:Denied = $false }
            Mock Test-Path { $PathType -eq 'Leaf' }
            Mock Get-Item { New-Object psobject -Property @{ Length = 5 } }
            $script:Credential = New-Object Management.Automation.PSCredential('good', (New-Object Security.SecureString))
            New-Answer 'good'
            (Resolve-SmbImage -Path '\\s\r\a.wim').Name | Should -Be 'a.wim'
            $script:Asked | Should -Be 1
            $script:Closed | Should -Contain '\\s\r'
        }
        It 'asks for credentials even if the name does not resolve or port 445 does not answer .NET: <Server>' -TestCases @(@{ Server = '192.0.2.1' }, @{ Server = 'missing.invalid' }) {
            param($Server)
            Mock Test-SmbDenied { $false }
            Mock Test-Path { $PathType -eq 'Leaf' }
            Mock Get-Item { New-Object psobject -Property @{ Length = 5 } }
            New-Answer 'good'
            (Resolve-SmbImage -Path "\\$Server\r\a.wim").Name | Should -Be 'a.wim'
            $script:Asked | Should -Be 1
        }
        It 'Quic: uses "net use"' {
            $SmbTransport = 'Quic'
            Mock Connect-QuicShare { 0 }
            Connect-ImageShare -Path '\\s\r\a.wim'
            Assert-MockCalled Connect-QuicShare -Times 1 -Exactly -Scope It
            Assert-MockCalled Connect-SmbShare -Times 0 -Exactly -Scope It
        }
        It 'web folder, curl <Code>: the message explains the cause' -TestCases @(@{ Code = 6; Text = 'could not be resolved' }, @{ Code = 7; Text = 'refused' }, @{ Code = 28; Text = 'in time' }, @{ Code = 22; Text = 'directory listing' }) {
            param($Code, $Text)
            Mock Invoke-Curl { New-Object psobject -Property @{ ExitCode = $Code; Output = @() } }
            { Get-UrlFolderImage -Url 'https://s/images/' } | Should -Throw $Text
        }
        It 'the Windows functions can be defined without the C# compiler' {
            @((Get-NetworkApi).GetMethods() | Where-Object { $_.Name -like 'WNet*' }).Count | Should -Be 2
        }
    }
}

Describe 'Network' {
    BeforeAll {
        foreach ($name in 'Get-CimInstance', 'netsh.exe') { if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($ClassName, $Filter) } } }
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { }
        Mock Start-Sleep { }
        $wired = '{11111111-1111-1111-1111-111111111111}'; $wireless = '{22222222-2222-2222-2222-222222222222}'
        function New-Adapter($Id, $Ip) { New-Object psobject -Property @{ SettingID = $Id; IPAddress = @($Ip) } }
    }
    It 'tells Wi-Fi from Ethernet and ignores 169.254 addresses' {
        Mock Get-WifiInterfaceId { '22222222-2222-2222-2222-222222222222' }
        Mock Get-CimInstance { New-Adapter $wired '169.254.1.1'; New-Adapter $wireless '10.0.0.2' }
        Test-NetworkReady -Kind 'Ethernet' | Should -Be $null
        Test-NetworkReady -Kind 'Wifi' | Should -Be '10.0.0.2'
        Test-NetworkReady | Should -Be '10.0.0.2'
    }
    It 'follows the order and stops at the first connection' {
        Mock Wait-NetworkReady { '10.0.0.1' }
        Mock Connect-Wifi { '10.0.0.2' }
        Initialize-Network -Order 'Wifi', 'Ethernet' -WifiMode 'Prompt' | Should -Be '10.0.0.2'
        Assert-MockCalled Wait-NetworkReady -Times 0 -Exactly -Scope It
        Initialize-Network -Order 'Ethernet', 'Wifi' -WifiMode 'Prompt' | Should -Be '10.0.0.1'
    }
    It 'DiskMode <DiskMode>: Wi-Fi mode <Expected>' -TestCases @(@{ DiskMode = 'Menu'; Expected = 'Prompt' }, @{ DiskMode = 'Format'; Expected = 'ProfileOnly' }) {
        param($DiskMode, $Expected)
        $WifiMode = 'Prompt'; $script:Mode = ''; $script:NetworkTried = $false
        Mock Get-UnattendCandidate { 'x' }
        Mock Initialize-Network { $script:Mode = $WifiMode }
        Connect-InstallNetwork -Media (New-Object psobject -Property @{ Letter = @('E') })
        $script:Mode | Should -Be $Expected
    }
    It 'the network code is the same in Win-Install.ps1 and New-CustomWinPE.ps1' {
        $pattern = '(?s)#region Network \(this block.*?#endregion'
        $other = Join-Path $PSScriptRoot '..\Builder\New-CustomWinPE.ps1'
        if (Test-Path -LiteralPath $other) {
            [regex]::Match([IO.File]::ReadAllText($other), $pattern).Value | Should -BeExactly ([regex]::Match([IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')), $pattern).Value)
        }
    }
}

Describe 'Computer name' {
    BeforeAll {
        foreach ($name in 'Get-CimInstance') { if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($ClassName, $Filter) } } }
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        if (-not $env:SystemRoot) { $env:SystemRoot = $env:TEMP }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        function Get-FailureCode([scriptblock]$Action) { $script:ExitCode = 0; try { & $Action | Out-Null } catch { return $script:ExitCode }; 'no error' }
        $script:Screen = New-Object Collections.ArrayList
        Mock Write-InstallLog { }
        Mock Write-Host { [void]$script:Screen.Add([string]$Object) }
    }
    BeforeEach {
        # In Pester 4, a mock made in a test also applies to the following ones.
        Mock Get-CimInstance { New-Object psobject -Property @{ SerialNumber = 'PF3ABCDE'; Manufacturer = 'LENOVO'; Model = '21AH'; UUID = 'u'; IdentifyingNumber = 'i' } }
        $script:Screen.Clear()
    }

    It "'<Template>' with serial number '<Serial>' -> '<Expected>'" -TestCases @(
        @{ Template = '%SERIAL%'; Serial = 'PF3ABCDE'; Expected = 'PF3ABCDE' }
        @{ Template = 'PC-%SERIAL%'; Serial = 'PF3ABCDE'; Expected = 'PC-PF3ABCDE' }
        @{ Template = 'PC-%SERIAL%'; Serial = '1234-5678-9012-3456-7890'; Expected = 'PC-012-3456-7890' }
        @{ Template = 'LAB-%SERIAL%-X'; Serial = 'ABCDEFGHIJKLMNOP'; Expected = 'LAB-HIJKLMNOP-X' }
        @{ Template = '%SERIAL%'; Serial = '12345678'; Expected = '' }
        @{ Template = '%SERIAL%'; Serial = ''; Expected = '' }
        @{ Template = 'RECEPTION'; Serial = ''; Expected = 'RECEPTION' }
        @{ Template = 'NAME-THAT-IS-TOO-LONG'; Serial = 'A'; Expected = '' }) {
        param($Template, $Serial, $Expected)
        $name = ConvertTo-ComputerName -Template $Template -Serial $Serial
        if ($Template -eq 'PC-%SERIAL%' -and $Serial.Length -gt 12) { $Expected = 'PC-' + '1234-5678-9012-3456-7890'.Substring(12) }
        $name | Should -BeExactly $Expected
        $name.Length | Should -BeLessOrEqual 15
    }
    It 'filler serial number <Serial> counts as none' -TestCases @(@{ Serial = 'To be filled by O.E.M.' }, @{ Serial = 'Default string' }, @{ Serial = '00000000' }, @{ Serial = ' ' }) {
        param($Serial)
        Mock Get-CimInstance { New-Object psobject -Property @{ SerialNumber = $Serial; Manufacturer = 'M'; Model = 'X' } }
        (Get-ComputerIdentity).Serial | Should -Be ''
    }
    It 'the prompt shows the serial number, and Enter accepts the suggested name' {
        Mock Read-Host { '' }
        $DiskMode = 'Menu'; $ComputerName = ''; $ComputerNameMode = 'Auto'
        Resolve-ComputerName -AnswerFile 'u.xml' | Should -Be 'PF3ABCDE'
        ($script:Screen -join "`n") | Should -Match 'Serial number: PF3ABCDE'
    }
    It 'the prompt repeats until the name is valid; * is a random name' {
        $script:Answers = New-Object Collections.Queue (, @('my pc', '-BAD', '123', 'office-7'))
        Mock Read-Host { $script:Answers.Dequeue() }
        $identity = New-Object psobject -Property @{ Serial = 'S'; Model = 'M' }
        Read-ComputerName -Identity $identity -Suggested 'S1' | Should -BeExactly 'OFFICE-7'
        Mock Read-Host { '*' }
        Read-ComputerName -Identity $identity -Suggested 'S1' | Should -Be ''
    }
    It 'suggests a prefix when the serial number has only digits' {
        Mock Get-CimInstance { New-Object psobject -Property @{ SerialNumber = '12349876'; Manufacturer = 'M'; Model = 'X' } }
        Mock Read-Host { '' }
        $DiskMode = 'Menu'; $ComputerName = ''; $ComputerNameMode = 'Auto'
        Resolve-ComputerName -AnswerFile 'u.xml' | Should -Be 'PC-12349876'
    }
    It 'unattended: never asks, unless the mode is Prompt' {
        Mock Read-Host { 'TYPED' }
        $DiskMode = 'Format'; $ComputerName = 'PC-%SERIAL%'; $ComputerNameMode = 'Auto'
        Resolve-ComputerName -AnswerFile 'u.xml' | Should -Be 'PC-PF3ABCDE'
        $ComputerName = ''
        Resolve-ComputerName -AnswerFile 'u.xml' | Should -Be ''
        Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
        $ComputerNameMode = 'Prompt'
        Resolve-ComputerName -AnswerFile 'u.xml' | Should -Be 'TYPED'
    }
    It 'stops if the name cannot be applied or is not valid' {
        $DiskMode = 'Format'; $ComputerName = 'PC'; $ComputerNameMode = 'Auto'
        Get-FailureCode { Resolve-ComputerName -AnswerFile '' } | Should -Be 10002
        Mock Get-CimInstance { New-Object psobject -Property @{ SerialNumber = 'None'; Manufacturer = 'M'; Model = 'X' } }
        $ComputerName = '%SERIAL%'
        Get-FailureCode { Resolve-ComputerName -AnswerFile 'u.xml' } | Should -Be 10002
    }
    It 'writes the name in the answer file without changing the scripts' {
        $original = Join-Path $PSScriptRoot '..\Media\scripts\unattend.xml'
        $file = Join-Path $TestDrive 'name.xml'
        [IO.File]::WriteAllText($file, [IO.File]::ReadAllText($original))
        Set-UnattendComputerName -Path $file -Name 'PC-01'
        $before = New-Object Xml.XmlDocument; $before.Load($original)
        $after = New-Object Xml.XmlDocument; $after.Load($file)
        $after.GetElementsByTagName('ComputerName').Count | Should -Be 1
        $after.GetElementsByTagName('ComputerName').Item(0).InnerText | Should -Be 'PC-01'
        foreach ($name in 'AdminScript', 'DomainScript') { $after.GetElementsByTagName($name).Item(0).InnerText | Should -BeExactly $before.GetElementsByTagName($name).Item(0).InnerText }
        Get-FailureCode { Assert-UnattendFile -Path $file } | Should -Be 'no error'
    }
    It 'adds what is missing in another answer file' {
        $file = Join-Path $TestDrive 'other.xml'
        [IO.File]::WriteAllText($file, '<unattend xmlns="urn:schemas-microsoft-com:unattend"><settings pass="oobeSystem"/></unattend>')
        Set-UnattendComputerName -Path $file -Name 'PC-02'
        $names = New-Object Xml.XmlNamespaceManager((New-Object Xml.NameTable)); $names.AddNamespace('u', 'urn:schemas-microsoft-com:unattend')
        $document = New-Object Xml.XmlDocument; $document.Load($file)
        $document.SelectSingleNode("/u:unattend/u:settings[@pass='specialize']/u:component[@name='Microsoft-Windows-Shell-Setup']/u:ComputerName", $names).InnerText | Should -Be 'PC-02'
    }
}

Describe 'Protected data' {
    BeforeAll {
        foreach ($name in 'Get-CimInstance', 'Set-Acl') { if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($ClassName, $Filter, $LiteralPath, $AclObject) } } }
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { }
        Mock Set-PrivateFolder { [void][IO.Directory]::CreateDirectory($Path) }
        $folder = Join-Path $TestDrive 'private'
        $secret = 'p"á\ñ:$ `x 日本'
    }
    BeforeEach {
        Mock Get-CimInstance { New-Object psobject -Property @{ UUID = 'AAAA-1'; IdentifyingNumber = 'SN1' } }
        Write-ProtectedFile -Directory $folder -Name 'd' -Text $secret
    }

    It 'recovers the text, and the files do not contain it' {
        Read-ProtectedFile -Directory $folder -Name 'd' | Should -BeExactly $secret
        foreach ($file in 'd.dat', 'd.key') { [Text.Encoding]::UTF8.GetString([IO.File]::ReadAllBytes((Join-Path $folder $file))) | Should -Not -Match ([regex]::Escape($secret)) }
    }
    It 'uses a new key every time' {
        $first = [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $folder 'd.key')))
        Write-ProtectedFile -Directory $folder -Name 'd' -Text $secret
        [Convert]::ToBase64String([IO.File]::ReadAllBytes((Join-Path $folder 'd.key'))) | Should -Not -BeExactly $first
    }
    It 'cannot be read on another computer' {
        Mock Get-CimInstance { New-Object psobject -Property @{ UUID = 'BBBB-2'; IdentifyingNumber = 'SN1' } }
        { Read-ProtectedFile -Directory $folder -Name 'd' } | Should -Throw 'another computer'
    }
    It 'detects a changed byte' {
        $file = Join-Path $folder 'd.dat'
        $bytes = [IO.File]::ReadAllBytes($file); $bytes[20] = $bytes[20] -bxor 1; [IO.File]::WriteAllBytes($file, $bytes)
        { Read-ProtectedFile -Directory $folder -Name 'd' } | Should -Throw 'changed'
    }
    It 'deletes both files, and does nothing if they are gone' {
        Remove-ProtectedFile -Directory $folder -Name 'd'
        @(Get-ChildItem -LiteralPath $folder).Count | Should -Be 0
        { Remove-ProtectedFile -Directory $folder -Name 'd' } | Should -Not -Throw
    }
    It 'the code is the same in Win-Install.ps1 and in unattend.xml' {
        $pattern = '(?s)#region Protected data \(this block.*?#endregion'
        $texts = @('Win-Install.ps1', 'unattend.xml' | ForEach-Object { [regex]::Match([IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\Media\scripts\$_")), $pattern).Value })
        $texts[0].Length | Should -BeGreaterThan 1000
        $texts[0] | Should -BeExactly $texts[1]
    }
}

Describe 'Domain account' {
    BeforeAll {
        foreach ($name in 'Get-CimInstance') { if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($ClassName, $Filter) } } }
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        function Get-FailureCode([scriptblock]$Action) { $script:ExitCode = 0; try { & $Action | Out-Null } catch { return $script:ExitCode }; 'no error' }
        function Set-Answer([string[]]$Text) { $script:Answers = New-Object Collections.Queue (, $Text) }
        function New-Check([string]$Status) { New-DomainCheck -Status $Status -Detail 'detail' }
        $script:Log = New-Object Collections.ArrayList
        Mock Write-InstallLog { [void]$script:Log.Add($Message) }
        Mock Write-Host { [void]$script:Log.Add([string]$Object) }
        Mock Read-Host { $answer = $script:Answers.Dequeue(); if ($AsSecureString) { (New-AccountCredential -User 'x' -Secret $answer).Password } else { $answer } }
        Mock Connect-InstallNetwork { }
        $answerFile = Join-Path $PSScriptRoot '..\Media\scripts\unattend.xml'
        $media = New-Object psobject -Property @{ Letter = @() }
    }
    BeforeEach { $script:Log.Clear(); $script:Prepared = $null; $DomainOU = ''; $DomainController = ''; $DomainJoinMode = 'Auto' }

    Context 'Request' {
        It 'user <User> -> <Expected>' -TestCases @(
            @{ User = 'ana'; Domain = 'corp.example.com'; Expected = 'ana@corp.example.com' }, @{ User = 'ana'; Domain = 'CORP'; Expected = 'CORP\ana' }
            @{ User = 'OTHER\ana'; Domain = 'corp.example.com'; Expected = 'OTHER\ana' }, @{ User = 'ana@example.com'; Domain = 'corp.example.com'; Expected = 'ana@example.com' }) {
            param($User, $Domain, $Expected)
            Format-DomainUser -User $User -Domain $Domain | Should -Be $Expected
        }
        It 'asks again until the domain accepts the account' {
            Set-Answer 'ana', 'bad-Secret1', 'ana', 'good-Secret2'
            Mock Test-DomainAccount { if ($Credential.GetNetworkCredential().Password -eq 'good-Secret2') { New-Check Valid } else { New-Check Rejected } }
            $account = Request-DomainAccount -Domain 'corp.example.com' -Server 'corp.example.com'
            $account.Checked | Should -Be $true
            $account.Credential.GetNetworkCredential().Password | Should -BeExactly 'good-Secret2'
            Assert-MockCalled Test-DomainAccount -Times 2 -Exactly -Scope It
            ($script:Log -join "`n") | Should -Not -Match 'Secret'
        }
        It 'a rejected account cannot skip the check' {
            Set-Answer 'ana', 'bad', ''
            Mock Test-DomainAccount { New-Check Rejected }
            Request-DomainAccount -Domain 'corp.example.com' -Server 'corp.example.com' | Should -BeNullOrEmpty
            ($script:Log -join "`n") | Should -Not -Match 'WITHOUT checking'
        }
        It '<Status>: the check can be skipped' -TestCases @(@{ Status = 'Unreachable' }, @{ Status = 'Unknown' }) {
            param($Status)
            Set-Answer 'ana', 'pw', '3'
            Mock Test-DomainAccount { New-Check $Status }
            $account = Request-DomainAccount -Domain 'corp.example.com' -Server 'corp.example.com'
            $account.Checked | Should -Be $false
            $account.Credential.UserName | Should -Be 'ana@corp.example.com'
        }
        It 'without a domain controller: check again, change the account, or do not join' {
            Set-Answer 'ana', 'pw', '1', '2', 'eva', 'pw2', '0'
            Mock Test-DomainAccount { New-Check Unreachable }
            Request-DomainAccount -Domain 'corp.example.com' -Server 'corp.example.com' | Should -BeNullOrEmpty
            Assert-MockCalled Test-DomainAccount -Times 3 -Exactly -Scope It
            $script:Answers.Count | Should -Be 0
        }
        It 'an empty password is never sent: it would open an anonymous session' {
            Set-Answer 'ana', '', ''
            Mock Test-DomainAccount { New-Check Valid }
            Request-DomainAccount -Domain 'corp.example.com' -Server 'corp.example.com' | Should -BeNullOrEmpty
            Assert-MockCalled Test-DomainAccount -Times 0 -Exactly -Scope It
        }
        It 'stops if the organizational unit does not exist, and warns if the computer account does' {
            Set-Answer 'ana', 'pw'
            Mock Test-DomainAccount { $check = New-Check Valid; $check.MissingOU = $true; $check }
            Get-FailureCode { Request-DomainAccount -Domain 'd.e' -Server 'd.e' -OU 'OU=x,DC=d,DC=e' } | Should -Be 10023
            Set-Answer 'ana', 'pw'
            Mock Test-DomainAccount { $check = New-Check Valid; $check.ExistingAccount = 'CN=PC,DC=d,DC=e'; $check }
            (Request-DomainAccount -Domain 'd.e' -Server 'd.e' -Name 'PC').Checked | Should -Be $true
            ($script:Log -join "`n") | Should -Match 'CN=PC,DC=d,DC=e.*2732'
        }
    }

    Context 'Check' {
        BeforeAll { $credential = New-AccountCredential -User 'ana@d.e' -Secret 'pw' }
        It 'SMB code <Code> -> <Expected>' -TestCases @(
            @{ Code = 0; Expected = 'Valid' }, @{ Code = 1326; Expected = 'Rejected' }, @{ Code = 1909; Expected = 'Rejected' }, @{ Code = 1331; Expected = 'Rejected' }
            @{ Code = 53; Expected = 'Unreachable' }, @{ Code = 1231; Expected = 'Unreachable' }, @{ Code = 5; Expected = 'Unknown' }, @{ Code = 1219; Expected = 'Unknown' }) {
            param($Code, $Expected)
            Mock Connect-SmbShare { $Code }
            Mock Disconnect-ImageShare { }
            (Test-DomainSmb -Server 's' -Credential $credential).Status | Should -Be $Expected
            Assert-MockCalled Connect-SmbShare -Times 1 -Exactly -Scope It -ParameterFilter { $Root -eq '\\s\IPC$' -and $SignOnly }
        }
        It 'without LDAP in WinPE the result is Unknown, not a failure' {
            Mock Add-Type { throw 'not found' }
            (Test-DomainLdap -Server 's' -Credential $credential).Status | Should -Be 'Unknown'
        }
    }

    Context 'Order of the checks' {
        BeforeAll { $credential = New-AccountCredential -User 'ana@d.e' -Secret 'pw' }
        It 'LDAP <Ldap>: SMB is tried <Times> times' -TestCases @(
            @{ Ldap = 'Valid'; Times = 0 }, @{ Ldap = 'Rejected'; Times = 0 }, @{ Ldap = 'Unreachable'; Times = 1 }, @{ Ldap = 'Unknown'; Times = 1 }) {
            param($Ldap, $Times)
            Mock Test-DomainLdap { New-Check $Ldap }
            Mock Test-DomainSmb { New-Check Valid }
            (Test-DomainAccount -Server 's' -Credential $credential).Status | Should -Be $(if ($Ldap -eq 'Rejected') { 'Rejected' } else { 'Valid' })
            Assert-MockCalled Test-DomainSmb -Times $Times -Exactly -Scope It
        }
    }

    Context 'Decision to join' {
        BeforeAll { Mock Request-DomainAccount { New-Object psobject -Property @{ Credential = (New-AccountCredential -User 'ana@d.e' -Secret 'pw'); Checked = $true } } }
        It '<Case>' -TestCases @(
            @{ Case = 'Off: never asks'; JoinMode = 'Off'; Disk = 'Menu'; Name = 'd.e'; Answer = @(); Expected = '' }
            @{ Case = 'menu: Enter accepts the configured domain'; JoinMode = 'Auto'; Disk = 'Menu'; Name = 'd.e'; Answer = @(''); Expected = 'd.e' }
            @{ Case = 'menu: 0 does not join'; JoinMode = 'Auto'; Disk = 'Menu'; Name = 'd.e'; Answer = @('0'); Expected = '' }
            @{ Case = 'menu without a configured domain: Enter does not join'; JoinMode = 'Auto'; Disk = 'Menu'; Name = ''; Answer = @(''); Expected = '' }
            @{ Case = 'menu: another domain, after one that is not valid'; JoinMode = 'Auto'; Disk = 'Menu'; Name = ''; Answer = @('a b', 'x.y.z'); Expected = 'x.y.z' }
            @{ Case = 'unattended with a domain: joins'; JoinMode = 'Auto'; Disk = 'Format'; Name = 'd.e'; Answer = @(); Expected = 'd.e' }
            @{ Case = 'unattended without a domain: does not join'; JoinMode = 'Auto'; Disk = 'Format'; Name = ''; Answer = @(); Expected = '' }) {
            param($Case, $JoinMode, $Disk, $Name, $Answer, $Expected)
            $DomainJoinMode = $JoinMode; $DiskMode = $Disk; $DomainName = $Name
            Set-Answer $Answer
            $join = Resolve-DomainJoin -Media $media -AnswerFile $answerFile -Name 'PC'
            "$(if ($join) { $join.Domain })" | Should -Be $Expected
            Assert-MockCalled Connect-InstallNetwork -Times $(if ($Expected) { 1 } else { 0 }) -Exactly -Scope It
        }
        It 'the configured unit and controller are used only with the configured domain' {
            $DiskMode = 'Menu'; $DomainName = 'd.e'; $DomainOU = 'OU=x,DC=d,DC=e'; $DomainController = 'dc1.d.e'
            Set-Answer ''
            (Resolve-DomainJoin -Media $media -AnswerFile $answerFile).OU | Should -Be 'OU=x,DC=d,DC=e'
            Assert-MockCalled Request-DomainAccount -Times 1 -Exactly -Scope It -ParameterFilter { $Server -eq 'dc1.d.e' }
            Set-Answer 'x.y'
            $join = Resolve-DomainJoin -Media $media -AnswerFile $answerFile
            "$($join.OU)$($join.Controller)" | Should -Be ''
        }
        It 'unattended and nobody types the account: stops before touching the disk' {
            Mock Request-DomainAccount { }
            $DiskMode = 'Format'; $DomainName = 'd.e'
            Get-FailureCode { Resolve-DomainJoin -Media $media -AnswerFile $answerFile } | Should -Be 10023
        }
        It 'an answer file that cannot join: stops if there is a domain, and does not ask if there is none' {
            $file = Join-Path $TestDrive 'plain.xml'
            [IO.File]::WriteAllText($file, '<unattend xmlns="urn:schemas-microsoft-com:unattend"><settings pass="specialize"/></unattend>')
            $DiskMode = 'Menu'; $DomainName = 'd.e'
            foreach ($path in $file, '') { Get-FailureCode { Resolve-DomainJoin -Media $media -AnswerFile $path } | Should -Be 10023 }
            $DomainName = ''
            Resolve-DomainJoin -Media $media -AnswerFile $file | Should -BeNullOrEmpty
            Assert-MockCalled Read-Host -Times 0 -Exactly -Scope It
        }
        It 'a prepared account is used without asking or connecting' {
            $script:Prepared = New-Object psobject -Property @{ DomainName = 'd.e'; DomainCredential = (New-AccountCredential -User 'eva@d.e' -Secret 'x') }
            $DiskMode = 'Format'; $DomainName = 'd.e'
            (Resolve-DomainJoin -Media $media -AnswerFile $answerFile).Credential.UserName | Should -Be 'eva@d.e'
            Assert-MockCalled Request-DomainAccount -Times 0 -Exactly -Scope It
            Assert-MockCalled Connect-InstallNetwork -Times 0 -Exactly -Scope It
        }
    }

    Context 'Handover to the new Windows' {
        BeforeAll { $join = New-Object psobject -Property @{ Domain = 'd.e'; OU = ''; Controller = ''; Credential = (New-AccountCredential -User 'ana@d.e' -Secret 'pw-Secret') } }
        It 'edition <Edition>: stopped before the disk is touched = <Stopped>' -TestCases @(
            @{ Edition = 'Core'; Stopped = $true }, @{ Edition = 'CoreSingleLanguage'; Stopped = $true }, @{ Edition = 'Professional'; Stopped = $false }, @{ Edition = 'Enterprise'; Stopped = $false }, @{ Edition = ''; Stopped = $false }) {
            param($Edition, $Stopped)
            $source = New-Object psobject -Property @{ Detail = (New-Object psobject -Property @{ Name = 'W'; EditionId = $Edition }) }
            Get-FailureCode { Assert-DomainEdition -Source $source } | Should -Be $(if ($Stopped) { 10010 } else { 'no error' })
        }
        It 'the account goes only in the protected file' {
            $script:Saved = $null
            Mock Write-ProtectedFile { $script:Saved = @{ Directory = $Directory; Text = $Text } }
            Install-DomainJoin -Join $join -Name 'PC' -EditionId 'Professional' -WindowsLetter W
            $script:Saved.Directory | Should -Be 'W:\Windows\Win-Install'
            $data = $script:Saved.Text | ConvertFrom-Json
            $data.Password | Should -BeExactly 'pw-Secret'
            $data.ComputerName | Should -Be 'PC'
            ($script:Log -join "`n") | Should -Not -Match 'pw-Secret'
        }
        It 'Home, or an error: warns and does not stop an installation that is already done' {
            Mock Write-ProtectedFile { throw 'x' }
            Mock Remove-ProtectedFile { }
            Get-FailureCode { Install-DomainJoin -Join $join -Name 'PC' -EditionId 'Core' -WindowsLetter W } | Should -Be 'no error'
            Assert-MockCalled Write-ProtectedFile -Times 0 -Exactly -Scope It
            Get-FailureCode { Install-DomainJoin -Join $join -Name 'PC' -EditionId 'Professional' -WindowsLetter W } | Should -Be 'no error'
            Assert-MockCalled Remove-ProtectedFile -Times 1 -Exactly -Scope It
        }
    }
}

Describe 'DomainScript in unattend.xml' {
    BeforeAll {
        foreach ($name in 'Get-CimInstance', 'Get-ScheduledTask', 'Unregister-ScheduledTask') { if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($ClassName, $TaskName, $Confirm) } } }
        if (-not $env:SystemRoot) { $env:SystemRoot = [IO.Path]::GetTempPath() }
        $xml = New-Object Xml.XmlDocument
        $xml.Load((Join-Path $PSScriptRoot '..\Media\scripts\unattend.xml'))
        $file = Join-Path $TestDrive 'domain.ps1'
        [IO.File]::WriteAllText($file, $xml.GetElementsByTagName('DomainScript').Item(0).InnerText, (New-Object Text.UTF8Encoding($true)))
        . $file -Stage LoadOnly
        $script:Log = New-Object Collections.ArrayList
        function New-JoinText([string]$OU = '', [string]$Created = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')) {
            ConvertTo-Json @{ Domain = 'd.e'; OU = $OU; Controller = ''; ComputerName = ''; RetryHours = 72; User = 'ana@d.e'; Password = 'pw-Secret'; Created = $Created }
        }
        Mock Write-DomainLog { [void]$script:Log.Add($Message) }
        Mock Remove-ProtectedFile { }
        Mock Unregister-ScheduledTask { }
        Mock Show-Notice { }
        Mock Restart-Device { }
        Mock Start-Sleep { }
    }
    BeforeEach {
        $script:Log.Clear()
        Mock Get-JoinState { '' }
        Mock Test-NamePending { $false }
        Mock Read-ProtectedFile { New-JoinText }
        Mock Get-ScheduledTask { }
    }

    It 'joins, deletes the account, and restarts' {
        Mock Invoke-NetJoin { 0 }
        Invoke-Join
        Assert-MockCalled Invoke-NetJoin -Times 1 -Exactly -Scope It -ParameterFilter { $Target -eq 'd.e' -and $Option -eq 3 }
        Assert-MockCalled Remove-ProtectedFile -Times 1 -Exactly -Scope It
        Assert-MockCalled Unregister-ScheduledTask -Times 1 -Exactly -Scope It
        Assert-MockCalled Restart-Device -Times 1 -Exactly -Scope It
        ($script:Log -join "`n") | Should -Not -Match 'pw-Secret'
    }
    It 'keeps the account and tries again while there is no domain controller' {
        $script:Codes = New-Object Collections.Queue (, @(1355, 1355, 53, 0))
        Mock Invoke-NetJoin { $script:Codes.Dequeue() }
        Invoke-Join
        Assert-MockCalled Invoke-NetJoin -Times 4 -Exactly -Scope It
        Assert-MockCalled Remove-ProtectedFile -Times 1 -Exactly -Scope It
        Assert-MockCalled Restart-Device -Times 1 -Exactly -Scope It
    }
    It 'code <Code>: does not insist, deletes the account, and says so' -TestCases @(@{ Code = 1326 }, @{ Code = 1909 }, @{ Code = 5 }, @{ Code = 2732 }, @{ Code = 8557 }) {
        param($Code)
        Mock Invoke-NetJoin { $Code }
        Invoke-Join
        Assert-MockCalled Invoke-NetJoin -Times 1 -Exactly -Scope It
        Assert-MockCalled Remove-ProtectedFile -Times 1 -Exactly -Scope It
        Assert-MockCalled Show-Notice -Times 1 -Exactly -Scope It
        Assert-MockCalled Restart-Device -Times 0 -Exactly -Scope It
    }
    It 'an account that exists in another unit is used where it is' {
        Mock Read-ProtectedFile { New-JoinText -OU 'OU=x,DC=d,DC=e' }
        Mock Invoke-NetJoin { if ($OU) { 2224 } else { 0 } }
        Invoke-Join
        Assert-MockCalled Invoke-NetJoin -Times 1 -Exactly -Scope It -ParameterFilter { -not $OU -and $Option -eq 1 }
        Assert-MockCalled Restart-Device -Times 1 -Exactly -Scope It
    }
    It 'uses the new name if Windows has not restarted since it was set' {
        Mock Test-NamePending { $true }
        Mock Invoke-NetJoin { 0 }
        Invoke-Join
        Assert-MockCalled Invoke-NetJoin -Times 1 -Exactly -Scope It -ParameterFilter { $Option -eq 0x403 }
    }
    It 'waits for the task that restores the network' {
        $script:Left = 3
        Mock Get-ScheduledTask { if ($script:Left-- -gt 0) { 'task' } }
        Mock Invoke-NetJoin { 0 }
        Invoke-Join
        Assert-MockCalled Start-Sleep -Times 3 -Exactly -Scope It
        Assert-MockCalled Invoke-NetJoin -Times 1 -Exactly -Scope It
    }
    It '<Case>: finishes without trying to join' -TestCases @(@{ Case = 'expired account' }, @{ Case = 'unreadable data' }, @{ Case = 'already in a domain' }) {
        param($Case)
        Mock Invoke-NetJoin { 0 }
        switch ($Case) {
            'expired account' { Mock Read-ProtectedFile { New-JoinText -Created '2020-01-01 00:00:00' } }
            'unreadable data' { Mock Read-ProtectedFile { throw 'x' } }
            'already in a domain' { Mock Get-JoinState { 'd.e' } }
        }
        Invoke-Join
        Assert-MockCalled Invoke-NetJoin -Times 0 -Exactly -Scope It
        Assert-MockCalled Remove-ProtectedFile -Times 1 -Exactly -Scope It
        Assert-MockCalled Unregister-ScheduledTask -Times 1 -Exactly -Scope It
    }
}

Describe 'Prepared reinstallation in WinPE' {
    BeforeAll {
        foreach ($name in 'Get-Disk', 'Get-Partition', 'Get-CimInstance', 'Get-PhysicalDisk') { if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($Number, $DiskNumber, $PartitionNumber, $DriveLetter, $ClassName, $Filter) } } }
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        if (-not $env:SystemRoot) { $env:SystemRoot = $env:TEMP }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        function Get-FailureCode([scriptblock]$Action) { $script:ExitCode = 0; try { & $Action | Out-Null } catch { return $script:ExitCode }; 'no error' }
        function New-Text([double]$Hours = 0, [int]$Version = 1) {
            ConvertTo-Json -Depth 5 @{
                Version = $Version; Created = (Get-Date).AddHours(-$Hours).ToString('yyyy-MM-dd HH:mm:ss'); Setting = @{ DiskMode = 'Format'; DomainName = 'd.e' }; WifiProfile = ''
                Disk = @{ Guid = '{g1}'; Size = 512GB; PartitionGuid = '{p3}' }; DomainCredential = @{ User = 'ana@d.e'; Password = 'x' }; ServerCredential = @(@{ Server = 'srv'; User = 'u'; Password = 'y' })
            }
        }
        function New-Inventory([string]$Reason = '') { New-Object psobject -Property @{ Number = 2; Name = 'D'; Size = 512GB; IsSsd = $true; Reason = $Reason } }
        $script:Log = New-Object Collections.ArrayList
        Mock Write-InstallLog { [void]$script:Log.Add($Message) }
        Mock Get-CimInstance { New-Object psobject -Property @{ DeviceID = 'D:'; DriveType = 3 } }
        Mock Test-VolumeFile { $true }
    }
    BeforeEach {
        $script:Prepared = ConvertFrom-PreparedText -Text (New-Text) -Letter D; $DiskMode = 'Format'; $SsdOverprovision = $true
        Mock Get-Disk { New-Object psobject -Property @{ Number = 0; Guid = '{g0}'; Size = 512GB }; New-Object psobject -Property @{ Number = 2; Guid = '{g1}'; Size = 512GB } }
        Mock Get-Partition { New-Object psobject -Property @{ PartitionNumber = 3; Guid = '{p3}' } }
        Mock Get-PartitionInfo { New-Object psobject -Property @{ Number = 3; Letter = 'D'; HasWindows = $true; Locked = $false } }
    }
    AfterAll { $script:Prepared = $null; $script:StagedDisk = -1; $script:StagedLetter = '' }

    It 'reads the settings and the accounts' {
        $script:Prepared.Setting.DiskMode | Should -Be 'Format'
        $script:Prepared.DomainCredential.UserName | Should -Be 'ana@d.e'
        $script:Prepared.ServerCredential['srv'].GetNetworkCredential().Password | Should -Be 'y'
    }
    It 'ignores what is <Case>' -TestCases @(@{ Case = 'too old' }, @{ Case = 'in an unknown format' }, @{ Case = 'for another computer' }) {
        param($Case)
        switch ($Case) {
            'too old' { Mock Read-ProtectedFile { New-Text -Hours 25 } }
            'in an unknown format' { Mock Read-ProtectedFile { New-Text -Version 2 } }
            'for another computer' { Mock Read-ProtectedFile { throw 'the file was changed or belongs to another computer' } }
        }
        $script:Log.Clear()
        Find-PreparedInstall | Should -BeNullOrEmpty
        ($script:Log -join "`n") | Should -Match 'ignored'
    }
    It 'finds one that is valid' {
        Mock Read-ProtectedFile { New-Text -Hours 3 }
        (Find-PreparedInstall).Letter | Should -Be 'D'
    }
    It 'recognizes the disk by its identifier, even if the number changed' {
        $plan = Get-UnattendedPlan -Inventory (New-Inventory)
        $plan.Action | Should -Be 'Format'
        $plan.Disk.Number | Should -Be 2
        $plan.ReserveMB | Should -BeGreaterThan 0
    }
    It 'WindowsOld: recognizes the partition' {
        $DiskMode = 'WindowsOld'
        (Get-UnattendedPlan -Inventory (New-Inventory)).Partition.Number | Should -Be 3
    }
    It 'stops if <Case> (code <Code>)' -TestCases @(
        @{ Case = 'the disk is not there'; Code = 10024 }, @{ Case = 'the disk has a clone'; Code = 10024 }, @{ Case = 'the size is different'; Code = 10024 }
        @{ Case = 'the disk is now the media'; Code = 10005 }, @{ Case = 'the partition is gone'; Code = 10024 }, @{ Case = 'the partition is locked'; Code = 10017 }) {
        param($Case, $Code)
        $reason = ''
        switch ($Case) {
            'the disk is not there' { Mock Get-Disk { New-Object psobject -Property @{ Number = 0; Guid = '{g0}'; Size = 512GB } } }
            'the disk has a clone' { Mock Get-Disk { foreach ($n in 1, 2) { New-Object psobject -Property @{ Number = $n; Guid = '{g1}'; Size = 512GB } } } }
            'the size is different' { Mock Get-Disk { New-Object psobject -Property @{ Number = 2; Guid = '{g1}'; Size = 256GB } } }
            'the disk is now the media' { $reason = 'INSTALLATION MEDIA' }
            'the partition is gone' { $DiskMode = 'WindowsOld'; Mock Get-Partition { New-Object psobject -Property @{ PartitionNumber = 3; Guid = '{other}' } } }
            'the partition is locked' { $DiskMode = 'WindowsOld'; Mock Get-PartitionInfo { New-Object psobject -Property @{ Number = 3; Letter = 'D'; HasWindows = $false; Locked = $true } } }
        }
        Get-FailureCode { Get-UnattendedPlan -Inventory (New-Inventory $reason) } | Should -Be $Code
    }
    Context 'WinPE started from the target disk' {
        BeforeAll { $env:WINPE_MEDIA = ''; $env:SystemDrive = 'X:' }
        BeforeEach {
            $script:Source = 'D:\'; $script:NumberOf = @{ D = 2; W = 2; E = 5 }; $script:Bus = 'NVMe'
            Mock Test-Path { $false }
            Mock Get-ItemProperty { New-Object psobject -Property @{ PEBootRamdiskSourceDrive = $script:Source } }
            Mock Find-BootMediaLetter { }
            Mock Test-VolumeFile { $true }
            Mock Get-CimInstance { New-Object psobject -Property @{ DeviceID = 'D:'; DriveType = 3; Size = 1GB } } -ParameterFilter { -not $Filter }
            Mock Get-CimInstance { } -ParameterFilter { $Filter }
            Mock Resolve-DriveLetter {
                $known = $script:NumberOf.ContainsKey($Letter)
                New-Object psobject -Property @{ Letter = $Letter; Kind = $(if ($known) { 'Disk' } else { 'Unknown' }); Number = $(if ($known) { $script:NumberOf[$Letter] } else { -1 }) }
            }
            Mock Get-Disk { New-Object psobject -Property @{ Number = $Number; Guid = '{g1}'; Size = 512GB; BusType = $script:Bus; Path = 'p'; SerialNumber = 's'; FriendlyName = 'D' } }
            Set-StagedDisk -Letter D
        }
        It '<Case>: the disk can be erased, also in the second step (SSD reserve)' -TestCases @(
            @{ Case = 'Windows still reports the old letter'; Source = 'D:\'; Gone = $true }, @{ Case = 'Windows reports the new partition of the same disk'; Source = 'W:\'; Gone = $true }
            @{ Case = 'before erasing'; Source = 'D:\'; Gone = $false }) {
            param($Case, $Source, $Gone)
            $script:Source = $Source
            if ($Gone) { $script:NumberOf.Remove('D') }
            $disk = New-Object psobject -Property @{ Number = 2; Fingerprint = 'p|s|D|549755813888' }
            Get-FailureCode { Assert-DiskSafe -Disk $disk } | Should -Be 'no error'
        }
        It 'another disk that WinPE reports as its source is still protected' {
            $script:Source = 'E:\'
            Get-FailureCode { Assert-DiskSafe -Disk (New-Object psobject -Property @{ Number = 5; Fingerprint = 'p|s|D|549755813888' }) } | Should -Be 10007
        }
        It 'the script leaves the disk before it is erased, even if that disk has a boot.wim' {
            Mock Find-DiskFile { 'D:\sources\boot.wim' }
            Get-RelocationDisk -ScriptDirectory 'D:\scripts' | Should -Be 2
            $script:StagedDisk = -1; $script:StagedLetter = ''
            Get-RelocationDisk -ScriptDirectory 'D:\scripts' | Should -Be -1
        }
        It 'without prepared answers, finds the disk by the copy of WinPE' {
            $script:StagedDisk = -1; $script:StagedLetter = ''
            Set-StagedDisk
            "$($script:StagedDisk) $($script:StagedLetter)" | Should -Be '2 D'
        }
        It 'a removable drive never counts as the target' {
            $script:Bus = 'USB'
            Set-StagedDisk -Letter D
            $script:StagedDisk | Should -Be -1
        }
    }
    It 'what was copied from an ISO (read-only) can be changed and deleted' {
        $folder = Join-Path $TestDrive 'iso'; [void][IO.Directory]::CreateDirectory((Join-Path $folder 'sub'))
        $file = Join-Path (Join-Path $folder 'sub') 'a.txt'
        [IO.File]::WriteAllText($file, 'x'); [IO.File]::SetAttributes($file, [IO.FileAttributes]::ReadOnly)
        Clear-ReadOnly -Path $folder
        (New-Object IO.FileInfo($file)).IsReadOnly | Should -Be $false
    }
    It 'deletes its files and boot entries, but not a scripts folder that it did not create' {
        $scripts = Join-Path $TestDrive 'scripts'; $folder = Join-Path $TestDrive 'prepared'
        Mock Get-PreparedDirectory { $folder }
        Mock Get-PreparedScriptDirectory { $scripts }
        Mock Invoke-Tool { New-Object psobject -Property @{ ExitCode = 0; Output = @() } }
        foreach ($own in $false, $true) {
            foreach ($path in $scripts, $folder) { [void][IO.Directory]::CreateDirectory($path) }
            [IO.File]::WriteAllText((Join-Path $folder 'boot.json'), '{"Entry":["{a}","{b}"]}')
            if ($own) { [IO.File]::WriteAllText((Join-Path $scripts 'Win-Install.staged'), '') }
            Remove-PreparedBoot -Letter D -SystemLetter S
            [IO.Directory]::Exists($folder) | Should -Be $false
            [IO.Directory]::Exists($scripts) | Should -Be (-not $own)
        }
        Assert-MockCalled Invoke-Tool -Times 4 -Exactly -Scope It -ParameterFilter { $ArgumentList[0] -eq '/store' -and $ArgumentList[1] -eq 'S:\EFI\Microsoft\Boot\BCD' -and $ArgumentList[2] -eq '/delete' }
    }
}

Describe 'Image left on the disk by Start-WinReinstall.ps1' {
    BeforeAll {
        foreach ($name in 'Get-Disk', 'Get-Partition', 'Get-CimInstance', 'Add-PartitionAccessPath', 'Get-PSDrive') { if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($Number, $DiskNumber, $PartitionNumber, $DriveLetter, $ClassName, $Filter, $AccessPath, $PSProvider) } } }
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        if (-not $env:SystemRoot) { $env:SystemRoot = $env:TEMP }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        function Get-FailureCode([scriptblock]$Action) { $script:ExitCode = 0; try { & $Action | Out-Null } catch { return $script:ExitCode }; 'no error' }
        Mock Write-InstallLog { }
        # A disk that obeys the diskpart commands. Without an offset, a new partition goes in the largest free space: the worst case.
        function Reset-Disk([long]$Size, [object[]]$Partition) { $script:DiskSize = $Size; $script:Table = New-Object Collections.ArrayList; foreach ($p in $Partition) { [void]$script:Table.Add((New-Object psobject -Property $p)) } }
        function Add-ToDisk([long]$Size, [string]$Kind, [string]$OffsetKB) {
            $cursor = [long]1MB; $free = @()
            foreach ($p in @($script:Table | Sort-Object -Property Offset)) { $free += , @($cursor, ($p.Offset - $cursor)); $cursor = $p.Offset + $p.Size }
            $free += , @($cursor, ($script:DiskSize - 1MB - $cursor))
            if ($OffsetKB) { $offset = [long]$OffsetKB * 1KB; if (-not @($free | Where-Object { $offset -ge $_[0] -and $offset + $Size -le $_[0] + $_[1] }).Count) { throw "$Kind does not fit at $offset" } }
            else { $best = $free | Sort-Object -Property { $_[1] } -Descending | Select-Object -First 1; if ($best[1] -lt $Size) { throw "no space for $Kind" }; $offset = $best[0] }
            $number = 1; while (@($script:Table | Where-Object { $_.Number -eq $number }).Count) { $number++ }
            [void]$script:Table.Add((New-Object psobject -Property @{ Number = $number; Offset = $offset; Size = $Size; Kind = $Kind; Letter = ''; GptType = ''; Guid = "{$Kind}"; HasWindows = $false; Locked = $false }))
            $number
        }
        function Invoke-FakeDiskPart([string[]]$Command) {
            $selected = 0
            foreach ($line in $Command) {
                $current = $script:Table | Where-Object { $_.Number -eq $selected }
                switch -Regex ($line) {
                    '^clean$' { $script:Table.Clear() }
                    '^select partition (\d+)$' { $selected = [int]$Matches[1]; if (-not @($script:Table | Where-Object { $_.Number -eq $selected }).Count) { throw "partition $selected does not exist" } }
                    '^delete partition override$' { $script:Table.Remove($current) }
                    '^create partition (efi|msr|primary) size=(\d+)( offset=(\d+))?$' { $selected = Add-ToDisk ([long]$Matches[2] * 1MB) $Matches[1] $(if ($Matches.ContainsKey(4)) { $Matches[4] }) }
                    '^create partition primary$' { $selected = Add-ToDisk 1MB 'trim' }
                    '^format .*label="(\w+)"' { $current.Kind = $Matches[1] }
                    '^assign letter=(\w)$' { $current.Letter = $Matches[1] }
                    '^extend size=(\d+)$' {
                        $end = $current.Offset + $current.Size + [long]$Matches[1] * 1MB
                        if ($end -gt $script:DiskSize - 1MB -or @($script:Table | Where-Object { $_.Offset -gt $current.Offset -and $_.Offset -lt $end }).Count) { throw 'no contiguous space' }
                        $current.Size += [long]$Matches[1] * 1MB
                    }
                }
            }
        }
        Mock Invoke-DiskPart { Invoke-FakeDiskPart $Command }
        Mock Get-PartitionInfo { $script:Table }
        Mock Assert-TargetVolume { }
        function New-Part([int]$Number, [long]$Offset, [long]$Size, [string]$Kind) { @{ Number = $Number; Offset = $Offset; Size = $Size; Kind = $Kind; Letter = ''; GptType = ''; Guid = "{$Kind}"; HasWindows = $false; Locked = $false } }
    }

    Context 'Erasing the disk around the image' {
        It '<Case>: the image survives, and the final layout is the normal one' -TestCases @(
            @{ Case = '512 GB SSD, Windows shrunk'; Disk = 512; Reserve = 52429; Parts = @(@(1, 0, 0.3, 'esp'), @(3, 0.32, 505, 'old'), @(5, 505.32, 5.5, 'image'), @(4, 510.9, 1, 'rec')) }
            @{ Case = '512 GB SSD, image in the reserve'; Disk = 512; Reserve = 52429; Parts = @(@(1, 0, 0.3, 'esp'), @(3, 0.32, 459, 'old'), @(4, 459.4, 1, 'rec'), @(5, 506, 5.5, 'image')) }
            @{ Case = '64 GB disk without reserve'; Disk = 64; Reserve = 0; Parts = @(@(1, 0, 0.1, 'esp'), @(3, 0.2, 57, 'old'), @(4, 57.2, 5.5, 'image')) }
            @{ Case = 'data partition after it'; Disk = 1000; Reserve = 0; Parts = @(@(1, 0, 0.1, 'esp'), @(3, 0.2, 100, 'old'), @(5, 100.2, 5.5, 'image'), @(4, 106, 800, 'data')) }) {
            param($Case, $Disk, $Reserve, $Parts)
            Reset-Disk ($Disk * 1GB) @($Parts | ForEach-Object { New-Part $_[0] ([long][Math]::Floor($_[1] * 1024 + 1) * 1MB) ([long][Math]::Floor($_[2] * 1024) * 1MB) $_[3] })
            $RecoveryPartitionMB = 1024
            $image = $script:Table | Where-Object { $_.Kind -eq 'image' } | ForEach-Object { New-Object psobject -Property @{ Number = $_.Number; Offset = $_.Offset; Size = $_.Size } }
            $drive = New-Object psobject -Property @{ Number = 0; Size = $Disk * 1GB }
            $plan = New-Object psobject -Property @{ Action = 'Format'; Disk = $drive; Partition = $null; ReserveMB = $Reserve; ImagePartition = $image }
            Mock Get-FreeDriveLetter { if ($Count -eq 3) { 'W', 'S', 'R' } else { 'R' } }

            Assert-PlanFeasible -Plan $plan -RequiredBytes 20GB
            $made = Initialize-Target -Plan $plan
            $made.Recovery | Should -Be ''
            (@($script:Table | Sort-Object -Property Offset | ForEach-Object { $_.Kind }) -join ',') | Should -Be 'System,msr,Windows,image'
            ($script:Table | Where-Object { $_.Kind -eq 'image' }).Offset | Should -Be $image.Offset

            Complete-Target -Plan $plan -WindowsLetter 'W' | Should -Be 'R'
            (@($script:Table | Sort-Object -Property Offset | ForEach-Object { $_.Kind }) -join ',') | Should -Be 'System,msr,Windows,Recovery'
            [int](($script:Table | Where-Object { $_.Kind -eq 'Windows' }).Size / 1MB) | Should -Be (Get-WindowsPartitionMB -Disk $drive -ReserveMB $Reserve)
        }
        It 'without an image on the disk, everything is cleaned as always' {
            Reset-Disk 512GB @((New-Part 1 1MB 100GB 'old'))
            $drive = New-Object psobject -Property @{ Number = 0; Size = 512GB }
            Mock Get-FreeDriveLetter { 'W', 'S', 'R' }
            $plan = New-Object psobject -Property @{ Action = 'Format'; Disk = $drive; Partition = $null; ReserveMB = 0 }
            (Initialize-Target -Plan $plan).Recovery | Should -Be 'R'
            (@($script:Table | Sort-Object -Property Offset | ForEach-Object { $_.Kind }) -join ',') | Should -Be 'System,msr,Windows,Recovery'
            Complete-Target -Plan $plan -WindowsLetter 'W' | Should -BeNullOrEmpty
        }
        It 'the plan is refused if the new Windows does not fit before the image' {
            $plan = New-Object psobject -Property @{ Action = 'Format'; Disk = (New-Object psobject -Property @{ Number = 0; Size = 512GB }); Partition = $null; ReserveMB = 0; ImagePartition = (New-Object psobject -Property @{ Number = 5; Offset = 15GB; Size = 6GB }) }
            Get-FailureCode { Assert-PlanFeasible -Plan $plan -RequiredBytes 20GB } | Should -Be 10016
        }
        It 'nothing is deleted if the partition with the image is not found' {
            Reset-Disk 512GB @((New-Part 1 1MB 100GB 'old'))
            $plan = New-Object psobject -Property @{ Action = 'Format'; Disk = (New-Object psobject -Property @{ Number = 0; Size = 512GB }); Partition = $null; ReserveMB = 0; ImagePartition = (New-Object psobject -Property @{ Number = 5; Offset = 300GB; Size = 6GB }) }
            Mock Get-FreeDriveLetter { 'W', 'S', 'R' }
            Get-FailureCode { Initialize-Target -Plan $plan } | Should -Be 10011
            $script:Table.Count | Should -Be 1
        }
        It 'a problem at the end is a warning: Windows is already installed' {
            Reset-Disk 512GB @((New-Part 1 1MB 100GB 'old'))
            $plan = New-Object psobject -Property @{ Action = 'Format'; Disk = (New-Object psobject -Property @{ Number = 0; Size = 512GB }); Partition = $null; ReserveMB = 0; ImagePartition = (New-Object psobject -Property @{ Number = 5; Offset = 300GB; Size = 6GB }) }
            Get-FailureCode { Complete-Target -Plan $plan -WindowsLetter 'W' } | Should -Be 'no error'
            $script:ExitCode | Should -Be 0
        }
    }

    Context 'Finding and checking it' {
        BeforeEach {
            $SignatureMode = 'Auto'
            $script:Prepared = New-Object psobject -Property @{
                Disk = (New-Object psobject -Property @{ Guid = '{g}'; Size = 512GB })
                Image = (New-Object psobject -Property @{ PartitionGuid = '{i}'; Separate = $true; Path = '/a.wim'; Size = 5; Name = 'win11.wim'; Hash = @('AB'); Algorithm = 'SHA256'; Signed = $true })
            }
            Mock Get-Disk { New-Object psobject -Property @{ Number = 1; Guid = '{g}'; Size = 512GB } }
            Mock Get-Partition { New-Object psobject -Property @{ PartitionNumber = 5; Guid = '{i}' } }
            Mock Get-PartitionInfo { New-Object psobject -Property @{ Number = 5; Letter = ''; Offset = 1; Size = 2 } }
            Mock Get-FreeDriveLetter { 'W' }
            Mock Add-PartitionAccessPath { }
            Mock Get-ImageDetail { throw 'it must not get this far' }
        }
        AfterEach { $script:Prepared = $null }
        It 'stops without touching the disk if <Case> (code <Code>)' -TestCases @(@{ Case = 'the partition is gone'; Code = 10024 }, @{ Case = 'the file is not there'; Code = 10008 }) {
            param($Case, $Code)
            if ($Case -eq 'the partition is gone') { Mock Get-Partition { } }
            Get-FailureCode { Resolve-ImageSource -Media $null } | Should -Be $Code
        }
        It 'the plan keeps its partition only if it is separate (<Separate>)' -TestCases @(@{ Separate = $true }, @{ Separate = $false }) {
            param($Separate)
            $script:Prepared.Image.Separate = $Separate; $DiskMode = 'Format'; $SsdOverprovision = $false
            $plan = Get-PreparedPlan -Inventory (New-Object psobject -Property @{ Number = 1; Reason = ''; IsSsd = $true; Size = 512GB })
            [bool]$plan.ImagePartition | Should -Be $Separate
        }
        It 'does not count as space to download' {
            Get-RequiredSpace -Source (New-Object psobject -Property @{ Type = 'Disk'; Size = 5GB; Detail = (New-Object psobject -Property @{ ExpandedSize = 15GB }) }) | Should -Be ((15 + $FreeSpaceMarginGB) * 1GB)
        }
    }
}

Describe 'TaskScript in unattend.xml' {
    BeforeAll {
        foreach ($name in 'Get-CimInstance', 'Get-ScheduledTask', 'Unregister-ScheduledTask', 'Start-Service') { if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($ClassName, $Filter, $TaskName, $Name, $Confirm) } } }
        if (-not $env:SystemRoot) { $env:SystemRoot = [IO.Path]::GetTempPath() }
        $xml = New-Object Xml.XmlDocument
        $xml.Load((Join-Path $PSScriptRoot '..\Media\scripts\unattend.xml'))
        $file = Join-Path $TestDrive 'tasks.ps1'
        [IO.File]::WriteAllText($file, $xml.GetElementsByTagName('TaskScript').Item(0).InnerText, (New-Object Text.UTF8Encoding($true)))
        . $file -Stage LoadOnly
        $script:Log = New-Object Collections.ArrayList
        Mock Write-TaskLog { [void]$script:Log.Add($Message) }
        Mock Unregister-ScheduledTask { }
        Mock Get-ScheduledTask { }
        Mock Start-Sleep { }
        Mock Start-Service { }
        Mock Show-Notice { }
        Mock Restart-Device { }
        Mock Wait-Network { $true }
        Mock Remove-FirstBootFile { }
        Mock Remove-ProtectedFile { }
    }
    BeforeEach { $script:Log.Clear() }

    It 'the protected data code is the same as in Win-Install.ps1 and DomainScript' {
        $engine = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')) -replace "`r", ''
        foreach ($name in 'Get-ComputerBinding', 'Get-DerivedKey', 'Read-ProtectedFile', 'Remove-ProtectedFile') {
            $pattern = "(?ms)^function $name \{.*?^\}"
            $expected = [regex]::Match($engine, $pattern).Value
            $expected | Should -Not -BeNullOrEmpty
            foreach ($element in 'DomainScript', 'TaskScript') { [regex]::Match(($xml.GetElementsByTagName($element).Item(0).InnerText -replace "`r", ''), $pattern).Value | Should -BeExactly $expected }
        }
    }

    Context 'First boot script' {
        BeforeEach {
            $Folder = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($Folder)
            Mock Get-ChildItem { New-Object psobject -Property @{ Name = 'FirstBoot.ps1'; FullName = 'C:\x\FirstBoot.ps1'; Extension = '.ps1' } }
        }
        It 'code <Code>: done, restart <Restart>' -TestCases @(@{ Code = 0; Restart = 0 }, @{ Code = 3010; Restart = 1 }) {
            param($Code, $Restart)
            Mock Invoke-Program { $Code }
            Invoke-FirstBoot
            Assert-MockCalled Invoke-Program -Times 1 -Exactly -Scope It
            Assert-MockCalled Remove-FirstBootFile -Times 1 -Exactly -Scope It
            Assert-MockCalled Unregister-ScheduledTask -Times 1 -Exactly -Scope It
            Assert-MockCalled Restart-Device -Times $Restart -Exactly -Scope It
        }
        It 'any other code is tried again; after the last attempt, the files stay and there is a notice' {
            Mock Invoke-Program { 1 }
            Invoke-FirstBoot
            Assert-MockCalled Invoke-Program -Times $FirstBootAttempts -Exactly -Scope It
            Assert-MockCalled Remove-FirstBootFile -Times 0 -Exactly -Scope It
            Assert-MockCalled Show-Notice -Times 1 -Exactly -Scope It
            Assert-MockCalled Unregister-ScheduledTask -Times 1 -Exactly -Scope It
        }
        It 'an attempt cut short by a restart also counts' {
            [IO.File]::WriteAllText("$Folder\FirstBoot.attempts", [string]($FirstBootAttempts - 1))
            Mock Invoke-Program { 1 }
            Invoke-FirstBoot
            Assert-MockCalled Invoke-Program -Times 1 -Exactly -Scope It
        }
    }

    Context 'Wi-Fi' {
        BeforeEach {
            $script:Created = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
            Mock Read-ProtectedFile { ConvertTo-Json @{ Created = $script:Created; Network = @(@{ Name = 'Office'; Xml = '<x>pw-Secret</x>' }) } -Depth 4 }
            Mock Test-Network { $true }
        }
        It 'adds the networks, and deletes the stored profiles and the task' {
            Mock Add-WifiNetwork { 0 }
            Invoke-Wifi
            Assert-MockCalled Remove-ProtectedFile -Times 1 -Exactly -Scope It -ParameterFilter { $Name -eq 'wifi' }
            Assert-MockCalled Unregister-ScheduledTask -Times 1 -Exactly -Scope It
            ($script:Log -join "`n") | Should -Not -Match 'pw-Secret'
        }
        It 'without an adapter it tries again, and keeps the task' {
            $WaitMinutes = 0
            Mock Add-WifiNetwork { 1 }
            Invoke-Wifi
            Assert-MockCalled Remove-ProtectedFile -Times 0 -Exactly -Scope It
            Assert-MockCalled Unregister-ScheduledTask -Times 0 -Exactly -Scope It
        }
        It 'after WifiRetryHours it stops and deletes the profiles' {
            $script:Created = (Get-Date).AddHours(-$WifiRetryHours - 1).ToString('yyyy-MM-dd HH:mm:ss')
            Mock Add-WifiNetwork { 1 }
            Invoke-Wifi
            Assert-MockCalled Remove-ProtectedFile -Times 1 -Exactly -Scope It
        }
    }
}

Describe 'First startup of the new Windows, prepared by Win-Install.ps1' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { $script:Log += "$Level $Message`n" }
        Mock Start-Sleep { }
        function Get-FailureCode([scriptblock]$Action) { $script:ExitCode = 0; try { & $Action | Out-Null } catch { return $script:ExitCode }; 'no error' }
        $answer = Join-Path $PSScriptRoot '..\Media\scripts\unattend.xml'
        $other = Join-Path $TestDrive 'other.xml'; [IO.File]::WriteAllText($other, '<unattend xmlns="urn:schemas-microsoft-com:unattend" />')
        function New-WifiText([string]$Name, [string]$Protected = 'false') { "<?xml version=`"1.0`"?><WLANProfile xmlns=`"http://www.microsoft.com/networking/WLAN/profile/v1`"><name>$Name</name><connectionMode>manual</connectionMode><MSM><security><sharedKey><protected>$Protected</protected><keyMaterial>k</keyMaterial></sharedKey></security></MSM></WLANProfile>" }
    }
    BeforeEach {
        $script:Log = ''; $script:Prepared = $null; $script:FirstBootSize = [long]0; $script:Preparing = $false
        $folder = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($folder)
    }
    AfterEach { $script:Prepared = $null; $script:FirstBootSize = [long]0 }

    It 'the script and its folder are found, measured, and copied' {
        [IO.File]::WriteAllText((Join-Path $folder 'FirstBoot.ps1'), 'exit 0')
        $data = Join-Path $folder 'FirstBoot'; [void][IO.Directory]::CreateDirectory((Join-Path $data 'sub'))
        [IO.File]::WriteAllText((Join-Path (Join-Path $data 'sub') 'a.txt'), '1234')
        $found = Resolve-FirstBoot -Directory $folder -AnswerFile $answer
        $script:FirstBootSize | Should -Be 10
        $copy = Join-Path $folder 'copy'
        Copy-FirstBootFile -FirstBoot $found -Destination $copy
        [IO.File]::Exists((Join-Path $copy 'FirstBoot.ps1')) | Should -Be $true
        [IO.File]::Exists((Join-Path (Join-Path (Join-Path $copy 'FirstBoot') 'sub') 'a.txt')) | Should -Be $true
    }
    It 'its size counts as space needed' {
        $source = New-Object psobject -Property @{ Type = 'Disk'; Size = 5GB; Detail = (New-Object psobject -Property @{ ExpandedSize = 15GB }) }
        $before = Get-RequiredSpace -Source $source
        $script:FirstBootSize = [long]1GB
        (Get-RequiredSpace -Source $source) - $before | Should -Be 1GB
    }
    It 'without the script nothing happens; one with another name must exist' {
        Resolve-FirstBoot -Directory $folder -AnswerFile $answer | Should -BeNullOrEmpty
        $FirstBootScript = 'Mine.ps1'
        Get-FailureCode { Resolve-FirstBoot -Directory $folder -AnswerFile $answer } | Should -Be 10002
    }
    It 'a syntax error, or an answer file without TaskScript, stops it before the disk is touched' {
        [IO.File]::WriteAllText((Join-Path $folder 'FirstBoot.ps1'), 'if (')
        Get-FailureCode { Resolve-FirstBoot -Directory $folder -AnswerFile $answer } | Should -Be 10002
        [IO.File]::WriteAllText((Join-Path $folder 'FirstBoot.ps1'), 'exit 0')
        Get-FailureCode { Resolve-FirstBoot -Directory $folder -AnswerFile $other } | Should -Be 10002
    }
    It 'the included FirstBoot.ps1 is valid, and reports its failures' {
        $path = Join-Path $PSScriptRoot '..\Media\scripts\FirstBoot.ps1'
        $problem = $null
        [void][Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$problem)
        @($problem).Count | Should -Be 0
        [IO.File]::ReadAllText($path) | Should -Match '(?m)^exit \$LASTEXITCODE'
    }
    It 'Wi-Fi profiles: accents are kept, they connect by themselves, and the ones that cannot work are left out' {
        $ConfigureWindowsWifi = $true
        $name = "Oficina Ca$([char]0xF1)uelas"
        [IO.File]::WriteAllText((Join-Path $folder 'a.xml'), (New-WifiText $name), (New-Object Text.UTF8Encoding($false)))
        [IO.File]::WriteAllText((Join-Path $folder 'b.xml'), (New-WifiText 'Locked' 'true'))
        [IO.File]::WriteAllText((Join-Path $folder 'c.xml'), '<other />')
        Mock Get-UnattendCandidate { $folder }
        Mock Export-WinPeWifi { }
        $found = @(Get-WindowsWifiProfile -Media (New-Object psobject -Property @{ Letter = @() }) -AnswerFile $answer)
        $found.Count | Should -Be 1
        $found[0].Name | Should -BeExactly $name
        $found[0].Xml | Should -Match '<connectionMode>auto</connectionMode>'
        ([regex]::Matches($script:Log, 'WARN')).Count | Should -Be 2
    }
    It 'Wi-Fi: nothing with ConfigureWindowsWifi false, or without TaskScript' {
        [IO.File]::WriteAllText((Join-Path $folder 'a.xml'), (New-WifiText 'Office'))
        Mock Get-UnattendCandidate { $folder }
        Mock Export-WinPeWifi { }
        $media = New-Object psobject -Property @{ Letter = @() }
        $ConfigureWindowsWifi = $true
        Get-WindowsWifiProfile -Media $media -AnswerFile $other | Should -BeNullOrEmpty
        $ConfigureWindowsWifi = $false
        Get-WindowsWifiProfile -Media $media -AnswerFile $answer | Should -BeNullOrEmpty
    }
    It 'reading the image: a failure is tried again up to DownloadRetry times' {
        $DownloadRetry = 3
        $script:Tries = 0
        Invoke-ImageRead -Path 'x' -Read { $script:Tries++; if ($script:Tries -lt 3) { throw 'network' }; 'ok' } | Should -Be 'ok'
        $script:Tries = 0
        Get-FailureCode { Invoke-ImageRead -Path 'x' -Read { $script:Tries++; throw 'network' } } | Should -Be 10010
        $script:Tries | Should -Be 3
    }
    It 'a check without an answer is tried again; one with an HTTP answer is not' {
        $DownloadRetry = 3; $script:Tries = 0
        Mock Invoke-CurlOnce { $script:Tries++; New-Object psobject -Property @{ ExitCode = 7; Output = @() } }
        Mock Get-HttpStatus { 0 }
        [void](Invoke-Curl -Url 'https://server.local/x' -PublicServer)
        $script:Tries | Should -Be 3
        $script:Tries = 0
        Mock Get-HttpStatus { 503 }
        [void](Invoke-Curl -Url 'https://server.local/x' -PublicServer)
        $script:Tries | Should -Be 1
    }
}

Describe 'Delivered settings file' {
    It 'every name is a parameter of Win-Install.ps1, and no account is preset' {
        $command = Get-Command (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        $json = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.json')) | ConvertFrom-Json
        foreach ($property in @($json.PSObject.Properties | Where-Object { -not $_.Name.StartsWith('_') })) { $command.Parameters.ContainsKey($property.Name) | Should -Be $true }
        "$($json.ObfuscatedCredential)$($json.DomainName)$($json.ComputerName)" | Should -Be ''
    }
    It 'no address, hash, or remote service is preset' {
        $folder = Join-Path $PSScriptRoot '..\Media\scripts'
        $json = [IO.File]::ReadAllText((Join-Path $folder 'Win-Install.json')) | ConvertFrom-Json
        "$($json.ImageUrl)$($json.ImageSmbPath)$($json.ImageHash)$($json.ImageSignaturePath)" | Should -Be ''
        $addresses = @([regex]::Matches([IO.File]::ReadAllText((Join-Path $folder 'unattend.xml')), 'https?://[^\s"''<>]+') | ForEach-Object { $_.Value } | Select-Object -Unique)
        $addresses -join ',' | Should -Be 'http://schemas.microsoft.com/WMIConfig/2002/State'
    }
}

Describe 'Internxt' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { $script:Log += "$Message`n" }
        Mock Write-Host { }
        function Get-FailureCode([scriptblock]$Action) { $script:ExitCode = 0; try { & $Action | Out-Null } catch { $script:Reason = $_.Exception.Message; return $script:ExitCode }; 'no error' }
        # Test data encrypted with OpenSSL: openssl enc -aes-256-ctr -K <key> -iv <index>. The text is "0123456789abcdef" three times.
        $key = '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f'
        $index = '00112233445566778899aabbffffffff'
        $text = '0123456789abcdef' * 3
        $cipher = '8W6AnZuD+lPGLl/dZsHmF+bKFERo+xhTMbiLJQPulIIMM4Eiz6Wl8CptpAYxLzU+'
        $share = 'https://share.internxt.com/sh/file/ERERESIiMzNERFVVVVVVVQ/SecretCode'
        function New-Answer($Data, [int]$Status = 200) { New-Object psobject -Property @{ Status = $Status; Data = $Data } }
    }
    BeforeEach { $script:Log = ''; $script:Reason = ''; $script:CertificateFile = ''; $script:Credential = $null; $script:ServerCredential = @{} }

    Context 'Links' {
        It '<Url> -> <Expected>' -TestCases @(
            @{ Url = 'https://share.internxt.com/sh/file/ERERESIiMzNERFVVVVVVVQ/abc'; Expected = $true }
            @{ Url = 'https://internxt.com/sh/file/ERERESIiMzNERFVVVVVVVQ/abc'; Expected = $true }
            @{ Url = 'https://share.internxt.com/sh/folder/ERERESIiMzNERFVVVVVVVQ/abc'; Expected = $true }
            @{ Url = 'https://notinternxt.com/sh/file/ERERESIiMzNERFVVVVVVVQ/abc'; Expected = $false }
            @{ Url = 'https://server.local/images/install.wim'; Expected = $false }
            @{ Url = ''; Expected = $false }) {
            param($Url, $Expected)
            Test-InternxtUrl -Url $Url | Should -Be $Expected
        }
        It 'reads the identifier and the code' {
            $read = Get-InternxtShare -Url $share
            "$($read.Id) $($read.Code)" | Should -Be '11111111-2222-3333-4444-555555555555 SecretCode'
        }
        It 'an incomplete link is refused, and the code is never shown' {
            Get-FailureCode { Get-InternxtShare -Url 'https://share.internxt.com/sh/file/short/SecretCode' } | Should -Be 10002
            $script:Reason | Should -Not -Match 'SecretCode'
            Get-SafeUrl -Url $share | Should -Be 'https://share.internxt.com/sh/file/ERERESIiMzNERFVVVVVVVQ/***'
            Get-SafeUrl -Url (($share -replace '/file/', '/folder/') + '#win%2011.wim') | Should -Be 'https://share.internxt.com/sh/folder/ERERESIiMzNERFVVVVVVVQ/***/win 11.wim'
        }
        It 'a link that Internxt refuses is code 10008' {
            Mock Invoke-InternxtApi { New-Answer $null 404 }
            Get-FailureCode { Get-InternxtLink -Url $share } | Should -Be 10008
        }
        It 'gets the name, the size, the address, and the key' {
            Mock Invoke-InternxtApi { New-Answer ('{"item":{"uuid":"u","size":"48","plainName":"install","type":"wim"}}' | ConvertFrom-Json) } -ParameterFilter { $Path -like '*/meta*' }
            Mock Invoke-InternxtApi { New-Answer ("{`"links`":[{`"urls`":[`"https://storage/x`"],`"encryptionKey`":`"$key`",`"index`":`"$index`"}]}" | ConvertFrom-Json) } -ParameterFilter { $Path -like '*/download-links' }
            $link = Get-InternxtLink -Url $share
            "$($link.Name) $($link.Size) $($link.Url)" | Should -Be 'install.wim 48 https://storage/x'
        }
    }

    Context 'Links to folders' {
        BeforeEach {
            $folder = $share -replace '/file/', '/folder/'
            $script:Requests = @(); $script:Count = 0; $DiskMode = 'Menu'; $ImageFilter = '*'
            Mock Test-UrlImage { 48 }
            Mock Invoke-InternxtApi {
                $script:Requests += "$Path $Body"
                if ($Path -like '*/meta*') { return New-Answer ('{"itemType":"folder","item":{"uuid":"root","plainName":"Images"}}' | ConvertFrom-Json) }
                if ($Path -like '*/download-links') { return New-Answer ("{`"links`":[{`"urls`":[`"https://storage/x`"],`"encryptionKey`":`"$key`",`"index`":`"$index`"}]}" | ConvertFrom-Json) }
                $page = [int][regex]::Match($Path, 'page=(\d+)').Groups[1].Value
                $names = @(1..30 | ForEach-Object { "note$_.txt" }) + 'win 10.wim', 'win11.esd', 'win11.wim.sig.json', 'boot.wim'
                $items = @($names | Select-Object -Skip (30 * $page) -First 30 | ForEach-Object { @{ uuid = "id-$_"; plainName = [IO.Path]::GetFileNameWithoutExtension($_); type = [IO.Path]::GetExtension($_).TrimStart('.'); size = '48' } })
                New-Answer (ConvertTo-Json -Depth 4 @{ token = 'pass'; items = $items } | ConvertFrom-Json)
            }
        }
        It 'lists its images, also those after the first page' {
            $found = @(Resolve-ShareImage -Url $folder)
            ($found | ForEach-Object { $_.Name }) -join ',' | Should -Be 'win 10.wim,win11.esd'
            $found[0].Location | Should -Be "$folder#win%2010.wim"
            ($script:Requests | Where-Object { $_ -like '*/items/*' }).Count | Should -Be 2
            $script:Requests -join ' ' | Should -Not -Match 'download-links|SecretCode'
        }
        It 'asks which one to use, and checks that one' {
            $ImageSourceOrder = @('Url'); $ImageUrl = $folder
            Mock Read-Choice { '2' }
            $selected = Select-SourceImage -Type Url
            "$($selected.Name) $($selected.Location) $($selected.Size)" | Should -Be "win11.esd $folder#win11.esd 48"
            Assert-MockCalled Test-UrlImage -Times 1 -Exactly -Scope It
        }
        It 'the address of one image needs its identifier and the token of the list' {
            $link = Get-InternxtLink -Url "$folder#win%2010.wim"
            "$($link.Name) $($link.Size) $($link.Url)" | Should -Be 'win 10.wim 48 https://storage/x'
            $script:Requests[-1] | Should -Match '"id-win 10.wim"'
            $script:Requests[-1] | Should -Match '"token":"pass"'
        }
        It 'an image that is not there, or an empty folder, is code 10008' {
            Get-FailureCode { Get-InternxtLink -Url "$folder#other.wim" } | Should -Be 10008
            $ImageFilter = 'server*'
            Get-FailureCode { Resolve-ShareImage -Url $folder } | Should -Be 10008
        }
        It 'a list that mixes Internxt and an own server still uses certs' {
            $ImageSourceOrder = @('Url'); $ImageSignaturePath = ''; $ImageSmbPath = ''
            $ImageUrl = $folder, $share; Test-PublicServerOnly | Should -Be $true
            $ImageUrl = $folder, 'https://server.local/images/'; Test-PublicServerOnly | Should -Be $false
        }
    }

    Context 'Decryption' {
        It 'the whole file' {
            $file = Join-Path $TestDrive 'whole.bin'
            [IO.File]::WriteAllBytes($file, [Convert]::FromBase64String($cipher))
            Unprotect-InternxtFile -Path $file -Key $key -Index $index
            [IO.File]::ReadAllText($file) | Should -Be $text
        }
        It 'only the part that starts at byte <Offset>' -TestCases @(@{ Offset = 3 }, @{ Offset = 16 }, @{ Offset = 37 }) {
            param($Offset)
            $bytes = [Convert]::FromBase64String($cipher); $file = Join-Path $TestDrive "part$Offset.bin"
            [IO.File]::WriteAllBytes($file, [byte[]]$bytes[$Offset..($bytes.Length - 1)])
            Unprotect-InternxtFile -Path $file -Key $key -Index $index -Offset $Offset
            [IO.File]::ReadAllText($file) | Should -Be $text.Substring($Offset)
        }
    }

    Context 'Certificate: public, never the ones in certs' {
        BeforeEach {
            $folder = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory((Join-Path $folder 'certs'))
            [IO.File]::WriteAllText((Join-Path (Join-Path $folder 'certs') 'own.cer'), 'not even read')
            $ImageSourceOrder = @('Url'); $ImageUrl = $share; $ImageSignaturePath = ''; $ImageSmbPath = ''
        }
        It 'the connection is checked, without the certificates of the own servers' {
            $script:CertificateFile = 'X:\t\c.pem'
            foreach ($RequireSecureConnection in $true, $false) {
                $option = @(Get-CurlSecurityOption -PublicServer) -join '|'
                $option | Should -Not -Match 'cacert|insecure'
                $option | Should -Match 'proto = "=https"'
            }
        }
        It 'curl gets neither the certificates nor the account' {
            $script:CertificateFile = 'X:\t\c.pem'
            $script:Credential = New-AccountCredential -User 'u' -Secret 'p'
            Mock Invoke-Tool { $script:Config = [IO.File]::ReadAllText($ArgumentList[2]); New-Object psobject -Property @{ ExitCode = 0; Output = @() } }
            [void](Invoke-Curl -Url 'https://gateway.internxt.com/x' -PublicServer)
            $script:Config | Should -Match 'gateway.internxt.com'
            $script:Config | Should -Not -Match 'cacert|user ='
            [void](Invoke-Curl -Url 'https://server.local/x')
            $script:Config | Should -Match 'cacert'
        }
        It 'with only Internxt, certs is not even read' {
            @(Get-ServerCertificateFile -ScriptDirectory $folder -MediaLetter @()).Count | Should -Be 0
            @(Import-ServerCertificate -ScriptDirectory $folder -MediaLetter @()).Count | Should -Be 0
            $script:CertificateFile | Should -Be ''
            $script:Log | Should -Match 'public certificate'
        }
        It 'certs is still used if <Case>' -TestCases @(
            @{ Case = 'the image is on an own server'; Name = 'ImageUrl'; Value = 'https://server.local/install.wim' }
            @{ Case = 'one of the images is on an own server'; Name = 'ImageUrl'; Value = @('https://drive.google.com/file/d/1abcdefghijklmnopqrstuvwxyz012345/view', 'https://server.local/install.wim') }
            @{ Case = 'the signature is on an own server'; Name = 'ImageSignaturePath'; Value = 'https://server.local/signatures/' }) {
            param($Case, $Name, $Value)
            Set-Variable -Name $Name -Value $Value
            $SignatureMode = 'Auto'
            Test-PublicServerOnly | Should -Be $false
            @(Get-ServerCertificateFile -ScriptDirectory $folder -MediaLetter @()).Count | Should -Be 1
        }
        It 'a certificate problem does not send anybody to certs' {
            Mock Invoke-CurlOnce { New-Object psobject -Property @{ ExitCode = 60; Output = @() } }
            Get-FailureCode { Invoke-Curl -Url 'https://gateway.internxt.com/x' -PublicServer } | Should -Be 10022
            $script:Reason | Should -Match 'certs folder is not used'
        }
        It 'the CAs of the previous Windows are added, and a problem with them stops nothing' {
            Mock Add-TrustedCertificate { $script:Added = @($Certificate).Count }
            $script:Added = 0
            Import-PublicRoot -Certificate @()
            $script:Added | Should -Be 0
            { Import-PublicRoot -Certificate 'AAAA' } | Should -Not -Throw
        }
    }
}

Describe 'Google Drive' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { $script:Log += "$Message`n" }
        Mock Write-Host { }
        function Get-FailureCode([scriptblock]$Action) { $script:ExitCode = 0; try { & $Action | Out-Null } catch { $script:Reason = $_.Exception.Message; return $script:ExitCode }; 'no error' }
        function New-DriveAnswer([string]$Header = '', [string]$Text = '', [int]$Status = 200, [string]$Address = 'https://drive.usercontent.google.com/download') {
            New-Object psobject -Property @{ Status = $Status; Header = "HTTP/1.1 $Status X`r`n$Header`r`n"; Text = $Text; Address = [Uri]$Address }
        }
        $id = '1abcdefghijklmnopqrstuvwxyz012345'
        $file = "https://drive.google.com/file/d/$id/view?usp=sharing"
        $folder = "https://drive.google.com/drive/folders/$($id)?usp=drive_link"
        # Same structure as the page of Google, with its line breaks and the images inside the links.
        $list = '<html><head><title>Images</title></head><body>' + (@(
                @('file/d/1win10000000000000000000000000000/view?usp=drive_web', 'win 10.wim'), @('file/d/1win11000000000000000000000000000/view?usp=drive_web&amp;resourcekey=0-Key', 'win11 &amp; more.esd')
                @('file/d/1sig00000000000000000000000000000/view?usp=drive_web', 'win 10.wim.sig.json'), @('file/d/1twin1000000000000000000000000000/view', 'twin.wim'), @('file/d/1twin2000000000000000000000000000/view', 'twin.wim')
                @('drive/folders/1sub00000000000000000000000000000', 'old.wim')) | ForEach-Object {
                "<div class=`"flip-entry`"><a href=`"https://drive.google.com/$($_[0])`" target=`"_blank`"><div class=`"flip-entry-icon`"><img src=`"https://x/icon`" alt=`"`"/></div>`n<div class=`"flip-entry-title`">$($_[1])</div></a><div>6/25/22</div></div>" }) + '</body></html>'
        $ready = "Content-Disposition: attachment; filename=`"install.wim`"; filename*=UTF-8''win%2010.wim`r`nContent-Range: bytes 0-255/5000000000"
    }
    BeforeEach {
        $script:Log = ''; $script:Reason = ''; $script:Requests = @(); $script:ExitCode = 0; $DiskMode = 'Menu'; $ImageFilter = '*'; $ImageSignaturePath = ''; $DownloadRetry = 3; $script:ServerCredential = @{}
        Mock Get-DriveAnswer { $script:Requests += $Url; if ($Url -like '*embeddedfolderview*') { New-DriveAnswer '' $list } else { New-DriveAnswer $ready '' 206 } }
    }

    Context 'Links' {
        It '<Url> -> <Kind>' -TestCases @(
            @{ Url = 'https://drive.google.com/file/d/1abcdefghijklmnopqrstuvwxyz012345/view?usp=sharing'; Kind = 'file' }
            @{ Url = 'https://drive.google.com/file/u/1/d/1abcdefghijklmnopqrstuvwxyz012345/view'; Kind = 'file' }
            @{ Url = 'https://drive.google.com/a/contoso.com/file/d/1abcdefghijklmnopqrstuvwxyz012345/view'; Kind = 'file' }
            @{ Url = 'https://drive.google.com/open?id=1abcdefghijklmnopqrstuvwxyz012345'; Kind = 'file' }
            @{ Url = 'https://drive.google.com/uc?export=download&id=1abcdefghijklmnopqrstuvwxyz012345'; Kind = 'file' }
            @{ Url = 'https://drive.usercontent.google.com/download?id=1abcdefghijklmnopqrstuvwxyz012345&export=download'; Kind = 'file' }
            @{ Url = 'https://drive.google.com/drive/folders/1abcdefghijklmnopqrstuvwxyz012345?usp=drive_link'; Kind = 'folder' }
            @{ Url = 'https://drive.google.com/drive/u/0/folders/1abcdefghijklmnopqrstuvwxyz012345'; Kind = 'folder' }
            @{ Url = 'https://drive.google.com/embeddedfolderview?id=1abcdefghijklmnopqrstuvwxyz012345#list'; Kind = 'folder' }) {
            param($Url, $Kind)
            Get-ShareService -Url $Url | Should -Be 'Google Drive'
            $share = Get-DriveShare -Url $Url
            "$($share.Kind) $($share.Id) $($share.File)" | Should -Be "$Kind $id "
            Get-SafeUrl -Url $Url | Should -Match '1abcde\*\*\*$'
        }
        It 'other addresses are not: <Url>' -TestCases @(@{ Url = 'https://drive.google.com.evil.example/file/d/1abcdefghijklmnopqrstuvwxyz012345/view' }, @{ Url = 'https://server/drive/folders/1abcdefghijklmnopqrstuvwxyz012345' }, @{ Url = '\\server\drive\a.wim' }, @{ Url = '' }) {
            param($Url)
            Get-ShareService -Url $Url | Should -BeNullOrEmpty
        }
        It 'an incomplete link is code 10002' { Get-FailureCode { Get-DriveShare -Url 'https://drive.google.com/drive/my-drive' } | Should -Be 10002 }
        It 'the log has the name of the image, and not the identifier' {
            Get-SafeUrl -Url "$folder#win%2010.wim" | Should -Be 'https://drive.google.com/drive/folders/1abcde***/win 10.wim'
        }
        It 'the certificates of the own servers are not used' {
            $ImageSourceOrder = @('Url'); $ImageUrl = $file, $folder, 'https://share.internxt.com/sh/file/ERERESIiMzNERFVVVVVVVQ/abc'
            Test-PublicServerOnly | Should -Be $true
            Import-ServerCertificate -ScriptDirectory $TestDrive -MediaLetter @()
            $script:Log | Should -Match 'Google Drive and Internxt: public certificate'
        }
    }

    Context 'A file' {
        It 'name, size, and address' {
            $link = Get-DriveLink -Url $file
            "$($link.Name) $($link.Size) $($link.Key)" | Should -Be 'win 10.wim 5000000000 '
            $link.Url | Should -Be "https://drive.usercontent.google.com/download?id=$id&export=download&confirm=t"
        }
        It 'an old link keeps its resource key' { (Get-DriveLink -Url "https://drive.google.com/file/d/$id/view?resourcekey=0-abc&usp=sharing").Url | Should -Match '&resourcekey=0-abc$' }
        It 'if Google still asks for confirmation, it is given, but only to the same server' {
            $script:Host2 = 'drive.usercontent.google.com'
            Mock Get-DriveAnswer {
                if ($Url -like '*uuid=a-b*') { return New-DriveAnswer $ready '' 206 }
                New-DriveAnswer '' "<form id=`"download-form`" action=`"https://$($script:Host2)/download`" method=`"get`"><input type=`"submit`" value=`"x`"/><input type=`"hidden`" name=`"id`" value=`"$id`"><input type=`"hidden`" name=`"confirm`" value=`"t`"><input type=`"hidden`" name=`"uuid`" value=`"a-b`"></form>"
            }
            (Get-DriveLink -Url $file).Url | Should -Be "https://drive.usercontent.google.com/download?id=$id&confirm=t&uuid=a-b"
            $script:Host2 = 'evil.example'
            Get-FailureCode { Get-DriveLink -Url $file } | Should -Be 10008
        }
        It 'the reason of a refusal: <Case>' -TestCases @(
            @{ Case = 'not shared'; Status = 200; Address = 'https://accounts.google.com/ServiceLogin'; Text = '<html>'; Expected = 'Anyone with the link' }
            @{ Case = 'does not exist'; Status = 404; Address = 'https://drive.usercontent.google.com/download'; Text = '<html>'; Expected = 'HTTP 404.*Anyone with the link' }
            @{ Case = 'daily limit'; Status = 200; Address = 'https://drive.usercontent.google.com/download'; Text = '<p class="uc-error-subcaption">Too many users have viewed or downloaded this file recently.</p>'; Expected = 'Too many users' }) {
            param($Case, $Status, $Address, $Text, $Expected)
            Mock Get-DriveAnswer { New-DriveAnswer '' $Text $Status $Address }
            Get-FailureCode { Get-DriveLink -Url $file } | Should -Be 10008
            $script:Reason | Should -Match $Expected
        }
    }

    Context 'A folder' {
        It 'lists its images, without subfolders, and decodes the names' {
            (@(Resolve-ShareImage -Url $folder) | ForEach-Object { $_.Name }) -join '|' | Should -Be 'twin.wim|twin.wim|win 10.wim|win11 & more.esd'
        }
        It 'asks which one to use, and checks that one' {
            $ImageSourceOrder = @('Url'); $ImageUrl = $folder
            Mock Read-Choice { '2' }
            Mock Test-UrlImage { 5000000000 }
            $selected = Select-SourceImage -Type Url
            "$($selected.Name) $($selected.Size) $($selected.Location)" | Should -Be "win 10.wim 5000000000 $folder#win%2010.wim"
            Assert-MockCalled Test-UrlImage -Times 1 -Exactly -Scope It -ParameterFilter { $Url -like '*id=1win1000*' }
        }
        It 'two files with the same name are not guessed' {
            Get-FailureCode { Get-DriveLink -Url "$folder#twin.wim" } | Should -Be 10008
            $script:Reason | Should -Match '2 files named twin.wim'
        }
        It 'a file that is not there, a folder without images, or one that is not shared, is code 10008' {
            Get-FailureCode { Get-DriveLink -Url "$folder#other.wim" } | Should -Be 10008
            $ImageFilter = 'server*'
            Get-FailureCode { Resolve-ShareImage -Url $folder } | Should -Be 10008
            Mock Get-DriveAnswer { New-DriveAnswer '' '<html>' 404 }
            Get-FailureCode { Resolve-ShareImage -Url $folder } | Should -Be 10008
        }
    }

    Context 'Download' {
        It 'a web download does not resume a file left by an earlier run' {
            $target = Join-Path $TestDrive 'u.wim'; $script:Try = 0
            Mock Start-Sleep { }
            Mock Invoke-Curl { $script:Try++; $script:Requests += [string]($Option -contains 'continue-at = -'); [IO.File]::WriteAllText($target, ('abc' * $script:Try)); New-Object psobject -Property @{ ExitCode = $(if ($script:Try -eq 1) { 18 } else { 0 }); Output = @() } }
            [IO.File]::WriteAllText($target, 'another image')
            Save-UrlImage -Url 'https://s/u.wim' -Destination $target
            [IO.File]::ReadAllText($target) | Should -Be 'abcabc'
            $script:Requests -join ',' | Should -Be 'False,True'
        }
        It 'resumes, checks the size, and does not decrypt' {
            $target = Join-Path $TestDrive 'd.wim'; $script:Try = 0
            Mock Start-Sleep { }
            Mock Unprotect-InternxtFile { throw 'it is not encrypted' }
            Mock Get-DriveLink { New-Object psobject -Property @{ Name = 'a.wim'; Size = [long]6; Url = 'https://x/y'; Key = ''; Index = '' } }
            Mock Invoke-Curl { $script:Try++; $script:Requests += "$PublicServer $($Option -contains 'continue-at = -')"; [IO.File]::WriteAllText($target, ('abc' * $script:Try)); New-Object psobject -Property @{ ExitCode = $(if ($script:Try -eq 1) { 18 } else { 0 }); Output = @() } }
            [IO.File]::WriteAllText($target, 'xxxxxx')   # Left by an earlier run, with the same size
            Save-ShareImage -Url $file -Destination $target
            [IO.File]::ReadAllText($target) | Should -Be 'abcabc'
            $script:Requests -join ',' | Should -Be 'True False,True True'
        }
    }
}

Describe 'Google Drive: options of curl' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { }
        Mock Invoke-Curl { $script:Options = @($Option); [IO.File]::WriteAllText($HeaderFile, "HTTP/1.1 206 X`r`n`r`n"); New-Object psobject -Property @{ ExitCode = 0; Output = @() } }
    }
    It 'each one goes in its own line (First: <First>)' -TestCases @(@{ First = $true }, @{ First = $false }) {
        param($First)
        $script:Options = @()
        [void](Get-DriveAnswer -Url 'https://drive.google.com/x' -First:$First)
        ($script:Options -ccontains 'range = 0-255') | Should -Be $First
        ($script:Options -ccontains 'limit-rate = 1M') | Should -Be $First
    }
}

Describe 'Signature in a shared folder' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { $script:Log += "$Message`n" }
        Mock Get-InstallMedia { New-Object psobject -Property @{ Letter = @() } }
        Mock Get-UnattendCandidate { $script:Asked = $Path; Join-Path $TestDrive $Path }
        $drive = 'https://drive.google.com/drive/folders/1abcdefghijklmnopqrstuvwxyz012345?usp=sharing'
        $internxt = 'https://share.internxt.com/sh/folder/ERERESIiMzNERFVVVVVVVQ/SecretCode'
    }
    BeforeEach {
        $script:Log = ''; $script:Asked = ''; $script:Request = ''; $script:Shared = 'in the folder'; $ImageSignaturePath = ''; $SignatureMode = 'Required'; $ImageHash = @(); $script:TrustedKey = @('k'); $script:ExitCode = 0
        Mock Get-ShareText { $script:Request = $Url; if ($script:Shared -eq 'fail') { Stop-Install -Code 10008 -Message 'no answer' }; $script:Shared }
        Remove-Item -Path (Join-Path $TestDrive '*.json') -ErrorAction SilentlyContinue
    }
    It 'it is looked for next to the image: <Service>' -TestCases @(@{ Service = 'Internxt'; Link = 'internxt' }, @{ Service = 'Google Drive'; Link = 'drive' }) {
        param($Service, $Link)
        $base = Get-Variable -Name $Link -ValueOnly
        Get-SignatureText -Name 'win 10.wim' -ImageLocation "$base#win%2010.wim" | Should -Be 'in the folder'
        $script:Request | Should -Be "$base#win%2010.wim.sig.json"
        $script:Asked | Should -Be ''
        $script:Log | Should -Not -Match 'SecretCode|ghijklmnop'
    }
    It 'if it is not in the folder, or the folder fails, the one next to the script is used' {
        [IO.File]::WriteAllText((Join-Path $TestDrive 'a.wim.sig.json'), 'next to the script')
        foreach ($script:Shared in '', 'fail') { Get-SignatureText -Name 'a.wim' -ImageLocation "$internxt#a.wim" | Should -Be 'next to the script' }
    }
    It 'a link to one file has nothing next to it' {
        [IO.File]::WriteAllText((Join-Path $TestDrive 'a.wim.sig.json'), 'next to the script')
        Get-SignatureText -Name 'a.wim' -ImageLocation 'https://drive.google.com/file/d/1abcdefghijklmnopqrstuvwxyz012345/view' | Should -Be 'next to the script'
        $script:Request | Should -Be ''
    }
    It 'ImageSignaturePath can be a link to <Case>' -TestCases @(
        @{ Case = 'the folder'; Path = 'https://drive.google.com/drive/folders/1sig456789012345678901234567890123'; Expected = 'https://drive.google.com/drive/folders/1sig456789012345678901234567890123#a.wim.sig.json' }
        @{ Case = 'the file'; Path = 'https://share.internxt.com/sh/file/ERERESIiMzNERFVVVVVVVQ/x'; Expected = 'https://share.internxt.com/sh/file/ERERESIiMzNERFVVVVVVVQ/x' }
        @{ Case = 'one file of a folder'; Path = 'https://share.internxt.com/sh/folder/ERERESIiMzNERFVVVVVVVQ/x#my.json'; Expected = 'https://share.internxt.com/sh/folder/ERERESIiMzNERFVVVVVVVQ/x#my.json' }) {
        param($Case, $Path, $Expected)
        $ImageSignaturePath = $Path
        [void](Get-SignatureText -Name 'a.wim' -ImageLocation '\\server\images\a.wim')
        $script:Request | Should -Be $Expected
    }
    It 'without any signature, the message says where it was looked for' {
        $script:Shared = ''
        { Resolve-ImageTrust -Name 'a.wim' -ImageLocation "$internxt#a.wim" } | Should -Throw 'a.wim.sig.json, in the Internxt folder or next to the script'
        $script:ExitCode | Should -Be 10020
    }
}

Describe 'Text of a share link' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { }
        # "0123456789abcdef" three times, encrypted with OpenSSL (AES-256 CTR).
        $cipher = '8W6AnZuD+lPGLl/dZsHmF+bKFERo+xhTMbiLJQPulIIMM4Eiz6Wl8CptpAYxLzU+'
        Mock Invoke-Curl { [IO.File]::WriteAllBytes($SampleFile, [Convert]::FromBase64String($cipher)); $script:Public = [bool]$PublicServer; New-Object psobject -Property @{ ExitCode = 0; Output = @() } }
    }
    It 'Internxt: it is decrypted' {
        Mock Get-InternxtLink { New-Object psobject -Property @{ Name = 'a.wim.sig.json'; Size = [long]48; Url = 'https://storage/x'; Key = '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f'; Index = '00112233445566778899aabbffffffff' } }
        Get-ShareText -Url 'https://share.internxt.com/sh/folder/ERERESIiMzNERFVVVVVVVQ/x#a.wim.sig.json' | Should -Be ('0123456789abcdef' * 3)
        $script:Public | Should -Be $true
    }
    It 'a folder without that file gives an empty text, and a very large file is an error' {
        Mock Get-DriveFolderFile { New-Object psobject -Property @{ Id = 'x'; ResourceKey = ''; Name = 'other.json'; Size = [long]0 } }
        Get-ShareText -Url 'https://drive.google.com/drive/folders/1abcdefghijklmnopqrstuvwxyz012345#a.wim.sig.json' | Should -Be ''
        Mock Get-DriveLink { New-Object psobject -Property @{ Name = 'a'; Size = 5GB; Url = 'https://x'; Key = ''; Index = '' } }
        { Get-ShareText -Url 'https://drive.google.com/file/d/1abcdefghijklmnopqrstuvwxyz012345/view' } | Should -Throw 'too large'
    }
}

Describe 'Why the questions appear' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        if (-not (Get-Command -Name Get-CimInstance -ErrorAction SilentlyContinue)) { function global:Get-CimInstance { param($ClassName, $Filter) } }
        Mock Write-InstallLog { $script:Log += "$Message`n" }
        Mock Get-CimInstance { New-Object psobject -Property @{ DeviceID = 'C:'; DriveType = 3 } }
    }
    BeforeEach { $script:Log = '' }
    It 'the answers were already used' {
        Mock Test-VolumeFile { $Path -like '*boot.json' }
        Write-PreparedProblem -ScriptDirectory 'E:\scripts'
        $script:Log | Should -Match 'already used or canceled'
    }
    It 'the answers cannot be used, DiskMode <Mode>, answer <Answer> -> <Expected>' -TestCases @(
        @{ Mode = 'Menu'; Answer = '0'; Expected = 10024 }, @{ Mode = 'Menu'; Answer = '1'; Expected = 'continues' }, @{ Mode = 'Format'; Answer = '0'; Expected = 'continues' }) {
        param($Mode, $Answer, $Expected)
        $DiskMode = $Mode; $script:ExitCode = 0
        Mock Write-Host { }
        Mock Test-VolumeFile { $true }
        Mock Read-Choice { $Answer }
        $result = try { Write-PreparedProblem -ScriptDirectory 'C:\x'; 'continues' } catch { $script:ExitCode }
        $result | Should -Be $Expected
    }
    It 'nothing was prepared: says whose settings are used' {
        Mock Test-VolumeFile { $false }
        Write-PreparedProblem -ScriptDirectory 'E:\scripts'
        $script:Log | Should -Match 'E:\\scripts'
    }
    It 'Windows was installed <Hours> h ago -> <Expected>' -TestCases @(@{ Hours = 1; Expected = 1 }, @{ Hours = 100; Expected = 0 }) {
        param($Hours, $Expected)
        $ReinstallGuardHours = 2
        Mock Test-Path { $true }
        Mock Get-Item { New-Object psobject -Property @{ LastWriteTime = (Get-Date).AddHours(-$Hours) } }
        @(Get-HoursSinceInstall -Partition (New-Object psobject -Property @{ Letter = 'C'; HasWindows = $true })).Count | Should -Be $Expected
    }
}
