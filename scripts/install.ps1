#Requires -Version 5.1
# Install nightly reirin and reirin-computer beside each other on Windows x86_64.
[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string]$BaseUrl = 'https://git.jsnu.cc',

    [ValidatePattern('^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')]
    [string]$Repo = 'somnus/reirin-releases',

    [string]$Token,

    [Alias('computer-agent', '-computer-agent')]
    [switch]$ComputerAgent
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

if (-not $PSBoundParameters.ContainsKey('Token')) {
    $Token = $env:REIRIN_GITEA_TOKEN
}
$Token = if ([string]::IsNullOrWhiteSpace($Token)) { '' } else { $Token.Trim() }

$baseUri = $null
if (-not [Uri]::TryCreate($BaseUrl, [UriKind]::Absolute, [ref]$baseUri) -or
    $baseUri.Scheme -ne 'https' -or $baseUri.UserInfo -or $baseUri.Query -or $baseUri.Fragment) {
    throw 'BaseUrl must be an HTTPS Gitea URL without credentials, a query, or a fragment.'
}
$BaseUrl = $baseUri.AbsoluteUri.TrimEnd('/')

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'This installer requires Windows. See HAND.md for source installation on other platforms.'
}

$architecture = $env:PROCESSOR_ARCHITECTURE
if ($env:PROCESSOR_ARCHITEW6432) {
    $architecture = $env:PROCESSOR_ARCHITEW6432
}
if ($architecture -ne 'AMD64') {
    throw "Windows release archives currently support x86_64 only (detected $architecture)."
}
if ([string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    throw 'LOCALAPPDATA is not set; cannot determine the per-user installation directory.'
}

$releaseUrl = "$BaseUrl/api/v1/repos/$Repo/releases/tags/nightly"
$headers = @{}
if ($Token) {
    $headers.Authorization = "token $Token"
}

$installDir = Join-Path $env:LOCALAPPDATA 'reirin\bin'
$installId = [Guid]::NewGuid().ToString('N')
$workDir = Join-Path ([IO.Path]::GetTempPath()) "reirin-install-$installId"
$stagedDir = Join-Path $installDir ".reirin-install-$installId"
$previousSecurityProtocol = [Net.ServicePointManager]::SecurityProtocol

try {
    # Windows PowerShell 5.1 may otherwise default to obsolete TLS versions.
    [Net.ServicePointManager]::SecurityProtocol = $previousSecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Write-Host 'Resolving reirin nightly...'
    $release = Invoke-RestMethod -Uri $releaseUrl -Headers $headers -UseBasicParsing -MaximumRedirection 0
    $tag = [string]$release.tag_name
    if ($tag -cne 'nightly') {
        throw "Requested nightly but the release API returned $tag."
    }

    $product = if ($ComputerAgent) { 'reirin-computer' } else { 'reirin' }
    $archiveName = "$product-$tag-x86_64-windows-gnu.zip"
    $archiveAssets = @($release.assets | Where-Object { $_.name -ceq $archiveName })
    $partPrefix = "$archiveName.part-"
    $partsByNumber = @{}
    foreach ($asset in $release.assets) {
        $partName = [string]$asset.name
        if (-not $partName.StartsWith($partPrefix, [StringComparison]::Ordinal)) {
            continue
        }
        $partSuffix = $partName.Substring($partPrefix.Length)
        if ($partSuffix -cnotmatch '\A[0-9]{3}\z' -or $partSuffix -ceq '000') {
            throw "Release $tag contains malformed archive part $partName; part numbers must be 001 through 999."
        }
        $partNumber = [int]$partSuffix
        if ($partsByNumber.ContainsKey($partNumber)) {
            throw "Release $tag contains duplicate archive part $partName."
        }
        $partsByNumber[$partNumber] = $asset
    }
    $checksumAssets = @($release.assets | Where-Object { $_.name -ceq 'SHA256SUMS' })
    if ($checksumAssets.Count -ne 1) {
        throw "Release $tag must contain exactly one SHA256SUMS asset."
    }
    if ($archiveAssets.Count -gt 1) {
        throw "Release $tag must contain at most one $archiveName asset."
    }
    if ($archiveAssets.Count -eq 1 -and $partsByNumber.Count -gt 0) {
        throw "Release $tag contains both $archiveName and split archive parts."
    }
    if ($archiveAssets.Count -eq 0 -and $partsByNumber.Count -eq 0) {
        throw "Release $tag contains no $archiveName asset or split archive parts."
    }
    $archiveDownloads = @(
        if ($archiveAssets.Count -eq 1) {
            $archiveAssets[0]
        } else {
            for ($partNumber = 1; $partNumber -le $partsByNumber.Count; $partNumber++) {
                if (-not $partsByNumber.ContainsKey($partNumber)) {
                    $missingPart = $partPrefix + $partNumber.ToString('000')
                    throw "Release $tag is missing archive part $missingPart; split parts must be contiguous from 001."
                }
                $partsByNumber[$partNumber]
            }
        }
    )

    # Never send the repository token to another origin or follow an unchecked redirect.
    foreach ($asset in @($archiveDownloads + $checksumAssets)) {
        $assetUri = $null
        if (-not [Uri]::TryCreate($asset.browser_download_url, [UriKind]::Absolute, [ref]$assetUri) -or
            $assetUri.Scheme -ne 'https' -or $assetUri.Authority -ine $baseUri.Authority -or $assetUri.UserInfo) {
            throw 'Release assets must be HTTPS downloads from the configured Gitea host.'
        }
    }

    New-Item -ItemType Directory -Path $workDir | Out-Null
    $archivePath = Join-Path $workDir $archiveName
    $checksumPath = Join-Path $workDir 'SHA256SUMS'
    Write-Host "Downloading $archiveName..."
    Invoke-WebRequest -Uri $checksumAssets[0].browser_download_url -Headers $headers -UseBasicParsing -MaximumRedirection 0 -OutFile $checksumPath
    if ($archiveAssets.Count -eq 1) {
        Invoke-WebRequest -Uri $archiveDownloads[0].browser_download_url -Headers $headers -UseBasicParsing -MaximumRedirection 0 -OutFile $archivePath
    } else {
        $archiveStream = [IO.File]::Create($archivePath)
        try {
            foreach ($asset in $archiveDownloads) {
                $partPath = Join-Path $workDir $asset.name
                Invoke-WebRequest -Uri $asset.browser_download_url -Headers $headers -UseBasicParsing -MaximumRedirection 0 -OutFile $partPath
                $partStream = [IO.File]::OpenRead($partPath)
                try {
                    $partStream.CopyTo($archiveStream)
                } finally {
                    $partStream.Dispose()
                }
                Remove-Item -LiteralPath $partPath
            }
        } finally {
            $archiveStream.Dispose()
        }
    }

    $checksumMatches = @(
        foreach ($line in (Get-Content -LiteralPath $checksumPath -Encoding UTF8)) {
            $entry = [regex]::Match($line, '^([0-9A-Fa-f]{64}) [ *](.+)$')
            if ($entry.Success -and $entry.Groups[2].Value -ceq $archiveName) {
                $entry.Groups[1].Value
            }
        }
    )
    if ($checksumMatches.Count -ne 1) {
        throw "SHA256SUMS must contain exactly one SHA256 checksum for $archiveName."
    }
    $actualHash = (Get-FileHash -LiteralPath $archivePath -Algorithm SHA256).Hash
    if ($actualHash -ine $checksumMatches[0]) {
        throw "SHA256 verification failed for $archiveName. Nothing was installed."
    }

    $extractDir = Join-Path $workDir 'extracted'
    Expand-Archive -LiteralPath $archivePath -DestinationPath $extractDir
    $executables = if ($ComputerAgent) { @('reirin-computer.exe') } else { @('reirin.exe', 'reirin-computer.exe') }
    foreach ($name in $executables) {
        $source = Join-Path $extractDir $name
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
            throw "$archiveName does not contain $name at its root. Nothing was installed."
        }
        $sourceInfo = Get-Item -LiteralPath $source
        if ($sourceInfo.Length -lt 64 -or ($sourceInfo.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
            throw "$archiveName must contain a nonempty regular $name. Nothing was installed."
        }
        $stream = [IO.File]::OpenRead($source)
        try {
            $reader = [IO.BinaryReader]::new($stream)
            if ($reader.ReadUInt16() -ne 0x5A4D) {
                throw "$name is not a Windows executable. Nothing was installed."
            }
            $stream.Position = 60
            $peOffset = $reader.ReadUInt32()
            if ($peOffset -gt $stream.Length - 26) {
                throw "$name has an invalid PE header. Nothing was installed."
            }
            $stream.Position = $peOffset
            if ($reader.ReadUInt32() -ne 0x00004550 -or $reader.ReadUInt16() -ne 0x8664) {
                throw "$name is not a Windows x86_64 executable. Nothing was installed."
            }
        } finally {
            $stream.Dispose()
        }
    }

    New-Item -ItemType Directory -Path $installDir -Force | Out-Null
    New-Item -ItemType Directory -Path $stagedDir | Out-Null
    foreach ($name in $executables) {
        Copy-Item -LiteralPath (Join-Path $extractDir $name) -Destination (Join-Path $stagedDir $name)
    }
    # Validate and stage every selected executable before replacing installed files.
    foreach ($name in $executables) {
        $stagedExe = Join-Path $stagedDir $name
        $installedExe = Join-Path $installDir $name
        if (Test-Path -LiteralPath $installedExe -PathType Leaf) {
            [IO.File]::Replace($stagedExe, $installedExe, $null)
        } else {
            [IO.File]::Move($stagedExe, $installedExe)
        }
    }

    foreach ($scope in @('User', 'Process')) {
        $existingPath = [Environment]::GetEnvironmentVariable('Path', $scope)
        $hasInstallDir = @(
            $existingPath -split ';' | Where-Object {
                [Environment]::ExpandEnvironmentVariables($_.Trim().Trim('"')).TrimEnd('\') -ieq $installDir.TrimEnd('\')
            }
        ).Count -gt 0
        if (-not $hasInstallDir) {
            $updatedPath = $installDir
            if (-not [string]::IsNullOrEmpty($existingPath)) {
                $updatedPath = "$existingPath;$installDir"
            }
            [Environment]::SetEnvironmentVariable('Path', $updatedPath, $scope)
        }
    }

    if ($ComputerAgent) {
        & (Join-Path $installDir 'reirin-computer.exe') agent install
        if ($LASTEXITCODE -ne 0) {
            throw "reirin-computer was installed, but agent install failed with exit code $LASTEXITCODE."
        }
        Write-Host "Installed reirin-computer $tag to $installDir and registered agent autostart"
    } else {
        Write-Host "Installed reirin and reirin-computer $tag to $installDir"
        Write-Host 'The installation directory is on your user PATH and this PowerShell session PATH.'
        Write-Host 'Restart other terminals to pick up the PATH change, then run reirin.'
    }
} finally {
    [Net.ServicePointManager]::SecurityProtocol = $previousSecurityProtocol
    Remove-Item -LiteralPath $stagedDir -Recurse -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
}
