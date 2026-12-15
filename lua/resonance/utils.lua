local M = {}

local pcall = pcall
local type = type
local pairs = pairs
local string_match = string.match
local string_find = string.find
local string_sub = string.sub
local string_gsub = string.gsub
local table_concat = table.concat
local table_sort = table.sort
local string_lower = string.lower
local uv = vim.uv
local uv_fs_open = uv.fs_open
local uv_fs_fstat = uv.fs_fstat
local uv_fs_read = uv.fs_read
local uv_fs_close = uv.fs_close
local uv_fs_stat = uv.fs_stat
local uv_fs_mkdir = uv.fs_mkdir

local _snacks_checked = false
local _snacks_notifier = nil

M.is_windows = function() return jit.os == 'Windows' end

--- Create a directory and its missing parents, like `mkdir -p`.
---
--- Safe in a fast-event context, unlike `vim.fn.mkdir`, which raises there.
--- A build settles in the `vim.system` callback, so its marker directory is
--- created from a fast context: with `vim.fn.mkdir` the write raised, no
--- marker was ever written, and the plugin was rebuilt on every startup.
---@param path string
---@return boolean ok
function M.mkdir_p(path)
  path = string_gsub(path, '\\', '/')
  if uv_fs_stat(path) then return true end
  local parent = string_match(path, '^(.+)/[^/]+/*$')
  if parent and not string_match(parent, '^[A-Za-z]:$') and not uv_fs_stat(parent) then
    M.mkdir_p(parent)
  end
  -- EEXIST is a win: another session created it in between.
  local ok, err = uv_fs_mkdir(path, 493)
  return ok and true or (type(err) == 'string' and string_find(err, 'EEXIST', 1, true) ~= nil)
end

M.fast_normalize = function(path)
  if not path then return path end
  return vim.fs.normalize(path)
end

--- Read the commit a git working tree is on, without spawning a subprocess.
---
--- `git rev-parse HEAD` costs a process per call, and the build check runs it
--- for every plugin at startup. Reading the git files directly costs a few
--- file reads instead.
---
--- The hash is truncated to seven characters, like `git rev-parse --short`.
---@param path string The plugin directory.
---@return string|nil
function M.get_local_hash(path)
  if not path or path == '' then return nil end
  local git_dir = path .. '/.git'

  local function fast_read(file_path)
    local fd = uv_fs_open(file_path, 'r', 438)
    if not fd then return nil end
    local stat = uv_fs_fstat(fd)
    local content = stat and uv_fs_read(fd, stat.size, 0) or uv_fs_read(fd, 65536, 0)
    uv_fs_close(fd)
    return content
  end

  local head = fast_read(git_dir .. '/HEAD')
  if not head then return nil end

  local ref = string_match(head, 'ref:%s*(%S+)')
  if ref then
    local ref_content = fast_read(git_dir .. '/' .. ref)
    if ref_content then
      local hash = string_match(ref_content, '^(%x+)')
      return hash and string_sub(hash, 1, 7) or nil
    else
      local packed = fast_read(git_dir .. '/packed-refs')
      if packed then
        local escaped_ref = string_gsub(ref, '[%-%.%+%[%]%(%)%$%^%%%?%*]', '%%%1')
        -- Anchored to a whole line: unanchored, refs/heads/main also
        -- matched the line of refs/heads/main-wip, which can come first.
        local hash = string_match('\n' .. packed .. '\n', '\n(%x+) ' .. escaped_ref .. '\r?\n')
        if hash then
          return string_sub(hash, 1, 7)
        end
      end
    end
  else
    local hash = string_match(head, '^(%x+)')
    return hash and string_sub(hash, 1, 7) or nil
  end
  return nil
end

--- Resolve the native vim.pack module, if available.
---
--- `vim.pack` is lazily rehydrated by the vim metatable's __index. The raw
--- field is nil until the module has been read once, so reading it alone
--- would report "no vim.pack" in a fresh session -- and the caller would
--- fall back to the filesystem scan, and the install path would fail.
---
--- So the module is read once to materialize it, and the raw field is
--- checked afterwards. The raw field is `false` when the module was
--- disabled on purpose: the lazy __index only fills a nil field, so a
--- false stays false. That is the "no vim.pack" case, and the caller
--- falls back to the filesystem scan.
---
--- The check is done once: the result is remembered, so the hot paths do
--- not pay for the rehydration check on every call.
---@return table|nil
local _pack_cache = nil
local _pack_checked = false
function M.get_pack()
  if _pack_checked then return _pack_cache end

  -- Reading vim.pack materializes the lazy module. The value is
  -- discarded: the raw field is what decides.
  local ok = pcall(function() return vim.pack end)
  local pack = rawget(vim, 'pack')
  if ok and type(pack) == 'table' and type(pack.get) == 'function' then
    _pack_cache = pack
  else
    _pack_cache = nil
  end
  _pack_checked = true
  return _pack_cache
