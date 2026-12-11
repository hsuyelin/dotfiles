-- log_store.lua — 向后兼容 mpvBookmark.log 的书签数据层
-- 行格式：[ISO8601] "Title" | Path | length=N | time=T | group=G | note=Note |
-- 说明：读取时静默兼容旧版 slot=S 等字段；哈希采用 LuaJIT bit 库双 32-bit 拼接（无 53-bit 精度溢出）

local mp    = require("mp")
local utils = require("mp.utils")
local is_windows = package.config:sub(1, 1) == "\\"

local bit
do
    local ok_bit, b = pcall(require, "bit")
    if ok_bit and b and b.bxor and b.lshift and b.tobit and b.tohex then
        bit = b
    else
        local ok_b32, b32 = pcall(require, "bit32")
        if ok_b32 and b32 then
            bit = {
                bxor = b32.bxor,
                lshift = b32.lshift,
                tobit = function(x) return x % 4294967296 end,
                tohex = function(x, n)
                    local u = math.floor(x) % 4294967296
                    return string.format("%0" .. tostring(n or 8) .. "x", u)
                end,
            }
        else
            local function bxor32(a, b2)
                a = math.floor(a) % 4294967296
                b2 = math.floor(b2) % 4294967296
                local res, p = 0, 1
                for _ = 1, 32 do
                    local da, db = a % 2, b2 % 2
                    if da ~= db then res = res + p end
                    a = (a - da) / 2
                    b2 = (b2 - db) / 2
                    p = p * 2
                end
                return res
            end
            bit = {
                bxor = bxor32,
                lshift = function(x, n)
                    return (math.floor(x) * (2 ^ n)) % 4294967296
                end,
                tobit = function(x) return math.floor(x) % 4294967296 end,
                tohex = function(x, n)
                    local u = math.floor(x) % 4294967296
                    return string.format("%0" .. tostring(n or 8) .. "x", u)
                end,
            }
        end
    end
end

local M = {}

local STRIP_QUERY_KEYS = {
    api_key = true, ["x-emby-token"] = true, ["x-mediabrowser-token"] = true,
    expires = true, signature = true, token = true, auth = true,
    playsessionid = true, deviceid = true,
}

function M.is_protocol(path)
    if not path then return false end
    return path:find("://", 1, true) ~= nil or path:find("^magnet:") ~= nil
end

function M.file_exists(path)
    if not path or path == "" then return false end
    local info = utils.file_info(path)
    return info ~= nil and info.is_file == true
end

function M.normalize_for_hash(path)
    if not path then return "" end
    if M.is_protocol(path) then
        local base, query = path:match("^([^?]+)%?(.*)$")
        if not base then return path end
        local kept = {}
        for kv in query:gmatch("[^&]+") do
            local k = kv:match("^([^=]+)")
            if k and not STRIP_QUERY_KEYS[k:lower()] then
                table.insert(kept, kv)
            end
        end
        table.sort(kept)
        return #kept > 0 and (base .. "?" .. table.concat(kept, "&")) or base
    else
        local p = path:gsub("\\", "/")
        p = p:gsub("^(%a):", function(d) return d:lower() .. ":" end)
        return p
    end
end

-- 双 32-bit 哈希（FNV-1a + DJB2），输出前 12 位十六进制，避免 LuaJIT 53-bit double 溢出
function M.compute_hash12(str)
    local h1 = 0x811c9dc5
    local h2 = 5381
    for i = 1, #str do
        local b = str:byte(i)
        h1 = bit.bxor(h1, b)
        -- 32-bit FNV prime 16777619 = 0x01000193，拆分为安全移位加法防精度丢失
        local t = bit.lshift(h1, 1) + bit.lshift(h1, 4) + bit.lshift(h1, 7) + bit.lshift(h1, 8) + bit.lshift(h1, 24)
        h1 = bit.tobit(h1 + t)
        h2 = bit.tobit(bit.lshift(h2, 5) + h2 + b)
    end
    local hex = bit.tohex(h1, 8) .. bit.tohex(h2, 8)
    return hex:sub(1, 12)
end

function M.parse_timestamp(value)
    local seconds = tonumber(value)
    if seconds and seconds >= 0 and seconds < 2^43 then return seconds end
end

function M.make_thumb_key(path, time_sec)
    local norm = M.normalize_for_hash(path)
    local ms = math.floor(math.max(0, tonumber(time_sec) or 0) * 1000 + 0.5)
    return string.format("%s_%08d", M.compute_hash12(norm), ms)
