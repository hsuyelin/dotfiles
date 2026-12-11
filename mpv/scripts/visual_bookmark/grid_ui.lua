-- grid_ui.lua — 原生卡片网格 UI（ASS 卡片框 + overlay-add 43..62 多图并发）
-- 交互：Windows 资源管理器风格（单击选中、双击/Enter 跳转、Ctrl/Shift 多选、Ctrl+A 全选、TAB 切标签、[/] 布局、s 排序、g 归组、e/E 导出、F2 备注、/ 搜索、DEL 删除）

local mp      = require("mp")
local assdraw = require("mp.assdraw")

local M = {}

local OVERLAY_ID_BASE = 43
local MAX_SLOTS       = 20

local LAYOUT_MODES = {
    { id = "auto", label = "布局 自动" },
    { id = "2x2",  label = "布局 2×2", cols = 2, rows = 2 },
    { id = "3x3",  label = "布局 3×3", cols = 3, rows = 3 },
    { id = "4x3",  label = "布局 4×3", cols = 4, rows = 3 },
    { id = "5x4",  label = "布局 5×4", cols = 5, rows = 4 },
}

local SORT_MODES = {
    { id = "newest",    label = "最新" },
    { id = "time_asc",  label = "时间" },
    { id = "title_asc", label = "标题" },
}

local ass_overlay        = mp.create_osd_overlay("ass-events")
-- mpv 渲染层级：常规插件/弹幕 (z=0..1) < 模态底板天花板 (z=999) < overlay-add 位图 (z=1000) < uosc (z=2000)
-- 一步设到 999 压住所有 z < 1000 的第三方插件，避免逐个打补丁，且不遮挡 overlay-add 缩略图
ass_overlay.z            = 999
local toast_overlay      = mp.create_osd_overlay("ass-events")
-- 高于 uosc OSD (z = 2000) 及 overlay-add 位图 (z = 1000)，确保提示框在闲置/播放/网格下均不被遮挡
toast_overlay.z          = 2100
local is_open            = false
local resize_timer       = nil
local thumb_render_timer = nil

local tab_anim = {
    cur_x = nil, cur_w = nil,
    from_x = 0, from_w = 0,
    to_x = 0, to_w = 0,
    start_t = 0, duration = 0.18,
    timer = nil,
}

local toast_state = {
    timer = nil,
    hold_timer = nil,
    active = nil, -- { title, subtitle, meta, accent_bgr }
}
local render_toast_frame

local state = {
    all_entries    = {},
    filtered       = {},
    tabs           = {},      -- { { id="current", label="当前文件" }, { id="all", label="全部" }, { id="group:...", label="...", group_name="..." } }
    active_tab     = "all",
    layout_mode    = "auto",
    sort_mode      = "newest",
    delete_on_jump = false,
    search_query   = "",
    page           = 1,
    cursor         = 1,
    anchor         = 1,
    hovered        = nil,
    selected       = {},      -- uid -> true
    last_click_uid = nil,
    last_click_t   = 0,
    layout         = nil,
    active_ids     = {},      -- slot_idx -> true
}

local cfg = {
    font     = "Noto Sans CJK SC Medium",
    bg_bgr   = "1F1B1C",
    fg_bgr   = "FEFBFF",
    accent   = "FFBF7F",
    groups   = {},
    store    = nil,
    thumbs   = nil,
    callbacks = {},
}

local function clamp(lo, v, hi)
    return math.max(lo, math.min(hi, v))
end

local function ass_escape(s)
    local out = (s or ""):gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}"):gsub("\r", ""):gsub("\n", " ")
    return out
end

local function utf8_truncate(s, max_chars)
    if cfg.store and cfg.store.utf8_truncate then
        return cfg.store.utf8_truncate(s, max_chars)
    end
    return s or ""
end

local function alpha_hex(opacity, base_alpha)
    local base_op = 1 - ((tonumber(base_alpha or "00", 16) or 0) / 255)
    local op = clamp(0, (opacity or 1) * base_op, 1)
    return string.format("%02X", math.floor((1 - op) * 255 + 0.5))
end

local function utf8_display_width(s)
    if not s then return 0 end
    local w, i, n = 0, 1, #s
    while i <= n do
        local b = s:byte(i)
        if b < 0x80 then
            w = w + 0.48
            i = i + 1
        elseif b < 0xE0 then
            w = w + 0.72
            i = i + 2
        elseif b < 0xF0 then
            w = w + 0.82
            i = i + 3
        else
            w = w + 0.82
            i = i + 4
        end
    end
    return w
end

-- 按真实显示像素宽度截断（区分 ASCII 窄字符与 CJK 宽字符，系数贴近 Noto Sans CJK 在 libass 的实际字宽）
local function utf8_truncate_px(s, max_px, fs)
    if not s or s == "" then return "" end
    if max_px <= 0 or fs <= 0 then return "" end
    local limit_w = max_px / fs
    local ellipsis_w = 0.65
    local w, i, n = 0, 1, #s
    while i <= n do
        local b = s:byte(i)
        local step, cw
        if b < 0x80 then
            step, cw = 1, 0.42
        elseif b < 0xE0 then
            step, cw = 2, 0.64
        elseif b < 0xF0 then
            step, cw = 3, 0.72
        else
            step, cw = 4, 0.72
        end
        if w + cw > limit_w then
            -- 溢出时回退至能容纳省略号的位置
            local tw, ti, tcut = 0, 1, 0
            while ti <= n do
                local tb = s:byte(ti)
                local tstep = (tb < 0x80 and 1) or (tb < 0xE0 and 2) or (tb < 0xF0 and 3) or 4
                local tcw = (tb < 0x80 and 0.42) or (tb < 0xE0 and 0.64) or 0.72
                if tw + tcw + ellipsis_w > limit_w then
                    break
                end
                tw = tw + tcw
                tcut = ti + tstep - 1
                ti = ti + tstep
            end
            if tcut == 0 then
                return s:sub(1, i + step - 1) .. "…"
            end
            return s:sub(1, tcut) .. "…"
        end
        w = w + cw
        i = i + step
    end
    return s
end

local check_entry_exists

local function draw_round_rect(ass, x, y, w, h, r, fill_bgr, fill_alpha, border_bgr, border_size, border_alpha)
    ass:new_event()
    ass:pos(0, 0)
    local tag = string.format("{\\an7\\1c&H%s&\\1a&H%s&\\bord%s",
        fill_bgr, fill_alpha or "00", tostring(border_size or 0))
    if border_size and border_size > 0 and border_bgr then
        tag = tag .. string.format("\\3c&H%s&\\3a&H%s&", border_bgr, border_alpha or "00")
    end
    tag = tag .. "\\shad0}"
    ass:append(tag)
    ass:draw_start()
    ass:round_rect_cw(x, y, x + w, y + h, r or 0)
    ass:draw_stop()
end

local SEARCH_HL_BGR = "55D4FF"

