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
local function checked(names, opts)
  assert(manager.check(names, opts))
  assert(not manager.check(names, opts), 'Concurrent checks must be rejected')
  assert(vim.wait(10000, function() return not manager.busy end, 5), 'Update check timed out')
end
local lock_path = vim.fn.stdpath('config') .. '/nvim-pack-lock.json'
local lock_before = vim.fn.readfile(lock_path)
local buffer_before = api.nvim_get_current_buf()
checked({ 'one', 'two' })
equal(manager.results.one.status, 'update')
equal(manager.results.one.current, first)
equal(manager.results.one.target, second)
equal(vim.pack.get({ 'one' }, { info = false })[1].rev, first)
equal(vim.fn.readfile(lock_path), lock_before)
equal(api.nvim_get_current_buf(), buffer_before)
assert(not manager.preview, 'Checking must not open an update review')
assert(manager.operation.done == 2 and manager.operation.failed == 0)
assert(not manager.check({ 'unknown' }), 'Invalid check targets must be rejected')
assert(manager.update({ 'one' }, true))
equal(vim.pack.get({ 'one' }, { info = false })[1].rev, second)
equal(vim.pack.get({ 'two' }, { info = false })[1].rev, first)
assert(manager.update({ 'one', 'two' }, true))
equal(vim.pack.get({ 'two' }, { info = false })[1].rev, second)
checked({ 'one', 'two' }, { offline = true })
equal(manager.results.one.status, 'current')
equal(manager.results.two.status, 'current')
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

-- Explicit branches, annotated tags, version ranges and failed targets.
git('tag', '-a', 'v1.0.0', '-m', 'version 1', first)
git('tag', 'v1.1.0', second)
vim.pack.add({
  { src = remote, name = 'branch', version = 'main' },
  { src = remote, name = 'tag', version = 'v1.0.0' },
  { src = remote, name = 'range', version = vim.version.range('^1') },
}, { confirm = false, load = false })
local fourth = revision('fourth')
git('tag', 'v1.2.0', fourth)
local immutable_lock = vim.fn.readfile(lock_path)
checked({ 'branch', 'tag', 'range' })
equal(manager.results.branch.target, fourth)
equal(manager.results.branch.status, 'update')
equal(manager.results.tag.target, first)
equal(manager.results.tag.status, 'current')
equal(manager.results.range.target, fourth)
equal(manager.results.range.status, 'update')
equal(vim.fn.readfile(lock_path), immutable_lock)
assert(vim.uv.fs_rename(remote, remote .. '-offline'))
checked({ 'branch' })
assert(vim.uv.fs_rename(remote .. '-offline', remote))
equal(manager.results.branch.status, 'error')
assert(manager.results.branch.error and #manager.results.branch.error > 0)
assert(manager.operation.failed == 1)
assert(vim.fn.filereadable(manager.log_path) == 1)
vim.ui.select = function(_, _, callback) callback('Delete') end
manager.delete({ 'branch', 'tag', 'range' }, true)
checked({ 'one', 'two' })
assert(manager.update({ 'one', 'two' }, true))
checked({ 'one', 'two' }, { offline = true })

-- Native preview results must not turn a partial update into all-success.
vim.pack.add({ { src = remote, name = 'bad-target' },
  { src = remote, name = 'broken-build', data = { build = { 'sh', '-c', 'printf "compile failed\\nmissing header\\n" >&2; exit 9' } } },
}, { confirm = false, load = false })
local broken_path = vim.pack.get({ 'bad-target' }, { info = false })[1].path
local invalid = vim.system({ 'git', '-C', broken_path, 'symbolic-ref', 'refs/remotes/origin/HEAD', 'refs/remotes/origin/missing' }):wait(2000)
assert(invalid.code == 0)
local fifth = revision('fifth')
checked({ 'one' })
assert(not manager.update({ 'one', 'bad-target', 'broken-build' }, true), 'Partial failure must return failure')
equal(manager.results.one.status, 'updated')
equal(manager.results.one.current, fifth)
equal(manager.results['bad-target'].status, 'error')
equal(manager.results['broken-build'].status, 'error')
assert(manager.results['broken-build'].error:find('missing header', 1, true))
equal(manager.operation.failed, 2)
assert(not manager.busy)
assert(table.concat(vim.fn.readfile(manager.log_path), '\n'):find('missing header', 1, true))
local error_ui = require('utils.pack.ui')
error_ui.view = 'errors'
error_ui.open()
local error_row
for row, plugin in pairs(error_ui.rows) do if plugin.spec.name == 'broken-build' then error_row = row end end
assert(error_row, 'Failed build must appear in the Errors view')
api.nvim_win_set_cursor(error_ui.windows.list, { error_row, 0 })
api.nvim_feedkeys(vim.keycode('<Enter>'), 'mx', false)
local details = table.concat(api.nvim_buf_get_lines(0, 0, -1, false), '\n')
assert(details:find('compile failed', 1, true) and details:find('missing header', 1, true), 'Multiline build error must be readable')
api.nvim_feedkeys('q', 'mx', false)
equal(api.nvim_get_current_win(), error_ui.windows.list)
error_ui.close()
error_ui.view = 'all'
manager.delete({ 'bad-target', 'broken-build' }, true)
assert(manager.update({ 'one', 'two' }, true))
checked({ 'one', 'two' }, { offline = true })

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
ui.view = 'updates'
ui.render()
assert(not next(ui.rows), 'Up-to-date plugins must not appear in Updates')
ui.view = 'all'
ui.render()
ui.close()
assert(not api.nvim_win_is_valid(ui.windows.list or -1))
assert(manager.check({ 'one' }, { offline = true }))
assert(vim.wait(10000, function() return not manager.busy end, 5))
assert(not ui.windows.list, 'A background result must not reopen a closed panel')
ui.open()
assert(ui.rows[api.nvim_win_get_cursor(0)[1]], 'Reopening must retain usable selection')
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
lock_path = vim.fn.stdpath('config') .. '/nvim-pack-lock.json'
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
print('PASS: read-only async checks; branch/tag/semver targets; unavailable sources; mixed native update/build failures and logs; error details; review apply/cancel; UI selection/filter/reopen; single/batch health; deletion/clean and lock removal')
vim.cmd('qa!')
