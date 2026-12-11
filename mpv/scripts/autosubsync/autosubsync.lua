-- Usage:
--  default keybinding: n
--  add the following to your input.conf to change the default keybinding:
--  keyname script_binding autosubsync-menu

local mp = require('mp')
local utils = require('mp.utils')
local mpopt = require('mp.options')
local menu = require('menu')
local sub = require('subtitle')
local ref_selector
local engine_selector
local track_selector

-- Config
-- Options can be changed here or in a separate config file.
-- Config path: ~/.config/mpv/script-opts/autosubsync.conf
local config = {
    -- Change the following lines if the locations of executables differ from the defaults
    -- If set to empty, the path will be guessed.
    ffmpeg_path = "",
    ffsubsync_path = "",
    alass_path = "",

    -- Choose what tool to use. Allowed options: ffsubsync, alass, ask.
    -- If set to ask, the add-on will ask to choose the tool every time.
    audio_subsync_tool = "ask",
    altsub_subsync_tool = "ask",

    -- After retiming, tell mpv to forget the original subtitle track.
    unload_old_sub = true,
}
mpopt.read_options(config, 'autosubsync')

local function is_empty(var)
    return var == nil or var == '' or (type(var) == 'table' and next(var) == nil)
end

----- string
local function replace(str, what, with)
    if is_empty(str) then return "" end
    if is_empty(what) then return str end
    if with == nil then with = "" end
    what = string.gsub(what, "[%(%)%.%+%-%*%?%[%]%^%$%%]", "%%%1")
    with = string.gsub(with, "[%%]", "%%%%")
    return string.gsub(str, what, with)
end

local function esc_for_title(string)
    string = string:gsub('^[%._%-%s]*', '')
            :gsub('%.%w+$', '')
    return string
end

local function esc_for_code(trackCode)
    if trackCode:find("PGS") then trackCode = "PGS"
    elseif trackCode:find("SUBRIP") then trackCode = "SRT"
    elseif trackCode:find("VTT") then trackCode = "VTT"
    elseif trackCode:find("DVD_SUB") then trackCode = "VOB_SUB"
    elseif trackCode:find("DVB_SUB") then trackCode = "DVB_SUB"
    elseif trackCode:find("DVB_TELE") then trackCode = "TELETEXT"
    elseif trackCode:find("ARIB") then trackCode = "ARIB"
    end
    return trackCode
end

local temp_root = os.getenv('TMPDIR') or '/tmp'

-- Courtesy of https://stackoverflow.com/questions/4990990/check-if-a-file-exists-with-lua
local function file_exists(filepath)
    if not filepath then
        return false
    end
    local f = io.open(filepath, "r")
    if f ~= nil then
        io.close(f)
        return true
    else
        return false
    end
end

local function find_executable(name)
    local os_path = os.getenv("PATH") or ""
    local fallback_path = utils.join_path("/usr/bin", name)
    local exec_path
    for path in os_path:gmatch("[^:]+") do
        exec_path = utils.join_path(path, name)
        if file_exists(exec_path) then
            return exec_path
        end
    end
    return fallback_path
end

local function notify(message, level, duration)
    level = level or 'info'
    duration = duration or 1
    mp.msg[level](message)
    mp.osd_message(message, duration)
end

local function subprocess(args)
    return mp.command_native {
        name = "subprocess",
        playback_only = false,
        capture_stdout = true,
        capture_stderr = true,
        args = args
    }
end

local url_decode = function(url)
    local function hex_to_char(x)
        return string.char(tonumber(x, 16))
    end
    if url ~= nil then
        if url:match('^file:///') then
            return url:sub(8):gsub('%%(%x%x)', hex_to_char)
        end
        return url
    else
        return
    end
end

local function get_loaded_tracks(track_type)
    local result = {}
    local track_list = mp.get_property_native('track-list')
    for _, track in pairs(track_list) do
        if track.type == track_type then
            track['external-filename'] = track.external and url_decode(track['external-filename'])
            table.insert(result, track)
        end
    end
    return result
end

