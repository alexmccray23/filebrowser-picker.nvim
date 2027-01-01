---@class FileBrowserScanner
local M = {}

local uv = vim.uv or vim.loop
local has_executable = require("filebrowser-picker.util").has_executable
local notify = require "filebrowser-picker.notify"

-- Enough for any error message; an unreadable tree can print a line per directory
local MAX_STDERR = 4096

---Spawn a process and stream output line by line
---@param cmd string
---@param args string[]
---@param on_line function(string)
---@param on_exit fun(code: number, stderr: string)?
---@param cwd string? working directory
---@return function cancel function
local function spawn_streaming(cmd, args, on_line, on_exit, cwd)
  local stdout = uv.new_pipe(false)
  local stderr = uv.new_pipe(false)
  local handle, spawn_err

  -- The process can exit while its pipes still have buffered data in flight, so
  -- completion is only reported once the exit code and both EOFs arrive
  local exit_code = nil
  local stdout_done, stderr_done = false, false
  local errors = ""
  local function try_finish()
    if exit_code ~= nil and stdout_done and stderr_done and on_exit then
      local cb = on_exit
      on_exit = nil
      cb(exit_code, errors)
    end
  end

  handle, spawn_err = uv.spawn(cmd, {
    args = args,
    stdio = { nil, stdout, stderr },
    cwd = cwd,
  }, function(code, _)
    if handle and not handle:is_closing() then
      handle:close()
    end
    exit_code = code
    try_finish()
  end)

  if not handle then
    stdout:close()
    stderr:close()
    if on_exit then
      on_exit(-1, tostring(spawn_err)) -- not a code the tools themselves use
    end
    return function() end
  end

  -- Buffer partial lines: pipe data arrives in arbitrary chunks, so a path can
  -- straddle a chunk boundary and must not be emitted as two truncated lines
  local partial = ""
  stdout:read_start(function(err, data)
    if err then
      stdout:read_stop()
      stdout:close()
      stdout_done = true
      try_finish()
      return
    end
    if data then
      partial = partial .. data
      local from = 1
      while true do
        local nl = partial:find("\n", from, true)
        if not nl then
          break
        end
        local line = partial:sub(from, nl - 1):gsub("\r$", "")
        if line ~= "" then
          on_line(line)
        end
        from = nl + 1
      end
      partial = partial:sub(from)
    else
      -- EOF: flush any trailing line without a newline
      local line = partial:gsub("\r$", "")
      partial = ""
      if line ~= "" then
        on_line(line)
      end
      stdout:read_stop()
      stdout:close()
      stdout_done = true
      try_finish()
    end
  end)

  -- Keep reading past the limit, or the process would block on a full pipe
  stderr:read_start(function(err, data)
    if err or not data then
      stderr:read_stop()
      stderr:close()
      stderr_done = true
      try_finish()
    elseif #errors < MAX_STDERR then
      errors = errors .. data
    end
  end)

  -- Return cancel function
  return function()
    if handle and not handle:is_closing() then
      handle:kill "sigterm"
    end
  end
end

---Build a scanner that runs a command in each root and streams the files it lists
---@param cmd string
---@param args string[]
---@param roots string[]
---@param empty_code? number Exit code meaning "no files", which is not an error
---@return function
local function build_command_scanner(cmd, args, roots, empty_code)
  return function(on_item, on_done)
    local cancelers = {}
    local remaining = #roots
    local finished = false
    local reported = false

    for _, root in ipairs(roots) do
      local found = false
      -- No positional path arg: both tools search the cwd (the root) by
      -- default, and rg would prefix every line with "./" given an explicit "."
      local cancel = spawn_streaming(cmd, args, function(line)
        found = true
        if not finished then
          -- Output is relative to the root, make it absolute
          on_item(vim.fs.joinpath(root, line))
        end
      end, function(code, stderr)
        -- A failure that still listed files (such as one unreadable directory)
        -- is not worth interrupting for. Bad arguments fail in every root, so
        -- only the first failure is shown.
        local message = vim.trim(stderr):match "^[^\r\n]+"
        if code ~= 0 and code ~= empty_code and message and not found and not finished and not reported then
          reported = true
          vim.schedule(function()
            notify.error(("File search failed (%s): %s"):format(cmd, (message:gsub("^" .. cmd .. ": ", ""))))
          end)
        end

        remaining = remaining - 1
        if remaining == 0 and not finished then
          finished = true
          on_done()
        end
      end, root)

      table.insert(cancelers, cancel)
    end

    -- Return overall cancel function
    return function()
      finished = true
      for _, cancel in ipairs(cancelers) do
        cancel()
      end
    end
  end
end

