local gh = function(r) return 'https://github.com/' .. r end

vim.pack.add({
  {
    src = gh('nomad/nomad'),
    -- Stable 0.12 prebuilt artifacts are unavailable; use upstream's source build.
    data = { build = { 'cargo', 'xtask', 'neovim', 'build', '--release' } },
  },
})

require("nomad").setup({})
