local M = {}

local uv = vim.uv or vim.loop
local util = require "filebrowser-picker.util"
local notify = require "filebrowser-picker.notify"
local git = require "filebrowser-picker.git"
local delete = require "filebrowser-picker.delete"
local events = require "filebrowser-picker.events"

---@class FileBrowserItem
---@field file string Absolute path to the file/directory
---@field text string Display text
---@field dir boolean Whether this is a directory
---@field hidden boolean Whether this is a hidden file/directory
---@field size number File size in bytes
---@field mtime number Last modified time
---@field type string File type (file, directory, symlink)

---Format item for display in picker
---@param item FileBrowserItem
---@param opts table
---@return table
function M.format_item(item, opts)
  local icon, icon_hl = "", nil
  local text_hl = "Normal"

  if item.dir then
    icon, icon_hl = util.icon(item.text, "directory", { fallback = { file = opts.icons.folder_closed } })
    text_hl = "Directory" -- Keep directory name highlighted
  elseif item.type == "link" then
    icon = opts.icons.symlink
    icon_hl = "Special"
    text_hl = "Normal" -- Symlink filename stays normal
  else
    -- Use icon library for files with color support
    icon, icon_hl = util.icon(item.text, "file", { fallback = { file = opts.icons.file } })
    text_hl = "Normal" -- File name stays normal, only icon is colored
  end

  -- Add space after icon for proper spacing
  icon = icon .. " "

  local result

  -- Format detailed view if enabled
  if opts.detailed_view then
    local stat_module = require "filebrowser-picker.stat"

    -- Use default stats if display_stat is not configured
    local display_stat = opts.display_stat or stat_module.default_stats
    local stat_components = stat_module.build_stat_display(item, display_stat, opts)

    -- Build inline display like telescope-file-browser
    result = {
      { "  ", "" },
      { icon, icon_hl or "Normal" },
      { item.text, text_hl },
    }

    -- Reserve fixed space for stats based on configured widths
    local stat_width = stat_module.calculate_stat_width(display_stat)

    -- Get available window width (approximation - picker window is usually most of the screen)
    local win_width = vim.api.nvim_win_get_width(0)
    local available_width = math.floor(win_width * 0.99) -- Use 99% of window width as safe estimate

    -- Calculate filename display width (icon + space + text)
    local filename_width = #item.text + 2 -- +2 for icon and space

    -- Reserve space for stats + git status + some margin
    local reserved_width = stat_width + 3 -- +3 for git status and margins

    -- Calculate padding to right-align stats within available space
    local max_filename_area = available_width - reserved_width
    local padding_length = math.max(max_filename_area - filename_width, 2) -- Minimum 2 spaces

    -- Ensure we don't go crazy with padding on very wide windows
    padding_length = math.min(padding_length, 80)

    table.insert(result, { string.rep(" ", padding_length), "Normal" })

    -- Add stat components inline
    for _, component in ipairs(stat_components) do
      if type(component) == "table" and component[1] then
        local text = component[1]
        local hl = component[2] or "Comment"

        -- Handle highlight function case (for mode permissions)
        if type(hl) == "function" then
          -- For now, just use the text without complex highlighting
          table.insert(result, { text, "Comment" })
        else
          table.insert(result, { text, hl })
        end
      end
    end

    if opts.git_status then
      local git_status = git.get_status_sync(item.file)
      if git_status then
        local git_icon = opts.icons.git[git_status] or " "
        local git_hl = opts.git_status_hl[git_status] or "Normal"

        if git_status == "staged" then
          git_icon = opts.icons.git.staged
        end

        if git_icon and git_icon ~= "" then
          result[1] = { (git_icon .. " "), git_hl }
        end
      end
    end
  else
    -- Normal view
    result = {
      { "  ", "" },
      { icon, icon_hl or "Normal" },
      { item.text, text_hl },
    }

    if opts.git_status then
      local git_status = git.get_status_sync(item.file)
      if git_status then
        local git_icon = opts.icons.git[git_status] or " "
        local git_hl = opts.git_status_hl[git_status] or "Normal"

        if git_status == "staged" then
          git_icon = opts.icons.git.staged
        end

        if git_icon and git_icon ~= "" then
          result[1] = { (git_icon .. " "), git_hl }
        end
      end
    end
  end

  return result
