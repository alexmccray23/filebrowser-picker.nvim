-- lua/filebrowser-picker/perf_batch.lua
-- DEPRECATED: refresh batching is no longer needed.
--
-- The file finder now streams items through snacks.nvim's async finder
-- coroutine, which batches list updates natively (see finder.start_scanner).
-- The previous implementation here wrapped the item list in a proxy table
-- after the scanner had already captured a direct reference to it, so the
-- proxy never observed appends and the feature was a silent no-op.
--
-- This module is kept as a stub so existing configs with
-- `performance.refresh_batching = true` don't error.
local M = {}

---@deprecated Snacks' async finder batches refreshes natively; this is a no-op.
function M.install(_)
  vim.schedule(function()
    vim.notify_once("filebrowser-picker: `performance.refresh_batching` is deprecated and has no effect; snacks' async finder batches updates natively", vim.log.levels.WARN)
  end)
end

return M
