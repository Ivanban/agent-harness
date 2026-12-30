# Minimal zero-dependency Windows PowerShell bootstrapper for compiled Swift harness binaries.
# Usage: bin/harness-exec.ps1 <tool> [args...]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$Tool,
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ToolArgs
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$HarnessDir = Split-Path -Parent $ScriptDir
$env:HARNESS_DIR = $HarnessDir
$ExeName = "$Tool.exe"

# 1. Explicit override directory.
if ($env:HARNESS_BIN_DIR) {
    $Override = Join-Path $env:HARNESS_BIN_DIR $ExeName
    if (Test-Path $Override) {
        & $Override @ToolArgs
        exit $LASTEXITCODE
    }
}

$Target = "windows-x86_64"
$CacheRoot = if ($env:HARNESS_CACHE_DIR) {
    $env:HARNESS_CACHE_DIR
} else {
    Join-Path $env:LOCALAPPDATA "agent-harness"
}

function Invoke-BuildFromSource {
    param([string]$CliDir)
    $BuildConfig = if ($env:HARNESS_BUILD_CONFIG) { $env:HARNESS_BUILD_CONFIG } else { "release" }
    $SwiftCmd = Get-Command swift -ErrorAction SilentlyContinue
    if (-not $SwiftCmd) {
        Write-Error "swift toolchain is required to build $Tool from local source ($CliDir)"
        exit 1
    }
    Write-Host "Building $Tool ($BuildConfig) from $CliDir..." -ForegroundColor Cyan
    & swift build --package-path $CliDir -c $BuildConfig --product $Tool
    if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    $BinPath = (& swift build --package-path $CliDir -c $BuildConfig --show-bin-path).Trim()
    $BuiltExe = Join-Path $BinPath $ExeName
    & $BuiltExe @ToolArgs
    exit $LASTEXITCODE
}

# 2. Local source checkout.
$LocalCli = Join-Path $HarnessDir "cli"
if (Test-Path (Join-Path $LocalCli "Package.swift")) {
    Invoke-BuildFromSource -CliDir $LocalCli
}

# 3. Vendored .harness/.vendored.json.
$MetaPath = Join-Path $HarnessDir ".vendored.json"
$Meta = if (Test-Path $MetaPath) { Get-Content $MetaPath -Raw | ConvertFrom-Json } else { $null }

if ($Meta -and $Meta.localSource) {
    $SrcCli = Join-Path $Meta.localSource "cli"
    if (Test-Path (Join-Path $SrcCli "Package.swift")) {
        Invoke-BuildFromSource -CliDir $SrcCli
    }
}

$Version = if ($env:HARNESS_CLI_VERSION) {
    $env:HARNESS_CLI_VERSION
} elseif ($Meta -and $Meta.cliVersion) {
    $Meta.cliVersion
} elseif ($Meta -and $Meta.ref) {
    $Meta.ref
} else {
    ""
}

if (-not $Version) {
    Write-Error "Could not determine harness release version from $MetaPath"
    exit 1
}

$RepoUrl = if ($Meta -and $Meta.repo) { $Meta.repo } else { "https://github.com/Ivanban/agent-harness.git" }
$RepoBase = ($RepoUrl -replace '\.git$', '') -replace '^git@github\.com:', 'https://github.com/'

$CacheDir = Join-Path (Join-Path (Join-Path $CacheRoot $Version) $Target) $Tool
$CachedExe = Join-Path $CacheDir $ExeName

if (-not (Test-Path $CachedExe)) {
    $Archive = "$Tool-$Target.zip"
    $ReleaseBase = "$RepoBase/releases/download/$Version"
    $TmpDir = Join-Path ([System.IO.Path]::GetTempPath()) ("harness-dl-" + [System.Guid]::NewGuid().ToString("N"))
    New-Item -ItemType Directory -Path $TmpDir | Out-Null
    try {
        Write-Host "Downloading $Tool $Version ($Target)..." -ForegroundColor Cyan
        $ArchivePath = Join-Path $TmpDir $Archive
        Invoke-WebRequest -Uri "$ReleaseBase/$Archive" -OutFile $ArchivePath

        try {
            $SumsPath = Join-Path $TmpDir "SHA256SUMS.txt"
            Invoke-WebRequest -Uri "$ReleaseBase/SHA256SUMS.txt" -OutFile $SumsPath
            $Expected = $null
            foreach ($Line in Get-Content $SumsPath) {
                $Parts = $Line -split '\s+'
                if ($Parts.Length -ge 2 -and ($Parts[1] -eq $Archive -or $Parts[1] -eq "*$Archive")) {
                    $Expected = $Parts[0].ToLowerInvariant()
                    break
                }
            }
            if ($Expected) {
                $Actual = (Get-FileHash -Path $ArchivePath -Algorithm SHA256).Hash.ToLowerInvariant()
                if ($Actual -ne $Expected) {
                    throw "SHA-256 mismatch for $Archive (expected $Expected, got $Actual)"
                }
            }
        } catch {
            if ($_.Exception.Message -like "SHA-256 mismatch*") { throw }
        }

        New-Item -ItemType Directory -Force -Path $CacheDir | Out-Null
        Expand-Archive -Path $ArchivePath -DestinationPath $CacheDir -Force
    } finally {
        Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue
    }
}

& $CachedExe @ToolArgs
exit $LASTEXITCODE
