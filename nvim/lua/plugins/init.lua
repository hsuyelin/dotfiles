-- Plugin load order matters: dependencies before dependents
-- vim.pack.add() installs + adds to rtp; setup() configures

local function load(mod)
  local ok, err = pcall(require, mod)
  if not ok then
    vim.schedule(function()
      vim.notify(
        ("Failed to load %s:\n%s"):format(mod, tostring(err)),
        vim.log.levels.ERROR,
        { title = "Plugins" }
      )
    end)
  end
end

load("plugins.deps")          -- shared deps: plenary, web-devicons, nui, nio

-- UI foundation (colorscheme must be first)
load("plugins.colorschemes")

-- Syntax / parsing (many plugins rely on treesitter)
load("plugins.treesitter")

-- LSP tooling
load("plugins.mason")
load("plugins.completion")
load("plugins.lsp")

-- Search & navigation
load("plugins.telescope")
load("plugins.fzf")
load("plugins.neo-tree")
load("plugins.media")
load("plugins.filesystem")
load("plugins.aerial")

-- Git
load("plugins.git")

-- UI chrome
load("plugins.ui")
load("plugins.heirline")

-- Editor enhancements
load("plugins.better-editor")
load("plugins.editing")
load("plugins.smear-cursor")

-- Debugger
load("plugins.dap")

-- AI
load("plugins.ai")

-- Language-specific
load("plugins.go")
load("plugins.flutter")
load("plugins.markdown")
if vim.uv.os_uname().sysname == "Darwin" then
  load("plugins.swift")
end
load("plugins.lua")

-- Notes
load("plugins.notes")

-- Calendar
load("plugins.calendar")

-- Misc
load("plugins.competitive")
load("plugins.collaborative")
load("plugins.tmux")
load("plugins.python")
