-- The build tracker.
--
-- This module owns the state of the builds: which plugin is building, how
-- long it has been running, what it printed, and whether it succeeded. The
-- mechanics -- running the command, writing the marker -- live in
-- `loader/build.lua`. This module holds state and answers questions about
-- it, and nothing else.
--
-- It is a separate module, and not part of the loader, for the same reason
-- `registry.lua` is: the state has to be reachable without dragging in the
-- control plane. A user script or a UI panel can ask "is this plugin still
-- building?" without requiring the loader, and without the loader's
-- require-time side effects.
--
-- There is no require-time side effect here either: no autocmds, no I/O,
-- no vim.async. The module is a plain table.

local M = {}

local uv = vim.uv
local hrtime = uv.hrtime
local fs_open = uv.fs_open
local fs_write = uv.fs_write
local fs_close = uv.fs_close
local fs_stat = uv.fs_stat
local fs_fstat = uv.fs_fstat
local fs_read = uv.fs_read
local os_getpid = uv.os_getpid
local fs_unlink = uv.fs_unlink
local fs_rename = uv.fs_rename
local fs_scandir = uv.fs_scandir
local fs_scandir_next = uv.fs_scandir_next
local kill = uv.kill
local schedule = vim.schedule
local type = type
local tostring = tostring
local tonumber = tonumber
local fn_stdpath = vim.fn.stdpath
local utils = require('resonance.utils')
local mkdir_p = utils.mkdir_p
local notify = utils.notify
local vim_log_levels = vim.log.levels

-- How long a build may run before it is killed. A build that runs for ten
-- minutes is stuck, not slow: the dependencies are not going to arrive.
-- The build is killed and marked failed, and no marker is written, so the
-- next check tries again.
M.HARD_TIMEOUT_MS = 10 * 60 * 1000

-- The states a build goes through.
--
--   pending  the build is queued but has not started
--   running  the build is running
--   ok       the build finished and the exit code was 0
--   failed   the build finished with a non-zero exit code, or the Lua
--            hook raised
--
M.STATES = { pending = true, running = true, ok = true, failed = true }

-- Stop and close a hard-timeout timer.
--
-- A luv handle stays registered with the event loop until it is closed:
-- stopping it alone leaks one timer per build for the whole session.
local function close_timer(timer)
  if not timer then return end
  pcall(uv.timer_stop, timer)
  if not timer:is_closing() then timer:close() end
end

-- The build state, keyed by plugin name.
local builds = {}

-- Monotonic generation counter bumped on every mark_pending/start so a stale
-- scheduled hard-timeout callback from an earlier build cannot fire for a
-- newer build of the same plugin.
local next_gen = 0

-- The callbacks waiting for a build to settle, keyed by plugin name.
local waiters = {}

-- The cross-session locks this session holds, keyed by plugin name.
--
-- On disk, each lock file holds the PID of the build's process (initially this
-- Neovim, then the child process once spawned). The PID is checked for liveness
-- before a lock is trusted: a Neovim that was killed leaves the lock behind,
-- and a lock that is trusted forever would skip the build for good.
--
-- `held_locks` tracks the locks owned by this session, whether or not the
-- child process exists yet.
local held_locks = {}

-- The directory the lock files live in.
local lock_dir = nil

---@return string
local function get_lock_dir()
  if lock_dir then return lock_dir end
  lock_dir = fn_stdpath('state') .. '/resonance/locks'
  return lock_dir
end

-- The tail of the output is kept, not the whole output. A build that prints
-- a megabyte of progress does not need it all kept alive for the rest of
-- the session.
local OUTPUT_TAIL_BYTES = 4096

--- Keep the last part of a stream, so the useful part survives.
---
--- A build that prints a lot keeps growing the tail until it is trimmed.
--- The trim is cheap and only happens when the tail is over the limit, so
--- the common case -- a short build -- never copies anything.
---@param tail string|nil
---@param chunk string|nil
---@return string
local function append_output(tail, chunk)
  if not chunk or chunk == '' then return tail or '' end
  local out = (tail or '') .. chunk
  if #out <= OUTPUT_TAIL_BYTES then return out end
  -- Keep the tail end: the error is at the end of the output.
  return out:sub(-OUTPUT_TAIL_BYTES)
end

---@param name string
---@return table
local function ensure_build(name)
  local b = builds[name]
  if not b then
    b = {
      state = 'pending',
      started_at = nil,
      finished_at = nil,
      error = nil,
      output_tail = nil,
      pid = nil,
      notified = false,
      hard_timeout = nil,
      gen = 0,
    }
    builds[name] = b
  end
  return b