end

--- Disable the native vim.pack module.
---
--- For testing, and for a user who wants the filesystem fallback. The
--- lazy __index only fills a nil field, so false stays false: the module
--- really is gone.
function M.disable_pack()
  rawset(vim, 'pack', false)
  _pack_cache = nil
  _pack_checked = true
end

--- Restore the native vim.pack module.
---
--- For testing: the counterpart of disable_pack(). The module is
--- materialized first, so the raw field holds the real module again --
--- reading vim.pack while the raw field is false would just give false
--- back.
---@param original table|nil the value to restore, when there is one
function M.restore_pack(original)
  if not original then
    -- Clear the false, so the lazy loader can materialize the module.
    rawset(vim, 'pack', nil)
    pcall(function() return vim.pack end)
    original = rawget(vim, 'pack')
  end
  rawset(vim, 'pack', original)
  _pack_cache = nil
  _pack_checked = false
end

--- Forget the cached vim.pack lookup.
---
--- For testing: a test that changes vim.pack has to be able to make the
--- loader see the change.
function M.reset_pack_cache()
  _pack_cache = nil
  _pack_checked = false
end

--- The environment for a git process that must act on a plugin's repository.
---
--- GIT_DIR, GIT_WORK_TREE and GIT_INDEX_FILE win over the working
--- directory. With Neovim started as `GIT_DIR=~/.dotfiles nvim` (the
--- bare-repo dotfiles setup), the panel's `git fetch` and `git log` ran
--- against the dotfiles repository -- "No pending updates", always -- and
--- `git checkout` would have switched branches there. vim.pack clears the
--- same three for its own git calls.
---
--- A variable can only be removed by replacing the whole environment, so the
--- result goes with `clear_env = true`. It calls vim.fn: build it on the main
--- loop, before entering a task or a callback.
---@return table<string, string>
function M.git_env()
  local env = vim.fn.environ()
  env.GIT_DIR, env.GIT_WORK_TREE, env.GIT_INDEX_FILE = nil, nil, nil
  -- Prevent git from prompting on /dev/tty for HTTPS credentials during
  -- background fetches, which would hang until FETCH_TIMEOUT_MS and garble
  -- the terminal UI.
  env.GIT_TERMINAL_PROMPT = '0'
  return env
end

---@param msg string
---@param level integer
---@param opts table|nil
function M.notify(msg, level, opts)
  -- Always defer notification to avoid fast event context (vim.system callbacks, PackChanged, etc.)
  -- Both vim.notify and snacks.notifier.notify can fail with E5560 in fast event contexts
  vim.schedule(function()
    if not _snacks_checked then
      local ok, snacks = pcall(require, 'snacks')
      if ok and type(snacks) == 'table' and snacks.notifier then
        _snacks_notifier = snacks.notifier
      end
      _snacks_checked = true
    end

    if _snacks_notifier then
      _snacks_notifier.notify(msg, level, opts or { title = 'Resonance' })
    else
      -- vim.notify is looked up here rather than held in a local: a user
      -- may install their own notifier after Resonance has loaded, and
      -- the notification has to go to that one.
      vim.notify('[Resonance] ' .. msg, level, opts)
    end
  end)
end

-- Extract plugin name from URL or path
---@param url string
---@return string|nil
function M.extract_name(url)
  if not url then return nil end
  return string_match(url, '([^/]+)%.git$') or string_match(url, '([^/]+)$')
end

-- Normalize a plugin spec to vim.pack.Spec format
---@param plugin string|table
---@return string|table
function M.normalize_pack_spec(plugin)
  if type(plugin) ~= 'table' then return plugin end
  return {
    src = plugin.src or plugin[1] or plugin.url,
    name = plugin.name,
    version = plugin.version,
    data = plugin.data,
  }
end

