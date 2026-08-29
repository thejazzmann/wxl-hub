--[[
  Reading a file's version resource.

  The client's build number is the one fact that decides whether a folder is the right client, and
  Wow.exe already carries it. This used to call GetFileVersionInfoA/VerQueryValueA, but that was
  never actually a Windows question — the version lives inside the file as ordinary bytes, and
  utils/pe.lua (which already parses this same file's section table for the patch-marker check) reads
  it directly, identically on every OS. No platform split needed here; see utils/pe.lua for the real
  implementation.
]]

local pe = require("utils.pe")

return {
  file_version        = pe.file_version,
  file_version_string = pe.file_version_string,
}
