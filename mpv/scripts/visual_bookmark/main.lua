-- visual_bookmark/main.lua — mpv 原生帧缩略图视觉书签系统
-- 兼容 mpvBookmark.log 格式与 uosc 右键进度条打书签

local mp       = require("mp")
local options  = require("mp.options")
local msg      = require("mp.msg")
local store    = require("log_store")
local thumbs   = require("thumb_engine")
local grid_ui  = require("grid_ui")
local exporter = require("exporter")

local o = {
    log_path                 = "~~/files",
    log_file                 = "mpvBookmark.log",
    cache_dir                = "~~/_cache/bookmarks",
    cache_max_mb             = 100,
    export_dir               = "~~/exports",
    thumb_width              = 640,
    ffmpeg_path              = "ffmpeg",
    mpv_path                 = "mpv",
    groups                   = "",
    auto_group               = true,
    grid_layout              = "auto",
    dedup_threshold_sec      = 2,
    resume_offset            = -1,
    delete_on_jump           = false,
    close_on_jump            = true,
    mark_bookmark_as_chapter = true,
    capture_network_backfill = false,
    osd_messages             = true,
    toggle_threshold_sec     = 5,
    font                     = "Noto Sans CJK SC Medium",
}
options.read_options(o, "visual_bookmark")

local log_full_path   = store.resolve_log_path(o.log_path, o.log_file)
local state_full_path = store.resolve_log_path("~~/files", "visual_bookmark_state.json")
local entries         = store.load_all(log_full_path)
local ui_state        = store.load_ui_state(state_full_path)
if type(ui_state.delete_on_jump) == "boolean" then
    o.delete_on_jump = ui_state.delete_on_jump
end

local MAX_UNDO_STACK = 20
local undo_stack = {}

local function parse_groups(str)
    local res = {}
    for g in (str or ""):gmatch("[^,]+") do
        local t = g:gsub("^%s*(.-)%s*$", "%1")
        if t ~= "" then table.insert(res, t) end
    end
    return res
end

local function toast(title, subtitle, meta, accent_bgr)
    if o.osd_messages then
        grid_ui.show_toast(title, subtitle, meta, accent_bgr)
    end
end

local function sync_chapters()
    if not o.mark_bookmark_as_chapter then return end
    local cur_path = mp.get_property("path")
    if not cur_path then return end
    local cur_norm = store.normalize_for_hash(cur_path)

    local chapters = mp.get_property_native("chapter-list") or {}
    local clean = {}
    for _, ch in ipairs(chapters) do
        if not (ch.title and ch.title:find("^%[书签%]")) then
            table.insert(clean, ch)
        end
    end

    local added = false
    for _, e in ipairs(entries) do
        if e.norm_path == cur_norm and (tonumber(e.time) or 0) > 0.1 then
            local label = (e.note and e.note ~= "") and e.note or store.format_time(e.time)
            table.insert(clean, { title = "[书签] " .. label, time = e.time })
            added = true
        end
    end
    if added or #clean ~= #chapters then
        table.sort(clean, function(a, b) return (a.time or 0) < (b.time or 0) end)
        mp.set_property_native("chapter-list", clean)
    end
end

local function reload_entries()
    local loaded, load_ok = store.load_all(log_full_path)
    if load_ok then
        entries = loaded
    end
    return load_ok
end

local function entry_stable_key(e)
    return string.format("%s|%d|%s", e.norm_path or "", math.floor((tonumber(e.time) or 0) * 1000 + 0.5), e.date or "")
end

local missing_thumbs           = {}
local observing_backfill       = false
local observing_cache_backfill = false
local cache_backfill_timer     = nil
local cache_retry_timer        = nil
local CACHE_BACKFILL_INTERVAL  = 1.5
local CACHE_RETRY_DELAY        = 6.0
local backfill_generation     = 0
local MAX_CACHE_RETRIES        = 3

local on_time_pos_backfill
local on_cache_state_change

local function stop_cache_backfill()
    if cache_backfill_timer then
        cache_backfill_timer:kill()
        cache_backfill_timer = nil
    end
    if cache_retry_timer then
        cache_retry_timer:kill()
        cache_retry_timer = nil
    end
    if observing_cache_backfill then
        observing_cache_backfill = false
        mp.unobserve_property(on_cache_state_change)
    end
