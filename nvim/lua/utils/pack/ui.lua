local M = { selected = {}, rows = {}, filter = '' }
local api = vim.api
local manager = require('utils.pack_manager')
local namespace = api.nvim_create_namespace('NativePackageUI')
local header_lines = 7

local function current()
  return M.rows[api.nvim_win_get_cursor(0)[1]]
end

local function targets(all)
  local names = {}
  for _, plugin in ipairs(manager.list()) do
    if all or M.selected[plugin.spec.name] then names[#names + 1] = plugin.spec.name end
  end
  if #names == 0 and not all then
    local plugin = current()
    if plugin then names[1] = plugin.spec.name end
  end
  if #names == 0 then vim.notify('Select a plugin row first', vim.log.levels.WARN); return end
  return names
end

local function status(plugin)
  local name = plugin.spec.name
  if manager.build_errors[name] then return 'build failed', 'DiagnosticError' end
  if manager.changed[name] then return 'restart', 'DiagnosticWarn' end
  if not plugin.active then return 'unused', 'DiagnosticWarn' end
  return 'loaded', 'DiagnosticOk'
end

function M.render()
  if not M.buf or not api.nvim_buf_is_valid(M.buf) then return end
  local plugins, lines, highlights = manager.list(), {}, {}
  local active, count = 0, 0
  for _, plugin in ipairs(plugins) do
    if plugin.active then active = active + 1 end
    if M.selected[plugin.spec.name] then count = count + 1 end
  end
  local win = vim.fn.bufwinid(M.buf)
  local width = win ~= -1 and api.nvim_win_get_width(win) or vim.o.columns
  local compact = width < 86
  local name_width = math.max(16, math.min(35, width - 45))
  lines = {
    '  Packages  /  vim.pack',
    ('  %d installed  %d loaded  %d unused  %d selected%s'):format(#plugins, active, #plugins - active, count, manager.busy and '  |  working...' or ''),
    '  <Space> select  a select visible  / filter  r refresh  <Enter> details',
    '  u update  U update all  d delete unused  D force delete  x clean',
    '  h health  H health all  b build  q close',
    M.filter ~= '' and ('  Filter: ' .. M.filter .. '  (clear with / then Enter)') or '  Updates open a native review: :write applies / :quit cancels.',
    ('  %-3s %-' .. name_width .. 's %-12s %s'):format('', 'PLUGIN', 'STATE', compact and 'REVISION' or 'REVISION  TRACKING'),
  }
  M.rows = {}
  for _, plugin in ipairs(plugins) do
    local name = plugin.spec.name
    if M.filter == '' or name:lower():find(M.filter:lower(), 1, true) then
      local state, group = status(plugin)
      local label = vim.fn.strcharpart(name, 0, name_width)
      local tracking = type(plugin.spec.version) == 'string' and plugin.spec.version
        or plugin.spec.version and tostring(plugin.spec.version) or 'default branch'
      local line = ('  %-3s %-' .. name_width .. 's %-12s %s'):format(M.selected[name] and '[x]' or '[ ]', label, state, (plugin.rev or '?'):sub(1, 8))
      if not compact then line = line .. '  ' .. tracking end
      lines[#lines + 1] = line
      M.rows[#lines] = plugin
      highlights[#highlights + 1] = { #lines - 1, group }
    end
  end
  if not next(M.rows) then lines[#lines + 1] = '  No matching plugins. Clear the filter with /.' end
  vim.bo[M.buf].modifiable = true
  api.nvim_buf_set_lines(M.buf, 0, -1, false, lines)
  api.nvim_buf_clear_namespace(M.buf, namespace, 0, -1)
  for _, row in ipairs({ 0, 6 }) do
    api.nvim_buf_set_extmark(M.buf, namespace, row, 0, { end_col = #lines[row + 1], hl_group = row == 0 and 'Title' or 'Comment' })
  end
  for _, item in ipairs(highlights) do
    local start = 7 + name_width + 1
    api.nvim_buf_set_extmark(M.buf, namespace, item[1], start, { end_col = start + 12, hl_group = item[2] })
  end
  vim.bo[M.buf].modifiable = false
end

local function details()
  local plugin = current()
  if not plugin then return end
  local providers = require('utils.pack.health').providers(plugin)
  local lines = {
    plugin.spec.name, '',
    'Source: ' .. plugin.spec.src,
    'Path: ' .. plugin.path,
    'Revision: ' .. (plugin.rev or 'unknown'),
    'Tracking: ' .. (plugin.spec.version and tostring(plugin.spec.version) or 'default branch'),
    'Active: ' .. tostring(plugin.active),
    'Build hook: ' .. tostring(vim.tbl_get(plugin.spec, 'data', 'build') ~= nil),
    'Health providers: ' .. (#providers > 0 and table.concat(providers, ', ') or 'none; package integrity is still checked'),
  }
  if manager.build_errors[plugin.spec.name] then
    lines[#lines + 1] = 'Build error: ' .. manager.build_errors[plugin.spec.name]
  end
  if plugin.active then
    lines[#lines + 1] = ''
    lines[#lines + 1] = 'To uninstall permanently: remove the vim.pack.add declaration and setup/callers, restart, then :Pack clean.'
  end
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.cmd('botright split')
  api.nvim_win_set_buf(0, buf)
  api.nvim_win_set_height(0, math.min(#lines, math.max(4, math.floor(vim.o.lines / 2))))
  vim.bo[buf].bufhidden, vim.bo[buf].modifiable = 'wipe', false
  vim.wo.wrap, vim.wo.number, vim.wo.relativenumber = true, false, false
  vim.keymap.set('n', 'q', '<cmd>close<cr>', { buffer = buf })
end

function M.open()
  if M.buf and api.nvim_buf_is_valid(M.buf) then
    local win = vim.fn.bufwinid(M.buf)
    if win ~= -1 then
      vim.fn.win_gotoid(win)
      M.render()
      return
    end
  else
    M.buf = api.nvim_create_buf(false, true)
    api.nvim_buf_set_name(M.buf, 'pack://plugins')
    vim.bo[M.buf].buftype, vim.bo[M.buf].bufhidden = 'nofile', 'hide'
    vim.bo[M.buf].swapfile = false
    local function bind(key, callback)
      vim.keymap.set('n', key, callback, { buffer = M.buf, silent = true, nowait = true })
    end
    bind('<Space>', function()
      local plugin = current()
      if not plugin then return end
      local name = plugin.spec.name
      M.selected[name] = not M.selected[name] or nil
      M.render()
    end)
    bind('a', function()
      local all_selected = true
      for _, plugin in pairs(M.rows) do
        if not M.selected[plugin.spec.name] then all_selected = false; break end
      end
      for _, plugin in pairs(M.rows) do M.selected[plugin.spec.name] = not all_selected or nil end
      M.render()
    end)
    bind('/', function()
      vim.ui.input({ prompt = 'Plugin filter: ', default = M.filter }, function(value)
        if value == nil then return end
        M.filter = value
        M.render()
        local win = vim.fn.bufwinid(M.buf)
        if win ~= -1 then api.nvim_win_set_cursor(win, { math.min(header_lines + 1, api.nvim_buf_line_count(M.buf)), 0 }) end
      end)
    end)
    bind('r', M.render)
    bind('<Enter>', details)
    bind('u', function() local names = targets(); if names then manager.update(names) end end)
    bind('U', function() manager.update() end)
    bind('d', function() local names = targets(); if names then manager.delete(names) end end)
    bind('D', function() local names = targets(); if names then manager.delete(names, true) end end)
    bind('x', manager.clean)
    bind('h', function() local names = targets(); if names then manager.health(names) end end)
    bind('H', function() manager.health() end)
    bind('b', function() local names = targets(); if names then manager.rebuild(names) end end)
    bind('q', function() vim.cmd.close() end)
    bind('<Esc>', function() vim.cmd.close() end)
  end
  vim.cmd.tabnew()
  api.nvim_win_set_buf(0, M.buf)
  vim.wo.number, vim.wo.relativenumber, vim.wo.wrap = false, false, false
  vim.wo.signcolumn, vim.wo.foldcolumn, vim.wo.cursorline = 'no', '0', true
  vim.wo.scrolloff, vim.wo.foldenable = 0, false
  M.render()
  api.nvim_win_set_cursor(0, { math.min(header_lines + 1, api.nvim_buf_line_count(M.buf)), 0 })
end

api.nvim_create_autocmd('VimResized', {
  group = api.nvim_create_augroup('NativePackageUI', { clear = true }),
  callback = M.render,
})

return M
