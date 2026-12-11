-- Based on kelciour/mpv-scripts sub-export.lua.
local utils = require('mp.utils')
local o = {ffmpeg_path = '/opt/homebrew/bin/ffmpeg', language = 'chs', fallback_dir = '~~/files/subtitles'}
require('mp.options').read_options(o, 'sub_export')
local busy = false
local formats = {ass = {'ass', 'copy'}, ssa = {'ass', 'ass'}, subrip = {'srt', 'copy'},
    hdmv_pgs_subtitle = {'sup', 'copy'}, mov_text = {'srt', 'srt'}, webvtt = {'vtt', 'copy'},
    text = {'srt', 'srt'}}
local function notify(en, zh)
    mp.osd_message(o.language == 'chs' and zh or en, 3)
end
local function launch(args)
    return mp.command_native({name = 'subprocess', playback_only = false, capture_stdout = true,
        capture_stderr = true, args = args})
end
local function staging(dir)
    local res = launch({'/usr/bin/mktemp', '-d', utils.join_path(dir, '.mpv-sub.XXXXXXXX')})
    return res and res.status == 0 and res.stdout:gsub('\n$', '') or nil
end
local function export()
    if busy then return end
    local source = mp.get_property('path')
    if not source or source:match('^%a[%w.+-]*:') then
        notify('Open a local video before exporting subtitles', '请先打开本地视频再导出字幕')
        return
    end
    source = mp.command_native({'normalize-path', source})
    local info = source and utils.file_info(source)
    if not info or not info.is_file then notify('Source is not a local file', '当前媒体不是本地文件'); return end
    local sid = mp.get_property_number('sid')
    local selected
    for _, track in ipairs(mp.get_property_native('track-list', {})) do
        if track.type == 'sub' and track.id == sid then selected = track; break end
    end
    if not selected or selected.external then
        notify('Select an embedded subtitle track first', '请先选择内封字幕轨道')
        return
    end
    local format = formats[selected.codec]
    if not format or not selected['ff-index'] then
        notify('Unsupported subtitle format: ' .. tostring(selected.codec), '不支持的字幕格式：' .. tostring(selected.codec))
        return
    end
    local dir, filename = utils.split_path(source)
    local stem = filename:gsub('%.[^.]+$', '')
    for _, suffix in ipairs({selected.title or '', selected.lang or ''}) do
        suffix = suffix:gsub('[/%c]', '_'):gsub('^%s*(.-)%s*$', '%1')
        if suffix ~= '' then stem = stem .. '.' .. suffix end
    end
    if #stem > 220 then stem = filename:gsub('%.[^.]+$', '') end
    local temp_dir = staging(dir)
    if not temp_dir then
        dir = mp.command_native({'expand-path', o.fallback_dir})
        launch({'/bin/mkdir', '-p', dir})
        temp_dir = staging(dir)
    end
    if not temp_dir then notify('No writable directory for subtitles', '没有可写的字幕导出目录'); return end
    local temp = utils.join_path(temp_dir, 'track.' .. format[1])
    local id = mp.get_property_number('playlist/current/id')
    local indicator = mp.create_osd_overlay('ass-events')
    indicator.data = '{\\an9}●'
    indicator:update()
    busy = true
    notify('Exporting selected subtitles', '正在导出当前字幕')
    mp.command_native_async({name = 'subprocess', playback_only = false, capture_stderr = true,
        args = {mp.command_native({'expand-path', o.ffmpeg_path}), '-nostdin', '-hide_banner', '-loglevel', 'error', '-n',
            '-protocol_whitelist', 'file,crypto,data', '-i', source, '-map', '0:' .. selected['ff-index'],
            '-c:s', format[2], temp}}, function(ok, res)
        indicator:remove()
        busy = false
        local output
        if ok and res.status == 0 then
            local candidate = stem .. '.' .. format[1]
            local n = 1
            while true do
                output = utils.join_path(dir, candidate)
                -- Link atomically without overwriting any existing regular file or symlink.
                local link = launch({'/bin/link', temp, output})
                if link and link.status == 0 then break end
                if not utils.file_info(output) then
                    mp.msg.warn(link and link.stderr or 'Unable to install exported subtitles')
                    output = nil
                    break
                end
                n = n + 1
                candidate = stem .. '.' .. n .. '.' .. format[1]
            end
        else
            mp.msg.warn(res and res.stderr or 'Subtitle extraction failed')
        end
        os.remove(temp)
        os.remove(temp_dir)
        if not output then notify('Subtitle export failed; see console', '字幕导出失败，请查看控制台'); return end
        if id == mp.get_property_number('playlist/current/id') and mp.get_property('path') then
            mp.commandv('sub-add', output, 'select')
            mp.set_property_bool('sub-visibility', true)
        end
        notify('Exported subtitles: ' .. output, '已导出字幕：' .. output)
    end)
end
mp.register_script_message('export-selected-subtitles', export)
