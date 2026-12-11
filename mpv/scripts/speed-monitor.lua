-- speed-monitor.lua
-- 方案 A：深度融入 uosc 控制栏的极简网络流测速与缓冲监控按钮
-- 固定使用单一 Material 矢量图标（默认 speed），通过右下角 badge 展示实时速率/缓冲百分比/OK
-- 悬停 tooltip 展示完整诊断信息；单击按钮或按快捷键（script-message toggle_net_speed）弹出 2 秒完整测速 OSD

local mp      = require("mp")
local assdraw = require("mp.assdraw")
local options = require("mp.options")
local utils   = require("mp.utils")

local opts = {
    refresh_interval   = 0.5,
    ema_alpha          = 0.35,
    icon               = "speed",
    complete_badge     = "已缓存",
    osd_duration       = 2,
    detail_toggle_mode = true,
    button_name        = "net_speed",
}
options.read_options(opts, "speed-monitor")

local timer              = nil
local seek_refresh_timer = nil
local smooth_bps         = nil
local zero_streak        = 0
local last_json          = nil
local last_push_time     = 0
local is_complete        = false

local HISTORY_MAX        = 60
local FADE_IN_SEC        = 0.12
local FADE_OUT_SEC       = 0.16
local history            = {}
local detail_overlay     = mp.create_osd_overlay("ass-events")
local detail_fade_timer  = nil
local detail_hide_timer  = nil
local detail_visible     = false
local detail_phase       = "hidden"
local detail_anim_start  = 0
local detail_last_stats  = nil

