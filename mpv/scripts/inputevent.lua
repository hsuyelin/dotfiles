-- InputEvent-style click/hold bindings. input.conf opts in per key so modal UIs
-- can still override them. Conditions are boolean mpv properties, not Lua code.
local options = {external_config = '~~/inputevent_key.conf', hold_delay = 0.3}
require('mp.options').read_options(options, 'inputevent')
local file = io.open(mp.command_native({'expand-path', options.external_config}), 'r')
if not file then return end

local bindings, supported = {}, {click = true, double_click = true, press = true, release = true, ['repeat'] = true}
for line in file:lines() do
    local key, command, event, cond = line:match('^%s*([^%s#]+)%s+(.-)%s+#event:%s*([%w_]+)%s*(.-)%s*$')
    if key and supported[event] then
        key = key:lower():gsub('[^%w_]', '_')
        local binding = bindings[key] or {}
        bindings[key] = binding
        local actions = binding[event] or {}
        binding[event] = actions
        local negate, property = cond:match('^|%s*(!?)([%w_/-]+)$')
        if cond == '' or property then
            actions[#actions + 1] = {command = command, property = property and property:gsub('_', '-'), negate = negate == '!'}
        end
    end
end
file:close()

local function emit(binding, name)
    local actions = binding[name]
    if not actions then return false end
    for i = #actions, 1, -1 do
        local action = actions[i]
        if not action.property or mp.get_property_bool(action.property, false) ~= action.negate then
            mp.command(action.command)
            return true
        end
    end
    return false
end

for key, binding in pairs(bindings) do
    local hold, pending, held
    local function cancel_click()
        if pending then pending:kill(); pending = nil end
    end
    local function click()
        if binding.suppress_click and binding.suppress_click() then return end
        if pending then
            cancel_click()
            emit(binding, 'double_click')
        elseif binding.double_click or bindings[key .. '_dbl'] then
            pending = mp.add_timeout(mp.get_property_number('input-doubleclick-time', 300) / 1000, function()
                pending = nil
                emit(binding, 'click')
            end)
        else
            emit(binding, 'click')
        end
    end
    mp.add_key_binding(nil, key, function(e)
        if e.canceled then
            if hold then hold:kill(); hold = nil end
            if held then held = false; emit(binding, 'release') end
            return
        end
        if e.event == 'down' then
            if binding.press then
                hold = mp.add_timeout(options.hold_delay, function()
                    hold = nil
                    held = emit(binding, 'press')
                end)
            end
        elseif e.event == 'up' then
            if hold then hold:kill(); hold = nil end
            if held then held = false; emit(binding, 'release') else click() end
        elseif e.event == 'repeat' then
            emit(binding, 'repeat')
        elseif e.event == 'press' then
            click()
        end
    end, {complex = true, repeatable = binding['repeat'] ~= nil})
    if bindings[key .. '_dbl'] then
        -- mpv reports mouse double-click on the second down, before its up.
        binding.cancel_click = cancel_click
    end
end

-- Replace the generated binding with one that also suppresses the second up.
local mouse, double = bindings.mbtn_left, bindings.mbtn_left_dbl
if mouse and double then
    local suppress_next_up = false
    mouse.suppress_click = function()
        local suppress = suppress_next_up
        suppress_next_up = false
        return suppress
    end
    mp.add_key_binding(nil, 'mbtn_left_dbl', function()
        mouse.cancel_click()
        suppress_next_up = true
        emit(double, 'click')
    end)
end
