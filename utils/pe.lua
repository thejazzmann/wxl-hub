--[[
  A read-only look at a Windows executable: its sections, and its characteristics.

  Enough of the format to answer one question, and no more. The patcher marks a client it has done
  by adding a section named `.wxl`, and it recognises its own work the same way rather than by
  keeping a list somewhere:

      if (pe.HasSection(kTagSection)) { ... already patched ... }

  Reading the same mark is what keeps the two from ever disagreeing. A version number, a file size or
  a hash would all be a second opinion about a fact the file already carries.

  Nothing here writes. Patching is a separate program's job, and this one only has to be able to say
  whether it has run.

  In `utils/` rather than in `core/`: this is a file-format reader, not a part of the application's
  wiring, and it holds no state and knows nothing about the hub. Not a module either, because the
  first-run form asks the question before any module is guaranteed to exist, and a screen that
  cannot be answered is worse than one nobody customised.
]]

local M = {}

local bit = require("bit")

local function u16(s, i) return s:byte(i) + s:byte(i + 1) * 0x100 end
local function u32(s, i)
  return s:byte(i) + s:byte(i + 1) * 0x100 + s:byte(i + 2) * 0x10000 + s:byte(i + 3) * 0x1000000
end

-- IMAGE_FILE_LARGE_ADDRESS_AWARE. The patcher sets it on every run, including on a client it has
-- already done, so it is the one thing that can be true while `.wxl` is absent.
local LARGE_ADDRESS_AWARE = 0x0020

--- Sections and characteristics, or nil plus a reason.
function M.read(path)
  local fd = io.open(path, "rb")
  if not fd then return nil, "cannot be opened" end

  local ok, out = pcall(function()
    local dos = fd:read(0x40)
    if not dos or #dos < 0x40 or dos:sub(1, 2) ~= "MZ" then error("not an executable", 0) end

    -- e_lfanew: where the real header starts. Everything before it is a stub from 1985.
    fd:seek("set", u32(dos, 0x3D))
    local coff = fd:read(24)
    if not coff or #coff < 24 or coff:sub(1, 4) ~= "PE\0\0" then error("no PE header", 0) end

    local sections   = u16(coff, 7)
    local opt_size   = u16(coff, 21)
    local characters = u16(coff, 23)

    -- The section table follows the optional header, whose size is declared rather than fixed: that
    -- is what makes this work for a 32-bit image and a 64-bit one without knowing which it is.
    fd:seek("cur", opt_size)
    local names, table_ = {}, {}
    for i = 1, sections do
      local entry = fd:read(40)
      if not entry or #entry < 40 then error("the section table is truncated", 0) end
      local name = (entry:sub(1, 8):gsub("%z+$", ""))
      names[i] = name
      table_[i] = {
        name             = name,
        virtual_size     = u32(entry, 9),
        virtual_address  = u32(entry, 13),
        raw_offset       = u32(entry, 21),
      }
    end

    return {
      machine      = u16(coff, 5),
      sections     = names,
      section_table = table_,
      large_address_aware = (characters % (LARGE_ADDRESS_AWARE * 2)) >= LARGE_ADDRESS_AWARE,
    }
  end)

  fd:close()
  if not ok then return nil, tostring(out) end
  return out
end

--- Does this image carry a section with that name?
function M.has_section(path, name)
  local pe = M.read(path)
  if not pe then return false end
  for _, s in ipairs(pe.sections) do if s == name then return true end end
  return false
end

--[[
  The file's VS_FIXEDFILEINFO version block, added for the Linux port (2026-08-29) as a replacement
  for ffi/winver.lua's GetFileVersionInfoA/VerQueryValueA — Windows API calls, but for a question
  that was never actually about Windows: the version lives inside the file as ordinary bytes, in the
  `.rsrc` section's resource directory tree, the same kind of structure `M.read` above already walks
  for the section table. No platform split needed; this works identically on both OSes.

  Locates the resource by name (`.rsrc`) rather than via the optional header's data directory: this
  file's whole approach is "enough of the format to answer one question, and no more" (see the file
  header), and every mainstream toolchain, MSVC included, names the resource section `.rsrc` without
  exception.

  Structure, per Microsoft's own documented VS_VERSIONINFO layout:
    resource directory (16-byte header + 8-byte entries) three levels deep — type (RT_VERSION = 16),
    then name (conventionally ID 1), then language (any) — down to an IMAGE_RESOURCE_DATA_ENTRY
    giving the version block's RVA and size; then, inside that block: a 6-byte header
    (wLength, wValueLength, wType), a UTF-16 "VS_VERSION_INFO" key (32 bytes with its terminator),
    padded to a 4-byte boundary (38 -> 40), followed by VS_FIXEDFILEINFO itself.
]]

