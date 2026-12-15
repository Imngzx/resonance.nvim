-- Tests for resonance.ui modules
-- Run with: nvim --headless -c "luafile test/runner.lua" -c "luafile test/ui_spec.lua" -c "lua test.print_summary()" -c "qall"

local ui = require('resonance.ui')
local state = require('resonance.ui.state')
local actions = require('resonance.ui.actions')
local render = require('resonance.ui.render')
local utils = require('resonance.utils')

local h = dofile('test/helpers.lua')
-- Re-require inside a test: the runner clears package.loaded between tests.
local live = h.live

-- The notifications reported while fn runs.
local function with_capture(fn)
  return h.capture_and_wait(fn, 0)
end

test.run_suite('resonance.ui', {

  {
    name = 'state: initial state valid',
    fn = function()
      test.assert_not_nil(state.state)
      test.assert_eq(type(state.state), 'table')
    end,
  },

  {
    name = 'state: is_valid returns false before open',
    fn = function()
      test.assert_false(state.is_valid())
    end,
  },

  {
    name = 'state: plugin_at_cursor returns nil before open',
    fn = function()
      test.assert_nil(state.plugin_at_cursor())
    end,
  },

  {
    name = 'actions: update_plugins clears pending state after update',
    fn = function()
      -- Stub pack.update: a real update would mutate the installed plugin tree.
      local l = live()
      local update_called = false
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          update = function()
            update_called = true
            return true
          end,
          get = function()
            return {}
          end,
        }
      end

      l.state.state.info = { total = 0, loaded = 0, plugins = { name = {}, path = {} } }
      l.state.state.updates = { ['some-plugin'] = { 'abc1234 some commit' } }
      l.state.state.updating = false

      with_capture(function()
        l.actions.update_plugins({ 'some-plugin' })
      end)
      vim.wait(1000)

      l.utils.get_pack = orig_get_pack

      test.assert_true(update_called)
      test.assert_false(l.state.state.updating)
      test.assert_nil(l.state.state.updates['some-plugin'])
    end,
  },

  {
    name = 'actions: update_plugins ignores empty name list',
    fn = function()
      local l = live()
      l.state.state.updating = false
      local notices = with_capture(function()
        l.actions.update_plugins({})
      end)
      test.assert_eq(#notices, 0)
      test.assert_false(l.state.state.updating)
    end,
  },

  {
    name = 'actions: update_plugins is a no-op while already updating',
    fn = function()
      local l = live()
      l.state.state.updating = true
      local notices = with_capture(function()
        l.actions.update_plugins({ 'resonance.nvim' })
      end)
      test.assert_eq(#notices, 0)
      l.state.state.updating = false
    end,
  },

  {
    name = 'actions: update_plugins passes offline = true when all names are pending',
    fn = function()
      local l = live()
      local captured_opts = nil
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          update = function(_, opts)
            captured_opts = opts
            return true
          end,
          get = function() return {} end,
        }
      end

      l.state.state.info = { total = 0, loaded = 0, plugins = { name = {}, path = {} } }
      l.state.state.updates = {
        ['plug-a'] = { 'abc1234 feat: a' },
        ['plug-b'] = { 'def5678 feat: b' },
      }
      l.state.state.updating = false

      with_capture(function()
        l.actions.update_plugins({ 'plug-a', 'plug-b' })
      end)
      vim.wait(500, function() return captured_opts ~= nil end, 10)

      l.utils.get_pack = orig_get_pack

      test.assert_not_nil(captured_opts)
      test.assert_true(captured_opts.force)
      test.assert_true(captured_opts.offline)
    end,
  },

  {
    name = 'actions: update_plugins passes offline = false when a name is not pending',
    fn = function()
      local l = live()
      local captured_opts = nil
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          update = function(_, opts)
            captured_opts = opts
            return true
          end,
          get = function() return {} end,
        }
      end

      l.state.state.info = { total = 0, loaded = 0, plugins = { name = {}, path = {} } }
      l.state.state.updates = {}
      l.state.state.updating = false

      with_capture(function()
        l.actions.update_plugins({ 'plug-a' })
      end)
      vim.wait(500, function() return captured_opts ~= nil end, 10)

      l.utils.get_pack = orig_get_pack

      test.assert_not_nil(captured_opts)
      test.assert_true(captured_opts.force)
      test.assert_false(captured_opts.offline)
    end,
  },

  {
    name = 'actions: update_plugins passes offline = false for a mixed list',
    fn = function()
      local l = live()
      local captured_opts = nil
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          update = function(_, opts)
            captured_opts = opts
            return true
          end,
          get = function() return {} end,
        }
      end

      l.state.state.info = { total = 0, loaded = 0, plugins = { name = {}, path = {} } }
      l.state.state.updates = { ['plug-a'] = { 'abc1234 feat: a' } }
      l.state.state.updating = false

      with_capture(function()
        l.actions.update_plugins({ 'plug-a', 'plug-b' })
      end)
      vim.wait(500, function() return captured_opts ~= nil end, 10)

      l.utils.get_pack = orig_get_pack

      test.assert_not_nil(captured_opts)
      test.assert_true(captured_opts.force)
      test.assert_false(captured_opts.offline)
    end,
  },

  {
    name = 'actions: update_plugins respects explicit opts.offline override',
    fn = function()
      local l = live()
      local calls = {}
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          update = function(_, opts)
            calls[#calls + 1] = opts
            return true
          end,
          get = function() return {} end,
        }
      end

      l.state.state.info = { total = 0, loaded = 0, plugins = { name = {}, path = {} } }
      l.state.state.updates = { ['plug-a'] = { 'abc1234 feat: a' } }
      l.state.state.updating = false

      -- Force online even when pending.
      with_capture(function()
        l.actions.update_plugins({ 'plug-a' }, { offline = false })
      end)
      vim.wait(500, function() return #calls == 1 and not l.state.state.updating end, 10)

      -- Force offline even when not pending.
      with_capture(function()
        l.actions.update_plugins({ 'plug-b' }, { offline = true })
      end)
      vim.wait(500, function() return #calls == 2 and not l.state.state.updating end, 10)

      l.utils.get_pack = orig_get_pack

      test.assert_eq(#calls, 2)
      test.assert_false(calls[1].offline)
      test.assert_true(calls[2].offline)
    end,
  },

  {
    name = 'actions: update_plugins forwards opts.target = lockfile',
    fn = function()
      local l = live()
      local calls = {}
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          update = function(names, opts)
            calls[#calls + 1] = { names = names, opts = opts }
            return true
          end,
          get = function() return {} end,
        }
      end

      l.state.state.info = { total = 0, loaded = 0, plugins = { name = {}, path = {} } }
      l.state.state.updates = {}
      l.state.state.updating = false

      local notices = with_capture(function()
        l.actions.update_plugins({ 'plug-a' }, { target = 'lockfile' })
      end)
      vim.wait(500, function() return #calls == 1 and not l.state.state.updating end, 10)
      vim.wait(50, function() return false end, 10)

      -- Default call omits target.
      with_capture(function()
        l.actions.update_plugins({ 'plug-a' })
      end)
      vim.wait(500, function() return #calls == 2 and not l.state.state.updating end, 10)

      l.utils.get_pack = orig_get_pack

      test.assert_eq(#calls, 2)
      test.assert_eq(calls[1].names[1], 'plug-a')
      test.assert_eq(calls[1].opts.target, 'lockfile')
      test.assert_true(calls[1].opts.force)
      test.assert_nil(calls[2].opts.target)
      test.assert_contains(table.concat(notices, '\n'), 'Restoring plug-a to lockfile')
    end,
  },

  {
    name = 'ui: C key restores plugin under cursor to lockfile',
    fn = function()
      local l = live()
      local ui = require('resonance.ui')
      local orig_update = l.actions.update_plugins
      local received = {}
      l.actions.update_plugins = function(names, opts)
        received[#received + 1] = { names = names, opts = opts }
      end

      ui.open({ border = 'rounded', title = 'Test', width = 0.6, height = 0.6, backdrop = 0 })
      local buf = l.state.state.buf
      local win = l.state.state.win
      test.assert_not_nil(buf)
      test.assert_not_nil(win)

      l.state.state.info = {
        total = 1,
        loaded = 1,
        plugins = {
          name = { 'some-plugin' },
          type = { 'opt' },
          path = { '/tmp/some-plugin' },
          loaded = { true },
          disabled = { false },
          trigger = { 'event' },
        },
        load_times = {},
      }
      require('resonance.ui.render').render()

      -- Find the keymap callback for C on the panel buffer.
      local maps = vim.api.nvim_buf_get_keymap(buf, 'n')
      local restore_cb = nil
      for i = 1, #maps do
        if maps[i].lhs == 'C' then
          restore_cb = maps[i].callback
          break
        end
      end
      test.assert_not_nil(restore_cb, 'C keymap was not bound')

      -- On a non-plugin line (line 1 header), C does nothing.
      vim.api.nvim_win_set_cursor(win, { 1, 0 })
      restore_cb()
      test.assert_eq(#received, 0)

      -- On the plugin line, C calls update_plugins({ name }, { target = 'lockfile' }).
      local target_line = l.state.state.name_to_line['some-plugin']
      test.assert_not_nil(target_line, 'expected plugin row for some-plugin')
      vim.api.nvim_win_set_cursor(win, { target_line, 0 })
      restore_cb()

      l.actions.update_plugins = orig_update
      if vim.api.nvim_win_is_valid(win) then
        vim.api.nvim_win_close(win, true)
      end

      test.assert_eq(#received, 1)
      test.assert_eq(received[1].names[1], 'some-plugin')
      test.assert_eq(received[1].opts and received[1].opts.target or nil, 'lockfile')
    end,
  },

  {
    name = 'render: disabled plugin with pending update or fetch error appears in its status section',
    fn = function()
      local l = live()
      l.state.state.buf = vim.api.nvim_create_buf(false, true)
      l.state.state.win = vim.api.nvim_get_current_win()
      l.state.state.win_width = 100
      l.state.state.view_mode = 'list'
      l.state.state.info = {
        total = 3,
        loaded = 0,
        plugins = {
          name = { 'fzf-pending', 'fzf-failed', 'fzf-clean' },
          type = { 'opt', 'opt', 'opt' },
          path = { '/tmp/fzf-pending', '/tmp/fzf-failed', '/tmp/fzf-clean' },
          loaded = { false, false, false },
          disabled = { true, true, true },
          trigger = { 'cmd', 'cmd', 'cmd' },
        },
        load_times = {},
      }
      l.state.state.updates = {
        ['fzf-pending'] = { 'abc1234 feat: update fzf' },
      }
      l.state.state.fetch_errors = {
        ['fzf-failed'] = 'network error',
      }
      l.state.state.expanded = { ['fzf-pending'] = true }

      require('resonance.ui.render').render()

      local text = table.concat(vim.api.nvim_buf_get_lines(l.state.state.buf, 0, -1, false), '\n')
      test.assert_contains(text, 'Updates Available (1)')
      test.assert_contains(text, 'abc1234 feat: update fzf')
      test.assert_contains(text, 'disabled(cond)')
      test.assert_contains(text, 'Fetch Failed (1)')
      test.assert_contains(text, 'network error')
      test.assert_contains(text, 'disabled: 3')
    end,
  },

  {
    name = 'actions: uninstall_plugin declines when confirm is rejected',
    fn = function()
      local orig_confirm = vim.fn.confirm
      -- actions.lua captures vim.fn.confirm at module load, so stub before
      -- requiring it.
      vim.fn.confirm = function() return 2 end -- 'No'
      local l = live()

      -- Stub pack.del: a real delete would remove an installed plugin.
      local del_called = false
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          del = function()
            del_called = true
            return true
          end,
        }
      end

      local notices = with_capture(function()
        l.actions.uninstall_plugin('resonance.nvim')
      end)
      vim.fn.confirm = orig_confirm
      l.utils.get_pack = orig_get_pack

      test.assert_false(del_called)
      -- No uninstall notification should have been emitted.
      for i = 1, #notices do
        test.assert_not_contains(notices[i], 'Uninstalling')
      end
    end,
  },

  {
    name = 'actions: uninstall_plugin ignores nil name',
    fn = function()
      local orig_confirm = vim.fn.confirm
      local confirm_called = false
      vim.fn.confirm = function()
        confirm_called = true
        return 2
      end
      local l = live()

      with_capture(function()
        l.actions.uninstall_plugin(nil)
      end)
      vim.fn.confirm = orig_confirm

      test.assert_false(confirm_called)
    end,
  },

  {
    name = 'actions: uninstall_plugin deletes when confirm is accepted',
    fn = function()
      local orig_confirm = vim.fn.confirm
      vim.fn.confirm = function() return 1 end -- 'Yes'
      local l = live()

      local deleted_name = nil
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          del = function(names)
            deleted_name = names[1]
            return true
          end,
        }
      end

      with_capture(function()
        l.actions.uninstall_plugin('some-plugin')
      end)
      vim.fn.confirm = orig_confirm
      l.utils.get_pack = orig_get_pack

      test.assert_eq(deleted_name, 'some-plugin')
    end,
  },

  {
    name = 'actions: check_updates_network clears stale pending state',
    fn = function()
      local l = live()
      -- Use an empty plugin list so no real git fetch is issued.
      l.state.state.info = { total = 0, loaded = 0, plugins = { name = {}, path = {} } }
      l.state.state.updates = { ['stale-plugin'] = { 'deadbeef old commit' } }
      l.state.state.checking = false

      l.actions.check_updates_network()
      -- The stale entry must be dropped synchronously, before any fetch.
      test.assert_nil(l.state.state.updates['stale-plugin'])
      test.assert_true(l.state.state.checking)

      l.state.state.checking = false
    end,
  },

  {
    name = 'actions: check_updates_network detects pending updates',
    fn = function()
      -- Build a real git repo so `git log rev..rev_to` yields a commit.
      local dir = '/tmp/resonance_pending_' .. os.time()
      vim.fn.mkdir(dir, 'p')
      vim.fn.system({ 'git', 'init', '-q', dir })
      vim.fn.system({ 'git', '-C', dir, 'config', 'user.email', 't@t.t' })
      vim.fn.system({ 'git', '-C', dir, 'config', 'user.name', 't' })
      vim.fn.system({ 'git', '-C', dir, 'commit', '-q', '--allow-empty', '-m', 'first' })
      local rev = vim.trim(vim.fn.system({ 'git', '-C', dir, 'rev-parse', 'HEAD' }))
      vim.fn.system({ 'git', '-C', dir, 'commit', '-q', '--allow-empty', '-m', 'second' })
      local rev_to = vim.trim(vim.fn.system({ 'git', '-C', dir, 'rev-parse', 'HEAD' }))

      -- Re-require after the runner reset so we share the live module tables.
      local l = live()

      -- Stub vim.pack.get to report a plugin whose rev differs from rev_to.
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          get = function()
            return {
              {
                rev = rev,
                rev_to = rev_to,
                path = dir,
                spec = { name = 'pending-plugin' },
              },
            }
          end,
        }
      end

      l.state.state.info = { total = 1, loaded = 0, plugins = { name = { 'pending-plugin' }, path = { dir } } }
      l.state.state.updates = {}
      l.state.state.checking = false

      l.actions.check_updates_network()
      vim.wait(2000)

      l.utils.get_pack = orig_get_pack

      test.assert_true(l.state.state.updates['pending-plugin'] ~= nil)
      test.assert_true(#l.state.state.updates['pending-plugin'] > 0)
      test.assert_contains(l.state.state.updates['pending-plugin'][1], 'second')

      l.state.state.checking = false
      vim.fn.delete(dir, 'rf')
    end,
  },

  {
    name = 'actions: check_updates_network ignores up-to-date plugins',
    fn = function()
      local dir = '/tmp/resonance_current_' .. os.time()
      vim.fn.mkdir(dir, 'p')
      vim.fn.system({ 'git', 'init', '-q', dir })
      vim.fn.system({ 'git', '-C', dir, 'config', 'user.email', 't@t.t' })
      vim.fn.system({ 'git', '-C', dir, 'config', 'user.name', 't' })
      vim.fn.system({ 'git', '-C', dir, 'commit', '-q', '--allow-empty', '-m', 'only' })
      local rev = vim.trim(vim.fn.system({ 'git', '-C', dir, 'rev-parse', 'HEAD' }))

      -- Re-require after the runner reset so we share the live module tables.
      local l = live()

      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          get = function()
            return { { rev = rev, rev_to = rev, path = dir, spec = { name = 'current-plugin' } } }
          end,
        }
      end

      l.state.state.info = { total = 1, loaded = 0, plugins = { name = { 'current-plugin' }, path = { dir } } }
      l.state.state.updates = {}
      l.state.state.checking = false

      l.actions.check_updates_network()
      vim.wait(2000)

      l.utils.get_pack = orig_get_pack

      test.assert_nil(l.state.state.updates['current-plugin'])

      l.state.state.checking = false
      vim.fn.delete(dir, 'rf')
    end,
  },

  {
    name = 'actions: check_updates_network is a no-op while already checking',
    fn = function()
      local l = live()
      l.state.state.checking = true
      local notices = with_capture(function()
        l.actions.check_updates_network()
      end)
      test.assert_eq(#notices, 0)
      l.state.state.checking = false
    end,
  },

  {
    name = 'actions: check_updates_network reports whether it started a check',
    fn = function()
      -- The `r` keymap needs to know whether the call actually started a
      -- check, so it can notify once instead of on every press.
      local l = live()
      -- An empty plugin list keeps the check from issuing any real fetch.
      l.state.state.info = { total = 0, loaded = 0, plugins = { name = {}, path = {} } }
      l.state.state.checking = false

      local first = l.actions.check_updates_network()
      test.assert_true(first)

      -- A second press while the first check is running must report that it
      -- did NOT start a check, so the keymap stays quiet.
      local second = l.actions.check_updates_network()
      test.assert_false(second)

      l.state.state.checking = false
    end,
  },

  {
    name = 'ui: the r key notifies once and stays inert while checking',
    fn = function()
      -- Hold the check open so the second press lands while the first is
      -- still in flight. That is the real scenario: the network check takes
      -- seconds, and the user can press `r` again in the meantime.
      --
      -- The spawner never calls back, so the fetch never completes and the
      -- check stays in flight.
      local hold = function() end
      h.with_system(hold, function(l)
        local ok, err = pcall(function()
          require('resonance.ui').open({
            border = 'rounded',
            title = 'test',
            width = 0.5,
            height = 0.5,
            backdrop = 0,
          })
          vim.wait(100)

          -- One plugin with a path, so a fetch is actually started.
          l.state.state.info = {
            total = 1,
            loaded = 0,
            plugins = {
              name = { 'some-plugin' },
              type = { 'opt' },
              path = { '/tmp' },
              loaded = { true },
              trigger = { 'event' },
            },
          }
          l.state.state.checking = false

          local notices = with_capture(function()
            -- Drive the keymap the way the user does. The keymap is
            -- buffer-local, so feed the key to the UI buffer.
            local buf = l.state.state.buf
            test.assert_not_nil(buf)
            vim.api.nvim_buf_call(buf, function()
              vim.api.nvim_feedkeys('r', 'x', false)
            end)
            vim.wait(200)
            test.assert_true(l.state.state.checking, 'the check must still be running')
            -- A second press while the check runs must not notify again.
            vim.api.nvim_buf_call(buf, function()
              vim.api.nvim_feedkeys('r', 'x', false)
            end)
            vim.wait(200)
          end)

          local resonating = 0
          for i = 1, #notices do
            if notices[i]:find('Resonating', 1, true) then resonating = resonating + 1 end
          end
          test.assert_eq(resonating, 1, 'the r key must notify exactly once per check')
        end)

        if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
          vim.api.nvim_win_close(l.state.state.win, true)
        end
        l.state.state.win = nil
        l.state.state.buf = nil
        l.state.state.checking = false
        if not ok then error(err, 0) end
      end)
    end,
  },

  {
    name = 'actions: check_updates_network resets the pending count',
    fn = function()
      local l = live()
      -- An empty plugin list keeps the check from issuing any real fetch.
      l.state.state.info = { total = 0, loaded = 0, plugins = { name = {}, path = {} } }
      l.state.state.checking = false
      -- A leftover count from a previous check would be shown by the spinner.
      l.state.state.pending_count = 7

      l.actions.check_updates_network()

      test.assert_eq(l.state.state.pending_count, 0)

      l.state.state.checking = false
    end,
  },

  {
    name = 'actions: check_updates_network tracks fetch progress and renders it on the spinner',
    fn = function()
      local held = {}
      local u = live().utils
      local orig_get_pack = u.get_pack
      u.get_pack = function()
        return { get = function() return {} end }
      end

      local ok, err = pcall(h.with_system, function(cmd, _, cb)
        if cmd[1] == 'git' and cmd[2] == 'fetch' then
          held[#held + 1] = cb
        elseif cb then
          cb(h.completed(0))
        end
      end, function(l)
        local buf = vim.api.nvim_create_buf(false, true)
        local win = vim.api.nvim_get_current_win()
        local st = l.state.state
        st.buf = buf
        st.win = win
        -- One disabled plugin (empty path) is excluded from fetch_total.
        st.info = {
          total = 3,
          loaded = 0,
          plugins = {
            name = { 'disabled-plugin', 'plugin-a', 'plugin-b' },
            type = { 'opt', 'opt', 'opt' },
            path = { '', '/tmp', '/tmp' },
            loaded = { false, true, false },
            disabled = { true, false, false },
            trigger = { 'none', 'event', 'cmd' },
          },
        }
        st.checking = false

        local function spinner_line()
          local row = st.spinner_line_idx
          if not row then return nil end
          return vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
        end

        l.actions.check_updates_network()
        test.assert_true(vim.wait(500, function() return #held == 2 end, 10),
          'both fetches must start')
        test.assert_eq(st.fetch_total, 2)
        test.assert_eq(st.fetch_done, 0)
        test.assert_contains(spinner_line() or '', 'Resonating (0/2)...')

        -- Completing one fetch advances the counter and updates the spinner line.
        held[1](h.completed(0))
        test.assert_true(vim.wait(500, function()
          local line = spinner_line()
          return st.fetch_done == 1 and line ~= nil and line:find('Resonating (1/2)...', 1, true) ~= nil
        end, 10), 'spinner line did not show 1/2: ' .. tostring(spinner_line()))

        -- Completing the second finishes the check and resets the counters.
        held[2](h.completed(0))
        test.assert_true(vim.wait(1000, function() return not st.checking end, 10),
          'the check did not finish')
        test.assert_eq(st.fetch_done, 0)
        test.assert_eq(st.fetch_total, 0)

        st.win = nil
        st.buf = nil
        if vim.api.nvim_buf_is_valid(buf) then
          vim.api.nvim_buf_delete(buf, { force = true })
        end
      end)
      u.get_pack = orig_get_pack
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'actions: check_updates_network updates progress from a real fast-event callback without E5560',
    fn = function()
      -- h.with_system invokes callbacks synchronously on the main loop, which
      -- hides E5560 fast-event violations. Run a real vim.system (`git fetch`
      -- on a throwaway repo) with an open UI buffer so run:on_complete executes
      -- in a genuine libuv fast-event context.
      local dir = h.make_git_repo()
      local l = live()
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return { get = function() return {} end }
      end

      local buf = vim.api.nvim_create_buf(false, true)
      local st = l.state.state
      local finished, errmsg
      local ok, err = pcall(function()
        st.buf = buf
        st.win = vim.api.nvim_get_current_win()
        st.info = {
          total = 1,
          loaded = 0,
          plugins = {
            name = { 'fast-event-plugin' },
            type = { 'opt' },
            path = { dir },
            loaded = { false },
            disabled = { false },
            trigger = { 'event' },
          },
        }
        st.checking = false
        vim.v.errmsg = ''

        l.actions.check_updates_network()
        finished = vim.wait(3000, function() return not st.checking end, 20)
        -- Drain a tick so any error re-raised on vim.schedule by vim.async
        -- lands in v:errmsg even if the check itself still finished.
        vim.wait(50)
        errmsg = vim.v.errmsg
      end)

      l.utils.get_pack = orig_get_pack
      st.checking = false
      st.win = nil
      st.buf = nil
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
      vim.fn.delete(dir, 'rf')
      if not ok then error(err, 0) end

      test.assert_true(finished, 'check_updates_network stalled (fast-event error in on_complete)')
      test.assert_eq(errmsg, '', 'uncaught fast-event error: ' .. tostring(errmsg))
      test.assert_eq(st.fetch_done, 0)
      test.assert_eq(st.fetch_total, 0)
    end,
  },

  {
    name = 'render: spinner omits the count when fetch_total is zero',
    fn = function()
      local l = live()
      local buf = vim.api.nvim_create_buf(false, true)
      local st = l.state.state
      st.buf = buf
      st.win = vim.api.nvim_get_current_win()
      st.info = { total = 0, loaded = 0, plugins = { name = {}, type = {}, path = {}, loaded = {}, trigger = {} } }
      st.checking = true
      st.fetch_done = 0
      st.fetch_total = 0

      require('resonance.ui.render').render()
      local row = st.spinner_line_idx
      test.assert_not_nil(row)
      local line = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]
      test.assert_contains(line, 'Resonating...')
      test.assert_not_contains(line, 'Resonating (')

      st.checking = false
      st.win = nil
      st.buf = nil
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end,
  },

  {
    name = 'actions: check_updates_network skips plugins without a path',
    fn = function()
      -- A plugin disabled via `cond = false` has no directory on disk. The
      -- check must not spawn `git fetch` with an empty cwd for it.
      local fetch_cwds = {}
      local u = live().utils
      local orig_get_pack = u.get_pack
      u.get_pack = function()
        return { get = function() return {} end }
      end

      local ok, err = pcall(h.with_system, function(cmd, opts, cb)
        if cmd[1] == 'git' and cmd[2] == 'fetch' then
          fetch_cwds[#fetch_cwds + 1] = opts.cwd
        end
        if cb then cb(h.completed(0)) end
      end, function(l)
        l.state.state.info = {
          total = 2,
          loaded = 0,
          plugins = {
            name = { 'disabled-plugin', 'real-plugin' },
            path = { '', '/tmp' },
          },
        }
        l.state.state.checking = false
        l.state.state.pending_count = 0

        l.actions.check_updates_network()
        vim.wait(500)
        l.state.state.checking = false
      end)
      u.get_pack = orig_get_pack
      if not ok then error(err, 0) end

      -- Only the plugin with a real path may be fetched.
      test.assert_eq(#fetch_cwds, 1)
      test.assert_eq(fetch_cwds[1], '/tmp')
    end,
  },

  {
    name = 'actions: resonate.concurrency limits the fetches in flight',
    fn = function()
      -- The fetches are held open: the stub keeps each callback and only
      -- releases it on demand, so the number in flight can be counted.
      local held = {}
      local u = live().utils
      local orig_get_pack = u.get_pack
      u.get_pack = function()
        return { get = function() return {} end }
      end

      local ok, err = pcall(h.with_system, function(cmd, opts, cb)
        if cmd[1] == 'git' and cmd[2] == 'fetch' then
          held[#held + 1] = cb
        elseif cb then
          cb(h.completed(0))
        end
      end, function(l)
        local n = 8
        local names, paths = {}, {}
        for i = 1, n do
          names[i] = 'plugin-' .. i
          paths[i] = '/tmp'
        end
        l.actions.configure({ concurrency = 3 })
        l.state.state.info = { total = n, loaded = 0, plugins = { name = names, path = paths } }
        l.state.state.checking = false

        l.actions.check_updates_network()
        vim.wait(100)
        test.assert_eq(#held, 3, 'the fetches in flight must stop at the limit')

        -- One fetch finishing frees exactly one slot.
        held[1](h.completed(0))
        vim.wait(100)
        test.assert_eq(#held, 4, 'a finished fetch must let the next one start')

        -- Release everything so the check completes.
        local released = 1
        test.assert_true(vim.wait(1000, function()
          while released < #held do
            released = released + 1
            held[released](h.completed(0))
          end
          return not l.state.state.checking
        end, 10), 'the check did not complete')
        test.assert_eq(#held, n, 'every plugin must be fetched')
        l.state.state.checking = false
      end)
      u.get_pack = orig_get_pack
      live().actions.configure({})
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'helpers: with_system restores vim.system when the test body fails',
    fn = function()
      local real = vim.system
      local ok = pcall(h.with_system, nil, function()
        test.assert_true(vim.system ~= real, 'the stub was not installed')
        error('the body failed')
      end)
      test.assert_false(ok, 'the failure was swallowed')
      test.assert_true(vim.system == real, 'vim.system was left stubbed')
      test.assert_nil(package.loaded['resonance.ui.actions'],
        'a module built against the stub was left in package.loaded')
    end,
  },

  {
    name = 'actions: the default fetch concurrency matches vim.pack',
    fn = function()
      local l = live()
      l.actions.configure({})
      test.assert_eq(l.actions.fetch_concurrency(),
        2 * (vim.uv.available_parallelism() or 1))
    end,
  },

  {
    name = 'actions: an invalid resonate.concurrency warns and falls back to the default',
    fn = function()
      local l = live()
      local default = 2 * (vim.uv.available_parallelism() or 1)
      local bad = { 0, -1, 1.5, 'four', math.huge, 0 / 0 }
      for i = 1, #bad do
        l.actions.configure({ concurrency = 7 })
        local notices = with_capture(function()
          l.actions.configure({ concurrency = bad[i] })
        end)
        test.assert_eq(l.actions.fetch_concurrency(), default,
          'concurrency ' .. tostring(bad[i]) .. ' was not replaced by the default')
        local warned = false
        for j = 1, #notices do
          if notices[j]:find('resonate.concurrency', 1, true) then warned = true end
        end
        test.assert_true(warned, 'concurrency ' .. tostring(bad[i]) .. ' was accepted without a warning')
      end
      l.actions.configure({})
    end,
  },

  {
    name = 'ui: open_ui() applies the resonate config from setup()',
    fn = function()
      local r = require('resonance')
      local l = live()
      local ok, err = pcall(function()
        r.setup({ resonate = { concurrency = 3 } })
        r.open_ui()
        test.assert_eq(l.actions.fetch_concurrency(), 3)
      end)
      if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
        vim.api.nvim_win_close(l.state.state.win, true)
      end
      l.state.state.win = nil
      l.state.state.buf = nil
      r.config.resonate = {}
      l.actions.configure({})
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'render: DAG view marks loaded nodes with the filled icon',
    fn = function()
      local l = live()
      l.state.state.dag_data = {
        nodes = {
          ['loaded-node'] = { name = 'loaded-node', deps = {}, trigger = 'event', loaded = true },
          ['idle-node'] = { name = 'idle-node', deps = {}, trigger = 'cmd', loaded = false },
        },
        edges = {},
      }
      l.state.state.view_mode = 'dag'

      -- build_dag_content is module-local; drive it through the public render.
      local l2 = live()
      l2.state.state.buf = vim.api.nvim_create_buf(false, true)
      l2.state.state.win = vim.api.nvim_get_current_win()
      l2.state.state.view_mode = 'dag'
      l2.state.state.dag_data = l.state.state.dag_data

      require('resonance.ui.render').render()

      local lines = vim.api.nvim_buf_get_lines(l2.state.state.buf, 0, -1, false)
      local loaded_line, idle_line
      for i = 1, #lines do
        if lines[i]:find('loaded%-node') then loaded_line = lines[i] end
        if lines[i]:find('idle%-node') then idle_line = lines[i] end
      end

      test.assert_not_nil(loaded_line)
      test.assert_not_nil(idle_line)
      test.assert_contains(loaded_line, '●')
      test.assert_contains(idle_line, '○')
      -- The unloaded node must not carry the filled icon.
      test.assert_not_contains(idle_line, '●')
    end,
  },

  {
    name = 'icons: default glyphs are exposed on state',
    fn = function()
      local l = live()
      test.assert_eq(l.state.state.icons.loaded, '●')
      test.assert_eq(l.state.state.icons.not_loaded, '○')
      test.assert_eq(l.state.state.icons.disabled, '\u{F057}')
    end,
  },

  {
    name = 'icons: custom glyphs are used for every plugin state',
    fn = function()
      local l = live()
      l.state.state.icons = { loaded = '[L]', not_loaded = '[U]', disabled = '[D]' }
      l.state.state.dag_data = {
        nodes = {
          ['loaded-node'] = { name = 'loaded-node', deps = {}, trigger = 'event', loaded = true },
          ['idle-node'] = { name = 'idle-node', deps = {}, trigger = 'cmd', loaded = false },
        },
        edges = {},
      }
      l.state.state.buf = vim.api.nvim_create_buf(false, true)
      l.state.state.win = vim.api.nvim_get_current_win()
      l.state.state.view_mode = 'dag'

      require('resonance.ui.render').render()

      local lines = vim.api.nvim_buf_get_lines(l.state.state.buf, 0, -1, false)
      local loaded_line, idle_line
      for i = 1, #lines do
        if lines[i]:find('loaded%-node') then loaded_line = lines[i] end
        if lines[i]:find('idle%-node') then idle_line = lines[i] end
      end

      test.assert_not_nil(loaded_line)
      test.assert_not_nil(idle_line)
      test.assert_contains(loaded_line, '[L]')
      test.assert_contains(idle_line, '[U]')
      test.assert_not_contains(idle_line, '[L]')
      -- The default glyphs must be gone once overridden.
      test.assert_not_contains(loaded_line, '●')
    end,
  },

  {
    name = 'icons: open applies configured icons to state',
    fn = function()
      local l = live()
      local ui_mod = require('resonance.ui')
      ui_mod.open({
        border = 'rounded',
        title = 'test',
        width = 0.5,
        height = 0.5,
        backdrop = 0,
        icons = { loaded = '<L>', not_loaded = '<U>', disabled = '<D>' },
      })
      vim.wait(200)

      test.assert_eq(l.state.state.icons.loaded, '<L>')
      test.assert_eq(l.state.state.icons.not_loaded, '<U>')
      test.assert_eq(l.state.state.icons.disabled, '<D>')

      -- Close the window so later tests start clean.
      if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
        vim.api.nvim_win_close(l.state.state.win, true)
      end
      l.state.state.win = nil
      l.state.state.buf = nil
    end,
  },

  {
    name = 'icons: partial override keeps unspecified defaults',
    fn = function()
      local l = live()
      local ui_mod = require('resonance.ui')
      ui_mod.open({
        border = 'rounded',
        title = 'test',
        width = 0.5,
        height = 0.5,
        backdrop = 0,
        icons = { disabled = '<D>' },
      })
      vim.wait(200)

      test.assert_eq(l.state.state.icons.loaded, '●')
      test.assert_eq(l.state.state.icons.not_loaded, '○')
      test.assert_eq(l.state.state.icons.disabled, '<D>')

      if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
        vim.api.nvim_win_close(l.state.state.win, true)
      end
      l.state.state.win = nil
      l.state.state.buf = nil
    end,
  },

  {
    name = 'keys: default keybindings are exposed on state',
    fn = function()
      local l = live()
      test.assert_eq(l.state.state.keys.resonate, 'r')
      test.assert_eq(l.state.state.keys.dag, 'A')
      test.assert_eq(l.state.state.keys.uninstall, 'dd')
      test.assert_eq(l.state.state.keys.toggle_details, '<CR>')
      test.assert_eq(l.state.state.keys.close[1], 'q')
      test.assert_eq(l.state.state.keys.close[2], '<Esc>')
    end,
  },

  {
    name = 'keys: open binds custom keys, disables false keys, and updates rendered labels',
    fn = function()
      local l = live()
      local ui_mod = require('resonance.ui')
      local ok, err = pcall(function()
        ui_mod.open({
          border = 'rounded',
          title = 'test',
          width = 0.65,
          height = 0.5,
          backdrop = 0,
          keys = {
            dag = 'g',
            resonate = { 'R', '<C-r>' },
            skip = false,
            close = 'Q',
          },
        })
        vim.wait(200)

        local buf = l.state.state.buf
        test.assert_not_nil(buf)

        local mapped = {}
        local maps = vim.api.nvim_buf_get_keymap(buf, 'n')
        for i = 1, #maps do
          mapped[maps[i].lhs] = true
        end

        -- Custom bindings are installed; replaced/disabled defaults are not.
        test.assert_true(mapped['g'], 'custom dag key g was not bound')
        test.assert_nil(mapped['A'], 'default dag key A should not be bound when overridden')
        test.assert_true(mapped['R'], 'first key in resonate list was not bound')
        test.assert_true(mapped['<C-R>'] or mapped['<C-r>'], 'second key in resonate list was not bound')
        test.assert_nil(mapped['r'], 'default resonate key r should not be bound when overridden')
        test.assert_nil(mapped['s'], 'disabled skip key s must not be bound')
        test.assert_true(mapped['Q'], 'custom close key Q was not bound')
        test.assert_nil(mapped['q'], 'default close key q should not be bound when overridden')
        test.assert_nil(mapped['<Esc>'], 'default close key <Esc> should not be bound when overridden')
        -- Unspecified keys keep their defaults.
        test.assert_true(mapped['u'], 'unspecified update key u should keep default')

        -- Header buttons reflect the custom keys and omit disabled ones.
        local header = table.concat(vim.api.nvim_buf_get_lines(buf, 0, 10, false), '\n')
        test.assert_contains(header, '[R] ')
        test.assert_contains(header, '[g] ')
        test.assert_contains(header, '[Q] ')
        test.assert_not_contains(header, 'Skip')

        -- Pressing the custom dag key toggles DAG view and updates the DAG hint.
        vim.api.nvim_buf_call(buf, function()
          vim.api.nvim_feedkeys('g', 'x', false)
        end)
        vim.wait(100)
        test.assert_eq(l.state.state.view_mode, 'dag')
        local dag_text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, 10, false), '\n')
        test.assert_contains(dag_text, 'Press g to return to list view')
      end)

      if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
        vim.api.nvim_win_close(l.state.state.win, true)
      end
      l.state.state.win = nil
      l.state.state.buf = nil
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'keys: invalid ui.keys entries warn and fall back to defaults',
    fn = function()
      local l = live()
      local ui_mod = require('resonance.ui')
      local ok, err = pcall(function()
        local notices = with_capture(function()
          ui_mod.open({
            border = 'rounded',
            title = 'test',
            width = 0.5,
            height = 0.5,
            backdrop = 0,
            keys = {
              resonate = '',
              update = 123,
              skip = true,
              close = {},
              dag = { '' },
              bogus_action = 'x',
            },
          })
          vim.wait(100)
        end)

        test.assert_eq(l.state.state.keys.resonate, 'r')
        test.assert_eq(l.state.state.keys.update, 'u')
        test.assert_eq(l.state.state.keys.skip, 's')
        test.assert_eq(l.state.state.keys.close[1], 'q')
        test.assert_eq(l.state.state.keys.dag, 'A')

        local joined = table.concat(notices, '\n')
        test.assert_contains(joined, 'ui.keys.resonate')
        test.assert_contains(joined, 'ui.keys.update')
        test.assert_contains(joined, 'ui.keys.skip')
        test.assert_contains(joined, 'ui.keys.close')
        test.assert_contains(joined, 'ui.keys.dag')
        test.assert_contains(joined, 'bogus_action')
      end)

      if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
        vim.api.nvim_win_close(l.state.state.win, true)
      end
      l.state.state.win = nil
      l.state.state.buf = nil
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'keys: non-table ui.keys warns and falls back to defaults',
    fn = function()
      local l = live()
      local ui_mod = require('resonance.ui')
      local ok, err = pcall(function()
        local notices = with_capture(function()
          ui_mod.open({
            border = 'rounded',
            title = 'test',
            width = 0.5,
            height = 0.5,
            backdrop = 0,
            keys = 'not-a-table',
          })
          vim.wait(100)
        end)

        test.assert_eq(l.state.state.keys.resonate, 'r')
        test.assert_eq(l.state.state.keys.dag, 'A')
        test.assert_contains(table.concat(notices, '\n'), 'ui.keys must be a table')
      end)

      if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
        vim.api.nvim_win_close(l.state.state.win, true)
      end
      l.state.state.win = nil
      l.state.state.buf = nil
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'keys: DAG view omits return hint when dag key is disabled',
    fn = function()
      local l = live()
      local buf = vim.api.nvim_create_buf(false, true)
      local st = l.state.state
      st.buf = buf
      st.win = vim.api.nvim_get_current_win()
      st.view_mode = 'dag'
      st.keys = l.state.default_keys()
      st.keys.dag = false
      st.dag_data = {
        nodes = { ['some-plugin'] = { name = 'some-plugin', deps = {}, trigger = 'event', loaded = true } },
        edges = {},
      }

      require('resonance.ui.render').render()
      local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
      test.assert_not_contains(text, 'to return to list view')

      st.win = nil
      st.buf = nil
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end,
  },

  {
    name = 'keys: setup() wires ui.keys through to open_ui()',
    fn = function()
      local r = require('resonance')
      local l = live()
      local orig_keys = r.config.ui.keys
      local ok, err = pcall(function()
        r.setup({ ui = { keys = { resonate = 'R', skip = false } } })
        r.open_ui()
        vim.wait(100)
        test.assert_eq(l.state.state.keys.resonate, 'R')
        test.assert_eq(l.state.state.keys.skip, false)
        test.assert_eq(l.state.state.keys.update, 'u')
      end)

      if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
        vim.api.nvim_win_close(l.state.state.win, true)
      end
      l.state.state.win = nil
      l.state.state.buf = nil
      r.config.ui.keys = orig_keys
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'render: TYPE_LABELS align load-time columns by display width',
    fn = function()
      local l = live()
      local buf = vim.api.nvim_create_buf(false, true)
      local st = l.state.state
      st.buf = buf
      st.win = nil
      st.win_width = 100
      st.view_mode = 'list'
      st.info = {
        total = 3,
        loaded = 3,
        pack_dir = '/tmp',
        load_times = { ['plug-a'] = 1.23, ['plug-b'] = 4.56, ['plug-c'] = 7.89 },
        plugins = {
          name = { 'plug-a', 'plug-b', 'plug-c' },
          type = { 'start', 'core', 'opt' },
          path = { '/tmp/a', '/tmp/b', '/tmp/c' },
          loaded = { true, true, true },
          disabled = { false, false, false },
          trigger = { 'start', 'core', 'opt' },
        },
      }

      require('resonance.ui.render').render()
      local rendered = vim.api.nvim_buf_get_lines(buf, 0, -1, false)

      local cols = {}
      local targets = { ['1.23 ms'] = 'start', ['4.56 ms'] = 'core', ['7.89 ms'] = 'opt' }
      for i = 1, #rendered do
        local line = rendered[i]
        for marker, kind in pairs(targets) do
          local pos = line:find(marker, 1, true)
          if pos then
            cols[kind] = vim.api.nvim_strwidth(line:sub(1, pos - 1))
          end
        end
      end

      test.assert_not_nil(cols.start, 'start row missing')
      test.assert_not_nil(cols.core, 'core row missing')
      test.assert_not_nil(cols.opt, 'opt row missing')
      test.assert_eq(cols.core, cols.start, 'core load time misaligned with start')
      test.assert_eq(cols.opt, cols.start, 'opt load time misaligned with start')

      st.buf = nil
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end,
  },

  {
    name = 'render: BUTTONS wrapping uses display width for multi-byte icons',
    fn = function()
      local l = live()
      local buf = vim.api.nvim_create_buf(false, true)
      local st = l.state.state
      st.buf = buf
      st.win = nil
      -- Resonate (' [r] 󱑽 Resonate   ') = 18 display cells (21 bytes),
      -- DAG (' [A] DAG   ') = 11 display cells.
      -- Together with 2-space indent + 2-space right margin: 2 + 18 + 11 + 2 = 33.
      -- With byte-length bug (21 + 11 + 2 + 2 = 36), width 33 wrapped DAG onto a new line.
      st.win_width = 33
      st.view_mode = 'list'
      st.keys = { resonate = 'r', dag = 'A' }
      st.info = {
        total = 0,
        loaded = 0,
        pack_dir = '/tmp',
        load_times = {},
        plugins = { name = {}, type = {}, path = {}, loaded = {}, disabled = {}, trigger = {} },
      }

      require('resonance.ui.render').render()
      local rendered = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local btn_line = rendered[2] or ''
      test.assert_true(btn_line:find('Resonate', 1, true) ~= nil, 'Resonate button missing on line 2')
      test.assert_true(btn_line:find('DAG', 1, true) ~= nil,
        'DAG button wrapped prematurely due to byte-length width: ' .. btn_line)

      st.buf = nil
      if vim.api.nvim_buf_is_valid(buf) then
        vim.api.nvim_buf_delete(buf, { force = true })
      end
    end,
  },

  {
    name = 'orphan: render shows Unused / Orphaned section and dd works on orphan row',
    fn = function()
      local orig_confirm = vim.fn.confirm
      vim.fn.confirm = function() return 1 end
      local l = live()
      local ui_mod = require('resonance.ui')
      local deleted = nil
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          del = function(names)
            deleted = names
            return true
          end,
          get = function() return {} end,
        }
      end

      local ok, err = pcall(function()
        ui_mod.open({ border = 'rounded', title = 'Test', width = 0.6, height = 0.6, backdrop = 0 })
        local buf = l.state.state.buf
        local win = l.state.state.win

        l.state.state.info = {
          total = 2,
          loaded = 1,
          pack_dir = '/tmp',
          load_times = {},
          plugins = {
            name = { 'active-plug', 'stale-orphan' },
            type = { 'opt', 'opt' },
            path = { '/tmp/active-plug', '/tmp/stale-orphan' },
            loaded = { true, false },
            disabled = { false, false },
            orphan = { false, true },
            trigger = { 'event', 'opt' },
          },
        }
        l.state.state.expanded = { ['stale-orphan'] = true }
        require('resonance.ui.render').render()

        local text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
        test.assert_contains(text, 'Unused / Orphaned (1)')
        test.assert_contains(text, 'press X to clean')
        test.assert_contains(text, 'stale-orphan')
        test.assert_contains(text, 'orphan (unused)')
        test.assert_contains(text, 'Up To Date (1)')

        -- Pressing dd on the orphan row uninstalls that plugin naturally.
        local orphan_line = l.state.state.name_to_line['stale-orphan']
        test.assert_not_nil(orphan_line, 'expected row for stale-orphan')
        vim.api.nvim_win_set_cursor(win, { orphan_line, 0 })
        local maps = vim.api.nvim_buf_get_keymap(buf, 'n')
        local dd_cb = nil
        for i = 1, #maps do
          if maps[i].lhs == 'dd' then
            dd_cb = maps[i].callback
            break
          end
        end
        test.assert_not_nil(dd_cb, 'dd keymap was not bound')
        with_capture(function() dd_cb() end)

        test.assert_not_nil(deleted)
        test.assert_eq(deleted[1], 'stale-orphan')
      end)

      vim.fn.confirm = orig_confirm
      l.utils.get_pack = orig_get_pack
      if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
        vim.api.nvim_win_close(l.state.state.win, true)
      end
      l.state.state.win = nil
      l.state.state.buf = nil
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'orphan: clean_orphans confirms, calls pack.del without force, clears markers and caches',
    fn = function()
      local orig_confirm = vim.fn.confirm
      local confirm_prompt = nil
      vim.fn.confirm = function(prompt)
        confirm_prompt = prompt
        return 1
      end
      local l = live()
      local build = require('resonance.loader.build')
      local scanner = require('resonance.scanner')

      local del_names = nil
      local del_opts = 'sentinel'
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          del = function(names, opts)
            del_names = names
            del_opts = opts
            return true
          end,
          get = function() return {} end,
        }
      end

      -- Plant a build marker for one of the orphans to verify it is removed.
      build.mark_build_success('orphan-one', 'abc1234')
      local marker_path = vim.fn.stdpath('state') .. '/resonance/builds/orphan-one'
      test.assert_not_nil(vim.uv.fs_stat(marker_path), 'expected build marker before cleanup')

      l.state.state.info = {
        total = 3,
        loaded = 1,
        pack_dir = '/tmp',
        load_times = scanner.load_times,
        plugins = {
          name = { 'active-plug', 'orphan-one', 'orphan-two' },
          type = { 'opt', 'opt', 'opt' },
          path = { '/tmp/active-plug', '/tmp/orphan-one', '/tmp/orphan-two' },
          loaded = { true, false, false },
          disabled = { false, false, false },
          orphan = { false, true, true },
          trigger = { 'event', 'opt', 'opt' },
        },
      }
      l.state.state.pack_details['orphan-one'] = { branches = { 'main' } }
      l.state.state.urls['orphan-one'] = 'https://example.com/orphan-one'
      l.state.state.commits['orphan-one'] = 'abc1234'
      l.state.state.updates['orphan-one'] = { 'def5678 feat: x' }
      l.state.state.fetch_errors['orphan-one'] = 'err'
      l.state.state.expanded['orphan-one'] = true
      scanner.load_times['orphan-one'] = 1.5

      local notices = with_capture(function()
        l.actions.clean_orphans()
      end)

      vim.fn.confirm = orig_confirm
      l.utils.get_pack = orig_get_pack

      test.assert_not_nil(confirm_prompt)
      test.assert_contains(confirm_prompt, 'orphan-one')
      test.assert_contains(confirm_prompt, 'orphan-two')
      test.assert_not_nil(del_names)
      test.assert_eq(#del_names, 2)
      test.assert_eq(del_names[1], 'orphan-one')
      test.assert_eq(del_names[2], 'orphan-two')
      -- Safety net: must NOT pass { force = true }.
      test.assert_nil(del_opts)
      -- Build marker removed.
      test.assert_nil(vim.uv.fs_stat(marker_path))
      -- UI caches and load_times cleared.
      test.assert_nil(l.state.state.pack_details['orphan-one'])
      test.assert_nil(l.state.state.urls['orphan-one'])
      test.assert_nil(l.state.state.commits['orphan-one'])
      test.assert_nil(l.state.state.updates['orphan-one'])
      test.assert_nil(l.state.state.fetch_errors['orphan-one'])
      test.assert_nil(l.state.state.expanded['orphan-one'])
      test.assert_nil(scanner.load_times['orphan-one'])
      -- Scanner refreshed (stub returns empty list).
      test.assert_eq(l.state.state.info.total, 0)
      test.assert_contains(table.concat(notices, '\n'), 'Cleaned orphan-one, orphan-two')
    end,
  },

  {
    name = 'orphan: clean_orphans declines when confirm is rejected and notifies when none exist',
    fn = function()
      local orig_confirm = vim.fn.confirm
      local confirm_calls = 0
      vim.fn.confirm = function()
        confirm_calls = confirm_calls + 1
        return 2
      end
      local l = live()

      local del_called = false
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          del = function()
            del_called = true
            return true
          end,
        }
      end

      -- Case 1: orphans exist, user cancels confirmation.
      l.state.state.info = {
        total = 1,
        loaded = 0,
        plugins = {
          name = { 'orphan-a' },
          type = { 'opt' },
          path = { '/tmp/orphan-a' },
          loaded = { false },
          disabled = { false },
          orphan = { true },
          trigger = { 'opt' },
        },
      }
      with_capture(function() l.actions.clean_orphans() end)
      test.assert_eq(confirm_calls, 1)
      test.assert_false(del_called)

      -- Case 2: no orphans exist, no confirmation is shown.
      l.state.state.info.plugins.orphan[1] = false
      local notices = with_capture(function() l.actions.clean_orphans() end)
      test.assert_eq(confirm_calls, 1)
      test.assert_contains(table.concat(notices, '\n'), 'No orphaned plugins to clean')

      vim.fn.confirm = orig_confirm
      l.utils.get_pack = orig_get_pack
    end,
  },

  {
    name = 'orphan: ui.keys.clean_orphans remap and disable work',
    fn = function()
      local l = live()
      local ui_mod = require('resonance.ui')

      local ok, err = pcall(function()
        -- 1. Remap clean_orphans to 'gx'.
        ui_mod.open({
          border = 'rounded',
          title = 'test',
          width = 0.8,
          height = 0.5,
          backdrop = 0,
          keys = { clean_orphans = 'gx' },
        })
        vim.wait(100)

        local buf = l.state.state.buf
        test.assert_eq(l.state.state.keys.clean_orphans, 'gx')
        local maps = vim.api.nvim_buf_get_keymap(buf, 'n')
        local has_gx, has_X = false, false
        for i = 1, #maps do
          if maps[i].lhs == 'gx' then has_gx = true end
          if maps[i].lhs == 'X' then has_X = true end
        end
        test.assert_true(has_gx, 'expected remapped gx keymap')
        test.assert_false(has_X, 'default X keymap should not be bound when remapped')
        local header = table.concat(vim.api.nvim_buf_get_lines(buf, 0, 10, false), '\n')
        test.assert_contains(header, '[gx] ')

        vim.api.nvim_win_close(l.state.state.win, true)
        l.state.state.win = nil
        l.state.state.buf = nil

        -- 2. Disable clean_orphans with false: hides header button and section hint.
        ui_mod.open({
          border = 'rounded',
          title = 'test',
          width = 0.8,
          height = 0.5,
          backdrop = 0,
          keys = { clean_orphans = false },
        })
        vim.wait(100)

        buf = l.state.state.buf
        test.assert_eq(l.state.state.keys.clean_orphans, false)
        l.state.state.info = {
          total = 1,
          loaded = 0,
          pack_dir = '/tmp',
          load_times = {},
          plugins = {
            name = { 'orphan-x' },
            type = { 'opt' },
            path = { '/tmp/orphan-x' },
            loaded = { false },
            disabled = { false },
            orphan = { true },
            trigger = { 'opt' },
          },
        }
        require('resonance.ui.render').render()
        local all_text = table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n')
        test.assert_not_contains(all_text, 'Clean')
        test.assert_not_contains(all_text, 'to clean')
      end)

      if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
        vim.api.nvim_win_close(l.state.state.win, true)
      end
      l.state.state.win = nil
      l.state.state.buf = nil
      if not ok then error(err, 0) end
    end,
  },
})

test.print_summary()