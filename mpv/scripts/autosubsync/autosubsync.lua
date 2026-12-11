-- Usage: bind a key to script-binding autosubsync/autosubsync-menu, or send
-- script-message-to autosubsync autosubsync-menu.
local mp = require('mp')
local utils = require('mp.utils')
local mpopt = require('mp.options')
local menu = require('menu')
local sub = require('subtitle')
local h = require('helpers')
local ref_selector, engine_selector, track_selector

local config = {
    ffmpeg_path = '', ffsubsync_path = '', alass_path = '',
    audio_subsync_tool = 'ask', altsub_subsync_tool = 'ask',
    unload_old_sub = true,
    -- Explicit opt-in only; replacement is staged and committed atomically.
    overwrite_old_sub = false,
    new_sub_directory = '',
}
mpopt.read_options(config, 'autosubsync')

local session, serial = 0, 0
local active_job, pending_dialog
local temp_root = os.getenv('TMPDIR') or '/tmp'
local function notify(message, level, duration)
    mp.msg[level or 'info'](message)
    mp.osd_message(message, duration or 3)
end
local function subprocess(args)
    return mp.command_native {name = 'subprocess', playback_only = false,
        capture_stdout = true, capture_stderr = true, args = args}
end
local function url_decode(path)
    if path and path:match('^file:///') then
        return path:sub(8):gsub('%%(%x%x)', function(hex) return string.char(tonumber(hex, 16)) end)
    end
    return path
end
local function local_file(path)
    path = url_decode(path)
    if not path or path:find('%z') or path:match('^%a[%w.+-]*:') then return end
    local absolute = mp.command_native({'normalize-path', path})
    return absolute and h.file_exists(absolute) and absolute or nil
