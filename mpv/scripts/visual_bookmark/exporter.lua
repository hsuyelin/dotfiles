-- exporter.lua — 书签导出模块（FFMETADATA 章节文件 & 缩略图截图合集）

local mp    = require("mp")
local utils = require("mp.utils")
local store = require("log_store")

local M = {}

local function ensure_dir(dir)
    store.ensure_dir(dir)
end

local function expand_dir(dir)
    local d = (dir and dir ~= "") and dir or "~~/exports"
    if mp and mp.command_native then
        local ok, expanded = pcall(mp.command_native, { "expand-path", d })
        if ok and expanded and expanded ~= "" then return expanded end
    end
    return d
end

local function utf8_cut(s, max_chars)
    if not s then return "" end
    local chars, i, n = 0, 1, #s
    while i <= n do
        local b = s:byte(i)
        local step = (b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4
        chars = chars + 1
        if chars > max_chars then
            return s:sub(1, i - 1)
        end
        i = i + step
    end
    return s
end

local function sanitize_filename(name, max_chars)
    local s = (name or ""):gsub("%c", " ")
    s = s:gsub('[<>:"/\\|%?%*]', "_")
    s = s:gsub("%s+", " "):gsub("^%s*(.-)%s*$", "%1")
    s = s:gsub("[%.%s]+$", "")
    s = utf8_cut(s, max_chars or 64)
    s = s:gsub("[%.%s]+$", "")
    if s == "" then return "bookmark" end
    return s
end

local function escape_ffmetadata(s)
    s = (s or ""):gsub("[\r\n]+", " ")
    s = s:gsub("\\", "\\\\")
    s = s:gsub("=", "\\=")
    s = s:gsub(";", "\\;")
    s = s:gsub("#", "\\#")
    return s
end

local function format_time(sec)
    sec = math.max(0, math.floor(tonumber(sec) or 0))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then
        return string.format("%02d:%02d:%02d", h, m, s)
    end
    return string.format("%02d:%02d", m, s)
end

local function format_time_filename(sec)
    sec = math.max(0, math.floor(tonumber(sec) or 0))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    return string.format("%02d-%02d-%02d", h, m, s)
end

local function copy_binary(src, dst)
    local fin = io.open(src, "rb")
    if not fin then return false end
    local data = fin:read("*a")
    fin:close()
    if not data then return false end
    local fout = io.open(dst, "wb")
    if not fout then return false end
    local wok = fout:write(data)
    local cok = fout:close()
    if not wok or not cok then
        os.remove(dst)
        return false
    end
    return true
end

function M.export_ffmetadata(entries, target_norm_path, video_title, export_dir)
    if not target_norm_path or target_norm_path == "" then
        return false, "当前视频无进度书签"
    end
    local chapters = {}
    for _, e in ipairs(entries or {}) do
        if e.norm_path == target_norm_path and (tonumber(e.time) or 0) > 0.1 then
            table.insert(chapters, e)
        end
    end
    if #chapters == 0 then
        return false, "当前视频无进度书签"
    end

    table.sort(chapters, function(a, b)
        return (tonumber(a.time) or 0) < (tonumber(b.time) or 0)
    end)

    local dir = expand_dir(export_dir)
    ensure_dir(dir)

    local safe_name = sanitize_filename(video_title or chapters[1].title, 64)
    local out_path = utils.join_path(dir, safe_name .. "_chapters.txt")

    local lines = { ";FFMETADATA1" }
    for i = 1, #chapters do
        local e = chapters[i]
        local start_ms = math.floor((tonumber(e.time) or 0) * 1000 + 0.5)
        local end_ms
        if i < #chapters then
            end_ms = math.floor((tonumber(chapters[i + 1].time) or 0) * 1000 + 0.5)
        else
            local len = tonumber(e.length) or 0
            if len > 0 then
                end_ms = math.floor(len * 1000 + 0.5)
            else
                end_ms = start_ms + 1000
            end
        end
        if end_ms <= start_ms then
            end_ms = start_ms + 1000
        end

        local raw_title = (e.note and e.note ~= "") and e.note or format_time(e.time)
        table.insert(lines, "")
        table.insert(lines, "[CHAPTER]")
        table.insert(lines, "TIMEBASE=1/1000")
        table.insert(lines, "START=" .. tostring(start_ms))
        table.insert(lines, "END=" .. tostring(end_ms))
        table.insert(lines, "title=" .. escape_ffmetadata(raw_title))
    end

    local f, err = io.open(out_path, "wb")
    if not f then
        return false, err or "写入文件失败"
    end
    local wok, werr = f:write(table.concat(lines, "\n") .. "\n")
    local cok, cerr = f:close()
    if not wok or not cok then
        os.remove(out_path)
        return false, werr or cerr or "写入文件失败"
    end

    return true, out_path, #chapters
end

function M.export_screenshots(selected_entries, thumbs, export_dir)
    local dir = expand_dir(export_dir)
    ensure_dir(dir)

    local exported, skipped = 0, 0
    for _, e in ipairs(selected_entries or {}) do
        if e.thumb_key and thumbs and thumbs.has_jpg(e.thumb_key) then
            local src = thumbs.get_jpg_path(e.thumb_key)
            local safe_title = sanitize_filename(e.title, 48)
            local ts = format_time_filename(tonumber(e.time) or 0)
            local base = safe_title .. "_" .. ts
            local dst = utils.join_path(dir, base .. ".jpg")
            local suffix = 2
            while utils.file_info(dst) ~= nil do
                dst = utils.join_path(dir, string.format("%s_%d.jpg", base, suffix))
                suffix = suffix + 1
            end
            if copy_binary(src, dst) then
                exported = exported + 1
            else
                skipped = skipped + 1
            end
        else
            skipped = skipped + 1
        end
    end

    return true, dir, exported, skipped
end

return M
