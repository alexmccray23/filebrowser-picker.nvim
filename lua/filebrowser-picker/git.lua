---@class filebrowser-picker.git
local M = {}

local uv = vim.uv or vim.loop

-- Cache for git status results (keyed by git root realpath)
local git_cache = {}
local CACHE_TTL = 15 * 60 * 1000 -- 15 minutes in milliseconds

-- Cache for .git/index mtime to invalidate cache efficiently
local index_mtime_cache = {}

-- Git status mappings from porcelain format (common exact codes)
local STATUS_CODES = {
  ["??"] = "untracked",
  ["!!"] = "ignored",
  [" M"] = "modified",
  ["M "] = "staged",
  ["MM"] = "modified", -- Modified in both index and working tree
  [" D"] = "deleted",
  ["D "] = "staged",
  ["A "] = "added",
  ["R "] = "renamed",
  ["C "] = "copied",
  ["UU"] = "unmerged",
  ["AA"] = "unmerged",
  ["DD"] = "unmerged",
}

---Resolve a two-character porcelain code to a status, deriving combos
---(e.g. "AM", "AD", "RM") from the index/worktree columns when not
---covered by the exact-match table
---@param code string Two-character XY status code
---@return string
local function status_for(code)
  local mapped = STATUS_CODES[code]
  if mapped then
    return mapped
  end
  local x, y = code:sub(1, 1), code:sub(2, 2)
  if x == "U" or y == "U" then
    return "unmerged"
  end
  if y == "M" then
    return "modified"
  end
  if y == "D" then
    return "deleted"
  end
  if x == "M" or x == "D" then
    return "staged"
  end
  if x == "A" then
    return "added"
  end
  if x == "R" then
    return "renamed"
  end
  if x == "C" then
    return "copied"
  end
  return "unknown"
end

-- Priority system for status (higher = more important)
local STATUS_PRIORITY = {
  unmerged = 30,
  staged = 25,
  deleted = 20,
  modified = 15,
  added = 10,
  renamed = 10,
  copied = 10,
  untracked = 5,
  ignored = 1,
}

---@class filebrowser-picker.GitRoot
---@field key string Realpath of the repo root — consistent cache key across symlinked views
---@field prefix string Unresolved root as walked — shares its prefix with the query path, so
---relative paths must be computed against this (a realpath prefix would not match a path
---browsed through a symlink)

-- Cache git-root lookups per query path: get_status_sync runs for every
-- rendered row, and each lookup is an fs_stat walk plus a realpath
local root_cache = {}
local ROOT_CACHE_TTL = 30 * 1000 -- ms

---Get git root info for a file or directory path
---@param path string
---@return filebrowser-picker.GitRoot|nil
local function get_git_root(path)
  local now = uv.now()
  local hit = root_cache[path]
  if hit and (now - hit.timestamp) < ROOT_CACHE_TTL then
    return hit.root
  end

  local root = nil
  local current = path
  while current ~= "/" do
    local git_dir = current .. "/.git"
    local stat = uv.fs_stat(git_dir)
    if stat then
      root = { key = uv.fs_realpath(current) or current, prefix = current }
      break
    end
    current = current:match "^(.+)/[^/]*$" or "/"
  end

  root_cache[path] = { root = root, timestamp = now }
  return root
end

---Parse git status output
---@param output string Raw git status --porcelain=v1 -z output
---@return table<string, string> Map of file paths to status
local function parse_git_status(output)
  local status_map = {}

  -- Split by null bytes (git --porcelain -z): each record is `XY path`.
  -- Renames/copies are `XY newpath\0oldpath\0` (the ` -> ` separator only
  -- exists in non -z output), so the old path arrives as an extra field
  -- that must be consumed, not parsed as a record of its own.
  local fields = vim.split(output, "\0", { plain = true })
  local i = 1
  while i <= #fields do
    local entry = fields[i]
    i = i + 1

    if entry:len() >= 4 then
      local status_code = entry:sub(1, 2)
      local file_path = entry:sub(4)

      if status_code:find("R", 1, true) or status_code:find("C", 1, true) then
        i = i + 1 -- skip the original-path field of a rename/copy
      end

      local status = status_for(status_code)

      -- Store the highest priority status for this file
      local existing_priority = STATUS_PRIORITY[status_map[file_path]] or 0
      local new_priority = STATUS_PRIORITY[status] or 0

      if new_priority > existing_priority then
        status_map[file_path] = status
      end
    end
  end

  return status_map
end

