--[[
  Windows implementation of the core.platform contract.

  Window-chrome pieces moved here unchanged from ffi/webview.lua during the Linux port
  (2026-08-29) — same code, same behaviour, just relocated so ffi/webview.lua no longer has to be
  the one file that knows about every OS. Nothing in this file's *logic* changed in that move; only
  its address did.
]]

local ffi = require("ffi")
local bit = require("bit")
local uv  = require("uv")

ffi.cdef [[
int SetDllDirectoryA(const char *lpPathName);
unsigned long GetCurrentDirectoryA(unsigned long nBufferLength, char *lpBuffer);
void *LoadImageA(void *hInst, const char *name, unsigned int type,
                 int cx, int cy, unsigned int fuLoad);
intptr_t SendMessageA(void *hWnd, unsigned int Msg, uintptr_t wParam, intptr_t lParam);
int ShowWindow(void *hWnd, int nCmdShow);
uintptr_t SetClassLongPtrA(void *hWnd, int nIndex, intptr_t dwNewLong);
void *CreateSolidBrush(unsigned long color);
]]

ffi.cdef [[
typedef struct { long left, top, right, bottom; } WXL_RECT;
typedef struct { long x, y; } WXL_POINT;
typedef struct {
  unsigned int length;
  unsigned int flags;
  unsigned int showCmd;
  WXL_POINT ptMinPosition;
  WXL_POINT ptMaxPosition;
  WXL_RECT   rcNormalPosition;
} WXL_WINDOWPLACEMENT;

int GetWindowPlacement(void *hWnd, WXL_WINDOWPLACEMENT *lpwndpl);
int SetWindowPlacement(void *hWnd, const WXL_WINDOWPLACEMENT *lpwndpl);
]]

local kernel32 = ffi.load("kernel32")
local user32   = ffi.load("user32")
local gdi32    = ffi.load("gdi32")

--[[
  HTTPS client over WinHTTP, moved here unchanged from ffi/winhttp.lua during the Linux port
  (2026-08-29).

  WinHTTP uses the Windows certificate store (nothing to ship, nothing to keep current) and honours
  system proxy settings. core/platform/posix.lua's libcurl implementation is not a byte-for-byte
  translation of this — curl doesn't need a vendored CA bundle either (Linux distributions build it
  against the system trust store by default), but the two libraries differ enough in timeout model and
  redirect handling that platform.http's contract is "same inputs and outputs as this file", not "the
  same code shape".
]]

ffi.cdef [[
typedef void *HINTERNET;
typedef int BOOL;
typedef unsigned long DWORD;
typedef unsigned short WCHAR;

HINTERNET WinHttpOpen(const WCHAR *pszAgentW, DWORD dwAccessType,
                      const WCHAR *pszProxyW, const WCHAR *pszProxyBypassW, DWORD dwFlags);
HINTERNET WinHttpConnect(HINTERNET hSession, const WCHAR *pswzServerName,
                         unsigned short nServerPort, DWORD dwReserved);
HINTERNET WinHttpOpenRequest(HINTERNET hConnect, const WCHAR *pwszVerb,
                             const WCHAR *pwszObjectName, const WCHAR *pwszVersion,
                             const WCHAR *pwszReferrer, const WCHAR **ppwszAcceptTypes,
                             DWORD dwFlags);
BOOL WinHttpSendRequest(HINTERNET hRequest, const WCHAR *pwszHeaders, DWORD dwHeadersLength,
                        void *lpOptional, DWORD dwOptionalLength, DWORD dwTotalLength,
                        unsigned long *dwContext);
BOOL WinHttpReceiveResponse(HINTERNET hRequest, void *lpReserved);
BOOL WinHttpQueryHeaders(HINTERNET hRequest, DWORD dwInfoLevel, const WCHAR *pwszName,
                         void *lpBuffer, DWORD *lpdwBufferLength, DWORD *lpdwIndex);
BOOL WinHttpReadData(HINTERNET hRequest, void *lpBuffer, DWORD dwNumberOfBytesToRead,
                     DWORD *lpdwNumberOfBytesRead);
BOOL WinHttpSetTimeouts(HINTERNET hInternet, int nResolveTimeout, int nConnectTimeout,
                        int nSendTimeout, int nReceiveTimeout);
BOOL WinHttpCloseHandle(HINTERNET hInternet);

DWORD GetLastError(void);
]]