---Build fd scanner
---@param opts table
---@param roots string[]
---@return function
local function build_fd_scanner(opts, roots)
  local base_args = { "--type", "f", "--color", "never" }

  if opts.hidden then
    table.insert(base_args, "--hidden")
  end

  if opts.follow_symlinks then
    table.insert(base_args, "--follow")
  end

  -- Add max depth limit
  local max_depth = opts.max_depth or 32
  table.insert(base_args, "--max-depth")
  table.insert(base_args, tostring(max_depth))

  -- Add excludes
  local excludes = opts.excludes or {}
  if not opts.respect_gitignore then
    table.insert(base_args, "--no-ignore")
    table.insert(base_args, "--no-ignore-vcs")
  end

  for _, pattern in ipairs(excludes) do
    table.insert(base_args, "--exclude")
    table.insert(base_args, pattern)
  end

  -- Add extra fd args if provided
  if opts.extra_fd_args then
    for _, arg in ipairs(opts.extra_fd_args) do
      table.insert(base_args, arg)
    end
  end

  return build_command_scanner("fd", base_args, roots)
end

---Build rg scanner
---@param opts table
---@param roots string[]
---@return function
local function build_rg_scanner(opts, roots)
  local base_args = { "--files", "--color", "never" }

  if opts.hidden then
    table.insert(base_args, "--hidden")
  end

  if opts.follow_symlinks then
    table.insert(base_args, "--follow")
  end

  -- Add max depth limit
  local max_depth = opts.max_depth or 32
  table.insert(base_args, "--max-depth")
  table.insert(base_args, tostring(max_depth))

  if not opts.respect_gitignore then
    table.insert(base_args, "--no-ignore")
    table.insert(base_args, "--no-ignore-vcs")
  end

  -- Add extra rg args if provided
  if opts.extra_rg_args then
    for _, arg in ipairs(opts.extra_rg_args) do
      table.insert(base_args, arg)
    end
  end

  -- Add excludes last: rg lets later globs win, so an extra `-g "*.lua"`
  -- would otherwise bring excluded files back
  for _, pattern in ipairs(opts.excludes or {}) do
    table.insert(base_args, "--glob")
    table.insert(base_args, "!" .. pattern)
  end

  return build_command_scanner("rg", base_args, roots, 1)
end