end

---Safe path normalization for async context
---@param path string
---@return string
local function safe_normalize_path(path)
  -- Simple path normalization without vim.fs functions
  path = path:gsub("/+", "/") -- Replace multiple slashes with single
  path = path:gsub("/$", "") -- Remove trailing slash
  if path == "" then
    path = "/"
  end
  return path
end

---Navigate to a new directory with state management
---@param picker any
---@param path string
---@param state? table Optional state object for previous directory tracking
---@param update_title? boolean Whether to update title (default: true)
local function navigate_to_directory(picker, path, state, update_title)
  -- Default update_title to true for backward compatibility
  if update_title == nil then
    update_title = true
  end

  -- Normalize the path safely
  path = safe_normalize_path(path)

  -- Ensure directory exists
  if not util.is_directory(path) then
    notify.warn("Not a directory: " .. path)
    return false
  end

  -- Update previous directory state before navigation
  if state then
    state.prev_dir = picker:cwd()
  end

  -- Change picker's working directory (following snacks explorer pattern)
  util.set_picker_cwd(picker, path)

  -- Update the picker title if requested (let caller handle complex titles)
  if update_title then
    picker.title = path
    picker:update_titles()
  end

  -- Clear any search pattern to show directory contents
  picker.input:set("", "")

  -- Refresh the picker
  picker:find {
    on_done = function()
      -- Focus on first item
      picker.list:view(1)
    end,
  }

  return true
end

---Action: Confirm/Open selected item
---@param picker any
---@param item FileBrowserItem
function M.confirm(picker, item)
  if not item then
    return
  end

  -- Check if this should be treated as a directory
  local is_directory = item.dir

  if is_directory then
    -- Navigate to directory (without state management for backward compatibility)
    navigate_to_directory(picker, item.file)
  else
    -- Emit confirm event
    local opts = (picker and picker.opts and picker.opts.opts) or {}
    local confirm_callback = events.create_callback_wrapper(events.events.CONFIRM, opts.on_confirm, { item = item })
    confirm_callback(item)

    -- Open file and close picker
    picker:close()
    vim.cmd("edit " .. vim.fn.fnameescape(item.file))
  end
end

---Action: Confirm/Open selected item with state management
---@param picker any
---@param item FileBrowserItem
---@param state table Multi-root state for previous directory tracking
function M.confirm_with_state(picker, item, state)
  if not item then
    return
  end

  -- Check if this should be treated as a directory
  local is_directory = item.dir

  -- Network filesystem safety: double-check directory status if initially detected as file
  if not is_directory then
    local stat = uv.fs_stat(item.file)
    is_directory = stat and stat.type == "directory"
  end

  -- For symlinks, also check if they point to directories (when follow_symlinks is enabled)
  if not is_directory and item.type == "link" then
    local picker_opts = (picker and picker.opts) or {}
    if picker_opts.follow_symlinks then
      local stat = uv.fs_stat(item.file)
      is_directory = stat and stat.type == "directory"
    end
  end

  if is_directory then
    -- Navigate to directory with state management
    navigate_to_directory(picker, item.file, state)
  else
    -- Emit confirm event
    local opts = (picker and picker.opts and picker.opts.opts) or {}
    local confirm_callback = events.create_callback_wrapper(events.events.CONFIRM, opts.on_confirm, { item = item })
    confirm_callback(item)

    -- Open file and close picker
    picker:close()
    vim.cmd("edit " .. vim.fn.fnameescape(item.file))
  end
end

---Action: Conditional backspace - goto parent if prompt empty, otherwise backspace
---@param picker any
function M.conditional_backspace(picker)
  if picker.input:get() == "" then
    M.goto_parent(picker)
  else
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<BS>", true, false, true), "tn", false)
  end
end

---Action: Go to parent directory
---@param picker any
function M.goto_parent(picker)
  -- Try multiple ways to get current directory
  local current = nil
  if picker and picker.cwd then
    current = picker:cwd()
  elseif picker and picker.dir then
    current = picker:dir()
  elseif picker and picker.input and picker.input.filter then
    current = picker.input.filter.cwd
  end

  -- Fallback to system cwd
  current = current or uv.cwd()

  if current ~= nil then
    local parent = util.safe_dirname(current)

    if parent and parent ~= current then
      navigate_to_directory(picker, parent)
    end
  end
