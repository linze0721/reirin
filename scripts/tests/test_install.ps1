#Requires -Version 5.1
# Run on Windows: powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts/tests/test_install.ps1
# Network cmdlets are the only mocked boundary; hashing, ZIP extraction, PE
# validation, file replacement, and installer parameter/default binding are real.
# Successful cases temporarily change user/process PATH and restore both below.
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'These installer behavior tests require native Windows PowerShell.'
}

$installer = (Resolve-Path (Join-Path $PSScriptRoot '..\install.ps1')).Path
$testRoot = Join-Path ([IO.Path]::GetTempPath()) ('reirin-windows-installer-test-' + [Guid]::NewGuid().ToString('N'))
$savedEnvironment = @{}
foreach ($name in @('LOCALAPPDATA', 'PROCESSOR_ARCHITECTURE', 'PROCESSOR_ARCHITEW6432', 'REIRIN_GITEA_TOKEN', 'Path')) {
    $savedEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
}
$savedUserPath = [Environment]::GetEnvironmentVariable('Path', 'User')

function Assert-Equal {
    param($Expected, $Actual, [string]$Message)
    if ($Expected -cne $Actual) {
        throw "Assertion failed: $Message"
    }
}

function Assert-Bytes {
    param([byte[]]$Expected, [string]$Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Expected installed file: $Path"
    }
    Assert-Equal ([Convert]::ToBase64String($Expected)) ([Convert]::ToBase64String([IO.File]::ReadAllBytes($Path))) 'Installed bytes differ from the checksum-verified archive.'
}

function Assert-Fails {
    param([scriptblock]$Action, [string]$Pattern)
    $failure = $null
    try {
        & $Action
    } catch {
        $failure = $_
    }
    if ($null -eq $failure -or $failure.Exception.Message -notmatch $Pattern) {
        throw "Expected failure matching: $Pattern"
    }
}

function New-ExecutableFixture {
    param([byte]$Identity)
    # Synthetic PE headers test installation, never execution of a fake binary.
    $data = New-Object byte[] 128
    $data[0] = 0x4D
    $data[1] = 0x5A
    $data[60] = 64
    $data[64] = 0x50
    $data[65] = 0x45
    $data[68] = 0x64
    $data[69] = 0x86
    $data[100] = $Identity
    return ,$data
}

function New-ReleaseFixture {
    param([string]$BaseUrl = 'https://git.jsnu.cc', [string]$Repo = 'somnus/reirin-releases')
    $script:ExpectedReleaseUrl = "$BaseUrl/api/v1/repos/$Repo/releases/tags/nightly"
    $script:ArchiveName = 'reirin-nightly-x86_64-windows-gnu.zip'
    $script:ArchiveUrl = "$BaseUrl/download/$script:ArchiveName"
    $script:ChecksumUrl = "$BaseUrl/download/SHA256SUMS"
    $script:Release = [pscustomobject]@{
        tag_name = 'nightly'
        assets = @(
            [pscustomobject]@{ name = $script:ArchiveName; browser_download_url = $script:ArchiveUrl },
            [pscustomobject]@{ name = 'SHA256SUMS'; browser_download_url = $script:ChecksumUrl }
        )
    }
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $hash = [BitConverter]::ToString($sha.ComputeHash($script:ArchiveBytes)).Replace('-', '').ToLowerInvariant()
    } finally {
        $sha.Dispose()
    }
    $script:Responses = @{
        $script:ArchiveUrl = $script:ArchiveBytes
        $script:ChecksumUrl = [Text.Encoding]::UTF8.GetBytes("$hash  $script:ArchiveName`n")
    }
}

function Register-NetworkRequest {
    param([string]$Kind, [string]$Uri, [hashtable]$Headers, [bool]$HasRedirectLimit, [int]$MaximumRedirection, [bool]$UseBasicParsing)
    if (-not $HasRedirectLimit -or $MaximumRedirection -ne 0) {
        throw 'Installer must explicitly prohibit HTTP redirects.'
    }
    if (-not $UseBasicParsing) {
        throw 'Installer must avoid Internet Explorer-dependent parsing.'
    }
    if ($null -eq $script:ExpectedAuthorization) {
        if ($Headers.ContainsKey('Authorization')) {
            throw 'Anonymous installation must not send any Authorization header.'
        }
    } else {
        Assert-Equal $script:ExpectedAuthorization $Headers['Authorization'] 'Private repository token was omitted or changed.'
    }
    $script:Requests.Add([pscustomobject]@{ Kind = $Kind; Uri = $Uri; Headers = @{} + $Headers })
}

