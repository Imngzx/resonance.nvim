-- Regression tests for scanner & UI bug fixes.
-- Run with: test/dev_env.sh test test/bugfix_ui_spec.lua

local h = require('test.helpers')
local live = h.live
local with_capture = h.with_capture
local noticed = h.noticed

test.run_suite('bugfix_ui', {

  -- Bug 1: Orphan detection flags dependencies of cond = false plugins
  {
    name = 'scanner: dependencies of cond=false plugins are not flagged as orphans',
    fn = function()
      local l = live()
      local registry = require('resonance.registry')
      local orig_get_pack = l.utils.get_pack
      local orig_verylazy = registry.verylazy_fired
      local orig_disabled = registry.disabled_plugins
      local orig_specs = registry.specs

      registry.verylazy_fired = true
      registry.specs = {}
      registry.disabled_plugins = {
        ['disabled-parent'] = {
          url = 'https://example.com/disabled-parent',
          trigger = 'none',
          dependencies = {
            'https://example.com/dep-from-list',
            { src = 'https://example.com/dep-table-in-list', name = 'dep-named' },
          },
        },
        ['disabled-single-dep'] = {
          url = 'https://example.com/disabled-single-dep',
          trigger = 'none',
          dependencies = { src = 'https://example.com/dep-single-table', name = 'dep-single' },
        },
      }

      l.utils.get_pack = function()
        return {
          get = function()
            return {
              { spec = { name = 'dep-from-list' }, path = '/tmp/fake/opt/dep-from-list', active = false },
              { spec = { name = 'dep-named' }, path = '/tmp/fake/opt/dep-named', active = false },
              { spec = { name = 'dep-single' }, path = '/tmp/fake/opt/dep-single', active = false },
              { spec = { name = 'real-orphan' }, path = '/tmp/fake/opt/real-orphan', active = false },
            }
          end,
        }
      end

      local ok, err = pcall(function()
        local info = l.scanner.get_info()
        local orphan_by_name = {}
        for i = 1, info.total do
          orphan_by_name[info.plugins.name[i]] = info.plugins.orphan[i]
        end

        test.assert_false(orphan_by_name['dep-from-list'], 'list dep of disabled plugin must not be orphan')
        test.assert_false(orphan_by_name['dep-named'], 'named table dep of disabled plugin must not be orphan')
        test.assert_false(orphan_by_name['dep-single'], 'single-table dep of disabled plugin must not be orphan')
        test.assert_true(orphan_by_name['real-orphan'], 'unrelated inactive plugin must still be orphan')
      end)

      l.utils.get_pack = orig_get_pack
      registry.verylazy_fired = orig_verylazy
      registry.disabled_plugins = orig_disabled
      registry.specs = orig_specs
      if not ok then error(err, 0) end
    end,
  },

  -- Bug 2a: render.lua defensively sanitizes multi-line fetch_errors and keeps modifiable = false
  {
    name = 'render: multi-line fetch_error is sanitized and leaves buffer non-modifiable',
    fn = function()
      local l = live()
      local render_mod = require('resonance.ui.render')
      local buf = vim.api.nvim_create_buf(false, true)
      l.state._reset()
      l.state.state.buf = buf
      l.state.state.info = {
        total = 1,
        loaded = 0,
        pack_dir = '/tmp/fake',
        load_times = {},
        plugins = {
          name = { 'broken-plug' },
          type = { 'opt' },
          path = { '/tmp/fake/opt/broken-plug' },
          loaded = { false },
          disabled = { false },
          orphan = { false },
          trigger = { 'opt' },
        },
      }
      l.state.state.fetch_errors = {
        ['broken-plug'] = 'first line\nsecond line\r\nthird line',
      }

      local ok, err = pcall(render_mod.render)
      test.assert_true(ok, 'render must not crash on multi-line fetch_error: ' .. tostring(err))
      test.assert_false(vim.bo[buf].modifiable, 'buffer must remain modifiable = false after render')

      local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
      local joined = table.concat(lines, '\n')
      test.assert_contains(joined, 'first line second line third line')

      vim.api.nvim_buf_delete(buf, { force = true })
      l.state._reset()
    end,
  },

  -- Bug 2b: actions.lua extracts first non-empty line from multi-line async error
  {
    name = 'actions: multi-line async error in check_updates_network stores single line',
    fn = function()
      h.with_system(function()
        error('first error line\nstack traceback:\n\tfoo.lua:1')
      end, function(l)
        local render_mod = require('resonance.ui.render')
        local buf = vim.api.nvim_create_buf(false, true)
        l.state._reset()
        l.state.state.buf = buf
        l.state.state.info = {
          total = 1,
          loaded = 0,
          pack_dir = '/tmp/fake',
          load_times = {},
          plugins = {
            name = { 'err-plug' },
            type = { 'opt' },
            path = { '/tmp/fake/opt/err-plug' },
            loaded = { false },
            disabled = { false },
            orphan = { false },
            trigger = { 'opt' },
          },
        }

        local notices, release = with_capture(function()
          l.actions.check_updates_network()
          vim.wait(1000, function() return not l.state.state.checking end, 10)
        end)
        release()
        local _ = notices

        local fetch_err = l.state.state.fetch_errors['err-plug']
        test.assert_not_nil(fetch_err, 'fetch_errors must record the async error')
        test.assert_nil(fetch_err:find('[\r\n]'), 'fetch_errors entry must not contain newlines')
        test.assert_contains(fetch_err, 'first error line')

        local ok, rerr = pcall(render_mod.render)
        test.assert_true(ok, 'render after async error must succeed: ' .. tostring(rerr))
        test.assert_false(vim.bo[buf].modifiable)

        vim.api.nvim_buf_delete(buf, { force = true })
        l.state._reset()
      end)
    end,
  },

  -- Bug 3a-d: Mutual exclusion between checking and updating across all 5 actions
  {
    name = 'actions: mutual exclusion blocks concurrent operations and notifies',
    fn = function()
      local l = live()
      l.state._reset()
      l.state.state.info = {
        total = 1,
        loaded = 0,
        pack_dir = '/tmp/fake',
        load_times = {},
        plugins = {
          name = { 'plug-a' },
          type = { 'opt' },
          path = { '/tmp/fake/opt/plug-a' },
          loaded = { false },
          disabled = { false },
          orphan = { true },
          trigger = { 'opt' },
        },
      }

      local pack_called = false
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          update = function() pack_called = true end,
          del = function() pack_called = true end,
        }
      end

      -- 1) updating = true blocks check_updates_network, uninstall, clean_orphans, checkout
      l.state.state.updating = true
      local notices, release = with_capture(function()
        test.assert_false(l.actions.check_updates_network())
        l.actions.uninstall_plugin('plug-a')
        l.actions.clean_orphans()
        l.actions.checkout_plugin('plug-a')
      end)
      release()
      test.assert_false(pack_called, 'pack must not be called while updating')
      test.assert_eq(#notices, 4, 'all 4 blocked actions must notify while updating')
      l.state.state.updating = false

      -- 2) checking = true blocks update_plugins, uninstall, clean_orphans, checkout
      l.state.state.checking = true
      local notices2, release2 = with_capture(function()
        l.actions.update_plugins({ 'plug-a' })
        l.actions.uninstall_plugin('plug-a')
        l.actions.clean_orphans()
        l.actions.checkout_plugin('plug-a')
      end)
      release2()
      test.assert_false(pack_called, 'pack must not be called while checking')
      test.assert_eq(#notices2, 4, 'all 4 blocked actions must notify while checking')
      l.state.state.checking = false

      l.utils.get_pack = orig_get_pack
      l.state._reset()
    end,
  },

  -- Bug 3e: checkout_plugin holds updating lock while git checkout is in flight
  {
    name = 'actions: checkout_plugin sets updating flag while git checkout runs',
    fn = function()
      local repo = h.make_git_repo()
      local held_cb = nil
      local orig_input = vim.ui.input
      vim.ui.input = function(_, cb) cb('HEAD') end

      local ok, err = pcall(function()
        h.with_system(function(cmd, _, cb)
          if cmd[1] == 'git' and cmd[2] == 'checkout' then
            held_cb = cb
            return
          end
          cb(h.completed(0))
        end, function(l)
          l.state._reset()
          l.state.state.info = {
            total = 1,
            loaded = 0,
            pack_dir = '/tmp/fake',
            load_times = {},
            plugins = {
              name = { 'plug-a' },
              type = { 'opt' },
              path = { repo },
              loaded = { false },
              disabled = { false },
              orphan = { false },
              trigger = { 'opt' },
            },
          }

          local notices, release = with_capture(function()
            l.actions.checkout_plugin('plug-a')
            test.assert_true(l.state.state.updating, 'updating must be true while checkout is in flight')
            test.assert_false(l.actions.check_updates_network(), 'resonate must be blocked during checkout')
            test.assert_not_nil(held_cb, 'git checkout must have been invoked')
            held_cb(h.completed(0))
            vim.wait(500, function() return not l.state.state.updating end, 10)
          end)
          release()

          test.assert_false(l.state.state.updating, 'updating must reset to false after checkout completes')
          test.assert_true(noticed(notices, 'another operation is in progress'))
          l.state._reset()
        end)
      end)

      vim.ui.input = orig_input
      vim.fn.delete(repo, 'rf')
      if not ok then error(err, 0) end
    end,
  },

  -- Bug 3f & 3g: skip keeps pending_count in sync; update_all notifies busy when checking
  {
    name = 'ui: skip decrements pending_count and update_all blocks while checking',
    fn = function()
      local l = live()
      local ui = require('resonance.ui')
      local render_mod = require('resonance.ui.render')
      local orig_get_info = l.scanner.get_info
      l.scanner.get_info = function()
        return {
          total = 2,
          loaded = 0,
          pack_dir = '/tmp/fake',
          load_times = {},
          plugins = {
            name = { 'plug-a', 'plug-b' },
            type = { 'opt', 'opt' },
            path = { '/tmp/fake/opt/plug-a', '/tmp/fake/opt/plug-b' },
            loaded = { false, false },
            disabled = { false, false },
            orphan = { false, false },
            trigger = { 'opt', 'opt' },
          },
        }
      end

      local ok, err = pcall(function()
        l.state._reset()
        ui.open(l.resonance.config.ui)
        l.state.state.updates = {
          ['plug-a'] = { 'abc1234 feat: a' },
          ['plug-b'] = { 'def5678 feat: b' },
        }
        l.state.state.pending_count = 2
        render_mod.render()

        local line = l.state.state.name_to_line['plug-a']
        test.assert_not_nil(line)
        vim.api.nvim_win_set_cursor(l.state.state.win, { line, 0 })

        -- Find and invoke the `s` (skip) keymap on the UI buffer
        local maps = vim.api.nvim_buf_get_keymap(l.state.state.buf, 'n')
        local skip_cb, update_all_cb
        for i = 1, #maps do
          if maps[i].lhs == 's' then skip_cb = maps[i].callback end
          if maps[i].lhs == 'U' then update_all_cb = maps[i].callback end
        end
        test.assert_not_nil(skip_cb)
        test.assert_not_nil(update_all_cb)

        local notices, release = with_capture(function()
          skip_cb()
        end)
        release()
        test.assert_nil(l.state.state.updates['plug-a'])
        test.assert_eq(l.state.state.pending_count, 1, 'pending_count must decrement when skipping')
        test.assert_true(noticed(notices, 'Skipped update for plug-a'))

        -- Pressing U while checking is true must notify busy, not "No pending updates."
        l.state.state.updates = {}
        l.state.state.checking = true
        local notices2, release2 = with_capture(function()
          update_all_cb()
        end)
        release2()
        test.assert_true(noticed(notices2, 'another operation is in progress'))
        l.state.state.checking = false

        if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
          vim.api.nvim_win_close(l.state.state.win, true)
        end
        l.state._reset()
      end)

      l.scanner.get_info = orig_get_info
      if not ok then error(err, 0) end
    end,
  },

  -- Bug 4: checkout_plugin guards empty path ''
  {
    name = 'actions: checkout_plugin rejects empty path for disabled plugin not on disk',
    fn = function()
      local l = live()
      local input_called = false
      local orig_input = vim.ui.input
      vim.ui.input = function() input_called = true end

      l.state._reset()
      l.state.state.info = {
        total = 1,
        loaded = 0,
        pack_dir = '/tmp/fake',
        load_times = {},
        plugins = {
          name = { 'disabled-plug' },
          type = { 'opt' },
          path = { '' },
          loaded = { false },
          disabled = { true },
          orphan = { false },
          trigger = { 'none' },
        },
      }

      local notices, release = with_capture(function()
        l.actions.checkout_plugin('disabled-plug')
      end)
      release()

      vim.ui.input = orig_input
      l.state._reset()

      test.assert_false(input_called, 'checkout_plugin must not prompt for empty path')
      test.assert_true(noticed(notices, 'Cannot find path for disabled-plug'))
    end,
  },

  -- Bug 5: Deferred load_commits_async chunk() exits cleanly if UI closes or info is nil
  {
    name = 'ui: deferred load_commits_async chunk stops cleanly after UI closes',
    fn = function()
      local l = live()
      local ui = require('resonance.ui')
      local orig_get_info = l.scanner.get_info
      local orig_get_local_hash = l.state.get_local_hash
      local orig_get_src_url = l.state.get_src_url

      -- 15 plugins forces at least one deferred chunk (first chunk covers 1..11, second covers 12..15)
      local names, types, paths, loadeds, disableds, orphans, triggers = {}, {}, {}, {}, {}, {}, {}
      for i = 1, 15 do
        names[i] = 'plug-' .. i
        types[i] = 'opt'
        paths[i] = '/tmp/fake/opt/plug-' .. i
        loadeds[i] = false
        disableds[i] = false
        orphans[i] = false
        triggers[i] = 'opt'
      end

      l.scanner.get_info = function()
        return {
          total = 15,
          loaded = 0,
          pack_dir = '/tmp/fake',
          load_times = {},
          plugins = {
            name = names,
            type = types,
            path = paths,
            loaded = loadeds,
            disabled = disableds,
            orphan = orphans,
            trigger = triggers,
          },
        }
      end

      local hash_calls = {}
      l.state.get_local_hash = function(p)
        hash_calls[p] = true
        return 'deadbee'
      end
      l.state.get_src_url = function() return 'https://example.com/x' end

      local ok, err = pcall(function()
        l.state._reset()
        ui.open(l.resonance.config.ui)

        -- Immediately close the window and nil out info before the 5ms deferred chunk fires
        if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
          vim.api.nvim_win_close(l.state.state.win, true)
        end
        l.state.state.info = nil

        -- Wait for the deferred timer to fire; it must not error or touch plug-12..15
        vim.wait(100)
        test.assert_nil(hash_calls['/tmp/fake/opt/plug-15'],
          'deferred chunk must not run after UI has closed')
        l.state._reset()
      end)

      l.scanner.get_info = orig_get_info
      l.state.get_local_hash = orig_get_local_hash
      l.state.get_src_url = orig_get_src_url
      if not ok then error(err, 0) end
    end,
  },

  -- Bug 6: Lockfile restore (C) preserves st.state.updates[name] while clearing fetch_errors
  {
    name = 'actions: lockfile restore preserves pending updates while clearing fetch_errors',
    fn = function()
      local l = live()
      local orig_get_pack = l.utils.get_pack
      l.utils.get_pack = function()
        return {
          update = function() return true end,
        }
      end

      local ok, err = pcall(function()
        l.state._reset()
        l.state.state.updates['plug-a'] = { 'abc1234 feat: upstream update' }
        l.state.state.fetch_errors['plug-a'] = 'previous error'
        l.state.state.pending_count = 1

        local notices, release = with_capture(function()
          l.actions.update_plugins({ 'plug-a' }, { target = 'lockfile' })
          vim.wait(500, function() return not l.state.state.updating end, 10)
        end)
        release()
        local _ = notices

        test.assert_not_nil(l.state.state.updates['plug-a'],
          'lockfile restore must keep pending remote updates visible')
        test.assert_eq(l.state.state.pending_count, 1,
          'lockfile restore must not decrement pending_count')
        test.assert_nil(l.state.state.fetch_errors['plug-a'],
          'lockfile restore should clear stale fetch_errors')

        -- Regular update must clear updates[n] and decrement pending_count
        local notices2, release2 = with_capture(function()
          l.actions.update_plugins({ 'plug-a' })
          vim.wait(500, function() return not l.state.state.updating end, 10)
        end)
        release2()
        local _ = notices2

        test.assert_nil(l.state.state.updates['plug-a'])
        test.assert_eq(l.state.state.pending_count, 0)
        l.state._reset()
      end)

      l.utils.get_pack = orig_get_pack
      if not ok then error(err, 0) end
    end,
  },

  -- Bug 7a: update_plugins clears stale pack_details and re-fetches if expanded
  {
    name = 'actions: update_plugins clears stale pack_details and re-fetches when expanded',
    fn = function()
      local l = live()
      local buf = vim.api.nvim_create_buf(false, true)
      local orig_get_pack = l.utils.get_pack
      local orig_get_info = l.scanner.get_info

      local detail_fetches = 0
      l.utils.get_pack = function()
        return {
          update = function() return true end,
          get = function(names, opts)
            if names and names[1] == 'plug-a' and opts and opts.info then
              detail_fetches = detail_fetches + 1
              return { { spec = { name = 'plug-a' }, branches = { 'fresh-branch' }, tags = { 'v2.0' } } }
            end
            return {}
          end,
        }
      end
      l.scanner.get_info = function()
        return {
          total = 1,
          loaded = 0,
          pack_dir = '/tmp/fake',
          load_times = {},
          plugins = {
            name = { 'plug-a' },
            type = { 'opt' },
            path = { '/tmp/fake/opt/plug-a' },
            loaded = { false },
            disabled = { false },
            orphan = { false },
            trigger = { 'opt' },
          },
        }
      end

      local ok, err = pcall(function()
        l.state._reset()
        l.state.state.buf = buf
        l.state.state.expanded['plug-a'] = true
        l.state.state.pack_details['plug-a'] = { branches = { 'stale-branch' }, tags = { 'v1.0' } }

        local notices, release = with_capture(function()
          l.actions.update_plugins({ 'plug-a' })
          vim.wait(500, function()
            local d = l.state.state.pack_details['plug-a']
            return not l.state.state.updating and d and d.branches and d.branches[1] == 'fresh-branch'
          end, 10)
        end)
        release()
        local _ = notices

        test.assert_true(detail_fetches >= 1, 'expanded plugin must re-fetch pack_details after update')
        test.assert_eq(l.state.state.pack_details['plug-a'].branches[1], 'fresh-branch')

        -- Collapsed plugin: pack_details cleared and NOT re-fetched
        local prev_fetches = detail_fetches
        l.state.state.expanded['plug-a'] = nil
        l.state.state.pack_details['plug-a'] = { branches = { 'stale-branch' } }
        local notices2, release2 = with_capture(function()
          l.actions.update_plugins({ 'plug-a' }, { target = 'lockfile' })
          vim.wait(500, function() return not l.state.state.updating end, 10)
        end)
        release2()
        local _ = notices2
        vim.wait(100)

        test.assert_nil(l.state.state.pack_details['plug-a'], 'pack_details must be cleared after restore')
        test.assert_eq(detail_fetches, prev_fetches, 'collapsed plugin must not re-fetch pack_details')
      end)

      if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
      l.utils.get_pack = orig_get_pack
      l.scanner.get_info = orig_get_info
      l.state._reset()
      if not ok then error(err, 0) end
    end,
  },

  -- Bug 7b: checkout_plugin clears stale pack_details and re-fetches if expanded
  {
    name = 'actions: checkout_plugin clears stale pack_details and re-fetches when expanded',
    fn = function()
      local repo = h.make_git_repo()
      local buf = vim.api.nvim_create_buf(false, true)
      local orig_input = vim.ui.input
      vim.ui.input = function(_, cb) cb('HEAD') end

      local ok, err = pcall(function()
        h.with_system(function(_, _, cb)
          cb(h.completed(0))
        end, function(l)
          local orig_get_pack = l.utils.get_pack
          local detail_fetches = 0
          l.utils.get_pack = function()
            return {
              get = function(names, opts)
                if names and names[1] == 'plug-a' and opts and opts.info then
                  detail_fetches = detail_fetches + 1
                  return { { spec = { name = 'plug-a' }, branches = { 'checked-out-branch' }, tags = {} } }
                end
                return {}
              end,
            }
          end

          local ok2, err2 = pcall(function()
            l.state._reset()
            l.state.state.buf = buf
            l.state.state.expanded['plug-a'] = true
            l.state.state.pack_details['plug-a'] = { branches = { 'old-branch' } }
            l.state.state.info = {
              total = 1,
              loaded = 0,
              pack_dir = '/tmp/fake',
              load_times = {},
              plugins = {
                name = { 'plug-a' },
                type = { 'opt' },
                path = { repo },
                loaded = { false },
                disabled = { false },
                orphan = { false },
                trigger = { 'opt' },
              },
            }

            local notices, release = with_capture(function()
              l.actions.checkout_plugin('plug-a')
              vim.wait(500, function()
                local d = l.state.state.pack_details['plug-a']
                return not l.state.state.updating and d and d.branches and d.branches[1] == 'checked-out-branch'
              end, 10)
            end)
            release()
            local _ = notices

            test.assert_true(detail_fetches >= 1, 'expanded plugin must re-fetch pack_details after checkout')
            test.assert_eq(l.state.state.pack_details['plug-a'].branches[1], 'checked-out-branch')
          end)

          l.utils.get_pack = orig_get_pack
          l.state._reset()
          if not ok2 then error(err2, 0) end
        end)
      end)

      vim.ui.input = orig_input
      if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
      vim.fn.delete(repo, 'rf')
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'render: does not call scanner.get_info() and DAG view skips startup_ms()',
    fn = function()
      local l = live()
      local render = require('resonance.ui.render')
      local buf = vim.api.nvim_create_buf(false, true)
      local orig_get_info = l.scanner.get_info
      local orig_startup_ms = l.resonance._startup_ms
      local scan_calls = 0
      local startup_calls = 0

      l.scanner.get_info = function(...)
        scan_calls = scan_calls + 1
        return orig_get_info(...)
      end
      l.resonance._startup_ms = function(...)
        startup_calls = startup_calls + 1
        return orig_startup_ms(...)
      end

      local ok, err = pcall(function()
        l.state._reset()
        l.state.state.buf = buf
        l.state.state.info = {
          total = 1,
          loaded = 1,
          pack_dir = '/tmp/fake',
          load_times = {},
          plugins = {
            name = { 'plug-a' },
            type = { 'opt' },
            path = { '/tmp/fake/opt/plug-a' },
            loaded = { true },
            disabled = { false },
            orphan = { false },
            trigger = { 'opt' },
          },
        }

        -- List view renders without invoking scanner.get_info()
        l.state.state.view_mode = 'list'
        render.render()
        test.assert_eq(scan_calls, 0, 'list render must not call scanner.get_info()')
        test.assert_eq(startup_calls, 1, 'list render should read startup_ms() once')

        -- DAG view returns early before building header or reading startup_ms()
        startup_calls = 0
        l.state.state.view_mode = 'dag'
        l.state.state.dag_data = {
          nodes = { ['plug-a'] = { name = 'plug-a', deps = {}, trigger = 'opt', loaded = true, disabled = false } },
          edges = { ['plug-a'] = {} },
        }
        render.render()
        test.assert_eq(scan_calls, 0, 'DAG render must not call scanner.get_info()')
        test.assert_eq(startup_calls, 0, 'DAG render must not build list header or call startup_ms()')
      end)

      l.scanner.get_info = orig_get_info
      l.resonance._startup_ms = orig_startup_ms
      l.state._reset()
      if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'ui.open: load_commits_async wraps pack.get in utils.with_pack_op',
    fn = function()
      local l = live()
      local ui = require('resonance.ui')
      local orig_get_pack = l.utils.get_pack
      local busy_states = {}

      l.utils.get_pack = function()
        return {
          get = function()
            busy_states[#busy_states + 1] = l.utils.is_pack_busy()
            return {}
          end,
        }
      end

      local ok, err = pcall(function()
        l.state._reset()
        ui.open({
          border = 'rounded',
          title = 'Test',
          width = 0.5,
          height = 0.5,
          backdrop = 60,
        })
        -- Both scanner.get_info() and load_commits_async() call pack.get.
        test.assert_true(#busy_states >= 2, 'expected at least 2 pack.get calls during ui.open')
        for i = 1, #busy_states do
          test.assert_true(busy_states[i], 'pack.get call #' .. i .. ' must run inside utils.with_pack_op')
        end
        test.assert_false(l.utils.is_pack_busy(), 'pack_ops_running must return to 0 after ui.open')
      end)

      if l.state.state.win and vim.api.nvim_win_is_valid(l.state.state.win) then
        pcall(vim.api.nvim_win_close, l.state.state.win, true)
      end
      if l.state.state.buf and vim.api.nvim_buf_is_valid(l.state.state.buf) then
        pcall(vim.api.nvim_buf_delete, l.state.state.buf, { force = true })
      end
      l.utils.get_pack = orig_get_pack
      l.state._reset()
      if not ok then error(err, 0) end
    end,
  },

})
