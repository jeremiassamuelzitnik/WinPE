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
        Mock Test-SmbServer { $true }
        Mock Get-PhysicalDisk { }
        Mock Get-BootSourceLetter { }
        Mock Connect-InstallNetwork { }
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
    It 'unresponsive SMB server: skipped within the limit' {
        $ImageCheckTimeoutSec = 3
        $watch = [Diagnostics.Stopwatch]::StartNew()
        Test-SmbServer -Path '\\192.0.2.1\share\a.wim' | Should -Be $false
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 5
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
        function New-Image($Name) { New-Object psobject -Property @{ Name = $Name; Location = "x\$Name"; Size = [long]0 } }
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
            [IO.File]::WriteAllText($file, '<a href="../">..</a><A HREF="/img/Win%2011.wim">x</A><a href="b.esd">b</a><a href="b.esd">b</a><a href="http://other/c.wim">c</a>')
            New-Object psobject -Property @{ ExitCode = 0; Output = @('http://s/img/') }
        }
        $list = @(Get-UrlFolderImage -Url 'http://s/img')
        ($list | ForEach-Object { $_.Name }) -join ',' | Should -Be 'Win 11.wim,b.esd'
        $list[1].Location | Should -Be 'http://s/img/b.esd'
    }
    It 'unattended: selects the only one that matches the filter' {
        $DiskMode = 'Format'; $ImageFilter = 'win11*'
        (Select-ImageFile -File (New-Image 'win10.wim'), (New-Image 'win11.wim') -Origin 'o').Name | Should -Be 'win11.wim'
    }
    It 'unattended with several: 10010' {
        $DiskMode = 'Format'; $script:ExitCode = 0
        { Select-ImageFile -File (New-Image 'a.wim'), (New-Image 'b.wim') -Origin 'o' } | Should -Throw
        $script:ExitCode | Should -Be 10010
    }
    It 'never offers boot.wim' {
        $DiskMode = 'Format'
        (Select-ImageFile -File (New-Image 'boot.wim'), (New-Image 'install.wim') -Origin 'o').Name | Should -Be 'install.wim'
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
            [IO.File]::WriteAllText($HeaderFile, "HTTP/1.1 302 Found`r`nLocation: http://other/img/`r`n`r`nHTTP/1.1 200 OK`r`n")
            New-Object psobject -Property @{ ExitCode = 0; Output = @() }
        }
        @(Get-UrlFolderImage -Url 'http://s/img/').Count | Should -Be 0
        $script:Credential = $null
        @(Get-UrlFolderImage -Url 'http://s/img/')[0].Location | Should -Be 'http://other/img/b.wim'
    }
    It 'a media folder is listed and wins over the URL' {
        $ImagePath = '/images'; $ImageUrl = 'http://s/a.wim'; $ImageSmbPath = ''; $DiskMode = 'Format'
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
        (Select-ImageFile -File (New-Image 'b.wim'), (New-Image 'a.wim') -Origin 'o').Name | Should -Be 'b.wim'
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
        $WifiMode = 'Prompt'; $script:Mode = ''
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