local function format_highlighted_ass(text, query, base_bgr, base_alpha, base_bold)
    local s = text or ""
    if not query or query == "" or s == "" then
        return ass_escape(s)
    end
    local ql = query:lower()
    if ql == "" then return ass_escape(s) end
    local sl = s:lower()
    if #sl ~= #s then
        return ass_escape(s)
    end
    local qlen = #ql
    local out = {}
    local pos = 1
    local n = #s
    local reset_tag = string.format("{\\b%d\\1c&H%s&\\1a&H%s&}",
        base_bold and 1 or 0, base_bgr, base_alpha or "00")
    local hl_tag = string.format("{\\b1\\1c&H%s&\\1a&H00&}", SEARCH_HL_BGR)
    while pos <= n do
        local i = sl:find(ql, pos, true)
        if not i then
            out[#out + 1] = ass_escape(s:sub(pos))
            break
        end
        if i > pos then
            out[#out + 1] = ass_escape(s:sub(pos, i - 1))
        end
        out[#out + 1] = hl_tag .. ass_escape(s:sub(i, i + qlen - 1)) .. reset_tag
        pos = i + qlen
    end
    return table.concat(out)
end

local function draw_text(ass, x, y, align, fs, bgr, alpha, bold, text)
    ass:new_event()
    ass:pos(x, y)
    ass:append(string.format("{\\an%d\\fn%s\\fs%d\\b%d\\1c&H%s&\\1a&H%s&\\bord0\\shad0}%s",
        align, cfg.font, fs, bold and 1 or 0, bgr, alpha or "00", ass_escape(text)))
end

local function draw_text_hl(ass, x, y, align, fs, bgr, alpha, bold, prefix, text, query)
    ass:new_event()
    ass:pos(x, y)
    ass:append(string.format("{\\an%d\\fn%s\\fs%d\\b%d\\1c&H%s&\\1a&H%s&\\bord0\\shad0}%s%s",
        align, cfg.font, fs, bold and 1 or 0, bgr, alpha or "00",
        ass_escape(prefix or ""),
        format_highlighted_ass(text, query, bgr, alpha, bold)))
end

local function clear_bitmap_overlays()
    for slot = 0, MAX_SLOTS - 1 do
        if state.active_ids[slot] then
            mp.command_native({ "overlay-remove", OVERLAY_ID_BASE + slot })
            state.active_ids[slot] = nil
        end
    end
end

local function selected_count()
    local c = 0
    for _ in pairs(state.selected) do c = c + 1 end
    return c
end

local function find_layout_mode_info(id)
    if type(id) ~= "string" or id == "" then return nil end
    for _, m in ipairs(LAYOUT_MODES) do
        if m.id == id then return m end
    end
    return nil
end

local function get_layout_mode_info(id)
    return find_layout_mode_info(id) or LAYOUT_MODES[1]
end

local function get_sort_mode_info(id)
    for _, m in ipairs(SORT_MODES) do
        if m.id == id then return m end
    end
    return SORT_MODES[1]
end

local function rebuild_tabs()
    local tabs = {
        { id = "current", label = "当前文件" },
        { id = "all",     label = "全部" },
    }
    local group_counts = {}
    local seen_order = {}
    for _, e in ipairs(state.all_entries) do
        local g = (e.group or ""):gsub("^%s*(.-)%s*$", "%1")
        if g ~= "" then
            if not group_counts[g] then
                table.insert(seen_order, g)
            end
            group_counts[g] = (group_counts[g] or 0) + 1
        end
    end
    local added = {}
    for _, g in ipairs(cfg.groups) do
        if group_counts[g] and group_counts[g] > 0 and not added[g] then
            added[g] = true
            table.insert(tabs, { id = "group:" .. g, label = g, group_name = g })
        end
    end
    for _, g in ipairs(seen_order) do
        if not added[g] then
            added[g] = true
            table.insert(tabs, { id = "group:" .. g, label = g, group_name = g })
        end
    end
    state.tabs = tabs

    local active_exists = false
    for _, t in ipairs(tabs) do
        if t.id == state.active_tab then active_exists = true; break end
    end
    if not active_exists then
        state.active_tab = "all"
        tab_anim.cur_x = nil
        tab_anim.cur_w = nil
    end
end

local function format_added_date(date_str)
    if not date_str or date_str == "" then return "" end
    local y, mo, d, h, mi = date_str:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d)")
    if not y then return "" end
    return string.format("%s-%s-%s %s:%s", y, mo, d, h, mi)
end

local function rebuild_filtered()
    local cur_path = mp.get_property("path")
    local cur_norm = cur_path and cfg.store.normalize_for_hash(cur_path) or nil
    local q = (state.search_query or ""):lower()

    local out = {}
    local match_rank = {}
    for _, e in ipairs(state.all_entries) do
        local tab_ok = false
        if state.active_tab == "all" then
            tab_ok = true
        elseif state.active_tab == "current" then
            tab_ok = (cur_norm ~= nil and e.norm_path == cur_norm)
        elseif state.active_tab:sub(1, 6) == "group:" then
            local target_g = state.active_tab:sub(7)
            tab_ok = (e.group == target_g)
        end
        if tab_ok then
            if q == "" then
                table.insert(out, e)
            else
                local primary = ((e.note or "") .. " " .. (e.title or "") .. " " .. (e.group or "")):lower()
                local time_str = (e.time and e.time > 0.1 and cfg.store and cfg.store.format_time)
                    and cfg.store.format_time(e.time) or ""
                local raw_date = (e.date or ""):lower()
                local space_date = raw_date:gsub("t", " ")
                local full_date = format_added_date(e.date):lower()
                local temporal = time_str:lower() .. " " .. raw_date .. " " .. space_date .. " " .. full_date
                local path_str = (e.path or ""):lower()

                local rank = nil
                if primary:find(q, 1, true) then
                    rank = 1
                elseif temporal:find(q, 1, true) then
                    rank = 2
                elseif path_str:find(q, 1, true) then
                    rank = 3
                end
                if rank then
                    match_rank[e] = rank
                    table.insert(out, e)
                end
            end
        end
    end

    local order = {}
    for i, e in ipairs(out) do order[e] = i end

    local function compare_by_mode(a, b)
        if state.sort_mode == "time_asc" then
            local ta, tb = tonumber(a.time) or 0, tonumber(b.time) or 0
            if ta ~= tb then return ta < tb end
        elseif state.sort_mode == "title_asc" then
            local na = ((a.note and a.note ~= "") and a.note or (a.title or "")):lower()
            local nb = ((b.note and b.note ~= "") and b.note or (b.title or "")):lower()
            if na ~= nb then return na < nb end
            local ta, tb = tonumber(a.time) or 0, tonumber(b.time) or 0
            if ta ~= tb then return ta < tb end
        else
            -- newest: 按加入时间降序，保证最新添加的稳定排在前面
            local da, db = a.date or "", b.date or ""
            if da ~= db then return da > db end
        end
        return order[a] < order[b]
    end

    if q ~= "" then
        table.sort(out, function(a, b)
            local ra, rb = match_rank[a] or 9, match_rank[b] or 9
            if ra ~= rb then return ra < rb end
            return compare_by_mode(a, b)
        end)
    else
        table.sort(out, compare_by_mode)
    end

    state.filtered = out

    local per_page = (state.layout and state.layout.per_page) or 9
    local total_pages = math.max(1, math.ceil(#out / per_page))
    state.page = clamp(1, state.page, total_pages)
    state.cursor = clamp(1, state.cursor, math.max(1, #out))
    state.anchor = clamp(1, state.anchor, math.max(1, #out))

    -- 清理已不在过滤列表中的选中项
    local valid = {}
    for _, e in ipairs(out) do valid[e.uid] = true end
    for uid in pairs(state.selected) do
        if not valid[uid] then state.selected[uid] = nil end
    end
end

local function compute_layout()
    local dim = mp.get_property_native("osd-dimensions")
    if not dim or dim.w < 320 or dim.h < 240 then return nil end
    local W, H = dim.w, dim.h
    local hidpi = mp.get_property_number("display-hidpi-scale", 1) or 1
    -- 按高度与 HiDPI 联合缩放并适度收紧 12%，保持小巧精致且兼容 1080p / 2K / 4K / 带鱼屏
    local ui_scale = clamp(0.82, math.max(hidpi, H / 1080) * 0.88, 2.2)

    local cols, rows
    local lm = get_layout_mode_info(state.layout_mode)
    if lm.cols and lm.rows then
        cols, rows = lm.cols, lm.rows
    else
        local logical_w = W / math.max(1, hidpi)
        if logical_w >= 2400 and H >= 1300 then cols, rows = 5, 4
        elseif logical_w >= 1700 and H >= 950 then cols, rows = 4, 3
        elseif logical_w >= 1100 then cols, rows = 3, 3
        elseif logical_w >= 760 then cols, rows = 3, 2
        else cols, rows = 2, 2
        end
    end

    local pad_x = math.floor(W * 0.05)
    local top_h = clamp(math.floor(44 * ui_scale), math.floor(H * 0.078), math.floor(66 * ui_scale))
    local bot_h = clamp(math.floor(34 * ui_scale), math.floor(H * 0.060), math.floor(50 * ui_scale))
    local gap_x = clamp(math.floor(10 * ui_scale), math.floor(W * 0.014), math.floor(22 * ui_scale))
    local gap_y = clamp(math.floor(10 * ui_scale), math.floor(H * 0.016), math.floor(22 * ui_scale))

    local avail_w = W - pad_x * 2 - gap_x * (cols - 1)
    local avail_h = H - top_h - bot_h - gap_y * (rows - 1)

    local max_cell_w = math.max(16, math.floor(avail_w / cols))
    local card_w = max_cell_w
    local min_info_h = math.floor(38 * ui_scale + 0.5)
    local max_info_h = math.floor(50 * ui_scale + 0.5)
    local info_h = clamp(min_info_h, math.floor(card_w * 0.14), max_info_h)
    local img_h  = math.floor(card_w * 9 / 16)
    local max_cell_h = math.max(min_info_h + 16, math.floor(avail_h / rows))
    if img_h + info_h > max_cell_h then
        img_h = math.max(16, max_cell_h - info_h)
        card_w = math.min(max_cell_w, math.floor(img_h * 16 / 9))
        info_h = clamp(min_info_h, math.floor(card_w * 0.16), max_info_h)
        if img_h + info_h > max_cell_h then
            img_h = math.max(16, max_cell_h - info_h)
            card_w = math.min(max_cell_w, math.floor(img_h * 16 / 9))
        end
    end
    -- overlay-add 宽高必须为偶数像素
    local img_w = math.floor(card_w / 2) * 2
    img_h = math.floor(img_h / 2) * 2
    card_w = img_w
    local card_h = img_h + info_h

    local total_grid_w = card_w * cols + gap_x * (cols - 1)
    local total_grid_h = card_h * rows + gap_y * (rows - 1)
    local start_x = math.floor((W - total_grid_w) / 2)
    local start_y = top_h + math.floor((H - top_h - bot_h - total_grid_h) / 2)

    local cards = {}
    for r = 0, rows - 1 do
        for c = 0, cols - 1 do
            local x = start_x + c * (card_w + gap_x)
            local y = start_y + r * (card_h + gap_y)
            table.insert(cards, {
                x = x, y = y, w = card_w, h = card_h,
                img_x = x, img_y = y, img_w = img_w, img_h = img_h,
                info_y = y + img_h, info_h = info_h,
            })
        end
    end

    return {
        W = W, H = H, scale = ui_scale, cols = cols, rows = rows, per_page = cols * rows,
        pad_x = pad_x, top_h = top_h, bot_h = bot_h,
        cards = cards, tab_rects = {},
        tab_more_rect = nil,
        del_jump_rect = nil, layout_rect = nil, sort_rect = nil,
        prev_rect = nil, next_rect = nil,
    }
end

local render

local function schedule_thumb_render()
    if not is_open then return end
    if thumb_render_timer then thumb_render_timer:kill() end
    thumb_render_timer = mp.add_timeout(0.06, function()
        thumb_render_timer = nil
        if is_open then render(false) end
    end)
end

render = function(skip_bitmaps)
    if not is_open then return end
    local L = compute_layout()
    if not L then return end
    state.layout = L

    local total = #state.filtered
    local total_pages = math.max(1, math.ceil(total / L.per_page))
    state.page = clamp(1, state.page, total_pages)
    local start_idx = (state.page - 1) * L.per_page + 1

    local ass = assdraw.ass_new()

    -- 1. 全屏暗色半透明遮罩
    draw_round_rect(ass, 0, 0, L.W, L.H, 0, cfg.bg_bgr, "38", nil, 0)

    -- 2. 顶部栏：仅当搜索/分组输入激活时绘制顶部输入条；备注编辑（mode=="note"）在卡片内原位绘制，不占顶栏
    local S = L.scale or 1.0
    local tab_fs = clamp(math.floor(15 * S), math.floor(L.H * 0.022), math.floor(22 * S))
    local tab_h  = tab_fs + math.floor(14 * S)
    local tab_y  = math.floor((L.top_h - tab_h) / 2)
    local tab_r  = math.floor(tab_h / 2)
    local tx     = L.pad_x
    L.tab_rects  = {}

    if state.input_box and state.input_box.mode ~= "note" then
        L.tab_more_rect = nil
        L.del_jump_rect = nil
        L.sort_rect     = nil
        L.layout_rect   = nil
        local ib = state.input_box
        local bar_w = clamp(math.floor(360 * S), math.floor(L.W * 0.60), L.W - L.pad_x * 2)
        local bar_h = math.max(math.floor(32 * S), tab_h + 2)
        local bar_x = math.floor((L.W - bar_w) / 2)
        local bar_y = math.floor((L.top_h - bar_h) / 2)
        local bar_cy = bar_y + math.floor(bar_h / 2)
        local in_fs = clamp(math.floor(14 * S), tab_fs, math.floor(20 * S))
        local hint_fs_top = clamp(math.floor(12 * S), in_fs - math.floor(2 * S), math.floor(16 * S))

        -- 统一 uosc 纯黑白灰极简输入框（严格位于 top_h 内，绝不被缩略图遮挡）
        draw_round_rect(ass, bar_x, bar_y, bar_w, bar_h, 5,
            cfg.bg_bgr, "0C", cfg.fg_bgr, 1.2, "38")

        -- 左侧模式标签徽章
        local badge_w = math.ceil(utf8_display_width(ib.label) * (in_fs - 1)) + 16
        draw_round_rect(ass, bar_x + 5, bar_y + 4, badge_w, bar_h - 8, 3,
            cfg.fg_bgr, "10", nil, 0)
        draw_text(ass, bar_x + 5 + math.floor(badge_w / 2), bar_cy, 5, in_fs - 1,
            cfg.bg_bgr, "00", true, ib.label)

        -- 右侧轻量提示
        local tip = (ib.mode == "search") and "TAB 切范围 · Enter 跳转 · ESC 取消" or "Enter 确认 · ESC 取消"
        local tip_w = math.ceil(utf8_display_width(tip) * hint_fs_top)
        draw_text(ass, bar_x + bar_w - 10, bar_cy, 6, hint_fs_top, cfg.fg_bgr, "68", false, tip)

        -- 中间实时输入文本 + 光标（超长时优先显示末尾，确保光标始终可见）
        local text_x = bar_x + 5 + badge_w + 10
        local max_text_px = math.max(60, bar_w - badge_w - tip_w - 36)
        local shown = ib.text or ""
        if shown == "" then
            draw_text(ass, text_x, bar_cy, 4, in_fs, cfg.fg_bgr, "75", false, (ib.placeholder or "") .. " |")
        else
            local max_c = math.max(6, math.floor(max_text_px / (in_fs * 0.80)))
            local total_c = 0
            local starts = {}
            local i, n = 1, #shown
            while i <= n do
                total_c = total_c + 1
                starts[total_c] = i
                local b = shown:byte(i)
                i = i + ((b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4)
            end
            if total_c > max_c then
                shown = "…" .. shown:sub(starts[total_c - max_c + 2])
            end
            draw_text(ass, text_x, bar_cy, 4, in_fs, cfg.fg_bgr, "00", false, shown .. "|")
        end
    else
    -- 先计算右侧计数与微胶囊按钮（排序 / 布局 / 阅后即删）占宽，确定左侧标签区安全右边界，防止多分组溢出重叠
    local right_info = {}
    if state.search_query ~= "" then
        table.insert(right_info, "🔍 " .. state.search_query)
    end
    local sel_n = selected_count()
    if sel_n > 0 then
        table.insert(right_info, string.format("已选 %d 项", sel_n))
    end
    table.insert(right_info, string.format("共 %d 条", total))
    local right_str = table.concat(right_info, "   |   ")
    local right_w   = math.ceil(utf8_display_width(right_str) * tab_fs)

    local btn_fs   = clamp(math.floor(14 * S), tab_fs, math.floor(22 * S))
    local btn_h    = math.max(math.floor(28 * S), tab_h)
    local btn_y    = math.floor((L.top_h - btn_h) / 2)
    local btn_r    = math.floor(btn_h / 2)
    local btn_pad  = math.floor(24 * S)
    local btn_gap  = math.floor(8 * S)
    local info_gap = math.floor(14 * S)

    local sort_label     = get_sort_mode_info(state.sort_mode).label
    local layout_label   = get_layout_mode_info(state.layout_mode).label
    local del_jump_label = state.delete_on_jump and "阅后即删: 开" or "阅后即删: 关"
    local sort_w         = math.ceil(utf8_display_width(sort_label) * btn_fs) + btn_pad
    local layout_w       = math.ceil(utf8_display_width(layout_label) * btn_fs) + btn_pad
    local del_jump_w     = math.ceil(utf8_display_width(del_jump_label) * btn_fs) + btn_pad

    local sort_x     = L.W - L.pad_x - right_w - info_gap - sort_w
    local layout_x   = sort_x - btn_gap - layout_w
    local del_jump_x = layout_x - btn_gap - del_jump_w

    local min_tabs_w = math.floor(130 * S)
    local show_sort     = (sort_x >= L.pad_x + min_tabs_w)
    local show_layout   = show_sort and (layout_x >= L.pad_x + min_tabs_w)
    local show_del_jump = show_layout and (del_jump_x >= L.pad_x + min_tabs_w)

    local controls_left_x = L.W - L.pad_x - right_w
    if show_del_jump then
        controls_left_x = del_jump_x
    elseif show_layout then
        controls_left_x = layout_x
    elseif show_sort then
        controls_left_x = sort_x
    end
    local max_tabs_right = math.max(L.pad_x + 40, controls_left_x - math.floor(12 * S))

    -- 计算可见标签列表（超出安全右边界时优先保留激活标签及相邻标签，尾部显示可点击的 “…” 切换胶囊）
    local tab_gap = math.floor(10 * S)
    local all_tab_items = {}
    local active_idx = 1
    local total_tabs_w = 0
    for i, tab in ipairs(state.tabs) do
        local tw = math.floor(utf8_display_width(tab.label) * tab_fs) + math.floor(28 * S)
        all_tab_items[i] = { id = tab.id, label = tab.label, w = tw }
        if state.active_tab == tab.id then active_idx = i end
        total_tabs_w = total_tabs_w + tw + (i > 1 and tab_gap or 0)
    end

    local avail_tabs_w = max_tabs_right - L.pad_x
    local chosen_indices = {}
    local has_overflow = false
    if total_tabs_w <= avail_tabs_w or #all_tab_items <= 1 then
        for i = 1, #all_tab_items do chosen_indices[i] = i end
    else
        has_overflow = true
        local more_w = math.floor(34 * S) + tab_gap
        local budget = math.max(all_tab_items[active_idx].w, avail_tabs_w - more_w)
        local picked = { [active_idx] = true }
        local used_w = all_tab_items[active_idx].w
        local lo, hi = active_idx - 1, active_idx + 1
        while lo >= 1 or hi <= #all_tab_items do
            local added_any = false
            if lo >= 1 then
                local need = all_tab_items[lo].w + tab_gap
                if used_w + need <= budget then
                    picked[lo] = true
                    used_w = used_w + need
                    added_any = true
                end
                lo = lo - 1
            end
            if hi <= #all_tab_items then
                local need = all_tab_items[hi].w + tab_gap
                if used_w + need <= budget then
                    picked[hi] = true
                    used_w = used_w + need
                    added_any = true
                end
                hi = hi + 1
            end
            if not added_any and lo < 1 and hi > #all_tab_items then break end
        end
        for i = 1, #all_tab_items do
            if picked[i] then table.insert(chosen_indices, i) end
        end
    end

    local active_tr = nil
    for _, idx_t in ipairs(chosen_indices) do
        local item = all_tab_items[idx_t]
        local max_single_w = math.max(48, max_tabs_right - tx)
        local tw = math.min(item.w, max_single_w)
        local tr = { id = item.id, label = item.label, x = tx, y = tab_y, w = tw, h = tab_h }
        table.insert(L.tab_rects, tr)
        if state.active_tab == item.id then active_tr = tr end
        tx = tx + tw + tab_gap
    end

    L.tab_more_rect = nil
    if has_overflow then
        local more_w = math.floor(34 * S)
        if tx + more_w <= max_tabs_right + 4 then
            L.tab_more_rect = { x = tx, y = tab_y, w = more_w, h = tab_h }
        end
    end

    -- 2a. 绘制全部暗色底槽
    for _, tr in ipairs(L.tab_rects) do
        draw_round_rect(ass, tr.x, tr.y, tr.w, tr.h, tab_r, "2E2C32", "40", nil, 0)
    end
    if L.tab_more_rect then
        local mr = L.tab_more_rect
        local hov_more = (state.hovered_ui == "tab_more")
        draw_round_rect(ass, mr.x, mr.y, mr.w, mr.h, tab_r,
            hov_more and "46424C" or "2E2C32", hov_more and "18" or "40",
            cfg.fg_bgr, hov_more and 1 or 0, hov_more and "50" or "FF")
        draw_text(ass, mr.x + math.floor(mr.w / 2), mr.y + math.floor(mr.h / 2), 5,
            tab_fs, cfg.fg_bgr, hov_more and "00" or "30", hov_more, "…")
    end
    -- 2b. 绘制平滑滑动的白色激活胶囊
    if active_tr then
        if not tab_anim.cur_x or tab_anim.cur_x + (tab_anim.cur_w or 0) > max_tabs_right + 4 then
            tab_anim.cur_x = active_tr.x
            tab_anim.cur_w = active_tr.w
        end
        draw_round_rect(ass, tab_anim.cur_x, tab_y, tab_anim.cur_w, tab_h, tab_r, cfg.fg_bgr, "00", nil, 0)
    end
    -- 2c. 绘制标签文字（非激活标签支持悬停提亮）
    for _, tr in ipairs(L.tab_rects) do
        local active = (state.active_tab == tr.id)
        local hov = (not active) and (state.hovered_ui == ("tab:" .. tr.id))
        if hov then
            draw_round_rect(ass, tr.x, tr.y, tr.w, tr.h, tab_r, "423E48", "24", cfg.fg_bgr, 1, "88")
        end
        draw_text(ass, tr.x + math.floor(tr.w / 2), tr.y + math.floor(tr.h / 2), 5, tab_fs,
            active and cfg.bg_bgr or cfg.fg_bgr, active and "00" or (hov and "08" or "30"), active or hov, tr.label)
    end

    -- 2d. 绘制顶部右侧计数与微胶囊按钮
    draw_text(ass, L.W - L.pad_x, math.floor(L.top_h / 2), 6, tab_fs, cfg.fg_bgr, "30", false, right_str)

    L.del_jump_rect = show_del_jump and { x = del_jump_x, y = btn_y, w = del_jump_w, h = btn_h } or nil
    L.layout_rect   = show_layout   and { x = layout_x,   y = btn_y, w = layout_w,   h = btn_h } or nil
    L.sort_rect     = show_sort     and { x = sort_x,     y = btn_y, w = sort_w,     h = btn_h } or nil

    if L.del_jump_rect then
        local hov_dj = (state.hovered_ui == "del_jump")
        local on = state.delete_on_jump
        local bg_c = on and (hov_dj and "463670" or "382A5C") or (hov_dj and "46424C" or "2E2C32")
        local bd_c = on and "808AFF" or cfg.fg_bgr
        draw_round_rect(ass, del_jump_x, btn_y, del_jump_w, btn_h, btn_r,
            bg_c, (on or hov_dj) and "12" or "40",
            bd_c, (on or hov_dj) and 1.2 or 1, on and "20" or (hov_dj and "38" or "B8"))
        draw_text(ass, del_jump_x + math.floor(del_jump_w / 2), btn_y + math.floor(btn_h / 2), 5,
            btn_fs, on and "9BA4FF" or cfg.fg_bgr, (on or hov_dj) and "00" or "20", on or hov_dj, del_jump_label)
    end
    if L.layout_rect then
        local hov_layout = (state.hovered_ui == "layout")
        draw_round_rect(ass, layout_x, btn_y, layout_w, btn_h, btn_r,
            hov_layout and "46424C" or "2E2C32", hov_layout and "14" or "40",
            cfg.fg_bgr, hov_layout and 1.2 or 1, hov_layout and "38" or "B8")
        draw_text(ass, layout_x + math.floor(layout_w / 2), btn_y + math.floor(btn_h / 2), 5,
            btn_fs, cfg.fg_bgr, hov_layout and "00" or "20", hov_layout, layout_label)
    end
    if L.sort_rect then
        local hov_sort = (state.hovered_ui == "sort")
        draw_round_rect(ass, sort_x, btn_y, sort_w, btn_h, btn_r,
            hov_sort and "46424C" or "2E2C32", hov_sort and "14" or "40",
            cfg.fg_bgr, hov_sort and 1.2 or 1, hov_sort and "38" or "B8")
        draw_text(ass, sort_x + math.floor(sort_w / 2), btn_y + math.floor(btn_h / 2), 5,
            btn_fs, cfg.fg_bgr, hov_sort and "00" or "20", hov_sort, sort_label)
    end
    end -- end if state.input_box else

    -- 3. 绘制卡片网格与同步 overlay-add 位图（就地更新槽位，仅清理多余槽位，彻底消除闪烁）
    local used_slots = {}

    if total == 0 then
        if not skip_bitmaps then clear_bitmap_overlays() end
        draw_text(ass, math.floor(L.W / 2), math.floor(L.H / 2), 5, clamp(18, math.floor(L.H * 0.03), 26),
            cfg.fg_bgr, "55", false,
            state.search_query ~= "" and "未找到匹配的书签（按 ESC 清除搜索）" or "当前分组暂无书签（按 g 保存当前帧，或右键进度条打书签）")
    else
        local title_fs = clamp(math.floor(14 * S), math.floor(L.cards[1].w * 0.044), math.floor(20 * S))
        local time_fs  = clamp(math.floor(13 * S), math.floor(L.cards[1].w * 0.038), math.floor(17 * S))
        local meta_fs  = clamp(math.floor(12 * S), math.floor(L.cards[1].w * 0.034), math.floor(15 * S))
        local ph_sub_fs = clamp(math.floor(11 * S), meta_fs - 1, math.floor(14 * S))

        local function draw_card_placeholder(c, entry, local_exists)
            -- 本地 JPG 缩略图已存在、仅在极短时间内转码当前尺寸 BGRA 时，保留干净暗底，不闪现“暂未缓冲”误导文案
            if cfg.thumbs.has_jpg(entry.thumb_key) then
                return
            end
            local cx = c.img_x + math.floor(c.img_w / 2)
            local cy_img = c.img_y + math.floor(c.img_h / 2)
            if entry.is_network then
                local gap = math.max(4, math.floor(time_fs * 0.65))
                draw_text(ass, cx, cy_img - gap, 5, time_fs, cfg.fg_bgr, "55", false, "流媒体帧 · 暂未缓冲")
                draw_text(ass, cx, cy_img + gap, 5, ph_sub_fs, cfg.fg_bgr, "88", false, "缓冲经过此进度后将自动补图")
            else
                local ph = local_exists and "截帧中…" or "文件离线"
                draw_text(ass, cx, cy_img, 5, time_fs, cfg.fg_bgr, "75", false, ph)
            end
        end

        for slot = 0, L.per_page - 1 do
            local idx = start_idx + slot
            local entry = state.filtered[idx]
            if not entry then break end
            local c = L.cards[slot + 1]
            local is_sel = (state.selected[entry.uid] == true)
            local is_cur = (idx == state.cursor)
            local is_hov = (idx == state.hovered)

            -- 卡片外框与底座（先画卡片，位图仅贴上方 16:9，信息栏在位图外下方）
            local border_col, border_w, border_a
            if is_sel then
                border_col, border_w, border_a = cfg.accent, 2.5, "00"
            elseif is_cur then
                border_col, border_w, border_a = cfg.fg_bgr, 2, "20"
            elseif is_hov then
                border_col, border_w, border_a = cfg.fg_bgr, 1.5, "60"
            else
                border_col, border_w, border_a = cfg.fg_bgr, 1, "CC"
            end

            draw_round_rect(ass, c.x - 2, c.y - 2, c.w + 4, c.h + 4, 6,
                cfg.bg_bgr, "10", border_col, border_w, border_a)

            -- 上方 16:9 占位背景（无图或加载中显示柔和占位文字）
            draw_round_rect(ass, c.img_x, c.img_y, c.img_w, c.img_h, 0, "151418", "00", nil, 0)
            local local_exists = entry.is_network or check_entry_exists(entry)
            if not skip_bitmaps then
                local bgra_path = cfg.thumbs.ensure_bgra(entry, c.img_w, c.img_h, function()
                    schedule_thumb_render()
                end)
                if bgra_path then
                    local oid = OVERLAY_ID_BASE + slot
                    local _, overlay_err = mp.command_native({
                        "overlay-add", oid, c.img_x, c.img_y, bgra_path, 0, "bgra",
                        c.img_w, c.img_h, 4 * c.img_w
                    })
                    if not overlay_err then
                        state.active_ids[slot] = true
                        used_slots[slot] = true
                    else
                        draw_card_placeholder(c, entry, local_exists)
                    end
                else
                    draw_card_placeholder(c, entry, local_exists)
                end
            elseif not state.active_ids[slot] then
                draw_card_placeholder(c, entry, local_exists)
            end

            -- 信息栏顶缘 2px 极细进度微条（严格在 overlay-add 位图之外）
            local entry_len = tonumber(entry.length) or 0
            local entry_t   = tonumber(entry.time) or 0
            if entry_len > 0 and entry_t > 0.1 then
                -- 1px 深色隔离线 + 3px 深底槽 + 2px 高亮进度条，亮色/纯白画面下同样清晰醒目
                draw_round_rect(ass, c.x, c.info_y, c.w, 4, 0, "141216", "00", nil, 0)
                draw_round_rect(ass, c.x, c.info_y + 1, c.w, 2, 0, "343038", "00", nil, 0)
                local ratio = clamp(0, entry_t / entry_len, 1)
                local bar_w = math.max(3, math.floor(c.w * ratio))
                draw_round_rect(ass, c.x, c.info_y + 1, bar_w, 2, 0, "FEFBFF", is_sel and "00" or "20", nil, 0)
            end

            -- 下方紧凑双行信息栏（严格在 img_y + img_h 之下，绝不被 overlay-add 遮挡）
            local info_top = c.info_y + 4
            local info_body_h = math.max(20, c.info_h - 4)
            local row1_cy = info_top + math.floor(info_body_h * 0.30)
            local row2_cy = info_top + math.floor(info_body_h * 0.74)
            local cy = info_top + math.floor(info_body_h / 2)
            local inline_note = state.input_box and state.input_box.mode == "note" and state.input_box.target_uid == entry.uid
            if inline_note then
                -- 原位编辑备注：直接在当前卡片标题栏绘制高亮输入框，类似资源管理器 F2 重命名
                local eb_x = c.x + 4
                local eb_y = c.info_y + 4
                local eb_w = c.w - 8
                local eb_h = math.max(20, c.info_h - 6)
                draw_round_rect(ass, eb_x, eb_y, eb_w, eb_h, 3,
                    "161519", "00", cfg.fg_bgr, 1.3, "18")
                local raw_t = state.input_box.text or ""
                if raw_t == "" then
                    draw_text(ass, eb_x + 6, cy, 4, title_fs, cfg.fg_bgr, "78", false, "留空恢复原片名 |")
                else
                    local max_c = math.max(5, math.floor((eb_w - 14) / (title_fs * 0.80)))
                    local shown = raw_t
                    local total_c, starts, ii, nn = 0, {}, 1, #shown
                    while ii <= nn do
                        total_c = total_c + 1
                        starts[total_c] = ii
                        local b = shown:byte(ii)
                        ii = ii + ((b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4)
                    end
                    if total_c > max_c then
                        shown = "…" .. shown:sub(starts[total_c - max_c + 2])
                    end
                    draw_text(ass, eb_x + 6, cy, 4, title_fs, cfg.fg_bgr, "00", false, shown .. "|")
                end
            else
                local prefix = ""
                if is_sel then prefix = "[✓] " end
                if not local_exists then
                    prefix = prefix .. "[离线] "
                end
                local display_name = (entry.note and entry.note ~= "") and entry.note or entry.title
                local is_progress = (entry.time and entry.time > 0.1)
                local raw_time = is_progress and cfg.store.format_time(entry.time) or "文件"
                local time_label = (is_progress and c.w >= math.floor(260 * S)) and ("进度 " .. raw_time) or raw_time

                local time_px = math.ceil(utf8_display_width(time_label) * time_fs)
                local avail_px = c.w - 16
                    - time_px
                    - math.ceil(utf8_display_width(prefix) * title_fs) - 10
                local sq = state.search_query or ""
                -- 第一行：标题/备注（左，按真实像素宽度截断 + 搜索词高亮） + 进度时间戳（右 + 搜索词高亮）
                draw_text_hl(ass, c.x + 8, row1_cy, 4, title_fs,
                    is_sel and cfg.accent or cfg.fg_bgr, "05", is_cur or is_sel,
                    prefix, utf8_truncate_px(display_name, avail_px, title_fs), sq)
                local time_prefix = (is_progress and c.w >= math.floor(260 * S)) and "进度 " or ""
                draw_text_hl(ass, c.x + c.w - 8, row1_cy, 6, time_fs, cfg.fg_bgr, "20", false,
                    time_prefix, raw_time, sq)

                -- 第二行：完整带年加入时间（左 + 搜索词高亮） + 分组徽标（右 + 搜索词高亮）
                local added_full = format_added_date(entry.date)
                if added_full ~= "" then
                    draw_text_hl(ass, c.x + 8, row2_cy, 4, meta_fs, cfg.fg_bgr, "58", false,
                        "添加于 ", added_full, sq)
                end
                if entry.group and entry.group ~= "" and c.w >= math.floor(260 * S) then
                    draw_text_hl(ass, c.x + c.w - 8, row2_cy, 6, meta_fs, cfg.fg_bgr, "68", false,
                        "", utf8_truncate(entry.group, 8), sq)
                end
            end
        end

        if not skip_bitmaps then
            for slot = 0, MAX_SLOTS - 1 do
                if state.active_ids[slot] and not used_slots[slot] then
                    mp.command_native({ "overlay-remove", OVERLAY_ID_BASE + slot })
                    state.active_ids[slot] = nil
                end
            end
        end
    end

    -- 4. 底部分页与快捷键提示（mp.input 激活时隐藏左下角提示，彻底避免重叠）
    local bot_y = L.H - math.floor(L.bot_h / 2)
    local hint_fs = clamp(math.floor(13 * S), math.floor(L.H * 0.018), math.floor(17 * S))
    if not state.input_active then
        draw_text(ass, L.pad_x, bot_y, 4, hint_fs, cfg.fg_bgr, "55", false,
            "Enter 跳转 · TAB 切标签 · [/] 布局 · s 排序 · g 归组 · d 阅后即删 · e/E 导出 · F2 备注 · / 搜索 · Ctrl+A 全选 · Ctrl+Z 撤销 · DEL 删除 · ESC 关闭")
    end

    local page_str = string.format("◀  第 %d / %d 页  ▶", state.page, total_pages)
    local page_fs  = hint_fs + 1
    local hov_page = (state.hovered_ui == "prev" or state.hovered_ui == "next")
    draw_text(ass, L.W - L.pad_x, bot_y, 6, page_fs, cfg.fg_bgr, hov_page and "00" or "20", true, page_str)
    local page_w = math.max(120, math.ceil(utf8_display_width(page_str) * page_fs) + 16)
    local half_w = math.floor(page_w / 2)
    L.prev_rect = { x = L.W - L.pad_x - page_w, y = L.H - L.bot_h, w = half_w, h = L.bot_h }
    L.next_rect = { x = L.W - L.pad_x - half_w, y = L.H - L.bot_h, w = half_w, h = L.bot_h }

    ass_overlay.res_x = L.W
    ass_overlay.res_y = L.H
    ass_overlay.data  = ass.text
    ass_overlay:update()
end

local function hit_test_card(mx, my)
    local L = state.layout
    if not L then return nil end
    local start_idx = (state.page - 1) * L.per_page + 1
    for slot = 0, L.per_page - 1 do
        local idx = start_idx + slot
        if not state.filtered[idx] then break end
        local c = L.cards[slot + 1]
        if mx >= c.x and mx <= c.x + c.w and my >= c.y and my <= c.y + c.h then
            return idx
        end
    end
    return nil
end

local function hit_test_rect(r, mx, my)
    return r and mx >= r.x and mx <= r.x + r.w and my >= r.y and my <= r.y + r.h
end

local function move_cursor(delta)
    if #state.filtered == 0 or not state.layout then return end
    state.cursor = clamp(1, state.cursor + delta, #state.filtered)
    state.page   = math.floor((state.cursor - 1) / state.layout.per_page) + 1
    local cur = state.filtered[state.cursor]
    state.selected = cur and { [cur.uid] = true } or {}
    state.anchor   = state.cursor
    render()
end

local function change_page(delta)
    if not state.layout or #state.filtered == 0 then return end
    local total_pages = math.max(1, math.ceil(#state.filtered / state.layout.per_page))
    local np = clamp(1, state.page + delta, total_pages)
    if np ~= state.page then
        state.page   = np
        state.cursor = (np - 1) * state.layout.per_page + 1
        render()
    end
end

local function start_tab_anim(target_tr)
    if not target_tr then return end
    if tab_anim.timer then tab_anim.timer:kill(); tab_anim.timer = nil end
    tab_anim.from_x  = tab_anim.cur_x or target_tr.x
    tab_anim.from_w  = tab_anim.cur_w or target_tr.w
    tab_anim.to_x    = target_tr.x
    tab_anim.to_w    = target_tr.w
    tab_anim.start_t = mp.get_time()
    tab_anim.timer   = mp.add_periodic_timer(1 / 60, function()
        if not is_open then
            if tab_anim.timer then tab_anim.timer:kill(); tab_anim.timer = nil end
            return
        end
        local p = clamp(0, (mp.get_time() - tab_anim.start_t) / tab_anim.duration, 1)
        local ease = 1 - (1 - p) ^ 3
        tab_anim.cur_x = tab_anim.from_x + (tab_anim.to_x - tab_anim.from_x) * ease
        tab_anim.cur_w = tab_anim.from_w + (tab_anim.to_w - tab_anim.from_w) * ease
        render(true)
        if p >= 1 then
            tab_anim.cur_x = tab_anim.to_x
            tab_anim.cur_w = tab_anim.to_w
            if tab_anim.timer then tab_anim.timer:kill(); tab_anim.timer = nil end
        end
    end)
end

local function cycle_layout(delta)
    local cur_idx = 1
    for i, m in ipairs(LAYOUT_MODES) do
        if m.id == state.layout_mode then cur_idx = i; break end
    end
    local next_idx = ((cur_idx - 1 + delta) % #LAYOUT_MODES) + 1
    state.layout_mode = LAYOUT_MODES[next_idx].id
    if cfg.callbacks.on_layout_change then
        cfg.callbacks.on_layout_change(state.layout_mode)
    end
    local L = compute_layout()
    if L then
        state.page = math.floor((math.max(1, state.cursor) - 1) / L.per_page) + 1
    end
    render(false)
end

local function cycle_sort()
    local cur_idx = 1
    for i, m in ipairs(SORT_MODES) do
        if m.id == state.sort_mode then cur_idx = i; break end
    end
    local next_idx = (cur_idx % #SORT_MODES) + 1
    state.sort_mode = SORT_MODES[next_idx].id
    state.page = 1
    state.cursor = 1
    rebuild_filtered()
    render(false)
end

local function cycle_tab()
    if #state.tabs < 2 then return end
    local next_id = state.active_tab
    for i, t in ipairs(state.tabs) do
        if t.id == state.active_tab then
            next_id = state.tabs[(i % #state.tabs) + 1].id
            break
        end
    end
    state.active_tab = next_id
    state.page = 1; state.cursor = 1; state.selected = {}
    rebuild_filtered()
    render(false)
    if state.layout and state.layout.tab_rects then
        for _, tr in ipairs(state.layout.tab_rects) do
            if tr.id == next_id then start_tab_anim(tr); break end
        end
    end
end

local function toggle_delete_on_jump()
    state.delete_on_jump = not state.delete_on_jump
    if cfg.callbacks.on_toggle_delete_on_jump then
        cfg.callbacks.on_toggle_delete_on_jump(state.delete_on_jump)
    end
    render(true)
end

local function handle_click(mod)
    local mp_pos = mp.get_property_native("mouse-pos")
    if not mp_pos or not state.layout then return end
    local mx, my = mp_pos.x, mp_pos.y

    -- 1. 命中顶部 Tab（平滑滑动切换）
    for _, tr in ipairs(state.layout.tab_rects) do
        if hit_test_rect(tr, mx, my) then
            if state.active_tab == tr.id then return end
            state.active_tab = tr.id
            state.page = 1
            state.cursor = 1
            state.selected = {}
            rebuild_filtered()
            render(false)
            start_tab_anim(tr)
            return
        end
    end
    -- 1a. 命中顶部溢出切换胶囊 “…”
    if hit_test_rect(state.layout.tab_more_rect, mx, my) then cycle_tab(); return end
    -- 1b. 命中顶部右侧阅后即删/布局/排序微钮
    if hit_test_rect(state.layout.del_jump_rect, mx, my) then toggle_delete_on_jump(); return end
    if hit_test_rect(state.layout.layout_rect, mx, my) then cycle_layout(1); return end
    if hit_test_rect(state.layout.sort_rect, mx, my) then cycle_sort(); return end
    -- 2. 命中底部分页
    if hit_test_rect(state.layout.prev_rect, mx, my) then change_page(-1); return end
    if hit_test_rect(state.layout.next_rect, mx, my) then change_page(1); return end

    -- 3. 命中书签卡片
    local idx = hit_test_card(mx, my)
    if not idx then
        M.close()
        return
    end
    local entry = state.filtered[idx]
    local now = mp.get_time()

    if mod == "ctrl" then
        if state.selected[entry.uid] then state.selected[entry.uid] = nil
        else state.selected[entry.uid] = true end
        state.cursor = idx
        state.anchor = idx
        state.last_click_uid = nil
        render(true)
        return
    elseif mod == "shift" then
        state.selected = {}
        local lo, hi = math.min(state.anchor, idx), math.max(state.anchor, idx)
        for i = lo, hi do
            if state.filtered[i] then state.selected[state.filtered[i].uid] = true end
        end
        state.cursor = idx
        state.last_click_uid = nil
        render(true)
        return
    end

    -- 多选状态下（如 Ctrl+A 全选后）：左键点击某项直接反选/切换该项，不清空其余选中
    if selected_count() > 1 then
        if state.selected[entry.uid] then
            state.selected[entry.uid] = nil
        else
            state.selected[entry.uid] = true
        end
        state.cursor = idx
        state.anchor = idx
        state.last_click_uid = nil
        render(true)
        return
    end

    -- 单选/未选状态：检测双击跳转，否则单选
    if state.last_click_uid == entry.uid and (now - state.last_click_t) <= 0.38 then
        state.last_click_uid = nil
        if cfg.callbacks.on_jump then cfg.callbacks.on_jump(entry) end
        return
    end

    state.last_click_uid = entry.uid
    state.last_click_t   = now
    state.cursor   = idx
    state.anchor   = idx
    state.selected = { [entry.uid] = true }
    render(true)
end

local function handle_delete()
    if #state.filtered == 0 then return end
    local targets = {}
    for uid in pairs(state.selected) do targets[uid] = true end
    if next(targets) == nil and state.filtered[state.cursor] then
        targets[state.filtered[state.cursor].uid] = true
    end
    if next(targets) == nil then return end
    if cfg.callbacks.on_delete then
        cfg.callbacks.on_delete(targets)
    end
end

local INPUT_KEY_BINDINGS = {}

local function utf8_pop_char(s)
    if not s or #s == 0 then return "" end
    local i = #s
    while i > 1 and s:byte(i) >= 0x80 and s:byte(i) < 0xC0 do
        i = i - 1
    end
    return s:sub(1, i - 1)
end

local KEY_BINDINGS = {}
local GRID_SHIELD_NAMES = {}
local PASS_THROUGH_SYSTEM_KEYS = {
    ["mouse_move"] = true, ["mouse_enter"] = true, ["mouse_leave"] = true,
    ["close_win"] = true, ["power"] = true, ["unmapped"] = true, ["any_unicode"] = true,
}

-- 规范化键名：仅循环剥离已知修饰键前缀（ctrl+/shift+/alt+/meta+）转小写，
-- 保留单 ASCII 字母主键原始大小写及 `+` 等特殊主键，避免大小写双绑键穿透
local function normalize_key_id(k)
    if type(k) ~= "string" then return "" end
    local mods = {}
    local rest = k
    while true do
        local m, after = rest:match("^([A-Za-z]+)%+(.+)$")
        if not m then break end
        local ml = m:lower()
        if ml == "ctrl" or ml == "shift" or ml == "alt" or ml == "meta" then
            mods[#mods + 1] = ml
            rest = after
        else
            break
        end
    end
    local key_part
    if #rest == 1 and rest:match("^[A-Za-z]$") then
        key_part = rest
    else
        key_part = rest:lower()
    end
    if #mods > 0 then
        return table.concat(mods, "+") .. "+" .. key_part
    end
    return key_part
end

local function bind_grid_keys()
    local owned = {}
    for _, kb in ipairs(KEY_BINDINGS) do
        owned[normalize_key_id(kb[1])] = true
        mp.add_forced_key_binding(kb[1], kb[2], kb[3], kb[4])
    end
    GRID_SHIELD_NAMES = {}
    local bindings = mp.get_property_native("input-bindings") or {}
    local seen = {}
    local idx = 0
    local script_name = mp.get_script_name()
    local my_sec = "input_forced_" .. script_name
    local open_binding_full = "script-binding " .. script_name .. "/open-list"
    local open_msg_full = "script-message-to " .. script_name .. " open-list"

    -- 识别用户绑定给本脚本 open-list 的快捷键（兼容 script-binding 与 script-message-to，不硬编码 h）
    -- 仅在网格态允许再次按下同一快捷键关闭书签；输入框打开时会先 unbind_grid_keys 并转为正常打字
    local toggle_close_keys = {}
    for _, b in ipairs(bindings) do
        local k = b and b.key
        local cmd = b and b.cmd
        if k and k ~= "" and type(cmd) == "string" and b.section ~= my_sec then
            if cmd:find(open_binding_full, 1, true)
                or cmd:find("script-binding visual_bookmark/open-list", 1, true)
                or cmd:find(open_msg_full, 1, true)
                or cmd:find("script-message-to visual_bookmark open-list", 1, true)
            then
                toggle_close_keys[normalize_key_id(k)] = true
            end
        end
    end

    for _, b in ipairs(bindings) do
        local k = b and b.key
        if k and k ~= "" and b.section ~= my_sec then
            local kl = k:lower()
            local nk = normalize_key_id(k)
            if not owned[nk] and not seen[nk] and not PASS_THROUGH_SYSTEM_KEYS[kl] then
                seen[nk] = true
                idx = idx + 1
                local bname = "bm_gblk_" .. idx
                table.insert(GRID_SHIELD_NAMES, bname)
                if toggle_close_keys[nk] then
                    mp.add_forced_key_binding(k, bname, function() M.close() end)
                else
                    mp.add_forced_key_binding(k, bname, function() end)
                end
            end
        end
    end
end

local function unbind_grid_keys()
    for _, bname in ipairs(GRID_SHIELD_NAMES) do
        mp.remove_key_binding(bname)
    end
    GRID_SHIELD_NAMES = {}
    for _, kb in ipairs(KEY_BINDINGS) do
        mp.remove_key_binding(kb[2])
    end
end

local function close_input_box(cancelled, skip_reopen)
    local ib = state.input_box
    if not ib then return end
    state.input_box = nil
    state.input_active = false
    for _, kb in ipairs(INPUT_KEY_BINDINGS) do
        mp.remove_key_binding(kb)
    end
    INPUT_KEY_BINDINGS = {}
    if ib.prev_ime ~= nil then
        mp.set_property_bool("input-ime", ib.prev_ime)
    end
    if cancelled and ib.on_cancel then
        ib.on_cancel()
    end
    if is_open and not skip_reopen then
        bind_grid_keys()
        render(false)
    end
end

local function open_input_box(opts)
    if state.input_box then close_input_box(true) end
    unbind_grid_keys()
    local prev_ime = mp.get_property_bool("input-ime", false)
    mp.set_property_bool("input-ime", true)

    state.input_active = true
    state.input_box = {
        mode        = opts.mode or "search",
        target_uid  = opts.target_uid,
        label       = opts.label or "输入",
        placeholder = opts.placeholder or "",
        text        = opts.default_text or "",
        prev_ime    = prev_ime,
        on_change   = opts.on_change,
        on_submit   = opts.submit,
        on_cancel   = opts.on_cancel,
        on_tab      = opts.on_tab,
    }

    local owned_in_keys = {}
    local function bind_in(key, name, fn, flags)
        owned_in_keys[normalize_key_id(key)] = true
        table.insert(INPUT_KEY_BINDINGS, name)
        mp.add_forced_key_binding(key, name, fn, flags)
    end

    local function apply_text_change()
        local ib = state.input_box
        if not ib then return end
        if ib.on_change then
            ib.on_change(ib.text)
        else
            render(true)
        end
    end

    -- 对齐 uosc/elements/Menu.lua:1098：mpv ANY_UNICODE 派发 event="press"（仅过滤 "up"）
    bind_in("ANY_UNICODE", "bm_in_uni", function(info)
        if not state.input_box or not info then return end
        if info.event == "up" then return end
        local ch = info.key_text
        if not ch or ch == "" then
            if info.key_name then
                local kp = info.key_name:match("^KP_?([0-9])$")
                if kp then ch = kp
                elseif info.key_name == "KP_DEC" then ch = "."
                end
            end
        end
        if not ch or ch == "" then return end
        if ch:byte(1) < 0x20 then return end
        state.input_box.text = state.input_box.text .. ch
        apply_text_change()
    end, { complex = true })

    bind_in("SPACE", "bm_in_space", function()
        if not state.input_box then return end
        state.input_box.text = state.input_box.text .. " "
        apply_text_change()
    end, { repeatable = true })

    -- 显式接管小键盘按键（mpv 中 KP0..KP9 不在 ANY_UNICODE 内，防止穿透触发倍速/暂停指令）
    for d = 0, 9 do
        local ch = tostring(d)
        bind_in("KP" .. ch, "bm_in_kp" .. ch, function()
            if not state.input_box then return end
            state.input_box.text = state.input_box.text .. ch
            apply_text_change()
        end, { repeatable = true })
    end
    local kp_syms = {
        { "KP_DEC", "." }, { "KP_ADD", "+" }, { "KP_SUBTRACT", "-" },
        { "KP_MULTIPLY", "*" }, { "KP_DIVIDE", "/" },
    }
    for _, pair in ipairs(kp_syms) do
        local k, sym = pair[1], pair[2]
        bind_in(k, "bm_in_" .. k:lower(), function()
            if not state.input_box then return end
            state.input_box.text = state.input_box.text .. sym
            apply_text_change()
        end, { repeatable = true })
    end

    bind_in("BS", "bm_in_bs", function()
        if not state.input_box then return end
        state.input_box.text = utf8_pop_char(state.input_box.text)
        apply_text_change()
    end, { repeatable = true })

    bind_in("CTRL+BS", "bm_in_clr1", function()
        if not state.input_box then return end
        state.input_box.text = ""
        apply_text_change()
    end)

    bind_in("CTRL+u", "bm_in_clr2", function()
        if not state.input_box then return end
        state.input_box.text = ""
        apply_text_change()
    end)

    bind_in("CTRL+v", "bm_in_paste", function()
        if not state.input_box then return end
        local clip = mp.get_property("clipboard/text") or ""
        clip = clip:gsub("[\r\n]+", " ")
        if clip ~= "" then
            state.input_box.text = state.input_box.text .. clip
            apply_text_change()
        end
    end)

    local function submit_input()
        local ib = state.input_box
        if not ib then return end
        local final_text = ib.text
        local mode = ib.mode
        local cb = ib.on_submit
        if mode == "search" then
            local target = state.filtered[state.cursor] or state.filtered[1]
            if target and cfg.callbacks.on_jump then
                close_input_box(false, true)
                cfg.callbacks.on_jump(target)
                if is_open then
                    bind_grid_keys()
                    render(false)
                end
                return
            end
        end
        close_input_box(false, false)
        if cb then cb(final_text) end
    end

    -- 全面接管鼠标与导航键，彻底防止输入框打开时点击/双击/滚轮/方向键/功能键穿透给 mpv
    local function handle_input_click(mod)
        local ib = state.input_box
        if not ib then return end
        local mp_pos = mp.get_property_native("mouse-pos")
        if not mp_pos or not state.layout then return end
        local mx, my = mp_pos.x, mp_pos.y

        -- 点击顶部输入条内部：保持输入焦点不做任何操作
        if ib.mode ~= "note" and my <= state.layout.top_h then
            return
        end

        if ib.mode == "search" then
            -- 翻页按钮
            if hit_test_rect(state.layout.prev_rect, mx, my) then change_page(-1); return end
            if hit_test_rect(state.layout.next_rect, mx, my) then change_page(1); return end

            -- 命中搜索结果卡片：单击选中，双击关闭输入框并跳转
            local idx = hit_test_card(mx, my)
            if idx then
                local entry = state.filtered[idx]
                local now = mp.get_time()
                if mod == "ctrl" then
                    if state.selected[entry.uid] then state.selected[entry.uid] = nil
                    else state.selected[entry.uid] = true end
                    state.cursor = idx
                    state.anchor = idx
                    state.last_click_uid = nil
                    render(true)
                    return
                elseif mod == "shift" then
                    state.selected = {}
                    local lo, hi = math.min(state.anchor, idx), math.max(state.anchor, idx)
                    for i = lo, hi do
                        if state.filtered[i] then state.selected[state.filtered[i].uid] = true end
                    end
                    state.cursor = idx
                    state.last_click_uid = nil
                    render(true)
                    return
                end
                if state.last_click_uid == entry.uid and (now - state.last_click_t) <= 0.38 then
                    state.last_click_uid = nil
                    close_input_box(false)
                    if cfg.callbacks.on_jump then cfg.callbacks.on_jump(entry) end
                    return
                end
                state.last_click_uid = entry.uid
                state.last_click_t   = now
                state.cursor   = idx
                state.anchor   = idx
                state.selected = { [entry.uid] = true }
                render(true)
                return
            end
            -- 点击空白处：退出搜索输入框（保留当前搜索结果），不穿透给 mpv
            close_input_box(false)
            return
        end

        -- note / group 模式下点击外部：取消输入，不穿透
        close_input_box(true)
    end

    local function move_search_cursor(delta)
        if not state.input_box or state.input_box.mode ~= "search" then return end
        move_cursor(delta)
    end

    bind_in("MBTN_LEFT",       "bm_in_lclick",     function() handle_input_click(nil) end)
    bind_in("MBTN_LEFT_DBL",   "bm_in_ldbl",       function() end)
    bind_in("CTRL+MBTN_LEFT",  "bm_in_ctrl_click", function() handle_input_click("ctrl") end)
    bind_in("SHIFT+MBTN_LEFT", "bm_in_shift_click",function() handle_input_click("shift") end)
    bind_in("MBTN_MID",        "bm_in_mclick",     function() end)
    bind_in("MBTN_BACK",       "bm_in_mback",      function() end)
    bind_in("MBTN_FORWARD",    "bm_in_mfwd",       function() end)
    bind_in("MBTN_RIGHT",      "bm_in_rclick",     function() close_input_box(true) end)
    bind_in("WHEEL_UP",        "bm_in_wup",        function() if state.input_box and state.input_box.mode == "search" then change_page(-1) end end)
    bind_in("WHEEL_DOWN",      "bm_in_wdn",        function() if state.input_box and state.input_box.mode == "search" then change_page(1) end end)
    bind_in("PGUP",            "bm_in_pgup",       function() if state.input_box and state.input_box.mode == "search" then change_page(-1) end end)
    bind_in("PGDWN",           "bm_in_pgdn",       function() if state.input_box and state.input_box.mode == "search" then change_page(1) end end)
    bind_in("UP",              "bm_in_up",         function() move_search_cursor(-(state.layout and state.layout.cols or 3)) end, { repeatable = true })
    bind_in("DOWN",            "bm_in_down",       function() move_search_cursor(state.layout and state.layout.cols or 3) end, { repeatable = true })
    bind_in("LEFT",            "bm_in_left",       function() move_search_cursor(-1) end, { repeatable = true })
    bind_in("RIGHT",           "bm_in_right",      function() move_search_cursor(1) end, { repeatable = true })

    -- 搜索模式下直接支持 DEL 删除选中书签 & CTRL+a 全选结果；其余输入模式吞掉防穿透
    bind_in("DEL", "bm_in_del", function()
        if state.input_box and state.input_box.mode == "search" then
            handle_delete()
        end
    end)
    bind_in("CTRL+a", "bm_in_selall", function()
        if state.input_box and state.input_box.mode == "search" then
            state.selected = {}
            for _, e in ipairs(state.filtered) do state.selected[e.uid] = true end
            render(true)
        end
    end)
    for _, sk in ipairs({ "HOME", "END", "INS", "MENU", "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12" }) do
        bind_in(sk, "bm_in_blk_" .. sk:lower(), function() end)
    end

    bind_in("ENTER", "bm_in_ok", submit_input)
    bind_in("KP_ENTER", "bm_in_kp_ok", submit_input)

    -- 接管 TAB 防止穿透触发 mpv 内置 stats 面板；搜索模式下支持切换搜索范围 Tab
    bind_in("TAB", "bm_in_tab", function()
        if state.input_box and state.input_box.on_tab then
            state.input_box.on_tab()
        end
    end)

    bind_in("ESC", "bm_in_esc", function()
        close_input_box(true)
    end)

    -- 动态接管 input.conf 与其他脚本中的全部其余按键（单字符键转成文本输入，组合键/功能键屏蔽）
    local bindings = mp.get_property_native("input-bindings") or {}
    local seen_in = {}
    local bidx = 0
    local my_sec = "input_forced_" .. mp.get_script_name()
    for _, b in ipairs(bindings) do
        local k = b and b.key
        if k and k ~= "" and b.section ~= my_sec then
            local kl = k:lower()
            local nk = normalize_key_id(k)
            if not owned_in_keys[nk] and not seen_in[nk] and not PASS_THROUGH_SYSTEM_KEYS[kl] then
                seen_in[nk] = true
                bidx = bidx + 1
                if #k == 1 and k:byte(1) >= 0x21 and k:byte(1) <= 0x7E then
                    local ch = k
                    bind_in(k, "bm_in_ch_" .. bidx, function()
                        if not state.input_box then return end
                        state.input_box.text = state.input_box.text .. ch
                        apply_text_change()
                    end, { repeatable = true })
                else
                    bind_in(k, "bm_in_dyn_" .. bidx, function() end)
                end
            end
        end
    end

    render(true)
end

local function handle_edit_note()
    if selected_count() > 1 then
        M.show_toast("无法多选编辑备注", "请先单选一条书签后再按 F2", nil, "808AFF")
        return
    end
    local entry = state.filtered[state.cursor]
    if not entry then return end
    open_input_box({
        mode = "note",
        target_uid = entry.uid,
        label = "备注",
        placeholder = "留空恢复原片名",
        default_text = (entry.note and entry.note ~= "") and entry.note or entry.title,
        submit = function(text)
            if cfg.callbacks.on_edit_note then
                cfg.callbacks.on_edit_note(entry, text or "")
            end
        end,
    })
end

local function active_tab_label()
    for _, t in ipairs(state.tabs) do
        if t.id == state.active_tab then return t.label end
    end
    return "全部"
end

local function handle_search()
    local prev_query = state.search_query
    local prev_tab = state.active_tab
    open_input_box({
        mode = "search",
        label = "搜索 · " .. active_tab_label(),
        placeholder = "搜片名/备注/时间戳（留空清除）",
        default_text = state.search_query,
        on_tab = function()
            if #state.tabs < 2 then return end
            local next_id = state.active_tab
            for i, t in ipairs(state.tabs) do
                if t.id == state.active_tab then
                    next_id = state.tabs[(i % #state.tabs) + 1].id
                    break
                end
            end
            state.active_tab = next_id
            tab_anim.cur_x = nil
            tab_anim.cur_w = nil
            state.page = 1
            state.cursor = 1
            if state.input_box then
                state.input_box.label = "搜索 · " .. active_tab_label()
            end
            rebuild_filtered()
            render(false)
        end,
        on_change = function(text)
            state.search_query = (text or ""):gsub("^%s*(.-)%s*$", "%1")
            state.page = 1
            state.cursor = 1
            rebuild_filtered()
            render(false)
        end,
        submit = function(text)
            state.search_query = (text or ""):gsub("^%s*(.-)%s*$", "%1")
            state.page = 1
            state.cursor = 1
            rebuild_filtered()
            render(false)
        end,
        on_cancel = function()
            state.search_query = prev_query
            state.active_tab = prev_tab
            tab_anim.cur_x = nil
            tab_anim.cur_w = nil
            state.page = 1
            state.cursor = 1
            rebuild_filtered()
        end,
    })
end

local function handle_set_group()
    if #state.filtered == 0 then return end
    local targets = {}
    for uid in pairs(state.selected) do targets[uid] = true end
    local focus = state.filtered[state.cursor]
    if next(targets) == nil and focus then
        targets[focus.uid] = true
    end
    if next(targets) == nil then return end
    local default_group = (focus and focus.group) or ""
    open_input_box({
        mode = "group",
        label = "归入分组",
        placeholder = "输入分组名（留空清除分组）",
        default_text = default_group,
        submit = function(text)
            local new_group = (text or ""):gsub("[|\r\n]", ""):gsub("^%s*(.-)%s*$", "%1")
            if cfg.callbacks.on_set_group then
                cfg.callbacks.on_set_group(targets, new_group)
            end
        end,
    })
end

local function handle_export_chapters()
    if cfg.callbacks.on_export_chapters then
        cfg.callbacks.on_export_chapters(state.filtered[state.cursor])
    end
end

local function handle_export_screenshots()
    if not cfg.callbacks.on_export_screenshots then return end
    local targets = {}
    if selected_count() > 0 then
        for _, e in ipairs(state.filtered) do
            if state.selected[e.uid] then
                table.insert(targets, e)
            end
        end
    else
        for _, e in ipairs(state.filtered) do
            table.insert(targets, e)
        end
    end
    cfg.callbacks.on_export_screenshots(targets)
end

local function handle_esc()
    if state.search_query ~= "" then
        state.search_query = ""
        rebuild_filtered()
        render(false)
    elseif selected_count() > 1 then
        local cur = state.filtered[state.cursor]
        state.selected = cur and { [cur.uid] = true } or {}
        render(true)
    else
        M.close()
    end
end

local function hit_test_ui(mx, my)
    local L = state.layout
    if not L then return nil end
    if hit_test_rect(L.del_jump_rect, mx, my) then return "del_jump" end
    if hit_test_rect(L.layout_rect, mx, my) then return "layout" end
    if hit_test_rect(L.sort_rect, mx, my) then return "sort" end
    if hit_test_rect(L.tab_more_rect, mx, my) then return "tab_more" end
    if hit_test_rect(L.prev_rect, mx, my) then return "prev" end
    if hit_test_rect(L.next_rect, mx, my) then return "next" end
    for _, tr in ipairs(L.tab_rects or {}) do
        if hit_test_rect(tr, mx, my) then return "tab:" .. tr.id end
    end
    return nil
end

local function on_mouse_move(_, pos)
    if not is_open or not pos then return end
    local idx = hit_test_card(pos.x, pos.y)
    local ui_hit = idx and nil or hit_test_ui(pos.x, pos.y)
    if idx ~= state.hovered or ui_hit ~= state.hovered_ui then
        state.hovered = idx
        state.hovered_ui = ui_hit
        render(true)
    end
end

local function on_dim_change(_, dim)
    if not is_open then return end
    if dim and dim.w and dim.h then
        if dim.w == state.last_dim_w and dim.h == state.last_dim_h then
            return
        end
        state.last_dim_w = dim.w
        state.last_dim_h = dim.h
    end
    if tab_anim.timer then tab_anim.timer:kill(); tab_anim.timer = nil end
    tab_anim.cur_x = nil
    tab_anim.cur_w = nil
    -- 窗口拖拽缩放期间立即清除旧尺寸/旧坐标的 overlay-add 位图并实时重绘 ASS 卡片底框，消除左上角错位残影
    clear_bitmap_overlays()
    render(true)
    if toast_state.active and not toast_state.timer then
        local a = toast_state.active
        render_toast_frame(a.title, a.subtitle, a.meta, a.accent_bgr, 1, 0)
    end
    if resize_timer then resize_timer:kill() end
    resize_timer = mp.add_timeout(0.12, function()
        resize_timer = nil
        render(false)
    end)
end

KEY_BINDINGS = {
    { "ESC",            "bm_esc",        handle_esc },
    { "MBTN_RIGHT",     "bm_rclick",     handle_esc },
    { "MBTN_LEFT",      "bm_lclick",     function() handle_click(nil) end },
    { "MBTN_LEFT_DBL",  "bm_ldbl",       function() end },
    { "MBTN_MID",       "bm_mclick",     function() end },
    { "MBTN_BACK",      "bm_mback",      function() end },
    { "MBTN_FORWARD",   "bm_mfwd",       function() end },
    { "SPACE",          "bm_blk_space",  function() end },
    { "CTRL+MBTN_LEFT", "bm_ctrl_click", function() handle_click("ctrl") end },
    { "SHIFT+MBTN_LEFT","bm_shift_click",function() handle_click("shift") end },
    { "ENTER",          "bm_enter",      function()
        local e = state.filtered[state.cursor]
        if e and cfg.callbacks.on_jump then cfg.callbacks.on_jump(e) end
    end },
    { "UP",             "bm_up",         function() move_cursor(-(state.layout and state.layout.cols or 3)) end, { repeatable = true } },
    { "DOWN",           "bm_down",       function() move_cursor(state.layout and state.layout.cols or 3) end,    { repeatable = true } },
    { "LEFT",           "bm_left",       function() move_cursor(-1) end, { repeatable = true } },
    { "RIGHT",          "bm_right",      function() move_cursor(1) end,  { repeatable = true } },
    { "PGUP",           "bm_pgup",       function() change_page(-1) end },
    { "PGDWN",          "bm_pgdn",       function() change_page(1) end },
    { "WHEEL_UP",       "bm_wup",        function() change_page(-1) end },
    { "WHEEL_DOWN",     "bm_wdn",        function() change_page(1) end },
    { "DEL",            "bm_del",        handle_delete },
    { "CTRL+z",         "bm_undo",       function()
        if cfg.callbacks.on_undo then cfg.callbacks.on_undo() end
    end },
    { "CTRL+a",         "bm_selall",     function()
        state.selected = {}
        for _, e in ipairs(state.filtered) do state.selected[e.uid] = true end
        render(true)
    end },
    { "F2",             "bm_edit",       handle_edit_note },
    { "CTRL+f",         "bm_search1",    handle_search },
    { "/",              "bm_search2",    handle_search },
    { "[",              "bm_layout_prev",function() cycle_layout(-1) end },
    { "]",              "bm_layout_next",function() cycle_layout(1) end },
    { "s",              "bm_sort",       cycle_sort },
    { "d",              "bm_del_jump",   toggle_delete_on_jump },
    { "g",              "bm_group1",     handle_set_group },
    { "G",              "bm_group2",     handle_set_group },
    { "e",              "bm_exp_ch",     handle_export_chapters },
    { "E",              "bm_exp_shot",   handle_export_screenshots },
    { "TAB",            "bm_tab",        cycle_tab },
}

local function stop_toast_timers()
    if toast_state.timer then toast_state.timer:kill(); toast_state.timer = nil end
    if toast_state.hold_timer then toast_state.hold_timer:kill(); toast_state.hold_timer = nil end
end

local function dismiss_toast()
    stop_toast_timers()
    toast_state.active = nil
    toast_overlay:remove()
end

render_toast_frame = function(title, subtitle, meta, dot_bgr, opacity, y_offset, force_style)
    local dim = mp.get_property_native("osd-dimensions")
    if not dim or dim.w < 200 or dim.h < 150 then return end
    local W, H = dim.w, dim.h
    local hidpi = mp.get_property_number("display-hidpi-scale", 1) or 1
    local S = clamp(0.85, math.max(hidpi, H / 1080), 2.2)

    local title_fs = clamp(math.floor(18 * S), math.floor(H * 0.021), math.floor(24 * S))
    local sub_fs   = clamp(math.floor(14 * S), math.floor(H * 0.016), math.floor(18 * S))
    local pad_x    = math.floor(20 * S)
    local pad_y    = math.floor(13 * S)
    local gap_y    = math.floor(6 * S)
    local dot_r    = math.max(4, math.floor(4.5 * S))
    local dot_gap  = math.floor(10 * S)
    local meta_gap = math.floor(18 * S)
    local radius   = math.max(5, math.floor(6 * S))
    local border_w = math.max(1, math.floor(1.2 * S + 0.5))

    local has_sub  = (subtitle ~= nil and subtitle ~= "")
    local has_meta = (meta ~= nil and meta ~= "")

    -- 网格打开期间：vo=gpu-next 下 overlay-add 位图绘制在 ASS 之上，
    -- 因此将 Toast 收拢为紧凑单行胶囊并严格放在顶部安全栏 (0..top_h) 内居中，物理避开卡片缩略图
    local use_compact = (force_style == "compact")
        or (force_style ~= "card" and is_open and state.layout and state.layout.top_h and state.layout.top_h >= 36)
    if use_compact and state.layout and state.layout.top_h and state.layout.top_h >= 36 then
        if toast_state.active then toast_state.active.style = "compact" end
        local safe_h = state.layout.top_h
        local c_fs   = clamp(math.floor(14 * S), math.floor(safe_h * 0.28), math.floor(18 * S))
        local c_pad_x = math.floor(16 * S)
        local c_pad_y = math.max(5, math.floor((safe_h - c_fs) * 0.26))
        local c_box_h = math.min(safe_h - 8, c_fs + c_pad_y * 2)
        local c_dot_r = math.max(3, math.floor(4 * S))
        local c_dot_gap = math.floor(8 * S)
        local parts = { title }
        if has_sub then parts[#parts + 1] = subtitle end
        if has_meta then parts[#parts + 1] = meta end
        local line_txt = table.concat(parts, "  ·  ")
        local max_box_w = math.floor(W * 0.46)
        local text_max_px = math.max(80, max_box_w - c_pad_x * 2 - c_dot_r * 2 - c_dot_gap)
        line_txt = utf8_truncate_px(line_txt, text_max_px, c_fs)
        local c_box_w = clamp(
            math.floor(180 * S),
            math.ceil(utf8_display_width(line_txt) * c_fs) + c_pad_x * 2 + c_dot_r * 2 + c_dot_gap,
            max_box_w
        )
        local bx = math.floor((W - c_box_w) / 2)
        local max_by = math.max(2, safe_h - c_box_h - 4)
        local by = clamp(2, math.floor((safe_h - c_box_h) / 2) + math.floor(y_offset * 0.4), max_by)
        local cy = by + math.floor(c_box_h / 2)

        local ass = assdraw.ass_new()
        draw_round_rect(ass, bx, by, c_box_w, c_box_h, math.floor(c_box_h / 2),
            cfg.bg_bgr, alpha_hex(opacity, "18"), cfg.fg_bgr, border_w, alpha_hex(opacity, "C8"))
        draw_round_rect(ass, bx + c_pad_x, cy - c_dot_r, c_dot_r * 2, c_dot_r * 2, c_dot_r,
            dot_bgr or cfg.fg_bgr, alpha_hex(opacity, "08"), nil, 0)
        draw_text(ass, bx + c_pad_x + c_dot_r * 2 + c_dot_gap, cy, 4, c_fs,
            cfg.fg_bgr, alpha_hex(opacity, "00"), true, line_txt)

        toast_overlay.res_x = W
        toast_overlay.res_y = H
        toast_overlay.data  = ass.text
        toast_overlay:update()
        return
    end

    if toast_state.active then toast_state.active.style = "card" end
    local w_title = dot_r * 2 + dot_gap + utf8_display_width(title) * title_fs
    local w_meta  = has_meta and (meta_gap + utf8_display_width(meta) * sub_fs) or 0
    local row1_w  = w_title + w_meta
    local row2_w  = has_sub and (utf8_display_width(subtitle) * sub_fs) or 0
    local box_w   = clamp(math.floor(220 * S), math.ceil(math.max(row1_w, row2_w)) + pad_x * 2, math.floor(W * 0.58))
    local box_h   = pad_y * 2 + title_fs + (has_sub and (gap_y + sub_fs) or 0)

    -- 顶部居中悬浮（对齐 uosc 极简黑灰风格：自适应分辨率/HiDPI 缩放）
    local bx = math.floor((W - box_w) / 2)
    local by = clamp(math.floor(18 * S), math.floor(H * 0.028), math.floor(40 * S)) + math.floor(y_offset)

    local ass = assdraw.ass_new()
    draw_round_rect(ass, bx, by, box_w, box_h, radius,
        cfg.bg_bgr, alpha_hex(opacity, "28"), cfg.fg_bgr, border_w, alpha_hex(opacity, "DA"))

    -- 第一行：极简状态圆点 + 主标题（左） + 计数徽标（右）
    local row1_cy = by + pad_y + math.floor(title_fs / 2)
    draw_round_rect(ass, bx + pad_x, row1_cy - dot_r, dot_r * 2, dot_r * 2, dot_r,
        dot_bgr or cfg.fg_bgr, alpha_hex(opacity, "10"), nil, 0)
    draw_text(ass, bx + pad_x + dot_r * 2 + dot_gap, row1_cy, 4, title_fs,
        cfg.fg_bgr, alpha_hex(opacity, "00"), true, title)

    if has_meta then
        draw_text(ass, bx + box_w - pad_x, row1_cy, 6, sub_fs,
            cfg.fg_bgr, alpha_hex(opacity, "58"), false, meta)
    end

    -- 第二行（可选）：柔和次级标题
    if has_sub then
        local row2_y = by + pad_y + title_fs + gap_y
        draw_text(ass, bx + pad_x, row2_y, 7, sub_fs,
            cfg.fg_bgr, alpha_hex(opacity, "42"), false, subtitle)
    end

    toast_overlay.res_x = W
    toast_overlay.res_y = H
    toast_overlay.data  = ass.text
    toast_overlay:update()
end

function M.show_toast(title, subtitle, meta, accent_bgr)
    if not title or title == "" then return end
    stop_toast_timers()
    toast_state.active = {
        title = title,
        subtitle = subtitle,
        meta = meta,
        accent_bgr = accent_bgr,
        style = is_open and "compact" or "card",
    }

    local enter_dur = 0.12
    local hold_dur  = 1.80
    local exit_dur  = 0.16
    local start_t   = mp.get_time()

    local function start_exit()
        local exit_t = mp.get_time()
        local locked_style = toast_state.active and toast_state.active.style or (is_open and "compact" or "card")
        toast_state.timer = mp.add_periodic_timer(1 / 60, function()
            local p = clamp(0, (mp.get_time() - exit_t) / exit_dur, 1)
            local ease = p * p
            if p >= 1 then
                dismiss_toast()
                return
            end
            render_toast_frame(title, subtitle, meta, accent_bgr, 1 - ease, -6 * ease, locked_style)
        end)
    end

    toast_state.timer = mp.add_periodic_timer(1 / 60, function()
        local p = clamp(0, (mp.get_time() - start_t) / enter_dur, 1)
        local ease = 1 - (1 - p) ^ 3
        render_toast_frame(title, subtitle, meta, accent_bgr, ease, -6 * (1 - ease))
        if p >= 1 then
            if toast_state.timer then toast_state.timer:kill(); toast_state.timer = nil end
            toast_state.hold_timer = mp.add_timeout(hold_dur, function()
                toast_state.hold_timer = nil
                start_exit()
            end)
        end
    end)
    render_toast_frame(title, subtitle, meta, accent_bgr, 0.1, -6)
end

function M.init(options)
    cfg.store     = options.store
    cfg.thumbs    = options.thumbs
    cfg.callbacks = options.callbacks or {}
    cfg.groups    = options.groups or {}
    if options.font and options.font ~= "" then cfg.font = options.font end
    local saved_lm = find_layout_mode_info(options.saved_layout)
    if saved_lm then
        state.layout_mode = saved_lm.id
    elseif options.grid_layout and options.grid_layout ~= "" then
        state.layout_mode = get_layout_mode_info(options.grid_layout).id
    else
        state.layout_mode = LAYOUT_MODES[1].id
    end
    state.delete_on_jump = (options.delete_on_jump == true)
end

function M.is_open()
    return is_open
end

local EXISTS_CACHE_TTL = 20
local exists_cache = {} -- norm_path -> { exists = bool, ts = mp.get_time() }

check_entry_exists = function(e)
    if not e or e.is_network then return true end
    local key = (e.norm_path and e.norm_path ~= "") and e.norm_path or e.path
    if not key or key == "" then return false end
    local now = mp.get_time()
    local cached = exists_cache[key]
    if cached and (now - cached.ts) < EXISTS_CACHE_TTL then
        return cached.exists
    end
    local ok = cfg.store.file_exists(e.path)
    exists_cache[key] = { exists = ok, ts = now }
    return ok
end

function M.refresh(entries)
    state.all_entries = entries or {}
    if is_open then
        rebuild_tabs()
        if not tab_anim.timer then
            tab_anim.cur_x = nil
            tab_anim.cur_w = nil
        end
        rebuild_filtered()
        render(false)
    end
end

function M.open(entries)
    if is_open then M.close(); return end
    state.all_entries  = entries or {}
    state.search_query = ""
    state.selected     = {}
    state.hovered      = nil
    state.hovered_ui   = nil
    state.input_active = false
    state.page         = 1
    state.cursor       = 1
    state.anchor       = 1
    tab_anim.cur_x     = nil
    tab_anim.cur_w     = nil

    -- 动态构建分组标签：当前文件 / 全部 / 非空分组（带 group: 前缀防冲突）
    rebuild_tabs()

    -- 智能默认：当前文件有书签则默认展示“当前文件”，否则展示“全部”
    local cur_path = mp.get_property("path")
    local cur_norm = cur_path and cfg.store.normalize_for_hash(cur_path) or nil
    local has_cur  = false
    if cur_norm then
        for _, e in ipairs(state.all_entries) do
            if e.norm_path == cur_norm then has_cur = true; break end
        end
    end
    state.active_tab = has_cur and "current" or "all"

    is_open = true
    mp.set_property_bool("user-data/visual_bookmark/open", true)
    mp.commandv("script-message-to", "thumbfast", "clear")
    mp.commandv("script-message-to", "uosc", "close-menu")
    mp.commandv("script-message-to", "uosc", "disable-elements", "bookmark_grid",
        "window_border,timeline,controls,top_bar,volume,idle_indicator,audio_indicator,pause_indicator,buffering_indicator")

    bind_grid_keys()
    mp.observe_property("mouse-pos", "native", on_mouse_move)

    rebuild_filtered()
    if state.filtered[1] then state.selected[state.filtered[1].uid] = true end
    render(false)
    if state.layout then
        state.last_dim_w = state.layout.W
        state.last_dim_h = state.layout.H
    end
    mp.observe_property("osd-dimensions", "native", on_dim_change)
    -- 若打开网格瞬间仍有常规大 Toast 正在停留（例如刚按 g 保存书签后秒按 h 打开网格），立即切换为顶部安全区紧凑胶囊，避免被 overlay-add 缩略图遮挡
    if toast_state.active and not toast_state.timer then
        local a = toast_state.active
        render_toast_frame(a.title, a.subtitle, a.meta, a.accent_bgr, 1, 0)
    end
end

function M.close()
    if not is_open then return end
    is_open = false
    mp.set_property_bool("user-data/visual_bookmark/open", false)
    if state.input_box then close_input_box(true) end
    state.hovered_ui   = nil
    state.input_active = false
    if resize_timer then resize_timer:kill(); resize_timer = nil end
    if thumb_render_timer then thumb_render_timer:kill(); thumb_render_timer = nil end
    if tab_anim.timer then tab_anim.timer:kill(); tab_anim.timer = nil end
    if toast_state.active then dismiss_toast() end
    mp.unobserve_property(on_mouse_move)
    mp.unobserve_property(on_dim_change)
    unbind_grid_keys()
    clear_bitmap_overlays()
    ass_overlay:remove()
    mp.commandv("script-message-to", "uosc", "disable-elements", "bookmark_grid", "")
end

return M
