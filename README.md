<div align="center">

<img src="assets/logo.png" width="96" alt="">

# wxl-hub

**The desktop front door to WarcraftXL.** An extension store, a profile manager and a game launcher,
with a developer side that drives the asset pipeline without a terminal.

[![build](https://github.com/thejazzmann/wxl-hub/actions/workflows/build.yml/badge.svg)](https://github.com/thejazzmann/wxl-hub/actions/workflows/build.yml)
[![license](https://img.shields.io/badge/license-GPL--3.0--or--later-blue)](LICENSE)
![platform](https://img.shields.io/badge/platform-Windows%2010%2F11%20%7C%20Linux-lightgrey)
![javascript](https://img.shields.io/badge/hand--written%20JS-0%20lines-brightgreen)

Think Vortex, scoped to WarcraftXL, and written entirely in Lua.

</div>

## What it does

- **Browse and install extensions.** The catalogue is read from GitHub at every launch: one search
  for the `wxl-modules` topic, then that repository's own `wxl.json`. Installing unpacks a release
  asset into `Extensions\<id>\` and records every file it wrote.
- **Keep them straight.** The library shows what is deployed, at which version, and whether the
  catalogue has moved past it. Turning a module off renames its folder so the core skips it, because
  a column claiming something the core disagrees with is not a switch.
- **Launch the game.** From the folder the active profile points at, with the client's own cache
  cleared first if you asked for that.
- **Profiles.** A profile owns the client you launch and the paths that go with it. Everything that
  describes you rather than a client follows you across all of them.
- **Say what is happening.** Downloads report a real rate and a real remaining time, and anything
  that finished while you were on another page is waiting in the notification centre.

## Why not Electron

An Electron shell ships around 150 MB of Chromium per app. `wxl-hub` renders through **WebView2** on
Windows (already present on 10 and 11) and **WebKitGTK** on Linux — both system-provided, so the
whole application is one LuaJIT executable plus a small handful of shared libraries either way. The
interface is HTML and CSS driven by **htmx**, which means **no Node, no npm,** **no bundler and no
hand-written JavaScript** in the toolchain. Every line of application logic is Lua.

The two functions in `views/layout.etlua` are the exception that proves it: one scrolls a rail, the
other opens the native folder dialog. Neither holds state and neither talks to the server.

## The store has no server

There is no registry to run and no account to create. A repository joins the catalogue by carrying
the GitHub topic `wxl-modules` and a `wxl.json` at its root:

```jsonc
{
  "manifest": 1,
  "extension": {
    "id": "wxl-modern-adt",
    "version": "1.0.0",
    "abi": "1.1",
    "entry": "wxl-modern-adt.dll",
    "hooks": [ { "target": "Adt.TileAreaLoad" } ]
  },
  "deploy": { "mode": "release", "match": "*.zip" },
  "listing": {
    "title": "Modern ADT",
    "tagline": "Reads split terrain tiles straight into the client.",
    "description": "store/description.md",
    "cover": "store/cover.png"
  }
}
```

No manifest, no listing. Without one there is no id, no version and no statement of what installing
it would do, so the card could only be a name and a guess.

`deploy.mode` says where the binary comes from: `release` picks an asset off the latest GitHub
release, `shipped` takes a path committed in the repository, and `source` means the module is built
locally against a wxl-core checkout and the hub will not pretend otherwise.

Every path in a listing is repo-relative and validated before it becomes a URL. A manifest can point
at a file in its own repository and nowhere else, because listing content renders in the same
document that holds the hub's session token.

## Running it

Windows and Linux both, from the same scripts — see [Linux](#linux) below for what that actually
took and what's still different between the two.

```powershell
.\scripts\Get-Deps.ps1  # fetch the pinned runtime + build webview from source, once
.\run.ps1               # from source, templates re-read as you edit them
.\build.ps1             # -> build\wxl-hub(.exe), a single file
.\build.ps1 -Compile    # bytecode-compiled: smaller, faster to start
.\build.ps1 -Run        # build, then launch it
```

(`pwsh` on Linux; the commands themselves don't change — `./build.ps1`, same flags, forward slashes
work on both.)

The build appends the application to a luvi binary as a zip, and, on Windows, stamps the icon and
flips the PE subsystem so no console appears — there's no equivalent binary surgery on an ELF output,
so the Linux build writes a `.desktop` file alongside it instead. On first launch the executable
unpacks itself under `%LOCALAPPDATA%\WarcraftXL\hub\<version>\` (Windows) or
`$XDG_DATA_HOME/WarcraftXL/hub/<version>/`, falling back to `~/.local/share` (Linux), and runs from
there, because a DLL/shared library cannot be loaded out of an archive and the worker thread cannot
read the bundle at all.

## Linux

### In plain terms

WarcraftXL Hub — the app itself, the window with the store and your extension list — now runs as a
normal Linux program. You don't need Windows, and you don't need Wine just to open the Hub and browse
or install extensions.

World of Warcraft is still a Windows game, though, so actually **launching the game** still goes
through Wine (or Proton, if you're a Steam/Lutris person — same underlying idea). Most Linux WoW
players already have one of those set up. The Hub doesn't set it up for you yet; it just needs to be
told which one to use, with one setting (below).

What you need, in short:
- A couple of graphics libraries most Linux desktops already have (one command to install if not,
  below).
- Wine already installed and working — or [umu-launcher](https://github.com/Open-Wine-Components/umu-launcher),
  the same tool Lutris/Heroic/Bottles use, if you'd rather the Hub manage that side for you.
- That's it. Build it, run it, point it at your client the same way you would on Windows.

### The technical version

The application is unchanged Lua across both platforms — every OS-specific call lives behind one
small interface, `core.platform`, dispatched once via LuaJIT's own `ffi.os`. `core/platform/windows.lua`
and `core/platform/posix.lua` sit side by side, same function names, so a parity check between the two
platforms is "do these two files export the same things", not a hunt through the codebase for
scattered conditionals. Extending this to a third OS (`webview` and luvi both already have macOS
builds) is one more file with the same shape, not a redesign.

What that interface actually covers:

- **Window chrome.** Size and maximised state are real (`gtk_widget_get_width/height`,
  `gtk_window_maximize`). Position is a fixed `(0, 0)` placeholder — GTK4 removed
  `gtk_window_get_position`/`move` outright, because on Wayland the compositor owns placement and
  there is no cross-compositor way for an app to ask "where am I". Per-window icon and a custom
  background colour are no-ops for the same reason: GTK4 dropped `gtk_window_set_icon*`, and a solid
  background needs a CSS provider wired to the window's style context rather than a one-line call.
  Cosmetic, not load-bearing — see [Known differences](#known-differences-from-windows).
- **The folder picker.** GTK's modern `GtkFileDialog` (not the deprecated `GtkFileChooserNative`),
  which is async-only — GTK4 removed the old synchronous `gtk_native_dialog_run()` — bridged back to
  a synchronous call with a nested `GMainLoop`, the same technique GTK3's own `gtk_dialog_run()` used
  internally.
- **SQLite.** Nothing to vendor: `ffi.load("sqlite3")` resolves the system `libsqlite3.so` directly.
- **HTTP**, over `libcurl` rather than WinHTTP. TLS certificate verification is explicit and always
  on — not merely left at curl's default. One real wrinkle worth knowing if you ever touch this file:
  it loads `libcurl` via `dlopen(..., RTLD_DEEPBIND)`, not a plain load. The Luvi runtime this app
  ships on statically bundles its own OpenSSL for `lua-openssl`, and without `RTLD_DEEPBIND` that
  build's symbols shadow the dynamically-loaded system OpenSSL libcurl actually needs — same version
  number, different build, and the result isn't a crash, it's TLS silently failing. `RTLD_DEEPBIND`
  makes curl's own calls resolve against its own linked dependencies instead of the process-wide table.
- **Launching the client.** `Wow.exe` is a Windows binary either way, so this runs it under
  Wine/Proton: [umu-launcher](https://github.com/Open-Wine-Components/umu-launcher) if it's on `PATH`
  (the tool Lutris adopted as its default Proton-GE manager, also used by Heroic and Bottles), falling
  back to a bare `wine` invocation otherwise. There's no settings screen yet for which Wine prefix to
  use, so it's read from the `WXL_WINEPREFIX` environment variable — the same
  env-var-as-placeholder-setting convention already used for `WXL_SQLITE_DIR`/`WXL_WEBVIEW_DIR`
  elsewhere in this codebase. Not set, and the launch fails with a clear reason rather than a guess.

**Build dependencies** beyond what `scripts/Get-Deps.ps1` fetches for you: a C++ toolchain, `cmake`,
`pkg-config`, and either GTK4 + WebKitGTK 6.0 or the older GTK3 + WebKit2GTK 4.1 pairing (`webview`'s
own build picks whichever is installed — not a choice this app makes). On Debian/Ubuntu:

```sh
sudo apt install libgtk-4-dev libwebkitgtk-6.0-dev libcurl4-openssl-dev cmake pkg-config
```

### Known differences from Windows

| | Windows | Linux |
|---|---|---|
| Window position, saved/restored | Yes | No — pinned at `(0, 0)`; see above |
| Window icon / custom background | Yes | No-op; GTK4 has no per-window API for either |
| Game launch | Direct process | Wine/Proton, via `umu-launcher` or `wine` |
| Wine prefix selection | — | `WXL_WINEPREFIX` env var; no settings UI yet |
| `umu-launcher` path | — | Written and reviewed; not yet run-tested on real hardware with `umu-launcher` installed — only the `wine` fallback has been proven live so far |

Contributing to the platform layer (fixing one of the above, or adding a third OS)? See
[CONTRIBUTING.md](CONTRIBUTING.md).

## How it is put together

```
main.lua              entry point: unpack if bundled, then start
core/                 the framework, and the only code that knows about more than one module
  app.lua             wiring, the two threads, the routes that live in the shell
  server.lua          HTTP on 127.0.0.1, token-gated, nothing else may speak to it
  router.lua          /store/:id patterns, most-specific-first
  modules.lua         discovery, migrations, mounting
  mediator.lua        how modules reach each other without knowing each other
  view.lua            etlua, scoped per module
  page.lua            the shell, and the content security policy
  jobs.lua            background work on libuv's threadpool, and its progress
  install.lua         download, stage, verify, swap
  manifest.lua        parse and validate wxl.json, never raising on author input
  platform/           windows.lua / posix.lua behind one contract; see Linux, below
ffi/                  sqlite3, HTTP, webview, the folder dialog, version resources —
                      the OS-specific half of each lives in core/platform/ now
modules/<id>/         module.lua, routes.lua, views/, migrations/, models/
views/                shared partials
```

A module is a directory. The loader reads its declaration, applies its migrations, lets it register
routes and adds it to the navigation; adding a feature is dropping a folder in. Nothing holds a list
of what exists, which is why `parked = true` in a `module.lua` takes a page out of the app without a
single other file learning about it.

Modules never import each other. They publish capabilities and fill in collection points:

```lua
mediator.provide("catalogue.get", function(id) return cat().get(id) end)
mediator.contribute("home.section", { id = "store", order = 20, render = rail })

local row = mediator.ask("catalogue.get", id)   -- nil when no store is installed
```

`ask` returns nil when nothing provides the name, so a hub with the store removed still lists what
you have installed rather than raising. That is the whole point: the home page does not know the
store exists, and the core does not know profiles do.

## License

GPL-3.0-or-later, matching the rest of WarcraftXL. See [LICENSE](LICENSE).
