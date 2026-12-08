local M = {}

-- Discover the health providers a plugin actually ships, not its repository name.
function M.providers(plugin)
  local modules, seen = {}, {}
  for _, pattern in ipairs({ '/lua/**/health.lua', '/lua/**/health/init.lua', '/autoload/health/*.vim' }) do
    for _, path in ipairs(vim.fn.glob(plugin.path .. pattern, false, true)) do
      local relative = path:sub(#plugin.path + 1)
      local module = relative:match('^/lua/(.-)/health%.lua$')
        or relative:match('^/lua/(.-)/health/init%.lua$')
        or relative:match('^/autoload/health/(.-)%.vim$')
      if module then
        module = module:gsub('/', '.')
        if not seen[module] then modules[#modules + 1], seen[module] = module, true end
      end
    end
  end
  table.sort(modules)
  return modules
end

function M.check()
  local health = vim.health
  health.start('Native package manager')
  health.ok('Neovim ' .. tostring(vim.version()) .. ' / vim.pack')
  if vim.fn.executable('git') == 1 then health.ok('Git available') else health.error('Git is missing') end
  local manager = require('utils.pack_manager')
  local wanted = M.selected and vim.tbl_contains or nil
  local count = 0
  for _, plugin in ipairs(manager.list()) do
    if not wanted or wanted(M.selected, plugin.spec.name) then
      count = count + 1
      local name = plugin.spec.name
      if vim.fn.isdirectory(plugin.path) == 0 then
        health.error(name .. ': installation directory is missing', 'Run :restart to install from the lockfile.')
      else
        local result = vim.system({ 'git', '-C', plugin.path, 'rev-parse', 'HEAD' }, { text = true }):wait(2000)
        local head = vim.trim(result.stdout or '')
        if result.code ~= 0 then
          health.error(name .. ': cannot read Git revision\n' .. vim.trim(result.stderr or result.stdout or ''))
        elseif head ~= plugin.rev then health.warn(name .. ': checkout differs from the lockfile', 'Review :Pack check before updating.')
        else health.ok(name .. ': ' .. head:sub(1, 8)) end
        local origin = vim.system({ 'git', '-C', plugin.path, 'remote', 'get-url', 'origin' }, { text = true }):wait(2000)
        if origin.code == 0 and plugin.spec.src then
          local actual = manager.normalize_url(origin.stdout)
          local expected = manager.normalize_url(plugin.spec.src)
          if actual ~= '' and expected ~= '' and actual ~= expected then
            health.warn(
              ('%s: remote origin differs from config (%s -> %s)'):format(name, actual, expected),
              ('Run :lua vim.pack.update({ %q }) and restart.'):format(name)
            )
          end
        end
        local dirty = vim.system({ 'git', '-C', plugin.path, 'status', '--porcelain', '--untracked-files=no' }, { text = true }):wait(2000)
        if dirty.code ~= 0 then
          health.error(name .. ': cannot inspect working tree\n' .. vim.trim(dirty.stderr or dirty.stdout or ''))
        elseif dirty.stdout ~= '' then health.warn(name .. ': local tracked changes; update may refuse to overwrite them') end
      end
      if not plugin.active then health.warn(name .. ': unused; eligible for :Pack clean') end
      if manager.build_errors[name] then health.error(name .. ': build failed: ' .. manager.build_errors[name]) end
      local state = manager.results[name]
      if state and state.error and state.error ~= manager.build_errors[name] then
        health.error(name .. ': ' .. state.action .. ' failed\n' .. state.error, 'Open :Pack log for the durable operation report.')
      end
      if #M.providers(plugin) == 0 then health.info(name .. ': no plugin-specific health provider') end
    end
  end
  M.selected = nil
  health.info(count .. ' package(s) inspected. Plugin-specific checks follow when requested with :Pack health.')
end

return M
