---Gitignore matching for the built-in scanner (rg and fd do their own).
---Everything here is plain Lua and libuv, so it can run in libuv callbacks.
---@class filebrowser-picker.ignore
local M = {}

local uv = vim.uv or vim.loop

---@class filebrowser-picker.IgnoreRule
---@field segments string[] Lua pattern per path segment; "**" spans directories
---@field anchored boolean Match the whole relative path rather than just the name
---@field dir_only boolean
---@field negated boolean

---@class filebrowser-picker.IgnoreRules
---@field base string Directory the rules are relative to, without a trailing slash
---@field rules filebrowser-picker.IgnoreRule[]
---@field parent? filebrowser-picker.IgnoreRules Consulted when no rule here matches

---Translate a bracket expression starting at `i`
---@param glob string
---@param i number Index of "["
---@return string? class Lua character class, or nil when unterminated
---@return number? next_index
local function parse_class(glob, i)
  local class = "["
  i = i + 1
  if glob:find("^[!^]", i) then
    class = class .. "^"
    i = i + 1
  end
  local first = true
  while i <= #glob do
    local c = glob:sub(i, i)
    if c == "]" and not first then
      return class .. "]", i + 1
    end
    if c == "\\" then
      i = i + 1
      c = glob:sub(i, i)
      class = class .. (c:find "%p" and "%" .. c or c)
    elseif c == "-" then
      class = class .. c -- a range, or literal at either end, as in Lua
    else
      class = class .. (c:find "%p" and "%" .. c or c)
    end
    first = false
    i = i + 1
  end
  return nil
end

---Translate the path segment starting at `i` to an anchored Lua pattern
---@param glob string
---@param i number
---@return string? pattern nil when the glob is invalid
---@return number next_index Index of the slash that ended the segment, or past the end
local function segment_pattern(glob, i)
  local out = "^"
  while i <= #glob do
    local c = glob:sub(i, i)
    if c == "/" or glob:sub(i, i + 1) == "\\/" then
      break
    end
    if c == "*" then
      out = out .. ".*"
      i = glob:find("[^*]", i) or #glob + 1
    elseif c == "?" then
      out = out .. "." -- one byte, as in git, rg and fd
      i = i + 1
    elseif c == "[" then
      local class, next_index = parse_class(glob, i)
      if not class or not next_index then
        return nil, i
      end
      out = out .. class
      i = next_index
    else
      if c == "\\" then
        i = i + 1
        c = glob:sub(i, i)
        if c == "" then
          return nil, i -- trailing backslash
        end
      end
      out = out .. (c:find "%p" and "%" .. c or c)
      i = i + 1
    end
  end
  return out .. "$", i
end

---Parse one gitignore line
---@param line string
---@return filebrowser-picker.IgnoreRule? rule nil for comments, blank and invalid lines
function M.parse_line(line)
  line = line:gsub("\r$", "")
  -- Trailing spaces are dropped unless escaped
  while line:find " $" and not line:find "\\ $" do
    line = line:sub(1, -2)
  end
  if line == "" or line:sub(1, 1) == "#" then
    return nil
  end

  local negated = line:sub(1, 1) == "!"
  if negated then
    line = line:sub(2)
  end
  local dir_only = line:sub(-1) == "/"
  if dir_only then
    line = line:sub(1, -2)
  end
  -- A slash anywhere but the end ties the pattern to this directory
  local anchored = line:find("/", 1, true) ~= nil
  line = line:gsub("^/", "")
  if line == "" then
    return nil
  end

  local segments = {}
  local i = 1
  repeat
    -- Not a plain split on slashes: one inside brackets does not end a segment
    local pattern, stop = segment_pattern(line, i)
    if not pattern then
      return nil
    end
    table.insert(segments, anchored and line:sub(i, stop - 1) == "**" and "**" or pattern)
    i = stop + (line:sub(stop, stop) == "\\" and 2 or 1)
  until stop > #line
  return { segments = segments, anchored = anchored, dir_only = dir_only, negated = negated }
