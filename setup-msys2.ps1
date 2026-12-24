param(
    [string]$MsysRoot = "D:\msys64",
    [switch]$Update   = $false,   # full 'pacman -Syuu' of an existing install
    [switch]$Help     = $false
)

if ($Help) {
    Write-Host @"
=================================================================================
 MSYS2 setup for gcc.ps1
=================================================================================

Makes sure MSYS2 is installed at -MsysRoot with every package gcc.ps1 needs.
gcc.ps1 runs it by itself, so on a new computer nothing has to be done by hand.

  - MSYS2 missing: download the official base archive (GitHub release
    'nightly-x86_64', the one the MSYS2 CI docs use), check its SHA-256
    against the digest GitHub publishes for it, extract it, run the first
    start, and update it ('pacman -Syuu' twice: core first, then the rest).
  - MSYS2 present: only install the packages that are missing (a few seconds).
  - -Update: also run a full 'pacman -Syuu' on an existing install. This
    changes the host compiler that builds GCC, so it never happens by itself.

No admin rights needed. Nothing outside -MsysRoot is changed.

Usage:
  .\setup-msys2.ps1 [-MsysRoot <path>] [-Update] [-Help]
=================================================================================
"@
    return
}

$ErrorActionPreference = "Stop"

# Every package gcc.ps1 uses. Keep this the only list.
#   termcap: GDB's configure needs a term library. xxhash: GDB uses it if found.
$Packages = @(
    'mingw-w64-ucrt-x86_64-gcc', 'mingw-w64-ucrt-x86_64-binutils',
    'mingw-w64-ucrt-x86_64-gmp', 'mingw-w64-ucrt-x86_64-mpfr',
    'mingw-w64-ucrt-x86_64-mpc', 'mingw-w64-ucrt-x86_64-isl',
    'mingw-w64-ucrt-x86_64-zstd', 'mingw-w64-ucrt-x86_64-zlib',
    'mingw-w64-ucrt-x86_64-libiconv', 'mingw-w64-ucrt-x86_64-dlfcn',
    'mingw-w64-ucrt-x86_64-rust', 'mingw-w64-ucrt-x86_64-termcap',
    'mingw-w64-ucrt-x86_64-xxhash', 'mingw-w64-ucrt-x86_64-ccache',
    'git', 'make', 'texinfo', 'diffutils', 'bison', 'flex', 'patch', 'tar'
)

$ReleaseApi = "https://api.github.com/repos/msys2/msys2-installer/releases/tags/nightly-x86_64"
$AssetName  = "msys2-base-x86_64-latest.sfx.exe"

# Network steps are retried: one dropped connection must not end the setup.
function Invoke-WithRetry([string]$What, [scriptblock]$Command) {
    for ($try = 1; ; $try++) {
        try { return (& $Command) }
        catch {
            if ($try -ge 3) { throw "$What failed $try times: $_" }
            Write-Warning "$What failed (try $try of 3), retrying in 30 s: $_"
            Start-Sleep -Seconds 30
        }
    }
}

# Run a command in the MSYS2 login shell (UCRT64 environment). Its output goes
# to the screen; the function returns only the exit code.
function Invoke-Msys([string]$Command, [switch]$AllowFailure) {
    $bash = Join-Path $MsysRoot "usr\bin\bash.exe"
    $saved = $env:MSYSTEM, $env:CHERE_INVOKING
    $env:MSYSTEM = 'UCRT64'; $env:CHERE_INVOKING = 'yes'
    try { & $bash -lc ($Command -replace "`r`n", "`n") | Out-Host; $rc = $LASTEXITCODE }
    finally { $env:MSYSTEM, $env:CHERE_INVOKING = $saved }
    if ($rc -and -not $AllowFailure) { throw "MSYS2 command failed (exit $rc): $Command" }
    return $rc
}