end

--- The status of a build.
---
--- A plugin that has never been built has no status: the function returns
--- nil rather than a made-up "pending" entry.
---@param name string
---@return table|nil status { state, started_at, elapsed, error, output_tail, pid }
function M.status(name)
  local b = builds[name]
  if not b then return nil end
  local elapsed = nil
  if b.started_at then
    local end_at = b.finished_at or hrtime()
    elapsed = (end_at - b.started_at) / 1e6
  end
  return {
    state = b.state,
    started_at = b.started_at,
    elapsed = elapsed,
    error = b.error,
    output_tail = b.output_tail,
    pid = b.pid,
  }
end

--- Whether a build is running right now.
---@param name string
---@return boolean
function M.is_running(name)
  local b = builds[name]
  return b ~= nil and b.state == 'running'
end

--- Whether any build is running.
---@return boolean
function M.is_busy()
  for _, b in pairs(builds) do
    if b.state == 'running' then return true end
  end
  return false
end

--- The names of the plugins whose build is running.
---@return string[]
function M.running()
  local out = {}
  for name, b in pairs(builds) do
    if b.state == 'running' then out[#out + 1] = name end
  end
  return out
end

--- Register a callback for when a build settles.
---
--- The callback is called with the result. If the build has already
--- settled, it is called right away -- a caller that registers late must
--- not be left waiting for an event that already happened.
---@param name string
---@param fn fun(ok: boolean, err: string|nil)
function M.on_complete(name, fn)
  if type(fn) ~= 'function' then return end
  local b = builds[name]
  if b and b.state ~= 'pending' and b.state ~= 'running' then
    fn(b.state == 'ok', b.error)
    return
  end
  local list = waiters[name]
  if not list then
    list = {}
    waiters[name] = list
  end
  list[#list + 1] = fn
end

--- Mark a build as pending.
---
--- The build is marked as pending before it is scheduled to run, so a
--- caller that checks the status between the call and the start already
--- sees that a build is coming. The loader uses this to decide whether
--- the plugin's setup has to wait.
---@param name string
---@return boolean marked false when a build was already pending or running
function M.mark_pending(name)
  local b = builds[name]
  if b and (b.state == 'pending' or b.state == 'running') then return false end
  b = ensure_build(name)
  next_gen = next_gen + 1
  b.gen = next_gen
  b.state = 'pending'
  b.started_at = nil
  b.finished_at = nil
  b.error = nil
  b.output_tail = nil
  b.pid = nil
  b.notified = false
  close_timer(b.hard_timeout)
  b.hard_timeout = nil
  return true
end

--- Whether a build is pending or running for a plugin.
---@param name string
---@return boolean
function M.is_building(name)
  local b = builds[name]
  return b ~= nil and (b.state == 'pending' or b.state == 'running')
end

--- Mark a build as started.
---
--- A build that is already running is not started again: two concurrent
--- builds of the same plugin write into the same directory, and two
--- notifications say the same thing twice.
---@param name string
---@param pid number|nil The child process id, when there is one.
---@return boolean started false when a build was already running
function M.start(name, pid)
  local b = builds[name]
  if b and b.state == 'running' then return false end
  b = ensure_build(name)
  next_gen = next_gen + 1
  b.gen = next_gen
  b.state = 'running'
  b.started_at = hrtime()
  b.finished_at = nil
  b.error = nil
  b.output_tail = nil
  b.pid = pid
  b.notified = false
  close_timer(b.hard_timeout)
  b.hard_timeout = nil
  return true
end

--- Mark a build as finished.
---@param name string
---@param ok boolean
---@param err string|nil
---@param output_tail string|nil
function M.finish(name, ok, err, output_tail)
  local b = builds[name]
  if not b then b = ensure_build(name) end
  b.state = ok and 'ok' or 'failed'
  b.finished_at = hrtime()
  b.error = err
  b.output_tail = output_tail or b.output_tail
  b.pid = nil
  if b.hard_timeout then
    close_timer(b.hard_timeout)
    b.hard_timeout = nil
  end

  local list = waiters[name]
  waiters[name] = nil
  if list then
    for i = 1, #list do
      local ok_call, call_err = pcall(list[i], ok, err)
      if not ok_call then
        notify('Build callback error for ' .. name .. ': ' .. tostring(call_err),
          vim_log_levels.ERROR)
      end
    end
  end
end

--- Append to a build's output tail.
---@param name string
---@param chunk string|nil
function M.append_output(name, chunk)
  local b = builds[name]
  if not b then b = ensure_build(name) end
  b.output_tail = append_output(b.output_tail, chunk)
end

--- Set the child process id of a running build.
---@param name string
---@param pid number|nil
function M.set_pid(name, pid)
  local b = builds[name]
  if not b then b = ensure_build(name) end
  b.pid = pid
end

--- Start the hard timeout for a build.
---
--- The timer kills the build when it fires. The callback is given so the
--- caller can do the killing -- this module does not run processes.
---
--- An optional `on_timeout_fast` runs directly in the libuv timer callback
--- (fast-event context) before `on_timeout` is scheduled. That lets the
--- caller interrupt a blocking `SystemObj:wait()` (which runs `vim.wait`
--- with `fast_only = true` and defers `vim.schedule` callbacks until wait
--- returns).
---@param name string
---@param on_timeout fun(name: string)
---@param timeout_ms number|nil defaults to HARD_TIMEOUT_MS
---@param on_timeout_fast? fun(name: string)
function M.arm_hard_timeout(name, on_timeout, timeout_ms, on_timeout_fast)
  local b = builds[name]
  if not b then b = ensure_build(name) end
  if b.hard_timeout then close_timer(b.hard_timeout) end
  local timer = uv.new_timer()
  if not timer then return end
  b.hard_timeout = timer
  local gen = b.gen
  timer:start(timeout_ms or M.HARD_TIMEOUT_MS, 0, function()
    -- A one-shot timer is done once it fires. It is closed here unless a
    -- newer timer has replaced it, which closed this one already.
    if b.hard_timeout == timer then b.hard_timeout = nil end
    close_timer(timer)
    if on_timeout_fast then
      local current = builds[name]
      if current and current.gen == gen and current.state == 'running' then
        on_timeout_fast(name)
      end
    end
    -- The timer runs in a fast-event context, so settling the build (which
    -- notifies waiters and user callbacks) has to be scheduled onto the main loop.
    schedule(function()
      local current = builds[name]
      if not current or current.gen ~= gen or current.state ~= 'running' then return end
      on_timeout(name)
    end)
  end)
end

--- Stop the hard timeout of a build.
---@param name string
function M.disarm_hard_timeout(name)
  local b = builds[name]
  if b and b.hard_timeout then
    close_timer(b.hard_timeout)
    b.hard_timeout = nil
  end
end

--- Wait for a build to settle.
---
--- The event loop is pumped while waiting, so the editor stays responsive.
--- The wait is bounded: it gives up after `timeout_ms`, and the build
--- keeps running. Cancelling the wait does not cancel the build.
---
--- A Ctrl-C ends the wait. vim.wait() does not raise on an interrupt: it
--- returns `false, -2`, so the return value has to be checked, or the loop
--- carries on until the deadline. The build is left running -- the user
--- cancelled the wait, not the build.
---@param name string
---@param timeout_ms number|nil defaults to 30 seconds
---@return boolean ok, string|nil err
function M.wait(name, timeout_ms)
  local b = builds[name]
  if not b then return true, nil end
  if b.state ~= 'pending' and b.state ~= 'running' then
    return b.state == 'ok', b.error
  end

  local deadline = hrtime() + (timeout_ms or 30000) * 1e6
  while true do
    local current = builds[name]
    if not current then return true, nil end
    if current.state ~= 'pending' and current.state ~= 'running' then
      return current.state == 'ok', current.error
    end
    if hrtime() >= deadline then
      return false, 'timed out waiting for the build of ' .. name
    end
    -- vim.wait pumps the event loop, so the build's completion callback
    -- gets to run while the wait is in progress.
    local _, reason = vim.wait(50, function()
      local c = builds[name]
      return c == nil or (c.state ~= 'pending' and c.state ~= 'running')
    end, 10)
    if reason == -2 then
      return false, 'interrupted waiting for the build of ' .. name
    end
  end
end

--- Cancel a pending or running build and reset its state.
---
--- Closes any armed hard-timeout timer, clears the build entry so a fresh
--- build can start immediately, and notifies waiting callbacks that the
--- build was cancelled.
---@param name string
---@param reason? string
---@return boolean cancelled true if a pending or running build was cancelled
function M.cancel(name, reason)
  local b = builds[name]
  if not b or (b.state ~= 'pending' and b.state ~= 'running') then
    return false
  end
  if b.hard_timeout then
    close_timer(b.hard_timeout)
    b.hard_timeout = nil
  end
  builds[name] = nil

  local list = waiters[name]
  waiters[name] = nil
  if list then
    local err = reason or 'build cancelled'
    for i = 1, #list do
      local ok_call, call_err = pcall(list[i], false, err)
      if not ok_call then
        notify('Build callback error for ' .. name .. ': ' .. tostring(call_err),
          vim_log_levels.ERROR)
      end
    end
  end
  return true
end

--- Forget a build's state.
---
--- The state of a finished build is not needed any more, and keeping it
--- for the rest of the session holds onto the output tail.
---@param name string
function M.forget(name)
  local b = builds[name]
  if b and b.hard_timeout then
    close_timer(b.hard_timeout)
  end
  builds[name] = nil
  waiters[name] = nil
end

--------------------------------------------------------------------------------
-- The cross-session lock
--------------------------------------------------------------------------------

--- The lock file for a plugin.
---@param name string
---@return string
local function lock_path(name)
  local safe = tostring(name):match('[^/]+$') or ''
  if safe == '' or safe == '.' or safe == '..' then safe = '_' end
  return get_lock_dir() .. '/' .. safe
end

--- Whether a process is alive.
---
--- `kill(pid, 0)` does not send a signal; it only asks whether the process
--- exists. A process that exists but belongs to another user reports
--- EPERM -- that is still alive, so it counts as alive.
---@param pid number|nil
---@return boolean
function M.pid_is_alive(pid)
  if not pid or pid <= 0 then return false end
  local ok, _, code = kill(pid, 0)
  if ok == 0 then return true end
  -- ESRCH means the process is gone. EPERM means it is there but owned by
  -- someone else. Anything else is treated as alive, so a lock is not
  -- dropped on a transient error.
  return code == 'EPERM'
end

-- How long an empty lock file counts as being written rather than left
-- behind. 'wx' creates the file and the PID is written right after, so a
-- session can read it in between; an empty lock older than this was left
-- by a session that died mid-write.
local EMPTY_LOCK_GRACE_S = 5

--- Whether a lock file names a build that is still running.
---
--- Shared by acquire_lock() and is_locked(), so the two cannot disagree --
--- they used to: is_locked() called an empty lock live, while
--- acquire_lock() called it stale and took it over.
---@param path string
---@return boolean live, number|nil pid
local function lock_is_live(path)
  local fd = fs_open(path, 'r', 438)
  -- The file went away between the failed create and this read: the other
  -- build just finished. Not live; the caller tries the create again.
  if not fd then return false, nil end
  local stat = fs_fstat(fd)
  local content = stat and (fs_read(fd, stat.size, 0) or '') or ''
  fs_close(fd)
  local locked_pid = tonumber(content)
  if locked_pid then
    return M.pid_is_alive(locked_pid), locked_pid
  end
  -- No PID yet: being written right now, or left by a crash mid-write.
  local age = stat and (os.time() - stat.mtime.sec) or math.huge
  return age < EMPTY_LOCK_GRACE_S, nil
end

--- Atomically remove a stale lock file without deleting a live lock that
--- another session may have just created in its place.
---
--- Serializes stale removal behind a short-lived `.reap` lock created with
--- `'wx'`, re-verifies that `path` is still stale, then renames `path` to a
--- unique name before unlinking it.
---@param path string
---@return boolean reaped true if the stale lock was removed (or already gone)
local function reap_stale_lock(path)
  local reap_path = path .. '.reap'
  local my_pid = tostring(os_getpid())
  local reap_fd = fs_open(reap_path, 'wx', 438)
  if not reap_fd then
    -- Another session is already reaping this stale lock, or crashed while
    -- holding the reaper lock.
    if lock_is_live(reap_path) then
      return false
    end
    local stale_reap = reap_path .. '.stale.' .. my_pid .. '.' .. tostring(hrtime())
    if fs_rename(reap_path, stale_reap) then
      pcall(fs_unlink, stale_reap)
    end
    reap_fd = fs_open(reap_path, 'wx', 438)
    if not reap_fd then
      return false
    end
  end
  fs_write(reap_fd, my_pid, 0)
  fs_close(reap_fd)

  local reaped = false
  if not lock_is_live(path) then
    local stale_path = path .. '.stale.' .. my_pid .. '.' .. tostring(hrtime())
    if fs_rename(path, stale_path) then
      pcall(fs_unlink, stale_path)
    end
    reaped = true
  end

  pcall(fs_unlink, reap_path)
  return reaped
end

--- Take the build lock for a plugin.
---
--- The lock holds the PID of the build's child process. A second Neovim
--- session sees the lock, checks that the PID is still alive, and skips
--- the build if it is: two sessions building the same plugin at the same
--- time write into the same directory.
---
--- A lock whose PID is gone is stale -- the session that took it was
--- killed -- and is taken over. The marker is not written in that case,
--- because the orphaned build finished without anyone to record it, so
--- the next check has to build again.
---@param name string
---@param pid number|nil
---@return boolean acquired
function M.acquire_lock(name, pid)
  if held_locks[name] then
    -- This session already holds the lock (for example, a timed-out build
    -- whose child is still terminating during the SIGKILL grace window).
    -- Do not allow a second build in the same session to re-enter it.
    return false
  end

  local path = lock_path(name)

  local dir = get_lock_dir()
  -- Not vim.fn.mkdir: a build waiting on another session's lock retries
  -- from async.sleep(), a fast context, where vim.fn raises.
  mkdir_p(dir)

  -- The lock names a live process from the moment it exists. Before the
  -- child process starts -- and for the whole of a Lua build hook, which
  -- has no child at all -- that process is this Neovim. An empty lock used
  -- to be read as stale by every other session, which took it over.
  pid = pid or os_getpid()

  -- 'wx' creates the file only if it does not exist, so two sessions
  -- cannot both create it. When it exists, it is either live -- another
  -- session's build -- or stale, and a stale one is removed and the create
  -- tried once more.
  for _ = 1, 2 do
    local out = fs_open(path, 'wx', 438)
    if out then
      fs_write(out, tostring(pid), 0)
      fs_close(out)
      held_locks[name] = true
      return true
    end
    if lock_is_live(path) then
      -- Another session is building this plugin right now.
      return false
    end
    -- The process that held the lock is gone. Its orphaned build finished
    -- without anyone to write its marker, so this build goes ahead.
    if not reap_stale_lock(path) then
      return false
    end
  end
  return false
end

--- Release the build lock for a plugin.
---@param name string
function M.release_lock(name)
  held_locks[name] = nil
  pcall(fs_unlink, lock_path(name))
end

--- Record the child process id in a lock that is already held.
---
--- The lock is taken before the child process exists, because the build
--- has to decide whether to start at all. The PID is written once the
--- child is running, so another session can probe it for liveness.
---@param name string
---@param pid number|nil
---@return boolean updated
function M.update_lock_pid(name, pid)
  -- The lock has to be held already. A lock that is not held means another
  -- session owns the build, and writing to it would steal it.
  if not held_locks[name] then return false end
  local path = lock_path(name)
  pid = pid or os_getpid()
  local fd = fs_open(path, 'w', 438)
  if not fd then return false end
  fs_write(fd, tostring(pid), 0)
  fs_close(fd)
  return true
end

--- Whether this session holds the lock for a plugin.
---
--- A lock that was taken without a PID is held too: the build has started
--- but the child process does not exist yet.
---@param name string
---@return boolean
function M.holds_lock(name)
  return held_locks[name] == true
end

--- Whether the plugin is locked by a live build.
---@param name string
---@return boolean
function M.is_locked(name)
  -- A lock this session holds is live by definition: the build is
  -- running, or is about to run.
  if held_locks[name] then return true end
  local path = lock_path(name)
  if not fs_stat(path) then return false end
  return lock_is_live(path)
end

--- List the lock files that are left over, for diagnostics.
---@return string[]
function M.stale_locks()
  local out = {}
  local dir = get_lock_dir()
  local entries = fs_scandir(dir)
  if not entries then return out end
  while true do
    local entry = fs_scandir_next(entries)
    if not entry then break end
    if not entry:find('%.reap$') and not entry:find('%.stale%.') then
      local fd = fs_open(dir .. '/' .. entry, 'r', 438)
      if fd then
        local stat = uv.fs_fstat(fd)
        local content = stat and (uv.fs_read(fd, stat.size, 0) or '') or ''
        fs_close(fd)
        local pid = tonumber(content)
        if pid and not M.pid_is_alive(pid) then
          out[#out + 1] = entry
        end
      end
    end
  end
  return out
end

--- Forget everything.
---
--- For testing.
function M._reset()
  for _, b in pairs(builds) do
    if b.hard_timeout then close_timer(b.hard_timeout) end
  end
  builds = {}
  waiters = {}
  held_locks = {}
end

return M
