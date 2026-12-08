-- vim.pack alone owns installation, checkout, and the lockfile.
local M = {
  busy = false, build_errors = {}, changed = {}, preview = nil, results = {},
  operation = nil, log_path = vim.fn.stdpath('log') .. '/pack-manager.log',
}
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

local function notify(message, level)
  vim.notify(message, level or vim.log.levels.INFO, { title = 'Packages' })
end
local function log(message)
  local ok, err = pcall(function()
    vim.fn.mkdir(vim.fs.dirname(M.log_path), 'p')
    message = message:gsub('(https?://)[^%s/@]+@', '%1[redacted]@')
    message = message:gsub('([?&][%w_]*token=)[^%s&]+', '%1[redacted]')
    local lines = vim.split(os.date('%Y-%m-%d %H:%M:%S ') .. message, '\n', { plain = true })
    if vim.fn.writefile(lines, M.log_path, 'a') ~= 0 then error('Cannot append package log') end
  end)
  if not ok then notify('Cannot write package log: ' .. tostring(err), vim.log.levels.ERROR) end
end

local function result(name, data)
  M.results[name] = data
  log(('%s %s: %s%s'):format(data.action, name, data.status,
    data.error and ('\n' .. data.error) or (data.message and (' — ' .. data.message) or '')))
end

local function available()
  if M.preview and api.nvim_buf_is_valid(M.preview) then
    notify('Finish the pending update report with :write or :quit first', vim.log.levels.WARN)
    return false
  end
  if M.busy then
    notify('A package operation is already running', vim.log.levels.WARN)
    return false
  end
  return true
end

local function begin(action, total)
  M.busy = true
  M.operation = { action = action, total = total, done = 0, failed = 0, updated = 0, current = 0,
    running = true, started_at = os.time() }
  log(action .. ' started: ' .. total .. ' plugin(s)')
  refresh()
end

local function finish(message)
  local op = M.operation
  op.running, op.finished_at, op.message = false, os.time(), message
  M.busy = false
  log(message)
  notify(message, op.failed > 0 and vim.log.levels.ERROR or vim.log.levels.INFO)
  refresh()
end

local function selected(names, inactive)
  local ok, plugins = pcall(resolve, names, inactive)
  if not ok then notify(plugins, vim.log.levels.ERROR); log(tostring(plugins)); return end
  return plugins
end

local function run(action)
  if not available() then return false end
  M.busy = true
  refresh()
  local ok, err = xpcall(action, debug.traceback)
  M.busy = false
  refresh()
  if not ok then notify(err, vim.log.levels.ERROR); log(err) end
  return ok, err
end

