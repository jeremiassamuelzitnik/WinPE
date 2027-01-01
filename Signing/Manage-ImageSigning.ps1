#Requires -Version 5.1
<#
.SYNOPSIS
    Creates and rotates signing keys, and signs the hash of WIM/ESD images for Win-Install.ps1.

.DESCRIPTION
    Actions:
        New     Creates the first key pair.
        Sign    Calculates the hash of each image and writes its signature file (install.wim.sig.json) next to it.
        Verify  Checks images against the public keys, exactly as Win-Install.ps1 does.
        Rotate  Creates a new key and retires the current one. With -ImagePath, also adds the new signature to the existing
                signature files, without reading the images again. Old and new installation media keep working.
        Revoke  Ends a rotation: deletes the private key, its public key file, and (with -ImagePath) its signatures.
        List    Shows the keys.

    The private key stays in -KeyStorePath, encrypted. NEVER copy it to the installation media.
    The public key (*.pub.json) goes next to Win-Install.ps1. The signature file goes next to the image, or in the
    folder set in ImageSignaturePath. Neither of the two is secret.

    Requirements: Windows PowerShell 5.1 with .NET Framework 4.7.2 or later, or PowerShell 7. No elevation needed.
    Version     : 2.2.1 (2027-01-01)
    Author      : <fill in>

    Exit codes:
        0      Success
        10000  Unhandled error
        10001  Invalid parameters or environment
        10002  Another instance is already running
        10003  Key not found
        10004  There is already an active key
        10005  The private key could not be opened (wrong password, another user, or damaged file)
        10006  No image found, or it is not a WIM/ESD
        10007  Signature missing or not valid
        10008  The image does not match its signature

.EXAMPLE
    .\Manage-ImageSigning.ps1 -Action New -Console
    Creates an RSA-PSS 4096-bit key (PS512) and leaves the public key next to this script.

.EXAMPLE
    .\Manage-ImageSigning.ps1 -Action New -Algorithm ES384 -KeyProtection Dpapi -Console
    Creates an ECDSA P-384 key that only the current Windows user can use, on this computer, without a password.

.EXAMPLE
    .\Manage-ImageSigning.ps1 -Action Sign -ImagePath \\server\share\images -Console
    Signs every .wim and .esd in the folder.

.EXAMPLE
    .\Manage-ImageSigning.ps1 -Action Rotate -ImagePath \\server\share\images -Console
    Creates a new key and adds its signature to the images that were already signed.

.EXAMPLE
    .\Manage-ImageSigning.ps1 -Action Revoke -KeyId 1a2b3c4d -ImagePath \\server\share\images -Console
    Removes the old key once every installation media has the new public key.
#>
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('New', 'Sign', 'Verify', 'Rotate', 'Revoke', 'List')]
    [string]$Action,

    # Images (.wim/.esd) or folders with images. Required for Sign and Verify; optional for Rotate and Revoke.
    [string[]]$ImagePath = @(),

    # File name filter for folders, for example 'win11*.wim'. boot.wim and winre.wim are never included.
    [ValidateNotNullOrEmpty()]
    [string]$ImageFilter = '*',

    # Signing algorithm of a new key. PS = RSA-PSS (recommended), RS = RSA PKCS#1 v1.5, ES = ECDSA (P-256, P-384, P-521).
    # The number is the SHA-2 size. For Rotate, if it is not specified, the one from the current key is kept.
    [ValidateSet('PS256', 'PS384', 'PS512', 'RS256', 'RS384', 'RS512', 'ES256', 'ES384', 'ES512')]
    [string]$Algorithm = 'PS512',

    # Size of a new RSA key. Ignored for ECDSA.
    [ValidateSet(2048, 3072, 4096, 8192)]
    [int]$RsaKeySize = 4096,

    # Hash of the image that is signed.
    [ValidateSet('SHA256', 'SHA384', 'SHA512')]
    [string]$HashAlgorithm = 'SHA512',

    # Key to use, or its first characters. Empty = the active one. Required for Revoke.
    [ValidatePattern('^([0-9a-f]{4,32})?$')]
    [string]$KeyId = '',

    # How a new private key is encrypted. Password: AES-256, portable, asks for a password. Dpapi: tied to this Windows user and computer.
    [ValidateSet('Password', 'Dpapi')]
    [string]$KeyProtection = 'Password',

    # Password of the private key. If it is needed and not specified, the script asks for it.
    [Security.SecureString]$KeyPassword,

    [ValidateRange(8, 128)]
    [int]$MinimumPasswordLength = 12,

    # PBKDF2-SHA256 iterations used to turn the password into a key.
    [ValidateRange(100000, 10000000)]
    [int]$Pbkdf2Iteration = 600000,

    # Folder for the private keys. Empty = Win-Install\Keys in the local application data of the current user.
    [string]$KeyStorePath = '',

    # Folder for the public keys. Empty = the script folder.
    [string]$PublicKeyPath = '',

    # Age, in days, after which signing shows a reminder to rotate the key. 0 = never.
    [ValidateRange(0, 3650)]
    [int]$KeyAgeWarningDays = 365,

    # Folder for the logs. Empty = Logs folder next to the key folder.
    [string]$LogPath = '',

    # Skips the confirmation of Revoke and allows revoking the active key.
    [switch]$Force,

    # Shows progress on the console in addition to the log. Warnings and errors are always shown.
    [switch]$Console
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:ExitCode = 0
$script:LogFile = $null
$script:LogEncoding = New-Object Text.UTF8Encoding($PSVersionTable.PSVersion.Major -lt 6)   # With a byte order mark only in 5.1, as Add-Content does
$script:Password = $KeyPassword
$script:SignatureSuffix = '.sig.json'

