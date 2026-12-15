local M = {}
local utils = require('resonance.utils')
local registry = require('resonance.registry')

local uv = vim.uv
local fs_scandir = uv.fs_scandir
local fs_scandir_next = uv.fs_scandir_next
local fn_stdpath = vim.fn.stdpath
local nvim_list_runtime_paths = vim.api.nvim_list_runtime_paths
local string_lower = string.lower
local string_gsub = string.gsub
local pairs = pairs
local type = type

-- The load times live in the registry, so the loader can record them
-- without the scanner having to require the loader.
M.load_times = registry.load_times

local pack_dir_base = utils.fast_normalize(fn_stdpath('data') .. '/site/pack')

-- Build a set of normalized runtime paths for loaded detection
local function build_loaded_set()
  local loaded_set = {}
  local rtps = nvim_list_runtime_paths()
  for i = 1, #rtps do
    loaded_set[utils.fast_normalize(rtps[i])] = true
  end
  return loaded_set
end

-- The installation directory of a plugin.
--
-- A plugin disabled by a false `cond` is in the registry but not in
-- vim.pack, so the scanner has nowhere else to ask. The lookup lives in
-- the registry for the same reason the rest of the state does: the
-- scanner must not require the loader.
local function plugin_dir(name)
  local cache = registry.plugin_dirs
  if not cache then
    -- The loader populates the cache. If it has not run yet, there is
    -- nothing to report: the plugin is not known to be installed.
    return nil
  end
  return cache[name]
end

-- Collect plugin names referenced in `dependencies` across a table of specs or
-- disabled plugin entries.
local function collect_dependencies(entries, dep_names)
  if not entries then return end
  for _, entry in pairs(entries) do
    local deps = entry.dependencies
    if deps then
      if type(deps) == 'table' and (deps.src or deps.url or deps.name or deps.version) then
        local name = utils.resolve_plugin_spec(deps)
        if name then dep_names[name] = true end
      else
        local parsed = utils.parse_dependencies(entry)
        for i = 1, #parsed do
          dep_names[parsed[i].name] = true
        end
      end
    end
  end
end

-- Collect every plugin name referenced in any spec's or disabled plugin's
-- `dependencies`. Dependencies of lazy or `cond = false` plugins often have no
-- top-level spec of their own, so they stay absent from `registry.specs` and
-- inactive. Without this check they would be flagged as orphans.
local function build_dependency_set(specs, disabled_plugins)
  local dep_names = {}
  collect_dependencies(specs, dep_names)
  collect_dependencies(disabled_plugins, dep_names)
  return dep_names
end

local function append_disabled(plugins, total, disabled_plugins)
  local seen = {}
  for i = 1, total do
    seen[plugins.name[i]] = true
  end

  for name, disabled in pairs(disabled_plugins) do
    if not seen[name] then
      total = total + 1
      plugins.name[total] = name
      plugins.type[total] = 'opt'
      plugins.path[total] = plugin_dir(name) or ''
      plugins.loaded[total] = false
      plugins.disabled[total] = true
      plugins.orphan[total] = false
      plugins.trigger[total] = disabled.trigger or 'none'
      if plugins.rev then
        plugins.rev[total] = nil
        plugins.rev_to[total] = nil
      end
    end
  end

  return total
end

local function fallback_scan(plugin_triggers, disabled_plugins)
  local plugins = { name = {}, type = {}, path = {}, loaded = {}, disabled = {}, orphan = {}, trigger = {} }

  local loaded_set = build_loaded_set()
  local loaded_count, total_count = 0, 0

  -- Layout is <data>/site/pack/<group>/<opt|start>/<plugin>.
  local req = fs_scandir(pack_dir_base)
  if req then
    while true do
      local group, group_type = fs_scandir_next(req)
      if not group then break end
      -- A symlinked group or opt/start directory is followed, like the loader
      -- does: the plugins behind it were missing from the fallback list.
      if group_type == 'directory' or group_type == 'link' then
        local group_dir = pack_dir_base .. '/' .. group
        local group_req = fs_scandir(group_dir)
        if group_req then
          while true do
            local kind, kind_type = fs_scandir_next(group_req)
            if not kind then break end
            if (kind_type == 'directory' or kind_type == 'link') and (kind == 'opt' or kind == 'start') then
              local kind_dir = group_dir .. '/' .. kind
              local kind_req = fs_scandir(kind_dir)
              if kind_req then
                while true do
                  local pname, ptype = fs_scandir_next(kind_req)
                  if not pname then break end
                  if ptype == 'directory' or ptype == 'link' then
                    local ppath = kind_dir .. '/' .. pname
                    total_count = total_count + 1
                    plugins.name[total_count] = pname
                    plugins.path[total_count] = ppath
                    plugins.type[total_count] = kind
                    local is_disabled = disabled_plugins[pname] ~= nil
                    local is_loaded = not is_disabled and loaded_set[utils.fast_normalize(ppath)] or false
                    plugins.loaded[total_count] = is_loaded
                    plugins.disabled[total_count] = is_disabled
                    plugins.orphan[total_count] = false
                    if is_loaded then loaded_count = loaded_count + 1 end

                    plugins.trigger[total_count] = plugin_triggers[pname] or
                      (is_disabled and disabled_plugins[pname].trigger or
                        (kind == 'start' and '󰜎 start' or '󰢱 opt'))
                  end
                end
              end
            end
          end
        end
      end
    end
  end

  total_count = append_disabled(plugins, total_count, disabled_plugins)
  local indices = utils.sort_plugins(plugins, total_count)

  local sorted_plugins = utils.apply_sort(plugins, indices, total_count,
    { 'name', 'type', 'path', 'loaded', 'disabled', 'orphan', 'trigger' })

  return {
    plugins = sorted_plugins,
    total = total_count,
    loaded = loaded_count,
    pack_dir = pack_dir_base,
    load_times = M.load_times
  }
