---@class filebrowser-picker.history
local M = {}

local uv = vim.uv or vim.loop

-- Default history settings
local DEFAULT_HISTORY_FILE = vim.fn.stdpath "data" .. "/filebrowser-picker/history"
local DEFAULT_MAX_ENTRIES = 50
local FLUSH_DELAY_MS = 1000

-- In-memory session state per history file. Directory changes only touch
-- this table; disk writes happen on a debounced timer (and on VimLeavePre),
-- so navigation never does file I/O. At flush time the session is merged
-- with freshly-read disk contents, so concurrent Neovim instances don't
-- clobber each other's entries.
---@type table<string, {history: table, dirty: boolean, timer: uv.uv_timer_t?}>
local sessions = {}
local leave_autocmd_registered = false

---Ensure history directory exists
---@param history_file string Path to history file
---@return boolean success
local function ensure_history_dir(history_file)
  local dir = vim.fn.fnamemodify(history_file, ":h")

  -- Check if directory already exists
  if vim.fn.isdirectory(dir) == 1 then
    -- Verify it's writable (filewritable returns 2 for writable directories)
    if vim.fn.filewritable(dir) ~= 2 then
      vim.notify(string.format("filebrowser-picker: History directory exists but is not writable: %s", dir), vim.log.levels.ERROR)
      return false
    end
    return true
  end

  -- Try to create directory with parents
  local ok, result = pcall(vim.fn.mkdir, dir, "p")
  if not ok or result == 0 then
    vim.notify(string.format("filebrowser-picker: Failed to create history directory: %s", dir), vim.log.levels.ERROR)
    return false
  end

  return true
end

---Read history state from disk (never consults the in-memory session)
---@param history_file string Path to history file
---@return table history_data
local function read_history_file(history_file)
  local history = {
    last_dir = nil,
    recent_dirs = {},
    roots_history = {},
  }

  if vim.fn.filereadable(history_file) == 0 then
    return history
  end

  local ok, content = pcall(vim.fn.readfile, history_file)
  if not ok then
    return history
  end

  local json_str = table.concat(content, "\n")
  if json_str == "" then
    return history
  end

  -- Parse JSON safely
  local parsed_ok, parsed = pcall(vim.json.decode, json_str)
  if parsed_ok and type(parsed) == "table" then
    history = vim.tbl_deep_extend("keep", parsed, history)
  end

  return history
end

---Get (or create) the in-memory session for a history file
---@param history_file? string
---@return {history: table, dirty: boolean, timer: uv.uv_timer_t?} session
---@return string history_file Resolved history file path
local function session_for(history_file)
  history_file = history_file or DEFAULT_HISTORY_FILE
  local session = sessions[history_file]
  if not session then
    session = { history = read_history_file(history_file), dirty = false, timer = nil }
    sessions[history_file] = session

    -- Make sure pending entries survive :qa even within the debounce window
    if not leave_autocmd_registered then
      leave_autocmd_registered = true
      vim.api.nvim_create_autocmd("VimLeavePre", {
        group = vim.api.nvim_create_augroup("filebrowser-picker.history", { clear = true }),
        callback = function()
          M.flush_all()
        end,
      })
    end
  end
  return session, history_file
end