---Get git status for a directory (async)
---@param root_path string Git repository root path
---@param callback function(status_map: table<string, string>)
local function fetch_git_status(root_path, callback)
  local stdout = uv.new_pipe(false)
  local chunks = {}

  -- The process can exit while stdout still has buffered data in flight, so
  -- the output is only parsed once both the exit code and stdout EOF arrive
  local exit_code = nil
  local stdout_done = false
  local function try_finish()
    if exit_code == nil or not stdout_done then
      return
    end

    if exit_code == 0 then
      local status_map = parse_git_status(table.concat(chunks))

      -- Cache the results
      git_cache[root_path] = {
        status_map = status_map,
        timestamp = uv.now(),
      }

      callback(status_map)
    else
      -- Git command failed, return empty status
      callback {}
    end
  end

  local handle
  handle = uv.spawn("git", {
    stdio = { nil, stdout, nil },
    cwd = root_path,
    args = {
      "--no-pager",
      "status",
      "--porcelain=v1",
      "--ignored=matching",
      "-z",
      "-unormal", -- Include untracked files
    },
  }, function(code)
    if handle and not handle:is_closing() then
      handle:close()
    end
    exit_code = code
    try_finish()
  end)

  if not handle then
    stdout:close()
    callback {}
    return
  end

  stdout:read_start(function(err, data)
    if err or not data then
      stdout:read_stop()
      stdout:close()
      stdout_done = true
      try_finish()
      return
    end
    chunks[#chunks + 1] = data
  end)
end

---Look up a path's status with directory-level fallback: git reports
---untracked/ignored directories as single `dir/` records without listing
---their contents, so both the directory item itself and paths inside it
---inherit that entry
---@param status_map table<string, string>
---@param relative_path string
---@return string|nil
local function lookup_status(status_map, relative_path)
  local status = status_map[relative_path]
  if status then
    return status
  end
  local prefix = ""
  for part in relative_path:gmatch "[^/]+" do
    prefix = prefix .. part .. "/"
    local dir_status = status_map[prefix]
    if dir_status then
      return dir_status
    end
  end
  return nil
end

---Check if git index has changed since last cache
---@param git_root string Git repository root
---@return boolean changed Whether index has changed
local function has_index_changed(git_root)
  local index_path = git_root .. "/.git/index"
  local stat = uv.fs_stat(index_path)
  if not stat then
    return false -- No index file, consider unchanged
  end

  local current_mtime = stat.mtime.sec
  local cached_mtime = index_mtime_cache[git_root]

  if cached_mtime ~= current_mtime then
    index_mtime_cache[git_root] = current_mtime
    return true
  end

  return false
end

---Get git status for a file or directory
---@param file_path string Absolute path to file
---@param callback function(status: string|nil)
function M.get_status(file_path, callback)
  local root = get_git_root(file_path)
  if not root then
    callback(nil)
    return
  end

  -- Relative paths are computed against the unresolved prefix so lookups
  -- work when the repo is browsed through a symlinked path
  local relative_path = file_path:sub(#root.prefix + 2)

  local cached = git_cache[root.key]
  local now = uv.now()

  -- Check if cache is valid (not expired and index hasn't changed)
  local cache_valid = cached and (now - cached.timestamp) < CACHE_TTL and not has_index_changed(root.key)

  if cache_valid then
    callback(lookup_status(cached.status_map, relative_path))
    return
  end

  -- Fetch fresh git status; the fetch completes in a fast (libuv) context,
  -- so hand the result back on the main loop
  fetch_git_status(root.key, function(status_map)
    vim.schedule(function()
      callback(lookup_status(status_map, relative_path))
    end)
  end)
end

---Get git status synchronously (for immediate display, may be stale)
---@param file_path string Absolute path to file
---@return string|nil
function M.get_status_sync(file_path)
  local root = get_git_root(file_path)
  if not root then
    return nil
  end

  local cached = git_cache[root.key]
  if not cached then
    return nil
  end

  -- If index has changed significantly, return nil to trigger refresh
  if has_index_changed(root.key) then
    return nil
  end

  local relative_path = file_path:sub(#root.prefix + 2) -- Remove root/ prefix
  return lookup_status(cached.status_map, relative_path)
end

---Invalidate git cache for a specific root or all roots
---@param root_path string|nil If nil, clear all cache
function M.invalidate_cache(root_path)
  if root_path then
    git_cache[root_path] = nil
  else
    git_cache = {}
    root_cache = {}
  end
end

---Preload git status for a directory (optimization for file browsers)
---@param dir_path string Directory to preload git status for
---@param on_complete function? Optional callback when git status is loaded
---@param opts { suppress_cached_callback?: boolean }? Optional behavior overrides
function M.preload_status(dir_path, on_complete, opts)
  local root = get_git_root(dir_path)
  if not root then
    return
  end

  opts = opts or {}
  local suppress_cached_callback = opts.suppress_cached_callback

  local cached = git_cache[root.key]
  local now = uv.now()

  -- Start watcher to invalidate on HEAD/index changes
  if M.watch_repo then
    M.watch_repo(root.key, on_complete)
  end

  -- Check if cache is valid (not expired and index hasn't changed)
  local cache_valid = cached and (now - cached.timestamp) < CACHE_TTL and not has_index_changed(root.key)

  if cache_valid then
    if on_complete and not suppress_cached_callback then
      vim.schedule(on_complete)
    end
    return
  end

  -- Preload in background
  fetch_git_status(root.key, function(status_map)
    -- Status is now cached for future sync calls
    if on_complete then
      vim.schedule(on_complete)
    end
  end)
end

-- Lightweight repo watchers to invalidate cache quickly
local _watchers = {}

---Watch .git/HEAD and .git/index, invalidating cache and optionally calling on_change
---@param root string
---@param on_change function|nil
function M.watch_repo(root, on_change)
  if not root or _watchers[root] then
    return
  end
  local function mkwatch(path)
    local w = uv.new_fs_event()
    if not w then
      return
    end
    -- fs_event callbacks run in a fast (libuv) context where on_change may
    -- touch the picker/UI, so the handler must run on the main loop
    w:start(
      path,
      {},
      vim.schedule_wrap(function()
        M.invalidate_cache(root)
        if on_change then
          pcall(on_change)
        end
        -- kick off a refresh in background
        pcall(M.preload_status, root, on_change)
      end)
    )
    return w
  end
  local head = root .. "/.git/HEAD"
  local index = root .. "/.git/index"
  _watchers[root] = { mkwatch(head), mkwatch(index) }
end

function M.unwatch_repo(root)
  local ws = _watchers[root]
  if not ws then
    return
  end
  for _, w in ipairs(ws) do
    pcall(function()
      w:stop()
      w:close()
    end)
  end
  _watchers[root] = nil
end

return M
