param(
    [ValidateSet('Binutils', 'Headers', 'CRT', 'Winpthreads', 'GCC', 'GDB', 'TBB', 'Runtime', 'Verify', 'Install', 'All')]
    [string]$Stage            = 'All',
    [switch]$Update           = $false,
    [switch]$Clean            = $false,
    [switch]$Bootstrap        = $false, # Full 3-stage bootstrap (slower) vs fast 1-stage
    [string[]]$Languages      = @('c', 'c++'), # also possible: rust, fortran
    [string]$Prefix           = "C:\gcc",
    [string]$StagePrefix      = "",     # Default: "$Prefix.new" (same drive -> instant swap)
    [string]$SourceDir        = "",     # Optional source directory override (auto-detects ~/src if present)
    [string]$MsysRoot         = "D:\msys64",
    [string]$GccBranch        = "releases/gcc-16",
    [string]$BinutilsBranch   = "binutils-2_44-branch",
    [string]$TbbTag           = "v2023.3.0", # oneTBB release tag (fixed: -Update does not move it)
    [int]$Jobs                = 0,      # 0 = auto-calculate safe jobs based on RAM & CPU
    [int]$SwapWaitMinutes     = 30,     # how long Install waits for programs using $Prefix to exit
    [switch]$Help             = $false
)

if ($Help) {
    Write-Host @"
=================================================================================
 GCC 16 & MinGW-w64 Automated Windows Builder
=================================================================================

The toolchain is never built in place. Every stage installs into a staging
prefix (default C:\gcc.new). 'Verify' checks the staged toolchain and
'Install' swaps it with C:\gcc only if verification passed. Your current
compiler keeps working until the new one is proven good, and no file from an
older build can survive an update.

Usage:
  .\gcc.ps1 [-Stage <Binutils|Headers|CRT|Winpthreads|GCC|GDB|TBB|Runtime|Verify|Install|All>]
            [-Jobs <int>] [-Clean] [-Update] [-Bootstrap] [-Languages <list>]
            [-Prefix <path>] [-StagePrefix <path>] [-GccBranch <branch>] [-TbbTag <tag>] [-Help]

STAGES (-Stage):
  All          Fresh staging prefix, then Binutils -> Headers -> CRT ->
               Winpthreads -> GCC -> GDB -> strip -> Runtime -> TBB -> Verify -> Install [Default]
  Binutils     Build GNU Binutils (as, ld, ar, ranlib, objdump, windres, etc.)
  Headers      Install MinGW-w64 Windows SDK and C runtime headers
  CRT          Build MinGW-w64 C Runtime library (targeting UCRT)
  Winpthreads  Build MinGW winpthreads (POSIX threads for C++11/14/17/20/23/26)
  GCC          Build GNU C & C++ compiler with C++23/26 'import std' support
  GDB          Build GDB
  TBB          Build oneTBB. libstdc++ runs std::execution::par on all cores
               only when its headers exist; such programs then link -ltbb12
               (all other programs do not need it). Also with 'import std':
               patches\gcc\0004 (upstream turns TBB off in bits/std.cc)
  Runtime      Put every DLL the tools need next to each .exe (hardlinks), so
               the toolchain works without being on PATH. Runs after GCC and
               GDB; alone it can fix any prefix: -Stage Runtime -StagePrefix C:\gcc
               Also collects the license texts in share\licenses
  Verify       Check the staged toolchain (single libstdc++, valid
               libstdc++.modules.json, no host files on target paths, DLLs per
               .exe, 'import std' + std::format test with no compiler on PATH,
               std::execution::par on several threads, also with 'import std',
               and find_package(TBB) in a Debug build)
  Install      Verify, then swap the staged prefix into -Prefix

  Single stages work on the existing staging prefix, so a failed run can be
  resumed with e.g. '-Stage GCC' followed by '-Stage Install'.

OPTIONS:
  -Jobs <int>          Parallel jobs. Default (0): based on RAM (~1.5GB/job) and cores.
  -Clean               Delete build directories before building. The compiler cache
                       (build\ccache, at most 10 GB) stays; to build without it:
                       $`env:CCACHE_DISABLE = 1
  -Update              'git pull --rebase' all source repositories before building.
  -Bootstrap           Full 3-stage bootstrap of GCC (thorough but 3x slower).
  -Languages <list>    Languages of GCC [Default: c,c++]. More: rust, fortran, e.g.
                       -Languages "c,c++,rust,fortran". Another list than last time
                       starts the GCC build directory over. Use it with -Stage All:
                       a single stage does not remove a language from the prefix.
  -Prefix <path>       Final installation directory [Default: C:\gcc].
  -StagePrefix <path>  Staging directory [Default: <Prefix>.new]. Keep it on the
                       same drive as -Prefix so the swap is a rename.
  -MsysRoot <path>     MSYS2 root directory [Default: D:\msys64]. If MSYS2 is not
                       there, setup-msys2.ps1 installs it with every build
                       package (new computer: nothing to set up by hand).
                       Update MSYS2 itself with: .\setup-msys2.ps1 -Update
  -GccBranch <branch>  GCC Git branch [Default: releases/gcc-16].
  -TbbTag <tag>        oneTBB release tag [Default: v2023.3.0]. Stays fixed with -Update.
  -Help                Display this command guide.

COMMON COMMANDS:
  .\gcc.ps1                    # full build, verify, install to C:\gcc
  .\gcc.ps1 -Update -Clean     # pull latest sources and rebuild from scratch
  .\gcc.ps1 -Stage GCC         # rebuild only GCC into the staging prefix
  .\gcc.ps1 -Stage Install     # verify + swap a finished staging prefix
=================================================================================
"@
    return
}

$ErrorActionPreference = "Stop"

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $StagePrefix) { $StagePrefix = "$Prefix.new" }
if ($StagePrefix -match ' ' -or $Prefix -match ' ') { throw "Prefix paths must not contain spaces (autotools)." }

# One string for configure, always in the same order. C and C++ are always built.
# (The list comes as one string from 'pwsh -File', as an array inside PowerShell.)
$KnownLanguages = 'c', 'c++', 'rust', 'fortran'
$wanted = @(($Languages -join ',') -split '[,\s]+' | Where-Object { $_ } | ForEach-Object { $_.ToLowerInvariant() })
$unknown = @($wanted | Where-Object { $_ -notin $KnownLanguages })
if ($unknown.Count) { throw "Unknown language: $($unknown -join ', '). Possible: $($KnownLanguages -join ', ')" }
$GccLanguages = @($KnownLanguages | Where-Object { $_ -in 'c', 'c++' -or $_ -in $wanted }) -join ','

# Auto-detect sources in MSYS2 home directory if already downloaded there
if ($SourceDir -and (Test-Path $SourceDir)) {
    $SourceRoot = $SourceDir
} else {
    $MsysHomeSrc = Join-Path $MsysRoot "home\$($env:USERNAME)\src"
    if (Test-Path $MsysHomeSrc) {
        $SourceRoot = $MsysHomeSrc
    } else {
        $SourceRoot = Join-Path $Root "src"
    }
}
$BuildRoot  = Join-Path $Root "build"

# In a git checkout of this repository, src\* are submodules: missing sources
# then come at the pinned commits (known to build), not at the newest ones.
$UseSubmodules = (Test-Path (Join-Path $Root ".gitmodules")) -and
    ([System.IO.Path]::GetFullPath($SourceRoot).TrimEnd('\') -eq [System.IO.Path]::GetFullPath((Join-Path $Root "src")))

# MSYS2 shell launcher. MSYS2 itself is installed (if missing) by
# Ensure-BootstrapTools through setup-msys2.ps1.
$MsysShell = Join-Path $MsysRoot "msys2_shell.cmd"

# ---------------------------------------------------------------------------
# Anti-Freeze: Process Priority & Smart Resource Management
# ---------------------------------------------------------------------------
try {
    [System.Diagnostics.Process]::GetCurrentProcess().PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
    Write-Host "Process priority set to BelowNormal (keeps Windows UI smooth & prevents laptop freeze)" -ForegroundColor Cyan
} catch {}

$TotalRamGB = [Math]::Floor(((Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).TotalVisibleMemorySize / 1MB))
if (-not $TotalRamGB -or $TotalRamGB -le 0) { $TotalRamGB = 16 }
$LogicalCores = [Environment]::ProcessorCount

if ($Jobs -le 0) {
    # Reserve 4GB RAM and 2 cores for Windows OS / background apps
    $RamJobs = [Math]::Max(2, [Math]::Floor(($TotalRamGB - 4) / 1.5))
    $CpuJobs = [Math]::Max(2, $LogicalCores - 2)
    $Jobs    = [Math]::Min($RamJobs, $CpuJobs)
}

Write-Host "Resources: $Jobs parallel jobs (System: $TotalRamGB GB RAM, $LogicalCores logical cores)" -ForegroundColor Cyan
Write-Host "Staging prefix: $StagePrefix  ->  final prefix: $Prefix" -ForegroundColor Cyan

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

function Convert-ToMsysPath([string]$winPath) {
    $full = [System.IO.Path]::GetFullPath($winPath) -replace '\\', '/'
    if ($full -match '^([A-Za-z]):/(.*)') {
        return "/" + $matches[1].ToLower() + "/" + $matches[2]
    }
    return $full
}

function Run-MsysScript([string]$scriptContent, [string]$scriptName) {
    $scriptDir = Join-Path $BuildRoot "scripts"
    New-Item -ItemType Directory -Force -Path $scriptDir | Out-Null
    $scriptFile = Join-Path $scriptDir "$scriptName.sh"

    # ccache: unchanged files are not compiled again, also after -Clean. The
    # target libraries are built by the new compiler itself and are not cached.
    # CC and CXX name it, not its wrapper folder /ucrt64/lib/ccache/bin on PATH:
    # windres starts plain 'gcc', gcc.exe then searches PATH for its own name to
    # find its folder, finds the wrapper script there, and has no cc1.
    $prelude = @"
set -e
if [ -x /ucrt64/bin/ccache.exe ]; then
    export CCACHE_DIR="$($BuildRoot -replace '\\', '/')/ccache" CCACHE_MAXSIZE=10G
    export CC="ccache gcc" CXX="ccache g++"
fi

"@ -replace "`r`n", "`n"

    # Write script with standard Unix LF line endings (UTF-8 without BOM)
    $cleanContent = $prelude + ($scriptContent -replace "`r`n", "`n")
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($scriptFile, $cleanContent, $utf8NoBom)

    if (-not (Test-Path $MsysShell)) {
        throw "MSYS2 not found at $MsysRoot (no msys2_shell.cmd). Run .\setup-msys2.ps1 -MsysRoot $MsysRoot or pass the right -MsysRoot."
    }
    $msysScriptPath = Convert-ToMsysPath $scriptFile
    $cmd = "/bin/bash '$msysScriptPath'"

    Write-Host ""
    Write-Host "> Running MSYS2: $scriptName" -ForegroundColor Yellow

    & $MsysShell -defterm -here -no-start -ucrt64 -c $cmd
    if ($LASTEXITCODE -ne 0) {
        throw "MSYS2 step '$scriptName' failed with exit code $LASTEXITCODE."
    }
}

