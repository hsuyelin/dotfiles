-- Screenshot clipboard commands, based on ObserverOfTime's clipshot (0BSD).
local utils = require('mp.utils')
local pending = false
local clipboard_script = [[
ObjC.import('AppKit');
function run(argv) {
    const data = $.NSData.dataWithContentsOfFile(argv[0]);
    if (data.isNil()) throw Error('Cannot read screenshot');
    const clipboard = $.NSPasteboard.generalPasteboard;
    clipboard.clearContents;
    if (!clipboard.setDataForType(data, 'public.png')) throw Error('Cannot write image to clipboard');
}
]]
local function capture(mode)
    if pending then return end
    local tmp = mp.command_native({name = 'subprocess', playback_only = false, capture_stdout = true,
        args = {'/usr/bin/mktemp', '-d', utils.join_path(os.getenv('TMPDIR') or '/tmp', 'mpv-clipshot.XXXXXXXX')}})
    if not tmp or tmp.status ~= 0 then mp.osd_message('Could not create a screenshot staging directory'); return end
    local dir = tmp.stdout:gsub('\n$', '')
    local path = utils.join_path(dir, 'screenshot.png')
    local function cleanup()
        pending = false
        os.remove(path)
        os.remove(dir)
    end
    pending = true
    mp.command_native_async({'screenshot-to-file', path, mode}, function(ok)
        if not ok then cleanup(); mp.osd_message('Could not capture a screenshot'); return end
        mp.command_native_async({name = 'subprocess', playback_only = false, capture_stderr = true,
            args = {'/usr/bin/osascript', '-l', 'JavaScript', '-e', clipboard_script, path}}, function(success, res)
            cleanup()
            if success and res.status == 0 then
                mp.osd_message('Screenshot copied to clipboard')
            else
                mp.msg.warn(res and res.stderr or 'Could not write image to clipboard')
                mp.osd_message('Could not copy screenshot')
            end
        end)
    end)
end
for name, mode in pairs({subs = 'subtitles', video = 'video', window = 'window'}) do
    local command = 'clipshot-' .. name
    local function action() capture(mode) end
    mp.register_script_message(command, action)
    mp.add_key_binding(nil, command, action)
end