#region General functions
function Write-SignLog {
    param(
        [Parameter(Mandatory = $true)] [string]$Message,
        [ValidateSet('INFO', 'OK', 'WARN', 'ERROR', 'DEBUG')] [string]$Level = 'INFO'
    )
    if ($script:LogFile) { [IO.File]::AppendAllText($script:LogFile, ('{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f [DateTime]::Now, $Level, $Message) + [Environment]::NewLine, $script:LogEncoding) }
    if (@('WARN', 'ERROR') -contains $Level -or ($Console -and $Level -ne 'DEBUG')) {
        $color = switch ($Level) { 'OK' { 'Green' } 'WARN' { 'Yellow' } 'ERROR' { 'Red' } default { 'Gray' } }
        Write-Host $Message -ForegroundColor $color
    }
}

function Stop-Signing {
    # Aborts with a defined exit code.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([Parameter(Mandatory = $true)] [int]$Code, [Parameter(Mandatory = $true)] [string]$Message)
    $script:ExitCode = $Code
    throw $Message
}

function Resolve-FullPath {
    param([string]$Path)
    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function Write-TextFile {
    # Writes to a temporary file first, so an interruption never leaves a half-written key or signature.
    param([string]$Path, [string]$Text, [switch]$Private)
    $temporary = '{0}.{1}.tmp' -f $Path, [Guid]::NewGuid().ToString('N').Substring(0, 8)
    try {
        [IO.File]::WriteAllText($temporary, '')
        if ($Private) { Protect-FileAccess -Path $temporary }
        [IO.File]::WriteAllText($temporary, $Text, (New-Object Text.UTF8Encoding($false)))
        if ([IO.File]::Exists($Path)) { [IO.File]::Delete($Path) }
        [IO.File]::Move($temporary, $Path)
    } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

function Test-WindowsHost { [Environment]::OSVersion.Platform -eq 'Win32NT' }

function Protect-FileAccess {
    # Only the current user, SYSTEM, and Administrators. Uses SIDs, so it does not depend on the display language.
    param([string]$Path)
    if (-not (Test-WindowsHost)) { return }
    $acl = New-Object Security.AccessControl.FileSecurity
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($sid in [Security.Principal.WindowsIdentity]::GetCurrent().User.Value, 'S-1-5-18', 'S-1-5-32-544') {
        $acl.AddAccessRule((New-Object Security.AccessControl.FileSystemAccessRule((New-Object Security.Principal.SecurityIdentifier($sid)), 'FullControl', 'Allow')))
    }
    Set-Acl -LiteralPath $Path -AclObject $acl -WhatIf:$false -Confirm:$false
}
#endregion

#region Signature check (this block is identical in Win-Install.ps1 and Manage-ImageSigning.ps1)
function Get-SigningAlgorithm {
    # RS = RSA PKCS#1 v1.5, PS = RSA-PSS, ES = ECDSA (P-256, P-384, P-521). The number is the SHA-2 size.
    param([string]$Name)
    if ($Name -cnotmatch '^(RS|PS|ES)(256|384|512)$') { throw "Algorithm not supported: $Name" }
    $family = $Matches[1]; $size = [int]$Matches[2]
    New-Object psobject -Property @{
        Family  = $(if ($family -eq 'ES') { 'ECDSA' } else { 'RSA' })
        Hash    = New-Object Security.Cryptography.HashAlgorithmName("SHA$size")
        Padding = $(if ($family -eq 'PS') { [Security.Cryptography.RSASignaturePadding]::Pss } else { [Security.Cryptography.RSASignaturePadding]::Pkcs1 })
        Curve   = $(switch ($size) { 256 { 'P-256' } 384 { 'P-384' } 512 { 'P-521' } })
    }
}

function Get-RsaProvider {
    # In PowerShell 5.1 the default RSA class supports neither PSS nor every SHA-2 size: RSACng does.
    if ($PSVersionTable.PSVersion.Major -lt 6) { New-Object Security.Cryptography.RSACng } else { [Security.Cryptography.RSA]::Create() }
}

function Get-EcCurve {
    param([string]$Name)
    switch ($Name) {
        'P-256' { [Security.Cryptography.ECCurve+NamedCurves]::nistP256 }
        'P-384' { [Security.Cryptography.ECCurve+NamedCurves]::nistP384 }
        'P-521' { [Security.Cryptography.ECCurve+NamedCurves]::nistP521 }
        default { throw "Curve not supported: $Name" }
    }
}

function Get-SigningKeyId {
    # Computed from the key itself, so a wrong label in a file cannot be trusted by mistake.
    param([string]$Algorithm, [byte[]]$First, [byte[]]$Second)
    $text = '{0}|{1}|{2}' -f $Algorithm, [Convert]::ToBase64String($First), [Convert]::ToBase64String($Second)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))) -replace '-', '').Substring(0, 32).ToLowerInvariant() } finally { $sha.Dispose() }
}

