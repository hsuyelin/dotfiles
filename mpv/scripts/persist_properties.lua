-- Global controls only. Per-file options belong to mpv's watch-later state.
local utils = require('mp.utils')
local o = {properties = 'volume', properties_path = '~~/files/saved-props.json'}
require('mp.options').read_options(o, 'persist_properties')
local path = mp.command_native({'expand-path', o.properties_path})
local saved, current = {}, {}
local types = {volume = 'number', mute = 'boolean'}
local f = io.open(path, 'r')
if f then
    local data = utils.parse_json(f:read('*a'))
    if type(data) == 'table' then saved = data end
    f:close()
end

local dirty = false
local function save()
    if not dirty then return end
    local dir = utils.split_path(path)
    if not utils.file_info(dir) then
        mp.command_native({name = 'subprocess', playback_only = false, args = {'/bin/mkdir', '-p', dir}})
    end
    local temp = path .. '.' .. utils.getpid() .. '.tmp'
    local out, err = io.open(temp, 'w')
    if out then
        local written, write_error = out:write(utils.format_json(current), '\n')
        local closed, close_error = out:close()
        if written and closed then
            local renamed
            renamed, err = os.rename(temp, path)
            if renamed then dirty = false; return end
        else
            err = write_error or close_error
        end
        os.remove(temp)
    end
    mp.msg.warn('Could not save global controls: ' .. tostring(err))
end
local timer = mp.add_timeout(5, save)
timer:kill()
for prop in o.properties:gmatch('[^,%s]+') do
    if types[prop] then
        if type(saved[prop]) == types[prop] and not mp.get_property_bool('option-info/' .. prop .. '/set-from-commandline') then
            mp.set_property_native(prop, saved[prop])
        end
        current[prop] = mp.get_property_native(prop)
        mp.observe_property(prop, 'native', function(name, value)
            if type(value) == types[name] and current[name] ~= value then
                current[name] = value
                dirty = true
                timer:kill()
                timer:resume()
            end
        end)
    end
end
mp.register_event('shutdown', save)