end

---Action: Go to home directory
---@param picker any
function M.goto_home(picker)
  local home_dir = os.getenv "HOME" or ("/home/" .. (os.getenv "USER" or "user"))
  navigate_to_directory(picker, home_dir)
end

---Action: Go to home directory with state management
---@param picker any
---@param state table Multi-root state for previous directory tracking
function M.goto_home_with_state(picker, state)
  local home_dir = os.getenv "HOME" or ("/home/" .. (os.getenv "USER" or "user"))
  navigate_to_directory(picker, home_dir, state, false) -- Let caller handle title updates
end

---Action: Go to current working directory
---@param picker any
function M.goto_cwd(picker)
  -- Use libuv to get cwd safely in async context
  local cwd = uv.cwd()
  if cwd ~= nil then
    navigate_to_directory(picker, cwd)
  end
end

---Action: Go to current working directory with state management
---@param picker any
---@param state table Multi-root state for previous directory tracking
function M.goto_cwd_with_state(picker, state)
  -- Use libuv to get cwd safely in async context
  local cwd = uv.cwd()
  if cwd ~= nil then
    navigate_to_directory(picker, cwd, state, false) -- Let caller handle title updates
  end
end

---Action: Go to project root (git root)
---@param picker any
function M.goto_project_root(picker)
  -- Try to find git root
  local current_dir = picker:cwd() or uv.cwd()

  -- Walk up the directory tree looking for .git
  local function find_git_root(path)
    while path and path ~= "/" do
      -- Use async-safe directory check
      local uv = vim.uv or vim.loop
      local stat = uv.fs_stat(path .. "/.git")
      if stat and stat.type == "directory" then
        return path
      end
      path = util.safe_dirname(path)
    end
    return nil
  end

  local git_root = find_git_root(current_dir)
  if git_root then
    navigate_to_directory(picker, git_root)
  else
    notify.warn "No git repository found"
  end
end

---Action: Go to previous directory (stored in history)
---@param picker any
function M.goto_previous_dir(picker)
  -- Simple implementation - could be enhanced with full history stack
  local current_dir = picker:cwd()
  if current_dir then
    local parent = util.safe_dirname(current_dir)
    if parent and parent ~= current_dir then
      navigate_to_directory(picker, parent)
    end
  end
end

---Action: Change to selected directory
---@param picker any
---@param item? FileBrowserItem
function M.change_directory(picker, item)
  local target_dir

  if item and item.dir then
    target_dir = item.file
  else
    -- If no item or item is not a directory, use current picker directory
    target_dir = picker:dir()
  end

  navigate_to_directory(picker, target_dir)
end

---Helper: Validate and normalize creation path
---@param input string User input path
---@param base_dir string Base directory to create relative to
---@return string? normalized_path, string? error_message
local function validate_creation_path(input, base_dir)
  -- Trim whitespace
  input = input:gsub("^%s+", ""):gsub("%s+$", "")

  -- Prevent empty paths
  if input == "" then
    return nil, "Path cannot be empty"
  end

  -- Prevent absolute paths (security)
  if input:sub(1, 1) == "/" then
    return nil, "Absolute paths not allowed"
  end

  -- Normalize path separators and resolve relative components
  local parts = {}
  for part in input:gmatch "[^/]+" do
    if part == ".." then
      if #parts > 0 then
        table.remove(parts)
      else
        return nil, "Cannot escape base directory"
      end
    elseif part ~= "." and part ~= "" then
      table.insert(parts, part)
    end
  end

  if #parts == 0 then
    return nil, "Invalid path"
  end

  -- Construct full path
  local relative_path = table.concat(parts, "/")
  local full_path = base_dir .. "/" .. relative_path

  return full_path, nil
end

