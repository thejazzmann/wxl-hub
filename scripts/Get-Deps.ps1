# Fetches the vendored binaries into deps\.
#
# These are not committed: they are someone else's release artifacts, they are a few MB of them, and
# pinning them here means a checkout and a CI runner get the same bytes rather than whatever happened
# to be on a developer's disk. Every version is pinned; nothing resolves to "latest".
#
#   .\scripts\Get-Deps.ps1           # fetch what is missing
#   .\scripts\Get-Deps.ps1 -Force    # fetch everything again
#
# Cross-platform (pwsh 7+, Windows or Linux) since the Linux port, 2026-08-29 -- one script rather
# than a parallel Get-Deps.sh, branching internally on $IsWindows/$IsLinux where the two OSes
# genuinely need different bytes. luvi and webview are needed on both; sqlite and WebView2Loader are
# Windows-only, because ffi/sqlite.lua links the system libsqlite3 directly on Linux and there is no
# WebView2 runtime to load outside Windows at all.

param(
    [switch]$Force
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # the progress bar makes Invoke-WebRequest crawl

$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$deps = Join-Path $root 'deps'

# --- pinned versions -------------------------------------------------------

$LUVI_VERSION   = 'v2.15.0'
$LUVI_ASSET     = if ($IsLinux) { 'luvi-Linux-x86_64-luajit-regular' } else { 'luvi-Windows-amd64-luajit-regular.exe' }
$SQLITE_VERSION = '3.53.4'
$WEBVIEW2_NUGET = '1.0.1150.38'
$WEBVIEW_TAG    = '0.12.0'

# ---------------------------------------------------------------------------

. (Join-Path $PSScriptRoot 'Native.ps1')

function Step($text) { Write-Host "  $text" }

function Need($path) {
    if ($Force) { return $true }
    if (Test-Path $path) { Step "have  $(Resolve-Path -Relative $path)"; return $false }
    return $true
}

function Save-Url($url, $dest) {
    New-Item -ItemType Directory -Force (Split-Path -Parent $dest) | Out-Null
    Invoke-WebRequest -Uri $url -OutFile $dest -UseBasicParsing -TimeoutSec 300
    Step ("got   {0}  ({1:N0} bytes)" -f (Split-Path -Leaf $dest), (Get-Item $dest).Length)
}

# Pulls one file out of a zip without unpacking the rest of it.
function Copy-FromZip($zip, $entrySuffix, $dest) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $archive = [System.IO.Compression.ZipFile]::OpenRead($zip)
    try {
        $entry = $archive.Entries | Where-Object { $_.FullName -like "*$entrySuffix" } | Select-Object -First 1
        if (-not $entry) { throw "no entry matching *$entrySuffix in $zip" }
        New-Item -ItemType Directory -Force (Split-Path -Parent $dest) | Out-Null
        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $dest, $true)
    } finally { $archive.Dispose() }
    Step ("took  {0}  ({1:N0} bytes)" -f (Split-Path -Leaf $dest), (Get-Item $dest).Length)
}

# .NET's own temp-directory API, not $env:TEMP -- that variable simply does not exist on Linux, and
# this is the one thing in this script that would otherwise be OS-conditional for no reason: both
# platforms have a real answer to "where does scratch work go" available through the same call.
$scratch = [System.IO.Path]::GetTempPath()

# --- luvi --------------------------------------------------------------------
# The runtime, and also the container: build.ps1 appends the application to a copy of this file.

$luvi = Join-Path $deps "luvi/$LUVI_ASSET"
if (Need $luvi) {
    Step "luvi $LUVI_VERSION"
    Save-Url "https://github.com/luvit/luvi/releases/download/$LUVI_VERSION/$LUVI_ASSET" $luvi
    if ($IsLinux) { & chmod +x $luvi }
}

# --- sqlite (Windows only) ---------------------------------------------------
# Linux has nothing to fetch here: ffi/sqlite.lua's ffi.load("sqlite3") resolves the system
# libsqlite3.so directly, which every mainstream distribution already ships.
#
# The download path carries a year folder that changes between releases, so it is read out of the
# machine-readable product list rather than guessed. The version itself stays pinned.

$sqlite = $null
if ($IsWindows) {
    $sqlite = Join-Path $deps 'sqlite/sqlite3.dll'
    if (Need $sqlite) {
        Step "sqlite $SQLITE_VERSION"
        $page = (Invoke-WebRequest 'https://sqlite.org/download.html' -UseBasicParsing -TimeoutSec 120).Content
        $line = $page -split "`n" | Where-Object { $_ -match "^PRODUCT,$([regex]::Escape($SQLITE_VERSION)),(\S*sqlite-dll-win-x64\S*\.zip)," }
        if (-not $line) { throw "sqlite.org no longer lists a win-x64 DLL for $SQLITE_VERSION" }
        $relative = $Matches[1]

        $zip = Join-Path $scratch 'wxl-sqlite.zip'
        Save-Url "https://sqlite.org/$relative" $zip
        Copy-FromZip $zip 'sqlite3.dll' $sqlite
        Remove-Item $zip -Force
    }
}