local function push_history(bps)
    local v = (type(bps) == "number" and bps == bps and bps > 0) and bps or 0
    history[#history + 1] = v
    if #history > HISTORY_MAX then
        table.remove(history, 1)
    end
end

local function stop_detail_timers()
    if detail_fade_timer then
        detail_fade_timer:kill()
        detail_fade_timer = nil
    end
    if detail_hide_timer then
        detail_hide_timer:kill()
        detail_hide_timer = nil
    end
end

local function destroy_detail_card()
    stop_detail_timers()
    detail_visible = false
    detail_phase = "hidden"
    detail_last_stats = nil
    if detail_overlay then
        detail_overlay:remove()
    end
end

local function is_network_stream()
    return mp.get_property_bool("demuxer-via-network", false)
        and not mp.get_property_bool("idle-active", true)
end

local function format_speed_full(bps)
    if not bps or bps <= 0 then return "0 KB/s" end
    if bps >= 1024 * 1024 then
        return string.format("%.1f MB/s", bps / (1024 * 1024))
    elseif bps >= 1024 then
        return string.format("%.0f KB/s", bps / 1024)
    else
        return string.format("%.0f B/s", bps)
    end
end

local function push_uosc_button(payload, force)
    local now = mp.get_time()
    local json = utils.format_json(payload)
    if not json then return end
    if not force then
        if json == last_json then return end
        if (now - last_push_time) < 0.9 then return end
    end
    last_json = json
    last_push_time = now
    mp.commandv("script-message-to", "uosc", "set-button", opts.button_name, json)
end

local render_detail_card

local function hide_button()
    if timer then
        timer:kill()
        timer = nil
    end
    if seek_refresh_timer then
        seek_refresh_timer:kill()
        seek_refresh_timer = nil
    end
    destroy_detail_card()
    history = {}
    smooth_bps = nil
    zero_streak = 0
    is_complete = false
    push_uosc_button({
        icon    = opts.icon,
        badge   = "",
        active  = false,
        hide    = true,
        tooltip = "",
        command = "script-message toggle_net_speed",
    }, true)
end

local function is_cached_to_eof(cache_state, raw_bps, paused_buf, cache_dur, time_pos, duration)
    if paused_buf or raw_bps > 0 then
        return false
    end
    if cache_state["eof-cached"] ~= true then
        return false
    end
    if duration > 0 and time_pos >= 0 then
        local remaining = math.max(0, duration - time_pos)
        local ranges = cache_state["seekable-ranges"]
        if type(ranges) == "table" and #ranges > 0 then
            local covered_to_eof = false
            for _, r in ipairs(ranges) do
                local rs = tonumber(r.start)
                local re = tonumber(r["end"])
                if rs and re and rs <= (time_pos + 1.5) and re >= (duration - 2.0) then
                    covered_to_eof = true
                    break
                end
            end
            if not covered_to_eof then
                return false
            end
        elseif remaining > 3 and cache_dur < (remaining - 2.5) then
            return false
        end
    end
    return true
end

local function read_stats()
    local cache_state = mp.get_property_native("demuxer-cache-state") or {}
    local fw_bytes    = tonumber(cache_state["fw-bytes"]) or 0
    local cache_dur   = mp.get_property_number("demuxer-cache-duration", 0) or 0
    local raw_bps     = mp.get_property_number("cache-speed", 0) or 0
    local paused_buf  = mp.get_property_bool("paused-for-cache", false)
    local buf_pct     = mp.get_property_number("cache-buffering-state", 100) or 100
    local time_pos    = mp.get_property_number("time-pos", -1) or -1
    local duration    = mp.get_property_number("duration", 0) or 0
    local clamped_bps = raw_bps > 0 and raw_bps or 0
    local eof_cached  = is_cached_to_eof(cache_state, clamped_bps, paused_buf, cache_dur, time_pos, duration)
    return {
        eof_cached = eof_cached,
        fw_mb      = fw_bytes / (1024 * 1024),
        cache_dur  = cache_dur,
        raw_bps    = clamped_bps,
        paused_buf = paused_buf,
        buf_pct    = buf_pct,
    }
end

local function sample_and_update(force)
    if not is_network_stream() then
        hide_button()
        return
    end

    local st = read_stats()

    if st.eof_cached then
        local newly_complete = not is_complete
        is_complete = true
        smooth_bps = 0
        zero_streak = 0
        push_history(0)
        push_uosc_button({
            icon    = opts.icon,
            badge   = opts.complete_badge,
            active  = false,
            hide    = false,
            tooltip = string.format("已缓存完成 · 已缓存 %.1f MB（点击查看详情）", st.fw_mb),
            command = "script-message toggle_net_speed",
        }, force or newly_complete)
        if detail_visible and detail_phase == "shown" then
            detail_last_stats = st
            render_detail_card(1, st)
        end
        return
    end

    local left_complete = is_complete
    is_complete = false
    if st.raw_bps == 0 then
        zero_streak = zero_streak + 1
        if zero_streak >= 2 or not smooth_bps then
            smooth_bps = 0
        end
    else
        zero_streak = 0
        if not smooth_bps then
            smooth_bps = st.raw_bps
        else
            smooth_bps = opts.ema_alpha * st.raw_bps + (1 - opts.ema_alpha) * smooth_bps
        end
    end
    push_history(smooth_bps or 0)

    local badge, active, status_str
    if st.paused_buf and st.buf_pct < 100 then
        badge      = string.format("缓冲 %d%%", math.floor(st.buf_pct + 0.5))
        active     = true
        status_str = badge
    else
        badge      = format_speed_full(smooth_bps)
        active     = false
        status_str = "缓存中"
    end

    local tooltip = string.format(
        "%s · %s · 缓冲 %.0fs · %.1f MB",
        status_str, format_speed_full(smooth_bps), st.cache_dur, st.fw_mb
    )

    push_uosc_button({
        icon    = opts.icon,
        badge   = badge,
        active  = active,
        hide    = false,
        tooltip = tooltip,
        command = "script-message toggle_net_speed",
    }, force or active or left_complete)

    if detail_visible and detail_phase == "shown" then
        render_detail_card(1, st)
    end
end

local function start_monitoring()
    if not is_network_stream() then
        hide_button()
        return
    end
    destroy_detail_card()
    history = {}
    smooth_bps = nil
    zero_streak = 0
    is_complete = false
    if timer then timer:kill() end
    if seek_refresh_timer then seek_refresh_timer:kill(); seek_refresh_timer = nil end
    timer = mp.add_periodic_timer(opts.refresh_interval, function()
        sample_and_update(false)
    end)
    sample_and_update(true)
end

local function ass_escape(s)
    return (tostring(s or ""):gsub("\\", "\\\\"):gsub("{", "\\{"):gsub("}", "\\}"))
end

local function mix_alpha(base_alpha, opacity)
    local op = math.max(0, math.min(1, opacity or 0))
    local a = math.floor(255 - (255 - base_alpha) * op + 0.5)
    if a < 0 then a = 0 elseif a > 255 then a = 255 end
    return string.format("%02X", a)
end

render_detail_card = function(opacity, st)
    st = st or detail_last_stats or read_stats()
    detail_last_stats = st

    local dims = mp.get_property_native("osd-dimensions")
    local res_w = (dims and dims.w and dims.w > 0) and dims.w or 1280
    local res_h = (dims and dims.h and dims.h > 0) and dims.h or 720
    local s = math.max(0.85, math.min(3.0, res_h / 720))

    local card_w   = math.floor(236 * s + 0.5)
    local pad_x    = math.floor(14 * s + 0.5)
    local pad_y    = math.floor(11 * s + 0.5)
    local header_h = math.floor(22 * s + 0.5)
    local chart_h  = math.floor(36 * s + 0.5)
    local footer_h = math.floor(16 * s + 0.5)
    local gap      = math.floor(7 * s + 0.5)
    local card_h   = pad_y * 2 + header_h + gap + chart_h + gap + footer_h
    local margin_r = math.floor(24 * s + 0.5)
    local margin_b = math.floor(86 * s + 0.5)

    local x1 = res_w - margin_r
    local x0 = x1 - card_w
    local y1 = res_h - margin_b
    local y0 = y1 - card_h
    local radius = math.max(2, math.floor(4 * s + 0.5))

    local cx0 = x0 + pad_x
    local cx1 = x1 - pad_x
    local chart_w = cx1 - cx0
    local cy0 = y0 + pad_y + header_h + gap
    local cy1 = cy0 + chart_h

    local a = assdraw.ass_new()

    -- 背景圆角卡片（#1C1B1F 底色 alpha 24 + 1px #FFFBFE 细边框 alpha DA）
    a:new_event()
    a:append(string.format(
        "{\\an7\\pos(0,0)\\bord1\\shad0\\1c&H1F1B1C&\\1a&H%s&\\3c&HFEFBFF&\\3a&H%s&}",
        mix_alpha(0x24, opacity), mix_alpha(0xDA, opacity)
    ))
    a:draw_start()
    a:round_rect_cw(x0, y0, x1, y1, radius)
    a:draw_stop()

    -- 折线图底基线
    a:new_event()
    a:append(string.format(
        "{\\an7\\pos(0,0)\\bord0\\shad0\\1c&HFEFBFF&\\1a&H%s&}",
        mix_alpha(0xE6, opacity)
    ))
    a:draw_start()
    a:rect_cw(cx0, cy1 - 0.5, cx1, cy1 + 0.5)
    a:draw_stop()

    -- 计算 30s Sparkline 顶点（Y 轴最大值 math.max(1024, peak) 防除零 NaN）
    local n = #history
    local peak = 0
    for i = 1, n do
        local v = history[i]
        if type(v) == "number" and v == v and v > peak then
            peak = v
        end
    end
    local max_bps = math.max(1024, peak)
    local usable_h = math.max(2, chart_h - 2)

    local pts = {}
    if n == 0 then
        pts[1] = { x = cx0, y = cy1 }
        pts[2] = { x = cx1, y = cy1 }
    elseif n == 1 then
        local py = cy1 - (history[1] / max_bps) * usable_h
        local seg_w = math.max(4, chart_w / (HISTORY_MAX - 1))
        pts[1] = { x = cx1 - seg_w, y = py }
        pts[2] = { x = cx1, y = py }
    else
        for i = 1, n do
            local slot = HISTORY_MAX - n + i
            local px = cx0 + ((slot - 1) / (HISTORY_MAX - 1)) * chart_w
            local py = cy1 - (history[i] / max_bps) * usable_h
            pts[i] = { x = px, y = py }
        end
    end

    -- 折线下方柔和半透明填充底面
    a:new_event()
    a:append(string.format(
        "{\\an7\\pos(0,0)\\bord0\\shad0\\1c&HFEFBFF&\\1a&H%s&}",
        mix_alpha(0xDC, opacity)
    ))
    a:draw_start()
    a:move_to(pts[1].x, cy1)
    for i = 1, #pts do
        a:line_to(pts[i].x, pts[i].y)
    end
    a:line_to(pts[#pts].x, cy1)
    a:draw_stop()

    -- 纯白 #FFFBFE 矢量折线（双边闭合带，规避 libass 自动封口弦线）
    local hw = math.max(0.7, 0.85 * s)
    a:new_event()
    a:append(string.format(
        "{\\an7\\pos(0,0)\\bord0\\shad0\\1c&HFEFBFF&\\1a&H%s&}",
        mix_alpha(0x10, opacity)
    ))
    a:draw_start()
    a:move_to(pts[1].x, pts[1].y - hw)
    for i = 2, #pts do
        a:line_to(pts[i].x, pts[i].y - hw)
    end
    for i = #pts, 1, -1 do
        a:line_to(pts[i].x, pts[i].y + hw)
    end
    a:draw_stop()

    -- 顶部行：左粗体实时速率 + 右柔和状态字
    local speed_label = st.eof_cached and opts.complete_badge or format_speed_full(smooth_bps or st.raw_bps)
    local status_label
    if st.eof_cached then
        status_label = "已缓存至片尾"
    elseif st.paused_buf and st.buf_pct < 100 then
        status_label = string.format("缓冲 %d%%", math.floor(st.buf_pct + 0.5))
    else
        status_label = "缓存中"
    end

    a:new_event()
    a:append(string.format(
        "{\\an7\\pos(%.1f,%.1f)\\fs%.1f\\b1\\bord0\\shad0\\1c&HFEFBFF&\\1a&H%s&}%s",
        x0 + pad_x, y0 + pad_y, 16 * s, mix_alpha(0x08, opacity), ass_escape(speed_label)
    ))

    a:new_event()
    a:append(string.format(
        "{\\an9\\pos(%.1f,%.1f)\\fs%.1f\\b0\\bord0\\shad0\\1c&HFEFBFF&\\1a&H%s&}%s",
        x1 - pad_x, y0 + pad_y + 2 * s, 12 * s, mix_alpha(0x5A, opacity), ass_escape(status_label)
    ))

    -- 底部行：剩余缓冲 + 已缓存
    local footer_text = string.format("剩余缓冲 %.0fs  ·  已缓存 %.1f MB", st.cache_dur, st.fw_mb)
    a:new_event()
    a:append(string.format(
        "{\\an7\\pos(%.1f,%.1f)\\fs%.1f\\b0\\bord0\\shad0\\1c&HFEFBFF&\\1a&H%s&}%s",
        x0 + pad_x, cy1 + gap, 11.5 * s, mix_alpha(0x48, opacity), ass_escape(footer_text)
    ))

    detail_overlay.res_x = res_w
    detail_overlay.res_y = res_h
    detail_overlay.data = a.text
    detail_overlay:update()
end

local function start_fade_out()
    stop_detail_timers()
    if not detail_visible then return end
    detail_phase = "fade_out"
    detail_anim_start = mp.get_time()
    detail_fade_timer = mp.add_periodic_timer(0.016, function()
        local elapsed = mp.get_time() - detail_anim_start
        local t = elapsed / FADE_OUT_SEC
        if t >= 1 then
            destroy_detail_card()
            return
        end
        render_detail_card(1 - t, detail_last_stats)
    end)
end

local function show_detail_osd()
    if not is_network_stream() then
        destroy_detail_card()
        mp.osd_message("当前为本地媒体，无网络流监控", 1.5)
        return
    end
    if detail_visible then
        if detail_phase == "fade_out" then
            destroy_detail_card()
        else
            start_fade_out()
        end
        return
    end

    local st = read_stats()
    stop_detail_timers()
    detail_visible = true
    detail_phase = "fade_in"
    detail_anim_start = mp.get_time()
    detail_last_stats = st
    render_detail_card(0.05, st)

    detail_fade_timer = mp.add_periodic_timer(0.016, function()
        local elapsed = mp.get_time() - detail_anim_start
        local t = elapsed / FADE_IN_SEC
        if t >= 1 then
            if detail_fade_timer then
                detail_fade_timer:kill()
                detail_fade_timer = nil
            end
            detail_phase = "shown"
            render_detail_card(1, detail_last_stats)
            if not opts.detail_toggle_mode then
                detail_hide_timer = mp.add_timeout(opts.osd_duration, start_fade_out)
            end
            return
        end
        render_detail_card(t, detail_last_stats)
    end)
end

mp.register_script_message("toggle_net_speed", show_detail_osd)
mp.register_script_message("uosc-version", function()
    last_json = nil
    if is_network_stream() then
        sample_and_update(true)
    else
        hide_button()
    end
end)

local function on_seek_or_restart()
    if not is_network_stream() then return end
    if not timer then
        start_monitoring()
        return
    end
    sample_and_update(true)
    if seek_refresh_timer then seek_refresh_timer:kill() end
    seek_refresh_timer = mp.add_timeout(0.35, function()
        seek_refresh_timer = nil
        if is_network_stream() then
            sample_and_update(true)
        end
    end)
end

mp.register_event("file-loaded", start_monitoring)
mp.register_event("end-file", hide_button)
mp.register_event("seek", on_seek_or_restart)
mp.register_event("playback-restart", on_seek_or_restart)
mp.observe_property("paused-for-cache", "bool", function(_, paused)
    if paused and is_network_stream() then
        sample_and_update(true)
    end
end)

-- 初始状态同步
hide_button()
