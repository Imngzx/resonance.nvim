local M = {}
local utils = require('resonance.utils')
local registry = require('resonance.registry')

local uv = vim.uv
local nvim_cmd = vim.api.nvim_cmd
local fs_scandir = uv.fs_scandir
local fs_scandir_next = uv.fs_scandir_next
local fn_stdpath = vim.fn.stdpath
local vim_log_levels = vim.log.levels
local pcall = pcall
local schedule = vim.schedule
local type = type
local tostring = tostring

local pack_dir_base = utils.fast_normalize(fn_stdpath('data') .. '/site/pack')

-- Pack layout segments: <data>/site/pack/<group>/<opt|start>/<plugin>
local SUB_DIRS = { 'opt', 'start' }

-- Track running vim.pack installs: pack.add pumps the event loop, so VeryLazy
-- must wait until all eager installs finish instead of firing mid-clone.
local installs_running = 0
local after_installs = {}

local function run_after_installs()
  if installs_running > 0 or #after_installs == 0 then return end
  local list = {}
  for i = 1, #after_installs do
    list[i] = after_installs[i]
    after_installs[i] = nil
  end
  for i = 1, #list do
    local ok, err = pcall(list[i])
    if not ok then
      utils.notify('Callback after install failed: ' .. tostring(err), vim_log_levels.ERROR)
    end
  end
end

--- Whether a vim.pack install is running.
---@return boolean
function M.installing()
  return installs_running > 0
end

--- Run fn once no vim.pack install is running (now if none, else scheduled after).
---@param fn function
function M.after_installs(fn)
  if installs_running == 0 then
    fn()
    return
  end
  after_installs[#after_installs + 1] = fn
end

-- Passed as `load` to vim.pack.add so it installs without running `:packadd!`
-- (which `load = false` does, adding the plugin to runtimepath prematurely).
local function noop_load() end

--- Install specs with vim.pack.add (captures errors instead of raising).
---@param specs table[]
---@return boolean ok, string|nil err
function M.pack_install(specs)
  local pack = utils.get_pack()
  if not (pack and pack.add) then return true, nil end
  installs_running = installs_running + 1
  local ok, err = pcall(pack.add, specs, { confirm = false, load = noop_load })
  installs_running = installs_running - 1
  -- Schedule so the caller finishes setup() before VeryLazy runs.
  if installs_running == 0 and #after_installs > 0 then
    schedule(run_after_installs)
  end
  -- Freshly installed plugins are missing from the cached directory map.
  registry.invalidate_plugin_dirs()
  if not ok then return false, tostring(err) end
  return true, nil
end

local function populate_plugin_dir_cache()
  if registry.plugin_dirs then return end

  -- Build in a local and publish at the end: pack.get() can fire PackChanged,
  -- which resets registry.plugin_dirs to nil mid-scan.
  local dirs = {}

  local pack = utils.get_pack()
  if pack then
    local packs = pack.get(nil, { info = false, offline = true })
    for i = 1, #packs do
      local p = packs[i]
      if p.path and p.spec and p.spec.name then
        dirs[p.spec.name] = p.path
      end
    end
    registry.plugin_dirs = dirs
    return
  end

  -- Fallback: filesystem scan of <data>/site/pack/<group>/<opt|start>/<plugin>
  local req = fs_scandir(pack_dir_base)
  if req then
    while true do
      local group, group_type = fs_scandir_next(req)
      if not group then break end
      if group_type == 'directory' or group_type == 'link' then
        for i = 1, #SUB_DIRS do
          local target_dir = pack_dir_base .. '/' .. group .. '/' .. SUB_DIRS[i]
          local sub = fs_scandir(target_dir)
          if sub then
            while true do
              local pname, ptyp = fs_scandir_next(sub)
              if not pname then break end
              if ptyp == 'directory' or ptyp == 'link' then
                dirs[pname] = target_dir .. '/' .. pname
              end
            end
          end
        end
      end
    end
  end
  registry.plugin_dirs = dirs
end

---@param name string
---@return string|nil
function M.get_plugin_dir(name)
  local cache = registry.plugin_dirs
  if not cache then
    populate_plugin_dir_cache()
    cache = registry.plugin_dirs
  end
  return cache and cache[name] or nil
end

-- Verify the directory exists on disk because :packadd reports success even
-- when a plugin was never installed.
---@param name string
---@return boolean
function M.is_installed(name)
  local pack = utils.get_pack()
  if pack and pack.get then
    local ok, packs = pcall(pack.get, { name }, { info = false, offline = true })
    if ok and type(packs) == 'table' and packs[1] and packs[1].path then
      return uv.fs_stat(packs[1].path) ~= nil
    end
    return false
  end
  local dir = M.get_plugin_dir(name)
  return dir ~= nil and uv.fs_stat(dir) ~= nil
end

-- Add an opt plugin to runtimepath. E919 is ignored because is_installed()
-- already verified the directory (e.g. start/ or non-standard pack path);
-- Lua/Vimscript errors inside plugin/*.lua still abort the load.
---@param name string
---@return boolean ok, string|nil err
function M.packadd_plugin(name)
  local ok, err = pcall(nvim_cmd, { cmd = 'packadd', args = { name } }, {})
  if ok then return true, nil end
  local msg = tostring(err)
  if msg:find('E919', 1, true) then return true, nil end
  return false, msg
end

function M._reset()
  installs_running = 0
  for i = #after_installs, 1, -1 do after_installs[i] = nil end
  registry.invalidate_plugin_dirs()
end

return M
