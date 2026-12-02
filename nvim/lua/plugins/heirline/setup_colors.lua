local utils = require("heirline.utils")

local function setup_colors()
    return {
        white = utils.get_highlight("Normal").fg,
        -- Filled badges need a real foreground even when the theme is transparent.
        badge_fg = utils.get_highlight("Normal").bg
            or (vim.o.background == "light" and "#eff1f5" or "#1e1e2e"),
        bright_bg = utils.get_highlight("Folded").bg or "NONE",
        bright_fg = utils.get_highlight("Folded").fg or utils.get_highlight("Normal").fg,
        red = utils.get_highlight("DiagnosticError").fg,
        yellow = utils.get_highlight("DiagnosticWarn").fg,
        blue = utils.get_highlight("Function").fg,
        green = utils.get_highlight("String").fg,
        cyan = utils.get_highlight("Special").fg,
        orange = utils.get_highlight("Constant").fg,
        purple = utils.get_highlight("Statement").fg,
        directory = utils.get_highlight("Directory").fg,
        file = utils.get_highlight("@property").fg,
    }
end

-- auto reload new colorscheme
local heirline_group = vim.api.nvim_create_augroup("Heirline", { clear = true })
vim.api.nvim_create_autocmd("ColorScheme", {
	callback = function()
		utils.on_colorscheme(setup_colors)
	end,
	group = heirline_group,
})

return setup_colors
