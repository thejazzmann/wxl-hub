--[[
  The native folder picker.

  The real implementation is per-OS (COM's IFileOpenDialog on Windows, GTK's GtkFileDialog on
  Linux — different enough in shape, not just in binding syntax, that there is no shared code worth
  factoring out beyond this dispatch) — see core/platform/windows.lua and core/platform/posix.lua.
]]

return { pick = require("core.platform").dialog.pick_folder }