end

function M.get_info(opts)
  opts = opts or {}
  local info_mode = opts.info == true
  local offline = opts.offline ~= false
  local plugin_triggers = registry.plugin_triggers
  local disabled_plugins = registry.disabled_plugins
  local specs = registry.specs

  local pack = utils.get_pack()
  if pack then
    local ok, packs = utils.with_pack_op(pack.get, nil, { info = info_mode, offline = offline })
    if ok and type(packs) == 'table' then
      local plugins = {
        name = {},
        type = {},
        path = {},
        loaded = {},
        disabled = {},
        orphan = {},
        trigger = {},
        rev = {},
        rev_to = {},
      }
      local loaded_count, total_count = 0, 0

      local loaded_set = build_loaded_set()
      -- Defer orphan detection until VeryLazy has fired so deferred
      -- resonance.import() calls have finished registering their specs.
      local can_detect_orphans = registry.verylazy_fired == true
      local dep_names = can_detect_orphans and build_dependency_set(specs, disabled_plugins) or nil

      for i = 1, #packs do
        local p = packs[i]
        local spec = p.spec
        local name = spec.name
        total_count = total_count + 1

        plugins.name[total_count] = name
        plugins.path[total_count] = p.path
        local norm_path = utils.fast_normalize(p.path)
        local is_disabled = disabled_plugins[name] ~= nil
        local is_loaded = not is_disabled and loaded_set[norm_path] or false
        local is_orphan = can_detect_orphans
          and not p.active
          and not is_loaded
          and not specs[name]
          and not is_disabled
          and not (dep_names and dep_names[name])
          or false
        plugins.loaded[total_count] = is_loaded
        plugins.disabled[total_count] = is_disabled
        plugins.orphan[total_count] = is_orphan
        plugins.rev[total_count] = p.rev
        plugins.rev_to[total_count] = info_mode and p.rev_to or nil

        local path_lower = string_lower(string_gsub(norm_path, '\\', '/'))
        if path_lower:match('/core/opt/') then
          plugins.type[total_count] = 'opt'
        elseif path_lower:match('/core/start/') then
          plugins.type[total_count] = 'start'
        else
          if path_lower:match('/opt/') then
            plugins.type[total_count] = 'opt'
          else
            plugins.type[total_count] = 'start'
          end
        end

        plugins.trigger[total_count] = plugin_triggers[name] or
          (is_disabled and disabled_plugins[name].trigger or
            (plugins.type[total_count] == 'start' and '󰜎 start' or '󰢱 opt'))

        if plugins.loaded[total_count] then loaded_count = loaded_count + 1 end
      end

      total_count = append_disabled(plugins, total_count, disabled_plugins)
      local indices = utils.sort_plugins(plugins, total_count)
      local sorted_plugins = utils.apply_sort(plugins, indices, total_count,
        { 'name', 'type', 'path', 'loaded', 'disabled', 'orphan', 'trigger', 'rev', 'rev_to' })

      return {
        plugins = sorted_plugins,
        total = total_count,
        loaded = loaded_count,
        pack_dir = pack_dir_base,
        load_times = M.load_times
      }
    end
  end

  return fallback_scan(plugin_triggers, disabled_plugins)
end

-- Get detailed info for update checking (slow, fetches rev_to)
function M.get_detailed_info()
  return M.get_info({ info = true, offline = false })
end

return M

