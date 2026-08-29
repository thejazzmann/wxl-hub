# Builds wxl-hub(.exe): a luvi binary with the application zipped onto the end.
#
# Only what the app needs is staged. Bundling the repo as-is would pull in deps\luvi (the runtime we
# are already using as the container) and, on Windows, the .lib files nothing loads.
#
#   .\build.ps1              -> build/wxl-hub(.exe)
#   .\build.ps1 -Compile     -> bytecode-compiled, smaller and faster to start
#   .\build.ps1 -Run         -> build, then launch it
#
# -Release is what the build calls itself. The launcher compares that against the newest published
# release to decide whether to install it, so a build left at the default advertises itself as dev.
#
# Cross-platform (pwsh 7+, Windows or Linux) since the Linux port, 2026-08-29. The parts that
# genuinely differ are the icon/GUI-subsystem PE surgery (Windows-only: there is no such format to
# edit on an ELF output) and which native libraries get staged; everything else -- staging the
# application itself, invoking luvi, reporting the result -- is identical either way.

param(
    [switch]$Compile,
    [switch]$Run,

    # The version this build calls itself. CI passes the tag; a developer has no reason to.
    [string]$Release = 'dev'
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root

. (Join-Path $root 'scripts/Native.ps1')

$luviAsset = if ($IsLinux) { 'luvi-Linux-x86_64-luajit-regular' } else { 'luvi-Windows-amd64-luajit-regular.exe' }
$luvi = Join-Path $root "deps/luvi/$luviAsset"
if (-not (Test-Path $luvi)) { throw "missing luvi: $luvi (run scripts/Get-Deps.ps1 first)" }

if ($IsWindows) {
Add-Type -Namespace Win32 -Name Res -MemberDefinition @'
[DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
public static extern IntPtr BeginUpdateResource(string pFileName, bool bDeleteExistingResources);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool UpdateResource(IntPtr hUpdate, IntPtr lpType, IntPtr lpName,
                                         ushort wLanguage, byte[] lpData, uint cbData);
[DllImport("kernel32.dll", SetLastError=true)]
public static extern bool EndUpdateResource(IntPtr hUpdate, bool fDiscard);
'@
}

# Writes RT_ICON + RT_GROUP_ICON into a PE. Windows only: there is no equivalent resource section on
# an ELF binary, and a Linux desktop points at an icon file by path (see the .desktop block below)
# rather than embedding one in the executable at all.
#
# This must run on a plain luvi binary, never on the finished bundle: UpdateResource rewrites the
# section table and moves the end of the file, and luvi's zip is appended there and located from the
# end. Patching after the append would leave an executable whose bundle can no longer be found.
function Set-ExeIcon($exe, $icoPath) {
    $ico = [System.IO.File]::ReadAllBytes($icoPath)
    $count = [BitConverter]::ToUInt16($ico, 4)

    $h = [Win32.Res]::BeginUpdateResource($exe, $false)
    if ($h -eq [IntPtr]::Zero) { throw "BeginUpdateResource failed on $exe" }

    $grp = New-Object System.IO.MemoryStream
    $gw  = New-Object System.IO.BinaryWriter($grp)
    $gw.Write([UInt16]0); $gw.Write([UInt16]1); $gw.Write([UInt16]$count)

    for ($i = 0; $i -lt $count; $i++) {
        $e   = 6 + 16 * $i
        $len = [BitConverter]::ToUInt32($ico, $e + 8)
        $off = [BitConverter]::ToUInt32($ico, $e + 12)
        $img = New-Object byte[] $len
        [Array]::Copy($ico, $off, $img, 0, $len)

        if (-not [Win32.Res]::UpdateResource($h, [IntPtr]3, [IntPtr]($i + 1), 0, $img, $len)) {
            throw "UpdateResource RT_ICON $($i + 1) failed"
        }
        # GRPICONDIRENTRY is the directory entry minus its 4-byte offset, plus a 2-byte resource id.
        $gw.Write($ico[$e]); $gw.Write($ico[$e + 1]); $gw.Write($ico[$e + 2]); $gw.Write($ico[$e + 3])
        $gw.Write([BitConverter]::ToUInt16($ico, $e + 4))
        $gw.Write([BitConverter]::ToUInt16($ico, $e + 6))
        $gw.Write([UInt32]$len)
        $gw.Write([UInt16]($i + 1))
    }
    $gw.Flush()
    $grpBytes = $grp.ToArray()
    if (-not [Win32.Res]::UpdateResource($h, [IntPtr]14, [IntPtr]1, 0, $grpBytes, $grpBytes.Length)) {
        throw "UpdateResource RT_GROUP_ICON failed"
    }
    $gw.Dispose()
    if (-not [Win32.Res]::EndUpdateResource($h, $false)) { throw "EndUpdateResource failed" }
}

# Flips the PE subsystem to WINDOWS_GUI so no console appears. Windows only, for the same reason as
# Set-ExeIcon above.
#
# A two-byte in-place write, which is why it is safe to do after the zip has been appended: nothing
# moves and no offset changes.
function Set-ExeGuiSubsystem($exe) {
    $fs = [System.IO.File]::Open($exe, 'Open', 'ReadWrite')
    try {
        $br = New-Object System.IO.BinaryReader($fs)
        $fs.Position = 0x3C
        $peOffset = $br.ReadUInt32()
        $fs.Position = $peOffset
        if ($br.ReadUInt32() -ne 0x00004550) { throw "not a PE file: $exe" }

        # Subsystem sits at OptionalHeader + 0x44 in PE32+ (COFF header is 20 bytes after the sig).
        $subsystemAt = $peOffset + 4 + 20 + 0x44
        $fs.Position = $subsystemAt
        $before = $br.ReadUInt16()
        $fs.Position = $subsystemAt
        $bw = New-Object System.IO.BinaryWriter($fs)
        $bw.Write([UInt16]2)
        $bw.Flush()
        return $before
    } finally { $fs.Dispose() }
}

# The Linux equivalent of "no console, a real icon, findable from a menu": a .desktop file pointing
# at the built binary and a plain PNG (no PE resource section to embed one into, and no reason to --
# freedesktop icon lookup works by path/theme name, not by asking the executable). Not installed
# anywhere by this script; that is a packaging-step decision, not a build one.
function Write-DesktopFile($binPath, $iconPath, $dest) {
    $lines = @(
        '[Desktop Entry]',
        'Type=Application',
        'Name=WarcraftXL Hub',
        "Exec=$binPath",
        "Icon=$iconPath",
        'Terminal=false',
        'Categories=Game;'
    )
    Set-Content -Path $dest -Value $lines -Encoding utf8 -NoNewline:$false
}

$stage = Join-Path $root 'build/stage'
$out   = Join-Path $root ("build/wxl-hub" + $(if ($IsWindows) { '.exe' } else { '' }))

if (Test-Path (Join-Path $root 'build')) { Remove-Item -Recurse -Force (Join-Path $root 'build') }
New-Item -ItemType Directory -Force $stage | Out-Null

# A build stamp doubles as the unpack directory name, so two builds never share a cache. It is not
# the release version and cannot be: two builds of 0.1.0 have to stay apart on disk.
$version = Get-Date -Format 'yyyyMMdd-HHmmss'
Set-Content -Path (Join-Path $stage 'VERSION') -Value $version -Encoding ascii -NoNewline

# The other half of the identity: the release this build calls itself, as opposed to the folder it
# unpacks into. This is what a person reads and what the launcher compares.
Set-Content -Path (Join-Path $stage 'RELEASE') -Value $Release -Encoding ascii -NoNewline

function Stage($relative) {
    $src = Join-Path $root $relative
    $dst = Join-Path $stage $relative
    if (-not (Test-Path $src)) { throw "missing: $relative" }
    New-Item -ItemType Directory -Force (Split-Path -Parent $dst) | Out-Null
    Copy-Item $src $dst -Recurse -Force
}

Stage 'main.lua'
Stage 'core'
Stage 'ffi'
Stage 'utils'
Stage 'modules'
Stage 'views'
Stage 'assets'
Stage 'deps/lua'
Stage 'deps/htmx/htmx.min.js'

# Native libraries ride inside the zip and are written out on first launch; LoadLibrary/dlopen cannot
# read them from an archive. Windows stages three; Linux only ever needed to fetch one of them in the
# first place (see scripts/Get-Deps.ps1's own comments on why sqlite and WebView2Loader are
# Windows-only dependencies, not just Windows-only staging here).
if ($IsWindows) {
    Stage 'deps/webview/webview.dll'
    Stage 'deps/webview/WebView2Loader.dll'
    Stage 'deps/sqlite/sqlite3.dll'
} else {
    Stage 'deps/webview/libwebview.so'
}

# Development leftovers must never ship.
Get-ChildItem $stage -Recurse -Include *.db, *.db-wal, *.db-shm | Remove-Item -Force

# luvi copies the binary it is *running as* to make the output, so the icon has to be on that copy
# (Windows) before the zip is appended.
$branded = Join-Path $root ("build/luvi-branded" + $(if ($IsWindows) { '.exe' } else { '' }))
Copy-Item $luvi $branded -Force
if ($IsWindows) { Set-ExeIcon $branded (Join-Path $root 'assets/logo.ico') }
if ($IsLinux)   { & chmod +x $branded }

$luviArgs = @($stage, '--output', $out)
if ($Compile) { $luviArgs += '--compile' }

# Quiet: luvi lists every file it zips, which is a hundred lines nobody reads unless it fails.
Invoke-Native -What 'luvi' -Exe $branded -Arguments $luviArgs -Quiet
Remove-Item $branded -Force
if ($IsLinux) { & chmod +x $out }

$was = if ($IsWindows) { Set-ExeGuiSubsystem $out } else { $null }

if ($IsLinux) {
    $desktopPath = Join-Path $root 'build/wxl-hub.desktop'
    Write-DesktopFile $out (Join-Path $root 'assets/logo.png') $desktopPath
}

$size = (Get-Item $out).Length
Write-Output ''
Write-Output ("  {0}" -f $out)
Write-Output ("  {0:N1} MB   build {1}   release {2}" -f ($size / 1MB), $version, $Release)

if ($IsWindows) {
    Write-Output ("  icon embedded, subsystem {0} -> 2 (GUI, no console)" -f $was)
    Write-Output ''
    Write-Output '  One file, two roles, told apart by where it runs from. Kept where the user put it,'
    Write-Output '  it is the launcher; written by that launcher to'
    Write-Output '  %LOCALAPPDATA%\WarcraftXL\hub\bin\hub.exe, it is the hub.'
    Write-Output ''
    Write-Output ("  Either way it unpacks to %LOCALAPPDATA%\WarcraftXL\hub\{0}\ and runs from" -f $version)
    Write-Output '  there. With no console attached, both write to hub.log one level above that.'
} else {
    Write-Output ("  {0}  (a .desktop file pointing at it, for a menu entry)" -f (Split-Path -Leaf $desktopPath))
    Write-Output ''
    Write-Output '  Same one-file, two-role split as Windows: kept where the user put it, it is the'
    Write-Output '  launcher; written by that launcher to $XDG_DATA_HOME/WarcraftXL/hub/bin/hub, it is'
    Write-Output '  the hub (falling back to ~/.local/share when XDG_DATA_HOME is unset).'
    Write-Output ''
    Write-Output ("  Either way it unpacks to that same directory's {0}/ and runs from there." -f $version)
    Write-Output '  Both write to hub.log one level above that.'
}

if ($Run) { & $out }

exit 0