function ConvertFrom-PublicKeyText {
    # Loads a public key file (*.pub.json). The algorithm comes from the key, never from the signature file.
    param([string]$Text)
    $json = $Text | ConvertFrom-Json
    if ([string]$json.type -cne 'win-install-public-key' -or [int]$json.version -ne 1) { throw 'it is not a public key file' }
    $algorithm = [string]$json.algorithm
    $info = Get-SigningAlgorithm -Name $algorithm
    if ($info.Family -eq 'RSA') {
        $first = [Convert]::FromBase64String([string]$json.n); $second = [Convert]::FromBase64String([string]$json.e)
        if ($first.Length -lt 256) { throw 'RSA keys must have at least 2048 bits' }
        $parameters = New-Object Security.Cryptography.RSAParameters
        $parameters.Modulus = $first; $parameters.Exponent = $second
        $provider = Get-RsaProvider
    } else {
        $first = [Convert]::FromBase64String([string]$json.x); $second = [Convert]::FromBase64String([string]$json.y)
        $point = New-Object Security.Cryptography.ECPoint
        $point.X = $first; $point.Y = $second
        $parameters = New-Object Security.Cryptography.ECParameters
        $parameters.Curve = Get-EcCurve -Name $info.Curve
        $parameters.Q = $point
        $provider = [Security.Cryptography.ECDsa]::Create()
    }
    $provider.ImportParameters($parameters)
    New-Object psobject -Property @{ KeyId = (Get-SigningKeyId -Algorithm $algorithm -First $first -Second $second); Algorithm = $algorithm; Provider = $provider }
}

function Test-SignedByte {
    param([psobject]$Key, [byte[]]$Data, [byte[]]$Signature)
    $info = Get-SigningAlgorithm -Name $Key.Algorithm
    if ($info.Family -eq 'RSA') { $Key.Provider.VerifyData($Data, $Signature, $info.Hash, $info.Padding) }
    else { $Key.Provider.VerifyData($Data, $Signature, $info.Hash) }
}

function Read-ImageSignature {
    # Returns the signed data (File, Size, HashAlgorithm, Hash, KeyId) only if one of the trusted keys signed it. Otherwise, it throws.
    param([string]$Text, [AllowEmptyCollection()] [object[]]$Key)
    try {
        $json = $Text | ConvertFrom-Json
        if ([string]$json.type -cne 'win-install-image-signature' -or [int]$json.version -ne 1) { throw 'unexpected type' }
        $payload = [Convert]::FromBase64String([string]$json.payload)
        $signatures = @($json.signatures | ForEach-Object { New-Object psobject -Property @{ KeyId = [string]$_.keyId; Value = [Convert]::FromBase64String([string]$_.signature) } })
    } catch { throw 'the signature file is not valid' }
    $signer = $null
    foreach ($signature in $signatures) {
        foreach ($candidate in @($Key | Where-Object { $_.KeyId -ceq $signature.KeyId })) {
            if (-not (Test-SignedByte -Key $candidate -Data $payload -Signature $signature.Value)) { throw "the signature made with key $($candidate.KeyId) is not valid" }
            if (-not $signer) { $signer = $candidate }
        }
    }
    if (-not $signer) {
        $ids = @($signatures | ForEach-Object { $_.KeyId -replace '[^0-9a-f]', '' }) -join ', '
        throw "it was not signed with any trusted key (signed with: $ids)"
    }
    # From here on the contents are trusted.
    $data = [Text.Encoding]::UTF8.GetString($payload) | ConvertFrom-Json
    if ([string]$data.type -cne 'win-install-image') { throw 'the signed data is not about an image' }
    $length = switch -CaseSensitive ([string]$data.hashAlgorithm) { 'SHA256' { 64 } 'SHA384' { 96 } 'SHA512' { 128 } default { throw 'the signed hash algorithm is not allowed' } }
    if ([string]$data.hash -notmatch "^[0-9a-fA-F]{$length}$") { throw 'the signed hash is not valid' }
    New-Object psobject -Property @{
        File = [string]$data.file; Size = [long]$data.size; HashAlgorithm = [string]$data.hashAlgorithm; Hash = [string]$data.hash
        KeyId = $signer.KeyId; Algorithm = $signer.Algorithm; Payload = $payload; Signatures = $signatures
    }
}
#endregion

#region File hash (this block is identical in Win-Install.ps1, New-CustomWinPE.ps1, and Manage-ImageSigning.ps1)
function Get-HashText {
    # The same text as the Hash property of Get-FileHash, but faster with large files: it reads 1 MB at a time, and the next part is read while the
    # previous one is hashed. In Windows PowerShell 5.1 it uses the cryptography of Windows (CNG). Path must be a full path.
    param([Parameter(Mandatory = $true)] [string]$Path, [string]$Algorithm = 'SHA256')
    $size = 1MB
    $type = if ($PSVersionTable.PSVersion.Major -lt 6) { "System.Security.Cryptography.${Algorithm}Cng" -as [type] } else { $null }
    $hasher = if ($type) { [Activator]::CreateInstance($type) } else { [Security.Cryptography.HashAlgorithm]::Create($Algorithm) }   # RIPEMD160 has no CNG class
    if (-not $hasher) { throw "Hash algorithm not available: $Algorithm" }
    $stream = $null
    try {
        $stream = New-Object IO.FileStream($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::Read, 4096, [IO.FileOptions]::SequentialScan)
        $current = New-Object byte[] $size; $next = New-Object byte[] $size
        $count = $stream.Read($current, 0, $size)
        while ($count -gt 0) {
            $reading = $stream.ReadAsync($next, 0, $size)
            [void]$hasher.TransformBlock($current, 0, $count, $null, 0)
            $count = $reading.GetAwaiter().GetResult()
            $current, $next = $next, $current
        }
        [void]$hasher.TransformFinalBlock($current, 0, 0)
        [BitConverter]::ToString($hasher.Hash).Replace('-', '')
    } finally {
        if ($stream) { $stream.Dispose() }
        $hasher.Dispose()
    }
}
#endregion

