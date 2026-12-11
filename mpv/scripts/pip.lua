-- Small floating playback window using mpv's Cocoa window properties.
local o = {autofit = '25%x25%', geometry = '100%:100%', geometry_delay = 0.05}
require('mp.options').read_options(o, 'pip')
local saved, timer
local props = {'fullscreen', 'window-maximized', 'window-minimized', 'border', 'ontop', 'ontop-level',
    'on-all-workspaces', 'keepaspect-window', 'autofit', 'autofit-larger', 'autofit-smaller', 'geometry'}
local function restore(trigger)
    local values = saved
    saved = nil
    if timer then timer:kill(); timer = nil end
    for _, prop in ipairs(props) do
        if prop ~= trigger and values[prop] ~= nil then mp.set_property_native(prop, values[prop]) end
    end
    mp.osd_message('Floating video disabled')
end
local function toggle()
    if saved then restore(); return end
    if not mp.get_property('current-vo') then return end
    saved = {}
    for _, prop in ipairs(props) do saved[prop] = mp.get_property_native(prop) end
    mp.set_property_bool('fullscreen', false)
    mp.set_property_bool('window-maximized', false)
    mp.set_property_bool('window-minimized', false)
    mp.set_property_bool('border', false)
    mp.set_property_bool('ontop', true)
    mp.set_property('ontop-level', 'system')
    mp.set_property_bool('on-all-workspaces', true)
    mp.set_property_bool('keepaspect-window', true)
    mp.set_property('autofit', o.autofit)
    mp.set_property('autofit-larger', '')
    mp.set_property('autofit-smaller', '')
    timer = mp.add_timeout(o.geometry_delay, function()
        timer = nil
        -- A size-qualified geometry also resizes an already visible window.
        mp.set_property('geometry', o.autofit .. '+' .. o.geometry:gsub(':', '+', 1))
    end)
    mp.osd_message('Floating video enabled')
end
for _, prop in ipairs({'fullscreen', 'window-maximized', 'window-minimized'}) do
    mp.observe_property(prop, 'bool', function(name, value)
        if value and saved then restore(name) end
    end)
end
mp.add_key_binding(nil, 'toggle-pip', toggle)
