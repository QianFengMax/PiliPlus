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

$mkLibs = Get-ChildItem $GitCacheDir -Directory |
    Where-Object { $_.Name -like "media-kit-*" } |
    Sort-Object Name |
    ForEach-Object {
        $candidate = Join-Path $_.FullName "libs/windows/media_kit_libs_windows_video/windows/CMakeLists.txt"
        if (Test-Path $candidate) { Get-Item $candidate }
    } |
    Select-Object -Last 1

if (-not $mkLibs) {
    throw "media_kit_libs_windows_video CMakeLists.txt not found under $GitCacheDir"
}

Write-Host "target: $($mkLibs.FullName)"

$override = Join-Path $RepoRoot "lib/scripts/win_arm64/media_kit_libs_windows_video.CMakeLists.txt"
if (-not (Test-Path $override)) {
    throw "ARM64 CMakeLists override missing at $override"
}

Copy-Item $override $mkLibs.FullName -Force

$patched = Get-Content $mkLibs.FullName -Raw
if ($patched -notmatch "mpv-dev-aarch64") {
    throw "media_kit_libs_windows_video override did not apply"
}
if ($patched -notmatch "windows-arm64") {
    throw "media_kit_libs_windows_video override is missing the ARM64 ANGLE archive"
}
Write-Host "OK: ARM64 libmpv + ANGLE configured" -ForegroundColor Green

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
# 3. sanity check: confirm the toolchain really targets ARM64
# ---------------------------------------------------------------------------
Write-Step "Verifying ARM64 toolchain"

$arch = $env:PROCESSOR_ARCHITECTURE
Write-Host "PROCESSOR_ARCHITECTURE = $arch"
if ($arch -ne "ARM64") {
    throw "expected an ARM64 host, got '$arch' - refusing to build a mislabelled binary"
}

Write-Host ""
Write-Host "All ARM64 patches applied." -ForegroundColor Green
