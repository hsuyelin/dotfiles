local gh = function(r) return 'https://github.com/' .. r end

vim.pack.add({
    gh('obsidian-nvim/obsidian.nvim'),
})

local notes_dir = vim.fn.expand("~/notes")
if vim.fn.isdirectory(notes_dir) == 0 then
    vim.fn.mkdir(notes_dir, "p")
end

require("obsidian").setup({
    legacy_commands = false,
    workspaces = {
        { name = "personal", path = "~/notes" },
    },

    daily_notes = {
        folder = "daily",
        date_format = "YYYY-MM-DD",
        template = "daily.md",
        workdays_only = false,
    },

    templates = {
        folder = "templates",
    },

    -- Human-readable filenames instead of timestamp IDs
    note_id_func = function(title)
        if title ~= nil then
            return title:gsub(" ", "-"):gsub("[^A-Za-z0-9%-\u{4e00}-\u{9fff}]", ""):lower()
        end
        return tostring(os.time())
    end,

    -- New notes go to inbox/ by default
    notes_subdir = "inbox",
    new_notes_location = "notes_subdir",

    picker = {
        name = "telescope.nvim",
    },

    -- Completion is provided by obsidian-ls through blink.cmp's LSP source.
    completion = {
        min_chars = 2,
    },

    -- render-markdown already handles markdown rendering
    ui = { enabled = false },
})

require("which-key").add({
    mode   = { "n" },
    silent = true,
    noremap = true,
    { "<leader>n",  group = "笔记 (Notes)" },
    { "<leader>nn", "<cmd>Obsidian new<cr>",          desc = "新建笔记 (New Note)" },
    { "<leader>no", "<cmd>Obsidian quick_switch<cr>", desc = "打开笔记 (Quick Switch)" },
    { "<leader>ns", "<cmd>Obsidian search<cr>",       desc = "搜索笔记 (Search)" },
    { "<leader>nd", "<cmd>Obsidian today<cr>",        desc = "今日笔记 (Today)" },
    { "<leader>ny", "<cmd>Obsidian yesterday<cr>",    desc = "昨日笔记 (Yesterday)" },
    { "<leader>nt", "<cmd>Obsidian template<cr>",     desc = "插入模板 (Template)" },
    { "<leader>nb", "<cmd>Obsidian backlinks<cr>",    desc = "反向链接 (Backlinks)" },
    { "<leader>nT", "<cmd>Obsidian tags<cr>",         desc = "标签列表 (Tags)" },
})