-- MultiByteToWideChar/WideCharToMultiByte are declared later in this file (the folderpick section
-- below), not redeclared here: LuaJIT's cdef parser treats two textually-different declarations of
-- the same function as a conflict even when they're ABI-equivalent (as __stdcall-annotated vs.
-- unannotated are on x64, this app's only target), and every top-level ffi.cdef in a module runs
-- before any function this module exports is actually called from outside it — by the time towide()
-- below runs for real, the whole file, folderpick section included, has already loaded.

local winhttp = ffi.load("winhttp")

local ACCESS_AUTOMATIC_PROXY = 4
local FLAG_SECURE            = 0x00800000
local PORT_HTTPS             = 443

local QUERY_STATUS_CODE = 19
local QUERY_CUSTOM      = 65535
local QUERY_FLAG_NUMBER = 0x20000000

local function towide(s)
  if s == nil then return nil end
  local n = kernel32.MultiByteToWideChar(65001, 0, s, #s, nil, 0)
  local buf = ffi.new("WCHAR[?]", n + 1)
  kernel32.MultiByteToWideChar(65001, 0, s, #s, buf, n)
  buf[n] = 0
  return buf
end

local function fromwide(buf, nchars)
  local n = kernel32.WideCharToMultiByte(65001, 0, buf, nchars, nil, 0, nil, nil)
  if n <= 0 then return "" end
  local out = ffi.new("char[?]", n + 1)
  kernel32.WideCharToMultiByte(65001, 0, buf, nchars, out, n, nil, nil)
  return ffi.string(out, n)
end

--- https://host/path -> host, path
local function split_url(url)
  local host, path = url:match("^https://([^/]+)(/.*)$")
  if not host then host, path = url:match("^https://([^/]+)$"), "/" end
  if not host then error("winhttp: only https:// URLs are supported, got " .. tostring(url), 3) end
  return host, path
end

local function query_header(req, name)
  -- Converted once. The call is made twice, to size the buffer and then to fill it, and widening
  -- the name again for the second costs a throwaway buffer per header read.
  local wide = towide(name)
  local len = ffi.new("DWORD[1]", 0)
  local idx = ffi.new("DWORD[1]", 0)
  winhttp.WinHttpQueryHeaders(req, QUERY_CUSTOM, wide, nil, len, idx)
  if len[0] == 0 then return nil end
  local buf = ffi.new("WCHAR[?]", len[0] / 2 + 1)
  idx[0] = 0
  if winhttp.WinHttpQueryHeaders(req, QUERY_CUSTOM, wide, buf, len, idx) == 0 then
    return nil
  end
  return fromwide(buf, len[0] / 2)
end

--- Open a request, send it, and read back the response head.
--
-- Both entry points below need exactly this and differ only in what they do with the body, so it is
-- one function rather than two copies that drift. Returns a handle carrying the live request plus
-- `close`, which every exit path has to call: these are OS handles, and the session outlives the
-- Lua values pointing at it.
--
-- Errors carry this file's own position deliberately. A caller cannot do anything about a WinHTTP
-- failure except report it, and the line number is the useful half of that report.
local function open_request(url, opts, default_timeout)
  local host, path = split_url(url)

  local session = winhttp.WinHttpOpen(towide("wxl-hub"), ACCESS_AUTOMATIC_PROXY, nil, nil, 0)
  if session == nil then
    error(("winhttp: open failed (%d)"):format(kernel32.GetLastError()))
  end

  local t = opts.timeout_ms or default_timeout
  winhttp.WinHttpSetTimeouts(session, t, t, t, t)

  local conn, req
  local function close()
    if req then winhttp.WinHttpCloseHandle(req) end
    if conn then winhttp.WinHttpCloseHandle(conn) end
    winhttp.WinHttpCloseHandle(session)
  end
  local function fail(what)
    local code = kernel32.GetLastError()
    close()
    error(("winhttp: %s failed (%d) for %s"):format(what, code, url))
  end

  conn = winhttp.WinHttpConnect(session, towide(host), PORT_HTTPS, 0)
  if conn == nil then fail("connect") end

  req = winhttp.WinHttpOpenRequest(conn, towide("GET"), towide(path), nil, nil, nil, FLAG_SECURE)
  if req == nil then fail("open request") end

  local headers = {}
  for _, h in ipairs(opts.headers or {}) do headers[#headers + 1] = h end
  if opts.etag then headers[#headers + 1] = "If-None-Match: " .. opts.etag end

  local hdr, hdrlen = nil, 0
  if #headers > 0 then
    local joined = table.concat(headers, "\r\n")
    hdr, hdrlen = towide(joined), #joined
  end

  if winhttp.WinHttpSendRequest(req, hdr, hdrlen, nil, 0, 0, nil) == 0 then fail("send") end
  if winhttp.WinHttpReceiveResponse(req, nil) == 0 then fail("receive") end

  local status = ffi.new("DWORD[1]", 0)
  local slen   = ffi.new("DWORD[1]", ffi.sizeof("DWORD"))
  local sidx   = ffi.new("DWORD[1]", 0)
  if winhttp.WinHttpQueryHeaders(req, bit.bor(QUERY_STATUS_CODE, QUERY_FLAG_NUMBER),
                                 nil, status, slen, sidx) == 0 then
    fail("query status")
  end

  return {
    req    = req,
    status = tonumber(status[0]),
    etag   = query_header(req, "ETag"),
    close  = close,
    fail   = fail,
  }
end

local http = {}
M.http = http

--- GET a URL.
--
-- opts.etag       -> sent as If-None-Match; a 304 comes back with body = nil
-- opts.headers    -> array of "Name: value" strings
-- opts.timeout_ms -> per-phase timeout, default 15s
--
-- Returns { status, body, etag }. A non-2xx status is returned, not raised: 404 and 403 are
-- information the caller acts on, not exceptions.
function http.get(url, opts)
  opts = opts or {}
  local r = open_request(url, opts, 15000)

  local body
  if r.status ~= 304 then
    local chunks, n = {}, 0
    local buf = ffi.new("char[16384]")
    local got = ffi.new("DWORD[1]", 0)
    repeat
      if winhttp.WinHttpReadData(r.req, buf, 16384, got) == 0 then r.fail("read") end
      if got[0] > 0 then
        n = n + 1
        chunks[n] = ffi.string(buf, got[0])
      end
    until got[0] == 0
    body = table.concat(chunks)
  end

  r.close()
  return { status = r.status, body = body, etag = r.etag }
end

--- GET a URL straight into a file.
--
-- Separate from `get` deliberately. A release asset is megabytes of binary, and buffering it into a
-- Lua string only to write it out again doubles peak memory for nothing. This also gives the caller
-- the bytes as they land, which is the only place a progress bar can get an honest number.
--
-- opts.on_chunk(done, total) -> called as data arrives. `total` is 0 when the server sent no
--                               Content-Length, which is normal on a redirected release asset.
-- opts.headers, opts.timeout_ms -> as `get`.
--
-- WinHTTP follows the https redirect a release download starts with, so nothing here has to.
--
-- Returns { status, bytes, etag }. The file is written only on a 2xx; anything else leaves the
-- destination untouched, so a 404 cannot half-replace what is already there.
function http.download(url, dest, opts)
  opts = opts or {}
  local r = open_request(url, opts, 30000)

  local total = tonumber(query_header(r.req, "Content-Length") or "") or 0

  if r.status < 200 or r.status > 299 then
    r.close()
    return { status = r.status, bytes = 0, etag = r.etag }
  end

  local fd = io.open(dest, "wb")
  if not fd then
    r.close()
    error("winhttp: cannot write " .. tostring(dest))
  end

  local buf  = ffi.new("char[65536]")
  local got  = ffi.new("DWORD[1]", 0)
  local done = 0

  -- `fail` closes the OS handles and raises; it knows nothing about this file, and neither does a
  -- progress callback that decides to raise. Wrapping the loop puts the file's close on one line
  -- instead of on every way out of it.
  local ok, err = pcall(function()
    repeat
      if winhttp.WinHttpReadData(r.req, buf, 65536, got) == 0 then r.fail("read") end
      if got[0] > 0 then
        fd:write(ffi.string(buf, got[0]))
        done = done + tonumber(got[0])
        if opts.on_chunk then opts.on_chunk(done, total) end
      end
    until got[0] == 0
  end)

  fd:close()
  -- Level 0: the message already carries the position it was raised at, and re-stamping it here
  -- would point at this line instead of at what went wrong.
  if not ok then error(err, 0) end

  r.close()
  return { status = r.status, bytes = done, etag = r.etag }
end

local function absolute(path)
  path = path:gsub("/", "\\"):gsub("\\+$", "")
  if path:match("^%a:\\") or path:match("^\\\\") then return path end
  local buf = ffi.new("char[520]")
  local n = kernel32.GetCurrentDirectoryA(520, buf)
  if n == 0 then error("platform: GetCurrentDirectory failed") end
  return ffi.string(buf, n) .. "\\" .. path
end

--- Point the DLL loader at `dir` and hand back the absolute path to `webview.dll` inside it.
--
-- webview.dll resolves WebView2Loader.dll at runtime rather than through its import table, so that
-- directory has to be on the DLL search path for the WebView2 bootstrap to find it. Both paths have
-- to be absolute: SetDllDirectory *removes the current directory* from the search path, so a relative
-- path here would succeed and then silently break every later relative load.
function M.webview_library(dir)
  dir = absolute(dir)
  if kernel32.SetDllDirectoryA(dir) == 0 then
    error("platform: SetDllDirectory failed for " .. dir)
  end
  return dir .. "\\webview.dll"
end

--- Ends the process outright, without unwinding anything. See core/app.lua's call site for why: a
--- download blocking on a threadpool thread can't be interrupted, and letting Lua tear itself down
--- around that live foreign state ends in an unprotected-error panic instead of a clean exit.
function M.exit()
  ffi.cdef [[ void ExitProcess(unsigned int code); ]]
  ffi.C.ExitProcess(0)
end

--[[
  Where scratch files and the hub's own persistent data go, consolidated here during the Linux port
  (2026-08-29) from five call sites (core/jobs.lua, core/launcher.lua,
  core/extensions/{install,boot}.lua, modules/workspace/models/deploy.lua) that each independently
  read TEMP/TMP, plus core/release.lua and main.lua's own separate LOCALAPPDATA lookups — the same
  two small chains, retyped five and two times respectively, one of which (main.lua's) had no "."
  fallback at all and would have raised outright with neither variable set. Consolidating fixes that
  as a side effect, not a deliberate behaviour change: LOCALAPPDATA/TEMP are for all practical purposes
  always set on a real Windows install, so this was never reachable, but there is no reason for the
  safe and unsafe versions to keep disagreeing once there is only one version.
]]
local paths_ns = {}
M.paths = paths_ns

function paths_ns.temp_dir()
  return (os.getenv("TEMP") or os.getenv("TMP") or "."):gsub("[/\\]+$", "")
end

function paths_ns.data_dir()
  return (os.getenv("LOCALAPPDATA") or os.getenv("TEMP") or "."):gsub("\\", "/")
end

--[[
  Starting the client, moved here unchanged from core/game/launch.lua's own uv.spawn call during the
  Linux port (2026-08-29). Detached on purpose: the game outlives the hub.
]]
local launcher_ns = {}
M.launcher = launcher_ns

function launcher_ns.spawn(exe, cwd)
  return uv.spawn(exe, {
    cwd      = cwd,
    detached = true,
    stdio    = { nil, nil, nil },
  }, function() end)
end

local window = {}
M.window = window

function window.show(hwnd, maximised)
  if hwnd ~= nil then user32.ShowWindow(hwnd, maximised and 3 or 5) end -- SW_SHOWMAXIMIZED / SW_SHOW
end

function window.hide(hwnd)
  if hwnd ~= nil then user32.ShowWindow(hwnd, 0) end -- SW_HIDE
end

--- Where the window is, as something that can be written down and handed back later.
function window.placement(hwnd)
  if hwnd == nil then return nil end
  local wp = ffi.new("WXL_WINDOWPLACEMENT")
  wp.length = ffi.sizeof("WXL_WINDOWPLACEMENT")
  if user32.GetWindowPlacement(hwnd, wp) == 0 then return nil end

  local r = wp.rcNormalPosition
  return {
    x = r.left, y = r.top,
    w = r.right - r.left, h = r.bottom - r.top,
    maximised = wp.showCmd == 3, -- SW_SHOWMAXIMIZED
  }
end

--- Applied with SW_HIDE so it only moves the window; the maximised half is left for `show` to apply.
function window.place(hwnd, g)
  if hwnd == nil or not g then return end
  local wp = ffi.new("WXL_WINDOWPLACEMENT")
  wp.length = ffi.sizeof("WXL_WINDOWPLACEMENT")
  wp.showCmd = 0 -- SW_HIDE
  wp.rcNormalPosition.left   = g.x
  wp.rcNormalPosition.top    = g.y
  wp.rcNormalPosition.right  = g.x + g.w
  wp.rcNormalPosition.bottom = g.y + g.h
  user32.SetWindowPlacement(hwnd, wp)
end

--- COLORREF is 0x00BBGGRR, so the channels go in backwards.
function window.background(hwnd, r, g, b)
  if hwnd == nil then return end
  local GCLP_HBRBACKGROUND = -10
  local brush = gdi32.CreateSolidBrush(b * 65536 + g * 256 + r)
  if brush ~= nil then
    user32.SetClassLongPtrA(hwnd, GCLP_HBRBACKGROUND, ffi.cast("intptr_t", brush))
  end
end

--- Two sizes are loaded rather than one scaled: WM_SETICON takes a separate handle for the title bar
--- and for Alt-Tab/taskbar, and letting Windows downscale a 32px icon to 16px is what makes a title
--- bar look muddy. Handles live for the process, which is why they are never destroyed.
function window.icon(hwnd, path)
  if hwnd == nil then return end
  local file = absolute(path)
  local IMAGE_ICON, LR_LOADFROMFILE = 1, 0x0010
  local WM_SETICON, ICON_SMALL, ICON_BIG = 0x0080, 0, 1
  for _, spec in ipairs { { ICON_BIG, 32 }, { ICON_SMALL, 16 } } do
    local h = user32.LoadImageA(nil, file, IMAGE_ICON, spec[2], spec[2], LR_LOADFROMFILE)
    if h ~= nil then
      user32.SendMessageA(hwnd, WM_SETICON, spec[1], ffi.cast("intptr_t", h))
    end
  end
end

--[[
  The native folder picker: IFileOpenDialog in FOS_PICKFOLDERS mode, moved here unchanged from
  ffi/folderpick.lua during the Linux port (2026-08-29).

  It is COM with no helper library, so every call goes through the interface's vtable by index. The
  indexes below are the interface's binary contract and are not negotiable: an entry declared in the
  wrong order calls the wrong method and the failure looks like anything but a typo. They are declared
  down to GetResult and no further, because nothing past it is used.

  Modal, so it must run on the thread that owns the window. In this app that is the main thread,
  inside a webview binding; see core/app.lua.
]]

ffi.cdef [[
typedef struct GUID {
  unsigned long  Data1;
  unsigned short Data2;
  unsigned short Data3;
  unsigned char  Data4[8];
} GUID;

typedef struct IShellItem IShellItem;
typedef struct IShellItemVtbl {
  long (__stdcall *QueryInterface)(IShellItem*, const GUID*, void**);
  unsigned long (__stdcall *AddRef)(IShellItem*);
  unsigned long (__stdcall *Release)(IShellItem*);
  long (__stdcall *BindToHandler)(IShellItem*, void*, const GUID*, const GUID*, void**);
  long (__stdcall *GetParent)(IShellItem*, IShellItem**);
  /* The SIGDN argument is unsigned on purpose. Every useful value has the top bit set, and typing
     it `int` makes LuaJIT saturate the conversion at INT_MAX rather than wrap: the flag bits are
     lost, the call still returns S_OK, and you get the folder's display name instead of its path. */
  long (__stdcall *GetDisplayName)(IShellItem*, unsigned long, uint16_t**);
  long (__stdcall *GetAttributes)(IShellItem*, unsigned long, unsigned long*);
  long (__stdcall *Compare)(IShellItem*, IShellItem*, unsigned long, int*);
} IShellItemVtbl;
struct IShellItem { IShellItemVtbl* lpVtbl; };

typedef struct IFileOpenDialog IFileOpenDialog;
typedef struct IFileOpenDialogVtbl {
  long (__stdcall *QueryInterface)(IFileOpenDialog*, const GUID*, void**);   /*  0 */
  unsigned long (__stdcall *AddRef)(IFileOpenDialog*);                       /*  1 */
  unsigned long (__stdcall *Release)(IFileOpenDialog*);                      /*  2 */
  long (__stdcall *Show)(IFileOpenDialog*, void* owner);                     /*  3 */
  long (__stdcall *SetFileTypes)(IFileOpenDialog*, unsigned int, void*);     /*  4 */
  long (__stdcall *SetFileTypeIndex)(IFileOpenDialog*, unsigned int);        /*  5 */
  long (__stdcall *GetFileTypeIndex)(IFileOpenDialog*, unsigned int*);       /*  6 */
  long (__stdcall *Advise)(IFileOpenDialog*, void*, unsigned long*);         /*  7 */
  long (__stdcall *Unadvise)(IFileOpenDialog*, unsigned long);               /*  8 */
  long (__stdcall *SetOptions)(IFileOpenDialog*, unsigned long);             /*  9 */
  long (__stdcall *GetOptions)(IFileOpenDialog*, unsigned long*);            /* 10 */
  long (__stdcall *SetDefaultFolder)(IFileOpenDialog*, void*);               /* 11 */
  long (__stdcall *SetFolder)(IFileOpenDialog*, void*);                      /* 12 */
  long (__stdcall *GetFolder)(IFileOpenDialog*, void**);                     /* 13 */
  long (__stdcall *GetCurrentSelection)(IFileOpenDialog*, void**);           /* 14 */
  long (__stdcall *SetFileName)(IFileOpenDialog*, const uint16_t*);          /* 15 */
  long (__stdcall *GetFileName)(IFileOpenDialog*, uint16_t**);               /* 16 */
  long (__stdcall *SetTitle)(IFileOpenDialog*, const uint16_t*);             /* 17 */
  long (__stdcall *SetOkButtonLabel)(IFileOpenDialog*, const uint16_t*);     /* 18 */
  long (__stdcall *SetFileNameLabel)(IFileOpenDialog*, const uint16_t*);     /* 19 */
  long (__stdcall *GetResult)(IFileOpenDialog*, void**);                     /* 20 */
} IFileOpenDialogVtbl;
struct IFileOpenDialog { IFileOpenDialogVtbl* lpVtbl; };

long  __stdcall CoInitializeEx(void*, unsigned long);
void  __stdcall CoUninitialize(void);
long  __stdcall CoCreateInstance(const GUID*, void*, unsigned long, const GUID*, void**);
void  __stdcall CoTaskMemFree(void*);

long  __stdcall SHCreateItemFromParsingName(const uint16_t*, void*, const GUID*, void**);

int __stdcall MultiByteToWideChar(unsigned int, unsigned long, const char*, int, uint16_t*, int);
int __stdcall WideCharToMultiByte(unsigned int, unsigned long, const uint16_t*, int,
                                  char*, int, const char*, int*);
]]

local ole32   = ffi.load("ole32")
local shell32 = ffi.load("shell32")

local S_OK, S_FALSE       = 0, 1
local RPC_E_CHANGED_MODE  = -2147417850  -- 0x80010106 as a signed long
local COINIT_APARTMENT    = 0x2
local CLSCTX_INPROC       = 0x1
local CP_UTF8             = 65001

local FOS_PICKFOLDERS     = 0x00000020
local FOS_FORCEFILESYSTEM = 0x00000040
local FOS_PATHMUSTEXIST   = 0x00000800
local SIGDN_FILESYSPATH   = 0x80058000

--- Build a GUID from its canonical text. Written out rather than byte-swapped by hand: the first
--- three fields are little-endian integers and the last eight bytes are not, which is exactly the
--- kind of asymmetry a hand-written byte array gets wrong.
local function guid(text)
  local g = ffi.new("GUID")
  local a, b, c, d, e = text:match("^(%x+)%-(%x+)%-(%x+)%-(%x+)%-(%x+)$")
  if not a then error("folderpick: malformed GUID " .. text) end
  g.Data1 = tonumber(a, 16)
  g.Data2 = tonumber(b, 16)
  g.Data3 = tonumber(c, 16)
  for i = 0, 1 do g.Data4[i]     = tonumber(d:sub(i * 2 + 1, i * 2 + 2), 16) end
  for i = 0, 5 do g.Data4[i + 2] = tonumber(e:sub(i * 2 + 1, i * 2 + 2), 16) end
  return g
end

local CLSID_FileOpenDialog = guid("DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7")
local IID_IFileOpenDialog  = guid("D57C7288-D4AD-4768-BE02-9D969532D960")
local IID_IShellItem       = guid("43826D1E-E718-42EE-BC55-A1E261C37BFE")

local function to_wide(s)
  if type(s) ~= "string" or s == "" then return nil end
  local n = kernel32.MultiByteToWideChar(CP_UTF8, 0, s, -1, nil, 0)
  if n == 0 then return nil end
  local buf = ffi.new("uint16_t[?]", n)
  kernel32.MultiByteToWideChar(CP_UTF8, 0, s, -1, buf, n)
  return buf
end

local function from_wide(p)
  if p == nil then return nil end
  local n = kernel32.WideCharToMultiByte(CP_UTF8, 0, p, -1, nil, 0, nil, nil)
  if n <= 1 then return nil end
  local buf = ffi.new("char[?]", n)
  kernel32.WideCharToMultiByte(CP_UTF8, 0, p, -1, buf, n, nil, nil)
  return ffi.string(buf)
end

local dialog_ns = {}
M.dialog = dialog_ns

--- Ask the user for a folder.
--
-- @param owner  HWND the dialog is modal to. Passing nil gives an unowned dialog that can fall
--               behind the app window, so callers should always supply one.
-- @param start  folder to open at, or nil. A path that no longer exists is ignored rather than
--               refused: it is a stale setting, not a reason to withhold the dialog.
-- @param title  dialog caption.
-- @return the chosen path, or nil when the user cancelled or the dialog could not open.
function dialog_ns.pick_folder(owner, start, title)
  local hr = ole32.CoInitializeEx(nil, COINIT_APARTMENT)
  -- S_FALSE means this thread was already initialised, and the balancing CoUninitialize is still
  -- ours to call. RPC_E_CHANGED_MODE means another apartment model is already in force here, which
  -- we must leave exactly as we found it.
  local ours = (hr == S_OK or hr == S_FALSE)
  local function done(value)
    if ours then ole32.CoUninitialize() end
    return value
  end
  if hr == RPC_E_CHANGED_MODE then ours = false end

  local slot = ffi.new("void*[1]")
  if ole32.CoCreateInstance(CLSID_FileOpenDialog, nil, CLSCTX_INPROC,
                            IID_IFileOpenDialog, slot) ~= S_OK then
    return done(nil)
  end
  local dialog = ffi.cast("IFileOpenDialog*", slot[0])

  local options = ffi.new("unsigned long[1]")
  dialog.lpVtbl.GetOptions(dialog, options)
  dialog.lpVtbl.SetOptions(dialog, bit.bor(tonumber(options[0]),
                                           FOS_PICKFOLDERS, FOS_FORCEFILESYSTEM, FOS_PATHMUSTEXIST))

  if title then dialog.lpVtbl.SetTitle(dialog, to_wide(title)) end

  local wide_start = to_wide(start)
  if wide_start then
    local item_slot = ffi.new("void*[1]")
    if shell32.SHCreateItemFromParsingName(wide_start, nil, IID_IShellItem, item_slot) == S_OK then
      local item = ffi.cast("IShellItem*", item_slot[0])
      dialog.lpVtbl.SetFolder(dialog, item)
      item.lpVtbl.Release(item)
    end
  end

  -- Cancelling is a failing HRESULT (HRESULT_FROM_WIN32(ERROR_CANCELLED)), so there is nothing to
  -- tell apart here: anything but S_OK means no folder was chosen.
  if dialog.lpVtbl.Show(dialog, owner) ~= S_OK then
    dialog.lpVtbl.Release(dialog)
    return done(nil)
  end

  local path
  local result_slot = ffi.new("void*[1]")
  if dialog.lpVtbl.GetResult(dialog, result_slot) == S_OK then
    local item = ffi.cast("IShellItem*", result_slot[0])
    local name = ffi.new("uint16_t*[1]")
    if item.lpVtbl.GetDisplayName(item, SIGDN_FILESYSPATH, name) == S_OK then
      path = from_wide(name[0])
      -- The shell allocated it, so the shell's allocator frees it.
      ole32.CoTaskMemFree(name[0])
    end
    item.lpVtbl.Release(item)
  end

  dialog.lpVtbl.Release(dialog)
  return done(path)
end

return M