---Action: Create new file/directory with intelligent path parsing
---@param picker any
function M.create_file(picker)
  vim.ui.input({
    prompt = "Create (supports nested paths): ",
    default = "",
  }, function(input)
    if not input or input == "" then
      return
    end

    local cwd = picker:cwd()
    local is_directory = input:sub(-1) == "/"

    -- Remove trailing slash for path validation
    local clean_input = is_directory and input:sub(1, -2) or input

    -- Validate and normalize the path
    local target_path, error_msg = validate_creation_path(clean_input, cwd)
    if not target_path then
      notify.invalid_path(clean_input, error_msg)
      return
    end

    local success = false
    local created_items = {}

    if is_directory then
      -- Create directory (with parents)
      local ok, err = pcall(vim.fn.mkdir, target_path, "p")
      if ok then
        success = true
        table.insert(created_items, "directory: " .. target_path)
      else
        notify.error("Failed to create directory: " .. (err or "unknown error"))
        return
      end
    else
      -- Create file (with parent directories if needed)
      local parent_dir = vim.fn.fnamemodify(target_path, ":h")

      -- Create parent directories if they don't exist
      if parent_dir ~= cwd and vim.fn.isdirectory(parent_dir) == 0 then
        local ok, err = pcall(vim.fn.mkdir, parent_dir, "p")
        if ok then
          table.insert(created_items, "directories: " .. parent_dir)
        else
          notify.error("Failed to create parent directories: " .. (err or "unknown error"))
          return
        end
      end

      -- Create the file; "wx" fails if it exists instead of truncating it
      local fd, err = uv.fs_open(target_path, "wx", 438) -- 438 = 0666, before umask
      if fd then
        uv.fs_close(fd)
        success = true
        table.insert(created_items, "file: " .. target_path)
      elseif util.path_exists(target_path) then
        notify.error("File already exists: " .. target_path)
        return
      else
        notify.error("Failed to create file: " .. (err or target_path))
        return
      end
    end

    -- Report what was created
    if success then
      notify.created(created_items)

      -- Emit file created event
      events.emit(events.events.FILE_CREATED, {
        path = target_path,
        is_directory = is_directory,
        items = created_items,
      })

      -- Refresh picker
      picker:find { refresh = true }
    end
  end)
end

---Resolve a user-typed destination exactly as Snacks.rename will, so the
---existence check and the rename agree on the path (e.g. for "~/file")
---@param path string
---@return string
local function resolve_destination(path)
  return vim.fs.normalize(vim.fn.fnamemodify(path, ":p"))
end

---Whether moving `from` to `to` would overwrite something. vim.fn.rename()
---replaces existing files without warning, so callers must check first.
---@param from string
---@param to string
---@return boolean
local function would_overwrite(from, to)
  if not util.path_exists(to) then
    return false
  end
  -- On case-insensitive filesystems a case-only rename finds the source itself
  if from ~= to and from:lower() == to:lower() then
    local from_stat, to_stat = uv.fs_lstat(from), uv.fs_lstat(to)
    if from_stat and to_stat and from_stat.dev == to_stat.dev and from_stat.ino == to_stat.ino then
      return false
    end
  end
  return true
end

---Move a path with Snacks' LSP-aware rename and check that it really happened:
---Snacks reports failure only through on_rename, and the underlying rename()
---can succeed as a copy that leaves the original behind
---@param from string
---@param to string
---@return boolean success
---@return string? error
local function move_path(from, to)
  local moved = false
  local ok, err = pcall(function()
    local Snacks = require "snacks"
    -- Snacks uses vim.fn.rename(), which cannot rename broken symlinks
    if not util.is_broken_link(from) and Snacks.rename and Snacks.rename.rename_file then
      Snacks.rename.rename_file {
        from = from,
        to = to,
        on_rename = function(_, _, success)
          moved = success
        end,
      }
    else
      local success, move_err = M._move_file(from, to)
      moved = success or false
      if not success then
        error(move_err, 0)
      end
    end
  end)

  if not moved then
    return false, not ok and tostring(err) or "could not be moved"
  end
  -- A case-only rename on a case-insensitive filesystem still finds `from`
  if from:lower() ~= to:lower() and util.path_exists(from) then
    return false, "copied, but the original could not be removed"
  end
  return true
end

