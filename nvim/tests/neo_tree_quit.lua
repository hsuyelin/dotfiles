-- Run each case: NEOTREE_QUIT_CASE=named|unnamed|clean nvim --headless -u NONE -i NONE -l nvim/tests/neo_tree_quit.lua
local api = vim.api
local case = assert(vim.env.NEOTREE_QUIT_CASE, 'Set NEOTREE_QUIT_CASE to named, unnamed, or clean')
assert(case == 'named' or case == 'unnamed' or case == 'clean', 'Unknown regression case')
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

local function drain()
  vim.wait(300)
  assert(vim.v.errmsg == '', vim.v.errmsg)
end

local ok, err = xpcall(function()
  if case ~= 'unnamed' then vim.cmd.edit(vim.fn.fnameescape(file)) end
  local editor, buf = api.nvim_get_current_win(), api.nvim_get_current_buf()
  if case ~= 'clean' then
    api.nvim_buf_set_lines(buf, 0, -1, false, { 'unsaved changes' })
  end
  vim.v.errmsg = ''
  require('neo-tree.command').execute({ action = 'show', dir = root })
  drain()
  local tree
  for _, win in ipairs(api.nvim_list_wins()) do
    if vim.bo[api.nvim_win_get_buf(win)].filetype == 'neo-tree' then tree = win end
  end
  assert(tree and tree ~= editor, 'Neo-tree did not open beside the editor')
  api.nvim_win_close(editor, false)
  drain()
  assert(api.nvim_win_is_valid(tree), 'Closing the editor unexpectedly closed the tree')
  assert(vim.deep_equal(vim.fn.readfile(file), { 'saved' }), 'Closing an editor wrote to disk')

  if case ~= 'clean' then
    assert(vim.bo[buf].modified, 'Unsaved changes lost their modified state')
    assert(vim.deep_equal(api.nvim_buf_get_lines(buf, 0, -1, false), { 'unsaved changes' }),
      'Closing the editor discarded unsaved content')
    assert(#vim.fn.win_findbuf(buf) == 0, 'Dirty buffer was not hidden')
    local quit_ok, quit_err = pcall(vim.cmd, 'quit')
    assert(not quit_ok and (quit_err:match('E37:') or quit_err:match('E162:')),
      'Manual quit did not protect the hidden modified buffer')
    vim.v.errmsg = ''
  end

  vim.cmd.vsplit()
  local next_editor = api.nvim_get_current_win()
  api.nvim_win_set_buf(next_editor, buf)
  api.nvim_buf_set_lines(buf, 0, -1, false, { 'new edits' })
  drain()
  assert(api.nvim_win_is_valid(next_editor), 'A delayed quit closed the new editor')
  assert(vim.bo.modified and api.nvim_get_current_line() == 'new edits',
    'Reopened editor lost its changes')
  io.stdout:write('PASS: ' .. case .. ' editor close stays open, preserves data, and allows further editing\n')
end, debug.traceback)

vim.fn.delete(root, 'rf')
if not ok then
  io.stderr:write(err .. '\n')
  vim.cmd('cquit!')
end
vim.cmd('qa!')