#region Private keys
function Get-PasswordByte {
    # Asks for the password only when it is needed. A new password is asked for twice.
    param([switch]$New, [string]$Label)
    if (-not $script:Password) {
        $script:Password = Read-Host "Password for private key $Label" -AsSecureString
        if ($New) {
            $again = Read-Host 'Repeat the password' -AsSecureString
            if ((New-Object Net.NetworkCredential('', $again)).Password -cne (New-Object Net.NetworkCredential('', $script:Password)).Password) { Stop-Signing -Code 10001 -Message 'The passwords do not match.' }
        }
    }
    $text = (New-Object Net.NetworkCredential('', $script:Password)).Password
    if ($New -and $text.Length -lt $MinimumPasswordLength) { Stop-Signing -Code 10001 -Message "The password must have at least $MinimumPasswordLength characters." }
    , [Text.Encoding]::UTF8.GetBytes($text)
}

function Get-DerivedKey {
    # 64 bytes: the first 32 encrypt and the last 32 authenticate.
    param([byte[]]$PasswordByte, [byte[]]$Salt, [int]$Iteration)
    $derive = New-Object Security.Cryptography.Rfc2898DeriveBytes($PasswordByte, $Salt, $Iteration, [Security.Cryptography.HashAlgorithmName]::SHA256)
    try { , $derive.GetBytes(64) } finally { $derive.Dispose() }
}

function Get-ProtectionTag {
    param([byte[]]$MacKey, [int]$Iteration, [byte[]]$Salt, [byte[]]$Iv, [byte[]]$Cipher)
    $hmac = New-Object Security.Cryptography.HMACSHA256(, $MacKey)
    try { , $hmac.ComputeHash([byte[]]([Text.Encoding]::UTF8.GetBytes("v1|$Iteration|") + $Salt + $Iv + $Cipher)) } finally { $hmac.Dispose() }
}

function Protect-PrivateKey {
    # Password: PBKDF2-SHA256 + AES-256-CBC + HMAC-SHA256. Dpapi: Windows data protection for the current user.
    param([byte[]]$Data, [string]$Label)
    if ($KeyProtection -eq 'Dpapi') {
        if (-not (Test-WindowsHost)) { Stop-Signing -Code 10001 -Message 'Dpapi is available only on Windows.' }
        $secure = New-Object Security.SecureString
        foreach ($char in [Convert]::ToBase64String($Data).ToCharArray()) { $secure.AppendChar($char) }
        return @{ method = 'Dpapi'; data = (ConvertFrom-SecureString -SecureString $secure) }
    }
    $salt = New-Object byte[] 32
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($salt) } finally { $random.Dispose() }
    $derived = Get-DerivedKey -PasswordByte (Get-PasswordByte -New -Label $Label) -Salt $salt -Iteration $Pbkdf2Iteration
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Key = [byte[]]$derived[0..31]
        $aes.GenerateIV()
        $cipher = $aes.CreateEncryptor().TransformFinalBlock($Data, 0, $Data.Length)
        $tag = Get-ProtectionTag -MacKey ([byte[]]$derived[32..63]) -Iteration $Pbkdf2Iteration -Salt $salt -Iv $aes.IV -Cipher $cipher
        @{ method = 'Password'; iteration = $Pbkdf2Iteration; salt = [Convert]::ToBase64String($salt); iv = [Convert]::ToBase64String($aes.IV); data = [Convert]::ToBase64String($cipher); tag = [Convert]::ToBase64String($tag) }
    } finally { $aes.Dispose() }
}

function Unprotect-PrivateKey {
    param([psobject]$Protected, [string]$Label)
    if ([string]$Protected.method -eq 'Dpapi') {
        try { return , [Convert]::FromBase64String((New-Object Net.NetworkCredential('', (ConvertTo-SecureString -String $Protected.data))).Password) }
        catch { Stop-Signing -Code 10005 -Message "Private key $Label can be opened only by the Windows user and computer that created it." }
    }
    $salt = [Convert]::FromBase64String($Protected.salt); $iv = [Convert]::FromBase64String($Protected.iv); $cipher = [Convert]::FromBase64String($Protected.data)
    $derived = Get-DerivedKey -PasswordByte (Get-PasswordByte -Label $Label) -Salt $salt -Iteration ([int]$Protected.iteration)
    $tag = [Convert]::ToBase64String((Get-ProtectionTag -MacKey ([byte[]]$derived[32..63]) -Iteration ([int]$Protected.iteration) -Salt $salt -Iv $iv -Cipher $cipher))
    if ($tag -cne [string]$Protected.tag) { Stop-Signing -Code 10005 -Message "Wrong password for private key $Label, or damaged file." }
    $aes = [Security.Cryptography.Aes]::Create()
    try {
        $aes.Key = [byte[]]$derived[0..31]; $aes.IV = $iv
        , $aes.CreateDecryptor().TransformFinalBlock($cipher, 0, $cipher.Length)
    } finally { $aes.Dispose() }
}

