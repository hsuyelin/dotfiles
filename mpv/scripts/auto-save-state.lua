-- Periodic checkpoints through mpv's single watch-later writer; never remove records.
local o = {save_interval = 60, percent_pos = 99}
require('mp.options').read_options(o, 'auto_save_state')
local loaded, paused = false, false
local function checkpoint()
    if not loaded or not mp.get_property_bool('save-position-on-quit') then return end
    local percent = mp.get_property_number('percent-pos')
    if not percent or percent <= 0 or percent >= o.percent_pos or mp.get_property_bool('eof-reached') then return end
    mp.commandv('write-watch-later-config')
end
local timer = mp.add_periodic_timer(math.max(1, o.save_interval), checkpoint)
timer:stop()
local function update_timer()
    if loaded and not paused then timer:resume() else timer:stop() end
end
mp.observe_property('pause', 'bool', function(_, value)
    if value and not paused then checkpoint() end
    paused = value
    update_timer()
end)
mp.register_event('file-loaded', function() loaded = true; update_timer() end)
mp.add_hook('on_unload', 50, function() loaded = false; update_timer() end)
