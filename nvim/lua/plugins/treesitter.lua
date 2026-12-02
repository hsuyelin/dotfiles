local gh = function(r) return 'https://github.com/' .. r end
local is_mac = vim.uv.os_uname().sysname == "Darwin"

-- Built-in ftplugins must not shadow the textobject motions below.
vim.g.no_plugin_maps = true

local ENSURE_INSTALLED = {
  "bash", "c", "cpp", "diff", "go", "gomod", "gosum", "gowork",
  "html", "ini", "javascript", "json", "lua", "markdown", "markdown_inline",
  "python", "query", "regex", "ruby", "vim", "vimdoc", "yaml",
}
if is_mac then
  table.insert(ENSURE_INSTALLED, "swift")
end

local function update_parsers(ev)
  -- Use a fresh process: an update can switch from the legacy parser APIs.
  local script = string.format([[
    local ok, err = pcall(function()
      vim.opt.runtimepath:prepend(%q)
      assert(require("nvim-treesitter").update(nil, { max_jobs = 4 }):wait(300000),
        "Treesitter parser update failed; see :TSLog")
    end)
    if not ok then
      vim.api.nvim_err_writeln(tostring(err))
      vim.cmd("cquit")
    end
  ]], ev.path)
  local result = vim.system({
    vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE",
    "-c", "lua " .. script, "-c", "qa!",
  }, { text = true, timeout = 310000 }):wait()
  if result.code ~= 0 then
    error(result.stderr ~= "" and result.stderr or "Treesitter parser update failed")
  end
end

vim.pack.add({
  { src = gh('nvim-treesitter/nvim-treesitter'), version = 'main', data = { build = update_parsers } },
  { src = gh('nvim-treesitter/nvim-treesitter-textobjects'), version = 'main' },
})

local treesitter = require("nvim-treesitter")
treesitter.setup()
require("nvim-treesitter-textobjects").setup({})

-- Use ini for the common key/value configuration-file syntax.
vim.treesitter.language.register("ini", { "conf" })
vim.treesitter.language.register("bash", { "sh", "zsh" })

local function attach(buf)
  if not vim.api.nvim_buf_is_loaded(buf) or vim.bo[buf].buftype ~= "" then return end
  local lang = vim.treesitter.language.get_lang(vim.bo[buf].filetype)
  -- Many filetypes have no installed parser; leave their native syntax intact.
  if not lang or not vim.treesitter.get_parser(buf, lang) then return end
  vim.treesitter.start(buf, lang)
  if lang ~= "swift" and vim.treesitter.query.get(lang, "indents") then
    vim.bo[buf].indentexpr = "v:lua.require'nvim-treesitter'.indentexpr()"
  end
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    vim.api.nvim_win_call(win, function() vim.cmd("normal! zx") end)
  end
end

vim.api.nvim_create_autocmd("FileType", {
  group = vim.api.nvim_create_augroup("TreesitterSetup", { clear = true }),
  callback = function(ev) attach(ev.buf) end,
})

local function attach_loaded_buffers()
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    attach(buf)
  end
end

-- Treesitter textobjects: select
vim.keymap.set({ "x", "o" }, "af", function()
  require("nvim-treesitter-textobjects.select").select_textobject("@function.outer", "textobjects")
end)
vim.keymap.set({ "x", "o" }, "if", function()
  require("nvim-treesitter-textobjects.select").select_textobject("@function.inner", "textobjects")
end)
vim.keymap.set({ "x", "o" }, "ac", function()
  require("nvim-treesitter-textobjects.select").select_textobject("@class.outer", "textobjects")
end)
vim.keymap.set({ "x", "o" }, "ic", function()
  require("nvim-treesitter-textobjects.select").select_textobject("@class.inner", "textobjects")
end)

