-- Run with: lua mpv/tests/uosc_bridge.lua
local properties, observers, bindings, messages = {}, {}, {}, {}
local commands, requests, errors = {}, {}, {}
local idle
local mp = {}
function mp.get_script_name() return 'uosc_bridge' end
function mp.commandv(...)
    commands[#commands + 1] = {...}
end
function mp.get_property_native(name) return properties[name] end
function mp.get_property(name)
    local value = properties[name]
    -- mpv user-data string properties use JSON string conversion for the
    -- string API; native reads preserve the value (without JSON quotes).
    if name:sub(1, 10) == 'user-data/' and type(value) == 'string' then
        return string.format('%q', value)
    end
    return value
end
function mp.set_property_bool(name, value) properties[name] = value end
function mp.observe_property(name, _, callback) observers[name] = callback end
function mp.add_key_binding(_, name, callback) bindings[name] = callback end
function mp.register_script_message(name, callback) messages[name] = callback end
function mp.register_idle(callback) idle = callback end
function mp.unregister_idle(callback) assert(callback == idle) end
function mp.command_native(command)
    assert(command[1] == 'expand-path')
    return '/config/' .. command[2]:sub(4)
end
function mp.command_native_async(command, callback)
    requests[#requests + 1] = {command = command, callback = callback}
end
package.loaded.mp = mp
-- Serialization is not under test; preserve the public payload for assertions.
package.loaded['mp.utils'] = {
    format_json = function(value) return value end,
    parse_json = function(value)
        if value == 'latest-release' then return {tag_name = '5.13.0'} end
        if value == 'current-release' then return {tag_name = '5.12.0'} end
        return value
    end,
}
package.loaded['mp.msg'] = {error = function(message) errors[#errors + 1] = message end}
dofile('mpv/scripts/uosc_bridge.lua')

local function changed(name, value)
    properties[name] = value
    observers[name](name, value)
end
local function last_message(name)
    for i = #commands, 1, -1 do
        local command = commands[i]
        if command[1] == 'script-message-to' and command[2] == 'uosc' and command[3] == name then return command end
    end
    error('Missing message: ' .. name)
end
local function overwrite(name)
    for i = #commands, 1, -1 do
        local command = commands[i]
        if command[3] == 'overwrite-binding' and command[4] == name then return command end
    end
    error('Missing overwrite: ' .. name)
end

-- Without a dynamic context source, retain upstream menu bindings. Omitting a
-- command is necessary: an empty string would swallow the original binding.
idle()
assert(overwrite('menu')[5] == nil)
assert(overwrite('menu-blurred')[5] == nil)
assert(overwrite('update')[5] == 'script-binding uosc_bridge/update')

local source = {
    {title = 'A && B', cmd = 'seek 5 #menu: Seek', shortcut = 'RIGHT', state = {'checked'}},
    {type = 'separator'},
    {title = 'Hidden', cmd = 'quit', state = {'hidden'}},
    {title = 'Disabled', cmd = 'quit', state = {'disabled'}},
    {title = 'Tools', submenu = {
        {title = 'Pause', cmd = 'cycle pause #! Pause'},
        {title = 'Unavailable', cmd = 'ignore'},
    }},
}
changed('user-data/menu/items', source)
assert(properties['user-data/uosc_bridge/has-context'])
assert(overwrite('menu')[5] == 'script-binding uosc_bridge/menu')
bindings['menu-blurred']()
local data = last_message('open-menu')[4]
assert(data.type == 'menu' and data.mouse_nav and data.search_submenus)
assert(data.items[1].title == 'A & B' and data.items[1].value == 'seek 5')
assert(data.items[1].hint == 'RIGHT' and data.items[1].active and data.items[1].separator)
assert(data.items[2].title == 'Disabled' and data.items[2].selectable == false and data.items[2].muted)
assert(data.items[3].items[1].value == 'cycle pause')
assert(data.items[3].items[2].selectable == false)

properties['user-data/uosc/menu/type'] = 'menu'
changed('user-data/menu/items', {{title = 'Fresh title', cmd = 'seek 10'}})
assert(last_message('update-menu')[4].items[1].title == 'Fresh title')
local count = #commands
bindings.menu()
assert(#commands == count + 1 and last_message('close-menu')[4] == 'menu')
properties['user-data/uosc/menu/type'] = nil
messages.menu('Tools', 'no')
assert(last_message('open-menu')[5] == 'Tools')
assert(last_message('open-menu')[4].mouse_nav == false)

-- Native menu-data is a supported alternate producer, but opening the native
-- context menu/console does not dispatch commands or mutate its open state.
properties['menu-data'] = {{title = 'Native source', cmd = 'set pause yes'}}
changed('user-data/menu/items', {})
bindings.menu()
assert(last_message('open-menu')[4].items[1].title == 'Native source')
count = #commands
for _, name in ipairs({'user-data/mpv/context-menu/open', 'user-data/mpv/console/open'}) do
    properties[name] = true
    if observers[name] then observers[name](name, true) end
    assert(properties[name], 'Bridge must not close native UI')
end
assert(#commands == count, 'Native UI must not be replaced or disabled by the bridge')
properties['user-data/uosc/menu/type'] = 'menu'
changed('menu-data', {})
assert(overwrite('menu')[5] == nil)
assert(last_message('refresh-default-menu'))
properties['user-data/uosc/menu/type'] = nil
bindings.menu()
assert(commands[#commands][1] == 'script-binding' and commands[#commands][2] == 'uosc/menu')

-- Update checks use the bundled helper and offer no write/install operation.
properties.platform = 'darwin'
messages['uosc-version']('5.12.0')
bindings.update()
assert(last_message('open-menu')[4].type == 'uosc-update-check')
assert(requests[1].command.args[1] == '/config/scripts/uosc/bin/ziggy-darwin')
assert(requests[1].command.args[2] == 'http-get')
bindings.update()
assert(#requests == 1, 'An in-flight check must not start a second process')
requests[1].callback(true, {status = 0, stdout = {status = 200, body = 'latest-release'}})
data = last_message('update-menu')[4]
assert(data.title == '有可用更新')
local current, latest, changelog = false, false, false
for _, item in ipairs(data.items) do
    current = current or item.title == 'Current version: 5.12.0'
    latest = latest or item.title == 'Latest version: 5.13.0'
    if item.value then
        assert(item.value[1] == 'script-message-to')
        assert(item.value[3] == 'check-update' or item.value[3] == 'open-changelog' or item.value[3] == 'close-menu')
        changelog = changelog or item.value[3] == 'open-changelog'
    end
end
assert(current and latest and changelog)
messages['check-update']()
requests[2].callback(false, {status = 1, stderr = 'offline'}, 'network failed')
assert(last_message('update-menu')[4].title == '检查更新失败' and #errors == 1)
messages['check-update']()
assert(#requests == 3, 'Failed checks must allow an explicit retry')
requests[3].callback(true, {status = 0, stdout = {status = 200, body = 'current-release'}})
assert(last_message('update-menu')[4].title == '已是最新版本')
messages['open-changelog']()
assert(requests[4].command.args[2] == 'open')
assert(requests[4].command.args[3] == 'https://github.com/tomasklaen/uosc/releases')
print('uosc bridge consumer regressions passed')
