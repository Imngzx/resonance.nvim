local M = {}
local utils = require('resonance.utils')
local registry = require('resonance.registry')
local spec = require('resonance.loader.spec')
local triggers = require('resonance.loader.triggers')
local build = require('resonance.loader.build')
local replay = require('resonance.loader.replay')

local api = vim.api
local hrtime = vim.uv.hrtime
local table_concat = table.concat
local vim_log_levels = vim.log.levels
local pcall = pcall
local schedule = vim.schedule
local type = type
local pairs = pairs

local mark_group_fired = replay.mark_group_fired

-- Internal plugin state (keyed by plugin name, not config table, to avoid memory leaks)
local plugin_state = {}

-- Force-load functions keyed by plugin name
local force_load_fns = {}

-- Shared pure-data state lives in registry so the scanner can read it without
-- requiring the loader and pulling the control plane into the read-only UI.
local disabled_plugins = registry.disabled_plugins
local plugin_triggers = registry.plugin_triggers
local specs = registry.specs
local spec_urls = registry.spec_urls

local function get_pack()
  return require('resonance.loader.pack')
end

local function get_setup()
  return require('resonance.loader.setup')
end

-- Read by the panel, never on the startup path, so require on first use.
local function get_dag()
  return require('resonance.loader.dag')
end

-- Drop setup closures from the retained copy so captured user state can be GC'd;
-- the rest stays readable for get_dag_data, get_replay_info, and build hooks.
local function retained_spec(config)
  local copy = {}
  for k, v in pairs(config) do
    if k ~= 'setup' and k ~= 'config' then
      copy[k] = v
    end
  end
  return copy
end

M.has_fired = replay.has_fired
M.replay_for_buffer = replay.replay_for_buffer

M.build_hooks = build.build_hooks
M.plugin_triggers = plugin_triggers
M.specs = specs
M.spec_urls = spec_urls
M.disabled_plugins = disabled_plugins
M.force_load_fns = force_load_fns

--- Whether a vim.pack install or lockfile sync is running.
---@return boolean
function M.installing()
  return utils.is_pack_busy()
end

--- Run fn once no vim.pack operation is running (now if none, else scheduled after).
---@param fn function
function M.after_installs(fn)
  utils.after_pack_ops(fn)
end

--- Public API: resolve a plugin's directory on disk.
---@param name string
---@return string|nil
function M.get_plugin_dir(name)
  return get_pack().get_plugin_dir(name)
end

-- Autocmds are installed on first use (setup() or load()), never at require time,
-- so merely requiring the loader does not register PackChanged or tracker handlers.
local autocmds_installed = false
local function ensure_autocmds()
  if autocmds_installed then return end
  autocmds_installed = true

  build.setup_packchanged_autocmd(M.get_plugin_dir)

  -- Drop cached plugin dirs when a plugin is installed or removed mid-session.
  api.nvim_create_autocmd('PackChanged', {
    group = api.nvim_create_augroup('ResonancePluginDirCache', { clear = true }),
    callback = function()
      registry.invalidate_plugin_dirs()
    end,
  })
end

-- Reset all internal state (for testing)
function M._reset()
  for k in pairs(plugin_state) do plugin_state[k] = nil end
  for k in pairs(force_load_fns) do force_load_fns[k] = nil end
  for k in pairs(disabled_plugins) do disabled_plugins[k] = nil end
  for k in pairs(M.specs) do M.specs[k] = nil end
  for k in pairs(M.plugin_triggers) do M.plugin_triggers[k] = nil end
  for k in pairs(M.spec_urls) do M.spec_urls[k] = nil end
  for k in pairs(registry.load_times) do registry.load_times[k] = nil end
  replay._reset()
  utils._reset_pack_ops()
  local pack = package.loaded['resonance.loader.pack']
  if pack then pack._reset() end
  local setup_mod = package.loaded['resonance.loader.setup']
  if setup_mod then setup_mod._reset() end
  registry.invalidate_plugin_dirs()
  -- Keep autocmds_installed true so _reset() does not install duplicate handlers.
end

-- Install the control plane before the first read event fires (called by resonance.setup).
function M.setup()
  ensure_autocmds()
  replay.ensure_tracker()
end

-- Export module table for testing state
M._internal = {
  plugin_state = plugin_state,
  force_load_fns = force_load_fns,
  disabled_plugins = disabled_plugins,
  fired_events = replay.fired_events,
  fired_groups = replay.fired_groups,
}

