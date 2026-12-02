local M = { selected = {}, rows = {}, filter = '', view = 'all', windows = {}, buffers = {} }
local api = vim.api
local manager = require('utils.pack_manager')
local ns = api.nvim_create_namespace('NativePackageUI')
local views = { 'all', 'updates', 'errors', 'unused' }
local labels = { all = 'All', updates = 'Updates', errors = 'Errors', unused = 'Unused' }
local geometry

local function valid(win) return win and api.nvim_win_is_valid(win) end
local function clean(text) return tostring(text or ''):gsub('[%z\1-\8\11\12\14-\31\127]', '') end
local function fit(text, width)
  text = clean(text):gsub('\n', ' ')
  if vim.fn.strdisplaywidth(text) <= width then return text end
  local length = vim.fn.strchars(text)
  while length > 0 and vim.fn.strdisplaywidth(vim.fn.strcharpart(text, 0, length)) > width - 1 do length = length - 1 end
  return vim.fn.strcharpart(text, 0, length) .. '…'
end
local function pad(text, width)
  text = fit(text, width)
  return text .. string.rep(' ', math.max(0, width - vim.fn.strdisplaywidth(text)))
end

local function highlights()
  local function hl(name) return api.nvim_get_hl(0, { name = name, link = false }) end
  local normal, float = hl('Normal'), hl('NormalFloat')
  local light = vim.o.background == 'light'
  local bg = float.bg or normal.bg or (light and 0xeff1f5 or 0x1e1e2e)
  local fg = normal.fg or (light and 0x4c4f69 or 0xcdd6f4)
  api.nvim_set_hl(0, 'PackNormal', { fg = fg, bg = bg })
  api.nvim_set_hl(0, 'PackMuted', { fg = hl('Comment').fg or fg, bg = bg, italic = false })
  api.nvim_set_hl(0, 'PackTitle', { fg = hl('Function').fg or fg, bg = bg, bold = true })
  api.nvim_set_hl(0, 'PackBorder', { fg = hl('FloatBorder').fg or hl('Comment').fg or fg, bg = bg })
  api.nvim_set_hl(0, 'PackSelected', { fg = fg, bg = hl('Visual').bg or (light and 0xdce0e8 or 0x313244) })
  api.nvim_set_hl(0, 'PackCursor', { bg = hl('CursorLine').bg or (light and 0xe6e9ef or 0x252537) })
  for name, source in pairs({ PackGood = 'DiagnosticOk', PackWarn = 'DiagnosticWarn', PackError = 'DiagnosticError', PackInfo = 'DiagnosticInfo' }) do
    api.nvim_set_hl(0, name, { fg = hl(source).fg or fg, bg = bg, bold = name == 'PackError' })
  end
end

