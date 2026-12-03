-- Tests for resonance.loader.init (main loader)
-- Run with: nvim --headless -c "luafile test/runner.lua" -c "luafile test/loader_spec.lua" -c "lua test.print_summary()" -c "qall"

local loader = require('resonance.loader')
local utils = require('resonance.utils')

test.run_suite('resonance.loader.init', {

  {
    name = 'get_plugin_dir: returns path for installed plugin',
    fn = function()
      local dir = loader.get_plugin_dir('resonance.nvim')
      test.assert_not_nil(dir)
      test.assert_true(type(dir) == 'string')
      test.assert_true(dir:match('resonance.nvim'))
    end,
  },

  {
    name = 'get_plugin_dir: returns nil for non-existent plugin',
    fn = function()
      local dir = loader.get_plugin_dir('nonexistent-plugin-xyz')
      test.assert_nil(dir)
    end,
  },

  {
    name = 'get_plugin_dir: the cache is dropped when a plugin is installed',
    fn = function()
      -- The cache of plugin directories is built once and then reused. A
      -- plugin installed during the session was not in it, so the lookup
      -- returned nil for a plugin that was on disk -- and the build hook
      -- for it was skipped.
      local live_loader = require('resonance.loader')
      live_loader._reset()

      -- Warm the cache, so it holds no entry for the plugin yet.
      test.assert_nil(live_loader.get_plugin_dir('cache-inval-plugin'),
        'the plugin was already in the cache')

      -- Now report the plugin as installed and fire PackChanged, which is
      -- what vim.pack does after an install.
      local orig_get = nil
      local pack = rawget(vim, 'pack')
      if type(pack) == 'table' and type(pack.get) == 'function' then
        orig_get = pack.get
        pack.get = function()
          return {
            { spec = { name = 'cache-inval-plugin' }, path = '/tmp/cache-inval-plugin' },
          }
        end
      end

      vim.api.nvim_exec_autocmds('PackChanged', {
        modeline = false,
        data = { kind = 'install', spec = { name = 'cache-inval-plugin' } },
      })
      vim.wait(100)

      local dir = live_loader.get_plugin_dir('cache-inval-plugin')
      if orig_get then pack.get = orig_get end
      live_loader._reset()

      test.assert_not_nil(dir, 'the cache was not dropped when the plugin was installed')
      test.assert_eq(dir, '/tmp/cache-inval-plugin')
    end,
  },

  {
    name = 'get_plugin_dir: fallback scan resolves real plugin dirs',
    fn = function()
      -- vim.pack is lazily rehydrated by the vim metatable, so nil it out via
      -- rawset to actually exercise the filesystem fallback.
      local orig_pack = rawget(vim, 'pack') or vim.pack
      require('resonance.utils').disable_pack()
      loader._reset()
      package.loaded['resonance.loader'] = nil
      local fallback_loader = require('resonance.loader')

      local dir = fallback_loader.get_plugin_dir('resonance.nvim')
      test.assert_not_nil(dir)
      -- The resolved path must point at the plugin itself, not a pack segment.
      test.assert_not_eq(dir:match('/opt$'), '/opt')
      test.assert_not_eq(dir:match('/start$'), '/start')
      test.assert_true(dir:match('/opt/resonance%.nvim$') ~= nil)
      test.assert_true(vim.uv.fs_stat(dir) ~= nil)

      require('resonance.utils').restore_pack(orig_pack)
      loader._reset()
      package.loaded['resonance.loader'] = nil
    end,
  },

  {
    name = 'plugin_triggers: table exists',
    fn = function()
      test.assert_not_nil(loader.plugin_triggers)
      test.assert_eq(type(loader.plugin_triggers), 'table')
    end,
  },

  {
    name = 'specs: table exists',
    fn = function()
      test.assert_not_nil(loader.specs)
      test.assert_eq(type(loader.specs), 'table')
    end,
  },

  {
    name = 'build_hooks: table exists',
    fn = function()
      test.assert_not_nil(loader.build_hooks)
      test.assert_eq(type(loader.build_hooks), 'table')
    end,
  },

  {
    name = 'get_dag_data: returns nodes and edges',
    fn = function()
      local nodes, edges = loader.get_dag_data()
      test.assert_not_nil(nodes)
      test.assert_not_nil(edges)
      test.assert_eq(type(nodes), 'table')
      test.assert_eq(type(edges), 'table')
    end,
  },

  {
    name = 'get_replay_info: returns replay info',
    fn = function()
      local info = loader.get_replay_info()
      test.assert_not_nil(info)
      test.assert_eq(type(info), 'table')
    end,
  },

  {
    name = 'fired state: the buffer is forgotten when it is wiped',
    fn = function()
      -- fired_events[buf] and fired_groups[buf] are keyed by buffer id.
      -- Without pruning, every buffer a user ever opened stayed in those
      -- tables for the whole session.
      local api = vim.api
      local buf = api.nvim_create_buf(false, true)
      api.nvim_exec_autocmds('BufReadPre', { buf = buf, modeline = false })
      api.nvim_exec_autocmds('BufEnter', { buf = buf, modeline = false })

      local live_loader = require('resonance.loader')
      test.assert_true(live_loader.has_fired('BufReadPre', buf),
        'the event was not recorded for the buffer')

      api.nvim_buf_delete(buf, { force = true })
      vim.wait(100)

      test.assert_false(live_loader.has_fired('BufReadPre', buf),
        'the fired state still holds the wiped buffer')
    end,
  },

  {
    name = 'the setup closure is not retained after the plugin loads',
    fn = function()
      -- The loader keeps a spec per plugin for the whole session. If that
      -- copy carried the setup closure, everything the closure captured
      -- stayed reachable for as long as Neovim ran.
      local live_loader = require('resonance.loader')
      local packs = vim.pack.get(nil, { offline = true, info = false })
      if not packs or not packs[1] then return end

      local target = packs[1].spec.name
      local config = {
        plugin = target,
        setup = function() end,
      }
      live_loader.load(config)
      vim.wait(300)

      local retained = live_loader.specs[target]
      test.assert_not_nil(retained, 'the spec was not retained')
      test.assert_nil(retained.setup, 'the retained spec still holds the setup closure')
      test.assert_nil(retained.config, 'the retained spec still holds the config closure')
      -- The user's own table must not be mutated by the loader.
      test.assert_not_nil(config.setup, "the loader cleared the user's setup field")
    end,
  },
})

test.print_summary()