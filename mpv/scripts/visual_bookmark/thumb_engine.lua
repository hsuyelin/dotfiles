-- thumb_engine.lua — 分层视频帧采集 + 双层缩略图缓存（JPG 冷存 + BGRA 热转码）
-- 安全约定：所有写盘走 .tmp -> os.rename 原子替换，避免 overlay-add 读到半成品崩溃

local mp    = require("mp")
local msg   = require("mp.msg")
local utils = require("mp.utils")
local store = require("log_store")

local M = {}

local thumb_dir = ""
local bgra_dir  = ""
local ffmpeg_bin = "ffmpeg"
local mpv_bin    = "mpv"
local thumb_width = 640
local capture_network_backfill = false
local normalize_path_fn = nil
local is_windows = package.config:sub(1, 1) == "\\"
local temp_suffix = "." .. tostring(utils.getpid()) .. ".tmp"

local in_flight_cur = {}   -- thumb_key -> { on_done_cb, ... } (通道 1 独立锁，绝不被通道 2 代理任务阻塞)
local in_flight = {}       -- key -> { on_done_cb, ... }
local failed_at = {}       -- key -> mp.get_time()
local queue     = {}       -- pending capture jobs (慢速视频抽帧)
local running   = 0
local bgra_queue   = {}    -- pending local JPG->BGRA fast transcode jobs
local bgra_running = 0
local active_jobs = {}     -- running subprocesses with their timers and private temporary paths
local latest_bgra_by_key = {} -- thumb_key -> latest bgra filename (替代全目录 readdir 且防旧尺寸误删新图)
local is_shutting_down = false
local MAX_CONCURRENCY      = 2
local MAX_BGRA_CONCURRENCY = 6
local JOB_TIMEOUT_SEC = 25
local FAIL_COOLDOWN   = 300 -- 失败冷却 5 分钟

local function ensure_dir(dir)
    store.ensure_dir(dir)
end

local function file_exists(p)
    local info = utils.file_info(p)
    return info ~= nil and info.is_file == true and (info.size or 0) > 0
end

local function bgra_file_valid(p, w, h)
    local info = utils.file_info(p)
    local expected = (tonumber(w) or 0) * (tonumber(h) or 0) * 4
    if not info or info.is_file ~= true then
        return false
    end
    if expected <= 0 or (info.size or 0) ~= expected then
        os.remove(p)
        return false
    end
    return true
end
local function remove_temp_paths(paths)
    for _, path in ipairs(paths) do os.remove(path) end
end

local function run_tracked_subprocess(req, temp_paths, on_finish)
    local entry = { paths = temp_paths }
    active_jobs[entry] = true
    entry.handle = mp.command_native_async(req, function(success, res)
        active_jobs[entry] = nil
        entry.timer:kill()
        if is_shutting_down then
            remove_temp_paths(temp_paths)
        else
            on_finish(success and not entry.timed_out, res)
        end
    end)
    entry.timer = mp.add_timeout(JOB_TIMEOUT_SEC, function()
        entry.timed_out = true
        if entry.handle then mp.abort_async_command(entry.handle) end
    end)
end

function M.shutdown()
    is_shutting_down = true
    queue, bgra_queue = {}, {}
    in_flight, in_flight_cur = {}, {}
    for entry in pairs(active_jobs) do
        entry.timer:kill()
        if entry.handle then mp.abort_async_command(entry.handle) end
        -- Unlink our inputs/outputs even if mpv exits before the callbacks run.
        remove_temp_paths(entry.paths)
    end
end

