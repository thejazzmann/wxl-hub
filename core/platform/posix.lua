--[[
  Linux (and, incidentally, macOS via the same GTK-less no-ops) implementation of the
  core.platform contract. Added for the native-Linux port, 2026-08-29.

  webview's own build already resolves whichever GTK/WebKitGTK pair is installed (GTK4+webkitgtk-6.0,
  or the GTK3+webkit2gtk-4.1 fallback — see cmake/webview.cmake upstream); this file only needs GTK's
  window functions, which have the same names and signatures across both.

  Two of Windows' four window-chrome operations are real gaps here, not oversights:

  * Window **position** save/restore has no portable GTK4 replacement. GTK4 removed
    gtk_window_get_position/move outright — deliberately, because Wayland compositors (not the
    application) own window placement, and there is no cross-compositor way for an app to ask "where
    am I" or "put me there". Size and maximised state are still real and saved below; position is
    reported as a fixed (0, 0) sentinel rather than faked with an X11-only escape hatch that would
    silently do nothing under Wayland — core/ui/geometry.lua requires x/y/w/h as real numbers with no
    per-platform allowance, so this is what keeps size/maximised restore genuinely working instead of
    every save silently failing (or throwing — see window.placement's own comment for the exact crash
    a first version of this hit).
  * Per-window **icon** and **background colour** have no GTK4 API either — GTK4 dropped
    gtk_window_set_icon* in favour of desktop-file/icon-theme icons, and a solid background needs a
    CSS provider wired to the window's style context, not a one-line call. Both are cosmetic, not
    load-bearing, so they're no-ops here rather than half-implemented. Tracked in PARITY.md, not
    silently dropped.
]]

local ffi = require("ffi")
local uv  = require("uv")

ffi.cdef [[
void gtk_window_set_default_size(void *window, int width, int height);
void gtk_window_maximize(void *window);
void gtk_window_unmaximize(void *window);
int  gtk_window_is_maximized(void *window);
void gtk_widget_set_visible(void *widget, int visible);
int  gtk_widget_get_width(void *widget);
int  gtk_widget_get_height(void *widget);

/*
  GtkFileDialog (GTK >= 4.10), not the older GtkFileChooserNative: that one is deprecated in this
  GTK version and slated for removal, and GtkFileDialog is what replaces it. Both are asynchronous
  only — GTK4 removed the old synchronous gtk_native_dialog_run() outright — so pick_folder() below
  bridges it back to the synchronous shape ffi/folderpick.lua's callers expect with a nested
  GMainLoop. That is not a hack: GLib explicitly documents recursive main-loop iteration as the
  supported way to implement a modal dialog, and it is how GTK3's own gtk_dialog_run() worked
  internally.
*/
typedef void (*wxl_gasync_cb_t)(void *source, void *res, void *user_data);

void *gtk_file_dialog_new(void);
void  gtk_file_dialog_set_title(void *self, const char *title);
void  gtk_file_dialog_set_initial_folder(void *self, void *folder);
void  gtk_file_dialog_select_folder(void *self, void *parent, void *cancellable,
                                     wxl_gasync_cb_t callback, void *user_data);
void *gtk_file_dialog_select_folder_finish(void *self, void *result, void **error);

void *g_file_new_for_path(const char *path);
char *g_file_get_path(void *file);
void  g_object_unref(void *object);
void  g_free(void *mem);
void  g_error_free(void *error);

void *g_main_loop_new(void *context, int is_running);
void  g_main_loop_run(void *loop);
void  g_main_loop_quit(void *loop);
void  g_main_loop_unref(void *loop);
]]

-- Explicit SONAMEs, not the bare "gio-2.0"-style names: LuaJIT's ffi.load only appends "lib"/".so"
-- around a name with no dot in it, and silently skips the ".so" the moment a version number puts a
-- dot in the name — "gio-2.0" resolves to "libgio-2.0" with no extension at all and fails to load.
local gtk  = ffi.load("gtk-4")
local gio  = ffi.load("libgio-2.0.so.0")
local gobj = ffi.load("libgobject-2.0.so.0")
local glib = ffi.load("libglib-2.0.so.0")