function New-SigningProvider {
    # Generates a key pair. Returns the fields of the public and private parts, in Base64.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$Name)
    $info = Get-SigningAlgorithm -Name $Name
    if ($info.Family -eq 'RSA') {
        $provider = if ($PSVersionTable.PSVersion.Major -lt 6) { New-Object Security.Cryptography.RSACng($RsaKeySize) } else { [Security.Cryptography.RSA]::Create($RsaKeySize) }
        $public = @{ n = 'Modulus'; e = 'Exponent' }; $private = @{ d = 'D'; p = 'P'; q = 'Q'; dp = 'DP'; dq = 'DQ'; qi = 'InverseQ' }
    } else {
        $provider = [Security.Cryptography.ECDsa]::Create((Get-EcCurve -Name $info.Curve))
        $public = @{}; $private = @{ d = 'D' }
    }
    try {
        $parameters = $provider.ExportParameters($true)
        $result = @{ Public = @{}; Private = @{} }
        foreach ($field in $public.Keys) { $result.Public[$field] = [Convert]::ToBase64String($parameters.($public[$field])) }
        foreach ($field in $private.Keys) { $result.Private[$field] = [Convert]::ToBase64String($parameters.($private[$field])) }
        if ($info.Family -eq 'ECDSA') { $result.Public = @{ x = [Convert]::ToBase64String($parameters.Q.X); y = [Convert]::ToBase64String($parameters.Q.Y) } }
        $result
    } finally { $provider.Dispose() }
}

function New-KeyPair {
    # Creates, encrypts, and saves a key pair. The public key file is written last: it never exists without its private key.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([string]$Name)
    Write-SignLog -Message "Generating a $Name key..."
    $pair = New-SigningProvider -Name $Name
    $fields = if ($pair.Public.ContainsKey('n')) { @('n', 'e') } else { @('x', 'y') }
    $id = Get-SigningKeyId -Algorithm $Name -First ([Convert]::FromBase64String($pair.Public[$fields[0]])) -Second ([Convert]::FromBase64String($pair.Public[$fields[1]]))
    $created = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    $public = [ordered]@{ type = 'win-install-public-key'; version = 1; keyId = $id; algorithm = $Name; created = $created }
    foreach ($field in $fields) { $public[$field] = $pair.Public[$field] }
    $protected = Protect-PrivateKey -Data ([Text.Encoding]::UTF8.GetBytes(($pair.Private | ConvertTo-Json -Compress))) -Label $id.Substring(0, 8)
    $record = [ordered]@{ type = 'win-install-private-key'; version = 1; status = 'Active'; public = $public; private = $protected }
    $file = Join-Path $KeyStorePath "$id.key.json"
    Write-TextFile -Path $file -Text ($record | ConvertTo-Json -Depth 5) -Private
    $publicFile = Join-Path $PublicKeyPath ('Win-Install-{0}.pub.json' -f $id.Substring(0, 8))
    Write-TextFile -Path $publicFile -Text ($public | ConvertTo-Json)
    Write-SignLog -Level OK -Message "Key $id created. Public key: $publicFile"
    Write-SignLog -Level WARN -Message "Back up $file in a safe place. Without it, new images cannot be signed with this key. Never copy it to the installation media."
    Get-StoredKey | Where-Object { $_.KeyId -eq $id }
}

function Get-StoredKey {
    # Keys in the store, newest first.
    $keys = foreach ($file in @(Get-ChildItem -LiteralPath $KeyStorePath -Filter '*.key.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $record = [IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json
            $trusted = ConvertFrom-PublicKeyText -Text ($record.public | ConvertTo-Json)
            # PowerShell 7 already converts the date when it reads the JSON.
            $created = $record.public.created
            if ($created -isnot [datetime]) { $created = [datetime]::Parse($created, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind) }
            $publicFile = Join-Path $PublicKeyPath ('Win-Install-{0}.pub.json' -f $trusted.KeyId.Substring(0, 8))
            New-Object psobject -Property @{
                KeyId = $trusted.KeyId; Algorithm = $trusted.Algorithm; Status = [string]$record.status; Created = $created.ToUniversalTime(); Trusted = $trusted
                File = $file.FullName; Record = $record; PublicKeyFile = $(if (Test-Path -LiteralPath $publicFile) { $publicFile } else { '' })
            }
        } catch { Write-SignLog -Level WARN -Message "$($file.Name) is not a valid key file: $($_.Exception.Message)" }
    }
    @($keys) | Where-Object { $_ } | Sort-Object -Property Created -Descending
}

function Select-StoredKey {
    param([string]$Id)
    $found = @(Get-StoredKey | Where-Object { if ($Id) { $_.KeyId.StartsWith($Id) } else { $_.Status -eq 'Active' } })
    if ($found.Count -eq 0) { Stop-Signing -Code 10003 -Message $(if ($Id) { "There is no key that starts with $Id." } else { 'There is no active key. Create one with -Action New.' }) }
    if ($found.Count -gt 1 -and $Id) { Stop-Signing -Code 10003 -Message "Several keys start with $Id. Write more characters." }
    $found[0]
}

function Set-KeyStatus {
    # Revoked keys lose their private part.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([psobject]$Key, [string]$Status)
    $Key.Record.status = $Status
    if ($Status -eq 'Revoked') { $Key.Record.private = $null }
    Write-TextFile -Path $Key.File -Text ($Key.Record | ConvertTo-Json -Depth 5) -Private
}