end

local function stop_all_backfill()
    if observing_backfill then
        observing_backfill = false
        mp.unobserve_property(on_time_pos_backfill)
    end
    stop_cache_backfill()
end

local function remove_missing_thumb_key(thumb_key)
    for i = #missing_thumbs, 1, -1 do
        if missing_thumbs[i].thumb_key == thumb_key then
            table.remove(missing_thumbs, i)
        end
    end
    if #missing_thumbs == 0 then
        stop_all_backfill()
    end
end

local function is_time_covered_by_cache(cache_state, target_t)
    if type(cache_state) ~= "table" then return false end
    local ranges = cache_state["seekable-ranges"]
    if type(ranges) ~= "table" or #ranges == 0 then return false end
    local eof = cache_state["eof-cached"] == true
    local need_start = math.max(0, target_t - 2.0)
    local need_end = target_t + 0.5
    for _, r in ipairs(ranges) do
        local rs = tonumber(r.start)
        local re = tonumber(r["end"])
        if rs and re and rs <= need_start and (re >= need_end or (eof and re >= target_t)) then
            return true
        end
    end
    return false
end

local function run_cache_backfill()
    if #missing_thumbs == 0 then
        stop_all_backfill()
        return
    end
    local proxy_url = mp.get_property_native("user-data/stream-cache/thumb-url")
    if type(proxy_url) ~= "string" or proxy_url == "" then
        return
    end
    local cache_state = mp.get_property_native("demuxer-cache-state")
    if not cache_state then return end

    local generation = backfill_generation
    for i = #missing_thumbs, 1, -1 do
        local item = missing_thumbs[i]
        if thumbs.has_jpg(item.thumb_key) then
            remove_missing_thumb_key(item.thumb_key)
        elseif not item.cache_pending and (item.retries or 0) <= MAX_CACHE_RETRIES
            and mp.get_time() >= (item.retry_after or 0) and is_time_covered_by_cache(cache_state, item.time) then
            item.cache_pending = true
            thumbs.capture_at_time(item.entry, function(ok)
                if generation ~= backfill_generation then return end
                item.cache_pending = false
                if ok then
                    remove_missing_thumb_key(item.thumb_key)
                    if grid_ui.is_open() then grid_ui.refresh(entries) end
                else
                    item.retries = (item.retries or 0) + 1
                    item.retry_after = mp.get_time() + CACHE_RETRY_DELAY
                    if item.retries <= MAX_CACHE_RETRIES and #missing_thumbs > 0 and not cache_retry_timer then
                        cache_retry_timer = mp.add_timeout(CACHE_RETRY_DELAY, function()
                            cache_retry_timer = nil
                            run_cache_backfill()
                        end)
                    end
                end
            end)
        end
    end
end

on_cache_state_change = function()
    if #missing_thumbs == 0 then
        stop_all_backfill()
        return
    end
    if not cache_backfill_timer then
        cache_backfill_timer = mp.add_timeout(CACHE_BACKFILL_INTERVAL, function()
            cache_backfill_timer = nil
            run_cache_backfill()
        end)
    end
end

local backfill_attempt_at = {}
local backfill_in_flight = {}

on_time_pos_backfill = function(_, pos)
    if not pos or #missing_thumbs == 0 then return end
    local vid = mp.get_property("vid")
    local vo_cfg = mp.get_property_bool("vo-configured", false)
    if not vo_cfg or vid == "no" or vid == nil then return end
    local now = mp.get_time()
    local snapshot = {}
    for i = 1, #missing_thumbs do
        snapshot[i] = missing_thumbs[i]
    end
    local generation = backfill_generation
    for _, item in ipairs(snapshot) do
        if math.abs(pos - item.time) <= 1.0 then
            if thumbs.has_jpg(item.thumb_key) then
                remove_missing_thumb_key(item.thumb_key)
                backfill_in_flight[item.thumb_key] = nil
            elseif not backfill_in_flight[item.thumb_key]
                and (not backfill_attempt_at[item.thumb_key] or (now - backfill_attempt_at[item.thumb_key]) >= 5.0)
            then
                backfill_attempt_at[item.thumb_key] = now
                backfill_in_flight[item.thumb_key] = true
                thumbs.capture_current_frame(item.thumb_key, function(ok)
                    if generation ~= backfill_generation then return end
                    backfill_in_flight[item.thumb_key] = nil
                    if ok then
                        remove_missing_thumb_key(item.thumb_key)
                        if grid_ui.is_open() then grid_ui.refresh(entries) end
                    end
                end)
            end
        end
    end
