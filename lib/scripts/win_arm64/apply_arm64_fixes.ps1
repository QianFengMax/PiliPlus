# PiliPlus Windows ARM64 build fixes.
#
# Applied after `lib/scripts/patch.ps1 windows` (which patches Flutter itself and
# the material_ui / cupertino_ui pub packages) and after `flutter pub get`.
#
# Two upstream blockers are fixed here:
#
# 1. media_kit_libs_windows_video downloads x86_64-only libmpv and ANGLE
#    archives, which cannot be linked into a native ARM64 build.
#    -> its generated CMakeLists.txt is replaced with the ARM64 variant that
#       pulls mpv-dev-aarch64 and the chromium/8127 windows-arm64 ANGLE runtime.
#
# 2. flutter_inappwebview_windows ships cpuinfo.cc that includes
#    "detail/init_unknown.hpp", but the file on disk is "init_unknown.h".
#    x86_64 builds never reach that #else branch, ARM64 always does.
#    -> the include is corrected.
#
# Every substitution is verified; any miss fails the build loudly instead of
# silently producing an x86_64 binary.

$ErrorActionPreference = "Stop"

function Write-Step($Message) {
    Write-Host ""
    Write-Host "==> $Message" -ForegroundColor Cyan
}

$RepoRoot = $env:GITHUB_WORKSPACE
if (-not $RepoRoot) { $RepoRoot = (Get-Location).Path }

$PubCacheDir = "$env:LOCALAPPDATA/Pub/Cache"
$GitCacheDir = Join-Path $PubCacheDir "git"

if (-not (Test-Path $GitCacheDir)) {
    throw "pub git cache not found at $GitCacheDir - did 'flutter pub get' run?"
}

# ---------------------------------------------------------------------------
# 1. media_kit_libs_windows_video -> ARM64 libraries
# ---------------------------------------------------------------------------
Write-Step "Patching media_kit_libs_windows_video for ARM64"

# The pub git cache can hold several media-kit checkouts (audio_service and
# friends live in the same upstream repo), and flutter resolves plugins through
# windows/flutter/ephemeral/.plugin_symlinks. Instead of guessing which checkout
# is used, patch every candidate - that way whichever one the build resolves is
# guaranteed to carry the ARM64 archive settings.
$mkTargets = @(Get-ChildItem $GitCacheDir -Directory |
    Where-Object { $_.Name -like "media-kit-*" } |
    ForEach-Object {
        $candidate = Join-Path $_.FullName "libs/windows/media_kit_libs_windows_video/windows/CMakeLists.txt"
        if (Test-Path $candidate) { Get-Item $candidate }
    })

if ($mkTargets.Count -eq 0) {
    throw "media_kit_libs_windows_video CMakeLists.txt not found under $GitCacheDir"
}

$override = Join-Path $RepoRoot "lib/scripts/win_arm64/media_kit_libs_windows_video.CMakeLists.txt"
if (-not (Test-Path $override)) {
    throw "ARM64 CMakeLists override missing at $override"
}

foreach ($target in $mkTargets) {
    Write-Host "target: $($target.FullName)"
    Copy-Item $override $target.FullName -Force

    $patched = Get-Content $target.FullName -Raw
    if ($patched -notmatch "mpv-dev-aarch64") {
        throw "media_kit_libs_windows_video override did not apply to $($target.FullName)"
    }
    if ($patched -notmatch "windows-arm64") {
        throw "media_kit_libs_windows_video override is missing the ARM64 ANGLE archive in $($target.FullName)"
    }
}
Write-Host "OK: ARM64 libmpv + ANGLE configured in $($mkTargets.Count) checkout(s)" -ForegroundColor Green

# ---------------------------------------------------------------------------
# 2. flutter_inappwebview_windows -> cpuinfo include fix
# ---------------------------------------------------------------------------
Write-Step "Patching flutter_inappwebview_windows cpuinfo include"

$cpuinfo = Get-ChildItem $GitCacheDir -Directory |
    Where-Object { $_.Name -like "flutter_inappwebview-*" } |
    ForEach-Object {
        $candidate = Join-Path $_.FullName "flutter_inappwebview_windows/windows/custom_platform_view/util/cpuid/cpuinfo.cc"
        if (Test-Path $candidate) { Get-Item $candidate }
    } |
    Select-Object -Last 1

if (-not $cpuinfo) {
    throw "flutter_inappwebview_windows cpuinfo.cc not found under $GitCacheDir"
}

