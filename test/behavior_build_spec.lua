-- build ordering
--
-- Part of the resonance.nvim behavioral suite.
--
-- The load flow used to run the plugin's setup() while its build was
-- still going: the plugin's tree was incomplete, and a setup that expects
-- the build's output failed against a half-built tree.
--
-- Run with: nvim --headless -c "luafile test/runner.lua" -c "luafile test/behavior_build_spec.lua" -c "lua test.print_summary()" -c "qall"

local api = vim.api
local h = dofile('test/helpers.lua')
local live = h.live
local make_git_repo = h.make_git_repo

-- The builds module keeps the state of the builds. A test has to start
-- from a clean slate, or it sees the state of the previous test.
--
-- The module is not unloaded: the loader holds a reference to it, so
-- unloading it here would give the test a different instance than the
-- one the loader writes to. The state is cleared instead.
local function reset_builds()
  local builds = require('resonance.builds')
  builds._reset()
  return builds
end

-- A plugin that was built once is not built again: the marker in
-- Resonance's state directory records the commit it was built at, and it
-- outlives the plugin. A test that uses a fixed name therefore passes
-- once and fails on every run after it.
--
-- So every test uses a name of its own, and the marker is removed before
-- the test starts. The name is unique per run as well: two runs in
-- parallel would otherwise share a marker.
local run_id = string.format('%.0f-%d', vim.uv.hrtime(), vim.uv.getpid())

local function fresh_name(label)
  return label .. '-' .. run_id
end

local function clear_marker(name)
  local dir = vim.fn.stdpath('state') .. '/resonance/builds'
  vim.fn.delete(dir .. '/' .. name)
end