end

local function sync_cache_backfill_observer()
    local proxy_url = mp.get_property_native("user-data/stream-cache/thumb-url")
    if #missing_thumbs > 0 and type(proxy_url) == "string" and proxy_url ~= "" then
        if not observing_cache_backfill then
            observing_cache_backfill = true
            mp.observe_property("demuxer-cache-state", "native", on_cache_state_change)
        end
        on_cache_state_change()
    else
        stop_cache_backfill()
    end
end

local function refresh_missing_thumbs()
    missing_thumbs = {}
    local cur_path = mp.get_property("path")
    if cur_path and cur_path ~= "" then
        local cur_norm = store.normalize_for_hash(cur_path)
        local seen = {}
        for _, e in ipairs(entries) do
            if e.norm_path == cur_norm and (tonumber(e.time) or 0) > 0.1
                and not seen[e.thumb_key] and not thumbs.has_jpg(e.thumb_key) then
                seen[e.thumb_key] = true
                table.insert(missing_thumbs, { time = e.time, thumb_key = e.thumb_key, entry = e })
            end
        end
    end
    if #missing_thumbs > 0 then
        if not observing_backfill then
            observing_backfill = true
            mp.observe_property("time-pos", "number", on_time_pos_backfill)
        end
        sync_cache_backfill_observer()
    else
        stop_all_backfill()
    end
end

local function persist()
    local ok, err = store.save_all(log_full_path, entries)
    if not ok then
        msg.warn("failed to persist bookmark log: " .. tostring(err))
        return false, err
    end
    sync_chapters()
    refresh_missing_thumbs()
    grid_ui.refresh(entries)
    return true
end

