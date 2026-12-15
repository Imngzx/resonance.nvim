-- Regression tests for core & loader bugfixes.
-- Run with: test/dev_env.sh test test/bugfix_loader_spec.lua

local h = dofile('test/helpers.lua')

local run_id = tostring(vim.uv.hrtime()) .. '-' .. tostring(vim.fn.getpid())
local function fresh(label)
  return label .. '-' .. run_id
end

test.run_suite('resonance.loader.bugfixes', {

  -- Bug 1: Permanent setup() deadlock when a building member is cancelled mid-wait
  {
    name = 'bug1: defer_setups_until_build does not deadlock when a building member was cancelled',
    fn = function()
      local builds = require('resonance.builds')
      local setup_mod = require('resonance.loader.setup')
      builds._reset()
      setup_mod._reset()

      local a = fresh('cancel-a')
      local b = fresh('cancel-b')
      builds.start(a)
      builds.start(b)
      -- Simulate member `a` being cancelled before defer_setups_until_build registers
      -- (e.g., cancelled mid-wait while waiting on another member or pending dep).
      builds.cancel(a)

      local ran = 0
      local completed = false
      local ctx = {
        setup = function() ran = ran + 1 end,
        plugins = { { src = 'https://example.com/' .. a }, { src = 'https://example.com/' .. b } },
        parsed_names = { a, b },
        deferred = nil,
      }

      -- Automatic load (user_initiated = false) defers both members via defer_setups_until_build.
      setup_mod.setup_members(ctx, { false, false }, { [1] = true, [2] = true }, false, nil, function()
        completed = true
      end)

      test.assert_true(setup_mod.is_pending(a))
      test.assert_true(setup_mod.is_pending(b))

      -- Now member `b` finishes; `a` was already cancelled (builds[a] == nil), so
      -- setup must settle without deadlocking on `a`.
      builds.finish(b, true)
      vim.wait(200, function() return completed end, 10)

      test.assert_eq(ran, 1)
      test.assert_true(completed)
      test.assert_false(setup_mod.is_pending(a))
      test.assert_false(setup_mod.is_pending(b))

      builds._reset()
      setup_mod._reset()
    end,
  },

  -- Bug 2: Premature state.loaded = true breaks re-entrant user-initiated loads
  {
    name = 'bug2: re-entrant user-initiated dependent load does not run setup before dep finishes loading',
    fn = function()
      local l = h.live()
      local loader = l.loader
      local pack = require('resonance.loader.pack')
      loader._reset()

      local dep_name = fresh('reentrant-dep')
      local parent_name = fresh('reentrant-parent')
      local parent_cmd = 'ResonanceReentrantParent'
      pcall(vim.api.nvim_del_user_command, parent_cmd)

      local dep_installed = false
      local dep_packadded = false
      local parent_setup_ran = false
      local dep_setup_ran = false
      local parent_cmd_ok_mid_install = nil

      local orig_install = pack.pack_install
      local orig_is_installed = pack.is_installed
      local orig_packadd = pack.packadd_plugin

      local function restore()
        pack.pack_install = orig_install
        pack.is_installed = orig_is_installed
        pack.packadd_plugin = orig_packadd
        pcall(vim.api.nvim_del_user_command, parent_cmd)
        loader._reset()
      end

      local ok, err = pcall(function()
        pack.pack_install = function(plugins)
          for i = 1, #plugins do
            local p = plugins[i]
            local s = type(p) == 'table' and p.src or p
            if s and s:find(dep_name, 1, true) then
              -- Simulate vim.pack.add pumping the event loop while dep is still installing:
              -- user triggers parent's command (which depends on dep_name).
              parent_cmd_ok_mid_install = loader._internal.force_load_fns[parent_name](
                require('resonance.loader.triggers').USER_ACTION
              )
              dep_installed = true
            end
          end
          return true
        end
        pack.is_installed = function(name)
          if name == dep_name then return dep_installed end
          return true
        end
        pack.packadd_plugin = function(name)
          if name == dep_name then dep_packadded = true end
          return true
        end

        loader.load({
          src = 'https://example.com/' .. dep_name,
          event = 'User ' .. dep_name,
          setup = function() dep_setup_ran = true end,
        })
        loader.load({
          src = 'https://example.com/' .. parent_name,
          dependencies = { 'https://example.com/' .. dep_name },
          cmd = parent_cmd,
          setup = function()
            parent_setup_ran = true
            test.assert_true(dep_packadded, 'parent setup must not run before dep is packadded')
          end,
        })

        local notices, stop_capture = h.with_capture(function()
          -- Trigger dep load; during its pack_install, parent's user-initiated load fires.
          local dep_ok = loader._internal.force_load_fns[dep_name](nil)
          test.assert_true(dep_ok)
        end)
        stop_capture()

        -- Mid-install re-entrant load of parent must have failed (not falsely returned true),
        -- and must NOT have run parent_setup_ran prematurely.
        test.assert_false(parent_cmd_ok_mid_install)
        test.assert_true(dep_setup_ran)
        test.assert_false(parent_setup_ran)
        test.assert_true(#notices > 0)

        -- Now that dep is fully loaded, retrying parent succeeds and runs parent setup.
        local retry_ok = loader._internal.force_load_fns[parent_name](
          require('resonance.loader.triggers').USER_ACTION
        )
        test.assert_true(retry_ok)
        test.assert_true(parent_setup_ran)
      end)

      restore()
      if not ok then error(err) end
    end,
  },

  {
    name = 'bug2: re-entrant self command stub during pack_install restores stub instead of returning true',
    fn = function()
      local l = h.live()
      local loader = l.loader
      local pack = require('resonance.loader.pack')
      loader._reset()

      local name = fresh('reentrant-self')
      local cmd_name = 'ResonanceReentrantSelf'
      pcall(vim.api.nvim_del_user_command, cmd_name)

      local orig_install = pack.pack_install
      local orig_is_installed = pack.is_installed
      local orig_packadd = pack.packadd_plugin
      local reentrant_ret = nil
      local stub_existed_after_reentrant = nil

      local function restore()
        pack.pack_install = orig_install
        pack.is_installed = orig_is_installed
        pack.packadd_plugin = orig_packadd
        pcall(vim.api.nvim_del_user_command, cmd_name)
        loader._reset()
      end

      local ok, err = pcall(function()
        pack.pack_install = function()
          -- Re-entrantly invoke the command while pack_install is in flight.
          reentrant_ret = loader._internal.force_load_fns[name](
            require('resonance.loader.triggers').USER_ACTION
          )
          stub_existed_after_reentrant = vim.fn.exists(':' .. cmd_name) == 2
          return true
        end
        pack.is_installed = function() return true end
        pack.packadd_plugin = function() return true end

        loader.load({
          src = 'https://example.com/' .. name,
          cmd = cmd_name,
          setup = function()
            vim.api.nvim_create_user_command(cmd_name, function() end, {})
          end,
        })

        local loaded_ok = loader._internal.force_load_fns[name](nil)
        test.assert_true(loaded_ok)
        test.assert_false(reentrant_ret)
        test.assert_true(stub_existed_after_reentrant)
        test.assert_true(loader._internal.plugin_state[name].loaded)
        test.assert_false(loader._internal.plugin_state[name].loading)
      end)

      restore()
      if not ok then error(err) end
    end,
  },

  -- Bug 3: Single-table dependencies silently dropped or stripped of name/version
  {
    name = 'bug3: parse_dependencies and dag handle single-table dependencies with named fields',
    fn = function()
      local utils = require('resonance.utils')
      local dag = require('resonance.loader.dag')

      -- Case 1: { src = ..., version = ... } (no [1])
      local d1 = utils.parse_dependencies({
        dependencies = { src = 'https://github.com/nvim-lua/plenary.nvim', version = 'v0.1.4' },
      })
      test.assert_eq(#d1, 1)
      test.assert_eq(d1[1].name, 'plenary.nvim')
      test.assert_eq(d1[1].raw.src, 'https://github.com/nvim-lua/plenary.nvim')
      test.assert_eq(d1[1].raw.version, 'v0.1.4')

      -- Case 2: { 'url', name = 'custom-dep', version = 'v2.0.0' }
      local d2 = utils.parse_dependencies({
        dependencies = { 'https://github.com/nvim-lua/plenary.nvim', name = 'custom-dep', version = 'v2.0.0' },
      })
      test.assert_eq(#d2, 1)
      test.assert_eq(d2[1].name, 'custom-dep')
      test.assert_eq(d2[1].raw.src, 'https://github.com/nvim-lua/plenary.nvim')
      test.assert_eq(d2[1].raw.name, 'custom-dep')
      test.assert_eq(d2[1].raw.version, 'v2.0.0')

      -- Case 3: dag.get_dag_data sees both shapes in nodes and edges
      local specs = {
        plugA = {
          dependencies = { src = 'https://github.com/nvim-lua/plenary.nvim', version = 'v0.1.4' },
          event = 'VimEnter',
        },
        plugB = {
          dependencies = { 'https://github.com/nvim-lua/plenary.nvim', name = 'custom-dep', version = 'v2.0.0' },
          event = 'VimEnter',
        },
      }
      local scanner_info = {
        total = 2,
        plugins = {
          name = { 'plenary.nvim', 'custom-dep' },
          loaded = { false, false },
          trigger = { nil, nil },
          type = { 'opt', 'opt' },
          disabled = { false, false },
        },
      }
      local nodes, edges = dag.get_dag_data(specs, {}, scanner_info, {})
      test.assert_eq(#edges.plugA, 1)
      test.assert_eq(edges.plugA[1], 'plenary.nvim')
      test.assert_eq(#edges.plugB, 1)
      test.assert_eq(edges.plugB[1], 'custom-dep')
      test.assert_not_nil(nodes['plenary.nvim'])
      test.assert_not_nil(nodes['custom-dep'])
    end,
  },

  -- Bug 4: Multi-plugin spec silently skips top-level setup when member 1 was already loaded
  {
    name = 'bug4: multi-plugin spec runs top-level setup once when member 1 was already loaded',
    fn = function()
      local builds = require('resonance.builds')
      local setup_mod = require('resonance.loader.setup')
      builds._reset()
      setup_mod._reset()

      local top_calls = 0
      local ctx = {
        setup = function() top_calls = top_calls + 1 end,
        plugins = {
          { src = 'https://example.com/m1' },
          { src = 'https://example.com/m2' },
          { src = 'https://example.com/m3' },
        },
        parsed_names = { 'm1', 'm2', 'm3' },
        deferred = nil,
      }

      -- Member 1 is already loaded; members 2 and 3 are not.
      -- Top-level setup should run once (for member 2), not 0 times and not 2 times.
      setup_mod.setup_members(ctx, { true, false, false }, {}, false)
      test.assert_eq(top_calls, 1)

      -- Split/deferred run_setups must also run top-level setup only once.
      local split_calls = 0
      local b3 = fresh('split-m3')
      builds.start(b3)
      local ctx2 = {
        setup = function() split_calls = split_calls + 1 end,
        plugins = {
          { src = 'https://example.com/s1' },
          { src = 'https://example.com/s2' },
          { src = 'https://example.com/' .. b3 },
        },
        parsed_names = { 's1', 's2', b3 },
        deferred = nil,
      }
      local done = false
      setup_mod.setup_members(ctx2, { true, false, false }, { [3] = true }, false, nil, function()
        done = true
      end)
      -- Member 2 ran immediately and invoked top-level setup once.
      test.assert_eq(split_calls, 1)
      builds.finish(b3, true)
      vim.wait(200, function() return done end, 10)
      test.assert_true(done)
      -- Member 3 settled later and must NOT run top-level setup a second time.
      test.assert_eq(split_calls, 1)

      builds._reset()
      setup_mod._reset()
    end,
  },

  -- Bug 5: spec.extract_names() misaligns parsed_names with pack_plugins and plugins on nameless entries
  {
    name = 'bug5: extract_names filters nameless entries so names, pack_plugins, and plugins stay 1:1 aligned',
    fn = function()
      local spec = require('resonance.loader.spec')
      local loader = require('resonance.loader')
      loader._reset()

      local setup_b = function() end
      local notices, restore = h.with_capture(function()
        local names, pack_plugins, valid_plugins = spec.extract_names({
          {},
          { 'https://github.com/user/valid-plug.nvim', setup = setup_b, build = 'make' },
        })
        test.assert_eq(#names, 1)
        test.assert_eq(#pack_plugins, 1)
        test.assert_eq(#valid_plugins, 1)
        test.assert_eq(names[1], 'valid-plug.nvim')
        test.assert_eq(pack_plugins[1].src, 'https://github.com/user/valid-plug.nvim')
        test.assert_eq(valid_plugins[1].setup, setup_b)
        test.assert_eq(valid_plugins[1].build, 'make')
      end)
      vim.wait(50, function() return #notices >= 1 end, 10)
      restore()
      test.assert_true(#notices >= 1, 'nameless entry should emit a warning')

      -- Verify loader.load keeps build_hooks and spec_urls aligned when entry 1 is nameless.
      local plug_name = fresh('aligned-plug')
      local notices2, restore2 = h.with_capture(function()
        loader.load({
          plugin = {
            {},
            { 'https://example.com/' .. plug_name, build = 'echo ok' },
          },
          cmd = 'ResonanceAlignedCmd',
        })
      end)
      vim.wait(50, function() return #notices2 >= 1 end, 10)
      restore2()
      pcall(vim.api.nvim_del_user_command, 'ResonanceAlignedCmd')

      test.assert_true(#notices2 >= 1)
      test.assert_eq(loader.build_hooks[plug_name], 'echo ok')
      test.assert_eq(loader.spec_urls['https://example.com/' .. plug_name], plug_name)
      loader._reset()
    end,
  },

  -- Bug 6 + cross-worker contract: record_disabled() preserves custom name and stores dependencies
  {
    name = 'bug6: record_disabled preserves custom name for { url, name = custom } and stores dependencies',
    fn = function()
      local loader = require('resonance.loader')
      local registry = require('resonance.registry')
      loader._reset()

      local custom = fresh('disabled-custom')
      local deps = { 'https://example.com/disabled-dep.nvim' }

      loader.load({
        { 'https://example.com/original-repo.nvim', name = custom },
        cond = false,
        cmd = 'DisabledCustomCmd',
        dependencies = deps,
      })

      local entry = registry.disabled_plugins[custom]
      test.assert_not_nil(entry, 'disabled plugin must be recorded under custom name')
      test.assert_nil(registry.disabled_plugins['original-repo.nvim'])
      test.assert_eq(entry.reason, 'cond')
      test.assert_eq(entry.url, 'https://example.com/original-repo.nvim')
      test.assert_eq(entry.dependencies, deps)
      loader._reset()
    end,
  },

  -- Bug 7: Single cmd table with positional [1] and opts drops opts
  {
    name = 'bug7: single cmd table with positional [1] preserves opts in parse_config and parse_trigger',
    fn = function()
      local spec = require('resonance.loader.spec')
      local utils = require('resonance.utils')

      local parsed = spec.parse_config({
        src = 'https://example.com/cmd-opts-plug',
        cmd = { 'MyPosCmd', opts = { nargs = 0 } },
      })
      test.assert_not_nil(parsed)
      test.assert_eq(#parsed.cmd, 1)
      test.assert_eq(type(parsed.cmd[1]), 'table')
      test.assert_eq(parsed.cmd[1][1], 'MyPosCmd')
      test.assert_eq(parsed.cmd[1].opts.nargs, 0)

      -- parse_trigger works on both unwrapped (e.g. disabled spec) and wrapped forms
      local trig_unwrapped = utils.parse_trigger({
        cmd = { 'MyPosCmd', opts = { nargs = 0 } },
      })
      test.assert_eq(trig_unwrapped, '󰘳 MyPosCmd')
      local trig_wrapped = utils.parse_trigger(parsed)
      test.assert_eq(trig_wrapped, '󰘳 MyPosCmd')
    end,
  },

  -- Bug 8: normalize_events clobbers nested descriptor pattern and drops outer pattern on all-descriptor lists
  {
    name = 'bug8: normalize_events preserves nested descriptor pattern and applies outer pattern to all-descriptor lists',
    fn = function()
      local utils = require('resonance.utils')

      -- Mixed list: outer pattern fills missing patterns, does not clobber nested descriptor's pattern
      local nested = { event = 'BufEnter', pattern = '*.md' }
      local mixed = utils.normalize_events({
        'BufReadPost',
        nested,
        { 'User', pattern = 'MyUser' },
        pattern = '*.lua',
      })
      test.assert_eq(#mixed, 3)
      test.assert_eq(mixed[1].event, 'BufReadPost')
      test.assert_eq(mixed[1].pattern, '*.lua')
      test.assert_eq(mixed[2].event, 'BufEnter')
      test.assert_eq(mixed[2].pattern, '*.md')
      test.assert_eq(mixed[3].event, 'User')
      test.assert_eq(mixed[3].pattern, 'MyUser')
      test.assert_true(mixed[3].user)

      -- All-descriptor list with outer pattern: applies to patternless native descriptors only
      local d_no_pat = { event = 'BufReadPost' }
      local d_with_pat = { event = 'BufEnter', pattern = '*.md' }
      local d_user = { event = 'User', pattern = 'MyUser' }
      local all_desc = utils.normalize_events({
        d_no_pat,
        d_with_pat,
        d_user,
        pattern = '*.lua',
      })
      test.assert_eq(#all_desc, 3)
      test.assert_eq(all_desc[1].event, 'BufReadPost')
      test.assert_eq(all_desc[1].pattern, '*.lua')
      -- Caller's descriptor table must not be mutated
      test.assert_nil(d_no_pat.pattern)
      test.assert_eq(all_desc[2].event, 'BufEnter')
      test.assert_eq(all_desc[2].pattern, '*.md')
      test.assert_eq(all_desc[3].event, 'User')
      test.assert_eq(all_desc[3].pattern, 'MyUser')
      test.assert_true(all_desc[3].user)
    end,
  },

  -- Bug 9: Multi-member spec only marked _replay_done on parsed_names[1]
  {
    name = 'bug9: multi-member spec marks _replay_done on all members for get_replay_info()',
    fn = function()
      local loader = require('resonance.loader')
      local pack_mod = require('resonance.loader.pack')
      loader._reset()

      local a = fresh('multi-replay-a')
      local b = fresh('multi-replay-b')
      local orig_install = pack_mod.pack_install
      local orig_installed = pack_mod.is_installed
      local orig_packadd = pack_mod.packadd_plugin
      pack_mod.pack_install = function() return true, nil end
      pack_mod.is_installed = function() return true end
      pack_mod.packadd_plugin = function() return true, nil end

      local buf = vim.api.nvim_create_buf(false, true)
      local ok, err = pcall(function()
        loader.load({
          plugin = {
            'https://example.com/' .. a,
            'https://example.com/' .. b,
          },
          event = 'BufReadPost',
        })

        vim.api.nvim_exec_autocmds('BufReadPost', { buf = buf, modeline = false })

        test.assert_true(loader.specs[a] and loader.specs[a]._replay_done == true,
          'first member must be marked _replay_done')
        test.assert_true(loader.specs[b] and loader.specs[b]._replay_done == true,
          'second member must also be marked _replay_done')

        local replay_info = loader.get_replay_info()
        test.assert_not_nil(replay_info[a], 'get_replay_info() missing first member')
        test.assert_not_nil(replay_info[b], 'get_replay_info() missing second member')
      end)

      pack_mod.pack_install = orig_install
      pack_mod.is_installed = orig_installed
      pack_mod.packadd_plugin = orig_packadd
      if vim.api.nvim_buf_is_valid(buf) then vim.api.nvim_buf_delete(buf, { force = true }) end
      loader._reset()
      if not ok then error(err, 0) end
    end,
  },

  -- Bug 10: load_times should not include synchronous build-wait time
  {
    name = 'bug10: load_times excludes synchronous build-wait time on user-initiated load',
    fn = function()
      local loader = require('resonance.loader')
      local registry = require('resonance.registry')
      local builds = require('resonance.builds')
      local pack_mod = require('resonance.loader.pack')
      loader._reset()
      builds._reset()

      local name = fresh('wait-time-plug')
      local cmd_name = 'ResoWaitTimeCmd' .. tostring(vim.uv.hrtime() % 100000)
      local orig_install = pack_mod.pack_install
      local orig_installed = pack_mod.is_installed
      local orig_packadd = pack_mod.packadd_plugin
      local orig_dir = pack_mod.get_plugin_dir
      pack_mod.pack_install = function() return true, nil end
      pack_mod.is_installed = function() return true end
      pack_mod.packadd_plugin = function() return true, nil end
      pack_mod.get_plugin_dir = function() return nil end

      local ok, err = pcall(function()
        loader.load({
          src = 'https://example.com/' .. name,
          cmd = cmd_name,
          build = 'echo ok',
          setup = function()
            vim.api.nvim_create_user_command(cmd_name, function() end, {})
          end,
        })

        -- Simulate a build that is already running and takes ~150 ms to finish.
        builds.start(name)
        vim.defer_fn(function()
          builds.finish(name, true)
        end, 150)

        local t0 = vim.uv.hrtime()
        vim.cmd(cmd_name)
        local wall_ms = (vim.uv.hrtime() - t0) / 1e6

        test.assert_true(wall_ms >= 120, 'command should have waited for the in-flight build')
        local recorded = registry.load_times[name]
        test.assert_not_nil(recorded, 'load_times entry should be recorded')
        test.assert_true(recorded < 100,
          string.format('load_times (%.2f ms) should exclude build-wait time (wall %.2f ms)', recorded, wall_ms))
      end)

      pcall(vim.api.nvim_del_user_command, cmd_name)
      pack_mod.pack_install = orig_install
      pack_mod.is_installed = orig_installed
      pack_mod.packadd_plugin = orig_packadd
      pack_mod.get_plugin_dir = orig_dir
      builds._reset()
      loader._reset()
      if not ok then error(err, 0) end
    end,
  },

})