-- Record specs disabled by `cond` so the panel still lists them with their trigger.
local function record_disabled(rejected_config)
  local rejected_plugins = rejected_config.plugin
  if type(rejected_plugins) == 'string' then
    rejected_plugins = { rejected_plugins }
  elseif type(rejected_plugins) == 'table' and rejected_plugins[1] == nil
    and (rejected_plugins.src or rejected_plugins.url or rejected_plugins.name)
  then
    rejected_plugins = { rejected_plugins }
  end
  local disabled_trigger = utils.parse_trigger(rejected_config) or 'none'
  local disabled_names, disabled_specs = spec.extract_names(rejected_plugins or {})
  for i = 1, #disabled_names do
    local name = disabled_names[i]
    local disabled_spec = disabled_specs[i]
    local disabled_url = type(disabled_spec) == 'string' and disabled_spec or
      (disabled_spec and (disabled_spec.src or disabled_spec.url or disabled_spec[1]))
    disabled_plugins[name] = {
      trigger = disabled_trigger,
      reason = 'cond',
      url = disabled_url,
      dependencies = rejected_config.dependencies,
    }
  end
end

local function register_members(config, parsed_names, pack_plugins, trig_str)
  for i = 1, #parsed_names do
    local name = parsed_names[i]
    disabled_plugins[name] = nil
    if trig_str then M.plugin_triggers[name] = trig_str end
    M.specs[name] = retained_spec(config)
    local target_url = type(pack_plugins[i]) == 'string' and pack_plugins[i] or
      (pack_plugins[i].src or pack_plugins[i][1])
    if target_url then
      M.spec_urls[target_url] = name
    end
  end
end

local function register_builds(config, plugins, parsed_names)
  for p = 1, #plugins do
    local plugin = plugins[p]
    local build_cmd = (type(plugin) == 'table' and plugin.build) or config.build
    local name = parsed_names[p]

    if name and build_cmd then
      M.build_hooks[name] = build_cmd
      -- Defer the startup build check off the synchronous load() path so
      -- loader/pack.lua (and vim.pack.get) stay out of cold startup; eager
      -- loads also trigger check_and_build via setup.start_builds() before setup().
      schedule(function()
        utils.after_pack_ops(function()
          if M.build_hooks[name] ~= build_cmd then return end
          local status = require('resonance.builds').status(name)
          if status and status.state == 'failed' then return end
          build.check_and_build(name, get_pack().get_plugin_dir(name), build_cmd)
        end)
      end)
    end
  end
end