--- Parse one event written as a string.
---
---   'BufReadPost'  -> a native event
---   'VeryLazy'     -> the User event VeryLazy (the lazy.nvim spelling)
---   'User Foo'     -> the User event Foo
---
--- 'VeryLazy' is not a Neovim event, so passing it through as one made
--- nvim_create_autocmd raise "Invalid 'event'" and abort the whole load().
---@param s string
---@return ResonanceEventSpec
local function parse_event_string(s)
  -- The common case -- a bare event name -- has no whitespace, and needs
  -- neither the trim nor the 'User X' match. This runs for every event of
  -- every spec at startup, so the two pattern matches are skipped for it.
  if not string_find(s, '%s') then
    if s == 'VeryLazy' then
      return { event = 'User', pattern = 'VeryLazy', user = true }
    end
    return { event = s }
  end
  -- Surrounding whitespace is not part of the name: 'User Foo ' used to
  -- fall through as the native event "User Foo ", which does not exist.
  s = string_match(s, '^%s*(.-)%s*$')
  if s == 'VeryLazy' then
    return { event = 'User', pattern = 'VeryLazy', user = true }
  end
  local user_pattern = string_match(s, '^User%s+(.+)$')
  if user_pattern then
    return { event = 'User', pattern = user_pattern, user = true }
  end
  return { event = s }
end

--- Normalize one descriptor: { event = ..., pattern = ... }.
---
--- A User event written as a descriptor, { event = 'User', pattern = 'X' },
--- has no `user` flag -- the flag is internal, and nobody writes it by hand.
--- Without it the descriptor was read as a native event: a list's outer
--- pattern overwrote its own, and the trigger was shown as a bare "User".
---
--- A copy is returned rather than a write, because the descriptor is the
--- user's own table.
---@param d ResonanceEventSpec
---@return ResonanceEventSpec
local function normalize_descriptor(d)
  if d.user then return d end
  if d.event == 'User' then
    return { event = 'User', pattern = d.pattern, user = true }
  end
  local parsed = parse_event_string(d.event)
  if parsed.user then return parsed end
  if parsed.event ~= d.event then
    return { event = parsed.event, pattern = d.pattern }
  end
  return d
end

local function apply_outer_pattern(out, pattern)
  if type(pattern) ~= 'string' and type(pattern) ~= 'table' then return end
  for i = 1, #out do
    -- A copy, not a write: a nested descriptor is the user's own table.
    -- Only fill in missing patterns so a nested descriptor keeps its own.
    if not out[i].user and out[i].pattern == nil then
      out[i] = { event = out[i].event, pattern = pattern }
    end
  end
end

---@class ResonanceEventSpec
---@field event string The event name.
---@field pattern? string The pattern, for a User event.
---@field user boolean True when the event is a User event with a pattern.