---Build fallback uv scanner with bounded concurrency
---@param opts table
---@param roots string[]
---@return function
local function build_uv_scanner(opts, roots)
  local MAX_CONCURRENT = 16
  local max_depth = opts.max_depth or 32 -- Default depth limit like fd/rg
  local default_excludes = { ".git", "node_modules", ".venv", "__pycache__", ".DS_Store" }
  local excludes = vim.tbl_extend("force", default_excludes, opts.excludes or {})

  ---Check if path should be excluded
  ---@param path string
  ---@return boolean
  local function should_exclude(path)
    local basename = vim.fs.basename(path)
    for _, pattern in ipairs(excludes) do
      -- Treat plain strings as literal matches; allow regex when user explicitly uses magic chars
      if type(pattern) == "string" then
        local has_magic = pattern:find "[%^%$%(%)%%%.%[%]%*%+%-%?]" ~= nil
        if has_magic then
          -- Treat excludes as literal names by default to avoid regex surprises.
          -- If users want patterns, they can pass a magic pattern themselves.
          if basename:find(pattern, 1, true) then
            return true
          end
        else
          -- Exact name match for common folders like .git, node_modules, etc.
          if basename == pattern then
            return true
          end
        end
      elseif tostring(pattern) and basename:match(tostring(pattern)) then
        return true
      end
    end
    return false
  end

  ---Check if file is hidden
  ---@param name string
  ---@return boolean
  local function is_hidden(name)
    return name:sub(1, 1) == "."
  end

  ---Load gitignore patterns from a directory
  ---@param dir string
  ---@return table
  local function load_gitignore_patterns(dir)
    local patterns = {}
    local gitignore_path = vim.fs.joinpath(dir, ".gitignore")

    local stat = uv.fs_stat(gitignore_path)
    if stat and stat.type == "file" then
      local fd = uv.fs_open(gitignore_path, "r", 438) -- 438 = 0666
      if fd then
        local data = uv.fs_read(fd, stat.size, 0)
        uv.fs_close(fd)

        if data then
          for line in data:gmatch "[^\r\n]+" do
            line = line:gsub("^%s*", ""):gsub("%s*$", "") -- trim whitespace
            if line ~= "" and not line:match "^#" then
              table.insert(patterns, line)
            end
          end
        end
      end
    end

    return patterns
  end

  ---Check if path matches gitignore patterns
  ---@param path string
  ---@param gitignore_patterns table
  ---@return boolean
  local function matches_gitignore(path, gitignore_patterns)
    local name = vim.fs.basename(path)
    for _, pattern in ipairs(gitignore_patterns) do
      -- Simple pattern matching - this is a basic implementation
      if pattern == name or name:match(pattern:gsub("%*", ".*")) then
        return true
      end
    end
    return false
  end

  return function(on_item, on_done)
    -- Initialize queue with depth tracking
    local queue = {}
    for _, root in ipairs(roots) do
      table.insert(queue, { path = root, depth = 0 })
    end

    local active = 0
    local finished = false
    local visited = {} -- Track visited paths to prevent infinite loops
    local gitignore_cache = {} -- Cache gitignore patterns per directory

    -- Forward declarations: these locals call each other from async callbacks,
    -- so they must be in scope before any of the bodies are compiled
    local process_next, process_directory_impl

    local function process_directory(dir_entry)
      if finished then
        return
      end

      local dir = dir_entry.path
      local depth = dir_entry.depth

      -- Prevent infinite loops with symlinks (async)
      uv.fs_realpath(dir, function(err, real_path)
        real_path = real_path or dir
        if visited[real_path] then
          -- This directory was counted as active by process_next; release it
          -- or the scan never reaches the done condition
          active = active - 1
          if not finished then
            process_next()
          end
          return
        end
        visited[real_path] = true
        process_directory_impl(dir, depth)
      end)
    end

    function process_directory_impl(dir, depth)
      if finished then
        return
      end

      -- Load gitignore patterns for this directory if respecting gitignore
      local gitignore_patterns = {}
      if opts.respect_gitignore then
        if not gitignore_cache[dir] then
          gitignore_cache[dir] = load_gitignore_patterns(dir)
        end
        gitignore_patterns = gitignore_cache[dir]
      end

      uv.fs_scandir(dir, function(err, handle)
        active = active - 1

        if not err and handle then
          while true do
            local name, type = uv.fs_scandir_next(handle)
            if not name then
              break
            end

            local full_path = vim.fs.joinpath(dir, name)

            -- Skip hidden files if not requested
            if not opts.hidden and is_hidden(name) then
              goto continue
            end

            -- Skip excluded patterns
            if should_exclude(full_path) then
              goto continue
            end

            -- Skip gitignore patterns if respecting gitignore
            if opts.respect_gitignore and matches_gitignore(full_path, gitignore_patterns) then
              goto continue
            end

            if type == "file" then
              on_item(full_path)
            elseif type == "directory" then
              -- Only add directory to queue if we haven't exceeded max depth
              if depth < max_depth then
                table.insert(queue, { path = full_path, depth = depth + 1 })
              end
            elseif type == "link" and opts.follow_symlinks then
              -- For symlinks, check what they point to (with loop protection) - async.
              -- Count the resolution as active work so the scan neither finishes
              -- before the callbacks land nor drops directories they enqueue.
              active = active + 1
              uv.fs_realpath(full_path, function(real_err, real_target)
                if not real_err and real_target and not visited[real_target] then
                  uv.fs_stat(full_path, function(stat_err, stat)
                    if not stat_err and stat then
                      if stat.type == "file" then
                        on_item(full_path)
                      elseif stat.type == "directory" and depth < max_depth then
                        table.insert(queue, { path = full_path, depth = depth + 1 })
                      end
                    end
                    active = active - 1
                    if not finished then
                      process_next()
                    end
                  end)
                else
                  active = active - 1
                  if not finished then
                    process_next()
                  end
                end
              end)
            end

            ::continue::
          end
        end

        -- Continue processing without manual scheduling
        if not finished then
          process_next()
        end
      end)
    end

    function process_next()
      if finished then
        return
      end

      -- Process up to MAX_CONCURRENT directories
      while active < MAX_CONCURRENT and #queue > 0 do
        local dir_entry = table.remove(queue, 1)
        active = active + 1
        process_directory(dir_entry)
      end

      -- Check if we're done
      if active == 0 and #queue == 0 and not finished then
        finished = true
        on_done()
      end
    end

    -- Start processing immediately
    process_next()

    -- Return cancel function
    return function()
      finished = true
    end
  end
end

---Build the appropriate scanner based on available tools and options
---@param opts table
---@param roots string[]
---@return function scanner function that takes (on_item, on_done) and returns cancel function
function M.build_scanner(opts, roots)
  -- Default options
  opts = vim.tbl_extend("keep", opts or {}, {
    hidden = false,
    follow_symlinks = false,
    respect_gitignore = true,
    use_fd = true,
    use_rg = true,
    excludes = {},
    git_status = false,
  })

  -- Preload git status for all roots if enabled
  if opts.git_status then
    local git = require "filebrowser-picker.git"
    for _, root in ipairs(roots) do
      git.preload_status(root, opts._git_refresh_callback)
    end
  end

  -- Scanner selection priority: rg > fd > uv
  -- All scanners have good performance - rg/fd offer additional features
  if opts.use_rg and has_executable "rg" then
    return build_rg_scanner(opts, roots)
  elseif opts.use_fd and has_executable "fd" then
    return build_fd_scanner(opts, roots)
  else
    return build_uv_scanner(opts, roots)
  end
end

return M
