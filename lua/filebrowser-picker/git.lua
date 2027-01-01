---@class filebrowser-picker.git
local M = {}

local uv = vim.uv or vim.loop

-- Last known status map per repo (keyed by git root realpath). Shown right away
-- while a fresh one loads; there is no expiry check because editing a file
-- changes nothing under .git that could reveal the cache is stale.
local git_cache = {}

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
---@param callback function(status_map: table<string, string>) Runs in a fast (libuv) context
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
      git_cache[root_path] = status_map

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
      "--no-optional-locks", -- never write the index: it would block the user's git and trigger our watcher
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

-- Status fetches in progress per repo; `queued` holds callbacks that arrived
-- meanwhile and need a run of their own
---@type table<string, { queued?: function[] }>
local running = {}

---Fetch fresh status with at most one git process per repo. Requests made
---while one is running share a single follow-up run, since the running one may
---have already read past the change they are about.
---@param root string Git repository root path
---@param callbacks function[] Each called on the main loop with the status map
local function refresh_status(root, callbacks)
  local job = running[root]
  if job then
    job.queued = vim.list_extend(job.queued or {}, callbacks)
    return
  end

  job = {}
  running[root] = job
  fetch_git_status(root, function(status_map)
    running[root] = nil
    vim.schedule(function()
      for _, callback in ipairs(callbacks) do
        callback(status_map)
      end
    end)
    if job.queued then
      refresh_status(root, job.queued)
    end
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

---Get up-to-date git status for a file or directory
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
  refresh_status(root.key, {
    function(status_map)
      callback(lookup_status(status_map, relative_path))
    end,
  })
end

---Get the last loaded git status (for rendering; never blocks or spawns git)
---@param file_path string Absolute path to file
---@return string|nil
function M.get_status_sync(file_path)
  local root = get_git_root(file_path)
  local status_map = root and git_cache[root.key]
  if not status_map then
    return nil
  end

  local relative_path = file_path:sub(#root.prefix + 2) -- Remove root/ prefix
  return lookup_status(status_map, relative_path)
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

---Load fresh git status for the repo containing a directory and keep it
---updated when the repo changes, until M.unwatch(on_update)
---@param dir_path string Directory to load git status for
---@param on_update function? Called on the main loop after each load
function M.preload_status(dir_path, on_update)
  local root = get_git_root(dir_path)
  if not root then
    return
  end
  if on_update then
    M.watch_repo(root.key, on_update)
  end
  refresh_status(root.key, { on_update })
end

---Find the directory holding a repo's index and HEAD. In linked worktrees and
---submodules `.git` is a file pointing at it.
---@param root string
---@return string?
local function find_git_dir(root)
  local path = root .. "/.git"
  local stat = uv.fs_stat(path)
  if not stat or stat.type == "directory" then
    return stat and path
  end
  local file = io.open(path)
  local target = file and (file:read "*l" or ""):match "^gitdir: (.+)$"
  if file then
    file:close()
  end
  if target and target:sub(1, 1) ~= "/" then
    target = root .. "/" .. target
  end
  return target
end

-- One watcher per repo, reporting to whichever picker asked last
---@type table<string, { handle: uv.uv_fs_event_t, on_change: function }>
local watchers = {}

---Reload status whenever the repo's index or HEAD changes
---@param root string
---@param on_change function Called on the main loop once the new status is loaded
function M.watch_repo(root, on_change)
  if watchers[root] then
    watchers[root].on_change = on_change
    return
  end

  local git_dir = find_git_dir(root)
  local handle = git_dir and uv.new_fs_event()
  if not handle then
    return
  end
  local watcher = { handle = handle, on_change = on_change }
  -- Watch the directory: git replaces these files instead of writing to them,
  -- and a watch on the file itself dies with the first replacement
  local started = handle:start(git_dir, {}, function(err, filename)
    if err or (filename and filename ~= "index" and filename ~= "HEAD") then
      return
    end
    vim.schedule(function()
      if watchers[root] == watcher then
        refresh_status(root, { watcher.on_change })
      end
    end)
  end)
  if not started then
    handle:close()
    return
  end
  watchers[root] = watcher
end

---Stop every watcher reporting to a callback
---@param on_change function
function M.unwatch(on_change)
  for root, watcher in pairs(watchers) do
    if watcher.on_change == on_change then
      watcher.handle:stop()
      watcher.handle:close()
      watchers[root] = nil
    end
  end
end

return M
