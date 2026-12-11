-- Run: lua mpv/tests/open_dialog_compat.lua
local messages, pending, sent = {}, {}, {}
local mp = {
    msg = {warn = function() end},
    get_property = function() return '' end,
    osd_message = function() end,
    register_script_message = function(name, callback) messages[name] = callback end,
    commandv = function(...) sent[#sent + 1] = {...} end,
    command_native_async = function(command, callback)
        assert(command.name == 'subprocess' and command.args[1] == '/usr/bin/osascript')
        pending[#pending + 1] = callback
    end,
}
_G.mp = mp
package.loaded['mp.utils'] = {
    format_json = function(value) return value end,
    parse_json = function(value) return value end,
}
package.loaded['mp.options'] = {read_options = function() end}
dofile('mpv/scripts/open_dialog.lua')
messages.select_files('autosubsync', '*.srt', 'session-2')
pending[1](true, {status = 0, stdout = {'/tmp/reference.srt'}})
assert(sent[1][2] == 'autosubsync' and sent[1][3] == 'select_files_reply')
assert(sent[1][4][1] == '/tmp/reference.srt' and sent[1][5] == 'session-2')
messages.select_files('legacy-client', '*.ass')
pending[2](true, {status = 0, stdout = {}})
assert(sent[2][2] == 'legacy-client' and sent[2][4] == '[]' and #sent[2] == 4)
messages.select_files('autosubsync', '*.srt', 'session-3')
messages.select_files('autosubsync', '*.srt', 'session-4')
assert(sent[3][4] == '[]' and sent[3][5] == 'session-4', 'Busy dialog reply lost its request token')
pending[3](true, {status = 0, stdout = {}})
assert(sent[4][5] == 'session-3', 'Delayed callback used a newer request token')
print('PASS: native dialog token correlation, cancellation, busy reply and legacy compatibility')