local function write(buf, lines, marks)
  if not buf or not api.nvim_buf_is_valid(buf) then return end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, mark in ipairs(marks or {}) do
    local line = lines[mark[1] + 1]
    if line then
      local start = math.min(mark[2] or 0, #line)
      api.nvim_buf_set_extmark(buf, ns, mark[1], start, {
        end_col = math.max(start, math.min(mark[3] or #line, #line)), hl_group = mark[4],
      })
    end
  end
  vim.bo[buf].modifiable = false
end

local function result(plugin) return (manager.results or {})[plugin.spec.name] end
local function status(plugin)
  local name, r = plugin.spec.name, result(plugin)
  if manager.build_errors[name] or r and r.status == 'error' then return 'Failed', 'PackError', 'errors' end
  if r then
    local states = {
      checking = { 'Checking…', 'PackInfo', 'working' }, building = { 'Building…', 'PackInfo', 'working' },
      update = { 'Update available', 'PackWarn', 'updates' }, current = { 'Up to date', 'PackGood', 'installed' },
      updated = { 'Updated · restart', 'PackGood', 'installed' }, built = { 'Built', 'PackGood', 'installed' },
      cancelled = { 'Cancelled', 'PackMuted', 'installed' },
    }
    if states[r.status] then return unpack(states[r.status]) end
  end
  if manager.changed[name] then return 'Restart needed', 'PackWarn', 'installed' end
  if not plugin.active then return 'Unused', 'PackWarn', 'unused' end
  return 'Not checked', 'PackMuted', 'installed'
end

local function current()
  if valid(M.windows.list) then return M.rows[api.nvim_win_get_cursor(M.windows.list)[1]] end
end
local function targets(all)
  local names = {}
  for _, plugin in ipairs(manager.list()) do
    if all or M.selected[plugin.spec.name] then names[#names + 1] = plugin.spec.name end
  end
  if #names == 0 and not all then local plugin = current(); if plugin then names[1] = plugin.spec.name end end
  if #names == 0 then vim.notify('Choose a plugin row first', vim.log.levels.WARN); return end
  return names
end

function M.close()
  local wins = M.windows
  M.windows = {}
  for _, name in ipairs({ 'detail', 'list', 'frame' }) do if valid(wins[name]) then api.nvim_win_close(wins[name], true) end end
  M.detail = nil
end

local function configure(win, list)
  vim.wo[win].winhl = 'Normal:PackNormal,NormalNC:PackNormal,NormalFloat:PackNormal,FloatBorder:PackBorder,FloatTitle:PackTitle,CursorLine:PackCursor,EndOfBuffer:PackNormal'
  vim.wo[win].winblend, vim.wo[win].number, vim.wo[win].relativenumber = 0, false, false
  vim.wo[win].signcolumn, vim.wo[win].foldcolumn = 'no', '0'
  vim.wo[win].foldenable, vim.wo[win].wrap = false, false
  vim.wo[win].scrolloff, vim.wo[win].winbar = 0, ''
  vim.wo[win].cursorline = list == true
end

local function layout()
  local width = math.max(1, math.min(116, vim.o.columns - 4))
  local height = math.max(1, math.min(42, vim.o.lines - vim.o.cmdheight - 4))
  local row = math.max(0, math.floor((vim.o.lines - vim.o.cmdheight - height - 2) / 2))
  local col = math.max(0, math.floor((vim.o.columns - width - 2) / 2))
  local chrome = height >= 14 and 6 or 4
  local footer = height >= 14 and 3 or 2
  geometry = { width = width, height = height, row = row, col = col, chrome = chrome, body = math.max(1, height - chrome - footer) }
  local config = { relative = 'editor', row = row, col = col, width = width, height = height, style = 'minimal', border = 'rounded', zindex = 60, title = ' Packages ', title_pos = 'left', focusable = false }
  if valid(M.windows.frame) then api.nvim_win_set_config(M.windows.frame, config)
  else M.windows.frame = api.nvim_open_win(M.buffers.frame, false, config); configure(M.windows.frame) end
  local body = { relative = 'editor', row = row + chrome + 1, col = col + 2, width = math.max(1, width - 2), height = geometry.body, style = 'minimal', border = 'none', zindex = 61 }
  if valid(M.windows.list) then api.nvim_win_set_config(M.windows.list, body)
  else M.windows.list = api.nvim_open_win(M.buf, true, body); configure(M.windows.list, true) end
  if valid(M.windows.detail) then
    body.zindex = 62
    api.nvim_win_set_config(M.windows.detail, body)
    vim.wo[M.windows.detail].wrap = true
  end
end

local function revision(plugin)
  local r = result(plugin)
  local head = (plugin.rev or '?'):sub(1, 8)
  if r and r.target and r.target ~= plugin.rev then return head .. ' → ' .. r.target:sub(1, 8) end
  return head
end

function M.render()
  if not valid(M.windows.frame) or not valid(M.windows.list) then return end
  local old = current()
  local oldname = old and old.spec.name
  local cursor = api.nvim_win_get_cursor(M.windows.list)
  local plugins, counts = manager.list(), { updates = 0, errors = 0, unused = 0, selected = 0, checked = 0 }
  local groups = { errors = {}, working = {}, updates = {}, unused = {}, installed = {} }
  local known = {}
  for _, plugin in ipairs(plugins) do
    local name = plugin.spec.name
    known[name] = true
    local _, _, group = status(plugin)
    if group == 'errors' then counts.errors = counts.errors + 1 end
    if group == 'updates' then counts.updates = counts.updates + 1 end
    if not plugin.active then counts.unused = counts.unused + 1 end
    if result(plugin) and result(plugin).checked_at then counts.checked = counts.checked + 1 end
    if M.selected[name] then counts.selected = counts.selected + 1 end
    local visible = M.view == 'all' or M.view == 'updates' and group == 'updates'
      or M.view == 'errors' and group == 'errors' or M.view == 'unused' and not plugin.active
    if visible and (M.filter == '' or name:lower():find(M.filter:lower(), 1, true)) then
      groups[group][#groups[group] + 1] = plugin
    end
  end
  for name in pairs(M.selected) do if not known[name] then M.selected[name] = nil end end
  local width = geometry.width
  local chrome = {}
  for i = 1, geometry.height do chrome[i] = '' end
  chrome[1] = fit(('  %d plugins    %d updates    %d errors%s'):format(#plugins, counts.updates, counts.errors,
    counts.selected > 0 and ('    ' .. counts.selected .. ' selected') or ''), width - 1)
  local tabs = {}
  for i, view in ipairs(views) do
    local label = width < 60 and ({ all = 'All', updates = 'Upd', errors = 'Err', unused = 'Unused' })[view] or labels[view]
    tabs[#tabs + 1] = ('%d%s%s'):format(i, M.view == view and '[' or ' ', label .. (M.view == view and ']' or ''))
  end
  chrome[2] = fit('  ' .. table.concat(tabs, '   '), width - 1)
  chrome[3] = string.rep('─', math.max(0, width))
  if geometry.chrome == 6 then
    chrome[4] = fit('  c Check    u Update    h Health    <Space> Select    ? Help', width - 1)
    chrome[5] = fit(M.filter ~= '' and ('  Search: ' .. M.filter) or ('  ' .. counts.checked .. '/' .. #plugins .. ' checked · C checks all plugins without installing updates'), width - 1)
    chrome[6] = string.rep('─', math.max(0, width))
  else
    chrome[4] = fit('  c/C check  u update  ? help', width - 1)
  end
  local operation = manager.operation
  local message = 'Not checked yet. Press C to check all plugins.'
  if operation then
    if manager.preview and not manager.busy then
      message = 'Review pending · :write apply / :quit cancel'
    elseif operation.running then
      message = ('%s  %d/%d  (%d%%)'):format(operation.action, operation.done or 0, operation.total or 0,
        (operation.total or 0) > 0 and math.floor((operation.done or 0) / operation.total * 100) or 0)
    else
      message = operation.message or (operation.action .. ' complete · ' .. (operation.failed or 0) .. ' failed')
    end
  end
  chrome[geometry.height - 1] = fit('  ' .. message, width - 1)
  local controls = width < 60 and '  q close  ? help  Enter details' or '  q close   Enter details   / search   L log'
  chrome[geometry.height] = fit(controls .. (manager.busy and '   · background work' or ''), width - 1)
  local cm = { { 0, 0, nil, 'PackTitle' }, { 1, 0, nil, 'PackInfo' }, { geometry.height - 2, 0, nil, operation and (operation.failed or 0) > 0 and 'PackError' or 'PackInfo' }, { geometry.height - 1, 0, nil, 'PackMuted' } }
  if geometry.chrome == 6 then cm[#cm + 1] = { 4, 0, nil, 'PackMuted' } end
  write(M.buffers.frame, chrome, cm)

  local lines, marks, rows = {}, {}, {}
  local available = geometry.width - 4
  local wide = available >= 80
  local name_width = math.max(8, available - (wide and 51 or (available < 50 and 18 or 25)))
  local section_names = { errors = 'Needs attention', working = 'In progress', updates = 'Updates available', unused = 'Unused plugins', installed = 'Installed' }
  local order = { 'errors', 'working', 'updates', 'unused', 'installed' }
  local focused
  for _, group in ipairs(order) do
    if #groups[group] > 0 then
      if #lines > 0 then lines[#lines + 1] = '' end
      lines[#lines + 1] = '  ' .. section_names[group] .. '  (' .. #groups[group] .. ')'
      marks[#marks + 1] = { #lines - 1, 0, nil, group == 'errors' and 'PackError' or group == 'updates' and 'PackWarn' or 'PackTitle' }
      for _, plugin in ipairs(groups[group]) do
        local state, color = status(plugin)
        if available < 50 then
          state = ({ ['Update available'] = 'Update', ['Updated · restart'] = 'Updated', ['Restart needed'] = 'Restart', ['Not checked'] = 'Unchecked' })[state] or state
        end
        local name = plugin.spec.name
        local prefix = M.selected[name] and '[x] ' or '[ ] '
        local text = '  ' .. prefix .. pad(name, name_width) .. '  ' .. (wide and pad(state, 17) or state)
        if wide then text = text .. '  ' .. revision(plugin) end
        lines[#lines + 1] = fit(text, available)
        rows[#lines] = plugin
        if name == oldname then focused = #lines end
        if M.selected[name] then marks[#marks + 1] = { #lines - 1, 0, nil, 'PackSelected' } end
        local start = #'  ' + #prefix + #pad(name, name_width) + 2
        marks[#marks + 1] = { #lines - 1, start, math.min(start + #state, #lines[#lines]), color }
      end
    end
  end
  if #lines == 0 then
    lines = { '', '  No plugins in this view.', '', M.filter ~= '' and '  Press / and clear the search to see more.' or '  Press 1 for all plugins, or C to check for updates.' }
    marks = { { 1, 0, nil, 'PackTitle' }, { 3, 0, nil, 'PackMuted' } }
  end
  M.rows = rows
  write(M.buf, lines, marks)
  if not focused then
    local nearest, distance
    for row in pairs(rows) do
      local d = math.abs(row - cursor[1])
      if not distance or d < distance then nearest, distance = row, d end
    end
    focused = nearest or math.min(cursor[1], #lines)
  end
  api.nvim_win_set_cursor(M.windows.list, { math.max(1, focused), 0 })
end

local function show_detail(lines)
  if valid(M.windows.detail) then api.nvim_win_close(M.windows.detail, true) end
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden, vim.bo[buf].swapfile = 'wipe', false
  local g = geometry
  M.windows.detail = api.nvim_open_win(buf, true, { relative = 'editor', row = g.row + g.chrome + 1, col = g.col + 2,
    width = math.max(1, g.width - 2), height = g.body, style = 'minimal', border = 'none', zindex = 62 })
  configure(M.windows.detail)
  vim.wo[M.windows.detail].wrap = true
  local safe = {}
  for _, text in ipairs(lines) do
    for _, line in ipairs(vim.split(clean(text), '\n', { plain = true })) do safe[#safe + 1] = '  ' .. line end
  end
  write(buf, safe, { { 0, 0, nil, 'PackTitle' } })
  local function back()
    if valid(M.windows.detail) then api.nvim_win_close(M.windows.detail, true) end
    M.windows.detail = nil
    if valid(M.windows.list) then api.nvim_set_current_win(M.windows.list) end
  end
  vim.keymap.set('n', 'q', back, { buffer = buf, nowait = true })
  vim.keymap.set('n', '<Esc>', back, { buffer = buf, nowait = true })
  vim.keymap.set('n', '<BS>', back, { buffer = buf, nowait = true })
end

local function details()
  local plugin = current()
  if not plugin then return end
  local r = result(plugin) or {}
  local state = status(plugin)
  local providers = require('utils.pack.health').providers(plugin)
  local lines = { plugin.spec.name, '', 'Status      ' .. state, 'Installed   ' .. (plugin.rev or '?'),
    'Target      ' .. (r.target or 'Check for updates to resolve'),
    'Tracking    ' .. (plugin.spec.version and tostring(plugin.spec.version) or 'Repository default branch'),
    'Source      ' .. plugin.spec.src, 'Directory   ' .. plugin.path,
    'Build hook  ' .. (vim.tbl_get(plugin.spec, 'data', 'build') and 'Available · press b to rebuild' or 'Not required'),
    'Health      ' .. (#providers > 0 and table.concat(providers, ', ') or 'Package integrity only') }
  if r.checked_at then lines[#lines + 1] = 'Checked     ' .. os.date('%H:%M:%S', r.checked_at) end
  if r.message then lines[#lines + 1] = ''; lines[#lines + 1] = r.message end
  local error = manager.build_errors[plugin.spec.name] or r.error
  if error then lines[#lines + 1] = ''; lines[#lines + 1] = 'Error details'; lines[#lines + 1] = error end
  if plugin.active then lines[#lines + 1] = ''; lines[#lines + 1] = 'Permanent uninstall: remove the declaration and setup, restart, then clean unused plugins.' end
  lines[#lines + 1] = ''; lines[#lines + 1] = 'q / Esc back to packages'
  show_detail(lines)
end

local function help()
  show_detail({ 'Package controls', '', 'Check updates', 'c  Check selected plugins or the current row', 'C  Check all plugins; no checkout or lock changes', '',
    'Apply updates', 'u  Update selected plugins or the current row', 'U  Update all plugins', ':write applies the native review; :quit cancels', '',
    'Navigate', '1 All · 2 Updates · 3 Errors · 4 Unused', '<Tab> cycle views · / search · r refresh', '<Space> toggle selection · a select/unselect this view', 'Enter details · L persistent operation log', '',
    'Maintain', 'h/H health selected/all · b rebuild', 'd delete unused selection · x clean unused', 'D explicitly force-delete configured packages (confirmation)', '',
    'Close', 'q/Esc closes the panel. Running checks continue in the background.' })
end

function M.open()
  if valid(M.windows.list) then api.nvim_set_current_win(M.windows.list); M.render(); return end
  highlights()
  M.buffers.frame = api.nvim_create_buf(false, true)
  vim.bo[M.buffers.frame].bufhidden, vim.bo[M.buffers.frame].swapfile = 'wipe', false
  M.buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_name(M.buf, 'pack://plugins')
  vim.bo[M.buf].buftype, vim.bo[M.buf].bufhidden, vim.bo[M.buf].swapfile = 'nofile', 'wipe', false
  local function bind(key, action) vim.keymap.set('n', key, action, { buffer = M.buf, silent = true, nowait = true }) end
  local function action(fn) return function() local names = targets(); if names then fn(names) end end end
  bind('<Space>', function() local p = current(); if p then local name = p.spec.name; M.selected[name] = not M.selected[name] or nil; M.render() end end)
  bind('a', function()
    local all = true
    for _, p in pairs(M.rows) do if not M.selected[p.spec.name] then all = false; break end end
    for _, p in pairs(M.rows) do M.selected[p.spec.name] = not all or nil end
    M.render()
  end)
  bind('/', function()
    vim.ui.input({ prompt = 'Find plugin: ', default = M.filter }, function(value)
      if value ~= nil then
        M.filter = value
        if valid(M.windows.list) then api.nvim_win_set_cursor(M.windows.list, { 1, 0 }) end
        M.render()
        if valid(M.windows.list) then api.nvim_win_call(M.windows.list, function() vim.fn.winrestview({ topline = 1 }) end) end
      end
    end)
  end)
  local function switch_view(view)
    M.view = view
    api.nvim_win_set_cursor(M.windows.list, { 1, 0 })
    M.render()
    api.nvim_win_call(M.windows.list, function() vim.fn.winrestview({ topline = 1 }) end)
  end
  for i, view in ipairs(views) do bind(tostring(i), function() switch_view(view) end) end
  bind('<Tab>', function() switch_view(views[(vim.fn.index(views, M.view) + 1) % #views + 1]) end)
  bind('c', action(manager.check)); bind('C', function() manager.check() end)
  bind('u', action(manager.update)); bind('U', function() manager.update() end)
  bind('d', action(manager.delete)); bind('D', action(function(names) manager.delete(names, true) end))
  bind('x', manager.clean); bind('h', action(manager.health)); bind('H', function() manager.health() end)
  bind('b', action(manager.rebuild)); bind('r', M.render); bind('<Enter>', details); bind('?', help)
  bind('L', function() manager.log() end); bind('q', M.close); bind('<Esc>', M.close)
  layout(); M.render()
  api.nvim_create_autocmd('WinClosed', { pattern = tostring(M.windows.list), once = true, callback = function()
    if valid(M.windows.frame) then vim.schedule(M.close) end
  end })
end

api.nvim_create_autocmd('VimResized', { group = api.nvim_create_augroup('NativePackageUI', { clear = true }), callback = function()
  if valid(M.windows.list) then layout(); M.render() end
end })
api.nvim_create_autocmd('ColorScheme', { group = 'NativePackageUI', callback = function()
  if valid(M.windows.list) then highlights(); M.render() end
end })

return M