function Open-PrivateKey {
    # Loads the private key in memory, ready to sign.
    param([psobject]$Key)
    if (-not $Key.Record.private) { Stop-Signing -Code 10003 -Message "Key $($Key.KeyId) is revoked." }
    $secret = [Text.Encoding]::UTF8.GetString((Unprotect-PrivateKey -Protected $Key.Record.private -Label $Key.KeyId.Substring(0, 8))) | ConvertFrom-Json
    $public = $Key.Record.public
    $info = Get-SigningAlgorithm -Name $Key.Algorithm
    if ($info.Family -eq 'RSA') {
        $parameters = New-Object Security.Cryptography.RSAParameters
        $parameters.Modulus = [Convert]::FromBase64String($public.n); $parameters.Exponent = [Convert]::FromBase64String($public.e)
        $parameters.D = [Convert]::FromBase64String($secret.d); $parameters.P = [Convert]::FromBase64String($secret.p); $parameters.Q = [Convert]::FromBase64String($secret.q)
        $parameters.DP = [Convert]::FromBase64String($secret.dp); $parameters.DQ = [Convert]::FromBase64String($secret.dq); $parameters.InverseQ = [Convert]::FromBase64String($secret.qi)
        $provider = Get-RsaProvider
    } else {
        $point = New-Object Security.Cryptography.ECPoint
        $point.X = [Convert]::FromBase64String($public.x); $point.Y = [Convert]::FromBase64String($public.y)
        $parameters = New-Object Security.Cryptography.ECParameters
        $parameters.Curve = Get-EcCurve -Name $info.Curve; $parameters.Q = $point; $parameters.D = [Convert]::FromBase64String($secret.d)
        $provider = [Security.Cryptography.ECDsa]::Create()
    }
    $provider.ImportParameters($parameters)
    New-Object psobject -Property @{ KeyId = $Key.KeyId; Algorithm = $Key.Algorithm; Provider = $provider; Trusted = $Key.Trusted }
}
#endregion

#region Images and signatures
function Get-ImageFile {
    # Images in the given files and folders.
    param([string[]]$Path)
    foreach ($item in $Path) {
        $full = Resolve-FullPath -Path $item
        if (Test-Path -LiteralPath $full -PathType Container) {
            $files = @(Get-ChildItem -LiteralPath $full -File | Where-Object { $_.Extension -match '^\.(wim|esd)$' -and $_.Name -like $ImageFilter -and @('boot.wim', 'winre.wim') -notcontains $_.Name } | Sort-Object -Property Name)
            if ($files.Count -eq 0) { Stop-Signing -Code 10006 -Message "There are no .wim or .esd files matching '$ImageFilter' in $full." }
            $files
        } elseif (Test-Path -LiteralPath $full -PathType Leaf) { Get-Item -LiteralPath $full }
        else { Stop-Signing -Code 10006 -Message "$full does not exist." }
    }
}

function Test-ImageHeader {
    # WIM and ESD files start with "MSWIM".
    param([string]$Path)
    $stream = [IO.File]::OpenRead($Path)
    try {
        $buffer = New-Object byte[] 5
        $stream.Read($buffer, 0, 5) -eq 5 -and [Text.Encoding]::ASCII.GetString($buffer) -ceq 'MSWIM'
    } finally { $stream.Dispose() }
}

function New-SignatureEntry {
    # Signs the data and checks the result with the public key before trusting it.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([psobject]$Signer, [byte[]]$Data)
    $info = Get-SigningAlgorithm -Name $Signer.Algorithm
    $value = if ($info.Family -eq 'RSA') { $Signer.Provider.SignData($Data, $info.Hash, $info.Padding) } else { $Signer.Provider.SignData($Data, $info.Hash) }
    if (-not (Test-SignedByte -Key $Signer.Trusted -Data $Data -Signature $value)) { Stop-Signing -Code 10007 -Message 'The new signature did not pass its own check.' }
    [ordered]@{ keyId = $Signer.KeyId; signature = [Convert]::ToBase64String($value) }
}

function Save-SignatureFile {
    param([string]$Path, [byte[]]$Payload, [object[]]$Entry)
    $content = [ordered]@{ type = 'win-install-image-signature'; version = 1; payload = [Convert]::ToBase64String($Payload); signatures = @($Entry) }
    Write-TextFile -Path $Path -Text ($content | ConvertTo-Json -Depth 5)
}

function Add-ImageSignature {
    # Calculates the hash of an image and writes its signature file.
    param([IO.FileInfo]$Image, [psobject]$Signer)
    if (-not (Test-ImageHeader -Path $Image.FullName)) { Stop-Signing -Code 10006 -Message "$($Image.FullName) is not a WIM or ESD." }
    Write-SignLog -Message "Calculating the $HashAlgorithm hash of $($Image.Name). This may take several minutes..."
    $hash = Get-HashText -Path $Image.FullName -Algorithm $HashAlgorithm
    $data = [ordered]@{
        type = 'win-install-image'; file = $Image.Name; size = $Image.Length; hashAlgorithm = $HashAlgorithm; hash = $hash
        signed = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    }
    $payload = [Text.Encoding]::UTF8.GetBytes(($data | ConvertTo-Json -Compress))
    $file = $Image.FullName + $script:SignatureSuffix
    Save-SignatureFile -Path $file -Payload $payload -Entry (New-SignatureEntry -Signer $Signer -Data $payload)
    Write-SignLog -Level OK -Message "Signed: $file"
    New-Object psobject -Property @{ Image = $Image.FullName; SignatureFile = $file; KeyId = $Signer.KeyId; HashAlgorithm = $HashAlgorithm; Hash = $hash }
}