local function leave_path(visiting_path, path_order, name)
  visiting_path[name] = nil
  if path_order[#path_order] == name then
    path_order[#path_order] = nil
  end
end

local function run_teardown(list)
  for i = 1, #list do
    pcall(list[i])
    list[i] = nil
  end
end

local function clear_list(list)
  for i = 1, #list do
    list[i] = nil
  end
end

-- Load a spec's dependencies: spec-backed deps go through their own loader;
-- raw deps are installed and :packadd'ed directly.
---@return string|nil err why a dependency failed; nil when all loaded
---@return string[] pending_deps dependency names whose setup() is still deferred
local function load_dependencies(parsed_deps, visiting_path)
  local pending_deps = {}
  local setup_mod = package.loaded['resonance.loader.setup']
  local pack
  for i = 1, #parsed_deps do
    local dep = parsed_deps[i]
    local dep_url = type(dep.raw) == 'string' and dep.raw or
      (dep.raw.src or dep.raw[1] or dep.raw.url)
    local spec_name = M.specs[dep.name] and dep.name or
      (dep_url and M.spec_urls[dep_url])
    if spec_name and M.specs[spec_name] then
      local fn = force_load_fns[spec_name]
      -- Abort the parent on dependency failure so parent setup() does not run broken.
      if fn and fn(nil, visiting_path) == false then
        return 'Dependency failed to load: ' .. dep.name, pending_deps
      end
      -- Re-check package.loaded because fn() above may have loaded setup.lua.
      setup_mod = setup_mod or package.loaded['resonance.loader.setup']
      if setup_mod and setup_mod.is_pending(spec_name) then
        pending_deps[#pending_deps + 1] = spec_name
      end
    else
      local dep_state = plugin_state[dep.name]
      if not (dep_state and dep_state.loaded) then
        pack = pack or get_pack()
        local dep_ok, dep_err = pack.pack_install({ dep.raw })
        if not dep_ok then
          return 'Dependency install failed for ' .. dep.name .. ': ' .. dep_err, pending_deps
        end
        if not pack.is_installed(dep.name) then
          return 'Dependency install failed for ' .. dep.name ..
            ': plugin directory not found', pending_deps
        end
        local packadd_ok, packadd_err = pack.packadd_plugin(dep.name)
        if not packadd_ok then
          return 'Dependency packadd failed for ' .. dep.name .. ': ' .. packadd_err, pending_deps
        end
        plugin_state[dep.name] = { loaded = true }
      end
    end
  end
  return nil, pending_deps
end

-- Whether VimEnter has happened (method so tests can stub it before VimEnter).
function M._startup_over()
  return vim.v.vim_did_enter == 1
end

-- True when the spec waits solely on a startup event that has already fired.
---@param config table the parsed spec
---@return boolean
local function startup_trigger_passed(config)
  local entered = M._startup_over()
  local verylazy_fired = registry.verylazy_fired
  if not entered and not verylazy_fired then return false end
  local events = utils.normalize_events(config.event)
  for i = 1, #events do
    local e = events[i]
    if e.user then
      if verylazy_fired and e.pattern == 'VeryLazy' then return true end
    elseif entered and e.event == 'VimEnter' then
      return true
    end
  end
  return false
end

---@param config table
function M.load(config)
  ensure_autocmds()
  replay.ensure_tracker()

  if spec.is_plugin_list(config) then
    for i = 1, #config do
      if type(config[i]) == 'table' then
        M.load(config[i])
      end
    end
    return
  end

  local parsed_config, parse_reason, rejected_config = spec.parse_config(config)
  if not parsed_config then
    if parse_reason == 'disabled' and rejected_config then
      record_disabled(rejected_config)
    end
    return
  end
  config = parsed_config

  local plugins = config.plugin
  local parsed_deps = utils.parse_dependencies(config)
  local trig_str = utils.parse_trigger(config)
  local parsed_names, pack_plugins, valid_plugins = spec.extract_names(plugins)
  plugins = valid_plugins
  config.plugin = valid_plugins

  -- Skip specs with no plugin name so triggers never fire against nil keys/state.
  if #parsed_names == 0 then
    utils.notify('Spec has no plugin (src, url or a URL as [1]), skipped: ' ..
      (utils.parse_trigger(config) or 'no trigger'), vim_log_levels.ERROR)
    return
  end

  register_members(config, parsed_names, pack_plugins, trig_str)
  register_builds(config, plugins, parsed_names)

  local setup_ctx = {
    setup = config.setup,
    plugins = plugins,
    parsed_names = parsed_names,
    deferred = nil,
  }
  config.setup = nil
  config.config = nil

  local current_name = parsed_names[1]
  local trigger_group_name = triggers.trigger_group_name(current_name)

  -- Teardown/restore lists filled by register_all below: command stubs must be
  -- deleted before :packadd (they own the command name) and restored if it fails.
  local trigger_teardown = {}
  local trigger_teardown_before_setup = {}
  local trigger_restore_before_setup = {}

  --- Load this spec's plugins now; returns false on install error or dependency cycle.
  ---@return boolean ok
  local function load_now(ev, visiting_path)
    -- If vim.pack (e.g. lock_sync inside pack.get or another pack.add) is
    -- pumping the event loop mid-clone, defer automatic loads until it
    -- finishes so we never :packadd or setup() a half-cloned directory.
    if utils.is_pack_busy() and ev ~= triggers.USER_ACTION and not visiting_path then
      utils.after_pack_ops(function() load_now(ev) end)
      return true
    end

    if ev and type(ev) == 'table' and ev.buf and api.nvim_buf_is_valid(ev.buf) then
      mark_group_fired(trigger_group_name, ev.buf, ev.event)
    end

    -- Track each member independently while sharing one group load callback.
    local state = plugin_state[current_name]
    if not state then
      state = { loaded = false }
      plugin_state[current_name] = state
    end
    local member_loaded = {}
    local all_loaded = true
    for i = 1, #parsed_names do
      local member_state = plugin_state[parsed_names[i]]
      local loaded = member_state and member_state.loaded or false
      member_loaded[i] = loaded
      if not loaded then all_loaded = false end
    end

    if not visiting_path then visiting_path = {} end
    -- Propagate user-action wait behavior down to dependencies.
    if ev == triggers.USER_ACTION then visiting_path._user_action = true end
    local user_initiated = visiting_path._user_action == true

    local path_order = visiting_path._order
    if not path_order then
      path_order = {}
      visiting_path._order = path_order
    end

    -- Cycle check runs before all_loaded so A->B->A is caught even if A already loaded.
    if visiting_path[current_name] then
      local msg = table_concat(path_order, ' -> ') .. ' -> ' .. current_name
      utils.notify('Circular dependency detected: ' .. msg .. ' (aborting)', vim_log_levels.ERROR)
      return false
    end

    if all_loaded then return true end
    if state.loading then return false end
    state.loading = true

    -- Snapshot trigger event groups before loading dependencies or plugins.
    local snap
    if ev and type(ev) == 'table' and ev.event and not state.replay_done then
      snap = replay.snapshot(ev.event)
    end

    -- Leave failed specs unloaded so triggers can be retried later.
    local function fail_install(message)
      state.loading = false
      leave_path(visiting_path, path_order, current_name)
      utils.notify(message, vim_log_levels.ERROR)
      return false
    end

    visiting_path[current_name] = true
    path_order[#path_order + 1] = current_name

    local dep_err, pending_deps = load_dependencies(parsed_deps, visiting_path)
    if dep_err then return fail_install(dep_err) end

    local start_ms = hrtime()
    local pack = get_pack()

    if #pack_plugins > 0 then
      local ok, err = pack.pack_install(pack_plugins)
      if not ok then
        return fail_install('Install failed for ' .. table_concat(parsed_names, ', ') ..
          ': ' .. err)
      end
    end

    for i = 1, #parsed_names do
      if not pack.is_installed(parsed_names[i]) then
        return fail_install('Install failed for ' .. parsed_names[i] ..
          ': plugin directory not found')
      end
    end

    for i = 1, #trigger_teardown_before_setup do
      pcall(trigger_teardown_before_setup[i])
    end

    for i = 1, #parsed_names do
      if not member_loaded[i] then
        local packadd_ok, packadd_err = pack.packadd_plugin(parsed_names[i])
        if not packadd_ok then
          for j = 1, #trigger_restore_before_setup do
            pcall(trigger_restore_before_setup[j])
          end
          return fail_install('Failed to load ' .. parsed_names[i] .. ': ' .. packadd_err)
        end
      end
    end

    clear_list(trigger_teardown_before_setup)
    clear_list(trigger_restore_before_setup)

    state.loading = false
    for i = 1, #parsed_names do
      local member_state = plugin_state[parsed_names[i]]
      if not member_state then
        member_state = {}
        plugin_state[parsed_names[i]] = member_state
      end
      member_state.loaded = true
    end

    -- Tear down sibling stubs so they do not keep firing after load.
    run_teardown(trigger_teardown)
    leave_path(visiting_path, path_order, current_name)

    local on_setup_done
    if snap then
      -- Run replay after setup() completes (synchronously or once deferred builds/deps
      -- settle) so autocmds registered inside setup() see the triggering buffer.
      local replay_ev, replay_snap = ev, snap
      on_setup_done = function()
        local r_ev, r_snap = replay_ev, replay_snap
        replay_ev, replay_snap = nil, nil
        if not r_snap or state.replay_done then return end
        state.replay_done = true
        for i = 1, #parsed_names do
          local retained = specs[parsed_names[i]]
          if retained then retained._replay_done = true end
        end
        replay.after_load(r_ev, r_snap)
      end
    end

    local setup_mod = get_setup()
    local wait_ns = setup_mod.setup_members(setup_ctx, member_loaded, setup_mod.start_builds(parsed_names),
      user_initiated, pending_deps, on_setup_done) or 0

    local elapsed_ns = hrtime() - start_ms - wait_ns
    if elapsed_ns < 0 then elapsed_ns = 0 end
    local duration = elapsed_ns / 1e6
    for i = 1, #parsed_names do
      registry.load_times[parsed_names[i]] = duration
    end

    return true
  end

  -- Store force_load for all members so dependency resolution works for any of them.
  for i = 1, #parsed_names do
    force_load_fns[parsed_names[i]] = load_now
  end

  local group = (config.event or config.ft) and triggers.trigger_group(current_name) or nil
  trigger_teardown_before_setup, trigger_teardown, trigger_restore_before_setup =
    triggers.register_all(config, load_now, group, current_name)

  -- Schedule specs whose startup event already passed; re-check force_load_fns in
  -- case _reset() or re-registration happened before the next tick.
  if startup_trigger_passed(config) then
    schedule(function()
      if force_load_fns[current_name] == load_now then load_now(nil) end
    end)
  end
end

---@return table<string, {name:string, deps:string[], trigger:string, loaded:boolean, disabled:boolean}>, table<string, string[]>
function M.get_dag_data()
  local scanner = package.loaded['resonance.scanner'] or require('resonance.scanner')
  local scanner_info = scanner.get_info()
  return get_dag().get_dag_data(M.specs, plugin_state, scanner_info, disabled_plugins)
end

---@return table<string, {event:string, chain:string[], replayed:boolean}>
function M.get_replay_info()
  return get_dag().get_replay_info(M.specs, M.plugin_triggers)
end

return M