function Invoke-RestMethod {
    [CmdletBinding()]
    param([string]$Uri, [hashtable]$Headers, [switch]$UseBasicParsing, [int]$MaximumRedirection)
    Register-NetworkRequest 'release' $Uri $Headers ($PSBoundParameters.ContainsKey('MaximumRedirection')) $MaximumRedirection $UseBasicParsing.IsPresent
    Assert-Equal $script:ExpectedReleaseUrl $Uri 'Wrong release repository, channel, or origin.'
    return $script:Release
}

function Invoke-WebRequest {
    [CmdletBinding()]
    param([string]$Uri, [hashtable]$Headers, [switch]$UseBasicParsing, [int]$MaximumRedirection, [string]$OutFile)
    Register-NetworkRequest 'download' $Uri $Headers ($PSBoundParameters.ContainsKey('MaximumRedirection')) $MaximumRedirection $UseBasicParsing.IsPresent
    if (-not $script:Responses.ContainsKey($Uri)) {
        throw 'Installer attempted an unchecked or unexpected download origin.'
    }
    [IO.File]::WriteAllBytes($OutFile, $script:Responses[$Uri])
}

function Invoke-InstallerTest {
    param([string]$Name, [scriptblock]$Body)
    $env:LOCALAPPDATA = Join-Path $testRoot ([Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $env:LOCALAPPDATA | Out-Null
    $env:PROCESSOR_ARCHITECTURE = 'AMD64'
    Remove-Item Env:PROCESSOR_ARCHITEW6432 -ErrorAction SilentlyContinue
    Remove-Item Env:REIRIN_GITEA_TOKEN -ErrorAction SilentlyContinue
    $script:ExpectedAuthorization = $null
    $script:Requests = [Collections.Generic.List[object]]::new()
    New-ReleaseFixture
    try {
        & $Body
        Write-Host "PASS $Name"
    } finally {
        [Environment]::SetEnvironmentVariable('Path', $savedUserPath, 'User')
        [Environment]::SetEnvironmentVariable('Path', $savedEnvironment['Path'], 'Process')
    }
}

try {
    New-Item -ItemType Directory -Path $testRoot | Out-Null
    Add-Type -AssemblyName System.IO.Compression
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $script:MainBytes = New-ExecutableFixture 0x21
    $script:HelperBytes = New-ExecutableFixture 0x2D
    $memory = [IO.MemoryStream]::new()
    try {
        $zip = [IO.Compression.ZipArchive]::new($memory, [IO.Compression.ZipArchiveMode]::Create, $true)
        try {
            foreach ($name in @('reirin.exe', 'reirin-computer.exe')) {
                $entry = $zip.CreateEntry($name)
                $stream = $entry.Open()
                try {
                    $data = if ($name -eq 'reirin.exe') { $script:MainBytes } else { $script:HelperBytes }
                    $stream.Write($data, 0, $data.Length)
                } finally {
                    $stream.Dispose()
                }
            }
        } finally {
            $zip.Dispose()
        }
        $script:ArchiveBytes = $memory.ToArray()
    } finally {
        $memory.Dispose()
    }

    Invoke-InstallerTest 'default public release installs both x86_64 GNU executables anonymously' {
        & $installer
        Assert-Equal 3 $script:Requests.Count 'Expected release, checksum, and archive requests.'
        Assert-Equal 'https://git.jsnu.cc/api/v1/repos/somnus/reirin-releases/releases/tags/nightly' $script:Requests[0].Uri 'Default must be the nightly channel in the public release-only repository.'
        Assert-Equal $script:ChecksumUrl $script:Requests[1].Uri 'Checksum request was not first.'
        Assert-Equal $script:ArchiveUrl $script:Requests[2].Uri 'Installer selected the wrong Windows asset.'
        $destination = Join-Path $env:LOCALAPPDATA 'reirin\bin'
        Assert-Bytes $script:MainBytes (Join-Path $destination 'reirin.exe')
        Assert-Bytes $script:HelperBytes (Join-Path $destination 'reirin-computer.exe')
        Assert-Equal 2 (@(Get-ChildItem -LiteralPath $destination).Count) 'Private stage files must not remain in the install directory.'
        foreach ($scope in @('Process', 'User')) {
            if (([Environment]::GetEnvironmentVariable('Path', $scope) -split ';') -notcontains $destination) {
                throw "Installed destination is absent from $scope PATH."
            }
        }
    }

    Invoke-InstallerTest 'explicit private repository token authenticates only configured-origin requests' {
        New-ReleaseFixture 'https://private.example' 'owner/private-releases'
        $script:ExpectedAuthorization = 'token explicit-read-token'
        & $installer -BaseUrl 'https://private.example' -Repo 'owner/private-releases' -Token 'explicit-read-token'
        Assert-Equal 3 $script:Requests.Count 'Expected all private downloads to use the explicit token.'
        Assert-Bytes $script:MainBytes (Join-Path $env:LOCALAPPDATA 'reirin\bin\reirin.exe')
    }

    Invoke-InstallerTest 'private repository can use environment token' {
        New-ReleaseFixture 'https://git.jsnu.cc' 'owner/private-releases'
        $env:REIRIN_GITEA_TOKEN = 'environment-read-token'
        $script:ExpectedAuthorization = 'token environment-read-token'
        & $installer -Repo 'owner/private-releases'
        Assert-Bytes $script:HelperBytes (Join-Path $env:LOCALAPPDATA 'reirin\bin\reirin-computer.exe')
    }

    Invoke-InstallerTest 'explicit token overrides environment token' {
        $env:REIRIN_GITEA_TOKEN = 'unused-environment-token'
        $script:ExpectedAuthorization = 'token explicit-read-token'
        & $installer -Token 'explicit-read-token'
        Assert-Equal 3 $script:Requests.Count 'Expected explicit authentication on every request.'
    }

    Invoke-InstallerTest 'explicit empty token disables environment authentication' {
        $env:REIRIN_GITEA_TOKEN = 'unused-environment-token'
        & $installer -Token ''
        Assert-Equal 3 $script:Requests.Count 'Anonymous installation should still fetch all public assets.'
    }

    foreach ($wrongTag in @('v1.2.3', 'latest', 'Nightly', 'nightly-previous-123', '')) {
        Invoke-InstallerTest "reject non-nightly release tag '$wrongTag' before downloading assets" {
            $script:Release.tag_name = $wrongTag
            Assert-Fails { & $installer } 'Requested nightly but the release API returned'
            Assert-Equal 1 $script:Requests.Count 'Wrong release tag must fail before downloading checksums or archives.'
            if (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'reirin\bin')) {
                throw 'Release tag rejection unexpectedly modified the installation directory.'
            }
        }
    }

    foreach ($unsafeUrl in @('http://git.jsnu.cc/download/archive.zip', 'https://other.example/archive.zip',
                              'https://git.jsnu.cc:444/archive.zip', 'https://user:password@git.jsnu.cc/archive.zip')) {
        Invoke-InstallerTest "reject unsafe asset origin $unsafeUrl before sending the token" {
            $script:ExpectedAuthorization = 'token explicit-read-token'
            $script:Release.assets[0].browser_download_url = $unsafeUrl
            Assert-Fails { & $installer -Token 'explicit-read-token' } 'Release assets must be HTTPS downloads from the configured Gitea host'
            Assert-Equal 1 $script:Requests.Count 'Unsafe assets must be rejected before any checksum or archive request.'
            if (Test-Path -LiteralPath (Join-Path $env:LOCALAPPDATA 'reirin\bin')) {
                throw 'Origin rejection unexpectedly modified the installation directory.'
            }
        }
    }

    Invoke-InstallerTest 'non-x86_64 host does not download or install an incompatible target' {
        $env:PROCESSOR_ARCHITECTURE = 'ARM64'
        Assert-Fails { & $installer } 'Windows release archives currently support x86_64 only'
        Assert-Equal 0 $script:Requests.Count 'Unsupported architecture must fail before network access.'
    }
} finally {
    [Environment]::SetEnvironmentVariable('Path', $savedUserPath, 'User')
    foreach ($name in $savedEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($name, $savedEnvironment[$name], 'Process')
    }
    Remove-Item -LiteralPath $testRoot -Recurse -Force -ErrorAction SilentlyContinue
}
