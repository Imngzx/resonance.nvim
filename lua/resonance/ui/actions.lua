local M = {}
local st = require('resonance.ui.state')
local render_mod = require('resonance.ui.render')
local utils = require('resonance.utils')

local schedule = vim.schedule
local system = vim.system
local async = vim.async
local _system_async = async.wrap(3, system)
---@param cmd string[]
---@param opts table
---@return vim.SystemCompleted
local function system_async(cmd, opts)
  return _system_async(cmd, opts) --[[@as vim.SystemCompleted]]
end
local pcall = pcall
local pairs = pairs
local type = type
local tostring = tostring
local math_floor = math.floor
local math_huge = math.huge
local table_concat = table.concat
local uv_fs_stat = vim.uv.fs_stat
local fn_confirm = vim.fn.confirm
local ui_input = vim.ui.input
local vim_log_levels = vim.log.levels
local string_format = string.format

-- How many `git fetch` run at once while Resonating. A fetch is almost all
-- network round trip (~0.5 s to GitHub) and next to no CPU, so the limit,
-- not the machine, sets the total time: at 5, 49 plugins took ten rounds.
-- The default is the one vim.pack uses for its own update.
local DEFAULT_FETCH_CONCURRENCY = 2 * (vim.uv.available_parallelism() or 1)
local fetch_concurrency = DEFAULT_FETCH_CONCURRENCY

-- How long one `git fetch` may run before it is stopped. A fetch that never
-- returns -- an ssh remote waiting for a passphrase, a stalled connection --
-- used to hold the whole check open: no result was shown, even for the
-- plugins that fetched fine, and `r` stayed inert for the rest of the
-- session.
M.FETCH_TIMEOUT_MS = 60000

--- Apply the `resonate` section of the user config.
---
--- A check builds its semaphore when it starts, so a new limit applies to
--- the next check, never to one in flight.
---@param opts? { concurrency?: integer }
function M.configure(opts)
  opts = opts or {}
  local n = opts.concurrency
  if n == nil then n = DEFAULT_FETCH_CONCURRENCY end
  if type(n) ~= 'number' or n < 1 or n ~= math_floor(n) or n == math_huge then
    utils.notify('resonate.concurrency must be a positive integer, got ' .. tostring(n) ..
      '; using ' .. DEFAULT_FETCH_CONCURRENCY, vim_log_levels.WARN)
    n = DEFAULT_FETCH_CONCURRENCY
  end
  fetch_concurrency = n
end

--- The number of `git fetch` allowed to run at once during a check.
---@return integer
function M.fetch_concurrency()
  return fetch_concurrency
end

local spinner_timer = nil
local function stop_spinner()
  if spinner_timer and not spinner_timer:is_closing() then
    spinner_timer:close()
  end
  spinner_timer = nil
end

--- Stop the spinner timer without cancelling an in-flight check.
--- Called when the panel closes so the 10 Hz timer does not keep firing
--- while there is no window to draw into.
function M.stop_spinner()
  stop_spinner()
end

--- Whether the spinner timer is currently active.
---@return boolean
function M.is_spinner_running()
  return spinner_timer ~= nil and not spinner_timer:is_closing()
end

local function finish_check()
  st.state.checking = false
  st.state.fetch_done = 0
  st.state.fetch_total = 0
  stop_spinner()
  render_mod.schedule_render()
end

local function start_spinner()
  stop_spinner()
  spinner_timer = vim.uv.new_timer()
  if not spinner_timer then return end
  spinner_timer:start(0, 100, function()
    schedule(function()
      st.state.spinner_frame = (st.state.spinner_frame % 10) + 1
      render_mod.update_spinner() -- Use targeted redraw
    end)
  end)
end

--- Restart the spinner timer when reopening the panel mid-check.
function M.resume_spinner()
  if st.state.checking and not M.is_spinner_running() then
    start_spinner()
  end
end

