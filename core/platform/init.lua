--[[
  The one dispatch point for everything that genuinely differs by OS.

  `ffi.os` is LuaJIT's own platform tag ("Windows", "Linux", "OSX", ...) — the standard idiom for
  exactly this, not a custom detection scheme. Everything else in the codebase should require this
  module rather than branch on `ffi.os` itself: a parity check is then "do windows.lua and posix.lua
  export the same names", not a search for scattered conditionals.

  Kept deliberately small. Most of what looked like Windows-only surface (reading Wow.exe's version
  resource, loading sqlite3) turned out not to need a platform split at all once it was clear the
  Windows-only part was a workaround, not the actual behaviour — see utils/pe.lua and ffi/sqlite.lua.
  What's here is what's left after that: http, dialog, window chrome, process exit, the launcher, and
  the temp/data directories every OS names differently.
]]

local ffi = require("ffi")

return require("core.platform." .. (ffi.os == "Windows" and "windows" or "posix"))