function Update-ImageSignature {
    # Adds or removes signatures in an existing file. The signed data does not change, so the image is not read again.
    # The file must already have a valid signature from a known key: otherwise, a forged file would become trusted.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '')]
    param([IO.FileInfo]$Image, [object[]]$TrustedKey, [psobject]$Signer, [string]$RemoveKeyId = '')
    $file = $Image.FullName + $script:SignatureSuffix
    if (-not (Test-Path -LiteralPath $file)) { Write-SignLog -Level WARN -Message "$($Image.Name) is not signed: skipped."; $script:ExitCode = 10007; return }
    try { $current = Read-ImageSignature -Text ([IO.File]::ReadAllText($file)) -Key $TrustedKey }
    catch { Write-SignLog -Level WARN -Message "$($Image.Name) skipped: $($_.Exception.Message)"; $script:ExitCode = 10007; return }
    $entries = @($current.Signatures | Where-Object { $_.KeyId -ne $RemoveKeyId -and (-not $Signer -or $_.KeyId -ne $Signer.KeyId) } |
        ForEach-Object { [ordered]@{ keyId = $_.KeyId; signature = [Convert]::ToBase64String($_.Value) } })
    if ($Signer) { $entries += New-SignatureEntry -Signer $Signer -Data $current.Payload }
    Save-SignatureFile -Path $file -Payload $current.Payload -Entry $entries
    Write-SignLog -Level OK -Message "Updated: $file"
    New-Object psobject -Property @{ Image = $Image.FullName; SignatureFile = $file; Signatures = $entries.Count }
}

function Test-ImageFile {
    # Same checks as Win-Install.ps1: signature, name, size, and hash.
    param([IO.FileInfo]$Image, [object[]]$TrustedKey)
    $result = New-Object psobject -Property @{ Image = $Image.FullName; Valid = $false; KeyId = ''; Detail = '' }
    $file = $Image.FullName + $script:SignatureSuffix
    $code = 10007
    try {
        if (-not (Test-Path -LiteralPath $file)) { throw 'there is no signature file' }
        $signed = Read-ImageSignature -Text ([IO.File]::ReadAllText($file)) -Key $TrustedKey
        $result.KeyId = $signed.KeyId
        if ($signed.File -ne $Image.Name) { throw "the signature belongs to $($signed.File)" }
        $code = 10008
        if ($signed.Size -ne $Image.Length) { throw 'the size does not match' }
        Write-SignLog -Message "Calculating the $($signed.HashAlgorithm) hash of $($Image.Name). This may take several minutes..."
        if ((Get-HashText -Path $Image.FullName -Algorithm $signed.HashAlgorithm) -ne $signed.Hash) { throw 'the hash does not match' }
        $result.Valid = $true; $result.Detail = "$($signed.Algorithm), $($signed.HashAlgorithm)"
        Write-SignLog -Level OK -Message "$($Image.Name): valid signature (key $($signed.KeyId))."
    } catch {
        $script:ExitCode = $code
        $result.Detail = $_.Exception.Message
        Write-SignLog -Level ERROR -Message "$($Image.Name): $($_.Exception.Message)"
    }
    $result
}
#endregion

# When dot-sourced (tests), only the functions are loaded.
if ($MyInvocation.InvocationName -eq '.') { return }

#region Main
$mutex = $null
$ownsMutex = $false