end

function M.format_time(sec)
    sec = math.max(0, math.floor(tonumber(sec) or 0))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then
        return string.format("%02d:%02d:%02d", h, m, s)
    end
    return string.format("%02d:%02d", m, s)
end

function M.utf8_truncate(s, max_chars)
    if not s then return "" end
    local chars, i, n = 0, 1, #s
    while i <= n do
        local b = s:byte(i)
        local step = (b < 0x80 and 1) or (b < 0xE0 and 2) or (b < 0xF0 and 3) or 4
        chars = chars + 1
        if chars > max_chars then
            return s:sub(1, i - 1) .. "…"
        end
        i = i + step
    end
    return s
end

local function trim(s)
    return (s or ""):gsub("^%s*(.-)%s*$", "%1")
end

local function basename_no_ext(path)
    local name = path:match("([^/\\]+)$") or path
    return name:gsub("%.[^%.]+$", "")
end

local uid_seq = 0
local function next_uid(norm_path, time_sec, date_str)
    uid_seq = uid_seq + 1
    return string.format("%s|%.2f|%s#%d", norm_path, tonumber(time_sec) or 0, date_str or "", uid_seq)
end

local KNOWN_KV_KEYS = {
    length = true,
    time   = true,
    group  = true,
    note   = true,
    slot   = true,
}