local function get_active_track(track_type)
    local track_list = mp.get_property_native('track-list')
    for num, track in ipairs(track_list) do
        if track.type == track_type and track.selected == true then
            if track.external then
                track['external-filename'] = url_decode(track['external-filename'])
            end
            if not (track_type == 'sub' and track.id == mp.get_property_native('secondary-sid')) then
                return num, track
            end
        end
    end
    return notify(string.format("错误: 没有选择类型为 '%s' 的轨道", track_type), "error", 3)
end

local function remove_extension(filename)
    return filename:gsub('%.%w+$', '')
end

local function get_extension(filename)
    return filename:match("^.+(%.%w+)$")
end

local function startswith(str, prefix)
    return string.sub(str, 1, string.len(prefix)) == prefix
end

local function tempfile_dir(parent)
    local ret = subprocess {'/usr/bin/mktemp', '-d', utils.join_path(parent, '.mpv-autosync.XXXXXXXX')}
    return ret and ret.status == 0 and ret.stdout:gsub('\n$', '') or nil
end

local function cleanup(path, dir)
    if dir then os.remove(path); os.remove(dir) end
end

local function local_file(path)
    if not path or path:match('^%a[%w.+-]*:') then return end
    local absolute = mp.command_native({'normalize-path', path})
    local info = absolute and utils.file_info(absolute)
    return info and info.is_file and absolute or nil
end

local function output_file(source, suffix, ext)
    local dir, basename = utils.split_path(source)
    local stage = tempfile_dir(dir)
    if not stage then
        dir = mp.command_native({'expand-path', '~~/files/subtitles'})
        subprocess {'/bin/mkdir', '-p', dir}
        stage = tempfile_dir(dir)
    end
    if not stage then return end
    local stem = remove_extension(basename) .. suffix
    return utils.join_path(stage, 'subtitles' .. ext), stage, utils.join_path(dir, stem)
end

local function install(path, stage, stem, ext)
    local n, output = 1, stem .. ext
    while true do
        local ret = subprocess {'/bin/link', path, output}
        if ret and ret.status == 0 then cleanup(path, stage); return output end
        if not utils.file_info(output) then
            if ret then mp.msg.warn(ret.stderr) end
            cleanup(path, stage)
            return
        end
        n = n + 1
        output = stem .. '_' .. n .. ext
    end
end

local function engine_is_set()
    local subsync_tool = ref_selector:get_subsync_tool()
    if is_empty(subsync_tool) or subsync_tool == "ask" then
        return false
    else
        return true
    end
end

local function extract_to_file(track)
    local extensions = {subrip = 'srt', ass = 'ass', ssa = 'ass'}
    local ext, index = extensions[track.codec], track['ff-index']
    local source = local_file(mp.get_property('path'))
    if not ext or not index or not source then return notify('无法提取所选内封字幕', 'error', 3) end
    local dir = tempfile_dir(temp_root)
    if not dir then return notify('无法创建字幕暂存目录', 'error', 3) end
    local path = utils.join_path(dir, 'extracted.' .. ext)
    local ret = subprocess {config.ffmpeg_path, '-nostdin', '-n', '-loglevel', 'error',
        '-protocol_whitelist', 'file,crypto,data', '-i', source, '-map', '0:' .. index, '-c:s', 'copy', path}
    if not ret or ret.status ~= 0 then
        if ret then mp.msg.warn(ret.stderr) end
        cleanup(path, dir)
        return notify('无法提取所选内封字幕', 'error', 3)
    end
    return path, dir
end

local function subtitle_file(track)
    if track.external then return local_file(track['external-filename']) end
    return extract_to_file(track)
end

local function use_subtitle(path, old_sid)
    if not mp.commandv('sub-add', path, 'select') then return notify('已保存字幕，但无法载入', 'error', 3) end
    mp.set_property_number('sub-delay', 0)
    if config.unload_old_sub then mp.commandv('sub-remove', old_sid) end
    notify('已同步字幕：' .. path, 'info', 3)
end

