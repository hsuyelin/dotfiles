-- NOTE: peek.nvim requires a one-time build after install:
--   cd ~/.local/share/nvim/site/pack/core/opt/peek.nvim && deno task --quiet build:fast
local gh = function(r) return 'https://github.com/' .. r end

vim.pack.add({
    gh('MeanderingProgrammer/render-markdown.nvim'),
    gh('toppair/peek.nvim'),
})

local markdown = require("render-markdown")
local markdown_options = {
    render_modes = { "n", "no" },
    anti_conceal = { enabled = true },
    win_options = {
        conceallevel = { default = 0, rendered = 2 },
        concealcursor = { default = "", rendered = "c" },
    },
}
markdown.setup(markdown_options)

-- peek.nvim: load only when editing markdown
vim.api.nvim_create_autocmd("FileType", {
    pattern = "markdown",
    once = true,
    callback = function()
        require("peek").setup({
            auto_load    = true,
            close_on_bdelete = true,
            syntax       = true,
            theme        = "light",
            update_on_change = true,
            app          = "browser",
        })
        vim.api.nvim_buf_create_user_command(0, "PeekOpen",  require("peek").open,  {})
        vim.api.nvim_buf_create_user_command(0, "PeekClose", require("peek").close, {})
    end,
})

require("which-key").add({
    mode   = { "n" },
    silent = true,
    noremap = true,
    { "<leader>m",  group = "Markdown" },
    { "<leader>mt", "<cmd>RenderMarkdown toggle<cr>", desc = "切换渲染 (Toggle Render)" },
    { "<leader>mh", function()
        markdown_options.anti_conceal.enabled = not markdown_options.anti_conceal.enabled
        markdown.setup(markdown_options)
    end, desc = "切换混合模式 (Hybrid Mode)" },
    { "<leader>ms", "<cmd>RenderMarkdown preview<cr>", desc = "分屏预览 (Split Preview)" },
    { "<leader>mp", function() require("peek").open()  end, desc = "浏览器预览 (Browser Preview)" },
    { "<leader>mc", function() require("peek").close() end, desc = "关闭预览 (Close Preview)" },
})