local RT_VERSION = 16

--- One level of the resource directory: reads the header, then returns the file offset of the
--- entry whose ID matches `want`, or of the first entry when `want` is nil (used for the
--- name/language levels, where any child answers the same question).
local function rsrc_child(fd, dir_offset, want)
  fd:seek("set", dir_offset)
  local header = fd:read(16)
  if not header or #header < 16 then return nil end
  local named, ided = u16(header, 13), u16(header, 15)
  local total = named + ided

  for i = 0, total - 1 do
    local entry = fd:read(8)
    if not entry or #entry < 8 then return nil end
    local id_field = u32(entry, 1)
    local id_matches = want == nil or (bit.band(id_field, 0x80000000) == 0 and id_field == want)
    if id_matches then return u32(entry, 5) end
  end
  return nil
end

--- The four parts of a file's version, or nil plus a reason. Never raises: a path that is not a PE,
--- or one with the resource stripped, is an ordinary answer here rather than an error to handle
--- upstream — matches ffi/winver.lua's original contract exactly.
function M.file_version(path)
  local pe, err = M.read(path)
  if not pe then return nil, err end

  local rsrc
  for _, s in ipairs(pe.section_table) do if s.name == ".rsrc" then rsrc = s end end
  if not rsrc then return nil, "no .rsrc section" end

  local fd = io.open(path, "rb")
  if not fd then return nil, "cannot be opened" end

  local ok, a, b, c, d = pcall(function()
    -- Resource-directory offsets are relative to the resource section's own start; data-entry RVAs
    -- are image-relative, so they need the section's virtual address subtracted before adding its
    -- file offset. Two different bases for the same section, and mixing them up lands you reading
    -- the wrong 16 bytes silently rather than erroring.
    local base = rsrc.raw_offset

    local type_dir = rsrc_child(fd, base, RT_VERSION)
    if not type_dir then error("no VERSION resource", 0) end
    -- The high bit marks "this points to another directory, not a leaf"; every level before the
    -- last one is always a directory, so it is masked off rather than checked.
    local name_dir = rsrc_child(fd, base + bit.band(type_dir, 0x7fffffff), nil)
    if not name_dir then error("VERSION resource has no name entry", 0) end
    local lang_dir = rsrc_child(fd, base + bit.band(name_dir, 0x7fffffff), nil)
    if not lang_dir then error("VERSION resource has no language entry", 0) end

    fd:seek("set", base + bit.band(lang_dir, 0x7fffffff))
    local data_entry = fd:read(16)
    if not data_entry or #data_entry < 16 then error("truncated resource data entry", 0) end
    local rva = u32(data_entry, 1)

    local file_offset = rsrc.raw_offset + (rva - rsrc.virtual_address)
    fd:seek("set", file_offset + 40) -- past wLength/wValueLength/wType/szKey, to VS_FIXEDFILEINFO
    local fixed = fd:read(16)
    if not fixed or #fixed < 16 then error("truncated VS_FIXEDFILEINFO", 0) end

    local signature = u32(fixed, 1)
    if signature ~= 0xFEEF04BD then error("bad VS_FIXEDFILEINFO signature", 0) end

    local ms, ls = u32(fixed, 9), u32(fixed, 13)
    return bit.rshift(ms, 16), bit.band(ms, 0xffff), bit.rshift(ls, 16), bit.band(ls, 0xffff)
  end)

  fd:close()
  if not ok then return nil, tostring(a) end
  return a, b, c, d
end

--- The four parts joined, for display. nil when there is no resource.
function M.file_version_string(path)
  local a, b, c, d = M.file_version(path)
  if not a then return nil end
  return ("%d.%d.%d.%d"):format(a, b, c, d)
end

return M