local function sync_subtitles(ref_sub_path)
    local media = local_file(mp.get_property('path'))
    local reference = ref_sub_path or media
    if not reference then return notify('请选择本地音频、视频或字幕文件', 'error', 3) end
    local _, track = get_active_track('sub')
    if not track then return end
    local path, extraction_dir = subtitle_file(track)
    if not path then return notify('无法读取待同步字幕', 'error', 3) end
    local ext = get_extension(path)
    if not ext then cleanup(path, extraction_dir); return notify('无法识别字幕格式', 'error', 3) end
    local output, stage, stem = output_file(extraction_dir and media or path, '_retimed', ext)
    if not stage then cleanup(path, extraction_dir); return notify('没有可写的字幕导出目录', 'error', 3) end
    local engine = engine_selector:get_engine_name()
    local ffmpeg_dir = utils.split_path(config.ffmpeg_path)
    local args
    if engine == 'ffsubsync' then
        args = {config.ffsubsync_path, reference, '-i', path, '-o', output,
            '--ffmpeg-path', ffmpeg_dir, '--log-dir-path', stage}
        if not ref_sub_path then
            local _, audio = get_active_track('audio')
            if audio and audio['ff-index'] and not audio.external then
                args[#args + 1] = '--reference-stream'
                args[#args + 1] = '0:' .. audio['ff-index']
            end
        end
    else
        args = {'/usr/bin/env', 'PATH=' .. ffmpeg_dir .. ':/usr/bin:/bin', config.alass_path, reference, path, output}
    end
    notify('正在同步字幕：' .. engine, 'info', 2)
    local ret = subprocess(args)
    os.remove(utils.join_path(stage, 'ffsubsync.log'))
    cleanup(path, extraction_dir)
    if not ret or ret.status ~= 0 then
        if ret then mp.msg.warn(ret.stderr) end
        cleanup(output, stage)
        return notify('字幕同步失败：' .. engine .. '，请查看控制台', 'error', 3)
    end
    output = install(output, stage, stem, ext)
    if not output then return notify('无法保存同步字幕', 'error', 3) end
    use_subtitle(output, track.id)
end

local function sync_to_subtitle()
    local track = track_selector:get_selected_track()
    if not track then return end
    local path, dir = subtitle_file(track)
    if path then sync_subtitles(path); cleanup(path, dir) end
end

local function sync_to_manual_offset()
    local _, track = get_active_track('sub')
    if not track then return end
    local offset = mp.get_property_number('sub-delay', 0)
    if offset == 0 then return notify('没有手动调整时轴', 'error', 3) end
    local parsers = {ass = sub.ASS, ssa = sub.ASS, subrip = sub.SRT}
    local parser = parsers[track.codec]
    if not parser then return notify('不支持的字幕格式', 'error', 3) end
    local path, dir = subtitle_file(track)
    if not path then return end
    local ok, subtitle = pcall(parser.populate, parser, path)
    cleanup(path, dir)
    if not ok then return notify('无法解析字幕：' .. tostring(subtitle), 'error', 3) end
    subtitle:shift_timing(offset)
    local ext = get_extension(path)
    local output, stage, stem = output_file(dir and local_file(mp.get_property('path')) or path, '_manual_timing', ext)
    if not stage then return notify('没有可写的字幕导出目录', 'error', 3) end
    subtitle.filename = output
    local saved, err = pcall(subtitle.save, subtitle)
    if not saved then cleanup(output, stage); return notify('保存字幕失败：' .. tostring(err), 'error', 3) end
    output = install(output, stage, stem, ext)
    if not output then return notify('无法保存同步字幕', 'error', 3) end
    use_subtitle(output, track.id)
end

------------------------------------------------------------
-- Menu actions & bindings

ref_selector = menu:new {
    items = { '与音频同步', '与其他字幕同步', '保存当前时轴', '退出' },
    last_choice = 'audio',
    pos_x = 50,
    pos_y = 50,
    rect_width = 400,
    text_color = 'fff5da',
    border_color = '2f1728',
    active_color = 'ff6b71',
    inactive_color = 'fff5da',
}

function ref_selector:get_keybindings()
    return {
        { key = 'h', fn = function() self:close() end },
        { key = 'j', fn = function() self:down() end },
        { key = 'k', fn = function() self:up() end },
        { key = 'l', fn = function() self:act() end },
        { key = 'down', fn = function() self:down() end },
        { key = 'up', fn = function() self:up() end },
        { key = 'Enter', fn = function() self:act() end },
        { key = 'ESC', fn = function() self:close() end },
        { key = 'n', fn = function() self:close() end },
        { key = 'WHEEL_DOWN', fn = function() self:down() end },
        { key = 'WHEEL_UP', fn = function() self:up() end },
        { key = 'MBTN_LEFT', fn = function() self:act() end },
        { key = 'MBTN_RIGHT', fn = function() self:close() end },
    }
end

function ref_selector:new(o)
    self.__index = self
    o = o or {}
    return setmetatable(o, self)
end

function ref_selector:get_ref()
    if self.selected == 1 then
        return 'audio'
    elseif self.selected == 2 then
        return 'sub'
    else
        return nil
    end
end

function ref_selector:get_subsync_tool()
    if self.selected == 1 then
        return config.audio_subsync_tool
    elseif self.selected == 2 then
        return config.altsub_subsync_tool
    end
end

function ref_selector:act()
    self:close()

    if self.selected == 3 then
        return sync_to_manual_offset()
    end
    if self.selected == 4 then
        return
    end

    engine_selector:init()
end

function ref_selector:call_subsync()
    if self.selected == 1 then
        sync_subtitles()
    elseif self.selected == 2 then
        sync_to_subtitle()
    elseif self.selected == 3 then
        sync_to_manual_offset()
    end
end

function ref_selector:open()
    self.selected = 1
    for _, val in pairs(self:get_keybindings()) do
        mp.add_forced_key_binding(val.key, val.key, val.fn)
    end
    self:draw()
end

function ref_selector:close()
    for _, val in pairs(self:get_keybindings()) do
        mp.remove_key_binding(val.key)
    end
    self:erase()
end


------------------------------------------------------------
-- Engine selector

engine_selector = ref_selector:new {
    items = { 'ffsubsync', 'alass', '退出' },
    last_choice = 'ffsubsync',
}

function engine_selector:init()
    if not engine_is_set() then
        engine_selector:open()
    else
        track_selector:init()
    end
end

function engine_selector:get_engine_name()
    return engine_is_set() and ref_selector:get_subsync_tool() or self.last_choice
end

function engine_selector:act()
    self:close()

    if self.selected == 1 then
        self.last_choice = 'ffsubsync'
    elseif self.selected == 2 then
        self.last_choice = 'alass'
    elseif self.selected == 3 then
        return
    end

    track_selector:init()
end

------------------------------------------------------------
-- Track selector

track_selector = ref_selector:new { }

function track_selector:init()
    self.selected = 0

    if ref_selector:get_ref() == 'audio' then
        return ref_selector:call_subsync()
    end

    self.all_sub_tracks = get_loaded_tracks(ref_selector:get_ref())
    self.tracks = {}
    self.items = {}

    local filename = mp.get_property_native('filename/no-ext')
    for _, track in ipairs(self.all_sub_tracks) do
        local supported_format = true
        if track.external then
            local ext = get_extension(track['external-filename'])
            if ext ~= '.srt' and ext ~= '.ass' then
                supported_format = false
            end
        end

        if not track.selected and supported_format then
            table.insert(self.tracks, track)
            table.insert(
                    self.items,
                    string.format(
                            "%s #%s - %s%s%s",
                            (track.external and 'External' or 'Internal'),
                            track['id'],
                            (track.lang or (track.title and
                            esc_for_title(replace(track.title, filename, '')) or 'unknown')),
                            (track.codec and '[' .. esc_for_code(track.codec:upper()) .. ']' or ''),
                            (track.selected and ' (active)' or '')
                    )
            )
        end
    end

    if #self.items == 0 then
        notify("没有找到受支持的字幕轨道.", "warn", 5)
        return
    end

    table.insert(self.items, "退出")
    self:open()
end

function track_selector:get_selected_track()
    if self.selected < 1 then
        return nil
    end
    return self.tracks[self.selected]
end

function track_selector:act()
    self:close()

    if self.selected == #self.items then
        return
    end

    ref_selector:call_subsync()
end

------------------------------------------------------------
-- Initialize the addon

local function init()
    for _, executable in pairs { 'ffmpeg', 'ffsubsync', 'alass' } do
        local config_key = executable .. '_path'
        config[config_key] = is_empty(config[config_key]) and find_executable(executable)
            or mp.command_native({'expand-path', config[config_key]})
    end
end

------------------------------------------------------------
-- Entry point

init()
mp.add_key_binding(nil, 'autosubsync-menu', function()
    if not mp.get_property_bool('idle-active') then ref_selector:open() end
end)
