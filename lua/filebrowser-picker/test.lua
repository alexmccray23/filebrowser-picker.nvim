-- Tests require modules locally on purpose, often after stubbing something
--# selene: allow(shadowing)

local M = {}

local uv = vim.uv or vim.loop

---@class TestCase
---@field name string
---@field fn fun()
local tests = {}

local function add(name, fn)
  table.insert(tests, { name = name, fn = fn })
end

local function ok(condition, message)
  if not condition then
    error(message or "assertion failed")
  end
end

local function eq(actual, expected, message)
  if not vim.deep_equal(actual, expected) then
    local inspect = vim.inspect
    error(message or string.format("expected %s, got %s", inspect(expected), inspect(actual)))
  end
end

local function normalize(path)
  if vim.fs and vim.fs.normalize then
    return vim.fs.normalize(path)
  end
  return vim.fn.fnamemodify(path, ":p")
end

local function with_tmpdir(fn)
  local template = string.format("%s/filebrowser-picker-%s", uv.os_tmpdir(), "XXXXXX")
  local dir = uv.fs_mkdtemp(template)
  assert(dir, "failed to create temp directory")
  local ok_call, value = pcall(fn, dir)
  vim.fn.delete(dir, "rf")
  if not ok_call then
    error(value)
  end
  return value
end

