# Copyright 2026 the Efs authors
# SPDX-License-Identifier: Apache-2.0
#
# efs one-line installer for Windows (x64), per-user, no admin required.
#
#   irm https://raw.githubusercontent.com/everestz-ai/efs/master/install.ps1 | iex
#
# Downloads the prebuilt efs.exe from the GitHub Release, verifies its
# SHA-256 against the release checksums.txt, installs it to
# %LOCALAPPDATA%\Programs\Efs, adds that folder to the *user* PATH, and
# smoke-tests the result. Re-running this script upgrades efs.
#
# Environment overrides:
#   EFS_VERSION            Release tag to install, e.g. "v0.1.0"
#                          (default: latest release; leading "v" optional)
#   EFS_INSTALL_DIR        Install folder (default: %LOCALAPPDATA%\Programs\Efs)
#   EFS_DOWNLOAD_BASE_URL  Flat base URL serving <asset> + checksums.txt
#                          (default: GitHub Releases for everestz-ai/efs;
#                          intended for mirrors and local testing)
#   EFS_SKIP_PATH=1        Do not modify PATH (user or current session)

function Invoke-EfsInstall {
    $ErrorActionPreference = 'Stop'
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    } catch {
        # PowerShell 7 handles TLS defaults itself; failure here is harmless.
    }

    $repo = 'everestz-ai/efs'
    $asset = 'efs-windows-x64.exe'

    $arch = $env:PROCESSOR_ARCHITEW6432
    if (-not $arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
    if ($arch -ne 'AMD64') {
        throw "efs provides a Windows x64 build only (detected architecture: '$arch'). " +
              'On macOS/Linux use install.sh; to build from source see the README.'
    }

    $version = $env:EFS_VERSION
    if ($version -and -not $version.StartsWith('v')) { $version = "v$version" }

    if ($env:EFS_DOWNLOAD_BASE_URL) {
        $base = $env:EFS_DOWNLOAD_BASE_URL.TrimEnd('/')
        $assetUrl = "$base/$asset"
        $checksumsUrl = "$base/checksums.txt"
    } elseif ($version) {
        $assetUrl = "https://github.com/$repo/releases/download/$version/$asset"
        $checksumsUrl = "https://github.com/$repo/releases/download/$version/checksums.txt"
    } else {
        $assetUrl = "https://github.com/$repo/releases/latest/download/$asset"
        $checksumsUrl = "https://github.com/$repo/releases/latest/download/checksums.txt"
    }

    $installDir = $env:EFS_INSTALL_DIR
    if (-not $installDir) {
        $installDir = Join-Path $env:LOCALAPPDATA 'Programs\Efs'
    }
    New-Item -ItemType Directory -Force -Path $installDir | Out-Null
    $dest = Join-Path $installDir 'efs.exe'

    $tmp = Join-Path $installDir '.efs-download.tmp'
    $checksumsTmp = Join-Path $installDir '.checksums.tmp'
    try {
        Write-Host "Downloading $asset ..."
        Invoke-WebRequest -Uri $assetUrl -OutFile $tmp -UseBasicParsing
        Invoke-WebRequest -Uri $checksumsUrl -OutFile $checksumsTmp -UseBasicParsing

        $expectedLine = Get-Content $checksumsTmp |
            Where-Object { $_ -match [regex]::Escape($asset) } |
            Select-Object -First 1
        if (-not $expectedLine) {
            throw "checksums.txt contains no entry for $asset; refusing to install."
        }
        $expected = ($expectedLine -split '\s+')[0].ToLowerInvariant()
        $actual = (Get-FileHash -Path $tmp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actual -ne $expected) {
            throw "SHA-256 mismatch for $asset (expected $expected, got $actual); refusing to install."
        }

        Move-Item -Path $tmp -Destination $dest -Force
        $tmp = $null
    } finally {
        if ($tmp -and (Test-Path $tmp)) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }
        if (Test-Path $checksumsTmp) { Remove-Item $checksumsTmp -Force -ErrorAction SilentlyContinue }
    }

    if ($env:EFS_SKIP_PATH -ne '1') {
        $userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
        $dirs = @($userPath -split ';' | Where-Object { $_ })
        if ($dirs -notcontains $installDir) {
            $newUserPath = ($dirs + $installDir) -join ';'
            [Environment]::SetEnvironmentVariable('Path', $newUserPath, 'User')
            Write-Host "Added $installDir to your user PATH."
        }
        if (($env:Path -split ';') -notcontains $installDir) {
            $env:Path = "$env:Path;$installDir"
        }
    }

    # Smoke test: --version proves the binary runs; a temp-database init
    # additionally proves the host SQLite library (3.53.0+) loads.
    $versionOut = & $dest --version
    if ($LASTEXITCODE -ne 0) {
        throw "Installed efs failed its --version smoke test (exit $LASTEXITCODE)."
    }
    $smokeDb = Join-Path $env:TEMP ("efs-smoke-" + [guid]::NewGuid().ToString('N') + '.db')
    try {
        & $dest --db $smokeDb init | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw 'Installed efs could not initialize a workspace. ' +
                  'Efs needs SQLite 3.53.0 or newer from the host (System32 winsqlite3.dll); ' +
                  'see the README / ADR-0005 and update the host library.'
        }
    } finally {
        Get-ChildItem -Path "$smokeDb*" -ErrorAction SilentlyContinue |
            Remove-Item -Force -ErrorAction SilentlyContinue
    }

    Write-Host ''
    Write-Host "efs installed to $dest"
    Write-Host "Version: $versionOut"
    Write-Host 'Open a new terminal, then run: efs --version'
    Write-Host 'Upgrade: re-run this installer. Uninstall: delete the install folder and remove it from your user PATH.'
}

Invoke-EfsInstall
