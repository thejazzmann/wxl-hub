# Contributing

This is short on purpose — most of what a contributor needs is already in the comments next to the
code it explains. This file covers the one thing that isn't local to any single file: the
`core.platform` contract, added when Linux support landed.

## The platform contract

Every OS-specific call in the application goes through `core.platform`, not through a scattered
`ffi.os == "Windows"` check wherever the need comes up. `core/platform/init.lua` picks one of two
implementations at require time:

```lua
local ffi = require("ffi")
return require("core.platform." .. (ffi.os == "Windows" and "windows" or "posix"))
```

`core/platform/windows.lua` and `core/platform/posix.lua` sit side by side and export the identical
shape:

| Field | Contract |
|---|---|
| `exit()` | End the process outright, no unwinding. `ExitProcess(0)` / libc `_exit(0)`. |
| `webview_library(dir)` | Return (and, on Windows, prepare the loader for) the path to the webview shared library in `dir`. |
| `window.show(hwnd, maximised)` / `.hide(hwnd)` | Show/hide the native window. |
| `window.placement(hwnd)` / `.place(hwnd, g)` | Read/apply `{x, y, w, h, maximised}`. See the Linux README section if you're touching this — GTK4 genuinely can't answer `x`/`y`. |
| `window.background(hwnd, r, g, b)` / `.icon(hwnd, path)` | Cosmetic window chrome. No-ops where the platform has no API for it (documented at the call site, not silently missing). |
| `dialog.pick_folder(owner, start, title)` | The native folder-choose dialog. Returns a path or `nil` — cancelled and failed are not distinguished. |
| `http.get(url, opts)` / `.download(url, dest, opts)` | HTTPS client. See "Adding or changing a platform function" below before touching either implementation — this one has a real security requirement attached. |
| `launcher.spawn(exe, cwd)` | Start the game client. Same return shape as `uv.spawn`: a handle, or `nil, reason`. |
| `paths.temp_dir()` / `.data_dir()` | Where scratch files and the app's own persistent data go. |

A parity check between platforms is "do `windows.lua` and `posix.lua` export the same names" — not a
search through the rest of the codebase.

## Before adding a new platform/ entry, check whether you need one

Two real cases in this codebase turned out not to need a platform split at all, even though the
Windows implementation used a Windows API:

- **Reading `Wow.exe`'s version** used `GetFileVersionInfoA`/`VerQueryValueA` on Windows, but the
  version is just bytes inside the file's own `.rsrc` resource directory — `utils/pe.lua` reads it
  directly, identically on every OS. No `platform.winver` exists; there was never a real OS-level
  difference, only a Windows-specific way of asking a platform-independent question.
- **Loading SQLite** looked Windows-specific (`SetDllDirectoryA` + an absolute path) but the actual
  Windows-only part was working around `SetDllDirectory` removing the cwd from the search path — a
  problem `ffi.load("sqlite3")` doesn't have on Linux at all, since the system library is always on
  the standard search path already. One `ffi.os == "Windows"` guard inside `ffi/sqlite.lua`, no
  `platform/` entry.

Before adding a new field to the contract, check whether the "platform difference" is real or whether
it's a Windows-specific *mechanism* for something every OS can actually do the same underlying way.

## Adding or changing a platform function

- **Match the existing implementation's contract exactly** — same inputs, same return shape, same
  cases returning `nil` vs. raising. The two files are meant to be interchangeable from any caller's
  point of view.
- **Don't weaken `platform.http`'s TLS verification**, ever, on either platform. It's set explicitly
  (not left at a library default) specifically so a future edit doesn't accidentally drop it while
  changing something else nearby.
- **Verify by actually running it**, not just by reading the diff. Every platform function in this
  codebase was added by building the real thing and checking its real effect — a window that actually
  opens, an HTTP request against a real endpoint with a real TLS certificate, a game client that
  actually launches and shows up in `ps`/`/proc`. A change that "should work" based on the API
  documentation alone is not done; several real bugs in this exact layer (wrong LuaJIT `ffi.load`
  name resolution, a symbol collision between two different builds of the same library, a path helper
  that silently wrote to the wrong directory) were only caught this way, not by review.

## Adding a third platform

`webview` and Luvi both already ship macOS builds, so a `core/platform/macos.lua` (or a further split
inside `posix.lua`, if the POSIX-shared pieces stay identical) is the natural next step — but this
has not been attempted or tested. Treat "it should just work, the pieces exist upstream" as a
hypothesis to verify, the same way Linux support started as one, not as a conclusion.
