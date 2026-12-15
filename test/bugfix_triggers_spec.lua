-- Regression tests for trigger and replay bugfixes.
--
-- Run with: test/dev_env.sh test test/bugfix_triggers_spec.lua

local api = vim.api
local h = dofile('test/helpers.lua')
local live = h.live
local capture_and_wait = h.capture_and_wait
local noticed = h.noticed
local scratch_group = h.scratch_group

local function leader_lhs(rest)
  local leader = vim.g.mapleader
  if leader == nil or leader == '' then leader = '\\' end
  return leader .. rest
end

test.run_suite('resonance.bugfix.triggers', {

  {
    name = 'cmd: opts with count clears default range and registers cleanly',
    fn = function()
      local ok, err = pcall(_G.resonance.load, {
        src = 'https://github.com/test/cmd-count-opt',
        cmd = {
          { name = 'ResonanceCmdCountBool', opts = { count = true } },
          { name = 'ResonanceCmdCountNum', opts = { count = 5 } },
        },
        setup = function() end,
      })
      test.assert_true(ok, 'load with count cmd opts failed: ' .. tostring(err))

      local cmds = api.nvim_get_commands({})
      test.assert_not_nil(cmds['ResonanceCmdCountBool'], 'count=true command was not registered')
      test.assert_not_nil(cmds['ResonanceCmdCountNum'], 'count=5 command was not registered')
      test.assert_eq(cmds['ResonanceCmdCountNum'].count, '5')

      pcall(api.nvim_del_user_command, 'ResonanceCmdCountBool')
      pcall(api.nvim_del_user_command, 'ResonanceCmdCountNum')
    end,
  },

  {
    name = 'cmd: invalid command reports error, skips teardown, and does not abort registration',
    fn = function()
      local triggers = require('resonance.loader.triggers')
      local teardown
      local notices = capture_and_wait(function()
        teardown = triggers.register_cmd({
          cmd = {
            -- Lowercase user command name is rejected by Neovim.
            'lowercaseBadCmd',
            -- Explicit count + range together is rejected by Neovim.
            { name = 'ResonanceBadRangeCount', opts = { count = true, range = true } },
            -- Valid command after invalid ones must still register.
            'ResonanceGoodAfterBad',
          },
        }, function() end, nil, nil, 'bad-cmd-plugin')
      end, 200)

      local cmds = api.nvim_get_commands({})
      test.assert_not_nil(cmds['ResonanceGoodAfterBad'],
        'valid command after invalid command was not registered')
      test.assert_eq(#teardown, 1,
        'only the valid command should have a teardown callback, got ' .. #teardown)
      test.assert_true(noticed(notices, 'lowercaseBadCmd'),
        'lowercase command error was not reported: ' .. vim.inspect(notices))
      test.assert_true(noticed(notices, 'ResonanceBadRangeCount'),
        'conflicting range/count error was not reported: ' .. vim.inspect(notices))

      teardown[1]()
      pcall(api.nvim_del_user_command, 'ResonanceGoodAfterBad')
    end,
  },

  {
    name = 'keys: buffer-local keymap does not crash if rhs wipes the buffer',
    fn = function()
      test.stub_pack()
      local buf = api.nvim_create_buf(false, true)
      api.nvim_set_current_buf(buf)

      local lhs = '<leader>Bw'
      local rhs_ran = false
      _G.resonance.load({
        src = 'https://github.com/test/buf-keymap-rhs-wipe',
        keys = {
          {
            'n',
            lhs,
            function()
              rhs_ran = true
              if api.nvim_buf_is_valid(buf) then
                api.nvim_buf_delete(buf, { force = true })
              end
            end,
            { buf = buf },
          },
        },
        setup = function() end,
      })

      local stub
      local maps = api.nvim_buf_get_keymap(buf, 'n')
      for i = 1, #maps do
        if maps[i].lhs == leader_lhs('Bw') then stub = maps[i] end
      end
      test.assert_not_nil(stub, 'buffer-local keymap stub was not registered')

      local ok, err = pcall(stub.callback)
      test.assert_true(ok, 'buffer-local keymap crashed after rhs wiped buffer: ' .. tostring(err))
      test.assert_true(rhs_ran, 'rhs did not run')
      test.assert_false(api.nvim_buf_is_valid(buf), 'test setup: buffer should be wiped')
    end,
  },

  {
    name = 'keys: buffer-local keymap does not crash if setup wipes the buffer',
    fn = function()
      test.stub_pack()
      local buf = api.nvim_create_buf(false, true)
      api.nvim_set_current_buf(buf)

      local lhs = '<leader>Bs'
      local rhs_ran = false
      _G.resonance.load({
        src = 'https://github.com/test/buf-keymap-setup-wipe',
        keys = {
          {
            'n',
            lhs,
            function() rhs_ran = true end,
            { buf = buf },
          },
        },
        setup = function()
          if api.nvim_buf_is_valid(buf) then
            api.nvim_buf_delete(buf, { force = true })
          end
        end,
      })

      local stub
      local maps = api.nvim_buf_get_keymap(buf, 'n')
      for i = 1, #maps do
        if maps[i].lhs == leader_lhs('Bs') then stub = maps[i] end
      end
      test.assert_not_nil(stub, 'buffer-local keymap stub was not registered')

      local ok, err = pcall(stub.callback)
      test.assert_true(ok, 'buffer-local keymap crashed after setup wiped buffer: ' .. tostring(err))
      test.assert_true(rhs_ran, 'rhs did not run')
      test.assert_false(api.nvim_buf_is_valid(buf), 'test setup: buffer should be wiped')
    end,
  },

  {
    name = 'keys: function rhs raising on first press still restores the real keymap',
    fn = function()
      test.stub_pack()
      local lhs = '<Plug>(ResonanceRaiseRestore)'
      pcall(vim.keymap.del, 'n', lhs)

      local calls = 0
      local rhs = function()
        calls = calls + 1
        if calls == 1 then error('boom on first press') end
      end

      _G.resonance.load({
        src = 'https://github.com/test/keymap-rhs-raise',
        keys = { { 'n', lhs, rhs } },
        setup = function() end,
      })

      local function find_map()
        local maps = api.nvim_get_keymap('n')
        for i = 1, #maps do
          if maps[i].lhs == lhs then return maps[i] end
        end
        return nil
      end

      local stub = find_map()
      test.assert_not_nil(stub, 'keymap stub was not registered')

      local ok, err = pcall(stub.callback)
      test.assert_false(ok, 'first press should propagate the rhs error')
      test.assert_true(tostring(err):find('boom on first press', 1, true) ~= nil,
        'unexpected error: ' .. tostring(err))

      local restored = find_map()
      test.assert_not_nil(restored, 'keymap was permanently deleted after rhs raised')
      test.assert_eq(restored.callback, rhs, 'restored keymap callback does not match real rhs')

      -- Second press invokes the restored real rhs and succeeds.
      restored.callback()
      test.assert_eq(calls, 2)

      pcall(vim.keymap.del, 'n', lhs)
    end,
  },

  {
    name = 'keys: expr function rhs raising on first press still restores the real expr keymap',
    fn = function()
      test.stub_pack()
      local lhs = '<Plug>(ResonanceExprRaiseRestore)'
      pcall(vim.keymap.del, 'n', lhs)

      local calls = 0
      local rhs = function()
        calls = calls + 1
        if calls == 1 then error('expr boom') end
        return ''
      end

      _G.resonance.load({
        src = 'https://github.com/test/keymap-expr-rhs-raise',
        keys = { { 'n', lhs, rhs, { expr = true } } },
        setup = function() end,
      })

      local function find_map()
        local maps = api.nvim_get_keymap('n')
        for i = 1, #maps do
          if maps[i].lhs == lhs then return maps[i] end
        end
        return nil
      end

      local stub = find_map()
      test.assert_not_nil(stub, 'expr keymap stub was not registered')

      local ok, err = pcall(stub.callback)
      test.assert_false(ok, 'first press should propagate the expr rhs error')
      test.assert_true(tostring(err):find('expr boom', 1, true) ~= nil,
        'unexpected error: ' .. tostring(err))

      local restored = find_map()
      test.assert_not_nil(restored, 'expr keymap was permanently deleted after rhs raised')
      test.assert_eq(restored.expr, 1, 'restored expr keymap lost expr=true')
      test.assert_eq(restored.callback, rhs, 'restored expr keymap callback mismatch')

      pcall(vim.keymap.del, 'n', lhs)
    end,
  },

  {
    name = 'replay: after_load isolates per-group errors and continues remaining groups and events',
    fn = function()
      local l = live()
      local replay = require('resonance.loader.replay')
      local buf = api.nvim_create_buf(false, true)
      local file = vim.fn.tempname()
      vim.fn.writefile({ 'x' }, file)
      api.nvim_buf_set_name(buf, file)

      -- Mark BufReadPre as fired so predecessor_ran('BufReadPost', buf) is true.
      api.nvim_exec_autocmds('BufReadPre', { buf = buf, modeline = false })

      local snap = replay.snapshot('FileType')

      local same_event_ran = 0
      local later_event_ran = 0

      -- Group 1 on BufReadPost deletes Group 2 mid-replay, causing
      -- nvim_exec_autocmds for Group 2 to raise Invalid 'group'.
      local deleter_group = scratch_group('ResonanceAfterLoadDeleter')
      api.nvim_create_autocmd('BufReadPost', {
        group = deleter_group,
        buf = buf,
        callback = function()
          pcall(api.nvim_del_augroup_by_name, 'ResonanceAfterLoadDoomed')
        end,
      })

      local doomed_group = scratch_group('ResonanceAfterLoadDoomed')
      api.nvim_create_autocmd('BufReadPost', {
        group = doomed_group,
        buf = buf,
        callback = function() end,
      })

      local good_group = scratch_group('ResonanceAfterLoadGood')
      api.nvim_create_autocmd('BufReadPost', {
        group = good_group,
        buf = buf,
        callback = function() same_event_ran = same_event_ran + 1 end,
      })

      local origin_group = scratch_group('ResonanceAfterLoadOrigin')
      api.nvim_create_autocmd('FileType', {
        group = origin_group,
        buf = buf,
        callback = function() later_event_ran = later_event_ran + 1 end,
      })

      local ok, err
      local notices = capture_and_wait(function()
        ok, err = pcall(replay.after_load, { event = 'FileType', buf = buf }, snap)
      end, 200)

      test.assert_true(ok, 'after_load should not raise on a per-group error: ' .. tostring(err))
      test.assert_eq(same_event_ran, 1, 'remaining group on BufReadPost did not run after error')
      test.assert_eq(later_event_ran, 1, 'subsequent FileType event in chain did not run after error')
      test.assert_true(noticed(notices, 'ResonanceAfterLoadDoomed'),
        'per-group replay error was not reported via utils.notify: ' .. vim.inspect(notices))
    end,
  },

  {
    name = 'replay: replay_for_buffer does not fire BufNewFile on directory or unnamed buffers',
    fn = function()
      local l = live()

      -- 1. Directory buffer
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      local dir_buf = api.nvim_create_buf(false, true)
      api.nvim_buf_set_name(dir_buf, dir)

      local dir_counts = { BufReadPre = 0, BufReadPost = 0, BufNewFile = 0, BufEnter = 0, FileType = 0 }
      local dir_group = scratch_group('ResonanceReplayDirBuf')
      for event in pairs(dir_counts) do
        api.nvim_create_autocmd(event, {
          group = dir_group,
          buf = dir_buf,
          callback = function() dir_counts[event] = dir_counts[event] + 1 end,
        })
      end

      l.loader.replay_for_buffer(dir_buf)
      test.assert_eq(dir_counts.BufReadPre, 0, 'directory buffer should not fire BufReadPre')
      test.assert_eq(dir_counts.BufReadPost, 0, 'directory buffer should not fire BufReadPost')
      test.assert_eq(dir_counts.BufNewFile, 0, 'directory buffer should not fire BufNewFile')
      test.assert_eq(dir_counts.BufEnter, 1, 'directory buffer should fire BufEnter')
      test.assert_eq(dir_counts.FileType, 1, 'directory buffer should fire FileType')

      -- 2. Unnamed buffer
      local unnamed_buf = api.nvim_create_buf(false, true)
      local unnamed_counts = { BufReadPre = 0, BufReadPost = 0, BufNewFile = 0, BufEnter = 0, FileType = 0 }
      local unnamed_group = scratch_group('ResonanceReplayUnnamedBuf')
      for event in pairs(unnamed_counts) do
        api.nvim_create_autocmd(event, {
          group = unnamed_group,
          buf = unnamed_buf,
          callback = function() unnamed_counts[event] = unnamed_counts[event] + 1 end,
        })
      end

      l.loader.replay_for_buffer(unnamed_buf)
      test.assert_eq(unnamed_counts.BufReadPre, 0, 'unnamed buffer should not fire BufReadPre')
      test.assert_eq(unnamed_counts.BufReadPost, 0, 'unnamed buffer should not fire BufReadPost')
      test.assert_eq(unnamed_counts.BufNewFile, 0, 'unnamed buffer should not fire BufNewFile')
      test.assert_eq(unnamed_counts.BufEnter, 1, 'unnamed buffer should fire BufEnter')
      test.assert_eq(unnamed_counts.FileType, 1, 'unnamed buffer should fire FileType')

      -- 3. Named non-existent file buffer still fires BufNewFile
      local new_buf = api.nvim_create_buf(false, true)
      api.nvim_buf_set_name(new_buf, vim.fn.tempname() .. '_does_not_exist.txt')
      local new_counts = { BufReadPre = 0, BufReadPost = 0, BufNewFile = 0, BufEnter = 0, FileType = 0 }
      local new_group = scratch_group('ResonanceReplayNewFileBuf')
      for event in pairs(new_counts) do
        api.nvim_create_autocmd(event, {
          group = new_group,
          buf = new_buf,
          callback = function() new_counts[event] = new_counts[event] + 1 end,
        })
      end

      l.loader.replay_for_buffer(new_buf)
      test.assert_eq(new_counts.BufReadPre, 0, 'new file buffer should not fire BufReadPre')
      test.assert_eq(new_counts.BufReadPost, 0, 'new file buffer should not fire BufReadPost')
      test.assert_eq(new_counts.BufNewFile, 1, 'new file buffer should fire BufNewFile')
      test.assert_eq(new_counts.BufEnter, 1, 'new file buffer should fire BufEnter')
      test.assert_eq(new_counts.FileType, 1, 'new file buffer should fire FileType')

      vim.fn.delete(dir, 'd')
    end,
  },
})

test.print_summary()
