local M = {}
local utils = require('resonance.utils')
local builds = require('resonance.builds')
local build = require('resonance.loader.build')

local vim_log_levels = vim.log.levels
local hrtime = vim.uv.hrtime
local math_ceil = math.ceil
local pcall = pcall
local error = error
local schedule = vim.schedule
local type = type
local pairs = pairs
local tostring = tostring

-- How long an explicit user action waits for a build before deferring to background.
M.BUILD_WAIT_MS = 30000

-- Plugins whose setup() is deferred waiting on a build or dependency setup.
local setup_pending = {}

-- Callbacks waiting for a plugin's deferred setup() to finish, keyed by plugin name.
local setup_waiters = {}

-- Depth of active synchronous waits (wait_pending_deps / builds.wait) on the
-- call stack. A nested user-initiated load with pending_deps defers instead
-- of blocking, because an outer wait frame may own the dependency's setup.
local sync_wait_depth = 0

-- Bumped on _reset() so scheduled deferred callbacks from a prior run no-op.
local reset_gen = 0

---@class ResonanceSetupCtx
---@field setup function|nil
---@field plugins table[]
---@field parsed_names string[]
---@field deferred table|nil
---@field ran_top_setup boolean|nil

---@param name string
---@return boolean
function M.is_pending(name)
  return setup_pending[name] == true
end

