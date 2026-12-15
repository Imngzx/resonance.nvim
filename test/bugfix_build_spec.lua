-- Regression tests for build system bug fixes (resonance.builds and resonance.loader.build).

local builds = require('resonance.builds')
local build = require('resonance.loader.build')
local uv = vim.uv

local counter = 0
local function fresh_name(prefix)
  counter = counter + 1
  return prefix .. '-' .. tostring(uv.hrtime()) .. '-' .. counter
end

local function make_temp_dir()
  local dir = vim.fn.tempname()
  vim.fn.mkdir(dir, 'p')
  return dir
end

local function marker_path(name)
  return vim.fn.stdpath('state') .. '/resonance/builds/' .. name
end

local function lock_path(name)
  return vim.fn.stdpath('state') .. '/resonance/locks/' .. name
end

test.run_suite('bugfix: build system', {

  {
    name = 'bug 1: hard timeout on plain Lua build hook returning nil fails and writes no marker',
    fn = function()
      local name = fresh_name('lua-timeout-nil')
      local dir = make_temp_dir()
      local orig_timeout = builds.HARD_TIMEOUT_MS
      builds.HARD_TIMEOUT_MS = 80

      local done = nil
      build.run_build(name, dir, function()
        -- Blocks via vim.wait(fast_only=true), so on_timeout_fast sets
        -- timed_out = true while schedule(on_timeout) is deferred until
        -- :wait() returns. Returning nil must still fail as timed out.
        vim.system({ 'sleep', '0.25' }):wait()
        return nil
      end, 'hash-bug1', function(ok, err)
        done = { ok = ok, err = err }
      end)

      local settled = vim.wait(5000, function() return done ~= nil end, 10)
      builds.HARD_TIMEOUT_MS = orig_timeout
      vim.fn.delete(dir, 'rf')

      test.assert_true(settled, 'build did not settle')
      test.assert_false(done.ok, 'timed-out Lua hook reported success')
      test.assert_true(tostring(done.err):find('timed out', 1, true) ~= nil,
        'expected timeout error, got: ' .. tostring(done.err))
      test.assert_eq(builds.status(name).state, 'failed')
      test.assert_nil(uv.fs_stat(marker_path(name)),
        'success marker was written for a timed-out Lua hook')
      builds.forget(name)
    end,
  },

  {
    name = 'bug 2a: stale scheduled hard-timeout from build #1 does not fire for build #2',
    fn = function()
      local name = fresh_name('stale-gen')
      local stale_fired = 0

      builds.start(name)
      builds.arm_hard_timeout(name, function()
        stale_fired = stale_fired + 1
      end, 20, function()
        -- Before the scheduled on_timeout runs, Build #1 finishes and
        -- Build #2 starts for the same plugin.
        builds.finish(name, true, nil)
        builds.start(name)
      end)

      vim.wait(120)
      test.assert_eq(stale_fired, 0, 'stale scheduled on_timeout fired for build #2')
      test.assert_eq(builds.status(name).state, 'running', 'build #2 was disturbed')
      builds.finish(name, true, nil)
      builds.forget(name)
    end,
  },

  {
    name = 'bug 2b: stale hard-timeout callbacks from build #1 cannot kill build #2 child process',
    fn = function()
      local name = fresh_name('stale-kill')
      local dir = make_temp_dir()
      local orig_arm = builds.arm_hard_timeout
      local captured = {}

      builds.arm_hard_timeout = function(target_name, on_timeout, timeout_ms, on_timeout_fast)
        if target_name == name then
          captured[#captured + 1] = {
            on_timeout = on_timeout,
            on_timeout_fast = on_timeout_fast,
          }
        end
        return orig_arm(target_name, on_timeout, timeout_ms, on_timeout_fast)
      end

      -- Build #1: quick synchronous Lua hook.
      local done1 = nil
      build.run_build(name, dir, function() return nil end, 'hash-1', function(ok, err)
        done1 = { ok = ok, err = err }
      end)
      local ok1 = vim.wait(3000, function() return done1 ~= nil end, 10)
      test.assert_true(ok1 and done1.ok, 'build #1 did not succeed')
      test.assert_true(#captured >= 1, 'did not capture build #1 timeout callbacks')

      -- Build #2: shell command that takes ~150ms.
      local done2 = nil
      build.run_build(name, dir, 'sleep 0.15', 'hash-2', function(ok, err)
        done2 = { ok = ok, err = err }
      end)

      local running2 = vim.wait(2000, function()
        local st = builds.status(name)
        return st ~= nil and st.state == 'running' and st.pid ~= nil
      end, 10)
      test.assert_true(running2, 'build #2 child did not start')

      -- Fire Build #1's stale fast and scheduled timeout callbacks while Build #2 is running.
      captured[1].on_timeout_fast(name)
      captured[1].on_timeout(name)

      local ok2 = vim.wait(3000, function() return done2 ~= nil end, 10)
      builds.arm_hard_timeout = orig_arm
      build.clear_build_marker(name)
      builds.forget(name)
      vim.fn.delete(dir, 'rf')

      test.assert_true(ok2, 'build #2 did not settle')
      test.assert_true(done2.ok, 'build #2 was killed by build #1 stale timeout: ' .. tostring(done2.err))
    end,
  },

  {
    name = 'bug 3: Lua build hook runs on main loop (no E5560) after waiting on another session lock',
    fn = function()
      local name = fresh_name('lock-wait-main-loop')
      local dir = make_temp_dir()
      local orig_poll = build.LOCK_POLL_MS
      build.LOCK_POLL_MS = 20

      -- Simulate another live Neovim session holding the lock.
      local ldir = vim.fn.stdpath('state') .. '/resonance/locks'
      vim.fn.mkdir(ldir, 'p')
      local lpath = lock_path(name)
      vim.fn.writefile({ tostring(uv.os_getpid()) }, lpath)

      -- Release the simulated other session's lock after the build has entered
      -- the async.sleep() poll loop.
      vim.defer_fn(function()
        pcall(uv.fs_unlink, lpath)
      end, 60)

      local api_ok = false
      local done = nil
      build.run_build(name, dir, function()
        -- Both calls raise E5560 if executed in a libuv fast-event context.
        local buf = vim.api.nvim_get_current_buf()
        vim.cmd('')
        api_ok = type(buf) == 'number'
      end, 'hash-bug3', function(ok, err)
        done = { ok = ok, err = err }
      end)

      local settled = vim.wait(5000, function() return done ~= nil end, 10)
      build.LOCK_POLL_MS = orig_poll
      pcall(uv.fs_unlink, lpath)
      build.clear_build_marker(name)
      builds.forget(name)
      vim.fn.delete(dir, 'rf')

      test.assert_true(settled, 'build did not settle after lock release')
      test.assert_true(done.ok, 'Lua hook failed after lock wait: ' .. tostring(done.err))
      test.assert_true(api_ok, 'vim.api call inside Lua hook did not succeed')
    end,
  },

  {
    name = 'bug 4: cancelled Lua hook returning a SystemObj closes child process and does not leak it',
    fn = function()
      local name = fresh_name('cancel-sysobj')
      local dir = make_temp_dir()
      local spawned_pid = nil
      local done = nil

      build.run_build(name, dir, function()
        local obj = vim.system({ 'sleep', '30' })
        spawned_pid = obj.pid
        -- Cancel the build before returning the SystemObj so `settled` is true
        -- when run_build inspects the returned handle.
        build.cancel_build(name, 'cancelled before wait')
        return obj
      end, 'hash-bug4', function(ok, err)
        done = { ok = ok, err = err }
      end)

      local settled = vim.wait(3000, function() return done ~= nil end, 10)
      test.assert_true(settled, 'cancelled build did not settle')
      test.assert_false(done.ok, 'cancelled build reported success')
      test.assert_not_nil(spawned_pid, 'child process was not spawned')

      -- The child process must be closed/killed rather than leaked for 30s.
      local exited = vim.wait(3000, function()
        return not builds.pid_is_alive(spawned_pid)
      end, 20)

      if not exited and spawned_pid then
        pcall(uv.kill, spawned_pid, 9)
      end
      build.clear_build_marker(name)
      builds.forget(name)
      vim.fn.delete(dir, 'rf')

      test.assert_true(exited, 'cancelled Lua hook leaked SystemObj child process pid=' .. tostring(spawned_pid))
    end,
  },

  {
    name = 'bug 5a: read-only is_locked() does not delete a stale lock file',
    fn = function()
      local name = fresh_name('readonly-is-locked')
      local ldir = vim.fn.stdpath('state') .. '/resonance/locks'
      vim.fn.mkdir(ldir, 'p')
      local lpath = lock_path(name)
      vim.fn.writefile({ '999999' }, lpath)

      local locked = builds.is_locked(name)
      local still_there = uv.fs_stat(lpath) ~= nil
      pcall(uv.fs_unlink, lpath)

      test.assert_false(locked, 'stale lock reported as live')
      test.assert_true(still_there, 'read-only is_locked() unlinked the lock file')
    end,
  },

  {
    name = 'bug 5b: atomic stale lock takeover respects active reaper and recovers crashed reaper',
    fn = function()
      local name = fresh_name('atomic-reap')
      local ldir = vim.fn.stdpath('state') .. '/resonance/locks'
      vim.fn.mkdir(ldir, 'p')
      local lpath = lock_path(name)
      local rpath = lpath .. '.reap'

      -- Case 1: Stale lock + live reaper lock held by another session.
      -- acquire_lock must back off and leave the lock files untouched.
      vim.fn.writefile({ '999999' }, lpath)
      vim.fn.writefile({ tostring(uv.os_getpid()) }, rpath)

      local acquired_while_reaping = builds.acquire_lock(name, uv.os_getpid())
      local lpath_intact = uv.fs_stat(lpath) ~= nil
      local rpath_intact = uv.fs_stat(rpath) ~= nil

      test.assert_false(acquired_while_reaping, 'acquired lock while another session held .reap')
      test.assert_true(lpath_intact, 'lock file was deleted while another session held .reap')
      test.assert_true(rpath_intact, 'live .reap file was deleted')

      -- Case 2: Crashed reaper (.reap has a dead PID) is recovered cleanly.
      vim.fn.writefile({ '999999' }, rpath)
      local acquired_after_crash = builds.acquire_lock(name, uv.os_getpid())
      local reap_cleaned = uv.fs_stat(rpath) == nil

      test.assert_true(acquired_after_crash, 'failed to recover stale lock after crashed reaper')
      test.assert_true(reap_cleaned, '.reap file was left behind after takeover')
      test.assert_true(builds.holds_lock(name))

      builds.release_lock(name)
      pcall(uv.fs_unlink, lpath)
      pcall(uv.fs_unlink, rpath)
    end,
  },

  {
    name = 'bug 6: cancel_build keeps cross-session lock until killed child exits',
    fn = function()
      local name = fresh_name('cancel-keeps-lock')
      local dir = make_temp_dir()
      local lpath = lock_path(name)
      local ready_file = dir .. '/ready'
      local done = nil

      -- Spawn a child that traps SIGTERM and waits ~300ms before exiting so
      -- cancel_build() returns while the child is still alive.
      local cmd = string.format(
        "trap 'sleep 0.3; exit 0' TERM; : > %q; while :; do sleep 0.05; done",
        ready_file
      )

      build.run_build(name, dir, cmd, 'hash-bug6', function(ok, err)
        done = { ok = ok, err = err }
      end)

      local started = vim.wait(5000, function()
        return uv.fs_stat(ready_file) ~= nil and builds.holds_lock(name)
      end, 10)
      test.assert_true(started, 'build child did not start and acquire lock')

      local cancelled = build.cancel_build(name, 'cancelled before update')
      local lock_held_immediately = builds.holds_lock(name)
      local lock_file_present = uv.fs_stat(lpath) ~= nil

      -- Lock must be released once the child actually exits.
      local lock_released = vim.wait(5000, function()
        return not builds.holds_lock(name) and uv.fs_stat(lpath) == nil
      end, 20)

      build.clear_build_marker(name)
      builds.forget(name)
      pcall(uv.fs_unlink, lpath)
      vim.fn.delete(dir, 'rf')

      test.assert_true(cancelled, 'cancel_build did not return true')
      test.assert_not_nil(done, 'cancel_build did not invoke on_done')
      test.assert_false(done.ok, 'cancelled build reported ok')
      test.assert_true(lock_held_immediately, 'lock was released before killed child exited')
      test.assert_true(lock_file_present, 'lock file was removed before killed child exited')
      test.assert_true(lock_released, 'lock was not released after killed child exited')
    end,
  },
})

test.print_summary()