# Download the base archive and prove it is the file GitHub published.
function Get-VerifiedArchive([string]$Dir) {
    $release = Invoke-WithRetry "Reading the MSYS2 release" {
        Invoke-RestMethod -Uri $ReleaseApi -Headers @{ 'User-Agent' = 'setup-msys2.ps1' }
    }
    $asset = $release.assets | Where-Object name -eq $AssetName | Select-Object -First 1
    if (-not $asset) { throw "$AssetName not found in the MSYS2 release $ReleaseApi" }
    if ($asset.digest -notmatch '^sha256:([0-9a-fA-F]{64})$') {
        throw "GitHub published no SHA-256 digest for $AssetName; not installing an unverified file."
    }
    $expected = $Matches[1]

    $file = Join-Path $Dir $AssetName
    Write-Host "Downloading $($asset.browser_download_url) ($([Math]::Round($asset.size / 1MB)) MB)..." -ForegroundColor Cyan
    Invoke-WithRetry "Downloading $AssetName" {
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $file -UseBasicParsing
    } | Out-Null

    $actual = (Get-FileHash $file -Algorithm SHA256).Hash
    if ($actual -ne $expected) {
        Remove-Item $file -Force
        throw "SHA-256 mismatch for $AssetName (expected $expected, got $actual). The file was deleted."
    }
    Write-Host "  SHA-256 OK: $actual" -ForegroundColor Green
    return $file
}

function Install-Msys2 {
    $parent = Split-Path -Parent ([System.IO.Path]::GetFullPath($MsysRoot))
    New-Item -ItemType Directory -Force -Path $parent | Out-Null
    # Work folder on the same drive, so the final move is a rename.
    $work = Join-Path $parent ".msys2-setup"
    if (Test-Path $work) { Remove-Item $work -Recurse -Force }
    New-Item -ItemType Directory -Path $work | Out-Null
    try {
        $sfx = Get-VerifiedArchive $work
        Write-Host "Extracting MSYS2..." -ForegroundColor Cyan
        # A 7-Zip self-extractor: -y = no questions, -o = output folder. It
        # always creates a folder named msys64 in the output folder.
        $p = Start-Process -FilePath $sfx -ArgumentList '-y', "-o$work" -Wait -NoNewWindow -PassThru
        if ($p.ExitCode) { throw "Extracting $AssetName failed (exit $($p.ExitCode))." }
        $extracted = Join-Path $work "msys64"
        if (-not (Test-Path (Join-Path $extracted "usr\bin\bash.exe"))) { throw "The archive did not contain msys64\usr\bin\bash.exe." }
        Move-Item $extracted $MsysRoot
    } finally {
        Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
    }
    Complete-Setup
}

# First start + first update. Also used to finish a setup that stopped half
# way (e.g. a network error during the update): then the next run sees MSYS2
# but no package database yet, and resumes here.
function Complete-Setup {
    Write-Host "First start (creates the home folder and the pacman keyring)..." -ForegroundColor Cyan
    [void](Invoke-Msys ' ')
    Update-Msys2
}

# 'pacman -Syuu' twice, as the MSYS2 docs say: the first run may update only
# the core (pacman, the msys runtime) and stop; the second updates the rest.
function Update-Msys2 {
    Write-Host "Updating MSYS2 (core)..." -ForegroundColor Cyan
    $rc = Invoke-Msys 'pacman --noconfirm -Syuu' -AllowFailure
    if ($rc) { Write-Warning "Core update ended with exit $rc (normal when the runtime itself was updated); running the full update." }
    Write-Host "Updating MSYS2 (all packages)..." -ForegroundColor Cyan
    [void](Invoke-Msys 'pacman --noconfirm -Syuu')
}

function Install-Packages {
    $list = $Packages -join ' '
    [void](Invoke-Msys @"
missing=`$(for p in $list; do pacman -Q "`$p" &>/dev/null || echo "`$p"; done)
if [ -n "`$missing" ]; then
    echo "Installing missing MSYS2 packages:" `$missing
    pacman -S --needed --noconfirm `$missing
else
    echo "All MSYS2 build packages are installed."
fi
"@)
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
if ($MsysRoot -match ' ') { throw "-MsysRoot must not contain spaces (autotools): $MsysRoot" }

$bashExe = Join-Path $MsysRoot "usr\bin\bash.exe"
$syncDb = Join-Path $MsysRoot "var\lib\pacman\sync\msys.db"   # made by the first 'pacman -Sy'
if ((Test-Path $bashExe) -and -not (Test-Path $syncDb)) {
    Write-Host "MSYS2 at $MsysRoot was never updated (setup did not finish); finishing it." -ForegroundColor Cyan
    Complete-Setup
} elseif (Test-Path $bashExe) {
    Write-Host "MSYS2 found at $MsysRoot" -ForegroundColor Cyan
    if ($Update) { Update-Msys2 }
} elseif (Test-Path $MsysRoot) {
    throw "$MsysRoot exists but is not an MSYS2 install (no usr\bin\bash.exe). Move it away or pass another -MsysRoot."
} else {
    Write-Host "MSYS2 not found at $MsysRoot; installing it." -ForegroundColor Cyan
    Install-Msys2
}
Install-Packages
