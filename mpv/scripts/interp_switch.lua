-- interp_switch.lua
-- Cycle through frame-interpolation presets with a single key.
-- Each preset bundles the interpolation flag, the temporal scaler (tscale)
-- and its blur value, picked to suit different content types.

local mp = require("mp")
local options = require("mp.options")

-- User options (script-opts/interp_switch.conf):
--   language: "auto" | "en" | "zh"  (auto picks zh when $LANG looks Chinese)
local opts = { language = "auto" }
options.read_options(opts, "interp_switch")

-- Blur is a kernel scale, not an offset. Interpolation is off by default.
local PRESETS = {
    { id = "film",   tscale = "oversample", blur = 0 },
    { id = "anime",  tscale = "sphinx",     blur = 0.90 },
    { id = "smooth", tscale = "bicubic",    blur = 1.10 },
}

-- Localized strings. Add a new language by appending another table here.
local TEXTS = {
    en = {
        prefix = "Interpolation: ",
        fail   = "Interpolation switch failed: ",
        names  = {
            off    = "Off",
            film   = "Film",
            anime  = "Anime",
            smooth = "Ultra-smooth",
        },
    },
    zh = {
        prefix = "插帧模式: ",
        fail   = "插帧切换失败: ",
        names  = {
            off    = "关闭插帧",
            film   = "电影模式",
            anime  = "动漫模式",
            smooth = "极致丝滑",
        },
    },
}

-- Resolve the active language: explicit option wins, otherwise sniff $LANG.
local function resolve_language()
    if TEXTS[opts.language] then
        return opts.language
    end
    local env = os.getenv("LC_ALL") or os.getenv("LC_MESSAGES") or os.getenv("LANG") or ""
    if env:lower():find("zh") then
        return "zh"
    end
    return "en"
end

local texts = TEXTS[resolve_language()]

local function select_next(tscale, blur)
    if not mp.get_property_bool("interpolation") then return PRESETS[1] end
    for i, preset in ipairs(PRESETS) do
        if tscale == preset.tscale and math.abs(blur - preset.blur) < 0.001 then
            return PRESETS[i + 1]
        end
    end
    -- Unknown externally applied preset: turn it off before starting the cycle.
end

local function cycle_interpolation()
    local tscale = mp.get_property("tscale")
    local blur = mp.get_property_number("tscale-blur", 0)
    local preset = select_next(tscale, blur)
    local label = texts.names[preset and preset.id or "off"]
    local ok, err
    if preset then
        ok, err = mp.set_property("tscale", preset.tscale)
        if ok then
            ok, err = mp.set_property_number("tscale-blur", preset.blur)
            if ok then
                ok, err = mp.set_property_bool("interpolation", true)
                if not ok then mp.set_property_number("tscale-blur", blur) end
            end
            if not ok then mp.set_property("tscale", tscale) end
        end
    else
        ok, err = mp.set_property_bool("interpolation", false)
    end
    if not ok then mp.msg.warn(texts.fail .. tostring(err)) end
    mp.osd_message((ok and texts.prefix or texts.fail) .. label, 2)
end

mp.register_script_message("cycle_interp", cycle_interpolation)
