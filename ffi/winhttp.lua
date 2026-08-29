--[[
  HTTPS client.

  The real implementation is per-OS (WinHTTP on Windows, libcurl on Linux — see
  core/platform/windows.lua and core/platform/posix.lua) behind a shared contract: `get(url, opts)`
  and `download(url, dest, opts)`, both returning `{ status, ..., etag }`. `raw_url` needs no OS at
  all, so it stays here rather than being duplicated into both platform files.
]]

local platform = require("core.platform")

local M = {
  get      = platform.http.get,
  download = platform.http.download,
}

--- Convenience for the registry: raw.githubusercontent URL for a repo path.
function M.raw_url(repo, ref, path)
  return ("https://raw.githubusercontent.com/%s/%s/%s"):format(repo, ref, path)
end

return M