local function delete_entries_by_keys(target_keys, del_opts)
    if next(target_keys) == nil then return end

    if not reload_entries() then
        toast("读取书签日志失败", "已中止写入以保护历史记录", nil, "808AFF")
        return
    end

    local kept, removed_items, removed = {}, {}, 0
    for i, e in ipairs(entries) do
        if target_keys[entry_stable_key(e)] then
            table.insert(removed_items, { entry = e, index = i })
            removed = removed + 1
        else
            table.insert(kept, e)
        end
    end
    if removed > 0 then
        local prev_entries = entries
        entries = kept
        local ok, err = persist()
        if not ok then
            entries = prev_entries
            toast("删除书签失败", "写入日志失败: " .. tostring(err or ""), nil, "808AFF")
            return
        end
        -- 不立即删除磁盘冷存 JPG，交由 shutdown 时 gc_cache 清理，保证同会话内 Ctrl+Z 撤销可无损复用原缩略图
        table.insert(undo_stack, { items = removed_items })
        if #undo_stack > MAX_UNDO_STACK then
            table.remove(undo_stack, 1)
        end
        local undo_hint = grid_ui.is_open() and "按 Ctrl+Z 可撤销" or "书签页按 Ctrl+Z 可撤销"
        if del_opts and del_opts.from_jump then
            local title = removed_items[1] and store.utf8_truncate(removed_items[1].entry.title, 30) or nil
            toast("已跳转并删除书签", title, undo_hint, "808AFF")
        else
            toast(string.format("已删除 %d 条书签", removed), undo_hint, string.format("剩余 %d 条", #entries), "808AFF")
        end
    end
end
local function delete_entries_by_uids(uid_set)
    local target_keys = {}
    for _, e in ipairs(entries) do
        if uid_set[e.uid] then target_keys[entry_stable_key(e)] = true end
    end
    delete_entries_by_keys(target_keys)
end


local function undo_last_delete()
    if #undo_stack == 0 then
        toast("无可撤销的删除记录", nil, nil, "B0A89E")
        return
    end
    if not reload_entries() then
        toast("读取书签日志失败", "已中止撤销以保护历史记录", nil, "808AFF")
        return
    end

    local snapshot = table.remove(undo_stack)
    local prev_entries = entries
    local next_entries = {}
    local existing_keys = {}
    for _, e in ipairs(entries) do
        table.insert(next_entries, e)
        existing_keys[entry_stable_key(e)] = true
    end

    -- 按原索引升序插回，跳过已存在的重复项
    table.sort(snapshot.items, function(a, b) return (a.index or 1) < (b.index or 1) end)
    local restored = 0
    for _, item in ipairs(snapshot.items) do
        local key = entry_stable_key(item.entry)
        if not existing_keys[key] then
            local pos = math.max(1, math.min(item.index or 1, #next_entries + 1))
            table.insert(next_entries, pos, item.entry)
            existing_keys[key] = true
            restored = restored + 1
        end
    end

    if restored == 0 then
        toast("目标书签已存在，无需恢复", nil, nil, "B0A89E")
        return
    end

    entries = next_entries
    local ok, err = persist()
    if not ok then
        entries = prev_entries
        table.insert(undo_stack, snapshot)
        toast("撤销删除失败", "写入日志失败: " .. tostring(err or ""), nil, "808AFF")
        return
    end
    toast(string.format("已恢复 %d 条书签", restored), nil, string.format("共 %d 条", #entries), "A8E6B0")
end

local function save_bookmark(file_only, target_time_override)
    local path = mp.get_property("path")
    if not path or path == "" then
        toast("当前无正在播放的文件", nil, nil, "808AFF")
        return
    end
    local title    = mp.get_property("media-title") or mp.get_property("filename/no-ext") or path
    local duration = mp.get_property_number("duration", 0) or 0
    local raw_pos  = mp.get_property_number("time-pos")
    local cur_pos  = raw_pos or 0
    local save_t
    if file_only then
        save_t = 0
    elseif target_time_override ~= nil then
        save_t = store.parse_timestamp(target_time_override)
        if not save_t then return end
        if save_t <= 0.1 then save_t = 0.11 end
    else
        if raw_pos == nil then
            toast("视频加载中", "请等待画面就绪后再添加进度书签", nil, "808AFF")
            return
        end
        -- 片头 0.00~0.10s 钳位至 0.11s（仍显示 00:00），避免与 file_only(time=0) 混淆显示为"文件"
        save_t = (cur_pos <= 0.1) and 0.11 or cur_pos
    end

    if not reload_entries() then
        toast("读取书签日志失败", "已中止写入以保护历史记录", nil, "808AFF")
        return
    end
    local dedup_sec = tonumber(o.dedup_threshold_sec) or 0
    if not file_only and target_time_override == nil and dedup_sec > 0 then
        local cur_norm = store.normalize_for_hash(path)
        local best_idx, best_diff = nil, math.huge
        for i, item in ipairs(entries) do
            local t = tonumber(item.time) or 0
            if item.norm_path == cur_norm and t > 0.1 then
                local diff = math.abs(t - save_t)
                if diff <= dedup_sec and diff < best_diff then
                    best_diff = diff
                    best_idx = i
                end
            end
        end
        if best_idx then
            local e = entries[best_idx]
            local old_thumb_key = e.thumb_key
            e.path      = path
            e.time      = save_t
            e.length    = duration > 0 and duration or e.length
            e.date      = os.date("%Y-%m-%dT%H:%M:%S")
            e.thumb_key = store.make_thumb_key(e.path, save_t)
            table.remove(entries, best_idx)
            table.insert(entries, 1, e)

            local ok, err = persist()
            if not ok then
                reload_entries()
                toast("更新书签失败", "写入日志失败: " .. tostring(err or ""), nil, "808AFF")
                return
            end
            if old_thumb_key ~= e.thumb_key then
                local still_used = false
                for _, item in ipairs(entries) do
                    if item.thumb_key == old_thumb_key then
                        still_used = true
                        break
                    end
                end
                if not still_used then
                    thumbs.remove_cache(old_thumb_key)
                end
            end
            thumbs.capture_current_frame(e.thumb_key, function(cap_ok)
                if cap_ok then
                    remove_missing_thumb_key(e.thumb_key)
                    if grid_ui.is_open() then grid_ui.refresh(entries) end
                end
            end)

            local cur_count = 0
            for _, item in ipairs(entries) do
                if item.norm_path == e.norm_path then cur_count = cur_count + 1 end
            end
            local short_title = store.utf8_truncate(e.title, 28)
            local badge = string.format("当前 %d · 共 %d", cur_count, #entries)
            toast(string.format("已更新邻近书签 · %s", store.format_time(save_t)), short_title, badge, "FEFBFF")
            return
        end
    end

    local group = o.auto_group and store.detect_group(title, path, duration) or ""
    local e = store.create_entry(path, title, duration, save_t, group, "")
    table.insert(entries, 1, e)
    local ok, err = persist()
    if not ok then
        table.remove(entries, 1)
        toast("保存书签失败", "写入日志失败: " .. tostring(err or ""), nil, "808AFF")
        return
    end

    -- 分层采图：当前帧走即时 screenshot-to-file（含 Emby 网络流），非当前帧走后台 ffmpeg
    if not file_only and math.abs(save_t - cur_pos) < 0.8 then
        thumbs.capture_current_frame(e.thumb_key, function(cap_ok)
            if cap_ok then
                remove_missing_thumb_key(e.thumb_key)
                if grid_ui.is_open() then grid_ui.refresh(entries) end
            end
        end)
    else
        thumbs.capture_at_time(e, function(cap_ok)
            if cap_ok then
                remove_missing_thumb_key(e.thumb_key)
                if grid_ui.is_open() then grid_ui.refresh(entries) end
            end
        end)
    end

    local cur_count = 0
    for _, item in ipairs(entries) do
        if item.norm_path == e.norm_path then cur_count = cur_count + 1 end
    end
    local short_title = store.utf8_truncate(e.title, 28)
    local badge = string.format("当前 %d · 共 %d", cur_count, #entries)

    if file_only then
        toast("已保存文件书签", short_title, badge, "FEFBFF")
    else
        toast(string.format("已保存书签 · %s", store.format_time(save_t)), short_title, badge, "FEFBFF")
    end
end

-- 兼容 uosc.conf: timeline_mbtn_right=script-message-to visual_bookmark bookmark-toggle-at {time}
local function bookmark_toggle_at(time_str)
    local target_t = store.parse_timestamp(time_str)
    local path = mp.get_property("path")
    if not target_t or not path or path == "" then return end
    local cur_norm = store.normalize_for_hash(path)

    if not reload_entries() then
        toast("读取书签日志失败", "已中止写入以保护历史记录", nil, "808AFF")
        return
    end
    local threshold = tonumber(o.toggle_threshold_sec) or 5
    local best_uid = nil
    local best_diff = threshold + 1
    for _, e in ipairs(entries) do
        local t = tonumber(e.time) or 0
        if e.norm_path == cur_norm and t > 0.1 then
            local diff = math.abs(t - target_t)
            if diff <= threshold and diff < best_diff then
                best_diff = diff
                best_uid = e.uid
            end
        end
    end
    if best_uid then
        delete_entries_by_uids({ [best_uid] = true })
        return
    end
    save_bookmark(false, target_t)
end

local pending_jump = nil

local function jump_to_entry(entry)
    if not entry then return end
    pending_jump = nil
    if not entry.is_network and not store.file_exists(entry.path) then
        toast("文件不存在", store.utf8_truncate(entry.title, 34), "按 DEL 可移除此书签", "808AFF")
        return
    end

    local target_t = math.max(0, entry.time + (tonumber(o.resume_offset) or 0))
    local cur_path = mp.get_property("path")
    local same_file = cur_path and store.normalize_for_hash(cur_path) == entry.norm_path

    local ok, err
    if same_file then
        ok = true
        if entry.time > 0.1 then ok, err = mp.commandv("seek", target_t, "absolute", "exact") end
    else
        -- Append rather than replace so external progress tracking retains playlist indices.
        local playlist = mp.get_property_native("playlist", {})
        local idx
        for i, item in ipairs(playlist) do
            if item.filename and store.normalize_for_hash(item.filename) == entry.norm_path then
                idx = i - 1
                break
            end
        end
        if idx == nil then
            local opts = {}
            if entry.time > 0.1 then opts.start = string.format("%.3f", target_t) end
            if entry.is_network and entry.title ~= "" then opts["force-media-title"] = entry.title end
            local cmd = { name = "loadfile", url = entry.path, flags = "append" }
            if next(opts) then cmd.options = opts end
            ok, err = mp.command_native(cmd)
            if not err then idx = #playlist end
        end
        if idx ~= nil then
            local id = mp.get_property_number("playlist/" .. idx .. "/id")
            ok, err = mp.commandv("playlist-play-index", idx)
            if ok and id then
                pending_jump = { id = id, seek = entry.time > 0.1, time = target_t,
                    delete_key = o.delete_on_jump and entry_stable_key(entry) or nil }
            end
        end
    end

    if not ok then
        toast("跳转书签失败", tostring(err or ""), nil, "808AFF")
        return
    end
    if o.close_on_jump then grid_ui.close() end

    if same_file and o.delete_on_jump then
        delete_entries_by_keys({ [entry_stable_key(entry)] = true }, { from_jump = true })
    end
end

local function edit_entry_note(entry, new_note)
    if not entry then return end
    local target_key = entry_stable_key(entry)
    new_note = (new_note or ""):gsub("^%s*(.-)%s*$", "%1")
    if not reload_entries() then
        toast("读取书签日志失败", "已中止写入以保护历史记录", nil, "808AFF")
        return
    end
    local updated = false
    for _, e in ipairs(entries) do
        if entry_stable_key(e) == target_key then
            e.note = (new_note ~= e.title) and new_note or ""
            updated = true
            break
        end
    end
    if not updated then return end
    local ok, err = persist()
    if not ok then
        reload_entries()
        toast("更新备注失败", "写入日志失败: " .. tostring(err or ""), nil, "808AFF")
        return
    end
    if new_note ~= "" then
        toast("已更新书签备注", store.utf8_truncate(new_note, 34), nil, "A0E07F")
    else
        toast("已清除自定义备注", store.utf8_truncate(entry.title, 34), nil, "A0E07F")
    end
end

local function set_entries_group(uid_set, new_group)
    local target_keys = {}
    for _, e in ipairs(entries) do
        if uid_set[e.uid] then
            target_keys[entry_stable_key(e)] = true
        end
    end
    if next(target_keys) == nil then return end

    if not reload_entries() then
        toast("读取书签日志失败", "已中止写入以保护历史记录", nil, "808AFF")
        return
    end

    new_group = (new_group or ""):gsub("[|\r\n]", ""):gsub("^%s*(.-)%s*$", "%1")
    local updated = 0
    for _, e in ipairs(entries) do
        if target_keys[entry_stable_key(e)] then
            e.group = new_group
            updated = updated + 1
        end
    end
    if updated > 0 then
        local ok, err = persist()
        if not ok then
            reload_entries()
            toast("更新分组失败", "写入日志失败: " .. tostring(err or ""), nil, "808AFF")
            return
        end
        if new_group ~= "" then
            toast(string.format("已归入分组「%s」", store.utf8_truncate(new_group, 20)), nil,
                string.format("共 %d 条", updated), "FEFBFF")
        else
            toast("已清除书签分组", nil, string.format("共 %d 条", updated), "FEFBFF")
        end
    end
end

local function export_chapters(focus_entry)
    local target_norm, video_title
    if focus_entry then
        target_norm = focus_entry.norm_path
        video_title = focus_entry.title
    else
        local cur_path = mp.get_property("path")
        if cur_path and cur_path ~= "" then
            target_norm = store.normalize_for_hash(cur_path)
            video_title = mp.get_property("media-title") or mp.get_property("filename/no-ext") or cur_path
        end
    end
    if not target_norm then
        toast("当前无可导出的视频", nil, nil, "808AFF")
        return
    end
    local ok, res, count = exporter.export_ffmetadata(entries, target_norm, video_title, o.export_dir)
    if ok then
        local fname = res:match("([^/\\]+)$") or res
        toast(string.format("已导出 %d 个章节", count), store.utf8_truncate(fname, 36), nil, "A0E07F")
    else
        toast("导出章节失败", tostring(res), nil, "808AFF")
    end
end

local function export_screenshots(target_entries)
    if not target_entries or #target_entries == 0 then
        toast("无可导出的书签截图", nil, nil, "808AFF")
        return
    end
    local ok, dir, exported, skipped = exporter.export_screenshots(target_entries, thumbs, o.export_dir)
    if ok then
        if exported > 0 then
            local meta = skipped > 0 and string.format("跳过 %d 条无图", skipped) or nil
            toast(string.format("已导出 %d 张截图", exported), store.utf8_truncate(dir, 36), meta, "A0E07F")
        else
            toast("未导出任何截图", string.format("跳过 %d 条无图", skipped), nil, "808AFF")
        end
    else
        toast("导出截图失败", tostring(dir), nil, "808AFF")
    end
end

o.normalize_for_hash = store.normalize_for_hash
thumbs.init(o)
grid_ui.init({
    store       = store,
    thumbs      = thumbs,
    groups      = parse_groups(o.groups),
    font         = o.font,
    grid_layout    = o.grid_layout,
    saved_layout   = ui_state.layout_mode,
    delete_on_jump = o.delete_on_jump,
    callbacks = {
        on_jump               = jump_to_entry,
        on_delete             = delete_entries_by_uids,
        on_undo               = undo_last_delete,
        on_edit_note          = edit_entry_note,
        on_set_group          = set_entries_group,
        on_export_chapters    = export_chapters,
        on_export_screenshots = export_screenshots,
        on_layout_change      = function(mode)
            store.save_ui_state(state_full_path, { layout_mode = mode })
        end,
        on_toggle_delete_on_jump = function(enabled)
            o.delete_on_jump = enabled and true or false
            store.save_ui_state(state_full_path, { delete_on_jump = o.delete_on_jump })
            toast(o.delete_on_jump and "阅后即删：已开启" or "阅后即删：已关闭",
                o.delete_on_jump and "跳转至书签后将自动删除该项" or "跳转至书签后保留原书签",
                nil, o.delete_on_jump and "808AFF" or "A8E6B0")
        end,
    },
})

-- 脚本快捷键与消息入口
mp.add_key_binding(nil, "open-list", function()
    reload_entries()
    thumbs.clear_failed_cooldowns()
    grid_ui.open(entries)
end)
mp.add_key_binding(nil, "bookmark-save", function() save_bookmark(false) end)
mp.add_key_binding(nil, "bookmark-fileonly", function() save_bookmark(true) end)
mp.register_script_message("bookmark-toggle-at", bookmark_toggle_at)

mp.observe_property("user-data/stream-cache/thumb-url", "native", function()
    sync_cache_backfill_observer()
end)
mp.register_event("start-file", function(event)
    if pending_jump and pending_jump.id ~= event.playlist_entry_id then pending_jump = nil end
end)
mp.register_event("file-loaded", function()
    local jump = pending_jump
    pending_jump = nil
    if jump then
        local ok = true
        if jump.seek and math.abs(mp.get_property_number("time-pos", 0) - jump.time) > 1.5 then
            ok = mp.commandv("seek", jump.time, "absolute", "exact")
        end
        if ok and jump.delete_key then
            delete_entries_by_keys({ [jump.delete_key] = true }, { from_jump = true })
        end
    end
    reload_entries()
    sync_chapters()
    refresh_missing_thumbs()
end)
mp.register_event("end-file", function(event)
    if pending_jump and pending_jump.id == event.playlist_entry_id then pending_jump = nil end
    backfill_generation = backfill_generation + 1
    missing_thumbs = {}
    backfill_attempt_at = {}
    backfill_in_flight = {}
    stop_all_backfill()
end)
mp.register_event("shutdown", function()
    thumbs.shutdown()
    local latest, load_ok = store.load_all(log_full_path)
    local active_keys = nil
    if load_ok then
        active_keys = {}
        for _, e in ipairs(latest) do
            if e.thumb_key then active_keys[e.thumb_key] = true end
        end
    end
    thumbs.gc_cache(active_keys, tonumber(o.cache_max_mb) or 0)
end)
