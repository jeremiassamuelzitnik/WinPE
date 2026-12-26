# Tests for Start-WinReinstall.ps1. They change no disk and no boot configuration: every command that would is mocked.
# Validated with Pester 4.10.1:  Invoke-Pester .\Start-WinReinstall.Tests.ps1

Describe 'Start-WinReinstall.ps1' {
    BeforeAll {
        foreach ($name in 'Get-Disk', 'Get-Partition', 'Get-PhysicalDisk', 'Get-CimInstance', 'Invoke-CimMethod', 'Get-NetAdapter', 'Get-WindowsImage', 'netsh.exe', 'Get-DiskImage', 'Mount-DiskImage', 'Dismount-DiskImage', 'Get-Volume') {
            if (-not (Get-Command -Name $name -ErrorAction SilentlyContinue)) { Set-Item -Path "function:global:$name" -Value { param($Number, $DiskNumber, $PartitionNumber, $DriveLetter, $ClassName, $Filter, $InputObject, $MethodName, $ImagePath, $Access, [switch]$Physical, [switch]$WhatIf, [switch]$Confirm, [Parameter(ValueFromPipeline = $true)] $Pipe) } }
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
        It 'sources with different indexes are identified by the name of the edition' {
            $smb = New-Object psobject -Property @{ Type = 'Smb'; Location = '\\s\i\a.wim'; Detail = (New-Object psobject -Property @{ Index = 1; Name = 'Windows 11 Pro' }) }
            $media = New-Object psobject -Property @{ Type = 'Media'; Location = 'F:\images\a.wim'; Detail = $detail }
            $setting = (ConvertFrom-PreparedText -Text (ConvertTo-PreparedText -Target $target -Plan $plan -Source $media, $smb -Name '' -WifiProfile '') -Letter C).Setting
            "$($setting.ImageIndex) $($setting.ImageName) $($setting.ImagePath) $($setting.ImageSmbPath) $($setting.ImageSourceOrder -join ',')" | Should -Be '0 Windows 11 Pro \images\a.wim \\s\i\a.wim Media,Smb'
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
            Install-LocalBoot -Letter C -BootImage $image
            [IO.File]::ReadAllText((Join-Path $folder 'boot.wim')) | Should -Be 'MSWIM'
            $script:Bcd -contains '/set {22222222-2222-2222-2222-222222222222} device ramdisk=[C:]\Win-Install.prepared\boot.wim,{11111111-1111-1111-1111-111111111111}' | Should -Be $true
            $script:Bcd[$script:Bcd.Count - 1] | Should -Be '/bootsequence {22222222-2222-2222-2222-222222222222}'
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
        It 'does not change the network or the policies of this Windows' {
            Mock Initialize-Network { }
            Connect-InstallNetwork -Media (New-Object psobject -Property @{ Letter = @() })
            Assert-MockCalled Initialize-Network -Times 0 -Exactly -Scope It
            { Enable-SmbEncryption -Server 'srv' } | Should -Not -Throw
        }
    }
}
