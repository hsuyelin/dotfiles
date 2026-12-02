-- Real local Git repositories; isolated XDG homes are supplied by pack_manager.sh.
local api = vim.api
local root = assert(vim.env.DOTFILES)
vim.opt.runtimepath:prepend(root .. '/nvim')
local manager = require('utils.pack_manager')
local notifications = {}
vim.notify = function(message) notifications[#notifications + 1] = message end
local function equal(actual, expected)
  assert(vim.deep_equal(actual, expected), vim.inspect({ actual = actual, expected = expected }))
end
local directory = assert(vim.env.PACK_TEST_ROOT)
local remote = directory .. '/remote'
vim.fn.mkdir(remote .. '/lua/actual_provider', 'p')
vim.fn.writefile({ 'return { check = function() vim.health.ok("Fixture provider executed") end }' }, remote .. '/lua/actual_provider/health.lua')
local function git(...)
  local result = vim.system({ 'git', '-C', remote, ... }, { text = true }):wait(2000)
  assert(result.code == 0, result.stderr)
  return vim.trim(result.stdout)
end
git('init', '-b', 'main')
git('config', 'user.name', 'Package Fixture')
git('config', 'user.email', 'fixture@example.invalid')
local function revision(content)
  vim.fn.writefile({ content }, remote .. '/version.txt')
  git('add', '.')
  git('commit', '-m', content)
  return git('rev-parse', 'HEAD')
end
local first = revision('first')
vim.pack.add({ { src = remote, name = 'one' }, { src = remote, name = 'two' } }, { confirm = false, load = false })
local second = revision('second')
assert(manager.update({ 'one' }, true))
equal(vim.pack.get({ 'one' }, { info = false })[1].rev, second)
equal(vim.pack.get({ 'two' }, { info = false })[1].rev, first)
assert(manager.update({ 'one', 'two' }, true))
equal(vim.pack.get({ 'two' }, { info = false })[1].rev, second)
assert(not manager.update({ 'unknown' }, true))
local third = revision('third')
assert(manager.update({ 'one' }, false))
assert(manager.preview)
equal(vim.pack.get({ 'one' }, { info = false })[1].rev, second)
assert(not manager.update({ 'two' }, true))
vim.cmd.close()
vim.wait(100, function() return manager.preview == nil end)
equal(vim.pack.get({ 'one' }, { info = false })[1].rev, second)
assert(manager.update({ 'one' }, false))
vim.cmd.write()
vim.wait(100, function() return manager.preview == nil end)
equal(vim.pack.get({ 'one' }, { info = false })[1].rev, third)

local reporter = vim.health.error
assert(manager.health({ 'one' }))
local report = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
assert(report:find('1 package(s) inspected', 1, true))
assert(report:find('Fixture provider executed', 1, true))
assert(not report:find('two:', 1, true))
equal(vim.health.error, reporter)
assert(manager.health({ 'one', 'two' }))
report = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
assert(report:find('2 package(s) inspected', 1, true))
equal(vim.health.error, reporter)

local ui = require('utils.pack.ui')
ui.open()
local row = api.nvim_win_get_cursor(0)[1]
assert(ui.rows[row])
api.nvim_feedkeys(vim.keycode('<Space>'), 'mx', false)
assert(ui.selected[ui.rows[row].spec.name])
ui.filter = 'no-match'
ui.render()
assert(not next(ui.rows))
ui.filter = ''
ui.render()
local tabs = #api.nvim_list_tabpages()
ui.open()
equal(#api.nvim_list_tabpages(), tabs)
assert(vim.tbl_contains(manager.complete('up', 'Pack up'), 'update'))
assert(vim.tbl_contains(manager.complete('on', 'Pack update on'), 'one'))

local plugin = { spec = { name = 'build-fixture', data = { build = { 'sh', '-c', 'exit 7' } } }, path = directory }
assert(not manager.build(plugin))
assert(manager.build_errors['build-fixture'])
plugin.spec.data.build = { 'sh', '-c', 'printf built > built.txt' }
assert(manager.build(plugin))
assert(vim.fn.filereadable(directory .. '/built.txt') == 1)
assert(not manager.build_errors['build-fixture'])
plugin.spec.data.build = function() error('custom build failed') end
assert(not manager.build(plugin))
assert(manager.build_errors['build-fixture']:find('custom build failed', 1, true))

manager.delete({ 'one' })
equal(#manager.list(), 2)
vim.ui.select = function(_, _, callback) callback('Cancel') end
manager.delete({ 'one' }, true)
equal(#manager.list(), 2)
vim.ui.select = function(_, _, callback) callback('Delete') end
manager.delete({ 'one', 'two' }, true)
equal(#manager.list(), 0)
local lock_path = vim.fn.stdpath('config') .. '/nvim-pack-lock.json'
local lock = vim.json.decode(table.concat(vim.fn.readfile(lock_path), '\n'))
equal(lock.plugins, vim.empty_dict())

-- A fresh session has no declarations for these packages: clean must remove both.
vim.pack.add({ { src = remote, name = 'orphan-one' }, { src = remote, name = 'orphan-two' } }, { confirm = false, load = false })
local script = directory .. '/clean.lua'
vim.fn.writefile(vim.split(string.format([[
vim.opt.runtimepath:prepend(%q)
local manager = require('utils.pack_manager')
assert(#manager.list() == 2 and not manager.list()[1].active)
vim.ui.select = function(_, _, callback) callback('Delete') end
manager.clean()
assert(#manager.list() == 0)
vim.cmd('qa!')
]], root .. '/nvim'), '\n'), script)
local child = vim.system({ vim.v.progpath, '--headless', '-u', 'NONE', '-i', 'NONE', '-l', script }, { text = true }):wait(10000)
assert(child.code == 0, child.stderr)
assert(not manager.busy)
print('PASS: single/batch updates and health; review apply/cancel; overlapping operations; unknown targets; real UI selection/filter/reuse; build failures/retry; active deletion guard and cancellation; batch delete/clean and lock removal')
vim.cmd('qa!')
