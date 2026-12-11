-- Local integrations use uosc's messaging API; never load or rewrite its modules.
local mp = require('mp')
local utils = require('mp.utils')
local msg = require('mp.msg')

local script = mp.get_script_name()
local uosc_version = '5.13.0'
local context_available = false
local bindings_installed = false
local update_pending = false
local update_items = {}
local update_title = '检查 uosc 更新'
local update_type = 'uosc-update-check'

local function send(name, ...)
    mp.commandv('script-message-to', 'uosc', name, ...)
end

local function has_flag(flags, name)
    for _, flag in ipairs(flags or {}) do
        if flag == name then return true end
    end
    return false
end

local function import_items(source)
    local items = {}
    for _, raw in ipairs(source) do
        local flags = raw.state or {}
        if raw.type == 'separator' then
            if items[#items] then items[#items].separator = true end
        elseif raw.title and not has_flag(flags, 'hidden') then
            local command = raw.cmd
            if type(command) == 'string' then
                command = command:gsub('%s*#menu:.*$', ''):gsub('%s*#!.*$', ''):match('^%s*(.-)%s*$')
            end
            local children = raw.submenu and import_items(raw.submenu)
            local enabled = not has_flag(flags, 'disabled')
                and (children or command and command ~= '' and command ~= 'ignore')
            items[#items + 1] = {
                title = raw.title:gsub('&&', '&'), hint = raw.shortcut,
                items = children, value = command,
                active = has_flag(flags, 'checked'), selectable = not not enabled, muted = not enabled,
            }
        end
    end
    return items
end

local function context_items()
    local source = mp.get_property_native('user-data/menu/items')
    if type(source) ~= 'table' or #source == 0 then source = mp.get_property_native('menu-data') end
    if type(source) == 'table' and #source > 0 then return import_items(source) end
    return {}
end

local function overwrite_context_bindings()
    if context_available then
        send('overwrite-binding', 'menu', 'script-binding ' .. script .. '/menu')
        send('overwrite-binding', 'menu-blurred', 'script-binding ' .. script .. '/menu-blurred')
    else
        -- Omitting the command removes an overwrite. An empty string is truthy
        -- in Lua and would swallow the upstream input.conf/default menu.
        send('overwrite-binding', 'menu')
        send('overwrite-binding', 'menu-blurred')
    end
end

local function refresh_context()
    local items = context_items()
    local available = #items > 0
    if available ~= context_available then
        context_available = available
        mp.set_property_bool('user-data/uosc_bridge/has-context', available)
        if bindings_installed then overwrite_context_bindings() end
    end
    if mp.get_property_native('user-data/uosc/menu/type') == 'menu' then
        if available then
            send('update-menu', utils.format_json({type = 'menu', items = items, search_submenus = true}))
        else
            -- Restore the input.conf/default menu through the small private fallback adapter.
            send('refresh-default-menu')
        end
    end
end

local function toggle_context(submenu, blurred)
    if mp.get_property_native('user-data/uosc/menu/type') == 'menu' then
        send('close-menu', 'menu')
        return
    end
    local items = context_items()
    if #items == 0 then
        refresh_context()
        mp.commandv('script-binding', 'uosc/' .. (blurred == 'yes' and 'menu-blurred' or 'menu'))
        return
    end
    send('open-menu', utils.format_json({
        type = 'menu', items = items, search_submenus = true,
        -- mouse_nav is a deliberately tiny patch: the 5.13.0 public handler
        -- otherwise cannot retain menu-blurred's no-preselection behavior.
        mouse_nav = blurred == 'yes',
    }), submenu or '')
end

mp.add_key_binding(nil, 'menu', function() toggle_context('', 'no') end)
mp.add_key_binding(nil, 'menu-blurred', function() toggle_context('', 'yes') end)
mp.register_script_message('menu', toggle_context)
mp.observe_property('user-data/menu/items', 'native', refresh_context)
mp.observe_property('menu-data', 'native', refresh_context)

local function ziggy_path()
    local platform = mp.get_property('platform')
    if not platform then
        platform = os.getenv('windir') and 'windows'
            or ((os.getenv('HOME') or ''):sub(1, 6) == '/Users' and 'darwin' or 'linux')
    end
    if platform ~= 'windows' and platform ~= 'darwin' then platform = 'linux' end
    return os.getenv('MPV_UOSC_ZIGGY') or mp.command_native({
        'expand-path', '~~/scripts/uosc/bin/ziggy-' .. (platform == 'windows' and 'windows.exe' or platform),
    })
end

local function update_data()
    local items = {}
    for _, item in ipairs(update_items) do items[#items + 1] = item end
    items[#items + 1] = {
        title = update_pending and '正在检查更新…' or '检查更新',
        value = {'script-message-to', script, 'check-update'},
        selectable = not update_pending, muted = update_pending,
    }
    items[#items + 1] = {title = '打开更新日志', value = {'script-message-to', script, 'open-changelog'}}
    items[#items + 1] = {title = '关闭 (Esc)', value = {'script-message-to', 'uosc', 'close-menu', update_type}}
    return {type = update_type, title = update_title, items = items, keep_open = true}
end

local function render_update()
    send('update-menu', utils.format_json(update_data()))
end

local function update_error(message)
    update_pending = false
    update_title = '检查更新失败'
    update_items[#update_items + 1] = {title = message, selectable = false, muted = true}
    msg.error(message)
    render_update()
end

local function check_update()
    if update_pending then return end
    update_pending = true
    update_title = '正在检查更新…'
    local url = 'https://api.github.com/repos/tomasklaen/uosc/releases/latest'
    update_items[#update_items + 1] = {title = 'Fetching: ' .. url, selectable = false, muted = true}
    render_update()
    mp.command_native_async({
        name = 'subprocess', capture_stdout = true, capture_stderr = true, playback_only = false,
        args = {ziggy_path(), 'http-get', '--headers', utils.format_json({Accept = 'application/vnd.github+json'}), url},
    }, function(success, result, error)
        if not success or not result or result.status ~= 0 then
            update_error('Calling ziggy failed: ' .. tostring(error or result and result.stderr or 'unknown error'))
            return
        end
        local response = utils.parse_json(result.stdout or '')
        if type(response) ~= 'table' then
            update_error('Ziggy response could not be parsed: ' .. (result.stdout or ''))
            return
        end
        if response.error then
            update_error('Ziggy error: ' .. tostring(response.message))
            return
        end
        local release = utils.parse_json(type(response.body) == 'string' and response.body or '')
        if response.status ~= 200 or type(release) ~= 'table' or type(release.tag_name) ~= 'string' then
            update_error('Invalid release response: ' .. tostring(response.status) .. '\n' .. tostring(response.body))
            return
        end
        update_pending = false
        update_title = uosc_version ~= release.tag_name and '有可用更新' or '已是最新版本'
        for _, title in ipairs({'Response: 200 OK', 'Current version: ' .. uosc_version, 'Latest version: ' .. release.tag_name}) do
            update_items[#update_items + 1] = {title = title, selectable = false, muted = true}
        end
        render_update()
    end)
end

mp.register_script_message('check-update', check_update)
mp.register_script_message('open-changelog', function()
    mp.command_native_async({
        name = 'subprocess', capture_stdout = true, capture_stderr = true, playback_only = false,
        args = {ziggy_path(), 'open', 'https://github.com/tomasklaen/uosc/releases'},
    }, function(success, result, error)
        local response = success and result and result.status == 0 and utils.parse_json(result.stdout or '')
        if type(response) ~= 'table' or response.error then
            update_error('Opening changelog failed: ' .. tostring(error or response and response.message or result and result.stderr))
        else
            update_items[#update_items + 1] = {title = 'Opening URL: https://github.com/tomasklaen/uosc/releases', selectable = false, muted = true}
            render_update()
        end
    end)
end)
mp.add_key_binding(nil, 'update', function()
    if mp.get_property_native('user-data/uosc/menu/type') ~= update_type then
        send('open-menu', utils.format_json(update_data()))
    end
    check_update()
end)

local function install_bindings()
    bindings_installed = true
    overwrite_context_bindings()
    send('overwrite-binding', 'update', 'script-binding ' .. script .. '/update')
end

mp.register_script_message('uosc-version', function(version)
    uosc_version = version
    install_bindings()
end)
-- mpv delivers messages after the target script finishes initialization. The
-- first idle covers the opposite script load order without a retry timer.
local function on_ready()
    mp.unregister_idle(on_ready)
    install_bindings()
end
mp.register_idle(on_ready)