# --- WebView2Loader (Windows only) -------------------------------------------
# Microsoft ships this inside the SDK's NuGet package and nowhere else. Nothing to fetch on Linux:
# webview's GTK/WebKitGTK backend has no equivalent loader-indirection step at all.

$loader = $null
if ($IsWindows) {
    $loader = Join-Path $deps 'webview/WebView2Loader.dll'
    if (Need $loader) {
        Step "WebView2 SDK $WEBVIEW2_NUGET"
        $pkg = Join-Path $scratch 'wxl-webview2.nupkg'
        Save-Url ("https://api.nuget.org/v3-flatcontainer/microsoft.web.webview2/{0}/microsoft.web.webview2.{0}.nupkg" -f $WEBVIEW2_NUGET) $pkg
        Copy-FromZip $pkg 'build/native/x64/WebView2Loader.dll' $loader
        Remove-Item $pkg -Force
    }
}

# --- webview -------------------------------------------------------------------
# Tagged but never released as a binary, so this one is compiled on both platforms. On Windows,
# ffi/webview.lua binds the API that returns webview_error_t, which is 0.11 and later; it checks
# webview_version() at startup and refuses a mismatch rather than misbehaving, so a wrong tag here
# fails loudly. On Linux, its own CMake build already picks whichever GTK/WebKitGTK pair the machine
# has (webkitgtk-6.0+gtk4 first, webkit2gtk-4.1+gtk3 as the older fallback) -- nothing here chooses
# between them.

$webviewFile = if ($IsWindows) { 'webview.dll' } else { 'libwebview.so' }
$webview = Join-Path $deps "webview/$webviewFile"
if (Need $webview) {
    Step "webview $WEBVIEW_TAG (from source)"
    $needTools = if ($IsWindows) { 'git', 'cmake' } else { 'git', 'cmake', 'pkg-config' }
    foreach ($tool in $needTools) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            $toolchain = if ($IsWindows) { 'the MSVC C++ toolchain' } else { 'a C++ toolchain and GTK4 (or GTK3) + WebKitGTK dev packages' }
            throw "$tool is needed to build webview, along with $toolchain."
        }
    }

    # TEMP, and short. MSBuild warns that an output directory under the temporary directory spoils
    # incremental builds, which is true and irrelevant: this tree is built once and deleted. Putting
    # it inside the repository instead silences that warning and buys a worse problem, because
    # MSBuild's file tracker still writes paths like
    # build\CMakeFiles\CMakeScratch\TryCompile-xxxxxx\cmTC_xxxxx.dir\Debug\cmTC_xxxxx.tlog\... and a
    # checkout a few folders deep pushes those past MAX_PATH. It fails as FTK1011, which reads as a
    # broken compiler rather than as a long name. (Linux has no MAX_PATH, but the same "build once,
    # delete, never commit" reasoning still holds, so this is unconditional.)
    $work = Join-Path $scratch 'wxl-webview-build'
    if (Test-Path $work) { Remove-Item -Recurse -Force $work }

    # -Quiet only has an effect under Windows PowerShell, where output has to be buffered; on pwsh
    # these stream. Both are loud and none of it matters unless one fails: the tag is annotated so
    # git warns about it, and CMake reports the linters it did not find.
    Step '  cloning'
    Invoke-Native -What 'git clone' -Exe 'git' -Quiet -Arguments @(
        'clone', '--quiet', '--depth', '1', '--branch', $WEBVIEW_TAG,
        'https://github.com/webview/webview.git', $work)

    if (-not $IsWindows) {
        # Fixed on webview's own main branch (commit 2f26186, "Fix default size glitch and refactor
        # webkitgtk") but never shipped in a tagged release -- 0.12.0, pinned above, is a year older
        # than that fix. Without this, the GTK backend's set_size_impl unconditionally returns
        # WEBVIEW_ERROR_INVALID_ARGUMENT regardless of which hint was used, even the default case
        # that always succeeds on Windows/macOS -- confirmed against a real running client during the
        # Linux port, not read off the diff alone. Patching the pinned tag rather than moving to an
        # unreleased commit keeps everything else about this dependency exactly as pinned; drop this
        # block once a tagged release ships with the fix (check the diff still applies before
        # assuming it's needed -- an already-fixed tag will simply not match $needle below).
        Step '  patching a known 0.12.0 GTK bug (set_size always fails; fixed upstream, unreleased)'
        $webviewH = Join-Path $work 'core/include/webview/webview.h'

        # Normalised to LF on both sides before comparing, not just written as LF here: *.ps1 files
        # are forced to CRLF on checkout by this repo's own .gitattributes (needed for Windows tools
        # that care), so $needle/$replacement arrive with CRLF line endings on any real git checkout
        # regardless of what they look like in this source file -- while webview's own header, cloned
        # fresh from its own repository, is LF-only. A raw containment check between the two silently
        # never matches, on every platform, the moment this script itself is freshly checked out
        # rather than just sitting on disk already -- caught by an actual CI run failing where every
        # local test (which only ever ran against a working copy, never a fresh clone of this
        # repository) passed.
        $needle = (@'
    } else if (hints == WEBVIEW_HINT_MAX) {
      gtk_compat::window_set_max_size(GTK_WINDOW(m_window), width, height);
    }
    return error_info{WEBVIEW_ERROR_INVALID_ARGUMENT, "Invalid hint"};
  }
