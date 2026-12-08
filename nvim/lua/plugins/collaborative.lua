local gh = function(r) return 'https://github.com/' .. r end

local function run(plugin, args)
  local result = vim.system(args, { cwd = plugin.path, text = true }):wait(300000)
  assert(result.code == 0, (result.stderr or '') .. (result.stdout or ''))
  return vim.trim(result.stdout or '')
end

-- Temporary Neovim 0.12 fix for this exact upstream revision only.
-- Once upstream fixes it, delete this helper and the patch file, and remove
-- apply_compat_patch(plugin) from build(). Keep the normal source build.
local function apply_compat_patch(plugin)
  local patch_revision = '3c1cae0be14c970155ec51271a8e7a68d0fd2204'
  local revision = run(plugin, { 'git', 'rev-parse', 'HEAD' })
  assert(revision == patch_revision, ('Nomad checkout %s is not approved for the Neovim 0.12 patch (expected %s). '
    .. 'Build stopped before patching or compiling. Review upstream compatibility; if fixed, remove '
    .. 'apply_compat_patch and patches/nomad-decoration-provider.patch. Otherwise review the patch before approving this revision.')
    :format(revision, patch_revision))
  local patch = vim.fn.stdpath('config') .. '/patches/nomad-decoration-provider.patch'
  local applied = vim.system({ 'patch', '--force', '--reverse', '--dry-run', '-p1', '-i', patch },
    { cwd = plugin.path, text = true }):wait()
  if applied.code ~= 0 then
    run(plugin, { 'patch', '--batch', '--forward', '-p1', '-i', patch })
  end
end

local function build(plugin)
  assert(vim.fn.executable('cargo') == 1, 'cargo is required to build nomad; install Rust via rustup')
  apply_compat_patch(plugin)
  run(plugin, { 'cargo', 'xtask', 'neovim', 'build', '--release' })
end

local nomad_so = vim.fs.joinpath(
  vim.fn.stdpath('data'), 'site', 'pack', 'core', 'opt', 'nomad', 'lua', 'nomad.so'
)
if vim.fn.executable('cargo') == 0 and not vim.uv.fs_stat(nomad_so) then
  return
end

vim.pack.add({
  {
    src = gh('nomad/nomad'),
    -- Stable 0.12 prebuilt artifacts are unavailable; use upstream's source build.
    data = { build = build },
  },
})

local ok, nomad = pcall(require, "nomad")
if not ok then
  vim.schedule(function()
    vim.notify(
      "nomad is not built yet (missing lua/nomad.so). Run :Pack build nomad after installing Rust (rustup/cargo).",
      vim.log.levels.WARN,
      { title = "Plugins" }
    )
  end)
  return
end

nomad.setup({})