-- Treesitter textobjects: swap
vim.keymap.set("n", "<leader>cp", function()
  require("nvim-treesitter-textobjects.swap").swap_next("@parameter.outer")
end, { desc = "Swap next parameter" })
vim.keymap.set("n", "<leader>cP", function()
  require("nvim-treesitter-textobjects.swap").swap_previous("@parameter.outer")
end, { desc = "Swap prev parameter" })
vim.keymap.set("n", "<leader>cf", function()
  require("nvim-treesitter-textobjects.swap").swap_next("@function.outer")
end)
vim.keymap.set("n", "<leader>cF", function()
  require("nvim-treesitter-textobjects.swap").swap_previous("@function.outer")
end)
vim.keymap.set("n", "<leader>cc", function()
  require("nvim-treesitter-textobjects.swap").swap_next("@class.outer")
end)
vim.keymap.set("n", "<leader>cC", function()
  require("nvim-treesitter-textobjects.swap").swap_previous("@class.outer")
end)

-- Treesitter textobjects: move
local move = require("nvim-treesitter-textobjects.move")
local motions = {
  { "]p", "[p", "]P", "[P", "@parameter.outer" },
  { "]f", "[f", "]F", "[F", "@function.outer" },
  { "]c", "[c", "]C", "[C", "@class.outer" },
  { "]o", "[o", "]O", "[O", "@loop.outer" },
}
for _, m in ipairs(motions) do
  vim.keymap.set({ "n", "x", "o" }, m[1], function() move.goto_next_start(m[5], "textobjects") end)
  vim.keymap.set({ "n", "x", "o" }, m[2], function() move.goto_previous_start(m[5], "textobjects") end)
  vim.keymap.set({ "n", "x", "o" }, m[3], function() move.goto_next_end(m[5], "textobjects") end)
  vim.keymap.set({ "n", "x", "o" }, m[4], function() move.goto_previous_end(m[5], "textobjects") end)
end
vim.keymap.set({ "n", "x", "o" }, "]z", function() move.goto_next_start("@fold", "folds") end)
vim.keymap.set({ "n", "x", "o" }, "[z", function() move.goto_previous_start("@fold", "folds") end)
vim.keymap.set({ "n", "x", "o" }, "]m", function() move.goto_next_start("@function.outer", "textobjects") end)
vim.keymap.set({ "n", "x", "o" }, "]]", function() move.goto_next_start("@class.outer", "textobjects") end)

-- Repeat movement with ; and ,
local ts_repeat = require("nvim-treesitter-textobjects.repeatable_move")
vim.keymap.set({ "n", "x", "o" }, ";", ts_repeat.repeat_last_move_next)
vim.keymap.set({ "n", "x", "o" }, ",", ts_repeat.repeat_last_move_previous)

-- First-launch bootstrap. Wait for the CLI before starting parser compilation.
-- Current upstream requires tree-sitter-cli >= 0.26.1, installed without npm.
local function ensure_tree_sitter_cli(callback)
  if vim.fn.executable("tree-sitter") == 1 then
    callback()
    return
  end

  local command
  if is_mac and vim.fn.executable("brew") == 1 then
    command = { "brew", "install", "tree-sitter-cli" }
  elseif vim.fn.executable("cargo") == 1 then
    command = { "cargo", "install", "tree-sitter-cli", "--locked" }
  else
    vim.notify(
      "[treesitter] Install tree-sitter-cli >= 0.26.1 via your package manager or cargo (not npm)",
      vim.log.levels.WARN
    )
    return
  end

  vim.notify("[treesitter] Installing tree-sitter-cli...", vim.log.levels.INFO)
  vim.system(command, { text = true }, vim.schedule_wrap(function(result)
    if result.code == 0 then
      callback()
    else
      vim.notify("[treesitter] tree-sitter-cli installation failed: " .. result.stderr, vim.log.levels.ERROR)
    end
  end))
end

vim.api.nvim_create_autocmd("VimEnter", {
  once = true,
  callback = function()
    attach_loaded_buffers()
    local installed = treesitter.get_installed()
    local missing = vim.tbl_filter(function(lang)
      return not vim.tbl_contains(installed, lang)
    end, ENSURE_INSTALLED)
    if #missing == 0 then return end

    ensure_tree_sitter_cli(function()
      treesitter.install(missing, { max_jobs = 4 }):await(function(err, success)
        vim.schedule(function()
          if err or not success then
            vim.notify("[treesitter] Parser installation failed: " .. tostring(err or "see :TSLog"), vim.log.levels.ERROR)
          end
          attach_loaded_buffers()
        end)
      end)
    end)
  end,
})
