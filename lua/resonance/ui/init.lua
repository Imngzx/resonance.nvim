local M = {}
local api = vim.api
local st = require('resonance.ui.state')
local render_mod = require('resonance.ui.render')
local actions = require('resonance.ui.actions')
local utils = require('resonance.utils')
local registry = require('resonance.registry')

local pcall = pcall
local pairs = pairs
local type = type
local tostring = tostring
local math_floor = math.floor
local math_min = math.min
local vim_keymap_set = vim.keymap.set
local vim_log_levels = vim.log.levels
local vim_cmd = vim.cmd
local vim_defer_fn = vim.defer_fn
local vim_tbl_keys = vim.tbl_keys
local vim_o = vim.o
local vbo = vim.bo
local vwo = vim.wo

local nvim_win_is_valid = api.nvim_win_is_valid
local nvim_win_get_cursor = api.nvim_win_get_cursor
local nvim_set_current_win = api.nvim_set_current_win
local nvim_create_buf = api.nvim_create_buf
local nvim_win_close = api.nvim_win_close
local nvim_open_win = api.nvim_open_win

-- Merge user-supplied icons over the defaults. Each key is independent so a
-- user can override only the glyphs they care about.
local function resolve_icons(icons)
  local defaults = st.default_icons()
  return {
    loaded = icons and icons.loaded or defaults.loaded,
    not_loaded = icons and icons.not_loaded or defaults.not_loaded,
    disabled = icons and icons.disabled or defaults.disabled,
  }
end

local function is_valid_key(v)
  if v == false then return true end
  if type(v) == 'string' then return v ~= '' end
  if type(v) == 'table' and #v > 0 then
    for i = 1, #v do
      if type(v[i]) ~= 'string' or v[i] == '' then return false end
    end
    return true
  end
  return false
end

-- Merge user-supplied keybindings over the defaults. Each action is
-- independent; a value of `false` disables it, and an invalid value warns
-- and falls back to the default.
local function resolve_keys(keys)
  local resolved = st.default_keys()
  if keys == nil then return resolved end
  if type(keys) ~= 'table' then
    utils.notify('ui.keys must be a table, got ' .. type(keys) .. '; using defaults',
      vim_log_levels.WARN)
    return resolved
  end
  for action, value in pairs(keys) do
    if st.DEFAULT_KEYS[action] == nil then
      utils.notify("Unknown ui.keys action '" .. tostring(action) .. "'", vim_log_levels.WARN)
    elseif is_valid_key(value) then
      resolved[action] = value
    else
      utils.notify('ui.keys.' .. action ..
        ' must be a non-empty string, a list of strings, or false; using default',
        vim_log_levels.WARN)
    end
  end
  return resolved
end