function M.check(names, opts)
  if not available() then return false end
  local plugins = selected(names)
  if not plugins then return false end
  begin('check', #plugins)
  for _, plugin in ipairs(plugins) do
    M.results[plugin.spec.name] = { action = 'check', status = 'checking', current = plugin.rev }
  end
  refresh()
  require('utils.pack.check').start(plugins, opts or {}, function(plugin, data)
    data.action, data.checked_at = 'check', os.time()
    result(plugin.spec.name, data)
    local op = M.operation
    op.done = op.done + 1
    if data.status == 'error' then op.failed = op.failed + 1
    elseif data.status == 'update' then op.updated = op.updated + 1
    else op.current = op.current + 1 end
    refresh()
  end, function()
    local op = M.operation
    finish(('Check: %d update(s) available, %d current, %d failed.'):format(op.updated, op.current, op.failed))
  end)
  return true
end

function M.build(plugin, action)
  local name = plugin.spec.name
  local build = vim.tbl_get(plugin.spec, 'data', 'build')
  if not build then return true end
  action = action or 'build'
  local previous = M.results[name] or {}
  result(name, { action = action, status = 'building', current = previous.current, target = previous.target })
  refresh()
  local ok, err = pcall(function()
    if type(build) == 'function' then
      build(plugin)
    else
      assert(vim.islist(build) and #build > 0, 'data.build must be an argv list or function')
      local output = vim.system(build, { cwd = plugin.path, text = true }):wait(300000)
      if output.code ~= 0 then
        local detail = vim.trim((output.stderr or '') .. '\n' .. (output.stdout or ''))
        error(detail ~= '' and detail or ('Build exited with code ' .. output.code), 0)
      end
    end
  end)
  M.build_errors[name] = not ok and tostring(err) or nil
  result(name, { action = action, status = ok and 'built' or 'error', current = previous.current,
    target = previous.target, message = ok and 'Build completed' or 'Build failed', error = not ok and tostring(err) or nil })
  notify(name .. (ok and ' build completed' or (' build failed:\n' .. tostring(err))),
    ok and vim.log.levels.INFO or vim.log.levels.ERROR)
  refresh()
  return ok
end

-- Parse the documented, visible native report. Group membership matters: error
-- sections may not have revisions, and failed checkouts can retain both revisions.
local function parse_report(lines)
  local entries, group, entry = {}, nil, nil
  for _, line in ipairs(lines) do
    local heading = line:match('^# (%S+)')
    local name = line:match('^## (.+)$')
    if heading then
      group, entry = heading, nil
    elseif name then
      name = name:gsub(' %(not active%)$', '')
      entry = { group = group, lines = {} }
      entries[name] = entry
    elseif entry then
      entry.lines[#entry.lines + 1] = line
      entry.current = line:match('^Revision before:%s+(%x+)') or entry.current
      entry.target = line:match('^Revision after:%s+(%x+)') or entry.target
      local same = line:match('^Revision:%s+(%x+)')
      if same then entry.current, entry.target = same, same end
    end
  end
  for _, data in pairs(entries) do
    if data.group == 'Error' then data.error = vim.trim(table.concat(data.lines, '\n')) end
    data.lines = nil
  end
  return entries
end

local native_log_path = vim.fn.stdpath('log') .. '/nvim-pack.log'
local function native_log_lines()
  if vim.fn.filereadable(native_log_path) == 0 then return {} end
  return vim.fn.readfile(native_log_path)
end

function M.update(names, force, offline)
  if not available() then return false end
  local plugins = selected(names)
  if not plugins then return false end
  begin('update', #plugins)
  local entries, applied, finalized, selected_updates, log_start = {}, false, false, {}, 0
  local buffer, write_watch, after_write
  local function finalize()
    if finalized then return end
    finalized = true
    if write_watch then api.nvim_del_autocmd(write_watch); write_watch = nil end
    if after_write then api.nvim_del_autocmd(after_write); after_write = nil end
    local logged = {}
    if applied then
      local lines = native_log_lines()
      logged = parse_report(vim.list_slice(lines, log_start + 1))
    end
    local op = M.operation
    op.done, op.failed, op.updated, op.current = #plugins, 0, 0, 0
    local cancelled = 0
    for _, plugin in ipairs(plugins) do
      local name = plugin.spec.name
      local data, report = entries[name] or {}, logged[name]
      local build_error = applied and selected_updates[name] and M.build_errors[name] or nil
      local error_text = data.error or (report and report.error) or build_error
      local status, message, current = 'cancelled', 'Update cancelled', data.current
      if error_text then
        status, message = 'error', build_error and 'Update applied; build failed' or 'Native update failed'
        op.failed = op.failed + 1
      elseif data.group == 'Same' then
        status, message = 'current', 'Up to date'
        op.current = op.current + 1
      elseif applied and selected_updates[name] then
        -- A changed checkout is only successful if the public native completion
        -- event fired. A target SHA in a preview is not proof of a successful update.
        if M.changed[name] == 'update' then
          status, message, current = 'updated', 'Updated; restart Neovim to reload', data.target
          op.updated = op.updated + 1
        else
          status, message, error_text = 'error', 'Native update did not complete',
            'No successful PackChanged update event was received. Review ' .. native_log_path
          op.failed = op.failed + 1
        end
      elseif applied then
        message = 'Skipped in native update report'
      end
      if status == 'cancelled' then cancelled = cancelled + 1 end
      if applied and selected_updates[name] and M.changed[name] == 'update' and status == 'error' then
        op.updated = op.updated + 1
        current = data.target
      end
      result(name, { action = 'update', status = status, current = current, target = data.target,
        message = message, error = error_text, checked_at = os.time() })
    end
    M.preview = nil
    finish(('Updates: %d changed, %d unchanged, %d failed%s.'):format(op.updated, op.current, op.failed,
      cancelled > 0 and (', ' .. cancelled .. ' cancelled/skipped') or ''))
  end
  -- Record acceptance before native BufWriteCmd runs, then account for results
  -- after its handler completes. Cancellation is finalized after buffer wipeout.
  write_watch = api.nvim_create_autocmd('BufWriteCmd', { pattern = 'nvim-pack://confirm*', callback = function(event)
    if event.buf ~= buffer then return end
    applied, M.busy = true, true
    log_start = #native_log_lines()
    local edited = parse_report(api.nvim_buf_get_lines(buffer, 0, -1, false))
    for name, data in pairs(edited) do
      if data.group == 'Update' then selected_updates[name] = true; M.changed[name] = nil end
    end
  end })
  local ok, err = xpcall(function()
    -- Always obtain the native report, including for forced operations: force's
    -- public API otherwise discards per-plugin failures without raising them.
    vim.pack.update(names_of(plugins), { force = false, offline = offline == true })
    buffer = api.nvim_get_current_buf()
    assert(api.nvim_buf_get_name(buffer):match('^nvim%-pack://confirm'), 'Native update report was not created')
    M.preview = buffer
    entries = parse_report(api.nvim_buf_get_lines(buffer, 0, -1, false))
    for _, plugin in ipairs(plugins) do
      local name, data = plugin.spec.name, entries[plugin.spec.name]
      if not data then
        data = { group = 'Error', error = 'Plugin is missing from the native update report' }
        entries[name] = data
      end
      result(name, { action = 'update', status = data.error and 'error' or (data.group == 'Same' and 'current' or 'update'),
        current = data.current, target = data.target, error = data.error,
        message = data.error and 'Native update failed' or 'Awaiting native report confirmation' })
      if data.error then M.operation.failed = M.operation.failed + 1 end
      if data.group == 'Same' then M.operation.current = M.operation.current + 1 end
    end
    after_write = api.nvim_create_autocmd('BufWriteCmd', { buffer = buffer, callback = finalize })
    api.nvim_create_autocmd('BufWipeout', { buffer = buffer, once = true, callback = function()
      -- Buffer-local handlers are removed by Neovim during wipeout; the
      -- scheduled finalizer must not attempt to delete their expired IDs.
      after_write = nil
      if finalized then return end
      M.preview, M.busy = nil, true
      vim.schedule(finalize)
    end })
    M.busy = false
    if force then
      api.nvim_buf_call(buffer, function() vim.cmd.write() end)
      finalize()
    else
      M.operation.message = ('Review native report: :write applies; :quit cancels. %d failed.'):format(M.operation.failed)
      notify(M.operation.message, M.operation.failed > 0 and vim.log.levels.ERROR or vim.log.levels.INFO)
      refresh()
    end
  end, debug.traceback)
  if not ok then
    entries = entries or {}
    for _, plugin in ipairs(plugins) do
      local data = entries[plugin.spec.name] or {}
      data.error = tostring(err)
      entries[plugin.spec.name] = data
    end
    finalize()
    notify(err, vim.log.levels.ERROR)
  end
  return ok and (not force or M.operation.failed == 0)
end

function M.delete(names, force)
  if not available() then return false end
  local plugins = selected(names)
  if not plugins then return false end
  local active = vim.tbl_filter(function(plugin) return plugin.active end, plugins)
  if #active > 0 and not force then
    notify('Still configured: ' .. table.concat(names_of(active), ', ')
      .. '. Remove their declarations and restart, or use :Pack delete! for installed files only.', vim.log.levels.WARN)
    return false
  end
  local message = 'Delete ' .. #plugins .. ' installed plugin(s) and their lock records?\n' .. table.concat(names_of(plugins), ', ')
  if #active > 0 then
    message = message .. '\nConfigured plugins will be reinstalled on the next launch. Loaded Lua code remains until restart.'
  end
  vim.ui.select({ 'Cancel', 'Delete' }, { prompt = message }, function(choice)
    if choice ~= 'Delete' or not available() then return end
    begin('delete', #plugins)
    local ok, err = xpcall(function() vim.pack.del(names_of(plugins), { force = force == true }) end, debug.traceback)
    local remaining, removed_count = {}, 0
    for _, plugin in ipairs(M.list()) do remaining[plugin.spec.name] = true end
    for _, plugin in ipairs(plugins) do
      local name = plugin.spec.name
      local removed = not remaining[name] and vim.uv.fs_stat(plugin.path) == nil
      if removed then removed_count = removed_count + 1 end
      if not removed or not ok then M.operation.failed = M.operation.failed + 1 end
      M.operation.done = M.operation.done + 1
      result(name, { action = 'delete', status = removed and ok and 'deleted' or 'error',
        message = removed and (ok and 'Removed; restart to clear loaded code' or 'Files removed; native deletion failed') or 'Delete failed',
        error = not ok and tostring(err) or (not removed and 'Plugin still exists after native deletion' or nil) })
    end
    if not ok then log(tostring(err)); notify(err, vim.log.levels.ERROR) end
    finish(('Deleted %d plugin(s), %d failed. Restart Neovim to clear loaded code.'):format(
      removed_count, M.operation.failed))
  end)
  return true
end

function M.clean()
  if not available() then return false end
  local plugins = selected(nil, true)
  if not plugins then return false end
  return M.delete(names_of(plugins))
end

function M.health(names)
  return run(function()
    local plugins = resolve(names)
    local modules, seen = { 'utils.pack' }, { ['utils.pack'] = true }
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
  if not available() then return false end
  local plugins = selected(names)
  if not plugins then return false end
  local builds = vim.tbl_filter(function(plugin) return vim.tbl_get(plugin.spec, 'data', 'build') ~= nil end, plugins)
  begin('build', #builds)
  for _, plugin in ipairs(builds) do
    if not M.build(plugin) then M.operation.failed = M.operation.failed + 1 end
    M.operation.done = M.operation.done + 1
    refresh()
  end
  finish(('Builds: %d run, %d failed'):format(M.operation.done, M.operation.failed))
  return M.operation.failed == 0
end

function M.log()
  if vim.fn.filereadable(M.log_path) == 0 then log('Package manager log opened') end
  vim.cmd.tabnew(vim.fn.fnameescape(M.log_path))
  vim.bo.readonly, vim.bo.modifiable, vim.bo.swapfile = true, false, false
end

function M.open()
  require('utils.pack.ui').open()
end

local actions = { 'open', 'update', 'check', 'delete', 'clean', 'health', 'build', 'log' }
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
  local force = opts.bang or action:sub(-1) == '!'
  action = action:gsub('!$', '')
  if action == 'open' then M.open()
  elseif action == 'update' then M.update(args, force)
  elseif action == 'check' then M.check(args)
  elseif action == 'delete' then
    if #args == 0 then notify('Name the plugins to delete, or select them in :Pack', vim.log.levels.WARN)
    else M.delete(args, force) end
  elseif action == 'clean' then M.clean()
  elseif action == 'health' then M.health(args)
  elseif action == 'build' then M.rebuild(args)
  elseif action == 'log' then M.log()
  else notify('Unknown package action: ' .. action, vim.log.levels.ERROR) end
end, { nargs = '*', bang = true, complete = M.complete, desc = 'Native package management' })

api.nvim_create_autocmd('PackChangedPre', {
  group = api.nvim_create_augroup('NativePackageProgress', { clear = true }),
  callback = function(event)
    local plugin = event.data
    local op = M.operation
    if not M.busy or not op or not op.running or op.action ~= plugin.kind then return end
    op.message = (plugin.kind == 'update' and 'Applying update: ' or 'Deleting: ') .. plugin.spec.name
    refresh()
  end,
})

api.nvim_create_autocmd('PackChanged', {
  group = api.nvim_create_augroup('NativePackageBuild', { clear = true }),
  callback = function(event)
    local plugin, name = event.data, event.data.spec.name
    if plugin.kind == 'install' or plugin.kind == 'update' then
      M.changed[name] = plugin.kind
      if M.busy and M.operation and M.operation.running and M.operation.action == 'update' then
        M.operation.done = M.operation.done + 1
        M.operation.message = 'Updated ' .. name
      end
      M.build_errors[name] = nil
      local built = M.build(plugin, plugin.kind)
      if plugin.kind == 'install' and not vim.tbl_get(plugin.spec, 'data', 'build') then
        result(name, { action = 'install', status = 'updated', message = 'Installed successfully' })
        notify(name .. ' installed successfully')
      elseif not built then
        log(name .. ' ' .. plugin.kind .. ' completed but its build failed')
      end
    elseif plugin.kind == 'delete' then
      M.changed[name], M.build_errors[name] = nil, nil
      if M.busy and M.operation and M.operation.running and M.operation.action == 'delete' then
        M.operation.message = 'Deleted ' .. name
      end
    end
    vim.schedule(refresh)
  end,
})

local function normalize_url(url)
  return (vim.trim(url or ''):gsub('/+$', ''):gsub('%.git$', ''))
end

function M.normalize_url(url)
  return normalize_url(url)
end

-- Detect installed plugins whose Git origin differs from the configured spec.src.
-- Runs asynchronously with bounded concurrency so startup is never blocked.
function M.check_source_drift(on_done)
  if vim.fn.executable('git') == 0 then
    if on_done then on_done({}) end
    return
  end
  local targets = {}
  for _, plugin in ipairs(M.list()) do
    if plugin.active and plugin.spec.src and vim.fn.isdirectory(plugin.path) == 1 then
      targets[#targets + 1] = plugin
    end
  end
  if #targets == 0 then
    if on_done then on_done({}) end
    return
  end

  local drifted, next_index, running, finished, completed = {}, 1, 0, 0, false
  local pump
  pump = function()
    while running < 8 and next_index <= #targets do
      local plugin = targets[next_index]
      next_index, running = next_index + 1, running + 1
      local ok = pcall(vim.system, { 'git', '--no-optional-locks', '-C', plugin.path, 'remote', 'get-url', 'origin' }, {
        text = true,
        timeout = 5000,
      }, function(res)
        vim.schedule(function()
          if res.code == 0 then
            local actual = normalize_url(res.stdout)
            local expected = normalize_url(plugin.spec.src)
            if actual ~= '' and expected ~= '' and actual ~= expected then
              drifted[#drifted + 1] = {
                name = plugin.spec.name,
                actual = actual,
                expected = expected,
              }
            end
          end
          running, finished = running - 1, finished + 1
          pump()
        end)
      end)
      if not ok then
        running, finished = running - 1, finished + 1
      end
    end
    if finished == #targets and not completed then
      completed = true
      table.sort(drifted, function(a, b) return a.name:lower() < b.name:lower() end)
      if on_done then
        on_done(drifted)
      elseif #drifted > 0 then
        local names = vim.tbl_map(function(item) return item.name end, drifted)
        local quoted = vim.tbl_map(function(n) return ("%q"):format(n) end, names)
        local lines = {
          ('Detected %d plugin(s) with outdated Git remote(s): %s'):format(#drifted, table.concat(names, ', ')),
          ('Run :lua vim.pack.update({ %s }) and restart Neovim.'):format(table.concat(quoted, ', ')),
        }
        log(table.concat(lines, '\n'))
        notify(table.concat(lines, '\n'), vim.log.levels.WARN)
      end
    end
  end
  pump()
end

api.nvim_create_autocmd('VimEnter', {
  group = api.nvim_create_augroup('NativePackageSourceDrift', { clear = true }),
  once = true,
  callback = function()
    if #api.nvim_list_uis() == 0 then return end
    M.check_source_drift()
  end,
})

return M