---Merge the session's history into freshly-read disk state.
---Disk-only recent_dirs keep their order ahead of this session's entries
---(ours are the most recently touched here); roots_history is a union by
---key where the newest timestamp wins.
---@param disk table
---@param ours table
---@return table merged
local function merge_histories(disk, ours)
  local merged = {
    last_dir = ours.last_dir or disk.last_dir,
    recent_dirs = {},
    roots_history = {},
  }

  local ours_dirs = {}
  for _, dir in ipairs(ours.recent_dirs or {}) do
    ours_dirs[dir] = true
  end
  for _, dir in ipairs(disk.recent_dirs or {}) do
    if not ours_dirs[dir] then
      table.insert(merged.recent_dirs, dir)
    end
  end
  vim.list_extend(merged.recent_dirs, ours.recent_dirs or {})

  local roots_by_key = {}
  for _, list in ipairs { disk.roots_history or {}, ours.roots_history or {} } do
    for _, entry in ipairs(list) do
      local key = entry.key or table.concat(entry.roots or {}, "|")
      local existing = roots_by_key[key]
      if not existing or (entry.timestamp or 0) >= (existing.timestamp or 0) then
        roots_by_key[key] = entry
      end
    end
  end
  for _, entry in pairs(roots_by_key) do
    table.insert(merged.roots_history, entry)
  end
  table.sort(merged.roots_history, function(a, b)
    return (a.timestamp or 0) < (b.timestamp or 0)
  end)
  while #merged.roots_history > 20 do
    table.remove(merged.roots_history, 1)
  end

  return merged
end

---Schedule a debounced flush for a history file's session
---@param history_file string
local function schedule_flush(history_file)
  local session = sessions[history_file]
  if not session then
    return
  end
  session.dirty = true
  if not session.timer then
    session.timer = uv.new_timer()
  end
  if session.timer then
    session.timer:stop()
    session.timer:start(FLUSH_DELAY_MS, 0, function()
      vim.schedule(function()
        M.flush(history_file)
      end)
    end)
  else
    -- No timer available; write through rather than lose the entry
    M.flush(history_file)
  end
end

---Write a session's pending changes to disk (merging with disk contents)
---@param history_file? string Path to history file
---@return boolean success (true when nothing was pending)
function M.flush(history_file)
  history_file = history_file or DEFAULT_HISTORY_FILE
  local session = sessions[history_file]
  if not session or not session.dirty then
    return true
  end

  local merged = merge_histories(read_history_file(history_file), session.history)
  session.history = merged
  session.dirty = false
  return M.save_history(merged, history_file)
end

---Flush all pending history sessions (used on VimLeavePre)
function M.flush_all()
  for history_file in pairs(sessions) do
    M.flush(history_file)
  end
end

---Load history: the live in-memory state when this session has one,
---otherwise read from file
---@param history_file? string Path to history file (default: standard location)
---@return table history_data
function M.load_history(history_file)
  history_file = history_file or DEFAULT_HISTORY_FILE
  local session = sessions[history_file]
  if session then
    return vim.deepcopy(session.history)
  end
  return read_history_file(history_file)
end

---Save history to file
---@param history table History data to save
---@param history_file? string Path to history file (default: standard location)
---@return boolean success
function M.save_history(history, history_file)
  history_file = history_file or DEFAULT_HISTORY_FILE

  if not ensure_history_dir(history_file) then
    return false
  end

  -- Limit recent_dirs to max entries
  local max_entries = DEFAULT_MAX_ENTRIES
  if #history.recent_dirs > max_entries then
    -- Keep most recent entries
    local new_recent = {}
    for i = #history.recent_dirs - max_entries + 1, #history.recent_dirs do
      table.insert(new_recent, history.recent_dirs[i])
    end
    history.recent_dirs = new_recent
  end

  local ok, json_str = pcall(vim.json.encode, history)
  if not ok then
    vim.notify("filebrowser-picker: Failed to encode history", vim.log.levels.ERROR)
    return false
  end

  local write_ok, err = pcall(vim.fn.writefile, vim.split(json_str, "\n"), history_file)
  if not write_ok then
    vim.notify("filebrowser-picker: Failed to write history: " .. (err or "unknown error"), vim.log.levels.ERROR)
    return false
  end

  return true
end

---Add directory to history (memory only; persisted by the debounced flush)
---@param dir string Directory path to add
---@param history_file? string Path to history file
function M.add_to_history(dir, history_file)
  if not dir or dir == "" then
    return
  end

  -- Normalize path
  dir = vim.fn.fnamemodify(dir, ":p"):gsub("/$", "")
  if dir == "" then
    dir = "/"
  end

  local session, file = session_for(history_file)
  local history = session.history

  -- Update last directory
  history.last_dir = dir

  -- Add to recent directories (avoiding duplicates)
  history.recent_dirs = history.recent_dirs or {}

  -- Remove existing entry if present
  for i = #history.recent_dirs, 1, -1 do
    if history.recent_dirs[i] == dir then
      table.remove(history.recent_dirs, i)
    end
  end

  -- Add to end (most recent)
  table.insert(history.recent_dirs, dir)

  schedule_flush(file)