try {
    # --- Paths and preliminary checks ---
    if (-not $KeyStorePath) {
        if (-not $env:LOCALAPPDATA) { Stop-Signing -Code 10001 -Message 'LOCALAPPDATA is not defined. Specify -KeyStorePath.' }
        $KeyStorePath = Join-Path $env:LOCALAPPDATA 'Win-Install\Keys'
    }
    if (-not $PublicKeyPath) { $PublicKeyPath = $PSScriptRoot }
    $KeyStorePath = (Resolve-FullPath -Path $KeyStorePath).TrimEnd('\', '/')
    $PublicKeyPath = (Resolve-FullPath -Path $PublicKeyPath).TrimEnd('\', '/')
    if ($KeyStorePath -eq $PublicKeyPath) { Stop-Signing -Code 10001 -Message 'Private and public keys must be in different folders: the public one is copied to the installation media.' }
    if (-not $LogPath) { $LogPath = Join-Path (Split-Path -Path $KeyStorePath -Parent) 'Logs' }
    New-Item -Path $LogPath -ItemType Directory -Force -WhatIf:$false -Confirm:$false | Out-Null
    $script:LogFile = Join-Path (Resolve-FullPath -Path $LogPath) ('Manage-ImageSigning-{0:yyyyMMdd}.log' -f (Get-Date))
    Write-SignLog -Level DEBUG -Message "Action $Action started. PowerShell $($PSVersionTable.PSVersion)."

    if (@('Sign', 'Verify') -contains $Action -and $ImagePath.Count -eq 0) { Stop-Signing -Code 10001 -Message "-Action $Action requires -ImagePath." }
    if ($Action -eq 'Revoke' -and -not $KeyId) { Stop-Signing -Code 10001 -Message '-Action Revoke requires -KeyId (see -Action List).' }

    $mutex = New-Object Threading.Mutex($false, 'Global\Manage-ImageSigning')
    try { $ownsMutex = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $ownsMutex = $true }
    if (-not $ownsMutex) { Stop-Signing -Code 10002 -Message 'Another instance is already running.' }

    $images = @(if ($ImagePath.Count -gt 0) { Get-ImageFile -Path $ImagePath })
    if (@('New', 'Rotate') -contains $Action) {
        foreach ($folder in $KeyStorePath, $PublicKeyPath) { if ($PSCmdlet.ShouldProcess($folder, 'Create the folder if it does not exist')) { New-Item -Path $folder -ItemType Directory -Force | Out-Null } }
    }

    switch ($Action) {
        'List' { Get-StoredKey | Select-Object -Property KeyId, Algorithm, Status, Created, PublicKeyFile, File }

        'New' {
            if (@(Get-StoredKey | Where-Object { $_.Status -eq 'Active' }).Count -gt 0) { Stop-Signing -Code 10004 -Message 'There is already an active key. Use -Action Rotate to replace it.' }
            if ($PSCmdlet.ShouldProcess($KeyStorePath, "Create a $Algorithm key")) { New-KeyPair -Name $Algorithm | Select-Object -Property KeyId, Algorithm, Status, Created, PublicKeyFile, File }
        }

        'Sign' {
            $key = Select-StoredKey -Id $KeyId
            $age = ([DateTime]::UtcNow - $key.Created).TotalDays
            if ($KeyAgeWarningDays -gt 0 -and $age -gt $KeyAgeWarningDays) { Write-SignLog -Level WARN -Message ('Key {0} is {1:N0} days old. Consider -Action Rotate.' -f $key.KeyId, $age) }
            $signer = $null
            foreach ($image in $images) {
                if (-not $PSCmdlet.ShouldProcess($image.FullName, "Sign with key $($key.KeyId)")) { continue }
                if (-not $signer) { $signer = Open-PrivateKey -Key $key }
                Add-ImageSignature -Image $image -Signer $signer
            }
        }

        'Verify' {
            $trusted = @(foreach ($file in @(Get-ChildItem -LiteralPath $PublicKeyPath -Filter '*.pub.json' -File)) { ConvertFrom-PublicKeyText -Text ([IO.File]::ReadAllText($file.FullName)) })
            if ($trusted.Count -eq 0) { Stop-Signing -Code 10003 -Message "There are no public keys (*.pub.json) in $PublicKeyPath." }
            foreach ($image in $images) { Test-ImageFile -Image $image -TrustedKey $trusted }
        }

        'Rotate' {
            $old = Select-StoredKey -Id ''
            $name = if ($PSBoundParameters.ContainsKey('Algorithm')) { $Algorithm } else { $old.Algorithm }
            if ($PSCmdlet.ShouldProcess($old.KeyId, "Replace with a new $name key and update $($images.Count) signature files")) {
                $trusted = @(Get-StoredKey | Where-Object { $_.Status -ne 'Revoked' } | ForEach-Object { $_.Trusted })
                $new = New-KeyPair -Name $name
                foreach ($key in @(Get-StoredKey | Where-Object { $_.Status -eq 'Active' -and $_.KeyId -ne $new.KeyId })) { Set-KeyStatus -Key $key -Status 'Retired' }
                Write-SignLog -Level OK -Message "Key $($old.KeyId) retired. Its signatures are still valid until it is revoked."
                if ($images.Count -gt 0) {
                    $signer = Open-PrivateKey -Key $new
                    foreach ($image in $images) { [void](Update-ImageSignature -Image $image -TrustedKey $trusted -Signer $signer) }
                }
                Write-SignLog -Level WARN -Message "Next: copy $($new.PublicKeyFile) to every installation media, next to Win-Install.ps1. Then run -Action Revoke -KeyId $($old.KeyId.Substring(0, 8))."
                Get-StoredKey | Select-Object -Property KeyId, Algorithm, Status, Created, PublicKeyFile, File
            }
        }

        'Revoke' {
            $key = Select-StoredKey -Id $KeyId
            if ($key.Status -eq 'Active' -and -not $Force) { Stop-Signing -Code 10004 -Message 'That is the active key. Rotate first, or use -Force.' }
            if ($PSCmdlet.ShouldProcess($key.KeyId, 'Revoke: permanently delete the private key and the public key file') -and
                ($Force -or $PSCmdlet.ShouldContinue("The private key $($key.KeyId) will be permanently deleted, and media that only has its public key will stop accepting images. Continue?", 'Revoke key'))) {
                # Only files that keep another valid signature are changed.
                $others = @(Get-StoredKey | Where-Object { $_.Status -ne 'Revoked' -and $_.KeyId -ne $key.KeyId } | ForEach-Object { $_.Trusted })
                foreach ($image in $images) { [void](Update-ImageSignature -Image $image -TrustedKey $others -RemoveKeyId $key.KeyId) }
                if ($key.PublicKeyFile) { [IO.File]::Delete($key.PublicKeyFile) }
                Set-KeyStatus -Key $key -Status 'Revoked'
                Write-SignLog -Level OK -Message "Key $($key.KeyId) revoked."
                Write-SignLog -Level WARN -Message "Also delete Win-Install-$($key.KeyId.Substring(0, 8)).pub.json from every installation media: until then, that media still trusts the key."
                Get-StoredKey | Select-Object -Property KeyId, Algorithm, Status, Created, PublicKeyFile, File
            }
        }
    }
} catch {
    if ($script:ExitCode -eq 0) { $script:ExitCode = 10000 }
    Write-SignLog -Level ERROR -Message "$($_.Exception.Message) (code $($script:ExitCode))"
    Write-SignLog -Level DEBUG -Message $_.ScriptStackTrace
} finally {
    $script:Password = $null
    if ($ownsMutex) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
}
# "exit" would cut the pipeline, for example in: Manage-ImageSigning.ps1 List | Format-Table
if ($script:ExitCode -ne 0) { exit $script:ExitCode }
$global:LASTEXITCODE = 0
#endregion