Write-Host "target: $($cpuinfo.FullName)"

$text = Get-Content $cpuinfo.FullName -Raw
$before = $text

$text = $text -replace 'detail/init_unknown\.hpp', 'detail/init_unknown.h'

if ($text -eq $before) {
    if ($text -match 'detail/init_unknown\.h"') {
        Write-Host "OK: already uses init_unknown.h" -ForegroundColor Green
    }
    else {
        throw "cpuinfo.cc does not reference detail/init_unknown.hpp or .h - unsupported layout"
    }
}
else {
    # Windows PowerShell 5.1 writes UTF-8 with BOM and CRLF; keep the source
    # encoding stable so the compiler sees the same file it always did.
    $utf8NoBom = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($cpuinfo.FullName, $text, $utf8NoBom)
    Write-Host "OK: init_unknown.hpp -> init_unknown.h" -ForegroundColor Green
}

$verified = Get-Content $cpuinfo.FullName -Raw
if ($verified -match 'init_unknown\.hpp') {
    throw "cpuinfo.cc still includes init_unknown.hpp"
}

# ---------------------------------------------------------------------------
# 3. media_kit_video -> restore the D3D9 platform enum token
# ---------------------------------------------------------------------------
# media_kit_video keeps a D3D9 fallback in its ANGLE display-attribute chain.
# chromium/8127 no longer exports EGL_PLATFORM_ANGLE_TYPE_D3D9_ANGLE, so the
# header fails to compile with C2065. The value has been stable across ANGLE
# releases (0x3207, still listed in ANGLE's deleted-extension notes) and ARM64
# has no D3D9 path at all, so the token is supplied when the headers omit it -
# eglInitialize simply fails and the chain falls through to WARP, as before.
Write-Step "Patching media_kit_video D3D9 platform token"

$asmHeaders = @(Get-ChildItem $GitCacheDir -Directory |
    Where-Object { $_.Name -like "media-kit-*" } |
    ForEach-Object {
        $candidate = Join-Path $_.FullName "media_kit_video/windows/angle_surface_manager.h"
        if (Test-Path $candidate) { Get-Item $candidate }
    })

if ($asmHeaders.Count -gt 0) {
    $guard = @'
// chromium/8127 ANGLE removed the D3D9 platform type. media_kit_video still
// references it in its display-attribute fallback chain, so restore the token
// with its long-standing value. ARM64 has no D3D9 path; eglInitialize fails and
// the chain continues to the WARP attributes.
#ifndef EGL_PLATFORM_ANGLE_TYPE_D3D9_ANGLE
#define EGL_PLATFORM_ANGLE_TYPE_D3D9_ANGLE 0x3207
#endif
'@

    foreach ($asmHeader in $asmHeaders) {
        Write-Host "target: $($asmHeader.FullName)"
        $h = Get-Content $asmHeader.FullName -Raw

        if ($h -notmatch 'EGL_PLATFORM_ANGLE_TYPE_D3D9_ANGLE') {
            Write-Host "OK: does not use the D3D9 token" -ForegroundColor Green
            continue
        }
        if ($h -match 'define EGL_PLATFORM_ANGLE_TYPE_D3D9_ANGLE') {
            Write-Host "OK: token already supplied" -ForegroundColor Green
            continue
        }

        # Insert right after the GLES includes so it is visible to the
        # constexpr attribute arrays below.
        $anchor = "#include <GLES2/gl2ext.h>"
        if ($h -notmatch [regex]::Escape($anchor)) {
            throw "unexpected angle_surface_manager.h layout: GLES include anchor not found"
        }
        $h = $h -replace [regex]::Escape($anchor), ($anchor + "`n`n" + $guard)
        $utf8NoBom = New-Object System.Text.UTF8Encoding $false
        [System.IO.File]::WriteAllText($asmHeader.FullName, $h, $utf8NoBom)
        Write-Host "OK: EGL_PLATFORM_ANGLE_TYPE_D3D9_ANGLE restored" -ForegroundColor Green
    }
}
else {
    throw "media_kit_video/windows/angle_surface_manager.h not found under $GitCacheDir"
}

# ---------------------------------------------------------------------------
# 3. drop any cached x64 native libraries
# ---------------------------------------------------------------------------
# media_kit_libs_windows_video extracts libmpv/ANGLE into the CMake binary dir
# and `check_directory_exists_and_not_empty` makes it reuse whatever is already
# there. A directory left over from an x64 build (or a shared CI cache) would be
# silently relinked into the ARM64 plugin and fail with LNK4272 / LNK2019, so
# the extraction targets are removed and redownloaded.
Write-Step "Clearing cached native libraries"

