---@class filebrowser-picker.config
local M = {}

local util = require "filebrowser-picker.util"

---@class FileBrowserPicker.Config
---@field cwd? string Initial directory (default: current working directory)
---@field roots? string[]|string Multiple root directories to browse (default: {cwd})
---@field hidden? boolean Show hidden files (default: false)
---@field detailed_view? boolean Show detailed file information like ls -l (default: false)
---@field display_stat? table Configure which stats to show in detailed view (default: {mode=true, size=true, date=true})
---@field size_format? "auto"|"bytes" Size display format (default: "auto")
---@field date_format? string Date format string for strftime (default: "%b %d %H:%M")
---@field sort_by? "name"|"size"|"mtime" Primary sort field (default: "name")
---@field sort_reverse? boolean Reverse sort order (default: false)
---@field follow_symlinks? boolean Follow symbolic links (default: false)
---@field respect_gitignore? boolean Respect .gitignore (default: true)
---@field git_status? boolean Show git status icons (default: true)
---@field git_status_hl? table Git status highlight groups (default: see below)
---@field use_file_finder? boolean Use fast file discovery across all roots (default: false for single root, true for multiple roots)
---@field search_all_roots? boolean In file finder mode, scan all roots at once instead of only the active one (default: true)
---@field max_depth? number Maximum directory depth for file discovery scanners (default: 32)
---@field async_directory_scan? boolean Use async directory scanning for network filesystem reliability (default: true)
---@field use_fd? boolean Enable fd for file discovery (default: true)
---@field use_rg? boolean Enable ripgrep for file discovery (default: true)
---@field excludes? string[] Additional exclude patterns (default: {})
---@field extra_fd_args? string[] Extra arguments to pass to fd command (default: {})
---@field extra_rg_args? string[] Extra arguments to pass to rg command (default: {})
---@field icons? table Icon configuration
---@field keymaps? table<string, string|table> Key mappings: action name, or { action, mode = ... } to choose the modes
---@field dynamic_layout? boolean Use dynamic layout switching based on window width (default: true)
---@field layout_width_threshold? number Minimum width for default layout, switches to vertical below this (default: 120)
---@field replace_netrw? boolean Replace netrw with the file browser (default: false)
---@field hijack_netrw? boolean Hijack netrw (alias for replace_netrw, for telescope-file-browser compatibility) (default: false)
---@field use_trash? boolean Use trash when deleting files (requires trash-cli or similar) (default: true)
---@field confirm_rm? "always"|"multi"|"never" When to confirm deletions (default: "always")
---@field resume_last? boolean Resume at last visited directory (default: false)
---@field history_file? string Path to custom history file for directories and roots (default: stdpath("data")/filebrowser-picker/history). Note: Snacks' search pattern history is disabled in favor of this custom history system.
---@field performance? table Performance optimization options
---@field performance.ui_optimizations? boolean Enable UI performance optimizations (icon caching, formatting) (default: false)
---@field performance.refresh_batching? boolean Enable refresh batching for file finder mode (default: false)
---@field performance.refresh_rate_ms? number Refresh rate for batching in milliseconds (default: 16)
---@field on_dir_change? function Callback when directory changes: function(new_dir)
---@field on_confirm? function Callback when file/directory is confirmed: function(item)
---@field on_roots_change? function Callback when roots configuration changes: function(roots)
---@field on_enter? function Callback when filebrowser enters: function(picker_opts)
---@field on_leave? function Callback when filebrowser exits: function()