function M.init(opts)
    local base = mp.command_native({ "expand-path", opts.cache_dir or "~~/_cache/bookmarks" })
    thumb_dir = utils.join_path(base, "thumbs")
    bgra_dir  = utils.join_path(base, "bgra")
    local configured = opts.mpv_path or "mpv"
    if configured ~= "mpv" then
        mpv_bin = mp.command_native({ "expand-path", configured }) or configured
    elseif mp.get_property("platform") == "darwin" then
        local result = mp.command_native({
            name = "subprocess", args = { "/bin/ps", "-o", "comm=", "-p", tostring(utils.getpid()) },
            capture_stdout = true, playback_only = false,
        })
        local executable = result and result.stdout and result.stdout:match("^%s*(.-)%s*$") or ""
        executable = executable:gsub("/mpv%-bundle$", "/mpv")
        for _, candidate in ipairs({ executable, "/opt/homebrew/bin/mpv", "/usr/local/bin/mpv", "/Applications/mpv.app/Contents/MacOS/mpv" }) do
            if candidate:sub(1, 1) == "/" and candidate:match("/mpv$") and file_exists(candidate) then
                mpv_bin = candidate
                break
            end
        end
    else
        local parent = mp.command_native({ "expand-path", "~~/.." })
        local candidate = parent and utils.join_path(parent, is_windows and "mpv.exe" or "mpv")
        if candidate and file_exists(candidate) then mpv_bin = candidate end
    end
    local ffmpeg_path = opts.ffmpeg_path or "ffmpeg"
    ffmpeg_bin = mp.command_native({ "expand-path", ffmpeg_path }) or ffmpeg_path
    thumb_width = math.max(320, math.floor(tonumber(opts.thumb_width) or 640))
    capture_network_backfill = opts.capture_network_backfill == true
    normalize_path_fn = opts.normalize_for_hash
    ensure_dir(thumb_dir)
    ensure_dir(bgra_dir)
end

function M.get_jpg_path(thumb_key)
    return utils.join_path(thumb_dir, thumb_key .. ".jpg")
end

function M.get_bgra_path(thumb_key, w, h)
    return utils.join_path(bgra_dir, string.format("%s_%dx%d.bgra", thumb_key, w, h))
end

function M.has_jpg(thumb_key)
    return file_exists(M.get_jpg_path(thumb_key))
end

function M.has_bgra(thumb_key, w, h)
    return bgra_file_valid(M.get_bgra_path(thumb_key, w, h), w, h)
end

