-- Keep vim.pack as the only owner of installed plugins, versions and the lockfile.
local M = { busy = false, build_errors = {}, changed = {}, preview = nil }
local api = vim.api

function M.list()
  local plugins = vim.pack.get(nil, { info = false })
  table.sort(plugins, function(a, b) return a.spec.name:lower() < b.spec.name:lower() end)
  return plugins
end

local function resolve(names, inactive)
  local wanted, found, result = {}, {}, {}
  for _, name in ipairs(names or {}) do wanted[name] = true end
  for _, plugin in ipairs(M.list()) do
    local name = plugin.spec.name
    if (not next(wanted) or wanted[name]) and (not inactive or not plugin.active) then
      result[#result + 1] = plugin
      found[name] = true
    end
  end
  for name in pairs(wanted) do
    if not found[name] then error('Unknown or unavailable plugin: ' .. name, 0) end
  end
  if #result == 0 then error(inactive and 'No unused plugins to clean' or 'No plugins selected', 0) end
  return result
end

local function names_of(plugins)
  return vim.tbl_map(function(plugin) return plugin.spec.name end, plugins)
end

local function refresh()
  local ui = package.loaded['utils.pack.ui']
  if ui then ui.render() end
end

local function run(action)
  if M.preview and api.nvim_buf_is_valid(M.preview) then
    vim.notify('Finish the pending update report with :write or :quit first', vim.log.levels.WARN)
    return false
  end
  if M.busy then
    vim.notify('A package operation is already running', vim.log.levels.WARN)
    return false
  end
  M.busy = true
  refresh()
  local ok, err = xpcall(action, debug.traceback)
  M.busy = false
  refresh()
  if not ok then vim.notify(err, vim.log.levels.ERROR, { title = 'Packages' }) end
  return ok, err
end

function M.build(plugin)
  local build = vim.tbl_get(plugin.spec, 'data', 'build')
  if not build then return true end
  local ok, err = pcall(function()
    if type(build) == 'function' then
      build(plugin)
    else
      assert(vim.islist(build) and #build > 0, 'data.build must be an argv list or function')
      local result = vim.system(build, { cwd = plugin.path, text = true }):wait(300000)
      assert(result.code == 0, result.stderr ~= '' and result.stderr or result.stdout)
    end
  end)
  M.build_errors[plugin.spec.name] = not ok and tostring(err) or nil
  if not ok then
    vim.notify(plugin.spec.name .. ' build failed: ' .. tostring(err), vim.log.levels.ERROR)
  end
  return ok
end

function M.update(names, force, offline)
  return run(function()
    local plugins = resolve(names)
    vim.pack.update(names_of(plugins), { force = force == true, offline = offline == true })
    if not force then
      local buffer = api.nvim_get_current_buf()
      if api.nvim_buf_get_name(buffer):match('^nvim%-pack://confirm') then
        M.preview = buffer
        api.nvim_create_autocmd('BufWipeout', { buffer = buffer, once = true, callback = function()
          M.preview = nil
          vim.schedule(refresh)
        end })
      end
    end
    if not force then
      vim.notify('Review the native update report: :write applies, :quit cancels. Restart after updating.', vim.log.levels.INFO)
    end
  end)
end

function M.delete(names, force)
  local ok, plugins = pcall(resolve, names)
  if not ok then vim.notify(plugins, vim.log.levels.ERROR); return end
  local active = vim.tbl_filter(function(plugin) return plugin.active end, plugins)
  if #active > 0 and not force then
    vim.notify('Still configured: ' .. table.concat(names_of(active), ', ')
      .. '. Remove their declarations and restart, or use :Pack delete! for installed files only.', vim.log.levels.WARN)
    return
  end
  local message = 'Delete ' .. #plugins .. ' installed plugin(s) and their lock records?\n'
    .. table.concat(names_of(plugins), ', ')
  if #active > 0 then
    message = message .. '\nConfigured plugins will be reinstalled on the next launch. Loaded Lua code remains until restart.'
  end
  vim.ui.select({ 'Cancel', 'Delete' }, { prompt = message }, function(choice)
    if choice ~= 'Delete' then return end
    run(function()
      vim.pack.del(names_of(plugins), { force = force == true })
      vim.notify('Removed ' .. #plugins .. ' plugin(s). Restart Neovim to clear loaded code.')
    end)
  end)
end

function M.clean()
  local ok, plugins = pcall(resolve, nil, true)
  if not ok then vim.notify(plugins, vim.log.levels.INFO); return end
  M.delete(names_of(plugins))
end

function M.health(names)
  return run(function()
    local plugins = resolve(names)
    local modules = { 'utils.pack' }
    local seen = { ['utils.pack'] = true }
    require('utils.pack.health').selected = names_of(plugins)
    for _, plugin in ipairs(plugins) do
      if plugin.active then
        for _, module in ipairs(require('utils.pack.health').providers(plugin)) do
          if not seen[module] then modules[#modules + 1], seen[module] = module, true end
        end
      end
    end
    vim.cmd('checkhealth ' .. table.concat(modules, ' '))
  end)
end

function M.rebuild(names)
  return run(function()
    local count, failures = 0, 0
    for _, plugin in ipairs(resolve(names)) do
      if vim.tbl_get(plugin.spec, 'data', 'build') then
        count = count + 1
        if not M.build(plugin) then failures = failures + 1 end
      end
    end
    vim.notify(('Builds: %d run, %d failed'):format(count, failures), failures > 0 and vim.log.levels.ERROR or vim.log.levels.INFO)
  end)
end

function M.open()
  require('utils.pack.ui').open()
end

local actions = { 'open', 'update', 'check', 'delete', 'clean', 'health', 'build' }
function M.complete(arg, line)
  local prefix = line:sub(1, #line - #arg):gsub('^%s*:', '')
  if prefix:match('^%s*Pack!?%s*$') then
    return vim.tbl_filter(function(action) return vim.startswith(action, arg) end, actions)
  end
  local results = {}
  for _, plugin in ipairs(M.list()) do
    if vim.startswith(plugin.spec.name, arg) then results[#results + 1] = plugin.spec.name end
  end
  return results
end

api.nvim_create_user_command('Pack', function(opts)
  local args = vim.deepcopy(opts.fargs)
  local action = table.remove(args, 1) or 'open'
  -- :Pack delete! is accepted as well as :Pack! delete.
  local force = opts.bang or action:sub(-1) == '!'
  action = action:gsub('!$', '')
  if action == 'open' then M.open()
  elseif action == 'update' then M.update(args, force)
  elseif action == 'check' then M.update(args, false)
  elseif action == 'delete' then
    if #args == 0 then vim.notify('Name the plugins to delete, or select them in :Pack', vim.log.levels.WARN)
    else M.delete(args, force) end
  elseif action == 'clean' then M.clean()
  elseif action == 'health' then M.health(args)
  elseif action == 'build' then M.rebuild(args)
  else vim.notify('Unknown package action: ' .. action, vim.log.levels.ERROR) end
end, { nargs = '*', bang = true, complete = M.complete, desc = 'Native package management' })

api.nvim_create_autocmd('PackChanged', {
  group = api.nvim_create_augroup('NativePackageBuild', { clear = true }),
  callback = function(event)
    local plugin = event.data
    if plugin.kind == 'install' or plugin.kind == 'update' then
      M.changed[plugin.spec.name] = plugin.kind
      M.build(plugin)
    elseif plugin.kind == 'delete' then
      M.changed[plugin.spec.name], M.build_errors[plugin.spec.name] = nil, nil
    end
    vim.schedule(refresh)
  end,
})

return M