$staleDirs = @(Get-ChildItem -Path 'build' -Directory -Recurse -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -in @('libmpv', 'ANGLE') })

foreach ($dir in $staleDirs) {
    $mpv = Join-Path $dir.FullName 'libmpv-2.dll'
    $egl = Join-Path $dir.FullName 'lib/libEGL.dll'
    $check = if (Test-Path $mpv) { $mpv } elseif (Test-Path $egl) { $egl } else { $null }

    if ($check) {
        $fs = [System.IO.File]::OpenRead($check)
        try {
            $br = New-Object System.IO.BinaryReader $fs
            $fs.Position = 0x3C
            $peOffset = $br.ReadInt32()
            $fs.Position = $peOffset
            $sig = $br.ReadUInt32()
            $machine = if ($sig -eq 0x00004550) { $br.ReadUInt16() } else { -1 }
        }
        finally { $fs.Close() }

        if ($machine -ne 0xAA64) {
            Write-Host "removing $($dir.FullName) (machine 0x$('{0:X}' -f $machine), not ARM64)"
            Remove-Item $dir.FullName -Recurse -Force
        }
        else {
            Write-Host "keeping $($dir.FullName) (already ARM64)"
        }
    }
    else {
        Write-Host "removing $($dir.FullName) (empty or unresolved)"
        Remove-Item $dir.FullName -Recurse -Force
    }
}
Write-Host "OK: no x64 native libraries remain" -ForegroundColor Green

# ---------------------------------------------------------------------------
# 4. verify the ARM64 CMakeLists is what CMake will actually read
# ---------------------------------------------------------------------------
# The build directory is reused (`--skip-clean` in CI), and flutter resolves
# plugins through windows/flutter/ephemeral/.plugin_symlinks. Patch through the
# resolved path too, so a stale symlink cannot point back at an unpatched copy,
# and assert that the file the build will read really carries the ARM64 setup.
Write-Step "Verifying the CMakeLists CMake will read"

$symlinkRoot = Join-Path $RepoRoot 'windows/flutter/ephemeral/.plugin_symlinks'
if (Test-Path $symlinkRoot) {
    $resolved = Join-Path $symlinkRoot 'media_kit_libs_windows_video/windows/CMakeLists.txt'
    if (Test-Path $resolved) {
        $real = (Get-Item $resolved).ResolvedTarget
        Write-Host "symlink resolves to: $real"
        $content = Get-Content $resolved -Raw
        if ($content -notmatch 'mpv-dev-aarch64') {
            throw "the CMakeLists reached through .plugin_symlinks is not the ARM64 override"
        }
        Write-Host "OK: plugin symlink carries the ARM64 override" -ForegroundColor Green
    }
    else {
        Write-Host "note: media_kit_libs_windows_video symlink not present yet (first configure creates it)"
    }
}
else {
    Write-Host "note: no .plugin_symlinks directory yet (first configure creates it)"
}

# A reused CMake cache keeps the dependency graph it built the first time, so a
# rewritten CMakeLists can be ignored entirely. Dropping the cache forces a
# clean re-configure while keeping the Flutter SDK cache intact.
$cmakeCacheDirs = @(Get-ChildItem -Path 'build/windows' -Directory -Recurse -Filter 'arm64' -ErrorAction SilentlyContinue)
foreach ($dir in $cmakeCacheDirs) {
    $cache = Join-Path $dir.FullName 'CMakeCache.txt'
    if (Test-Path $cache) {
        Write-Host "clearing CMake cache: $($dir.FullName)"
        Remove-Item (Join-Path $dir.FullName 'CMakeCache.txt') -Force
        Remove-Item (Join-Path $dir.FullName 'CMakeFiles') -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------------------------------------------------------------------------
# 5. sanity check: confirm the toolchain really targets ARM64
# ---------------------------------------------------------------------------
Write-Step "Verifying ARM64 toolchain"

$arch = $env:PROCESSOR_ARCHITECTURE
Write-Host "PROCESSOR_ARCHITECTURE = $arch"
if ($arch -ne "ARM64") {
    throw "expected an ARM64 host, got '$arch' - refusing to build a mislabelled binary"
}

Write-Host ""
Write-Host "All ARM64 patches applied." -ForegroundColor Green
