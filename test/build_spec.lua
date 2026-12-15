-- Tests for resonance.loader.build
-- Run with: nvim --headless -c "luafile test/runner.lua" -c "luafile test/build_spec.lua" -c "lua test.print_summary()" -c "qall"

local build = require('resonance.loader.build')
local uv = vim.uv
local fs = vim.fs
local h = dofile('test/helpers.lua')
local make_git_repo = h.make_git_repo

-- The build markers live in Resonance's state directory, keyed by plugin
-- name.
local marker_dir = vim.fn.stdpath('state') .. '/resonance/builds'
local function marker_path(name)
  return marker_dir .. '/' .. name
end
local function clear_marker(name)
  uv.fs_unlink(marker_path(name))
end

test.run_suite('resonance.loader.build', {

  {
    name = 'the build module does not load vim.async until a build runs',
    fn = function()
      -- vim.async costs ~1.4 ms to load: it pulls in seven submodules. The
      -- loader requires the build module at setup time, so loading it
      -- eagerly put that cost on every Neovim startup, for a build that
      -- only runs for a plugin with a build hook whose hash changed.
      --
      -- The check has to run in a child Neovim: vim.async is cached in the
      -- vim metatable, so once anything has touched it, a same-process
      -- check can never see it unloaded again.
      local root = vim.fn.tempname()
      vim.fn.mkdir(root, 'p')
      local script = root .. '/child.lua'
      local child = ([[
        vim.opt.runtimepath:append(%q)
        require('resonance.loader.build')
        local n = 0
        for k in pairs(package.loaded) do
          if k:match('^vim%%.async') then n = n + 1 end
        end
        print('ASYNC_COUNT:' .. n)
      ]]):format(vim.fn.stdpath('data') .. '/site/pack/core/opt/resonance.nvim')
      vim.fn.writefile(vim.split(child, '\n', { plain = true }), script)

      local out = vim.fn.system({
        'nvim', '--headless', '-u', 'NONE',
        '-c', 'luafile ' .. script,
        '-c', 'qall',
      })
      test.assert_eq(vim.v.shell_error, 0, 'the child nvim failed:\n' .. out)

      local count = out:match('ASYNC_COUNT:(%d+)')
      test.assert_not_nil(count, 'the child printed no count:\n' .. out)
      test.assert_eq(tonumber(count), 0,
        'requiring the build module loaded ' .. count .. ' vim.async submodule(s)')
    end,
  },

  {
    name = 'clear_build_marker: a reinstall runs the build again',
    fn = function()
      -- The build artifacts live inside the plugin directory, so
      -- uninstalling the plugin deletes them -- but the marker is in
      -- Resonance's own state directory and outlives the plugin.
      --
      -- A reinstall of the same version then lands on the same commit, so
      -- the marker still matched and the build was skipped. The plugin
      -- came back without its artifacts: no compiled native module, no
      -- installed dependencies, no generated files.
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      local name = 'reinstall-test-' .. os.time()
      local marker = marker_path(name)
      local artifact = dir .. '/BUILT'

      -- A git repo, so the hash is a real commit.
      vim.fn.writefile({ 'x' }, dir .. '/file.txt')
      vim.fn.system({ 'git', 'init', '-q', dir })
      vim.fn.system({ 'git', '-C', dir, 'add', '-A' })
      vim.fn.system({
        'git', '-C', dir, '-c', 'user.name=Test', '-c', 'user.email=test@example.com',
        'commit', '-q', '-m', 'initial',
      })
      local hash = require('resonance.utils').get_local_hash(dir)
      test.assert_not_nil(hash, 'the test repo has no commit')

      -- The marker from the previous install, and no artifacts.
      build.mark_build_success(name, hash)
      test.assert_not_nil(uv.fs_stat(marker), 'the marker was not written')

      -- The uninstall drops the marker.
      build.clear_build_marker(name)
      test.assert_nil(uv.fs_stat(marker),
        'the marker survived the uninstall')

      -- The reinstall runs the build, because the marker is gone.
      build.check_and_build(name, dir, 'touch ' .. artifact)
      local waited = vim.wait(3000, function()
        return uv.fs_stat(artifact) ~= nil
      end)
      test.assert_true(waited, 'the build did not run after the reinstall')

      uv.fs_unlink(artifact)
      uv.fs_unlink(marker)
    end,
  },

  {
    name = 'mark_build_success: writes the hash to the state directory',
    fn = function()
      local name = 'marker-test-' .. os.time()
      build.mark_build_success(name, 'abc123')
      local fd = uv.fs_open(marker_path(name), 'r', 438)
      test.assert_not_nil(fd, 'the marker was not written')
      local stat = uv.fs_fstat(fd)
      local content = uv.fs_read(fd, stat.size, 0)
      uv.fs_close(fd)
      test.assert_eq(content, 'abc123')
      clear_marker(name)
    end,
  },

  {
    name = 'mark_build_success: does not write into the plugin directory',
    fn = function()
      -- The marker used to be written into the plugin's own directory,
      -- which dirtied its git working tree -- a file the plugin's own
      -- tooling did not put there, showing up in git status.
      local dir = '/tmp/test_build_pollute_' .. os.time()
      uv.fs_mkdir(dir, 493)
      local name = 'pollute-test-' .. os.time()

      build.mark_build_success(name, 'abc123')

      test.assert_nil(uv.fs_stat(dir .. '/.resonance_built'),
        'the marker was written into the plugin directory')
      test.assert_not_nil(uv.fs_stat(marker_path(name)),
        'the marker was not written to the state directory')

      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'mark_build_success: a name with a slash stays inside the marker directory',
    fn = function()
      -- The name is used as a file name. A name with a slash in it used
      -- to build a path in a directory that does not exist, and the
      -- write was silently dropped: the build cache was lost, and the
      -- plugin rebuilt on every check.
      --
      -- A name with a traversal in it was worse: it wrote outside the
      -- marker directory.
      local name = 'slash/name-' .. os.time()
      build.mark_build_success(name, 'abc123')

      -- The marker lands under the marker directory, keyed by the last
      -- segment of the name.
      local segment = name:match('[^/]+$')
      local fd = uv.fs_open(marker_path(segment), 'r', 438)
      test.assert_not_nil(fd, 'the marker was not written to the marker directory')
      local stat = uv.fs_fstat(fd)
      local content = uv.fs_read(fd, stat.size, 0)
      uv.fs_close(fd)
      test.assert_eq(content, 'abc123')

      -- Nothing is written outside the marker directory.
      local escaped = vim.fn.stdpath('state') .. '/resonance/escaped-' .. os.time()
      uv.fs_unlink(escaped)
      build.mark_build_success('../' .. escaped:match('([^/]+)$'), 'abc123')
      test.assert_nil(uv.fs_stat(escaped),
        'a name with a traversal wrote outside the marker directory')

      clear_marker(segment)
    end,
  },

  {
    name = 'check_and_build: skips when hash matches',
    fn = function()
      -- This test used to assert that the build did not run immediately
      -- after check_and_build() returned, with no wait. The build runs
      -- asynchronously, so that assertion passed whether or not the hash
      -- check worked -- and the build did run: the directory was not a
      -- git working tree, so the hash did not match the marker.
      --
      -- The directory has to be a real git repository whose commit the
      -- marker holds, and the assertion has to wait for the build to
      -- have had its chance to run.
      local dir = make_git_repo()
      local name = 'skip-test-' .. os.time()

      local hash = require('resonance.utils').get_local_hash(dir)
      test.assert_not_nil(hash, 'the test repository has no readable commit')
      build.mark_build_success(name, hash)

      local built = false
      local function fake_build() built = true end
      build.check_and_build(name, dir, fake_build)
      vim.wait(1500)

      test.assert_false(built, 'the build ran even though the hash matched')
      clear_marker(name)
      vim.fn.delete(dir, 'rf')
    end,
  },

  {
    name = 'run_build: executes string build command',
    fn = function()
      local dir = '/tmp/test_build_' .. os.time()
      uv.fs_mkdir(dir, 493)
      local name = 'string-cmd-' .. os.time()
      uv.fs_write(uv.fs_open(dir .. '/test.txt', 'w', 438), 'hello')
      build.run_build(name, dir, 'echo "built" > ' .. dir .. '/build.out', 'hash1')
      vim.wait(500)
      test.assert_true(uv.fs_stat(dir .. '/build.out') ~= nil)
      local fd = uv.fs_open(dir .. '/build.out', 'r', 438)
      local stat = uv.fs_fstat(fd)
      local content = uv.fs_read(fd, stat.size, 0)
      uv.fs_close(fd)
      test.assert_true(content:match('built'))
      uv.fs_unlink(dir .. '/build.out')
      uv.fs_unlink(dir .. '/test.txt')
      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'run_build: executes function build hook',
    fn = function()
      local dir = '/tmp/test_build_' .. os.time()
      uv.fs_mkdir(dir, 493)
      local name = 'fn-hook-' .. os.time()
      local called = false
      build.run_build(name, dir, function(d) called = true; test.assert_eq(d, dir) end, 'hash1')
      vim.wait(500)
      test.assert_true(called)
      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'build_hooks: table exists',
    fn = function()
      test.assert_not_nil(build.build_hooks)
      test.assert_eq(type(build.build_hooks), 'table')
    end,
  },

  {
    name = 'check_and_build: rebuilds when hash changed',
    fn = function()
      local dir = '/tmp/test_build_rebuild_' .. os.time()
      uv.fs_mkdir(dir, 493)
      local name = 'rebuild-' .. os.time()
      -- Record a stale hash so the current revision differs from the marker.
      build.mark_build_success(name, 'stale-hash')

      local built = false
      build.check_and_build(name, dir, function()
        built = true
      end)
      vim.wait(1500)

      test.assert_true(built)
      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'check_and_build: rebuild overwrites stale hash marker',
    fn = function()
      local dir = '/tmp/test_build_marker_' .. os.time()
      uv.fs_mkdir(dir, 493)
      local name = 'stale-' .. os.time()
      build.mark_build_success(name, 'stale-hash')

      build.check_and_build(name, dir, function() end)
      vim.wait(1500)

      local fd = uv.fs_open(marker_path(name), 'r', 438)
      test.assert_not_nil(fd)
      local stat = uv.fs_fstat(fd)
      local content = uv.fs_read(fd, stat.size, 0)
      uv.fs_close(fd)
      test.assert_not_eq(content, 'stale-hash')

      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'PackChanged: runs build for installed plugin with hook',
    fn = function()
      local dir = '/tmp/test_build_packchanged_' .. os.time()
      uv.fs_mkdir(dir, 493)

      local built = false
      build.build_hooks['packchanged-test'] = function()
        built = true
      end
      build.setup_packchanged_autocmd(function()
        return dir
      end)

      vim.api.nvim_exec_autocmds('PackChanged', {
        modeline = false,
        data = { kind = 'install', spec = { name = 'packchanged-test' }, path = dir },
      })
      vim.wait(1500)

      test.assert_true(built)
      build.build_hooks['packchanged-test'] = nil
      clear_marker('packchanged-test')
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'PackChanged: ignores plugin without build hook',
    fn = function()
      local dir = '/tmp/test_build_nohook_' .. os.time()
      uv.fs_mkdir(dir, 493)

      local built = false
      build.build_hooks['nohook-test'] = nil
      build.setup_packchanged_autocmd(function()
        return dir
      end)

      vim.api.nvim_exec_autocmds('PackChanged', {
        modeline = false,
        data = { kind = 'install', spec = { name = 'nohook-test' }, path = dir },
      })
      vim.wait(500)

      test.assert_false(built)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'PackChanged: ignores non install/update kinds',
    fn = function()
      local dir = '/tmp/test_build_kind_' .. os.time()
      uv.fs_mkdir(dir, 493)

      local built = false
      build.build_hooks['kind-test'] = function()
        built = true
      end
      build.setup_packchanged_autocmd(function()
        return dir
      end)

      vim.api.nvim_exec_autocmds('PackChanged', {
        modeline = false,
        data = { kind = 'remove', spec = { name = 'kind-test' }, path = dir },
      })
      vim.wait(500)

      test.assert_false(built)
      build.build_hooks['kind-test'] = nil
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'check_and_build: spawns no subprocess to find the commit',
    fn = function()
      -- The build check runs for every plugin with a build hook at startup.
      -- Running `git rev-parse HEAD` for each one is a process per plugin,
      -- all at once, with nothing bounding how many run at the same time.
      -- The commit is read from the git files instead.
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      vim.fn.system({ 'git', 'init', '-q', dir })
      vim.fn.writefile({ 'x' }, dir .. '/file.txt')
      vim.fn.system({ 'git', '-C', dir, 'add', '.' })
      vim.fn.system({
        'git', '-C', dir, '-c', 'user.name=Test', '-c', 'user.email=test@example.com',
        'commit', '-q', '-m', 'initial',
      })

      -- A shim on PATH counts the git processes that actually get spawned.
      -- Stubbing vim.system would not work: the build module captures it
      -- when it loads, so a later stub is never seen.
      local shim = vim.fn.tempname()
      vim.fn.mkdir(shim, 'p')
      local log = shim .. '/count'
      vim.fn.writefile({ '#!/bin/sh', 'echo x >> ' .. log, 'exec /usr/bin/git "$@"' },
        shim .. '/git')
      vim.fn.setfperm(shim .. '/git', 'rwxr-xr-x')

      local orig_path = vim.env.PATH
      vim.env.PATH = shim .. ':' .. orig_path

      local built = false
      local name = 'nocmd-' .. os.time()
      build.check_and_build(name, dir, function() built = true end)
      vim.wait(1500)

      vim.env.PATH = orig_path

      local spawned = 0
      if uv.fs_stat(log) then
        local fd = uv.fs_open(log, 'r', 438)
        local stat = uv.fs_fstat(fd)
        spawned = #vim.split(uv.fs_read(fd, stat.size, 0), '\n', { trimempty = true })
        uv.fs_close(fd)
      end

      test.assert_eq(spawned, 0, 'the build check spawned a git subprocess')
      test.assert_true(built, 'the build did not run for a real git working tree')

      clear_marker(name)
      vim.fn.delete(dir, 'rf')
      vim.fn.delete(shim, 'rf')
    end,
  },

  {
    name = 'check_and_build: does not rebuild when the commit has not moved',
    fn = function()
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      vim.fn.system({ 'git', 'init', '-q', dir })
      vim.fn.writefile({ 'x' }, dir .. '/file.txt')
      vim.fn.system({ 'git', '-C', dir, 'add', '.' })
      vim.fn.system({
        'git', '-C', dir, '-c', 'user.name=Test', '-c', 'user.email=test@example.com',
        'commit', '-q', '-m', 'initial',
      })

      local built = 0
      local function build_fn() built = built + 1 end
      local name = 'once-' .. os.time()

      build.check_and_build(name, dir, build_fn)
      vim.wait(1500)
      test.assert_eq(built, 1, 'the first check did not build')

      -- The marker now holds the current commit, so the second check must
      -- not build again.
      build.check_and_build(name, dir, build_fn)
      vim.wait(1500)
      test.assert_eq(built, 1, 'the second check rebuilt an unchanged commit')

      clear_marker(name)
      vim.fn.delete(dir, 'rf')
    end,
  },

  {
    name = 'run_build: waits for an async build hook before marking it built',
    fn = function()
      -- A Lua build hook that hands back a vim.SystemObj has not finished
      -- when the hook returns. Marking the build as successful then would
      -- make the next check skip a build that never ran.
      local dir = '/tmp/test_build_async_' .. os.time()
      uv.fs_mkdir(dir, 493)

      local marker = dir .. '/done.txt'
      local settled = false
      local name = 'async-' .. os.time()
      local sys = vim.system({ 'sh', '-c', 'sleep 0.3; echo done > ' .. marker }, { text = true })

      build.run_build(name, dir, function() return sys end, 'hash1',
        function() settled = true end)
      vim.wait(1500)

      test.assert_true(settled, 'the completion callback never fired')
      test.assert_true(uv.fs_stat(marker) ~= nil,
        'the build was marked successful before the async work finished')

      clear_marker(name)
      uv.fs_unlink(marker)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'run_build: reports a failed async build hook',
    fn = function()
      local dir = '/tmp/test_build_async_fail_' .. os.time()
      uv.fs_mkdir(dir, 493)

      local result = nil
      local name = 'asyncfail-' .. os.time()
      local sys = vim.system({ 'sh', '-c', 'exit 3' }, { text = true })

      build.run_build(name, dir, function() return sys end, 'hash1',
        function(ok, err) result = { ok = ok, err = err } end)
      vim.wait(1500)

      test.assert_not_nil(result, 'the completion callback never fired')
      test.assert_false(result.ok, 'a failed build was reported as successful')
      test.assert_nil(uv.fs_stat(marker_path(name)),
        'a failed build was marked as built')

      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'mark_build_success: a name that reduces to a relative path still writes a marker',
    fn = function()
      -- The marker name is reduced to its last path segment, which is
      -- what keeps a name with a slash inside the marker directory. The
      -- two names that survive that reduction without a slash -- "." and
      -- ".." -- are the directory itself and its parent.
      --
      -- The write to such a path fails: fs_open on a directory is
      -- refused. The marker was therefore never written, the build cache
      -- was lost, and the plugin rebuilt on every check -- the same
      -- failure the slash case had.
      local names = { '.', '..' }
      for i = 1, #names do
        local name = names[i]
        build.mark_build_success(name, 'abc123')

        -- The marker is written under the marker directory under a
        -- replacement name, and it holds the hash.
        local replaced = marker_path('_')
        local fd = uv.fs_open(replaced, 'r', 438)
        test.assert_not_nil(fd,
          'no marker was written for the name "' .. name .. '"')
        local stat = uv.fs_fstat(fd)
        local content = uv.fs_read(fd, stat.size, 0)
        uv.fs_close(fd)
        test.assert_eq(content, 'abc123',
          'the marker for the name "' .. name .. '" holds the wrong content')

        clear_marker('_')
      end
    end,
  },

  {
    name = 'run_build: a build that is already running is not started again',
    fn = function()
      -- check_and_build() is called from two places: the loader, when it
      -- registers the build hook, and the PackChanged handler, when the
      -- plugin is installed. The second call landed while the first was
      -- still running, so two builds of the same plugin wrote into the
      -- same directory at the same time.
      local dir = '/tmp/test_build_dup_' .. os.time()
      uv.fs_mkdir(dir, 493)
      local name = 'dup-build-' .. os.time()

      local runs = 0
      local task = function()
        runs = runs + 1
      end

      build.run_build(name, dir, task, 'hash1')
      -- The second call arrives while the first is still in flight.
      build.run_build(name, dir, task, 'hash1')
      vim.wait(1500)

      test.assert_eq(runs, 1,
        'the build ran ' .. runs .. ' times; it must run once')
      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'run_build: the output is captured, and the exit code is the verdict',
    fn = function()
      -- A build that prints errors and exits 0 is a success by the exit
      -- code -- yarn, npm, cargo and make all write warnings to stderr on
      -- a successful build. But the output is captured, so the swallowed
      -- error is visible.
      local dir = '/tmp/test_build_tail_' .. os.time()
      uv.fs_mkdir(dir, 493)
      local name = 'tail-build-' .. os.time()

      local result = nil
      build.run_build(name, dir, 'echo "npm error swallowed" >&2; exit 0', 'hash1',
        function(ok, err) result = { ok = ok, err = err } end)
      vim.wait(1500)

      test.assert_not_nil(result, 'the completion callback never fired')
      test.assert_true(result.ok, 'a build that exited 0 was reported as failed')

      local status = require('resonance.builds').status(name)
      test.assert_not_nil(status, 'the build has no status')
      test.assert_eq(status.state, 'ok')
      test.assert_not_nil(status.output_tail, 'the output was not captured')
      test.assert_true(status.output_tail:find('npm error swallowed', 1, true) ~= nil,
        'the output tail does not hold the error: ' .. tostring(status.output_tail))

      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'run_build: a failed build carries its output',
    fn = function()
      local dir = '/tmp/test_build_failout_' .. os.time()
      uv.fs_mkdir(dir, 493)
      local name = 'failout-build-' .. os.time()

      local result = nil
      build.run_build(name, dir, 'echo "the real reason" >&2; exit 3', 'hash1',
        function(ok, err) result = { ok = ok, err = err } end)
      vim.wait(1500)

      test.assert_not_nil(result, 'the completion callback never fired')
      test.assert_false(result.ok, 'a failed build was reported as successful')

      local status = require('resonance.builds').status(name)
      test.assert_not_nil(status.output_tail, 'the output was not captured')
      test.assert_true(status.output_tail:find('the real reason', 1, true) ~= nil,
        'the output tail does not hold the reason: ' .. tostring(status.output_tail))

      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'run_build: a build killed by the hard timeout settles once',
    fn = function()
      -- The timer reported the failure, then the killed child exited and
      -- the task reported it again: the completion callback ran twice and
      -- the timeout reason was overwritten by the exit-code error.
      local builds = require('resonance.builds')
      local dir = '/tmp/test_build_timeout_' .. os.time()
      uv.fs_mkdir(dir, 493)
      local name = 'timeout-build-' .. os.time()

      local orig_timeout = builds.HARD_TIMEOUT_MS
      builds.HARD_TIMEOUT_MS = 200

      local calls = 0
      local last_err = nil
      build.run_build(name, dir, 'sleep 3', 'hash1', function(_, err)
        calls = calls + 1
        last_err = err
      end)
      vim.wait(1500)
      builds.HARD_TIMEOUT_MS = orig_timeout

      test.assert_eq(calls, 1, 'the completion callback count')
      test.assert_true(tostring(last_err):find('timed out', 1, true) ~= nil,
        'the timeout reason was lost: ' .. tostring(last_err))
      local status = builds.status(name)
      test.assert_eq(status.state, 'failed')
      test.assert_true(tostring(status.error):find('timed out', 1, true) ~= nil,
        'the build state lost the timeout reason: ' .. tostring(status.error))

      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'PackChanged: a delete removes the build marker',
    fn = function()
      -- The panel's uninstall cleared the marker, but vim.pack.del() and
      -- :packdel went through PackChanged, which ignored 'delete'. The
      -- marker survived, and a reinstall at the same commit skipped the
      -- build.
      local name = 'packdel-marker-' .. os.time()
      build.mark_build_success(name, 'abc1234')
      test.assert_not_nil(uv.fs_stat(marker_path(name)), 'the marker was not written')

      build.setup_packchanged_autocmd(function() return nil end)
      vim.api.nvim_exec_autocmds('PackChanged', {
        modeline = false,
        data = { kind = 'delete', spec = { name = name }, path = '/nonexistent/' .. name },
      })

      test.assert_nil(uv.fs_stat(marker_path(name)), 'the marker outlived the delete')
      clear_marker(name)
    end,
  },

  {
    name = 'PackChanged: an install builds even when a stale marker matches',
    fn = function()
      -- The plugin directory was removed by hand, so no delete event
      -- cleared the marker. The reinstall lands on the same commit, and
      -- the marker matched: the build was skipped and the plugin had no
      -- artifacts.
      local name = 'reinstall-marker-' .. os.time()
      local dir = make_git_repo()
      local hash = require('resonance.utils').get_local_hash(dir)
      test.assert_not_nil(hash, 'the test repo has no commit')
      build.mark_build_success(name, hash)

      local built = false
      build.build_hooks[name] = function() built = true end
      build.setup_packchanged_autocmd(function() return dir end)

      vim.api.nvim_exec_autocmds('PackChanged', {
        modeline = false,
        data = { kind = 'install', spec = { name = name }, path = dir },
      })
      vim.wait(1500, function() return built end)

      test.assert_true(built, 'the install skipped the build because of a stale marker')
      build.build_hooks[name] = nil
      clear_marker(name)
      vim.fn.delete(dir, 'rf')
    end,
  },

  {
    name = 'run_build: a build locked by another session waits instead of reporting success',
    fn = function()
      -- When another Neovim session held the lock, the build was reported
      -- as succeeded straight away. The loader took that as "done" and ran
      -- setup() against the tree the other session was still building.
      local builds = require('resonance.builds')
      local name = 'locked-build-' .. os.time()
      local dir = '/tmp/test_build_locked_' .. os.time()
      uv.fs_mkdir(dir, 493)

      -- A lock held by a live process that is not this session's build.
      local lock_dir = vim.fn.stdpath('state') .. '/resonance/locks'
      vim.fn.mkdir(lock_dir, 'p')
      local lock_file = lock_dir .. '/' .. name
      vim.fn.writefile({ tostring(uv.os_getpid()) }, lock_file)

      local orig_poll = build.LOCK_POLL_MS
      build.LOCK_POLL_MS = 50

      -- The wait shows in the progress message, so a build that seems stuck
      -- says what it is waiting on.
      build._reset_batch()
      local texts = {}
      local group = vim.api.nvim_create_augroup('ResonanceBuildLockProgressTest', { clear = true })
      vim.api.nvim_create_autocmd('Progress', {
        group = group,
        callback = function(ev)
          local d = ev.data or {}
          if d.source == 'resonance' then texts[#texts + 1] = d.status .. ' ' .. d.text[1] end
        end,
      })

      local built = false
      local result = nil
      build.run_build(name, dir, function() built = true end, 'hash1',
        function(ok) result = ok end)
      vim.wait(400)

      test.assert_false(built, 'the build ran while another session held the lock')
      test.assert_nil(result, 'the build settled while another session held the lock')
      test.assert_eq(builds.status(name).state, 'running')
      test.assert_not_nil(uv.fs_stat(lock_file), "the other session's lock was removed")

      -- The other session is done and released the lock without a marker
      -- for this commit, so this session builds.
      uv.fs_unlink(lock_file)
      vim.wait(1500, function() return result ~= nil end)
      build.LOCK_POLL_MS = orig_poll

      test.assert_true(built, 'the build never ran once the lock was free')
      test.assert_true(result, 'the build did not succeed')
      test.assert_eq(builds.status(name).state, 'ok')

      vim.wait(50)
      vim.api.nvim_del_augroup_by_id(group)
      local want = {
        'running Building (0/1) ' .. name,
        'running Building (0/1) ' .. name .. ': waiting for another Neovim session',
        'success Build done',
      }
      test.assert_true(vim.deep_equal(texts, want),
        'wrong progress updates while waiting on the lock: ' .. vim.inspect(texts))

      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'run_build: a build the other session finished is not run again',
    fn = function()
      local builds = require('resonance.builds')
      local name = 'locked-done-' .. os.time()
      local dir = '/tmp/test_build_lockdone_' .. os.time()
      uv.fs_mkdir(dir, 493)

      local lock_dir = vim.fn.stdpath('state') .. '/resonance/locks'
      vim.fn.mkdir(lock_dir, 'p')
      local lock_file = lock_dir .. '/' .. name
      vim.fn.writefile({ tostring(uv.os_getpid()) }, lock_file)

      local orig_poll = build.LOCK_POLL_MS
      build.LOCK_POLL_MS = 50

      local built = false
      local result = nil
      build.run_build(name, dir, function() built = true end, 'hash1',
        function(ok) result = ok end)
      vim.wait(200)

      -- The other session builds this commit, writes the marker, and
      -- releases the lock.
      build.mark_build_success(name, 'hash1')
      uv.fs_unlink(lock_file)
      vim.wait(1500, function() return result ~= nil end)
      build.LOCK_POLL_MS = orig_poll

      test.assert_false(built, 'the build ran again after the other session finished it')
      test.assert_true(result, 'the build was not reported as done')
      test.assert_eq(builds.status(name).state, 'ok')

      clear_marker(name)
      uv.fs_rmdir(dir)
    end,
  },

  {
    name = 'build: concurrency limits how many build commands run at once',
    fn = function()
      -- Each build registers itself in a shared directory, counts who else
      -- is there, and holds its slot for a while. The highest count is the
      -- number of builds that actually ran at the same time.
      --
      -- Run at two limits, so the test proves the limit is what changes the
      -- count: a run that never overlapped would pass a limit of 1 too.
      local function peak(limit)
        build.configure({ concurrency = limit })
        local root = vim.fn.tempname()
        local running = root .. '/running'
        vim.fn.mkdir(running, 'p')
        local log = root .. '/log'
        local cmd = ('touch %s/$$; ls %s | wc -l >> %s; sleep 0.3; rm %s/$$')
          :format(running, running, log, running)
        local names, done = {}, 0
        for i = 1, 3 do
          names[i] = ('concurrency-%d-%d-%.0f'):format(limit, i, uv.hrtime())
          build.run_build(names[i], root, cmd, 'hash1', function() done = done + 1 end)
        end
        vim.wait(5000, function() return done == 3 end)
        local max = 0
        for line in io.lines(log) do
          local n = tonumber(line)
          if n and n > max then max = n end
        end
        for i = 1, #names do clear_marker(names[i]) end
        vim.fn.delete(root, 'rf')
        return max, done
      end

      local ok, err = pcall(function()
        local one, done1 = peak(1)
        local two, done2 = peak(2)
        test.assert_eq(done1, 3, 'not every build finished at a limit of 1')
        test.assert_eq(done2, 3, 'not every build finished at a limit of 2')
        test.assert_eq(one, 1, 'builds overlapped with a concurrency of 1')
        test.assert_eq(two, 2, 'a concurrency of 2 did not run two builds at once')
      end)
      build.configure({})
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'build: an invalid concurrency warns and falls back to the default',
    fn = function()
      local bad = { 0, -1, 1.5, 'four', math.huge }
      for i = 1, #bad do
        build.configure({ concurrency = 5 })
        local notices = h.capture_and_wait(function()
          build.configure({ concurrency = bad[i] })
        end, 50)
        test.assert_eq(build.concurrency(), 2,
          'concurrency ' .. tostring(bad[i]) .. ' was not replaced by the default')
        test.assert_true(h.noticed(notices, 'build.concurrency'),
          'concurrency ' .. tostring(bad[i]) .. ' was accepted without a warning')
      end
      build.configure({})
    end,
  },

  {
    name = 'build: setup() passes the build config to the build module',
    fn = function()
      local r = h.live().resonance
      local ok, err = pcall(function()
        r.setup({ build = { concurrency = 3 } })
        test.assert_eq(require('resonance.loader.build').concurrency(), 3)
      end)
      r.config.build = { concurrency = 2, progress = true }
      require('resonance.loader.build').configure({})
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'build: builds report one counted progress message, closed with a summary',
    fn = function()
      -- All builds in flight share one progress message, "Building (1/3)
      -- name", like vim.pack's install report. It ends on a summary of the
      -- batch -- done, failed, or failed partially -- and the notifications
      -- name the plugins. The last update must carry a final status, or the
      -- spinner never stops.
      -- Reset once, for builds an earlier test left unsettled. Each batch
      -- after this one has to start its own count: that is under test.
      build._reset_batch()
      local function batch_of(tasks, opts)
        build.configure(opts or {})
        local seen = {}
        local group = vim.api.nvim_create_augroup('ResonanceBuildProgressTest', { clear = true })
        vim.api.nvim_create_autocmd('Progress', {
          group = group,
          callback = function(ev)
            local d = ev.data or {}
            if d.source == 'resonance' then
              local x = d.data or {}
              seen[#seen + 1] = {
                id = d.id, status = d.status, percent = d.percent,
                text = d.text and d.text[1] or '',
                done = x.done, total = x.total, failed = x.failed, plugin = x.plugin,
              }
            end
          end,
        })
        local root = vim.fn.tempname()
        vim.fn.mkdir(root, 'p')
        local names, done = {}, 0
        local t = uv.hrtime()
        for i = 1, #tasks do
          names[i] = ('progress-%d-%d'):format(i, t)
          build.run_build(names[i], root, tasks[i], 'hash1', function() done = done + 1 end)
        end
        vim.wait(5000, function() return done == #tasks end)
        vim.wait(50)
        vim.api.nvim_del_augroup_by_id(group)
        for i = 1, #names do clear_marker(names[i]) end
        vim.fn.delete(root, 'rf')
        build.configure({})
        return seen, names
      end

      -- The whole sequence, update by update. Each build starts in its own
      -- scheduled callback, so they join in order; the Lua hook is
      -- synchronous and settles right after it joins, and the two commands
      -- settle in the order of their run times.
      local function check(label, seen, names, final_status, final_text, failed)
        local function u(status, text, done, total, nfailed, plugin)
          return {
            id = 'resonance.build', status = status, text = text,
            percent = math.floor(done / total * 100),
            done = done, total = total, failed = nfailed, plugin = plugin,
          }
        end
        local want = {
          u('running', 'Building (0/1) ' .. names[1], 0, 1, 0, names[1]),
          u('running', 'Building (0/2) ' .. names[2], 0, 2, 0, names[2]),
          u('running', 'Building (0/3) ' .. names[3], 0, 3, 0, names[3]),
          u('running', 'Building (1/3)', 1, 3, failed[1]),
          u('running', 'Building (2/3)', 2, 3, failed[2]),
          u(final_status, final_text, 3, 3, failed[3]),
        }
        test.assert_true(vim.deep_equal(seen, want),
          label .. ': wrong progress updates\nwant ' .. vim.inspect(want) .. '\ngot  ' .. vim.inspect(seen))
      end

      local fail_fn = function() error('no') end
      local seen, names = batch_of({ 'sleep 0.1', 'sleep 0.4', function() end })
      check('all ok', seen, names, 'success', 'Build done', { 0, 0, 0 })
      seen, names = batch_of({ 'sleep 0.1; exit 3', 'sleep 0.4; exit 3', fail_fn })
      check('all failed', seen, names, 'failed', 'Build failed', { 1, 2, 3 })
      seen, names = batch_of({ 'sleep 0.1', 'sleep 0.4; exit 3', fail_fn })
      check('some failed', seen, names, 'failed', 'Build failed partially', { 1, 1, 2 })

      test.assert_eq(#batch_of({ 'true' }, { progress = false }), 0,
        'progress = false still sent progress messages')
    end,
  },

  {
    name = 'a build with no marker directory yet writes its marker and notifies',
    fn = function()
      -- The build settles in the vim.system callback, a fast context.
      -- mark_build_success() created the marker directory with
      -- vim.fn.mkdir, which raises there: on a machine where the directory
      -- did not exist yet, no marker was ever written, the "Build
      -- succeeded" notification was skipped, and the plugin was rebuilt
      -- -- with its progress message -- on every startup.
      --
      -- A child Neovim with its own state directory: the marker directory
      -- is cached per process, and this one must not exist yet.
      local root = vim.fn.tempname()
      vim.fn.mkdir(root, 'p')
      local repo = make_git_repo()
      local script = root .. '/child.lua'
      local child = ([[
        vim.opt.runtimepath:append(%q)
        local build = require('resonance.loader.build')
        local msgs = {}
        require('resonance.utils').notify = function(m) msgs[#msgs + 1] = m end
        build.configure({ progress = false })
        build.check_and_build('plug', %q, 'true')
        vim.wait(5000, function() return #msgs > 0 end)
        local marker = vim.fn.stdpath('state') .. '/resonance/builds/plug'
        print('MARKER:' .. tostring(vim.uv.fs_stat(marker) ~= nil))
        print('NOTIFY:' .. table.concat(msgs, '|'))
      ]]):format(vim.fn.stdpath('data') .. '/site/pack/core/opt/resonance.nvim', repo)
      vim.fn.writefile(vim.split(child, '\n', { plain = true }), script)

      local out = vim.system({
        'nvim', '--headless', '-u', 'NONE', '-c', 'luafile ' .. script, '-c', 'qall',
      }, { env = { XDG_STATE_HOME = root .. '/state' }, text = true }):wait()
      local text = (out.stdout or '') .. (out.stderr or '')
      vim.fn.delete(root, 'rf')
      vim.fn.delete(repo, 'rf')

      test.assert_eq(text:match('MARKER:(%a+)'), 'true',
        'no marker was written, so the next startup rebuilds:\n' .. text)
      test.assert_eq(text:match('NOTIFY:([^\r\n]*)'), 'Build succeeded for plug',
        'the success notification was skipped:\n' .. text)
    end,
  },

  {
    name = 'run_build: Lua hook returning vim.async.Task is awaited properly',
    fn = function()
      local builds = require('resonance.builds')
      local root = vim.fn.tempname()
      vim.fn.mkdir(root, 'p')

      -- Task returning a non-table truthy value and a table without `code`:
      -- both used to fall into the vim.SystemObj :wait() branch and crash or fail.
      local cases = {
        { label = 'str', val = 'ok' },
        { label = 'tbl', val = { done = true } },
      }
      for i = 1, #cases do
        local c = cases[i]
        local name = ('async-task-%s-%.0f'):format(c.label, uv.hrtime())
        local done_ok, done_err = nil, nil
        build.run_build(name, root, function()
          return vim.async.run(function()
            vim.async.sleep(20)
            return c.val
          end)
        end, 'hash1', function(ok, err)
          done_ok = ok
          done_err = err
        end)
        vim.wait(1500, function() return done_ok ~= nil end)
        test.assert_true(done_ok,
          'vim.async.Task returning ' .. c.label .. ' failed: ' .. tostring(done_err))
        test.assert_eq(builds.status(name).state, 'ok')
        clear_marker(name)
      end

      -- A failing vim.async.Task must propagate its error.
      local fail_name = ('async-task-fail-%.0f'):format(uv.hrtime())
      local fail_ok, fail_err = nil, nil
      build.run_build(fail_name, root, function()
        return vim.async.run(function()
          vim.async.sleep(20)
          error('task boom', 0)
        end)
      end, 'hash1', function(ok, err)
        fail_ok = ok
        fail_err = err
      end)
      vim.wait(1500, function() return fail_ok ~= nil end)
      test.assert_false(fail_ok, 'a failing vim.async.Task was reported as ok')
      test.assert_true(tostring(fail_err):find('task boom', 1, true) ~= nil,
        'task error was lost: ' .. tostring(fail_err))
      clear_marker(fail_name)

      -- Plain primitive return values (boolean, number) from a Lua build hook
      -- must not raise when checking for handle methods.
      local primitives = { true, 0 }
      for i = 1, #primitives do
        local pval = primitives[i]
        local pname = ('fn-prim-%d-%.0f'):format(i, uv.hrtime())
        local pok, perr = nil, nil
        build.run_build(pname, root, function() return pval end, 'hash1', function(ok, err)
          pok = ok
          perr = err
        end)
        vim.wait(1500, function() return pok ~= nil end)
        test.assert_true(pok,
          'Lua build hook returning ' .. tostring(pval) .. ' failed: ' .. tostring(perr))
        clear_marker(pname)
      end

      vim.fn.delete(root, 'rf')
    end,
  },

  {
    name = 'run_build: hard timeout escalates via close() and releases lock when SIGTERM is ignored',
    fn = function()
      local builds = require('resonance.builds')
      local root = vim.fn.tempname()
      vim.fn.mkdir(root, 'p')
      local name = ('timeout-sigterm-%.0f'):format(uv.hrtime())

      local orig_timeout = builds.HARD_TIMEOUT_MS
      -- Give the shell enough time to arm the SIGTERM trap before the timeout fires.
      builds.HARD_TIMEOUT_MS = 250

      local done_ok, done_err = nil, nil
      local ok, err = pcall(function()
        build.run_build(name, root, "trap '' TERM; sleep 30", 'hash1', function(res_ok, res_err)
          done_ok = res_ok
          done_err = res_err
        end)
        vim.wait(1500, function() return done_ok ~= nil end)
        test.assert_false(done_ok, 'build should have timed out')
        test.assert_true(tostring(done_err):find('timed out', 1, true) ~= nil,
          'expected timeout error, got: ' .. tostring(done_err))

        -- SystemObj:close() escalates SIGTERM -> SIGKILL after 2s and closes pipes,
        -- so on_exit must fire and release the cross-session lock within ~3.5s.
        local released = vim.wait(4000, function() return not builds.holds_lock(name) end, 50)
        test.assert_true(released, 'cross-session lock was leaked after hard timeout')
      end)

      builds.HARD_TIMEOUT_MS = orig_timeout
      if builds.holds_lock(name) then builds.release_lock(name) end
      clear_marker(name)
      vim.fn.delete(root, 'rf')
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'run_build: Lua hook returning vim.SystemObj records PID and is killed on hard timeout',
    fn = function()
      local builds = require('resonance.builds')
      local root = vim.fn.tempname()
      vim.fn.mkdir(root, 'p')
      local name = ('sys-obj-timeout-%.0f'):format(uv.hrtime())
      local lock_path = vim.fn.stdpath('state') .. '/resonance/locks/' .. name

      local orig_timeout = builds.HARD_TIMEOUT_MS
      builds.HARD_TIMEOUT_MS = 250

      local spawned = nil
      local probe = nil
      local observed_pid = nil
      local observed_lock_pid = nil
      local done_ok, done_err = nil, nil

      local ok, err = pcall(function()
        build.run_build(name, root, function(dir)
          spawned = vim.system({ 'sh', '-c', 'sleep 30' }, { cwd = dir, text = true })
          -- Use a libuv timer (fast-event context) because SystemObj:wait()
          -- pumps fast events only and defers vim.schedule/vim.defer_fn.
          probe = uv.new_timer()
          probe:start(50, 0, function()
            if probe and not probe:is_closing() then probe:close() end
            probe = nil
            local st = builds.status(name)
            observed_pid = st and st.pid or nil
            local fd = uv.fs_open(lock_path, 'r', 438)
            if fd then
              local stat = uv.fs_fstat(fd)
              observed_lock_pid = stat and (uv.fs_read(fd, stat.size, 0) or '') or ''
              uv.fs_close(fd)
            end
          end)
          return spawned
        end, 'hash1', function(res_ok, res_err)
          done_ok = res_ok
          done_err = res_err
        end)

        vim.wait(2500, function() return done_ok ~= nil end, 20)
        test.assert_true(spawned ~= nil and spawned.pid ~= nil, 'SystemObj was not created')
        test.assert_eq(observed_pid, spawned.pid, 'builds.status().pid was not set for SystemObj hook')
        test.assert_eq(observed_lock_pid, tostring(spawned.pid),
          'lock file did not record SystemObj PID')
        test.assert_false(done_ok, 'SystemObj build should have timed out')
        test.assert_true(tostring(done_err):find('timed out', 1, true) ~= nil,
          'expected timeout error, got: ' .. tostring(done_err))

        local dead = vim.wait(2000, function() return not builds.pid_is_alive(spawned.pid) end, 20)
        test.assert_true(dead, 'SystemObj child process was not killed on hard timeout')
        local released = vim.wait(2000, function() return not builds.holds_lock(name) end, 20)
        test.assert_true(released, 'cross-session lock was leaked after SystemObj hard timeout')

        -- A :wait() that raises must also clear running_objects and release the lock.
        local err_name = ('sys-obj-wait-err-%.0f'):format(uv.hrtime())
        local err_ok, err_msg = nil, nil
        build.run_build(err_name, root, function()
          return {
            pid = uv.os_getpid(),
            wait = function() error('wait exploded', 0) end,
          }
        end, 'hash1', function(res_ok, res_err)
          err_ok = res_ok
          err_msg = res_err
        end)
        vim.wait(1500, function() return err_ok ~= nil end, 20)
        test.assert_false(err_ok, 'raising :wait() should fail the build')
        test.assert_true(tostring(err_msg):find('wait exploded', 1, true) ~= nil,
          'raising :wait() error was lost: ' .. tostring(err_msg))
        test.assert_false(builds.holds_lock(err_name), 'lock was leaked after raising :wait()')
        clear_marker(err_name)
      end)

      builds.HARD_TIMEOUT_MS = orig_timeout
      if probe and not probe:is_closing() then
        pcall(uv.timer_stop, probe)
        probe:close()
      end
      if spawned and spawned.pid and builds.pid_is_alive(spawned.pid) then
        pcall(function() spawned:kill(9) end)
      end
      if builds.holds_lock(name) then builds.release_lock(name) end
      clear_marker(name)
      vim.fn.delete(root, 'rf')
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'run_build: same-session rebuild waits for timed-out child to exit before acquiring lock',
    fn = function()
      local builds = require('resonance.builds')
      local root = vim.fn.tempname()
      vim.fn.mkdir(root, 'p')
      local name = ('timeout-same-session-%.0f'):format(uv.hrtime())

      local orig_timeout = builds.HARD_TIMEOUT_MS
      local orig_poll = build.LOCK_POLL_MS
      builds.HARD_TIMEOUT_MS = 250
      build.LOCK_POLL_MS = 50

      local done1_ok, done1_err = nil, nil
      local done2_ok, done2_err = nil, nil

      local ok, err = pcall(function()
        -- Build 1 ignores SIGTERM, so after HARD_TIMEOUT_MS it settles with
        -- keep_lock = true while SystemObj:close() waits 2s to send SIGKILL.
        build.run_build(name, root, "trap '' TERM; sleep 30", 'hash1', function(res_ok, res_err)
          done1_ok = res_ok
          done1_err = res_err
        end)
        vim.wait(1500, function() return done1_ok ~= nil end, 20)
        test.assert_false(done1_ok, 'build 1 should have timed out')
        test.assert_true(tostring(done1_err):find('timed out', 1, true) ~= nil,
          'expected timeout error for build 1, got: ' .. tostring(done1_err))
        test.assert_true(builds.holds_lock(name),
          'lock should still be held while timed-out child is terminating')

        -- Start Build 2 in the same Neovim session during the 2s grace window.
        -- It must wait for Build 1's child to exit rather than re-entering the lock.
        builds.HARD_TIMEOUT_MS = 5000
        build.run_build(name, root, 'true', 'hash1', function(res_ok, res_err)
          done2_ok = res_ok
          done2_err = res_err
        end)

        -- Give Build 2 plenty of time to have finished if it had re-entered the lock.
        vim.wait(300, function() return done2_ok ~= nil end, 20)
        test.assert_true(done2_ok == nil,
          'same-session build 2 re-entered the lock before timed-out child exited')

        -- Once Build 1's child is SIGKILLed (~2s), Build 1 releases the lock
        -- and Build 2 acquires it and succeeds.
        local finished2 = vim.wait(4500, function() return done2_ok ~= nil end, 50)
        test.assert_true(finished2, 'build 2 did not finish after timed-out child exited')
        test.assert_true(done2_ok, 'build 2 failed: ' .. tostring(done2_err))
        test.assert_false(builds.holds_lock(name), 'lock was not released after build 2')
      end)

      builds.HARD_TIMEOUT_MS = orig_timeout
      build.LOCK_POLL_MS = orig_poll
      if builds.holds_lock(name) then builds.release_lock(name) end
      clear_marker(name)
      vim.fn.delete(root, 'rf')
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'run_build: fast-event timeout prevents queued command and SystemObj wait before scheduled callback',
    fn = function()
      local builds = require('resonance.builds')
      local root = vim.fn.tempname()
      vim.fn.mkdir(root, 'p')
      local name1 = ('race-slot1-%.0f'):format(uv.hrtime())
      local name2 = ('race-slot2-%.0f'):format(uv.hrtime())
      local name3 = ('race-sysobj-%.0f'):format(uv.hrtime())
      local spawned_marker = root .. '/build2_spawned'

      local orig_arm = builds.arm_hard_timeout
      local orig_set_pid = builds.set_pid
      local captured = {}
      local spawned_pids = {}

      local ok, err = pcall(function()
        -- Intercept arm_hard_timeout for name2 and name3 so we can fire
        -- on_timeout_fast synchronously at the exact race point before the
        -- scheduled on_timeout runs.
        builds.arm_hard_timeout = function(bname, on_timeout, timeout_ms, on_timeout_fast)
          if bname == name2 or bname == name3 then
            captured[bname] = { on_timeout = on_timeout, on_timeout_fast = on_timeout_fast }
            return
          end
          return orig_arm(bname, on_timeout, timeout_ms, on_timeout_fast)
        end
        builds.set_pid = function(bname, pid)
          if bname == name2 or bname == name3 then
            spawned_pids[bname] = pid
          end
          return orig_set_pid(bname, pid)
        end

        -- Case 1: Queued build on semaphore with concurrency = 1.
        -- Build 1 holds the single slot; Build 2 queues behind it.
        -- When Build 1 finishes, Semaphore:release() queues Build 2's wakeup
        -- on vim.schedule BEFORE Build 1's on_done runs. Firing Build 2's
        -- on_timeout_fast inside Build 1's on_done and scheduling on_timeout
        -- afterwards guarantees Build 2 resumes with timed_out=true, settled=false.
        build.configure({ concurrency = 1 })
        local done1_ok = nil
        local done2_ok, done2_err = nil, nil
        local scheduled_timeout_ran = false

        build.run_build(name1, root, 'sleep 0.15', 'hash1', function(res_ok)
          done1_ok = res_ok
          local cap = captured[name2]
          if cap and cap.on_timeout_fast then
            cap.on_timeout_fast(name2)
            vim.schedule(function()
              local st = builds.status(name2)
              if st and st.state == 'running' then
                scheduled_timeout_ran = true
                cap.on_timeout(name2)
              end
            end)
          end
        end)

        build.run_build(name2, root, 'touch ' .. vim.fn.shellescape(spawned_marker), 'hash1',
          function(res_ok, res_err)
            done2_ok = res_ok
            done2_err = res_err
          end)

        local finished = vim.wait(3000, function()
          return done1_ok ~= nil and done2_ok ~= nil
        end, 20)
        test.assert_true(finished, 'builds 1 and 2 did not settle')
        test.assert_true(done1_ok, 'build 1 should have succeeded')
        test.assert_false(done2_ok, 'queued build 2 should have settled as failed/timed out')
        test.assert_true(tostring(done2_err):find('timed out', 1, true) ~= nil,
          'expected timeout error for build 2, got: ' .. tostring(done2_err))
        test.assert_true(spawned_pids[name2] == nil,
          'queued build 2 spawned a process despite fast-event timeout (pid=' .. tostring(spawned_pids[name2]) .. ')')
        test.assert_true(uv.fs_stat(spawned_marker) == nil,
          'queued build 2 spawned its command despite fast-event timeout')
        test.assert_false(scheduled_timeout_ran,
          'build 2 settlement should not depend on the scheduled on_timeout callback')
        test.assert_false(builds.holds_lock(name2),
          'build 2 leaked its lock after fast-event timeout')

        -- Case 2: Lua hook returning a SystemObj-like table after on_timeout_fast
        -- has fired (timed_out=true, settled=false). It must not enter :wait().
        local waited = false
        local done3_ok, done3_err = nil, nil
        build.run_build(name3, root, function()
          local cap = captured[name3]
          if cap and cap.on_timeout_fast then
            cap.on_timeout_fast(name3)
            vim.schedule(function()
              local st = builds.status(name3)
              if st and st.state == 'running' then
                cap.on_timeout(name3)
              end
            end)
          end
          return {
            pid = uv.os_getpid(),
            wait = function()
              waited = true
              return { code = 0, stdout = '', stderr = '' }
            end,
          }
        end, 'hash1', function(res_ok, res_err)
          done3_ok = res_ok
          done3_err = res_err
        end)

        local finished3 = vim.wait(2000, function() return done3_ok ~= nil end, 20)
        test.assert_true(finished3, 'SystemObj build 3 did not settle')
        test.assert_false(waited, 'SystemObj build 3 entered :wait() despite fast-event timeout')
        test.assert_false(done3_ok, 'SystemObj build 3 should have settled as failed/timed out')
        test.assert_true(tostring(done3_err):find('timed out', 1, true) ~= nil,
          'expected timeout error for build 3, got: ' .. tostring(done3_err))
        test.assert_false(builds.holds_lock(name3),
          'build 3 leaked its lock after fast-event timeout')
      end)

      builds.arm_hard_timeout = orig_arm
      builds.set_pid = orig_set_pid
      build.configure({})
      local cleanup_names = { name1, name2, name3 }
      for i = 1, #cleanup_names do
        local n = cleanup_names[i]
        if builds.holds_lock(n) then builds.release_lock(n) end
        clear_marker(n)
      end
      vim.fn.delete(root, 'rf')
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'run_build: hard timeout closes hung vim.async.Task and closable promise before releasing lock',
    fn = function()
      local builds = require('resonance.builds')
      local root = vim.fn.tempname()
      vim.fn.mkdir(root, 'p')
      local name_task = ('async-task-timeout-%.0f'):format(uv.hrtime())
      local name_promise = ('promise-timeout-%.0f'):format(uv.hrtime())

      local orig_timeout = builds.HARD_TIMEOUT_MS
      builds.HARD_TIMEOUT_MS = 120

      local ok, err = pcall(function()
        -- Case 1: Lua hook returning a hung vim.async.Task awaiting a closable.
        local task_closed = false
        local lock_held_at_close = nil
        local done_ok, done_err = nil, nil
        build.run_build(name_task, root, function()
          return vim.async.run(function()
            vim.async.pawait(1, function()
              return {
                close = function()
                  task_closed = true
                  lock_held_at_close = builds.holds_lock(name_task)
                end,
              }
            end)
          end)
        end, 'hash1', function(res_ok, res_err)
          done_ok = res_ok
          done_err = res_err
        end)

        local finished = vim.wait(2000, function() return done_ok ~= nil end, 20)
        test.assert_true(finished, 'hung vim.async.Task build did not settle on timeout')
        test.assert_false(done_ok, 'hung vim.async.Task should have settled as failed')
        test.assert_true(tostring(done_err):find('timed out', 1, true) ~= nil,
          'expected timeout error, got: ' .. tostring(done_err))
        test.assert_true(task_closed, 'inner vim.async.Task was not closed on hard timeout')
        test.assert_true(lock_held_at_close,
          'cross-session lock was released before closing the inner vim.async.Task')
        test.assert_false(builds.holds_lock(name_task),
          'cross-session lock was leaked after vim.async.Task timeout')

        -- Case 2: Lua hook returning a promise with :await() and :close().
        local promise_closed = false
        local promise_lock_held_at_close = nil
        local p_done_ok, p_done_err = nil, nil
        build.run_build(name_promise, root, function()
          local resume_cb
          return {
            await = function()
              return vim.async.pawait(1, function(cb)
                resume_cb = cb
                return { close = function() end }
              end)
            end,
            close = function()
              promise_closed = true
              promise_lock_held_at_close = builds.holds_lock(name_promise)
              if resume_cb then resume_cb(false, 'cancelled') end
            end,
          }
        end, 'hash1', function(res_ok, res_err)
          p_done_ok = res_ok
          p_done_err = res_err
        end)

        local p_finished = vim.wait(2000, function() return p_done_ok ~= nil end, 20)
        test.assert_true(p_finished, 'hung promise build did not settle on timeout')
        test.assert_false(p_done_ok, 'hung promise should have settled as failed')
        test.assert_true(tostring(p_done_err):find('timed out', 1, true) ~= nil,
          'expected timeout error for promise, got: ' .. tostring(p_done_err))
        test.assert_true(promise_closed, 'closable promise was not closed on hard timeout')
        test.assert_true(promise_lock_held_at_close,
          'cross-session lock was released before closing the promise')
        test.assert_false(builds.holds_lock(name_promise),
          'cross-session lock was leaked after promise timeout')
      end)

      builds.HARD_TIMEOUT_MS = orig_timeout
      if builds.holds_lock(name_task) then builds.release_lock(name_task) end
      if builds.holds_lock(name_promise) then builds.release_lock(name_promise) end
      clear_marker(name_task)
      clear_marker(name_promise)
      vim.fn.delete(root, 'rf')
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'PackChangedPre: no-op when plugin has no pending or running build',
    fn = function()
      local builds = require('resonance.builds')
      local name = ('pre-noop-%.0f'):format(uv.hrtime())
      build.setup_packchanged_autocmd(function() return nil end)

      local notices, release = h.with_capture(function()
        vim.api.nvim_exec_autocmds('PackChangedPre', {
          data = { kind = 'update', spec = { name = name }, path = '/tmp/nonexistent' },
        })
        vim.api.nvim_exec_autocmds('PackChangedPre', {
          data = { kind = 'delete', spec = { name = name }, path = '/tmp/nonexistent' },
        })
        vim.wait(50)
      end)
      release()
      test.assert_eq(#notices, 0, 'PackChangedPre emitted notices when not building: ' .. vim.inspect(notices))
      test.assert_nil(builds.status(name))

      -- Already finished build is not disturbed by PackChangedPre.
      builds.start(name)
      builds.finish(name, true, nil)
      vim.api.nvim_exec_autocmds('PackChangedPre', {
        data = { kind = 'update', spec = { name = name }, path = '/tmp/nonexistent' },
      })
      test.assert_eq(builds.status(name).state, 'ok')
      builds.forget(name)
    end,
  },

  {
    name = 'PackChangedPre: update cancels running build cleanly and PackChanged starts a fresh build',
    fn = function()
      local builds = require('resonance.builds')
      local dir = make_git_repo()
      local name = ('pre-update-%.0f'):format(uv.hrtime())
      local artifact = dir .. '/FRESH_BUILT'
      build._reset_batch()
      build.configure({ progress = true })
      build.setup_packchanged_autocmd(function(n)
        if n == name then return dir end
        return nil
      end)

      local progress = {}
      local aug = vim.api.nvim_create_augroup('TestPreUpdateProgress', { clear = true })
      vim.api.nvim_create_autocmd('Progress', {
        group = aug,
        callback = function(ev)
          if ev.data and ev.data.source == 'resonance' then
            progress[#progress + 1] = ev.data
          end
        end,
      })

      local old_pid = nil
      local ok, err = pcall(function()
        local waiter_ok, waiter_err = nil, nil
        local done1_ok, done1_err = nil, nil
        build.build_hooks[name] = 'sleep 30'

        local notices, release = h.with_capture(function()
          build.run_build(name, dir, 'sleep 30', 'old-hash', function(res_ok, res_err)
            done1_ok = res_ok
            done1_err = res_err
          end)
          builds.on_complete(name, function(res_ok, res_err)
            waiter_ok = res_ok
            waiter_err = res_err
          end)

          local started = vim.wait(2000, function()
            local st = builds.status(name)
            return st and st.state == 'running' and st.pid ~= nil
          end, 20)
          test.assert_true(started, 'initial build did not spawn a child process')
          old_pid = builds.status(name).pid
          test.assert_true(builds.holds_lock(name), 'initial build did not hold lock')

          -- Fire PackChangedPre (update): must cancel cleanly before vim.pack mutates dir.
          vim.api.nvim_exec_autocmds('PackChangedPre', {
            data = { kind = 'update', spec = { name = name }, path = dir },
          })

          -- State and waiters must settle immediately.
          test.assert_false(builds.is_building(name), 'build still reported building after PackChangedPre')
          test.assert_nil(builds.status(name), 'build status was not reset after PackChangedPre')
          test.assert_false(waiter_ok, 'waiter did not settle on PackChangedPre update')
          test.assert_true(tostring(waiter_err):find('cancelled', 1, true) ~= nil,
            'unexpected waiter error: ' .. tostring(waiter_err))
          test.assert_false(done1_ok, 'on_done did not settle on PackChangedPre update')
          test.assert_true(tostring(done1_err):find('cancelled', 1, true) ~= nil,
            'unexpected on_done error: ' .. tostring(done1_err))

          -- Child process must be terminated and its lock released on exit.
          local dead = vim.wait(3000, function()
            return not builds.pid_is_alive(old_pid) and not builds.holds_lock(name)
          end, 20)
          test.assert_true(dead, 'cancelled child process (pid=' .. tostring(old_pid) .. ') stayed alive or kept lock')

          -- Drain scheduled callbacks to check notifications and progress.
          vim.wait(100)
        end)
        release()

        -- No false "Build failed" notification, and no build marker written.
        for i = 1, #notices do
          test.assert_true(tostring(notices[i]):find('Build failed', 1, true) == nil,
            'false failure notification emitted on cancel: ' .. tostring(notices[i]))
        end
        test.assert_nil(uv.fs_stat(marker_path(name)),
          'cancelled build wrote a build marker')

        -- Progress batch must have closed cleanly without reporting failed.
        test.assert_true(#progress >= 2, 'expected running and closed progress events')
        local last_prog = progress[#progress]
        test.assert_eq(last_prog.status, 'success',
          'progress did not close cleanly on cancel: ' .. vim.inspect(last_prog))

        -- Simulate vim.pack updating the repo to a new commit, then firing PackChanged (update).
        vim.fn.writefile({ 'v2' }, dir .. '/file.txt')
        vim.fn.system({ 'git', '-C', dir, 'add', '-A' })
        vim.fn.system({
          'git', '-C', dir, '-c', 'user.name=Test', '-c', 'user.email=test@example.com',
          'commit', '-q', '-m', 'update',
        })
        local new_hash = require('resonance.utils').get_local_hash(dir)
        test.assert_not_nil(new_hash)

        build.build_hooks[name] = 'touch ' .. vim.fn.shellescape(artifact)
        vim.api.nvim_exec_autocmds('PackChanged', {
          data = { kind = 'update', spec = { name = name }, path = dir },
        })

        local rebuilt = vim.wait(3000, function()
          local st = builds.status(name)
          return st and st.state == 'ok' and uv.fs_stat(artifact) ~= nil
        end, 20)
        test.assert_true(rebuilt, 'PackChanged (update) did not run a fresh build after cancellation')

        local fd = uv.fs_open(marker_path(name), 'r', 438)
        test.assert_not_nil(fd, 'fresh build did not write its marker')
        local stat = uv.fs_fstat(fd)
        local content = uv.fs_read(fd, stat.size, 0)
        uv.fs_close(fd)
        test.assert_eq(content, new_hash, 'marker did not record the updated commit hash')
      end)

      pcall(vim.api.nvim_del_augroup_by_id, aug)
      if old_pid and builds.pid_is_alive(old_pid) then pcall(uv.kill, old_pid, 9) end
      build.build_hooks[name] = nil
      if builds.holds_lock(name) then builds.release_lock(name) end
      builds.forget(name)
      clear_marker(name)
      vim.fn.delete(dir, 'rf')
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'PackChangedPre: delete cancels running build, releases lock, settles waiters, writes no marker',
    fn = function()
      local builds = require('resonance.builds')
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      local name = ('pre-delete-%.0f'):format(uv.hrtime())
      build._reset_batch()
      build.configure({ progress = true })
      build.setup_packchanged_autocmd(function() return dir end)

      local progress = {}
      local aug = vim.api.nvim_create_augroup('TestPreDeleteProgress', { clear = true })
      vim.api.nvim_create_autocmd('Progress', {
        group = aug,
        callback = function(ev)
          if ev.data and ev.data.source == 'resonance' then
            progress[#progress + 1] = ev.data
          end
        end,
      })

      local pid = nil
      local ok, err = pcall(function()
        local waiter_ok, waiter_err = nil, nil
        local notices, release = h.with_capture(function()
          build.run_build(name, dir, 'sleep 30', 'del-hash')
          builds.on_complete(name, function(res_ok, res_err)
            waiter_ok = res_ok
            waiter_err = res_err
          end)

          local started = vim.wait(2000, function()
            local st = builds.status(name)
            return st and st.state == 'running' and st.pid ~= nil
          end, 20)
          test.assert_true(started, 'build did not start')
          pid = builds.status(name).pid
          test.assert_true(builds.holds_lock(name), 'build did not hold lock')

          vim.api.nvim_exec_autocmds('PackChangedPre', {
            data = { kind = 'delete', spec = { name = name }, path = dir },
          })

          test.assert_false(builds.is_building(name), 'build still building after delete cancel')
          test.assert_nil(builds.status(name), 'build status not reset after delete cancel')
          test.assert_false(waiter_ok, 'waiter did not settle on PackChangedPre delete')
          test.assert_true(tostring(waiter_err):find('delete', 1, true) ~= nil,
            'unexpected waiter error: ' .. tostring(waiter_err))

          local dead = vim.wait(3000, function()
            return not builds.pid_is_alive(pid) and not builds.holds_lock(name)
          end, 20)
          test.assert_true(dead, 'child process stayed alive or kept lock after PackChangedPre delete')
          vim.wait(100)
        end)
        release()

        for i = 1, #notices do
          test.assert_true(tostring(notices[i]):find('Build failed', 1, true) == nil,
            'false failure notification emitted on delete cancel: ' .. tostring(notices[i]))
        end
        test.assert_nil(uv.fs_stat(marker_path(name)),
          'cancelled build wrote a marker on delete')
        test.assert_true(#progress >= 2, 'expected running and closed progress events')
        test.assert_eq(progress[#progress].status, 'success',
          'progress did not close cleanly on delete cancel')
      end)

      pcall(vim.api.nvim_del_augroup_by_id, aug)
      if pid and builds.pid_is_alive(pid) then pcall(uv.kill, pid, 9) end
      if builds.holds_lock(name) then builds.release_lock(name) end
      builds.forget(name)
      clear_marker(name)
      vim.fn.delete(dir, 'rf')
      if not ok then error(err, 0) end
    end,
  },

  {
    name = 'PackChangedPre: cancels pending, semaphore-queued, and async-task builds cleanly',
    fn = function()
      local builds = require('resonance.builds')
      local dir = vim.fn.tempname()
      vim.fn.mkdir(dir, 'p')
      local name_pending = ('pre-pending-%.0f'):format(uv.hrtime())
      local name_slot1 = ('pre-slot1-%.0f'):format(uv.hrtime())
      local name_queued = ('pre-queued-%.0f'):format(uv.hrtime())
      local name_task = ('pre-task-%.0f'):format(uv.hrtime())
      local pending_artifact = dir .. '/PENDING_RAN'
      local queued_artifact = dir .. '/QUEUED_RAN'

      build._reset_batch()
      build.setup_packchanged_autocmd(function() return dir end)

      local ok, err = pcall(function()
        -- Case 1: Pending build (cancelled synchronously before vim.schedule runs).
        local pending_ok, pending_err = nil, nil
        local notices1, release1 = h.with_capture(function()
          build.run_build(name_pending, dir, 'touch ' .. vim.fn.shellescape(pending_artifact), 'h1',
            function(res_ok, res_err)
              pending_ok = res_ok
              pending_err = res_err
            end)
          test.assert_eq(builds.status(name_pending).state, 'pending')

          vim.api.nvim_exec_autocmds('PackChangedPre', {
            data = { kind = 'update', spec = { name = name_pending }, path = dir },
          })
          test.assert_nil(builds.status(name_pending), 'pending build status was not reset')
          test.assert_false(pending_ok, 'pending build on_done did not settle')
          test.assert_true(tostring(pending_err):find('cancelled', 1, true) ~= nil)

          -- Drain event loop: the scheduled closure must not spawn the build.
          vim.wait(250)
        end)
        release1()
        test.assert_nil(uv.fs_stat(pending_artifact),
          'cancelled pending build still ran after vim.schedule')
        test.assert_nil(uv.fs_stat(marker_path(name_pending)))
        for i = 1, #notices1 do
          test.assert_true(tostring(notices1[i]):find('Build failed', 1, true) == nil,
            'false failure notification for cancelled pending build: ' .. tostring(notices1[i]))
        end

        -- Case 2: Queued behind concurrency semaphore.
        build.configure({ concurrency = 1, progress = true })
        build._reset_batch()
        local progress = {}
        local aug = vim.api.nvim_create_augroup('TestPreQueuedProgress', { clear = true })
        vim.api.nvim_create_autocmd('Progress', {
          group = aug,
          callback = function(ev)
            if ev.data and ev.data.source == 'resonance' then
              progress[#progress + 1] = ev.data
            end
          end,
        })

        local slot1_ok = nil
        local queued_ok = nil
        local notices2, release2 = h.with_capture(function()
          build.run_build(name_slot1, dir, 'sleep 0.35', 'h1', function(res_ok)
            slot1_ok = res_ok
          end)
          build.run_build(name_queued, dir, 'touch ' .. vim.fn.shellescape(queued_artifact), 'h1',
            function(res_ok)
              queued_ok = res_ok
            end)

          local both_running = vim.wait(1500, function()
            return builds.is_running(name_slot1) and builds.is_running(name_queued)
          end, 15)
          test.assert_true(both_running, 'slot1 and queued builds did not reach running state')
          test.assert_true(builds.holds_lock(name_queued), 'queued build did not hold lock')

          vim.api.nvim_exec_autocmds('PackChangedPre', {
            data = { kind = 'delete', spec = { name = name_queued }, path = dir },
          })
          test.assert_false(queued_ok, 'queued build did not settle on cancel')
          test.assert_false(builds.holds_lock(name_queued), 'queued build leaked lock on cancel')
          test.assert_nil(builds.status(name_queued))

          local slot1_done = vim.wait(2000, function() return slot1_ok ~= nil end, 20)
          test.assert_true(slot1_done and slot1_ok, 'slot1 build did not succeed')
          vim.wait(100)
        end)
        release2()
        pcall(vim.api.nvim_del_augroup_by_id, aug)

        test.assert_nil(uv.fs_stat(queued_artifact),
          'cancelled queued build still spawned its command after slot freed')
        test.assert_nil(uv.fs_stat(marker_path(name_queued)))
        for i = 1, #notices2 do
          test.assert_true(tostring(notices2[i]):find('Build failed', 1, true) == nil,
            'false failure notification for cancelled queued build: ' .. tostring(notices2[i]))
        end
        test.assert_true(#progress >= 2)
        test.assert_eq(progress[#progress].status, 'success',
          'progress batch did not close cleanly after queued build cancel')

        -- Case 3: Lua hook returning a vim.async.Task is closed cleanly.
        local task_closed = false
        local task_done_ok = nil
        build.run_build(name_task, dir, function()
          return vim.async.run(function()
            vim.async.pawait(1, function()
              return { close = function() task_closed = true end }
            end)
          end)
        end, 'h1', function(res_ok)
          task_done_ok = res_ok
        end)
        local task_running = vim.wait(1500, function()
          return builds.is_running(name_task)
        end, 15)
        test.assert_true(task_running, 'async task build did not start')

        vim.api.nvim_exec_autocmds('PackChangedPre', {
          data = { kind = 'update', spec = { name = name_task }, path = dir },
        })
        test.assert_true(task_closed, 'inner vim.async.Task was not closed on PackChangedPre')
        test.assert_false(task_done_ok, 'async task build did not settle on cancel')
        test.assert_false(builds.holds_lock(name_task), 'async task build leaked lock on cancel')
        test.assert_nil(builds.status(name_task))
      end)

      build.configure({})
      local cleanup = { name_pending, name_slot1, name_queued, name_task }
      for i = 1, #cleanup do
        local n = cleanup[i]
        if builds.holds_lock(n) then builds.release_lock(n) end
        builds.forget(n)
        clear_marker(n)
      end
      vim.fn.delete(dir, 'rf')
      if not ok then error(err, 0) end
    end,
  },
})

test.print_summary()