local function parse_line(line)
    if not line or trim(line) == "" then return nil end
    local date_str, rest = line:match("^%[(.-)%]%s*(.+)$")
    if not rest then return nil end

    local parts = {}
    for seg in (rest .. "|"):gmatch("(.-)|") do
        table.insert(parts, seg)
    end
    while #parts > 0 and trim(parts[#parts]) == "" do
        table.remove(parts)
    end
    if #parts < 2 then return nil end

    local raw_first = trim(parts[1])
    local title, path_start
    if raw_first:sub(1, 1) == '"' and raw_first:sub(-1) == '"' then
        title = raw_first:sub(2, -2)
        path_start = 2
    else
        title = nil
        path_start = 1
    end
    if path_start > #parts then return nil end

    -- 从右侧反向剥离已知 key=value 字段，使路径中即使含 `|` 也能完整还原
    local right_idx = #parts
    local kv_list = {}
    while right_idx > path_start do
        local kv = trim(parts[right_idx])
        local k, v = kv:match("^([%w_-]+)=(.*)$")
        if k and KNOWN_KV_KEYS[k] then
            table.insert(kv_list, { k = k, v = v })
            right_idx = right_idx - 1
        else
            break
        end
    end

    local path_segs = {}
    for i = path_start, right_idx do
        path_segs[#path_segs + 1] = parts[i]
    end
    local path = trim(table.concat(path_segs, "|"))
    if path == "" then return nil end

    local entry = {
        date   = date_str or os.date("%Y-%m-%dT%H:%M:%S"),
        title  = (title and title ~= "") and title or basename_no_ext(path),
        path   = path,
        length = 0,
        time   = 0,
        group  = "",
        note   = "",
    }

    for i = #kv_list, 1, -1 do
        local k, v = kv_list[i].k, kv_list[i].v
        if k == "length" then entry.length = M.parse_timestamp(v) or 0
        elseif k == "time" then entry.time = M.parse_timestamp(v) or 0
        elseif k == "group" then entry.group = v
        elseif k == "note" then entry.note = v
        end
        -- slot=... 等旧字段静默忽略
    end

    entry.is_network = M.is_protocol(entry.path)
    entry.norm_path  = M.normalize_for_hash(entry.path)
    entry.thumb_key  = M.make_thumb_key(entry.path, entry.time)
    entry.uid        = next_uid(entry.norm_path, entry.time, entry.date)
    return entry
end

local function format_line(e)
    local safe_title = (e.title or ""):gsub('"', "'"):gsub("|", " "):gsub("[\r\n]", " ")
    local safe_path  = (e.path or ""):gsub("[\r\n]", "")
    local safe_note  = (e.note or ""):gsub("|", " "):gsub("[\r\n]", " ")
    local safe_group = trim((e.group or ""):gsub("[|\r\n]", ""))
    local segs = {
        string.format('[%s] "%s"', e.date or os.date("%Y-%m-%dT%H:%M:%S"), safe_title),
        safe_path,
        string.format("length=%.3f", tonumber(e.length) or 0),
        string.format("time=%.3f", tonumber(e.time) or 0),
    }
    if safe_group ~= "" then
        table.insert(segs, "group=" .. safe_group)
    end
    if safe_note ~= "" then
        table.insert(segs, "note=" .. safe_note)
    end
    return table.concat(segs, " | ") .. " | "
end

function M.detect_group(title, path, length)
    local fname = path and (path:match("([^/\\]+)$") or path) or ""
    local candidates = { title or "", fname }
    for _, s in ipairs(candidates) do
        if s ~= "" then
            if s:find("[Ss]%d+[:._%-]?[Ee]%d+")
                or s:find("第%s*%d+%s*集")
                or s:find("第%s*%d+%s*话")
                or s:find("第%s*%d+%s*話")
                or s:find("[%s%._%-%[(][Ee][Pp]%s*%d+") then
                return "剧集"
            end
        end
    end
    if (tonumber(length) or 0) >= 4500 then
        return "电影"
    end
    return ""
end

function M.resolve_log_path(log_path, log_file)
    local dir = log_path or "~~/files"
    if dir:find("^/:dir%%mpvconf%%") then
        dir = dir:gsub("^/:dir%%mpvconf%%", "~~")
    elseif dir:find("^/:dir%%script%%") then
        dir = dir:gsub("^/:dir%%script%%", "~~/scripts")
    end
    local expanded = mp.command_native({ "expand-path", dir })
    return utils.join_path(expanded, log_file or "mpvBookmark.log")
end

function M.load_all(full_path)
    local entries = {}
    if not full_path or full_path == "" then
        return entries, false
    end
    local info = utils.file_info(full_path)
    if info and not info.is_file then return entries, false end
    local f, _, errno = io.open(full_path, "r")
    if not info then
        if f then f:close() end
        return entries, errno == 2 -- ENOENT; do not treat permission or I/O failures as empty logs.
    end
    if not f then
        return entries, false
    end
    local ok = pcall(function()
        for line in f:lines() do
            local e = parse_line(line)
            if e then table.insert(entries, e) end
        end
    end)
    f:close()
    if not ok then
        return {}, false
    end
    -- 最新添加的排在前面
    for i = 1, math.floor(#entries / 2) do
        local j = #entries - i + 1
        entries[i], entries[j] = entries[j], entries[i]
    end
    return entries, true
end

local win_mkdir_ffi = nil
local win_replace_ffi
if is_windows then
    local ok_ffi, ffi = pcall(require, "ffi")
    if ok_ffi and ffi then
        local cdef_ok = pcall(ffi.cdef, [[
            int __stdcall MultiByteToWideChar(unsigned int CodePage, unsigned long dwFlags,
                const char* lpMultiByteStr, int cbMultiByte, unsigned short* lpWideCharStr, int cchWideChar);
            int __stdcall CreateDirectoryW(const unsigned short* lpPathName, void* lpSecurityAttributes);
            int __stdcall MoveFileExW(const unsigned short* existing, const unsigned short* replacement, unsigned long flags);
        ]])
        if cdef_ok then
            local function utf8_to_wide(s)
                local wlen = ffi.C.MultiByteToWideChar(65001, 0, s, -1, nil, 0)
                if wlen <= 0 then return nil end
                local buf = ffi.new("unsigned short[?]", wlen)
                if ffi.C.MultiByteToWideChar(65001, 0, s, -1, buf, wlen) <= 0 then return nil end
                return buf
            end
            win_replace_ffi = function(src, dst)
                local src_w, dst_w = utf8_to_wide(src), utf8_to_wide(dst)
                if src_w and dst_w then return ffi.C.MoveFileExW(src_w, dst_w, 1) ~= 0 end
                return false
            end
            win_mkdir_ffi = function(win_dir)
                local cleaned = win_dir:gsub("[\\/]+$", "")
                if cleaned == "" then return end
                local prefix, rest = cleaned:match("^(%a:\\)(.*)$")
                if not prefix then
                    prefix, rest = cleaned:match("^(\\\\[^\\]+\\[^\\]+\\)(.*)$")
                end
                if not prefix then
                    prefix, rest = "", cleaned
                end
                local cur = prefix:gsub("\\$", "")
                for seg in rest:gmatch("[^\\]+") do
                    cur = (cur == "" and seg) or (cur .. "\\" .. seg)
                    local w = utf8_to_wide(cur)
                    if w then
                        ffi.C.CreateDirectoryW(w, nil)
                    end
                end
            end
        end
    end
end

function M.ensure_dir(dir)
    if not dir or dir == "" then return end
    local info = utils.file_info(dir)
    if info and info.is_dir then return end
    if is_windows then
        local win_dir = dir:gsub("/", "\\")
        if win_mkdir_ffi then
            pcall(win_mkdir_ffi, win_dir)
            local after = utils.file_info(dir)
            if after and after.is_dir then return end
        end
        mp.command_native({
            name = "subprocess",
            args = {
                "powershell", "-NoProfile", "-NonInteractive", "-Command",
                "[void][System.IO.Directory]::CreateDirectory([Console]::In.ReadToEnd().Trim())",
            },
            stdin_data = win_dir,
            playback_only = false,
        })
    else
        mp.command_native({ name = "subprocess", args = { "mkdir", "-p", dir }, playback_only = false })
    end
end

local function ensure_parent_dir(full_path)
    local dir = utils.split_path(full_path)
    if not dir or dir == "" then return end
    M.ensure_dir(dir)
end

function M.replace_file(src, dst)
    local ok, err = os.rename(src, dst)
    if ok or not is_windows then return ok, err end
    if win_replace_ffi then return win_replace_ffi(src, dst), err end
    -- Windows rename cannot replace an existing file. Never move the old file out of the way.
    local function quote(path) return "'" .. path:gsub("'", "''") .. "'" end
    local command = "$ErrorActionPreference='Stop'; [IO.File]::Replace("
        .. quote(src) .. "," .. quote(dst) .. ",$null)"
    local result = mp.command_native({
        name = "subprocess",
        args = { "powershell", "-NoProfile", "-NonInteractive", "-Command", command },
        playback_only = false,
    })
    return result and result.status == 0, err
end

local function atomic_write_file(full_path, write_fn)
    ensure_parent_dir(full_path)
    local pid = (utils.getpid and tostring(utils.getpid())) or "0"
    local tmp = full_path .. "." .. pid .. ".tmp"
    local f, err = io.open(tmp, "w")
    if not f then return false, err end
    local wok, werr = pcall(write_fn, f)
    local cok, cerr = f:close()
    if not wok or not cok then
        os.remove(tmp)
        return false, (not wok and werr) or cerr or "write/close failed"
    end

    local ok, rerr = M.replace_file(tmp, full_path)
    if not ok then
        os.remove(tmp)
        return false, rerr
    end

    return true
end

function M.save_all(full_path, entries_newest_first)
    return atomic_write_file(full_path, function(f)
        -- 文件内按时间正序写入（追加在末尾，兼容旧版日志顺序）
        for i = #entries_newest_first, 1, -1 do
            assert(f:write(format_line(entries_newest_first[i]) .. "\n"))
        end
    end)
end

function M.load_ui_state(full_path)
    if not full_path or full_path == "" then
        return {}, false
    end
    local info = utils.file_info(full_path)
    if not info or not info.is_file then
        return {}, false
    end
    local f = io.open(full_path, "r")
    if not f then
        return {}, false
    end
    local ok_read, content = pcall(function() return f:read("*a") end)
    f:close()
    if not ok_read or type(content) ~= "string" or content == "" then
        return {}, false
    end
    local ok_json, parsed = pcall(utils.parse_json, content)
    if not ok_json or type(parsed) ~= "table" then
        return {}, false
    end
    return parsed, true
end

function M.save_ui_state(full_path, patch)
    if not full_path or full_path == "" or type(patch) ~= "table" then
        return false, "invalid arguments"
    end
    local data = M.load_ui_state(full_path)
    for k, v in pairs(patch) do
        data[k] = v
    end
    local ok_json, encoded = pcall(utils.format_json, data)
    if not ok_json or type(encoded) ~= "string" then
        return false, encoded or "json encode failed"
    end
    return atomic_write_file(full_path, function(f)
        assert(f:write(encoded .. "\n"))
    end)
end

function M.create_entry(path, title, length, time_sec, group, note)
    local e = {
        date       = os.date("%Y-%m-%dT%H:%M:%S"),
        title      = (title and title ~= "") and title or basename_no_ext(path),
        path       = path,
        length     = M.parse_timestamp(length) or 0,
        time       = M.parse_timestamp(time_sec) or 0,
        group      = group or "",
        note       = note or "",
        is_network = M.is_protocol(path),
        norm_path  = M.normalize_for_hash(path),
    }
    e.thumb_key = M.make_thumb_key(e.path, e.time)
    e.uid       = next_uid(e.norm_path, e.time, e.date)
    return e
end

return M
