local gh = function(r) return 'https://github.com/' .. r end

vim.pack.add({
    gh('MeanderingProgrammer/render-markdown.nvim'),
    {
        src = gh('toppair/peek.nvim'),
        data = {
            -- Upstream logs rejected build tasks without setting a failure exit code.
            build = {
                'deno', 'eval',
                [[Deno.env.set("FAST", "true");
const report = console.error;
let failed = false;
console.error = (...args) => { failed = true; report(...args); };
await import("./scripts/build.js");
if (failed) Deno.exit(1);
for (const file of ["public/main.bundle.js", "public/webview.js", "public/script.bundle.js"]) {
  if ((await Deno.stat(file)).size === 0) throw new Error(`Empty build output: ${file}`);
}]],
            },
        },
    },
})

local markdown = require("render-markdown")
local markdown_options = {
    render_modes = { "n", "no" },
    anti_conceal = { enabled = true },
    -- Concealing an entire EOF fence can stall native Ctrl-D with scrolloff.
    code = { border = "thin" },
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
        vim.api.nvim_create_user_command("PeekOpen",  require("peek").open,  {})
        vim.api.nvim_create_user_command("PeekClose", require("peek").close, {})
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
