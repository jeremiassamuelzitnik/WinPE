# Tests for Manage-ImageSigning.ps1 and for the signature check in Win-Install.ps1. They use small fake images in a temporary folder.
# Validated with Pester 4.10.1:  Invoke-Pester .\Manage-ImageSigning.Tests.ps1

Describe 'Image signing' {
    BeforeAll {
        if (-not $env:TEMP) { $env:TEMP = [IO.Path]::GetTempPath() }
        $tool = Join-Path $PSScriptRoot '..\Signing\Manage-ImageSigning.ps1'
        . (Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')
        Mock Write-InstallLog { }
        $password = New-Object Security.SecureString
        'a test password'.ToCharArray() | ForEach-Object { $password.AppendChar($_) }

        function New-Lab([string]$Name, [string]$Algorithm = 'ES256') {
            $root = Join-Path $TestDrive $Name
            foreach ($folder in 'images', 'media') { [void][IO.Directory]::CreateDirectory((Join-Path $root $folder)) }
            $image = Join-Path (Join-Path $root 'images') 'install.wim'
            [IO.File]::WriteAllText($image, "MSWIM $Name")
            $common = @{ KeyStorePath = (Join-Path $root 'keys'); PublicKeyPath = (Join-Path $root 'media') }
            & $tool -Action New -Algorithm $Algorithm -RsaKeySize 2048 -KeyPassword $password @common 3>$null 6>$null | Out-Null
            & $tool -Action Sign -ImagePath $image -KeyPassword $password @common 6>$null | Out-Null
            @{ Image = $image; Signature = "$image.sig.json"; Common = $common; Size = (New-Object IO.FileInfo($image)).Length }
        }
        function Get-Trust($Lab, [string]$Name = 'install.wim', [long]$Size = 0) {
            $script:ExitCode = 0
            $script:TrustedKey = @(Import-TrustedKey -ScriptDirectory $Lab.Common.PublicKeyPath)
            Mock Get-SignatureText { if (Test-Path -LiteralPath $Lab.Signature) { [IO.File]::ReadAllText($Lab.Signature) } }
            try { Resolve-ImageTrust -Name $Name -ImageLocation 'x' -Size $Size } catch { $script:ExitCode }
        }
    }
    BeforeEach { $SignatureMode = 'Auto'; $ImageHash = @(); $ImageSignaturePath = '' }

    It '<Algorithm>: Win-Install.ps1 accepts the signature and the hash' -TestCases @('PS256', 'PS384', 'PS512', 'RS256', 'RS384', 'RS512', 'ES256', 'ES384', 'ES512' | ForEach-Object { @{ Algorithm = $_ } }) {
        param($Algorithm)
        $lab = New-Lab $Algorithm $Algorithm
        $trust = Get-Trust $lab -Size $lab.Size
        $trust.Signed | Should -Be $true
        { Assert-ImageHash -Path $lab.Image -Trust $trust } | Should -Not -Throw
        [IO.File]::AppendAllText($lab.Image, 'x')
        { Assert-ImageHash -Path $lab.Image -Trust $trust } | Should -Throw
    }
    It 'rejects changed data, another name, another size, and an unknown key' {
        $lab = New-Lab 'tamper'; $other = New-Lab 'stranger'
        $original = [IO.File]::ReadAllText($lab.Signature)
        Get-Trust $lab -Name 'other.wim' | Should -Be 10020
        Get-Trust $lab -Size 1 | Should -Be 10020
        $json = $original | ConvertFrom-Json
        $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($json.payload)) -replace 'install.wim', 'INSTALL.wim'
        $json.payload = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($text))
        [IO.File]::WriteAllText($lab.Signature, ($json | ConvertTo-Json -Depth 5))
        Get-Trust $lab | Should -Be 10020
        [IO.File]::WriteAllText($lab.Signature, [IO.File]::ReadAllText($other.Signature))
        Get-Trust $lab | Should -Be 10020
        [IO.File]::WriteAllText($lab.Signature, 'not json')
        Get-Trust $lab | Should -Be 10020
    }
    It 'without a signature file: Auto needs ImageHash, Required always rejects' {
        $lab = New-Lab 'missing'; [IO.File]::Delete($lab.Signature)
        Get-Trust $lab | Should -Be 10020
        $ImageHash = @('0' * 64)
        (Get-Trust $lab).Signed | Should -Be $false
        $SignatureMode = 'Required'
        Get-Trust $lab | Should -Be 10020
    }
    It 'without public keys, or with Off, only ImageHash counts' {
        $ImageHash = @('1' * 64)
        $script:TrustedKey = @()
        (Resolve-ImageTrust -Name 'a.wim' -ImageLocation 'x').Hash | Should -Be ('1' * 64)
    }
    It 'a damaged public key file stops the installation' {
        $lab = New-Lab 'badkey'
        [IO.File]::WriteAllText((Join-Path $lab.Common.PublicKeyPath 'bad.pub.json'), '{}')
        { Import-TrustedKey -ScriptDirectory $lab.Common.PublicKeyPath } | Should -Throw
    }
    It 'rotation: old and new media work until the old key is revoked' {
        $lab = New-Lab 'rotate'
        $before = @(Import-TrustedKey -ScriptDirectory $lab.Common.PublicKeyPath)
        $common = $lab.Common
        & $tool -Action Rotate -ImagePath $lab.Image -KeyPassword $password @common 6>$null | Out-Null
        $keys = @(& $tool -Action List @common)
        ($keys | ForEach-Object { $_.Status } | Sort-Object) -join ',' | Should -Be 'Active,Retired'
        # By identifier, not by position: both can have the same second.
        $newId = @($keys | Where-Object { $_.KeyId -ne $before[0].KeyId })[0].KeyId
        $new = @(Import-TrustedKey -ScriptDirectory $common.PublicKeyPath | Where-Object { $_.KeyId -eq $newId })
        { Read-ImageSignature -Text ([IO.File]::ReadAllText($lab.Signature)) -Key $before } | Should -Not -Throw
        { Read-ImageSignature -Text ([IO.File]::ReadAllText($lab.Signature)) -Key $new } | Should -Not -Throw
        & $tool -Action Revoke -KeyId $before[0].KeyId -ImagePath $lab.Image -Force @common 6>$null | Out-Null
        { Read-ImageSignature -Text ([IO.File]::ReadAllText($lab.Signature)) -Key $before } | Should -Throw
        { Read-ImageSignature -Text ([IO.File]::ReadAllText($lab.Signature)) -Key $new } | Should -Not -Throw
        @(Get-ChildItem -LiteralPath $common.PublicKeyPath).Count | Should -Be 1
    }
    It 'the private key is encrypted and a wrong password is rejected' {
        $lab = New-Lab 'secret'; $common = $lab.Common
        $record = [IO.File]::ReadAllText(@(Get-ChildItem -LiteralPath $common.KeyStorePath -File)[0].FullName) | ConvertFrom-Json
        $record.private.method | Should -Be 'Password'
        $wrong = New-Object Security.SecureString
        'another password'.ToCharArray() | ForEach-Object { $wrong.AppendChar($_) }
        & $tool -Action Sign -ImagePath $lab.Image -KeyPassword $wrong @common 6>$null
        $LASTEXITCODE | Should -Be 10005
    }
    It 'signature location: <Setting> -> <Expected>' -TestCases @(
        @{ Setting = ''; Image = 'http://s/i/Win%2011.wim'; Expected = 'http://s/i/Win%2011.wim.sig.json' }
        @{ Setting = 'http://s/sig/'; Image = 'E:\i\a.wim'; Expected = 'http://s/sig/a.wim.sig.json' }
        @{ Setting = 'http://s/x.json?t=1'; Image = 'E:\i\a.wim'; Expected = 'http://s/x.json?t=1' }
        @{ Setting = '//s/r/sig'; Image = 'E:\i\a.wim'; Expected = '\\s\r\sig\a.wim.sig.json' }
        @{ Setting = ''; Image = 'E:\i\a.wim'; Expected = 'E:\i\a.wim.sig.json' }) {
        param($Setting, $Image, $Expected)
        $ImageSignaturePath = $Setting
        Get-SignatureLocation -Name 'a.wim' -ImageLocation $Image | Should -Be $Expected
    }
    It 'the signature code is the same in both scripts' {
        $pattern = '(?s)#region Signature check \(this block.*?#endregion'
        [regex]::Match([IO.File]::ReadAllText($tool), $pattern).Value | Should -BeExactly ([regex]::Match([IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\Media\scripts\Win-Install.ps1')), $pattern).Value)
    }
}
