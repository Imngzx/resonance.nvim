local M = {}
local utils = require('resonance.utils')

local api = vim.api
local create_autocmd = api.nvim_create_autocmd
local create_augroup = api.nvim_create_augroup
local del_augroup_by_id = api.nvim_del_augroup_by_id
local create_user_command = api.nvim_create_user_command
local del_user_command = api.nvim_del_user_command
local nvim_cmd = api.nvim_cmd
local nvim_eval = api.nvim_eval
local set_keymap = vim.keymap.set
local del_keymap = vim.keymap.del
local replace_termcodes = api.nvim_replace_termcodes
local feedkeys = api.nvim_feedkeys
local get_keymap = api.nvim_get_keymap
local buf_get_keymap = api.nvim_buf_get_keymap

local type = type
local pcall = pcall
local tostring = tostring
local gsub = string.gsub
local table_concat = table.concat

local vim_log_levels = vim.log.levels

-- What a command stub and a keymap stub hand to load_now in place of an
-- autocmd event. It tells the loader that the user asked for the plugin
-- and is waiting for it, which decides whether the load waits for a build.
-- It has no `buf` and no `event`, so nothing is recorded or replayed for it.
M.USER_ACTION = { user_action = true }
local USER_ACTION = M.USER_ACTION

-- Every trigger is registered in its own augroup. The replay selects
-- autocmds group by group, so an ungrouped trigger cannot be excluded from
-- a replay and cannot be replayed individually. Grouping makes the
-- exclusion set meaningful and keeps the triggers addressable.
--
-- The group name is derived from the plugin name so it stays stable across
-- registrations and unique per plugin.
local function trigger_group(name)
  return create_augroup(M.trigger_group_name(name), { clear = false })
end

-- The augroup name for a plugin. The loader needs the name as well as the
-- group handle: the replay addresses trigger groups by name, and the fired
-- state is tracked per group.
function M.trigger_group_name(name)
  local safe = gsub(tostring(name or 'plugin'), '[^%w_.-]', '_')
  return 'Resonance_' .. safe
end

M.trigger_group = trigger_group

-- The key a native event's pattern is grouped by. The pattern may be nil,
-- a string, or a list of strings: nil is not a valid table key, and two
-- equal lists are two different keys, so the key is built from the value.
---@param pattern string|string[]|nil
---@return string
local function pattern_key(pattern)
  if pattern == nil then return '' end
  if type(pattern) == 'table' then return 't:' .. table_concat(pattern, '\0') end
  return 's:' .. tostring(pattern)
end

-- Create one trigger autocmd, reporting a bad event name instead of raising.
--
-- nvim_create_autocmd raises on an unknown event, and the raise used to
-- abort the whole load() -- every spec after the typo in a list was never
-- registered. Neovim rejects a list of events as a whole, so when the list
-- fails the events are retried one at a time: the valid ones still register,
-- and the error names the event that is actually wrong.
--
-- A module-level function rather than a closure per spec: register_event
-- runs for every spec at startup.
---@param event_names string|string[]
---@param pattern string|string[]|nil
---@param load_now function
---@param group integer|nil
---@param plugin string
local function create_trigger(event_names, pattern, load_now, group, plugin)
  local opts = { once = true, callback = load_now }
  if group then opts.group = group end
  if pattern ~= nil then opts.pattern = pattern end
  local ok, err = pcall(create_autocmd, event_names, opts)
  if ok then return end
  if type(event_names) == 'table' and #event_names > 1 then
    for i = 1, #event_names do
      create_trigger(event_names[i], pattern, load_now, group, plugin)
    end
    return
  end
  local bad = type(event_names) == 'table' and event_names[1] or event_names
  utils.notify("Invalid event '" .. tostring(bad) .. "' for " .. plugin .. ': ' .. tostring(err),
    vim_log_levels.ERROR)
end

