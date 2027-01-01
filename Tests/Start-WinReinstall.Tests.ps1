# Tests for Start-WinReinstall.ps1. They change no disk and no boot configuration: every command that would is mocked.
# Validated with Pester 4.10.1:  Invoke-Pester .\Start-WinReinstall.Tests.ps1

Describe 'Start-WinReinstall.ps1' {
    BeforeAll {
        foreach ($name in 'Get-Disk', 'Get-Partition', 'Get-PhysicalDisk', 'Get-CimInstance', 'Invoke-CimMethod', 'Get-NetAdapter', 'Get-WindowsImage', 'netsh.exe', 'Get-DiskImage', 'Mount-DiskImage', 'Dismount-DiskImage', 'Get-Volume', 'Mount-WindowsImage', 'Dismount-WindowsImage', 'Get-PartitionSupportedSize', 'Resize-Partition', 'New-Partition', 'Remove-Partition', 'Format-Volume', 'Add-PartitionAccessPath', 'Remove-PartitionAccessPath', 'Get-PSDrive', 'Update-HostStorageCache') {
            if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($Number, $DiskNumber, $PartitionNumber, $DriveLetter, $ClassName, $Filter, $InputObject, $MethodName, $ImagePath, $Access, $Index, $Path, $Offset, $Size, $AccessPath, $PSProvider, $Partition, $FileSystem, $NewFileSystemLabel, [switch]$Force, [switch]$Save, [switch]$Discard, [switch]$Physical, [switch]$WhatIf, [switch]$Confirm, [Parameter(ValueFromPipeline = $true)] $Pipe) } }
        }
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        if (-not $env:SystemRoot) { $env:SystemRoot = $env:TEMP }
        . (Join-Path $PSScriptRoot '..\Media\scripts\Start-WinReinstall.ps1')
        function Get-FailureCode([scriptblock]$Action) { $script:ExitCode = 0; try { & $Action | Out-Null } catch { return $script:ExitCode }; 'no error' }
        function New-RawDisk([int]$Number = 0, [string]$Guid = '{g}', [string]$Style = 'GPT', [string]$Bus = 'NVMe') {
            New-Object psobject -Property @{ Number = $Number; Guid = $Guid; PartitionStyle = $Style; BusType = $Bus; Size = 512GB; FriendlyName = 'D'; SerialNumber = 'S'; Path = 'p' }
        }
        $target = New-Object psobject -Property @{
            Letter = 'C'; Guid = '{g}'; Size = 512GB; PartitionGuid = '{p}'; Letters = @('C', 'D')
            Disk = (New-Object psobject -Property @{ Number = 0; Name = 'D'; Size = 512GB; IsSsd = $true; Reason = '' }); Partition = (New-Object psobject -Property @{ Number = 3; Letter = 'C'; Free = 300GB; Size = 500GB })
        }
        Mock Write-InstallLog { }
        Mock Write-Host { }
        Mock Show-PartitionList { }
    }

    Context 'Target: only the disk of this Windows' {
        BeforeEach {
            $env:SystemDrive = 'C:'
            Mock Resolve-DriveLetter { New-Object psobject -Property @{ Letter = 'C'; Kind = 'Disk'; Number = 0 } }
            Mock Get-Partition { New-Object psobject -Property @{ PartitionNumber = 3; DriveLetter = 'C'; Guid = '{p}' } }
            Mock Get-PartitionInfo { New-Object psobject -Property @{ Number = 3; Letter = 'C' } }
        }
        It 'returns its identifiers' {
            Mock Get-Disk { New-RawDisk 0; New-RawDisk 1 '{other}' } -ParameterFilter { $null -eq $Number }
            Mock Get-Disk { New-RawDisk 0 }  -ParameterFilter { $null -ne $Number }
            $found = Get-CurrentTarget
            "$($found.Disk.Number) $($found.Guid) $($found.PartitionGuid)" | Should -Be '0 {g} {p}'
        }
        It 'refuses <Case>' -TestCases @(@{ Case = 'MBR' }, @{ Case = 'USB' }, @{ Case = 'clone' }) {
            param($Case)
            $style = if ($Case -eq 'MBR') { 'MBR' } else { 'GPT' }; $bus = if ($Case -eq 'USB') { 'USB' } else { 'NVMe' }; $second = if ($Case -eq 'clone') { '{g}' } else { '{other}' }
            Mock Get-Disk { New-RawDisk 0 '{g}' $style $bus; New-RawDisk 1 $second } -ParameterFilter { $null -eq $Number }
            Mock Get-Disk { New-RawDisk 0 '{g}' $style $bus } -ParameterFilter { $null -ne $Number }
            Get-FailureCode { Get-CurrentTarget } | Should -Be 10005
        }
        It 'an image on the target disk is not offered' {
            Mock Get-InstallMedia { New-Object psobject -Property @{ DiskNumber = @(0, 1); Letter = @('C', 'D', 'F'); Identified = $true; UnknownSize = @(); ScriptPath = '' } }
            $media = Get-ReinstallMedia -Target $target
            $media.Letter | Should -Be 'F'
            $media.DiskNumber | Should -Be 1
        }
        It 'an ISO mounted in Windows can have WinPE, but not the image: it will not be there after the restart' {
            Mock Get-InstallMedia { New-Object psobject -Property @{ DiskNumber = @(1); Letter = @('E', 'F'); Identified = $true; UnknownSize = @(); ScriptPath = '' } }
            Mock Test-MountedImage { $Letter -eq 'E' }
            $media = Get-ReinstallMedia -Target $target
            "$($media.Letter)|$($media.BootLetter -join ',')" | Should -Be 'F|E,F'
        }
    }

    Context 'Where WinPE is' {
        BeforeEach {
            $base = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')); $scripts = Join-Path (Join-Path $base 'Media') 'scripts'
            [void][IO.Directory]::CreateDirectory($scripts)
            $previous = [Environment]::CurrentDirectory; [Environment]::CurrentDirectory = $base
            function New-TestFile([string]$Path) { [void][IO.Directory]::CreateDirectory((Split-Path -Path $Path -Parent)); [IO.File]::WriteAllText($Path, 'x') }
            $none = New-Object psobject -Property @{ BootLetter = @() }
            $script:MountedIso = @()
            Mock Test-BootImage { $true }
            Mock Read-Host { throw 'it must not ask' }
            Mock Mount-BootIso { '' }
        }
        AfterEach { [Environment]::CurrentDirectory = $previous }

        It 'looks for it next to the scripts: <Case>' -TestCases @(
            @{ Case = 'ISO in the same folder'; File = 'Media/scripts/WinPE-Custom.iso'; Expected = 'WinPE-Custom.iso' }, @{ Case = 'ISO in the folder above'; File = 'Media/my-winpe.iso'; Expected = 'my-winpe.iso' }
            @{ Case = 'ISO in Builder'; File = 'Builder/WinPE-Custom.iso'; Expected = 'WinPE-Custom.iso' }, @{ Case = 'extracted ISO'; File = 'Media/scripts/WinPE/sources/boot.wim'; Expected = 'WinPE' }
            @{ Case = 'extracted ISO in the folder above'; File = 'Media/WinPE/sources/boot.wim'; Expected = 'WinPE' }) {
            param($Case, $File, $Expected)
            New-TestFile (Join-Path $base $File)
            @(Get-BootImageCandidate -Letter @() -ScriptDirectory $scripts | Where-Object { (Split-Path -Path $_ -Leaf) -eq $Expected }).Count | Should -Be 1
        }
        It 'connected media first, ISO files last, and those named WinPE before the others' {
            foreach ($name in 'a-windows.iso', 'z-WinPE.iso', 'pe/sources/boot.wim') { New-TestFile (Join-Path $scripts $name) }
            $names = @(Get-BootImageCandidate -Letter 'E' -ScriptDirectory $scripts | ForEach-Object { if ($_ -eq 'E:\') { $_ } else { Split-Path -Path $_ -Leaf } })
            $names -join ' ' | Should -Be 'E:\ scripts Media pe z-WinPE.iso a-windows.iso'
        }
        It 'uses an ISO by mounting it, and an extracted ISO without mounting anything' {
            $iso = Join-Path $base 'w.iso'; New-TestFile $iso
            [IO.File]::WriteAllText('V:\sources\boot.wim', 'x')
            Mock Mount-BootIso { 'V' }
            Find-BootImage -Media $none -Wanted $iso | Should -Be 'V:\sources\boot.wim'
            $wim = Join-Path $base 'pe/sources/boot.wim'; New-TestFile $wim
            Mock Mount-BootIso { throw 'it must not mount' }
            [IO.File]::Exists((Find-BootImage -Media $none -Wanted (Join-Path $base 'pe'))) | Should -Be $true
        }
        It 'asks for the path if it is not found, repeats if it is not valid, and accepts quotes' {
            $wim = Join-Path $base 'boot.wim'; New-TestFile $wim
            $script:Answers = New-Object Collections.Queue (, @((Join-Path $base 'missing.iso'), "`"$wim`""))
            Mock Read-Host { $script:Answers.Dequeue() }
            Mock Get-BootImageCandidate { }
            Find-BootImage -Media $none | Should -Be $wim
            Assert-MockCalled Read-Host -Times 2 -Exactly -Scope It
        }
        It 'a WinPE that was not made with the builder is not used; Enter cancels' {
            New-TestFile (Join-Path $base 'boot.wim')
            Mock Test-BootImage { $false }
            Mock Get-BootImageCandidate { $base }
            Mock Read-Host { '' }
            Get-FailureCode { Find-BootImage -Media $none } | Should -Be 10004
        }
    }

    Context 'Mounting the ISO' {
        BeforeEach {
            $script:MountedIso = @(); $script:Attached = $false
            Mock Get-DiskImage { New-Object psobject -Property @{ Attached = $script:Attached } }
            Mock Mount-DiskImage { }
            Mock Dismount-DiskImage { }
            Mock Get-Volume { New-Object psobject -Property @{ DriveLetter = 'V' } }
            Mock Start-Sleep { }
        }
        It 'mounts it, and dismounts it at the end' {
            Mount-BootIso -Path 'C:\w.iso' | Should -Be 'V'
            Dismount-BootIso
            Assert-MockCalled Mount-DiskImage -Times 1 -Exactly -Scope It
            Assert-MockCalled Dismount-DiskImage -Times 1 -Exactly -Scope It
        }
        It 'one that was already mounted is left as it was' {
            $script:Attached = $true
            Mount-BootIso -Path 'C:\w.iso' | Should -Be 'V'
            Dismount-BootIso
            Assert-MockCalled Mount-DiskImage -Times 0 -Exactly -Scope It
            Assert-MockCalled Dismount-DiskImage -Times 0 -Exactly -Scope It
        }
        It 'one that cannot be mounted is a warning, not an error' {
            Mock Mount-DiskImage { throw 'damaged' }
            Get-FailureCode { Mount-BootIso -Path 'C:\w.iso' } | Should -Be 'no error'
        }
    }

    Context 'Web server without partial downloads' {
        BeforeEach {
            $ImageIndex = 0; $ImageName = ''; $DiskMode = 'Menu'; $script:ChosenName = ''
            $script:Log = New-Object Collections.ArrayList
            Mock Write-InstallLog { [void]$script:Log.Add("$Level $Message") }
            Mock Invoke-Curl { [IO.File]::WriteAllText($HeaderFile, "HTTP/1.1 200 OK`r`n"); [IO.File]::WriteAllText($SampleFile, ('x' * 500)); New-Object psobject -Property @{ ExitCode = 0; Output = @() } }
            $source = New-Object psobject -Property @{ Type = 'Url'; Location = 'https://s/a.wim'; Detail = $null; Size = 15GB }
        }
        It 'warns with the reason, and asks for the index without checking it' {
            $script:Answers = New-Object Collections.Queue (, @('Pro', '0', '6'))
            Mock Read-Host { $script:Answers.Dequeue() }
            Get-FailureCode { Select-UrlImage -Source $source } | Should -Be 'no error'
            $source.Detail.Index | Should -Be 6
            ($script:Log -join "`n") | Should -Match 'WARN .*200 instead of 206'
            ($script:Log -join "`n") | Should -Match 'WARN .*CANNOT BE CHECKED'
            Get-RequiredSpace -Source $source | Should -BeGreaterThan 44GB
        }
        It 'Enter cancels before changing anything' {
            Mock Read-Host { '' }
            Get-FailureCode { Select-UrlImage -Source $source } | Should -Be 10018
        }
        It 'does not ask if the edition is in Win-Install.json, or was chosen in another source' {
            Mock Read-Host { throw 'it must not ask' }
            $ImageName = 'Windows 11 Pro'
            Get-FailureCode { Select-UrlImage -Source $source } | Should -Be 'no error'
            $ImageName = ''; $script:ChosenName = 'Windows 11 Pro'
            Get-FailureCode { Select-UrlImage -Source $source } | Should -Be 'no error'
            $source.Detail | Should -BeNullOrEmpty
        }
    }

    Context 'Questions' {
        It 'DiskMode <Mode>: does not ask, and stops if it cannot be done' -TestCases @(@{ Mode = 'Format' }, @{ Mode = 'WindowsOld' }) {
            param($Mode)
            Mock Read-Host { throw 'it must not ask' }
            Mock Get-Disk { New-RawDisk }
            Mock Get-PartitionInfo { New-Object psobject -Property @{ GptType = $script:EspType } }
            (Read-ReinstallPlan -Target $target -RequiredBytes 30GB -Mode $Mode).Action | Should -Be $Mode
            Get-FailureCode { Read-ReinstallPlan -Target $target -RequiredBytes 900GB -Mode $Mode } | Should -Be 10016
        }
        It 'disk: <Answer> -> <Expected>' -TestCases @(@{ Answer = @('1'); Expected = 'Format True' }, @{ Answer = @('r', '1'); Expected = 'Format False' }, @{ Answer = @('2'); Expected = 'WindowsOld True' }) {
            param($Answer, $Expected)
            $script:Answers = New-Object Collections.Queue (, $Answer)
            Mock Read-Host { $script:Answers.Dequeue() }
            Mock Assert-PlanFeasible { }
            $SsdOverprovision = $true
            $plan = Read-ReinstallPlan -Target $target -RequiredBytes 30GB
            "$($plan.Action) $($plan.Reserve)" | Should -Be $Expected
        }
        It 'without enough space it asks again; C cancels' {
            $script:Answers = New-Object Collections.Queue (, @('2', 'C'))
            Mock Read-Host { $script:Answers.Dequeue() }
            Mock Assert-PlanFeasible { Stop-Install -Code 10016 -Message 'x' }
            Get-FailureCode { Read-ReinstallPlan -Target $target -RequiredBytes 900GB } | Should -Be 10018
        }
        It 'web image: <Case>' -TestCases @(
            @{ Case = 'lists the editions'; Count = 2; Name = 'Windows 11 Pro'; Expected = 'no error' }, @{ Case = 'the configured edition does not exist'; Count = 2; Name = 'Windows 11 X'; Expected = 10010 }
            @{ Case = 'no list, configured edition'; Count = 0; Name = 'Windows 11 Pro'; Expected = 'no error' }) {
            param($Case, $Count, $Name, $Expected)
            $ImageIndex = 0; $ImageName = $Name; $DiskMode = 'Menu'
            Mock Get-UrlImageEdition { if ($Count) { ConvertFrom-WimXml -Text '<WIM><IMAGE INDEX="1"><NAME>Windows 11 Home</NAME><WINDOWS><ARCH>9</ARCH><EDITIONID>Core</EDITIONID></WINDOWS></IMAGE><IMAGE INDEX="2"><NAME>Windows 11 Pro</NAME><TOTALBYTES>123</TOTALBYTES><WINDOWS><ARCH>9</ARCH><EDITIONID>Professional</EDITIONID></WINDOWS></IMAGE></WIM>' } }
            $source = New-Object psobject -Property @{ Type = 'Url'; Location = 'https://s/a.wim'; Detail = $null }
            Get-FailureCode { Select-UrlImage -Source $source } | Should -Be $Expected
            if ($Count -and $Expected -eq 'no error') { "$($source.Detail.Index) $($source.Detail.EditionId) $($source.Detail.ExpandedSize)" | Should -Be '2 Professional 123' }
        }
        It '<Case>: wired = <Expected>' -TestCases @(
            @{ Case = 'network card'; Status = 'Up'; Medium = 0; Kind = 14; Id = 'PCI\VEN_8086&DEV_15F3\3'; Expected = $true }
            @{ Case = 'USB adapter'; Status = 'Up'; Medium = 0; Kind = 14; Id = 'USB\VID_0BDA&PID_8153\1'; Expected = $true }
            @{ Case = 'Hyper-V virtual machine'; Status = 'Up'; Medium = 0; Kind = 0; Id = 'VMBUS\{f8615163-df3e-46c5-913f-f2d2f965ed0e}\{1}'; Expected = $true }
            @{ Case = 'without a cable'; Status = 'Disconnected'; Medium = 0; Kind = 14; Id = 'PCI\VEN_8086&DEV_15F3\3'; Expected = $false }
            @{ Case = 'Wi-Fi'; Status = 'Up'; Medium = 0; Kind = 9; Id = 'PCI\VEN_8086&DEV_2725\4'; Expected = $false }
            @{ Case = 'Bluetooth'; Status = 'Up'; Medium = 0; Kind = 10; Id = 'BTH\MS_BTHPAN\6'; Expected = $false }
            @{ Case = 'virtual switch or VPN'; Status = 'Up'; Medium = 0; Kind = 0; Id = 'ROOT\VMS_MP\0000'; Expected = $false }) {
            param($Case, $Status, $Medium, $Kind, $Id, $Expected)
            Mock Get-NetAdapter { New-Object psobject -Property @{ Status = $Status; NdisMedium = $Medium; NdisPhysicalMedium = $Kind; PnPDeviceID = $Id } }
            Test-WiredNetwork | Should -Be $Expected
        }
        It 'network for WinPE: <Case>' -TestCases @(
            @{ Case = 'image on the media, not needed'; Type = 'Media'; Wired = $false; Expected = '' }, @{ Case = 'cable'; Type = 'Url'; Wired = $true; Expected = '' }, @{ Case = 'current Wi-Fi'; Type = 'Url'; Wired = $false; Expected = '<xml/>' }) {
            param($Case, $Type, $Wired, $Expected)
            $WifiMode = 'Prompt'; $NetworkOrder = @('Ethernet', 'Wifi')
            Mock Test-WiredNetwork { $Wired }
            Mock Get-CurrentWifiProfile { '<xml/>' }
            Resolve-WinPeNetwork -Source (New-Object psobject -Property @{ Type = $Type }) | Should -Be $Expected
        }
        It 'a share always needs an account: WinPE has no signed-in user' {
            $script:ServerCredential = @{}; $script:SmbShare = @(); $script:Credential = $null
            Mock Request-ServerCredential { $script:ServerCredential[$Server] = New-AccountCredential -User 'u' -Secret 'p' }
            Mock Connect-SmbShare { 0 }
            Connect-ImageShare -Path '\\srv\images\a.wim'
            Assert-MockCalled Request-ServerCredential -Times 1 -Exactly -Scope It
            $script:ServerCredential = @{}; $script:SmbShare = @()
        }
        It 'error 1219 (another session with the server) can be accepted, and is asked only once' {
            $script:ServerCredential = @{ srv = (New-AccountCredential -User 'u' -Secret 'p') }; $script:UncheckedServer = @()
            Mock Connect-SmbShare { 1219 }
            Mock Read-Host { '1' }
            Get-FailureCode { Connect-ImageShare -Path '\\srv\images\a.wim'; Connect-ImageShare -Path '\\srv\sign\a.json' } | Should -Be 'no error'
            Assert-MockCalled Read-Host -Times 1 -Exactly -Scope It
            $script:ServerCredential = @{}; $script:UncheckedServer = @()
        }
    }

    Context 'Answers for WinPE' {
        BeforeAll {
            $detail = New-Object psobject -Property @{ Index = 6; Name = 'Windows 11 Pro' }
            $url = New-Object psobject -Property @{ Type = 'Url'; Location = 'https://s/a.wim'; Detail = $detail }
            $join = New-Object psobject -Property @{ Domain = 'd.e'; OU = ''; Controller = ''; Credential = (New-AccountCredential -User 'ana@d.e' -Secret 'pw"1') }
            $plan = New-Object psobject -Property @{ Action = 'Format'; Reserve = $true }
        }
        It 'an index typed without checking reaches WinPE; with another source, the name is used' {
            $blind = New-Object psobject -Property @{ Type = 'Url'; Location = 'https://s/a.wim'; Detail = (New-Object psobject -Property @{ Index = 3; Name = '' }) }
            $setting = (ConvertFrom-PreparedText -Text (ConvertTo-PreparedText -Target $target -Plan $plan -Source $blind -Name '' -WifiProfile '') -Letter C).Setting
            $setting.ImageIndex | Should -Be 3
            $smb = New-Object psobject -Property @{ Type = 'Smb'; Location = '\\s\i\a.wim'; Detail = (New-Object psobject -Property @{ Index = 1; Name = 'Windows 11 Pro' }) }
            $blind.Detail = $null
            $setting = (ConvertFrom-PreparedText -Text (ConvertTo-PreparedText -Target $target -Plan $plan -Source $smb, $blind -Name '' -WifiProfile '') -Letter C).Setting
            "$($setting.ImageIndex) $($setting.ImageName)" | Should -Be '0 Windows 11 Pro'
        }
        It 'Win-Install.ps1 reads exactly what was answered' {
            $script:ServerCredential = @{ s = (New-AccountCredential -User 'reader' -Secret 'r') }
            $text = ConvertTo-PreparedText -Target $target -Plan $plan -Source $url -Name 'PC-1' -Join $join -WifiProfile '<x/>'
            $read = ConvertFrom-PreparedText -Text $text -Letter C
            "$($read.Setting.DiskMode) $($read.Setting.ImageUrl) $($read.Setting.ImageIndex) $($read.Setting.ComputerName) $($read.Setting.ComputerNameMode)" | Should -Be 'Format https://s/a.wim 6 PC-1 Off'
            $read.DomainCredential.GetNetworkCredential().Password | Should -BeExactly 'pw"1'
            $read.ServerCredential['s'].UserName | Should -Be 'reader'
            "$($read.Disk.Guid) $($read.Disk.PartitionGuid) $($read.WifiProfile)" | Should -Be '{g} {p} <x/>'
            $parameters = (Get-Command (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')).Parameters
            foreach ($name in $read.Setting.Keys) { $parameters.ContainsKey($name) | Should -Be $true }
            $script:ServerCredential = @{}
        }
        It 'without a domain, WinPE does not ask for one' {
            $read = ConvertFrom-PreparedText -Text (ConvertTo-PreparedText -Target $target -Plan $plan -Source $url -Name '' -WifiProfile '') -Letter C
            $read.Setting.DomainJoinMode | Should -Be 'Off'
            $read.DomainCredential | Should -BeNullOrEmpty
            @($read.ServerCredential.Keys).Count | Should -Be 0
        }
        It 'without a domain, the account is null in the text, and an empty object is also accepted' {
            # Windows PowerShell 5.1 writes {} for an expression without a result.
            $text = ConvertTo-PreparedText -Target $target -Plan $plan -Source $url -Name 'PC-1' -WifiProfile ''
            $text | Should -Match '"DomainCredential":null'
            $read = ConvertFrom-PreparedText -Text ($text -replace '"DomainCredential":null', '"DomainCredential":{}') -Letter C
            "$($read.Setting.ComputerName) $($null -eq $read.DomainCredential)" | Should -Be 'PC-1 True'
        }
        It 'the saved answers are read again before the restart (domain: <WithDomain>)' -TestCases @(@{ WithDomain = $true }, @{ WithDomain = $false }) {
            param($WithDomain)
            $account = if ($WithDomain) { $join } else { $null }
            $script:Saved = ConvertTo-PreparedText -Target $target -Plan $plan -Source $url -Name 'PC-1' -Join $account -WifiProfile ''
            Mock Read-ProtectedFile { $script:Saved }
            Get-FailureCode { Assert-PreparedAnswer -Directory 'd' -Letter C -Plan $plan -Name 'PC-1' -Join $account } | Should -Be 'no error'
            Get-FailureCode { Assert-PreparedAnswer -Directory 'd' -Letter C -Plan $plan -Name 'PC-2' -Join $account } | Should -Be 10004
            $script:Saved = 'damaged'
            Get-FailureCode { Assert-PreparedAnswer -Directory 'd' -Letter C -Plan $plan -Name 'PC-1' -Join $account } | Should -Be 10004
        }
        It 'sources with different indexes are identified by the name of the edition' {
            $smb = New-Object psobject -Property @{ Type = 'Smb'; Location = '\\s\i\a.wim'; Detail = (New-Object psobject -Property @{ Index = 1; Name = 'Windows 11 Pro' }) }
            $media = New-Object psobject -Property @{ Type = 'Media'; Location = 'F:\images\a.wim'; Detail = $detail }
            $setting = (ConvertFrom-PreparedText -Text (ConvertTo-PreparedText -Target $target -Plan $plan -Source $media, $smb -Name '' -WifiProfile '') -Letter C).Setting
            "$($setting.ImageIndex) $($setting.ImageName) $($setting.ImagePath) $($setting.ImageSmbPath) $($setting.ImageSourceOrder -join ',')" | Should -Be '0 Windows 11 Pro \images\a.wim \\s\i\a.wim Media,Smb'
        }
    }

    Context 'Names of the editions' {
        It 'reads the two names of each edition from the web list' {
            $read = ConvertFrom-WimXml -Text '<WIM><IMAGE INDEX="2"><NAME>Windows 10 IoT Enterprise LTSC 2021</NAME><DISPLAYNAME>Windows 10 IoT Enterprise LTSC</DISPLAYNAME></IMAGE></WIM>'
            "$($read.ImageName)|$($read.OtherName)" | Should -Be 'Windows 10 IoT Enterprise LTSC 2021|Windows 10 IoT Enterprise LTSC'
        }
        It 'WinPE gets the name that Windows shows, and not the one of the web list' {
            $plan = New-Object psobject -Property @{ Action = 'Format'; Reserve = $true }
            $web = New-Object psobject -Property @{ Type = 'Url'; Location = 'https://s/a.wim'; Detail = (New-Object psobject -Property @{ Index = 2; Name = 'LTSC 2021' }) }
            $smb = New-Object psobject -Property @{ Type = 'Smb'; Location = '\\s\i\a.wim'; Detail = (New-Object psobject -Property @{ Index = 1; Name = 'LTSC' }) }
            (ConvertFrom-PreparedText -Text (ConvertTo-PreparedText -Target $target -Plan $plan -Source $web, $smb -Name '' -WifiProfile '') -Letter C).Setting.ImageName | Should -Be 'LTSC'
        }
    }

    Context 'Google Drive' {
        BeforeEach { $shared = New-Object psobject -Property @{ Name = 'install.wim'; Size = 5GB; Url = 'https://storage/x'; Key = ''; Index = '' } }
        It 'the parts are read from the real address, without the account and without decrypting' {
            Mock Get-DriveLink { $shared }
            Mock Unprotect-InternxtFile { throw 'it is not encrypted' }
            Mock Invoke-Curl { $script:Public = "$Url $([bool]$PublicServer)"; [IO.File]::WriteAllText($HeaderFile, "HTTP/1.1 206 Partial Content`r`n`r`n"); [IO.File]::WriteAllBytes($SampleFile, (New-Object byte[] $SampleByte)); New-Object psobject -Property @{ ExitCode = 0; Output = @() } }
            Get-UrlImageEdition -Url 'https://drive.google.com/file/d/1abcdefghijklmnopqrstuvwxyz012345/view'
            $script:Public | Should -Be 'https://storage/x True'
            $script:RangeProblem | Should -Match 'header of the image'
        }
    }

    Context 'Internxt' {
        BeforeEach {
            $shared = New-Object psobject -Property @{ Name = 'install.wim'; Size = 5GB; Url = 'https://storage/x'; Key = 'k'; Index = 'i' }
        }
        It 'each part is decrypted at its position, and the account is not sent' {
            Mock Invoke-Curl { $script:Public = [bool]$PublicServer; [IO.File]::WriteAllText($HeaderFile, "HTTP/1.1 206 Partial Content`r`n`r`n"); [IO.File]::WriteAllText($SampleFile, 'abcd'); New-Object psobject -Property @{ ExitCode = 0; Output = @() } }
            Mock Unprotect-InternxtFile { $script:At = $Offset }
            [void](Get-UrlRange -Url $shared.Url -Offset 77 -Length 4 -ShareLink $shared)
            "$($script:Public) $($script:At)" | Should -Be 'True 77'
        }
        It 'the editions are read from the temporary address, and decrypted' {
            $xml = [Text.Encoding]::Unicode.GetBytes('<WIM><IMAGE INDEX="1"><NAME>Windows 11 Pro</NAME><WINDOWS><ARCH>9</ARCH><EDITIONID>Professional</EDITIONID></WINDOWS></IMAGE></WIM>')
            $header = New-Object byte[] 208
            [BitConverter]::GetBytes([long]$xml.Length).CopyTo($header, 72); [BitConverter]::GetBytes([long]5000).CopyTo($header, 80)
            $script:Seen = @(); $script:Part = $header, $xml
            Mock Get-InternxtLink { $shared }
            Mock Get-UrlRange { $script:Seen += "$Url $($ShareLink.Key)"; if ($Offset -eq 0) { $script:Part[0] } else { $script:Part[1] } }
            @(Get-UrlImageEdition -Url 'https://share.internxt.com/sh/file/ERERESIiMzNERFVVVVVVVQ/abc')[0].ImageName | Should -Be 'Windows 11 Pro'
            $script:Seen -join '|' | Should -Be 'https://storage/x k|https://storage/x k'
        }
        It 'the CAs of this Windows are saved for WinPE only with a web image' {
            @(Get-PublicRoot -Source (New-Object psobject -Property @{ Type = 'Smb' })).Count | Should -Be 0
            $url = New-Object psobject -Property @{ Type = 'Url'; Location = 'https://s/a.wim'; Detail = $null }
            $plan = New-Object psobject -Property @{ Action = 'Format'; Reserve = $true; ReserveMB = 0 }
            $read = ConvertFrom-PreparedText -Text (ConvertTo-PreparedText -Target $target -Plan $plan -Source $url -Name '' -WifiProfile '' -RootCertificate 'AAAA', 'BBBB') -Letter C
            $read.RootCertificate -join ',' | Should -Be 'AAAA,BBBB'
        }
    }

    Context 'Image next to the script' {
        BeforeEach {
            $SignatureMode = 'Off'; $ImageHash = @(); $ImageFilter = '*'; $script:ExitCode = 0
            $script:Files = @('install.esd')
            Mock Get-DirectoryImage { $script:Files | ForEach-Object { New-Object psobject -Property @{ Name = $_; Location = "E:\scripts\$_"; Size = 5GB } } }
            Mock Get-ImageDetail { New-Object psobject -Property @{ Index = 6; Name = 'Windows 11 Pro'; Version = '10'; ExpandedSize = 15GB; EditionId = 'Professional' } }
            Mock Assert-ImageHash { }
            $script:Log = @()
            Mock Write-InstallLog { $script:Log += "$Level $Message" }
        }
        It 'is used, with its edition and checked' {
            $found = Resolve-FolderImage
            "$($found.Type) $($found.Name) $($found.Detail.Index) $($found.Verified)" | Should -Be 'Folder install.esd 6 True'
            Assert-MockCalled Assert-ImageHash -Times 1 -Exactly -Scope It
        }
        It 'with several, it asks; boot.wim and winre.wim do not count' {
            $script:Files = @('boot.wim', 'winre.wim'); Resolve-FolderImage | Should -BeNullOrEmpty
            $script:Files = @('boot.wim', 'b.wim', 'a.wim'); $DiskMode = 'Menu'
            Mock Read-Host { '2' }
            (Resolve-FolderImage).Name | Should -Be 'b.wim'
        }
        It 'one that cannot be used is a warning, and the configured sources are used (<Case>)' -TestCases @(@{ Case = 'hash' }, @{ Case = 'image' }, @{ Case = 'skipped' }) {
            param($Case)
            switch ($Case) {
                'hash' { Mock Assert-ImageHash { Stop-Install -Code 10009 -Message 'x' } }
                'image' { Mock Get-ImageDetail { Stop-Install -Code 10010 -Message 'x' } }
                'skipped' { $DiskMode = 'Menu'; $script:Files = @('a.wim', 'b.wim'); Mock Read-Host { '0' } }
            }
            Resolve-FolderImage | Should -BeNullOrEmpty
            $script:ExitCode | Should -Be 0
            ($script:Log -join "`n") | Should -Match 'WARN .*is not used'
        }
        It 'needs space for the image and its copy' {
            $source = New-Object psobject -Property @{ Type = 'Folder'; Size = 5GB; Detail = (New-Object psobject -Property @{ ExpandedSize = 15GB }) }
            Get-RequiredSpace -Source $source | Should -Be (20GB + $FreeSpaceMarginGB * 1GB)
        }
    }

    Context 'Where the image waits for WinPE' {
        BeforeEach {
            $EfiPartitionMB = 300; $MsrPartitionMB = 16; $FreeSpaceMarginGB = 5; $script:ExitCode = 0
            $detail = New-Object psobject -Property @{ ExpandedSize = 15GB }
            $windows = New-Object psobject -Property @{ Number = 3; Letter = 'C'; Offset = 1GB; Size = 400GB; Free = 300GB }
            $here = New-Object psobject -Property @{ Letter = 'C'; Disk = (New-Object psobject -Property @{ Number = 0; Size = 512GB }); Partition = $windows }
            $script:Parts = @((New-Object psobject -Property @{ Number = 1; Offset = 1MB; Size = 1023MB }), $windows, (New-Object psobject -Property @{ Number = 4; Offset = 401GB; Size = 111GB - 2MB }))
            Mock Get-PartitionInfo { $script:Parts }
            $script:Minimum = 100GB
            Mock Get-PartitionSupportedSize { New-Object psobject -Property @{ SizeMin = $script:Minimum } }
            $script:Log = @()
            Mock Write-InstallLog { $script:Log += "$Level $Message" }
            function New-Source([string]$Type, [long]$Size = 5GB) { New-Object psobject -Property @{ Type = $Type; Size = $Size; Detail = $detail } }
            $format = New-Object psobject -Property @{ Action = 'Format' }; $old = New-Object psobject -Property @{ Action = 'WindowsOld' }
        }
        It 'unpartitioned space is used first, at its end' {
            $script:Parts = @($script:Parts[0], $windows)
            $place = Get-ImagePartitionPlace -Target $here -ImageBytes 5GB -WindowsBytes 20GB
            $place.WindowsSize | Should -Be 0
            $place.Offset | Should -BeGreaterThan 500GB
            $place.Offset + $place.Size | Should -BeLessOrEqual (512GB - 2MB)
        }
        It 'without it, this Windows is shrunk, and the partition goes right after it' {
            $place = Get-ImagePartitionPlace -Target $here -ImageBytes 5GB -WindowsBytes 20GB
            $place.Size | Should -BeGreaterThan 5.2GB
            $windows.Offset + $place.WindowsSize | Should -Be $place.Offset
            $place.Offset + $place.Size | Should -Be ($windows.Offset + $windows.Size)
            $place.Offset % 1MB | Should -Be 0
        }
        It 'there is no place if <Case>' -TestCases @(@{ Case = 'Windows cannot shrink that much' }, @{ Case = 'there is little free space' }, @{ Case = 'the new Windows would not fit before it' }, @{ Case = 'Windows does not answer' }) {
            param($Case)
            $need = 20GB
            switch ($Case) {
                'Windows cannot shrink that much' { $script:Minimum = 398GB }
                'there is little free space' { $windows.Free = 7GB }
                'the new Windows would not fit before it' { $need = 396GB }
                'Windows does not answer' { Mock Get-PartitionSupportedSize { throw 'x' } }
            }
            Get-ImagePartitionPlace -Target $here -ImageBytes 5GB -WindowsBytes $need | Should -BeNullOrEmpty
        }
        It '<Type>, <Action>, DownloadImageIn <When> -> <Expected>' -TestCases @(
            @{ Type = 'Url'; Action = 'Format'; When = 'Windows'; Expected = 'True' }, @{ Type = 'Url'; Action = 'WindowsOld'; When = 'Windows'; Expected = 'False' }
            @{ Type = 'Smb'; Action = 'WindowsOld'; When = 'Windows'; Expected = 'False' }, @{ Type = 'Url'; Action = 'Format'; When = 'WinPE'; Expected = 'none' }
            @{ Type = 'Folder'; Action = 'Format'; When = 'WinPE'; Expected = 'True' }, @{ Type = 'Media'; Action = 'Format'; When = 'Windows'; Expected = 'none' }) {
            param($Type, $Action, $When, $Expected)
            $DownloadImageIn = $When
            $stage = Resolve-ImageStage -Target $here -Plan $(if ($Action -eq 'Format') { $format } else { $old }) -Source (New-Source $Type)
            $(if ($stage) { [string]$stage.Separate } else { 'none' }) | Should -Be $Expected
        }
        It 'without a place: a remote image is left for WinPE, and one next to the script asks for another option' {
            $DownloadImageIn = 'Windows'; $script:Minimum = 399GB
            Resolve-ImageStage -Target $here -Plan $format -Source (New-Source 'Url') | Should -BeNullOrEmpty
            ($script:Log -join "`n") | Should -Match 'WARN .*downloaded in WinPE'
            Get-FailureCode { Resolve-ImageStage -Target $here -Plan $format -Source (New-Source 'Folder') } | Should -Be 10016
        }
        It 'an unknown size cannot have a partition' {
            $DownloadImageIn = 'Windows'
            Resolve-ImageStage -Target $here -Plan $format -Source (New-Source 'Url' 0) | Should -BeNullOrEmpty
        }
    }

    Context 'Temporary partition' {
        BeforeEach {
            $folder = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($folder)
            Mock Get-PreparedDirectory { $folder }
            Mock Get-PreparedScriptDirectory { Join-Path $folder 'none' }
            Mock Set-PrivateFolder { [void][IO.Directory]::CreateDirectory($Path) }
            Mock Get-FreeDriveLetter { 'W' }
            $script:Calls = @(); $script:Created = $false
            $here = New-Object psobject -Property @{ Letter = 'C'; PartitionGuid = '{c}'; Disk = (New-Object psobject -Property @{ Number = 0; Size = 512GB }); Partition = (New-Object psobject -Property @{ Number = 3; Letter = 'C'; Offset = 1GB; Size = 400GB }) }
            $place = New-Object psobject -Property @{ Offset = 395GB; Size = 6GB; WindowsSize = 394GB }
            Mock Resize-Partition { $script:Calls += "resize $PartitionNumber $($Size / 1GB)"; $script:WindowsNow = $Size }
            Mock New-Partition { $script:Calls += "new $($Offset / 1GB) $($Size / 1GB)"; $script:Created = $true }
            Mock Remove-Partition { $script:Calls += "remove $PartitionNumber"; $script:Created = $false }
            Mock Format-Volume { }
            Mock Add-PartitionAccessPath { }
            $script:WindowsNow = 400GB
            Mock Get-Partition {
                New-Object psobject -Property @{ DiskNumber = 0; PartitionNumber = 3; Offset = 1GB; Size = $script:WindowsNow; Guid = '{c}' }
                if ($script:Created -and -not $DriveLetter) { New-Object psobject -Property @{ DiskNumber = 0; PartitionNumber = 5; Offset = 395GB; Size = 6GB; Guid = '{new}' } }
            }
            Mock Get-PartitionInfo { if ($script:Created) { New-Object psobject -Property @{ Number = 5; Offset = 395GB; Size = 6GB; Kind = 'Data' } }; New-Object psobject -Property @{ Number = 3; Offset = 1GB; Size = $script:WindowsNow; Kind = 'Data' } }
        }
        It 'is created after shrinking, and undone completely' {
            $made = New-ImagePartition -Target $here -Place $place
            "$($made.Guid) $($made.Number) $($made.Letter)" | Should -Be '{new} 5 W'
            Undo-ImagePartition -Letter C | Should -Be $true
            $script:Calls -join ', ' | Should -Be 'resize 3 394, new 395 6, remove 5, resize 3 400'
            Undo-ImagePartition -Letter C | Should -Be $false
        }
        It 'if it cannot be created, Windows recovers its size' {
            Mock New-Partition { throw 'x' }
            Get-FailureCode { New-ImagePartition -Target $here -Place $place } | Should -Be 10011
            [void](Undo-ImagePartition -Letter C)
            $script:Calls -join ', ' | Should -Be 'resize 3 394, resize 3 400'
        }
        It 'nothing is resized or deleted if it was made with free space and never created' {
            Mock New-Partition { throw 'x' }
            $place.WindowsSize = 0
            Get-FailureCode { New-ImagePartition -Target $here -Place $place } | Should -Be 10011
            [void](Undo-ImagePartition -Letter C)
            $script:Calls.Count | Should -Be 0
        }
        It '-Cancel also undoes the partition' {
            [void](New-ImagePartition -Target $here -Place $place)
            Undo-Preparation -Letter C
            $script:Created | Should -Be $false
            [IO.Directory]::Exists($folder) | Should -Be $false
        }
    }

    Context 'Image left on the disk' {
        BeforeEach {
            $folder = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($folder)
            Mock Get-PreparedDirectory { $folder }
            Mock Set-PrivateFolder { [void][IO.Directory]::CreateDirectory($Path) }
            Mock Get-CimInstance { New-Object psobject -Property @{ FreeSpace = 100GB } }
            Mock Set-StayAwake { $script:Awake += [string]$Enabled }
            $script:Awake = @()
            $detail = New-Object psobject -Property @{ Index = 6; Name = 'Windows 11 Pro' }
            $trust = New-Object psobject -Property @{ Hash = @('AB'); Algorithm = 'SHA256'; Signed = $true }
            $source = New-Object psobject -Property @{ Type = 'Url'; Name = 'win11.wim'; Location = 'https://s/win11.wim'; Size = 5GB; Detail = $detail; Trust = $trust; Verified = $false }
            $stage = New-Object psobject -Property @{ Separate = $false; Place = $null }
            $plan = New-Object psobject -Property @{ Action = 'WindowsOld'; Reserve = $true }
        }
        It 'WinPE receives where it is, its hash, and no server, account, or CA' {
            Mock Get-SourceImage { $file = Join-Path $Directory 'url.wim'; [IO.File]::WriteAllText($file, 'MSWIM'); New-Object psobject -Property @{ Path = $file; Detail = $detail; Trust = $trust } }
            $image = Save-PreparedImage -Target $target -Stage $stage -Source $source
            "$($image.PartitionGuid) $($image.Separate) $($image.Path) $($image.Size) $($image.Name)" | Should -Be '{p} False \Win-Install.prepared\image\install.wim 5 win11.wim'
            $script:Awake -join ',' | Should -Be 'True,False'
            $script:ServerCredential = @{ s = (New-AccountCredential -User 'reader' -Secret 'TopSecret') }
            $text = ConvertTo-PreparedText -Target $target -Plan $plan -Source $source -Name 'PC-1' -WifiProfile '' -Image $image
            $script:ServerCredential = @{}
            $text | Should -Not -Match 'TopSecret|https://'
            $read = ConvertFrom-PreparedText -Text $text -Letter C
            "$($read.Setting.ImageSourceOrder -join ',') $($read.Setting.ImagePath) [$($read.Setting.ImageUrl)] $($read.Setting.ImageIndex)" | Should -Be 'Media \Win-Install.prepared\image\install.wim [] 6'
            "$($read.Image.PartitionGuid) $($read.Image.Size) $(@($read.Image.Hash)[0]) $($read.Image.Signed)" | Should -Be '{p} 5 AB True'
        }
        It 'without an image on the disk, Image is null' {
            (ConvertFrom-PreparedText -Text (ConvertTo-PreparedText -Target $target -Plan $plan -Source $source -Name '' -WifiProfile '') -Letter C).Image | Should -BeNullOrEmpty
        }
        It 'a local image is copied, and the original stays' {
            $original = Join-Path $TestDrive 'my.esd'; [IO.File]::WriteAllText($original, 'MSWIM')
            Mock Get-SourceImage { New-Object psobject -Property @{ Path = $original; Detail = $detail; Trust = $trust } }
            Mock Save-SmbImage { $copy = Join-Path $Destination 'my.esd'; [IO.File]::Copy($Path, $copy); $copy }
            (Save-PreparedImage -Target $target -Stage $stage -Source $source).Path | Should -Be '\Win-Install.prepared\image\install.esd'
            [IO.File]::Exists($original) | Should -Be $true
        }
        It 'without space it stops before downloading' {
            Mock Get-CimInstance { New-Object psobject -Property @{ FreeSpace = 6GB } }
            Mock Get-SourceImage { throw 'it must not download' }
            Get-FailureCode { Save-PreparedImage -Target $target -Stage $stage -Source $source } | Should -Be 10016
        }
        It 'the computer can sleep again if the download fails' {
            Mock Get-SourceImage { Stop-Install -Code 10013 -Message 'x' }
            Get-FailureCode { Save-PreparedImage -Target $target -Stage $stage -Source $source } | Should -Be 10013
            $script:Awake -join ',' | Should -Be 'True,False'
        }
        It 'the editions that cannot be listed are left for after the download' {
            Mock Get-UrlImageEdition { }
            Mock Read-Host { throw 'it must not ask' }
            $source.Detail = $null
            { Select-UrlImage -Source $source -Defer } | Should -Not -Throw
            $source.Detail | Should -BeNullOrEmpty
        }
    }

    Context 'Which scripts WinPE runs' {
        BeforeEach { $folder = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($folder) }
        It 'the copy of WinPE runs only the prepared scripts, and keeps its other settings' {
            $mount = Join-Path $folder 'mount'
            Mock Mount-WindowsImage {
                $system = Join-Path (Join-Path $Path 'Windows') 'System32'; [void][IO.Directory]::CreateDirectory($system)
                [IO.File]::WriteAllText((Join-Path $system 'WinPEBoot.json'), '{ "InstallScriptPath": "\\scripts\\Win-Install.ps1", "WifiMode": "Auto", "RemovableOnly": true, "FixedDiskDelaySec": 10 }')
            }
            Mock Dismount-WindowsImage { $script:Saved = [bool]$Save; $script:Boot = [IO.File]::ReadAllText((Join-Path (Join-Path (Join-Path $Path 'Windows') 'System32') 'WinPEBoot.json')) | ConvertFrom-Json }
            Set-BootScriptPath -BootImage 'boot.wim' -MountDirectory $mount -ScriptPath '\Win-Install.prepared\scripts\Win-Install.ps1' | Should -Be $true
            $script:Saved | Should -Be $true
            "$($script:Boot.InstallScriptPath) $($script:Boot.RemovableOnly) $($script:Boot.FixedDiskDelaySec) $($script:Boot.WifiMode)" | Should -Be '\Win-Install.prepared\scripts\Win-Install.ps1 False 0 Auto'
        }
        It 'if the copy of WinPE cannot be changed, the change is discarded and \scripts is used' {
            $script:Discarded = $false
            Mock Mount-WindowsImage { [void][IO.Directory]::CreateDirectory($Path) }
            Mock Dismount-WindowsImage { $script:Discarded = [bool]$Discard }
            Set-BootScriptPath -BootImage 'boot.wim' -MountDirectory (Join-Path $folder 'mount') -ScriptPath 'x' | Should -Be $false
            $script:Discarded | Should -Be $true
        }
        It 'warns about another drive whose scripts could run first' {
            $script:Warned = @()
            Mock Write-InstallLog { $script:Warned += $Message }
            Mock Get-CimInstance { foreach ($id in 'C:', 'E:', 'F:') { New-Object psobject -Property @{ DeviceID = $id; DriveType = 3 } } }
            Mock Test-VolumeFile { $Letter -ne 'F' }
            Write-OtherScriptWarning -Target $target
            $script:Warned.Count | Should -Be 1
            $script:Warned[0] | Should -Match '^E:'
        }
    }

    Context 'Changes in this Windows' {
        BeforeEach {
            $folder = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N')); [void][IO.Directory]::CreateDirectory($folder)
            $staged = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N'))
            Mock Get-PreparedDirectory { $folder }
            Mock Get-PreparedScriptDirectory { $staged }
            Mock Set-PrivateFolder { [void][IO.Directory]::CreateDirectory($Path) }
        }
        It 'WinPE starts only once, from RAM, and its entries are recorded' {
            $usb = Join-Path $TestDrive 'usb'
            foreach ($name in 'boot', 'sources') { [void][IO.Directory]::CreateDirectory((Join-Path $usb $name)) }
            $image = Join-Path (Join-Path $usb 'sources') 'boot.wim'
            [IO.File]::WriteAllText($image, 'MSWIM'); [IO.File]::WriteAllText((Join-Path (Join-Path $usb 'boot') 'boot.sdi'), 'sdi')
            Mock Get-CimInstance { New-Object psobject -Property @{ FreeSpace = 100GB } }
            $script:Bcd = New-Object Collections.ArrayList
            Mock Invoke-Tool {
                [void]$script:Bcd.Add($ArgumentList -join ' ')
                $id = if ($ArgumentList -contains '/device') { '{11111111-1111-1111-1111-111111111111}' } else { '{22222222-2222-2222-2222-222222222222}' }
                New-Object psobject -Property @{ ExitCode = 0; Output = @("La entrada $id se ha creado.") }
            }
            Mock Set-BootScriptPath { $true }
            $scripts = Install-LocalBoot -Letter C -BootImage $image
            $scripts | Should -Be (Join-Path $folder 'scripts')
            [IO.File]::ReadAllText((Join-Path $folder 'boot.wim')) | Should -Be 'MSWIM'
            $script:Bcd -contains '/set {22222222-2222-2222-2222-222222222222} device ramdisk=[C:]\Win-Install.prepared\boot.wim,{11111111-1111-1111-1111-111111111111}' | Should -Be $true
            $script:Bcd[$script:Bcd.Count - 1] | Should -Be '/bootsequence {22222222-2222-2222-2222-222222222222}'
            $script:Bcd -contains '/set {fwbootmgr} bootsequence {bootmgr}' | Should -Be $true
            @($script:Bcd | Where-Object { $_ -match '/default|/displayorder|\{current\}' }).Count | Should -Be 0
            @(([IO.File]::ReadAllText((Join-Path $folder 'boot.json')) | ConvertFrom-Json).Entry).Count | Should -Be 2
        }
        It 'an error of bcdedit is code 10004' {
            Mock Invoke-Tool { New-Object psobject -Property @{ ExitCode = 1; Output = @('denied') } }
            Get-FailureCode { Invoke-BootTool -ArgumentList '/enum' } | Should -Be 10004
        }
        It 'the copied scripts use the files next to them' {
            $config = Join-Path $TestDrive 'c.json'
            [IO.File]::WriteAllText($config, '{ "_note": "x", "UnattendPath": "/other/custom.xml", "ImageHash": ["a"] }')
            Mock Copy-ScriptToMemory { [IO.File]::Copy($ConfigFile, (Join-Path $Destination 'Win-Install.json'), $true); @{ Script = 's'; Parameter = @{ UnattendPath = 'x'; WifiProfilePath = 'y' } } }
            Copy-PreparedScript -Target $target -ConfigFile $config -AnswerFile 'a.xml' | Should -Be $true
            $json = [IO.File]::ReadAllText((Join-Path $staged 'Win-Install.json')) | ConvertFrom-Json
            "$($json.UnattendPath) $($json.WifiProfilePath) $(@($json.ImageHash)[0]) $([bool]$json.PSObject.Properties['ServerCertificatePath'])" | Should -Be 'unattend.xml wifi a False'
            [IO.File]::Exists((Join-Path $staged 'Win-Install.staged')) | Should -Be $true
        }
        It 'the scripts of the local WinPE go to its own folder, even if \scripts belongs to someone else' {
            [void][IO.Directory]::CreateDirectory($staged)
            Mock Copy-ScriptToMemory { @{ Script = 's'; Parameter = @{} } }
            $own = Join-Path $folder 'scripts'
            Copy-PreparedScript -Target $target -ConfigFile '' -AnswerFile '' -Folder $own | Should -Be $true
            [IO.File]::Exists((Join-Path $own 'Win-Install.staged')) | Should -Be $true
            @([IO.Directory]::GetFiles($staged)).Count | Should -Be 0
        }
        It 'a scripts folder that already existed is not touched' {
            [void][IO.Directory]::CreateDirectory($staged)
            Mock Copy-ScriptToMemory { }
            Get-FailureCode { Copy-PreparedScript -Target $target -ConfigFile '' -AnswerFile '' } | Should -Be 10004
            Assert-MockCalled Copy-ScriptToMemory -Times 0 -Exactly -Scope It
            @([IO.Directory]::GetFiles($staged)).Count | Should -Be 0
        }
        It 'undo: BitLocker is resumed only if this script suspended it (<Own>)' -TestCases @(@{ Own = $true }, @{ Own = $false }) {
            param($Own)
            if ($Own) { [IO.File]::WriteAllText((Join-Path $folder 'bitlocker.txt'), '') }
            Mock Get-BitLockerVolumeInfo { 'volume' }
            Mock Invoke-CimMethod { New-Object psobject -Property @{ ReturnValue = 0 } }
            Undo-Preparation -Letter C
            [IO.Directory]::Exists($folder) | Should -Be $false
            Assert-MockCalled Invoke-CimMethod -Times ([int]$Own) -Exactly -Scope It -ParameterFilter { $MethodName -eq 'EnableKeyProtectors' }
        }
        It 'preparing again resumes BitLocker first, so that it is suspended and written down again' {
            $text = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\Media\scripts\Start-WinReinstall.ps1'))
            $undo = $text.IndexOf('Undo-Preparation -Letter $target.Letter')
            $undo | Should -BeGreaterThan 0
            $undo | Should -BeLessThan $text.IndexOf('Suspend-TargetBitLocker -Letter $target.Letter')
            [IO.File]::WriteAllText((Join-Path $folder 'bitlocker.txt'), '')
            $script:Protection = 0   # Suspended by the previous preparation
            Mock Get-BitLockerVolumeInfo { 'volume' }
            Mock Invoke-CimMethod {
                if ($MethodName -eq 'EnableKeyProtectors') { $script:Protection = 1 } elseif ($MethodName -eq 'DisableKeyProtectors') { $script:Protection = 0 }
                New-Object psobject -Property @{ ReturnValue = 0; ProtectionStatus = $script:Protection }
            }
            Undo-Preparation -Letter C
            Suspend-TargetBitLocker -Letter C -RebootCount 2 | Should -Be $true
        }
        It 'does not change the network or the policies of this Windows' {
            Mock Initialize-Network { }
            Connect-InstallNetwork -Media (New-Object psobject -Property @{ Letter = @() })
            Assert-MockCalled Initialize-Network -Times 0 -Exactly -Scope It
            { Enable-SmbEncryption -Server 'srv' } | Should -Not -Throw
        }
    }
}