---Default configuration
---@type FileBrowserPicker.Config
M.defaults = {
  cwd = nil,
  roots = nil,
  hidden = false,
  detailed_view = false,
  display_stat = {
    mode = true,
    size = true,
    date = true,
  },
  size_format = "auto",
  date_format = "%b %d %H:%M",
  sort_by = "name",
  sort_reverse = false,
  follow_symlinks = false,
  respect_gitignore = true,
  git_status = true,
  git_status_hl = {
    staged = "DiagnosticHint",
    added = "Added",
    deleted = "Removed",
    ignored = "NonText",
    modified = "DiagnosticWarn",
    renamed = "Special",
    unmerged = "DiagnosticError",
    untracked = "NonText",
    copied = "Special",
  },
  use_file_finder = nil, -- Auto-detect based on roots
  search_all_roots = true,
  max_depth = 32,
  async_directory_scan = true, -- Use async scanning for network FS reliability
  use_fd = true,
  use_rg = true,
  excludes = {},
  extra_fd_args = {},
  extra_rg_args = {},
  dynamic_layout = true,
  layout_width_threshold = 120,
  replace_netrw = false,
  hijack_netrw = false,
  use_trash = true,
  confirm_rm = "always",
  resume_last = false,
  history_file = vim.fn.stdpath "data" .. "/filebrowser-picker/history",
  performance = {
    ui_optimizations = false,
    refresh_batching = false,
    refresh_rate_ms = 16,
  },
  icons = util.get_default_icons(),
  keymaps = {
    ["<CR>"] = "confirm",
    ["<C-v>"] = "edit_vsplit",
    ["<C-x>"] = "edit_split",
    ["<A-t>"] = "edit_tab",
    ["<bs>"] = "conditional_backspace",
    ["<C-g>"] = "goto_parent",
    ["<C-e>"] = "goto_home",
    ["<C-r>"] = "goto_cwd",
    ["<C-n>"] = "cycle_roots",
    -- Printable keys (~, -, =, g-/leader-prefixed) are bound normal-mode only
    -- by actions.get_keymaps, so they stay typeable in the filter input
    ["~"] = "goto_home",
    ["-"] = "goto_previous_dir",
    ["="] = "goto_project_root",
    ["<C-t>"] = "set_pwd",
    ["<A-h>"] = "toggle_hidden",
    ["<A-l>"] = "toggle_detailed_view",
    ["<A-s>"] = "toggle_sort_by",
    ["<A-S>"] = "toggle_sort_reverse",
    ["<A-f>"] = "toggle_size_format",
    ["<A-c>"] = "create_file",
    ["<A-r>"] = "rename",
    ["<A-v>"] = "move",
    ["<A-y>"] = "yank",
    ["<A-p>"] = "paste",
    ["<A-d>"] = "delete",
  },
}

---Current configuration (merged defaults + user config)
---@type FileBrowserPicker.Config
M.current = vim.deepcopy(M.defaults)

---Setup configuration with user options
---@param user_opts? FileBrowserPicker.Config User configuration
---@return FileBrowserPicker.Config merged_config
function M.setup(user_opts)
  -- Deep merge user config with defaults
  M.current = vim.tbl_deep_extend("force", M.defaults, user_opts or {})

  -- Handle hijack_netrw alias for telescope-file-browser compatibility
  if M.current.hijack_netrw ~= nil and M.current.replace_netrw == false then
    M.current.replace_netrw = M.current.hijack_netrw
  end

  return M.current
end

---Get current configuration
---@return FileBrowserPicker.Config
function M.get()
  return M.current
end

---Update configuration at runtime
---@param key string Configuration key (supports dot notation like "performance.ui_optimizations")
---@param value any New value
function M.set(key, value)
  local keys = vim.split(key, ".", { plain = true })
  local current = M.current

  -- Navigate to parent table
  for i = 1, #keys - 1 do
    local k = keys[i]
    if not current[k] then
      current[k] = {}
    end
    current = current[k]
  end

  -- Set final value
  current[keys[#keys]] = value
end

---Get configuration value
---@param key string Configuration key (supports dot notation)
---@return any value
function M.get_value(key)
  local keys = vim.split(key, ".", { plain = true })
  local current = M.current

  for _, k in ipairs(keys) do
    if type(current) ~= "table" or current[k] == nil then
      return nil
    end
    current = current[k]
  end

  return current
end

return M