'@ -replace "`r`n", "`n")
        $replacement = (@'
    } else if (hints == WEBVIEW_HINT_MAX) {
      gtk_compat::window_set_max_size(GTK_WINDOW(m_window), width, height);
    } else {
      return error_info{WEBVIEW_ERROR_INVALID_ARGUMENT, "Invalid hint"};
    }
    return {};
  }
'@ -replace "`r`n", "`n")
        $content = (Get-Content $webviewH -Raw) -replace "`r`n", "`n"
        if ($content -notlike "*$needle*") {
            throw "webview $WEBVIEW_TAG's set_size_impl didn't match the expected pre-patch text -- check whether a newer tag already fixed this before pinning past it"
        }
        $content.Replace($needle, $replacement) | Set-Content $webviewH -NoNewline
    }

    # Everything that is not the library itself is turned off, and the checks are the reason this
    # list is long rather than lazy.
    #
    # webview's own clang-format and clang-tidy targets run over webview's own source, and it makes
    # them fatal when it detects CI (WEBVIEW_STRICT_CHECKS defaults to WEBVIEW_IS_CI). A runner has
    # clang-format installed and a developer's machine usually does not, so the same tag builds
    # locally and fails in CI, on a formatting opinion about a header we only ever consume. Building
    # a dependency is not the moment to enforce its authors' style.
    #
    # The static library is off for a duller reason: it is the same translation unit compiled a
    # second time, and nothing here links it.
    Step '  configuring (fetches the WebView2 headers on Windows; probes GTK/WebKitGTK on Linux)'
    $cmakeArgs = @(
        '-S', $work, '-B', "$work/build",
        '-DCMAKE_BUILD_TYPE=Release',
        '-DWEBVIEW_ENABLE_CHECKS=OFF',
        '-DWEBVIEW_ENABLE_CLANG_FORMAT=OFF',
        '-DWEBVIEW_ENABLE_CLANG_TIDY=OFF',
        '-DWEBVIEW_BUILD_SHARED_LIBRARY=ON',
        '-DWEBVIEW_BUILD_STATIC_LIBRARY=OFF',
        '-DWEBVIEW_ENABLE_PACKAGING=OFF',
        '-DWEBVIEW_INSTALL_TARGETS=OFF',
        '-DWEBVIEW_BUILD_TESTS=OFF', '-DWEBVIEW_BUILD_EXAMPLES=OFF', '-DWEBVIEW_BUILD_DOCS=OFF')
    if ($IsWindows) { $cmakeArgs += @('-A', 'x64') }
    Invoke-Native -What 'cmake configure' -Exe 'cmake' -Quiet -Arguments $cmakeArgs

    # -nodeReuse:false is not a tuning knob on Windows. MSBuild keeps its worker processes alive for
    # minutes after a build by default, and they hold on to whatever handles they inherited; a parent
    # that waits on those waits forever. Compiling one translation unit gains nothing from reuse
    # anyway. Linux's Makefile/Ninja generator has no equivalent process-reuse behaviour to disable.
    Step '  compiling (a couple of minutes, cold)'
    $buildArgs = @('--build', "$work/build", '--config', 'Release')
    if ($IsWindows) { $buildArgs += @('--', '-nodeReuse:false') }
    Invoke-Native -What 'cmake build' -Exe 'cmake' -Quiet -Arguments $buildArgs

    # Located rather than hardcoded: which subdirectory the library lands in has moved between
    # releases (Windows), and the copy this glob finds on Linux is the unversioned libwebview.so
    # symlink CMake always creates alongside the real libwebview.so.<version> file, not the
    # versioned file itself -- Get-ChildItem -Filter matches it by name either way.
    $built = Get-ChildItem "$work/build" -Recurse -Filter $webviewFile | Select-Object -First 1
    if (-not $built) { throw "the build produced no $webviewFile" }

    New-Item -ItemType Directory -Force (Split-Path -Parent $webview) | Out-Null
    Copy-Item $built.FullName $webview -Force
    Step ("built {0}  ({1:N0} bytes)" -f $webviewFile, (Get-Item $webview).Length)
    Remove-Item -Recurse -Force $work
}

Write-Host ''
Write-Host '  deps ready:'
foreach ($f in @($luvi, $sqlite, $loader, $webview) | Where-Object { $_ }) {
    Write-Host ("    {0,-46} {1,10:N0} bytes" -f (Resolve-Path -Relative $f), (Get-Item $f).Length)
}
Write-Host ''

# The exit code is stated rather than inferred. Under Windows PowerShell a script whose native
# children wrote anything to stderr can exit 1 with every step having succeeded, and git says
# "Cloning into..." there as a matter of course.
exit 0
