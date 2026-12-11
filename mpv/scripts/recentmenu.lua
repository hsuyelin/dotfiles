-- Recent playback is a view of SimpleHistory, not a second history writer.
local utils = require('mp.utils')
local input = require('mp.input')
local o = {enabled = true, title = '近期播放', length = 20, width = 70, ignore_same_series = true}
require('mp.options').read_options(o, 'recentmenu')
local uosc, dyn, requested = false, nil, nil
local entries = {}
local function request()
    if o.enabled then mp.commandv('script-message-to', 'simplehistory', 'get-recents', tostring(o.length), o.ignore_same_series and 'yes' or 'no') end
end
local function load(index)
    local entry = entries[tonumber(index)]
    if entry then mp.commandv('loadfile', entry.path) end
end
local function title(entry)
    local length, finish = 0, 0
    for char in entry.title:gmatch('[%z\1-\127\194-\244][\128-\191]*') do
        length = length + (#char > 2 and 2 or 1)
        if length > o.width then return entry.title:sub(1, finish) .. '…' end
        finish = finish + #char
    end
    return entry.title
end
local function show(provider, update)
    if #entries == 0 then
        if update then mp.commandv('script-message-to', 'uosc', 'close-menu', 'recent_menu') end
        mp.osd_message('No recent files')
        return
    end
    if provider == 'uosc' then
        local items = {}
        for i, entry in ipairs(entries) do items[i] = {title = title(entry), hint = entry.date, value = entry.path} end
        local json = utils.format_json({type = 'recent_menu', title = o.title, items = items,
            item_actions = {{name = 'remove', icon = 'delete', label = 'Remove this file from history'}},
            callback = {mp.get_script_name(), 'uosc-callback'}})
        mp.commandv('script-message-to', 'uosc', update and 'update-menu' or 'open-menu', json)
    else
        local labels, paths = {}, {}
        for i, entry in ipairs(entries) do labels[i], paths[i] = title(entry), entry.path end
        input.select({prompt = o.title .. ':', items = labels, submit = function(i)
            if paths[i] then mp.commandv('loadfile', paths[i]) end
        end})
    end
end
local function update_dyn_menu()
    if not dyn then return end
    local submenu = {}
    for i, entry in ipairs(entries) do
        submenu[i] = {title = title(entry),
            cmd = ('raw script-message-to recentmenu play %%%d%%%s'):format(#entry.path, entry.path)}
    end
    local view = #submenu > 0 and {type = 'submenu', submenu = submenu} or
        {type = '', cmd = 'script-binding recentmenu/open'}
    mp.commandv('script-message-to', dyn, 'update', 'recent', utils.format_json(view))
end
mp.register_script_message('recents', function(json)
    local data = utils.parse_json(json)
    if type(data) ~= 'table' then return end
    entries = data
    update_dyn_menu()
    local provider = requested
    requested = nil
    if provider == 'last' then load(1)
    elseif provider == 'update' then show('uosc', true)
    elseif provider then show(provider) end
end)
local function open(provider)
    if not o.enabled then return end
    requested = type(provider) == 'string' and provider or (uosc and 'uosc' or 'select')
    request()
end
mp.register_script_message('open-recent-menu', open)
mp.register_script_message('play', function(path)
    for _, entry in ipairs(entries) do
        if entry.path == path then mp.commandv('loadfile', path); return end
    end
end)
mp.register_script_message('uosc-version', function() uosc = true end)
mp.register_script_message('menu-ready', function(script) dyn = script; request() end)
mp.register_script_message('history-changed', function() if dyn then request() end end)
mp.register_script_message('uosc-callback', function(json)
    local event = utils.parse_json(json)
    if type(event) ~= 'table' then return end
    local path = event.type == 'key' and event.id == 'del' and event.selected_item and event.selected_item.value
        or event.type == 'activate' and event.value
    if not path then return end
    local entry
    for _, item in ipairs(entries) do if item.path == path then entry = item; break end end
    if not entry then return end
    if event.action == 'remove' or event.type == 'key' then
        requested = 'update'
        mp.commandv('script-message-to', 'simplehistory', 'forget-recent', entry.path)
    else
        mp.commandv('script-message-to', 'uosc', 'close-menu', 'recent_menu')
        mp.commandv('loadfile', path)
    end
end)
mp.add_key_binding(nil, 'open', function() open() end)
mp.add_key_binding(nil, 'last', function() open('last') end)
-- Startup message order between scripts is unspecified.
mp.add_timeout(0.2, function()
    if not dyn then dyn = 'dyn_menu'; request() end
end)
