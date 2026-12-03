-- Unit tests for resonance.utils
-- Run with: test/dev_env.sh test test/utils_spec.lua

local utils = require('resonance.utils')

test.run_suite('resonance.utils', {
  {
    name = 'git_env: sets GIT_TERMINAL_PROMPT=0 and strips repo-override vars',
    fn = function()
      local saved = {
        GIT_DIR = vim.env.GIT_DIR,
        GIT_WORK_TREE = vim.env.GIT_WORK_TREE,
        GIT_INDEX_FILE = vim.env.GIT_INDEX_FILE,
        GIT_TERMINAL_PROMPT = vim.env.GIT_TERMINAL_PROMPT,
      }
      vim.env.GIT_DIR = '/tmp/fake-git-dir'
      vim.env.GIT_WORK_TREE = '/tmp/fake-work-tree'
      vim.env.GIT_INDEX_FILE = '/tmp/fake-index'
      vim.env.GIT_TERMINAL_PROMPT = '1'

      local ok, env = pcall(utils.git_env)

      vim.env.GIT_DIR = saved.GIT_DIR
      vim.env.GIT_WORK_TREE = saved.GIT_WORK_TREE
      vim.env.GIT_INDEX_FILE = saved.GIT_INDEX_FILE
      vim.env.GIT_TERMINAL_PROMPT = saved.GIT_TERMINAL_PROMPT

      test.assert_true(ok, 'git_env raised: ' .. tostring(env))
      test.assert_nil(env.GIT_DIR, 'GIT_DIR should be cleared')
      test.assert_nil(env.GIT_WORK_TREE, 'GIT_WORK_TREE should be cleared')
      test.assert_nil(env.GIT_INDEX_FILE, 'GIT_INDEX_FILE should be cleared')
      test.assert_eq(env.GIT_TERMINAL_PROMPT, '0', 'GIT_TERMINAL_PROMPT should be 0')
    end,
  },
})

test.print_summary()