ffi.cdef [[ void _exit(int status); ]]

local M = {}

--- Same contract as core/platform/windows.lua's M.exit(): end the process outright, no unwinding.
--- libc's _exit() is the POSIX equivalent of ExitProcess() here — it skips atexit handlers and stdio
--- flushing the same way, and needs no ffi.load: libc is always in the process's default symbol
--- table, which is what ffi.C resolves against on POSIX. (Windows' ffi.C reaches the host
--- executable's own imports instead, which is the only reason ExitProcess works unqualified over
--- there without its own ffi.load("kernel32") — a different mechanism landing on the same call
--- shape, not the same mechanism.)
function M.exit()
  ffi.C._exit(0)
end

--[[
  Where scratch files and the hub's own persistent data go, added for the Linux port (2026-08-29) —
  see core/platform/windows.lua's matching comment for the five (plus two) call sites this replaces.
  Standard POSIX/XDG conventions, not invented: TMPDIR is the POSIX environment variable for "the
  temp directory", falling back to /tmp same as every other POSIX tool; XDG_DATA_HOME (falling back to
  ~/.local/share) is the XDG Base Directory Specification's answer to "where does an application's own
  persistent, non-config data go" — the same category LOCALAPPDATA answers on Windows.
]]
local paths_ns = {}
M.paths = paths_ns

function paths_ns.temp_dir()
  return os.getenv("TMPDIR") or "/tmp"
end

function paths_ns.data_dir()
  return os.getenv("XDG_DATA_HOME") or (os.getenv("HOME") .. "/.local/share")
end

--- No DLL-search-path dance needed: the .so resolves its own dependencies (GTK, WebKitGTK, ...)
--- through the normal system linker, not a side-by-side loader file the way WebView2Loader.dll is.
function M.webview_library(dir)
  return dir .. "/libwebview.so"
end

--[[
  Starting the client, added for the Linux port (2026-08-29). This is the one genuinely new subsystem
  in the whole port, not a translation of anything Windows already did: Wow.exe is a Windows binary,
  so running it here means running it under Wine/Proton, and nothing about that has an equivalent to
  carry over from core/game/launch.lua's plain uv.spawn.

  umu-launcher (Open-Wine-Components/umu-launcher) is preferred over a bare `wine` invocation because
  it is what the rest of the Linux gaming ecosystem actually converged on: Lutris made it the default
  Proton-GE manager in February 2026, and Heroic and Bottles are built on it too. Using it means
  reusing already-standardized Proton-version/prefix handling instead of this app maintaining its own.
  A bare `wine` is the fallback for a machine without umu installed, against whatever prefix
  WINEPREFIX already names.

  The prefix itself has no settings screen yet — this app has no concept of "which Wine prefix" at
  all before this — so it is read from WXL_WINEPREFIX, the same env-var-as-placeholder-setting
  convention already used elsewhere in this codebase (WXL_SQLITE_DIR, WXL_WEBVIEW_DIR) for exactly
  this "real setting, no UI for it yet" situation. Without it, spawn() reports why rather than
  guessing at a prefix nobody chose.
]]
local tools = require("core.game.tools")

local launcher_ns = {}
M.launcher = launcher_ns