function M.remove_cache(thumb_key)
    os.remove(M.get_jpg_path(thumb_key))
    latest_bgra_by_key[thumb_key] = nil
    local files = utils.readdir(bgra_dir, "files") or {}
    local prefix = thumb_key .. "_"
    for _, name in ipairs(files) do
        if name:sub(1, #prefix) == prefix then
            os.remove(utils.join_path(bgra_dir, name))
        end
    end
end

local function atomic_replace(tmp_path, dst_path)
    if not file_exists(tmp_path) then
        os.remove(tmp_path)
        return false
    end
    local ok = store.replace_file(tmp_path, dst_path)
    if not ok then os.remove(tmp_path) end
    return ok == true
end

local function dispatch_callbacks(map, key, ok)
    local callbacks = map[key]
    map[key] = nil
    if type(callbacks) == "table" then
        for _, cb in ipairs(callbacks) do
            cb(ok)
        end
    end
end

local function dispatch_in_flight(lock_key, ok)
    dispatch_callbacks(in_flight, lock_key, ok)
end

local function pump_queue()
    while not is_shutting_down and running < MAX_CONCURRENCY and #queue > 0 do
        local job = table.remove(queue, 1)
        running = running + 1
        run_tracked_subprocess({
            name = "subprocess",
            args = job.args,
            playback_only = false,
            capture_stdout = false,
            capture_stderr = true,
        }, { job.tmp }, function(success, res)
            running = math.max(0, running - 1)
            local ok = success and res and res.status == 0 and atomic_replace(job.tmp, job.dst)
            if not ok then
                os.remove(job.tmp)
                failed_at[job.lock_key] = mp.get_time()
                local detail = (res and res.stderr and res.stderr ~= "") and res.stderr:sub(1, 240)
                    or ("status=" .. tostring(res and res.status))
                msg.info("thumb job failed (" .. tostring(job.lock_key) .. "): " .. detail)
            end
            dispatch_in_flight(job.lock_key, ok)
            pump_queue()
        end)
    end
end

local function pump_bgra_queue()
    while not is_shutting_down and bgra_running < MAX_BGRA_CONCURRENCY and #bgra_queue > 0 do
        local job = table.remove(bgra_queue, 1)
        bgra_running = bgra_running + 1
        run_tracked_subprocess({
            name = "subprocess",
            args = job.args,
            playback_only = false,
            capture_stdout = false,
            capture_stderr = true,
        }, { job.tmp }, function(success, res)
            bgra_running = math.max(0, bgra_running - 1)
            local ok = success and res and res.status == 0 and atomic_replace(job.tmp, job.dst)
            if not ok then
                os.remove(job.tmp)
                failed_at[job.lock_key] = mp.get_time()
                local detail = (res and res.stderr and res.stderr ~= "") and res.stderr:sub(1, 240)
                    or ("status=" .. tostring(res and res.status))
                msg.info("bgra job failed (" .. tostring(job.lock_key) .. "): " .. detail)
            end
            dispatch_in_flight(job.lock_key, ok)
            pump_bgra_queue()
        end)
    end
end

local function enqueue_job(lock_key, args, tmp, dst, on_done, cooldown_sec, is_fast_bgra)
    if is_shutting_down then return end
    if in_flight[lock_key] then
        if on_done then
            table.insert(in_flight[lock_key], on_done)
        end
        return
    end
    local ft = failed_at[lock_key]
    local cd = cooldown_sec or FAIL_COOLDOWN
    if ft and (mp.get_time() - ft) < cd then
        if on_done then on_done(false) end
        return
    end
    in_flight[lock_key] = on_done and { on_done } or {}
    if is_fast_bgra then
        table.insert(bgra_queue, { lock_key = lock_key, args = args, tmp = tmp, dst = dst })
        pump_bgra_queue()
    else
        table.insert(queue, { lock_key = lock_key, args = args, tmp = tmp, dst = dst })
        pump_queue()
    end
end

-- 通道 1：即时截取当前播放帧（<30ms，完美支持硬解与 Emby 网络流），后台异步缩至目标宽 JPG
-- 使用独立锁 in_flight_cur，确保绝不被正在进行的通道 2 后台代理任务阻塞
function M.capture_current_frame(thumb_key, on_done)
    if is_shutting_down then return end
    if in_flight_cur[thumb_key] then
        if on_done then
            table.insert(in_flight_cur[thumb_key], on_done)
        end
        return
    end
    local dst_jpg = M.get_jpg_path(thumb_key)
    local raw_tmp = dst_jpg .. ".raw" .. temp_suffix .. ".jpg"
    os.remove(raw_tmp)
    local ok = mp.commandv("screenshot-to-file", raw_tmp, "video")
    if not ok or not file_exists(raw_tmp) then
        os.remove(raw_tmp)
        if on_done then on_done(false) end
        return
    end
    local scaled_tmp = dst_jpg .. ".cur" .. temp_suffix .. ".jpg"
    in_flight_cur[thumb_key] = on_done and { on_done } or {}
    run_tracked_subprocess({
        name = "subprocess",
        args = {
            ffmpeg_bin, "-hide_banner", "-loglevel", "error",
            "-i", raw_tmp,
            "-vf", string.format("scale=%d:-2:flags=lanczos", thumb_width),
            "-q:v", "3", "-y", scaled_tmp,
        },
        playback_only = false,
    }, { raw_tmp, scaled_tmp }, function(success, res)
        if success and res and res.status == 0 and atomic_replace(scaled_tmp, dst_jpg) then
            os.remove(raw_tmp)
            dispatch_callbacks(in_flight_cur, thumb_key, true)
        else
            -- ffmpeg 不可用时直接保留原截图作为兜底
            os.remove(scaled_tmp)
            local fallback_ok = atomic_replace(raw_tmp, dst_jpg)
            dispatch_callbacks(in_flight_cur, thumb_key, fallback_ok)
        end
    end)
end

-- 低耦合探测本地 Rust 共享缓存代理（stream-cache-proxy.lua 暴露的 user-data/stream-cache/thumb-url）
local function resolve_proxy_thumb_url(entry)
    if not entry or not entry.is_network or not normalize_path_fn then return nil end
    local cur_path = mp.get_property("path")
    if not cur_path or cur_path == "" then return nil end
    if normalize_path_fn(cur_path) ~= entry.norm_path then return nil end
    local proxy_url = mp.get_property_native("user-data/stream-cache/thumb-url")
    local main_url = mp.get_property("stream-open-filename")
    if type(proxy_url) == "string" and main_url and proxy_url:match("^http://127%.0%.0%.1:%d+/stream/%d+%?role=thumb$")
        and proxy_url == main_url:gsub("%?role=main$", "?role=thumb") then
        return proxy_url
    end
    return nil
end

function M.clear_failed_cooldowns()
    failed_at = {}
end

-- 通道 2：任意时间点或历史旧书签后台截帧
-- 优先复用本地代理已缓存的内容；是否允许回源由代理的缩略图策略决定。
function M.capture_at_time(entry, on_done)
    if is_shutting_down then return end
    local thumb_key = entry.thumb_key
    if M.has_jpg(thumb_key) then
        if on_done then on_done(true) end
        return
    end

    local proxy_url = resolve_proxy_thumb_url(entry)
    if entry.is_network and not proxy_url and not capture_network_backfill then
        if on_done then on_done(false) end
        return
    end
    if not entry.is_network and not file_exists(entry.path) then
        if on_done then on_done(false) end
        return
    end

    local seek_t = tonumber(entry.time) or 0
    if seek_t <= 0.1 and (tonumber(entry.length) or 0) > 10 then
        seek_t = math.min(30, entry.length * 0.1)
    end

    local dst_jpg = M.get_jpg_path(thumb_key)
    local tmp_jpg = dst_jpg .. ".bg" .. temp_suffix .. ".jpg"
    local args
    if proxy_url then
        args = {
            mpv_bin, "--no-config", "--load-scripts=no", "--osc=no", "--ytdl=no",
            "--msg-level=all=error", "--no-terminal", "--ao=null", "--no-audio", "--no-sub",
            "--profile=fast",
            "--stream-lavf-o=http_proxy=", "--demuxer-readahead-secs=0", "--demuxer-max-bytes=2MiB",
            "--hr-seek=yes", "--start=" .. string.format("%.3f", seek_t), "--frames=1",
            "--vf=scale=" .. tostring(thumb_width) .. ":-2,format=yuvj420p",
            "--ovc=mjpeg", "--ovcopts=strict=unofficial",
            "--of=image2", "--ofopts=update=1", "--ocopy-metadata=no",
            "--o=" .. tmp_jpg, proxy_url,
        }
        if mp.get_property_native("options/curl-enabled") ~= nil then
            table.insert(args, 2, "--curl-enabled=no")
        end
    else
        args = {
            ffmpeg_bin, "-hide_banner", "-loglevel", "error",
            "-ss", string.format("%.3f", seek_t),
            "-i", entry.path,
            "-frames:v", "1",
            "-vf", string.format("scale=%d:-2:flags=lanczos", thumb_width),
            "-q:v", "3", "-y", tmp_jpg,
        }
    end

    enqueue_job("jpg:" .. thumb_key, args, tmp_jpg, dst_jpg, on_done, proxy_url and 5 or FAIL_COOLDOWN)
end

-- 按目标显示像素 (w, h) 将 JPG 转为带 #1C1B1F 背景填充的原始 BGRA（供 overlay-add 直接渲染）
function M.ensure_bgra(entry, w, h, on_ready)
    local thumb_key = entry.thumb_key
    local bgra_path = M.get_bgra_path(thumb_key, w, h)
    local cur_name = string.format("%s_%dx%d.bgra", thumb_key, w, h)
    local prev_name = latest_bgra_by_key[thumb_key]
    latest_bgra_by_key[thumb_key] = cur_name
    if bgra_file_valid(bgra_path, w, h) then
        if prev_name and prev_name ~= cur_name then
            os.remove(utils.join_path(bgra_dir, prev_name))
        end
        return bgra_path
    end

    local function convert_from_jpg()
        if latest_bgra_by_key[thumb_key] ~= cur_name then
            return
        end
        local jpg_path = M.get_jpg_path(thumb_key)
        if not file_exists(jpg_path) then return end
        local tmp_bgra = bgra_path .. temp_suffix
        local vf = string.format(
            "scale=%d:%d:force_original_aspect_ratio=decrease:flags=lanczos,pad=%d:%d:(ow-iw)/2:(oh-ih)/2:color=0x1C1B1F,format=bgra",
            w, h, w, h
        )
        local args = {
            ffmpeg_bin, "-hide_banner", "-loglevel", "error",
            "-i", jpg_path,
            "-vf", vf,
            "-f", "rawvideo", "-pix_fmt", "bgra",
            "-y", tmp_bgra,
        }
        enqueue_job(string.format("bgra:%s:%dx%d", thumb_key, w, h), args, tmp_bgra, bgra_path, function(ok)
            if ok and bgra_file_valid(bgra_path, w, h) then
                if latest_bgra_by_key[thumb_key] == cur_name then
                    if prev_name and prev_name ~= cur_name then
                        os.remove(utils.join_path(bgra_dir, prev_name))
                    end
                    if on_ready then on_ready(bgra_path) end
                else
                    -- 旧尺寸任务晚于新尺寸完成，清理自身而非误删最新尺寸
                    os.remove(bgra_path)
                end
            end
        end, nil, true)
    end

    if M.has_jpg(thumb_key) then
        convert_from_jpg()
    else
        M.capture_at_time(entry, function(ok)
            if ok then convert_from_jpg() end
        end)
    end
    return nil
end

-- 退出时轻量清理：残留临时文件 + 孤儿文件回收 + 容量上限 LRU（优先淘汰 BGRA，再淘汰最旧 JPG）
function M.gc_cache(active_thumb_keys, max_mb)
    local function is_temp_file(name)
        return name:find("%.tmp$") ~= nil
            or name:find("%.tmp%.jpg$") ~= nil
            or name:find("%.raw%.jpg$") ~= nil
    end

    local total_bytes = 0
    local bgra_list = {}
    local jpg_list  = {}

    -- 1. 扫描 bgra_dir
    local bfiles = utils.readdir(bgra_dir, "files") or {}
    for _, name in ipairs(bfiles) do
        local full = utils.join_path(bgra_dir, name)
        if not is_temp_file(name) then
            local removed = false
            if active_thumb_keys ~= nil then
                local key = name:match("^(.+)_%d+x%d+%.bgra$")
                if key and not active_thumb_keys[key] then
                    os.remove(full)
                    removed = true
                end
            end
            if not removed then
                local info = utils.file_info(full)
                if info and info.is_file then
                    local sz = info.size or 0
                    total_bytes = total_bytes + sz
                    table.insert(bgra_list, { path = full, size = sz, mtime = info.mtime or 0 })
                end
            end
        end
    end

    -- 2. 扫描 thumb_dir
    local tfiles = utils.readdir(thumb_dir, "files") or {}
    for _, name in ipairs(tfiles) do
        local full = utils.join_path(thumb_dir, name)
        if not is_temp_file(name) then
            local removed = false
            if active_thumb_keys ~= nil then
                local key = name:match("^(.+)%.jpg$")
                if key and not active_thumb_keys[key] then
                    os.remove(full)
                    removed = true
                end
            end
            if not removed then
                local info = utils.file_info(full)
                if info and info.is_file then
                    local sz = info.size or 0
                    total_bytes = total_bytes + sz
                    table.insert(jpg_list, { path = full, size = sz, mtime = info.mtime or 0 })
                end
            end
        end
    end

    -- 3. 容量上限 LRU 淘汰（优先 BGRA，其次最旧 JPG）
    local cap_mb = tonumber(max_mb) or 0
    if cap_mb > 0 then
        local max_bytes = cap_mb * 1024 * 1024
        if total_bytes > max_bytes then
            table.sort(bgra_list, function(a, b) return a.mtime < b.mtime end)
            for _, item in ipairs(bgra_list) do
                os.remove(item.path)
                total_bytes = total_bytes - item.size
                if total_bytes <= max_bytes then break end
            end
        end
        if total_bytes > max_bytes then
            table.sort(jpg_list, function(a, b) return a.mtime < b.mtime end)
            for _, item in ipairs(jpg_list) do
                os.remove(item.path)
                total_bytes = total_bytes - item.size
                if total_bytes <= max_bytes then break end
            end
        end
    end
end

return M