local function bind_keys(win_close_fn)
  local keys = st.state.keys or st.DEFAULT_KEYS
  local map = function(action, rhs, desc)
    local lhs = keys[action]
    if not lhs then return end
    if type(lhs) == 'table' then
      for i = 1, #lhs do
        vim_keymap_set('n', lhs[i], rhs, { buf = st.state.buf, nowait = true, silent = true, desc = desc })
      end
    else
      vim_keymap_set('n', lhs, rhs, { buf = st.state.buf, nowait = true, silent = true, desc = desc })
    end
  end

  map('close', win_close_fn, 'Close')
  map('toggle_details', actions.toggle_details, 'Toggle Details')
  map('resonate', function()
    -- Notify only when a check actually started. While one is in flight the
    -- key stays inert, so holding `r` cannot stack notifications.
    -- On a plugin in Fetch Failed, retry just that plugin; on the Fetch Failed
    -- section header, retry all failed plugins. Everywhere else, run a full check.
    local only_names = nil
    local name = st.plugin_at_cursor()
    if name and st.state.fetch_errors and st.state.fetch_errors[name] then
      only_names = { name }
    elseif st.state.fetch_failed_header_line
      and st.state.win and nvim_win_is_valid(st.state.win)
      and nvim_win_get_cursor(st.state.win)[1] == st.state.fetch_failed_header_line
    then
      local failed = vim_tbl_keys(st.state.fetch_errors or {})
      if #failed > 0 then only_names = failed end
    end

    if actions.check_updates_network(only_names) then
      if only_names then
        local target = #only_names == 1 and only_names[1] or (#only_names .. ' plugins')
        utils.notify('Retrying fetch for ' .. target .. '...', vim_log_levels.INFO)
      else
        utils.notify('Resonating in background...', vim_log_levels.INFO)
      end
    end
  end, 'Fetch Updates')
  map('update', function()
    local name = st.plugin_at_cursor()
    if name then actions.update_plugins({ name }) end
  end, 'Update Current Plugin')
  map('update_all', function()
    if st.state.checking or st.state.updating then
      utils.notify('Cannot update while another operation is in progress; please wait.', vim_log_levels.WARN)
      return
    end
    local names = {}
    for name, _ in pairs(st.state.updates) do names[#names + 1] = name end
    if #names > 0 then
      actions.update_plugins(names)
    else
      utils.notify('No pending updates.', vim_log_levels.INFO)
    end
  end, 'Update All Pending')
  map('skip', function()
    local name = st.plugin_at_cursor()
    if name and st.state.updates[name] then
      st.state.updates[name] = nil
      if st.state.pending_count > 0 then
        st.state.pending_count = st.state.pending_count - 1
      end
      render_mod.schedule_render()
      utils.notify('Skipped update for ' .. name, vim_log_levels.INFO)
    end
  end, 'Skip Update')
  map('uninstall', function()
    local name = st.plugin_at_cursor()
    if name then actions.uninstall_plugin(name) end
  end, 'Uninstall Current Plugin')
  map('clean_orphans', function()
    actions.clean_orphans()
  end, 'Clean Orphaned Plugins')
  map('search', function()
    win_close_fn()
    local dir = st.state.info.pack_dir
    local ok_snacks, snacks = pcall(require, 'snacks')
    local ok_tele, tele = pcall(require, 'telescope.builtin')
    if ok_snacks then
      snacks.picker.grep({ cwd = dir, title = '  Plugins Source ' })
    elseif ok_tele then
      tele.live_grep({ cwd = dir })
    else
      -- No picker: ask what to search for. `vimgrep /.*/` matched every line
      -- of every plugin file and froze Neovim building the quickfix list.
      vim.ui.input({ prompt = 'Search plugin sources: ' }, function(pattern)
        if not pattern or pattern == '' then return end
        vim_cmd('vimgrep /' .. vim.fn.escape(pattern, '/') .. '/j ' ..
          vim.fn.fnameescape(dir) .. '/**/* | copen')
      end)
    end
  end, 'Search Sources')
  map('open_dir', function()
    win_close_fn()
    local dir = st.state.info.pack_dir
    local escaped = vim.fn.fnameescape(dir)
    if pcall(require, 'snacks') then
      require('snacks').explorer({ cwd = dir })
    elseif vim.fn.exists(':Neotree') == 2 then
      -- The command, not the module: a lazily loaded neo-tree has only its
      -- command stub until it is first used.
      vim_cmd('Neotree dir=' .. escaped)
    elseif vim.fn.exists(':Explore') == 2 then
      vim_cmd('Explore ' .. escaped)
    else
      -- netrw is disabled (g:loaded_netrwPlugin), so :Explore does not
      -- exist and used to raise E492. Editing the directory hands it to
      -- whatever took netrw's place -- oil, nvim-tree, mini.files.
      vim_cmd('edit ' .. escaped)
    end
  end, 'Open Dir')
  map('restore', function()
    local name = st.plugin_at_cursor()
    if name then actions.update_plugins({ name }, { target = 'lockfile' }) end
  end, 'Restore Plugin to Lockfile')
  map('checkout', function()
    local name = st.plugin_at_cursor()
    if name then actions.checkout_plugin(name) end
  end, 'Checkout Plugin')
  map('dag', function()
    st.state.view_mode = st.state.view_mode == 'dag' and 'list' or 'dag'
    st.refresh_dag_data()
    render_mod.schedule_render()
  end, 'Toggle DAG View')
end

function M.open(ui_config)
  if st.state.win and nvim_win_is_valid(st.state.win) then
    nvim_set_current_win(st.state.win); return
  end

  st.init_hls()
  st.state.info = require('resonance.scanner').get_info()
  st.state.buf = nvim_create_buf(false, true)

  vbo[st.state.buf].buftype = 'nofile'
  vbo[st.state.buf].filetype = 'resonance'
  vbo[st.state.buf].swapfile = false
  vbo[st.state.buf].bufhidden = 'wipe'

  st.state.win_width = math_floor(vim_o.columns * ui_config.width)
  st.state.commits = {}
  -- Preserve in-flight Resonate state if the panel is reopened while a check
  -- is still running; wiping these mid-flight would drop already-recorded
  -- errors/updates and zero out fetch_total while callbacks keep mutating it.
  if not st.state.checking then
    st.state.updates = {}
    st.state.fetch_errors = {}
    st.state.pending_count = 0
    st.state.fetch_done = 0
    st.state.fetch_total = 0
  end
  -- The expanded rows and their details belong to the UI that was open
  -- before. They were left behind, so a reopened UI showed rows still
  -- expanded, and the details of a row were not fetched again: the stale
  -- branches and tags of the previous session were shown instead.
  st.state.expanded = {}
  st.state.pack_details = {}
  st.state.spinner_line_idx = nil
  st.state.view_mode = 'list'
  st.state.icons = resolve_icons(ui_config.icons)
  st.state.keys = resolve_keys(ui_config.keys)
  local function load_commits_async()
    -- First pass: fast load with info=false (commits, urls, rev) ~1ms
    local pack = utils.get_pack()
    if pack then
      local ok, packs = utils.with_pack_op(pack.get, nil, { offline = true, info = false })
      if ok and type(packs) == 'table' then
        for p = 1, #packs do
          local pk = packs[p]
          local name = pk.spec.name
          st.state.pack_details[name] = pk
          if pk.rev then st.state.commits[name] = string.sub(pk.rev, 1, 7) end
          if pk.spec and pk.spec.src then st.state.urls[name] = pk.spec.src end
        end
      end
    end

    local open_buf = st.state.buf
    local info = st.state.info
    if not info then return end
    local total = info.total
    local i = 1
    local function chunk()
      if st.state.buf ~= open_buf or not st.is_valid() or not st.state.info then return end
      local end_idx = math_min(i + 10, total)
      for j = i, end_idx do
        local p_name, p_path = info.plugins.name[j], info.plugins.path[j]
        if p_path and p_path ~= '' then
          if not st.state.commits[p_name] then
            st.state.commits[p_name] = st.get_local_hash(p_path) or 'unknown'
          end
          if not st.state.urls[p_name] then
            st.state.urls[p_name] = st.get_src_url(p_path) or 'unknown'
          end
        else
          -- The disabled plugins live in the registry, not in the loader:
          -- the panel is read-only, and requiring the loader for one
          -- lookup would pull the whole control plane into it.
          local disabled = registry.disabled_plugins[p_name]
          if disabled and disabled.url then st.state.urls[p_name] = disabled.url end
        end
      end
      i = end_idx + 1
      if i <= total then
        vim_defer_fn(chunk, 5)
      elseif i > 10 then
        -- The first chunk ran synchronously, so the render below already
        -- covers it. Only a deferred final chunk needs its own render.
        render_mod.schedule_render()
      end
    end
    chunk()
  end
  load_commits_async()

  -- Cancel the deferred details task when the UI closes. The task writes
  -- into st.state, so it must not outlive the window.
  local function cancel_details_task()
    local task = st.state.details_task
    st.state.details_task = nil
    if task then pcall(task.close, task) end
  end

  local function on_close()
    cancel_details_task()
    actions.stop_spinner()
    if st.state.win and nvim_win_is_valid(st.state.win) then
      pcall(nvim_win_close, st.state.win, true)
    end
    render_mod.clear()
    st.state.win, st.state.buf = nil, nil
  end

  -- The UI can be closed without going through the keymaps: :q, <C-w>c and
  -- :bwipeout all remove the buffer. The details task writes into st.state,
  -- so it must not outlive the buffer. A BufWipeout autocmd on the UI
  -- buffer catches every way of closing it.
  api.nvim_create_autocmd('BufWipeout', {
    buf = st.state.buf,
    once = true,
    callback = function(args)
      -- Only the buffer of the panel that is open now may clear the state.
      -- A split of the panel keeps its buffer alive after the panel is
      -- closed; when the panel had been reopened by the time that split
      -- went away, the old buffer's wipe cleared the new panel's state.
      if st.state.buf ~= args.buf then return end
      cancel_details_task()
      actions.stop_spinner()
      render_mod.clear()
      st.state.win, st.state.buf = nil, nil
    end,
  })

  local ok_snacks, snacks = pcall(require, 'snacks')
  local ok_nui, Popup = pcall(require, 'nui.popup')

  if ok_snacks then
    local win = snacks.win({
      buf = st.state.buf,
      position = 'float',
      width = ui_config.width,
      height = ui_config.height,
      border = ui_config.border,
      backdrop = ui_config.backdrop,
      title = ui_config.title,
      title_pos = 'center',
      enter = true,
      wo = { cursorline = true, wrap = false, signcolumn = 'no' }
    })
    st.state.win = win.win
    bind_keys(function()
      cancel_details_task()
      actions.stop_spinner()
      win:close(); st.state.win, st.state.buf = nil, nil
    end)
  elseif ok_nui then
    local popup = Popup({
      bufnr = st.state.buf,
      enter = true,
      focusable = true,
      border = { style = ui_config.border, text = { top = ui_config.title, top_align = 'center' } },
      position = '50%',
      size = { width = st.state.win_width, height = math_floor(vim_o.lines * ui_config.height) },
      win_options = { cursorline = true, wrap = false, signcolumn = 'no' }
    })
    popup:mount()
    st.state.win = popup.winid
    bind_keys(function()
      cancel_details_task()
      actions.stop_spinner()
      popup:unmount(); st.state.win, st.state.buf = nil, nil
    end)
  else
    local h = math_floor(vim_o.lines * ui_config.height)
    st.state.win = nvim_open_win(st.state.buf, true, {
      relative = 'editor',
      row = math_floor((vim_o.lines - h) / 2),
      col = math_floor((vim_o.columns - st.state.win_width) / 2),
      width = st.state.win_width,
      height = h,
      style = 'minimal',
      border = ui_config.border,
      title = ui_config.title,
      title_pos = 'center',
      zindex = 50
    })
    vwo[st.state.win].cursorline = true
    vwo[st.state.win].wrap = false
    vwo[st.state.win].signcolumn = 'no'
    bind_keys(on_close)
  end
  render_mod.schedule_render()
  if st.state.checking then
    actions.resume_spinner()
  end
end

return M