-- Check for updates over the network.
--
-- When `only_names` is provided, only those plugins are fetched and
-- re-evaluated (used to retry failed fetches without wiping other results).
--
-- Returns true when this call initiated a check, false when a check was
-- already running or there was nothing to check at all. The caller uses the
-- return value to decide whether to notify: the `r` key must stay quiet
-- while a check is in flight, otherwise holding the key stacks one
-- notification per press.
---@param only_names? string[]
---@return boolean started
function M.check_updates_network(only_names)
  if st.state.checking then return false end
  if st.state.updating then
    utils.notify('Cannot resonate while another operation is in progress; please wait.', vim_log_levels.WARN)
    return false
  end
  st.state.checking = true

  local target_set = nil
  if only_names and #only_names > 0 then
    target_set = {}
    for i = 1, #only_names do
      local n = only_names[i]
      target_set[n] = true
      st.state.updates[n] = nil
      st.state.fetch_errors[n] = nil
    end
    local remaining_pending = 0
    for _ in pairs(st.state.updates) do
      remaining_pending = remaining_pending + 1
    end
    st.state.pending_count = remaining_pending
  else
    st.state.updates = {} -- Clear stale state
    st.state.fetch_errors = {}
    st.state.pending_count = 0 -- Clear the count left over from a previous check
  end
  st.state.fetch_done = 0
  st.state.fetch_total = 0

  local info = st.state.info
  if not info or not info.plugins then
    finish_check()
    return false
  end

  local names = info.plugins.name
  local paths = info.plugins.path

  -- A plugin disabled via `cond = false` has no directory on disk. Fetching
  -- it would spawn `git fetch` with an empty cwd, so only count the plugins
  -- that actually have a path (and match target_set when retrying a subset).
  local valid_total = 0
  for i = 1, info.total do
    local path = paths[i]
    if path and path ~= '' and (not target_set or target_set[names[i]]) then
      valid_total = valid_total + 1
    end
  end
  st.state.fetch_total = valid_total

  start_spinner()
  render_mod.render()

  -- Nothing to fetch. The check still started (the spinner is up), so the
  -- caller may report it, but it completes on the next tick.
  if valid_total == 0 then
    vim.defer_fn(finish_check, 200)
    return true
  end

  -- Built here, on the main loop: the fetch tasks resume in callbacks,
  -- where vim.fn is not available.
  local git_env = utils.git_env()

  local completed_fetches = 0
  local check_semaphore = async.semaphore(fetch_concurrency)
  -- The plugins whose fetch failed or timed out. Their update state is
  -- unknown, so they are reported and kept out of "Up To Date".
  local timed_out = {}
  local failed = {}

  for i = 1, info.total do
    local path = paths[i]
    local plugin_name = names[i]
    if path and path ~= '' and (not target_set or target_set[plugin_name]) then
      local run = async.run('resonance_fetch:' .. plugin_name, function()
        check_semaphore:with(function()
          -- Fetch all branches and tags silently in the background
          local out = system_async({ 'git', 'fetch', '--tags', '--force' },
            { cwd = path, text = true, timeout = M.FETCH_TIMEOUT_MS, env = git_env, clear_env = true })
          -- vim.system reports a process it stopped on timeout as 124.
          if not out or out.code ~= 0 then
            if out and out.code == 124 then
              timed_out[#timed_out + 1] = plugin_name
              st.state.fetch_errors[plugin_name] = 'timed out'
            else
              failed[#failed + 1] = plugin_name
              local raw = out and ((out.stderr and out.stderr ~= '' and out.stderr) or out.stdout) or nil
              local first_line = raw and raw:match('[^\r\n]+')
              st.state.fetch_errors[plugin_name] = first_line or
                ('git fetch exited with code ' .. tostring(out and out.code or -1))
            end
          end
          -- lua-language-server cannot resolve the variadic return of
          -- semaphore:with() and flags any value returned from it.
          ---@diagnostic disable-next-line: return-type-mismatch
          return true
        end)
      end)

      run:on_complete(function(err)
        if err and not st.state.fetch_errors[plugin_name] then
          failed[#failed + 1] = plugin_name
          st.state.fetch_errors[plugin_name] = tostring(err):match('[^\r\n]+') or 'unknown error'
        end
        completed_fetches = completed_fetches + 1
        st.state.fetch_done = completed_fetches
        -- on_complete runs in a fast-event context (vim.system's on_exit), so
        -- never call st.is_valid() / nvim_buf_is_valid() here; update_spinner
        -- checks validity on the main loop.
        if st.state.buf then schedule(render_mod.update_spinner) end
        if completed_fetches >= valid_total then
          schedule(function()
            if #timed_out > 0 then
              utils.notify('Fetch timed out for ' .. table_concat(timed_out, ', ') ..
                ' -- not checked for updates', vim_log_levels.WARN)
            end
            if #failed > 0 then
              utils.notify('Fetch failed for ' .. table_concat(failed, ', ') ..
                ' -- not checked for updates', vim_log_levels.WARN)
            end

            -- Network fetches are done. Ask native vim.pack to calculate rev_to offline
            local pack = utils.get_pack()
            if not pack then
              finish_check()
              return
            end

            local ok, packs = utils.with_pack_op(pack.get, nil, { info = true, offline = true })
            if not ok or type(packs) ~= 'table' then
              finish_check()
              return
            end

            local log_targets = {}
            for p = 1, #packs do
              local pk = packs[p]
              local p_name = pk.spec and pk.spec.name
              if p_name and (not target_set or target_set[p_name]) and not st.state.fetch_errors[p_name] then
                if pk.rev and pk.rev_to and pk.rev ~= pk.rev_to then
                  log_targets[#log_targets + 1] = { name = p_name, pk = pk }
                end
              end
            end

            local pending_logs = #log_targets
            if pending_logs == 0 then
              finish_check()
              return
            end

            -- The spinner shows how many updates are waiting.
            st.state.pending_count = st.state.pending_count + pending_logs

            local logs_completed = 0
            for t = 1, pending_logs do
              local item = log_targets[t]
              local p_name = item.name
              local pk = item.pk
              -- Reuse check_semaphore so a large batch of pending updates does
              -- not spawn unbounded git log processes in a single tick.
              local log_run = async.run('resonance_log:' .. p_name, function()
                check_semaphore:with(function()
                  local ok_sys, out = pcall(system_async,
                    { 'git', 'log', '--oneline', pk.rev .. '..' .. pk.rev_to },
                    { cwd = pk.path, text = true, timeout = M.FETCH_TIMEOUT_MS, env = git_env, clear_env = true })
                  local lines = {}
                  if ok_sys and out and out.code == 0 and out.stdout then
                    for line in out.stdout:gmatch('[^\r\n]+') do lines[#lines + 1] = line end
                  end
                  -- The revisions differ, so this is an update even when
                  -- `rev..rev_to` lists no commit -- a downgrade, a pin, a
                  -- force-pushed branch -- or the log failed. It used to be
                  -- left out: counted in the spinner, missing from the list,
                  -- and skipped by U.
                  if #lines == 0 then
                    lines[1] = string_format('%s -> %s', pk.rev:sub(1, 7), pk.rev_to:sub(1, 7))
                  end
                  st.state.updates[p_name] = lines
                  schedule(render_mod.schedule_render)
                  ---@diagnostic disable-next-line: return-type-mismatch
                  return true
                end)
              end)

              log_run:on_complete(function()
                logs_completed = logs_completed + 1
                if logs_completed >= pending_logs then
                  schedule(finish_check)
                end
              end)
            end
          end)
        end
      end)
    end
  end

  return true
end

--- Fetch the branches and tags for one plugin.
---
--- The UI used to ask pack.get for info = true across every installed
--- plugin when it opened. That is ~420 ms at 49 plugins and a ~2.5 s
--- main-thread freeze at 300 -- all of it for the branches and tags,
--- which are only shown on an expanded row. Now only the row that is
--- expanded is asked about.
---
--- The query runs as a cancellable task: it writes into st.state, which
--- the UI owns, and a deferred callback has no way to know the UI is
--- gone.
---@param name string
local function fetch_plugin_details(name)
  local details = st.state.pack_details[name]
  -- Already fetched: nothing to do.
  if details and (details.branches or details.tags) then return end

  local pack = utils.get_pack()
  if not pack then return end

  -- Only one details fetch is useful at a time. Expanding a second row
  -- makes the first fetch pointless, so it is cancelled instead of left
  -- to run: the two fetches would otherwise both hit pack.get with
  -- info = true, which is the expensive part.
  local previous = st.state.details_task
  if previous then
    st.state.details_task = nil
    pcall(previous.close, previous)
  end

  local task = async.run('resonance_ui_details', function()
    -- Yield once so the UI stays interactive.
    async.sleep(50)
    local ok, packs = utils.with_pack_op(pack.get, { name }, { offline = true, info = true })
    if not ok or type(packs) ~= 'table' or not packs[1] then return end
    -- The UI may have been closed while the fetch was running.
    if not st.state.buf then return end
    local pk = packs[1]
    local entry = st.state.pack_details[name] or {}
    if pk.branches then entry.branches = pk.branches end
    if pk.tags then entry.tags = pk.tags end
    st.state.pack_details[name] = entry
    render_mod.schedule_render()
  end)
  task:on_complete(function(err)
    if not err then return end
    -- A cancelled task reports the cancellation as the error "closed".
    -- That is expected: the task was replaced by a newer one, or the UI
    -- was closed. Only a task that is still the current one has a real
    -- failure to report.
    if st.state.details_task ~= task then return end
    if st.state.buf then
      utils.notify('Failed to load plugin details: ' .. tostring(err), vim_log_levels.ERROR)
    end
  end)
  st.state.details_task = task
end

function M.toggle_details()
  local name = st.plugin_at_cursor()
  if not name then return end
  local expanding = not st.state.expanded[name]
  st.state.expanded[name] = expanding or nil
  if expanding then
    fetch_plugin_details(name)
  end
  render_mod.render()
end

---@param names string[]
---@param opts? { offline?: boolean, target?: 'version'|'lockfile' }
function M.update_plugins(names, opts)
  if #names == 0 or st.state.updating then return end
  if st.state.checking then
    utils.notify('Cannot update while Resonating; please wait.', vim_log_levels.WARN)
    return
  end

  local target = opts and opts.target or nil
  local is_restore = target == 'lockfile'
  local pack = utils.get_pack()
  if pack and pack.update then
    local offline
    if opts and opts.offline ~= nil then
      offline = opts.offline
    else
      -- Resonate already fetched every plugin in st.state.updates; passing
      -- offline = true avoids a redundant blocking git fetch in vim.pack.update.
      local updates = st.state.updates
      offline = true
      for i = 1, #names do
        if not (updates and updates[names[i]]) then
          offline = false
          break
        end
      end
    end

    st.state.updating = true
    if is_restore then
      utils.notify('Restoring ' .. table_concat(names, ', ') .. ' to lockfile...', vim_log_levels.INFO)
    else
      utils.notify('Updating ' .. table_concat(names, ', ') .. '...', vim_log_levels.INFO)
    end

    schedule(function()
      local update_opts = { force = true, offline = offline }
      if target then update_opts.target = target end
      local ok, err = utils.with_pack_op(pack.update, names, update_opts)
      st.state.updating = false

      if not ok then
        local label = is_restore and 'Pack restore failed: ' or 'Pack update failed: '
        utils.notify(label .. tostring(err), vim_log_levels.ERROR)
      else
        for i = 1, #names do
          local n = names[i]
          if not is_restore then
            if st.state.updates[n] and st.state.pending_count > 0 then
              st.state.pending_count = st.state.pending_count - 1
            end
            st.state.updates[n] = nil
          end
          st.state.fetch_errors[n] = nil
          st.state.pack_details[n] = nil
        end
        if st.state.buf then
          st.state.info = require('resonance.scanner').get_info()
          for i = 1, #names do
            local n = names[i]
            for j = 1, st.state.info.total do
              if st.state.info.plugins.name[j] == n then
                st.state.commits[n] = st.get_local_hash(st.state.info.plugins.path[j])
                break
              end
            end
            if st.state.expanded[n] then
              fetch_plugin_details(n)
            end
          end
          render_mod.schedule_render()
        end
        if is_restore then
          utils.notify('Restore complete. Please restart Nvim to apply changes.', vim_log_levels.INFO)
        else
          utils.notify('Update complete. Please restart Nvim to apply changes.', vim_log_levels.INFO)
        end
      end
    end)
  else
    -- It used to say "Triggering plugin update" and then do nothing.
    if is_restore then
      utils.notify('Restoring needs vim.pack; nothing was restored', vim_log_levels.WARN)
    else
      utils.notify('Updating needs vim.pack; nothing was updated', vim_log_levels.WARN)
    end
  end
end

function M.uninstall_plugin(name)
  if not name then return end
  if st.state.checking or st.state.updating then
    utils.notify('Cannot uninstall while another operation is in progress; please wait.', vim_log_levels.WARN)
    return
  end
  -- Checked before asking: without vim.pack the confirmation was asked
  -- for, and then nothing was uninstalled.
  local pack = utils.get_pack()
  if not (pack and pack.del) then
    utils.notify('Uninstalling needs vim.pack; ' .. name .. ' was left in place', vim_log_levels.WARN)
    return
  end
  local choice = fn_confirm('Uninstall ' .. name .. ' from disk?', '&Yes\n&No', 2)
  if choice ~= 1 then return end

  if st.state.checking or st.state.updating then
    utils.notify('Cannot uninstall while another operation is in progress; please wait.', vim_log_levels.WARN)
    return
  end

  st.state.updating = true
  utils.notify('Uninstalling ' .. name .. '...', vim_log_levels.INFO)
  local ok, err = utils.with_pack_op(pack.del, { name }, { force = true })
  st.state.updating = false
  if ok then
    utils.notify('Uninstalled ' .. name, vim_log_levels.INFO)
    -- Forget that this plugin was built. The build artifacts live inside
    -- the plugin directory, so uninstalling the plugin deleted them --
    -- but the marker is in Resonance's own state directory and outlives
    -- the plugin. A reinstall of the same version lands on the same
    -- commit, so the marker still matched and the build was skipped. The
    -- plugin came back without its artifacts.
    require('resonance.loader.build').clear_build_marker(name)
    -- Drop everything the UI cached for this plugin. Otherwise the
    -- details of a plugin that is no longer on disk stay reachable for
    -- the rest of the session.
    st.state.pack_details[name] = nil
    st.state.urls[name] = nil
    st.state.commits[name] = nil
    if st.state.updates[name] and st.state.pending_count > 0 then
      st.state.pending_count = st.state.pending_count - 1
    end
    st.state.updates[name] = nil
    st.state.fetch_errors[name] = nil
    st.state.expanded[name] = nil
    local scanner = require('resonance.scanner')
    scanner.load_times[name] = nil
    st.state.info = scanner.get_info()
  else
    utils.notify('Uninstall failed: ' .. tostring(err), vim_log_levels.ERROR)
  end
  render_mod.schedule_render()
end

function M.clean_orphans()
  if st.state.checking or st.state.updating then
    utils.notify('Cannot clean orphans while another operation is in progress; please wait.', vim_log_levels.WARN)
    return
  end
  local pack = utils.get_pack()
  if not (pack and pack.del) then
    utils.notify('Cleaning orphans needs vim.pack; nothing was removed', vim_log_levels.WARN)
    return
  end

  local info = st.state.info
  if not info or not info.plugins then
    utils.notify('No orphaned plugins to clean.', vim_log_levels.INFO)
    return
  end

  local names = info.plugins.name
  local orphans = info.plugins.orphan or {}
  local targets = {}
  for i = 1, info.total do
    if orphans[i] then
      targets[#targets + 1] = names[i]
    end
  end

  if #targets == 0 then
    utils.notify('No orphaned plugins to clean.', vim_log_levels.INFO)
    return
  end

  local prompt = string_format('Remove %d orphaned plugin%s from disk?\n  %s',
    #targets, #targets == 1 and '' or 's', table_concat(targets, ', '))
  local choice = fn_confirm(prompt, '&Yes\n&No', 2)
  if choice ~= 1 then return end

  if st.state.checking or st.state.updating then
    utils.notify('Cannot clean orphans while another operation is in progress; please wait.', vim_log_levels.WARN)
    return
  end

  st.state.updating = true
  utils.notify(string_format('Cleaning %d orphaned plugin%s...', #targets, #targets == 1 and '' or 's'),
    vim_log_levels.INFO)
  -- Omit `force = true` as an extra safety net: orphans are always inactive,
  -- so vim.pack refuses to delete anything that became active in the meantime.
  local ok, err = utils.with_pack_op(pack.del, targets)
  st.state.updating = false
  if ok then
    local build = require('resonance.loader.build')
    local scanner = require('resonance.scanner')
    for i = 1, #targets do
      local name = targets[i]
      build.clear_build_marker(name)
      st.state.pack_details[name] = nil
      st.state.urls[name] = nil
      st.state.commits[name] = nil
      if st.state.updates[name] and st.state.pending_count > 0 then
        st.state.pending_count = st.state.pending_count - 1
      end
      st.state.updates[name] = nil
      st.state.fetch_errors[name] = nil
      st.state.expanded[name] = nil
      scanner.load_times[name] = nil
    end
    st.state.info = scanner.get_info()
    utils.notify('Cleaned ' .. table_concat(targets, ', '), vim_log_levels.INFO)
  else
    utils.notify('Clean orphans failed: ' .. tostring(err), vim_log_levels.ERROR)
  end
  render_mod.schedule_render()
end

function M.checkout_plugin(name)
  if type(name) ~= 'string' then return end

  local state = st.state
  if state.checking or state.updating then
    utils.notify('Cannot checkout while another operation is in progress; please wait.', vim_log_levels.WARN)
    return
  end

  local info = state.info
  if not info or not info.plugins then return end

  local names = info.plugins.name
  local paths = info.plugins.path
  local total = info.total
  local path = nil

  for i = 1, total do
    if names[i] == name then
      path = paths[i]
      break
    end
  end

  if not path or path == '' then
    utils.notify('Cannot find path for ' .. name, vim_log_levels.WARN)
    return
  end

  if not uv_fs_stat(path .. '/.git') then
    utils.notify("Plugin '" .. name .. "' is not a Git repository!", vim_log_levels.WARN)
    return
  end

  ui_input({ prompt = 'Checkout (Branch/Tag/Commit) for ' .. name .. ': ' }, function(input)
    if not input then return end
    local target = input:match('^%s*(.-)%s*$')
    if target == '' then return end

    if state.checking or state.updating then
      utils.notify('Cannot checkout while another operation is in progress; please wait.', vim_log_levels.WARN)
      return
    end

    state.updating = true
    utils.notify('Checking out ' .. name .. ' -> ' .. target, vim_log_levels.INFO)

    local ok_sys, err_sys = pcall(system, { 'git', 'checkout', target },
      { cwd = path, text = true, env = utils.git_env(), clear_env = true }, function(out)
      schedule(function()
        state.updating = false
        if out.code == 0 then
          state.commits[name] = st.get_local_hash(path)
          if state.updates[name] and state.pending_count > 0 then
            state.pending_count = state.pending_count - 1
          end
          state.updates[name] = nil
          state.fetch_errors[name] = nil
          state.pack_details[name] = nil
          if state.buf then
            if state.expanded[name] then
              fetch_plugin_details(name)
            end
            render_mod.schedule_render()
          end
          utils.notify(
            string_format("Checked out '%s' to '%s'.\nUpdate 'version' in config to persist.", name,
              target), vim_log_levels.INFO)
        else
          local err_msg = out.stderr and out.stderr ~= '' and out.stderr or
            (out.stdout or 'Unknown Git Error')
          utils.notify('Checkout failed for ' .. name .. ':\n' .. err_msg, vim_log_levels.WARN)
        end
      end)
    end)
    if not ok_sys then
      state.updating = false
      utils.notify('Checkout failed for ' .. name .. ': ' .. tostring(err_sys), vim_log_levels.ERROR)
    end
  end)
end

return M
