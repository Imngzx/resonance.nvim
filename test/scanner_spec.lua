-- Tests for resonance.scanner
-- Run with: nvim --headless -c "luafile test/runner.lua" -c "luafile test/scanner_spec.lua" -c "lua test.print_summary()" -c "qall"

local scanner = require('resonance.scanner')

test.run_suite('resonance.scanner', {

  {
    name = 'get_info: returns plugin list structure',
    fn = function()
      local info = scanner.get_info()
      test.assert_not_nil(info)
      test.assert_not_nil(info.plugins)
      test.assert_not_nil(info.plugins.name)
      test.assert_not_nil(info.plugins.type)
      test.assert_not_nil(info.plugins.path)
      test.assert_not_nil(info.plugins.loaded)
      test.assert_not_nil(info.plugins.trigger)
      test.assert_not_nil(info.total)
      test.assert_not_nil(info.loaded)
      test.assert_not_nil(info.pack_dir)
    end,
  },

  {
    name = 'get_info: offline=true by default',
    fn = function()
      local info = scanner.get_info()
      test.assert_not_nil(info)
    end,
  },

  {
    name = 'get_info: returns correct types',
    fn = function()
      local info = scanner.get_info()
      test.assert_eq(type(info.total), 'number')
      test.assert_eq(type(info.loaded), 'number')
      test.assert_eq(type(info.pack_dir), 'string')
      test.assert_eq(type(info.plugins.name), 'table')
    end,
  },

  {
    name = 'get_detailed_info: returns extended info',
    fn = function()
      local info = scanner.get_detailed_info()
      test.assert_not_nil(info)
      test.assert_not_nil(info.plugins)
    end,
  },

  {
    name = 'get_detailed_info: populates rev_to field',
    fn = function()
      local info = scanner.get_detailed_info()
      test.assert_not_nil(info.plugins.rev_to)

      -- rev_to is sparse (only resolvable plugins get a value), so
      -- count entries instead of using #.
      local rev_to_count = 0
      for _ in pairs(info.plugins.rev_to) do rev_to_count = rev_to_count + 1 end
      test.assert_true(rev_to_count > 0)

      -- No entry may fall outside the reported plugin range.
      for i in pairs(info.plugins.rev_to) do
        test.assert_true(i >= 1 and i <= info.total)
      end
    end,
  },

  {
    name = 'get_detailed_info: differs from fast path by requesting info',
    fn = function()
      local fast = scanner.get_info()
      local detailed = scanner.get_detailed_info()

      -- The fast path must not populate the detailed-only column.
      test.assert_nil(fast.plugins.rev_to[1])

      -- The detailed path must request info, so at least one plugin resolves a
      -- target revision.
      local populated = false
      for i = 1, detailed.total do
        if detailed.plugins.rev_to[i] ~= nil then
          populated = true
          break
        end
      end
      test.assert_true(populated)
    end,
  },

  {
    name = 'get_info: plugins arrays same length',
    fn = function()
      local info = scanner.get_info()
      local p = info.plugins
      test.assert_eq(#p.name, info.total)
      test.assert_eq(#p.type, info.total)
      test.assert_eq(#p.path, info.total)
      test.assert_eq(#p.loaded, info.total)
      test.assert_eq(#p.disabled, info.total)
      test.assert_eq(#p.orphan, info.total)
      test.assert_eq(#p.trigger, info.total)
    end,
  },

  {
    name = 'get_info: loaded count matches loaded=true entries',
    fn = function()
      local info = scanner.get_info()
      local loaded_count = 0
      for i = 1, info.total do
        if info.plugins.loaded[i] then loaded_count = loaded_count + 1 end
      end
      test.assert_eq(loaded_count, info.loaded)
    end,
  },

  {
    name = 'load_times: table exists',
    fn = function()
      test.assert_not_nil(scanner.load_times)
      test.assert_eq(type(scanner.load_times), 'table')
    end,
  },

  {
    name = 'fallback: loaded count matches loaded=true entries',
    fn = function()
      local orig_pack = rawget(vim, 'pack') or vim.pack
      require('resonance.utils').disable_pack()
      package.loaded['resonance.scanner'] = nil
      local fallback_scanner = require('resonance.scanner')

      local info = fallback_scanner.get_info()
      test.assert_not_nil(info)
      test.assert_not_nil(info.plugins)

      -- The fallback must agree with itself about which plugins are loaded.
      local loaded_count = 0
      for i = 1, info.total do
        if info.plugins.loaded[i] then loaded_count = loaded_count + 1 end
      end
      test.assert_eq(loaded_count, info.loaded)

      local all_arrays_same_length = #info.plugins.name == info.total
        and #info.plugins.type == info.total
        and #info.plugins.path == info.total
        and #info.plugins.loaded == info.total
        and #info.plugins.trigger == info.total
        and #info.plugins.disabled == info.total
        and #info.plugins.orphan == info.total
      test.assert_true(all_arrays_same_length)

      require('resonance.utils').restore_pack(orig_pack)
      package.loaded['resonance.scanner'] = nil
    end,
  },

  {
    name = 'fallback: discovers real plugin directories',
    fn = function()
      local orig_pack = rawget(vim, 'pack') or vim.pack
      require('resonance.utils').disable_pack()
      package.loaded['resonance.scanner'] = nil
      local fallback_scanner = require('resonance.scanner')

      local info = fallback_scanner.get_info()
      test.assert_true(info.total > 0)

      -- Names must be plugin directories, never the pack layout segments.
      for i = 1, info.total do
        local name = info.plugins.name[i]
        test.assert_not_eq(name, 'opt')
        test.assert_not_eq(name, 'start')
        test.assert_true(vim.uv.fs_stat(info.plugins.path[i]) ~= nil)
        test.assert_eq(info.plugins.type[i], 'opt')
      end

      require('resonance.utils').restore_pack(orig_pack)
      package.loaded['resonance.scanner'] = nil
    end,
  },

  {
    name = 'fallback: does not report unloaded plugins as loaded',
    fn = function()
      local orig_pack = rawget(vim, 'pack') or vim.pack
      require('resonance.utils').disable_pack()
      package.loaded['resonance.scanner'] = nil
      local fallback_scanner = require('resonance.scanner')

      local info = fallback_scanner.get_info()
      local rtps = {}
      for _, p in ipairs(vim.api.nvim_list_runtime_paths()) do
        rtps[vim.fs.normalize(p)] = true
      end

      -- Every plugin reported as loaded must actually be on the runtime path.
      for i = 1, info.total do
        if info.plugins.loaded[i] then
          test.assert_true(rtps[vim.fs.normalize(info.plugins.path[i])] ~= nil)
        end
      end

      require('resonance.utils').restore_pack(orig_pack)
      package.loaded['resonance.scanner'] = nil
    end,
  },

  {
    name = 'fallback: disabled plugins are excluded from loaded count',
    fn = function()
      local orig_pack = rawget(vim, 'pack') or vim.pack
      require('resonance.utils').disable_pack()
      package.loaded['resonance.scanner'] = nil
      local fallback_scanner = require('resonance.scanner')

      local info = fallback_scanner.get_info()
      for i = 1, info.total do
        if info.plugins.disabled[i] then
          test.assert_false(info.plugins.loaded[i])
        end
      end

      require('resonance.utils').restore_pack(orig_pack)
      package.loaded['resonance.scanner'] = nil
    end,
  },

  {
    name = 'get_info: classifies backslash opt paths as opt (Windows)',
    fn = function()
      local utils = require('resonance.utils')
      local orig_pack = rawget(vim, 'pack')
      rawset(vim, 'pack', {
        get = function()
          return {
            {
              path = 'C:\\Users\\dev\\AppData\\Local\\nvim-data\\site\\pack\\core\\opt\\win-opt-plug',
              spec = { name = 'win-opt-plug' },
            },
            {
              path = 'C:\\Users\\dev\\AppData\\Local\\nvim-data\\site\\pack\\core\\start\\win-start-plug',
              spec = { name = 'win-start-plug' },
            },
          }
        end,
      })
      utils.reset_pack_cache()

      local live_scanner = require('resonance.scanner')
      local info = live_scanner.get_info()
      local types = {}
      for i = 1, info.total do
        types[info.plugins.name[i]] = info.plugins.type[i]
      end

      utils.restore_pack(orig_pack)

      test.assert_eq(types['win-opt-plug'], 'opt')
      test.assert_eq(types['win-start-plug'], 'start')
    end,
  },

  {
    name = 'orphan: nothing is flagged before VeryLazy fires',
    fn = function()
      local utils = require('resonance.utils')
      local registry = require('resonance.registry')
      local orig_pack = rawget(vim, 'pack')

      registry.verylazy_fired = false
      rawset(vim, 'pack', {
        get = function()
          return {
            {
              path = '/tmp/pack/core/opt/unmanaged-plug',
              active = false,
              spec = { name = 'unmanaged-plug' },
            },
          }
        end,
      })
      utils.reset_pack_cache()

      local live_scanner = require('resonance.scanner')
      local info = live_scanner.get_info()
      utils.restore_pack(orig_pack)

      test.assert_eq(info.total, 1)
      test.assert_false(info.plugins.orphan[1])
    end,
  },

  {
    name = 'orphan: unloaded lazy plugins, dependencies, cond=false, and active plugins are never flagged',
    fn = function()
      local utils = require('resonance.utils')
      local registry = require('resonance.registry')
      local loader = require('resonance.loader')
      local orig_pack = rawget(vim, 'pack')

      -- Register unloaded lazy specs across every trigger type + lazy=true,
      -- with dependencies in string, list, and table forms, plus a cond=false spec.
      loader.load({
        { src = 'https://example.com/user/lazy-event', event = 'InsertEnter', dependencies = 'https://example.com/user/dep-str' },
        { src = 'https://example.com/user/lazy-cmd', cmd = 'LazyCmd', dependencies = { 'https://example.com/user/dep-list-1', { src = 'https://example.com/user/dep-list-2', name = 'dep-custom-name' } } },
        { src = 'https://example.com/user/lazy-ft', ft = 'rust', dependencies = { src = 'https://example.com/user/dep-table', name = 'dep-single-table' } },
        { src = 'https://example.com/user/lazy-keys', keys = { { 'n', '<leader>zz', '<cmd>echo 1<cr>' } } },
        { src = 'https://example.com/user/lazy-flag', lazy = true },
        { src = 'https://example.com/user/disabled-cond', event = 'BufReadPost', cond = false },
      })
      registry.verylazy_fired = true

      rawset(vim, 'pack', {
        get = function()
          return {
            -- Active plugin added outside Resonance (e.g. resonance.nvim itself)
            { path = '/tmp/pack/core/opt/resonance.nvim', active = true, spec = { name = 'resonance.nvim' } },
            -- Unloaded lazy specs (inactive in vim.pack)
            { path = '/tmp/pack/core/opt/lazy-event', active = false, spec = { name = 'lazy-event' } },
            { path = '/tmp/pack/core/opt/lazy-cmd', active = false, spec = { name = 'lazy-cmd' } },
            { path = '/tmp/pack/core/opt/lazy-ft', active = false, spec = { name = 'lazy-ft' } },
            { path = '/tmp/pack/core/opt/lazy-keys', active = false, spec = { name = 'lazy-keys' } },
            { path = '/tmp/pack/core/opt/lazy-flag', active = false, spec = { name = 'lazy-flag' } },
            -- Dependencies declared only inside `dependencies`
            { path = '/tmp/pack/core/opt/dep-str', active = false, spec = { name = 'dep-str' } },
            { path = '/tmp/pack/core/opt/dep-list-1', active = false, spec = { name = 'dep-list-1' } },
            { path = '/tmp/pack/core/opt/dep-custom-name', active = false, spec = { name = 'dep-custom-name' } },
            { path = '/tmp/pack/core/opt/dep-single-table', active = false, spec = { name = 'dep-single-table' } },
            -- cond = false plugin still on disk
            { path = '/tmp/pack/core/opt/disabled-cond', active = false, spec = { name = 'disabled-cond' } },
            -- True unmanaged inactive orphans
            { path = '/tmp/pack/core/opt/true-orphan-a', active = false, spec = { name = 'true-orphan-a' } },
            { path = '/tmp/pack/core/opt/true-orphan-b', active = false, spec = { name = 'true-orphan-b' } },
          }
        end,
      })
      utils.reset_pack_cache()

      local live_scanner = require('resonance.scanner')
      local info = live_scanner.get_info()
      utils.restore_pack(orig_pack)

      local orphan_map = {}
      for i = 1, info.total do
        orphan_map[info.plugins.name[i]] = info.plugins.orphan[i]
      end

      -- None of the managed, dependency, disabled, or active plugins may be flagged.
      test.assert_false(orphan_map['resonance.nvim'])
      test.assert_false(orphan_map['lazy-event'])
      test.assert_false(orphan_map['lazy-cmd'])
      test.assert_false(orphan_map['lazy-ft'])
      test.assert_false(orphan_map['lazy-keys'])
      test.assert_false(orphan_map['lazy-flag'])
      test.assert_false(orphan_map['dep-str'])
      test.assert_false(orphan_map['dep-list-1'])
      test.assert_false(orphan_map['dep-custom-name'])
      test.assert_false(orphan_map['dep-single-table'])
      test.assert_false(orphan_map['disabled-cond'])

      -- Only the two unmanaged inactive plugins are flagged as orphans.
      test.assert_true(orphan_map['true-orphan-a'])
      test.assert_true(orphan_map['true-orphan-b'])
    end,
  },

  {
    name = 'orphan: detection in scanner does not require the loader',
    fn = function()
      local utils = require('resonance.utils')
      local orig_pack = rawget(vim, 'pack')

      package.loaded['resonance.loader'] = nil
      package.loaded['resonance.scanner'] = nil
      local registry = require('resonance.registry')
      registry.verylazy_fired = true
      registry.specs['lazy-parent'] = { dependencies = { 'https://example.com/u/lazy-dep' } }

      rawset(vim, 'pack', {
        get = function()
          return {
            { path = '/tmp/pack/core/opt/lazy-dep', active = false, spec = { name = 'lazy-dep' } },
            { path = '/tmp/pack/core/opt/real-orphan', active = false, spec = { name = 'real-orphan' } },
          }
        end,
      })
      utils.reset_pack_cache()

      local live_scanner = require('resonance.scanner')
      local info = live_scanner.get_info()
      utils.restore_pack(orig_pack)

      test.assert_nil(package.loaded['resonance.loader'],
        'orphan detection in scanner must not load the loader')

      local orphan_map = {}
      for i = 1, info.total do
        orphan_map[info.plugins.name[i]] = info.plugins.orphan[i]
      end
      test.assert_false(orphan_map['lazy-dep'])
      test.assert_true(orphan_map['real-orphan'])
    end,
  },

  {
    name = 'orphan: plugin loaded via :packadd (on rtp, active=false) is never flagged',
    fn = function()
      local utils = require('resonance.utils')
      local registry = require('resonance.registry')
      local orig_pack = rawget(vim, 'pack')

      -- Pick a path that is actually on runtimepath (simulating manual
      -- `git clone` + `vim.cmd.packadd('resonance.nvim')` without vim.pack.add).
      local rtp_paths = vim.api.nvim_list_runtime_paths()
      local loaded_path = rtp_paths[1]
      registry.verylazy_fired = true

      rawset(vim, 'pack', {
        get = function()
          return {
            { path = loaded_path, active = false, spec = { name = 'resonance.nvim' } },
            { path = '/tmp/pack/core/opt/unloaded-orphan', active = false, spec = { name = 'unloaded-orphan' } },
          }
        end,
      })
      utils.reset_pack_cache()

      local live_scanner = require('resonance.scanner')
      local info = live_scanner.get_info()
      utils.restore_pack(orig_pack)

      local orphan_map, loaded_map = {}, {}
      for i = 1, info.total do
        orphan_map[info.plugins.name[i]] = info.plugins.orphan[i]
        loaded_map[info.plugins.name[i]] = info.plugins.loaded[i]
      end
      test.assert_true(loaded_map['resonance.nvim'])
      test.assert_false(orphan_map['resonance.nvim'])
      test.assert_true(orphan_map['unloaded-orphan'])
    end,
  },
})

test.print_summary()