# GCC 16 for Windows, built from source

`gcc.ps1` builds a MinGW-w64 GCC (C and C++; UCRT; POSIX threads) with binutils, GDB and oneTBB,
checks it, and installs it in `C:\gcc`. `import std;` works, also with `std::execution::par`.

```powershell
git clone https://github.com/VahidM313/gcc-windows-build.git
cd gcc-windows-build
.\gcc.ps1          # get the sources, build, check, install (about 2 hours)
.\gcc.ps1 -Help    # stages and options
```

- MSYS2 is needed as the build environment (default `D:\msys64`, option `-MsysRoot`); the script installs it when it is missing.
- `src/` holds the sources as submodules, pinned to the commits of the last build. The script gets them itself.
  `-Update` takes the newest commits.
- Fortran and the experimental Rust compiler of GCC are optional: `-Languages "c,c++,rust,fortran"`.
- Times with 5 jobs, on a computer that also did other work: a full build about 2 hours; the GCC stage alone 46 minutes (clean) or 8 minutes
  (nothing changed). ccache keeps compiled files in `build/ccache` (`$env:CCACHE_DISABLE = 1` turns it off). It did not make a clean GCC
  stage faster in this test (74 minutes, with more work next to it).
- `patches/` holds the local changes to the sources. Each patch has a comment that says why it exists.
- License: [MIT](LICENSE) for the scripts. The sources in `src/` and the patches keep the licenses of their projects. The built toolchain has the license texts of all its parts in `share\licenses`.