local function with_overrides(entries, fn)
  local originals = {}
  for _, entry in ipairs(entries) do
    local target, key, value = entry[1], entry[2], entry[3]
    originals[#originals + 1] = { target, key, target[key] }
    target[key] = value
  end
  local ok_call, result = pcall(fn)
  for i = #originals, 1, -1 do
    local target, key, original_value = originals[i][1], originals[i][2], originals[i][3]
    target[key] = original_value
  end
  if not ok_call then
    error(result)
  end
  return result
end

local function with_health_recorder(fn)
  local calls = { start = {}, ok = {}, warn = {}, error = {} }
  local stub = {}
  for name in pairs(calls) do
    stub[name] = function(msg)
      table.insert(calls[name], msg)
    end
  end
  stub._calls = calls
  local original = vim.health
  vim.health = stub
  local ok_call, res = pcall(fn, stub)
  vim.health = original
  if not ok_call then
    error(res)
  end
  return stub
end

-- ============================================================================
-- Config tests
-- ============================================================================

local config = require "filebrowser-picker.config"

add("config.setup merges defaults", function()
  config.setup { hidden = true, performance = { ui_optimizations = true } }
  local current = config.get()
  ok(current.hidden, "hidden flag not applied")
  ok(current.performance.ui_optimizations, "ui_optimizations not set")
  eq(current.performance.refresh_batching, false, "default batching flag changed")
  eq(current.keymaps["<CR>"], "confirm", "default keymaps lost")
  eq(current.max_depth, 32, "default max_depth missing")
  eq(current.search_all_roots, true, "default search_all_roots missing")
  config.setup()
end)

add("config hijack alias updates replace_netrw", function()
  config.setup { hijack_netrw = true }
  ok(config.get().replace_netrw, "hijack flag failed to set replace_netrw")
  config.setup { hijack_netrw = false, replace_netrw = false }
  eq(config.get().replace_netrw, false, "explicit replace_netrw should win")
  config.setup()
end)

add("config set/get_value support dot notation", function()
  config.setup()
  config.set("performance.refresh_rate_ms", 33)
  eq(config.get_value "performance.refresh_rate_ms", 33)
  config.set("performance.batch.enabled", true)
  eq(config.get_value "performance.batch.enabled", true)
  eq(config.get_value "performance.missing.key", nil)
  config.setup()
end)

-- ============================================================================
-- Roots tests
-- ============================================================================

local roots = require "filebrowser-picker.roots"

add("roots.normalize_roots falls back to cwd when unset", function()
  with_tmpdir(function(dir)
    local result = roots.normalize_roots { cwd = dir }
    eq(result, { dir })
  end)
end)

add("roots.normalize_roots filters invalid directories", function()
  with_tmpdir(function(dir)
    local opts = {
      cwd = dir,
      roots = { "/definitely/invalid/path" },
    }
    local result = roots.normalize_roots(opts)
    eq(result, { dir })
  end)
end)

add("roots.normalize_roots keeps absolute directories", function()
  with_tmpdir(function(dir)
    local other = dir .. "/child"
    vim.fn.mkdir(other, "p")
    local abs = vim.fn.fnamemodify(other, ":p")
    local result = roots.normalize_roots { roots = { other }, cwd = dir }
    eq(result, { abs })
  end)
end)

add("roots.title_for annotates multi-root context", function()
  with_tmpdir(function(dir)
    local other = dir .. "/other"
    vim.fn.mkdir(other, "p")
    local nested = dir .. "/nested"
    vim.fn.mkdir(nested, "p")
    local root_list = { dir, other }
    local expected = string.format("󰉋 [1/2:%s] %s", vim.fn.fnamemodify(dir, ":t"), nested)
    eq(roots.title_for(1, root_list, nested), expected)
    eq(roots.title_for(1, { dir }, nil), dir)
  end)
end)

add("roots.title_for names roots that end in a slash", function()
  eq(roots.title_for(2, { "/srv/one/", "/srv/two/" }), "󰉋 [2/2:two] /srv/two")
  eq(roots.title_for(1, { "/srv/one/", "/srv/two/" }, "/srv"), "󰉋 [1/2:one] /srv")
  eq(roots.title_for(1, { "/", "/srv/two/" }), "󰉋 [1/2:/] /")
  eq(roots.title_for(1, { "/srv/one/" }), "/srv/one")
end)

-- ============================================================================
-- Util tests
-- ============================================================================

local util = require "filebrowser-picker.util"

add("util.format_permissions handles directories and files", function()
  eq(util.format_permissions(tonumber("040755", 8)), "drwxr-xr-x")
  eq(util.format_permissions(tonumber("0100644", 8)), ".rw-r--r--")
end)

add("util.format_size handles auto and bytes modes", function()
  eq(util.format_size(512), "512B")
  eq(util.format_size(1536), "1.5K")
  eq(util.format_size(2048, "bytes"), "2048B")
end)

add("util.format_timestamp switches format based on age", function()
  eq(util.format_timestamp(0, "%Y"), os.date("%Y", 0))
  local recent = util.format_timestamp(os.time() - 5 * 24 * 3600)
  ok(recent:match "%d%d:%d%d", "recent timestamp should include time")
  local old = util.format_timestamp(os.time() - 200 * 24 * 3600)
  ok(old:match "%d%d%d%d$", "old timestamp should end with year")
end)

add("util.safe_dirname trims last path segment", function()
  eq(util.safe_dirname "/a/b/c", "/a/b")
  eq(util.safe_dirname "/single", "/")
  eq(util.safe_dirname "/", "/")
end)

add("util.sort_items prioritizes directories and respects sort options", function()
  local items = {
    { text = "b", dir = false, size = 10, mtime = 100 },
    { text = "a", dir = false, size = 5, mtime = 50 },
    { text = "dir", dir = true, size = 0, mtime = 0 },
  }
  util.sort_items(items, { sort_by = "name" })
  eq({ items[1].text, items[2].text, items[3].text }, { "dir", "a", "b" })
  util.sort_items(items, { sort_by = "size", sort_reverse = true })
  eq({ items[1].text, items[2].text, items[3].text }, { "dir", "b", "a" })
end)

add("util.scan_directory_async lists and sorts directory contents", function()
  with_tmpdir(function(dir)
    vim.fn.mkdir(dir .. "/sub", "p")
    vim.fn.writefile({}, dir .. "/file.txt")
    vim.fn.writefile({}, dir .. "/.hidden")

    local results, done = nil, false
    util.scan_directory_async(dir, { hidden = false, sort_by = "name" }, function(items)
      results = items
      done = true
    end)
    vim.wait(5000, function()
      return done
    end, 10)

    ok(done, "async directory scan did not complete")
    eq(#results, 2, "expected sub/ and file.txt only")
    eq(results[1].text, "sub", "directories should sort first")
    ok(results[1].dir, "sub should be marked as directory")
    eq(results[2].text, "file.txt")
    ok(not results[2].dir, "file.txt should not be a directory")
  end)
end)

add("directory scans list symlinks, including broken ones", function()
  with_tmpdir(function(dir)
    vim.fn.mkdir(dir .. "/target")
    vim.fn.writefile({}, dir .. "/file")
    assert(uv.fs_symlink(dir .. "/file", dir .. "/to_file"))
    assert(uv.fs_symlink(dir .. "/target", dir .. "/to_dir", { dir = true }))
    assert(uv.fs_symlink(dir .. "/missing", dir .. "/broken"))
    assert(uv.fs_symlink("self", dir .. "/self"))

    for _, follow in ipairs { false, true } do
      local opts = { follow_symlinks = follow }
      local async_items
      util.scan_directory_async(dir, opts, function(items)
        async_items = items
      end)
      vim.wait(5000, function()
        return async_items ~= nil
      end, 10)
      ok(async_items, "async scan did not complete")

      for name, items in pairs { async = async_items, sync = util.scan_directory(dir, opts) } do
        local found = {}
        for _, item in ipairs(items) do
          found[item.text] = { item.type, item.dir }
        end
        eq(found, {
          target = { "directory", true },
          file = { "file", false },
          to_file = { follow and "file" or "link", false },
          to_dir = { follow and "directory" or "link", true },
          broken = { "link", false },
          self = { "link", false },
        }, ("%s scan, follow_symlinks=%s: %s"):format(name, follow, vim.inspect(found)))
      end
    end
  end)
end)

add("util.scan_directory_async treats missing directories as empty", function()
  local results, done = nil, false
  util.scan_directory_async("/definitely/missing/directory", { hidden = false }, function(items)
    results = items
    done = true
  end)
  vim.wait(5000, function()
    return done
  end, 10)
  ok(done, "async scan of missing directory did not complete")
  eq(results, {})
end)

add("util.get_git_root caches and clears lookups", function()
  with_tmpdir(function(dir)
    local git_dir = dir .. "/.git"
    vim.fn.mkdir(git_dir, "p")
    local nested = dir .. "/nested/deeper"
    vim.fn.mkdir(nested, "p")

    util.clear_git_root_cache()
    local root = util.get_git_root(nested)
    eq(normalize(root), normalize(dir))

    -- cache should still return the old root even if .git disappears
    vim.fn.delete(git_dir, "rf")
    eq(normalize(util.get_git_root(nested) or ""), normalize(dir))

    util.clear_git_root_cache()
    eq(util.get_git_root(nested), nil)
  end)
end)

-- ============================================================================
-- History tests
-- ============================================================================

local history = require "filebrowser-picker.history"

add("history.add_to_history maintains recency order", function()
  with_tmpdir(function(dir)
    local history_file = dir .. "/history.json"
    local a = dir .. "/a"
    local b = dir .. "/b"
    vim.fn.mkdir(a, "p")
    vim.fn.mkdir(b, "p")

    history.add_to_history(a, history_file)
    history.add_to_history(b, history_file)
    history.add_to_history(a, history_file)

    local data = history.load_history(history_file)
    eq(data.last_dir, a)
    eq(data.recent_dirs[#data.recent_dirs], a)
    eq(#data.recent_dirs, 2)

    local recent = history.get_recent_dirs(history_file, 5)
    eq(recent[1], a)
    eq(recent[2], b)

    history.clear_history(history_file) -- cancel the pending flush timer
  end)
end)

add("history writes are debounced then flushed to disk", function()
  with_tmpdir(function(dir)
    local history_file = dir .. "/history.json"
    local a = dir .. "/a"
    vim.fn.mkdir(a, "p")

    history.add_to_history(a, history_file)
    eq(vim.fn.filereadable(history_file), 0, "write should be debounced, not immediate")

    -- The debounce timer must land the write without an explicit flush
    local flushed = vim.wait(4000, function()
      return vim.fn.filereadable(history_file) == 1
    end, 50)
    ok(flushed, "debounced flush never wrote the file")

    local data = vim.json.decode(table.concat(vim.fn.readfile(history_file), "\n"))
    eq(data.last_dir, a)
    eq(data.recent_dirs, { a })

    history.clear_history(history_file)
  end)
end)

add("history flush merges entries from other instances", function()
  with_tmpdir(function(dir)
    local history_file = dir .. "/history.json"
    local a = dir .. "/a"
    local c = dir .. "/c"
    vim.fn.mkdir(a, "p")
    vim.fn.mkdir(c, "p")

    history.add_to_history(a, history_file)

    -- Simulate another Neovim instance writing its history in the meantime
    vim.fn.writefile({ vim.json.encode { last_dir = c, recent_dirs = { c }, roots_history = {} } }, history_file)

    ok(history.flush(history_file), "flush failed")

    local data = vim.json.decode(table.concat(vim.fn.readfile(history_file), "\n"))
    eq(data.recent_dirs, { c, a }, "other instance's entry was clobbered")
    eq(data.last_dir, a)

    history.clear_history(history_file)
  end)
end)

add("history roots helpers record and filter entries", function()
  with_tmpdir(function(dir)
    local history_file = dir .. "/history.json"
    local root1 = dir .. "/workspace1"
    local root2 = dir .. "/workspace2"
    vim.fn.mkdir(root1, "p")
    vim.fn.mkdir(root2, "p")

    history.add_roots_to_history({ root1, root2 }, history_file)
    local recent = history.get_recent_roots(history_file, 1)
    eq(#recent, 1)
    eq(recent[1].roots, { root1, root2 })

    ok(history.clear_history(history_file))
    eq(vim.fn.filereadable(history_file), 0)
  end)
end)

-- ============================================================================
-- Integration tests
-- ============================================================================

add("file_browser configures multi-root picker state", function()
  with_tmpdir(function(dir)
    local root_a = vim.fn.fnamemodify(dir .. "/a", ":p")
    local root_b = vim.fn.fnamemodify(dir .. "/b", ":p")
    vim.fn.mkdir(root_a, "p")
    vim.fn.mkdir(root_b, "p")

    local fb = require "filebrowser-picker"
    local finder = require "filebrowser-picker.finder"
    local history = require "filebrowser-picker.history"

    local captured_pick, captured_finder_opts, captured_state, captured_history_roots

    local overrides = {
      {
        package.loaded,
        "snacks",
        {
          picker = {
            pick = function(opts)
              captured_pick = opts
              return opts
            end,
          },
        },
      },
      {
        finder,
        "create_finder",
        function(opts, state)
          captured_finder_opts = vim.deepcopy(opts)
          captured_state = { roots = vim.deepcopy(state.roots), idx = state.idx }
          return function()
            return {}
          end
        end,
      },
      {
        finder,
        "create_format_function",
        function()
          return function() end
        end,
      },
      {
        finder,
        "create_cleanup_function",
        function()
          return function() end
        end,
      },
      {
        history,
        "add_roots_to_history",
        function(roots)
          captured_history_roots = vim.deepcopy(roots)
        end,
      },
      { history, "add_to_history", function() end },
    }

    fb.setup { hidden = false }
    with_overrides(overrides, function()
      fb.file_browser { roots = { root_a, root_b } }
    end)

    eq(captured_finder_opts.use_file_finder, true)
    eq(#captured_state.roots, 2)
    eq(normalize(captured_state.roots[1]), normalize(root_a))
    eq(captured_state.idx, 1)
    eq(normalize(captured_history_roots[2]), normalize(root_b))
    ok(captured_pick.title:match "%[1/2")
  end)
end)

add("file_browser resumes last directory when configured", function()
  with_tmpdir(function(dir)
    local resume_dir = vim.fn.fnamemodify(dir .. "/session", ":p")
    vim.fn.mkdir(resume_dir, "p")

    local fb = require "filebrowser-picker"
    local finder = require "filebrowser-picker.finder"
    local history = require "filebrowser-picker.history"

    local captured_pick, captured_finder_opts

    local overrides = {
      {
        package.loaded,
        "snacks",
        {
          picker = {
            pick = function(opts)
              captured_pick = opts
              return opts
            end,
          },
        },
      },
      {
        finder,
        "create_finder",
        function(opts)
          captured_finder_opts = vim.deepcopy(opts)
          return function()
            return {}
          end
        end,
      },
      {
        finder,
        "create_format_function",
        function()
          return function() end
        end,
      },
      {
        finder,
        "create_cleanup_function",
        function()
          return function() end
        end,
      },
      {
        history,
        "get_last_dir",
        function()
          return resume_dir
        end,
      },
      { history, "add_to_history", function() end },
      { history, "add_roots_to_history", function() end },
    }

    fb.setup { hidden = false }
    with_overrides(overrides, function()
      fb.file_browser { resume_last = true }
    end)

    eq(normalize(captured_pick.cwd), normalize(resume_dir))
    eq(captured_finder_opts.use_file_finder or false, false)
  end)
end)

add("file_browser emits lifecycle events and history updates", function()
  with_tmpdir(function(dir)
    local fb = require "filebrowser-picker"
    local finder = require "filebrowser-picker.finder"
    local history = require "filebrowser-picker.history"
    local events = require "filebrowser-picker.events"

    local captured_pick, captured_finder_opts
    local event_calls, history_calls = {}, {}
    local enter_payload, leave_called, dir_callback_arg

    local overrides = {
      {
        package.loaded,
        "snacks",
        {
          picker = {
            pick = function(opts)
              captured_pick = opts
              return opts
            end,
          },
        },
      },
      {
        finder,
        "create_finder",
        function(opts)
          captured_finder_opts = vim.deepcopy(opts)
          return function()
            return {}
          end
        end,
      },
      {
        finder,
        "create_format_function",
        function()
          return function() end
        end,
      },
      {
        finder,
        "create_cleanup_function",
        function()
          return function() end
        end,
      },
      { history, "add_roots_to_history", function() end },
      {
        history,
        "add_to_history",
        function(path)
          table.insert(history_calls, path)
        end,
      },
      {
        events,
        "create_callback_wrapper",
        function(event_name, user_cb)
          return function(...)
            table.insert(event_calls, { event = event_name, args = { ... } })
            if user_cb then
              user_cb(...)
            end
          end
        end,
      },
    }

    fb.setup { hidden = false }
    local new_dir = vim.fn.fnamemodify(dir .. "/child", ":p")
    with_overrides(overrides, function()
      fb.file_browser {
        cwd = dir,
        on_enter = function(opts)
          enter_payload = opts
        end,
        on_leave = function()
          leave_called = true
        end,
        on_dir_change = function(path)
          dir_callback_arg = path
        end,
      }

      captured_pick.on_cwd_change(new_dir)
      captured_pick.on_close()
    end)

    eq(captured_finder_opts.use_file_finder or false, false)
    ok(enter_payload and enter_payload.cwd == dir, "on_enter did not receive opts")
    ok(leave_called, "on_leave was not invoked")
    eq(dir_callback_arg, new_dir)
    eq(history_calls[#history_calls], new_dir)

    local event_names = vim.tbl_map(function(call)
      return call.event
    end, event_calls)
    ok(vim.tbl_contains(event_names, events.events.ENTER), "ENTER event missing")
    ok(vim.tbl_contains(event_names, events.events.LEAVE), "LEAVE event missing")
    ok(vim.tbl_contains(event_names, events.events.DIR_CHANGED), "DIR event missing")
  end)
end)

add("health.check reports dependency status", function()
  with_tmpdir(function(dir)
    local config = require "filebrowser-picker.config"
    local history_file = vim.fn.fnamemodify(dir .. "/history.json", ":p")
    local original_executable = vim.fn.executable

    local overrides = {
      {
        config,
        "get",
        function()
          return vim.tbl_deep_extend("force", {}, config.defaults, {
            use_fd = true,
            use_rg = true,
            history_file = history_file,
          })
        end,
      },
      {
        vim.fn,
        "executable",
        function(cmd)
          if cmd == "rg" then
            return 1
          elseif cmd == "fd" then
            return 0
          elseif cmd == "git" then
            return 0
          elseif cmd == "trash" or cmd == "trash-put" or cmd == "gtrash" or cmd == "rmtrash" then
            return 0
          end
          return original_executable(cmd)
        end,
      },
      { package.loaded, "snacks", {} },
    }

    local recorder = with_health_recorder(function()
      with_overrides(overrides, function()
        -- Reload health and clear the shared executable cache so the
        -- stubbed vim.fn.executable is what actually gets consulted
        package.loaded["filebrowser-picker.health"] = nil
        util.clear_executable_cache()
        local health = require "filebrowser-picker.health"
        health.check()
        package.loaded["filebrowser-picker.health"] = nil
        util.clear_executable_cache()
      end)
    end)

    local ok_msgs = recorder._calls.ok
    local warn_msgs = recorder._calls.warn
    eq(#recorder._calls.error, 0, "health check produced errors")
    ok(vim.tbl_contains(ok_msgs, "snacks.nvim found"), "missing snacks ok message")
    ok(vim.tbl_contains(ok_msgs, "ripgrep available"), "ripgrep available ok message")
    ok(vim.tbl_contains(warn_msgs, "fd not found; falling back to built-in scanner (set `use_fd=false` to silence)"), "fd warning missing")
    ok(vim.tbl_contains(warn_msgs, "git not found; git status badges will be disabled"), "git warning missing")
    ok(vim.tbl_contains(warn_msgs, "No trash utility detected; deletions will be permanent unless `use_trash` is disabled"), "trash warning missing")
  end)
end)

-- ============================================================================
-- Scanner tests
-- ============================================================================

local scanner = require "filebrowser-picker.scanner"

---Create a small directory tree for scanner tests
local function make_scanner_tree(dir)
  vim.fn.mkdir(dir .. "/sub/nested", "p")
  vim.fn.writefile({}, dir .. "/a.txt")
  vim.fn.writefile({}, dir .. "/sub/b.txt")
  vim.fn.writefile({}, dir .. "/sub/nested/c.txt")
  vim.fn.writefile({}, dir .. "/.hidden.txt")
end

---Run a scanner to completion, returning found paths and completion flag
local function run_scanner(scan_opts, roots)
  local found, done = {}, false
  local scan_fn = scanner.build_scanner(scan_opts, roots)
  scan_fn(function(path)
    table.insert(found, path)
  end, function()
    done = true
  end)
  vim.wait(10000, function()
    return done
  end, 10)
  return found, done
end

---Scanner variants to test: uv always, rg/fd only when installed
local function scanner_variants()
  local variants = { { name = "uv", opts = { use_rg = false, use_fd = false } } }
  if vim.fn.executable "rg" == 1 then
    table.insert(variants, { name = "rg", opts = { use_rg = true, use_fd = false } })
  end
  if vim.fn.executable "fd" == 1 then
    table.insert(variants, { name = "fd", opts = { use_rg = false, use_fd = true } })
  end
  return variants
end

for _, variant in ipairs(scanner_variants()) do
  local base_opts = { hidden = false, respect_gitignore = true }

  add(("scanner (%s) streams files and reports completion"):format(variant.name), function()
    with_tmpdir(function(dir)
      make_scanner_tree(dir)
      local found, done = run_scanner(vim.tbl_extend("force", base_opts, variant.opts), { dir })
      ok(done, variant.name .. " scanner did not complete")
      local names = {}
      for _, path in ipairs(found) do
        ok(uv.fs_stat(path) ~= nil, "scanner returned non-existent path: " .. path)
        ok(not path:find("/./", 1, true), "scanner leaked a ./ segment into: " .. path)
        names[vim.fs.basename(path)] = true
      end
      ok(names["a.txt"], "missing a.txt")
      ok(names["b.txt"], "missing b.txt")
      ok(names["c.txt"], "missing c.txt")
      ok(not names[".hidden.txt"], "hidden file leaked into results")
    end)
  end)

  add(("scanner (%s) follows gitignore and exclude rules"):format(variant.name), function()
    with_tmpdir(function(dir)
      local function tree(base, paths)
        for _, path in ipairs(paths) do
          vim.fn.mkdir(vim.fs.dirname(base .. "/" .. path), "p")
          vim.fn.writefile({ "x" }, base .. "/" .. path)
        end
      end
      local function scan(root, extra)
        local found, done = run_scanner(vim.tbl_extend("force", base_opts, variant.opts, extra or {}), { root })
        ok(done, "scanner did not complete")
        local names = vim.tbl_map(function(path)
          return path:sub(#root + 2)
        end, found)
        table.sort(names)
        return names
      end

      local repo = dir .. "/repo"
      vim.fn.mkdir(repo .. "/.git/info", "p")
      vim.fn.writefile({ "ref: refs/heads/main" }, repo .. "/.git/HEAD")
      vim.fn.writefile({ "private" }, repo .. "/.git/info/exclude")
      vim.fn.writefile({ "# comment", "log", "dist/", "/build", "*.tmp", "!keep.tmp", "docs/**/draft", "[ab].c" }, repo .. "/.gitignore")
      tree(repo, { "catalog.md", "log", "dist/x", "sub/build", "build/x", "a.tmp", "keep.tmp", "docs/p/q/draft", "docs/final", "a.c", "c.c", "private" })
      tree(repo, { "sub/dist", "sub/log", "sub/b.tmp", "sub/only", "only" })
      vim.fn.writefile({ "!b.tmp", "/only" }, repo .. "/sub/.gitignore")

      local expected = { "c.c", "catalog.md", "docs/final", "keep.tmp", "only", "sub/b.tmp", "sub/build", "sub/dist" }
      eq(scan(repo), expected)
      -- Starting below the repository root, the rules above still apply
      eq(scan(repo .. "/sub"), { "b.tmp", "build", "dist" })
      eq(scan(repo, { excludes = { "cat*", "/only", "sub/" } }), { "c.c", "docs/final", "keep.tmp" })
      eq(#scan(repo, { respect_gitignore = false }), 17)

      -- Outside a repository .gitignore means nothing
      tree(dir .. "/plain", { "log", "other" })
      vim.fn.writefile({ "log" }, dir .. "/plain/.gitignore")
      eq(scan(dir .. "/plain"), { "log", "other" })
    end)
  end)

  add(("scanner (%s) skips .git when showing hidden files"):format(variant.name), function()
    with_tmpdir(function(dir)
      for _, path in ipairs { ".git/HEAD", ".git/hooks/hook", ".github/ci.yml", ".gitignore", "a.lua", "nested/.git/HEAD", "nested/b.lua", "submodule/.git" } do
        vim.fn.mkdir(vim.fs.dirname(dir .. "/" .. path), "p")
        vim.fn.writefile({}, dir .. "/" .. path)
      end
      local function scan(root, extra)
        local found, done = run_scanner(vim.tbl_extend("force", base_opts, variant.opts, { hidden = true }, extra or {}), { root })
        ok(done, "scanner did not complete")
        local names = vim.tbl_map(function(path)
          return path:sub(#root + 2)
        end, found)
        table.sort(names)
        return names
      end

      local expected = { ".github/ci.yml", ".gitignore", "a.lua", "nested/b.lua" }
      eq(scan(dir), expected)
      eq(scan(dir, { respect_gitignore = false }), expected)
      eq(scan(dir, { excludes = { "nested" } }), { ".github/ci.yml", ".gitignore", "a.lua" })
      eq(scan(dir, { extra_rg_args = { "-g", "*" } }), expected)
      -- Opening .git itself still works
      eq(scan(dir .. "/.git"), { "HEAD", "hooks/hook" })
    end)
  end)

  add(("scanner (%s) survives chunked output without corrupting paths"):format(variant.name), function()
    with_tmpdir(function(dir)
      -- Enough long file names to exceed a single pipe read chunk, so paths
      -- straddle chunk boundaries (regression test for line buffering)
      local long = string.rep("x", 180)
      local count = 500
      for i = 1, count do
        vim.fn.writefile({}, string.format("%s/%s-%04d.txt", dir, long, i))
      end
      local found, done = run_scanner(vim.tbl_extend("force", base_opts, variant.opts), { dir })
      ok(done, variant.name .. " scanner did not complete")
      eq(#found, count, variant.name .. " scanner dropped or split paths")
      for _, path in ipairs(found) do
        ok(uv.fs_stat(path) ~= nil, "scanner returned corrupt path: " .. path)
      end
    end)
  end)
end

add("scanner (uv) handles symlink cycles without hanging", function()
  with_tmpdir(function(dir)
    vim.fn.mkdir(dir .. "/real", "p")
    vim.fn.writefile({}, dir .. "/real/file.txt")
    local link_ok = uv.fs_symlink(dir .. "/real", dir .. "/real/loop", { dir = true })
    if not link_ok then
      return -- filesystem without symlink support; nothing to test
    end
    local found, done = run_scanner({ hidden = false, respect_gitignore = true, use_rg = false, use_fd = false, follow_symlinks = true }, { dir })
    ok(done, "uv scanner hung on symlink cycle")
    local names = {}
    for _, path in ipairs(found) do
      names[vim.fs.basename(path)] = true
    end
    ok(names["file.txt"], "missing file.txt")
  end)
end)

add("health.check does not report disabled missing tools as available", function()
  with_tmpdir(function(dir)
    local config = require "filebrowser-picker.config"
    local original_executable = vim.fn.executable

    local overrides = {
      {
        config,
        "get",
        function()
          return vim.tbl_deep_extend("force", {}, config.defaults, {
            use_fd = false,
            use_rg = false,
            history_file = vim.fn.fnamemodify(dir .. "/history.json", ":p"),
          })
        end,
      },
      {
        vim.fn,
        "executable",
        function(cmd)
          if cmd == "rg" or cmd == "fd" then
            return 0
          end
          return original_executable(cmd)
        end,
      },
      { package.loaded, "snacks", {} },
    }

    local recorder = with_health_recorder(function()
      with_overrides(overrides, function()
        package.loaded["filebrowser-picker.health"] = nil
        util.clear_executable_cache()
        local health = require "filebrowser-picker.health"
        health.check()
        package.loaded["filebrowser-picker.health"] = nil
        util.clear_executable_cache()
      end)
    end)

    local ok_msgs = recorder._calls.ok
    local warn_msgs = recorder._calls.warn
    ok(not vim.tbl_contains(ok_msgs, "ripgrep available"), "must not report missing rg as available")
    ok(not vim.tbl_contains(ok_msgs, "fd available"), "must not report missing fd as available")
    ok(vim.tbl_contains(ok_msgs, "ripgrep not found (disabled via use_rg=false)"), "missing disabled-rg ok message")
    ok(vim.tbl_contains(ok_msgs, "fd not found (disabled via use_fd=false)"), "missing disabled-fd ok message")
    for _, msg in ipairs(warn_msgs) do
      ok(not msg:match "^ripgrep" and not msg:match "^fd", "disabled tools must not warn: " .. msg)
    end
  end)
end)

-- ============================================================================
-- Keymap tests
-- ============================================================================

local actions = require "filebrowser-picker.actions"

add("get_keymaps keeps printable keys out of insert mode", function()
  local maps = actions.get_keymaps {
    ["<CR>"] = "confirm",
    ["<A-h>"] = "toggle_hidden",
    ["~"] = "goto_home",
    ["-"] = "goto_previous_dir",
    ["gr"] = "root_add_here",
    ["<leader>wr"] = "root_pick_suggested",
    ["<C-x>"] = { "edit_split", mode = { "i" } },
  }
  -- Special-key sequences keep both modes
  eq(maps["<CR>"], { "confirm", mode = { "n", "i" } })
  eq(maps["<A-h>"], { "toggle_hidden", mode = { "n", "i" } })
  -- Printable sequences must not intercept typing in the filter input
  eq(maps["~"], { "goto_home", mode = "n" })
  eq(maps["-"], { "goto_previous_dir", mode = "n" })
  eq(maps["gr"], { "root_add_here", mode = "n" })
  eq(maps["<leader>wr"], { "root_pick_suggested", mode = "n" })
  -- Explicit mode always wins
  eq(maps["<C-x>"], { "edit_split", mode = { "i" } })
end)

add("yank writes the unnamed register; paste reads it back", function()
  with_tmpdir(function(dir)
    local file_a = dir .. "/a.txt"
    vim.fn.writefile({}, file_a)

    local saved_unnamed = vim.fn.getreg '"'
    local picker = {
      selected = function()
        return { { file = file_a, text = "a.txt" } }
      end,
      list = { set_selected = function() end },
    }

    actions.yank(picker)
    eq(vim.fn.getreg '"', file_a .. "\n", "unnamed register should hold the yanked path")

    -- paste's register scan must find the same existing path
    local files = actions._register_files '"'
    eq(files, { file_a })

    vim.fn.setreg('"', saved_unnamed)
  end)
end)

add("default keymaps bind printable keys normal-mode only", function()
  local config_mod = require "filebrowser-picker.config"
  local maps = actions.get_keymaps(config_mod.defaults.keymaps)
  for _, key in ipairs { "~", "-", "=" } do
    eq(maps[key].mode, "n", key .. " must not be mapped in insert mode")
  end
end)

-- ============================================================================
-- Git status tests
-- ============================================================================

local git = require "filebrowser-picker.git"

---Await git.get_status for a path
local function git_status_for(path)
  local result, got = nil, false
  git.get_status(path, function(status)
    result = status
    got = true
  end)
  vim.wait(5000, function()
    return got
  end, 10)
  ok(got, "git.get_status never called back for " .. path)
  return result
end

if vim.fn.executable "git" == 1 then
  add("git.get_status classifies porcelain -z records including renames", function()
    with_tmpdir(function(dir)
      local function run_git(args)
        local cmd = { "git", "-C", dir, "-c", "commit.gpgsign=false" }
        local out = vim.fn.system(vim.list_extend(cmd, args))
        eq(vim.v.shell_error, 0, "git failed: " .. table.concat(args, " ") .. "\n" .. out)
      end

      run_git { "init", "-q" }
      run_git { "config", "user.email", "test@example.com" }
      run_git { "config", "user.name", "test" }

      vim.fn.writefile({ "a" }, dir .. "/committed.txt")
      vim.fn.writefile({ "b" }, dir .. "/old.txt")
      run_git { "add", "." }
      run_git { "commit", "-q", "-m", "init" }

      vim.fn.writefile({ "changed" }, dir .. "/committed.txt") -- " M" -> modified
      vim.fn.writefile({ "c" }, dir .. "/staged.txt")
      run_git { "add", "staged.txt" }
      vim.fn.writefile({ "c", "more" }, dir .. "/staged.txt") -- "AM" combo -> modified
      run_git { "mv", "old.txt", "new.txt" } -- "R " -> renamed (`XY new\0old\0` in -z output)
      vim.fn.writefile({}, dir .. "/untracked.txt") -- "??" -> untracked
      vim.fn.mkdir(dir .. "/newdir", "p") -- reported as single "?? newdir/" record
      vim.fn.writefile({}, dir .. "/newdir/inner.txt")
      vim.fn.writefile({ "ignored_dir/" }, dir .. "/.gitignore") -- "!! ignored_dir/" record
      vim.fn.mkdir(dir .. "/ignored_dir", "p")
      vim.fn.writefile({}, dir .. "/ignored_dir/junk.txt")

      -- get_git_root realpaths the repo root, so query with resolved paths
      local real = uv.fs_realpath(dir) or dir

      eq(git_status_for(real .. "/committed.txt"), "modified")
      eq(git_status_for(real .. "/staged.txt"), "modified", "AM combo should classify via worktree column")
      eq(git_status_for(real .. "/new.txt"), "renamed")
      eq(git_status_for(real .. "/untracked.txt"), "untracked")
      -- Directory-level records badge the directory item and its contents
      eq(git_status_for(real .. "/newdir"), "untracked", "untracked dir should badge from its dir/ record")
      eq(git_status_for(real .. "/newdir/inner.txt"), "untracked", "file inside untracked dir should inherit")
      eq(git_status_for(real .. "/ignored_dir"), "ignored", "ignored dir should badge from its dir/ record")
      eq(git_status_for(real .. "/ignored_dir/junk.txt"), "ignored", "file inside ignored dir should inherit")
      -- The rename's old-path field must not be parsed as a record of its own
      eq(git_status_for(real .. "/old.txt"), nil, "rename old-path field leaked into status map")

      git.invalidate_cache()
    end)
  end)

  add("git.get_status resolves files browsed through symlinked paths", function()
    with_tmpdir(function(dir)
      local repo = dir .. "/real"
      vim.fn.mkdir(repo, "p")
      local function run_git(args)
        local cmd = { "git", "-C", repo, "-c", "commit.gpgsign=false" }
        local out = vim.fn.system(vim.list_extend(cmd, args))
        eq(vim.v.shell_error, 0, "git failed: " .. table.concat(args, " ") .. "\n" .. out)
      end

      run_git { "init", "-q" }
      run_git { "config", "user.email", "test@example.com" }
      run_git { "config", "user.name", "test" }
      vim.fn.writefile({ "a" }, repo .. "/committed.txt")
      run_git { "add", "." }
      run_git { "commit", "-q", "-m", "init" }
      vim.fn.writefile({ "changed" }, repo .. "/committed.txt")

      -- The link name must differ in LENGTH from the target: the old buggy
      -- code computed relative paths by prefix length against the realpath
      -- root and passed accidentally when the lengths matched
      local link = dir .. "/symlinked-view"
      if not uv.fs_symlink(repo, link, { dir = true }) then
        return -- filesystem without symlink support; nothing to test
      end

      -- The query path goes through the symlink; the cache key is the
      -- resolved repo but relative lookups must use the symlinked prefix
      eq(git_status_for(link .. "/committed.txt"), "modified", "no git badge through symlinked path")

      git.invalidate_cache()
    end)
  end)

  ---Create a repo with committed files f and g; returns a git runner
  local function make_repo(repo)
    vim.fn.mkdir(repo, "p")
    local function run_git(...)
      local cmd = { "git", "-C", repo, "-c", "commit.gpgsign=false", "-c", "user.name=test", "-c", "user.email=test@example.com", ... }
      local out = vim.fn.system(cmd)
      eq(vim.v.shell_error, 0, "git failed: " .. out)
    end
    run_git("init", "-q")
    vim.fn.writefile({ "1" }, repo .. "/f")
    vim.fn.writefile({ "1" }, repo .. "/g")
    run_git("add", ".")
    run_git("commit", "-q", "-m", "init")
    return run_git
  end

  local function wait_for(cond, message)
    ok(vim.wait(5000, cond, 10), message)
  end

  local function preload(path)
    local loaded = false
    git.preload_status(path, function()
      loaded = true
    end)
    wait_for(function()
      return loaded
    end, "git status never loaded")
  end

  add("git badges update after editing a file", function()
    with_tmpdir(function(dir)
      make_repo(dir)
      preload(dir)
      eq(git.get_status_sync(dir .. "/f"), nil)

      -- Nothing under .git changes here, so no cache check could notice
      vim.fn.writefile({ "changed" }, dir .. "/f")
      preload(dir)
      eq(git.get_status_sync(dir .. "/f"), "modified", "first lookup after loading")
      eq(git.get_status_sync(dir .. "/g"), nil)
      git.invalidate_cache()
    end)
  end)

  add("git status requests made during a fetch get a fresh result", function()
    with_tmpdir(function(dir)
      make_repo(dir)
      local results = {}
      for i = 1, 3 do
        git.get_status(dir .. "/f", function(status)
          results[i] = status or "clean"
        end)
      end
      vim.fn.writefile({ "changed" }, dir .. "/f")
      git.get_status(dir .. "/f", function(status)
        results[4] = status or "clean"
      end)
      wait_for(function()
        return results[1] and results[2] and results[3] and results[4]
      end, "a callback was dropped")
      eq(results[4], "modified", "request made after the edit got the older result")
      git.invalidate_cache()
    end)
  end)

  add("git watcher follows repeated changes until unwatched", function()
    with_tmpdir(function(dir)
      dir = assert(uv.fs_realpath(dir))
      local run_git = make_repo(dir .. "/main")
      run_git("worktree", "add", "-q", dir .. "/linked")
      assert(uv.fs_symlink(dir .. "/main", dir .. "/view", { dir = true }))

      -- A plain repo, a linked worktree (.git is a file), and a symlinked view
      for _, name in ipairs { "main", "linked", "view" } do
        local repo = dir .. "/" .. name
        local updates = 0
        local function on_update()
          updates = updates + 1
        end
        vim.fn.writefile({ name }, repo .. "/f")
        vim.fn.writefile({ name }, repo .. "/g")
        git.preload_status(repo, on_update)
        wait_for(function()
          return git.get_status_sync(repo .. "/g") == "modified"
        end, name .. ": status never loaded")

        for _, file in ipairs { "f", "g" } do
          vim.fn.system { "git", "-C", repo, "add", file }
          wait_for(function()
            return git.get_status_sync(repo .. "/" .. file) == "staged"
          end, name .. ": staging " .. file .. " not noticed")
        end

        vim.wait(100)
        git.unwatch(on_update)
        local before = updates
        vim.fn.system { "git", "-C", repo, "reset", "-q" }
        vim.wait(200)
        eq(updates, before, name .. ": still watched after unwatch")
      end
      git.invalidate_cache()
    end)
  end)
end

add("finder redraws for git status from the first listing on", function()
  local finder = require "filebrowser-picker.finder"
  local seen, redraws = {}, 0
  with_overrides({
    {
      finder,
      "read_directory_async",
      function(_, opts)
        table.insert(seen, opts._git_refresh_callback or false)
      end,
    },
    {
      scanner,
      "build_scanner",
      function(opts)
        table.insert(seen, opts._git_refresh_callback or false)
      end,
    },
  }, function()
    for _, use_file_finder in ipairs { false, true } do
      local opts = { git_status = true, use_file_finder = use_file_finder }
      local picker = {
        opts = { opts = opts },
        cwd = function()
          return "/"
        end,
        list = {
          update = function(_, update_opts)
            ok(update_opts.force, "rows are only redrawn when forced")
            redraws = redraws + 1
          end,
        },
        refresh = function()
          error "a refresh rescans and drops the selection"
        end,
      }
      local state = { roots = { "/" }, idx = 1 }
      local find = finder.create_finder(opts, state)
      seen = {}
      find(nil, { picker = picker })
      find(nil, { picker = picker })
      ok(seen[1], "no git callback on the first listing")
      eq(seen[1], seen[2], "watchers are released by callback, so it must stay the same")
      redraws = 0
      seen[1]()
      eq(redraws, 1)
      picker.closed = true
      seen[1]()
      eq(redraws, 1, "closed picker redrawn")
    end
  end)
end)

-- ============================================================================
-- Data-loss regression tests
-- ============================================================================

local delete = require "filebrowser-picker.delete"

---Run fn with UI prompts answered and notifications captured. The Snacks stub
---overwrites existing files just like the real Snacks.rename, so a missing
---check in the plugin shows up as lost content.
---@param answers { input?: string, select?: number }
---@param fn fun(messages: string[])
local function with_file_ops(answers, fn)
  local messages = {}
  local snacks = {
    rename = {
      rename_file = function(opts)
        -- Snacks prompts for the name itself when no destination is given
        local to = opts.to or (vim.fs.dirname(opts.from) .. "/" .. answers.input)
        local success = vim.fn.rename(opts.from, vim.fn.fnamemodify(to, ":p")) == 0
        if opts.on_rename then
          opts.on_rename(to, opts.from, success)
        end
      end,
    },
  }
  with_overrides({
    -- selene: allow(global_usage)
    { _G, "Snacks", snacks },
    { package.loaded, "snacks", snacks },
    {
      vim,
      "notify",
      function(msg)
        table.insert(messages, msg)
      end,
    },
    {
      vim.ui,
      "input",
      function(_, cb)
        cb(answers.input)
      end,
    },
    {
      vim.ui,
      "select",
      function(choices, _, cb)
        cb(answers.select and choices[answers.select], answers.select)
      end,
    },
  }, function()
    fn(messages)
  end)
end

local function write_file(path, content)
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  vim.fn.writefile({ content }, path)
end

local function file_content(path)
  return vim.fn.filereadable(path) == 1 and vim.fn.readfile(path)[1] or nil
end

local function stub_picker(cwd, selected)
  return {
    cwd = function()
      return cwd
    end,
    selected = function()
      return selected or {}
    end,
    find = function() end,
    list = { set_selected = function() end },
  }
end

local function has_message(messages, text)
  for _, msg in ipairs(messages) do
    if msg:find(text, 1, true) then
      return true
    end
  end
  return false
end

add("create_file refuses to truncate an existing file", function()
  with_tmpdir(function(dir)
    write_file(dir .. "/keep.txt", "precious")
    with_file_ops({ input = "keep.txt" }, function(messages)
      actions.create_file(stub_picker(dir))
      eq(file_content(dir .. "/keep.txt"), "precious")
      ok(has_message(messages, "already exists"), "no error shown")
    end)
    with_file_ops({ input = "sub/new.txt" }, function()
      actions.create_file(stub_picker(dir))
      eq(vim.fn.filereadable(dir .. "/sub/new.txt"), 1, "new nested file not created")
    end)
  end)
end)

add("permanent delete removes a directory symlink, not its target", function()
  with_tmpdir(function(dir)
    for _, confirm_rm in ipairs { "never", "always" } do
      write_file(dir .. "/target/file", "precious")
      local link = dir .. "/link"
      assert(uv.fs_symlink(dir .. "/target", link, { dir = true }))
      with_file_ops({ select = 2 }, function()
        delete.delete_items({ { file = link, text = "link", dir = true } }, { use_trash = false, confirm_rm = confirm_rm })
      end)
      eq(file_content(dir .. "/target/file"), "precious", "target emptied with confirm_rm=" .. confirm_rm)
      eq(uv.fs_lstat(link), nil, "link not removed with confirm_rm=" .. confirm_rm)
    end
  end)
end)

add("trash commands are called with the arguments they need", function()
  with_tmpdir(function(dir)
    local bin, trash = dir .. "/bin", dir .. "/trash"
    vim.fn.mkdir(bin)
    vim.fn.mkdir(trash)
    local function stand_in(name, body)
      vim.fn.writefile(vim.list_extend({ "#!/bin/sh", "PATH=/usr/bin:/bin" }, body), bin .. "/" .. name)
      assert(uv.fs_chmod(bin .. "/" .. name, tonumber("755", 8)))
    end
    local move = ('mv "$1" "%s/"'):format(trash)
    -- Behaves like gtrash 0.0.6: needs a subcommand, and in rm mode also -r for directories
    stand_in("gtrash", {
      '[ "$1" = put ] || { echo "unknown command \\"$1\\"" >&2; exit 1; }',
      "shift",
      'if [ "$1" = -r ]; then recursive=1; shift; fi',
      'if [ -n "$GTRASH_PUT_RM_MODE" ] && [ -z "$recursive" ] && [ -d "$1" ] && [ ! -L "$1" ]; then echo "Is a directory" >&2; exit 1; fi',
      move,
    })

    local function trash_item(name, is_dir)
      local result
      with_file_ops({}, function(messages)
        local item = { file = dir .. "/" .. name, text = name, dir = is_dir }
        delete.delete_items({ item }, { use_trash = true, confirm_rm = "never" })
        result = messages
      end)
      return result
    end

    local saved_path, saved_mode = vim.env.PATH, vim.env.GTRASH_PUT_RM_MODE
    local ok_call, err = pcall(function()
      vim.env.PATH = bin -- only the stand-ins, never a real trash command
      util.clear_executable_cache()
      eq(delete.find_trash_cmd(), "gtrash")

      for _, rm_mode in ipairs { false, true } do
        vim.env.GTRASH_PUT_RM_MODE = rm_mode and "true" or nil
        local suffix = rm_mode and "-rm" or ""
        write_file(dir .. "/file" .. suffix, "F")
        write_file(dir .. "/folder" .. suffix .. "/inner", "I")
        write_file(dir .. "/target/kept", "K")
        assert(uv.fs_symlink(dir .. "/target", dir .. "/link" .. suffix, { dir = true }))
        for name, is_dir in pairs { file = false, folder = true, link = true } do
          name = name .. suffix
          local messages = trash_item(name, is_dir)
          ok(has_message(messages, "Moved to trash 1 file"), "delete failed: " .. vim.inspect(messages))
          eq(uv.fs_lstat(dir .. "/" .. name), nil, name .. " still there")
          ok(uv.fs_lstat(trash .. "/" .. name), name .. " not in the trash")
        end
        eq(file_content(trash .. "/folder" .. suffix .. "/inner"), "I")
        eq(file_content(dir .. "/target/kept"), "K", "link target deleted")
      end

      -- The other commands take just the path
      stand_in("trash-put", { '[ $# -eq 1 ] || { echo "unexpected arguments: $*" >&2; exit 1; }', move })
      util.clear_executable_cache()
      eq(delete.find_trash_cmd(), "trash-put")
      write_file(dir .. "/plain", "P")
      trash_item "plain"
      eq(file_content(trash .. "/plain"), "P")

      -- A failing command is reported and deletes nothing
      stand_in("trash-put", { "echo 'disk full' >&2", "exit 1" })
      write_file(dir .. "/stays", "S")
      local messages = trash_item "stays"
      ok(has_message(messages, "disk full"), "failure not reported: " .. vim.inspect(messages))
      eq(file_content(dir .. "/stays"), "S")
    end)
    vim.env.PATH, vim.env.GTRASH_PUT_RM_MODE = saved_path, saved_mode
    util.clear_executable_cache()
    if not ok_call then
      error(err)
    end
  end)
end)

add("permanent delete still removes real directories recursively", function()
  with_tmpdir(function(dir)
    write_file(dir .. "/outside/file", "precious")
    write_file(dir .. "/real/nested/file", "x")
    assert(uv.fs_symlink(dir .. "/outside", dir .. "/real/link", { dir = true }))
    with_file_ops({}, function()
      delete.delete_items({ { file = dir .. "/real", text = "real", dir = true } }, { use_trash = false, confirm_rm = "never" })
    end)
    eq(uv.fs_lstat(dir .. "/real"), nil, "directory not removed")
    eq(file_content(dir .. "/outside/file"), "precious", "nested symlink followed")
  end)
end)

add("file operations ignore the ../ row", function()
  with_tmpdir(function(dir)
    write_file(dir .. "/sub/file", "x")
    write_file(dir .. "/sibling", "precious")
    local sub = dir .. "/sub"
    local parent = { file = dir, text = "../", dir = true }
    local picker = stub_picker(sub)
    picker.opts = { opts = { use_trash = false, confirm_rm = "never" } }

    with_file_ops({ input = dir .. "-moved", select = 2 }, function()
      actions.delete(picker, parent)
      eq(file_content(dir .. "/sibling"), "precious", "parent directory deleted")
      actions.move(picker, parent)
      eq(vim.fn.isdirectory(dir), 1, "parent directory moved")
    end)
    with_file_ops({ input = "renamed" }, function(messages)
      actions.rename(picker, parent)
      eq(vim.fn.isdirectory(dir), 1, "parent directory renamed")
      ok(has_message(messages, "parent directory"), "no warning shown")
    end)

    -- A mixed selection drops only the ../ row
    picker.selected = function()
      return { parent, { file = sub .. "/file", text = "file", dir = false } }
    end
    with_file_ops({}, function()
      actions.delete(picker)
    end)
    eq(file_content(dir .. "/sibling"), "precious", "parent deleted via multi-selection")
    eq(uv.fs_lstat(sub .. "/file"), nil, "selected file not deleted")
  end)
end)

add("rename refuses to overwrite an existing file", function()
  with_tmpdir(function(dir)
    write_file(dir .. "/a", "A")
    write_file(dir .. "/b", "B")
    local item = { file = dir .. "/a", text = "a", dir = false }
    with_file_ops({ input = "b" }, function(messages)
      actions.rename(stub_picker(dir), item)
      eq(file_content(dir .. "/a"), "A")
      eq(file_content(dir .. "/b"), "B")
      ok(has_message(messages, "already exists"), "no error shown")
    end)
    with_file_ops({ input = "c" }, function()
      actions.rename(stub_picker(dir), item)
      eq(file_content(dir .. "/c"), "A", "rename to a free name failed")
    end)
  end)
end)

add("move refuses to overwrite, including ~ paths and broken symlinks", function()
  with_tmpdir(function(dir)
    write_file(dir .. "/a", "A")
    write_file(dir .. "/home/b", "B")
    assert(uv.fs_symlink(dir .. "/missing", dir .. "/home/broken"))
    local item = { file = dir .. "/a", text = "a", dir = false }

    local home = vim.env.HOME
    vim.env.HOME = dir .. "/home"
    local ok_call, err = pcall(function()
      for _, dest in ipairs { "~/b", "~/broken", dir .. "/home/b" } do
        with_file_ops({ input = dest }, function(messages)
          actions.move(stub_picker(dir), item)
          eq(file_content(dir .. "/a"), "A", "source moved onto " .. dest)
          ok(has_message(messages, "already exists"), "no error shown for " .. dest)
        end)
      end
      eq(file_content(dir .. "/home/b"), "B")
      ok(uv.fs_lstat(dir .. "/home/broken"), "broken symlink replaced")

      with_file_ops({ input = "~/free" }, function()
        actions.move(stub_picker(dir), item)
        eq(file_content(dir .. "/home/free"), "A", "move to a free name failed")
      end)
    end)
    vim.env.HOME = home
    if not ok_call then
      error(err)
    end
  end)
end)

add("multi-file move skips broken symlinks at the destination", function()
  with_tmpdir(function(dir)
    write_file(dir .. "/src/a", "A")
    write_file(dir .. "/src/b", "B")
    vim.fn.mkdir(dir .. "/dst")
    assert(uv.fs_symlink(dir .. "/missing", dir .. "/dst/a"))
    local items = {
      { file = dir .. "/src/a", text = "a", dir = false },
      { file = dir .. "/src/b", text = "b", dir = false },
    }
    with_file_ops({ select = 2 }, function()
      actions.move(stub_picker(dir .. "/dst", items))
    end)
    eq(file_content(dir .. "/src/a"), "A", "source moved over a broken symlink")
    eq(file_content(dir .. "/dst/b"), "B", "free destination not moved")
  end)
end)

add("paste refuses to copy a directory into itself", function()
  with_tmpdir(function(dir)
    write_file(dir .. "/a/sub/file", "x")
    write_file(dir .. "/ab/file", "x")
    assert(uv.fs_symlink(dir .. "/a", dir .. "/link", { dir = true }))
    local saved = vim.fn.getreg '"'
    local copies = {}
    local original_copy = actions._copy_path
    local ok_call, err = pcall(with_file_ops, { select = 2 }, function(messages)
      -- Record instead of copying: an unguarded copy recurses ~2000 levels deep
      actions._copy_path = function(src, dest)
        table.insert(copies, { src, dest })
        return {}
      end
      vim.fn.setreg('"', dir .. "/a", "l")
      for _, target in ipairs { "/a", "/a/sub", "/link" } do
        actions.paste(stub_picker(dir .. target))
        eq(#copies, 0, "pasted into itself via " .. target)
      end
      ok(has_message(messages, "into itself"), "no error shown")

      -- A sibling sharing the name prefix is not inside the source
      actions.paste(stub_picker(dir .. "/ab"))
      eq(copies, { { dir .. "/a", dir .. "/ab/a" } }, "valid paste refused")
    end)
    actions._copy_path = original_copy
    vim.fn.setreg('"', saved)
    if not ok_call then
      error(err)
    end
  end)
end)

add("move reports failures instead of success", function()
  with_tmpdir(function(dir)
    write_file(dir .. "/a", "A")
    write_file(dir .. "/b", "B")
    write_file(dir .. "/blocker", "not a directory")
    local a = { file = dir .. "/a", text = "a", dir = false }
    local b = { file = dir .. "/b", text = "b", dir = false }

    with_file_ops({ input = dir .. "/blocker/a" }, function(messages)
      actions.move(stub_picker(dir), a)
      ok(has_message(messages, "Failed to move a"), "no failure shown")
      ok(not has_message(messages, "Moved"), "failed move reported as success")
    end)

    with_file_ops({ input = dir .. "/gone" }, function(messages)
      package.loaded["snacks"].rename.rename_file = function()
        error "mkdir failed"
      end
      actions.move(stub_picker(dir), a)
      ok(has_message(messages, "mkdir failed"), "error hidden")
      ok(not has_message(messages, "Moved"), "thrown error reported as success")
    end)

    -- rename() can copy and then fail to remove the original
    with_file_ops({ input = dir .. "/copied" }, function(messages)
      package.loaded["snacks"].rename.rename_file = function(opts)
        uv.fs_copyfile(opts.from, opts.to)
        opts.on_rename(opts.to, opts.from, true)
      end
      actions.move(stub_picker(dir), a)
      ok(has_message(messages, "original could not be removed"), "leftover original not reported")
      ok(not has_message(messages, "Moved"), "copy reported as a move")
    end)

    -- In a multi-file move only the files that moved are counted
    vim.fn.mkdir(dir .. "/dst")
    with_file_ops({ select = 2 }, function(messages)
      local rename = package.loaded["snacks"].rename
      local real_rename = rename.rename_file
      rename.rename_file = function(opts)
        if opts.from == a.file then
          opts.on_rename(opts.to, opts.from, false)
        else
          real_rename(opts)
        end
      end
      actions.move(stub_picker(dir .. "/dst", { a, b }))
      ok(has_message(messages, "Moved 1 file"), "wrong success count: " .. vim.inspect(messages))
      ok(has_message(messages, "failed (1/2)"), "failure not reported: " .. vim.inspect(messages))
    end)
    eq(file_content(dir .. "/dst/b"), "B")
  end)
end)

add("broken symlinks can be renamed and moved", function()
  with_tmpdir(function(dir)
    local function link(name, target)
      assert(uv.fs_symlink(target or "../missing", dir .. "/" .. name))
      return { file = dir .. "/" .. name, text = name, dir = false, type = "link" }
    end
    local function target(name)
      return (uv.fs_readlink(dir .. "/" .. name))
    end
    write_file(dir .. "/taken", "T")
    vim.fn.mkdir(dir .. "/dst")

    local item = link "one"
    local event
    local autocmd = vim.api.nvim_create_autocmd("User", {
      pattern = "FilebrowserFileRenamed",
      callback = function(ev)
        event = ev.data
      end,
    })
    local ok_call, err = pcall(function()
      with_file_ops({ input = "taken" }, function(messages)
        actions.rename(stub_picker(dir), item)
        ok(has_message(messages, "already exists"), "no error shown")
        eq(file_content(dir .. "/taken"), "T", "existing file overwritten")
        eq(event, nil, "event fired for a refused rename")
      end)
      with_file_ops({ input = "new/two" }, function(messages)
        actions.rename(stub_picker(dir), item)
        eq(messages, {})
      end)
      eq(target "one", nil, "old link left behind")
      eq(target "new/two", "../missing", "link target changed")
      eq(event and normalize(event.new_path), normalize(dir .. "/new/two"))
      event = nil
      with_file_ops({ input = "taken/x" }, function(messages)
        actions.rename(stub_picker(dir), link "one")
        ok(has_message(messages, "Failed to rename one"), "failure not reported: " .. vim.inspect(messages))
        eq(event, nil, "event fired for a failed rename")
        eq(target "one", "../missing", "link lost")
      end)
    end)
    vim.api.nvim_del_autocmd(autocmd)
    if not ok_call then
      error(err)
    end

    -- A link to itself counts as broken too
    with_file_ops({ input = dir .. "/dst/loop" }, function(messages)
      actions.move(stub_picker(dir), link("loop", "loop"))
      ok(has_message(messages, "Moved: loop"), "move failed: " .. vim.inspect(messages))
    end)
    eq(target "dst/loop", "loop")

    write_file(dir .. "/file", "F")
    local selected = { link "three", { file = dir .. "/file", text = "file", dir = false } }
    with_file_ops({ select = 2 }, function(messages)
      actions.move(stub_picker(dir .. "/dst", selected))
      ok(has_message(messages, "Moved 2 files"), "wrong count: " .. vim.inspect(messages))
    end)
    eq(target "dst/three", "../missing")
    eq(file_content(dir .. "/dst/file"), "F")
  end)
end)

add("_move_file recreates symlinks on another filesystem", function()
  with_tmpdir(function(dir)
    local from, to = dir .. "/link", dir .. "/other/link"
    assert(uv.fs_symlink("../missing", from))
    local function cross_device()
      return nil, "EXDEV: cross-device link not permitted", "EXDEV"
    end
    local real_unlink = uv.fs_unlink
    local function locked_unlink(path)
      if path == from then
        return nil, "EACCES: permission denied", "EACCES"
      end
      return real_unlink(path)
    end

    with_overrides({ { uv, "fs_rename", cross_device }, { uv, "fs_unlink", locked_unlink } }, function()
      local success, err = actions._move_file(from, to)
      eq(success, false)
      ok(err and err:find "EACCES", "wrong error: " .. tostring(err))
    end)
    eq(uv.fs_lstat(to), nil, "copy left behind after a failed move")
    ok(uv.fs_lstat(from), "original lost")

    with_overrides({ { uv, "fs_rename", cross_device } }, function()
      eq(actions._move_file(from, to), true)
      write_file(dir .. "/file", "x")
      eq(actions._move_file(dir .. "/file", dir .. "/other/file"), false)
    end)
    eq((uv.fs_readlink(to)), "../missing")
    eq(uv.fs_lstat(from), nil)
    eq(file_content(dir .. "/file"), "x")
  end)
end)

add("paste reports what was not copied and never overwrites", function()
  with_tmpdir(function(dir)
    dir = assert(uv.fs_realpath(dir))
    local src, dst = dir .. "/src", dir .. "/dst"
    write_file(src .. "/new", "NEW")
    write_file(src .. "/taken", "SRC")
    write_file(src .. "/tree/one", "1")
    write_file(src .. "/tree/sub/two", "2")
    write_file(dst .. "/taken", "DST")
    write_file(dst .. "/tree/one", "kept")

    local saved = vim.fn.getreg '"'
    local function paste(files, target)
      local result
      vim.fn.setreg('"', table.concat(files, "\n"), "l")
      with_file_ops({ select = 2 }, function(messages)
        actions.paste(stub_picker(target))
        result = messages
      end)
      return result
    end

    local ok_call, err = pcall(function()
      local messages = paste({ src .. "/new", src .. "/taken" }, dst)
      eq(file_content(dst .. "/new"), "NEW")
      eq(file_content(dst .. "/taken"), "DST", "existing file overwritten")
      ok(has_message(messages, "Pasted 1 file"), "wrong success count: " .. vim.inspect(messages))
      ok(has_message(messages, "taken: already exists"), "failure not reported: " .. vim.inspect(messages))

      -- Directories merge: new files arrive, existing ones are kept and reported
      messages = paste({ src .. "/tree/" }, dst)
      eq(file_content(dst .. "/tree/one"), "kept")
      eq(file_content(dst .. "/tree/sub/two"), "2")
      ok(has_message(messages, "tree: already exists"), "conflict not reported: " .. vim.inspect(messages))
      ok(not has_message(messages, "Pasted"), "partial copy reported as success")

      -- Into the directory it came from: one clear error, not one per file
      messages = paste({ src .. "/tree" }, src)
      eq(#messages, 1)
      ok(not has_message(messages, "more)"), "one error per file: " .. messages[1])

      messages = paste({ src .. "/tree" }, dir)
      eq(file_content(dir .. "/tree/sub/two"), "2")
      eq(messages, { "[FileBrowser] Pasted 1 file" })
    end)
    vim.fn.setreg('"', saved)
    if not ok_call then
      error(err)
    end
  end)
end)

add("_copy_path follows symlinks but stops at loops", function()
  with_tmpdir(function(dir)
    write_file(dir .. "/src/file", "x")
    write_file(dir .. "/outside/file", "y")
    assert(uv.fs_symlink(dir .. "/outside", dir .. "/src/link", { dir = true }))
    eq(actions._copy_path(dir .. "/src", dir .. "/clean"), {})
    eq(file_content(dir .. "/clean/link/file"), "y")

    assert(uv.fs_symlink(dir .. "/src", dir .. "/src/loop", { dir = true }))
    assert(uv.fs_symlink(dir .. "/missing", dir .. "/src/broken"))
    local errors = actions._copy_path(dir .. "/src", dir .. "/copy")
    eq(#errors, 2, "loop and broken link should be reported: " .. vim.inspect(errors))
    eq(file_content(dir .. "/copy/file"), "x", "rest of the directory not copied")
    eq(uv.fs_lstat(dir .. "/copy/loop"), nil, "symlink loop followed")
  end)
end)

-- ============================================================================
-- Picker integration regression tests
-- ============================================================================

add("file finder abort cancels the scan and keeps the dying task on close", function()
  local finder = require "filebrowser-picker.finder"
  local scanner = require "filebrowser-picker.scanner"
  local cancelled = false
  local task = { handlers = {} }
  function task:on(event, cb)
    self.handlers[event] = cb
  end
  function task:resume() end
  function task:aborted()
    return false
  end
  function task:suspend()
    error "suspended" -- leave the finder at its first wait, as a real close does
  end
  local queue = {
    empty = function()
      return true
    end,
    clear = function() end,
  }

  with_overrides({
    {
      package.loaded,
      "snacks.picker.util.async",
      {
        running = function()
          return task
        end,
      },
    },
    {
      package.loaded,
      "snacks.picker.util.queue",
      {
        new = function()
          return queue
        end,
      },
    },
    {
      scanner,
      "build_scanner",
      function()
        return function()
          return function()
            cancelled = true
          end
        end
      end,
    },
  }, function()
    local picker = { closed = true, finder = { task = "nop" } }
    local find = finder.start_scanner({ use_file_finder = true }, { roots = { "/" }, idx = 1 }, { picker = picker })
    pcall(find, function() end)
    task.handlers.abort()
    ok(cancelled, "scan not cancelled")
    eq(picker.finder.task, task, "close-race workaround not applied")
  end)
end)

---Just enough of a picker to run the real actions; like snacks, it knows
---nothing about on_cwd_change. Each find records what the finder returned.
local function fake_pick(opts)
  local cwd = normalize(opts.cwd)
  local picker = {
    opts = opts,
    title = opts.title,
    cwd = function()
      return cwd
    end,
    set_cwd = function(_, new_cwd)
      cwd = normalize(new_cwd)
    end,
    update_titles = function() end,
    input = {
      set = function() end,
      get = function()
        return ""
      end,
    },
  }
  function picker:find()
    self.found = opts.finder(opts, { picker = self })
  end
  return picker
end

add("finders aborted before they start emit nothing", function()
  local finder = require "filebrowser-picker.finder"
  local scanner = require "filebrowser-picker.scanner"
  local task = {
    aborted = function()
      return true
    end,
    on = function() end,
    suspend = function()
      error "aborted"
    end,
  }
  local emitted, scanned = {}, false
  with_overrides({
    {
      package.loaded,
      "snacks.picker.util.async",
      {
        running = function()
          return task
        end,
      },
    },
    { package.loaded, "snacks.picker.util.queue", {
      new = function()
        return {}
      end,
    } },
    {
      scanner,
      "build_scanner",
      function()
        return function()
          scanned = true
        end
      end,
    },
  }, function()
    local function emit(item)
      table.insert(emitted, item.text)
    end
    pcall(finder.read_directory_async("/tmp", {}, nil), emit)
    pcall(finder.start_scanner({ use_file_finder = true }, { roots = { "/" }, idx = 1 }, nil), emit)
  end)
  eq(emitted, {}, "stale rows leaked into the next listing")
  ok(not scanned, "scan started for an aborted finder")
end)

add("navigation records history and resume_last reopens there", function()
  with_tmpdir(function(dir)
    dir = assert(uv.fs_realpath(dir))
    for _, name in ipairs { "/one/deep", "/two" } do
      vim.fn.mkdir(dir .. name, "p")
    end
    local fb = require "filebrowser-picker"
    local history = require "filebrowser-picker.history"
    local history_file = dir .. "/history"
    local changes, emitted = {}, {}

    local autocmd = vim.api.nvim_create_autocmd("User", {
      pattern = "FilebrowserDirChanged",
      callback = function(ev)
        table.insert(emitted, { ev.data.dir, ev.data.args[1] })
      end,
    })
    local ok_call, err = pcall(with_overrides, { { package.loaded, "snacks", { picker = { pick = fake_pick } } } }, function()
      local base = { history_file = history_file, git_status = false }
      fb.setup(base)
      local picker = fb.file_browser {
        cwd = dir .. "/one/deep",
        on_dir_change = function(path)
          table.insert(changes, path)
        end,
      }
      local act = picker.opts.actions
      act.goto_parent(picker)
      act.confirm(picker, { file = dir .. "/one/deep", text = "deep", dir = true })
      act.goto_previous_dir(picker)
      eq(changes, { dir .. "/one", dir .. "/one/deep", dir .. "/one" })
      for i, change in ipairs(changes) do
        eq(emitted[i], { change, change }, "DirChanged event data")
      end
      eq(#emitted, 3, "DirChanged event count")

      local resumed = fb.file_browser { resume_last = true }
      eq(normalize(resumed.opts.cwd), dir .. "/one", "resume_last ignored navigation")

      changes = {}
      picker = fb.file_browser {
        roots = { dir .. "/one", dir .. "/two" },
        on_dir_change = function(path)
          table.insert(changes, path)
        end,
      }
      picker.opts.actions.cycle_roots(picker)
      picker.opts.actions.root_add_here(picker) -- same directory: no change
      eq(changes, { dir .. "/two" }, "root changes not tracked")

      history.add_to_history("/", history_file)
      eq(history.get_last_dir(history_file), "/", "filesystem root not resumable")
    end)
    vim.api.nvim_del_autocmd(autocmd)
    history.clear_history(history_file)
    fb.setup()
    if not ok_call then
      error(err)
    end
  end)
end)

add("leaving the roots in file finder mode browses, returning searches", function()
  with_tmpdir(function(dir)
    dir = assert(uv.fs_realpath(dir))
    for _, name in ipairs { "/one/sub", "/two" } do
      vim.fn.mkdir(dir .. name, "p")
    end
    local one, two, sub = dir .. "/one", dir .. "/two", dir .. "/one/sub"
    local fb = require "filebrowser-picker"
    local finder = require "filebrowser-picker.finder"
    local history = require "filebrowser-picker.history"
    local history_file = dir .. "/history"
    local overrides = {
      { package.loaded, "snacks", { picker = { pick = fake_pick } } },
      {
        finder,
        "start_scanner",
        function(_, state)
          return "search " .. state.idx
        end,
      },
      {
        finder,
        "read_directory_async",
        function(cwd)
          return "browse " .. cwd
        end,
      },
    }
    local function item(path)
      return { file = path, text = vim.fs.basename(path), dir = true }
    end

    local ok_call, err = pcall(with_overrides, overrides, function()
      fb.setup { history_file = history_file, git_status = false }
      local picker = fb.file_browser { roots = { one, two } }
      local act = picker.opts.actions
      picker:find()
      eq(picker.found, "search 1", "should start by searching")

      act.goto_parent(picker)
      eq(picker.found, "browse " .. dir, "goto_parent should browse the parent")
      act.confirm(picker, item(two))
      eq(picker.found, "search 2", "entering a root should search and activate it")
      ok(picker.title:find("[2/2:", 1, true), "title lost the active root: " .. picker.title)
      act.goto_previous_dir(picker)
      eq(picker.found, "browse " .. dir, "previous directory should browse")
      act.cycle_roots(picker)
      eq(picker.found, "search 1", "cycling should resume the search")

      act.conditional_backspace(picker)
      eq(picker.found, "browse " .. dir, "backspace should browse the parent")
      ok(picker.title:find("[1/2:", 1, true), "title lost the root after backspace: " .. picker.title)
      act.goto_previous_dir(picker)
      eq(picker.found, "search 1", "backspace should be undone by goto_previous_dir")

      -- A single root in file finder mode follows the same rule, including
      -- when it was given in a form that is not already absolute
      for _, opts in ipairs { { cwd = one .. "/" }, { roots = vim.fn.fnamemodify(one, ":~") } } do
        opts.use_file_finder = true
        picker = fb.file_browser(opts)
        picker:find()
        eq(picker.found, "search 1", "single root should search: " .. vim.inspect(opts))
        picker.opts.actions.confirm(picker, item(sub))
        eq(picker.found, "browse " .. sub)
        picker.opts.actions.goto_parent(picker)
        eq(picker.found, "search 1")
      end

      -- Directory browsing mode never searches
      picker = fb.file_browser { cwd = one }
      picker:find()
      eq(picker.found, "browse " .. one)
    end)
    history.clear_history(history_file)
    fb.setup()
    if not ok_call then
      error(err)
    end
  end)
end)

add("on_roots_change fires when the roots change, not when switching", function()
  with_tmpdir(function(dir)
    dir = assert(uv.fs_realpath(dir))
    for _, name in ipairs { "/one", "/two", "/three", "/four" } do
      vim.fn.mkdir(dir .. name)
    end
    local one, two, three, four = dir .. "/one", dir .. "/two", dir .. "/three", dir .. "/four"
    local fb = require "filebrowser-picker"
    local history = require "filebrowser-picker.history"
    local finder = require "filebrowser-picker.finder"
    local history_file = dir .. "/history"
    local calls, emitted = {}, {}
    local choice
    local autocmd = vim.api.nvim_create_autocmd("User", {
      pattern = "FilebrowserRootsChanged",
      callback = function(ev)
        table.insert(emitted, ev.data.roots)
      end,
    })
    local overrides = {
      {
        package.loaded,
        "snacks",
        {
          picker = {
            pick = fake_pick,
            select = function(_, _, cb)
              cb(choice, 1)
            end,
          },
        },
      },
      {
        finder,
        "start_scanner",
        function()
          return {}
        end,
      },
      {
        vim.fn,
        "input",
        function()
          return choice
        end,
      },
    }
    local ok_call, err = pcall(with_overrides, overrides, function()
      fb.setup { history_file = history_file, git_status = false }
      local picker = fb.file_browser {
        roots = { one, two },
        on_roots_change = function(roots_list)
          table.insert(calls, vim.tbl_map(normalize, roots_list))
        end,
      }
      local act = picker.opts.actions
      local function expect(count, last, message)
        eq(#calls, count, message .. ": " .. vim.inspect(calls))
        eq(#emitted, count, message .. ": event count")
        if last then
          eq(calls[count], last, message)
          eq(vim.tbl_map(normalize, emitted[count]), last, message .. ": event data")
        end
      end

      act.cycle_roots(picker)
      act.cycle_roots(picker)
      act.root_add_here(picker)
      expect(0, nil, "switching to an existing root")

      choice = three
      act.root_add_path(picker)
      expect(1, { one, three, two }, "root_add_path")
      choice = four
      act.root_pick_suggested(picker)
      expect(2, { one, three, four, two }, "root_pick_suggested")
      choice = two
      act.root_pick_suggested(picker)
      act.root_add_path(picker)
      expect(2, nil, "adding a root twice")
      act.root_remove(picker)
      expect(3, { one, three, four }, "root_remove")
      act.show_recent_roots(picker)
      eq(#calls, 4, "show_recent_roots")
    end)
    vim.api.nvim_del_autocmd(autocmd)
    history.clear_history(history_file)
    fb.setup()
    if not ok_call then
      error(err)
    end
  end)
end)

add("toggle_hidden works on the first press, whatever the starting state", function()
  with_tmpdir(function(dir)
    local fb = require "filebrowser-picker"
    local finder = require "filebrowser-picker.finder"
    local overrides = {
      { package.loaded, "snacks", { picker = { pick = fake_pick } } },
      {
        finder,
        "read_directory_async",
        function(_, opts)
          return opts.hidden
        end,
      },
    }
    with_overrides(overrides, function()
      for _, hidden in ipairs { true, false } do
        local picker = fb.file_browser { cwd = dir, hidden = hidden, git_status = false }
        picker:find()
        eq(picker.found, hidden, "initial state")
        for _, expected in ipairs { not hidden, hidden } do
          -- What snacks' own toggle_hidden does; it replaces the plugin's
          picker.opts.hidden = not picker.opts.hidden
          picker:find()
          eq(picker.found, expected, "after toggling from hidden=" .. tostring(hidden))
        end
      end
    end)
  end)
end)

add("perf.install wraps functions only once", function()
  local actions_mod, stat_mod = require "filebrowser-picker.actions", require "filebrowser-picker.stat"
  -- Restores the real functions and a fresh perf module afterwards
  with_overrides({
    { util, "icon", util.icon },
    { stat_mod.mode, "display", stat_mod.mode.display },
    { actions_mod, "format_item", actions_mod.format_item },
    { package.loaded, "filebrowser-picker.perf", nil },
  }, function()
    local original = util.icon
    require("filebrowser-picker.perf").install()
    local icon, display, format_item = util.icon, stat_mod.mode.display, actions_mod.format_item
    ok(icon ~= original, "icon cache not installed")
    require("filebrowser-picker.perf").install()
    ok(util.icon == icon, "icon function wrapped twice")
    ok(stat_mod.mode.display == display, "mode display wrapped twice")
    ok(actions_mod.format_item == format_item, "format_item replaced twice")
  end)
end)

add("FilebrowserConfirm carries the opened item", function()
  with_tmpdir(function(dir)
    local path = assert(uv.fs_realpath(dir)) .. "/file.txt"
    vim.fn.writefile({ "x" }, path)
    local event_item, callback_item
    local autocmd = vim.api.nvim_create_autocmd("User", {
      pattern = "FilebrowserConfirm",
      callback = function(ev)
        event_item = ev.data.item
      end,
    })
    local picker = {
      close = function() end,
      opts = {
        opts = {
          on_confirm = function(item)
            callback_item = item
          end,
        },
      },
    }
    local item = { file = path, text = "file.txt", dir = false }
    local ok_call, err = pcall(actions.confirm_with_state, picker, item, {})
    vim.api.nvim_del_autocmd(autocmd)
    pcall(vim.cmd.bwipeout, path)
    ok(ok_call, err)
    eq(event_item, item)
    eq(callback_item, item)
  end)
end)

add("changing roots leaves the saved recent roots intact", function()
  with_tmpdir(function(dir)
    dir = assert(uv.fs_realpath(dir))
    for _, name in ipairs { "/one", "/two", "/three" } do
      vim.fn.mkdir(dir .. name)
    end
    local fb = require "filebrowser-picker"
    local history = require "filebrowser-picker.history"
    local finder = require "filebrowser-picker.finder"
    local history_file = dir .. "/history"
    local overrides = {
      { package.loaded, "snacks", { picker = { pick = fake_pick } } },
      {
        finder,
        "start_scanner",
        function()
          return {}
        end,
      },
    }
    local ok_call, err = pcall(with_overrides, overrides, function()
      fb.setup { history_file = history_file, git_status = false }
      local picker = fb.file_browser { roots = { dir .. "/one", dir .. "/two" } }
      local act = picker.opts.actions
      act.confirm(picker, { file = dir .. "/three", text = "three", dir = true })
      act.root_add_here(picker)
      act.root_remove(picker)
      act.root_remove(picker)

      ok(history.flush(history_file), "history not written")
      local entry = vim.json.decode(vim.fn.readfile(history_file)[1]).roots_history[1]
      eq(vim.tbl_map(normalize, entry.roots), { dir .. "/one", dir .. "/two" })
      eq(table.concat(entry.roots, "|"), entry.key)
    end)
    history.clear_history(history_file)
    fb.setup()
    if not ok_call then
      error(err)
    end
  end)
end)

add("roots given as ~ or relative paths become absolute", function()
  with_tmpdir(function(dir)
    dir = assert(uv.fs_realpath(dir))
    vim.fn.mkdir(dir .. "/child")
    local home, cwd = vim.env.HOME, vim.fn.getcwd()
    vim.env.HOME = dir
    vim.cmd.cd(dir)
    local ok_call, err = pcall(function()
      eq(roots.normalize_roots { cwd = "~/child" }, { dir .. "/child" })
      eq(roots.normalize_roots { roots = "~/child" }, { dir .. "/child" })
      eq(roots.normalize_roots { cwd = "child" }, { dir .. "/child" })
      eq(roots.normalize_roots { cwd = "/" }, { "/" })
    end)
    vim.cmd.cd(cwd)
    vim.env.HOME = home
    if not ok_call then
      error(err)
    end
  end)
end)

add("an explicit cwd beats roots configured in setup", function()
  with_tmpdir(function(dir)
    dir = assert(uv.fs_realpath(dir))
    for _, name in ipairs { "/one", "/two", "/three" } do
      vim.fn.mkdir(dir .. name)
    end
    local fb = require "filebrowser-picker"
    local history = require "filebrowser-picker.history"
    local history_file = dir .. "/history"
    local snacks = {
      picker = {
        pick = function(opts)
          return opts
        end,
      },
    }
    local ok_call, err = pcall(with_overrides, { { package.loaded, "snacks", snacks } }, function()
      fb.setup { roots = { dir .. "/one", dir .. "/two" }, history_file = history_file, git_status = false }
      local opened = fb.open_at(dir .. "/three")
      eq(normalize(opened.cwd), dir .. "/three", "open_at ignored its path")
      eq(opened.opts.use_file_finder, false, "single directory should be browsed, not searched")

      eq(normalize(fb.file_browser().cwd), dir .. "/one", "configured roots not used by default")
      local both = fb.file_browser { cwd = dir .. "/three", roots = { dir .. "/two" } }
      eq(normalize(both.cwd), dir .. "/two", "roots passed in the call should still win")
      eq(#fb.config.roots, 2, "configured roots modified")
    end)
    history.clear_history(history_file)
    fb.setup()
    if not ok_call then
      error(err)
    end
  end)
end)

add("table-form keymaps open the picker and keep their mode", function()
  with_tmpdir(function(dir)
    local fb = require "filebrowser-picker"
    local keymap = { "yank", mode = "n" }
    local entered, event_opts
    local snacks = {
      picker = {
        pick = function(opts)
          return opts
        end,
      },
    }
    local autocmd = vim.api.nvim_create_autocmd("User", {
      pattern = "FilebrowserEnter",
      callback = function(ev)
        event_opts = ev.data.args[1]
      end,
    })
    local ok_call, err = pcall(with_overrides, { { package.loaded, "snacks", snacks } }, function()
      local opened = fb.file_browser {
        cwd = dir,
        keymaps = { ["<C-y>"] = keymap },
        on_enter = function(opts)
          entered = opts
        end,
      }
      eq(opened.win.input.keys["<C-y>"], { "yank", mode = "n" })
      eq(entered.keymaps["<C-y>"], { "yank", mode = "n" }, "callback should get the original form")
      eq(event_opts.keymaps["<C-y>"], { ["1"] = "yank", mode = "n" })
      eq(event_opts.keymaps["<CR>"], "confirm")
    end)
    vim.api.nvim_del_autocmd(autocmd)
    if not ok_call then
      error(err)
    end
  end)
end)

add("file finder passes scanner options through", function()
  local finder = require "filebrowser-picker.finder"
  local seen
  with_overrides({
    {
      scanner,
      "build_scanner",
      function(scan_opts)
        seen = scan_opts
      end,
    },
  }, function()
    local opts = { use_file_finder = true, excludes = { "*.tmp" }, extra_rg_args = { "--one" }, extra_fd_args = { "--two" } }
    finder.start_scanner(opts, { roots = { "/" }, idx = 1 }, nil)
  end)
  eq(seen.excludes, { "*.tmp" })
  eq(seen.extra_rg_args, { "--one" })
  eq(seen.extra_fd_args, { "--two" })
end)

for _, variant in ipairs(scanner_variants()) do
  -- The built-in scanner takes no extra arguments
  if variant.name ~= "uv" then
    add(("scanner (%s) applies excludes and extra arguments"):format(variant.name), function()
      with_tmpdir(function(dir)
        for _, path in ipairs { "/keep.lua", "/skip.lua", "/note.tmp", "/build/out.lua", "/a/b/deep.lua" } do
          write_file(dir .. path, "x")
        end
        local function scan(opts)
          local found, done = run_scanner(vim.tbl_extend("force", variant.opts, opts), { dir })
          ok(done, "scanner did not complete")
          local names = vim.tbl_map(vim.fs.basename, found)
          table.sort(names)
          return names
        end

        local excludes = { "*.tmp", "build/*", "skip.lua" }
        eq(scan { excludes = excludes }, { "deep.lua", "keep.lua" })
        -- Overrides the scanner's own --max-depth, as the README suggests
        local depth = { "--max-depth", "1" }
        eq(scan { extra_rg_args = depth, extra_fd_args = depth }, { "keep.lua", "note.tmp", "skip.lua" })
        -- An extra include glob must not bring excluded files back
        eq(scan { excludes = excludes, extra_rg_args = { "-g", "*.lua" }, extra_fd_args = { "-e", "lua" } }, { "deep.lua", "keep.lua" })
      end)
    end)

    add(("scanner (%s) reports errors instead of an unexplained empty list"):format(variant.name), function()
      with_tmpdir(function(dir)
        write_file(dir .. "/one/file", "x")
        write_file(dir .. "/two/file", "x")
        vim.fn.mkdir(dir .. "/empty")
        local function scan(args, scan_roots)
          local messages, found, done = {}, nil, nil
          with_file_ops({}, function(captured)
            found, done = run_scanner(vim.tbl_extend("force", variant.opts, { extra_rg_args = args, extra_fd_args = args }), scan_roots)
            vim.wait(50) -- let scheduled notifications arrive
            messages = captured
          end)
          ok(done, "scanner did not complete")
          return messages, #found
        end

        local messages = scan({ "--no-such-flag" }, { dir .. "/one", dir .. "/two" })
        eq(#messages, 1, "expected one error for the whole scan: " .. vim.inspect(messages))
        ok(messages[1]:find("--no-such-flag", 1, true), "error does not name the argument: " .. messages[1])
        ok(not messages[1]:find "\n", "error should be a single line")

        eq(scan({}, { dir .. "/empty" }), {}, "an empty directory is not an error")

        messages = scan({}, { dir .. "/missing" })
        eq(#messages, 1, "missing root not reported: " .. vim.inspect(messages))

        -- One unreadable directory must not raise an error when files were found
        uv.fs_chmod(dir .. "/two", 0)
        local count
        messages, count = scan({}, { dir })
        uv.fs_chmod(dir .. "/two", tonumber("755", 8))
        eq(messages, {})
        ok(count >= 1, "readable files missing")
      end)
    end)
  end
end

-- ============================================================================
-- Runner
-- ============================================================================

---Run all registered tests
---@param opts? { verbose?: boolean }
function M.run_all_tests(opts)
  opts = opts or {}
  local started = uv.hrtime()
  local passed, failed = 0, 0
  local lines = {}

  for _, test in ipairs(tests) do
    local ok_call, err = pcall(test.fn)
    if ok_call then
      passed = passed + 1
      if opts.verbose then
        table.insert(lines, "✓ " .. test.name)
      end
    else
      failed = failed + 1
      table.insert(lines, "✗ " .. test.name .. "\n  " .. err)
    end
  end

  local duration_ms = (uv.hrtime() - started) / 1e6
  table.insert(lines, string.format("filebrowser-picker tests: %d passed, %d failed in %.2fms", passed, failed, duration_ms))

  for _, line in ipairs(lines) do
    print(line)
  end

  if failed > 0 then
    error "test run failed"
  end
end

return M