end

---Create a rule set
---@param base string Directory the rules are relative to
---@param lines string[] Gitignore lines
---@param parent? filebrowser-picker.IgnoreRules
---@return filebrowser-picker.IgnoreRules
function M.new(base, lines, parent)
  local rules = {}
  for _, line in ipairs(lines) do
    table.insert(rules, M.parse_line(line))
  end
  return { base = (base:gsub("/+$", "")), rules = rules, parent = parent }
end

---@param segments string[]
---@param path string[]
---@param s number Current segment
---@param p number Current path component
---@return boolean
local function match_segments(segments, path, s, p)
  local segment = segments[s]
  if not segment then
    return p > #path
  end
  if segment == "**" then
    if s == #segments then
      return p <= #path -- "dir/**" matches what is inside, not dir itself
    end
    for start = p, #path do
      if match_segments(segments, path, s + 1, start) then
        return true
      end
    end
    return false
  end
  return p <= #path and path[p]:find(segment) ~= nil and match_segments(segments, path, s + 1, p + 1)
end

---Whether a path is ignored. The last matching rule decides, and rules in
---deeper directories come after those of their parents. Callers must not descend
---into ignored directories: git cannot re-include anything below one.
---@param rules? filebrowser-picker.IgnoreRules
---@param path string Absolute path below `rules.base`
---@param is_dir boolean
---@return boolean
function M.is_ignored(rules, path, is_dir)
  local name = path:match "[^/]*$"
  while rules do
    local components
    for i = #rules.rules, 1, -1 do
      local rule = rules.rules[i]
      if is_dir or not rule.dir_only then
        local matched
        if rule.anchored then
          components = components or vim.split(path:sub(#rules.base + 2), "/", { plain = true })
          matched = match_segments(rule.segments, components, 1, 1)
        else
          matched = name:find(rule.segments[1]) ~= nil
        end
        if matched then
          return not rule.negated
        end
      end
    end
    rules = rules.parent
  end
  return false
end

---@param path string
---@return string[] lines Empty when the file cannot be read
local function read_lines(path)
  local stat = uv.fs_stat(path)
  local fd = stat and stat.type == "file" and uv.fs_open(path, "r", 0)
  if not fd then
    return {}
  end
  local data = uv.fs_read(fd, stat.size, 0)
  uv.fs_close(fd)
  return vim.split(data or "", "\n", { plain = true })
end

---Add a directory's own ignore files to the rules inherited from above it.
---Like rg and fd, .gitignore files outside a repository are not used.
---@param dir string
---@param parent? filebrowser-picker.IgnoreRules nil outside a repository
---@return filebrowser-picker.IgnoreRules? rules nil outside a repository
function M.enter(dir, parent)
  dir = dir:gsub("/+$", "")
  if uv.fs_stat(dir .. "/.git") then
    -- A repository starts afresh, even when nested inside another one
    parent = M.new(dir, read_lines(dir .. "/.git/info/exclude"))
  end
  if not parent then
    return nil
  end
  local lines = read_lines(dir .. "/.gitignore")
  return #lines > 0 and M.new(dir, lines, parent) or parent
end

---Rules that apply to a directory from above it, up to its repository root
---@param dir string Absolute path
---@return filebrowser-picker.IgnoreRules? rules nil when nothing above is a repository
function M.inherited(dir)
  dir = dir:gsub("/+$", "")
  local above = {}
  local current = dir
  while current ~= "" and not uv.fs_stat(current .. "/.git") do
    current = current:match "^(.*)/[^/]*$" or ""
    table.insert(above, 1, current)
  end
  if current == "" then
    return nil -- not in a repository
  end
  local rules
  for _, parent in ipairs(above) do
    rules = M.enter(parent, rules)
  end
  return rules
end

return M
