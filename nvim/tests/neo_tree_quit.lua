-- Run each case: NEOTREE_QUIT_CASE=clean|closed|named|unnamed nvim --headless -u NONE -i NONE -l nvim/tests/neo_tree_quit.lua
local api = vim.api
local case = assert(vim.env.NEOTREE_QUIT_CASE, 'Set NEOTREE_QUIT_CASE')
assert(vim.tbl_contains({ 'clean', 'closed', 'named', 'unnamed' }, case), 'Unknown case')
local root = vim.fn.tempname()
vim.fn.mkdir(root, 'p')
local file = root .. '/edited.txt'
vim.fn.writefile({ 'saved' }, file)
vim.opt.rtp:prepend(vim.fn.getcwd() .. '/nvim')
vim.opt.packpath:append(vim.fn.stdpath('data') .. '/site')
vim.cmd.runtime('plugin/netrwPlugin.vim')
for _, plugin in ipairs({ 'plenary.nvim', 'nui.nvim', 'nvim-web-devicons' }) do
  vim.cmd.packadd(plugin)
end
require('plugins.neo-tree')
vim.o.hidden = true
vim.o.swapfile = false

local function run()
  vim.cmd.edit(vim.fn.fnameescape(file))
  local editor = api.nvim_get_current_win()
  if case ~= 'clean' then
    local closed = root .. '/closed.txt'
    vim.fn.writefile({ 'closed' }, closed)
    vim.cmd.edit(vim.fn.fnameescape(closed))
    local buf = api.nvim_get_current_buf()
    require('utils.bufdelete').delete()
    assert(not vim.bo[buf].buflisted, 'Buffer was not closed')
    vim.cmd.edit(vim.fn.fnameescape(file))
  end
  require('neo-tree.command').execute({ action = 'show', dir = root })
  vim.wait(200)
  api.nvim_set_current_win(editor)
  api.nvim_buf_set_lines(0, 0, -1, false, { 'written by wq' })

  local dirty
  if case == 'named' or case == 'unnamed' then
    dirty = api.nvim_create_buf(true, false)
    if case ~= 'unnamed' then api.nvim_buf_set_name(dirty, root .. '/hidden.txt') end
    -- Neo-tree checks buffers first. A later WinClosed handler modifies one
    -- before its scheduled quit, reproducing the stale-state E37/E162 path.
    api.nvim_create_autocmd('WinClosed', {
      pattern = tostring(editor), once = true,
      callback = function()
        api.nvim_buf_set_lines(dirty, 0, -1, false, { 'keep unsaved changes' })
      end,
    })
  end

  local should_exit = case == 'clean' or case == 'closed'
  local completed = false
  local function finish()
    assert(vim.deep_equal(vim.fn.readfile(file), { 'written by wq' }), 'wq did not save the file')
    vim.fn.delete(root, 'rf')
    completed = true
    io.stdout:write('PASS: ' .. case .. '\n')
    io.stdout:flush()
  end
  if should_exit then
    api.nvim_create_autocmd('VimLeavePre', { once = true, callback = finish })
  end
  vim.v.errmsg = ''
  vim.cmd.wq()
  vim.wait(300)
  if should_exit then error('Automatic quit did not exit') end
  assert(not completed, 'Unexpected exit')
  assert(vim.bo[dirty].modified, 'Delayed quit discarded unsaved changes')
  assert(vim.deep_equal(api.nvim_buf_get_lines(dirty, 0, -1, false), { 'keep unsaved changes' }),
    'Delayed quit changed unsaved content')
  local messages = api.nvim_exec2('messages', { output = true }).output
  assert(not messages:match('vim.schedule callback') and not messages:match('stack traceback'), messages)
  local ok, err = pcall(vim.cmd, 'quitall')
  assert(not ok and (err:match('E37:') or err:match('E162:')), 'Manual quit lost unsaved protection')
  finish()
end

local ok, err = xpcall(run, debug.traceback)
if not ok then
  vim.fn.delete(root, 'rf')
  io.stderr:write(err .. '\n')
  vim.cmd('cquit!')
end
vim.cmd('qa!')