end
local function get_loaded_tracks(track_type)
    local result = {}
    for _, track in ipairs(mp.get_property_native('track-list') or {}) do
        if track.type == track_type then
            if track.external then track['external-filename'] = url_decode(track['external-filename']) end
            result[#result + 1] = track
        end
    end
    return result
end
local function get_active_track(track_type)
    for _, track in ipairs(get_loaded_tracks(track_type)) do
        if track.selected and not (track_type == 'sub' and track.id == mp.get_property_native('secondary-sid')) then
            return track
        end
    end
end
local function get_extension(path) return path and path:match('(%.[%w]+)$') end
local function remove_extension(path) return path:gsub('%.[%w]+$', '') end
local function tempfile_dir(parent)
    local ret = subprocess {'/usr/bin/mktemp', '-d', utils.join_path(parent, '.mpv-autosync.XXXXXXXX')}
    return ret and ret.status == 0 and ret.stdout:gsub('\n$', '') or nil
end
local function cleanup_job(job)
    for _, path in ipairs(job.files) do os.remove(path) end
    for i = #job.dirs, 1, -1 do os.remove(job.dirs[i]) end
    if active_job == job then active_job = nil end
end
local function fail(job, message, result)
    if result and result.stderr and result.stderr ~= '' then mp.msg.warn(result.stderr) end
    cleanup_job(job)
    if not job.cancelled then notify(message, 'error') end
end
local function cancel_job(silent)
    pending_dialog = nil
    local job = active_job
    if job then
        job.cancelled = true
        active_job = nil
        if job.request then mp.abort_async_command(job.request) else cleanup_job(job) end
    end
    if not silent then notify('已取消字幕同步') end
end
local function run(job, args, callback)
    if job.cancelled then cleanup_job(job); return end
    job.request = mp.command_native_async({name = 'subprocess', playback_only = false,
        capture_stdout = true, capture_stderr = true, args = args}, function(ok, result)
        job.request = nil
        if job.cancelled then cleanup_job(job); return end
        if not ok or not result or result.status ~= 0 then
            return fail(job, '字幕处理失败，请查看控制台', result)
        end
        callback(result)
    end)
end
local function read_file(path)
    local file = io.open(path, 'rb')
    if not file then return end
    local data = file:read('*a')
    file:close()
    return data
end
local function output_file(job, source, suffix, ext)
    local dir, basename = utils.split_path(source)
    local overwrite = config.overwrite_old_sub and job.track.external
    if overwrite then
        -- Keep the input intact until the tool has succeeded, and refuse to replace
        -- a subtitle edited by another process while synchronization was running.
        job.original = read_file(source)
        if not job.original then return end
        job.overwrite = source
    elseif config.new_sub_directory ~= '' then
        dir = config.new_sub_directory
        local ret = subprocess {'/bin/mkdir', '-p', dir}
        if not ret or ret.status ~= 0 then return end
    end
    local stage = tempfile_dir(dir)
    if not stage and not overwrite and config.new_sub_directory == '' then
        dir = mp.command_native({'expand-path', '~~/files/subtitles'})
        subprocess {'/bin/mkdir', '-p', dir}
        stage = tempfile_dir(dir)
    end
    if not stage then return end
    job.dirs[#job.dirs + 1] = stage
    job.output = utils.join_path(stage, 'subtitles' .. ext)
    job.files[#job.files + 1] = job.output
    job.files[#job.files + 1] = utils.join_path(stage, 'ffsubsync.log')
    job.stem, job.ext = utils.join_path(dir, remove_extension(basename) .. suffix), ext
    return job.output
end
local function install(job)
    if job.overwrite then
        if read_file(job.overwrite) ~= job.original then
            return fail(job, '原字幕已被修改，未覆盖原文件')
        end
        local ok, err = os.rename(job.output, job.overwrite)
        if not ok then return fail(job, '无法保存同步字幕：' .. tostring(err)) end
        return job.overwrite
    end
    local number, output = 1, job.stem .. job.ext
    while true do
        -- Hard-link publication fails atomically if the destination already exists.
        local ret = subprocess {'/bin/link', job.output, output}
        if ret and ret.status == 0 then return output end
        if not utils.file_info(output) then return fail(job, '无法保存同步字幕', ret) end
        number = number + 1
        output = job.stem .. '_' .. number .. job.ext
    end
end
local function finish(job)
    local output = install(job)
    if not output then return end
    cleanup_job(job)
    local track = get_active_track('sub')
    if job.session ~= session or job.media ~= mp.get_property('path') or not track or track.id ~= job.track.id
        or track['external-filename'] ~= job.track['external-filename']
        or mp.get_property_number('sub-delay', 0) ~= job.delay then
        return notify('字幕已保存，当前播放或字幕已变化，未自动载入：' .. output)
    end
    if job.overwrite then
        if not mp.commandv('sub-reload', job.track.id) then return notify('已保存字幕，但无法重新载入', 'error') end
        mp.set_property_number('sid', job.track.id)
    else
        if not mp.commandv('sub-add', output, 'select') then return notify('已保存字幕，但无法载入', 'error') end
        if config.unload_old_sub then mp.commandv('sub-remove', job.track.id) end
    end
    mp.set_property_number('sub-delay', 0)
    notify('已同步字幕：' .. output)
end
local function subtitle_file(job, track, callback)
    if track.external then
        local path = local_file(track['external-filename'])
        if not path then return fail(job, '无法读取本地字幕') end
        return callback(path)
    end
    local ext = ({subrip = 'srt', ass = 'ass', ssa = 'ass'})[track.codec]
    local source, index = local_file(job.media), track['ff-index']
    if not ext or not source or not index then return fail(job, '无法提取所选内封字幕') end
    local dir = tempfile_dir(temp_root)
    if not dir then return fail(job, '无法创建字幕暂存目录') end
    local path = utils.join_path(dir, 'extracted.' .. ext)
    job.dirs[#job.dirs + 1], job.files[#job.files + 1] = dir, path
    run(job, {config.ffmpeg_path, '-nostdin', '-n', '-loglevel', 'error',
        '-protocol_whitelist', 'file,crypto,data', '-i', source, '-map', '0:' .. index, '-c:s', 'copy', path},
        function() callback(path) end)
end
local function start_job()
    if active_job or pending_dialog then notify('已有字幕任务，请先取消当前任务', 'warn'); return end
    local track = get_active_track('sub')
    if not track then notify('没有选择主字幕轨道', 'error'); return end
    local job = {session = session, media = mp.get_property('path'), track = track,
        delay = mp.get_property_number('sub-delay', 0), files = {}, dirs = {}}
    active_job = job
    return job
end
local function sync_subtitles(reference)
    local job = start_job()
    if not job then return end
    local engine = engine_selector:get_engine_name()
    if engine ~= 'ffsubsync' and engine ~= 'alass' then return fail(job, '未知字幕同步工具') end
    if h.is_path(config[engine .. '_path']) and not h.file_exists(config[engine .. '_path']) then
        return fail(job, '找不到字幕同步工具：' .. engine)
    end
    local function synchronize(ref_path)
        subtitle_file(job, job.track, function(path)
            local ext = get_extension(path)
            local source = job.track.external and path or local_file(job.media)
            if not ext or not source or not output_file(job, source, '_retimed', ext) then
                return fail(job, '没有可写的字幕导出目录')
            end
            local ffmpeg_dir = utils.split_path(config.ffmpeg_path)
            local args
            if engine == 'ffsubsync' then
                args = {config.ffsubsync_path, ref_path, '-i', path, '-o', job.output,
                    '--log-dir-path', job.dirs[#job.dirs]}
                if ffmpeg_dir ~= '' then
                    args[#args + 1], args[#args + 2] = '--ffmpeg-path', ffmpeg_dir
                end
                if not reference then
                    local audio = get_active_track('audio')
                    if audio and not audio.external and audio['ff-index'] then
                        args[#args + 1], args[#args + 2] = '--reference-stream', '0:' .. audio['ff-index']
                    end
                end
            else
                local path_env = os.getenv('PATH') or '/usr/bin:/bin'
                if ffmpeg_dir ~= '' then path_env = ffmpeg_dir .. ':' .. path_env end
                args = {'/usr/bin/env', 'PATH=' .. path_env, config.alass_path, ref_path, path, job.output}
            end
            notify('正在同步字幕：' .. engine)
            run(job, args, function() finish(job) end)
        end)
    end
    if type(reference) == 'table' then
        subtitle_file(job, reference, synchronize)
    else
        local path = local_file(reference or job.media)
        if not path then return fail(job, '请选择本地音频、视频或字幕文件') end
        synchronize(path)
    end
end
local function sync_to_manual_offset()
    local job = start_job()
    if not job then return end
    if job.delay == 0 then return fail(job, '没有手动调整时轴') end
    local parser = ({ass = sub.ASS, ssa = sub.ASS, subrip = sub.SRT})[job.track.codec]
    if not parser then return fail(job, '不支持的字幕格式') end
    subtitle_file(job, job.track, function(path)
        local ok, subtitle = pcall(parser.populate, parser, path)
        if not ok then return fail(job, '无法解析字幕：' .. tostring(subtitle)) end
        subtitle:shift_timing(job.delay)
        local ext = get_extension(path)
        local source = job.track.external and path or local_file(job.media)
        if not ext or not source or not output_file(job, source, '_manual_timing', ext) then
            return fail(job, '没有可写的字幕导出目录')
        end
        subtitle.filename = job.output
        local saved, err = pcall(subtitle.save, subtitle)
        if not saved then return fail(job, '保存字幕失败：' .. tostring(err)) end
        finish(job)
    end)
end
local function select_reference(kind)
    if active_job or pending_dialog then return notify('已有字幕任务，请先取消当前任务', 'warn') end
    serial = serial + 1
    local track = get_active_track('sub')
    if not track then return notify('没有选择主字幕轨道', 'error') end
    pending_dialog = {token = tostring(serial), session = session, media = mp.get_property('path'),
        sid = track.id, delay = mp.get_property_number('sub-delay', 0)}
    local filter = kind == 'sub' and 'Subtitle|*.srt;*.ass;*.ssa' or
        'Audio/Video|*.aac;*.ac3;*.aiff;*.flac;*.m4a;*.mka;*.mkv;*.mov;*.mp3;*.mp4;*.ogg;*.opus;*.wav;*.webm'
    mp.commandv('script-message-to', 'open_dialog', 'select_files', mp.get_script_name(), filter, pending_dialog.token)
end
mp.register_script_message('select_files_reply', function(json, token)
    local pending = pending_dialog
    if not pending or token ~= pending.token then return end
    pending_dialog = nil
    if pending.session ~= session or pending.media ~= mp.get_property('path') then return end
    local track = get_active_track('sub')
    if not track or track.id ~= pending.sid or mp.get_property_number('sub-delay', 0) ~= pending.delay then return end
    local paths = utils.parse_json(json)
    if type(paths) == 'table' and type(paths[1]) == 'string' then sync_subtitles(paths[1]) end
end)

-- Preserve the keyboard-driven upstream menus and the configured external entry point.
ref_selector = menu:new {
    items = {'与音频同步', '与其他字幕同步', '保存当前时轴', '选择音频或视频参考文件…',
        '选择字幕参考文件…', '取消当前任务', '退出'},
    pos_x = 50, pos_y = 50, rect_width = 520,
    text_color = 'fff5da', border_color = '2f1728', active_color = 'ff6b71', inactive_color = 'fff5da',
}
function ref_selector:get_keybindings()
    return {
        {key = 'h', fn = function() self:close() end},
        {key = 'j', fn = function() self:down() end}, {key = 'k', fn = function() self:up() end},
        {key = 'l', fn = function() self:act() end},
        {key = 'down', fn = function() self:down() end}, {key = 'up', fn = function() self:up() end},
        {key = 'Enter', fn = function() self:act() end}, {key = 'ESC', fn = function() self:close() end},
        {key = 'n', fn = function() self:close() end},
        {key = 'WHEEL_DOWN', fn = function() self:down() end}, {key = 'WHEEL_UP', fn = function() self:up() end},
        {key = 'MBTN_LEFT', fn = function() self:act() end}, {key = 'MBTN_RIGHT', fn = function() self:close() end},
    }
end
function ref_selector:new(o)
    self.__index = self
    return setmetatable(o or {}, self)
end
function ref_selector:get_ref()
    return (self.selected == 1 or self.selected == 4) and 'audio' or 'sub'
end
function ref_selector:get_subsync_tool()
    return self:get_ref() == 'audio' and config.audio_subsync_tool or config.altsub_subsync_tool
end
function ref_selector:act()
    self:close()
    if self.selected == 3 then return sync_to_manual_offset() end
    if self.selected == 6 then return cancel_job() end
    if self.selected == 7 then return end
    engine_selector:init()
end
function ref_selector:open()
    self.selected = 1
    for _, val in ipairs(self:get_keybindings()) do
        mp.add_forced_key_binding(val.key, 'autosubsync-' .. val.key, val.fn)
    end
    self:draw()
end
function ref_selector:close()
    for _, val in ipairs(self:get_keybindings()) do mp.remove_key_binding('autosubsync-' .. val.key) end
    self:erase()
end
engine_selector = ref_selector:new {items = {'ffsubsync', 'alass', '退出'}, last_choice = 'ffsubsync'}
function engine_selector:init()
    local engine = ref_selector:get_subsync_tool()
    if h.is_empty(engine) or engine == 'ask' then self:open() else track_selector:init() end
end
function engine_selector:get_engine_name()
    local engine = ref_selector:get_subsync_tool()
    return not h.is_empty(engine) and engine ~= 'ask' and engine or self.last_choice
end
function engine_selector:act()
    self:close()
    if self.selected == 3 then return end
    self.last_choice = self.items[self.selected]
    track_selector:init()
end
track_selector = ref_selector:new {}
local function is_supported_format(track)
    if track.external then
        local ext = (get_extension(track['external-filename']) or ''):lower()
        return ext == '.srt' or ext == '.ass' or ext == '.ssa'
    end
    return track.codec == 'subrip' or track.codec == 'ass' or track.codec == 'ssa'
end
function track_selector:init()
    if ref_selector.selected == 4 or ref_selector.selected == 5 then
        return select_reference(ref_selector:get_ref())
    end
    if ref_selector:get_ref() == 'audio' then return sync_subtitles() end
    self.tracks, self.items = {}, {}
    local secondary_sid = mp.get_property_native('secondary-sid')
    for _, track in ipairs(get_loaded_tracks('sub')) do
        if (not track.selected or track.id == secondary_sid) and is_supported_format(track) then
            self.tracks[#self.tracks + 1] = track
            local title = track.lang or track.title or '未知'
            title = title:gsub('\\', '\\e'):gsub('{', '\\{'):gsub('}', '\\}'):gsub('[\r\n]', ' ')
            self.items[#self.items + 1] = string.format('%s #%s - %s%s', track.external and '外挂' or '内封',
                track.id, title, track.id == secondary_sid and '（副字幕）' or '')
        end
    end
    self.items[#self.items + 1] = '选择字幕参考文件…'
    self.items[#self.items + 1] = '退出'
    self:open()
end
function track_selector:act()
    self:close()
    if self.selected <= #self.tracks then return sync_subtitles(self.tracks[self.selected]) end
    if self.selected == #self.tracks + 1 then select_reference('sub') end
end
local function open_menu()
    if not mp.get_property_bool('idle-active') then ref_selector:open() end
end
for _, executable in ipairs {'ffmpeg', 'ffsubsync', 'alass'} do
    local key = executable .. '_path'
    config[key] = h.is_empty(config[key]) and h.find_executable(executable)
        or mp.command_native({'expand-path', config[key]})
end
if config.new_sub_directory ~= '' then
    config.new_sub_directory = mp.command_native({'expand-path', config.new_sub_directory})
end
mp.add_key_binding(nil, 'autosubsync-menu', open_menu)
mp.register_script_message('autosubsync-menu', open_menu)
mp.register_script_message('autosubsync-cancel', function() cancel_job() end)
local function reset_session()
    session = session + 1
    cancel_job(true)
    ref_selector:close()
end
mp.register_event('start-file', reset_session)
mp.register_event('end-file', reset_session)
mp.register_event('shutdown', function() cancel_job(true) end)