test.run_suite('resonance.behavior.build', {

  {
    name = 'build: the setup runs after the build has finished',
    fn = function()
      -- The defect: setup() ran while the build was still in flight. The
      -- plugin was set up against a half-built tree.
      --
      -- The build is a Lua hook, so the test controls it exactly: it
      -- writes an artifact, and the setup checks that the artifact is
      -- there.
      local builds = reset_builds()
      test.stub_pack()

      local plugin = fresh_name('build-order')
      clear_marker(plugin)

      local artifact = vim.fn.tempname()
      vim.fn.delete(artifact)

      local setup_ran = false
      local artifact_at_setup = nil
      local build_ran = false

      _G.resonance.load({
        src = 'https://github.com/test/' .. plugin,
        cmd = 'ResonanceBuildOrder',
        build = function()
          build_ran = true
          local fd = io.open(artifact, 'w')
          fd:write('built')
          fd:close()
        end,
        setup = function()
          setup_ran = true
          artifact_at_setup = vim.uv.fs_stat(artifact) ~= nil
        end,
      })

      -- Nothing has run yet: the plugin is not loaded.
      test.assert_false(setup_ran, 'the setup ran before the plugin was loaded')
      test.assert_false(build_ran, 'the build ran before the plugin was loaded')

      -- Fire the command. The load starts the build and waits for it.
      vim.cmd('ResonanceBuildOrder')
      vim.wait(2000)

      test.assert_true(build_ran, 'the build never ran')
      test.assert_true(setup_ran, 'the setup never ran')
      test.assert_true(artifact_at_setup,
        'the setup ran before the build had finished')

      local status = builds.status(plugin)
      test.assert_not_nil(status, 'the build tracker has no entry for the plugin')
      test.assert_eq(status.state, 'ok')

      clear_marker(plugin)
    end,
  },

  {
    name = 'build: a plugin with no build is set up straight away',
    fn = function()
      reset_builds()
      test.stub_pack()

      local setup_ran = false
      _G.resonance.load({
        src = 'https://github.com/test/' .. fresh_name('no-build'),
        cmd = 'ResonanceNoBuild',
        setup = function() setup_ran = true end,
      })

      vim.cmd('ResonanceNoBuild')
      vim.wait(500)

      test.assert_true(setup_ran, 'the setup never ran')
    end,
  },

  {
    name = 'build: the setup is deferred for an automatic trigger',
    fn = function()
      -- An automatic load -- an event -- does not wait for the build. A
      -- plugin with a 60-second build would freeze the editor on
      -- startup. The setup is deferred until the build is done instead.
      local builds = reset_builds()
      test.stub_pack()

      local plugin = fresh_name('build-defer')
      clear_marker(plugin)

      local setup_ran = false
      _G.resonance.load({
        src = 'https://github.com/test/' .. plugin,
        event = { 'User', pattern = 'ResonanceBuildDefer' },
        build = function() end,
        setup = function() setup_ran = true end,
      })

      local start = vim.uv.hrtime()
      api.nvim_exec_autocmds('User', { pattern = 'ResonanceBuildDefer', modeline = false })
      local elapsed = (vim.uv.hrtime() - start) / 1e6

      -- The trigger returned straight away. The editor is not blocked by
      -- a build it did not ask for.
      test.assert_true(elapsed < 200,
        'the event trigger blocked for ' .. math.floor(elapsed) .. ' ms')

      -- The build is registered for the plugin, and the setup waits for
      -- it.
      vim.wait(1500)
      test.assert_true(setup_ran, 'the deferred setup never ran')
      local status = builds.status(plugin)
      test.assert_not_nil(status, 'the build tracker has no entry for the plugin')
      test.assert_eq(status.state, 'ok')

      clear_marker(plugin)
    end,
  },

  {
    name = 'build: the trigger that fired decides the wait, not the triggers the spec has',
    fn = function()
      -- The check used to be "the spec has cmd or keys". A spec with an
      -- event and a key then blocked the editor when the event loaded it,
      -- although nobody had asked for the plugin.
      local builds = reset_builds()
      test.stub_pack()

      local by_event, by_key = fresh_name('wait-by-event'), fresh_name('wait-by-key')
      clear_marker(by_event)
      clear_marker(by_key)
      local lhs_event = '<Plug>(WaitByEvent' .. run_id:sub(-4) .. ')'
      local lhs_key = '<Plug>(WaitByKey' .. run_id:sub(-4) .. ')'
      local ran = {}

      _G.resonance.load({
        {
          src = 'https://github.com/test/' .. by_event,
          event = { 'User', pattern = 'ResonanceWaitByEvent' },
          keys = { { 'n', lhs_event, function() end } },
          build = 'sleep 0.6',
          setup = function() ran.event = true end,
        },
        {
          src = 'https://github.com/test/' .. by_key,
          event = { 'User', pattern = 'ResonanceWaitByKey' },
          keys = { { 'n', lhs_key, function() end } },
          build = 'sleep 0.6',
          setup = function() ran.key = true end,
        },
      })

      -- The event loads the first one: it must not wait.
      local start = vim.uv.hrtime()
      api.nvim_exec_autocmds('User', { pattern = 'ResonanceWaitByEvent', modeline = false })
      local elapsed = (vim.uv.hrtime() - start) / 1e6
      test.assert_true(elapsed < 300,
        'the event blocked for ' .. math.floor(elapsed) .. ' ms on a spec that also has keys')
      test.assert_eq(ran.event, nil, 'the setup ran while the build was still going')
      vim.wait(3000, function() return ran.event end, 20)
      test.assert_true(ran.event, 'the deferred setup never ran')

      -- The key loads the second one: the user is waiting, so it waits.
      local stub = vim.fn.maparg(lhs_key, 'n', false, true).callback
      test.assert_not_nil(stub, 'the key stub was not mapped')
      start = vim.uv.hrtime()
      stub()
      elapsed = (vim.uv.hrtime() - start) / 1e6
      test.assert_true(ran.key, 'the key returned before the plugin was set up')
      test.assert_true(elapsed >= 400, 'the key did not wait for the build: ' .. math.floor(elapsed) .. ' ms')

      test.assert_eq(builds.status(by_event).state, 'ok')
      test.assert_eq(builds.status(by_key).state, 'ok')
      pcall(vim.keymap.del, 'n', lhs_event)
      pcall(vim.keymap.del, 'n', lhs_key)
      clear_marker(by_event)
      clear_marker(by_key)
    end,
  },

  {
    name = 'build: a command waits for the build of a dependency as well',
    fn = function()
      -- The dependency is loaded on behalf of the user who ran the command.
      -- Its own spec has no command, but the parent's setup runs right
      -- after it and needs it set up.
      reset_builds()
      test.stub_pack()

      local parent, dep = fresh_name('wait-parent'), fresh_name('wait-dep')
      clear_marker(dep)
      local cmd = 'ResonanceWaitParent'
      local order = {}

      _G.resonance.load({
        {
          src = 'https://github.com/test/' .. dep,
          event = { 'User', pattern = 'ResonanceWaitDep' },
          build = 'sleep 0.5',
          setup = function() order[#order + 1] = 'dep' end,
        },
        {
          src = 'https://github.com/test/' .. parent,
          cmd = cmd,
          dependencies = { 'https://github.com/test/' .. dep },
          setup = function()
            order[#order + 1] = 'parent'
            api.nvim_create_user_command(cmd, function() end, {})
          end,
        },
      })

      vim.cmd(cmd)
      test.assert_eq(table.concat(order, ','), 'dep,parent',
        'the dependency was not set up before its parent')
      clear_marker(dep)
    end,
  },

  {
    name = 'build: a failing build does not stop the plugin from being set up',
    fn = function()
      -- A broken build must not leave the plugin unloaded forever. The
      -- setup runs anyway: a plugin with no build artifacts may still be
      -- useful, and the error is reported.
      local builds = reset_builds()
      test.stub_pack()

      local plugin = fresh_name('build-fail')
      clear_marker(plugin)

      local setup_ran = false
      _G.resonance.load({
        src = 'https://github.com/test/' .. plugin,
        cmd = 'ResonanceBuildFail',
        build = function()
          error('the build failed')
        end,
        setup = function() setup_ran = true end,
      })

      -- The failure is reported, not raised: it does not break the load.
      local notices, release = h.with_capture(function()
        vim.cmd('ResonanceBuildFail')
        vim.wait(2000)
      end)
      release()
      local _ = notices

      test.assert_true(setup_ran, 'the setup never ran after a failed build')
      local status = builds.status(plugin)
      test.assert_not_nil(status, 'the build tracker has no entry for the plugin')
      test.assert_eq(status.state, 'failed')

      clear_marker(plugin)
    end,
  },

  {
    name = 'build: in a multi-plugin spec, every member is set up exactly once',
    fn = function()
      -- The defect: the ready members were set up with run_setups(1..last
      -- ready), and the user-initiated path then ran run_setups(1..n) once
      -- the build was done. Every member before the last ready one was
      -- set up twice -- including the built member, the first time while
      -- its build was still running.
      local builds = reset_builds()
      test.stub_pack()

      local built_name = fresh_name('multi-built')
      local plain_name = fresh_name('multi-plain')
      clear_marker(built_name)

      local built = false
      local count = { built = 0, plain = 0 }
      local built_done_at_first_setup = nil

      _G.resonance.load({
        plugin = {
          {
            src = 'https://github.com/test/' .. built_name,
            build = function() built = true end,
            setup = function()
              count.built = count.built + 1
              if built_done_at_first_setup == nil then
                built_done_at_first_setup = built
              end
            end,
          },
          {
            src = 'https://github.com/test/' .. plain_name,
            setup = function() count.plain = count.plain + 1 end,
          },
        },
        cmd = 'ResonanceBuildMulti',
      })

      vim.cmd('ResonanceBuildMulti')
      vim.wait(2000)

      test.assert_eq(count.built, 1, 'the built member was not set up exactly once')
      test.assert_eq(count.plain, 1, 'the plain member was not set up exactly once')
      test.assert_true(built_done_at_first_setup,
        'the built member was set up before its build had finished')
      test.assert_eq(builds.status(built_name).state, 'ok')

      clear_marker(built_name)
    end,
  },

  {
    name = 'build: a deferred setup waits for every build, not only the last',
    fn = function()
      -- The defect: the deferred setups were hooked to the completion of
      -- the last building member only. Builds finish in any order, so a
      -- fast last build set up a member whose own build was still going.
      local builds = reset_builds()
      test.stub_pack()

      local slow = fresh_name('defer-slow')
      local fast = fresh_name('defer-fast')
      clear_marker(slow)
      clear_marker(fast)

      local count = 0
      local slow_state_at_setup = nil

      _G.resonance.load({
        plugin = {
          {
            src = 'https://github.com/test/' .. slow,
            build = 'sleep 0.8',
            setup = function()
              count = count + 1
              local s = builds.status(slow)
              slow_state_at_setup = s and s.state
            end,
          },
          {
            src = 'https://github.com/test/' .. fast,
            build = 'true',
            setup = function() count = count + 1 end,
          },
        },
        event = { 'User', pattern = 'ResonanceBuildDeferAll' },
      })

      vim.api.nvim_exec_autocmds('User', { pattern = 'ResonanceBuildDeferAll' })
      vim.wait(4000, function() return count >= 2 end)
      vim.wait(100)

      test.assert_eq(count, 2, 'the members were not set up exactly once each')
      test.assert_eq(slow_state_at_setup, 'ok',
        'the slow member was set up while its build was still running')

      clear_marker(slow)
      clear_marker(fast)
    end,
  },

  {
    name = 'build: a failed deferred build is reported once',
    fn = function()
      -- The deferred setup reported the failure again, on top of the build's
      -- own report: the same "Build failed" twice.
      reset_builds()
      local stub = test.stub_pack()
      local plugin = fresh_name('build-fail-once')
      clear_marker(plugin)
      local pattern = 'BuildFailOnce' .. string.format('%.0f', vim.uv.hrtime()):sub(-5)
      _G.resonance.load({
        src = 'https://github.com/test/' .. plugin,
        event = { 'User', pattern = pattern },
        build = function() error('the build failed') end,
        setup = function() end,
      })
      local notices = h.capture_and_wait(function()
        api.nvim_exec_autocmds('User', { pattern = pattern })
      end, 1500)
      local n = 0
      for i = 1, #notices do
        if notices[i]:find('Build failed for ' .. plugin, 1, true) then n = n + 1 end
      end
      clear_marker(plugin)
      test.assert_eq(n, 1, 'the build failure was not reported exactly once: ' .. vim.inspect(notices))
    end,
  },

  {
    name = 'build: a build that already failed is not re-run by the lazy load',
    fn = function()
      -- The load started the same failing build again, and a cmd/keys load
      -- waited up to 30 s for it to fail a second time.
      local builds = reset_builds()
      test.stub_pack()
      local plugin = fresh_name('build-failed-before')
      clear_marker(plugin)
      builds.start(plugin)
      builds.finish(plugin, false, 'failed earlier in this session')
      local calls = 0
      local setup_ran = false
      local cmd = 'BuildFailedBefore' .. string.format('%.0f', vim.uv.hrtime()):sub(-5)
      _G.resonance.load({
        src = 'https://github.com/test/' .. plugin,
        cmd = cmd,
        build = function() calls = calls + 1 end,
        setup = function() setup_ran = true end,
      })
      local t0 = vim.uv.hrtime()
      h.capture_and_wait(function() pcall(vim.cmd, cmd) end, 300)
      local waited_ms = (vim.uv.hrtime() - t0) / 1e6
      clear_marker(plugin)
      test.assert_eq(calls, 0, 'the failed build was started again by the lazy load')
      test.assert_true(setup_ran, 'the plugin was not set up after its failed build')
      test.assert_true(waited_ms < 2000, 'the load blocked on the failed build: ' .. waited_ms .. ' ms')
    end,
  },

  {
    name = 'build: a queued build that times out never starts when a slot opens',
    fn = function()
      local builds = reset_builds()
      local build = require('resonance.loader.build')
      local orig_timeout = builds.HARD_TIMEOUT_MS
      local orig_conc = build.concurrency()

      local dir1 = vim.fn.tempname()
      local dir2 = vim.fn.tempname()
      vim.fn.mkdir(dir1, 'p')
      vim.fn.mkdir(dir2, 'p')
      local artifact = dir2 .. '/should-not-exist'
      local p1 = fresh_name('queue-timeout-1')
      local p2 = fresh_name('queue-timeout-2')
      clear_marker(p1)
      clear_marker(p2)

      build.configure({ concurrency = 1, progress = false })
      build.run_build(p1, dir1, 'sleep 0.35', 'hash1')
      vim.wait(50, function() return builds.is_running(p1) end, 5)

      builds.HARD_TIMEOUT_MS = 60
      build.run_build(p2, dir2, 'touch ' .. artifact, 'hash2')

      local timed_out = vim.wait(500, function()
        local st = builds.status(p2)
        return st and st.state == 'failed'
      end, 10)
      builds.HARD_TIMEOUT_MS = orig_timeout

      vim.wait(1000, function()
        local st1 = builds.status(p1)
        return st1 and st1.state == 'ok'
      end, 20)
      vim.wait(100, function() return false end, 20)

      build.configure({ concurrency = orig_conc, progress = true })
      clear_marker(p1)
      clear_marker(p2)

      test.assert_true(timed_out, 'the queued build did not time out')
      test.assert_nil(vim.uv.fs_stat(artifact),
        'the timed-out queued build still executed after the slot opened')
      test.assert_eq(builds.status(p2).state, 'failed')
    end,
  },

  {
    name = 'build: an event load runs dependency setup before parent setup',
    fn = function()
      local builds = reset_builds()
      test.stub_pack()
      local dep = fresh_name('event-dep-order-child')
      local parent = fresh_name('event-dep-order-parent')
      clear_marker(dep)
      clear_marker(parent)

      local order = {}
      local ev_pattern = 'EventDepOrder' .. string.format('%.0f', vim.uv.hrtime()):sub(-5)

      _G.resonance.load({
        src = 'https://github.com/test/' .. dep,
        event = { 'User', pattern = ev_pattern .. 'Unused' },
        build = 'sleep 0.15',
        setup = function() order[#order + 1] = 'child' end,
      })
      _G.resonance.load({
        src = 'https://github.com/test/' .. parent,
        dependencies = { 'https://github.com/test/' .. dep },
        event = { 'User', pattern = ev_pattern },
        setup = function() order[#order + 1] = 'parent' end,
      })

      local t0 = vim.uv.hrtime()
      api.nvim_exec_autocmds('User', { pattern = ev_pattern, modeline = false })
      local callback_ms = (vim.uv.hrtime() - t0) / 1e6

      local done = vim.wait(2000, function() return #order >= 2 end, 20)
      clear_marker(dep)
      clear_marker(parent)

      test.assert_true(callback_ms < 100,
        'event callback blocked waiting for dependency build: ' .. callback_ms .. ' ms')
      test.assert_true(done, 'both setups did not run after dependency build finished')
      test.assert_eq(table.concat(order, ','), 'child,parent',
        'parent setup ran before dependency setup')
    end,
  },

  {
    name = 'build: a command waits for an already-deferred dependency setup',
    fn = function()
      reset_builds()
      test.stub_pack()

      local dep = fresh_name('deferred-dep-wait-child')
      local parent = fresh_name('deferred-dep-wait-parent')
      clear_marker(dep)
      clear_marker(parent)

      local ev_pat = 'DeferredDepWait' .. string.format('%.0f', vim.uv.hrtime()):sub(-5)
      local cmd = 'DeferredDepWaitCmd' .. string.format('%.0f', vim.uv.hrtime()):sub(-5)
      local order = {}
      local cmd_ran = false

      _G.resonance.load({
        {
          src = 'https://github.com/test/' .. dep,
          event = { 'User', pattern = ev_pat },
          build = 'sleep 0.25',
          setup = function() order[#order + 1] = 'dep' end,
        },
        {
          src = 'https://github.com/test/' .. parent,
          cmd = cmd,
          dependencies = { 'https://github.com/test/' .. dep },
          setup = function()
            order[#order + 1] = 'parent'
            api.nvim_create_user_command(cmd, function() cmd_ran = true end, {})
          end,
        },
      })

      -- Load dep via automatic event so its setup is deferred.
      api.nvim_exec_autocmds('User', { pattern = ev_pat, modeline = false })
      test.assert_eq(#order, 0, 'dep setup should still be deferred')

      -- Explicit user command must wait for dep's deferred setup before running parent setup.
      vim.cmd(cmd)
      pcall(api.nvim_del_user_command, cmd)
      clear_marker(dep)
      clear_marker(parent)

      test.assert_true(cmd_ran, 'the real command did not run after waiting for deferred dep')
      test.assert_eq(table.concat(order, ','), 'dep,parent',
        'deferred dependency setup did not finish before parent setup')
    end,
  },

  {
    name = 'build: a dependent loaded while a command waits for the build waits for the setup',
    fn = function()
      -- The defect: the command marks the plugin loaded, then waits for its
      -- build with the event loop running. A timer that loaded a dependent
      -- in that window found the plugin loaded and not pending, and ran the
      -- dependent's setup() before the plugin's own.
      reset_builds()
      test.stub_pack()

      local dep = fresh_name('sync-wait-dep')
      local parent = fresh_name('sync-wait-parent')
      clear_marker(dep)
      clear_marker(parent)

      local suffix = string.format('%.0f', vim.uv.hrtime()):sub(-5)
      local ev_pat = 'SyncWaitDependent' .. suffix
      local cmd = 'SyncWaitDepCmd' .. suffix
      local order = {}

      _G.resonance.load({
        {
          src = 'https://github.com/test/' .. dep,
          cmd = cmd,
          build = 'sleep 0.4',
          setup = function() order[#order + 1] = 'dep' end,
        },
        {
          src = 'https://github.com/test/' .. parent,
          event = { 'User', pattern = ev_pat },
          dependencies = { 'https://github.com/test/' .. dep },
          setup = function() order[#order + 1] = 'parent' end,
        },
      })

      local fired = false
      vim.defer_fn(function()
        fired = true
        api.nvim_exec_autocmds('User', { pattern = ev_pat, modeline = false })
      end, 100)

      pcall(vim.cmd, cmd)
      local done = vim.wait(2000, function() return #order >= 2 end, 20)
      vim.wait(50)
      pcall(api.nvim_del_user_command, cmd)
      clear_marker(dep)
      clear_marker(parent)

      test.assert_true(fired, 'the timer did not fire during the build wait')
      test.assert_true(done, 'both setups did not run: ' .. table.concat(order, ','))
      test.assert_eq(table.concat(order, ','), 'dep,parent',
        'the dependent was set up before the plugin it depends on')

      local setup_mod = require('resonance.loader.setup')
      test.assert_false(setup_mod.is_pending(dep), 'dep pending flag leaked after sync wait')
      test.assert_false(setup_mod.is_pending(parent), 'parent pending flag leaked after setup')
    end,
  },

  {
    name = 'build: timeout during a command wait keeps a mid-wait dependent ordered',
    fn = function()
      local setup_mod = require('resonance.loader.setup')
      local orig_wait_ms = setup_mod.BUILD_WAIT_MS
      reset_builds()
      test.stub_pack()

      local dep = fresh_name('sync-timeout-dep')
      local parent = fresh_name('sync-timeout-parent')
      clear_marker(dep)
      clear_marker(parent)

      local suffix = string.format('%.0f', vim.uv.hrtime()):sub(-5)
      local ev_pat = 'SyncTimeoutDep' .. suffix
      local cmd = 'SyncTimeoutDepCmd' .. suffix
      local order = {}

      _G.resonance.load({
        {
          src = 'https://github.com/test/' .. dep,
          cmd = cmd,
          build = 'sleep 0.4',
          setup = function() order[#order + 1] = 'dep' end,
        },
        {
          src = 'https://github.com/test/' .. parent,
          event = { 'User', pattern = ev_pat },
          dependencies = { 'https://github.com/test/' .. dep },
          setup = function() order[#order + 1] = 'parent' end,
        },
      })

      vim.defer_fn(function()
        api.nvim_exec_autocmds('User', { pattern = ev_pat, modeline = false })
      end, 40)

      setup_mod.BUILD_WAIT_MS = 120
      local _, release = h.with_capture(function() pcall(vim.cmd, cmd) end)
      release()
      setup_mod.BUILD_WAIT_MS = orig_wait_ms

      -- Immediately after timeout, dep must still be pending until its build finishes.
      test.assert_true(setup_mod.is_pending(dep), 'dep pending flag dropped on timeout fallback')

      local done = vim.wait(2000, function() return #order >= 2 end, 20)
      vim.wait(50)
      pcall(api.nvim_del_user_command, cmd)
      clear_marker(dep)
      clear_marker(parent)

      test.assert_true(done, 'both setups did not run after timeout: ' .. table.concat(order, ','))
      test.assert_eq(table.concat(order, ','), 'dep,parent')
      test.assert_false(setup_mod.is_pending(dep), 'dep pending flag leaked after deferred finish')
      test.assert_false(setup_mod.is_pending(parent), 'parent pending flag leaked after finish')
    end,
  },

  {
    name = 'build: a command run while another command waits for its dependency does not stall',
    fn = function()
      -- A second command that depends on the plugin whose command is
      -- waiting cannot wait for it: the outer wait only returns after the
      -- inner one. It defers instead of blocking until its own deadline.
      local setup_mod = require('resonance.loader.setup')
      local orig_wait_ms = setup_mod.BUILD_WAIT_MS
      reset_builds()
      test.stub_pack()

      local dep = fresh_name('nested-wait-dep')
      local parent = fresh_name('nested-wait-parent')
      clear_marker(dep)
      clear_marker(parent)

      local suffix = string.format('%.0f', vim.uv.hrtime()):sub(-5)
      local dep_cmd = 'NestedWaitDepCmd' .. suffix
      local parent_cmd = 'NestedWaitParentCmd' .. suffix
      local order = {}

      _G.resonance.load({
        {
          src = 'https://github.com/test/' .. dep,
          cmd = dep_cmd,
          build = 'sleep 0.3',
          setup = function() order[#order + 1] = 'dep' end,
        },
        {
          src = 'https://github.com/test/' .. parent,
          cmd = parent_cmd,
          dependencies = { 'https://github.com/test/' .. dep },
          setup = function() order[#order + 1] = 'parent' end,
        },
      })

      vim.defer_fn(function() pcall(vim.cmd, parent_cmd) end, 50)

      setup_mod.BUILD_WAIT_MS = 3000
      local t0 = vim.uv.hrtime()
      local _, release = h.with_capture(function() pcall(vim.cmd, dep_cmd) end)
      release()
      local elapsed_ms = (vim.uv.hrtime() - t0) / 1e6
      setup_mod.BUILD_WAIT_MS = orig_wait_ms

      local done = vim.wait(2000, function() return #order >= 2 end, 20)
      vim.wait(50)
      pcall(api.nvim_del_user_command, dep_cmd)
      pcall(api.nvim_del_user_command, parent_cmd)
      clear_marker(dep)
      clear_marker(parent)

      test.assert_true(elapsed_ms < 1500,
        'the nested command blocked until its deadline: ' .. elapsed_ms .. ' ms')
      test.assert_true(done, 'both setups did not run: ' .. table.concat(order, ','))
      test.assert_eq(table.concat(order, ','), 'dep,parent')
    end,
  },

  {
    name = 'build: a command waiting on a deferred dependency falls back on timeout and Ctrl-C',
    fn = function()
      local setup_mod = require('resonance.loader.setup')
      local orig_wait_ms = setup_mod.BUILD_WAIT_MS

      -- 1) Timeout fallback
      reset_builds()
      test.stub_pack()
      local dep1 = fresh_name('deferred-dep-timeout-child')
      local parent1 = fresh_name('deferred-dep-timeout-parent')
      clear_marker(dep1)
      clear_marker(parent1)

      local ev1 = 'DeferredDepTimeout' .. string.format('%.0f', vim.uv.hrtime()):sub(-5)
      local cmd1 = 'DeferredDepTimeoutCmd' .. string.format('%.0f', vim.uv.hrtime()):sub(-5)
      local order1 = {}

      _G.resonance.load({
        {
          src = 'https://github.com/test/' .. dep1,
          event = { 'User', pattern = ev1 },
          build = 'sleep 0.4',
          setup = function() order1[#order1 + 1] = 'dep' end,
        },
        {
          src = 'https://github.com/test/' .. parent1,
          cmd = cmd1,
          dependencies = { 'https://github.com/test/' .. dep1 },
          setup = function() order1[#order1 + 1] = 'parent' end,
        },
      })

      api.nvim_exec_autocmds('User', { pattern = ev1, modeline = false })
      setup_mod.BUILD_WAIT_MS = 60
      local ran_sync_1 = nil
      local notices1, release1 = h.with_capture(function()
        pcall(vim.cmd, cmd1)
        ran_sync_1 = #order1
        vim.wait(100)
      end)
      release1()
      setup_mod.BUILD_WAIT_MS = orig_wait_ms

      local done1 = vim.wait(2000, function() return #order1 >= 2 end, 20)
      clear_marker(dep1)
      clear_marker(parent1)

      test.assert_eq(ran_sync_1, 0, 'parent setup should have deferred after timeout')
      test.assert_true(h.noticed(notices1, dep1),
        'timeout fallback did not notify about pending dep: ' .. vim.inspect(notices1))
      test.assert_true(done1, 'deferred parent setup never ran after dep finished')
      test.assert_eq(table.concat(order1, ','), 'dep,parent')

      -- 2) Ctrl-C (-2) interrupt fallback
      reset_builds()
      test.stub_pack()
      local dep2 = fresh_name('deferred-dep-int-child')
      local parent2 = fresh_name('deferred-dep-int-parent')
      clear_marker(dep2)
      clear_marker(parent2)

      local ev2 = 'DeferredDepInt' .. string.format('%.0f', vim.uv.hrtime()):sub(-5)
      local cmd2 = 'DeferredDepIntCmd' .. string.format('%.0f', vim.uv.hrtime()):sub(-5)
      local order2 = {}

      _G.resonance.load({
        {
          src = 'https://github.com/test/' .. dep2,
          event = { 'User', pattern = ev2 },
          build = 'sleep 0.3',
          setup = function() order2[#order2 + 1] = 'dep' end,
        },
        {
          src = 'https://github.com/test/' .. parent2,
          cmd = cmd2,
          dependencies = { 'https://github.com/test/' .. dep2 },
          setup = function() order2[#order2 + 1] = 'parent' end,
        },
      })

      api.nvim_exec_autocmds('User', { pattern = ev2, modeline = false })
      local orig_vim_wait = vim.wait
      local ran_sync_2 = nil
      local notices2, release2 = h.with_capture(function()
        vim.wait = function() return false, -2 end
        local ok, err = pcall(vim.cmd, cmd2)
        vim.wait = orig_vim_wait
        ran_sync_2 = #order2
        vim.wait(100)
        if not ok then error(err) end
      end)
      release2()
      vim.wait = orig_vim_wait

      local done2 = vim.wait(2000, function() return #order2 >= 2 end, 20)
      clear_marker(dep2)
      clear_marker(parent2)

      test.assert_eq(ran_sync_2, 0, 'parent setup should have deferred after Ctrl-C interrupt')
      test.assert_true(h.noticed(notices2, dep2),
        'interrupt fallback did not notify about pending dep: ' .. vim.inspect(notices2))
      test.assert_true(done2, 'deferred parent setup never ran after Ctrl-C interrupt')
      test.assert_eq(table.concat(order2, ','), 'dep,parent')
    end,
  },

  {
    name = 'build: utils.mkdir_p creates nested directories with backslash separators',
    fn = function()
      local utils = require('resonance.utils')
      local base = vim.fn.tempname()
      local nested_backslash = base .. '\\sub1\\sub2'
      local ok = utils.mkdir_p(nested_backslash)
      test.assert_true(ok, 'mkdir_p failed on backslash path')
      test.assert_not_nil(vim.uv.fs_stat(base .. '/sub1/sub2'),
        'mkdir_p did not create nested directories')
    end,
  },

  {
    name = 'build: deferred setup replays triggering read events after build completes',
    fn = function()
      reset_builds()
      test.stub_pack()
      local loader = live().loader

      local plugin = fresh_name('deferred-replay-own')
      clear_marker(plugin)

      local file = vim.fn.tempname() .. '.lua'
      vim.fn.writefile({ 'x = 1' }, file)
      local setup_ran = false
      local hits = {}

      _G.resonance.load({
        src = 'https://github.com/test/' .. plugin,
        event = { 'FileType', pattern = 'lua' },
        build = 'sleep 0.2',
        setup = function()
          setup_ran = true
          local group = h.scratch_group('ResonanceDeferredReplayOwn')
          api.nvim_create_autocmd('FileType', {
            group = group,
            pattern = 'lua',
            callback = function(a) hits[#hits + 1] = 'FileType ' .. a.buf end,
          })
          api.nvim_create_autocmd('BufReadPost', {
            group = group,
            callback = function(a) hits[#hits + 1] = 'BufReadPost ' .. a.buf end,
          })
        end,
      })

      vim.cmd.edit(file)
      local buf = api.nvim_get_current_buf()

      -- While the build is still running, neither setup() nor replay should have run.
      test.assert_false(setup_ran, 'setup ran before background build completed')
      test.assert_eq(#hits, 0, 'autocmds fired before deferred setup ran')
      local state = loader._internal.plugin_state[plugin]
      test.assert_false(state and state.replay_done,
        'plugin was marked replay_done before deferred setup ran')
      test.assert_false(loader.specs[plugin] and loader.specs[plugin]._replay_done,
        'retained spec was marked _replay_done before deferred setup ran')

      local done = vim.wait(3000, function() return #hits >= 2 end, 20)
      vim.cmd('bwipeout!')
      clear_marker(plugin)

      test.assert_true(done, 'deferred setup autocmds never fired: ' .. vim.inspect(hits))
      test.assert_true(setup_ran, 'deferred setup never ran')
      test.assert_true(vim.deep_equal(hits, { 'BufReadPost ' .. buf, 'FileType ' .. buf }),
        'deferred setup handlers saw ' .. vim.inspect(hits))
      test.assert_true(state and state.replay_done,
        'plugin was not marked replay_done after deferred replay')
      test.assert_true(loader.specs[plugin] and loader.specs[plugin]._replay_done,
        'retained spec was not marked _replay_done after deferred replay')
    end,
  },

  {
    name = 'build: deferred replay does not re-fire a group that loaded during the build',
    fn = function()
      -- The defect: the deferred replay used the snapshot taken before A's
      -- build. B, loaded by the same FileType during the build window,
      -- replayed its own groups for the buffer then; A's deferred replay
      -- saw B's groups as new and fired BufReadPost and FileType for them
      -- a second time.
      reset_builds()
      test.stub_pack()

      local a = fresh_name('deferred-snap-a')
      local b = fresh_name('deferred-snap-b')
      clear_marker(a)
      clear_marker(b)

      local file = vim.fn.tempname() .. '.lua'
      vim.fn.writefile({ 'x = 1' }, file)
      local a_hits = {}
      local b_hits = {}

      -- A is registered first, so its FileType trigger runs (and takes its
      -- snapshot) before B has loaded.
      _G.resonance.load({
        {
          src = 'https://github.com/test/' .. a,
          event = { 'FileType', pattern = 'lua' },
          build = 'sleep 0.3',
          setup = function()
            local group = h.scratch_group('ResonanceDeferredSnapA')
            api.nvim_create_autocmd('BufReadPost', {
              group = group,
              callback = function(ev) a_hits[#a_hits + 1] = 'BufReadPost ' .. ev.buf end,
            })
          end,
        },
        {
          src = 'https://github.com/test/' .. b,
          event = { 'FileType', pattern = 'lua' },
          setup = function()
            local group = h.scratch_group('ResonanceDeferredSnapB')
            api.nvim_create_autocmd('BufReadPost', {
              group = group,
              callback = function(ev) b_hits[#b_hits + 1] = 'BufReadPost ' .. ev.buf end,
            })
            api.nvim_create_autocmd('FileType', {
              group = group,
              pattern = 'lua',
              callback = function(ev) b_hits[#b_hits + 1] = 'FileType ' .. ev.buf end,
            })
          end,
        },
      })

      vim.cmd.edit(file)
      local buf = api.nvim_get_current_buf()
      local b_early = vim.deepcopy(b_hits)

      local done = vim.wait(3000, function() return #a_hits >= 1 end, 20)
      -- Let anything the deferred replay scheduled run.
      vim.wait(100)
      vim.cmd('bwipeout!')
      clear_marker(a)
      clear_marker(b)

      local expected_b = { 'BufReadPost ' .. buf, 'FileType ' .. buf }
      test.assert_true(vim.deep_equal(b_early, expected_b),
        'B did not see the read during the build: ' .. vim.inspect(b_early))
      test.assert_true(done, 'A deferred setup handler never fired')
      test.assert_true(vim.deep_equal(a_hits, { 'BufReadPost ' .. buf }),
        'A handlers saw ' .. vim.inspect(a_hits))
      test.assert_true(vim.deep_equal(b_hits, expected_b),
        'B handlers fired again on the deferred replay: ' .. vim.inspect(b_hits))
    end,
  },

  {
    name = 'build: parent deferred on pending dependency replays triggering event after setup',
    fn = function()
      reset_builds()
      test.stub_pack()
      local loader = live().loader

      local dep = fresh_name('deferred-replay-dep')
      local parent = fresh_name('deferred-replay-parent')
      clear_marker(dep)
      clear_marker(parent)

      local file = vim.fn.tempname() .. '.txt'
      vim.fn.writefile({ 'hello' }, file)
      local hits = {}
      local order = {}

      _G.resonance.load({
        {
          src = 'https://github.com/test/' .. dep,
          build = 'sleep 0.2',
          setup = function() order[#order + 1] = 'dep' end,
        },
        {
          src = 'https://github.com/test/' .. parent,
          event = 'BufReadPost',
          dependencies = { 'https://github.com/test/' .. dep },
          setup = function()
            order[#order + 1] = 'parent'
            local group = h.scratch_group('ResonanceDeferredReplayParent')
            api.nvim_create_autocmd('BufReadPost', {
              group = group,
              callback = function(a) hits[#hits + 1] = a.buf end,
            })
          end,
        },
      })

      vim.cmd.edit(file)
      local buf = api.nvim_get_current_buf()

      local state = loader._internal.plugin_state[parent]
      test.assert_false(state and state.replay_done,
        'parent was marked replay_done before pending dep settled')
      test.assert_eq(#hits, 0, 'parent autocmd fired before deferred setup')

      local done = vim.wait(3000, function() return #hits >= 1 end, 20)
      vim.cmd('bwipeout!')
      clear_marker(dep)
      clear_marker(parent)

      test.assert_true(done, 'parent autocmd never fired after deferred dep setup')
      test.assert_eq(table.concat(order, ','), 'dep,parent',
        'dependency did not set up before parent')
      test.assert_true(vim.deep_equal(hits, { buf }),
        'parent BufReadPost handler saw ' .. vim.inspect(hits))
      test.assert_true(state and state.replay_done,
        'parent was not marked replay_done after deferred replay')
    end,
  },

  {
    name = 'build: deferred replay skips cleanly when triggering buffer is wiped before build finishes',
    fn = function()
      reset_builds()
      test.stub_pack()
      local loader = live().loader

      local plugin = fresh_name('deferred-replay-wiped')
      clear_marker(plugin)

      local buf = api.nvim_create_buf(false, true)
      local setup_ran = false
      local hits = 0

      _G.resonance.load({
        src = 'https://github.com/test/' .. plugin,
        event = 'BufReadPost',
        build = 'sleep 0.2',
        setup = function()
          setup_ran = true
          local group = h.scratch_group('ResonanceDeferredReplayWiped')
          api.nvim_create_autocmd('BufReadPost', {
            group = group,
            callback = function() hits = hits + 1 end,
          })
        end,
      })

      local notices, release = h.with_capture(function()
        api.nvim_exec_autocmds('BufReadPost', { buf = buf, modeline = false })
        api.nvim_buf_delete(buf, { force = true })
        vim.wait(3000, function() return setup_ran end, 20)
        vim.wait(100)
      end)
      release()
      clear_marker(plugin)

      test.assert_true(setup_ran, 'deferred setup never ran after buffer wipe')
      test.assert_eq(hits, 0, 'autocmd fired for a wiped buffer')
      test.assert_false(h.noticed(notices, 'error'),
        'deferred replay notified an error on wiped buffer: ' .. vim.inspect(notices))
      local state = loader._internal.plugin_state[plugin]
      test.assert_true(state and state.replay_done,
        'plugin was not marked replay_done after deferred completion')
    end,
  },

})

test.print_summary()