---Action: Rename selected file (using Snacks' LSP-aware rename)
---@param picker any
---@param item? FileBrowserItem
function M.rename(picker, item)
  if not item then
    return
  end
  if util.is_parent_entry(item) then
    notify.warn "Cannot rename the parent directory entry"
    return
  end

  -- Prompt here rather than in Snacks.rename, which overwrites existing files.
  -- Like Snacks, names are relative to the cwd when the file is inside it.
  local from = resolve_destination(item.file)
  local root = vim.fs.normalize(vim.fn.getcwd(0))
  if not vim.startswith(from, root .. "/") then
    root = vim.fs.dirname(from)
  end
  local current_name = from:sub(#root + (root == "/" and 1 or 2))

  vim.ui.input({
    prompt = "New File Name: ",
    default = current_name,
    completion = "file",
  }, function(value)
    if not value or value == "" or value == current_name then
      return
    end

    local to = resolve_destination(root .. "/" .. value)
    if would_overwrite(from, to) then
      notify.error("Destination already exists: " .. to)
      return
    end

    local function on_rename(new_path, old_path, ok)
      if ok then
        -- Emit file renamed event
        events.emit(events.events.FILE_RENAMED, {
          old_path = old_path,
          new_path = new_path,
          item = item,
        })

        -- Refresh picker after successful rename
        picker:find { refresh = true }
      end
    end

    if util.is_broken_link(from) then
      local ok, err = move_path(from, to)
      if not ok then
        notify.error("Failed to rename " .. current_name .. ": " .. (err or "unknown error"))
      end
      on_rename(to, from, ok)
      return
    end

    Snacks.rename.rename_file { from = from, to = to, on_rename = on_rename }
  end)
end

---Action: Move selected file(s) - supports multi-file selection
---@param picker any
---@param item? FileBrowserItem
function M.move(picker, item)
  -- Get selected files, fallback to current item if no selection
  local selected_items = picker:selected()
  if #selected_items == 0 and item then
    selected_items = { item }
  end
  selected_items = vim.tbl_filter(function(itm)
    return not util.is_parent_entry(itm)
  end, selected_items)

  if #selected_items == 0 then
    notify.no_selection "move"
    return
  end

  -- If we have multiple files, move them all to current directory
  if #selected_items > 1 then
    local target_dir = picker:cwd()
    local what = #selected_items .. " files"
    local target_display = vim.fn.fnamemodify(target_dir, ":~:.")

    -- Confirm multi-file move
    vim.ui.select({ "No", "Yes" }, {
      prompt = "Move " .. what .. " to " .. target_display .. "?",
    }, function(_, idx)
      if idx ~= 2 then
        return
      end

      local moved_count = 0
      local errors = {}

      -- Move each file
      for _, itm in ipairs(selected_items) do
        local from = itm.file
        local name = vim.fn.fnamemodify(from, ":t")
        local to = target_dir .. "/" .. name

        -- Check if destination already exists
        if would_overwrite(from, to) then
          table.insert(errors, "Destination exists: " .. name)
        else
          local ok, err = move_path(from, to)
          if ok then
            moved_count = moved_count + 1
          else
            table.insert(errors, name .. ": " .. (err or "unknown error"))
          end
        end
      end

      -- Clear selection and refresh
      picker.list:set_selected()
      picker:find { refresh = true }

      -- Report results
      notify.operation_result("moved", moved_count, #selected_items, #errors > 0 and errors or nil)
    end)
  else
    -- Single file move - use input for custom destination
    local single_item = selected_items[1]
    vim.ui.input({
      prompt = "Move to: ",
      default = picker:cwd() .. "/" .. single_item.text,
    }, function(dest_path)
      if not dest_path or dest_path == "" then
        return
      end

      -- Check if destination already exists
      dest_path = resolve_destination(dest_path)
      if would_overwrite(single_item.file, dest_path) then
        notify.error("Destination already exists: " .. dest_path)
        return
      end

      local ok, err = move_path(single_item.file, dest_path)
      if ok then
        notify.success("Moved: " .. single_item.text .. " -> " .. vim.fn.fnamemodify(dest_path, ":t"))
      else
        notify.error("Failed to move " .. single_item.text .. ": " .. (err or "unknown error"))
      end
      -- Refresh even on failure: a partial move can still have changed files
      picker:find { refresh = true }
    end)
  end
end

---Action: Yank (copy to register) selected files
---@param picker any
function M.yank(picker)
  local selected_items = picker:selected()
  if #selected_items == 0 then
    -- If nothing selected, yank current item
    local current = picker:current()
    if current then
      selected_items = { current }
    end
  end

  if #selected_items == 0 then
    notify.no_selection "yank"
    return
  end

  local paths = vim.tbl_map(function(itm)
    return itm.file
  end, selected_items)
  local value = table.concat(paths, "\n")

  -- Store in the unnamed register, and the system clipboard when a
  -- provider is available (vim.v.register defaults to '"', so the old
  -- `vim.v.register or "+"` never actually reached the clipboard)
  vim.fn.setreg('"', value, "l")
  pcall(vim.fn.setreg, "+", value, "l")

  -- Clear selection and notify
  picker.list:set_selected()
  local item_word = #selected_items == 1 and "file" or "files"
  notify.success("Yanked " .. #selected_items .. " " .. item_word)
end

---Read a register and filter its lines down to existing paths
---@param reg string Register name
---@return string[] files
function M._register_files(reg)
  local ok, content = pcall(vim.fn.getreg, reg)
  local files = vim.split(ok and content or "", "\n", { plain = true })
  return vim.tbl_filter(function(file)
    return file ~= "" and (vim.fn.filereadable(file) == 1 or vim.fn.isdirectory(file) == 1)
  end, files)
end

---Action: Paste files from register to current directory
---@param picker any
function M.paste(picker)
  -- Prefer the unnamed register (what yank writes); fall back to the
  -- system clipboard for paths copied outside Neovim
  local files = M._register_files '"'
  if #files == 0 then
    files = M._register_files "+"
  end

  if #files == 0 then
    notify.warn "No files in register to paste"
    return
  end

  local target_dir = picker:cwd()

  -- Copying a directory into itself would recurse until the path is too long
  for _, file in ipairs(files) do
    if util.is_directory(file) and util.is_within(target_dir, file) then
      notify.error("Cannot paste a directory into itself: " .. file)
      return
    end
  end

  local what = #files == 1 and vim.fn.fnamemodify(files[1], ":t") or #files .. " files"
  local target_display = vim.fn.fnamemodify(target_dir, ":~:.")

  vim.ui.select({ "No", "Yes" }, {
    prompt = "Paste " .. what .. " to " .. target_display .. "?",
  }, function(_, idx)
    if idx ~= 2 then
      return
    end

    -- Snacks.picker.util.copy does not report failures, so copy here
    local pasted = 0
    local errors = {}
    for _, file in ipairs(files) do
      file = vim.fs.normalize(file) -- also drops a trailing slash
      local name = vim.fs.basename(file)
      local copy_errors = M._copy_path(file, target_dir .. "/" .. name)
      if #copy_errors == 0 then
        pasted = pasted + 1
      else
        local more = #copy_errors > 1 and (" (and %d more)"):format(#copy_errors - 1) or ""
        table.insert(errors, name .. ": " .. copy_errors[1] .. more)
      end
    end

    notify.operation_result("pasted", pasted, #files, #errors > 0 and errors or nil)
    picker:find { refresh = true }
  end)
end

---Action: Delete selected file(s) - supports multi-file selection with safety features
---@param picker any
---@param item? FileBrowserItem
function M.delete(picker, item)
  -- Get selected files, fallback to current item if no selection
  local selected_items = picker:selected()
  if #selected_items == 0 and item then
    selected_items = { item }
  end

  if #selected_items == 0 then
    notify.no_selection "delete"
    return
  end

  -- Get options from picker configuration
  local opts = (picker and picker.opts and picker.opts.opts) or {}

  -- Use the new safe delete module
  delete.delete_items(selected_items, opts, function(success)
    if success then
      -- Clear selection and refresh
      picker.list:set_selected()
      picker:find { refresh = true }
    end
  end)
end

---Action: Edit file in vertical split
---@param picker any
---@param item? FileBrowserItem
function M.edit_vsplit(picker, item)
  if not item or item.dir then
    return
  end

  picker:close()
  vim.cmd("vsplit " .. vim.fn.fnameescape(item.file))
end

---Action: Edit file in horizontal split
---@param picker any
---@param item? FileBrowserItem
function M.edit_split(picker, item)
  if not item or item.dir then
    return
  end

  picker:close()
  vim.cmd("split " .. vim.fn.fnameescape(item.file))
end

---Action: Edit file in new tab
---@param picker any
---@param item? FileBrowserItem
function M.edit_tab(picker, item)
  if not item or item.dir then
    return
  end

  picker:close()
  vim.cmd("tabedit " .. vim.fn.fnameescape(item.file))
end

---Action: Set current working directory to displayed directory
---@param picker any
function M.set_pwd(picker)
  local current_dir = picker:cwd()
  if current_dir then
    vim.cmd("cd " .. vim.fn.fnameescape(current_dir))
    notify.info("Set working directory to: " .. current_dir)
  end
end

---Navigation actions that need state access will be injected from init.lua
---These are placeholders that get replaced with actual implementations

---Action: Go to parent directory with previous directory tracking
---@param picker any
---@param state table Multi-root state for previous directory tracking
function M.goto_parent_with_state(picker, state)
  local current = picker:cwd()
  local parent = util.safe_dirname(current)
  if parent and parent ~= current then
    navigate_to_directory(picker, parent, state, false) -- Let caller handle title updates
  end
end

---Action: Go to previous directory
---@param picker any
---@param state table Multi-root state containing prev_dir
function M.goto_previous_dir_with_state(picker, state)
  if state.prev_dir and state.prev_dir ~= picker:cwd() then
    local tmp = picker:cwd()
    util.set_picker_cwd(picker, state.prev_dir)
    state.prev_dir = tmp
    -- Title updates handled by caller
    picker:find { refresh = true }
  end
end

---Action: Go to project root (git root)
---@param picker any
---@param state table Multi-root state for previous directory tracking
function M.goto_project_root_with_state(picker, state)
  local current = picker:cwd()
  local git_root = util.get_git_root(current) or current
  if git_root ~= current then
    navigate_to_directory(picker, git_root, state, false) -- Let caller handle title updates
  end
end

---Placeholder for cycle_roots - replaced by roots module
function M.cycle_roots(picker)
  -- Implemented by roots module in init.lua
end

---Get all actions for picker configuration
---@return table
function M.get_actions()
  return {
    confirm = function(picker, item)
      M.confirm(picker, item)
    end,
    conditional_backspace = M.conditional_backspace,
    goto_parent = M.goto_parent,
    goto_home = M.goto_home,
    goto_cwd = M.goto_cwd,
    goto_project_root = M.goto_project_root,
    goto_previous_dir = M.goto_previous_dir,
    change_directory = M.change_directory,
    create_file = M.create_file,
    rename = M.rename,
    move = M.move,
    yank = M.yank,
    paste = M.paste,
    delete = M.delete,
    edit_vsplit = M.edit_vsplit,
    edit_split = M.edit_split,
    edit_tab = M.edit_tab,
    set_pwd = M.set_pwd,
    cycle_roots = M.cycle_roots,
    toggle_detailed_view = function(picker)
      if picker.opts and picker.opts.opts then
        picker.opts.opts.detailed_view = not picker.opts.opts.detailed_view
        if picker.update then
          picker:find { refresh = true }
        end
      end
    end,
    toggle_hidden = function(picker)
      -- Only used if snacks stops providing its own toggle for this field
      if picker.opts then
        picker.opts.hidden = not picker.opts.hidden
        if picker.update then
          picker:find { refresh = true }
        end
      end
    end,
    toggle_sort_by = function(picker)
      if picker.opts and picker.opts.opts then
        local sort_options = { "name", "size", "mtime" }
        local current = picker.opts.opts.sort_by or "name"
        local current_idx = 1
        for i, opt in ipairs(sort_options) do
          if opt == current then
            current_idx = i
            break
          end
        end
        local next_idx = (current_idx % #sort_options) + 1
        picker.opts.opts.sort_by = sort_options[next_idx]
        notify.info("Sort by: " .. sort_options[next_idx])
        picker:find { refresh = true }
      end
    end,
    toggle_sort_reverse = function(picker)
      if picker.opts and picker.opts.opts then
        picker.opts.opts.sort_reverse = not (picker.opts.opts.sort_reverse or false)
        local direction = picker.opts.opts.sort_reverse and "descending" or "ascending"
        notify.info("Sort order: " .. direction)
        picker:find { refresh = true }
      end
    end,
    toggle_size_format = function(picker)
      if picker.opts and picker.opts.opts then
        local formats = { "auto", "bytes" }
        local current = picker.opts.opts.size_format or "auto"
        local new_format = current == "auto" and "bytes" or "auto"
        picker.opts.opts.size_format = new_format
        notify.info("Size format: " .. new_format)
        if picker.opts.opts.detailed_view then
          picker:find { refresh = true }
        end
      end
    end,
  }
end

---Copy a file or directory using libuv, without ever overwriting a file.
---Directories are merged into existing ones and symlinks are followed. A failure
---does not stop the rest of the copy.
---@param src string Source path
---@param dest string Destination path
---@return string[] errors Empty when everything was copied
function M._copy_path(src, dest)
  local errors = {}
  local parents = {} -- real paths being copied, to stop at symlink loops

  local function copy(from, to)
    local stat, err = uv.fs_stat(from)
    if not stat then
      table.insert(errors, err or ("cannot read " .. from))
      return
    end

    if stat.type == "file" then
      local ok, copy_err = uv.fs_copyfile(from, to, { excl = true, ficlone = true })
      if not ok then
        table.insert(errors, util.path_exists(to) and ("already exists: " .. to) or copy_err or ("cannot copy " .. from))
      end
      return
    elseif stat.type ~= "directory" then
      table.insert(errors, ("unsupported file type (%s): %s"):format(stat.type, from))
      return
    end

    local real = uv.fs_realpath(from) or from
    if parents[real] then
      table.insert(errors, "symlink loop: " .. from)
      return
    elseif real == uv.fs_realpath(to) then
      table.insert(errors, "already exists: " .. to)
      return
    end

    if not util.is_directory(to) then
      local ok, mkdir_err = uv.fs_mkdir(to, tonumber("755", 8))
      if not ok then
        table.insert(errors, mkdir_err or ("cannot create " .. to))
        return
      end
    end

    local handle, scan_err = uv.fs_scandir(from)
    if not handle then
      table.insert(errors, scan_err or ("cannot read " .. from))
      return
    end
    parents[real] = true
    local name = uv.fs_scandir_next(handle)
    while name do
      copy(from .. "/" .. name, to .. "/" .. name)
      name = uv.fs_scandir_next(handle)
    end
    parents[real] = nil
  end

  copy(src, dest)
  return errors
end

---Move a path using libuv, creating missing parent directories. Replaces an
---existing file, so callers must check first. Only symlinks can move to another
---filesystem; they are recreated there with the same target.
---@param from string Source path
---@param to string Destination path
---@return boolean success
---@return string? error
function M._move_file(from, to)
  vim.fn.mkdir(vim.fs.dirname(to), "p")
  local success, err, code = uv.fs_rename(from, to)
  local target = code == "EXDEV" and uv.fs_readlink(from)
  if not target then
    return success or false, err
  end

  success, err = uv.fs_symlink(target, to)
  if success then
    success, err = uv.fs_unlink(from)
    if not success then
      uv.fs_unlink(to) -- leave things as they were
    end
  end
  return success or false, err
end

---Whether a key is a printable sequence that would be typed as-is in the
---filter input: plain characters (~, -, gr, ...) or <leader>-prefixed
---@param key string
---@return boolean
local function is_printable_key(key)
  if key:lower():find "^<leader>" then
    return true
  end
  return not key:find("<", 1, true)
end

---Convert keymap table to snacks picker format
---
---Printable keys default to normal mode only — binding them in insert mode
---would make those characters untypeable in the filter input. Pass the
---table form with an explicit `mode` to override.
---@param keymaps table<string, string|table>
---@return table
function M.get_keymaps(keymaps)
  local result = {}
  for key, action in pairs(keymaps) do
    local default_mode = is_printable_key(key) and "n" or { "n", "i" }
    if type(action) == "table" then
      -- action is a table with action name and optional mode
      result[key] = { action[1], mode = action.mode or default_mode }
    else
      -- action is a simple string
      result[key] = { action, mode = default_mode }
    end
  end
  return result
end

return M
