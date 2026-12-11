-- Switch only the context-menu action, without rewriting input.conf.
local utils = require('mp.utils')
local o = {quiet_startup = true}
require('mp.options').read_options(o, 'switch_input_conf')
local state = mp.command_native({'expand-path', '~~/files/switch_input_state.txt'})
local builtin = false
local file = io.open(state, 'r')
if file then
    builtin = file:read('*l') == '1'
    file:close()
end
local function label()
    return builtin and 'mpv context menu' or 'uosc context menu'
end
local function open()
    if builtin then mp.commandv('script-message-to', 'context_menu', 'open') else mp.commandv('script-binding', 'uosc/menu') end
end
local function toggle()
    builtin = not builtin
    local dir = utils.split_path(state)
    if not utils.file_info(dir) then
        mp.command_native({name = 'subprocess', playback_only = false, args = {'/bin/mkdir', '-p', dir}})
    end
    local f = io.open(state, 'w')
    if f then f:write(builtin and '1\n' or '2\n'); f:close() else mp.msg.error('Could not save context menu setting') end
    mp.osd_message(label())
end
mp.add_key_binding(nil, 'open-menu', open)
mp.add_key_binding(nil, 'toggle-input-conf', toggle)
if not o.quiet_startup then mp.osd_message(label()) end
