---@class filebrowser-picker.finder
local M = {}

local uv = vim.uv or vim.loop
local util = require "filebrowser-picker.util"
local scanner = require "filebrowser-picker.scanner"
local roots = require "filebrowser-picker.roots"
local actions = require "filebrowser-picker.actions"

---UI selection helper that works with or without Snacks.select
---@param items string[] Items to select from
---@param prompt? string Selection prompt
---@param callback function Callback function
local function ui_select(items, prompt, callback)
  local ok, Snacks = pcall(require, "snacks")
  if ok and Snacks.picker and Snacks.picker.select then
    return Snacks.picker.select(items, { prompt = prompt or "Select" }, callback)
  end
  vim.ui.select(items, { prompt = prompt or "Select" }, callback)
end

---Work around a snacks.nvim close race (present as of 2026-07): when a
---picker closes while a finder coroutine is still suspended, the scheduled
---`finder:close()` swaps `finder.task` for a nop before the aborted
---coroutine dies. Snacks' finder "done" handler then reads the nop task
---(`aborted()` = false) and derefs the already-nil'd `picker.matcher`.
---Pointing `finder.task` back at the dying aborted task makes the handler
---skip the torn-down picker. Only safe/needed when the picker is closed.
---@param picker any
---@param task any The aborted snacks Async task being torn down
local function restore_task_if_closed(picker, task)
  if picker and picker.closed and picker.finder then
    picker.finder.task = task
  end
end

---Start file scanner for file finder mode
---
---Returns a snacks async finder: a function that runs inside the picker's
---finder coroutine and streams items via `cb`. Scanner output arrives on
---libuv callbacks, so it is staged in a queue and drained on the coroutine
---with suspend/resume (same pattern as snacks.picker.source.proc). Snacks
---aborts the coroutine on close/re-find, which cancels the scan processes.
---@param opts table Configuration options
---@param state table Multi-root state
---@param ctx table Picker context
---@param setup_git_callback? boolean Whether to set up git refresh callback (skip on initial call)
---@return function? async_finder fun(cb) or nil when not in file finder mode
function M.start_scanner(opts, state, ctx, setup_git_callback)
  if not opts.use_file_finder then
    return nil
  end

  local scan_opts = {
    hidden = opts.hidden,
    follow_symlinks = opts.follow_symlinks,
    respect_gitignore = opts.respect_gitignore,
    use_fd = opts.use_fd,
    use_rg = opts.use_rg,
    excludes = opts.excludes,
    extra_fd_args = opts.extra_fd_args,
    extra_rg_args = opts.extra_rg_args,
    git_status = opts.git_status,
    max_depth = opts.max_depth,
  }

  -- Add refresh callback for git status updates in file finder mode only on non-initial calls
  -- During initial call, git status will preload silently without triggering picker:refresh()
  if setup_git_callback and opts.git_status and ctx and ctx.picker then
    scan_opts._git_refresh_callback = function()
      if ctx.picker and not ctx.picker.closed and ctx.picker.refresh then
        ctx.picker:refresh()
      end
    end
  end

  -- Determine roots to scan
  local scan_roots
  if #state.roots > 1 and (opts.search_all_roots ~= false) then
    scan_roots = state.roots
  else
    scan_roots = { state.roots[state.idx] }
  end

  local scan_fn = scanner.build_scanner(scan_opts, scan_roots)
  local detailed_view = opts.detailed_view

  ---@async
  return function(cb)
    local Async = require "snacks.picker.util.async"
    local Queue = require "snacks.picker.util.queue"
    local task = Async.running()
    if task:aborted() then
      restore_task_if_closed(ctx and ctx.picker, task)
      return
    end
    local queue = Queue.new()
    local done = false
    local aborted = false

    local cancel = scan_fn(function(file_path)
      if aborted then
        return
      end
      queue:push(file_path)
      task:resume()
    end, function()
      done = true
      task:resume()
    end)

    task:on("abort", function()
      aborted = true
      queue:clear()
      if cancel then
        pcall(cancel)
      end
      restore_task_if_closed(ctx and ctx.picker, task)
    end)

    while not (done and queue:empty()) do
      if queue:empty() then
        task:suspend()
      else
        local file_path = queue:pop()
        local name = vim.fs.basename(file_path)
        local item = {
          file = file_path,
          text = name,
          dir = false,
          hidden = name:sub(1, 1) == ".",
          size = 0,
          mtime = 0,
          type = "file",
        }
        cb(item)

        -- Asynchronously fill in stat info if detailed view is enabled;
        -- the item is rendered later, so the fields land in time for display
        if detailed_view then
          uv.fs_stat(file_path, function(err, st)
            if not err and st then
              item.size = st.size or 0
              item.mtime = st.mtime and st.mtime.sec or 0
              item.mode = st.mode
            end
          end)
        end
      end
    end
  end
end

---Build the "../" parent entry for a directory, or nil at filesystem root
---@param cwd string Current working directory
---@return table? parent_item
local function parent_entry(cwd)
  local parent = util.safe_dirname(cwd)
  if not parent or parent == cwd then
    return nil
  end
  return {
    file = parent,
    text = "../",
    dir = true,
    hidden = false,
    size = 0,
    mtime = 0,
    type = "directory",
  }
end