function Remove-IfExists([string]$path) {
    if (Test-Path $path) {
        Write-Host "Removing $path"
        Remove-Item $path -Recurse -Force
    }
}

# A build directory is configured for one prefix (autotools bakes --prefix into
# the Makefiles). Reuse it only if it was configured for the current staging
# prefix (and the same $options, if any); otherwise start it over. Returns the
# MSYS path of the directory.
function Prepare-BuildDir([string]$name, [string]$options = "") {
    $dir = Join-Path $BuildRoot $name
    $stamp = Join-Path $dir ".prefix"
    $current = if (Test-Path $stamp) { (Get-Content $stamp -Raw).Trim() } else { "" }
    $wantedStamp = if ($options) { "$StagePrefix $options" } else { $StagePrefix }
    if ($Clean -or ((Test-Path $dir) -and $current -ne $wantedStamp)) { Remove-IfExists $dir }
    New-Item -ItemType Directory -Force -Path $dir | Out-Null
    Set-Content -Path $stamp -Value $wantedStamp
    return (Convert-ToMsysPath $dir)
}

function Require-Stage {
    if (-not (Test-Path (Join-Path $StagePrefix "bin"))) {
        throw "Staging prefix $StagePrefix is empty. Run '-Stage All' (or the earlier stages) first."
    }
}

# Fresh staging prefix for a full build: nothing from an older build survives.
function Reset-Stage {
    Remove-IfExists $StagePrefix
    New-Item -ItemType Directory -Force -Path $StagePrefix | Out-Null
}

New-Item -ItemType Directory -Force -Path $SourceRoot | Out-Null
New-Item -ItemType Directory -Force -Path $BuildRoot  | Out-Null

$MsysPrefix = Convert-ToMsysPath $StagePrefix
$MsysSrc    = Convert-ToMsysPath $SourceRoot
$MsysPatches = Convert-ToMsysPath (Join-Path $PSScriptRoot "patches")
$Target     = "x86_64-w64-mingw32"

# ---------------------------------------------------------------------------
# Step 0: MSYS2 and its build packages. setup-msys2.ps1 installs MSYS2 if it
# is missing (new computer) and holds the one list of packages the build needs.
# ---------------------------------------------------------------------------
function Ensure-BootstrapTools {
    Write-Host ""
    Write-Host "================================"
    Write-Host " Checking MSYS2 Environment"
    Write-Host "================================"

    & (Join-Path $Root "setup-msys2.ps1") -MsysRoot $MsysRoot
}