--- Normalize an event spec into a flat list of event descriptors.
---
--- The accepted shapes are:
---   'BufReadPost'                          -- one native event
---   { 'BufReadPost', 'BufNewFile' }        -- several native events
---   { 'User', pattern = 'VeryLazy' }       -- one User event
---   'VeryLazy' / 'User Foo'                -- User events as strings
---   { event = 'BufEnter', pattern = '*.md' } -- one descriptor
---   { 'InsertEnter', { 'User', pattern = 'X' } } -- any of these, nested
---
--- A User event carries its own pattern, so it cannot be represented as a
--- bare string in a list of event names. Keeping the pattern in a separate
--- field is what stops a User entry from being read as the pattern of the
--- event before it -- and it is why the User entries are appended to the
--- list separately instead of being mixed into it.
---
--- The result is always a list of descriptors: {event=..., pattern=...}.
---
--- The function is idempotent: a list that is already in the descriptor form
--- is returned unchanged. The spec is normalized once, in parse_config, and
--- the result is stored in config.event -- so every later reader sees the
--- normalized form and has to accept it.
---@param event string|table|nil
---@return ResonanceEventSpec[]
function M.normalize_events(event)
  local out = {}
  if event == nil then return out end

  if type(event) == 'string' then
    return { parse_event_string(event) }
  end

  if type(event) ~= 'table' then return out end

  -- One descriptor on its own: { event = 'BufEnter', pattern = '*.md' }.
  -- It has no list part, so the list handling below would turn it into {}.
  if type(event.event) == 'string' then
    return { normalize_descriptor(event) }
  end

  -- Already normalized: a list of descriptors. Every entry is a table with
  -- an `event` field. The check has to scan the whole list, because a
  -- normalized list can mix native events and User events -- and the first
  -- entry alone does not tell the two forms apart.
  local all_descriptors = #event > 0
  for i = 1, #event do
    local e = event[i]
    if type(e) ~= 'table' or type(e.event) ~= 'string' then
      all_descriptors = false
      break
    end
  end
  if all_descriptors then
    for i = 1, #event do
      out[#out + 1] = normalize_descriptor(event[i])
    end
    apply_outer_pattern(out, event.pattern)
    return out
  end

  -- A User event: { 'User', pattern = 'X' }. The pattern may also be given
  -- positionally as ev[2], which is what the native autocmd API accepts.
  if event[1] == 'User' then
    local pattern = event.pattern or event[2]
    if type(pattern) == 'string' or type(pattern) == 'table' then
      return { { event = 'User', pattern = pattern, user = true } }
    end
    -- A User event without a pattern matches every User event.
    return { { event = 'User', user = true } }
  end

  for i = 1, #event do
    local name = event[i]
    if type(name) == 'string' then
      out[#out + 1] = parse_event_string(name)
    elseif type(name) == 'table' then
      -- A nested entry -- a descriptor, { 'User', pattern = 'X' }, or a
      -- list -- goes through the same rules as a top-level one. It used to
      -- be kept only when it already had an `event` field, so a User event
      -- written inside a list was silently dropped.
      local nested = M.normalize_events(name)
      for n = 1, #nested do
        out[#out + 1] = nested[n]
      end
    end
  end

  -- A pattern on the list itself applies to the native events in it.
  -- Neovim accepts a list of patterns, so a table is kept as it is. A User
  -- event keeps its own pattern: that pattern is the event's name.
  apply_outer_pattern(out, event.pattern)

  return out
end

--- The native event names in a normalized event list, without User entries.
---@param events ResonanceEventSpec[]
---@return string[]
function M.native_event_names(events)
  local out = {}
  for i = 1, #events do
    if not events[i].user then
      out[#out + 1] = events[i].event
    end
  end
  return out
end

--- The User event patterns in a normalized event list.
---@param events ResonanceEventSpec[]
---@return string[] patterns One per User event that has a pattern.
function M.user_event_patterns(events)
  local out = {}
  for i = 1, #events do
    if events[i].user then
      out[#out + 1] = events[i].pattern
    end
  end
  return out
end

-- Parse trigger type from config (with display icons)
---@param config table
---@return string|nil
function M.parse_trigger(config)
  if config.event then
    local events = M.normalize_events(config.event)
    if #events > 0 then
      local parts = {}
      for i = 1, #events do
        local e = events[i]
        if e.user then
          -- A User event's pattern may be a list -- Neovim accepts a list of
          -- patterns on an autocmd -- so it cannot be concatenated as a
          -- string. The list is joined for display instead.
          local pat = e.pattern
          if type(pat) == 'table' then
            pat = table_concat(pat, ', ')
          end
          parts[#parts + 1] = 'User(' .. (pat or 'Unknown') .. ')'
        else
          parts[#parts + 1] = e.event
        end
      end
      return '󱐋 ' .. table_concat(parts, ', ')
    end
    return '󱐋 ' .. tostring(config.event)
  end
  if config.cmd then
    local cmds = config.cmd
    -- A string, or one command spec table ({ name = 'X', opts = ... }), is
    -- a single command. parse_config wraps it, but a spec rejected by `cond`
    -- is shown before that, and an unwrapped table has no [1].
    if type(cmds) == 'string' or (type(cmds) == 'table' and (cmds[1] == nil or cmds.opts ~= nil)) then
      cmds = { cmds }
    end
    local parts = {}
    for i = 1, #cmds do
      local c = cmds[i]
      if type(c) == 'table' then
        parts[#parts + 1] = c.name or c[1] or '?'
      else
        parts[#parts + 1] = c
      end
    end
    return '󰘳 ' .. table_concat(parts, ', ')
  end
  if config.keys then
    return '󰌌 keys'
  end
  if config.ft then
    local fts = type(config.ft) == 'string' and { config.ft } or config.ft
    return '󰈔 ' .. table_concat(fts, ', ')
  end
  return nil
end

---@param t table
---@return boolean
local function has_string_key(t)
  for k in pairs(t) do
    if type(k) ~= 'number' then return true end
  end
  return false
end

-- Parse dependencies from config
---@param config table
---@return table[]
function M.parse_dependencies(config)
  local deps = {}
  local raw_deps = config.dependencies
  if raw_deps then
    local dep_list
    if type(raw_deps) == 'table' then
      if (raw_deps[1] == nil and (raw_deps.src or raw_deps.url or raw_deps.name))
        or (type(raw_deps[1]) == 'string' and #raw_deps == 1 and has_string_key(raw_deps))
      then
        dep_list = { raw_deps }
      else
        dep_list = raw_deps
      end
    else
      dep_list = { raw_deps }
    end
    for i = 1, #dep_list do
      local dep = M.normalize_pack_spec(dep_list[i])
      local target_url = type(dep) == 'string' and dep or (dep.src or dep[1])
      local dep_name = (type(dep) == 'table' and dep.name) or M.extract_name(target_url)
      if dep_name then
        deps[#deps + 1] = { name = dep_name, raw = dep }
      end
    end
  end
  return deps
end

-- Resolve a plugin spec to name, url, and normalized pack_spec
---@param plugin string|table
---@return string|nil name, string|nil url, table|string pack_spec
function M.resolve_plugin_spec(plugin)
  local pack_spec = M.normalize_pack_spec(plugin)
  local target_url = type(pack_spec) == 'string' and pack_spec or
    (pack_spec.src or pack_spec[1])
  local name = (type(pack_spec) == 'table' and pack_spec.name) or
    M.extract_name(target_url)
  return name, target_url, pack_spec
end

-- Sort plugins: loaded first, then alphabetically by name (case-insensitive)
---@param plugins table SOA table with name[], loaded[] arrays
---@param total integer number of plugins
---@return table sorted indices
function M.sort_plugins(plugins, total)
  local indices = {}
  local lower_names = {}
  for i = 1, total do
    indices[i] = i
    lower_names[i] = string_lower(plugins.name[i])
  end

  table_sort(indices, function(a, b)
    local a_disabled = plugins.disabled and plugins.disabled[a] or false
    local b_disabled = plugins.disabled and plugins.disabled[b] or false
    if a_disabled ~= b_disabled then return not a_disabled end
    if plugins.loaded[a] ~= plugins.loaded[b] then return plugins.loaded[a] end
    return lower_names[a] < lower_names[b]
  end)

  return indices
end

-- Apply sorted indices to plugin SOA table
---@param plugins table SOA table
---@param indices table sorted indices
---@param total integer
---@param fields table list of field names to sort
---@return table new sorted plugins table
function M.apply_sort(plugins, indices, total, fields)
  local sorted = {}
  for i = 1, #fields do
    local field = fields[i]
    sorted[field] = {}
    for j = 1, total do
      sorted[field][j] = plugins[field][indices[j]]
    end
  end
  return sorted
end

-- Track active vim.pack calls (pack.add and pack.get): the first vim.pack call
-- runs lock_sync() which clones missing lockfile plugins and pumps the event
-- loop. Holding VeryLazy and re-entrant loads until the call returns prevents
-- loading or building a plugin while git clone --no-checkout is still in flight.
local pack_ops_running = 0
local after_pack_ops = {}

local function drain_after_pack_ops()
  if pack_ops_running > 0 or #after_pack_ops == 0 then return end
  local list = {}
  for i = 1, #after_pack_ops do
    list[i] = after_pack_ops[i]
    after_pack_ops[i] = nil
  end
  for i = 1, #list do
    local ok, err = pcall(list[i])
    if not ok then
      M.notify('Callback after pack operation failed: ' .. tostring(err), vim.log.levels.ERROR)
    end
  end
end

---@return boolean
function M.is_pack_busy()
  return pack_ops_running > 0
end

---@param fn function
function M.after_pack_ops(fn)
  if pack_ops_running == 0 then
    fn()
    return
  end
  after_pack_ops[#after_pack_ops + 1] = fn
end

---@param fn function
---@return boolean ok, any result
function M.with_pack_op(fn, ...)
  pack_ops_running = pack_ops_running + 1
  local ok, res = pcall(fn, ...)
  pack_ops_running = pack_ops_running - 1
  if pack_ops_running == 0 and #after_pack_ops > 0 then
    vim.schedule(drain_after_pack_ops)
  end
  return ok, res
end

function M._reset_pack_ops()
  pack_ops_running = 0
  for i = #after_pack_ops, 1, -1 do after_pack_ops[i] = nil end
end

return M