---Read directory contents asynchronously for directory browser mode
---
---Returns a snacks async finder so directory listing never blocks the UI
---(fs_opendir/fs_readdir/fs_stat all run async — important on network
---filesystems). The "../" entry is emitted immediately for responsiveness.
---@param cwd string Current working directory
---@param opts table Configuration options
---@param ctx? table Picker context (used for close-race workaround)
---@return function async_finder fun(cb)
function M.read_directory_async(cwd, opts, ctx)
  ---@async
  return function(cb)
    local Async = require "snacks.picker.util.async"
    local task = Async.running()
    -- Snacks still starts a task that was aborted before its first step, and
    -- anything it emits lands in the list of the finder that replaced it
    if task:aborted() then
      restore_task_if_closed(ctx and ctx.picker, task)
      return
    end
    local results = nil
    local done = false
    local aborted = false

    task:on("abort", function()
      aborted = true
      restore_task_if_closed(ctx and ctx.picker, task)
    end)

    local parent = parent_entry(cwd)
    if parent then
      cb(parent)
      -- Fill in real stat info for the detailed view without blocking
      uv.fs_stat(parent.file, function(err, st)
        if not err and st then
          parent.size = st.size or 0
          parent.mtime = st.mtime and st.mtime.sec or 0
          parent.mode = st.mode
        end
      end)
    end

    util.scan_directory_async(cwd, opts, function(items)
      if aborted then
        return
      end
      results = items
      done = true
      task:resume()
    end)

    while not done do
      task:suspend()
    end

    for _, item in ipairs(results or {}) do
      cb(item)
    end
  end
end

---Read directory contents for directory browser mode (synchronous)
---@param cwd string Current working directory
---@param opts table Configuration options
---@return table[] Directory items
function M.read_directory(cwd, opts)
  local items = util.scan_directory(cwd, opts)

  -- Add "../" entry unless at filesystem root
  local parent = util.safe_dirname(cwd)
  if parent and parent ~= cwd then
    -- Get actual stat info for parent directory
    local uv = vim.uv or vim.loop
    local stat = uv.fs_stat(parent)
    local parent_mtime = stat and stat.mtime and stat.mtime.sec or 0
    local parent_size = stat and stat.size or 0

    table.insert(items, 1, {
      file = parent,
      text = "../",
      dir = true,
      hidden = false,
      size = parent_size,
      mtime = parent_mtime,
      type = "directory",
    })
  end

  return items
end

---Create finder function for snacks picker
---@param opts table Configuration options
---@param state table Multi-root state
---@return function Finder function
function M.create_finder(opts, state)
  local is_initial_call = true

  return function(_, ctx)
    -- Merge static and dynamic ctx.picker.opts to enable git signs rendering
    local current_opts = opts
    if ctx and ctx.picker and ctx.picker.opts then
      current_opts = vim.tbl_deep_extend("keep", ctx.picker.opts, opts)
    end

    -- Only set git refresh callback on non-initial calls to avoid stack overflow during picker init
    -- During initial call, git status will preload silently without triggering picker:refresh()
    -- which avoids the snacks.nvim stack overflow issue with update_titles
    local setup_git_callback = not is_initial_call
    is_initial_call = false

    local cwd = (ctx and ctx.picker and ctx.picker:cwd()) or state.roots[state.idx]

    -- File finder mode searches the roots; once the user navigates anywhere
    -- else, browse that directory until they return to a root.
    -- Always rebuild scanner on (re)invoke so it follows state changes;
    -- snacks aborts the previous finder coroutine, cancelling the old scan
    if opts.use_file_finder and roots.index_of(state, cwd) then
      return M.start_scanner(current_opts, state, ctx, setup_git_callback) or {}
    else
      -- Add refresh callback for git status updates only on non-initial calls
      if setup_git_callback and current_opts.git_status and ctx and ctx.picker then
        current_opts._git_refresh_callback = function()
          if ctx.picker and not ctx.picker.closed and ctx.picker.refresh then
            ctx.picker:refresh()
          end
        end
      end

      if current_opts.async_directory_scan ~= false then
        return M.read_directory_async(cwd, current_opts, ctx)
      end
      return M.read_directory(cwd, current_opts)
    end
  end
end

---Create format function for picker items
---@param opts table Configuration options
---@return function Format function
function M.create_format_function(opts)
  return function(item, picker)
    -- Use picker options if available (for dynamic updates like toggle)
    -- Otherwise fall back to the original opts closure
    local active_opts = (picker and picker.opts and picker.opts.opts) or opts
    return actions.format_item(item, active_opts)
  end
end

---Create picker cleanup function
---Scan cancellation is handled by snacks aborting the finder coroutine;
---this only tears down the git repo watchers started during the session.
---@param state table Multi-root state (source of truth for roots; picker.opts has no roots field)
---@return function Cleanup function fun(picker?)
function M.create_cleanup_function(state)
  return function(picker)
    pcall(function()
      local git = require "filebrowser-picker.git"
      local dirs = {}
      if picker and picker.cwd then
        dirs[#dirs + 1] = picker:cwd()
      end
      if state and state.roots then
        vim.list_extend(dirs, state.roots)
      end
      for _, dir in ipairs(dirs) do
        local root = util.get_git_root(dir)
        if root then
          git.unwatch_repo(root)
        end
      end
    end)
  end
end

-- Export ui_select for use by other modules
M.ui_select = ui_select

return M