# ---------------------------------------------------------------------------
# Step 1: Download / Update Sources
# ---------------------------------------------------------------------------
function Ensure-Sources {
    Write-Host ""
    Write-Host "================================"
    Write-Host " Source Repositories"
    Write-Host "================================"

    $srcScript = @"
cd "$MsysSrc"

# Network steps are retried: one dropped connection (e.g. curl 56) must not
# end a multi-hour run.
retry() {
    for try in 1 2 3; do
        "`$@" && return 0
        echo "failed (try `$try of 3): `$*"
        if [ `$try -lt 3 ]; then sleep 30; fi
    done
    return 1
}
clone_once() { rm -rf "`$3"; git clone --depth=1 -b "`$1" "`$2" "`$3"; }   # <branch> <url> <dir>
clone() { retry clone_once "`$@"; }

# In a submodule .git is a file, in a clone it is a folder: test with -e.
if [ "$UseSubmodules" = "True" ]; then
    for repo in binutils mingw-w64 gcc oneTBB; do
        if [ ! -e "`$repo/.git" ]; then
            echo "Fetching the pinned commit of `$repo..."
            retry git -C "$(Convert-ToMsysPath $Root)" submodule update --init --depth 1 "src/`$repo"
        fi
    done
fi

# Newest commit of <branch>. A submodule is on no branch: 'git pull' fails there.
update_repo() {
    if git symbolic-ref -q HEAD >/dev/null; then
        retry git pull --rebase
    else
        retry git fetch --depth=1 origin "`$1" && git checkout -q FETCH_HEAD
    fi
}

if [ ! -e "binutils/.git" ]; then
    echo "Cloning Binutils ($BinutilsBranch)..."
    clone "$BinutilsBranch" https://sourceware.org/git/binutils-gdb.git binutils || \
    clone master https://sourceware.org/git/binutils-gdb.git binutils
fi

if [ ! -e "mingw-w64/.git" ]; then
    echo "Cloning MinGW-w64 (master)..."
    clone master https://github.com/mingw-w64/mingw-w64.git mingw-w64
fi

if [ ! -e "gcc/.git" ]; then
    echo "Cloning GCC ($GccBranch)..."
    clone "$GccBranch" https://github.com/gcc-mirror/gcc.git gcc || \
    clone master https://github.com/gcc-mirror/gcc.git gcc
fi

if [ ! -e "oneTBB/.git" ]; then
    echo "Cloning oneTBB ($TbbTag)..."
    clone "$TbbTag" https://github.com/uxlfoundation/oneTBB.git oneTBB
fi

# Use the MSYS2 UCRT64 gmp/mpfr/mpc/isl instead of in-tree copies
rm -rf "$MsysSrc/gcc/gmp"* "$MsysSrc/gcc/mpfr"* "$MsysSrc/gcc/mpc"* "$MsysSrc/gcc/isl"* 2>/dev/null || true

PATCHES="$MsysPatches"

# Local patches live in `$PATCHES/<repo>/*.patch, never as loose edits in the
# checkout: they are taken out before a pull and put back after it.
unapply_patches() {
    for p in "`$PATCHES/`$1"/*.patch; do
        [ -f "`$p" ] || continue
        if git apply -R --check "`$p" 2>/dev/null; then git apply -R "`$p"; fi
    done
}
apply_patches() {
    for p in "`$PATCHES/`$1"/*.patch; do
        [ -f "`$p" ] || continue
        if git apply --check "`$p" 2>/dev/null; then
            git apply "`$p"; echo "  patch applied: `$(basename "`$p")"
        elif git apply -R --check "`$p" 2>/dev/null; then
            echo "  WARNING: `$(basename "`$p") is already in `$1 upstream; delete it from `$PATCHES/`$1"
        else
            echo "ERROR: `$p no longer applies to `$1. Update or delete the patch."; exit 1
        fi
    done
}

# Fingerprint of a checkout: commit, all local changes, our patches. When it is
# the same as after the last run, the files are left alone: taking the patches
# out and in again gives them a new date, and make compiles far too much.
fingerprint() {
    { git rev-parse HEAD; git diff; cat "`$PATCHES/`$1"/*.patch 2>/dev/null || true; echo "$TbbTag"; } | sha256sum | cut -d' ' -f1
}

for repo in binutils mingw-w64 gcc oneTBB; do
    cd "$MsysSrc/`$repo"
    # Sources must keep LF endings whichever git (MSYS2 or Git for Windows,
    # whose system config sets autocrlf=true) touches the checkout.
    git config core.autocrlf false
    git config core.eol lf
    stamp="`$(git rev-parse --git-dir)/local-patches.sha256"
    if [ "$Update" != "True" ] && [ -f "`$stamp" ] && [ "`$(cat "`$stamp")" = "`$(fingerprint "`$repo")" ]; then
        echo "`$repo: `$(git log -1 --format='%h %cd' --date=short) (unchanged, patches present)"
        continue
    fi
    unapply_patches "`$repo"
    if ! git diff --quiet; then
        if git diff --ignore-cr-at-eol --quiet; then
            echo "`$repo: only CRLF line-ending changes in the checkout; restoring LF files"
            git checkout -- .
        else
            echo "ERROR: `$repo has local changes that are not in $MsysPatches/`$repo:"
            git status --short | head -20
            echo "Move them into a .patch file there (git diff > ...) and revert them, or commit them."
            exit 1
        fi
    fi
    if [ "`$repo" = oneTBB ]; then   # a fixed release tag, not a branch
        if [ "`$(git rev-parse HEAD)" != "`$(git rev-parse -q --verify "refs/tags/$TbbTag^{commit}")" ]; then
            retry git fetch --depth=1 origin tag "$TbbTag"
            git checkout -q "$TbbTag"
        fi
    elif [ "$Update" = "True" ]; then
        echo "Updating `$repo..."
        case "`$repo" in gcc) branch="$GccBranch" ;; *) branch=master ;; esac
        update_repo "`$branch" || { echo "ERROR: update failed 3 times in `$repo"; exit 1; }
    fi
    apply_patches "`$repo"
    fingerprint "`$repo" > "`$stamp"
    echo "`$repo: `$(git log -1 --format='%h %cd' --date=short)"
done
"@
    Run-MsysScript $srcScript "fetch-sources"
}

# ---------------------------------------------------------------------------
# Stage: Binutils
# ---------------------------------------------------------------------------
function Run-Binutils {
    $msysDir = Prepare-BuildDir "binutils"

    Write-Host ""
    Write-Host "================================"
    Write-Host " Stage: Binutils"
    Write-Host "================================"

    $binutilsScript = @"
cd "$msysDir"
if [ ! -f "Makefile" ]; then
    "$MsysSrc/binutils/configure" \
        --prefix="$MsysPrefix" \
        --with-sysroot="$MsysPrefix" \
        --target=$Target \
        --host=$Target \
        --disable-multilib \
        --disable-nls \
        --disable-werror \
        --enable-lto \
        --enable-plugins \
        --enable-gold=no \
        --enable-ld=yes \
        --disable-gdb \
        --disable-gdbserver \
        --disable-sim \
        MAKEINFO=true
fi
make -j$Jobs MAKEINFO=true
make install MAKEINFO=true
echo "Binutils installed -> $MsysPrefix"
"@
    Run-MsysScript $binutilsScript "build-binutils"
}

# ---------------------------------------------------------------------------
# Stage: MinGW-w64 Headers
#
# Headers, CRT and winpthreads live in ONE place: <prefix>/x86_64-w64-mingw32.
# GCC is configured with --with-native-system-header-dir pointing there, so no
# mirror copy (the old <prefix>/mingw folder) is needed.
# ---------------------------------------------------------------------------
function Run-Headers {
    $msysDir = Prepare-BuildDir "mingw-headers"

    Write-Host ""
    Write-Host "================================"
    Write-Host " Stage: MinGW-w64 Headers"
    Write-Host "================================"

    $headersScript = @"
cd "$msysDir"
if [ ! -f "Makefile" ]; then
    "$MsysSrc/mingw-w64/mingw-w64-headers/configure" \
        --prefix="$MsysPrefix/$Target" \
        --host=$Target \
        --with-default-msvcrt=ucrt \
        --enable-sdk=all
fi
make install
echo "MinGW-w64 headers installed -> $MsysPrefix/$Target/include"
"@
    Run-MsysScript $headersScript "build-headers"
}

# ---------------------------------------------------------------------------
# PATH of the CRT, Winpthreads and GCC stages: the staged binutils, and always
# the GCC of MSYS2 as compiler. In a build from zero the prefix has no compiler
# yet. When a stage is run again it has one: that would be found first, and link
# its new crt2.o with the older libmingw32.a of MSYS2 (undefined '__xp_a').
# ---------------------------------------------------------------------------
$UseHostCompiler = @"
if [ -e "$MsysPrefix/bin/gcc.exe" ]; then
    export PATH="/ucrt64/bin:$MsysPrefix/bin:`$PATH"
else
    export PATH="$MsysPrefix/bin:`$PATH"
fi
"@

# ---------------------------------------------------------------------------
# Stage: MinGW-w64 CRT
# ---------------------------------------------------------------------------
function Run-CRT {
    $msysDir = Prepare-BuildDir "mingw-crt"

    Write-Host ""
    Write-Host "================================"
    Write-Host " Stage: MinGW-w64 CRT (UCRT)"
    Write-Host "================================"

    $crtScript = @"
$UseHostCompiler
cd "$msysDir"
if [ ! -f "Makefile" ]; then
    "$MsysSrc/mingw-w64/mingw-w64-crt/configure" \
        --prefix="$MsysPrefix/$Target" \
        --host=$Target \
        --with-default-msvcrt=ucrt \
        --enable-lib64 \
        --disable-lib32
fi
make -j$Jobs
make install
echo "MinGW-w64 CRT installed -> $MsysPrefix/$Target/lib"
"@
    Run-MsysScript $crtScript "build-crt"
}

# ---------------------------------------------------------------------------
# Stage: Winpthreads
# ---------------------------------------------------------------------------
function Run-Winpthreads {
    $msysDir = Prepare-BuildDir "winpthreads"

    Write-Host ""
    Write-Host "================================"
    Write-Host " Stage: Winpthreads"
    Write-Host "================================"

    $pthreadsScript = @"
$UseHostCompiler
cd "$msysDir"
if [ ! -f "Makefile" ]; then
    "$MsysSrc/mingw-w64/mingw-w64-libraries/winpthreads/configure" \
        --prefix="$MsysPrefix/$Target" \
        --host=$Target \
        --enable-static \
        --enable-shared
fi
make -j$Jobs
make install
echo "Winpthreads installed -> $MsysPrefix/$Target"
"@
    Run-MsysScript $pthreadsScript "build-winpthreads"
}

# ---------------------------------------------------------------------------
# Stage: GCC
# ---------------------------------------------------------------------------
function Run-GCC {
    $msysDir = Prepare-BuildDir "gcc" "languages=$GccLanguages"

    Write-Host ""
    Write-Host "================================"
    Write-Host " Stage: GCC ($GccLanguages)"
    Write-Host "================================"

    $bootstrapFlag = if ($Bootstrap) { "--enable-bootstrap" } else { "--disable-bootstrap" }

    $gccScript = @"
$UseHostCompiler
export lt_cv_deplibs_check_method='pass_all'
export gcc_cv_have_tls=yes
export glibcxx_cv_atomic_word=yes

cd "$msysDir"
REL_SRC=`$(realpath --relative-to="." "$MsysSrc/gcc")

# Host-side support libraries for the compiler executables (cc1, gccrs, ...).
# libdl (dlfcn-win32) is needed only at RUN time, by the binutils tools (bfd's
# plugin loader): its DLL goes to bin/. Its import library and dlfcn.h must NOT
# go to lib/ and include/: that is also the new compiler's own library path, so
# a libdl there makes libgomp's configure enable PLUGIN_SUPPORT and the build
# then fails on the missing <dlfcn.h> in the target headers. The same for the DLL
# next to ld.exe (the Runtime stage puts it there, and -ldl also finds a DLL):
# Copy-RuntimeDlls brings it back after this stage.
mkdir -p "$MsysPrefix/lib" "$MsysPrefix/include" "$MsysPrefix/bin"
rm -f "$MsysPrefix"/lib/libdl.* "$MsysPrefix"/include/dlfcn.h "$MsysPrefix/$Target/bin/libdl.dll"   # left by older runs
for lib in libiconv libz.a libz.dll.a libzstd libgmp libgmpxx libisl libmpc libmpfr; do
    cp -u /ucrt64/lib/`$lib* "$MsysPrefix/lib/" 2>/dev/null || true
done
for hdr in iconv.h zlib.h zconf.h zstd.h gmp.h mpfr.h mpc.h; do
    cp -u /ucrt64/include/`$hdr "$MsysPrefix/include/" 2>/dev/null || true
done
cp -u /ucrt64/bin/libdl.dll "$MsysPrefix/bin/"

if [ ! -f "Makefile" ]; then
    "`$REL_SRC/configure" \
        --prefix="$MsysPrefix" \
        --with-sysroot="$MsysPrefix" \
        --with-native-system-header-dir=/$Target/include \
        --target=$Target \
        --host=$Target \
        --enable-languages=$GccLanguages \
        --disable-multilib \
        --disable-nls \
        --disable-werror \
        --disable-sjlj-exceptions \
        --disable-libunwind-exceptions \
        $bootstrapFlag \
        --enable-shared \
        --enable-static \
        --enable-threads=posix \
        --enable-libatomic \
        --enable-libgomp \
        --enable-libstdcxx \
        --enable-libstdcxx-time \
        --enable-lto \
        --enable-checking=release \
        --with-system-zlib \
        --with-gmp=/ucrt64 \
        --with-mpfr=/ucrt64 \
        --with-mpc=/ucrt64 \
        --with-isl=/ucrt64 \
        --with-zstd=/ucrt64 \
        --with-default-msvcrt=ucrt \
        MAKEINFO=true
fi
make -j$Jobs MAKEINFO=true
make install MAKEINFO=true

# libtool archives hold absolute paths of the staging prefix; nothing needs them.
find "$MsysPrefix" -name '*.la' -delete

echo "GCC & G++ installed -> $MsysPrefix"
"@
    Run-MsysScript $gccScript "build-gcc"
}

# ---------------------------------------------------------------------------
# Runtime DLLs: the tools are built against MSYS2 UCRT64 libraries (gmp, mpfr,
# zstd, readline, xxhash, libdl, ...). Windows looks for every DLL a program
# needs (also the DLLs of its DLLs) in the folder of the .exe, then System32,
# then PATH; never in the folder of the program that started it. cc1.exe lives
# in libexec\gcc\<target>\<ver>\, so its DLLs must be there too, not only in
# bin\. Copy-RuntimeDlls puts the full dependency chain next to each .exe
# (hardlinks to one copy in bin\), so the toolchain works without being on PATH.
# No fixed list: a new dependency (e.g. GDB's libxxhash) is picked up by itself.
# ---------------------------------------------------------------------------
function Get-ToolExecutables([string]$prefix) {
    Get-ChildItem (Join-Path $prefix "bin"), (Join-Path $prefix "libexec"), (Join-Path $prefix "$Target\bin") `
        -Recurse -Filter *.exe -File -ErrorAction SilentlyContinue
}

function Get-Objdump([string]$prefix) {
    $own = Join-Path $prefix "bin\objdump.exe"
    if (Test-Path $own) { return $own }
    return (Join-Path $MsysRoot "ucrt64\bin\objdump.exe")
}

function Get-DllImports([string]$objdump, [string]$file) {
    foreach ($line in (& $objdump -p $file 2>$null | Select-String -Pattern '^\s*DLL Name:\s*(\S+)')) {
        $dll = $line.Matches[0].Groups[1].Value
        if ($dll -notmatch '^(api|ext)-ms-') { $dll }   # API sets resolve inside Windows
    }
}

function Test-SystemDll([string]$dll) { Test-Path (Join-Path $env:SystemRoot "System32\$dll") }

# Non-system DLLs an .exe needs, directly or through other DLLs. $lookIn: the
# folders where a DLL's own file is read from, to follow its imports.
function Get-DllClosure([string]$objdump, [string]$exe, [string[]]$lookIn) {
    $need = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $queue = [System.Collections.Generic.Queue[string]]::new()
    $queue.Enqueue($exe)
    while ($queue.Count) {
        foreach ($dll in (Get-DllImports $objdump $queue.Dequeue())) {
            if ((Test-SystemDll $dll) -or -not $need.Add($dll)) { continue }
            $file = $lookIn | ForEach-Object { Join-Path $_ $dll } | Where-Object { Test-Path $_ } | Select-Object -First 1
            if ($file) { $queue.Enqueue($file) }
        }
    }
    return $need
}

function Copy-RuntimeDlls([string]$prefix = $StagePrefix) {
    $ucrtBin = Join-Path $MsysRoot "ucrt64\bin"
    $objdump = Get-Objdump $prefix
    $bin = (Resolve-Path (Join-Path $prefix "bin")).Path
    Write-Host "Placing the runtime DLLs next to the executables in $prefix..." -ForegroundColor Cyan
    foreach ($exe in (Get-ToolExecutables $prefix)) {
        $dir = $exe.DirectoryName
        foreach ($dll in (Get-DllClosure $objdump $exe.FullName @($dir, $bin, $ucrtBin))) {
            if (Test-Path (Join-Path $dir $dll)) { continue }
            $inBin = Join-Path $bin $dll
            if (-not (Test-Path $inBin)) {
                $src = Join-Path $ucrtBin $dll
                if (-not (Test-Path $src)) { continue }   # reported by Verify-Toolchain
                Copy-Item $src $bin
                Write-Host "  + bin\$dll"
            }
            if ($dir -ne $bin) {
                New-Item -ItemType HardLink -Path (Join-Path $dir $dll) -Target $inBin | Out-Null
                Write-Host "  + $($dir.Substring($prefix.Length).TrimStart('\'))\$dll (hardlink)"
            }
        }
    }
}

# DLLs that this script builds itself. All others in bin come from MSYS2.
$OwnDlls = '^(libatomic|libgcc_s_seh|libgomp|libquadmath|libssp|libstdc\+\+|libtbb|libwinpthread|liblto_plugin)'

function Get-ForeignDlls([string]$prefix) {
    Get-ChildItem (Join-Path $prefix "bin") -Filter *.dll -File | Where-Object Name -notmatch $OwnDlls
}

# share\licenses: the license text of everything in the prefix, and README.txt
# with the package and version of each DLL from MSYS2. Whoever gets a copy of
# the toolchain must get these texts too.
function Copy-Licenses([string]$prefix = $StagePrefix) {
    Write-Host "Collecting the license texts in $prefix\share\licenses..." -ForegroundColor Cyan
    $target = Join-Path $prefix "share\licenses"
    Remove-IfExists $target
    $texts = [ordered]@{
        'gcc'         = 'gcc\COPYING', 'gcc\COPYING3', 'gcc\COPYING.LIB', 'gcc\COPYING3.LIB', 'gcc\COPYING.RUNTIME'
        'binutils'    = 'binutils\COPYING', 'binutils\COPYING3', 'binutils\COPYING.LIB', 'binutils\COPYING3.LIB'  # and GDB
        'mingw-w64'   = 'mingw-w64\COPYING', 'mingw-w64\COPYING.MinGW-w64\COPYING.MinGW-w64.txt',
                        'mingw-w64\COPYING.MinGW-w64-runtime\COPYING.MinGW-w64-runtime.txt'
        'winpthreads' = @('mingw-w64\mingw-w64-libraries\winpthreads\COPYING')
        'oneTBB'      = @('oneTBB\LICENSE.txt')
    }
    foreach ($name in $texts.Keys) {
        $dir = New-Item -ItemType Directory -Force (Join-Path $target $name)
        foreach ($file in $texts[$name]) { Copy-Item (Join-Path $SourceRoot $file) $dir -ErrorAction Stop }
    }

    $pacman = Join-Path $MsysRoot "usr\bin\pacman.exe"
    $lines = foreach ($dll in (Get-ForeignDlls $prefix)) {
        $package = & $pacman -Qoq "/ucrt64/bin/$($dll.Name)" 2>$null
        if (-not $package) { throw "$($dll.Name) belongs to no MSYS2 package: its license is unknown" }
        $info = & $pacman -Qi $package
        $license = ("$($info -match '^Licenses')" -replace '^Licenses\s*:\s*' -replace 'spdx:' -replace '\s+', ' ').Trim()
        $version = ("$($info -match '^Version')" -replace '^Version\s*:\s*').Trim()
        $name = $package -replace '^mingw-w64-ucrt-x86_64-'

        $dir = New-Item -ItemType Directory -Force (Join-Path $target $name)
        $msysText = Join-Path $MsysRoot "ucrt64\share\licenses\$name"
        $ownText = Join-Path $Root "licenses\$name.txt"       # for packages without a text in MSYS2
        $where = "$name\"
        if (Test-Path $msysText) { Copy-Item "$msysText\*" $dir -Recurse }
        elseif (Test-Path $ownText) { Copy-Item $ownText $dir }
        elseif ($license -match 'GPL') { Remove-Item $dir; $where = 'gcc\ (the same GPL and LGPL texts)' }
        else { throw "No license text for $package ($license). Save it as licenses\$name.txt in this repository." }
        '{0,-18} {1,-10} {2,-10} {3,-36} {4}' -f $dll.Name, $name, $version, $license, $where
    }
    @("Licenses of the programs and libraries in this folder.",
      "",
      "GCC, Binutils and GDB: GPL 3. Programs that you compile with this GCC are not under the GPL:",
      "see gcc\COPYING.RUNTIME (GCC Runtime Library Exception).",
      "",
      "DLLs in bin that come from MSYS2 (sources: https://packages.msys2.org):",
      "",
      ('{0,-18} {1,-10} {2,-10} {3,-36} {4}' -f 'DLL', 'Package', 'Version', 'License', 'Text')
      $lines) | Set-Content (Join-Path $target "README.txt")
}

# ---------------------------------------------------------------------------
# Stage: GDB
# ---------------------------------------------------------------------------
function Run-GDB {
    $msysDir = Prepare-BuildDir "gdb"

    Write-Host ""
    Write-Host "================================"
    Write-Host " Stage: GNU GDB Debugger"
    Write-Host "================================"

    $gdbScript = @"
cd "$msysDir"
export AR=ar
export RANLIB=ranlib
if [ ! -f "Makefile" ]; then
    "$MsysSrc/binutils/configure" \
        --prefix="$MsysPrefix" \
        --with-sysroot="$MsysPrefix" \
        --target=$Target \
        --host=$Target \
        --enable-gdb=yes \
        --enable-gdbserver=yes \
        --with-curses \
        --disable-nls \
        --disable-werror \
        MAKEINFO=true AR=ar RANLIB=ranlib
fi
make -j$Jobs all-gdb MAKEINFO=true AR=ar RANLIB=ranlib
make install-gdb MAKEINFO=true AR=ar RANLIB=ranlib
echo "GDB installed -> $MsysPrefix/bin/gdb.exe"
"@
    Run-MsysScript $gdbScript "build-gdb"
}

# ---------------------------------------------------------------------------
# Stage: TBB (oneTBB)
# libstdc++ has two backends for the parallel algorithms: serial, and TBB. It
# takes TBB when <tbb/tbb.h> exists on the include path (c++config.h), so the
# headers alone turn it on; -ltbb12 is then needed only by programs that call an
# algorithm with an execution policy. Upstream std.cc turns TBB off for 'import
# std'; patches\gcc\0004 keeps it on. patches\oneTBB\0001 repairs a header that
# does not compile with TBB_USE_DEBUG (TBB::tbb sets it in a CMake Debug build).
# Only the TBB library: without tbbmalloc it uses the normal malloc, and
# tbbbind (hwloc) is only for binding to NUMA nodes.
# The headers go to $Target\include: g++ does not search $StagePrefix\include, and
# without the headers on its path libstdc++ stays serial without a message.
# Built with the staged compiler and the Windows cmake + ninja, like the
# 'import std' test.
# ---------------------------------------------------------------------------
function Run-TBB {
    [void](Prepare-BuildDir "tbb")
    $dir = Join-Path $BuildRoot "tbb"

    Write-Host ""
    Write-Host "================================"
    Write-Host " Stage: oneTBB ($TbbTag)"
    Write-Host "================================"

    $oldPath = $env:PATH
    $env:PATH = "$StagePrefix\bin;$oldPath"
    try {
        cmake -S (Join-Path $SourceRoot "oneTBB") -B $dir -G Ninja `
            "-DCMAKE_BUILD_TYPE=Release" `
            "-DCMAKE_C_COMPILER=$StagePrefix\bin\gcc.exe" `
            "-DCMAKE_CXX_COMPILER=$StagePrefix\bin\g++.exe" `
            "-DCMAKE_INSTALL_PREFIX=$StagePrefix" `
            "-DCMAKE_INSTALL_LIBDIR=lib" `
            "-DCMAKE_INSTALL_INCLUDEDIR=$Target/include" `
            "-DTBB_TEST=OFF" `
            "-DTBB_STRICT=OFF" `
            "-DTBBMALLOC_BUILD=OFF" `
            "-DTBB_DISABLE_HWLOC_AUTOMATIC_SEARCH=ON"
        if ($LASTEXITCODE) { throw "oneTBB: CMake configure failed with exit code $LASTEXITCODE." }
        cmake --build $dir --parallel $Jobs
        if ($LASTEXITCODE) { throw "oneTBB: build failed with exit code $LASTEXITCODE." }
        cmake --install $dir --strip
        if ($LASTEXITCODE) { throw "oneTBB: install failed with exit code $LASTEXITCODE." }
    } finally {
        $env:PATH = $oldPath
    }

    # oneTBB writes the absolute install prefix into tbb.pc; make it relative,
    # so that it stays right after the swap (the CMake package already is).
    $pc = Join-Path $StagePrefix "lib\pkgconfig\tbb.pc"
    $text = (Get-Content $pc -Raw) -replace '(?m)^prefix=[^\r\n]*', 'prefix=${pcfiledir}/../..'
    [System.IO.File]::WriteAllText($pc, $text)
    Write-Host "oneTBB installed -> $StagePrefix"
}

function Optimize-Toolchain {
    Write-Host ""
    Write-Host "================================"
    Write-Host " Optimizing Toolchain (Stripping Symbols)"
    Write-Host "================================"

    $stripExe = Join-Path $StagePrefix "bin\strip.exe"
    if (Test-Path $stripExe) {
        Write-Host "  -> Stripping symbol tables..." -ForegroundColor Yellow
        $llvmStrip = "C:\llvm\bin\llvm-strip.exe"
        Get-ChildItem -Recurse -Path $StagePrefix -Filter "*.exe" -ErrorAction SilentlyContinue | ForEach-Object {
            if ($_.Name -eq "strip.exe" -and (Test-Path $llvmStrip)) {
                & $llvmStrip --strip-all $_.FullName 2>$null
            } elseif ($_.Name -ne "strip.exe") {
                try { & $stripExe --strip-all $_.FullName 2>$null } catch {}
            }
        }
        Get-ChildItem -Recurse -Path $StagePrefix -Filter "*.dll" -ErrorAction SilentlyContinue | ForEach-Object {
            try { & $stripExe --strip-all $_.FullName 2>$null } catch {}
        }
        Write-Host "  -> Toolchain stripped." -ForegroundColor Green
    }
}

# ---------------------------------------------------------------------------
# Verification: proves the staged toolchain is clean and usable
# ---------------------------------------------------------------------------
function Test-ImportStd([string]$prefix) {
    $gpp = Join-Path $prefix "bin\g++.exe"
    $gcc = Join-Path $prefix "bin\gcc.exe"
    $dir = Join-Path $BuildRoot "verify"
    Remove-IfExists $dir
    New-Item -ItemType Directory -Force -Path $dir | Out-Null

    # Two module units that both use std::format: catches both a broken
    # modules.json and the PE/COFF COMDAT problem with std module statics.
    Set-Content (Join-Path $dir "CMakeLists.txt") @'
cmake_minimum_required(VERSION 4.5)
project(verify LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 26)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
add_executable(verify main.cpp)
target_sources(verify PRIVATE FILE_SET CXX_MODULES FILES greet.cppm)
target_link_libraries(verify PRIVATE stdc++exp) # std::print console support on MinGW
if(VERIFY_ALLOW_MULTIDEF)
  target_link_options(verify PRIVATE -Wl,--allow-multiple-definition)
endif()
'@
    Set-Content (Join-Path $dir "greet.cppm") "export module greet;`nimport std;`nexport std::string greet(int v) { return std::format(`"v{}`", v); }"
    Set-Content (Join-Path $dir "main.cpp") "import std;`nimport greet;`nint main() { std::println(`"{} {}`", greet(1), std::format(`"{}`", 2)); }"

    # Build with a PATH that has no compiler and no MSYS2 on it, so the test
    # fails if the toolchain is not standalone. Only cmake and ninja are kept.
    $oldPath = $env:PATH
    $tools = foreach ($t in 'cmake', 'ninja') {
        $c = Get-Command $t -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $c) { throw "import std test needs '$t' on PATH" }
        Split-Path $c.Source
    }
    $env:PATH = (@($tools) + "$env:SystemRoot\System32", $env:SystemRoot | Select-Object -Unique) -join ';'
    try {
        foreach ($multidef in @('OFF', 'ON')) {
            $b = Join-Path $dir "build-$multidef"
            cmake -S $dir -B $b -G Ninja "-DCMAKE_C_COMPILER=$gcc" "-DCMAKE_CXX_COMPILER=$gpp" "-DVERIFY_ALLOW_MULTIDEF=$multidef" *> (Join-Path $dir "configure-$multidef.log")
            if ($LASTEXITCODE) { throw "import std test: CMake configure failed (see $dir\configure-$multidef.log)" }
            cmake --build $b *> (Join-Path $dir "build-$multidef.log")
            if ($LASTEXITCODE -eq 0) {
                $env:PATH = "$prefix\bin;$env:PATH"   # the test program itself uses libstdc++-6.dll
                $out = & (Join-Path $b "verify.exe")
                if ($out -ne "v1 2") { throw "import std test: unexpected output '$out'" }
                if ($multidef -eq 'ON') {
                    Write-Warning ("GCC still emits std-module template statics without COMDAT on PE/COFF: " +
                                   "projects using 'import std' need -Wl,--allow-multiple-definition.")
                }
                return
            }
            if (-not (Select-String -Path (Join-Path $dir "build-$multidef.log") -Pattern "multiple definition" -Quiet)) {
                throw "import std test failed to build (see $dir\build-$multidef.log)"
            }
        }
        throw "import std test failed even with --allow-multiple-definition (see $dir)"
    } finally {
        $env:PATH = $oldPath
    }
}

# std::execution::par must run on several threads (without TBB libstdc++ runs it
# on one, without a warning), and CMake must find the TBB package.
function Test-Tbb([string]$prefix) {
    $gpp = Join-Path $prefix "bin\g++.exe"
    $dir = Join-Path $BuildRoot "verify-tbb"
    Remove-IfExists $dir
    New-Item -ItemType Directory -Force -Path $dir | Out-Null

    Set-Content (Join-Path $dir "par.cpp") @'
#include <algorithm>
#include <chrono>
#include <execution>
#include <iostream>
#include <mutex>
#include <set>
#include <thread>
#include <vector>
int main() {
    std::vector<int> v(200);
    std::mutex m;
    std::set<std::thread::id> ids;
    std::for_each(std::execution::par, v.begin(), v.end(), [&](int&) {
        std::this_thread::sleep_for(std::chrono::milliseconds{1});
        std::lock_guard lock{m};
        ids.insert(std::this_thread::get_id());
    });
    std::cout << ids.size() << '\n';
}
'@
    # The same with 'import std': fails to use TBB when patches\gcc\0004 is lost.
    Set-Content (Join-Path $dir "par_std.cpp") @'
import std;
int main() {
    std::vector<int> v(200);
    std::mutex m;
    std::set<std::thread::id> ids;
    std::for_each(std::execution::par, v.begin(), v.end(), [&](int&) {
        std::this_thread::sleep_for(std::chrono::milliseconds{1});
        std::lock_guard lock{m};
        ids.insert(std::this_thread::get_id());
    });
    std::cout << ids.size() << '\n';
}
'@
    # tbb.h with TBB_USE_DEBUG needs patches\oneTBB\0001.
    Set-Content (Join-Path $dir "debug.cpp") @'
#include <tbb/tbb.h>
#ifndef TBB_USE_DEBUG
#error "TBB::tbb does not set TBB_USE_DEBUG in a Debug build: this test proves nothing"
#endif
tbb::spin_rw_mutex debug_test_mutex;
'@
    Set-Content (Join-Path $dir "CMakeLists.txt") @'
cmake_minimum_required(VERSION 4.5)
project(verify_tbb LANGUAGES CXX)
set(CMAKE_CXX_STANDARD 26)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
find_package(TBB CONFIG REQUIRED)
add_executable(par par.cpp debug.cpp)
target_link_libraries(par PRIVATE TBB::tbb)
'@

    $oldPath = $env:PATH
    $env:PATH = "$prefix\bin;$oldPath"
    try {
        & $gpp -std=c++26 -O2 (Join-Path $dir "par.cpp") -o (Join-Path $dir "par.exe") -ltbb12 *> (Join-Path $dir "par.log")
        if ($LASTEXITCODE) { throw "TBB test: std::execution::par does not build with -ltbb12 (see $dir\par.log)" }
        Push-Location $dir   # g++ writes gcm.cache into the current folder
        try {
            & $gpp -std=c++26 -O2 -fmodules --compile-std-module par_std.cpp -o par_std.exe -lstdc++exp -ltbb12 *> par_std.log
            if ($LASTEXITCODE) { throw "TBB test: 'import std' with std::execution::par does not build (see $dir\par_std.log)" }
        } finally { Pop-Location }
        $b = Join-Path $dir "build"
        cmake -S $dir -B $b -G Ninja "-DCMAKE_BUILD_TYPE=Debug" "-DCMAKE_CXX_COMPILER=$gpp" "-DTBB_DIR=$prefix\lib\cmake\TBB" *> (Join-Path $dir "configure.log")
        if ($LASTEXITCODE) { throw "TBB test: find_package(TBB) failed (see $dir\configure.log)" }
        cmake --build $b *> (Join-Path $dir "build.log")
        if ($LASTEXITCODE) { throw "TBB test: the Debug build with TBB::tbb failed (see $dir\build.log)" }
        foreach ($exe in (Join-Path $dir "par.exe"), (Join-Path $dir "par_std.exe"), (Join-Path $b "par.exe")) {
            $threads = & $exe
            if ($LASTEXITCODE) { throw "TBB test: $exe ended with exit code $LASTEXITCODE" }
            if ([int]$threads -le 1 -and $LogicalCores -gt 1) {
                throw "TBB test: std::execution::par used $threads thread ($exe): libstdc++ does not use TBB"
            }
        }
        Write-Host "  std::execution::par OK ($threads threads), also with import std; find_package(TBB) OK" -ForegroundColor Green
    } finally {
        $env:PATH = $oldPath
    }
}

function Verify-Toolchain([string]$prefix = $StagePrefix) {
    Write-Host ""
    Write-Host "================================"
    Write-Host " Verifying toolchain in $prefix"
    Write-Host "================================"

    $gppExe = Join-Path $prefix "bin\g++.exe"
    if (-not (Test-Path $gppExe)) { throw "g++.exe not found in $prefix\bin" }
    & $gppExe --version | Select-Object -First 1

    # 1. Exactly one copy of the C++ runtime and its module manifest.
    foreach ($name in 'libstdc++.a', 'libstdc++.dll.a', 'libstdc++exp.a', 'libstdc++.modules.json') {
        $found = @(Get-ChildItem -Path $prefix -Recurse -Filter $name -File -ErrorAction SilentlyContinue)
        if ($found.Count -ne 1) {
            throw "Expected exactly one $name in $prefix, found $($found.Count): $($found.FullName -join ', ')"
        }
    }

    # 2. The manifest g++ reports is inside this prefix and its sources exist.
    $modJson = (& $gppExe "-print-file-name=libstdc++.modules.json").Trim()
    $modFull = [System.IO.Path]::GetFullPath($modJson)
    if (-not $modFull.StartsWith([System.IO.Path]::GetFullPath($prefix), [StringComparison]::OrdinalIgnoreCase)) {
        throw "g++ resolves libstdc++.modules.json outside the prefix: $modFull"
    }
    $manifest = Get-Content $modFull -Raw | ConvertFrom-Json
    foreach ($m in $manifest.modules) {
        $src = [System.IO.Path]::GetFullPath((Join-Path (Split-Path $modFull) $m.'source-path'))
        if (-not (Test-Path $src)) { throw "modules.json: source for '$($m.'logical-name')' missing: $src" }
    }
    Write-Host "  modules.json OK: $modFull" -ForegroundColor Green

    # 3. No leftovers of the old layout.
    if (Test-Path (Join-Path $prefix "mingw")) { throw "Unexpected $prefix\mingw mirror directory." }

    # 3b. Host-only link files must not be on the compiler's own search paths
    #     (they leak into target builds: see the libdl note in build-gcc).
    foreach ($rel in 'lib\libdl.a', 'lib\libdl.dll.a', 'include\dlfcn.h',
                     "$Target\lib\libdl.a", "$Target\lib\libdl.dll.a", "$Target\include\dlfcn.h") {
        if (Test-Path (Join-Path $prefix $rel)) { throw "Host-only file on a target search path: $prefix\$rel" }
    }

    # 3b2. The license texts are there, for each DLL from MSYS2 too.
    $licenses = Join-Path $prefix "share\licenses\README.txt"
    if (-not (Test-Path $licenses)) { throw "No license texts in $prefix\share\licenses (run '-Stage Runtime')" }
    $listed = Get-Content $licenses -Raw
    foreach ($dll in (Get-ForeignDlls $prefix)) {
        if (-not $listed.Contains($dll.Name)) { throw "$($dll.Name) is not in $licenses (run '-Stage Runtime')" }
    }

    # 3c. Every .exe finds its whole DLL chain in its own folder (or System32),
    #     the way Windows loads it when the toolchain is not on PATH.
    $objdump = Get-Objdump $prefix
    $missing = [System.Collections.Generic.SortedSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
    $tools = @(Get-ToolExecutables $prefix)
    # The TBB DLL: no tool uses it, but the programs of the user do.
    $tbbDll = Join-Path $prefix "bin\libtbb12.dll"
    if (-not (Test-Path $tbbDll)) { throw "libtbb12.dll not found in $prefix\bin (run '-Stage TBB')" }
    foreach ($exe in $tools + (Get-Item $tbbDll)) {
        foreach ($dll in (Get-DllClosure $objdump $exe.FullName @($exe.DirectoryName))) {
            if (-not (Test-Path (Join-Path $exe.DirectoryName $dll))) {
                [void]$missing.Add("$dll (needed by $($exe.FullName.Substring($prefix.Length).TrimStart('\')))")
            }
        }
    }
    if ($missing.Count) { throw "Missing runtime DLLs (run '-Stage Runtime'):`n  $($missing -join "`n  ")" }
    Write-Host "  runtime DLLs OK ($($tools.Count) executables, no PATH needed)" -ForegroundColor Green

    # 3d. No path of the staging prefix or the build folder in the TBB package.
    $tbbText = Get-ChildItem (Join-Path $prefix "lib\cmake\TBB\*"), (Join-Path $prefix "lib\pkgconfig\tbb.pc") -File
    $leaks = @($tbbText | Select-String -Pattern '\b[A-Za-z]:[/\\]')
    if ($leaks.Count) { throw "Absolute path in the TBB package: $($leaks[0])" }

    # 4. Real compile + link + run with import std. It links without TBB, so it
    #    also proves that the TBB headers do not force -ltbb12 on every program.
    Test-ImportStd $prefix
    Write-Host "  import std + std::format test passed" -ForegroundColor Green

    # 5. Parallel algorithms and the TBB package.
    Test-Tbb $prefix
}

# ---------------------------------------------------------------------------
# Install: swap the verified staging prefix into place
# ---------------------------------------------------------------------------
function Wait-PrefixUnused([string]$path) {
    $deadline = (Get-Date).AddMinutes($SwapWaitMinutes)
    while ($true) {
        $busy = @(Get-Process | Where-Object { $_.Path -and $_.Path.StartsWith("$path\", [StringComparison]::OrdinalIgnoreCase) })
        if ($busy.Count -eq 0) { return }
        if ((Get-Date) -gt $deadline) {
            throw ("Programs still running from ${path}: $(($busy | ForEach-Object { "$($_.Name)($($_.Id))" }) -join ', '). " +
                   "Close them and run '.\gcc.ps1 -Stage Install'. The staged toolchain stays in $StagePrefix.")
        }
        Write-Host "Waiting for programs running from $path to exit: $(($busy | ForEach-Object Name | Sort-Object -Unique) -join ', ')" -ForegroundColor Yellow
        Start-Sleep -Seconds 15
    }
}

function Install-Toolchain {
    Require-Stage
    Verify-Toolchain $StagePrefix

    Write-Host ""
    Write-Host "================================"
    Write-Host " Installing $StagePrefix -> $Prefix"
    Write-Host "================================"

    $old = "$Prefix.old"
    Remove-IfExists $old
    if (Test-Path $Prefix) {
        Wait-PrefixUnused $Prefix
        try {
            Move-Item -Path $Prefix -Destination $old
        } catch {
            throw ("Cannot move $Prefix aside (a file in it is in use, e.g. a DLL loaded via PATH): $_`n" +
                   "Nothing was changed. Close the program and run '.\gcc.ps1 -Stage Install'.")
        }
    }

    function Restore-Previous {
        if (Test-Path $Prefix) { Move-Item -Path $Prefix -Destination $StagePrefix }
        if (Test-Path $old)    { Move-Item -Path $old -Destination $Prefix }
    }

    try {
        Move-Item -Path $StagePrefix -Destination $Prefix
        # Prove the toolchain also works from its final location (relocation).
        Verify-Toolchain $Prefix
    } catch {
        Restore-Previous
        throw "Install failed, previous toolchain restored (new one is back in $StagePrefix): $_"
    }
    Remove-IfExists $old
    Write-Host "Installed -> $Prefix" -ForegroundColor Green
}

# ---------------------------------------------------------------------------
# Drive Stages
# ---------------------------------------------------------------------------
if ($Stage -notin 'Runtime', 'Verify', 'Install') {
    Ensure-BootstrapTools
    Ensure-Sources
}

switch ($Stage) {
    'Binutils'    { Run-Binutils }
    'Headers'     { Run-Headers }
    'CRT'         { Run-Headers; Run-CRT; Run-Winpthreads }
    'Winpthreads' { Run-Winpthreads }
    'GCC'         { Require-Stage; Run-GCC; Optimize-Toolchain; Copy-RuntimeDlls; Copy-Licenses }
    'GDB'         { Require-Stage; Run-GDB; Optimize-Toolchain; Copy-RuntimeDlls; Copy-Licenses }
    'TBB'         { Require-Stage; Run-TBB; Copy-RuntimeDlls; Copy-Licenses }
    'Runtime'     { Require-Stage; Copy-RuntimeDlls; Copy-Licenses }
    'Verify'      { Require-Stage; Verify-Toolchain }
    'Install'     { Install-Toolchain }
    'All' {
        Reset-Stage
        Run-Binutils
        Run-Headers
        Run-CRT
        Run-Winpthreads
        Run-GCC
        Run-GDB
        Optimize-Toolchain   # strip first: stripping rewrites files and would break the DLL hardlinks
        Copy-RuntimeDlls
        Run-TBB              # after the DLLs: cmake starts the staged g++ outside MSYS2
        Copy-Licenses
        Install-Toolchain
    }
}

Write-Host ""
Write-Host "================================"
Write-Host " Done."
Write-Host " Toolchain prefix: $(if ($Stage -in 'All', 'Install') { $Prefix } else { $StagePrefix })"
Write-Host " Standalone: no PATH change needed; point toolchain files at $Prefix\bin."
Write-Host "================================"
