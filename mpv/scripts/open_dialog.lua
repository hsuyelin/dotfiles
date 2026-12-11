-- Based on dyphire/mpv-scripts open_dialog (MIT). Native macOS dialogs run in
-- a subprocess so playback and other mpv messages remain responsive.
local utils = require('mp.utils')
local o = {
    video_types = '3g2,3gp,asf,avi,f4v,flv,h264,h265,m2ts,m4v,mkv,mov,mp4,mp4v,mpeg,mpg,ogm,ogv,rm,rmvb,ts,vob,webm,wmv,y4m',
    audio_types = 'aac,ac3,aiff,ape,au,cue,dsf,dts,flac,m4a,mid,midi,mka,mp3,mp4a,oga,ogg,opus,spx,tak,tta,wav,weba,wma,wv',
    image_types = 'apng,avif,bmp,gif,j2k,jp2,jfif,jpeg,jpg,jxl,mj2,png,svg,tga,tif,tiff,webp',
    subtitle_types = 'aqt,ass,gsub,idx,jss,lrc,mks,pgs,pjs,psb,rt,sbv,slt,smi,sub,sup,srt,ssa,ssf,ttxt,txt,usf,vt,vtt',
    playlist_types = 'm3u,m3u8,pls,cue',
    iso_types = 'iso',
}
require('mp.options').read_options(o, 'open_dialog')
local chooser = [[
ObjC.import('AppKit');
function run(argv) {
    const folders = argv[0] === 'folder';
    const extensions = JSON.parse(argv[1]);
    const app = $.NSApplication.sharedApplication;
    app.setActivationPolicy($.NSApplicationActivationPolicyAccessory);
    const panel = $.NSOpenPanel.openPanel;
    panel.canChooseFiles = !folders;
    panel.canChooseDirectories = folders;
    panel.allowsMultipleSelection = !folders;
    if (argv[2]) panel.directoryURL = $.NSURL.fileURLWithPath(argv[2]);
    if (extensions.length) panel.allowedFileTypes = extensions;
    app.activateIgnoringOtherApps(true);
    const paths = [];
    if (panel.runModal === 1) {
        const urls = panel.URLs;
        for (let i = 0; i < urls.count; i++) paths.push(ObjC.unwrap(urls.objectAtIndex(i).path));
    }
    return JSON.stringify(paths);
}
]]
local clipboard_files = [[
ObjC.import('AppKit');
function run() {
    const paths = [];
    const items = $.NSPasteboard.generalPasteboard.pasteboardItems;
    if (items && !items.isNil()) for (let i = 0; i < items.count; i++) {
        const uri = items.objectAtIndex(i).stringForType('public.file-url');
        if (uri && !uri.isNil()) {
            const url = $.NSURL.URLWithString(uri);
            if (url.isFileURL) paths.push(ObjC.unwrap(url.path));
        }
    }
    return JSON.stringify(paths);
}
]]
local dialog_active = false
local function select(kind, extensions, callback)
    if dialog_active then mp.osd_message('An Open dialog is already active'); callback({}); return end
    dialog_active = true
    local path = mp.get_property('path') or ''
    local dir = ''
    if path ~= '' and not path:match('^%a[%w.+-]*:') then
        local absolute = mp.command_native({'normalize-path', path})
        if absolute then dir = utils.split_path(absolute) end
    end
    mp.command_native_async({name = 'subprocess', playback_only = false, capture_stdout = true,
        capture_stderr = true, args = {'/usr/bin/osascript', '-l', 'JavaScript', '-e', chooser, '--',
            kind, #extensions == 0 and '[]' or utils.format_json(extensions), dir}}, function(ok, res)
        dialog_active = false
        local paths = ok and res and res.status == 0 and utils.parse_json(res.stdout)
        if type(paths) ~= 'table' then
            mp.msg.warn('Open dialog failed: ' .. tostring(res and (res.stderr ~= '' and res.stderr or res.error_string)))
            mp.osd_message('Could not open the macOS file dialog')
            paths = {}
        end
        callback(paths)
    end)
end

local type_lists = {vid = o.video_types .. ',' .. o.image_types, aid = o.audio_types, sid = o.subtitle_types}
local track_commands = {vid = 'video-add', aid = 'audio-add', sid = 'sub-add'}
local function extensions(s, pattern)
    local list = {}
    for ext in (s or ''):gmatch(pattern) do list[#list + 1] = ext:lower() end
    return list
end
local function has_extension(path, list)
    local ext = path:match('%.([^./]+)$')
    return ext and (',' .. list:lower() .. ','):find(',' .. ext:lower() .. ',', 1, true) ~= nil
end
local function disc(protocol, path, flags)
    local option = protocol == 'bd' and 'bluray-device' or 'dvd-device'
    return mp.command_native({'loadfile', protocol .. '://', flags, -1, {[option] = path}})
end
local function load_paths(paths, track)
    local loaded, added
    local function record(entry)
        loaded = loaded or (entry and entry.playlist_entry_id)
    end
    local subtitles = {}
    for _, path in ipairs(paths) do
        local scheme = path:match('^(%a[%w.+-]*)://')
        local info = not scheme and utils.file_info(path)
        local flags = loaded and 'append' or 'replace'
        if track_commands[track] and ((info and info.is_file) or scheme) then
            added = mp.commandv(track_commands[track], path, 'cached') or added
        elseif info and info.is_dir then
            local dir = path:gsub('/+$', '')
            local parent, name = utils.split_path(dir)
            if utils.file_info(utils.join_path(path, 'BDMV')) or name:upper() == 'BDMV' then
                record(disc('bd', name:upper() == 'BDMV' and parent or path, flags))
            elseif utils.file_info(utils.join_path(path, 'VIDEO_TS')) or name:upper() == 'VIDEO_TS' then
                record(disc('dvd', name:upper() == 'VIDEO_TS' and parent or path, flags))
            else
                record(mp.command_native({'loadfile', path, flags}))
            end
        elseif info and info.is_file and has_extension(path, o.subtitle_types) then
            subtitles[#subtitles + 1] = path
        elseif info and info.is_file and has_extension(path, o.iso_types) then
            local entry = disc('bd', path, flags)
            if entry and #paths == 1 then
                local function fallback(event)
                    if event.playlist_entry_id ~= entry.playlist_entry_id then return end
                    mp.unregister_event(fallback)
                    if event.reason == 'error' then disc('dvd', path, 'replace') end
                end
                mp.register_event('end-file', fallback)
            end
            record(entry)
        elseif (info and info.is_file) or scheme then
            record(mp.command_native({'loadfile', path, flags}))
        end
    end
    if #subtitles > 0 then
        local function add_subtitles()
            for _, path in ipairs(subtitles) do mp.commandv('sub-add', path, 'cached') end
        end
        if loaded then
            local on_load, on_end
            local function cleanup()
                mp.unregister_event(on_load)
                mp.unregister_event(on_end)
            end
            on_load = function()
                local pos = mp.get_property_number('playlist-playing-pos', -1)
                if loaded == mp.get_property_number('playlist/' .. pos .. '/id') then
                    add_subtitles()
                    cleanup()
                end
            end
            on_end = function(event)
                if event.playlist_entry_id == loaded then cleanup() end
            end
            mp.register_event('file-loaded', on_load)
            mp.register_event('end-file', on_end)
        else
            add_subtitles()
        end
        added = true
    end
    if #paths > 0 and not (loaded or added) then mp.osd_message('No playable files or URLs selected') end
end
local allowed_url = {http = true, https = true, ftp = true, ftps = true, sftp = true, smb = true, rtmp = true, rtmps = true}
local function valid_clipboard_path(path)
    if path:find('%z') then return end
    if path:match('^file:///') then path = path:sub(8):gsub('%%(%x%x)', function(hex) return string.char(tonumber(hex, 16)) end) end
    if not path:find('%z') and utils.file_info(path) then return path end
    local scheme, host = path:match('^(%a[%w.+-]*)://([^/]+)')
    if scheme and allowed_url[scheme:lower()] and host ~= '' and not path:find('[%s%c]') then return path end
end
local function import_clipboard(track)
    local result = mp.command_native({name = 'subprocess', playback_only = false, capture_stdout = true,
        args = {'/usr/bin/osascript', '-l', 'JavaScript', '-e', clipboard_files}})
    local parsed = result and result.status == 0 and utils.parse_json(result.stdout)
    local paths = type(parsed) == 'table' and parsed or {}
    if #paths == 0 then
        mp.commandv('update-clipboard', 'text')
        local text = mp.get_property('clipboard/text', '')
        local exact = valid_clipboard_path(text)
        if exact then paths[1] = exact else
            for raw in text:gmatch('[^\r\n]+') do
                local value = raw:match('^%s*(.-)%s*$')
                local quote = value:sub(1, 1)
                if (quote == '"' or quote == "'") and quote == value:sub(-1) then value = value:sub(2, -2) end
                local path = valid_clipboard_path(value)
                if path then paths[#paths + 1] = path end
            end
        end
    end
    if #paths == 0 then mp.osd_message('Clipboard contains no playable paths or URLs'); return end
    load_paths(paths, track)
end
mp.register_script_message('import_folder', function() select('folder', {}, load_paths) end)
mp.register_script_message('import_files', function(track)
    select('file', extensions(type_lists[track], '[^,%s]+'), function(paths) load_paths(paths, track) end)
end)
mp.register_script_message('import_clipboard', import_clipboard)
mp.register_script_message('set_clipboard', function(text) mp.set_property('clipboard/text', text or '') end)
mp.register_script_message('select_folder', function(script)
    if script and script ~= '' then
        select('folder', {}, function(paths) mp.commandv('script-message-to', script, 'select_folder_reply', paths[1] or '') end)
    end
end)
mp.register_script_message('select_files', function(script, filter, token)
    if script and script ~= '' then
        select('file', extensions(filter, '%*%.([%w_+-]+)'), function(paths)
            local json = #paths == 0 and '[]' or utils.format_json(paths)
            if token then
                mp.commandv('script-message-to', script, 'select_files_reply', json, token)
            else
                mp.commandv('script-message-to', script, 'select_files_reply', json)
            end
        end)
    end
end)