--- Every real environment variable, plus WINEPREFIX (and GAMEID, for umu) layered on top. uv.spawn's
--- own `env` option replaces the child's whole environment rather than extending the parent's, and
--- Wine needs a real PATH/HOME/DISPLAY/XDG_RUNTIME_DIR to do anything at all — dropping those would
--- trade "wrong prefix" for "doesn't start", not fix anything.
local function wine_env(prefix, extra)
  local out = {}
  for k, v in pairs(uv.os_environ()) do out[#out + 1] = k .. "=" .. v end
  out[#out + 1] = "WINEPREFIX=" .. prefix
  for k, v in pairs(extra or {}) do out[#out + 1] = k .. "=" .. v end
  return out
end

function launcher_ns.spawn(exe, cwd)
  local prefix = os.getenv("WXL_WINEPREFIX")
  if not prefix then
    return nil, "no Wine prefix configured (set WXL_WINEPREFIX)"
  end

  local cmd, args, env
  local umu = tools.which("umu-run")
  if umu then
    cmd, args = umu, { exe }
    env = wine_env(prefix, { GAMEID = "umu-default" })
  else
    local wine = tools.which("wine")
    if not wine then return nil, "neither umu-run nor wine is installed" end
    cmd, args = wine, { exe }
    env = wine_env(prefix)
  end

  return uv.spawn(cmd, {
    args     = args,
    cwd      = cwd,
    env      = env,
    detached = true,
    stdio    = { nil, nil, nil },
  }, function() end)
end

local window = {}
M.window = window

function window.show(hwnd, maximised)
  if hwnd == nil then return end
  gtk.gtk_widget_set_visible(hwnd, 1)
  if maximised then gtk.gtk_window_maximize(hwnd) end
end

function window.hide(hwnd)
  if hwnd ~= nil then gtk.gtk_widget_set_visible(hwnd, 0) end
end

--- Size and maximised state are real; x/y are a fixed (0, 0) sentinel, not the window's actual
--- position — see the file header for why GTK4 genuinely has no getter for that. core/ui/geometry.lua
--- treats all five fields as required numbers (it has no other caller, Windows always has real ones),
--- so this pins the two that can't be known instead of returning them as nil, which is what actually
--- crashed here the first time this shipped: geometry.lua:49 does `g.w < MIN_W` unconditionally,
--- so a missing w (not just a missing x/y) took the whole save path down, not merely "position didn't
--- restore." Restoring a saved size to (0, 0) just leaves the window wherever the window manager's own
--- default placement puts it — a real behavior difference, not a crash, and the one available under
--- Wayland regardless of what this file does.
function window.placement(hwnd)
  if hwnd == nil then return nil end
  return {
    x = 0, y = 0,
    w = gtk.gtk_widget_get_width(hwnd),
    h = gtk.gtk_widget_get_height(hwnd),
    maximised = gtk.gtk_window_is_maximized(hwnd) ~= 0,
  }
end

function window.place(hwnd, g)
  if hwnd == nil or not g then return end
  if g.w and g.h then gtk.gtk_window_set_default_size(hwnd, g.w, g.h) end
  if g.maximised then gtk.gtk_window_maximize(hwnd) else gtk.gtk_window_unmaximize(hwnd) end
end

--- No-op: see the file header. Not a load-bearing feature.
function window.background(_hwnd, _r, _g, _b) end

--- No-op: see the file header. Not a load-bearing feature.
function window.icon(_hwnd, _path) end

--[[
  HTTPS client over libcurl, added for the Linux port (2026-08-29).

  Not a byte-for-byte translation of core/platform/windows.lua's WinHTTP version — same contract
  (get/download taking the same opts, returning the same shape), different underlying model (one
  curl_easy_perform() call per request rather than WinHTTP's open/send/receive/read steps).

  TLS certificate verification is left on deliberately and explicitly (CURLOPT_SSL_VERIFYPEER/
  VERIFYHOST set to their secure values below, not just left at curl's already-secure defaults) — this
  is a hard requirement from the fork/port plan, not a default to drift away from later. No CA bundle
  to vendor either: curl on every mainstream Linux distribution is built with a compiled-in default CA
  path (e.g. /etc/ssl/certs/ca-certificates.crt on Debian/Ubuntu), the same "nothing to ship, nothing
  to keep current" property WinHTTP's system store gave the Windows side.

  Global init: curl_global_init() is documented as not thread-safe against other threads already using
  libcurl. This app only ever calls into platform.http from the single background worker thread
  core/app.lua spawns for its HTTP server and job queue (verified by reading every require("ffi.winhttp")
  call site — core/extensions/{install,boot}.lua, core/launcher.lua, modules/workspace/models/deploy.lua
  — all of it runs on that one thread, never the main UI thread), so there is no real concurrent-init
  hazard to guard against here.
]]

ffi.cdef [[
typedef struct curl_slist curl_slist;
typedef unsigned long wxl_curl_size_t;
typedef wxl_curl_size_t (*wxl_curl_write_cb)(char *ptr, wxl_curl_size_t size,
                                              wxl_curl_size_t nmemb, void *userdata);

void *dlopen(const char *filename, int flag);
void *dlsym(void *handle, const char *symbol);
char *dlerror(void);
]]

--[[
  Loaded via raw dlopen()/dlsym() with RTLD_DEEPBIND, not a plain ffi.load("curl") — found the hard
  way, verified with strace, not guessed: the luvi runtime this app ships on statically bundles its
  own OpenSSL 3.0.14 (for lua-openssl), and that build's symbols end up in the process's global scope
  because the main executable itself exports them. A plain dlopen (what ffi.load does) resolves
  libcurl's internal calls into *that* copy instead of the dynamically-loaded system libssl/libcrypto
  it actually linked against — same version number, different build, and the result isn't a crash,
  it's TLS silently failing before ever touching the filesystem (curl_easy_perform returns
  CURLE_SSL_CACERT for the system's own real, readable CA bundle, and strace shows it never even
  attempts to open the file). RTLD_DEEPBIND tells the loader to let libcurl's own calls resolve
  against its own dependencies first, which is exactly what a symbol collision like this needs.
]]
local RTLD_NOW, RTLD_DEEPBIND = 0x2, 0x8

local curl_handle = ffi.C.dlopen("libcurl.so.4", RTLD_NOW + RTLD_DEEPBIND)
if curl_handle == nil then
  error("platform: dlopen(libcurl.so.4) failed: " .. ffi.string(ffi.C.dlerror()))
end

local function curl_sym(name, ctype)
  local addr = ffi.C.dlsym(curl_handle, name)
  if addr == nil then error("platform: libcurl is missing expected symbol " .. name) end
  return ffi.cast(ctype, addr)
end

local curl_global_init    = curl_sym("curl_global_init", "void(*)(long)")
local curl_easy_init      = curl_sym("curl_easy_init", "void*(*)(void)")
local curl_easy_cleanup   = curl_sym("curl_easy_cleanup", "void(*)(void*)")
local curl_easy_perform   = curl_sym("curl_easy_perform", "int(*)(void*)")
local curl_easy_strerror  = curl_sym("curl_easy_strerror", "const char*(*)(int)")
local curl_slist_append   = curl_sym("curl_slist_append", "curl_slist*(*)(curl_slist*, const char*)")
local curl_slist_free_all = curl_sym("curl_slist_free_all", "void(*)(curl_slist*)")

curl_global_init(3) -- CURL_GLOBAL_DEFAULT

-- curl_easy_setopt/getinfo are true C varargs, which the FFI cannot call directly with the right
-- argument width for every option. Reinterpreting the same symbol as several fixed-arity function
-- pointers is the standard way around that: the underlying calling convention for the first three
-- pointer/integer-class arguments is identical whether the callee's own prototype says "..." or not,
-- so each cast below is a real, correct call shape for the option it is used with, not a guess that
-- happens to work.
local setopt_long  = curl_sym("curl_easy_setopt", "int(*)(void*, int, long)")
local setopt_str   = curl_sym("curl_easy_setopt", "int(*)(void*, int, const char*)")
local setopt_ptr   = curl_sym("curl_easy_setopt", "int(*)(void*, int, void*)")
local setopt_slist = curl_sym("curl_easy_setopt", "int(*)(void*, int, curl_slist*)")
local setopt_cb    = curl_sym("curl_easy_setopt", "int(*)(void*, int, wxl_curl_write_cb)")
local getinfo_long = curl_sym("curl_easy_getinfo", "int(*)(void*, int, long*)")

-- Option/info numbers, read directly out of curl.h rather than guessed: CURLOPTTYPE_LONG=0,
-- CURLOPTTYPE_OBJECTPOINT=10000, CURLOPTTYPE_FUNCTIONPOINT=20000, each plus the option's own index.
local OPT_URL               = 10002
local OPT_WRITEFUNCTION     = 20011
local OPT_WRITEDATA         = 10001
local OPT_HEADERFUNCTION    = 20079
local OPT_HEADERDATA        = 10029
local OPT_HTTPHEADER        = 10023
local OPT_USERAGENT         = 10018
local OPT_FOLLOWLOCATION    = 52
local OPT_SSL_VERIFYPEER    = 64
local OPT_SSL_VERIFYHOST    = 81
local OPT_CONNECTTIMEOUT_MS = 156
local OPT_LOW_SPEED_LIMIT   = 19
local OPT_LOW_SPEED_TIME    = 20
local OPT_NOPROGRESS        = 43
local INFO_RESPONSE_CODE    = 0x200002 -- CURLINFO_LONG (0x200000) + 2

--- A header-line callback that keeps only the last response block's named header value, discarding
--- anything captured from an earlier hop. CURLOPT_FOLLOWLOCATION means this fires once per response
--- in a redirect chain, not just the final one, and a status line ("HTTP/…") is what marks the start
--- of each new block — the one signal available to tell "the server's real answer" apart from
--- "a redirect we already followed" from inside this callback alone.
local function header_capture(name, into)
  local prefix = name:lower() .. ":"
  return ffi.cast("wxl_curl_write_cb", function(ptr, size, nmemb, _)
    local n = tonumber(size) * tonumber(nmemb)
    local line = ffi.string(ptr, n)
    if line:match("^HTTP/") then into.value = nil
    else
      local v = line:lower():match("^" .. prefix .. "%s*(.-)%s*[\r\n]*$")
      if v then into.value = line:match("^[^:]+:%s*(.-)%s*[\r\n]*$") end
    end
    return n
  end)
end

--- Common setup for both entry points: URL, conditional-GET/custom headers, timeouts, TLS
--- verification, and redirect-following. Returns the handle and a cleanup function; curl only ever
--- calls one HEADERFUNCTION per handle, so each caller wires up its own (get needs just ETag,
--- download needs ETag and Content-Length together) rather than sharing one set up in here.
local function configure(url, opts, timeout_ms)
  local handle = curl_easy_init()
  if handle == nil then error("curl: easy_init failed") end

  setopt_str(handle, OPT_URL, url)
  setopt_str(handle, OPT_USERAGENT, "wxl-hub")
  setopt_long(handle, OPT_FOLLOWLOCATION, 1)
  setopt_long(handle, OPT_NOPROGRESS, 1)

  -- Explicit, not just "left at the default": see the file header. These must never be set to 0.
  setopt_long(handle, OPT_SSL_VERIFYPEER, 1)
  setopt_long(handle, OPT_SSL_VERIFYHOST, 2)

  -- WinHTTP's WinHttpSetTimeouts covers resolve/connect/send/receive with one value each; curl's
  -- closest per-phase match is CONNECTTIMEOUT for the connect phase. There is no direct curl
  -- equivalent of "abort this single read after N ms" for the transfer itself — CURLOPT_TIMEOUT_MS
  -- would cap the *whole* transfer, which would wrongly kill a large legitimate download — so
  -- LOW_SPEED_LIMIT/TIME (abort once less than 1 byte/sec gets through for the same duration) is used
  -- instead, matching "no progress for this long" rather than "the whole thing must finish by then".
  local t = opts.timeout_ms or timeout_ms
  setopt_long(handle, OPT_CONNECTTIMEOUT_MS, t)
  setopt_long(handle, OPT_LOW_SPEED_LIMIT, 1)
  setopt_long(handle, OPT_LOW_SPEED_TIME, math.ceil(t / 1000))

  local slist
  local headers = {}
  for _, h in ipairs(opts.headers or {}) do headers[#headers + 1] = h end
  if opts.etag then headers[#headers + 1] = "If-None-Match: " .. opts.etag end
  for _, h in ipairs(headers) do slist = curl_slist_append(slist, h) end
  if slist ~= nil then setopt_slist(handle, OPT_HTTPHEADER, slist) end

  local function cleanup()
    if slist ~= nil then curl_slist_free_all(slist) end
    curl_easy_cleanup(handle)
  end

  return handle, cleanup
end

local function status_of(handle)
  local out = ffi.new("long[1]")
  getinfo_long(handle, INFO_RESPONSE_CODE, out)
  return tonumber(out[0])
end

local http = {}
M.http = http

--- GET a URL. Same contract as core/platform/windows.lua's http.get.
function http.get(url, opts)
  opts = opts or {}
  local handle, cleanup = configure(url, opts, 15000)

  local etag_cell = {}
  local header_cb = header_capture("ETag", etag_cell)
  setopt_cb(handle, OPT_HEADERFUNCTION, header_cb)
  setopt_ptr(handle, OPT_HEADERDATA, nil)

  local chunks, n = {}, 0
  local write_cb = ffi.cast("wxl_curl_write_cb", function(ptr, size, nmemb, _)
    local len = tonumber(size) * tonumber(nmemb)
    n = n + 1
    chunks[n] = ffi.string(ptr, len)
    return len
  end)
  setopt_cb(handle, OPT_WRITEFUNCTION, write_cb)
  setopt_ptr(handle, OPT_WRITEDATA, nil)

  local rc = curl_easy_perform(handle)
  write_cb:free()
  header_cb:free()
  if rc ~= 0 then
    local msg = ffi.string(curl_easy_strerror(rc))
    cleanup()
    error(("curl: get failed (%d: %s) for %s"):format(rc, msg, url))
  end

  local status = status_of(handle)
  cleanup()
  return { status = status, body = status ~= 304 and table.concat(chunks) or nil, etag = etag_cell.value }
end

--- GET a URL straight into a file. Same contract as core/platform/windows.lua's http.download,
--- including "the file is written only on a 2xx" — the destination is opened lazily, from inside the
--- write callback, the first time curl actually has 2xx body bytes to hand over, so a redirect chain
--- ending in a 404 never creates (or half-fills) the destination at all.
function http.download(url, dest, opts)
  opts = opts or {}
  local handle, cleanup = configure(url, opts, 30000)

  -- One callback capturing two headers, not header_capture() called twice: curl only ever invokes a
  -- single HEADERFUNCTION per handle, and both need the same "a status line starts a new response
  -- block, so drop anything captured from an earlier redirect hop" reset.
  local etag_cell, total_cell = {}, {}
  local header_cb = ffi.cast("wxl_curl_write_cb", function(ptr, size, nmemb, _)
    local n = tonumber(size) * tonumber(nmemb)
    local line = ffi.string(ptr, n)
    if line:match("^HTTP/") then
      etag_cell.value, total_cell.value = nil, nil
    else
      local lower = line:lower()
      local etag = lower:match("^etag:%s*(.-)%s*[\r\n]*$")
      if etag then etag_cell.value = line:match("^[^:]+:%s*(.-)%s*[\r\n]*$") end
      local len = lower:match("^content%-length:%s*(.-)%s*[\r\n]*$")
      if len then total_cell.value = len end
    end
    return n
  end)

  local fd, done = nil, 0
  local write_cb = ffi.cast("wxl_curl_write_cb", function(ptr, size, nmemb, _)
    local len = tonumber(size) * tonumber(nmemb)
    if not fd then
      fd = io.open(dest, "wb")
      if not fd then error("curl: cannot write " .. tostring(dest)) end
    end
    fd:write(ffi.string(ptr, len))
    done = done + len
    if opts.on_chunk then
      opts.on_chunk(done, tonumber(total_cell.value and total_cell.value:match("^%d+")) or 0)
    end
    return len
  end)
  setopt_cb(handle, OPT_WRITEFUNCTION, write_cb)
  setopt_ptr(handle, OPT_WRITEDATA, nil)
  setopt_cb(handle, OPT_HEADERFUNCTION, header_cb)
  setopt_ptr(handle, OPT_HEADERDATA, nil)

  local rc = curl_easy_perform(handle)
  write_cb:free()
  header_cb:free()
  if fd then fd:close() end

  if rc ~= 0 then
    local msg = ffi.string(curl_easy_strerror(rc))
    if fd then os.remove(dest) end
    cleanup()
    error(("curl: download failed (%d: %s) for %s"):format(rc, msg, url))
  end

  local status = status_of(handle)
  if status < 200 or status > 299 then
    if fd then os.remove(dest) end
    cleanup()
    return { status = status, bytes = 0, etag = etag_cell.value }
  end

  cleanup()
  return { status = status, bytes = done, etag = etag_cell.value }
end

local dialog_ns = {}
M.dialog = dialog_ns

--- Ask the user for a folder. Same signature and same "nil means cancelled or failed, don't tell
--- them apart" contract as the Windows implementation in core/platform/windows.lua.
--
-- @param owner  the native GtkWindow* the dialog is transient for (from Window:hwnd() upstream,
--               which is really "native handle", not literally an HWND on this platform).
-- @param start  folder to open at, or nil. A path that no longer exists is passed through anyway;
--               GTK falls back to its own default rather than refusing the dialog.
-- @param title  dialog caption.
function dialog_ns.pick_folder(owner, start, title)
  local dialog = gtk.gtk_file_dialog_new()
  if title then gtk.gtk_file_dialog_set_title(dialog, title) end

  if start and start ~= "" then
    local folder = gio.g_file_new_for_path(start)
    if folder ~= nil then
      gtk.gtk_file_dialog_set_initial_folder(dialog, folder)
      gobj.g_object_unref(folder)
    end
  end

  local loop = glib.g_main_loop_new(nil, 0)
  local chosen

  -- Anchored in a local so the FFI callback isn't collected out from under GTK while the nested
  -- loop is running; freed once quit() has actually returned below.
  local on_response = ffi.cast("wxl_gasync_cb_t", function(_source, res, _data)
    local err = ffi.new("void*[1]")
    local file = gtk.gtk_file_dialog_select_folder_finish(dialog, res, err)
    if file ~= nil then
      local p = gio.g_file_get_path(file)
      if p ~= nil then
        chosen = ffi.string(p)
        glib.g_free(p)
      end
      gobj.g_object_unref(file)
    end
    -- Cancelling surfaces as a GError (domain GTK_DIALOG_ERROR, code DISMISSED); not distinguished
    -- from any other failure here, matching the Windows side's "anything but a real path is nil".
    if err[0] ~= nil then glib.g_error_free(err[0]) end
    glib.g_main_loop_quit(loop)
  end)

  gtk.gtk_file_dialog_select_folder(dialog, owner, nil, on_response, nil)
  glib.g_main_loop_run(loop)

  on_response:free()
  glib.g_main_loop_unref(loop)
  gobj.g_object_unref(dialog)

  return chosen
end

return M