---@param config table
---@param load_now function
---@param group integer|nil augroup for the trigger autocmds
---@param name? string the plugin, for error messages
---@return boolean registered whether any event autocmd was created
local function register_event_autocmds(config, load_now, group, name)
  if not config.event then return false end

  local events = utils.normalize_events(config.event)
  if #events == 0 then return false end

  local plugin = name or 'plugin'

  -- Native events share one autocmd per pattern. A pattern belongs to the
  -- event it was written on: { 'InsertEnter', { event = 'BufEnter',
  -- pattern = '*.md' } } used to scope InsertEnter to markdown as well.
  --
  -- Most specs have no pattern at all, so the names are collected first and
  -- the grouping is only done when some native event carries one.
  local native = {}
  local any_pattern = false
  for i = 1, #events do
    local e = events[i]
    if not e.user then
      native[#native + 1] = e.event
      if e.pattern ~= nil then any_pattern = true end
    end
  end

  if not any_pattern then
    if #native > 0 then create_trigger(native, nil, load_now, group, plugin) end
  else
    -- The groups keep the order the events were written in.
    local native_groups = {}
    local group_by_key = {}
    for i = 1, #events do
      local e = events[i]
      if not e.user then
        local key = pattern_key(e.pattern)
        local g = group_by_key[key]
        if not g then
          g = { pattern = e.pattern, names = {} }
          group_by_key[key] = g
          native_groups[#native_groups + 1] = g
        end
        g.names[#g.names + 1] = e.event
      end
    end
    for i = 1, #native_groups do
      local g = native_groups[i]
      create_trigger(g.names, g.pattern, load_now, group, plugin)
    end
  end

  -- A User event carries its own pattern, so it needs its own autocmd.
  for i = 1, #events do
    local e = events[i]
    if e.user then
      create_trigger('User', e.pattern, load_now, group, plugin)
    end
  end

  return true
end

-- Register event trigger autocmds
---@param config table
---@param load_now function
---@param group integer|nil augroup for the trigger autocmds
---@param name? string the plugin, for error messages
---@return function[] teardown callbacks that remove the registered triggers
function M.register_event(config, load_now, group, name)
  local teardown = {}
  if not register_event_autocmds(config, load_now, group, name) then return teardown end

  -- The whole trigger group goes away once the plugin is loaded: the
  -- sibling triggers of the same plugin are stubs that have done their
  -- job, and leaving them in place means they keep firing.
  if group then
    teardown[#teardown + 1] = function()
      pcall(del_augroup_by_id, group)
    end
  end

  return teardown
end

-- Register command trigger user commands
---@param config table
---@param load_now function
---@param before_setup? function[] list the removal callback is added to, for
---   stubs that must go before the plugin's setup runs
---@param restore_before_setup? function[] list the restore callback is added to,
---   so stubs removed before :packadd can be put back if :packadd fails
---@param name? string the plugin, for error messages
---@return function[] teardown callbacks that remove the registered commands
function M.register_cmd(config, load_now, before_setup, restore_before_setup, name)
  local teardown = {}
  if not config.cmd then return teardown end

  local cmds = type(config.cmd) == 'string' and { config.cmd } or config.cmd
  for c = 1, #cmds do
    local cmd = cmds[c]
    -- A command spec can supply its own nargs/range/bang/complete. The
    -- defaults are permissive, but a command that expects exactly one
    -- argument would reject a valid invocation under a wildcard nargs.
    local cmd_opts = { nargs = '*', bang = true, range = true, complete = 'file' }
    local user_opts = nil
    if type(cmd) == 'table' then
      user_opts = cmd.opts or {}
      cmd_opts = vim.tbl_extend('force', cmd_opts, user_opts)
      cmd = cmd.name or cmd[1]
    end

    -- Neovim rejects a completion on a command that takes no arguments:
    -- "'complete' used without 'nargs'". The default completion is only
    -- there for the commands that do take arguments, so it is dropped
    -- when nargs says the command takes none. A completion the user
    -- asked for explicitly is left alone -- if it is invalid, Neovim
    -- reports it.
    --
    -- The nargs value may be the number 0 or the string '0'. Neovim only
    -- accepts the number -- the string form is rejected with "Invalid
    -- 'nargs': '0'" -- so the string is normalized before it is used.
    if type(cmd_opts.nargs) == 'string' and cmd_opts.nargs:match('^%d+$') then
      cmd_opts.nargs = tonumber(cmd_opts.nargs)
    end
    if cmd_opts.nargs == 0 and user_opts and user_opts.complete == nil then
      cmd_opts.complete = nil
    end
    -- Neovim rejects specifying both 'range' and 'count'. Drop the default
    -- range when the user supplied 'count' without an explicit 'range'.
    if user_opts and user_opts.count ~= nil and user_opts.range == nil then
      cmd_opts.range = nil
    end

    if cmd then
      local function stub(args)
        del_user_command(cmd)

        -- A failed load (an install error) leaves nothing to run. The stub
        -- is put back so the command can be tried again: deleting it for
        -- good meant the command was gone until Neovim was restarted.
        if load_now(USER_ACTION) == false then
          create_user_command(cmd, stub, cmd_opts)
          return
        end

        -- The load worked but the command is not there: the plugin's setup
        -- is waiting for its build, or the plugin does not define it.
        -- Running it would only raise "E492: Not an editor command".
        if vim.fn.exists(':' .. cmd) ~= 2 then
          utils.notify(':' .. cmd .. ' is not defined after loading the plugin. ' ..
            'If the plugin is still building, run it again once the build finishes.',
            vim_log_levels.WARN)
          return
        end

        -- smods is the structured form of the modifiers (:vertical, :tab,
        -- ...), which is what nvim_cmd takes. Re-parsing them from text used
        -- to name the command, and raised E492 when it did not exist.
        --
        -- The stub takes any number of arguments, so its fargs are split on
        -- whitespace. The real command may take one argument (nargs 1 or
        -- ?), and then the whole text is that argument: `:Git commit -m x`
        -- sent as three arguments raised "Wrong number of arguments".
        local run_args = args.fargs
        if args.args ~= '' then
          local real = api.nvim_get_commands({})[cmd] or api.nvim_buf_get_commands(0, {})[cmd]
          local real_nargs = real and real.nargs
          if real_nargs == '1' or real_nargs == '?' then
            run_args = { args.args }
          end
        end
        local run_opts = { cmd = cmd, args = run_args, bang = args.bang, mods = args.smods }
        if args.range == 1 then
          run_opts.range = { args.line1 }
        elseif args.range == 2 then
          run_opts.range = { args.line1, args.line2 }
        elseif args.count and args.count >= 0 then
          run_opts.count = args.count
        end
        local ok, err = pcall(nvim_cmd, run_opts)
        if not ok then
          utils.notify('Execution failed: ' .. tostring(err), vim_log_levels.ERROR)
        end
      end
      local ok, err = pcall(create_user_command, cmd, stub, cmd_opts)
      if ok then
        -- The stub owns the command name, so it has to go before the
        -- plugin's setup runs -- otherwise the plugin's own
        -- nvim_create_user_command() for that name fails.
        local remove = function()
          pcall(del_user_command, cmd)
        end
        local restore = function()
          if vim.fn.exists(':' .. cmd) ~= 2 then
            pcall(create_user_command, cmd, stub, cmd_opts)
          end
        end
        if before_setup then
          before_setup[#before_setup + 1] = remove
          if restore_before_setup then
            restore_before_setup[#restore_before_setup + 1] = restore
          end
        else
          teardown[#teardown + 1] = remove
        end
      else
        utils.notify("Invalid command '" .. tostring(cmd) .. "' for " .. (name or 'plugin') ..
          ': ' .. tostring(err), vim_log_levels.ERROR)
      end
    end
  end
  return teardown
end

-- Register keymap trigger keymaps
---@param config table
---@param load_now function
---@param name? string the plugin, for error messages
---@return function[] teardown callbacks that remove the registered keymaps
function M.register_keys(config, load_now, name)
  local teardown = {}
  if not config.keys then return teardown end

  local keys = config.keys
  if type(keys) == 'function' then
    -- A keys function that raises is reported like any other bad entry: the
    -- raise must not take the rest of the list with it (see below).
    local ok, result = pcall(keys)
    if not ok or type(result) ~= 'table' then
      utils.notify('Invalid keys function for ' .. (name or 'plugin') .. ': ' ..
        (ok and 'it returned ' .. type(result) .. ', expected a list' or tostring(result)),
        vim_log_levels.ERROR)
      return teardown
    end
    keys = result
  end
  for k = 1, #keys do
    local key_cfg = keys[k]
    -- The shorthand of a static list is expanded when the spec is parsed. A
    -- list returned by a function arrives here as written.
    if type(key_cfg) == 'string' then key_cfg = { 'n', key_cfg } end
    local is_table = type(key_cfg) == 'table'
    local mode = is_table and (key_cfg[1] or key_cfg.mode) or 'n'
    local lhs = is_table and (key_cfg[2] or key_cfg.lhs)
    local rhs = is_table and (key_cfg[3] or key_cfg.rhs)
    local opts = is_table and (key_cfg[4] or key_cfg.opts) or {}

    if not is_table then
      utils.notify('Invalid keys entry ' .. vim.inspect(key_cfg) .. ' for ' .. (name or 'plugin') ..
        ' (expected a string or { mode, lhs, rhs, opts })', vim_log_levels.ERROR)
    elseif lhs then
      -- Preserve original opts for restoration (including buffer-local info)
      local restore_opts = vim.tbl_extend('keep', {}, opts)
      -- opts.buffer (deprecated in Nvim 0.12 in favor of opts.buf) is still
      -- accepted from user specs, and normalized to opts.buf before calling
      -- vim.keymap.set so Resonance itself never passes the deprecated key.
      --
      -- A buffer of false means the mapping is global, so it is not a
      -- buffer-local mapping at all. Treating it as one would make the
      -- lookup below ask for the keymap of a buffer that does not exist.
      local target_buf = opts.buf
      if target_buf == nil then target_buf = opts.buffer end
      if opts.buffer ~= nil then
        opts = vim.tbl_extend('force', {}, opts, { buf = target_buf })
        opts.buffer = nil
        restore_opts.buf = target_buf
        restore_opts.buffer = nil
      end
      if target_buf == true or target_buf == 0 then
        -- A buffer of 0 or true means the current buffer. It has to be
        -- resolved to an id here: the mapping is set against the buffer
        -- that is current now, so the teardown has to delete from that
        -- same buffer and not from whatever is current later.
        target_buf = api.nvim_get_current_buf()
        -- The resolved id has to go back into the options, so the keymap is
        -- set and deleted against the same buffer.
        opts = vim.tbl_extend('force', {}, opts, { buf = target_buf })
        restore_opts = vim.tbl_extend('force', {}, restore_opts, { buf = target_buf })
      end
      local is_buffer = type(target_buf) == 'number'
      local is_expr = opts.expr == true
      if is_expr then
        -- An <expr> stub runs under Neovim's textlock, where loading a plugin
        -- (:packadd, setup(), buffer/window changes) fails with E523/E565.
        -- Strip expr (and replace_keycodes, which Neovim rejects without expr)
        -- from the loading stub while keeping restore_opts intact so the real
        -- mapping is restored as an <expr> mapping after load.
        opts = vim.tbl_extend('force', {}, opts)
        opts.expr = nil
        opts.replace_keycodes = nil
      end

      -- Put the real mapping back in place, and drop the loading stub.
      --
      -- The keymap is not a stub to discard once the plugin has loaded: it
      -- is the binding the user asked for. Only the part of it that loaded
      -- the plugin was temporary. So the stub is replaced by the real
      -- mapping, whether the keymap itself fired or some other trigger
      -- loaded the plugin first.
      --
      -- The delete has to be conditional. A key shorthand without an rhs
      -- means "the plugin defines this mapping itself", so by the time the
      -- teardown runs the plugin has already installed its own mapping and
      -- an unconditional delete would take the user's shortcut with it.
      -- The stub is only removed while it is still the stub: the installed
      -- mapping is looked up and its callback compared against the stub.
      local stub_callback

      -- The modes the mapping was installed for. A mode list is expanded
      -- here because the lookup below has to walk the modes one by one.
      local modes = type(mode) == 'table' and mode or { mode }

      -- True while the installed mapping for a single mode is still the
      -- loading stub.
      --
      -- The callback is the identity of the stub, so the comparison does
      -- not depend on how the lhs is spelled. That matters: the keymap
      -- API reports an lhs in its own notation, so '<C-x>' comes back as
      -- '<C-X>' and '<Space>' as a plain space. Comparing the callback
      -- sidesteps the notation entirely.
      local function stub_in_mode(m_mode)
        local maps = is_buffer and buf_get_keymap(target_buf, m_mode) or get_keymap(m_mode)
        for m = 1, #maps do
          if maps[m].callback == stub_callback then return true end
        end
        return false
      end

      local function restore_keymap()
        if not stub_callback then return end
        -- A buffer-local stub goes with its buffer: once the buffer is wiped
        -- there is nothing left to remove.
        if is_buffer and not api.nvim_buf_is_valid(target_buf) then return end

        local del_opts = is_buffer and { buf = target_buf } or {}
        for i = 1, #modes do
          local m_mode = modes[i]
          -- Only the stub may be deleted. If the plugin already took the
          -- mapping over in this mode, it owns it now and has to be left alone.
          if stub_in_mode(m_mode) then
            pcall(del_keymap, m_mode, lhs, del_opts)
            if rhs and config.restore_keys ~= false then
              set_keymap(m_mode, lhs, rhs, restore_opts)
            end
          end
        end
      end

      stub_callback = function()
        pcall(del_keymap, mode, lhs, is_buffer and { buf = target_buf } or {})

        -- A failed load (an install or packadd error) leaves nothing to run.
        -- Put the loading stub back so the keymap can be retried later
        -- instead of executing rhs or permanently bypassing the loader.
        if load_now(USER_ACTION) == false then
          if not is_buffer or api.nvim_buf_is_valid(target_buf) then
            pcall(set_keymap, mode, lhs, stub_callback, opts)
          end
          return
        end

        if rhs then
          local feed_mode = (opts.remap == true or opts.noremap == false) and 'm' or 'n'
          local rhs_ok, rhs_err
          if is_expr then
            local evaluated
            if type(rhs) == 'function' then
              rhs_ok, evaluated = pcall(rhs)
              if not rhs_ok then
                rhs_err = evaluated
                evaluated = nil
              end
            elseif type(rhs) == 'string' then
              local eval_ok, res = pcall(nvim_eval, rhs)
              if eval_ok then
                evaluated = res
              else
                utils.notify('Keymap expression failed: ' .. tostring(res), vim_log_levels.ERROR)
              end
            end
            if type(evaluated) == 'string' or type(evaluated) == 'number' then
              local expr_str = tostring(evaluated)
              if expr_str ~= '' then
                local term_key = restore_opts.replace_keycodes ~= false
                  and replace_termcodes(expr_str, true, false, true)
                  or expr_str
                feedkeys(term_key, feed_mode, false)
              end
            end
          elseif type(rhs) == 'function' then
            rhs_ok, rhs_err = pcall(rhs)
          elseif type(rhs) == 'string' then
            local term_key = replace_termcodes(rhs, true, false, true)
            -- The keys must be remapped only when the mapping was set up
            -- for remapping. vim.keymap.set defaults to noremap, and
            -- { remap = true } is its inverse, so the feed mode follows
            -- the same rule: 'n' for noremap, 'm' for remap.
            feedkeys(term_key, feed_mode, false)
          end
          if config.restore_keys ~= false and (not is_buffer or api.nvim_buf_is_valid(target_buf)) then
            set_keymap(mode, lhs, rhs, restore_opts)
          end
          if rhs_ok == false then
            error(rhs_err, 0)
          end
        else
          local term_key = replace_termcodes(lhs, true, false, true)
          feedkeys(term_key, 'i', false)
        end
      end

      -- vim.keymap.set raises on a bad mode or option, and the raise used
      -- to leave load() half-way: the rest of this spec's triggers and every
      -- spec after it in the list were never registered. The usual cause is
      -- an entry in lazy.nvim's order, { lhs, rhs }, whose lhs is then read
      -- as the mode. A bad event name is reported the same way.
      local ok, err = pcall(set_keymap, mode, lhs, stub_callback, opts)
      if ok then
        teardown[#teardown + 1] = restore_keymap
      else
        utils.notify('Invalid keys entry ' .. vim.inspect(key_cfg, { newline = ' ', indent = '' }) ..
          ' for ' .. (name or 'plugin') .. ' (expected { mode, lhs, rhs, opts }): ' .. tostring(err),
          vim_log_levels.ERROR)
      end
    end
  end
  return teardown
end

---@param config table
---@param load_now function
---@param group integer|nil augroup for the trigger autocmds
---@return boolean registered whether a FileType autocmd was created
local function register_ft_autocmds(config, load_now, group)
  if not config.ft then return false end

  local fts = type(config.ft) == 'string' and { config.ft } or config.ft
  local opts = { pattern = fts, once = true, callback = load_now }
  if group then opts.group = group end
  create_autocmd('FileType', opts)
  return true
end

-- Register filetype trigger autocmds
---@param config table
---@param load_now function
---@param group integer|nil augroup for the trigger autocmds
---@return function[] teardown callbacks that remove the registered autocmds
function M.register_ft(config, load_now, group)
  local teardown = {}
  if not register_ft_autocmds(config, load_now, group) then return teardown end

  if group then
    teardown[#teardown + 1] = function()
      pcall(del_augroup_by_id, group)
    end
  end
  return teardown
end

-- Register all triggers
---@param config table
---@param load_now function
---@param group integer|nil augroup for the trigger autocmds
---@param name? string the plugin, for error messages
---@return function[] before_setup teardown callbacks that must run before the
---   plugin's setup, because they hold a name the plugin wants to define
---@return function[] teardown callbacks that remove every registered trigger
---@return function[] restore_before_setup callbacks that put before_setup stubs
---   back if :packadd fails
function M.register_all(config, load_now, group, name)
  local before_setup = {}
  local restore_before_setup = {}
  local teardown = {}

  local function collect(list)
    for i = 1, #list do
      teardown[#teardown + 1] = list[i]
    end
  end

  -- The command stubs have to go before the plugin's setup runs. A stub is
  -- a real user command, so it owns the name: the plugin's own
  -- nvim_create_user_command() for that name would fail, and the command
  -- would be gone once the stub was torn down.
  collect(M.register_cmd(config, load_now, before_setup, restore_before_setup, name))

  register_event_autocmds(config, load_now, group, name)
  collect(M.register_keys(config, load_now, name))
  register_ft_autocmds(config, load_now, group)

  -- Delete the shared trigger augroup once when the plugin loads, covering
  -- both event and ft triggers without duplicate teardown callbacks.
  if group then
    teardown[#teardown + 1] = function()
      pcall(del_augroup_by_id, group)
    end
  end

  return before_setup, teardown, restore_before_setup
end

return M