end

---Get last directory from history
---@param history_file? string Path to history file
---@return string? last_dir
function M.get_last_dir(history_file)
  local history = M.load_history(history_file)

  -- Verify directory still exists
  if history.last_dir and vim.fn.isdirectory(history.last_dir) == 1 then
    return history.last_dir
  end

  return nil
end

---Get recent directories from history
---@param history_file? string Path to history file
---@param limit? number Maximum number of entries to return
---@return string[] recent_dirs
function M.get_recent_dirs(history_file, limit)
  local history = M.load_history(history_file)
  limit = limit or 10

  local recent = {}
  local count = 0

  -- Get most recent entries, filtering out non-existent directories
  for i = #history.recent_dirs, 1, -1 do
    local dir = history.recent_dirs[i]
    if vim.fn.isdirectory(dir) == 1 then
      table.insert(recent, dir)
      count = count + 1
      if count >= limit then
        break
      end
    end
  end

  return recent
end

---Add roots configuration to history (memory only; persisted by the debounced flush)
---@param roots string[] Root directories
---@param history_file? string Path to history file
function M.add_roots_to_history(roots, history_file)
  if not roots or #roots == 0 then
    return
  end

  local session, file = session_for(history_file)
  local history = session.history
  history.roots_history = history.roots_history or {}

  -- Create a key for this roots configuration
  local roots_key = table.concat(roots, "|")

  -- Add timestamp
  local entry = {
    roots = vim.list_extend({}, roots), -- the picker edits its own list in place
    timestamp = os.time(),
    key = roots_key,
  }

  -- Remove existing entry with same roots
  for i = #history.roots_history, 1, -1 do
    if history.roots_history[i].key == roots_key then
      table.remove(history.roots_history, i)
    end
  end

  -- Add to end (most recent)
  table.insert(history.roots_history, entry)

  -- Limit to reasonable number
  local max_roots_history = 20
  if #history.roots_history > max_roots_history then
    table.remove(history.roots_history, 1)
  end

  schedule_flush(file)
end

---Get recent roots configurations from history
---@param history_file? string Path to history file
---@param limit? number Maximum number of entries to return
---@return table[] recent_roots Array of {roots=string[], timestamp=number}
function M.get_recent_roots(history_file, limit)
  local history = M.load_history(history_file)
  limit = limit or 5

  local recent = {}
  local count = 0

  -- Get most recent entries, filtering out non-existent directories
  for i = #history.roots_history, 1, -1 do
    local entry = history.roots_history[i]
    if entry.roots then
      -- Verify at least one root still exists
      local valid = false
      for _, root in ipairs(entry.roots) do
        if vim.fn.isdirectory(root) == 1 then
          valid = true
          break
        end
      end

      if valid then
        table.insert(recent, entry)
        count = count + 1
        if count >= limit then
          break
        end
      end
    end
  end

  return recent
end

---Clear history (drops the in-memory session and deletes the file)
---@param history_file? string Path to history file
---@return boolean success
function M.clear_history(history_file)
  history_file = history_file or DEFAULT_HISTORY_FILE

  local session = sessions[history_file]
  if session then
    if session.timer then
      pcall(function()
        session.timer:stop()
        session.timer:close()
      end)
    end
    sessions[history_file] = nil
  end

  local ok, err = pcall(vim.fn.delete, history_file)
  if not ok and err ~= 0 then
    vim.notify("filebrowser-picker: Failed to clear history: " .. (err or "unknown error"), vim.log.levels.ERROR)
    return false
  end

  return true
end

return M