---@param name string
---@param fn function
local function on_setup_complete(name, fn)
  if not setup_pending[name] then
    fn()
    return
  end
  local list = setup_waiters[name]
  if not list then
    list = {}
    setup_waiters[name] = list
  end
  list[#list + 1] = fn
end

---@param names string[]
local function notify_setup_complete(names)
  for i = 1, #names do
    local name = names[i]
    setup_pending[name] = nil
    local list = setup_waiters[name]
    setup_waiters[name] = nil
    if list then
      for j = 1, #list do
        local ok, err = pcall(list[j])
        if not ok then
          utils.notify('Deferred setup waiter error for ' .. name .. ': ' .. tostring(err),
            vim_log_levels.ERROR)
        end
      end
    end
  end
end

-- Drop setup closures once run so load_now/ctx do not retain user state for the session.
---@param ctx ResonanceSetupCtx
local function release_setups(ctx)
  ctx.setup = nil
  local plugins = ctx.plugins
  for i = 1, #plugins do
    local plugin_spec = plugins[i]
    if type(plugin_spec) == 'table' then
      plugin_spec.setup = nil
      plugin_spec.config = nil
    end
  end
end

-- Run setups for disjoint member ranges in declaration order so earlier members
-- are configured before later ones.
---@param ctx ResonanceSetupCtx
---@param member_loaded boolean[]
---@param from integer
---@param upto integer
local function run_setups(ctx, member_loaded, from, upto)
  local plugins = ctx.plugins
  local parsed_names = ctx.parsed_names
  for pi = from, upto do
    if not member_loaded[pi] then
      local plugin_spec = plugins[pi]
      local plugin_setup = type(plugin_spec) == 'table' and plugin_spec.setup
      if plugin_setup then
        local ok, err = pcall(plugin_setup)
        if not ok then
          utils.notify('Setup error for ' .. parsed_names[pi] .. ': ' .. tostring(err),
            vim_log_levels.ERROR)
        end
      elseif ctx.setup and not ctx.ran_top_setup then
        -- Call top-level setup once for the first unloaded member without its own setup.
        ctx.ran_top_setup = true
        local ok, err = pcall(ctx.setup)
        if not ok then utils.notify('Setup error: ' .. tostring(err), vim_log_levels.ERROR) end
      end
    end
  end
end

-- Defer setups for members `from..#parsed_names` until every building member
-- and pending dependency has settled (failed builds still run setup).
---@param ctx ResonanceSetupCtx
---@param deferred integer[]
---@param member_loaded boolean[]
---@param from integer
---@param pending_deps? string[]
---@param on_complete? function
local function defer_setups_until_build(ctx, deferred, member_loaded, from, pending_deps, on_complete)
  local deps = pending_deps or {}
  local parsed_names = ctx.parsed_names
  local token = {}
  local gen = reset_gen
  ctx.deferred = token
  for pi = 1, #parsed_names do
    setup_pending[parsed_names[pi]] = true
  end
  local remaining = #deferred + #deps

  local function settled()
    remaining = remaining - 1
    if gen ~= reset_gen or ctx.deferred ~= token then
      on_complete = nil
      return
    end
    if remaining > 0 then return end
    -- Run on main loop (build callbacks fire in fast context); keep ctx.deferred set
    -- until after run_setups so synchronous settle cannot release closures early.
    schedule(function()
      if gen ~= reset_gen or ctx.deferred ~= token then
        on_complete = nil
        return
      end
      ctx.deferred = nil
      run_setups(ctx, member_loaded, from, #parsed_names)
      release_setups(ctx)
      notify_setup_complete(parsed_names)
      local cb = on_complete
      on_complete = nil
      if cb then
        local ok, err = pcall(cb)
        if not ok then
          utils.notify('Deferred post-setup error for ' .. (parsed_names[1] or 'unknown') ..
            ': ' .. tostring(err), vim_log_levels.ERROR)
        end
      end
    end)
  end

  for i = 1, #deferred do
    local bname = parsed_names[deferred[i]]
    if builds.is_building(bname) then
      builds.on_complete(bname, settled)
    else
      settled()
    end
  end
  for i = 1, #deps do
    on_setup_complete(deps[i], settled)
  end
end

-- Start builds for members that need one (PackChanged runs after install, after
-- load_now has already started). Skip builds that already failed this session.
---@param parsed_names string[]
---@return table<integer, true> building indexes of building members
function M.start_builds(parsed_names)
  local building = {}
  local pack
  for pi = 1, #parsed_names do
    local plugin_name = parsed_names[pi]
    local build_cmd = build.build_hooks[plugin_name]
    if build_cmd then
      local status = builds.status(plugin_name)
      if not (status and status.state == 'failed') then
        pack = pack or require('resonance.loader.pack')
        build.check_and_build(plugin_name, pack.get_plugin_dir(plugin_name), build_cmd)
      end
      if build.is_building(plugin_name) then
        building[pi] = true
      end
    end
  end
  return building
end

---@param pending_deps string[]
---@return string|nil
local function first_pending_dep(pending_deps)
  for i = 1, #pending_deps do
    if setup_pending[pending_deps[i]] ~= nil then
      return pending_deps[i]
    end
  end
  return nil
end

-- Wait within `deadline` for every pending dependency's deferred setup() to complete.
-- Handles Ctrl-C interrupt (-2) cleanly like builds.wait().
---@param pending_deps string[]
---@param deadline number hrtime deadline in nanoseconds
---@return string|nil still_pending first dependency still pending on timeout/interrupt
local function wait_pending_deps(pending_deps, deadline)
  while true do
    local pending = first_pending_dep(pending_deps)
    if not pending then return nil end
    local remaining_ms = (deadline - hrtime()) / 1e6
    if remaining_ms <= 0 then
      return pending
    end
    local step = remaining_ms < 50 and math_ceil(remaining_ms) or 50
    if step < 1 then step = 1 end
    local _, reason = vim.wait(step, function()
      return first_pending_dep(pending_deps) == nil
    end, 10)
    if reason == -2 then
      return first_pending_dep(pending_deps)
    end
  end
end

---@param names string[]
local function mark_pending(names)
  for i = 1, #names do
    setup_pending[names[i]] = true
  end
end

-- Track active synchronous waits and guarantee cleanup if the wait throws.
---@param names string[]
---@param gen integer
---@param fn function
---@return any
local function with_sync_wait(names, gen, fn)
  sync_wait_depth = sync_wait_depth + 1
  local ok, result = pcall(fn)
  if gen == reset_gen then
    sync_wait_depth = sync_wait_depth - 1
  end
  if not ok then
    if gen == reset_gen then
      notify_setup_complete(names)
    end
    error(result, 0)
  end
  return result
end

-- Run setup once per unloaded member, ordering around active builds: explicit
-- user triggers (cmd/keys) wait up to BUILD_WAIT_MS; automatic loads defer.
---@param ctx ResonanceSetupCtx
---@param member_loaded boolean[]
---@param building table<integer, true>
---@param user_initiated boolean
---@param pending_deps? string[]
---@param on_complete? function
---@return number wait_ns nanoseconds spent in synchronous waits
function M.setup_members(ctx, member_loaded, building, user_initiated, pending_deps, on_complete)
  local parsed_names = ctx.parsed_names
  local deferred = {}
  for pi = 1, #parsed_names do
    if building[pi] then deferred[#deferred + 1] = pi end
  end

  local gen = reset_gen
  local deadline = user_initiated and (hrtime() + M.BUILD_WAIT_MS * 1e6) or nil
  local marked_pending = false
  local wait_ns = 0

  -- Parent setup waits when any dependency still has a deferred setup.
  if pending_deps and #pending_deps > 0 then
    if deadline and sync_wait_depth == 0 then
      -- Mark pending before pumping the event loop so dependents loaded mid-wait
      -- observe setup_pending and wait for this plugin's setup() to finish.
      mark_pending(parsed_names)
      marked_pending = true
      local wait_start = hrtime()
      local still_pending = with_sync_wait(parsed_names, gen, function()
        return wait_pending_deps(pending_deps, deadline)
      end)
      wait_ns = wait_ns + (hrtime() - wait_start)
      if gen ~= reset_gen then return wait_ns end
      if still_pending then
        defer_setups_until_build(ctx, deferred, member_loaded, 1, pending_deps, on_complete)
        utils.notify('Still waiting for dependency ' .. still_pending ..
          ' -- the plugin will be set up when it finishes',
          vim_log_levels.WARN)
        return wait_ns
      end
    else
      defer_setups_until_build(ctx, deferred, member_loaded, 1, pending_deps, on_complete)
      return wait_ns
    end
  end

  local first_deferred = deferred[1] or (#parsed_names + 1)
  run_setups(ctx, member_loaded, 1, first_deferred - 1)

  if #deferred > 0 then
    if deadline then
      if not marked_pending then
        mark_pending(parsed_names)
        marked_pending = true
      end
      local wait_start = hrtime()
      local still_building = with_sync_wait(parsed_names, gen, function()
        for i = 1, #deferred do
          local name = parsed_names[deferred[i]]
          local remaining_ms = (deadline - hrtime()) / 1e6
          if remaining_ms < 0 then remaining_ms = 0 end
          local ok = builds.wait(name, remaining_ms)
          if not ok then
            local status = builds.status(name)
            -- Failed builds are finished, not running; run setup now.
            if not (status and status.state == 'failed') then
              return name
            end
          end
        end
        return nil
      end)
      wait_ns = wait_ns + (hrtime() - wait_start)
      if gen ~= reset_gen then return wait_ns end
      if not still_building then
        run_setups(ctx, member_loaded, first_deferred, #parsed_names)
      else
        defer_setups_until_build(ctx, deferred, member_loaded, first_deferred, nil, on_complete)
        utils.notify('Still building ' .. still_building ..
          ' -- the plugin will be set up when the build finishes',
          vim_log_levels.WARN)
      end
    else
      defer_setups_until_build(ctx, deferred, member_loaded, first_deferred, nil, on_complete)
    end
  end

  if not ctx.deferred then
    release_setups(ctx)
    if marked_pending then
      notify_setup_complete(parsed_names)
    end
    if on_complete then
      on_complete()
    end
  end
  return wait_ns
end

function M._reset()
  reset_gen = reset_gen + 1
  sync_wait_depth = 0
  for k in pairs(setup_pending) do setup_pending[k] = nil end
  for k in pairs(setup_waiters) do setup_waiters[k] = nil end
end

return M
